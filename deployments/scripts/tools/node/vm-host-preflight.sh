#!/bin/bash
# ============================================================
# TOOL: vm-host-preflight (read-only)
# DESC: 只读检查 VM 宿主的 OS 前置: KVM/嵌套/NetworkManager/网卡拓扑/包。
#       不安装任何包、不改网络。OS 包由 OS 团队/手动包负责。
# 用法: vm-host-preflight.sh [--check]
# 退出: 0=可继续(含 warn); 1=存在 fail
# ============================================================
set -euo pipefail
TOOL_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${TOOL_DIR}/../../../.." && pwd)"
# shellcheck source=../../lib-common.sh
source "${REPO_ROOT}/deployments/scripts/lib-common.sh"
load_config
init_remote_kubectl || exit 1

case "${1:-}" in --check|"") ;; *) err "未知参数: $1"; exit 1 ;; esac

if ! _hosts_out="$(vm_hosts_resolve)"; then exit 1; fi
HOSTS=()
if [ -n "${_hosts_out}" ]; then mapfile -t HOSTS <<< "${_hosts_out}"; fi
[ "${#HOSTS[@]}" -gt 0 ] || { err "VM_HOSTS 未选出任何节点"; exit 1; }

FAILED=0
ROWS=()
_add() { ROWS+=("$1|$2|$3|$4"); if [ "$3" = "fail" ]; then FAILED=1; fi; return 0; }

# DNS 解析校验目标/直连 server(只读预检; 值与 vm-host-nncp/verify 保持一致)
_DNS_CHECK_NAME="${VM_HOST_DNS_CHECK_NAME:-${HARBOR_MIRROR_REGISTRY:-harbor.isuanova.com}}"
_DNS_SERVERS="$(printf '%s' "${VM_HOST_DNS:-}" | tr -d '[:space:]')"
vm_host_dns_check_name_valid "${_DNS_CHECK_NAME}" \
    || { err "VM_HOST_DNS_CHECK_NAME 非法: '${_DNS_CHECK_NAME}'(仅字母/数字/./-, 或 - 跳过)"; exit 1; }
vm_host_dns_servers_valid "${_DNS_SERVERS}" \
    || { err "VM_HOST_DNS 非法: '${VM_HOST_DNS:-}'(仅 IPv4/IPv6, 逗号分隔)"; exit 1; }

# explicit 模式: 从 VM_HOST_NET_OVERRIDES 取匹配当前节点的 "iface addr gw"(按 hostname/IP/K8s node name 匹配)
_override_for() { # <host> <ip> <node>
    local h="$1" ip="$2" n="$3" entry val iface addr gw
    [ "${VM_HOST_NET_MODE:-auto}" = "explicit" ] || return 1
    [ -n "${VM_HOST_NET_OVERRIDES:-}" ] || return 1
    for entry in ${VM_HOST_NET_OVERRIDES//;/ }; do
        case "${entry}" in "$h="*|"$ip="*|"$n="*) ;; *) continue ;; esac
        val="${entry#*=}"
        iface="${val%%,*}"; val="${val#*,}"
        addr="${val%%,*}"; gw="${val#*,}"
        printf '%s %s %s\n' "${iface}" "${addr}" "${gw}"
        return 0
    done
    return 1
}

for h in "${HOSTS[@]}"; do
    ip="$(node_ip_by_hostname "${h}")" || { _add "$h" ssh fail "NODES 无该 hostname"; continue; }
    u="$(ssh_user_for_ip "${ip}")"
    node_name="$(SSH "${K}" get nodes -o wide --no-headers 2>/dev/null | awk -v ip="${ip}" '$6==ip{print $1; exit}' || true)"
    out="$({
    cat <<'REMOTE'
