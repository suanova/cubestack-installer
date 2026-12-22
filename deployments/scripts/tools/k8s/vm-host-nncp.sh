#!/bin/bash
# ============================================================
# TOOL: vm-host-nncp
# DESC: 为选中的 VM 宿主生成/应用 br0 NNCP; 串行、带备份/看门狗/健康检查。
# 用法:
#   vm-host-nncp.sh --generate [--nodes n1,n2] [--out DIR]
#   vm-host-nncp.sh --apply    [--nodes n1,n2]
#   vm-host-nncp.sh --rollback [--nodes n1,n2] [--yes]
#   vm-host-nncp.sh --cleanup-stale [--yes]
# 说明:
#   · 只支持单默认路由 + 普通以太网口 + 静态 IPv4; bond/VLAN/DHCP/多路由需显式覆盖或失败。
#   · OS 包/NetworkManager 由 OS 团队负责; 本工具只检查, 不安装。
#   · 接口名遵循 Linux IFNAMSIZ(<=15 字符); NNCP 名遵循 <bridge>-<node> DNS-1123 约定。
# ============================================================
set -euo pipefail
TOOL_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${TOOL_DIR}/../../../.." && pwd)"
# shellcheck source=../../lib-common.sh
source "${REPO_ROOT}/deployments/scripts/lib-common.sh"
load_config
init_remote_kubectl || exit 1

BRIDGE_NAME="${VM_HOST_BRIDGE:-br0}"
vm_iface_name_valid "${BRIDGE_NAME}" || {
    err "VM_HOST_BRIDGE 非法: '${BRIDGE_NAME}'(Linux 接口名需 1-15 字符, 仅字母数字 . _ -)"
    exit 1
}

ACTION="generate"
NODES_ARG=""
OUT_DIR=""
OUT_DIR_EXPLICIT=0
ASSUME_YES=0
while [ $# -gt 0 ]; do
    case "$1" in
        --generate) ACTION=generate ;;
        --apply) ACTION=apply ;;
        --rollback) ACTION=rollback ;;
        --cleanup-stale) ACTION=cleanup ;;
        --nodes) NODES_ARG="${2:?--nodes 需要值}"; shift ;;
        --node-name) NODES_ARG="${2:?--node-name 需要值}"; shift ;;
        --out) OUT_DIR="${2:?--out 需要值}"; OUT_DIR_EXPLICIT=1; shift ;;
        --yes|-y) ASSUME_YES=1 ;;
        *) err "未知参数: $1"; exit 1 ;;
    esac
    shift
done
[ "${ASSUME_YES}" = "1" ] && export CUBESTACK_ASSUME_YES=1

# 输出目录安全: 未显式 --out 时用独占私有临时目录并在退出时清理; 显式目录拒绝符号链接、
# 非当前属主或组/其他可写的目录(防预置路径/符号链接把特权写入重定向到任意目标)。
CLEANUP_OUT_DIR=0
cleanup_out_dir() {
    if [ "${CLEANUP_OUT_DIR}" = "1" ] && [ -n "${OUT_DIR:-}" ] && [ -d "${OUT_DIR}" ]; then
        rm -rf -- "${OUT_DIR}"
    fi
    return 0
}
trap cleanup_out_dir EXIT
if [ "${OUT_DIR_EXPLICIT}" = "0" ]; then
    OUT_DIR="$(mktemp -d "${TMPDIR:-/tmp}/cubestack-vm-host-nncp.XXXXXX")" \
        || { err "无法创建私有临时输出目录"; exit 1; }
    chmod 0700 -- "${OUT_DIR}" 2>/dev/null || true
    CLEANUP_OUT_DIR=1
