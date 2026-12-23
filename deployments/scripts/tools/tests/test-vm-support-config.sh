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
chk_contains "CNAO TOGGLE 只认子开关" "TOGGLE: CNAO_ENABLED" "$(cat "${CNAO_MOD}" 2>/dev/null)"
chk_contains "CNAO 模块守卫只认子开关" 'CNAO_ENABLED:-false}" = "true" ] ||' "$(cat "${CNAO_MOD}" 2>/dev/null)"
chk_contains "vm_support 总开关 TOGGLE" "TOGGLE: VM_SUPPORT_ENABLED" "$(cat "${REPO_ROOT}/deployments/scripts/modules/03_addon/20_vm_support.sh" 2>/dev/null)"
chk_contains "verify_vm_support 以总开关为门禁" 'VM_SUPPORT_ENABLED:-false}" = "true" ] ||' "$(cat "${REPO_ROOT}/deployments/scripts/modules/03_addon/31_verify_vm_support.sh" 2>/dev/null)"
chk_contains "base CNAO pin" "cluster-network-addons-operator" "$(cat "${REPO_ROOT}/versions/base.yaml")"
chk_contains "base bridge marker pin" "bridge-marker" "$(cat "${REPO_ROOT}/versions/base.yaml")"
chk_contains "module offline dir cnao" "offline-files/cnao" "$(cat "${CNAO_MOD}" 2>/dev/null)"
chk_contains "base CNAO offline dir" "dest: offline-files/cnao" "$(cat "${REPO_ROOT}/versions/base.yaml")"
# CNAO operator 是 Deployment(非 DaemonSet): 默认钉到 master; bridge-marker 等
# DaemonSet 由 CR placementConfiguration.workloads 保持默认全节点调度(不设置)。
if python3 - "${CNAO_MAN}" <<'PY'
import sys, yaml
docs = [d for d in yaml.safe_load_all(open(sys.argv[1])) if isinstance(d, dict)]
deps = [d for d in docs
        if d.get("kind") == "Deployment"
        and d.get("metadata", {}).get("name") == "cluster-network-addons-operator"]
assert len(deps) == 1, f"expected 1 CNAO operator Deployment, got {len(deps)}"
ps = deps[0]["spec"]["template"]["spec"]
assert ps.get("nodeSelector") == {"node-role.kubernetes.io/control-plane": ""}, (
    f"unexpected nodeSelector: {ps.get('nodeSelector')}")
tols = ps.get("tolerations") or []
for key in ("node-role.kubernetes.io/control-plane",
            "node-role.kubernetes.io/master",
            "node.kubernetes.io/unschedulable"):
    assert any(t.get("key") == key and t.get("operator") == "Exists"
               and t.get("effect") == "NoSchedule" for t in tols), f"missing toleration {key}"
PY
then echo "  ok  CNAO operator Deployment 默认 master placement"; else echo "  FAIL CNAO operator Deployment 未按 master placement"; fail=1; fi
chk_contains "CNAO CR infra placement" "placementConfiguration:" "$(cat "${CNAO_MOD}" 2>/dev/null)"
chk_contains "CNAO CR infra nodeSelector" 'node-role.kubernetes.io/control-plane: ""' "$(cat "${CNAO_MOD}" 2>/dev/null)"
chk_contains "CNAO CR infra tolerations" "node.kubernetes.io/unschedulable" "$(cat "${CNAO_MOD}" 2>/dev/null)"
if grep -q 'workloads:' "${CNAO_MOD}"; then
    echo "  FAIL CNAO CR 不应设置 placementConfiguration.workloads(会限制 DaemonSet 仅 master)"; fail=1
else
    echo "  ok  CNAO CR 未设置 workloads(DaemonSet 保持全节点)"
fi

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

