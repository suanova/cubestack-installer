#!/bin/bash
# ============================================================
# TOOL: cluster-teardown —— 优雅覆盖: 按安装登记"反序"卸载集群内已装组件
# 设计: docs/graceful-overwrite/design.md(方案 A: 模块自持卸载段)
#   · 候选 = 声明 `# UNINSTALL: 1` 的模块 ∪ 登记(ConfigMap cubestack-install-record)中的组件;
#   · 拆序 = 登记 seq 降序 → 未登记者按模块文件序反排插后 → ceph 强制压轴(安全不变量);
#   · 计划感知: 覆盖挂点 A/B 导出 CUBESTACK_TEARDOWN_PLAN_STEPS(本次执行计划 = RUN_STEPS);
#     计划**不含 ceph** 时跳过其卸载并响亮说明(保留 Ceph 集群/OSD 数据 —— 与覆盖预检
#     _RUN_CEPH 闸同源语义); 空 = 手工调用(无计划上下文) → 行为不变(全量拆除);
#   · 逐组件以 CUBESTACK_MODULE_ACTION=uninstall 调用其模块脚本(模块内存在性检查, 幂等);
#   · 失败/超时 → 告警不中止(后续 ceph 安全序与 kubeadm reset 兜底); 收尾汇总。
# 用法:
#   cluster-teardown.sh --list               # 只读: 打印登记表 + 计划拆序(--raw 输出 TSV 供测试)
#   cluster-teardown.sh --uninstall [--yes]  # 执行反序优雅卸载(--yes / CUBESTACK_ASSUME_YES=1 免确认)
#   cluster-teardown.sh --uninstall --confirm # 只展示登记表/拆序并做 [Y/n] 确认, 不执行卸载
#                                            # (rc 0=已确认, 3=用户取消; 供破坏性前置步骤先取确认)
#   · 交互确认回答 n → 退出码 3(调用方据此中止整个覆盖流程, 不再继续 Ceph 确认/部署);
#   · 非交互且未 --yes → 跳过卸载并醒目警告(节点旧集群 reset 前置会再次要求 --yes);
#   · 测试钩子: CUBESTACK_TEARDOWN_TEST_INVENTORY=<file> 以夹具 JSON 代替读集群(离线夹具用)。
# 数据源: cluster.conf (NODES 等) + 集群内 ConfigMap cubestack-install-record(kube-system)
# ============================================================
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib-common.sh
source "${SCRIPT_DIR}/../../lib-common.sh"
# shellcheck source=lib-module.sh
# ★ lib-common 被 source 时会以自身目录覆盖 SCRIPT_DIR, 故此处内联定位(与 deploy-cluster.sh 同款)
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/../../lib-module.sh"
load_config
discover_modules   # MODULE_KEY/MODULE_SCRIPT(文件序)供候选枚举

CM_NS="kube-system"
CM_NAME="cubestack-install-record"
COMPONENT_TIMEOUT="${TEARDOWN_COMPONENT_TIMEOUT:-600}"
# Ceph 卸载要等 Rook 擦 9 块 OSD 盘 + MDS/RGW 收尾, 600s 不够; 单独给 1800s 上界。
CEPH_TEARDOWN_TIMEOUT="${CEPH_TEARDOWN_TIMEOUT:-1800}"
CONFIRM_SLEEP="${TEARDOWN_CONFIRM_SLEEP:-30}"   # 0=跳过确认; 非 0=询问 [Y/n](变量名保留兼容, 不再等待)
TEST_INV="${CUBESTACK_TEARDOWN_TEST_INVENTORY:-}"

ACTION=""; ASSUME_YES="${CUBESTACK_ASSUME_YES:-0}"; RAW=0; CONFIRM_ONLY=0
while [ $# -gt 0 ]; do
    case "$1" in
        --list)      ACTION=list; shift ;;
        --uninstall) ACTION=uninstall; shift ;;
        --raw)       RAW=1; shift ;;
        --yes|-y)    ASSUME_YES=1; shift ;;
        --confirm)   CONFIRM_ONLY=1; shift ;;
        -h|--help)   sed -n '3,19p' "$0"; exit 0 ;;
        *) err "未知参数: $1(用法: $0 --list [--raw] | --uninstall [--yes] [--confirm])"; exit 1 ;;
    esac
