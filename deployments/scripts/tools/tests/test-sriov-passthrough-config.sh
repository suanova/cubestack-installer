#!/bin/bash
# test-sriov-passthrough-config.sh — GPU 直通(MetaX vendor stack + KubeVirt whitelist)离线回归
set -uo pipefail
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../../.." && pwd)"
DEPLOY="${REPO_ROOT}/deployments/scripts/deploy-cluster.sh"
MOD="${REPO_ROOT}/deployments/scripts/modules/03_addon/55_sriov_passthrough.sh"
VMOD="${REPO_ROOT}/deployments/scripts/modules/03_addon/56_verify_sriov_passthrough.sh"
METAX="${REPO_ROOT}/deployments/scripts/modules/03_addon/06_metax_gpu.sh"
BASE="${REPO_ROOT}/versions/base.yaml"
GROUPFILE="${REPO_ROOT}/versions/groups.yaml"
DEFAULTS="${REPO_ROOT}/deployments/config/cluster.defaults.conf"
EXAMPLE="${REPO_ROOT}/deployments/config/cluster.conf.example"
LIB="${REPO_ROOT}/deployments/scripts/lib-common.sh"
TMP="$(mktemp -d)"; trap 'rm -rf "${TMP}"' EXIT
fail=0
chk() { if [ "$2" = "$3" ]; then echo "  ok  $1"; else echo "  FAIL $1: 期望[$3] 实际[$2]"; fail=1; fi; }
chk_contains() { if [[ "$3" == *"$2"* ]]; then echo "  ok  $1"; else echo "  FAIL $1: 未包含 [$2]"; fail=1; fi; }
chk_absent() { if [[ "$3" != *"$2"* ]]; then echo "  ok  $1"; else echo "  FAIL $1: 不应包含 [$2]"; fail=1; fi; }
plan_has() { printf '%s\n' "$2" | sed -n 's/^.*本次执行模块: //p' | tr ' ' '\n' | grep -qx "$1"; }

mk_conf() {  # <path> [extra]
    local f="$1"; shift
    cat > "${f}" <<'CONF'
NODES=("master,m1,192.0.2.1,root,-" "worker,w1,192.0.2.2,root,-")
SSH_DEFAULT_PASSWORD="dummy"
CEPH_MODE=none
VM_SUPPORT_ENABLED=true
VM_HOSTS="w1"
METAX_GPU_ENABLED=true
NVIDIA_GPU_OPERATOR_ENABLED=false
T_HEAD_PPU_ENABLED=false
MULTUS_ENABLED=true
NETSHOOT_ENABLED=false
CONF
    [ "$#" -gt 0 ] && printf '%s\n' "$@" >> "${f}"
    return 0
}
plan() { local c="$1"; shift; CLUSTER_CONF="${c}" LOG_VERBOSE=0 bash "${DEPLOY}" "$@" 2>&1; }

echo "== ① 默认 no-op(开关关闭) =="
CONF_OFF="${TMP}/off.conf"; mk_conf "${CONF_OFF}"
out="$(plan "${CONF_OFF}" --list)"
for m in sriov_passthrough verify_sriov_passthrough; do
    if plan_has "$m" "$out"; then echo "  FAIL 默认计划不应含 $m"; fail=1; else echo "  ok  默认计划不含 $m"; fi
done
chk_contains "默认不进入执行计划" "SRIOV_PASSTHROUGH_ENABLED" "$(plan "${CONF_OFF}" --list-steps --verbose)"

echo "== ② 打开开关后的调度 / 顺序 =="
CONF_ON="${TMP}/on.conf"; mk_conf "${CONF_ON}" "SRIOV_PASSTHROUGH_ENABLED=true"
out="$(plan "${CONF_ON}" --list)"
if plan_has sriov_passthrough "$out"; then echo "  ok  计划含 sriov_passthrough"; else echo "  FAIL 计划缺 sriov_passthrough"; fail=1; fi
_plan_seq="$(printf '%s\n' "${out}" | sed -n 's/^.*本次执行模块: //p' | tr ' ' '\n')"
_pm_line="$(printf '%s\n' "${_plan_seq}" | grep -nx 'platform_modules' | head -1 | cut -d: -f1)"
_sv_line="$(printf '%s\n' "${_plan_seq}" | grep -nx 'sriov_passthrough' | head -1 | cut -d: -f1)"
chk "sriov 排在 platform_modules 之后" "yes" \
    "$([ -n "${_pm_line}" ] && [ -n "${_sv_line}" ] && [ "${_pm_line}" -lt "${_sv_line}" ] && echo yes || echo no)"
