#!/bin/bash
# ============================================================
# MODULE: verify_amd_gpu
# DESC: 端到端验证 AMD GPU Operator: 组件就绪 + DeviceConfig Ready + GPU 资源可调度 +
#       真卡时跑 rocm-terminal 样例(rocminfo/amd-smi)确认 GPU 真正可用; 无卡走组件级边界。
# PHASE: addon
# DEFAULT: 0
# REPEAT: 1
# REQUIRES: amd_gpu k8s_registry
# 说明:
#   · 有卡判据 = PCI vendor 0x1002 + class 0x03xxxx 或 /dev/kfd(sysfs, 不依赖 rocm-smi);
#     有卡但 amd.com/gpu allocatable 为空 ⇒ 硬失败; 无卡 ⇒ 组件级通过 + 醒目边界提示(exit 0),
#     不把"没验卡"伪装成"已验卡"。
#   · DeviceConfig 在无卡集群上的 Ready=False/NoMatchingNodes 是预期状态, 视为组件级通过。
#   · rocm-terminal 样例镜像由 16_amd_gpu 模块一并推入集群 registry(离线可用);
#     未就绪时该步明确跳过(不误报)。
#   · 默认(AMD_GPU_OPERATOR_MASTER_PLACEMENT=true)校验非 DaemonSet Pod 实际落点均在 master;
#     DaemonSet 组件(device plugin / labeller / exporter / NFD worker)不受此约束。
# 用法:   sudo ./deploy-cluster.sh --steps verify_amd_gpu
# ============================================================
set -euo pipefail

# shellcheck source=lib-common.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/../../lib-common.sh"
load_config

init_remote_kubectl || exit 1

NS="${AMD_GPU_OPERATOR_NAMESPACE:-amd-operator}"
# ★ 默认命名空间变更兼容(CodeRabbit Major 2026-12-22): 已登记存量安装在旧默认
#   kube-amd-gpu 时, 解析其实际 release 命名空间再验证(避免误报未部署直接跳过)。
#   component_is_recorded 返回 2(读取登记失败)必须中止, 不能当"未登记"跳过验证。
_amd_rec_rc=0
component_is_recorded amd_gpu amd_gpu_operator || _amd_rec_rc=$?
case "${_amd_rec_rc}" in
    0)
        _cfg_ns="${NS}"
        NS="$(resolve_helm_release_namespace "${AMD_GPU_OPERATOR_RELEASE:-amd-gpu-operator}" "${_cfg_ns}" "kube-amd-gpu")"
        if [ "${NS}" != "${_cfg_ns}" ]; then
            say "  检测到存量 amd_gpu release 位于命名空间 ${NS}(配置值 ${_cfg_ns}) → 使用现有命名空间验证"
        fi
        ;;
    1)
        ;;
    *)
        err "  读取安装登记(cubestack-install-record)失败(rc=${_amd_rec_rc}) → 中止验证(无法判断存量 amd_gpu 命名空间)"
        err "  → 检查集群/SSH 连通性后重试"
        exit 1
        ;;
esac
REG_BASE="${REGISTRY_DOMAIN:-${REGISTRY_IP}}:${REGISTRY_PORT:-5000}"
# 直连端点(NodePort 模式下端口是 REGISTRY_NODEPORT 而非 5000; 部署机预检必须走直连端点)
REG_DIRECT="${REGISTRY_DIRECT:-${REGISTRY_IP:-$(first_master_ip)}:${REGISTRY_PORT:-5000}}"
ROCM_TERM_TAG="${AMD_GPU_ROCM_TERMINAL_TAG:-6.4}"
SAMPLE_INSPECT_REF=""
if [ "${ONLINE_DEPLOY_AMD_GPU_OPERATOR:-false}" = "true" ]; then
    if [ -n "${AMD_GPU_OPERATOR_ONLINE_IMAGE_BASE:-}" ]; then
        SAMPLE_REF="${AMD_GPU_OPERATOR_ONLINE_IMAGE_BASE%/}/docker.io/rocm/rocm-terminal:${ROCM_TERM_TAG}"
    else
        SAMPLE_REF="docker.io/rocm/rocm-terminal:${ROCM_TERM_TAG}"
    fi
    SAMPLE_INSPECT_REF="${SAMPLE_REF}"