done
[ -n "${ACTION}" ] || { err "用法: $0 --list [--raw] | --uninstall [--yes] [--confirm]"; exit 1; }
[ "${CONFIRM_ONLY}" = "1" ] && [ "${ACTION}" != "uninstall" ] \
    && { err "--confirm 只能与 --uninstall 一起使用"; exit 1; }

# ---------------- 读登记(读不到 → 空登记, 调用方走全量探测降级) ----------------
read_inventory() {
    if [ -n "${TEST_INV}" ]; then
        [ -f "${TEST_INV}" ] || { printf '{"schema":1,"components":[]}'; return 0; }
        cat "${TEST_INV}"; return 0
    fi
    init_remote_kubectl >/dev/null 2>&1 || { printf '{"schema":1,"components":[]}'; return 0; }
    local j
    j="$( (SSH "${K} -n ${CM_NS} get cm ${CM_NAME} -o json 2>/dev/null") || true)"
    if [ -z "${j}" ]; then printf '{"schema":1,"components":[]}'; return 0; fi
    printf '%s' "${j}" | python3 -c '
import json, sys
try:
    cm = json.load(sys.stdin)
    rec = json.loads((cm.get("data") or {}).get("record.json") or "{}")
    if not isinstance(rec.get("components"), list):
        rec = {"schema": 1, "components": []}
except Exception:
    rec = {"schema": 1, "components": []}
print(json.dumps(rec, ensure_ascii=False))
'
}

# ---------------- 拆序 ----------------
# 模块自声明别名 → 模块 key(兼容改名前的登记/旧命令; 如 nvidia_gpu_operator→nvidia_gpu)
_record_alias_pairs() {
    local _a
    for _a in "${!MODULE_ALIAS[@]}"; do
        printf '%s\t%s\n' "${_a}" "${MODULE_ALIAS[$_a]}"
    done
}

# <inventory_json_file> → stdout: <key>\t<record|probe>\t<模块相对路径>(按拆序)
compute_order() {   # <inventory_json_file>
    local invf="$1" _mf _af _i _un
    _mf="$(mktemp)"
    _af="$(mktemp)"
    for _i in "${!MODULE_KEY[@]}"; do
        _un="$(module_meta "${MODULES_DIR}/${MODULE_SCRIPT[$_i]}" UNINSTALL)"
        [ "${_un}" = "1" ] || continue
        printf '%s\t%s\n' "${MODULE_KEY[$_i]}" "${MODULE_SCRIPT[$_i]}" >> "${_mf}"
    done
    # 旧模块 key → 新 key(模块自声明别名): 存量集群登记里的旧名(如 nvidia_gpu_operator)
    # 必须能匹配到改名后的模块, 否则会掉进"探测降级"组、丢掉登记的首装序。
    _record_alias_pairs > "${_af}"
    python3 - "${_mf}" "${invf}" "${_af}" <<'PY'
import json, sys
mods = {}   # key -> script(插入序 = 模块文件序)
for line in open(sys.argv[1]):
    k, s = line.rstrip("\n").split("\t")
    mods[k] = s
try:
    rec = json.load(open(sys.argv[2]))
except Exception:
    rec = {}
aliases = {}
for line in open(sys.argv[3]):
    parts = line.rstrip("\n").split("\t")
    if len(parts) == 2:
        aliases[parts[0]] = parts[1]
comps = {}
for c in (rec.get("components") or []):
    if isinstance(c, dict) and c.get("key"):
        key = aliases.get(c["key"], c["key"])
        # 新旧键同时存在时保留 seq 较大者(同一组件, 取更完整的登记)
        if key not in comps or c.get("seq", 0) > comps[key].get("seq", 0):
            comps[key] = c
# 主序: 有登记 seq 的按 seq 降序; 次序: 其余 UNINSTALL 模块按文件序反排; ceph 强制压轴
recorded = [k for k in mods if k in comps and isinstance(comps[k].get("seq"), int)]
recorded.sort(key=lambda k: comps[k]["seq"], reverse=True)
rest = [k for k in mods if k not in recorded][::-1]
seq = recorded + rest
if "ceph" in seq:
    seq.remove("ceph")
    seq.append("ceph")
for k in seq:
    print("%s\t%s\t%s" % (k, "record" if k in recorded else "probe", mods[k]))
PY
    rm -f "${_mf}" "${_af}"
}

