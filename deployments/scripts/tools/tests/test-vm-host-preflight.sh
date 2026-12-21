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
cat >/dev/null 2>&1 || true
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

exit "${fail}"
