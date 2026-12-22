#!/bin/bash
# test-vm-host-nncp.sh — NNCP 生成字段/拓扑校验(纯离线, 假 ssh)
set -uo pipefail
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../../.." && pwd)"
TOOL="${REPO_ROOT}/deployments/scripts/tools/k8s/vm-host-nncp.sh"
TMP="$(mktemp -d)"; trap 'rm -rf "${TMP}"' EXIT
fail=0
chk() { if [ "$2" = "$3" ]; then echo "  ok  $1"; else echo "  FAIL $1: 期望[$3] 实际[$2]"; fail=1; fi; }
chk_contains() { if [[ "$3" == *"$2"* ]]; then echo "  ok  $1"; else echo "  FAIL $1: 未包含 [$2]"; fail=1; fi; }

mkdir -p "${TMP}/bin"
cat > "${TMP}/bin/ssh" <<'FAKE'
#!/bin/bash
[ -n "${FAKE_LOG:-}" ] && printf '%s\n' "$*" >> "${FAKE_LOG}"
case "$*" in
  *"get nodes"*) echo "w1   Ready   <none>   1d   v1.35.8   192.0.2.2" ;;
  *"apply -f -"*)
    cat >/dev/null 2>&1 || true
    [ "${FAKE_APPLY_FAIL:-0}" = "1" ] && exit 1
    exit 0 ;;
  *"delete nncp"*)
    exit 0 ;;
  *"sudo -n bash -s --"*)
    cat >/dev/null 2>&1 || true
    echo "20260101000000" ;;
  *"sudo -n bash -s"*)
    cat >/dev/null 2>&1 || true
    exit 0 ;;
  *"cubestack-vmhost-rollback"*)
    exit 0 ;;
  *)
    # 探测分支才从 stdin 读取远端片段; get nodes 不能读(可能等到真正的 EOF 才返回)
    cat >/dev/null 2>&1 || true
    _gd_conf="${FAKE_GD_CONF:-$([ "${FAKE_GLOBAL_DNS:-0}" = "1" ] && echo yes || echo no)}"
    _gd_servers="${FAKE_GD_SERVERS:-}"
    _resolved="${FAKE_RESOLVED_DNS:-}"
    _iface_dns="${FAKE_IFACE_DNS:-}"
    if [ "${FAKE_BRIDGE:-0}" = "1" ] && [ "${FAKE_NO_IFACE_DNS:-0}" != "1" ]; then
      _iface_dns="${_iface_dns:-223.5.5.5}"
    fi
    _global=no
    [ -n "${_gd_servers}" ] && _global=yes
    [ -n "${_resolved}" ] && _global=yes
    echo "nm_global_dns=${_gd_conf}"
    echo "nm_global_dns_servers=${_gd_servers}"
    echo "resolved_global_dns=${_resolved}"
    echo "nm_dns_none=no"
    echo "iface_dns=${_iface_dns}"
    echo "resolv_dns=${FAKE_RESOLV_DNS:-}"
    echo "dns_global=${_global}"
    if [ "${_global}" = "yes" ] || [ -n "${_iface_dns}" ]; then echo "dns_ok=yes"; else echo "dns_ok=no"; fi
    case "$*" in
      *"bash -s -- 'state'"*)
        if [ "${FAKE_BRIDGE:-0}" = "1" ]; then echo "recovered=1"; fi
        ;;
      *"bash -s -- 'dns'"*)
        ;;
      *)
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
    esac
    ;;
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
# NM 已有 [global-dns] 配置时无法写 dns-resolver; 若接口 DNS 可随迁移保留则跳过并告警
FAKE_GLOBAL_DNS=1 FAKE_IFACE_DNS=223.5.5.5 PATH="${TMP}/bin:${PATH}" CLUSTER_CONF="${TMP}/cluster.conf" LOG_VERBOSE=0 \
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
FAKE_GLOBAL_DNS=1 FAKE_IFACE_DNS=223.5.5.5 PATH="${TMP}/bin:${PATH}" CLUSTER_CONF="${TMP}/cluster-explicit.conf" LOG_VERBOSE=0 \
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