chk_contains "verbose 显示开关" "SRIOV_PASSTHROUGH_ENABLED=true" "$(plan "${CONF_ON}" --list-steps --verbose)"

echo "== ③ 模块元数据 / 结构边界 =="
for k in "MODULE: sriov_passthrough" "PHASE: addon" "DEFAULT: 0" "REPEAT: 1" \
         "TOGGLE: SRIOV_PASSTHROUGH_ENABLED" "UNINSTALL: 1" \
         "REQUIRES: metax_gpu vm_support k8s_deploy"; do
    chk_contains "模块头 ${k}" "${k}" "$(cat "${MOD}")"
done
chk_contains "卸载分支位于开关判断之前" "yes" \
    "$([ "$(grep -n 'CUBESTACK_MODULE_ACTION.*uninstall' "${MOD}" | head -1 | cut -d: -f1)" \
        -lt "$(grep -n 'bool_normalize "${SRIOV_PASSTHROUGH_ENABLED' "${MOD}" | head -1 | cut -d: -f1)" ] && echo yes || echo no)"
chk_contains "verify 模块头" "MODULE: verify_sriov_passthrough" "$(cat "${VMOD}")"
chk_contains "verify 以总开关为门禁" 'bool_normalize "${SRIOV_PASSTHROUGH_ENABLED:-false}"' "$(cat "${VMOD}")"

echo "== ④ 架构边界: 无 SR-IOV operator / 无 NIC-RoCE / 无外部资源清扫 =="
for f in "${MOD}" "${VMOD}"; do
    chk_absent "$(basename "$f"): 无 SR-IOV operator" "sriov-network-operator" "$(cat "$f")"
    chk_absent "$(basename "$f"): 无 helm/skopeo 安装" "helm upgrade" "$(cat "$f")"
    chk_absent "$(basename "$f"): 无 SriovNetworkNodePolicy" "sriovnetworknodepolicy" "$(cat "$f")"
    chk_absent "$(basename "$f"): 无 CRD 删除" "delete_crd_with_finalizer_cleanup" "$(cat "$f")"
    chk_absent "$(basename "$f"): 无网卡 PF/RoCE 配置" "SRIOV_PF_NAMES" "$(cat "$f")"
    chk_absent "$(basename "$f"): 无 linkType/isRdma" "SRIOV_LINK_TYPE" "$(cat "$f")"
    chk_absent "$(basename "$f"): 无 lspci 自动扫描" "sudo lspci" "$(cat "$f")"
done
chk_absent "55 不 patch MetaX ClusterOperator" "patch clusteroperator" "$(cat "${MOD}")"
chk_absent "55 不清 MetaX virtDriver" 'vendor":{"virtDriver"' "$(cat "${MOD}")"
chk_contains "55 读取 MetaX ClusterOperator 校验就绪" 'get clusteroperator "${METAX_CO}"' "$(cat "${MOD}")"
chk_absent "56 不硬编码 9999 selector 前缀" '.startswith("9999:")' "$(cat "${VMOD}")"
chk_absent "56 不检查 SR-IOV NodeState/operator" "sriovnetworknodestate" "$(cat "${VMOD}")"
chk_contains "56 断言 vendorID=0x9999 等字段" '"vendorID": "0x9999"' "$(cat "${VMOD}")"
chk_contains "56 断言 metax-tech.com 域" '"domain": "metax-tech.com"' "$(cat "${VMOD}")"
chk_contains "56 断言 vfio-gpu allocatable" 'allocatable' "$(cat "${VMOD}")"
chk_contains "56 断言设备插件归属函数" '_verify_metax_device_plugin_owner' "$(cat "${VMOD}")"
chk_contains "56 断言 devicePlugin.deploy" 'spec.devicePlugin.deploy' "$(cat "${VMOD}")"
chk_contains "56 校验 daemonsets(pods) 归属" 'get daemonsets -o json' "$(cat "${VMOD}")"
chk_contains "56 校验目标节点设备插件 Pod Ready" '目标节点缺少 MetaX 设备插件' "$(cat "${VMOD}")"
_jsonpath_remote="jsonpath='{.status.addresses[?(@.type==\\\"InternalIP\\\")].address}'"
chk_contains "06 InternalIP jsonpath 保留远端引号" "${_jsonpath_remote}" "$(cat "${METAX}")"
chk_contains "56 InternalIP jsonpath 保留远端引号" "${_jsonpath_remote}" "$(cat "${VMOD}")"

