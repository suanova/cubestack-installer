#!/bin/bash
# test-vm-host-nncp.sh — NNCP 生成字段/拓扑校验(纯离线, 假 ssh)
set -uo pipefail
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../../.." && pwd)"
TOOL="${REPO_ROOT}/deployments/scripts/tools/k8s/vm-host-nncp.sh"
TMP="$(mktemp -d)"; trap 'rm -rf "${TMP}"' EXIT
fail=0
chk_contains() { if [[ "$3" == *"$2"* ]]; then echo "  ok  $1"; else echo "  FAIL $1: 未包含 [$2]"; fail=1; fi; }

mkdir -p "${TMP}/bin"
cat > "${TMP}/bin/ssh" <<'FAKE'
#!/bin/bash
case "$*" in
  *"get nodes"*) echo "w1   Ready   <none>   1d   v1.35.8   192.0.2.2" ;;
  *"bash -s -- 'state'"*)
    cat >/dev/null 2>&1 || true
    if [ "${FAKE_GLOBAL_DNS:-0}" = "1" ]; then
      echo "nm_global_dns=yes"
    else
      echo "nm_global_dns=no"
    fi
    if [ "${FAKE_BRIDGE:-0}" = "1" ]; then
      echo "recovered=1"
    fi
    ;;
  *"bash -s"*)
    cat >/dev/null 2>&1 || true
    if [ "${FAKE_GLOBAL_DNS:-0}" = "1" ]; then
      echo "nm_global_dns=yes"
    else
      echo "nm_global_dns=no"
    fi
    if [ "${FAKE_BRIDGE:-0}" = "1" ]; then
      cat <<'OUT'
route=default via 192.0.2.1 dev br0 proto static
ndef=1
gw=192.0.2.1
iface=br0
iftype=bridge
brports=ens3
addr=192.0.2.2/24
naddr=1
dynamic=0
mac=02:00:00:00:00:02
OUT
    else
      cat <<'OUT'
route=default via 192.0.2.1 dev ens3 proto static
ndef=1
gw=192.0.2.1
iface=ens3
iftype=ethernet
addr=192.0.2.2/24
naddr=1
dynamic=0
mac=02:00:00:00:00:02
OUT
    fi
    ;;
  *) echo "ok" ;;
esac
FAKE
chmod +x "${TMP}/bin/ssh"
cat > "${TMP}/cluster.conf" <<'EOF'
NODES=("master,m1,192.0.2.1,root,-" "worker,w1,192.0.2.2,root,-")
SSH_DEFAULT_PASSWORD=dummy
VM_SUPPORT_ENABLED=true
VM_HOSTS="w1"
VM_HOST_BRIDGE=br0
LOG_VERBOSE=0
EOF
PATH="${TMP}/bin:${PATH}" CLUSTER_CONF="${TMP}/cluster.conf" LOG_VERBOSE=0 \
    bash "${TOOL}" --generate --nodes w1 --out "${TMP}/out" >/dev/null 2>&1
y="${TMP}/out/w1.yaml"
[ -f "${y}" ] && echo "  ok  生成文件" || { echo "  FAIL 未生成 ${y}"; exit 1; }
body="$(cat "${y}")"
chk_contains "NNCP 名" "name: br0-w1" "${body}"
chk_contains "maxUnavailable=1" "maxUnavailable: 1" "${body}"
chk_contains "nodeSelector" "kubernetes.io/hostname: w1" "${body}"
chk_contains "br0" "name: br0" "${body}"
chk_contains "copy-mac-from" "copy-mac-from: ens3" "${body}"
chk_contains "IP" "ip: 192.0.2.2" "${body}"
chk_contains "prefix" "prefix-length: 24" "${body}"
chk_contains "gateway" "next-hop-address: 192.0.2.1" "${body}"
chk_contains "uplink" "name: ens3" "${body}"
if grep -qE 'last-applied-configuration|webhook-mutating-timestamp|resourceVersion|uid:' "${y}"; then
    echo "  FAIL 生成物含运行时字段"; fail=1
else
    echo "  ok  无运行时字段"
fi

# 接口名 <=15 字符校验: 过长的 bridge 名必须直接失败(NM 拒绝 >15 字符接口名)
sed 's/^VM_HOST_BRIDGE=br0/VM_HOST_BRIDGE=br0-very-long-name/' "${TMP}/cluster.conf" > "${TMP}/cluster-long.conf"
if PATH="${TMP}/bin:${PATH}" CLUSTER_CONF="${TMP}/cluster-long.conf" LOG_VERBOSE=0 \
    bash "${TOOL}" --generate --nodes w1 --out "${TMP}/out-long" >/dev/null 2>&1; then
    echo "  FAIL 过长接口名未被拒绝"; fail=1
else
    echo "  ok  过长接口名被拒绝"
fi

# 桥名参与 NNCP 名: VM_HOST_BRIDGE=br1 -> NNCP br1-w1
sed 's/^VM_HOST_BRIDGE=br0/VM_HOST_BRIDGE=br1/' "${TMP}/cluster.conf" > "${TMP}/cluster-br1.conf"
PATH="${TMP}/bin:${PATH}" CLUSTER_CONF="${TMP}/cluster-br1.conf" LOG_VERBOSE=0 \
    bash "${TOOL}" --generate --nodes w1 --out "${TMP}/out-br1" >/dev/null 2>&1
chk_contains "桥名参与 NNCP 名" "name: br1-w1" "$(cat "${TMP}/out-br1/w1.yaml" 2>/dev/null)"

# 已应用 NNCP 的节点(default route dev br0): 从 brports 恢复 uplink 并生成同构 NNCP
FAKE_BRIDGE=1 PATH="${TMP}/bin:${PATH}" CLUSTER_CONF="${TMP}/cluster.conf" LOG_VERBOSE=0 \
    bash "${TOOL}" --generate --nodes w1 --out "${TMP}/out-recover" >/dev/null 2>&1
