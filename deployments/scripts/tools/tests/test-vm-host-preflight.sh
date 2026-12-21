#!/bin/bash
# test-vm-host-preflight.sh — 用假 ssh 覆盖 KVM/嵌套/NetworkManager/网卡拓扑
set -uo pipefail
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../../.." && pwd)"
TOOL="${REPO_ROOT}/deployments/scripts/tools/node/vm-host-preflight.sh"
TMP="$(mktemp -d)"; trap 'rm -rf "${TMP}"' EXIT
fail=0
chk() { if [ "$2" = "$3" ]; then echo "  ok  $1"; else echo "  FAIL $1: 期望[$3] 实际[$2]"; fail=1; fi; }
chk_contains() { if [[ "$3" == *"$2"* ]]; then echo "  ok  $1"; else echo "  FAIL $1: 未包含 [$2]"; fail=1; fi; }

mkdir -p "${TMP}/bin"
cat > "${TMP}/bin/ssh" <<'FAKE'
#!/bin/bash
case "$*" in
  *"get nodes"*) ;;  # 不读 stdin, 避免无 heredoc 时等待 EOF
  *) cat >/dev/null 2>&1 || true ;;
esac
case "${FAKE_MODE:-good}" in
  good) cat <<'OUT'
os=22.04
virt=intel
kvm=yes
vmt=bare
nested=Y
nm=active
nmcli=yes
nm_iface=connected
libvirt=absent
qemu=absent
route=default via 192.0.2.1 dev ens3 proto static
ndef=1
iface=ens3
iftype=ethernet
addr=192.0.2.2/24
naddr=1
dynamic=0
cgroup=cgroup2fs
OUT
  ;;
  novirt) cat <<'OUT'
os=22.04
virt=none
kvm=no
vmt=bare
nested=unknown
nm=active
nmcli=yes
nm_iface=connected
libvirt=absent
qemu=absent
route=default via 192.0.2.1 dev ens3 proto static
ndef=1
iface=ens3
iftype=ethernet
addr=192.0.2.2/24
naddr=1
dynamic=0
cgroup=cgroup2fs
OUT
  ;;
  nonested) cat <<'OUT'
os=22.04
virt=intel
kvm=yes
vmt=vm
nested=N
nm=active
nmcli=yes
nm_iface=connected
libvirt=absent
qemu=absent
route=default via 192.0.2.1 dev ens3 proto static
ndef=1
iface=ens3
iftype=ethernet
addr=192.0.2.2/24
naddr=1
dynamic=0
cgroup=cgroup2fs
OUT
  ;;
  nonm) cat <<'OUT'
os=22.04
virt=intel
kvm=yes
vmt=bare
nested=Y
nm=inactive
nmcli=yes
nm_iface=connected
libvirt=absent
qemu=absent
route=default via 192.0.2.1 dev ens3 proto static
ndef=1
iface=ens3
iftype=ethernet
addr=192.0.2.2/24
naddr=1
dynamic=0
cgroup=cgroup2fs
OUT
  ;;
  bond) cat <<'OUT'
os=22.04
virt=intel
kvm=yes
vmt=bare
nested=Y
nm=active
nmcli=yes
nm_iface=connected
libvirt=absent
qemu=absent
route=default via 192.0.2.1 dev bond0 proto static
ndef=1
iface=bond0
iftype=bond
addr=192.0.2.2/24
naddr=1
dynamic=0
cgroup=cgroup2fs
OUT
  ;;
  bridge_ok) cat <<'OUT'
os=22.04
virt=intel
kvm=yes
vmt=bare
nested=Y
nm=active
nmcli=yes
nm_iface=connected
libvirt=absent
qemu=absent
route=default via 192.0.2.1 dev br0 proto static
ndef=1
iface=br0
iftype=bridge
brports=ens3
addr=192.0.2.2/24
naddr=1
dynamic=0
cgroup=cgroup2fs
OUT
  ;;
  bridge_bad) cat <<'OUT'
os=22.04
virt=intel
kvm=yes
vmt=bare
nested=Y
nm=active
nmcli=yes
nm_iface=connected
libvirt=absent
qemu=absent
route=default via 192.0.2.1 dev br9 proto static
ndef=1
iface=br9
iftype=bridge
brports=ens3
addr=192.0.2.2/24
naddr=1
dynamic=0
cgroup=cgroup2fs
OUT
  ;;
