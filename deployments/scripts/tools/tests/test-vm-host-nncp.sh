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
    [ "${FAKE_DELETE_FAIL:-0}" = "1" ] && exit 1
    exit 0 ;;
  *"sudo -n bash -s --"*)
    cat >/dev/null 2>&1 || true
    echo "20260101000000" ;;
  *"sudo -n bash -s"*)
    cat >/dev/null 2>&1 || true
    exit 0 ;;
  *"cubestack-vmhost-rollback"*)
    [ "${FAKE_ROLLBACK_FAIL:-0}" = "1" ] && exit 1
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

# ---- delete 失败 + 直接回滚成功: 不得 disarm 看门狗, 需清 marker 让兜底可重跑, 报错留清理指引 ----
dlog="${TMP}/apply-delete-fail.log"; : > "${dlog}"
FAKE_LOG="${dlog}" FAKE_APPLY_FAIL=1 FAKE_DELETE_FAIL=1 CUBESTACK_ASSUME_YES=1 PATH="${TMP}/bin:${PATH}" \
    CLUSTER_CONF="${TMP}/cluster-nodns.conf" LOG_VERBOSE=0 \
    bash "${TOOL}" --apply --nodes w1 >"${TMP}/apply-delete-fail.out" 2>&1
rc=$?
chk "delete 失败场景退出非 0" "$([ "${rc}" -ne 0 ] && echo yes || echo no)" "yes"
chk_contains "delete 失败: 直接回滚仍执行" "cubestack-vmhost-rollback '20260101000000'" "$(cat "${dlog}")"
chk_contains "delete 失败: 清除 rollback-applied 让看门狗可重跑" "rm -f -- '/var/lib/cubestack/vm-host-backup/20260101000000/rollback-applied'" "$(cat "${dlog}")"
if grep -q 'sudo -n bash -s$' "${dlog}"; then
    echo "  FAIL delete 失败后仍解除了看门狗(应保持 armed)"; fail=1
else
    echo "  ok  delete 失败后未解除看门狗"
fi
chk_contains "delete 失败: 报错含残留 NNCP 清理指引" "kubectl delete nncp br0-w1" "$(cat "${TMP}/apply-delete-fail.out")"
chk_contains "delete 失败: 报错含手工恢复步骤" "--rollback --nodes w1 --yes" "$(cat "${TMP}/apply-delete-fail.out")"
chk_contains "delete 失败: 说明看门狗一次性不会自动续期" "不会自动续期" "$(cat "${TMP}/apply-delete-fail.out")"
_del_count="$(grep -c 'delete nncp br0-w1' "${dlog}" || true)"
if [ "${_del_count:-0}" -ge 6 ]; then
    echo "  ok  delete 失败双阶段重试(${_del_count} 次尝试)"
else
    echo "  FAIL delete 重试次数不足(${_del_count:-0}, 期望 ≥6)"; fail=1
fi

# ---- 直接回滚失败: 提示看门狗可能已过期, 给出手工 --rollback 步骤 ----
rlog="${TMP}/apply-rollback-fail.log"; : > "${rlog}"
FAKE_LOG="${rlog}" FAKE_APPLY_FAIL=1 FAKE_ROLLBACK_FAIL=1 CUBESTACK_ASSUME_YES=1 PATH="${TMP}/bin:${PATH}" \
    CLUSTER_CONF="${TMP}/cluster-nodns.conf" LOG_VERBOSE=0 \
    bash "${TOOL}" --apply --nodes w1 >"${TMP}/apply-rollback-fail.out" 2>&1
rc=$?
chk "回滚失败场景退出非 0" "$([ "${rc}" -ne 0 ] && echo yes || echo no)" "yes"
chk_contains "回滚失败: 报错含手工恢复步骤" "--rollback --nodes w1 --yes" "$(cat "${TMP}/apply-rollback-fail.out")"
chk_contains "回滚失败: 说明看门狗一次性不会自动续期" "不会自动续期" "$(cat "${TMP}/apply-rollback-fail.out")"
chk_contains "回滚失败: 提示 NNCP 清理顺序" "kubectl delete nncp br0-w1" "$(cat "${TMP}/apply-rollback-fail.out")"
if grep -q 'sudo -n bash -s$' "${rlog}"; then
    echo "  FAIL 回滚失败后仍解除了看门狗(应保持 armed)"; fail=1
