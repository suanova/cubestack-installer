#!/bin/bash
# ============================================================
# MODULE: verify_vm_support
# DESC: 端到端验证 CNAO/linuxBridge、nmstate handler、NNCP、共享 cnv-bridge NAD
# PHASE: addon
# DEFAULT: 0
# REPEAT: 1
# REQUIRES: vm_support cnao nmstate
# 说明:
#   · 以实际部署为门禁: CNAO/NMState 不存在且开关关 → skip。
#   · 只创建 dummy+linux-bridge 测试 NNCP, 不碰真实 uplink。
#   · OS 包(NetworkManager/KVM)只检查, 不安装。
# ============================================================
set -euo pipefail
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/../../lib-common.sh"
load_config
init_remote_kubectl || exit 1

if ! SSH "${K}" get networkaddonsconfig cluster >/dev/null 2>&1 \
   && ! SSH "${K}" get nmstate nmstate >/dev/null 2>&1 \
   && [ "${VM_SUPPORT_ENABLED:-false}" != "true" ]; then
    say "CNAO/nmstate 未部署且 VM_SUPPORT_ENABLED!=true, 跳过 verify_vm_support"
    exit 0
fi

mapfile -t HOSTS < <(VM_SUPPORT_ENABLED=true vm_hosts_resolve) || exit 1
[ "${#HOSTS[@]}" -gt 0 ] || { err "VM_HOSTS 未选出节点"; exit 1; }

k8s_node_name_for_ip() {
    SSH "${K}" get nodes -o wide --no-headers 2>/dev/null | awk -v ip="$1" '$6==ip{print $1; exit}'
}
NODE_NAMES=(); IPS=(); USERS=()
for h in "${HOSTS[@]}"; do
    ip="$(node_ip_by_hostname "${h}")"
    n="$(k8s_node_name_for_ip "${ip}")"
    [ -n "${n}" ] || { err "无法反查 ${h} 的 K8s node name"; exit 1; }
    NODE_NAMES+=("${n}"); IPS+=("${ip}"); USERS+=("$(ssh_user_for_ip "${ip}")")
done

cleanup() {
    SSH "${K}" delete nncp "nmstate-verify-$(printf '%s' "${NODE_NAMES[0]}" | tr '/.' '--')" --ignore-not-found=true >/dev/null 2>&1 || true
    SSH "${K}" delete nncp "nmstate-verify-cleanup" --ignore-not-found=true >/dev/null 2>&1 || true
}
trap cleanup EXIT

say "① CNAO linuxBridge / bridge-marker ..."
SSH "${K}" wait --for=condition=Available networkaddonsconfig/cluster --timeout=5m >/dev/null 2>&1 \
    || { err "NetworkAddonsConfig 未 Available"; exit 1; }
_bad="$(SSH "${K}" -n cluster-network-addons get pods --no-headers 2>/dev/null | awk '$3!="Running"{print $1}' | head -5)"
[ -z "${_bad}" ] || { err "CNAO 命名空间有非 Running Pod: ${_bad}"; exit 1; }
for i in "${!NODE_NAMES[@]}"; do
    ssh -i "${SSH_KEY}" -o BatchMode=yes ${SSH_OPTS} -o ConnectTimeout=8 "${USERS[$i]}@${IPS[$i]}" \
        'test -x /opt/cni/bin/cnv-bridge' </dev/null \
        || { err "${NODE_NAMES[$i]}: /opt/cni/bin/cnv-bridge 不存在"; exit 1; }
done
ok "CNAO Available, cnv-bridge 存在"

say "② nmstate handler / NNCP ..."
SSH "${K}" get nmstate nmstate >/dev/null 2>&1 || { err "NMState/nmstate 不存在"; exit 1; }
for i in "${!NODE_NAMES[@]}"; do
    n="${NODE_NAMES[$i]}"
    st="$(SSH "${K}" -n nmstate get pod -l name=nmstate-handler --field-selector spec.nodeName="${n}" --no-headers 2>/dev/null | awk '{print $3; exit}')"
    [ "${st}" = "Running" ] || { err "${n}: nmstate-handler 未 Running"; exit 1; }
    safe="$(printf '%s' "${n}" | tr '/.' '--')"
    SSH "${K}" wait --for=condition=Available nncp/"vm-host-${safe}" --timeout=5m >/dev/null 2>&1 \
        || { err "${n}: NNCP vm-host-${safe} 未 Available"; exit 1; }
done
ok "nmstate-handler Running, NNCP Available"

say "③ 节点 OS 前置(只检查, 不安装) ..."
for i in "${!NODE_NAMES[@]}"; do
    out="$(ssh -i "${SSH_KEY}" -o BatchMode=yes ${SSH_OPTS} -o ConnectTimeout=8 "${USERS[$i]}@${IPS[$i]}" \
        'bash -s' <<'REMOTE'