echo "== ⑤ MetaX vendor stack 单 writer(06_metax_gpu.sh) =="
chk_contains "MetaX 模块支持显式 vfio vendor 字段" '--set "vendor.vendorID=0x9999"' "$(cat "${METAX}")"
chk_contains "MetaX 模块写 domain" '--set "vendor.domain=metax-tech.com"' "$(cat "${METAX}")"
chk_contains "MetaX 模块写 charDev" '--set "vendor.charDev=mxcd"' "$(cat "${METAX}")"
chk_contains "MetaX 模块写 driver" '--set "vendor.driver=metax"' "$(cat "${METAX}")"
chk_contains "MetaX 模块写 virtDriver" '--set "vendor.virtDriver=${_METAX_VIRT_DRIVER}"' "$(cat "${METAX}")"
chk_contains "MetaX 模块解析 K8s node name" 'metax_vfio_targets_resolve' "$(cat "${METAX}")"
chk_contains "MetaX 模块用共享 gpus 解析" 'metax_vfio_gpus_resolve' "$(cat "${METAX}")"
chk_contains "MetaX 模块校验 gpus 非空/格式" 'METAX_VFIO_GPUS=${_raw} 非法' "$(cat "${LIB}")"
chk_contains "lib-common 共享 gpus 解析" 'metax_vfio_gpus_resolve()' "$(cat "${LIB}")"
chk_contains "defaults gpus 未设置才默认 all" 'METAX_VFIO_GPUS="${METAX_VFIO_GPUS-all}"' "$(cat "${DEFAULTS}")"
chk_absent "defaults gpus 不吞显式空值" 'METAX_VFIO_GPUS="${METAX_VFIO_GPUS:-all}"' "$(cat "${DEFAULTS}")"
chk_contains "MetaX 模块写 vfioConfig" 'driver:\n  vfioConfig:\n' "$(cat "${METAX}")"
chk_contains "MetaX 模块默认清空 vfio 样例" 'vfioConfig: []' "$(cat "${METAX}")"
chk_absent "MetaX 模块无旧 32 模块提示" "由 32 模块稍后 patch" "$(cat "${METAX}")"
chk_contains "MetaX 模块校验目标节点有沐曦 PCI" '未发现 MetaX PCI 设备(vendor 0x9999)' "$(cat "${METAX}")"
chk_contains "MetaX 模块按开关切换期望资源" '_METAX_EXPECTED_RESOURCE="metax-tech.com/vfio-gpu"' "$(cat "${METAX}")"
chk_contains "lib-common 共享节点解析" 'metax_vfio_targets_resolve()' "$(cat "${LIB}")"

echo "== ⑥ KubeVirt 白名单: 显式 selector / 开关归一化 / 所有权 =="
chk_contains "55 要求显式 selector" '需要显式设置 KUBEVIRT_PCI_VENDOR_SELECTOR' "$(cat "${MOD}")"
chk_contains "55 校验 selector 格式" '^[0-9A-Fa-f]{4}:[0-9A-Fa-f]{4}$' "$(cat "${MOD}")"
chk_contains "55 归一化 KubeVirt 开关(安装)" 'bool_normalize "${KUBEVIRT_PERMITTED_HOST_DEVICES_ENABLED:-true}"' "$(cat "${MOD}")"
chk_contains "verify 归一化 KubeVirt 开关" 'bool_normalize "${KUBEVIRT_PERMITTED_HOST_DEVICES_ENABLED:-true}"' "$(cat "${VMOD}")"
_uninst_l="$(grep -n 'CUBESTACK_MODULE_ACTION.*uninstall' "${MOD}" | head -1 | cut -d: -f1)"
_install_l="$(grep -n '总开关 / 前置校验' "${MOD}" | head -1 | cut -d: -f1)"
chk "55 卸载不按 KUBEVIRT_PERMITTED_HOST_DEVICES_ENABLED 跳过清理" "no" \
    "$(sed -n "${_uninst_l},$((_install_l-1))p" "${MOD}" | grep -q 'KUBEVIRT_PERMITTED_HOST_DEVICES_ENABLED' && echo yes || echo no)"
