#!/bin/bash
# ============================================================
# MODULE: verify_vm_support
# DESC: 端到端验证 CNAO/linuxBridge、nmstate handler、NNCP、共享 cnv-bridge NAD
# PHASE: addon
# DEFAULT: 0
# REPEAT: 1
# REQUIRES: vm_support cnao nmstate
# 说明:
#   · 完整 VM 支持端到端验证以总开关 VM_SUPPORT_ENABLED 为门禁: 总开关关 → skip
#     (单独启用 CNAO_ENABLED/NMSTATE_ENABLED 不含 vm_support 的 label/NNCP, 无法完整验证)。
#   · 只创建 dummy+linux-bridge 测试 NNCP, 不碰真实 uplink。
#   · 检查节点标签契约(§11): vm-host 与 cni-static 均与 VM_HOSTS 完全一致。
#   · OS 包(NetworkManager/KVM)只检查, 不安装。
# ============================================================
set -euo pipefail
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/../../lib-common.sh"
load_config

[ "${VM_SUPPORT_ENABLED:-false}" = "true" ] || {
    say "VM_SUPPORT_ENABLED=false, 跳过 verify_vm_support"; exit 0; }
init_remote_kubectl || exit 1

if ! _hosts_out="$(vm_hosts_resolve)"; then exit 1; fi
HOSTS=()
if [ -n "${_hosts_out}" ]; then mapfile -t HOSTS <<< "${_hosts_out}"; fi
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
vm_host_nncp_names_validate "${NODE_NAMES[@]}" || exit 1

cleanup() {
    SSH "${K}" delete nncp "nmstate-verify-$(printf '%s' "${NODE_NAMES[0]}" | tr '/.' '--')" --ignore-not-found=true >/dev/null 2>&1 || true
    SSH "${K}" delete nncp "nmstate-verify-cleanup" --ignore-not-found=true >/dev/null 2>&1 || true
}
trap cleanup EXIT

# 节点标签与 VM_HOSTS 必须**集合一致**(设计验收 A4): 选中的每台节点都有标签,
# 且带标签的节点都在 VM_HOSTS 中(无缺失/无多余)。
_verify_label_matches_hosts() {  # <desc> <key> <value>
    local desc="$1" key="$2" value="$3" labeled expected missing="" extra="" n
    labeled="$(SSH "${K}" get nodes -l "${key}=${value}" --no-headers 2>/dev/null | awk '{print $1}' | sort)"
    expected="$(printf '%s\n' "${NODE_NAMES[@]}" | sort)"
    while IFS= read -r n; do
        [ -n "${n}" ] || continue
        printf '%s\n' "${labeled}" | grep -qx "${n}" || missing="${missing} ${n}"
    done <<< "${expected}"
    [ -z "${missing}" ] || { err "${desc}: 缺少节点标签 ${key}=${value}:${missing}"; return 1; }
    while IFS= read -r n; do
        [ -n "${n}" ] || continue
        printf '%s\n' "${expected}" | grep -qx "${n}" || extra="${extra} ${n}"
    done <<< "${labeled}"
    [ -z "${extra}" ] || { err "${desc}: 存在不在 VM_HOSTS 中的节点(${key}=${value}):${extra}"; return 1; }
    ok "  ${key}=${value} 与 VM_HOSTS 一致(${#NODE_NAMES[@]} 节点)"
}

say "① CNAO linuxBridge / bridge-marker ..."
SSH "${K}" wait --for=condition=Available networkaddonsconfig/cluster --timeout=5m >/dev/null 2>&1 \
    || { err "NetworkAddonsConfig 未 Available"; exit 1; }
_bad="$(SSH "${K}" -n cluster-network-addons get pods --no-headers 2>/dev/null | awk '$3!="Running"{print $1}' | head -5)"
[ -z "${_bad}" ] || { err "CNAO 命名空间有非 Running Pod: ${_bad}"; exit 1; }
for i in "${!NODE_NAMES[@]}"; do
    _missing="$(ssh -i "${SSH_KEY}" -o BatchMode=yes ${SSH_OPTS} -o ConnectTimeout=8 "${USERS[$i]}@${IPS[$i]}" \
        'for f in cnv-bridge static; do [ -x "/opt/cni/bin/$f" ] || echo "$f"; done' </dev/null)" \
        || { err "${NODE_NAMES[$i]}: 无法检查 /opt/cni/bin(cnv-bridge/static)"; exit 1; }
    [ -z "${_missing}" ] \
        || { err "${NODE_NAMES[$i]}: /opt/cni/bin 缺少: ${_missing}(cnv-bridge=linuxBridge, static=underlay static IPAM)"; exit 1; }