esac
echo "nm_global_dns=${FAKE_GD_CONF:-no}"
echo "cni_static=${FAKE_CNI_STATIC:-yes}"
echo "nm_global_dns_servers=${FAKE_GD_SERVERS:-}"
echo "resolved_global_dns=${FAKE_RESOLVED_DNS:-}"
echo "nm_dns_none=${FAKE_NM_DNS_NONE:-no}"
echo "iface_dns=${FAKE_IFACE_DNS:-}"
echo "resolv_dns=${FAKE_RESOLV_DNS:-}"
_dns_global=no
[ -n "${FAKE_GD_SERVERS:-}" ] && _dns_global=yes
[ -n "${FAKE_RESOLVED_DNS:-}" ] && _dns_global=yes
[ "${FAKE_NM_DNS_NONE:-no}" = yes ] && [ -n "${FAKE_RESOLV_DNS:-}" ] && _dns_global=yes
echo "dns_global=${_dns_global}"
if [ "${_dns_global}" = yes ] || [ -n "${FAKE_IFACE_DNS:-}" ]; then echo "dns_ok=yes"; else echo "dns_ok=no"; fi
echo "resolve=${FAKE_RESOLVE:-ok}"
echo "resolve_detail=${FAKE_RESOLVE_DETAIL:-system -> 192.0.2.10}"
FAKE
chmod +x "${TMP}/bin/ssh"
cat > "${TMP}/cluster.conf" <<'EOF'
NODES=("master,m1,192.0.2.1,root,-" "worker,w1,192.0.2.2,root,-")
SSH_DEFAULT_PASSWORD=dummy
VM_SUPPORT_ENABLED=true
VM_HOSTS="w1"
LOG_VERBOSE=0
EOF
run() { PATH="${TMP}/bin:${PATH}" CLUSTER_CONF="${TMP}/cluster.conf" FAKE_MODE="${1:-good}" \
        LOG_VERBOSE=0 bash "${TOOL}" --check 2>&1; }

out="$(run good)"; rc=$?
chk "健康节点退出 0" "${rc}" "0"
chk_contains "报告 virtualization" "virtualization" "${out}"
chk_contains "报告 networkmanager" "networkmanager" "${out}"

out="$(run novirt)"; rc=$?
chk "无 vmx 退出非 0" "$([ "${rc}" -ne 0 ] && echo 1 || echo 0)" "1"
chk_contains "提示 CPU 虚拟化" "CPU 无 vmx/svm" "${out}"

out="$(run nonested)"; rc=$?
chk "嵌套关闭退出非 0" "$([ "${rc}" -ne 0 ] && echo 1 || echo 0)" "1"
chk_contains "提示 nested" "nested" "${out}"

out="$(run nonm)"; rc=$?
chk "无 NM 退出非 0" "$([ "${rc}" -ne 0 ] && echo 1 || echo 0)" "1"
chk_contains "提示 OS 团队安装 NM" "OS 团队/手动包" "${out}"

out="$(run bond)"; rc=$?
chk "bond 退出非 0" "$([ "${rc}" -ne 0 ] && echo 1 || echo 0)" "1"
chk_contains "提示显式覆盖" "VM_HOST_NET_OVERRIDES" "${out}"

# explicit 覆盖: bond 拓扑 + VM_HOST_NET_OVERRIDES 显式指定 iface/ip/gw 应通过
cat > "${TMP}/cluster-explicit.conf" <<'EOF'
NODES=("master,m1,192.0.2.1,root,-" "worker,w1,192.0.2.2,root,-")
SSH_DEFAULT_PASSWORD=dummy
VM_SUPPORT_ENABLED=true
VM_HOSTS="w1"
VM_HOST_NET_MODE="explicit"
VM_HOST_NET_OVERRIDES="w1=bond0,192.0.2.2/24,192.0.2.1"
LOG_VERBOSE=0
EOF
out="$(PATH="${TMP}/bin:${PATH}" CLUSTER_CONF="${TMP}/cluster-explicit.conf" FAKE_MODE="bond" LOG_VERBOSE=0 bash "${TOOL}" --check 2>&1)"; rc=$?
chk "explicit 覆盖 bond 退出 0" "${rc}" "0"
chk_contains "报告 explicit" "explicit bond0" "${out}"

# explicit 覆盖接口名过长必须失败(IFNAMSIZ 15)
sed 's|w1=bond0,|w1=bond0-very-long-name,|' "${TMP}/cluster-explicit.conf" > "${TMP}/cluster-explicit-bad.conf"
out="$(PATH="${TMP}/bin:${PATH}" CLUSTER_CONF="${TMP}/cluster-explicit-bad.conf" FAKE_MODE="bond" LOG_VERBOSE=0 bash "${TOOL}" --check 2>&1)"; rc=$?
chk "explicit 过长接口名退出非 0" "$([ "${rc}" -ne 0 ] && echo 1 || echo 0)" "1"
chk_contains "提示接口名非法" "接口名非法" "${out}"

# 已应用 NNCP 的配置网桥 br0 可恢复通过; 未纳管 bridge(br9)仍失败
out="$(run bridge_ok)"; rc=$?
chk "已配置网桥恢复退出 0" "${rc}" "0"
chk_contains "报告 configured bridge" "configured bridge br0 port=ens3" "${out}"
out="$(run bridge_bad)"; rc=$?
chk "未纳管 bridge 退出非 0" "$([ "${rc}" -ne 0 ] && echo 1 || echo 0)" "1"
chk_contains "提示未纳管 bridge" "默认路由网卡 br9 是 bridge" "${out}"