chk_contains "55 支持 externalResourceProvider 开关" 'KUBEVIRT_HOST_DEVICE_EXTERNAL_PROVIDER' "$(cat "${MOD}")"
chk_contains "55 等 MetaX stack 就绪" '_metax_stack_ready' "$(cat "${MOD}")"
chk_contains "55 等 vfio-gpu allocatable" 'allocatable %s=%s(期望 >0)' "$(cat "${MOD}")"
chk_contains "55 先写 installing 登记" 'record_installed_component sriov_passthrough installing' "$(cat "${MOD}")"
chk_contains "55 校验登记可读回" 'component_is_recorded sriov_passthrough' "$(cat "${MOD}")"
chk_contains "55 卸载保留所有权门禁" 'component_is_recorded sriov_passthrough || _rec_rc=$?' "$(cat "${MOD}")"
_intent_line="$(grep -nF 'record_installed_component sriov_passthrough installing' "${MOD}" | head -1 | cut -d: -f1)"
_chk_line="$(grep -nF 'component_is_recorded sriov_passthrough || _rec_rc=$?' "${MOD}" | tail -1 | cut -d: -f1)"
_patch_line="$(grep -nF '_apply_kubevirt_host_devices "${SELECTORS[@]}"' "${MOD}" | head -1 | cut -d: -f1)"
chk "安装登记顺序: installing → 读回校验 → patch" "yes" \
    "$([ -n "${_intent_line}" ] && [ -n "${_chk_line}" ] && [ -n "${_patch_line}" ] \
        && [ "${_intent_line}" -lt "${_chk_line}" ] && [ "${_chk_line}" -lt "${_patch_line}" ] && echo yes || echo no)"
chk_contains "55 强制 KubeVirt 白名单最小权限" 'externalResourceProvider' "$(cat "${MOD}")"
chk_contains "56 校验显式 selector 集合" '未配置 selector' "$(cat "${VMOD}")"
chk_contains "docs 说明架构决策/无 SR-IOV operator" '不包含 SR-IOV Network Operator' "$(cat "${REPO_ROOT}/docs/sriov-metax-passthrough.md")"
chk_contains "docs 说明显式 selector" 'KUBEVIRT_PCI_VENDOR_SELECTOR' "$(cat "${REPO_ROOT}/docs/sriov-metax-passthrough.md")"
chk_contains "docs 说明 partial install 手工恢复" '中断' "$(cat "${REPO_ROOT}/docs/sriov-metax-passthrough.md")"

echo "== ⑦ 已移除资产/版本组 =="
[ ! -e "${REPO_ROOT}/deployments/cubestack-addon/sriov/sriov-network-operator-chart-1.7.0.tgz" ] \
    && echo "  ok  vendored SR-IOV chart 已移除" || { echo "  FAIL vendored chart 仍存在"; fail=1; }
[ ! -e "${REPO_ROOT}/deployments/offline-files/sriov/README.md" ] \
    && echo "  ok  offline-files/sriov README 已移除" || { echo "  FAIL offline-files/sriov README 仍存在"; fail=1; }
chk_absent "base 无 sriov 镜像组" 'key: sriov:' "$(cat "${BASE}")"
chk_absent "groups 无 sriov 组" "  sriov:" "$(cat "${GROUPFILE}")"

echo "== ⑧ 配置声明 =="
chk_contains "example 声明总开关" 'SRIOV_PASSTHROUGH_ENABLED="${SRIOV_PASSTHROUGH_ENABLED:-false}"' "$(cat "${EXAMPLE}")"
chk_absent "defaults 不重复总开关" 'SRIOV_PASSTHROUGH_ENABLED=' "$(cat "${DEFAULTS}")"
chk_absent "defaults 无 SR-IOV operator 版本" 'SRIOV_VERSION=' "$(cat "${DEFAULTS}")"
chk_absent "defaults 无网卡 PF 变量" 'SRIOV_PF_NAMES=' "$(cat "${DEFAULTS}")"
chk_absent "defaults 无 master placement 变量" 'SRIOV_MASTER_PLACEMENT=' "$(cat "${DEFAULTS}")"
for v in METAX_VIRT_DRIVER METAX_VFIO_NODES \
         SRIOV_POLICY_NODES METAX_VFIO_GPUS METAX_VFIO_READY_TIMEOUT \
         KUBEVIRT_NAMESPACE KUBEVIRT_PERMITTED_HOST_DEVICES_ENABLED \
         KUBEVIRT_PCI_VENDOR_SELECTOR KUBEVIRT_HOST_DEVICE_EXTERNAL_PROVIDER \
         KUBEVIRT_CR_WAIT_TIMEOUT; do
    chk_contains "defaults 声明 ${v}" "${v}=" "$(cat "${DEFAULTS}")"