else
    echo "  ok  回滚失败后未解除看门狗"
fi

# ---- 手动 --rollback: NNCP 删除失败必须失败退出且不恢复节点(残留 NNCP 会重新迁移) ----
mlog="${TMP}/manual-rollback-delete-fail.log"; : > "${mlog}"
FAKE_LOG="${mlog}" FAKE_DELETE_FAIL=1 PATH="${TMP}/bin:${PATH}" \
    CLUSTER_CONF="${TMP}/cluster-nodns.conf" LOG_VERBOSE=0 \
    bash "${TOOL}" --rollback --nodes w1 --yes >"${TMP}/manual-rollback-delete-fail.out" 2>&1
rc=$?
chk "手动 --rollback: NNCP 删除失败退出非 0" "$([ "${rc}" -ne 0 ] && echo yes || echo no)" "yes"
chk_contains "手动 --rollback: 报错含清理指引" "kubectl delete nncp br0-w1" "$(cat "${TMP}/manual-rollback-delete-fail.out")"
if grep -q 'cubestack-vmhost-rollback' "${mlog}"; then
    echo "  FAIL 手动 --rollback 在 NNCP 删除失败后仍执行了节点恢复"; fail=1
else
    echo "  ok  手动 --rollback NNCP 删除失败时不执行节点恢复"
fi

# ---- 回滚脚本行为回归: netplan generate/apply 失败传播 + marker + 对称恢复 ----
# 从工具模板提取生成的 cubestack-vmhost-rollback 脚本, 展开远端 heredoc 变量后
# 在 sandbox 路径上执行(fake netplan), 直接验证失败返回码/marker/恢复行为。
SB="${TMP}/rollback-sb"
mkdir -p "${SB}/backup/20260101000000/netplan" "${SB}/backup/20260101000000/nm-system-connections"
printf 'backup-netplan\n' > "${SB}/backup/20260101000000/netplan/50-backup.yaml"
printf 'backup-nm\n' > "${SB}/backup/20260101000000/nm-system-connections/up.nmconnection"
python3 - "${TOOL}" "${SB}/rollback.sh" "${SB}/backup" "${SB}/sandbox/netplan" "${SB}/sandbox/nm" <<'PY'
import re, sys
tool, out, backup_root, netplan_dir, nm_dir = sys.argv[1:6]
src = open(tool, encoding='utf-8').read()
m = re.search(r'cat > /usr/local/sbin/cubestack-vmhost-rollback <<SH\n(.*?)\nSH\n', src, re.S)
if not m:
    sys.exit(1)
body = m.group(1)
# 模拟远端 shell 对未加引号 heredoc 的展开, 并把 /etc 路径改到 sandbox
body = body.replace(r'\$', '$').replace('${backup_root}', backup_root)
body = body.replace('/etc/NetworkManager/system-connections', nm_dir)
body = body.replace('/etc/netplan', netplan_dir)
open(out, 'w', encoding='utf-8').write(body + '\n')
PY
if [ -s "${SB}/rollback.sh" ] && bash -n "${SB}/rollback.sh"; then
    echo "  ok  提取并展开生成的回滚脚本(语法通过)"
else
    echo "  FAIL 无法提取/展开生成的回滚脚本"; fail=1
fi
mkdir -p "${TMP}/bin-netplan"
cat > "${TMP}/bin-netplan/netplan" <<'EOF'
#!/bin/bash
printf '%s\n' "$*" >> "${FAKE_NETPLAN_LOG:-/dev/null}"
case "${1:-}" in
  generate) [ "${FAKE_NETPLAN_GENERATE_FAIL:-0}" = "1" ] && exit 1 ;;
  apply)    [ "${FAKE_NETPLAN_APPLY_FAIL:-0}" = "1" ] && exit 1 ;;