echo "== ⑦ 总开关/子开关独立语义(模块只认自己的开关) =="
mk_vm_conf() {  # <path> [extra lines...]
    local _f="$1"; shift
    cat > "${_f}" <<'EOF'
NODES=("master,m1,192.0.2.1,root,-" "worker,w1,192.0.2.2,root,-")
SSH_DEFAULT_PASSWORD="dummy"
CEPH_MODE=none
METAX_GPU_ENABLED=false
NVIDIA_GPU_OPERATOR_ENABLED=false
T_HEAD_PPU_ENABLED=false
MULTUS_ENABLED=true
NETSHOOT_ENABLED=false
EOF
    [ "$#" -gt 0 ] && printf '%s\n' "$@" >> "${_f}"
    return 0
}
vm_plan_run() {  # <conf> <args...>
    local _c="$1"; shift
    CLUSTER_CONF="${_c}" LOG_VERBOSE=0 bash "${DEPLOY}" "$@" 2>&1
}

# ⑦-a 总开关开 + 子开关显式 false → 该组件真正跳过, 其余照常
CONF_OPT_OUT="${TMP}/vm-optout.conf"
mk_vm_conf "${CONF_OPT_OUT}" "VM_SUPPORT_ENABLED=true" "CNAO_ENABLED=false" 'VM_HOSTS="w1"'
out="$(vm_plan_run "${CONF_OPT_OUT}" --list)"
if plan_has cnao "$out"; then echo "  FAIL 总开关开+CNAO_ENABLED=false 仍调度 cnao"; fail=1; else echo "  ok  总开关开+CNAO_ENABLED=false 跳过 cnao"; fi
if plan_has nmstate "$out"; then echo "  ok  总开关开仍调度 nmstate"; else echo "  FAIL 缺 nmstate"; fail=1; fi
if plan_has vm_support "$out"; then echo "  ok  总开关开仍调度 vm_support"; else echo "  FAIL 缺 vm_support"; fail=1; fi

# ⑦-b 总开关关 + CNAO_ENABLED=true → 只调度 cnao, 不连带 nmstate/vm_support
CONF_CNAO_ONLY="${TMP}/vm-cnao-only.conf"
mk_vm_conf "${CONF_CNAO_ONLY}" "VM_SUPPORT_ENABLED=false" "CNAO_ENABLED=true"
out="$(vm_plan_run "${CONF_CNAO_ONLY}" --list)"
if plan_has cnao "$out"; then echo "  ok  子开关 true 独立调度 cnao"; else echo "  FAIL 缺 cnao"; fail=1; fi
for m in nmstate vm_support; do
    if plan_has "$m" "$out"; then echo "  FAIL 子开关独立启用不应连带 $m"; fail=1; else echo "  ok  不连带 $m"; fi
done

# ⑦-c 总开关关 + NMSTATE_ENABLED=true → 只调度 nmstate
CONF_NM_ONLY="${TMP}/vm-nmstate-only.conf"
mk_vm_conf "${CONF_NM_ONLY}" "VM_SUPPORT_ENABLED=false" "NMSTATE_ENABLED=true"
out="$(vm_plan_run "${CONF_NM_ONLY}" --list)"
if plan_has nmstate "$out"; then echo "  ok  子开关 true 独立调度 nmstate"; else echo "  FAIL 缺 nmstate"; fail=1; fi
for m in cnao vm_support; do
    if plan_has "$m" "$out"; then echo "  FAIL 子开关独立启用不应连带 $m"; fail=1; else echo "  ok  不连带 $m"; fi
done

echo "== ⑧ --enable 持久化: 各模块只写自己的开关 =="
# 预览(只读): 持久化目标与当次计划一致
CONF_EN="${TMP}/vm-enable.conf"
mk_vm_conf "${CONF_EN}"
out="$(vm_plan_run "${CONF_EN}" --enable cnao --list)"
if plan_has cnao "$out"; then echo "  ok  --enable cnao 计划含 cnao"; else echo "  FAIL --enable cnao 计划缺 cnao"; fail=1; fi
for m in nmstate vm_support; do
    if plan_has "$m" "$out"; then echo "  FAIL --enable cnao 不应连带 $m"; fail=1; else echo "  ok  --enable cnao 不连带 $m"; fi
done
chk_contains "--enable cnao 预览写 CNAO_ENABLED" "CNAO_ENABLED=true" "$out"

CONF_EN2="${TMP}/vm-enable2.conf"
mk_vm_conf "${CONF_EN2}"
out="$(vm_plan_run "${CONF_EN2}" --enable vm_support --list)"
for m in cnao nmstate vm_support; do
    if plan_has "$m" "$out"; then echo "  ok  --enable vm_support 计划含 $m"; else echo "  FAIL --enable vm_support 计划缺 $m"; fail=1; fi