set -u
[ -e /dev/kvm ] && echo kvm=yes || echo kvm=no
systemctl is-active --quiet NetworkManager && echo nm=active || echo nm=inactive
if dpkg -l 2>/dev/null | awk '{print $2}' | grep -Eq '^(libvirt|qemu-kvm|qemu-system|qemu-utils|virtinst)'; then echo libvirt_qemu=present; else echo libvirt_qemu=absent; fi
command -v virsh >/dev/null 2>&1 && echo virsh=present || echo virsh=absent
REMOTE
)"
    printf '%s\n' "${out}" | grep -q '^kvm=yes$' || { err "${NODE_NAMES[$i]}: /dev/kvm 不存在"; exit 1; }
    printf '%s\n' "${out}" | grep -q '^nm=active$' || { err "${NODE_NAMES[$i]}: NetworkManager 未运行(OS 团队/手动包负责)"; exit 1; }
    if printf '%s\n' "${out}" | grep -qE '^libvirt_qemu=present$|^virsh=present$'; then
        err "${NODE_NAMES[$i]}: 检测到 libvirt/qemu; K8s 节点不应安装"
        exit 1
    fi
done
ok "KVM/NetworkManager 就绪, 无 libvirt/qemu"

say "④ KubeVirt 设备资源(如已安装) ..."
if SSH "${K}" -n kubevirt get kubevirt kubevirt >/dev/null 2>&1; then
    for n in "${NODE_NAMES[@]}"; do
        r="$(SSH "${K}" get node "${n}" -o json 2>/dev/null | python3 -c 'import sys,json; d=json.load(sys.stdin); print(d.get("status",{}).get("allocatable",{}).get("devices.kubevirt.io/kvm",""))' 2>/dev/null || true)"
        [ -n "${r}" ] && [ "${r}" != "0" ] || { err "${n}: devices.kubevirt.io/kvm 不可分配"; exit 1; }
    done
    ok "KubeVirt 设备资源可分配"
else
    warn "KubeVirt 未安装, 跳过设备资源检查(由 operator 团队负责)"
fi

say "⑤ 共享 cnv-bridge NAD ..."
SSH "${K} apply -f -" < "${REPO_ROOT}/deployments/cubestack-addon/vm-support/cnv-bridge-nad.yaml" >/dev/null
SSH "${K}" -n default get network-attachment-definitions cnv-bridge >/dev/null 2>&1 \
    || { err "cnv-bridge NAD 读取失败"; exit 1; }
ok "共享 cnv-bridge NAD 已创建"

say "⑥ 安全测试 NNCP(dummy + linux-bridge) ..."
FIRST="${NODE_NAMES[0]}"
SAFE_FIRST="$(printf '%s' "${FIRST}" | tr '/.' '--')"
TEST="nmstate-verify-${SAFE_FIRST}"
# 接口名必须 <=15 字符(Linux IFNAMSIZ 限制), 否则 nmstate/NetworkManager 拒绝创建。
SSH "${K} apply -f -" >/dev/null <<EOF
apiVersion: nmstate.io/v1
kind: NodeNetworkConfigurationPolicy
metadata:
  name: ${TEST}
spec:
  maxUnavailable: 1
  nodeSelector:
    kubernetes.io/hostname: ${FIRST}
  desiredState:
    interfaces:
    - name: nmverify-d0
      type: dummy
      state: up
    - name: nmverify-br0
      type: linux-bridge
      state: up
      bridge:
        options:
          stp:
            enabled: false
        port:
        - name: nmverify-d0
EOF
SSH "${K}" wait --for=condition=Available nncp/"${TEST}" --timeout=5m >/dev/null 2>&1 \
    || { err "测试 NNCP 未 Available"; exit 1; }

# 清理: 先删测试策略(避免与清理策略同接口冲突), 再 state absent
SSH "${K}" delete nncp "${TEST}" --ignore-not-found=true >/dev/null 2>&1 || true
SSH "${K} apply -f -" >/dev/null <<EOF
apiVersion: nmstate.io/v1
kind: NodeNetworkConfigurationPolicy
metadata:
  name: nmstate-verify-cleanup
spec:
  maxUnavailable: 1
  nodeSelector:
    kubernetes.io/hostname: ${FIRST}
  desiredState:
    interfaces:
    - name: nmverify-br0
      type: linux-bridge
      state: absent
    - name: nmverify-d0
      type: dummy
      state: absent
EOF
SSH "${K}" wait --for=condition=Available nncp/nmstate-verify-cleanup --timeout=90s >/dev/null 2>&1 || true
SSH "${K}" delete nncp nmstate-verify-cleanup --ignore-not-found=true >/dev/null 2>&1 || true
ok "测试 NNCP Available, 已清理"

ok "verify_vm_support 通过"