else
    SAMPLE_REF="${REG_BASE}/mirrors/docker.io/rocm/rocm-terminal:${ROCM_TERM_TAG}"
    SAMPLE_INSPECT_REF="${REG_DIRECT}/mirrors/docker.io/rocm/rocm-terminal:${ROCM_TERM_TAG}"
fi
POD="amd-rocm-vectoradd-$$"
SAMPLE_NS="verify-amd-gpu-$$"
# 与 16_amd_gpu.sh 共用 bool_normalize 口径(空白/大小写不敏感; 非法值直接中止, 不静默跳过校验)
_MP_MODE=""
if ! _MP_MODE="$(bool_normalize "${AMD_GPU_OPERATOR_MASTER_PLACEMENT:-true}")"; then
    err "AMD_GPU_OPERATOR_MASTER_PLACEMENT 值非法: ${AMD_GPU_OPERATOR_MASTER_PLACEMENT:-}(仅支持 true|false/1|0/yes|no/on|off)"
    exit 1
fi

# 输出带 control-plane/master 角色标签的 master 节点名(空白分隔); 输入(stdin)=nodes JSON。
_amd_master_nodes() {
    python3 -c '
import json, sys
try:
    items = json.load(sys.stdin).get("items", [])
except Exception:
    sys.exit(2)
names = []
for n in items:
    md = n.get("metadata") or {}
    labels = md.get("labels") or {}
    if "node-role.kubernetes.io/control-plane" in labels or "node-role.kubernetes.io/master" in labels:
        name = md.get("name")
        if name:
            names.append(name)
print(" ".join(names))
'
}

# 输出未调度到 master 的活跃非 DaemonSet Pod(<pod>@<node>, 每行一个)。
# 输入(stdin)=pods JSON; 参数 $1=master 节点名(空白分隔)。忽略 DaemonSet-owned Pod、
# 已完成 Job Pod 与终止中的 Pod(升级/清理过程中的旧副本)。解析失败返回非 0。
_amd_non_ds_off_master() {
    python3 -c '
import json, sys
masters = set(sys.argv[1].split())
try:
    items = json.load(sys.stdin).get("items", [])
except Exception:
    sys.exit(2)
off = []
for p in items:
    md = p.get("metadata") or {}
    if md.get("deletionTimestamp"):
        continue
    if (p.get("status") or {}).get("phase") in ("Succeeded", "Failed"):
        continue
    if any(o.get("kind") == "DaemonSet" for o in (md.get("ownerReferences") or [])):
        continue
    node = (p.get("spec") or {}).get("nodeName") or ""
    if node not in masters:
        off.append("%s@%s" % (md.get("name", "?"), node or "<unscheduled>"))
print("\n".join(off))
' "$1"
}

# 组件未装 → 跳过(仅当查询成功且确认命名空间不存在时 exit 0; SSH/API 失败必须报错)
if ! _ns_out="$(SSH "${K} get ns ${NS} --ignore-not-found -o name 2>/dev/null")"; then
    err "无法查询命名空间 ${NS}(SSH/Kubernetes API 不可达), 无法验证 AMD GPU Operator"
    exit 1
fi
if [ -z "${_ns_out}" ]; then
    say "未发现 ${NS} 命名空间(AMD GPU Operator 未部署), 跳过"
    exit 0
fi
unset _ns_out

FAIL=0
NO_MATCH=0