print_inventory() {   # <inventory_json_file>(全部登记组件; 含无卸载动作的 base 组件 — 仅信息)
    ALIAS_PAIRS="$(_record_alias_pairs)" python3 - "$1" <<'PY'
import json, os, sys
aliases = {}
for line in os.environ.get("ALIAS_PAIRS", "").splitlines():
    parts = line.split("\t")
    if len(parts) == 2:
        aliases[parts[0]] = parts[1]
try:
    rec = json.load(open(sys.argv[1]))
except Exception:
    rec = {}
comps = rec.get("components") or []
if not comps:
    print("  <登记为空: 无记录组件(存量集群将走全量探测降级路径)>")
for c in sorted(comps, key=lambda c: c.get("seq", 0)):
    key = aliases.get(c.get("key"), c.get("key"))
    print("  seq=%-3s %-24s 首装=%s  状态=%s" % (
        c.get("seq", "?"), key,
        c.get("firstInstalledAt", "?"), c.get("status", "?")))
PY
}

print_order() {   # <inventory_json_file>
    compute_order "$1" | awk -F'\t' '{printf "  %2d. %-24s [%s]\n", NR, $1, ($2=="record" ? "登记" : "探测降级")}'
}

# ---------------- 执行 ----------------
# 组件卸载后把登记里该组件标 uninstalled(审计 + 中断可续; 失败仅告警)
mark_uninstalled() {   # <key>
    [ -n "${TEST_INV}" ] && return 0
    [ -n "${K:-}" ] || return 0
    local key="$1" j new
    j="$( (SSH "${K} -n ${CM_NS} get cm ${CM_NAME} -o json 2>/dev/null") || true)"
    [ -n "${j}" ] || return 0
    new="$(printf '%s' "${j}" | KEY="${key}" ALIAS_PAIRS="$(_record_alias_pairs)" python3 -c '
import json, os, sys
key = os.environ["KEY"]
aliases = {}
for line in os.environ.get("ALIAS_PAIRS", "").splitlines():
    parts = line.split("\t")
    if len(parts) == 2:
        aliases[parts[0]] = parts[1]
cm = json.load(sys.stdin)
try:
    rec = json.loads((cm.get("data") or {}).get("record.json") or "{}")
except Exception:
    rec = {}
for c in (rec.get("components") or []):
    # 改名前的登记旧名也要能命中, 并顺手把登记键迁移到新名
    if isinstance(c, dict) and aliases.get(c.get("key"), c.get("key")) == key:
        c["key"] = key
        c["status"] = "uninstalled"
cm.setdefault("data", {})["record.json"] = json.dumps(rec, ensure_ascii=False)
print(json.dumps(cm))
')" || return 0
    printf '%s' "${new}" | SSH "${K} apply -f -" >/dev/null 2>&1 \
        || warn "  登记状态更新失败: ${key}(不影响卸载)"
}