done
chk_contains "--enable vm_support 预览写 VM_SUPPORT_ENABLED" "VM_SUPPORT_ENABLED=true" "$out"

# 真实写盘: 抽取 _enable_persist 单独执行(不触发 root/集群访问)
LIB_MODULE="${REPO_ROOT}/deployments/scripts/lib-module.sh"
sed -n '/^_enable_persist() {/,/^}$/p' "${DEPLOY}" > "${TMP}/enable_persist_fn.sh"
[ -s "${TMP}/enable_persist_fn.sh" ] || { echo "  FAIL 无法抽取 _enable_persist"; fail=1; }
vm_enable_persist() {  # <conf> <keys>
    CLUSTER_CONF="$1" LOG_VERBOSE=0 bash -c '
        set +u
        source "$1" >/dev/null 2>&1
        source "$2" >/dev/null 2>&1
        load_config >/dev/null 2>&1
        MODULE_KEY=(cnao nmstate vm_support)
        MODULE_TOGGLE=(CNAO_ENABLED NMSTATE_ENABLED VM_SUPPORT_ENABLED)
        MODULE_DEFAULT=(0 0 0)
        module_index() {
            local k="$1" i
            for i in "${!MODULE_KEY[@]}"; do
                [ "${MODULE_KEY[$i]}" = "${k}" ] && { printf "%s" "${i}"; return 0; }
            done
            return 1
        }
        _ENABLE_DEPLOY_KEYS=""; _ENABLE_DRY_RUN=0; _ENABLE_PERSIST_WROTE=0
        source "$3"
        _enable_persist "$4"
        printf "VARS=%s,%s,%s\n" "$VM_SUPPORT_ENABLED" "$CNAO_ENABLED" "$NMSTATE_ENABLED"
    ' _ "${LIB}" "${LIB_MODULE}" "${TMP}/enable_persist_fn.sh" "$2" 2>&1 | tail -1
}

CONF_P1="${TMP}/vm-persist-cnao.conf"; mk_vm_conf "${CONF_P1}"
out="$(vm_enable_persist "${CONF_P1}" cnao)"
chk_contains "--enable cnao 只启用自身" "VARS=false,true,false" "$out"
chk "写 CNAO_ENABLED=true" "$(grep -c '^CNAO_ENABLED=true' "${CONF_P1}")" "1"
chk "不写 VM_SUPPORT_ENABLED" "$(grep -c '^VM_SUPPORT_ENABLED=' "${CONF_P1}" || true)" "0"
chk "不写 NMSTATE_ENABLED" "$(grep -c '^NMSTATE_ENABLED=' "${CONF_P1}" || true)" "0"

CONF_P2="${TMP}/vm-persist-nmstate.conf"; mk_vm_conf "${CONF_P2}"
out="$(vm_enable_persist "${CONF_P2}" nmstate)"
chk_contains "--enable nmstate 只启用自身" "VARS=false,false,true" "$out"
chk "写 NMSTATE_ENABLED=true" "$(grep -c '^NMSTATE_ENABLED=true' "${CONF_P2}")" "1"

# --enable vm_support: 写总开关, 当次进程内未显式配置的子开关继承为 true(与重载配置一致)
CONF_P3="${TMP}/vm-persist-vm.conf"; mk_vm_conf "${CONF_P3}"
out="$(vm_enable_persist "${CONF_P3}" vm_support)"
chk_contains "--enable vm_support 继承启用子开关" "VARS=true,true,true" "$out"
chk "写 VM_SUPPORT_ENABLED=true" "$(grep -c '^VM_SUPPORT_ENABLED=true' "${CONF_P3}")" "1"
chk "不把继承子开关写入配置" "$(grep -cE '^(CNAO|NMSTATE)_ENABLED=' "${CONF_P3}" || true)" "0"