done
_dups="$(grep -oE '^[A-Za-z_][A-Za-z0-9_]*=' "${DEFAULTS}" | sort | uniq -d)"
chk "defaults 单文件无重复赋值" "${_dups:-none}" "none"
for _f in "${MOD}" "${VMOD}" "${METAX}" "${DEFAULTS}" "${REPO_ROOT}/docs/sriov-metax-passthrough.md"; do
    chk_absent "$(basename "$_f"): 无 SRIOV_RESOURCE_PREFIX 覆盖" "SRIOV_RESOURCE_PREFIX" "$(cat "$_f")"
    chk_absent "$(basename "$_f"): 无 SRIOV_RESOURCE_NAME 覆盖" "SRIOV_RESOURCE_NAME" "$(cat "$_f")"
done
_dups2="$(grep -oE '^[A-Za-z_][A-Za-z0-9_]*=' "${EXAMPLE}" | sort | uniq -d)"
chk "example 单文件无重复赋值" "${_dups2:-none}" "none"

echo "== ⑧b 行为回归: MetaX 就绪校验 / KubeVirt 白名单 patch(桩) =="
_BH="${TMP}/behav"; mkdir -p "${_BH}"
{
    cat <<'HARNESS'
set -euo pipefail
err(){ echo "ERR:$*" >&2; }
warn(){ :; }
RESOURCE="metax-tech.com/vfio-gpu"
METAX_NS="metax-operator"; METAX_CO="cluster-operator"; KUBEVIRT_NS="kubevirt"
METAX_VIRT_DRIVER="vfio-pci"; METAX_VFIO_GPUS_EFF="all"; _KV_EXT_PROVIDER="true"
K="kubectl"
NODE_NAMES=("node1" "node2")
KUBEVIRT_JSON='{"spec":{"configuration":{"permittedHostDevices":{"pciHostDevices":[{"pciVendorSelector":"10de:1234","resourceName":"other"}]}}}}'
CR_JSON='{"spec":{"vendor":{"vendorID":"0x9999","domain":"metax-tech.com","charDev":"mxcd","driver":"metax","virtDriver":"vfio-pci"},"driver":{"cmInit":{"vfio":{"vfio":"- nodeName: node1\n  gpus: \"all\"\n- nodeName: node2\n  gpus: \"all\"\n"}}}}}'
NODES_JSON='{"items":[{"metadata":{"name":"node1"},"status":{"allocatable":{"metax-tech.com/vfio-gpu":"8"}}},{"metadata":{"name":"node2"},"status":{"allocatable":{"metax-tech.com/vfio-gpu":"8"}}}]}'
PATCHFILE=""
SSH(){
  local cmd="$*"
  case "$cmd" in
    *"get kubevirt kubevirt -o json"*)
       if [ -s "${PATCHFILE}" ]; then cat "${PATCHFILE}"; else printf '%s' "${KUBEVIRT_JSON}"; fi ;;
    *"patch kubevirt kubevirt"*) cat > "${PATCHFILE}" ;;
    *"get clusteroperator"*) printf '%s' "${CR_JSON}" ;;
    *"get nodes -o json"*) printf '%s' "${NODES_JSON}" ;;
    *) return 0 ;;
  esac
}
HARNESS
    awk '/^_sriov_csv_to_list\(\)/,/^}/' "${MOD}"
    awk '/^_remove_kubevirt_host_devices\(\)/,/^}/' "${MOD}"
    awk '/^_apply_kubevirt_host_devices\(\)/,/^}/' "${MOD}"
    awk '/^_metax_stack_ready\(\)/,/^}/' "${MOD}"
    cat <<'TALLY'