done
# 节点标签契约(installer ↔ operator/VMEnvironment, 见 docs/vm-support.md §11):
#   · vm-host: 选中的 VM 宿主(handler nodeSelector / VM nodeSelector);
#   · cni-static: underlay static IPAM 就绪能力标签, 20_vm_support 仅在 NNCP Available 后打上,
#     operator 据此判断 UnderlayUnavailable / 是否可调度 underlay VM。
_verify_label_matches_hosts "VM 宿主标签" "${VM_HOST_LABEL_KEY}" "${VM_HOST_LABEL_VALUE}" || exit 1
_verify_label_matches_hosts "static CNI 能力标签" "${VM_HOST_CNI_STATIC_LABEL_KEY}" "${VM_HOST_CNI_STATIC_LABEL_VALUE}" || exit 1
ok "CNAO Available, cnv-bridge/static 存在, 节点 vm-host/cni-static 标签与 VM_HOSTS 一致"

say "② nmstate handler / NNCP ..."
SSH "${K}" get nmstate nmstate >/dev/null 2>&1 || { err "NMState/nmstate 不存在"; exit 1; }
BRIDGE="${VM_HOST_BRIDGE:-br0}"
vm_iface_name_valid "${BRIDGE}" || { err "VM_HOST_BRIDGE 非法: '${BRIDGE}'(Linux 接口名需 1-15 字符)"; exit 1; }
for i in "${!NODE_NAMES[@]}"; do
    n="${NODE_NAMES[$i]}"
    st="$(SSH "${K}" -n nmstate get pod -l name=nmstate-handler --field-selector spec.nodeName="${n}" --no-headers 2>/dev/null | awk '{print $3; exit}')"
    [ "${st}" = "Running" ] || { err "${n}: nmstate-handler 未 Running"; exit 1; }
    nncp_name="$(vm_host_nncp_name "${n}" "${BRIDGE}")"
    SSH "${K}" wait --for=condition=Available nncp/"${nncp_name}" --timeout=5m >/dev/null 2>&1 \
        || { err "${n}: NNCP ${nncp_name} 未 Available"; exit 1; }
    # bridge-marker 依赖 NNCP 创建的网桥广告 KubeVirt 资源请求对应的 bridge.network.kubevirt.io/<bridge>
    _res=""
    for _j in $(seq 1 12); do
        _res="$(SSH "${K}" get node "${n}" -o json 2>/dev/null | python3 -c '
import json, sys
d = json.load(sys.stdin)
print((d.get("status", {}).get("allocatable") or {}).get(sys.argv[1], ""))
' "bridge.network.kubevirt.io/${BRIDGE}" 2>/dev/null || true)"
        [ -n "${_res}" ] && [ "${_res}" != "0" ] && break
        sleep 5
    done
    [ -n "${_res}" ] && [ "${_res}" != "0" ] \
        || { err "${n}: 节点未广告 bridge.network.kubevirt.io/${BRIDGE}(bridge-marker/网桥 ${BRIDGE} 未就绪)"; exit 1; }
done
ok "nmstate-handler Running, NNCP Available, 节点广告 bridge.network.kubevirt.io/${BRIDGE}"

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

_DNS_CHECK_NAME="${VM_HOST_DNS_CHECK_NAME:-${HARBOR_MIRROR_REGISTRY:-harbor.isuanova.com}}"
say "④ DNS 配置/解析校验(${_DNS_CHECK_NAME}) ..."
_DNS_SERVERS="$(printf '%s' "${VM_HOST_DNS:-}" | tr -d '[:space:]')"
vm_host_dns_check_name_valid "${_DNS_CHECK_NAME}" \
    || { err "VM_HOST_DNS_CHECK_NAME 非法: '${_DNS_CHECK_NAME}'(仅字母/数字/./-, 或 - 跳过)"; exit 1; }
vm_host_dns_servers_valid "${_DNS_SERVERS}" \
    || { err "VM_HOST_DNS 非法: '${VM_HOST_DNS:-}'(仅 IPv4/IPv6, 逗号分隔)"; exit 1; }
for i in "${!NODE_NAMES[@]}"; do
    out="$({
        printf 'set -u\ncheck_name="%s"\ndns_servers="%s"\n' "${_DNS_CHECK_NAME}" "${_DNS_SERVERS}"
        cat <<'REMOTE'
target_iface="$(ip route show default 2>/dev/null | awk '{for(i=1;i<NF;i++) if($i=="dev"){print $(i+1); exit}}')"
REMOTE
        vm_host_dns_probe_snippet
        vm_host_dns_resolve_snippet
    } | ssh -i "${SSH_KEY}" -o BatchMode=yes ${SSH_OPTS} -o ConnectTimeout=8 "${USERS[$i]}@${IPS[$i]}" \
        'bash -s' 2>/dev/null || true)"
    printf '%s\n' "${out}" | grep -qx 'dns_ok=yes' \
        || { err "${NODE_NAMES[$i]}: 节点未检测到可用 DNS(全局/默认路由连接)"; exit 1; }
    if [ "${_DNS_CHECK_NAME}" = "-" ]; then
        warn "${NODE_NAMES[$i]}: VM_HOST_DNS_CHECK_NAME=-, 跳过解析校验"
    else
        printf '%s\n' "${out}" | grep -qx 'resolve=ok' || {
            _detail="$(printf '%s\n' "${out}" | sed -n 's/^resolve_detail=//p' | head -1)"
            err "${NODE_NAMES[$i]}: 无法解析 ${_DNS_CHECK_NAME}(${_detail:-无详情})"
            exit 1
        }
    fi