else
    [ -L "${OUT_DIR}" ] && { err "输出目录不能是符号链接: ${OUT_DIR}"; exit 1; }
    if [ -e "${OUT_DIR}" ]; then
        [ -d "${OUT_DIR}" ] || { err "输出路径不是目录: ${OUT_DIR}"; exit 1; }
    else
        mkdir -p -- "${OUT_DIR}" || { err "无法创建输出目录: ${OUT_DIR}"; exit 1; }
        chmod 0700 -- "${OUT_DIR}" 2>/dev/null || true
    fi
    _out_uid="$(stat -c '%u' "${OUT_DIR}" 2>/dev/null || true)"
    _out_mode="$(stat -c '%a' "${OUT_DIR}" 2>/dev/null || true)"
    [ "${_out_uid}" = "$(id -u)" ] || {
        err "输出目录属主不安全(需当前 uid=$(id -u)): ${OUT_DIR}(属主=${_out_uid:-未知})"; exit 1; }
    case "${_out_mode}" in
        ''|*[!0-7]*) err "无法读取输出目录权限: ${OUT_DIR}"; exit 1 ;;
    esac
    if (( (8#${_out_mode} & 022) != 0 )); then
        err "输出目录对组/其他用户可写(不安全): ${OUT_DIR}(mode=${_out_mode})"; exit 1
    fi
    unset _out_uid _out_mode
fi

HOSTS=(); HOST_IPS=(); HOST_USERS=(); NODE_NAMES=()
P_IFACE=(); P_IP=(); P_PREFIX=(); P_GW=(); P_MAC=()

k8s_node_name_for_ip() {
    SSH "${K}" get nodes -o wide --no-headers 2>/dev/null | awk -v ip="$1" '$6==ip{print $1; exit}'
}

matches_filter() { # <node> <hostname>
    [ -n "${NODES_ARG}" ] || return 0
    case ",${NODES_ARG}," in *",$1,"*|*",$2,"*) return 0 ;; *) return 1 ;; esac
}

build_targets() {
    local h ip n _hosts_out
    if ! _hosts_out="$(VM_SUPPORT_ENABLED=true vm_hosts_resolve)"; then exit 1; fi
    local -a _hosts=()
    if [ -n "${_hosts_out}" ]; then mapfile -t _hosts <<< "${_hosts_out}"; fi
    for h in "${_hosts[@]:-}"; do
        [ -n "${h}" ] || continue
        ip="$(node_ip_by_hostname "${h}")" || { err "NODES 无 ${h}"; exit 1; }
        n="$(k8s_node_name_for_ip "${ip}")"
        [ -n "${n}" ] || { err "无法从 InternalIP=${ip} 反查 K8s node name(${h})"; exit 1; }
        matches_filter "${n}" "${h}" || continue
        HOSTS+=("${h}"); HOST_IPS+=("${ip}"); HOST_USERS+=("$(ssh_user_for_ip "${ip}")"); NODE_NAMES+=("${n}")
    done
    [ "${#HOSTS[@]}" -gt 0 ] || { err "没有匹配的 VM 宿主(检查 VM_HOSTS/--nodes)"; exit 1; }
    vm_host_nncp_names_validate "${NODE_NAMES[@]}" || exit 1
}

probe_node() { # <host> <ip> <user> [uplink] -> key=value lines
    local h="$1" ip="$2" u="$3" want="${4:-auto}"
    {
        cat <<'REMOTE'
set -u
want="${1:-auto}"
route="$(ip route show default 2>/dev/null | head -1)"
echo "route=${route}"
echo "ndef=$(ip route show default 2>/dev/null | wc -l)"
gw="$(printf '%s' "${route}" | awk '{for(i=1;i<NF;i++) if($i=="via"){print $(i+1); exit}}')"
route_iface="$(printf '%s' "${route}" | awk '{for(i=1;i<NF;i++) if($i=="dev"){print $(i+1); exit}}')"
iface="${route_iface}"
if [ "${want}" != "auto" ] && [ -n "${want}" ]; then
  # 默认路由已在网桥上(已迁移节点): 先探测网桥以便恢复, 再由 validate_probe 比对 brports 与 VM_HOST_UPLINK
  if [ -n "${route_iface}" ] && [ -d "/sys/class/net/${route_iface}/bridge" ]; then
    iface="${route_iface}"
  else
    iface="${want}"
  fi
fi
echo "gw=${gw}"
echo "iface=${iface}"
# DNS 按“当前默认路由接口”探测: 已迁移节点是 bridge; 未迁移是新 uplink
target_iface="${route_iface:-${iface}}"
REMOTE
        vm_host_dns_probe_snippet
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
  echo "mac=$(cat "/sys/class/net/${iface}/address" 2>/dev/null || true)"
fi
REMOTE
    } | ssh -i "${SSH_KEY}" -o BatchMode=yes ${SSH_OPTS} -o ConnectTimeout=8 "${u}@${ip}" \
        "bash -s -- '${want}'"
}

probe_node_state() { # <host> <ip> <user> -> key=value lines (DNS + recovered)
    local h="$1" ip="$2" u="$3"
    {
        cat <<'REMOTE'
set -u
bridge="${2:-br0}"
_route_devs="$(ip route show default 2>/dev/null | awk '{for(i=1;i<NF;i++) if($i=="dev"){print $(i+1)}}')"
target_iface="$(printf '%s\n' "${_route_devs}" | head -1)"
REMOTE
        vm_host_dns_probe_snippet
        cat <<'REMOTE'
if [ -d "/sys/class/net/${bridge}/bridge" ] \
   && printf '%s\n' "${_route_devs}" | grep -qx "${bridge}"; then
  echo "recovered=1"
fi
REMOTE
    } | ssh -i "${SSH_KEY}" -o BatchMode=yes ${SSH_OPTS} -o ConnectTimeout=8 "${u}@${ip}" \
        "bash -s -- 'state' '${BRIDGE_NAME}'"
}

parse_override() { # <host> <node> -> key=value lines or 1
    local h="$1" n="$2" entry val iface addr gw
    [ "${VM_HOST_NET_MODE:-auto}" = "explicit" ] || return 1
    [ -n "${VM_HOST_NET_OVERRIDES:-}" ] || return 1
    for entry in ${VM_HOST_NET_OVERRIDES//;/ }; do
        case "${entry}" in "$h="*|"$n="*) ;; *) continue ;; esac
        val="${entry#*=}"
        iface="${val%%,*}"; val="${val#*,}"
        addr="${val%%,*}"; gw="${val#*,}"
        if ! vm_iface_name_valid "${iface}"; then
            err "${h}: VM_HOST_NET_OVERRIDES 接口名非法: '${iface}'(Linux 接口名需 1-15 字符)"
            return 1
        fi
        if ! printf '%s' "${addr}" | grep -Eq '^([0-9]{1,3}\.){3}[0-9]{1,3}/[0-9]{1,2}$'; then
            err "${h}: VM_HOST_NET_OVERRIDES 地址非法: '${addr}'(需 IPv4/prefix)"; return 1
        fi
        if ! printf '%s' "${gw}" | grep -Eq '^([0-9]{1,3}\.){3}[0-9]{1,3}$'; then
            err "${h}: VM_HOST_NET_OVERRIDES 网关非法: '${gw}'"; return 1
        fi
        printf 'gw=%s\niface=%s\naddr=%s\nnaddr=1\ndynamic=0\niftype=ethernet\n' "${gw}" "${iface}" "${addr}"
        return 0
    done
    return 1
}

