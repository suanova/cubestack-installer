#!/bin/bash
# test-vm-support-config.sh — VM 支持开关与节点选择校验(纯离线)
set -uo pipefail
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../../.." && pwd)"
DEPLOY="${REPO_ROOT}/deployments/scripts/deploy-cluster.sh"
LIB="${REPO_ROOT}/deployments/scripts/lib-common.sh"
TMP="$(mktemp -d)"; trap 'rm -rf "${TMP}"' EXIT
fail=0
chk() { if [ "$2" = "$3" ]; then echo "  ok  $1"; else echo "  FAIL $1: 期望[$3] 实际[$2]"; fail=1; fi; }
chk_contains() { if [[ "$3" == *"$2"* ]]; then echo "  ok  $1"; else echo "  FAIL $1: 未包含 [$2]"; fail=1; fi; }
plan_has() { printf '%s\n' "$2" | sed -n 's/^.*本次执行模块: //p' | tr ' ' '\n' | grep -qx "$1"; }

CONF="${TMP}/cluster.conf"
cat > "${CONF}" <<'EOF'
NODES=("master,m1,192.0.2.1,root,-" "worker,w1,192.0.2.2,root,-")
SSH_DEFAULT_PASSWORD="dummy"
CEPH_MODE=none
METAX_GPU_ENABLED=false
NVIDIA_GPU_OPERATOR_ENABLED=false
T_HEAD_PPU_ENABLED=false
MULTUS_ENABLED=true
NETSHOOT_ENABLED=false
EOF
run() { CLUSTER_CONF="${CONF}" bash "${DEPLOY}" "$@" 2>&1; }

echo "== ① 默认关闭 =="
out="$(run --list)"
for m in cnao nmstate vm_support; do
    if plan_has "$m" "$out"; then echo "  FAIL 默认计划不应含 $m"; fail=1; else echo "  ok  默认计划不含 $m"; fi
done
chk_contains "verbose 可见开关" "VM_SUPPORT_ENABLED" "$(run --list-steps --verbose)"

echo "== ② 打开开关 =="
cat >> "${CONF}" <<'EOF'
VM_SUPPORT_ENABLED=true
VM_HOSTS="w1"
EOF
out="$(run --list)"
for m in cnao nmstate vm_support; do
    if plan_has "$m" "$out"; then echo "  ok  计划含 $m"; else echo "  FAIL 计划缺 $m"; fail=1; fi
done

echo "== ③ vm_hosts_resolve 校验 =="
resolve() {
    CLUSTER_CONF="${CONF}" LOG_VERBOSE=0 bash -c 'source "$1"; load_config; vm_hosts_resolve' _ "${LIB}" 2>&1
}
sed -i 's/^VM_HOSTS=.*/VM_HOSTS="nope"/' "${CONF}"
out="$(resolve)"; rc=$?
chk "未知节点退出非 0" "$([ "${rc}" -ne 0 ] && echo 1 || echo 0)" "1"
chk_contains "提示未知节点" "VM_HOSTS 含未知节点" "${out}"
sed -i 's/^VM_HOSTS=.*/VM_HOSTS=""/' "${CONF}"
out="$(resolve)"; rc=$?
chk "空列表退出非 0" "$([ "${rc}" -ne 0 ] && echo 1 || echo 0)" "1"
chk_contains "提示列表为空" "VM_HOSTS 为空" "${out}"
sed -i 's/^VM_HOSTS=.*/VM_HOSTS="m1"/' "${CONF}"
out="$(resolve)"; rc=$?
chk "control-plane 退出非 0" "$([ "${rc}" -ne 0 ] && echo 1 || echo 0)" "1"
chk_contains "提示 control-plane" "control-plane" "${out}"
sed -i 's/^VM_HOSTS=.*/VM_HOSTS="w1"/' "${CONF}"
out="$(resolve)"; rc=$?
chk "worker 解析退出 0" "${rc}" "0"
chk "worker 解析结果" "$(printf '%s' "${out}" | tr -d '\n')" "w1"
# 部分非法列表: 不得输出已解析的前缀(防 mapfile 忽略进程替换失败后只处理 w1)
sed -i 's/^VM_HOSTS=.*/VM_HOSTS="w1,nope"/' "${CONF}"
out="$(CLUSTER_CONF="${CONF}" LOG_VERBOSE=0 bash -c 'source "$1"; load_config; vm_hosts_resolve' _ "${LIB}" 2>/dev/null)"; rc=$?
chk "部分非法列表退出非 0" "$([ "${rc}" -ne 0 ] && echo 1 || echo 0)" "1"
chk "部分非法列表无部分输出" "${out}" ""
sed -i 's/^VM_HOSTS=.*/VM_HOSTS="w1"/' "${CONF}"

echo "== ④ CNAO merged manifest / module / pin =="
CNAO_MAN="${REPO_ROOT}/deployments/cubestack-addon/cnao/cnao.yaml"
CNAO_MOD="${REPO_ROOT}/deployments/scripts/modules/03_addon/18_cnao.sh"
[ -f "${CNAO_MAN}" ] && echo "  ok  merged cnao.yaml" || { echo "  FAIL missing ${CNAO_MAN}"; fail=1; }
chk_contains "CNAO CRD" "networkaddonsconfigs.networkaddonsoperator.network.kubevirt.io" "$(cat "${CNAO_MAN}" 2>/dev/null)"
chk_contains "CNAO operator image" "cluster-network-addons-operator:v0.103.0" "$(cat "${CNAO_MAN}" 2>/dev/null)"
chk_contains "module uses merged manifest" "cnao.yaml" "$(cat "${CNAO_MOD}" 2>/dev/null)"
chk_contains "module linuxBridge" "linuxBridge: {}" "$(cat "${CNAO_MOD}" 2>/dev/null)"
chk_contains "module checks Multus" "kube-multus-ds" "$(cat "${CNAO_MOD}" 2>/dev/null)"
chk_contains "base CNAO pin" "cluster-network-addons-operator" "$(cat "${REPO_ROOT}/versions/base.yaml")"
chk_contains "base bridge marker pin" "bridge-marker" "$(cat "${REPO_ROOT}/versions/base.yaml")"
chk_contains "module offline dir cnao" "offline-files/cnao" "$(cat "${CNAO_MOD}" 2>/dev/null)"
chk_contains "base CNAO offline dir" "dest: offline-files/cnao" "$(cat "${REPO_ROOT}/versions/base.yaml")"