# 显式 CNAO_ENABLED=false 是子开关 opt-out, --enable vm_support 不覆盖它
CONF_P4="${TMP}/vm-persist-optout.conf"
mk_vm_conf "${CONF_P4}" "CNAO_ENABLED=false"
out="$(vm_enable_persist "${CONF_P4}" vm_support)"
chk_contains "--enable vm_support 保留子开关 opt-out" "VARS=true,false,true" "$out"
chk "CNAO_ENABLED=false 保留" "$(grep -c '^CNAO_ENABLED=false' "${CONF_P4}")" "1"

# 继承来的 true 被 --enable 显式启用后落盘, 之后关总开关不会把它带关
CONF_P5="${TMP}/vm-persist-inherit.conf"
mk_vm_conf "${CONF_P5}" "VM_SUPPORT_ENABLED=true"
out="$(vm_enable_persist "${CONF_P5}" cnao)"
chk_contains "继承 true 的 --enable 结果不变" "VARS=true,true,true" "$out"
chk "继承 true 落盘为显式 CNAO_ENABLED=true" "$(grep -c '^CNAO_ENABLED=true' "${CONF_P5}")" "1"

echo "== ⑨ 节点标签生命周期与契约 =="
VM_MOD="${REPO_ROOT}/deployments/scripts/modules/03_addon/20_vm_support.sh"
VERIFY_MOD="${REPO_ROOT}/deployments/scripts/modules/03_addon/31_verify_vm_support.sh"
VM_DOC="${REPO_ROOT}/docs/vm-support.md"
VM_DEFAULTS="${REPO_ROOT}/deployments/config/cluster.defaults.conf"
chk_contains "vm_support 失败回退钩子" "trap cleanup_on_failure EXIT" "$(cat "${VM_MOD}")"
chk_contains "vm_support NNCP 就绪探测" "_nncp_available" "$(cat "${VM_MOD}")"
chk_contains "vm_support 仅 NNCP 就绪后打 cni-static" 'NNCP 已就绪, 打 underlay static IPAM' "$(cat "${VM_MOD}")"
chk_contains "verify 校验 vm-host 标签集合" '_verify_label_matches_hosts "VM 宿主标签" "${VM_HOST_LABEL_KEY}"' "$(cat "${VERIFY_MOD}")"
chk_contains "verify 校验 cni-static 标签集合" '_verify_label_matches_hosts "static CNI 能力标签" "${VM_HOST_CNI_STATIC_LABEL_KEY}"' "$(cat "${VERIFY_MOD}")"
# 顺序: vm-host label → NNCP apply → cni-static label(cni-static 不得早于 NNCP)
_vm_line="$(grep -n 'label node "${n}" "${VM_HOST_LABEL_KEY}=' "${VM_MOD}" | head -1 | cut -d: -f1)"
_apply_line="$(grep -n 'vm-host-nncp.sh" --apply' "${VM_MOD}" | head -1 | cut -d: -f1)"
_cs_line="$(grep -n 'label node "${n}" "${VM_HOST_CNI_STATIC_LABEL_KEY}=' "${VM_MOD}" | head -1 | cut -d: -f1)"
if [ -n "${_vm_line}" ] && [ -n "${_apply_line}" ] && [ -n "${_cs_line}" ] \
   && [ "${_vm_line}" -lt "${_apply_line}" ] && [ "${_apply_line}" -lt "${_cs_line}" ]; then
    echo "  ok  打标顺序: vm-host → NNCP apply → cni-static"
else
    echo "  FAIL 打标顺序异常(vm-host=${_vm_line:-?} apply=${_apply_line:-?} cni-static=${_cs_line:-?})"; fail=1