validate_probe() { # <host> <raw>
    local h="$1" raw="$2" ndef iftype dynamic naddr addr route iface brports
    ndef="$(printf '%s\n' "${raw}" | sed -n 's/^ndef=//p' | head -1)"
    iftype="$(printf '%s\n' "${raw}" | sed -n 's/^iftype=//p' | head -1)"
    dynamic="$(printf '%s\n' "${raw}" | sed -n 's/^dynamic=//p' | head -1)"
    naddr="$(printf '%s\n' "${raw}" | sed -n 's/^naddr=//p' | head -1)"
    addr="$(printf '%s\n' "${raw}" | sed -n 's/^addr=//p' | head -1)"
    route="$(printf '%s\n' "${raw}" | sed -n 's/^route=//p' | head -1)"
    iface="$(printf '%s\n' "${raw}" | sed -n 's/^iface=//p' | head -1)"
    brports="$(printf '%s\n' "${raw}" | sed -n 's/^brports=//p' | head -1)"
    [ -n "${route}" ] || { err "${h}: 无默认路由"; return 1; }
    [ "${ndef:-0}" = "1" ] || { err "${h}: 默认路由数量=${ndef:-0}, auto 只支持一条"; return 1; }
    vm_iface_name_valid "${iface}" || { err "${h}: 默认路由/配置网桥接口名非法: '${iface}'"; return 1; }
    if [ "${iftype}" = "bridge" ]; then
        # 已应用过 NNCP 的节点: 默认路由走配置网桥; 校验单 port 与静态地址后可安全重放
        [ "${iface}" = "${BRIDGE_NAME}" ] || {
            err "${h}: 默认路由网卡 ${iface} 是未纳管 bridge(仅已配置的 ${BRIDGE_NAME} 可恢复)"; return 1; }
        vm_iface_name_valid "${brports}" || {
            err "${h}: 配置网桥 ${iface} 的 port 非法或非单一('${brports:-空}'); 仅支持单 uplink"; return 1; }
        if [ "${VM_HOST_UPLINK:-auto}" != "auto" ] && [ -n "${VM_HOST_UPLINK:-}" ] && [ "${brports}" != "${VM_HOST_UPLINK}" ]; then
            err "${h}: 配置网桥 ${iface} port=${brports} 与 VM_HOST_UPLINK=${VM_HOST_UPLINK} 不一致"; return 1
        fi
        [ "${dynamic:-0}" = "0" ] || { err "${h}: 配置网桥 ${iface} 使用 DHCP, 只支持静态 IPv4"; return 1; }
        [ "${naddr:-0}" = "1" ] && [ -n "${addr}" ] && printf '%s' "${addr}" | grep -Eq '^[0-9.]+/[0-9]+$' \
            || { err "${h}: 配置网桥 ${iface} 无法探测唯一静态 IPv4(naddr=${naddr:-0}, addr=${addr:-空})"; return 1; }
        return 0
    fi
    [ "${iftype}" = "ethernet" ] || { err "${h}: 默认路由网卡类型=${iftype}, 需显式覆盖"; return 1; }
    vm_iface_name_valid "${iface}" || { err "${h}: uplink 接口名非法: '${iface}'"; return 1; }
    [ "${dynamic:-0}" = "0" ] || { err "${h}: 使用 DHCP, auto 只支持静态 IPv4"; return 1; }
    [ "${naddr:-0}" = "1" ] && [ -n "${addr}" ] && printf '%s' "${addr}" | grep -Eq '^[0-9.]+/[0-9]+$' \
        || { err "${h}: 无法探测唯一静态 IPv4(naddr=${naddr:-0}, addr=${addr:-空})"; return 1; }
    return 0
}

normalize_probe() { # <raw> -> 默认路由在已配置网桥上时, 从 brports 恢复单 uplink 以生成同构 NNCP
    local raw="$1" iftype brports
    iftype="$(printf '%s\n' "${raw}" | sed -n 's/^iftype=//p' | head -1)"
    if [ "${iftype}" = "bridge" ]; then
        brports="$(printf '%s\n' "${raw}" | sed -n 's/^brports=//p' | head -1)"
        printf '%s\n' "${raw}" | sed -E \
          -e "s|^iface=.*|iface=${brports}|" \
          -e "s|^iftype=.*|iftype=ethernet|"
        # 标记已配置节点: 重放时不写 dns-resolver(首次已配置, 且避免 NM [global-dns] 重复配置);
        # dns_plan 仍要求该节点确实有全局/br0 DNS, 否则直接拒绝而不是静默跳过。
        echo "recovered=1"
    else
        printf '%s\n' "${raw}"
    fi
}

# DNS 策略(唯一判定): resolver=写 dns-resolver; global=已有全局 DNS, 跳过;
# iface=沿用现有接口/连接 DNS, 跳过并告警(apply 后校验); none=无 DNS 需保留。
# 判定依据: NM [global-dns*] 配置文件会阻止 NNCP 写 dns-resolver(kubespray 只写 searches/options,
# 没有 servers=, 所以段存在 != 有全局 DNS); 真正可存活 DNS 看 servers=/resolved 全局/静态 resolv.conf;
# 迁移前接口 DNS 只能靠迁移保留, 因此需要 post-apply 校验兜底。
dns_plan() { # <node> <raw>
    local n="$1" raw="$2"
    local want="${VM_HOST_DNS:-}" gd_conf gd_servers resolved nm_none iface_dns resolv_dns recovered
    gd_conf="$(probe_field "${raw}" nm_global_dns)"
    gd_servers="$(probe_field "${raw}" nm_global_dns_servers)"
    resolved="$(probe_field "${raw}" resolved_global_dns)"
    nm_none="$(probe_field "${raw}" nm_dns_none)"
    iface_dns="$(probe_field "${raw}" iface_dns)"
    resolv_dns="$(probe_field "${raw}" resolv_dns)"
    recovered="$(probe_field "${raw}" recovered)"
    local global_ok=no
    [ -n "${gd_servers}" ] && global_ok=yes
    [ -n "${resolved}" ] && global_ok=yes
    [ "${nm_none}" = "yes" ] && [ -n "${resolv_dns}" ] && global_ok=yes
    if [ -n "${want}" ]; then
        if [ "${recovered:-0}" = "1" ]; then
            # 已迁移节点重放不写 dns-resolver(首次已配置/避免重复); 但必须确认 DNS 确实存在
            if [ "${global_ok}" = "yes" ]; then
                echo global; return 0
            elif [ -n "${iface_dns}" ]; then
                echo iface; return 0
            else
                err "${n}: 节点已迁移且设置了 VM_HOST_DNS, 但未检测到全局/br0 DNS"
                err "  重放不会写 dns-resolver; 请为 NM 配置全局 DNS(如 [global-dns-domain-*] servers=), 或移除 VM_HOST_DNS"
                return 1
            fi
        fi
        if [ "${gd_conf:-no}" != "yes" ]; then
            echo resolver; return 0
        fi
        if [ "${global_ok}" = "yes" ]; then
            echo global; return 0
        elif [ -n "${iface_dns}" ]; then
            echo iface; return 0
        else
            err "${n}: 设置了 VM_HOST_DNS, 但 NM 存在 [global-dns] 配置(阻止写 dns-resolver), 且未检测到全局/接口 DNS"
            err "  请移除 NM [global-dns] 配置、配置全局 DNS, 或由 OS 团队手工配置 DNS"
            return 1
        fi
    fi
    if [ "${global_ok}" = "yes" ]; then
        echo global
    elif [ -n "${iface_dns}" ] || [ -n "${resolv_dns}" ]; then
        echo iface
    else
        echo none
    fi
}