# 外部 Ceph 覆盖前, 先卸载各节点 /var/lib/kubelet 下的 Ceph/RBD 挂载。
# 为什么(2026-11-05 实机): 旧集群的 RBD 卷被删/后端失效后, 节点上的 jbd2/rbdX
#   线程会进入不可中断 D 状态; 下次装包/对账的 fuser 必然超时, 只能重启节点。
#   外部 Ceph 模式下后端由外部集群提供、不会被本集群销毁 —— 删旧资源前先摘挂载,
#   即可安全复用, 不需要每次覆盖都重启节点。
# 只处理 /var/lib/kubelet 下的 CSI 挂载; 宿主机 /mnt/cephfs/models 是外部资源, 保留。
unmount_node_ceph_mounts() {
    local _key _ips _ip _u _left
    _key="${SSH_KEY_DIR:-${HOME}/.ssh}/${SSH_KEY_NAME:-cubestack_k8s}"
    # all_node_ips 输出是**单行空格分隔**(带尾随空格); read -a 按空白拆分, 单节点/多节点都正确。
    _ips=(); read -r -a _ips <<< "$(all_node_ips 2>/dev/null || true)"
    [ "${#_ips[@]}" -gt 0 ] || return 0
    say "  预清理节点 Ceph/RBD CSI 挂载(避免后端删除后 jbd2 D 状态)..."
    local _scan_unknown=0 _leftover=0 _rc=0
    for _ip in "${_ips[@]}"; do
        [ -n "${_ip}" ] || continue
        _u="$(ssh_user_for_ip "${_ip}")"
        _rc=0
        _left="$(timeout 60 ssh -n -i "${_key}" -o BatchMode=yes ${SSH_OPTS} -o ConnectTimeout=8 "${_u}@${_ip}" "
                for _m in \$(findmnt -Rrn -o TARGET,SOURCE,FSTYPE /var/lib/kubelet 2>/dev/null \
                    | awk '\$3 ~ /ceph/ || \$2 ~ /^\\/dev\\/rbd/ {print \$1}' | tac); do
                    timeout 10 sudo -n umount -l \"\${_m}\" 2>/dev/null || true
                done
                for _i in 1 2 3 4 5 6 7 8 9 10; do
                    findmnt -Rrn -o TARGET,SOURCE,FSTYPE /var/lib/kubelet 2>/dev/null \
                        | awk '\$3 ~ /ceph/ || \$2 ~ /^\\/dev\\/rbd/ {print \$1}' | grep -q . || break
                    sleep 1
                done
                findmnt -Rrn -o TARGET,SOURCE,FSTYPE /var/lib/kubelet 2>/dev/null \
                    | awk '\$3 ~ /ceph/ || \$2 ~ /^\\/dev\\/rbd/ {print \$1}' | head -5
            " 2>/dev/null)" || _rc=$?
        if [ "${_rc}" -ne 0 ]; then
            # SSH 失败/超时(255/124)时输出为空; 绝不能当成“无残留”放行。
            warn "  ${_ip}: 无法确认 Ceph/RBD 挂载状态(SSH rc=${_rc}: 超时/不可达) —— 不判定为无残留"
            _scan_unknown=1
        elif [ -n "${_left}" ]; then
            warn "  ${_ip}: 仍有 Ceph/RBD 挂载未卸净(后续 reset/重启兜底): $(printf '%s' "${_left}" | tr '\n' ' ')"
            _leftover=1
        else
            say "  ${_ip}: 无残留 Ceph/RBD CSI 挂载"
        fi
    done
    [ "${_scan_unknown}" -eq 0 ] && [ "${_leftover}" -eq 0 ]
}

run_component() {   # <key> <script_rel>  → 0=卸了; 1=失败/超时; 3=平台数据保护拒绝(致命)
    local key="$1" rel="$2"
    # ⚠ 不能与上一行合并成一条 local: bash 在**同一 local 语句**里按旧作用域求值 RHS,
    #   set -u 下 ${rel} 会报 "unbound variable"(2026-10-19 实机: 优雅卸载在第一个组件
    #   就中断, 后续 cephfs_mount 未卸载 → CephFS 挂载残留)。
    local mod="${MODULES_DIR}/${rel}"
    [ -f "${mod}" ] || { warn "  模块脚本缺失: ${mod}(跳过 ${key})"; return 1; }
    say "  ▶ 卸载 ${key}(${rel})"
    local _to="${COMPONENT_TIMEOUT}" _rc=0
    [ "${key}" = "ceph" ] && _to="${CEPH_TEARDOWN_TIMEOUT}"
    if CUBESTACK_MODULE_ACTION=uninstall timeout -k 15 "${_to}" bash "${mod}"; then
        ok "  ✔ ${key} 已卸载"
        mark_uninstalled "${key}"
        return 0
    else
        _rc=$?
    fi
    # 平台数据保护: 组件卸载因数据 PVC 拒绝(rc 3)时不得 warn-and-continue ——
    # 覆盖流程会继续 k8s reset / 7a 擦盘, 数据将不可恢复。
    if [ "${_rc}" -eq 3 ]; then
        err "  ✖ ${key} 卸载被平台数据保护拒绝(rc=3; 检测到平台数据 PVC 或无法确认) —— 中止覆盖, 未继续卸载"
        err "    升级请使用 deploy-cluster.sh --upgrade-operator; 确认要销毁数据请显式加: --destroy-platform-data"
        return 3
    fi
    warn "  ✖ ${key} 卸载失败/超时(${_to}s) —— 继续(后续 ceph 安全序与 k8s 覆盖兜底)"
    return 1
}

# ---------------- main ----------------
_invf="$(mktemp)"
trap 'rm -f "${_invf}"' EXIT
read_inventory > "${_invf}"