# ① 全部 Pod Running/Completed, 且 Running 的 Pod 容器必须全部 Ready(0/1 Running 不算就绪)
say "[1/4] 检查 ${NS} 全部 Pod 状态 ..."
_bad="$( (SSH "${K} -n ${NS} get pods --no-headers 2>/dev/null") || true )"$'\n'
_bad="$(printf '%s' "${_bad}" | awk 'NF>=3 {
    split($2, ready, "/")
    if ($3 == "Running" && (ready[1] + 0) < (ready[2] + 0)) print "    " $1 " " $2 " " $3
    else if ($3 != "Running" && $3 != "Completed") print "    " $1 " " $3
}')"
if [ -n "${_bad}" ]; then
    err "  存在非 Running/Completed 的 Pod:"; printf '%s\n' "${_bad}"
    FAIL=1
else
    _cnt="$( (SSH "${K} -n ${NS} get pods --no-headers 2>/dev/null") || true )"$'\n'
    _cnt="$(printf '%s' "${_cnt}" | sed '/^$/d' | wc -l | tr -d ' ')"
    ok "  全部 Pod Running/Completed(共 ${_cnt} 个)"
fi

# ①b 非 DaemonSet Pod 应位于 master(与安装端 AMD_GPU_OPERATOR_MASTER_PLACEMENT 默认一致)
if [ "${_MP_MODE}" = "true" ]; then
    _nodes_json="$( (SSH "${K} get nodes -o json 2>/dev/null") || true )"
    _masters=""
    _masters_rc=0
    if [ -n "${_nodes_json}" ]; then
        _masters="$(printf '%s' "${_nodes_json}" | _amd_master_nodes 2>/dev/null)" || _masters_rc=$?
    fi
    if [ -z "${_nodes_json}" ] || [ "${_masters_rc}" -ne 0 ]; then
        err "  获取/解析节点列表失败 → 无法校验非 DaemonSet Pod 调度位置"
        FAIL=1
    elif [ -z "${_masters}" ]; then
        warn "  未找到带 control-plane/master 标签的节点 → 跳过非 DaemonSet Pod 调度位置校验"
    else
        _pods_json="$( (SSH "${K} -n ${NS} get pods -o json 2>/dev/null") || true )"
        _off_rc=0
        _off="$(printf '%s' "${_pods_json}" | _amd_non_ds_off_master "${_masters}" 2>/dev/null)" || _off_rc=$?
        if [ "${_off_rc}" -ne 0 ]; then
            err "  非 DaemonSet Pod 调度位置校验失败(读取/解析 Pod 列表失败)"
            FAIL=1
        elif [ -n "${_off}" ]; then
            err "  以下非 DaemonSet Pod 未位于 master(期望非 DaemonSet 组件均调度到 master):"
            printf '%s\n' "${_off}" | sed 's/^/    /'
            err "    排查: kubectl -n ${NS} get pods -o wide; 核对 master 标签/污点与 deployment affinity/toleration;"
            err "    或确认是否显式设置了 AMD_GPU_OPERATOR_MASTER_PLACEMENT=false"
            FAIL=1
        else
            ok "  非 DaemonSet Pod 均位于 master 节点"
        fi
    fi
else
    say "  AMD_GPU_OPERATOR_MASTER_PLACEMENT=false: 跳过非 DaemonSet Pod master 调度位置校验"
fi

# ② DeviceConfig 状态(Ready=True 或 无卡 NoMatchingNodes 都算预期)
say "[2/4] 检查 DeviceConfig 状态 ..."
_dc_name="default"
_dc_json="$( (SSH "${K} -n ${NS} get deviceconfig ${_dc_name} -o json 2>/dev/null") || true )"
if [ -z "${_dc_json}" ]; then
    err "  未找到 DeviceConfig ${_dc_name}(ns=${NS})"
    FAIL=1
else
    _dc_info="$(printf '%s' "${_dc_json}" | python3 -c '
import json, sys
try:
    d = json.load(sys.stdin)
except Exception:
    print("unknown|none|"); sys.exit(0)
