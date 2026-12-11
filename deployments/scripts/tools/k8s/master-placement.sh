#!/bin/bash
# ============================================================
# master-placement.sh — 系统/平台组件 master placement(节点池 cordon 前置)
# ------------------------------------------------------------
# 目标(2026-10-27): master 保持 Unschedulable=True 时, CoreDNS/metrics-server/
#   dns-autoscaler/calico-kube-controllers/registry/MetalLB controller 仍能调度到 master。
#   做法: 给这些 Deployment/ReplicaSet 的 PodTemplate 加
#     nodeSelector: node-role.kubernetes.io/control-plane: ""
#     tolerations:  control-plane:NoSchedule + node.kubernetes.io/unschedulable:NoSchedule
#   MetalLB speaker 是 DaemonSet, 只补 toleration(全节点), 不加 master nodeSelector。
#
# 注意:
#   · kubespray 下次 k8s_deploy 会按 addons.yml 重新渲染这些 Deployment; 本工具需在
#     k8s_deploy 之后执行(node_pool 模块在 addon 末尾调用), 或重跑 --steps node_pool。
#   · registry 是裸 ReplicaSet: 模板变更不会自动替换现有 Pod, apply/remove 都会删旧 Pod
#     让其按新模板重建; **删除失败会报错并非 0 退出**(否则"已删除"是假成功)。
#   · local-path registry 例外(2026-12-11 CodeRabbit Major): local-path 的 PV 由
#     WaitForFirstConsumer 钉在首个 consumer 节点(kubernetes.io/hostname)。若给 registry RS
#     加 master nodeSelector 再删 Pod, 新 Pod 同时受 master selector 与 PV 亲和约束 → 永久
#     Pending。检测到 local-path 时**保持 registry 在 PV 所在节点**: 不加 master selector;
#     但仍写必需的 tolerations(control-plane/unschedulable, PV 在 master 且 cordon 时需要);
#     旧 Pod 缺 tolerations 或仍带历史 selector 时重建; 模板残留历史 selector 则移除。
#   · 任何 registry 重建后等待至少一个 Pod Ready(REGISTRY_PLACEMENT_READY_TIMEOUT, 默认
#     180s); 超时非 0 退出。已收敛(现有 Pod 已带 master selector)时不重复删除/重启。
#   · --remove 只移除本工具加的 master nodeSelector; tolerations 保留(无害, 避免
#     master 仍有 control-plane taint 时把组件卡 Pending)。组件会留到当前 master 上,
#     下次滚动才会重新调度。未带 master selector 的对象**跳过**(不 patch、不为 registry
#     重建 Pod) —— 从未应用过 placement 时回滚不会扰动任何组件。
#
# 用法:
#   sudo ./master-placement.sh --apply
#   sudo ./master-placement.sh --check
#   sudo ./master-placement.sh --remove
# ============================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# shellcheck source=lib-common.sh
source "${SCRIPT_DIR}/../../lib-common.sh"
load_config

ACTION=""
while [ $# -gt 0 ]; do
    case "$1" in
        --apply)  ACTION="apply"; shift ;;
        --check)  ACTION="check"; shift ;;
        --remove) ACTION="remove"; shift ;;
        -h|--help) sed -n '2,30p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
        *) echo "未知参数: $1(可用 --apply/--check/--remove)" >&2; exit 2 ;;
    esac
done
[ -n "${ACTION}" ] || { echo "需要 --apply/--check/--remove" >&2; exit 2; }

init_remote_kubectl || exit 1

# <type>|<namespace>|<name>
_MASTER_WORKLOADS=(
    "deploy|kube-system|coredns"
    "deploy|kube-system|metrics-server"
    "deploy|kube-system|dns-autoscaler"
    "deploy|kube-system|calico-kube-controllers"
    "rs|kube-system|registry"
    "deploy|metallb-system|controller"
)
_MASTER_DS=(
    "ds|metallb-system|speaker"
)