write_nncp() { # <node> <raw> <out> <dns-plan>
    local n="$1" raw="$2" out="$3" plan="$4"
    local iface gw addr ip prefix s tmp_out iface_dns resolv_dns gd_show
    iface="$(probe_field "${raw}" iface)"
    gw="$(probe_field "${raw}" gw)"
    addr="$(probe_field "${raw}" addr)"
    iface_dns="$(probe_field "${raw}" iface_dns)"
    resolv_dns="$(probe_field "${raw}" resolv_dns)"
    ip="${addr%/*}"; prefix="${addr#*/}"
    local bridge="${BRIDGE_NAME}"
    vm_iface_name_valid "${iface}" || { err "${n}: uplink 接口名非法: '${iface}'(需 1-15 字符)"; return 1; }
    [ "${iface}" != "${bridge}" ] || { err "${n}: uplink 与 bridge 不能同名: '${iface}'"; return 1; }
    local name; name="$(vm_host_nncp_name "${n}" "${bridge}")"
    vm_nncp_name_valid "${name}" || { err "${n}: 生成的 NNCP 名非法: '${name}'"; return 1; }
    # 独占创建临时文件再原子替换, 避免跟随预置符号链接写任意目标
    tmp_out="$(mktemp "${out}.tmp.XXXXXX")" || { err "${n}: 无法创建临时输出文件: ${out}"; return 1; }
    {
        echo "apiVersion: nmstate.io/v1"
        echo "kind: NodeNetworkConfigurationPolicy"
        echo "metadata:"
        echo "  name: ${name}"
        echo "  labels:"
        echo "    app.kubernetes.io/managed-by: cubestack-installer"
        echo "    ${VM_HOST_LABEL_KEY:-cubestack.io/vm-host}: \"${VM_HOST_LABEL_VALUE:-true}\""
        echo "  annotations:"
        echo "    cubestack.io/vm-host-uplink: \"${iface}\""
        echo "spec:"
        echo "  maxUnavailable: 1"
        echo "  nodeSelector:"
        echo "    kubernetes.io/hostname: ${n}"
        echo "  desiredState:"
        case "${plan}" in
            resolver)
                echo "    dns-resolver:"
                echo "      config:"
                echo "        search: []"
                echo "        server:"
                for s in ${VM_HOST_DNS//,/ }; do echo "        - ${s}"; done
                ;;
            global)
                if [ -n "${VM_HOST_DNS:-}" ]; then
                    gd_show="$(probe_field "${raw}" nm_global_dns_servers)"
                    [ -n "${gd_show}" ] || gd_show="$(probe_field "${raw}" resolved_global_dns)"
                    warn "  ${n}: 已有全局 DNS(${gd_show:-静态 resolv.conf}), 跳过 NNCP dns-resolver(VM_HOST_DNS); apply 后校验 DNS" >&2
                fi
                ;;
            iface)
                if [ -n "${VM_HOST_DNS:-}" ]; then
                    warn "  ${n}: NM [global-dns] 配置/已迁移节点阻止写 dns-resolver, 沿用现有连接 DNS; apply 后校验 ${bridge} DNS(失败回滚)" >&2
                else
                    warn "  ${n}: 检测到非全局 DNS(${iface_dns:-${resolv_dns}}); 迁移后可能丢失; 建议设置 VM_HOST_DNS 或配置全局 DNS(apply 后校验 ${bridge} DNS, 失败回滚)" >&2
                fi
                ;;
        esac
        echo "    interfaces:"
        echo "    - name: ${bridge}"
        echo "      type: linux-bridge"
        echo "      state: up"
        echo "      copy-mac-from: ${iface}"
        echo "      ipv4:"
        echo "        enabled: true"
        echo "        dhcp: false"
        echo "        auto-dns: false"
        echo "        address:"
        echo "        - ip: ${ip}"
        echo "          prefix-length: ${prefix}"
        echo "      ipv6:"
        echo "        enabled: false"
        echo "      bridge:"
        echo "        options:"
        echo "          stp:"
        echo "            enabled: false"
        echo "        port:"
        echo "        - name: ${iface}"
        echo "    - name: ${iface}"
        echo "      type: ethernet"
        echo "      state: up"
        echo "      ipv4:"
        echo "        enabled: false"
        echo "        auto-dns: false"
        echo "      ipv6:"
        echo "        enabled: false"
        echo "    routes:"
        echo "      config:"
        echo "      - destination: 0.0.0.0/0"
        echo "        next-hop-address: ${gw}"
        echo "        next-hop-interface: ${bridge}"
    } > "${tmp_out}"
    mv -f -- "${tmp_out}" "${out}" || { rm -f -- "${tmp_out}"; err "${n}: 写入 NNCP 文件失败: ${out}"; return 1; }
    printf '%s\n' "${name}"
}