# ---- DNS 丢失护栏 ----
cat > "${TMP}/cluster-nodns.conf" <<'EOF'
NODES=("master,m1,192.0.2.1,root,-" "worker,w1,192.0.2.2,root,-")
SSH_DEFAULT_PASSWORD=dummy
VM_SUPPORT_ENABLED=true
VM_HOSTS="w1"
VM_HOST_BRIDGE=br0
LOG_VERBOSE=0
EOF

# VM_HOST_DNS 为空 + 仅接口 DNS: 允许生成, 但必须告警(apply 后校验 br0 DNS, 失败回滚)
errf="${TMP}/err-iface"; rm -f "${errf}"
FAKE_IFACE_DNS=223.5.5.5 PATH="${TMP}/bin:${PATH}" CLUSTER_CONF="${TMP}/cluster-nodns.conf" LOG_VERBOSE=0 \
    bash "${TOOL}" --generate --nodes w1 --out "${TMP}/out-iface" >/dev/null 2>"${errf}"
rc=$?
chk "非全局接口 DNS 仍可生成(依赖 apply 后校验)" "${rc}" "0"
chk_contains "非全局 DNS 告警" "非全局 DNS" "$(cat "${errf}" 2>/dev/null)"
if grep -q 'dns-resolver:' "${TMP}/out-iface/w1.yaml" 2>/dev/null; then
    echo "  FAIL VM_HOST_DNS 为空时不应写 dns-resolver"; fail=1
else
    echo "  ok  VM_HOST_DNS 为空时不写 dns-resolver"
fi

# VM_HOST_DNS 为空 + 系统全局 DNS(resolved): 不告警(迁移不受影响)
errf="${TMP}/err-gdns"; rm -f "${errf}"
FAKE_RESOLVED_DNS=169.254.25.10 PATH="${TMP}/bin:${PATH}" CLUSTER_CONF="${TMP}/cluster-nodns.conf" LOG_VERBOSE=0 \
    bash "${TOOL}" --generate --nodes w1 --out "${TMP}/out-global-dns" >/dev/null 2>"${errf}"
rc=$?
chk "全局 DNS 存在时生成成功" "${rc}" "0"
if grep -q '非全局 DNS' "${errf}" 2>/dev/null; then
    echo "  FAIL 全局 DNS 存在时不应告警"; fail=1
else
    echo "  ok  全局 DNS 存在时不告警"
fi

# VM_HOST_DNS 非空 + NM [global-dns] 阻断 dns-resolver + 无全局/接口 DNS: 必须失败
errf="${TMP}/err-nodns"; rm -f "${errf}"
FAKE_GLOBAL_DNS=1 PATH="${TMP}/bin:${PATH}" CLUSTER_CONF="${TMP}/cluster.conf" LOG_VERBOSE=0 \
    bash "${TOOL}" --generate --nodes w1 --out "${TMP}/out-nodns" >/dev/null 2>"${errf}"
rc=$?
chk "无 DNS 可保留时拒绝静默跳过 VM_HOST_DNS" "$([ "${rc}" -ne 0 ] && echo yes || echo no)" "yes"
chk_contains "提示 global-dns 阻断且无 DNS" "阻止写 dns-resolver" "$(cat "${errf}" 2>/dev/null)"

# 已迁移节点 + VM_HOST_DNS + br0/全局均无 DNS: 重放会跳过 dns-resolver, 必须失败
errf="${TMP}/err-recover-nodns"; rm -f "${errf}"
FAKE_BRIDGE=1 FAKE_NO_IFACE_DNS=1 PATH="${TMP}/bin:${PATH}" CLUSTER_CONF="${TMP}/cluster.conf" LOG_VERBOSE=0 \
    bash "${TOOL}" --generate --nodes w1 --out "${TMP}/out-recover-nodns" >/dev/null 2>"${errf}"