_PATCH='{"spec":{"template":{"spec":{"nodeSelector":{"node-role.kubernetes.io/control-plane":""},"tolerations":[{"key":"node-role.kubernetes.io/control-plane","operator":"Exists","effect":"NoSchedule"},{"key":"node.kubernetes.io/unschedulable","operator":"Exists","effect":"NoSchedule"}]}}}}'
_DS_PATCH='{"spec":{"template":{"spec":{"tolerations":[{"key":"node-role.kubernetes.io/control-plane","operator":"Exists","effect":"NoSchedule"},{"key":"node.kubernetes.io/unschedulable","operator":"Exists","effect":"NoSchedule"}]}}}}'
_UNPATCH='{"spec":{"template":{"spec":{"nodeSelector":{"node-role.kubernetes.io/control-plane":null}}}}}'

# 三态存在性探测: 0=存在; 1=不存在; 2=查询失败(API/RBAC/SSH)。
# ★ remove 必须区分"不存在"与"查不到"(2026-10-28 CodeRabbit): 查询失败时跳过循环会让
#   残留的 master selector 被报成回滚成功。apply/check 仍按"非 0 即跳过"处理(行为不变)。
_EXISTS_ERR=""
_exists() {   # <type> <ns> <name>
    local out rc=0
    _EXISTS_ERR=""
    out="$(SSH "timeout 15 ${K} -n $2 get $1 $3" 2>&1)" || rc=$?
    [ "${rc}" -eq 0 ] && return 0
    case "${out}" in
        *NotFound*|*"not found"*) return 1 ;;
    esac
    _EXISTS_ERR="$(printf '%s' "${out}" | tail -1 || true)"
    return 2
}

_patch_one() {   # <type> <ns> <name> <patch>
    SSH "${K} -n $2 patch $1 $3 --type=strategic -p '$4'" >/dev/null 2>&1
}

# 当前 PodTemplate 是否带 master nodeSelector: 0=带; 1=不带; 2=读取/解析失败。
# ★ 必须先把 SSH 输出捕获下来(2026-10-28 CodeRabbit): 否则 pipefail 下"SSH 非零但输出
#   完整 JSON"会让管道返回 SSH 状态, 被误判成"无 selector"; JSON 非法也与"无 selector"
#   混为一谈。remove 对 2 必须报错而非跳过。
_has_master_selector() {   # <type> <ns> <name>
    local _out _rc=0
    _out="$(SSH "timeout 15 ${K} -n $2 get $1 $3 -o json" 2>/dev/null)" || _rc=$?
    [ "${_rc}" -eq 0 ] || return 2
    printf '%s' "${_out}" | python3 -c '
import json, sys
try:
    sel = json.load(sys.stdin)["spec"]["template"]["spec"].get("nodeSelector") or {}
except Exception:
    sys.exit(2)
sys.exit(0 if "node-role.kubernetes.io/control-plane" in sel else 1)
'
}

# 仍带 master nodeSelector 的 Pod 名(每行一个): 0=有; 1=确认没有; 2=查询/解析失败。
# ★ partial remove 的重试(2026-10-28 CodeRabbit): 上一次 patch 已生效、删 Pod 失败时,
#   RS 模板已无 selector —— 只看模板会跳过, 旧 Pod 会一直留在 master 上。重试时按 Pod
#   实际 spec 补删, 且只删**确实仍带** selector 的 Pod(从未应用过 placement 的健康 Pod
#   不会被白重启)。
_pods_with_master_selector() {   # <ns> <label-selector>
    local _out _rc=0
    _out="$(SSH "timeout 15 ${K} -n $1 get pods -l $2 -o json" 2>/dev/null)" || _rc=$?
    [ "${_rc}" -eq 0 ] || return 2
    printf '%s' "${_out}" | python3 -c '
import json, sys
try:
    items = json.load(sys.stdin).get("items", [])
except Exception:
    sys.exit(2)
sel = "node-role.kubernetes.io/control-plane"
names = [i["metadata"]["name"] for i in items
         if sel in ((i.get("spec") or {}).get("nodeSelector") or {})]
if names:
    print("\n".join(names))
    sys.exit(0)
sys.exit(1)
'
}