prepare_rows() { # 输出 "<node>\t<yaml>\t<name>\t<dns_expected>\t<dns_servers>"
    local i raw name state from_override plan dns_expected dns_servers check_name
    vm_host_nncp_names_validate "${NODE_NAMES[@]}" || return 1
    check_name="${VM_HOST_DNS_CHECK_NAME:-${HARBOR_MIRROR_REGISTRY:-harbor.isuanova.com}}"
    vm_host_dns_check_name_valid "${check_name}" \
        || { err "VM_HOST_DNS_CHECK_NAME 非法: '${check_name}'(仅字母/数字/./-, 或 - 跳过)"; return 1; }
    mkdir -p "${OUT_DIR}"
    for i in "${!HOSTS[@]}"; do
        from_override=0
        if [ "${VM_HOST_NET_MODE:-auto}" = "explicit" ]; then
            raw="$(parse_override "${HOSTS[$i]}" "${NODE_NAMES[$i]}")" \
                || { err "${HOSTS[$i]}: 无匹配 VM_HOST_NET_OVERRIDES"; return 1; }
            from_override=1
        else
            raw="$(probe_node "${HOSTS[$i]}" "${HOST_IPS[$i]}" "${HOST_USERS[$i]}" "${VM_HOST_UPLINK:-auto}")"
            if ! validate_probe "${HOSTS[$i]}" "${raw}"; then
                raw="$(parse_override "${HOSTS[$i]}" "${NODE_NAMES[$i]}")" \
                    || { err "${HOSTS[$i]}: 拓扑不支持 auto, 且无匹配 VM_HOST_NET_OVERRIDES"; return 1; }
                from_override=1
            fi
        fi
        if [ "${from_override}" = "1" ]; then
            # override 不探测节点拓扑, 但 DNS(global-dns)与恢复状态仍须独立采集并随 raw 传给渲染
            state="$(probe_node_state "${HOSTS[$i]}" "${HOST_IPS[$i]}" "${HOST_USERS[$i]}")" \
                || { err "${HOSTS[$i]}: 无法探测节点 DNS/恢复状态"; return 1; }
            [ -z "${state}" ] || raw="${raw}"$'\n'"${state}"
        fi
        raw="$(normalize_probe "${raw}")"
        plan="$(dns_plan "${NODE_NAMES[$i]}" "${raw}")" || return 1
        name="$(write_nncp "${NODE_NAMES[$i]}" "${raw}" "${OUT_DIR}/${NODE_NAMES[$i]}.yaml" "${plan}")" || return 1
        dns_expected=no
        [ "${plan}" = "none" ] || dns_expected=yes
        # 解析校验直接查询的 DNS server: 写入 NNCP 时用 VM_HOST_DNS; 沿用接口 DNS 时用迁移前采集值
        dns_servers=""
        case "${plan}" in
            resolver) dns_servers="$(printf '%s' "${VM_HOST_DNS:-}" | tr -d '[:space:]')" ;;
            iface)
                dns_servers="$(probe_field "${raw}" iface_dns)"
                case "${dns_servers}" in *[!0-9.,]*) dns_servers="" ;; esac
                ;;
        esac
        vm_host_dns_servers_valid "${dns_servers}" \
            || { err "${NODE_NAMES[$i]}: DNS server 列表非法: '${dns_servers}'(仅 IPv4/IPv6, 逗号分隔)"; return 1; }
        printf '%s\t%s\t%s\t%s\t%s\n' "${NODE_NAMES[$i]}" "${OUT_DIR}/${NODE_NAMES[$i]}.yaml" "${name}" "${dns_expected}" "${dns_servers}"
    done
}

prepare() { # fills P_*; prints per-node "<node>\t<yaml>\t<name>\t<dns_expected>\t<dns_servers>"
    build_targets
    prepare_rows
}

wait_available() { # <nncp> <node>
    local name="$1" node="$2"
    SSH "${K}" wait --for=condition=Available nncp/"${name}" --timeout=10m >/dev/null 2>&1 \
        && return 0
    err "${node}: NNCP ${name} 10m 内未 Available"
    return 1
}

dns_check() { # <node> <ip> <bridge> <dns_servers> -> apply 后 DNS 配置 + 真实解析
    local node="$1" ip="$2" bridge="$3" dns_servers="${4:-}" u out i detail check_name
    check_name="${VM_HOST_DNS_CHECK_NAME:-${HARBOR_MIRROR_REGISTRY:-harbor.isuanova.com}}"
    vm_host_dns_check_name_valid "${check_name}" \
        || { err "${node}: VM_HOST_DNS_CHECK_NAME 非法: '${check_name}'"; return 1; }
    vm_host_dns_servers_valid "${dns_servers}" \
        || { err "${node}: DNS server 列表非法: '${dns_servers}'"; return 1; }
    u="$(ssh_user_for_ip "${ip}")"
    for i in 1 2 3; do
        out="$({
            printf 'set -u\ntarget_iface="%s"\ncheck_name="%s"\ndns_servers="%s"\n' \
                "${bridge}" "${check_name}" "${dns_servers}"
            vm_host_dns_probe_snippet
            vm_host_dns_resolve_snippet
        } | ssh -i "${SSH_KEY}" -o BatchMode=yes ${SSH_OPTS} -o ConnectTimeout=8 "${u}@${ip}" \
            "bash -s" 2>/dev/null || true)"
        if grep -qx 'dns_ok=yes' <<< "${out}"; then
            if [ -z "${check_name}" ] || [ "${check_name}" = "-" ]; then return 0; fi
            if grep -qx 'resolve=ok' <<< "${out}"; then return 0; fi
            detail="$(printf '%s\n' "${out}" | sed -n 's/^resolve_detail=//p' | head -1)"
            if [ "${i}" -lt 3 ]; then sleep 2; continue; fi
            err "${node}: 迁移后 DNS 已配置但无法解析 ${check_name}(${detail:-无详情})"
            err "  如需跳过解析校验或改用内部域名: VM_HOST_DNS_CHECK_NAME=-| <internal-fqdn>"
            return 1
        fi
        [ "${i}" -lt 3 ] && sleep 2
    done
    err "${node}: 迁移后 ${bridge} 未检测到可用 DNS(全局/连接)"
    err "  DNS 可能已丢失; 请在节点配置 NM 全局 DNS 或恢复 ${bridge} 连接 DNS 后重试"
    return 1
}