ready = None; err = None
for c in (d.get("status", {}) or {}).get("conditions", []) or []:
    if c.get("type") == "Ready":
        ready = c
    elif c.get("type") == "Error":
        err = c
if ready is None:
    print("unknown|none|" + (str(err.get("message", "")) if err else ""))
else:
    print(str(ready.get("status", "")) + "|" + str(ready.get("reason", "")) + "|" +
          (str(err.get("message", "")) if err and str(err.get("status", "")) == "True" else ""))
')"
    IFS='|' read -r _dc_status _dc_reason _dc_errmsg <<< "${_dc_info}"
    if [ "${_dc_status}" = "True" ]; then
        ok "  DeviceConfig ${_dc_name}: Ready"
    elif [ "${_dc_reason}" = "NoMatchingNodes" ]; then
        NO_MATCH=1
        say "  DeviceConfig ${_dc_name}: NoMatchingNodes(无匹配节点, 无卡集群预期)"
    else
        err "  DeviceConfig ${_dc_name} 状态 ${_dc_status:-未知}/${_dc_reason:-未知}(期望 Ready)"
        [ -n "${_dc_errmsg}" ] && err "    operator Error: ${_dc_errmsg}"
        FAIL=1
    fi
fi

# ③ 有卡判据(sysfs PCI vendor 0x1002 + display class, 或 /dev/kfd)
say "[3/4] 探测 AMD 硬件 ..."
GPU_HOSTS=()
GPU_UNKNOWN=0
for _line in "${NODES[@]:-}"; do
    [ -z "${_line}" ] && continue
    node_parse "${_line}"
    [ -n "${NODE_IP:-}" ] || continue
    _n="$(node_amd_gpu_pci_count "${NODE_IP}")"
    if [ "${_n}" = "unknown" ]; then
        GPU_UNKNOWN=$((GPU_UNKNOWN+1))
        warn "  节点 ${NODE_HOSTNAME}(${NODE_IP}) AMD 探测不可用(SSH/权限?)"
    elif [ "${_n}" -gt 0 ] 2>/dev/null; then
        GPU_HOSTS+=("${NODE_HOSTNAME}")
    fi
done

if [ "${#GPU_HOSTS[@]}" -eq 0 ]; then
    if [ "${FAIL}" = "1" ]; then
        exit 1
    fi
    if [ "${GPU_UNKNOWN}" -gt 0 ]; then
        err "AMD 探测不可用: ${GPU_UNKNOWN} 个节点无法确认是否有卡, 不能判定为'无卡集群'"
        err "  → 检查 SSH/权限(或 NODES 配置)后重跑 verify_amd_gpu; 本次未验证"
        exit 1
    fi
    echo "---------------------------------------------"
    ok "验证通过(组件级): 无 AMD 卡集群 —— operator/NFD/device-plugin 组件就绪"
    [ "${NO_MATCH}" = "1" ] && say "  DeviceConfig NoMatchingNodes: 无卡集群预期状态"
    warn "  ⚠ 边界: 本集群无 AMD 硬件, **未验证**驱动加载/容器 GPU 注入/真实算力;"
    warn "     真卡环境请重跑本模块(端到端 rocminfo/amd-smi) 或插入卡后按文档复查"
    exit 0
fi
ok "  检测到有卡节点: ${GPU_HOSTS[*]}"

# ④ 真卡端到端: NFD 标签 + allocatable + rocm-terminal
say "[4/4] 真卡端到端验证(NFD 标签 + allocatable + rocm-terminal) ..."

_labeled=0
for _i in $(seq 1 36); do
    _labeled="$( (SSH "${K} get nodes -l feature.node.kubernetes.io/amd-gpu=true -o name 2>/dev/null | head -1") || true )"
    [ -n "${_labeled}" ] && break
    sleep 5