set -u
check_name="${1:-}"
dns_servers="${2:-}"
. /etc/os-release 2>/dev/null || true
echo "os=${VERSION_ID:-unknown}"
flags="$(awk -F: '/^flags/{print $2; exit}' /proc/cpuinfo)"
if echo "${flags}" | grep -qw vmx; then echo "virt=intel"
elif echo "${flags}" | grep -qw svm; then echo "virt=amd"
else echo "virt=none"; fi
[ -e /dev/kvm ] && echo "kvm=yes" || echo "kvm=no"
if command -v systemd-detect-virt >/dev/null 2>&1 && systemd-detect-virt --quiet; then echo "vmt=vm"; else echo "vmt=bare"; fi
if grep -qw vmx /proc/cpuinfo 2>/dev/null; then
  echo "nested=$(cat /sys/module/kvm_intel/parameters/nested 2>/dev/null || echo unknown)"
elif grep -qw svm /proc/cpuinfo 2>/dev/null; then
  echo "nested=$(cat /sys/module/kvm_amd/parameters/nested 2>/dev/null || echo unknown)"
else
  echo "nested=unknown"
fi
if command -v systemctl >/dev/null 2>&1 && systemctl is-active --quiet NetworkManager; then echo "nm=active"
elif dpkg -s network-manager >/dev/null 2>&1; then echo "nm=installed-inactive"
else echo "nm=absent"; fi
if command -v nmcli >/dev/null 2>&1; then echo "nmcli=yes"; else echo "nmcli=no"; fi
if [ -x /opt/cni/bin/static ]; then echo "cni_static=yes"; else echo "cni_static=no"; fi
if command -v virsh >/dev/null 2>&1 || dpkg -s libvirt-daemon-system >/dev/null 2>&1; then echo "libvirt=present"; else echo "libvirt=absent"; fi
if command -v qemu-kvm >/dev/null 2>&1 || dpkg -s qemu-kvm >/dev/null 2>&1; then echo "qemu=present"; else echo "qemu=absent"; fi
route="$(ip route show default 2>/dev/null | head -1)"
echo "route=${route}"
echo "ndef=$(ip route show default 2>/dev/null | wc -l)"
iface="$(printf '%s' "${route}" | awk '{for(i=1;i<NF;i++) if($i=="dev"){print $(i+1); exit}}')"
echo "iface=${iface}"
target_iface="${iface}"
REMOTE
        vm_host_dns_probe_snippet
        vm_host_dns_resolve_snippet
        cat <<'REMOTE'
if [ -n "${iface}" ]; then
  [ -d "/sys/class/net/${iface}/bonding" ] && echo "iftype=bond" || {
    [ -e "/proc/net/vlan/${iface}" ] && echo "iftype=vlan" || {
      [ -d "/sys/class/net/${iface}/bridge" ] && echo "iftype=bridge" || echo "iftype=ethernet"; } }
  if [ -d "/sys/class/net/${iface}/bridge" ]; then
    echo "brports=$(ls -1 "/sys/class/net/${iface}/brif" 2>/dev/null | tr '\n' ',' | sed 's/,$//')"
  fi
  echo "addr=$(ip -4 -o addr show dev "${iface}" 2>/dev/null | awk '{print $4; exit}')"
  echo "naddr=$(ip -4 -o addr show dev "${iface}" 2>/dev/null | wc -l)"
  echo "dynamic=$(ip -4 -o addr show dev "${iface}" 2>/dev/null | grep -c dynamic)"
  if command -v nmcli >/dev/null 2>&1; then
    echo "nm_iface=$(nmcli -t -f DEVICE,STATE device status 2>/dev/null | awk -F: -v i="${iface}" '$1==i{print $2; exit}')"
  fi