esac
exit 0
EOF
chmod +x "${TMP}/bin-netplan/netplan"
run_recovery() { # <gen_fail:0|1> <apply_fail:0|1> <netplan-log>
    local gf="$1" af="$2" logf="$3"
    rm -f "${SB}/backup/20260101000000/rollback-applied"
    rm -rf "${SB}/sandbox"
    mkdir -p "${SB}/sandbox/netplan" "${SB}/sandbox/nm"
    printf 'old\n' > "${SB}/sandbox/netplan/10-old.yaml"
    printf 'post\n' > "${SB}/sandbox/netplan/99-post.yaml"
    printf 'old-nm\n' > "${SB}/sandbox/nm/old.nmconnection"
    : > "${logf}"
    PATH="${TMP}/bin-netplan:${PATH}" FAKE_NETPLAN_LOG="${logf}" \
        FAKE_NETPLAN_GENERATE_FAIL="${gf}" FAKE_NETPLAN_APPLY_FAIL="${af}" \
        bash "${SB}/rollback.sh" 20260101000000 >/dev/null 2>&1
}

run_recovery 1 0 "${TMP}/rb-gen-fail.log"; rc=$?
chk "回滚失败(netplan generate): 返回非 0" "$([ "${rc}" -ne 0 ] && echo yes || echo no)" "yes"
chk "回滚失败(netplan generate): 不写 rollback-applied" "$([ -e "${SB}/backup/20260101000000/rollback-applied" ] && echo present || echo absent)" "absent"
if grep -qx 'apply' "${TMP}/rb-gen-fail.log"; then
    echo "  FAIL generate 失败后仍执行了 netplan apply"; fail=1
else
    echo "  ok  netplan generate 失败后不执行 apply"
fi

run_recovery 0 1 "${TMP}/rb-apply-fail.log"; rc=$?
chk "回滚失败(netplan apply): 返回非 0" "$([ "${rc}" -ne 0 ] && echo yes || echo no)" "yes"
chk "回滚失败(netplan apply): 不写 rollback-applied" "$([ -e "${SB}/backup/20260101000000/rollback-applied" ] && echo present || echo absent)" "absent"

run_recovery 0 0 "${TMP}/rb-ok.log"; rc=$?
chk "回滚成功: 返回 0" "${rc}" "0"
chk "回滚成功: 写 rollback-applied" "$([ -e "${SB}/backup/20260101000000/rollback-applied" ] && echo present || echo absent)" "present"
chk "回滚成功: 恢复备份 netplan" "$(cat "${SB}/sandbox/netplan/50-backup.yaml" 2>/dev/null)" "backup-netplan"
chk "回滚成功: 清理备份后新增 netplan" "$([ -e "${SB}/sandbox/netplan/99-post.yaml" ] && echo present || echo absent)" "absent"
chk "回滚成功: 恢复备份 NM 连接" "$(cat "${SB}/sandbox/nm/up.nmconnection" 2>/dev/null)" "backup-nm"
chk "回滚成功: 清理备份后新增 NM 连接" "$([ -e "${SB}/sandbox/nm/old.nmconnection" ] && echo present || echo absent)" "absent"

# 幂等: 已回滚(marker 存在)时再次执行直接返回 0 且不再调用 netplan
: > "${TMP}/rb-skip.log"
PATH="${TMP}/bin-netplan:${PATH}" FAKE_NETPLAN_LOG="${TMP}/rb-skip.log" \
    bash "${SB}/rollback.sh" 20260101000000 >/dev/null 2>&1; rc=$?
chk "回滚幂等: 已回滚再次执行返回 0" "${rc}" "0"
chk "回滚幂等: 不再调用 netplan" "$(wc -l < "${TMP}/rb-skip.log" | tr -d ' ')" "0"

exit "${fail}"