# ---------------- registry 存储后端 / 就绪等待 ----------------
# local-path 的 PV 由 WaitForFirstConsumer 钉在首个 consumer 所在节点(kubernetes.io/hostname)。
# 若把 registry RS 加 master nodeSelector 再删 Pod, 新 Pod 同时受 master selector 与 PV 亲和
# 约束 → 永久 Pending。必须让 local-path registry 留在 PV 所在节点。
#   0=local-path; 1=非 local-path; 2=无法判定(读取失败 → 调用方 fail-closed)。
_registry_storage_class() {   # 输出 StorageClass; 1=PVC 不存在; 2=查询失败
    local _out _rc=0
    _out="$(SSH "timeout 15 ${K} -n kube-system get pvc registry-pvc -o jsonpath='{.spec.storageClassName}'" 2>&1)" || _rc=$?
    if [ "${_rc}" -eq 0 ]; then printf '%s' "${_out}"; return 0; fi
    case "${_out}" in
        *NotFound*|*"not found"*) return 1 ;;
    esac
    _EXISTS_ERR="$(printf '%s' "${_out}" | tail -1 || true)"
    return 2
}

_registry_is_local_path() {
    # 显式配置优先(集群内置 registry 模块会写 local-path / ceph-rbd-durable); 未配置时查 PVC。
    case "${REGISTRY_STORAGE_CLASS:-}" in
        local-path) return 0 ;;
        '') : ;;
        *) return 1 ;;
    esac
    local _sc _rc=0
    _sc="$(_registry_storage_class)" || _rc=$?
    [ "${_rc}" -eq 0 ] || return 2
    case "${_sc}" in
        local-path) return 0 ;;
        '') return 2 ;;
    esac
    return 1
}

# 仍缺必需 toleration 的 Pod: 0=有缺失; 1=全部就绪; 2=查询/解析失败。
# local-path registry 若绑定在 master, cordon 后 replacement Pod 需要 control-plane +
# unschedulable 两个 toleration; 旧 Pod(由 _PATCH 之前的模板创建)可能没有。
_pods_missing_tolerations() {   # <ns> <label-selector>
    local _out _rc=0
    _out="$(SSH "timeout 15 ${K} -n $1 get pods -l $2 -o json" 2>/dev/null)" || _rc=$?
    [ "${_rc}" -eq 0 ] || return 2
    printf '%s' "${_out}" | python3 -c '
import json, sys
try:
    items = json.load(sys.stdin).get("items", [])
except Exception:
    sys.exit(2)
need = [("node-role.kubernetes.io/control-plane", "NoSchedule"),
        ("node.kubernetes.io/unschedulable", "NoSchedule")]
missing = False
for p in items:
    md = p.get("metadata") or {}
    if md.get("deletionTimestamp"):
        continue
    tols = (p.get("spec") or {}).get("tolerations") or []
    if not all(any(t.get("key") == k and t.get("effect") == e for t in tols) for k, e in need):
        missing = True
        break
sys.exit(0 if missing else 1)
'
}