done
if [ -n "${_labeled}" ]; then
    ok "  有卡节点已打上 feature.node.kubernetes.io/amd-gpu=true 标签(${_labeled})"
else
    err "  有卡节点缺少 NFD amd-gpu 标签(DeviceConfig 无法匹配节点)"
    err "    排查: kubectl -n ${NS} get pods,ds; kubectl get nodefeaturerules; kubectl get node -oyaml | grep amd-gpu"
    FAIL=1
fi

_gpu_alloc() {
    (SSH "${K} get nodes -o json 2>/dev/null || true") | python3 -c 'import json,sys
try:
    d=json.load(sys.stdin)
    for n in d["items"]:
        g=n["status"]["allocatable"].get("amd.com/gpu")
        try:
            cnt=int(str(g).strip())
        except Exception:
            cnt=0
        if cnt > 0: print(n["metadata"]["name"], cnt)
except Exception: pass'
}
ALLOC=""
for _i in $(seq 1 60); do
    ALLOC="$(_gpu_alloc)"
    [ -n "${ALLOC}" ] && break
    sleep 5
done
unset -f _gpu_alloc
if [ -n "${ALLOC}" ]; then
    ok "  amd.com/gpu allocatable:"; echo "${ALLOC}" | sed 's/^/    /'
else
    err "  有卡节点存在, 但 amd.com/gpu allocatable 为空(驱动/设备插件未生效)"
    err "    排查: kubectl -n ${NS} get pods,ds / kubectl -n ${NS} describe deviceconfig ${_dc_name:-default}"
    _unhealthy_nodes="$( (SSH "${K}" get nodes -o json 2>/dev/null || true) | python3 -c 'import json,sys
try:
    d=json.load(sys.stdin)
    for n in d["items"]:
        st={k:v for k,v in n["metadata"].get("labels",{}).items() if k.startswith("metricsexporter.amd.com.gpu.") and k.endswith(".state") and v!="healthy"}
        if st: print(n["metadata"]["name"], sorted(set(st.values())))
except Exception: pass' 2>/dev/null || true )"
    if [ -n "${_unhealthy_nodes}" ]; then
        err "    发现 exporter 健康标记非 healthy: ${_unhealthy_nodes}"
        err "      (Radeon 卡 GECC 未启用时 GPU_ECC_UNCORRECT_UMC 假计数会触发; 重跑 --steps amd_gpu 可自动下发 amd-exporter-health-config 放宽阈值)"
    fi
    FAIL=1
fi

if [ "${FAIL}" = "1" ]; then
    err "前置检查未过, 跳过 rocm-terminal 样例"
    exit 1
fi

# 样例镜像预检(离线/在线 Harbor 前缀可查; 在线直连 docker.io 不做本地预检)
if [ "${ONLINE_DEPLOY_AMD_GPU_OPERATOR:-false}" != "true" ] \
   || [ -n "${AMD_GPU_OPERATOR_ONLINE_IMAGE_BASE:-}" ]; then
    if ! command -v skopeo >/dev/null 2>&1; then
        warn "  本机无 skopeo, 跳过样例镜像预检(直接尝试拉取; 失败会以 Pod 结果裁决)"
    elif ! skopeo inspect --tls-verify=false --no-creds "docker://${SAMPLE_INSPECT_REF:-${SAMPLE_REF}}" >/dev/null 2>&1; then
        warn "  验证样例镜像未就绪(跳过端到端样例): ${SAMPLE_INSPECT_REF:-${SAMPLE_REF}}"
        if [ "${ONLINE_DEPLOY_AMD_GPU_OPERATOR:-false}" = "true" ]; then
            warn "    在线模式: 确认 Harbor 前缀 ${AMD_GPU_OPERATOR_ONLINE_IMAGE_BASE} 已同步该镜像"
        else
            warn "    离线模式: 把 rocm-terminal tar 放入版本树 offline-files/amd-gpu-operator/"
        fi
        ok "验证通过(组件 + allocatable): rocm-terminal 样例镜像缺失, 未跑真实算力样例"
        exit 0
    fi