health_check() { # <node> <ip> <bridge> <dns_expected> <dns_servers>
    local node="$1" ip="$2" bridge="$3" dns_expected="${4:-no}" dns_servers="${5:-}" u
    u="$(ssh_user_for_ip "${ip}")"
    SSH "${K}" wait --for=condition=Ready node/"${node}" --timeout=60s >/dev/null 2>&1 \
        || { err "${node}: Node 未 Ready"; return 1; }
    [ "$(SSH "${K}" get --raw='/healthz' 2>/dev/null)" = "ok" ] \
        || { err "${node}: API /healthz 失败"; return 1; }
    # 路由复核放在 Ready / healthz 之后, 覆盖检查期间被看门狗回滚的窗口
    ssh -i "${SSH_KEY}" -o BatchMode=yes ${SSH_OPTS} -o ConnectTimeout=8 "${u}@${ip}" \
        "ip route show default 2>/dev/null | grep -q 'dev ${bridge}'" </dev/null \
        || { err "${node}: 默认路由未经过 ${bridge}"; return 1; }
    # DNS 复核: 迁移前存在 DNS(或显式 VM_HOST_DNS)时, 迁移后必须仍可解析
    [ "${dns_expected}" = "yes" ] || return 0
    dns_check "${node}" "${ip}" "${bridge}" "${dns_servers}" || return 1
    return 0
}