fi
# 卸载按两个标签的并集清理(残留 cni-static-only 节点也能清掉)
_uninstall_blk="$(sed -n '/CUBESTACK_MODULE_ACTION/,/^fi$/p' "${VM_MOD}")"
chk_contains "uninstall 查询 vm-host 节点" 'get nodes -l "${VM_HOST_LABEL_KEY}=${VM_HOST_LABEL_VALUE}"' "${_uninstall_blk}"
chk_contains "uninstall 查询 cni-static 节点" 'get nodes -l "${VM_HOST_CNI_STATIC_LABEL_KEY}=${VM_HOST_CNI_STATIC_LABEL_VALUE}"' "${_uninstall_blk}"
# 跨仓契约默认键固定, 防止误改导致 operator 端门控失配
chk_contains "默认 vm-host 契约键" 'VM_HOST_LABEL_KEY="${VM_HOST_LABEL_KEY:-cubestack.io/vm-host}"' "$(cat "${VM_DEFAULTS}")"
chk_contains "默认 cni-static 契约键" 'VM_HOST_CNI_STATIC_LABEL_KEY="${VM_HOST_CNI_STATIC_LABEL_KEY:-cubestack.io/cni-static}"' "$(cat "${VM_DEFAULTS}")"
chk_contains "文档含节点标签契约节" "## 11. 节点标签契约" "$(cat "${VM_DOC}")"
chk_contains "文档说明 cni-static NNCP 后打" "NNCP \`Available\` 后" "$(cat "${VM_DOC}")"

echo "== ⑩ 重载路径保留继承标记(install-online → deploy-cluster) =="
# 模拟两层 load_config: 父进程 set -a load_config 导出归一化开关 → 子进程重新 load_config
# 后执行 _enable_persist; 子开关的非空导出值不得抹掉"跟随总开关"provenance。
cat > "${TMP}/reload_enable_child.sh" <<'SH'
source "$1" >/dev/null 2>&1
source "$2" >/dev/null 2>&1
load_config >/dev/null 2>&1
MODULE_KEY=(cnao nmstate vm_support)
MODULE_TOGGLE=(CNAO_ENABLED NMSTATE_ENABLED VM_SUPPORT_ENABLED)
MODULE_DEFAULT=(0 0 0)
module_index() {
    local k="$1" i
    for i in "${!MODULE_KEY[@]}"; do
        [ "${MODULE_KEY[$i]}" = "${k}" ] && { printf "%s" "${i}"; return 0; }
    done
    return 1
}
_ENABLE_DEPLOY_KEYS=""; _ENABLE_DRY_RUN=0; _ENABLE_PERSIST_WROTE=0
source "$3"
[ -n "$4" ] && _enable_persist "$4"
printf "VARS=%s,%s,%s MARK=[%s]\n" "${VM_SUPPORT_ENABLED}" "${CNAO_ENABLED}" "${NMSTATE_ENABLED}" "${CUBESTACK_VM_INHERITED_TOGGLES:-}"
SH
vm_reload_run() {  # <conf> <keys-or-empty>
    CLUSTER_CONF="$1" LOG_VERBOSE=0 bash -c '
        source "$1" >/dev/null 2>&1
        set -a; load_config >/dev/null 2>&1; set +a
        bash "$2" "$1" "$3" "$4" "$5"
    ' _ "${LIB}" "${TMP}/reload_enable_child.sh" "${LIB_MODULE}" "${TMP}/enable_persist_fn.sh" "$2" 2>&1 | tail -1
}

CONF_R1="${TMP}/vm-reload-base.conf"; mk_vm_conf "${CONF_R1}" "VM_SUPPORT_ENABLED=false"
out="$(vm_reload_run "${CONF_R1}" "")"
chk "重载保留继承标记(总开关关)" "$out" "VARS=false,false,false MARK=[CNAO_ENABLED NMSTATE_ENABLED]"

CONF_R2="${TMP}/vm-reload-enable-vm.conf"; mk_vm_conf "${CONF_R2}" "VM_SUPPORT_ENABLED=false"
out="$(vm_reload_run "${CONF_R2}" vm_support)"
chk_contains "重载后 --enable vm_support 启用继承子开关" "VARS=true,true,true MARK=[CNAO_ENABLED NMSTATE_ENABLED]" "$out"
chk "重载后写 VM_SUPPORT_ENABLED=true" "$(grep -c '^VM_SUPPORT_ENABLED=true' "${CONF_R2}")" "1"

CONF_R3="${TMP}/vm-reload-enable-cnao.conf"; mk_vm_conf "${CONF_R3}" "VM_SUPPORT_ENABLED=true"
out="$(vm_reload_run "${CONF_R3}" cnao)"
chk_contains "重载后 --enable cnao 将继承 true 落盘" "VARS=true,true,true MARK=[NMSTATE_ENABLED]" "$out"
chk "重载后写 CNAO_ENABLED=true" "$(grep -c '^CNAO_ENABLED=true' "${CONF_R3}")" "1"