rc=$?
chk "已迁移节点无 DNS 时拒绝静默跳过" "$([ "${rc}" -ne 0 ] && echo yes || echo no)" "yes"
chk_contains "提示已迁移节点无 DNS" "已迁移" "$(cat "${errf}" 2>/dev/null)"

# ---- DNS 解析校验片段(纯离线, 假 dig/getent) ----
LIB="${REPO_ROOT}/deployments/scripts/lib-common.sh"
mkdir -p "${TMP}/bin-resolve"
cat > "${TMP}/bin-resolve/dig" <<'EOF'
#!/bin/bash
if [ "${FAKE_DIG_OK:-0}" = "1" ]; then echo "192.0.2.10"; else exit 1; fi
EOF
cat > "${TMP}/bin-resolve/getent" <<'EOF'
#!/bin/bash
if [ "${FAKE_GETENT_OK:-0}" = "1" ]; then echo "192.0.2.11 STREAM example.test"; else exit 2; fi
EOF
chmod +x "${TMP}/bin-resolve/dig" "${TMP}/bin-resolve/getent"
mk_resolve_script() { # <name> <servers> <out>
    { echo 'set -u'
      printf 'check_name=%q\n' "$1"
      printf 'dns_servers=%q\n' "$2"
      bash -c 'source "$1"; vm_host_dns_resolve_snippet' _ "${LIB}"
    } > "$3"
}
run_resolve() { local s="$1"; shift; PATH="${TMP}/bin-resolve:${PATH}" env "$@" bash "$s" 2>&1; }

mk_resolve_script example.test "192.0.2.53,192.0.2.54" "${TMP}/resolve-direct.sh"
out="$(run_resolve "${TMP}/resolve-direct.sh" FAKE_DIG_OK=1)"
chk_contains "解析: 直连指定 DNS server 成功" "resolve=ok" "${out}"
chk_contains "解析: 详情含 server/地址" "192.0.2.53 -> 192.0.2.10" "${out}"
out="$(run_resolve "${TMP}/resolve-direct.sh" FAKE_DIG_OK=0)"
chk_contains "解析: 指定 server 失败且不回退系统 resolver" "resolve=fail" "${out}"

mk_resolve_script example.test "" "${TMP}/resolve-system.sh"
out="$(run_resolve "${TMP}/resolve-system.sh" FAKE_GETENT_OK=1)"
chk_contains "解析: 系统 resolver 成功" "resolve=ok" "${out}"
chk_contains "解析: 系统 resolver 详情" "system -> 192.0.2.11" "${out}"
out="$(run_resolve "${TMP}/resolve-system.sh" FAKE_GETENT_OK=0)"
chk_contains "解析: 系统 resolver 失败" "resolve=fail" "${out}"

mk_resolve_script - "192.0.2.53" "${TMP}/resolve-skip.sh"
out="$(run_resolve "${TMP}/resolve-skip.sh" FAKE_DIG_OK=1)"
chk_contains "解析: 目标 - 跳过" "resolve=skip" "${out}"

# 显式输出目录若是符号链接必须拒绝
ln -s "${TMP}/target" "${TMP}/out-link"
if PATH="${TMP}/bin:${PATH}" CLUSTER_CONF="${TMP}/cluster.conf" LOG_VERBOSE=0 \
    bash "${TOOL}" --generate --nodes w1 --out "${TMP}/out-link" >/dev/null 2>&1; then
    echo "  FAIL 符号链接输出目录未被拒绝"; fail=1
else
    echo "  ok  符号链接输出目录被拒绝"
fi