done
ok "DNS 配置存在且解析校验通过${_DNS_CHECK_NAME:+(${_DNS_CHECK_NAME})}"

say "⑤ KubeVirt 设备资源(如已安装) ..."
if SSH "${K}" -n kubevirt get kubevirt kubevirt >/dev/null 2>&1; then
    for n in "${NODE_NAMES[@]}"; do
        r="$(SSH "${K}" get node "${n}" -o json 2>/dev/null | python3 -c 'import sys,json; d=json.load(sys.stdin); print(d.get("status",{}).get("allocatable",{}).get("devices.kubevirt.io/kvm",""))' 2>/dev/null || true)"
        [ -n "${r}" ] && [ "${r}" != "0" ] || { err "${n}: devices.kubevirt.io/kvm 不可分配"; exit 1; }
    done
    ok "KubeVirt 设备资源可分配"
else
    warn "KubeVirt 未安装, 跳过设备资源检查(由 operator 团队负责)"
fi

say "⑥ 共享 cnv-bridge NAD ..."
# 按 VM_HOST_BRIDGE 渲染 NAD(默认 br0): 资源注解与 CNI bridge 字段必须与 NNCP 网桥一致
sed -E \
  -e "s|bridge\.network\.kubevirt\.io/br0|bridge.network.kubevirt.io/${BRIDGE}|g" \
  -e "s|\"bridge\":\"br0\"|\"bridge\":\"${BRIDGE}\"|g" \
  "${REPO_ROOT}/deployments/cubestack-addon/vm-support/cnv-bridge-nad.yaml" \
  | SSH "${K} apply -f -" >/dev/null
_nad_json="$(SSH "${K}" -n default get network-attachment-definitions cnv-bridge -o json 2>/dev/null || true)"
[ -n "${_nad_json}" ] || { err "cnv-bridge NAD 读取失败"; exit 1; }
_ann="$(printf '%s' "${_nad_json}" | python3 -c '
import json, sys
d = json.load(sys.stdin)
print((d.get("metadata", {}).get("annotations") or {}).get("k8s.v1.cni.cncf.io/resourceName", ""))
' 2>/dev/null || true)"
[ "${_ann}" = "bridge.network.kubevirt.io/${BRIDGE}" ] \
    || { err "cnv-bridge NAD 缺少资源注解 k8s.v1.cni.cncf.io/resourceName=bridge.network.kubevirt.io/${BRIDGE}(当前: ${_ann:-空})"; exit 1; }
_cfg="$(printf '%s' "${_nad_json}" | python3 -c '
import json, sys
d = json.load(sys.stdin)
print((d.get("spec") or {}).get("config", ""))
' 2>/dev/null || true)"
case "${_cfg}" in
    *"\"bridge\":\"${BRIDGE}\""*) : ;;
    *) err "cnv-bridge NAD config 的 bridge 字段与 VM_HOST_BRIDGE=${BRIDGE} 不一致: ${_cfg}"; exit 1 ;;
esac
ok "共享 cnv-bridge NAD 已创建(资源 ${_ann})"

say "⑦ 安全测试 NNCP(dummy + linux-bridge) ..."
FIRST="${NODE_NAMES[0]}"
SAFE_FIRST="$(printf '%s' "${FIRST}" | tr '/.' '--')"
TEST="nmstate-verify-${SAFE_FIRST}"
# 测试接口名必须与宿主网桥隔离; 且 <=15 字符(Linux IFNAMSIZ 限制), 否则 nmstate/NetworkManager 拒绝创建。
TEST_DUMMY="nmverify-d0"
TEST_BRIDGE="nmverify-br0"
_i=0
while [ "${TEST_DUMMY}" = "${BRIDGE}" ] || [ "${TEST_BRIDGE}" = "${BRIDGE}" ]; do
    _i=$((_i + 1))
    TEST_DUMMY="nmvtest-d${_i}"
    TEST_BRIDGE="nmvtest-b${_i}"
done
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
    - name: ${TEST_DUMMY}
      type: dummy
      state: up
    - name: ${TEST_BRIDGE}
      type: linux-bridge
      state: up
      bridge:
        options:
          stp:
            enabled: false
        port:
        - name: ${TEST_DUMMY}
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
    - name: ${TEST_BRIDGE}
      type: linux-bridge
      state: absent
    - name: ${TEST_DUMMY}
      type: dummy
      state: absent
EOF
SSH "${K}" wait --for=condition=Available nncp/nmstate-verify-cleanup --timeout=90s >/dev/null 2>&1 || true
SSH "${K}" delete nncp nmstate-verify-cleanup --ignore-not-found=true >/dev/null 2>&1 || true
ok "测试 NNCP Available, 已清理"

ok "verify_vm_support 通过"