backup_and_watchdog() { # <host> <ip> <user> -> prints ts
    local ip="$2" u="$3"
    ssh -i "${SSH_KEY}" -o BatchMode=yes ${SSH_OPTS} -o ConnectTimeout=8 "${u}@${ip}" \
        "sudo -n bash -s -- '${VM_HOST_BACKUP_DIR}' '${VM_HOST_CONFIRM_TIMEOUT:-600}'" <<'REMOTE'
set -e
backup_root="$1"; timeout="$2"
ts="$(date +%Y%m%d%H%M%S)"
dir="${backup_root}/${ts}"
mkdir -p "$dir"
cp -a /etc/netplan "$dir/netplan"
if [ -d /etc/NetworkManager/system-connections ]; then
    cp -a /etc/NetworkManager/system-connections "$dir/nm-system-connections"
fi
ip addr > "$dir/ip-addr.txt" 2>/dev/null || true
ip route > "$dir/ip-route.txt" 2>/dev/null || true
nmcli con show > "$dir/nmcli-con.txt" 2>/dev/null || true
cat > /usr/local/sbin/cubestack-vmhost-rollback <<SH
#!/bin/bash
set -e
ts="\$1"
case_dir="${backup_root}/\${ts}"
# 已成功回滚过则跳过: 防止直接回滚后看门狗定时器再次触发并覆盖现场
[ -e "\${case_dir}/rollback-applied" ] && exit 0
# netplan 与 NM 连接目录对称恢复: 先清掉备份后新增的文件, 再拷回备份
if [ -d /etc/netplan ]; then
    find /etc/netplan -mindepth 1 -maxdepth 1 -exec rm -rf -- {} +
fi
mkdir -p /etc/netplan
cp -a "\${case_dir}/netplan/." /etc/netplan/
if [ -d "\${case_dir}/nm-system-connections" ]; then
    mkdir -p /etc/NetworkManager/system-connections
    rm -rf /etc/NetworkManager/system-connections/*
    cp -a "\${case_dir}/nm-system-connections/." /etc/NetworkManager/system-connections/
elif [ -d /etc/NetworkManager/system-connections ]; then
    rm -rf /etc/NetworkManager/system-connections/*
fi
# 两条命令分别显式传播失败(set -e 不覆盖 && 左侧失败); 全部成功后才写回滚标记
netplan generate || exit 1
netplan apply || exit 1
# 标记放在 generate+apply 都成功之后: 失败时定时器仍可重试, 成功后定时器迟到触发也不会重复回滚
touch "\${case_dir}/rollback-applied"
SH
chmod 0755 /usr/local/sbin/cubestack-vmhost-rollback
systemd-run --on-active="${timeout}" --unit=cubestack-vmhost-rollback \
    /usr/local/sbin/cubestack-vmhost-rollback "$ts" >/dev/null
echo "$ts"
REMOTE
}

cancel_watchdog() { # <ip> <user> <backup-case-dir>
    local ip="$1" u="$2" case_dir="$3"
    ssh -i "${SSH_KEY}" -o BatchMode=yes ${SSH_OPTS} -o ConnectTimeout=8 "${u}@${ip}" \
        "sudo -n bash -s -- '${case_dir}'" <<'REMOTE'
set -e
case_dir="$1"
if [ -e "${case_dir}/rollback-applied" ]; then
    echo "ROLLBACK_ALREADY_RAN: ${case_dir}/rollback-applied" >&2
    exit 1
fi
systemctl stop cubestack-vmhost-rollback.timer cubestack-vmhost-rollback.service 2>/dev/null || true
systemctl reset-failed cubestack-vmhost-rollback.service 2>/dev/null || true
if [ -e "${case_dir}/rollback-applied" ]; then
    echo "ROLLBACK_ALREADY_RAN: ${case_dir}/rollback-applied" >&2
    exit 1
fi
if systemctl is-active --quiet cubestack-vmhost-rollback.timer; then
    echo "WATCHDOG_STILL_ACTIVE" >&2
    exit 1
fi
exit 0
REMOTE
}

disarm_watchdog() { # <ip> <user> — 停掉看门狗定时器(不检查 rollback-applied; 回滚后解除用)
    local ip="$1" u="$2"
    ssh -i "${SSH_KEY}" -o BatchMode=yes ${SSH_OPTS} -o ConnectTimeout=8 "${u}@${ip}" \
        "sudo -n bash -s" <<'REMOTE'
set -e
systemctl stop cubestack-vmhost-rollback.timer cubestack-vmhost-rollback.service 2>/dev/null || true
systemctl reset-failed cubestack-vmhost-rollback.service 2>/dev/null || true
if systemctl is-active --quiet cubestack-vmhost-rollback.timer; then
    echo "WATCHDOG_STILL_ACTIVE" >&2
    exit 1
fi
exit 0
REMOTE
}

# 删除 NNCP(有界重试); 返回 0 仅表示已确认删除(或本就不存在 --ignore-not-found=true)。
delete_nncp_confirmed() { # <nncp-name> [attempts]
    local name="$1" attempts="${2:-3}" i
    for i in $(seq 1 "${attempts}"); do
        if SSH "${K}" delete nncp "${name}" --ignore-not-found=true >/dev/null 2>&1; then
            return 0
        fi
        [ "${i}" -lt "${attempts}" ] && sleep 2
    done
    return 1
}

# 清除节点上的 rollback-applied 标记: 回滚未完整完成(如 NNCP 删除失败)时,
# 若看门狗仍在倒计时要让它真正重跑回滚, 而不是被幂等标记跳过
# (看门狗是一次性定时器, 已触发/过期后不会自动续期, 只能手工恢复)。
clear_rollback_marker() { # <ip> <user> <ts>
    local ip="$1" user="$2" ts="$3"
    ssh -i "${SSH_KEY}" -o BatchMode=yes ${SSH_OPTS} -o ConnectTimeout=8 "${user}@${ip}" \
        "sudo -n rm -f -- '${VM_HOST_BACKUP_DIR}/${ts}/rollback-applied'" </dev/null >/dev/null 2>&1
}

# 失败回退统一路径(apply 失败与后续 Available/DNS 健康检查失败共用):
#   删除 NNCP → 节点侧直接回滚 → 解除看门狗定时器。
#   只有 NNCP 确认删除且节点回滚都成功才算完成(才能 disarm 看门狗): 残留 NNCP 是期望状态,
#   API 恢复后 nmstate 会把网桥/默认路由重新迁移走。未完成时保留看门狗并清除 rollback-applied;
#   看门狗是一次性定时器(可能已触发/过期, 不会自动续期), 失败消息给出超时后的手工恢复步骤。
rollback_after_failure() { # <nncp-name> <node> <ip> <user> <ts>
    local name="$1" node="$2" ip="$3" user="$4" ts="$5" i del_ok=0 rb_ok=0
    if delete_nncp_confirmed "${name}" 3; then del_ok=1; fi
    for i in 1 2 3; do
        if ssh -i "${SSH_KEY}" -o BatchMode=yes ${SSH_OPTS} -o ConnectTimeout=8 "${user}@${ip}" \
            "sudo -n bash /usr/local/sbin/cubestack-vmhost-rollback '${ts}'" </dev/null >/dev/null 2>&1; then
            rb_ok=1
            break
        fi
        [ "${i}" -lt 3 ] && sleep 2
    done
    # 节点回滚可能恢复 API/网络路径; 若首次删除未确认, 回滚后再确认一次
    if [ "${del_ok}" != "1" ] && delete_nncp_confirmed "${name}" 3; then
        del_ok=1
    fi
    if [ "${rb_ok}" != "1" ] || [ "${del_ok}" != "1" ]; then
        if ! clear_rollback_marker "${ip}" "${user}" "${ts}"; then
            warn "  ${name}: 清除 rollback-applied 标记失败; 看门狗若仍在倒计时可能跳过重跑, 请检查节点 ${ip}"
        fi
        if [ "${del_ok}" != "1" ]; then
            err "  ${name}: 删除 NNCP 失败(已重试); 保留看门狗定时器并清除 rollback-applied"
            err "  残留 NNCP ${name} 会在 API 恢复后重新应用网络迁移; 请恢复后执行: kubectl delete nncp ${name}"
            err "  看门狗为一次性定时器(可能已触发/过期, 不会自动续期); 若节点仍未恢复请手工执行:"
            err "    bash tools/k8s/vm-host-nncp.sh --rollback --nodes ${node} --yes"
        fi
        if [ "${rb_ok}" != "1" ]; then
            err "  ${name}: 节点侧直接回滚失败; 看门狗定时器未解除(仍在倒计时则超时后触发一次)"
            err "  看门狗为一次性定时器(可能已触发/过期, 不会自动续期); 若节点仍未恢复请手工执行:"
            err "    bash tools/k8s/vm-host-nncp.sh --rollback --nodes ${node} --yes"
            err "  (若手动 --rollback 报 NNCP 删除失败, 先清理: kubectl delete nncp ${name})"
        fi
        return 1
    fi
    for i in 1 2 3; do
        disarm_watchdog "${ip}" "${user}" >/dev/null 2>&1 && return 0
        [ "${i}" -lt 3 ] && sleep 2
    done
    warn "  ${name}: 看门狗定时器解除未确认(回滚与 NNCP 删除均已完成; rollback-applied 会阻止重复执行)"
    return 0
}

do_generate() {
    local line rows
    rows="$(prepare)" || exit 1
    while IFS=$'\t' read -r node yaml name dns_expected dns_servers; do
        [ -n "${node}" ] || continue
        say "生成 ${node}: ${yaml}(NNCP ${name})"
    done <<< "${rows}"
}

do_apply() {
    local line node yaml name dns_expected dns_servers ts rows
    local -a arr=()
    # build_targets 必须在父 shell 执行: prepare_rows 的数组(HOSTS/HOST_IPS/HOST_USERS/NODE_NAMES)
    # 若在 $(...) 子 shell 里填充, 父 shell 仍为空 → 后面查 SSH 信息必然失败。
    build_targets
    rows="$(prepare_rows)" || exit 1
    while IFS= read -r line; do [ -n "${line}" ] && arr+=("${line}"); done <<< "${rows}"
    [ "${VM_HOST_NETWORK_APPLY:-true}" = "true" ] || {
        warn "VM_HOST_NETWORK_APPLY=false: 只生成, 不 apply"
        for line in "${arr[@]}"; do IFS=$'\t' read -r node yaml name dns_expected dns_servers <<<"${line}"; say "生成 ${node}: ${yaml}"; done
        return 0
    }
    confirm_yes_no "将逐台把 VM 宿主的默认路由迁移到 ${BRIDGE_NAME}, 可能短暂断网" 0 || return 1
    for line in "${arr[@]}"; do
        IFS=$'\t' read -r node yaml name dns_expected dns_servers <<<"${line}"
        say "应用 ${node}: ${name} ..."
        local idx=-1 i
        for i in "${!NODE_NAMES[@]}"; do [ "${NODE_NAMES[$i]}" = "${node}" ] && { idx=$i; break; }; done
        [ "${idx}" -ge 0 ] || { err "内部错误: 找不到 ${node} 的 SSH 信息"; return 1; }
        ts="$(backup_and_watchdog "${HOSTS[$idx]}" "${HOST_IPS[$idx]}" "${HOST_USERS[$idx]}")" \
            || { err "${node}: 备份/看门狗创建失败"; return 1; }
        # apply 失败(含 SSH 瞬断但 API 已接受 NNCP)也必须走删除+回滚+解除看门狗路径,
        # 否则定时器会在超时后无人值守地再次回滚节点网络。
        if ! SSH "${K} apply -f -" < "${yaml}" >/dev/null; then
            err "${node}: NNCP apply 失败, 删除 NNCP 并回滚节点网络"
            rollback_after_failure "${name}" "${node}" "${HOST_IPS[$idx]}" "${HOST_USERS[$idx]}" "${ts}"
            return 1
        fi
        if wait_available "${name}" "${node}" \
           && health_check "${node}" "${HOST_IPS[$idx]}" "${BRIDGE_NAME}" "${dns_expected}" "${dns_servers}" \
           && cancel_watchdog "${HOST_IPS[$idx]}" "${HOST_USERS[$idx]}" "${VM_HOST_BACKUP_DIR}/${ts}"; then
            ok "${node}: NNCP Available, 节点健康检查通过"
        else
            err "${node}: 应用失败或看门狗已触发, 执行节点侧回滚"
            rollback_after_failure "${name}" "${node}" "${HOST_IPS[$idx]}" "${HOST_USERS[$idx]}" "${ts}"
            return 1
        fi
    done
}

do_rollback() {
    local line node yaml name i idx ts
    build_targets
    vm_host_nncp_names_validate "${NODE_NAMES[@]}" || exit 1
    confirm_yes_no "将删除 NNCP 并用最近备份恢复网络; 这是第二次断网操作" 0 || return 1
    for i in "${!NODE_NAMES[@]}"; do
        node="${NODE_NAMES[$i]}"
        name="$(vm_host_nncp_name "${node}" "${BRIDGE_NAME}")"
        if ! delete_nncp_confirmed "${name}" 3; then
            err "${node}: 删除 NNCP ${name} 失败; 未执行节点侧恢复(残留 NNCP 会在 API 恢复后重新迁移网络)"
            err "  API 恢复后重试 --rollback, 或手工清理: kubectl delete nncp ${name}"
            return 1
        fi
        ts="$(ssh -i "${SSH_KEY}" -o BatchMode=yes ${SSH_OPTS} -o ConnectTimeout=8 "${HOST_USERS[$i]}@${HOST_IPS[$i]}" \
            "sudo -n sh -c 'ls -1dt ${VM_HOST_BACKUP_DIR}/* 2>/dev/null | head -1 | xargs -r basename'" </dev/null || true)"
        [ -n "${ts}" ] || { warn "${node}: 无备份目录, 跳过节点侧恢复"; continue; }
        ssh -i "${SSH_KEY}" -o BatchMode=yes ${SSH_OPTS} -o ConnectTimeout=8 "${HOST_USERS[$i]}@${HOST_IPS[$i]}" \
            "sudo -n bash /usr/local/sbin/cubestack-vmhost-rollback '${ts}'" </dev/null \
            || { err "${node}: 备份恢复失败"; return 1; }
        ok "${node}: 已恢复备份 ${ts}"
    done
}

do_cleanup() {
    local name expected=" " node
    build_targets
    vm_host_nncp_names_validate "${NODE_NAMES[@]}" || exit 1
    for node in "${NODE_NAMES[@]}"; do expected+="$(vm_host_nncp_name "${node}" "${BRIDGE_NAME}") "; done
    while IFS= read -r name; do
        [ -n "${name}" ] || continue
        case "${expected}" in *" ${name} "*) continue ;; esac
        say "清理失效 NNCP: ${name}"
        [ "${ASSUME_YES}" = "1" ] || confirm_yes_no "删除 ${name}?" 0 || continue
        SSH "${K}" delete nncp "${name}" --ignore-not-found=true >/dev/null 2>&1 || true
    done < <(SSH "${K}" get nncp -l app.kubernetes.io/managed-by=cubestack-installer --no-headers 2>/dev/null \
             | awk '$2=="NoMatchingNode" || $3=="NoMatchingNode" {print $1}')
}

case "${ACTION}" in
    generate) do_generate ;;
    apply) do_apply ;;
    rollback) do_rollback ;;
    cleanup) do_cleanup ;;
esac
