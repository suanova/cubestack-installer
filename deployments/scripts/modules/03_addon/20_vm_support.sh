#!/bin/bash
# ============================================================
# MODULE: vm_support
# DESC: VM 宿主准备: OS 预检(只读) → vm-host label → 等 nmstate handler → NNCP → cni-static 就绪 label
# PHASE: addon
# DEFAULT: 0
# REPEAT: 0
# TOGGLE: VM_SUPPORT_ENABLED
# UNINSTALL: 1
# REQUIRES: cnao nmstate k8s_deploy
# 说明:
#   · 总开关模块: 只认 VM_SUPPORT_ENABLED; CNAO_ENABLED/NMSTATE_ENABLED 缺省跟随总开关,
#     显式 false 表示跳过对应模块(需外部已提供, 预检/等待阶段会校验)。
#   · OS 包(NetworkManager/KVM 模块)由 OS 团队/手动包负责; 本模块只预检, 不安装。
#   · 顺序: 预检 → vm-host label → 等 handler → 逐台 NNCP → cni-static 就绪 label。
#     vm-host 必须先于 handler(19_nmstate 的 NMState CR nodeSelector 依赖它);
#     cni-static 是 underlay 就绪标签, 只在 NNCP Available 后打, 避免节点无 br0 却被判为就绪。
#   · 失败回退: EXIT 钩子移除 NNCP 未 Available 节点的 vm-host/cni-static 标签; 卸载清理带任一标签的节点。
#   · 卸载只删 label; br0/NM 回滚用 vm-host-nncp.sh --rollback(显式操作)。
# ============================================================
set -euo pipefail
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/../../lib-common.sh"
load_config

if [ "${CUBESTACK_MODULE_ACTION:-install}" = "uninstall" ]; then
    init_remote_kubectl || exit 1
    # 并集: 部分失败节点可能只剩 cni-static(或只有 vm-host), 两种标签都要清理。
    mapfile -t _hosts < <({
        SSH "${K}" get nodes -l "${VM_HOST_LABEL_KEY}=${VM_HOST_LABEL_VALUE}" --no-headers 2>/dev/null | awk '{print $1}'
        SSH "${K}" get nodes -l "${VM_HOST_CNI_STATIC_LABEL_KEY}=${VM_HOST_CNI_STATIC_LABEL_VALUE}" --no-headers 2>/dev/null | awk '{print $1}'
    } | awk 'NF' | sort -u)
    for h in "${_hosts[@]:-}"; do
        [ -n "${h}" ] || continue
        SSH "${K}" label node "${h}" "${VM_HOST_LABEL_KEY}-" --overwrite >/dev/null 2>&1 || true
        SSH "${K}" label node "${h}" "${VM_HOST_CNI_STATIC_LABEL_KEY}-" --overwrite >/dev/null 2>&1 || true
    done
    warn "已移除 VM 宿主/static IPAM 能力 label; br0/NetworkManager 未回滚"
    warn "  需要时: bash tools/k8s/vm-host-nncp.sh --rollback --yes"
    exit 0
fi

[ "${VM_SUPPORT_ENABLED:-false}" = "true" ] || { say "VM_SUPPORT_ENABLED=false, 跳过 VM 宿主准备"; exit 0; }
if [ "${CNAO_ENABLED:-false}" != "true" ] || [ "${NMSTATE_ENABLED:-false}" != "true" ]; then
    warn "CNAO_ENABLED=${CNAO_ENABLED:-false} NMSTATE_ENABLED=${NMSTATE_ENABLED:-false}: 子模块被跳过, 假设 CNAO/nmstate 已由外部提供(预检/等待阶段会校验)"
fi

init_remote_kubectl || exit 1
if ! _hosts_out="$(vm_hosts_resolve)"; then exit 1; fi
HOSTS=()
if [ -n "${_hosts_out}" ]; then mapfile -t HOSTS <<< "${_hosts_out}"; fi
[ "${#HOSTS[@]}" -gt 0 ] || { err "VM_HOSTS 未选出任何节点"; exit 1; }

k8s_node_name_for_ip() {
    SSH "${K}" get nodes -o wide --no-headers 2>/dev/null | awk -v ip="$1" '$6==ip{print $1; exit}'
}

NODE_NAMES=()
for h in "${HOSTS[@]}"; do
    ip="$(node_ip_by_hostname "${h}")"
    n="$(k8s_node_name_for_ip "${ip}")"
    [ -n "${n}" ] || { err "无法从 InternalIP=${ip} 反查 K8s node name(${h})"; exit 1; }
    NODE_NAMES+=("${n}")
done
vm_host_nncp_names_validate "${NODE_NAMES[@]}" || exit 1