fi

say "  运行 rocm-terminal 样例(镜像 ${SAMPLE_REF})..."
# 验证样例使用独立命名空间(verify-amd-gpu-$$), 失败也清理(trap)。
cleanup() { SSH "${K}" delete ns "${SAMPLE_NS}" --ignore-not-found --wait=false >/dev/null 2>&1 || true; }
if ! SSH "${K}" create namespace "${SAMPLE_NS}" >/dev/null 2>&1; then
    err "  无法创建验证命名空间 ${SAMPLE_NS}"; exit 1
fi
trap cleanup EXIT
if ! cat <<EOF | SSH "${K}" apply -f - >/dev/null 2>&1
apiVersion: v1
kind: Pod
metadata:
  name: ${POD}
  namespace: ${SAMPLE_NS}
spec:
  restartPolicy: Never
  containers:
  - name: rocm-terminal
    image: "${SAMPLE_REF}"
    imagePullPolicy: IfNotPresent
    securityContext:
      runAsUser: 0
    command: ["/bin/bash", "-lc"]
    args:
    - "rm -f /tmp/gpu_ok; if command -v rocminfo >/dev/null 2>&1; then rocminfo >/tmp/rocminfo.out 2>/dev/null || true; grep -qE 'Device Type:[[:space:]]*GPU' /tmp/rocminfo.out && grep -qE 'Name:[[:space:]]*gfx' /tmp/rocminfo.out && touch /tmp/gpu_ok; fi; if [ ! -f /tmp/gpu_ok ] && command -v amd-smi >/dev/null 2>&1; then if amd-smi list >/tmp/amdsmi.out 2>/dev/null && [ -s /tmp/amdsmi.out ] && ! grep -qiE 'no (amd )?(gpu|devices?)|not found' /tmp/amdsmi.out; then touch /tmp/gpu_ok; fi; fi; if [ ! -f /tmp/gpu_ok ]; then echo 'ROCm GPU check failed'; exit 1; fi; grep -m1 -E 'Name:[[:space:]]*gfx' /tmp/rocminfo.out 2>/dev/null || grep -m1 -iE '(gpu|bdf)' /tmp/amdsmi.out 2>/dev/null || true; echo 'ROCm available: True'; echo DONE"
    resources:
      limits:
        amd.com/gpu: 1
EOF
then
    err "  rocm-terminal Pod 创建失败(集群不可达?)"; exit 1
fi

_phase=""
for _i in $(seq 1 180); do   # ≤15min: 首次拉取 ~1.1GB 镜像
    _phase="$( (SSH "${K} -n ${SAMPLE_NS} get pod ${POD} -o jsonpath='{.status.phase}' 2>/dev/null") || true )"
    case "${_phase}" in Succeeded|Failed) break ;; esac
    sleep 5
done
_logs="$( (SSH "${K} -n ${SAMPLE_NS} logs ${POD} 2>/dev/null") || true )"
if [ "${_phase}" = "Succeeded" ] \
   && [[ "${_logs}" == *"ROCm available: True"* ]] \
   && [[ "${_logs}" == *"DONE"* ]]; then
    ok "  rocm-terminal: ROCm available: True(GPU 设备可见 / ROCm 发现通过)"
else
    err "  rocm-terminal 未通过(phase=${_phase:-未知}); 容器日志尾部:"
    printf '%s\n' "${_logs}" | tail -8 | sed 's/^/    /'
    (SSH "${K} -n ${SAMPLE_NS} describe pod ${POD} 2>/dev/null || true") | grep -A3 "Events:" | sed 's/^/    /' || true
    exit 1
fi

echo "---------------------------------------------"
ok "AMD GPU 端到端验证通过(组件 + DeviceConfig + NFD 标签 + allocatable + rocm-terminal 设备发现)"