# ---- DNS 迁移护栏(默认路由接口 DNS / NM global-dns / 系统全局 DNS) ----
cat > "${TMP}/cluster-dns.conf" <<'EOF'
NODES=("master,m1,192.0.2.1,root,-" "worker,w1,192.0.2.2,root,-")
SSH_DEFAULT_PASSWORD=dummy
VM_SUPPORT_ENABLED=true
VM_HOSTS="w1"
VM_HOST_DNS="223.5.5.5"
LOG_VERBOSE=0
EOF

pn() { # <cluster-conf> <FAKE_MODE> [env assignments...]
    local conf="$1" mode="$2"; shift 2
    PATH="${TMP}/bin:${PATH}" CLUSTER_CONF="${conf}" FAKE_MODE="${mode}" LOG_VERBOSE=0 \
        env "$@" bash "${TOOL}" --check 2>&1
}

# VM_HOST_DNS 为空但接口有 DNS: fail-closed(先设置 VM_HOST_DNS 或改为全局 DNS)
out="$(pn "${TMP}/cluster.conf" good FAKE_IFACE_DNS=223.5.5.5)"; rc=$?
chk "非全局接口 DNS 阻断预检" "$([ "${rc}" -ne 0 ] && echo 1 || echo 0)" "1"
chk_contains "非全局 DNS 告警" "非全局 DNS" "${out}"

# VM_HOST_DNS 为空但系统有全局 DNS: 不告警
out="$(pn "${TMP}/cluster.conf" good FAKE_RESOLVED_DNS=169.254.25.10)"; rc=$?
chk "系统全局 DNS 预检通过" "${rc}" "0"
chk_contains "系统全局 DNS 不告警" "全局 DNS" "${out}"

# VM_HOST_DNS 非空 + global-dns 阻断 dns-resolver + 无全局/接口 DNS: fail
out="$(pn "${TMP}/cluster-dns.conf" good FAKE_GD_CONF=yes)"; rc=$?
chk "VM_HOST_DNS 无法落地且无 DNS 时退出非 0" "$([ "${rc}" -ne 0 ] && echo 1 || echo 0)" "1"
chk_contains "提示无法通过 NNCP 写 DNS" "无法通过 NNCP 写 DNS" "${out}"

# VM_HOST_DNS 非空 + global-dns 阻断但接口 DNS 可保留: 预检通过, 告警并依赖 apply 后校验
out="$(pn "${TMP}/cluster-dns.conf" good FAKE_GD_CONF=yes FAKE_IFACE_DNS=223.5.5.5)"; rc=$?
chk "接口 DNS 可保留时预检通过" "${rc}" "0"
chk_contains "提示沿用接口 DNS" "接口级 DNS" "${out}"

# VM_HOST_DNS 非空 + 无 global-dns 配置: NNCP 将写 dns-resolver
out="$(pn "${TMP}/cluster-dns.conf" good FAKE_GD_CONF=no)"; rc=$?
chk "可写 dns-resolver 时预检通过" "${rc}" "0"
chk_contains "提示 NNCP dns-resolver" "NNCP dns-resolver" "${out}"

# 已迁移节点(br0) + VM_HOST_DNS 非空 + 无全局/br0 DNS: fail(重放不会补写)
out="$(pn "${TMP}/cluster-dns.conf" bridge_ok FAKE_GD_CONF=yes)"; rc=$?
chk "已迁移节点无 DNS 时退出非 0" "$([ "${rc}" -ne 0 ] && echo 1 || echo 0)" "1"
chk_contains "提示已迁移节点无 DNS" "已迁移" "${out}"

# DNS 配置存在但真实解析失败: fail(防止 IP/路由迁移成功但解析丢失)
out="$(pn "${TMP}/cluster.conf" good FAKE_RESOLVE=fail FAKE_RESOLVE_DETAIL='无法解析 harbor.isuanova.com')"; rc=$?
chk "解析失败阻断预检" "$([ "${rc}" -ne 0 ] && echo 1 || echo 0)" "1"
chk_contains "提示解析失败" "无法解析" "${out}"

# VM_HOST_DNS_CHECK_NAME=- : 显式跳过解析校验
sed 's/^VM_HOSTS=.*/VM_HOSTS="w1"\nVM_HOST_DNS_CHECK_NAME="-"/' "${TMP}/cluster.conf" > "${TMP}/cluster-dns-skip.conf"
out="$(pn "${TMP}/cluster-dns-skip.conf" good FAKE_RESOLVE=fail)"; rc=$?
chk "显式跳过解析校验时预检通过" "${rc}" "0"
chk_contains "报告跳过解析校验" "已跳过解析校验" "${out}"

# /opt/cni/bin/static 缺失: underlay static IPAM 插件不存在, 必须 fail
out="$(pn "${TMP}/cluster.conf" good FAKE_CNI_STATIC=no)"; rc=$?
chk "static CNI 插件缺失时退出非 0" "$([ "${rc}" -ne 0 ] && echo 1 || echo 0)" "1"
chk_contains "提示 static CNI 插件缺失" "/opt/cni/bin/static 缺失" "${out}"

exit "${fail}"