# 等待 registry 至少一个非 terminating Pod Ready: 0=就绪; 1=超时。
#   · 每个请求用本地 timeout 包住 ssh(不止远端 kubectl), 按剩余时间递减; sleep 也不越过 deadline。
#   · 排除 deletionTimestamp 的旧 Pod(v1.35 优雅删除期间它仍可能 phase=Running/Ready=True)。
_wait_registry_ready() {   # <timeout-seconds>
    local _timeout="${1:-180}" _deadline _remaining _req_timeout _sleep _ready=""
    local -a _ssh_cmd=()
    case "${_timeout}" in ''|*[!0-9]*) _timeout=180 ;; esac
    [ "${_timeout}" -eq 0 ] && return 0
    # 与 SSH() 同款引用: -i 的 key 路径必须作为单个参数(路径可能含空格);
    # 用数组 + 本地 timeout 包住, 保留 wall-clock deadline。
    _ssh_cmd=(ssh -i "${SSH_KEY}" ${SSH_OPTS} -o BatchMode=yes -o ConnectTimeout=8 \
        "${FIRST_MASTER_USER}@${FIRST_MASTER}")
    _deadline=$(( $(date +%s) + _timeout ))
    while :; do
        _remaining=$(( _deadline - $(date +%s) ))
        [ "${_remaining}" -le 0 ] && return 1
        _req_timeout="${_remaining}"; [ "${_req_timeout}" -gt 10 ] && _req_timeout=10
        _ready="$(timeout "${_req_timeout}" "${_ssh_cmd[@]}" \
            "${K} -n kube-system get pods -l k8s-app=registry -o json" 2>/dev/null \
            | python3 -c '
import json, sys
try:
    items = json.load(sys.stdin).get("items", [])
except Exception:
    sys.exit(0)
for p in items:
    md = p.get("metadata") or {}
    if md.get("deletionTimestamp"):
        continue
    st = p.get("status") or {}
    if st.get("phase") != "Running":
        continue
    if any(c.get("type") == "Ready" and c.get("status") == "True" for c in (st.get("conditions") or [])):
        print("1"); break
' 2>/dev/null || true)"
        [ "${_ready}" = "1" ] && return 0
        _remaining=$(( _deadline - $(date +%s) ))
        [ "${_remaining}" -le 0 ] && return 1
        _sleep="${_remaining}"; [ "${_sleep}" -gt 5 ] && _sleep=5
        sleep "${_sleep}"
    done
}

_check_one() {   # <type> <ns> <name> <require_selector:0|1>
    local _type="$1" _ns="$2" _name="$3" _need_sel="$4" _json
    local _ex=0
    _exists "${_type}" "${_ns}" "${_name}" || _ex=$?
    if [ "${_ex}" -eq 2 ]; then
        err "  [${_ns}/${_type}/${_name}] 存在性查询失败: ${_EXISTS_ERR:-未知错误}"; return 1
    fi
    if [ "${_ex}" -ne 0 ]; then
        say "  [${_ns}/${_type}/${_name}] 不存在, 跳过"
        return 0
    fi
    _json="$(SSH "${K}" -n ${_ns} get ${_type} ${_name} -o json 2>/dev/null || true)"
    # ★ 2026-10-27: 必须**只检查 nodeSelector/tolerations 字段** —— tolerations 里也含
    #   control-plane/unschedulable 字符串, 旧实现 grep 整个 JSON 会对"只有 tolerations、
    #   没有 nodeSelector"的对象误报 OK(容器 c 实测: Pod 实际全在 worker)。
    # ★ 2026-10-28: control-plane 与 unschedulable 两个 toleration 都必须校验 —— 只有
    #   unschedulable 时, master 的 control-plane taint 仍会把 Pod 挡在 master 外。
    if ! printf '%s' "${_json}" | python3 -c '
import json, sys
try:
    s = json.load(sys.stdin)["spec"]["template"]["spec"]
except Exception:
    sys.exit(1)
sel = s.get("nodeSelector") or {}
tols = s.get("tolerations") or []
need_sel = sys.argv[1] == "1"
ok = (not need_sel or sel.get("node-role.kubernetes.io/control-plane") == "") and any(
    t.get("key") == "node-role.kubernetes.io/control-plane" and t.get("effect") == "NoSchedule"
    for t in tols
) and any(
    t.get("key") == "node.kubernetes.io/unschedulable" and t.get("effect") == "NoSchedule"
    for t in tols
)
sys.exit(0 if ok else 1)
' "${_need_sel}"; then
        err "  [${_ns}/${_type}/${_name}] placement 不完整(selector=${_need_sel}, 需 master nodeSelector + control-plane/unschedulable tolerations)"; return 1
    fi
    ok "  [${_ns}/${_type}/${_name}] placement OK"
    return 0
}