PATCHFILE="$(dirname "$0")/patch.json"
_metax_stack_ready
_apply_kubevirt_host_devices "9999:4001" "9999:4000"
python3 - "${PATCHFILE}" <<'PY'
import json,sys
d=json.load(open(sys.argv[1]))
items=d["spec"]["configuration"]["permittedHostDevices"]["pciHostDevices"]
by={x.get("pciVendorSelector"):x for x in items}
assert by["9999:4001"]["resourceName"]=="metax-tech.com/vfio-gpu"
assert by["9999:4001"]["externalResourceProvider"] is True
assert "9999:4000" in by and "10de:1234" in by
PY
_remove_kubevirt_host_devices
python3 - "${PATCHFILE}" <<'PY'
import json,sys
d=json.load(open(sys.argv[1]))
items=d["spec"]["configuration"]["permittedHostDevices"]["pciHostDevices"]
assert all(x.get("resourceName")!="metax-tech.com/vfio-gpu" for x in items)
assert any(x.get("resourceName")=="other" for x in items)
PY
NODES_JSON='{"items":[]}'
if _metax_stack_ready >/dev/null 2>&1; then exit 1; fi
TALLY
} > "${_BH}/harness.sh"
if bash "${_BH}/harness.sh" >/dev/null 2>&1; then
    echo "  ok  MetaX 就绪校验 + KubeVirt whitelist apply/remove 行为"
else
    echo "  FAIL MetaX/KubeVirt 行为回归"; fail=1
fi

echo "== ⑧c 行为回归: 56 MetaX 设备插件归属(桩) =="
_BV="${TMP}/behav56"; mkdir -p "${_BV}"
{
    cat <<'HARNESS'
set -euo pipefail
err(){ echo "ERR:$*" >&2; }
warn(){ :; }
ok(){ :; }
say(){ :; }
RESOURCE="metax-tech.com/vfio-gpu"
METAX_NS="metax-operator"
K="kubectl"
NODE_NAMES=("node1" "node2")
CR_JSON='{"spec":{"devicePlugin":{"deploy":true,"image":{"name":"gpu-device"}}}}'
DS_JSON='{"items":[{"metadata":{"name":"metax-gpu-device"},"spec":{"template":{"spec":{"containers":[{"image":"registry.example:5000/metax/gpu-device:0.15.3"}]}}}}]}'
PODS_JSON='{"items":[{"metadata":{"name":"metax-gpu-device-a","ownerReferences":[{"kind":"DaemonSet","name":"metax-gpu-device"}]},"spec":{"nodeName":"node1","containers":[{"image":"registry.example:5000/metax/gpu-device:0.15.3"}]},"status":{"phase":"Running","conditions":[{"type":"Ready","status":"True"}]}},{"metadata":{"name":"metax-gpu-device-b","ownerReferences":[{"kind":"DaemonSet","name":"metax-gpu-device"}]},"spec":{"nodeName":"node2","containers":[{"image":"registry.example:5000/metax/gpu-device:0.15.3"}]},"status":{"phase":"Running","conditions":[{"type":"Ready","status":"True"}]}}]}'
SSH(){
  local cmd="$*"
  case "$cmd" in
    *"get daemonsets -o json"*) printf '%s' "${DS_JSON}" ;;
    *"get pods -o json"*) printf '%s' "${PODS_JSON}" ;;
    *) return 1 ;;
  esac
}
HARNESS
    awk '/^_verify_metax_device_plugin_owner\(\)/,/^}/' "${VMOD}"
    cat <<'TALLY'
_verify_metax_device_plugin_owner "${CR_JSON}"
# 1) 非 MetaX stack 镜像的 DaemonSet 必须失败
DS_JSON='{"items":[{"metadata":{"name":"metax-gpu-device"},"spec":{"template":{"spec":{"containers":[{"image":"evil.example/other/plugin:1"}]}}}}]}'
if _verify_metax_device_plugin_owner "${CR_JSON}" >/dev/null 2>&1; then exit 1; fi
DS_JSON='{"items":[{"metadata":{"name":"metax-gpu-device"},"spec":{"template":{"spec":{"containers":[{"image":"registry.example:5000/metax/gpu-device:0.15.3"}]}}}}]}'
# 2) 目标节点缺设备插件 Ready Pod 必须失败
PODS_JSON='{"items":[]}'
if _verify_metax_device_plugin_owner "${CR_JSON}" >/dev/null 2>&1; then exit 1; fi
# 3) devicePlugin.deploy=false 必须失败
CR_JSON='{"spec":{"devicePlugin":{"deploy":false,"image":{"name":"gpu-device"}}}}'
if _verify_metax_device_plugin_owner "${CR_JSON}" >/dev/null 2>&1; then exit 1; fi
TALLY
} > "${_BV}/harness.sh"
if bash "${_BV}/harness.sh" >/dev/null 2>&1; then
    echo "  ok  MetaX 设备插件归属: 正常通过 / 非 MetaX 镜像 / 缺 Ready Pod / deploy=false 均失败"