case "${ACTION}" in
    list)
        if [ "${RAW}" = "1" ]; then
            compute_order "${_invf}"
            exit 0
        fi
        say "==== 安装登记(ConfigMap ${CM_NAME} @ ${CM_NS}) ===="
        print_inventory "${_invf}"
        echo ""
        say "==== 计划拆序(反序优雅卸载; 仅列可调用组件) ===="
        print_order "${_invf}"
        ;;
    uninstall)
        _order="$(compute_order "${_invf}")"
        if [ -z "${_order}" ]; then
            say "无需卸载(登记为空且无可行卸载组件)"
            exit 0
        fi
        say "==== 优雅覆盖: 按安装顺序反序卸载已装组件(候选 $(printf '%s\n' "${_order}" | wc -l) 个) ===="
        print_inventory "${_invf}"
        echo ""
        print_order "${_invf}"
        # 登记了但无卸载动作的组件(如 base) → 明确告知(不算失败)
        _noact="$(python3 - "${_invf}" "${_order}" <<'PY'
import json, sys
try:
    rec = json.load(open(sys.argv[1]))
except Exception:
    rec = {}
in_order = set(l.split("\t")[0] for l in sys.argv[2].splitlines() if l.strip())
out = [c.get("key", "?") for c in (rec.get("components") or []) if c.get("key") not in in_order]
print(" ".join(out))
PY
)"
        [ -n "${_noact}" ] && say "  (登记中无卸载动作的组件, 随 K8s 覆盖消亡: ${_noact})"
        if [ -n "${TEST_INV}" ]; then
            warn "  测试钩子生效(CUBESTACK_TEARDOWN_TEST_INVENTORY): 仅打印, 不实际执行"
            exit 0
        fi
        # ★ 计划感知门(I1; 挂点 A/B 导出 CUBESTACK_TEARDOWN_PLAN_STEPS, 空 = 手工调用 → 行为不变):
        #   引擎拆除默认不看本次计划; 覆盖场景下计划不含 ceph 时必须跳过其销毁 —— 否则
        #   `--skip ceph`/`--with-k8s` 等计划会误删计划外 Ceph 数据(违背覆盖预检 _RUN_CEPH 语义)。
        if [ -n "${CUBESTACK_TEARDOWN_PLAN_STEPS:-}" ]; then
            _plan_ceph=0
            case " ${CUBESTACK_TEARDOWN_PLAN_STEPS//,/ } " in *" ceph "*) _plan_ceph=1 ;; esac
            # ★ 2026-11-20 回退安全: Ceph 条件不足回退 local-path 时, 本次运行 CEPH_MODE=none,
            #   即使 RUN_STEPS 里残留 ceph(显式 --steps)也不能销毁旧 Ceph 数据。
            if [ "${CEPH_MODE:-internal}" = "none" ]; then _plan_ceph=0; fi
            if [ "${_plan_ceph}" = "0" ]; then
                _order="$(printf '%s\n' "${_order}" | awk -F'\t' '$1 != "ceph"')"
                warn "本次计划不含 ceph → 跳过 Ceph 卸载(保留 Ceph 集群/OSD 数据; 与覆盖预检 _RUN_CEPH 语义一致)。如需销毁旧 Ceph: 把 ceph 纳入计划, 或手工 ceph-cleanup.sh --delete-cluster"
            fi
            # 计划外的其他组件: 仍优雅停机(资源随 K8s 覆盖消亡, 不会自动重装) —— 仅一行信息
            _plan_str=" ${CUBESTACK_TEARDOWN_PLAN_STEPS//,/ } "
            _notin=""
            while IFS=$'\t' read -r _pk _ps _pr; do
                [ -n "${_pk}" ] || continue
                case "${_plan_str}" in
                    *" ${_pk} "*) ;;
                    *) _notin="${_notin:+${_notin} }${_pk}" ;;
                esac
            done <<< "${_order}"
            [ -n "${_notin}" ] && say "  (以下组件非本次计划内: 优雅停机后其资源随 K8s 覆盖消亡, 不会自动重装: ${_notin})"
        fi
        if [ "${ASSUME_YES}" != "1" ]; then
            if [ -t 0 ]; then
                say "将逐个调用以上组件的卸载逻辑(存在性检查→优雅停→卸载)。请确认后继续"
                # TEARDOWN_CONFIRM_SLEEP 变量保留兼容: 0=跳过确认, 非 0(默认)=询问 [Y/n]
                if [ "${CONFIRM_SLEEP}" -gt 0 ] 2>/dev/null; then
                    confirm_yes_no "确认立即开始优雅卸载?" 1 \
                        || { err "已取消优雅卸载 → 中止覆盖流程"; exit 3; }   # 3=用户取消(调用方据此整体中止)
                fi
                if [ "${CONFIRM_ONLY}" = "1" ]; then
                    say "--confirm: 已确认, 未执行任何卸载"
                    exit 0
                fi
                printf "  %s\n" "开始卸载..."
            else
                warn "非交互且未 --yes: 跳过优雅卸载(继续覆盖流程; 节点旧集群 reset 前置会再次要求 --yes)"
                exit 0
            fi
        fi
        if [ "${CONFIRM_ONLY}" = "1" ]; then
            say "--confirm: 无需交互确认(--yes), 未执行任何卸载"
            exit 0
        fi
        init_remote_kubectl || { err "集群不可达(SSH 初始化失败), 无法执行卸载"; exit 1; }
        SSH "${K} get ns ${CM_NS} >/dev/null 2>&1" || { err "集群不可达(远端 kubectl 探测失败), 无法执行卸载"; exit 1; }
        # ★ 外部 Ceph(2026-11-05): **必须在任何组件卸载之前**先摘节点 CSI 挂载 ——
        #   ceph_csi 的 uninstall 会删除外部 CephCluster/接入声明; 删除后再摘挂载可能
        #   触发 jbd2/rbd D 状态(本清理要防的正是这个顺序)。内部 Ceph 的同类清理在
        #   ceph 模块/cubestack-offline reset 前置里做。
        # ⚠ CEPH_MODE 只是触发条件之一: 回退运行会把本次 CEPH_MODE 置 none, 但 ceph_csi
        #   卸载仍会删除存活的 CephCluster/cephconnection/clientprofile 等外部接入对象。
        #   因此只要这些对象仍存在, 同样必须先摘挂载(保持 CEPH_MODE=external 原触发)。
        _need_detach=0
        [ "${CEPH_MODE:-internal}" = "external" ] && _need_detach=1
        if [ "${_need_detach}" = "0" ]; then
            _live_ext="$( (SSH "${K}" -n "${CEPH_NAMESPACE}" get cephcluster rook-ceph-external -o name 2>/dev/null) || true )"
            [ -n "${_live_ext}" ] || _live_ext="$( (SSH "${K}" -n "${CEPH_NAMESPACE}" get cephconnection ceph-connection -o name 2>/dev/null) || true )"
            [ -n "${_live_ext}" ] && _need_detach=1
        fi
        if [ "${_need_detach}" = "1" ]; then
            unmount_node_ceph_mounts \
                || warn "  (有节点未能确认/卸净 Ceph/RBD 挂载; 后续 reset/重启兜底)"
        fi
        unset _need_detach _live_ext
        _n_ok=0; _n_fail=0
        while IFS=$'\t' read -r _key _src _rel; do
            [ -n "${_key}" ] || continue
            # ⚠ 必须 </dev/null: run_component 内部的 ssh/helm 会读 stdin, 否则吞掉
            #   这里的 here-string, 循环只执行第一个组件(2026-10-19 实机: 只卸了
            #   第一个组件, cephfs_mount 等全部被静默跳过)。
            _comp_rc=0
            run_component "${_key}" "${_rel}" </dev/null || _comp_rc=$?
            if [ "${_comp_rc}" -eq 0 ]; then
                _n_ok=$((_n_ok + 1))
            elif [ "${_comp_rc}" -eq 3 ]; then
                # 平台数据保护: 立即中止整个优雅卸载(调用方据此终止覆盖安装)。
                err "优雅卸载被平台数据保护中止(组件 ${_key}); 未继续卸载后续组件"
                exit 3
            else
                _n_fail=$((_n_fail + 1))
            fi
        done <<< "${_order}"
        unset _comp_rc
        echo ""
        say "优雅卸载完成: 成功 ${_n_ok} 个, 失败/跳过 ${_n_fail} 个"
        if [ "${_n_fail}" -gt 0 ]; then
            warn "有组件未完全卸净 —— 后续 ceph 安全序(⓪ 泛化扫描)与 kubeadm reset 将兜底"
        fi
        exit 0
        ;;
esac