fi
echo "cgroup=$(stat -fc %T /sys/fs/cgroup 2>/dev/null)"
REMOTE
    } | ssh -i "${SSH_KEY}" -o BatchMode=yes ${SSH_OPTS} -o ConnectTimeout=8 "${u}@${ip}" \
        "bash -s -- '${_DNS_CHECK_NAME}' '${_DNS_SERVERS}'" 2>/dev/null || true
)"
    get() { printf '%s\n' "${out}" | sed -n "s/^$1=//p" | head -1; }
    os="$(get os)"; virt="$(get virt)"; kvm="$(get kvm)"; vmt="$(get vmt)"; nested="$(get nested)"
    nm="$(get nm)"; nmcli_present="$(get nmcli)"; nm_global_dns="$(get nm_global_dns)"
    cni_static="$(get cni_static)"
    nm_global_dns_servers="$(get nm_global_dns_servers)"; resolved_global_dns="$(get resolved_global_dns)"
    nm_dns_none="$(get nm_dns_none)"; iface_dns="$(get iface_dns)"; resolv_dns="$(get resolv_dns)"
    dns_global="$(get dns_global)"
    resolve="$(get resolve)"; resolve_detail="$(get resolve_detail)"
    if [ -z "${dns_global}" ]; then
        dns_global=no
        [ -n "${nm_global_dns_servers}" ] && dns_global=yes
        [ -n "${resolved_global_dns}" ] && dns_global=yes
        [ "${nm_dns_none}" = "yes" ] && [ -n "${resolv_dns}" ] && dns_global=yes
    fi
    libvirt="$(get libvirt)"; qemu="$(get qemu)"
    route="$(get route)"; iface="$(get iface)"; iftype="$(get iftype)"; addr="$(get addr)"
    naddr="$(get naddr)"; dynamic="$(get dynamic)"; ndef="$(get ndef)"; cgroup="$(get cgroup)"
    nm_iface="$(get nm_iface)"; brports="$(get brports)"
    _recovered=no
    if [ "${iftype}" = "bridge" ] && [ "${iface}" = "${VM_HOST_BRIDGE:-br0}" ]; then _recovered=yes; fi

    case "${os}" in
        22.04|24.04) _add "$h" os ok "${os}" ;;
        unknown|"") _add "$h" os warn "无法读取 /etc/os-release" ;;
        *) _add "$h" os warn "${os}(当前支持矩阵为 22.04/24.04)" ;;
    esac
    [ "${libvirt}" = "absent" ] && _add "$h" libvirt ok "absent" \
        || _add "$h" libvirt warn "检测到 libvirt; KubeVirt 不需要宿主 libvirt, 建议移除/停用"
    [ "${qemu}" = "absent" ] && _add "$h" qemu ok "absent" \
        || _add "$h" qemu warn "检测到 qemu-kvm; KubeVirt 由 virt-launcher 自带 qemu, 建议移除"
    [ "${virt}" = "none" ] && _add "$h" virtualization fail "CPU 无 vmx/svm: BIOS 未开虚拟化, 或节点是未开启 nested 的 VM" \
        || _add "$h" virtualization ok "${virt}"
    [ "${kvm}" = "yes" ] && _add "$h" kvm ok "/dev/kvm" || _add "$h" kvm fail "/dev/kvm 不存在"
    if [ "${vmt}" = "vm" ] && [ "${virt}" != "none" ]; then
        case "${nested}" in Y|1) _add "$h" nested ok "${nested}" ;;
            *) _add "$h" nested fail "节点是 VM 且 nested=${nested}: 必须在宿主机开启 nested KVM" ;; esac
    elif [ "${vmt}" = "vm" ]; then
        _add "$h" nested fail "节点是 VM 但 CPU 未暴露 vmx/svm: 宿主机需 nested=1 且 CPU host-passthrough"
    else
        _add "$h" nested ok "bare-metal(不要求 nested)"
    fi
    if [ "${nm}" = "active" ]; then
        _add "$h" networkmanager ok active
    else
        _add "$h" networkmanager fail "${nm}: 需要 OS 团队/手动包安装并启动 NetworkManager(installer 不装 OS 包)"
    fi
    if [ "${nmcli_present}" != "yes" ]; then
        _add "$h" netplan fail "缺少 nmcli(NetworkManager 未正确安装); 需安装 network-manager 并启动服务"
    else
        case "${nm_iface}" in
            unmanaged)
                _add "$h" netplan fail "${iface} 由 NM 标记 unmanaged; 需在 /etc/NetworkManager/conf.d 放行物理网卡并切 netplan renderer=NetworkManager"
                ;;
            "")
                _add "$h" netplan fail "无法读取 ${iface} 的 NM 设备状态; 检查 NetworkManager 服务/日志"
                ;;
            connected)
                _add "$h" netplan ok "${iface}=connected"
                ;;
            *)
                _add "$h" netplan fail "${iface} 的 NM 状态=${nm_iface}; 需为 connected(检查 netplan renderer=NetworkManager 与连接配置)"
                ;;
        esac
    fi
    if [ "${cni_static}" = "yes" ]; then
        _add "$h" cni_static ok "/opt/cni/bin/static"
    else
        _add "$h" cni_static fail "/opt/cni/bin/static 缺失: underlay static IPAM CNI 插件不存在, virt-launcher 会卡在 CNI-ADD(检查 CNAO cni-default-plugins)"
    fi
    if [ -n "${VM_HOST_DNS:-}" ]; then
        if [ "${_recovered}" = "yes" ] || [ "${nm_global_dns}" = "yes" ]; then
            if [ "${dns_global}" = "yes" ]; then
                _add "$h" dns ok "全局 DNS 已配置(${nm_global_dns_servers:-${resolved_global_dns:-静态 resolv.conf}}): NNCP 将跳过 dns-resolver(VM_HOST_DNS); apply 后校验"
            elif [ -n "${iface_dns}" ]; then
                _add "$h" dns warn "节点仅接口级 DNS(${iface} -> ${iface_dns}), 且 NNCP 无法写 dns-resolver(global-dns/已迁移); 将沿用连接 DNS, apply 后校验 ${VM_HOST_BRIDGE:-br0} DNS(失败回滚)"
            elif [ "${_recovered}" = "yes" ]; then
                _add "$h" dns fail "已迁移节点设置了 VM_HOST_DNS, 但未检测到全局/br0 DNS; NNCP 重放不会补写 dns-resolver"
            else
                _add "$h" dns fail "设置了 VM_HOST_DNS, 但 NM 存在 [global-dns] 配置(阻止写 dns-resolver)且未检测到全局/接口 DNS; 无法通过 NNCP 写 DNS"
            fi
        else
            _add "$h" dns ok "NNCP dns-resolver: ${VM_HOST_DNS}"
        fi
    else
        if [ "${dns_global}" = "yes" ]; then
            _add "$h" dns ok "全局 DNS: ${nm_global_dns_servers:-${resolved_global_dns:-静态 resolv.conf}}"
        elif [ -n "${iface_dns}" ] || [ -n "${resolv_dns}" ]; then
            _add "$h" dns fail "检测到非全局 DNS(${iface_dns:-${resolv_dns}}): 迁移到 ${VM_HOST_BRIDGE:-br0} 后可能丢失; 请设置 VM_HOST_DNS 或改为全局 DNS(NM [global-dns-domain-*] servers=/systemd-resolved)"
        fi
    fi
    if [ "${_DNS_CHECK_NAME}" = "-" ]; then
        _add "$h" resolve ok "已跳过解析校验(VM_HOST_DNS_CHECK_NAME=-)"
    elif [ "${resolve}" = "ok" ]; then
        _add "$h" resolve ok "${_DNS_CHECK_NAME}(${resolve_detail})"
    else
        _add "$h" resolve fail "无法解析 ${_DNS_CHECK_NAME}(${resolve_detail:-无详情}); 检查 DNS 配置/VM_HOST_DNS/VM_HOST_DNS_CHECK_NAME"
    fi
    [ -n "${route}" ] && _add "$h" route ok "${route}" || _add "$h" route fail "无默认路由"
    if [ "${VM_HOST_NET_MODE:-auto}" = "explicit" ]; then
        if _ov="$(_override_for "${h}" "${ip}" "${node_name:-${h}}")"; then
            read -r ov_iface ov_addr ov_gw <<<"${_ov}"
            if ! vm_iface_name_valid "${ov_iface}"; then
                _add "$h" uplink fail "VM_HOST_NET_OVERRIDES 接口名非法: '${ov_iface}'(Linux 接口名需 1-15 字符)"
            elif ! printf '%s' "${ov_addr}" | grep -Eq '^([0-9]{1,3}\.){3}[0-9]{1,3}/[0-9]{1,2}$'; then
                _add "$h" uplink fail "VM_HOST_NET_OVERRIDES 地址非法: '${ov_addr}'(需 IPv4/prefix)"
            elif ! printf '%s' "${ov_gw}" | grep -Eq '^([0-9]{1,3}\.){3}[0-9]{1,3}$'; then
                _add "$h" uplink fail "VM_HOST_NET_OVERRIDES 网关非法: '${ov_gw}'"
            else
                _add "$h" uplink ok "explicit ${ov_iface} ${ov_addr} gw ${ov_gw}"
            fi
        else
            _add "$h" uplink fail "VM_HOST_NET_MODE=explicit 但 VM_HOST_NET_OVERRIDES 无该节点条目"
        fi
    elif [ "${ndef:-0}" != "1" ]; then
        _add "$h" uplink fail "默认路由数量=${ndef:-0}; auto 模式只支持恰好一条, 请用 VM_HOST_NET_OVERRIDES"
    elif [ "${iftype}" = "bridge" ] && [ "${iface}" = "${VM_HOST_BRIDGE:-br0}" ]; then
        _ports="${brports:-}"
        if [ -z "${_ports}" ]; then
            _add "$h" uplink fail "配置网桥 ${iface} 没有 slave port"
        elif ! vm_iface_name_valid "${_ports}"; then
            _add "$h" uplink fail "配置网桥 ${iface} 的 port 非法或非单一(${_ports}); 仅支持单 uplink"
        elif [ "${VM_HOST_UPLINK:-auto}" != "auto" ] && [ -n "${VM_HOST_UPLINK:-}" ] && [ "${_ports}" != "${VM_HOST_UPLINK}" ]; then
            _add "$h" uplink fail "配置网桥 ${iface} port=${_ports} 与 VM_HOST_UPLINK=${VM_HOST_UPLINK} 不一致"
        elif [ "${dynamic:-0}" != "0" ] || [ "${naddr:-0}" != "1" ] || [ -z "${addr}" ] \
             || ! printf '%s' "${addr}" | grep -Eq '^[0-9.]+/[0-9]+$'; then
            _add "$h" uplink fail "配置网桥 ${iface} 非唯一静态 IPv4(数量=${naddr:-0}, 当前: ${addr:-空})"
        else
            _add "$h" uplink ok "configured bridge ${iface} port=${_ports} ${addr}"
        fi
    elif [ "${iftype}" != "ethernet" ]; then
        _add "$h" uplink fail "默认路由网卡 ${iface} 是 ${iftype}; 不支持自动迁移, 请用 VM_HOST_NET_OVERRIDES"
    elif [ "${dynamic:-0}" != "0" ]; then
        _add "$h" uplink fail "${iface} 使用 DHCP; auto 模式只支持静态 IPv4"
    elif [ "${naddr:-0}" != "1" ] || [ -z "${addr}" ] || ! printf '%s' "${addr}" | grep -Eq '^[0-9.]+/[0-9]+$'; then
        _add "$h" uplink fail "无法探测唯一静态 IPv4(数量=${naddr:-0}, 当前: ${addr:-空}); 请显式覆盖"
    else
        _add "$h" uplink ok "${iface} ${addr}"
    fi
    case "${cgroup}" in cgroup2fs) _add "$h" cgroup ok v2 ;; *) _add "$h" cgroup warn "${cgroup}(建议 cgroup v2)" ;; esac
done

for r in "${ROWS[@]}"; do
    IFS='|' read -r h c s d <<<"${r}"
    printf '%-18s %-16s %-5s %s\n' "${h}" "${c}" "${s}" "${d}"
done
[ "${FAILED}" = "0" ] || { err "VM 宿主预检存在 fail 项; 修复后重跑(本工具不会安装 OS 包)"; exit 1; }
ok "VM 宿主预检通过(只读; OS 包由 OS 团队负责)"