rec="$(cat "${TMP}/out-recover/w1.yaml" 2>/dev/null)"
chk_contains "恢复: 网桥名" "name: br0" "${rec}"
chk_contains "恢复: uplink 从 brports 恢复" "copy-mac-from: ens3" "${rec}"
chk_contains "恢复: uplink ethernet" "      type: ethernet" "${rec}"
chk_contains "恢复: 网桥 port" "- name: ens3" "${rec}"

# 已配置节点恢复时不再写 dns-resolver(NM global-dns 已存在会拒绝重复配置); 全新节点仍写入
cat >> "${TMP}/cluster.conf" <<'EOF'
VM_HOST_DNS="223.5.5.5"
EOF
PATH="${TMP}/bin:${PATH}" CLUSTER_CONF="${TMP}/cluster.conf" LOG_VERBOSE=0 \
    bash "${TOOL}" --generate --nodes w1 --out "${TMP}/out-dns" >/dev/null 2>&1
chk_contains "全新节点写 dns-resolver" "dns-resolver:" "$(cat "${TMP}/out-dns/w1.yaml" 2>/dev/null)"
FAKE_BRIDGE=1 PATH="${TMP}/bin:${PATH}" CLUSTER_CONF="${TMP}/cluster.conf" LOG_VERBOSE=0 \
    bash "${TOOL}" --generate --nodes w1 --out "${TMP}/out-recover-dns" >/dev/null 2>&1
if grep -q 'dns-resolver:' "${TMP}/out-recover-dns/w1.yaml" 2>/dev/null; then
    echo "  FAIL 已配置节点恢复不应重写 dns-resolver"; fail=1
else
    echo "  ok  已配置节点恢复省略 dns-resolver"
fi
# NM 已有 [global-dns] 配置时全新节点也跳过 dns-resolver(避免 NM PermissionDenied)
FAKE_GLOBAL_DNS=1 PATH="${TMP}/bin:${PATH}" CLUSTER_CONF="${TMP}/cluster.conf" LOG_VERBOSE=0 \
    bash "${TOOL}" --generate --nodes w1 --out "${TMP}/out-gdns" >/dev/null 2>&1
if grep -q 'dns-resolver:' "${TMP}/out-gdns/w1.yaml" 2>/dev/null; then
    echo "  FAIL global-dns 配置下不应写 dns-resolver"; fail=1
else
    echo "  ok  global-dns 配置下省略 dns-resolver"
fi

# explicit 模式同样采集节点 DNS/恢复状态并用于渲染
cat > "${TMP}/cluster-explicit.conf" <<'EOF'
NODES=("master,m1,192.0.2.1,root,-" "worker,w1,192.0.2.2,root,-")
SSH_DEFAULT_PASSWORD=dummy
VM_SUPPORT_ENABLED=true
VM_HOSTS="w1"
VM_HOST_BRIDGE=br0
VM_HOST_NET_MODE=explicit
VM_HOST_NET_OVERRIDES="w1=ens3,192.0.2.2/24,192.0.2.1"
VM_HOST_DNS="223.5.5.5"
LOG_VERBOSE=0
EOF
PATH="${TMP}/bin:${PATH}" CLUSTER_CONF="${TMP}/cluster-explicit.conf" LOG_VERBOSE=0 \
    bash "${TOOL}" --generate --nodes w1 --out "${TMP}/out-explicit" >/dev/null 2>&1
chk_contains "explicit 全新节点写 dns-resolver" "dns-resolver:" "$(cat "${TMP}/out-explicit/w1.yaml" 2>/dev/null)"
chk_contains "explicit 保留 override uplink" "copy-mac-from: ens3" "$(cat "${TMP}/out-explicit/w1.yaml" 2>/dev/null)"
FAKE_GLOBAL_DNS=1 PATH="${TMP}/bin:${PATH}" CLUSTER_CONF="${TMP}/cluster-explicit.conf" LOG_VERBOSE=0 \
    bash "${TOOL}" --generate --nodes w1 --out "${TMP}/out-explicit-gdns" >/dev/null 2>&1
if grep -q 'dns-resolver:' "${TMP}/out-explicit-gdns/w1.yaml" 2>/dev/null; then
    echo "  FAIL explicit global-dns 配置下不应写 dns-resolver"; fail=1
else
    echo "  ok  explicit global-dns 配置下省略 dns-resolver"
fi
FAKE_BRIDGE=1 PATH="${TMP}/bin:${PATH}" CLUSTER_CONF="${TMP}/cluster-explicit.conf" LOG_VERBOSE=0 \
    bash "${TOOL}" --generate --nodes w1 --out "${TMP}/out-explicit-recover" >/dev/null 2>&1
if grep -q 'dns-resolver:' "${TMP}/out-explicit-recover/w1.yaml" 2>/dev/null; then
    echo "  FAIL explicit 已恢复节点不应写 dns-resolver"; fail=1
else
    echo "  ok  explicit 已恢复节点省略 dns-resolver"
fi

# 显式输出目录若是符号链接必须拒绝
ln -s "${TMP}/target" "${TMP}/out-link"
if PATH="${TMP}/bin:${PATH}" CLUSTER_CONF="${TMP}/cluster.conf" LOG_VERBOSE=0 \
    bash "${TOOL}" --generate --nodes w1 --out "${TMP}/out-link" >/dev/null 2>&1; then
    echo "  FAIL 符号链接输出目录未被拒绝"; fail=1
else
    echo "  ok  符号链接输出目录被拒绝"
fi

exit "${fail}"