echo "== ⑤ 命名规范(接口名/NNCP 名) =="
name_eval() {
    CLUSTER_CONF="${CONF}" LOG_VERBOSE=0 bash -c 'source "$1"; shift; eval "$@"' _ "${LIB}" "$@" 2>&1
}
chk "vm_host_nncp_name 约定" "$(name_eval 'vm_host_nncp_name 10.66.3.43 br0')" "br0-10-66-3-43"
chk "vm_host_nncp_name 去掉点" "$(name_eval 'vm_host_nncp_name node-1.example.com br0')" "br0-node-1-example-com"
chk "br0 接口名合法" "$(name_eval 'vm_iface_name_valid br0 && echo yes || echo no')" "yes"
chk "16 字符接口名非法" "$(name_eval 'vm_iface_name_valid 1234567890123456 && echo yes || echo no')" "no"
chk "NNCP 名合法" "$(name_eval 'vm_nncp_name_valid br0-10-66-3-43 && echo yes || echo no')" "yes"
chk "非法 NNCP 名" "$(name_eval 'vm_nncp_name_valid Br0_bad && echo yes || echo no')" "no"
chk_contains "NAD 资源注解" "k8s.v1.cni.cncf.io/resourceName: bridge.network.kubevirt.io/br0" "$(cat "${REPO_ROOT}/deployments/cubestack-addon/vm-support/cnv-bridge-nad.yaml")"
chk_contains "verify 使用统一 NNCP 命名" "vm_host_nncp_name" "$(cat "${REPO_ROOT}/deployments/scripts/modules/03_addon/31_verify_vm_support.sh")"
chk_contains "verify DNS 解析校验" "vm_host_dns_resolve_snippet" "$(cat "${REPO_ROOT}/deployments/scripts/modules/03_addon/31_verify_vm_support.sh")"
chk_contains "verify DNS 校验目标可配" "VM_HOST_DNS_CHECK_NAME" "$(cat "${REPO_ROOT}/deployments/scripts/modules/03_addon/31_verify_vm_support.sh")"
chk_contains "preflight 探测 static IPAM" "cni_static" "$(cat "${REPO_ROOT}/deployments/scripts/tools/node/vm-host-preflight.sh")"
chk_contains "verify 检查 static IPAM" "cnv-bridge static" "$(cat "${REPO_ROOT}/deployments/scripts/modules/03_addon/31_verify_vm_support.sh")"
chk_contains "vm_support 打 cni-static 标签" "VM_HOST_CNI_STATIC_LABEL_KEY" "$(cat "${REPO_ROOT}/deployments/scripts/modules/03_addon/20_vm_support.sh")"
chk_contains "verify 检查 cni-static 标签" "VM_HOST_CNI_STATIC_LABEL_KEY" "$(cat "${REPO_ROOT}/deployments/scripts/modules/03_addon/31_verify_vm_support.sh")"
# NNCP 名冲突检测(worker.a 与 worker-a 归一后同名)
out="$(name_eval 'vm_host_nncp_names_validate worker.a worker-a')"; rc=$?
chk "NNCP 名冲突退出非 0" "$([ "${rc}" -ne 0 ] && echo 1 || echo 0)" "1"
chk_contains "提示 NNCP 名冲突" "NNCP 名冲突" "${out}"
chk "NNCP 名唯一通过" "$(name_eval 'vm_host_nncp_names_validate worker.a worker-b && echo ok')" "ok"

echo "== ⑥ 布尔开关归一化 =="
cat > "${TMP}/bool.conf" <<'EOF'
NODES=("master,m1,192.0.2.1,root,-" "worker,w1,192.0.2.2,root,-")
VM_SUPPORT_ENABLED=1
EOF
out="$(CLUSTER_CONF="${TMP}/bool.conf" LOG_VERBOSE=0 bash -c 'source "$1"; load_config; echo "$VM_SUPPORT_ENABLED $CNAO_ENABLED $NMSTATE_ENABLED"' _ "${LIB}" 2>&1 | tail -1)"
chk "VM_SUPPORT_ENABLED=1 归一化并联动子开关" "$out" "true true true"
cat > "${TMP}/bool2.conf" <<'EOF'
NODES=("master,m1,192.0.2.1,root,-" "worker,w1,192.0.2.2,root,-")
VM_SUPPORT_ENABLED=false
CNAO_ENABLED=yes
NMSTATE_ENABLED=on
EOF
out="$(CLUSTER_CONF="${TMP}/bool2.conf" LOG_VERBOSE=0 bash -c 'source "$1"; load_config; echo "$VM_SUPPORT_ENABLED $CNAO_ENABLED $NMSTATE_ENABLED"' _ "${LIB}" 2>&1 | tail -1)"
chk "子开关 yes/on 归一化" "$out" "false true true"

exit "${fail}"