else
    echo "  FAIL MetaX 设备插件归属行为回归"; fail=1
fi

echo "== ⑧d 行为回归: metax_vfio_gpus_resolve =="
{
    printf 'set -euo pipefail\nerr(){ echo "ERR:$*" >&2; }\n'
    awk '/^metax_vfio_gpus_resolve\(\)/,/^}/' "${LIB}"
    cat <<'TALLY'
unset METAX_VFIO_GPUS
[ "$(metax_vfio_gpus_resolve)" = "all" ]
METAX_VFIO_GPUS=""
if metax_vfio_gpus_resolve >/dev/null 2>&1; then exit 1; fi
METAX_VFIO_GPUS="   "
if metax_vfio_gpus_resolve >/dev/null 2>&1; then exit 1; fi
METAX_VFIO_GPUS=" all "
[ "$(metax_vfio_gpus_resolve)" = "all" ]
METAX_VFIO_GPUS="0, 1,2"
[ "$(metax_vfio_gpus_resolve)" = "0,1,2" ]
METAX_VFIO_GPUS="0,,1"
if metax_vfio_gpus_resolve >/dev/null 2>&1; then exit 1; fi
TALLY
} > "${TMP}/gpus-harness.sh"
if bash "${TMP}/gpus-harness.sh" >/dev/null 2>&1; then
    echo "  ok  gpus: 未设置=all / 显式空与非法失败 / 空白归一化"
else
    echo "  FAIL gpus 解析行为回归"; fail=1
fi

echo "== ⑧e 行为回归: 节点解析循环不被 SSH 吞 stdin =="
{
    cat <<'HARNESS'
set -euo pipefail
err(){ echo "ERR:$*" >&2; }
K="kubectl"
node_ip_by_hostname(){ return 1; }
vm_hosts_resolve(){ return 1; }
SSH(){
    cat >/dev/null 2>&1 || true   # 模拟未关闭 stdin 的 ssh 吞掉调用方 stdin
    case " $* " in
        *" get node "*)
            case "${!#}" in node1|node2) return 0 ;; *) return 1 ;; esac ;;
        *) return 1 ;;
    esac
}
HARNESS
    awk '/^k8s_node_name_for_host\(\)/,/^}/' "${LIB}"
    awk '/^metax_vfio_targets_resolve\(\)/,/^}/' "${LIB}"
    cat <<'TALLY'
METAX_VFIO_NODES="node1,node2"
out="$(metax_vfio_targets_resolve)"
[ "${out}" = $'node1\nnode2' ] || { echo "expected both nodes, got: ${out}" >&2; exit 1; }
METAX_VFIO_NODES="node1,missing"
if out="$(metax_vfio_targets_resolve 2>/dev/null)"; then
    echo "missing node was not rejected: ${out}" >&2; exit 1
fi
TALLY
} > "${TMP}/stdin-harness.sh"
if bash "${TMP}/stdin-harness.sh" >/dev/null 2>&1; then
    echo "  ok  节点解析循环: 两个目标均解析 / 缺失节点被拒绝"
else
    echo "  FAIL 节点解析循环 stdin 行为回归"; fail=1
fi

echo "== ⑨ 版本基线自检 =="
if python3 "${REPO_ROOT}/deployments/scripts/tools/validate-base-baseline.py" >/dev/null 2>&1; then
    echo "  ok  validate-base-baseline"
else
    echo "  FAIL validate-base-baseline"; fail=1
fi
if python3 "${REPO_ROOT}/deployments/scripts/tools/k8s/sync-versions.py" --root "${REPO_ROOT}" --check >/dev/null 2>&1; then
    echo "  ok  sync-versions --check"
else
    echo "  FAIL sync-versions --check(defaults 生成块未同步)"; fail=1
fi

exit "${fail}"