# NNCP 是否 Available(1s 快速探测; 用于 apply 后断言与失败回退判定)。
_nncp_available() {  # <node>
    local _nncp_name
    _nncp_name="$(vm_host_nncp_name "$1" "${VM_HOST_BRIDGE:-br0}")"
    SSH "${K}" wait --for=condition=Available nncp/"${_nncp_name}" --timeout=1s >/dev/null 2>&1
}

_VM_HOST_LABEL_APPLIED=0
cleanup_on_failure() {
    local _rc=$? _n
    [ "${_rc}" -eq 0 ] && return 0
    [ "${_VM_HOST_LABEL_APPLIED}" = "1" ] || return 0
    warn "vm_support 失败(rc=${_rc}), 回退未就绪节点的 VM 宿主标签 ..."
    if ! SSH "${K}" get nodes >/dev/null 2>&1; then
        warn "  集群不可达, 跳过标签回退(其余节点下次 --steps vm_support 重新收敛)"
        return 0
    fi
    for _n in "${NODE_NAMES[@]}"; do
        if _nncp_available "${_n}"; then
            # NNCP Available = 节点已有 br0 且健康检查通过; 保留已打标签(重跑失败不回退就绪节点)
            continue
        fi
        SSH "${K}" label node "${_n}" "${VM_HOST_LABEL_KEY}-" --overwrite >/dev/null 2>&1 || true
        SSH "${K}" label node "${_n}" "${VM_HOST_CNI_STATIC_LABEL_KEY}-" --overwrite >/dev/null 2>&1 || true
        warn "  ${_n}: NNCP 未 Available → 已移除 ${VM_HOST_LABEL_KEY}/${VM_HOST_CNI_STATIC_LABEL_KEY}"
    done
    return 0
}

say "[1/5] OS 预检(只读; OS 包由 OS 团队/手动包负责) ..."
bash "${SCRIPT_DIR}/tools/node/vm-host-preflight.sh" --check

# 预检通过后才开始改集群标签; 后续任何失败由 EXIT 钩子回退未就绪节点的标签。
trap cleanup_on_failure EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
_VM_HOST_LABEL_APPLIED=1
say "[2/5] 给 VM 宿主打 label(${VM_HOST_LABEL_KEY}=${VM_HOST_LABEL_VALUE}) ..."
for n in "${NODE_NAMES[@]}"; do
    SSH "${K}" label node "${n}" "${VM_HOST_LABEL_KEY}=${VM_HOST_LABEL_VALUE}" --overwrite </dev/null >/dev/null
    ok "  ${n} 已打标"
done

say "[3/5] 等待 nmstate-handler 在每台 VM 宿主 Running ..."
for n in "${NODE_NAMES[@]}"; do
    _st=""
    for _i in $(seq 1 60); do
        _st="$(SSH "${K}" -n nmstate get pod -l name=nmstate-handler --field-selector spec.nodeName="${n}" --no-headers 2>/dev/null | awk '{print $3; exit}')"
        [ "${_st}" = "Running" ] && break
        sleep 5
    done
    [ "${_st}" = "Running" ] || { err "nmstate-handler 在 ${n} 未 Ready; 检查 NetworkManager/nmstate 日志"; exit 1; }
    ok "  ${n}: handler Running"
done

say "[4/5] 逐台生成/应用 NNCP ..."
bash "${SCRIPT_DIR}/tools/k8s/vm-host-nncp.sh" --apply --nodes "$(IFS=,; echo "${NODE_NAMES[*]}")"
for n in "${NODE_NAMES[@]}"; do
    _nncp_available "${n}" || { err "${n}: NNCP 未 Available, 不标记为 VM 就绪宿主"; exit 1; }
done

say "[5/5] NNCP 已就绪, 打 underlay static IPAM 能力标签(${VM_HOST_CNI_STATIC_LABEL_KEY}=${VM_HOST_CNI_STATIC_LABEL_VALUE}) ..."
for n in "${NODE_NAMES[@]}"; do
    SSH "${K}" label node "${n}" "${VM_HOST_CNI_STATIC_LABEL_KEY}=${VM_HOST_CNI_STATIC_LABEL_VALUE}" --overwrite </dev/null >/dev/null
    ok "  ${n}: ${VM_HOST_CNI_STATIC_LABEL_KEY}=${VM_HOST_CNI_STATIC_LABEL_VALUE}"
done

if SSH "${K}" -n cubestack-system get deploy cubestack-ipam >/dev/null 2>&1; then
    say "检测到平台 IPAM 控制器: per-VM cnv-bridge NAD 由平台创建, installer 不覆盖"
fi

record_installed_component vm_support
ok "VM 宿主准备完成: ${HOSTS[*]}(node: ${NODE_NAMES[*]})"