FAILED=0
case "${ACTION}" in
    apply)
        say "系统组件 master placement(Deployment/ReplicaSet ...)"
        for _w in "${_MASTER_WORKLOADS[@]}"; do
            IFS='|' read -r _t _n _name <<< "${_w}"
            _ex=0; _exists "${_t}" "${_n}" "${_name}" || _ex=$?
            if [ "${_ex}" -eq 2 ]; then
                err "  [${_n}/${_t}/${_name}] 存在性查询失败: ${_EXISTS_ERR:-未知错误}"; FAILED=1; continue
            fi
            if [ "${_ex}" -ne 0 ]; then
                say "  [${_n}/${_t}/${_name}] 不存在, 跳过"; continue
            fi
            # local-path registry: PV 由首个 consumer 节点亲和固定, 不能钉 master(会 Pending)。
            # 但**必须保留 tolerations**(若 PV 在 master, cordon 后 replacement Pod 需要
            # control-plane + unschedulable 容忍); 旧 Pod 缺 tolerations 时重建。
            if [ "${_t}" = "rs" ] && [ "${_name}" = "registry" ]; then
                _lp=0; _registry_is_local_path || _lp=$?
                if [ "${_lp}" -eq 2 ]; then
                    err "  [${_n}/${_t}/${_name}] 无法判定 registry 存储后端(PVC registry-pvc 读取失败), 拒绝移动"; FAILED=1; continue
                elif [ "${_lp}" -eq 0 ]; then
                    if ! _patch_one "${_t}" "${_n}" "${_name}" "${_DS_PATCH}"; then
                        err "  [${_n}/${_t}/${_name}] patch tolerations 失败"; FAILED=1; continue
                    fi
                    ok "  [${_n}/${_t}/${_name}] local-path registry 已加 tolerations(不钉 master)"
                    _need_recreate=0
                    _sel_rc=0; _has_master_selector "${_t}" "${_n}" "${_name}" || _sel_rc=$?
                    if [ "${_sel_rc}" -eq 2 ]; then
                        err "  [${_n}/${_t}/${_name}] 读取 PodTemplate 失败, 无法确认 master nodeSelector"; FAILED=1; continue
                    elif [ "${_sel_rc}" -eq 0 ]; then
                        if _patch_one "${_t}" "${_n}" "${_name}" "${_UNPATCH}"; then
                            ok "  [${_n}/${_t}/${_name}] local-path registry 已移除残余 master nodeSelector(回到 PV 节点)"
                            _need_recreate=1
                        else
                            err "  [${_n}/${_t}/${_name}] local-path registry 移除残余 master nodeSelector 失败"; FAILED=1; continue
                        fi
                    fi
                    # partial-progress 重试: 模板已无 selector, 但旧 Pod 仍带 selector(上次删 Pod 失败)
                    _pod_rc=0; _stale_pods="$(_pods_with_master_selector "${_n}" "k8s-app=registry")" || _pod_rc=$?
                    if [ "${_pod_rc}" -eq 2 ]; then
                        err "  [${_n}/${_t}/${_name}] 读取 Pod 失败, 无法确认是否有残留 selector Pod"; FAILED=1; continue
                    elif [ "${_pod_rc}" -eq 0 ] && [ -n "${_stale_pods}" ]; then
                        _need_recreate=1
                    fi
                    # 旧 Pod 缺少必需 tolerations(cordon 前必须收敛)
                    _tol_rc=0; _pods_missing_tolerations "${_n}" "k8s-app=registry" || _tol_rc=$?
                    if [ "${_tol_rc}" -eq 2 ]; then
                        err "  [${_n}/${_t}/${_name}] 读取 Pod tolerations 失败"; FAILED=1; continue
                    elif [ "${_tol_rc}" -eq 0 ]; then
                        _need_recreate=1
                    fi
                    if [ "${_need_recreate}" -eq 1 ]; then
                        if SSH "timeout 15 ${K} -n ${_n} delete pod -l k8s-app=registry --wait=false >/dev/null 2>&1"; then
                            say "  [${_n}/${_t}/${_name}] 已删除旧 Pod, 由 ReplicaSet 按新模板重建"
                            if ! _wait_registry_ready "${REGISTRY_PLACEMENT_READY_TIMEOUT:-180}"; then
                                err "  [${_n}/${_t}/${_name}] registry 未在 ${REGISTRY_PLACEMENT_READY_TIMEOUT:-180}s 内 Ready"; FAILED=1
                            fi
                        else
                            err "  [${_n}/${_t}/${_name}] 删除旧 Pod 失败, registry Pod 仍使用旧调度模板"; FAILED=1
                        fi
                    else
                        say "  [${_n}/${_t}/${_name}] local-path registry 保持 PV 节点且 tolerations 已就位, 跳过删除"
                    fi
                    unset _need_recreate _stale_pods _pod_rc _tol_rc
                    continue
                fi
            fi
            if _patch_one "${_t}" "${_n}" "${_name}" "${_PATCH}"; then
                ok "  [${_n}/${_t}/${_name}] 已加 master nodeSelector + tolerations"
                # ReplicaSet 不会因模板变更自动替换现有 Pod; registry 是 kubespray 的裸 RS。
                # 已收敛(现有 Pod 已带 master selector)时不重启; 旧 Pod 才删并在新模板上重建。
                # delete/等待失败不能报成功(否则"已删除"是假成功)。
                if [ "${_t}" = "rs" ]; then
                    _pod_rc=0; _stale_pods="$(_pods_with_master_selector "${_n}" "k8s-app=registry")" || _pod_rc=$?
                    if [ "${_pod_rc}" -eq 2 ]; then
                        err "  [${_n}/${_t}/${_name}] 读取 Pod 失败, 无法确认是否已收敛"; FAILED=1
                    elif [ "${_pod_rc}" -eq 0 ] && [ -n "${_stale_pods}" ]; then
                        say "  [${_n}/${_t}/${_name}] registry Pod 已带 master selector(已收敛), 跳过删除"
                    else
                        if SSH "${K} -n ${_n} delete pod -l k8s-app=registry --wait=false >/dev/null 2>&1"; then
                            say "  [${_n}/${_t}/${_name}] 已删除旧 Pod, 由 ReplicaSet 按新模板重建"
                            if ! _wait_registry_ready "${REGISTRY_PLACEMENT_READY_TIMEOUT:-180}"; then
                                err "  [${_n}/${_t}/${_name}] registry 未在 ${REGISTRY_PLACEMENT_READY_TIMEOUT:-180}s 内 Ready"; FAILED=1
                            fi
                        else
                            err "  [${_n}/${_t}/${_name}] 删除旧 Pod 失败, registry Pod 仍使用旧调度模板"; FAILED=1
                        fi
                    fi
                    unset _stale_pods _pod_rc
                fi
            else
                err "  [${_n}/${_t}/${_name}] patch 失败"; FAILED=1
            fi
        done
        for _w in "${_MASTER_DS[@]}"; do
            IFS='|' read -r _t _n _name <<< "${_w}"
            _ex=0; _exists "${_t}" "${_n}" "${_name}" || _ex=$?
            if [ "${_ex}" -eq 2 ]; then
                err "  [${_n}/${_t}/${_name}] 存在性查询失败: ${_EXISTS_ERR:-未知错误}"; FAILED=1; continue
            fi
            if [ "${_ex}" -ne 0 ]; then
                say "  [${_n}/${_t}/${_name}] 不存在, 跳过"; continue
            fi
            if _patch_one "${_t}" "${_n}" "${_name}" "${_DS_PATCH}"; then
                ok "  [${_n}/${_t}/${_name}] 已加 tolerations(DaemonSet 全节点)"
            else
                err "  [${_n}/${_t}/${_name}] patch 失败"; FAILED=1
            fi
        done
        ;;
    check)
        say "校验系统组件 master placement ..."
        for _w in "${_MASTER_WORKLOADS[@]}"; do
            IFS='|' read -r _t _n _name <<< "${_w}"
            _ex=0; _exists "${_t}" "${_n}" "${_name}" || _ex=$?
            if [ "${_ex}" -eq 2 ]; then
                err "  [${_n}/${_t}/${_name}] 存在性查询失败: ${_EXISTS_ERR:-未知错误}"; FAILED=1; continue
            fi
            if [ "${_ex}" -ne 0 ]; then
                say "  [${_n}/${_t}/${_name}] 不存在, 跳过"; continue
            fi
            if [ "${_t}" = "rs" ] && [ "${_name}" = "registry" ]; then
                _lp=0; _registry_is_local_path || _lp=$?
                if [ "${_lp}" -eq 2 ]; then
                    err "  [${_n}/${_t}/${_name}] 无法判定 registry 存储后端(PVC registry-pvc 读取失败)"; FAILED=1; continue
                elif [ "${_lp}" -eq 0 ]; then
                    # local-path: 必须有 tolerations(PV 可能在 master), 但**不能有** master selector。
                    _check_one "${_t}" "${_n}" "${_name}" 0 || FAILED=1
                    _sel_rc=0; _has_master_selector "${_t}" "${_n}" "${_name}" || _sel_rc=$?
                    if [ "${_sel_rc}" -eq 2 ]; then
                        err "  [${_n}/${_t}/${_name}] 读取 PodTemplate 失败, 无法确认 master nodeSelector"; FAILED=1
                    elif [ "${_sel_rc}" -eq 0 ]; then
                        err "  [${_n}/${_t}/${_name}] local-path registry 不应带 master nodeSelector(PV 亲和会冲突)"; FAILED=1
                    else
                        ok "  [${_n}/${_t}/${_name}] local-path registry 保持 PV 节点(无 master selector)"
                    fi
                    continue
                fi
            fi
            _check_one "${_t}" "${_n}" "${_name}" 1 || FAILED=1
        done
        for _w in "${_MASTER_DS[@]}"; do
            IFS='|' read -r _t _n _name <<< "${_w}"
            _check_one "${_t}" "${_n}" "${_name}" 0 || FAILED=1
        done
        ;;
    remove)
        say "移除系统组件 master nodeSelector(tolerations 保留) ..."
        for _w in "${_MASTER_WORKLOADS[@]}"; do
            IFS='|' read -r _t _n _name <<< "${_w}"
            _ex=0; _exists "${_t}" "${_n}" "${_name}" || _ex=$?
            if [ "${_ex}" -eq 2 ]; then
                err "  [${_n}/${_t}/${_name}] remove 查询失败, 未清理(可能残留 master selector): ${_EXISTS_ERR:-未知错误}"; FAILED=1; continue
            fi
            if [ "${_ex}" -ne 0 ]; then
                say "  [${_n}/${_t}/${_name}] 不存在, 跳过"; continue
            fi
            # ★ 2026-10-28: 只有确实带 master nodeSelector 才 patch —— 未应用过 placement
            #   时跳过(含 registry RS 的 Pod 删除), 避免回滚动作重启无关组件。
            _sel_rc=0
            _has_master_selector "${_t}" "${_n}" "${_name}" || _sel_rc=$?
            if [ "${_sel_rc}" -eq 2 ]; then
                err "  [${_n}/${_t}/${_name}] 读取 PodTemplate 失败, 无法确认 master nodeSelector"; FAILED=1; continue
            elif [ "${_sel_rc}" -eq 1 ]; then
                # ★ partial remove 重试(2026-10-28 CodeRabbit): 上一次 patch 已生效但删 Pod
                #   失败时, 模板已无 selector; 只看模板会跳过, 旧 Pod 仍以 master selector
                #   留在 master 上。只补删**确实仍带** selector 的 Pod —— 从未应用过
                #   placement 的 registry Pod 没有该 selector, 不会被白重启。
                if [ "${_t}" = "rs" ]; then
                    _pod_rc=0
                    _stale_pods="$(_pods_with_master_selector "${_n}" "k8s-app=registry")" || _pod_rc=$?
                    if [ "${_pod_rc}" -eq 2 ]; then
                        err "  [${_n}/${_t}/${_name}] 读取 Pod 失败, 无法确认是否有残留 registry Pod"; FAILED=1; continue
                    fi
                    _stale_seen=0
                    _deleted_stale=0
                    if [ "${_pod_rc}" -eq 0 ] && [ -n "${_stale_pods}" ]; then
                        _stale_seen=1
                        while IFS= read -r _p; do
                            [ -n "${_p}" ] || continue
                            if SSH "timeout 15 ${K} -n ${_n} delete pod ${_p} --wait=false >/dev/null 2>&1"; then
                                say "  [${_n}/${_t}/${_name}] 已删除残留 Pod ${_p}(仍带 master nodeSelector)"
                                _deleted_stale=1
                            else
                                err "  [${_n}/${_t}/${_name}] 删除残留 Pod ${_p} 失败, 仍使用旧调度模板"; FAILED=1
                            fi
                        done <<< "${_stale_pods}"
                        # partial-progress 重试也必须等待 replacement Ready, 否则回滚可能假成功
                        if [ "${_deleted_stale}" -eq 1 ] && ! _wait_registry_ready "${REGISTRY_PLACEMENT_READY_TIMEOUT:-180}"; then
                            err "  [${_n}/${_t}/${_name}] registry 未在 ${REGISTRY_PLACEMENT_READY_TIMEOUT:-180}s 内 Ready"; FAILED=1
                        fi
                    fi
                    [ "${_stale_seen}" -eq 0 ] && say "  [${_n}/${_t}/${_name}] 无 master nodeSelector, 跳过"
                    unset _stale_pods _pod_rc _stale_seen _deleted_stale
                else
                    say "  [${_n}/${_t}/${_name}] 无 master nodeSelector, 跳过"
                fi
                continue
            fi
            if _patch_one "${_t}" "${_n}" "${_name}" "${_UNPATCH}"; then
                ok "  [${_n}/${_t}/${_name}] 已移除 master nodeSelector"
                if [ "${_t}" = "rs" ]; then
                    if SSH "${K} -n ${_n} delete pod -l k8s-app=registry --wait=false >/dev/null 2>&1"; then
                        say "  [${_n}/${_t}/${_name}] 已删除旧 Pod, 由 ReplicaSet 按新模板重建"
                        if ! _wait_registry_ready "${REGISTRY_PLACEMENT_READY_TIMEOUT:-180}"; then
                            err "  [${_n}/${_t}/${_name}] registry 未在 ${REGISTRY_PLACEMENT_READY_TIMEOUT:-180}s 内 Ready"; FAILED=1
                        fi
                    else
                        err "  [${_n}/${_t}/${_name}] 删除旧 Pod 失败, registry Pod 仍使用旧调度模板"; FAILED=1
                    fi
                fi
            else
                err "  [${_n}/${_t}/${_name}] remove patch 失败"; FAILED=1
            fi
        done
        ;;
esac

if [ "${FAILED}" -ne 0 ]; then
    err "系统组件 placement ${ACTION} 存在失败项"
    exit 1
fi
ok "系统组件 placement ${ACTION} 完成"