# ---- apply 失败路径: 删除 NNCP → 直接回滚 → 解除看门狗(不得留 armed) ----
log="${TMP}/apply-fail.log"; : > "${log}"
FAKE_LOG="${log}" FAKE_APPLY_FAIL=1 CUBESTACK_ASSUME_YES=1 PATH="${TMP}/bin:${PATH}" \
    CLUSTER_CONF="${TMP}/cluster-nodns.conf" LOG_VERBOSE=0 \
    bash "${TOOL}" --apply --nodes w1 >"${TMP}/apply-fail.out" 2>&1
rc=$?
chk "NNCP apply 失败退出非 0" "$([ "${rc}" -ne 0 ] && echo yes || echo no)" "yes"
chk_contains "apply 失败提示删除并回滚" "NNCP apply 失败, 删除 NNCP 并回滚节点网络" "$(cat "${TMP}/apply-fail.out")"
chk_contains "apply 失败删除 NNCP" "delete nncp br0-w1" "$(cat "${log}")"
chk_contains "apply 失败执行节点回滚" "cubestack-vmhost-rollback '20260101000000'" "$(cat "${log}")"
_del_ln="$(grep -n 'delete nncp br0-w1' "${log}" | head -1 | cut -d: -f1)"
_rb_ln="$(grep -n 'cubestack-vmhost-rollback' "${log}" | head -1 | cut -d: -f1)"
_dis_ln="$(grep -n 'sudo -n bash -s$' "${log}" | head -1 | cut -d: -f1)"
if [ -n "${_del_ln}" ] && [ -n "${_rb_ln}" ] && [ -n "${_dis_ln}" ] \
   && [ "${_del_ln}" -lt "${_rb_ln}" ] && [ "${_rb_ln}" -lt "${_dis_ln}" ]; then
    echo "  ok  apply 失败路径顺序: 删除 NNCP → 节点回滚 → 解除看门狗"
else
    echo "  FAIL apply 失败路径顺序异常(del=${_del_ln:-?} rb=${_rb_ln:-?} disarm=${_dis_ln:-?})"; fail=1
fi

# ---- 回滚脚本: netplan 对称恢复 + 两条 netplan 命令失败均传播 + 成功后写 marker ----
chk_contains "回滚脚本清理 netplan 新增文件" 'find /etc/netplan -mindepth 1 -maxdepth 1 -exec rm -rf -- {} +' "$(cat "${TOOL}")"
chk_contains "回滚脚本按 marker 幂等跳过" '[ -e "\${case_dir}/rollback-applied" ] && exit 0' "$(cat "${TOOL}")"
chk_contains "netplan generate 失败显式退出" 'netplan generate || exit 1' "$(cat "${TOOL}")"
chk_contains "netplan apply 失败显式退出" 'netplan apply || exit 1' "$(cat "${TOOL}")"
if grep -q '^netplan generate && netplan apply$' "${TOOL}"; then
    echo "  FAIL 回滚脚本仍使用 && 连接 netplan(左侧失败不会中断)"; fail=1
else
    echo "  ok  回滚脚本未用 && 连接 netplan 命令"
fi
_gen_ln="$(grep -n '^netplan generate || exit 1$' "${TOOL}" | head -1 | cut -d: -f1)"
_apply_ln="$(grep -n '^netplan apply || exit 1$' "${TOOL}" | head -1 | cut -d: -f1)"
_marker_ln="$(grep -n 'touch ".*rollback-applied"' "${TOOL}" | tail -1 | cut -d: -f1)"
if [ -n "${_gen_ln}" ] && [ -n "${_apply_ln}" ] && [ -n "${_marker_ln}" ] \
   && [ "${_gen_ln}" -lt "${_apply_ln}" ] && [ "${_apply_ln}" -lt "${_marker_ln}" ]; then
    echo "  ok  rollback-applied 在 netplan generate/apply 都成功后写入"
else
    echo "  FAIL rollback-applied 写入时机异常(gen=${_gen_ln:-?} apply=${_apply_ln:-?} marker=${_marker_ln:-?})"; fail=1
fi

exit "${fail}"