CONF_R4="${TMP}/vm-reload-explicit.conf"
mk_vm_conf "${CONF_R4}" "VM_SUPPORT_ENABLED=true" "CNAO_ENABLED=false"
out="$(vm_reload_run "${CONF_R4}" "")"
chk "重载保留显式子开关覆盖" "$out" "VARS=true,false,true MARK=[NMSTATE_ENABLED]"

CONF_R5="${TMP}/vm-reload-optout.conf"
mk_vm_conf "${CONF_R5}" "VM_SUPPORT_ENABLED=false" "CNAO_ENABLED=false"
out="$(vm_reload_run "${CONF_R5}" vm_support)"
chk_contains "重载后 --enable vm_support 保留显式 opt-out" "VARS=true,false,true MARK=[NMSTATE_ENABLED]" "$out"

# 子进程显式导出覆盖(与继承值不同)必须保留并退出继承标记
CONF_R6="${TMP}/vm-reload-child-override.conf"; mk_vm_conf "${CONF_R6}" "VM_SUPPORT_ENABLED=false"
out="$(CLUSTER_CONF="${CONF_R6}" LOG_VERBOSE=0 bash -c '
    source "$1" >/dev/null 2>&1
    set -a; load_config >/dev/null 2>&1; set +a
    CNAO_ENABLED=true bash "$2" "$1" "$3" "$4" ""
' _ "${LIB}" "${TMP}/reload_enable_child.sh" "${LIB_MODULE}" "${TMP}/enable_persist_fn.sh" 2>&1 | tail -1)"
chk "子进程显式覆盖不被继承标记覆盖" "$out" "VARS=false,true,false MARK=[NMSTATE_ENABLED]"

# 显式覆盖值恰好等于继承值(同为 false)也必须保留, 不能靠值相等推断继承
CONF_R7="${TMP}/vm-reload-equal-false-cnao.conf"; mk_vm_conf "${CONF_R7}" "VM_SUPPORT_ENABLED=false"
out="$(CLUSTER_CONF="${CONF_R7}" LOG_VERBOSE=0 bash -c '
    source "$1" >/dev/null 2>&1
    set -a; load_config >/dev/null 2>&1; set +a
    CNAO_ENABLED=false bash "$2" "$1" "$3" "$4" vm_support
' _ "${LIB}" "${TMP}/reload_enable_child.sh" "${LIB_MODULE}" "${TMP}/enable_persist_fn.sh" 2>&1 | tail -1)"
chk_contains "显式 CNAO_ENABLED=false(=继承值)启用总开关后仍禁用" "VARS=true,false,true MARK=[NMSTATE_ENABLED]" "$out"

CONF_R8="${TMP}/vm-reload-equal-false-nmstate.conf"; mk_vm_conf "${CONF_R8}" "VM_SUPPORT_ENABLED=false"
out="$(CLUSTER_CONF="${CONF_R8}" LOG_VERBOSE=0 bash -c '
    source "$1" >/dev/null 2>&1
    set -a; load_config >/dev/null 2>&1; set +a
    NMSTATE_ENABLED=false bash "$2" "$1" "$3" "$4" vm_support
' _ "${LIB}" "${TMP}/reload_enable_child.sh" "${LIB_MODULE}" "${TMP}/enable_persist_fn.sh" 2>&1 | tail -1)"
chk_contains "显式 NMSTATE_ENABLED=false(=继承值)启用总开关后仍禁用" "VARS=true,true,false MARK=[CNAO_ENABLED]" "$out"

# 继承派生子开关只在本进程生效, 不导出到子进程环境(避免被误当显式值)
out="$(CLUSTER_CONF="${CONF_R1}" LOG_VERBOSE=0 bash -c '
    source "$1" >/dev/null 2>&1
    set -a; load_config >/dev/null 2>&1; set +a
    env | grep -E "^(CNAO_ENABLED|NMSTATE_ENABLED)=" || true
' _ "${LIB}" 2>&1 | tail -1)"
chk "继承派生子开关不导出到子进程环境" "$out" ""

exit "${fail}"
