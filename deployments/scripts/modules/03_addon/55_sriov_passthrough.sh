#!/bin/bash
# ============================================================
# MODULE: sriov_passthrough
# DESC: MetaX GPU vfio 直通收尾: 等 MetaX vendor stack 就绪 → patch KubeVirt permittedHostDevices(不含 SR-IOV operator)
# PHASE: addon
# DEFAULT: 0
# REPEAT: 1
# TOGGLE: SRIOV_PASSTHROUGH_ENABLED
# UNINSTALL: 1
# REQUIRES: metax_gpu vm_support k8s_deploy
# 说明:
#   · 架构归属(2026-12-28 决策): MetaX 直通由 MetaX vendor GPU stack 负责, 06_metax_gpu.sh 是
#     ClusterOperator(vendor 字段 / virtDriver=vfio-pci / driver.vfioConfig)的唯一 writer;
#     本模块不安装 SR-IOV Network Operator、不建 SriovNetworkNodePolicy、不改 MetaX CR,
#     也不处理网卡/RoCE VF(无功能需要 RoCE VF)。
#   · 本模块只负责:
#       1) 校验 MetaX vendor stack 已下发到目标节点且 metax-tech.com/vfio-gpu allocatable>0;
#       2) patch KubeVirt permittedHostDevices 白名单。selector 必须显式配置
#          (KUBEVIRT_PCI_VENDOR_SELECTOR, 如 MetaX MXC500 用 9999:4001; 不做 lspci 自动扫描),
#          externalResourceProvider 由 KUBEVIRT_HOST_DEVICE_EXTERNAL_PROVIDER 控制(默认 true)。
#   · 依赖 VM_SUPPORT_ENABLED=true 与 METAX_GPU_ENABLED=true; SRIOV_PASSTHROUGH_ENABLED=false
#     完全 no-op。REPEAT:1 幂等; 排在平台层(54)之后, KubeVirt CR 未就绪时等待
#     KUBEVIRT_CR_WAIT_TIMEOUT(默认 120s); 仍缺失则跳过且不写安装登记(就绪后重跑自动补齐)。
#   · 所有权: patch KubeVirt 前先写 installing 登记并校验可读回(中断后可卸载清理);
#     uninstall 只移除 KubeVirt permittedHostDevices 中 resourceName 为本模块资源名的条目,
#     不改 MetaX ClusterOperator(MetaX 配置归 metax_gpu 所有)。
#   · 节点 IOMMU/ACS/vfio-pci 内核前置不在模块范围(节点 OS 配置; verify 只告警)。
# 数据源: cluster.conf (SRIOV_RESOURCE_* / METAX_VFIO_* / KUBEVIRT_* / VM_HOSTS)
# 用法:   sudo ./deploy-cluster.sh --steps sriov_passthrough
# ============================================================
set -euo pipefail

# shellcheck source=lib-common.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/../../lib-common.sh"
load_config

RES_PREFIX="${SRIOV_RESOURCE_PREFIX:-metax-tech.com}"
RES_NAME="${SRIOV_RESOURCE_NAME:-vfio-gpu}"
RESOURCE="${RES_PREFIX}/${RES_NAME}"
METAX_NS="${METAX_NAMESPACE:-metax-operator}"
METAX_CO="cluster-operator"
KUBEVIRT_NS="${KUBEVIRT_NAMESPACE:-kubevirt}"
METAX_VIRT_DRIVER="${METAX_VIRT_DRIVER:-vfio-pci}"
METAX_VFIO_GPUS_EFF="$(printf '%s' "${METAX_VFIO_GPUS:-all}" | tr -d '[:space:]')"

_sriov_csv_to_list() {  # <csv> [validate-regex] → 每行一项(trim/去空); 失败返回 1
    local csv="${1:-}" re="${2:-}" _x
    local IFS=','
    for _x in ${csv}; do
        _x="${_x#"${_x%%[![:space:]]*}"}"; _x="${_x%"${_x##*[![:space:]]}"}"
        [ -n "${_x}" ] || continue
        if [ -n "${re}" ] && ! printf '%s' "${_x}" | grep -Eq "${re}"; then
            err "非法列表项: '${_x}'"; return 1
        fi
        printf '%s\n' "${_x}" | tr '[:lower:]' '[:upper:]'
    done
}

_kubevirt_cr_present() {
    SSH "${K}" -n "${KUBEVIRT_NS}" get kubevirt kubevirt >/dev/null 2>&1
}

# 移除 KubeVirt permittedHostDevices 中 resourceName 为本模块资源的条目(卸载用)。
_remove_kubevirt_host_devices() {
    local _kv_json _patch
    _kv_json="$(SSH "${K}" -n "${KUBEVIRT_NS}" get kubevirt kubevirt -o json 2>/dev/null)" \
        || { err "读取 KubeVirt CR 失败"; return 1; }
    _patch="$(printf '%s' "${_kv_json}" | python3 -c '
import json, sys
d = json.load(sys.stdin); res = sys.argv[1]
cfg = d.get("spec", {}).get("configuration", {}) or {}
phd = cfg.get("permittedHostDevices", {}) or {}
items = [x for x in (phd.get("pciHostDevices") or [])
         if (x.get("resourceName") or "") != res]
print(json.dumps({"spec": {"configuration": {"permittedHostDevices": {"pciHostDevices": items}}}}))
' "${RESOURCE}")" || { err "生成 KubeVirt 卸载 patch 失败"; return 1; }
    printf '%s' "${_patch}" | SSH "${K}" -n "${KUBEVIRT_NS}" patch kubevirt kubevirt --type merge \
        --patch-file=/dev/stdin >/dev/null \
        || { err "patch KubeVirt permittedHostDevices(移除)失败"; return 1; }
    SSH "${K}" -n "${KUBEVIRT_NS}" get kubevirt kubevirt -o json 2>/dev/null | python3 -c '
import json, sys
d = json.load(sys.stdin); res = sys.argv[1]
cfg = d.get("spec", {}).get("configuration", {}) or {}
items = [x for x in ((cfg.get("permittedHostDevices", {}) or {}).get("pciHostDevices") or [])
         if (x.get("resourceName") or "") == res]
sys.exit(1 if items else 0)
' "${RESOURCE}" 2>/dev/null || { err "卸载后 KubeVirt permittedHostDevices 仍含 ${RESOURCE} 条目"; return 1; }
    return 0
}

# 写入 KubeVirt permittedHostDevices 中本模块拥有的条目(保留其他资源条目)。
_apply_kubevirt_host_devices() {  # selectors...
    local _kv_json _patch
    _kv_json="$(SSH "${K}" -n "${KUBEVIRT_NS}" get kubevirt kubevirt -o json 2>/dev/null)" \
        || { err "读取 KubeVirt CR 失败"; return 1; }
    _patch="$(printf '%s' "${_kv_json}" | python3 -c '
import json, sys
d = json.load(sys.stdin); res = sys.argv[1]; ext = sys.argv[2] == "true"
sels = [s.upper() for s in sys.argv[3:]]
cfg = d.get("spec", {}).get("configuration", {}) or {}
phd = cfg.get("permittedHostDevices", {}) or {}
items = [x for x in (phd.get("pciHostDevices") or [])
         if (x.get("resourceName") or "") != res]
for s in sels:
    item = {"pciVendorSelector": s, "resourceName": res}
    if ext:
        item["externalResourceProvider"] = True
    items.append(item)
print(json.dumps({"spec": {"configuration": {"permittedHostDevices": {"pciHostDevices": items}}}}))
' "${RESOURCE}" "${_KV_EXT_PROVIDER}" "$@")" || { err "生成 KubeVirt patch 失败"; return 1; }
    printf '%s' "${_patch}" | SSH "${K}" -n "${KUBEVIRT_NS}" patch kubevirt kubevirt --type merge \
        --patch-file=/dev/stdin >/dev/null \
        || { err "patch KubeVirt permittedHostDevices 失败"; return 1; }
    SSH "${K}" -n "${KUBEVIRT_NS}" get kubevirt kubevirt -o json 2>/dev/null | python3 -c '
import json, sys
d = json.load(sys.stdin); res = sys.argv[1]; ext = sys.argv[2] == "true"
want = {s.upper() for s in sys.argv[3:]}
cfg = d.get("spec", {}).get("configuration", {}) or {}
got = [x for x in ((cfg.get("permittedHostDevices", {}) or {}).get("pciHostDevices") or [])
       if (x.get("resourceName") or "") == res]
by = {str(x.get("pciVendorSelector", "")).upper(): x for x in got}
for s in sorted(want):
    x = by.get(s)
    if x is None:
        print("缺少 permittedHostDevices 条目: %s" % s, file=sys.stderr); sys.exit(1)
    if bool(x.get("externalResourceProvider")) != ext:
        print("externalResourceProvider 不匹配: %s" % s, file=sys.stderr); sys.exit(1)
sys.exit(0)
' "${RESOURCE}" "${_KV_EXT_PROVIDER}" "$@" 2>/dev/null \
        || { err "写入后 KubeVirt permittedHostDevices 校验失败"; return 1; }
    return 0
}

# 校验 MetaX vendor stack 已按预期下发, 且目标节点 metax-tech.com/vfio-gpu >0。
_metax_stack_ready() {
    local _cjson _nodes_json
    _cjson="$(SSH "${K}" -n "${METAX_NS}" get clusteroperator "${METAX_CO}" -o json 2>/dev/null)" || return 1
    printf '%s' "${_cjson}" | python3 -c '
import json, re, sys
d = json.load(sys.stdin)
spec = d.get("spec") or {}
vendor = spec.get("vendor") or {}
exp = {"vendorID": "0x9999", "domain": "metax-tech.com", "charDev": "mxcd",
       "driver": "metax", "virtDriver": sys.argv[1]}
for k, w in exp.items():
    got = str(vendor.get(k, "") or "")
    if got.strip().lower() != w:
        print("MetaX ClusterOperator vendor.%s=%r(期望 %r)" % (k, got, w), file=sys.stderr)
        sys.exit(1)
gpus_want = sys.argv[2]
nodes_want = sys.argv[3:]
vfio = (((spec.get("driver") or {}).get("cmInit") or {}).get("vfio") or {}).get("vfio") or ""
cur = None
got = {}
for line in vfio.splitlines():
    m = re.match(r"\s*-\s*nodeName:\s*[\"\x27]?([^\"\x27\s]+)", line)
    if m:
        cur = m.group(1); got[cur] = ""; continue
    m = re.match(r"\s*gpus:\s*[\"\x27]?([^\"\x27\s]*)", line)
    if cur is not None and m:
        got[cur] = m.group(1).strip()
for n in nodes_want:
    if n not in got:
        print("MetaX driver.cmInit.vfio.vfio 缺少节点 %s" % n, file=sys.stderr); sys.exit(1)
    if not got[n]:
        print("MetaX driver.cmInit.vfio.vfio 节点 %s 的 gpus 为空" % n, file=sys.stderr); sys.exit(1)
    if gpus_want and got[n] != gpus_want:
        print("MetaX driver.cmInit.vfio.vfio 节点 %s gpus=%r(期望 %r)" % (n, got[n], gpus_want), file=sys.stderr)
        sys.exit(1)
' "${METAX_VIRT_DRIVER}" "${METAX_VFIO_GPUS_EFF}" "${NODE_NAMES[@]}" 2>&1 || return 1
    _nodes_json="$(SSH "${K}" get nodes -o json 2>/dev/null)" || return 1
    printf '%s' "${_nodes_json}" | python3 -c '
import json, sys
res = sys.argv[1]; want = sys.argv[2:]
try:
    items = json.load(sys.stdin).get("items", [])
except Exception:
    sys.exit(2)
alloc = {}
for n in items:
    md = n.get("metadata") or {}
    alloc[md.get("name", "")] = ((n.get("status") or {}).get("allocatable") or {}).get(res, "0")
for n in want:
    try:
        c = int(alloc.get(n, "0"))
    except Exception:
        c = 0
    if c <= 0:
        print("节点 %s: allocatable %s=%s(期望 >0)" % (n, res, alloc.get(n, "0")), file=sys.stderr)
        sys.exit(1)
sys.exit(0)
' "${RESOURCE}" "${NODE_NAMES[@]}" 2>&1 || return 1
    return 0
}

# ---------------- 卸载(位于开关检查之前; 所有权门禁保留) ----------------
if [ "${CUBESTACK_MODULE_ACTION:-install}" = "uninstall" ]; then
    init_remote_kubectl || exit 1
    _rec_rc=0
    component_is_recorded sriov_passthrough || _rec_rc=$?
    case "${_rec_rc}" in
        0) ;;
        1)
            say "  sriov_passthrough: 未发现本安装器的安装登记 → 不做所有权推定, 跳过卸载(保留 KubeVirt 配置)"
            say "    如确认是旧版/中断安装残留: 手工核对 kubectl -n ${KUBEVIRT_NS} get kubevirt kubevirt -o yaml 并移除 resourceName=${RESOURCE} 条目"
            exit 0 ;;
        *)
            err "  sriov_passthrough: 读取安装登记失败 → 无法确认归属, 中止卸载(未做任何修改)"; exit 1 ;;
    esac
    if ! _kv_phd="$(bool_normalize "${KUBEVIRT_PERMITTED_HOST_DEVICES_ENABLED:-true}")"; then
        err "KUBEVIRT_PERMITTED_HOST_DEVICES_ENABLED=${KUBEVIRT_PERMITTED_HOST_DEVICES_ENABLED:-} 非法"
        exit 1
    fi
    if [ "${_kv_phd}" != "true" ]; then
        say "  KUBEVIRT_PERMITTED_HOST_DEVICES_ENABLED=false, 跳过 KubeVirt permittedHostDevices 清理"
        exit 0
    fi
    if ! _kubevirt_cr_present; then
        say "  KubeVirt CR(${KUBEVIRT_NS}/kubevirt)不存在, 无需清理"
        exit 0
    fi
    _remove_kubevirt_host_devices || exit 1
    ok "  sriov_passthrough 已卸载(KubeVirt permittedHostDevices 条目已移除; MetaX 配置归 metax_gpu 管理, 不在此清理)"
    exit 0
fi

# ---------------- 总开关 / 前置校验 ----------------
if ! _sriov_on="$(bool_normalize "${SRIOV_PASSTHROUGH_ENABLED:-false}")"; then
    err "SRIOV_PASSTHROUGH_ENABLED=${SRIOV_PASSTHROUGH_ENABLED:-} 非法(仅支持 true|false/1|0/yes|no/on|off)"
    exit 1
fi
[ "${_sriov_on}" = "true" ] || { say "SRIOV_PASSTHROUGH_ENABLED=false, 跳过 GPU 直通白名单"; exit 0; }

_vm_on="$(bool_normalize "${VM_SUPPORT_ENABLED:-false}" 2>/dev/null || true)"
[ "${_vm_on}" = "true" ] \
    || { err "SRIOV_PASSTHROUGH_ENABLED=true 需要 VM_SUPPORT_ENABLED=true(VM 宿主/CNAO/nmstate 前置)"; exit 1; }
_metax_on="$(bool_normalize "${METAX_GPU_ENABLED:-false}" 2>/dev/null || true)"
[ "${_metax_on}" = "true" ] \
    || { err "SRIOV_PASSTHROUGH_ENABLED=true 需要 METAX_GPU_ENABLED=true(MetaX GPU Operator 前置)"; exit 1; }

if ! _KV_PHD_ENABLED="$(bool_normalize "${KUBEVIRT_PERMITTED_HOST_DEVICES_ENABLED:-true}")"; then
    err "KUBEVIRT_PERMITTED_HOST_DEVICES_ENABLED=${KUBEVIRT_PERMITTED_HOST_DEVICES_ENABLED:-} 非法"
    exit 1
fi
if ! _KV_EXT_PROVIDER="$(bool_normalize "${KUBEVIRT_HOST_DEVICE_EXTERNAL_PROVIDER:-true}")"; then
    err "KUBEVIRT_HOST_DEVICE_EXTERNAL_PROVIDER=${KUBEVIRT_HOST_DEVICE_EXTERNAL_PROVIDER:-} 非法"
    exit 1
fi
if [ "${_KV_PHD_ENABLED}" != "true" ]; then
    say "KUBEVIRT_PERMITTED_HOST_DEVICES_ENABLED=false, 跳过 KubeVirt 白名单配置"
    exit 0
fi

# 显式 selector(不做 lspci 自动扫描): 必须由管理员按厂商/型号填写。
_sel_csv="${KUBEVIRT_PCI_VENDOR_SELECTOR:-}"
if [ -z "${_sel_csv}" ]; then
    err "SRIOV_PASSTHROUGH_ENABLED=true 需要显式设置 KUBEVIRT_PCI_VENDOR_SELECTOR(逗号分隔 VVVV:DDDD)"
    err "  MetaX MXC500 示例: KUBEVIRT_PCI_VENDOR_SELECTOR=\"9999:4001\""
    err "  其他厂商/型号请按 lspci -nn 填写实际 PCI vendor:device；本模块不做 9999:* 自动扫描"
    exit 1
fi
if ! _sel_out="$(_sriov_csv_to_list "${_sel_csv}" '^[0-9A-Fa-f]{4}:[0-9A-Fa-f]{4}$')"; then
    err "KUBEVIRT_PCI_VENDOR_SELECTOR 解析失败: ${_sel_csv}"; exit 1
fi
SELECTORS=()
while IFS= read -r _s; do
    [ -n "${_s}" ] || continue
    case " ${SELECTORS[*]:-} " in *" ${_s} "*) continue ;; esac
    SELECTORS+=("${_s}")
done <<< "${_sel_out}"
[ "${#SELECTORS[@]}" -gt 0 ] || { err "KUBEVIRT_PCI_VENDOR_SELECTOR 未解析出 selector"; exit 1; }

init_remote_kubectl || exit 1

if ! _targets="$(metax_vfio_targets_resolve)"; then
    err "无法解析 MetaX vfio 直通目标节点(检查 METAX_VFIO_NODES/SRIOV_POLICY_NODES/VM_HOSTS)"; exit 1
fi
mapfile -t NODE_NAMES <<< "${_targets}"
[ "${#NODE_NAMES[@]}" -gt 0 ] || { err "MetaX vfio 直通目标节点为空"; exit 1; }

# 等待 KubeVirt CR(平台 operator 异步创建); 仍未就绪则跳过且不写登记。
if ! _kubevirt_cr_present; then
    _kv_wait="${KUBEVIRT_CR_WAIT_TIMEOUT:-120}"
    case "${_kv_wait}" in ''|*[!0-9]*) _kv_wait=120 ;; esac
    _platform_deploy="${CUBESTACK_PLATFORM_MODULES_DIR:-${REPO_ROOT}/deployments/modules}/deploy.sh"
    if [ -f "${_platform_deploy}" ] && [ "${_kv_wait}" -gt 0 ]; then
        say "  等待 KubeVirt CR(${KUBEVIRT_NS}/kubevirt) 由平台 operator 创建(最长 ${_kv_wait}s)..."
        _kv_deadline=$(( $(date +%s) + _kv_wait ))
        while ! _kubevirt_cr_present; do
            [ "$(date +%s)" -lt "${_kv_deadline}" ] || break
            sleep 5
        done
    fi
fi
if ! _kubevirt_cr_present; then
    warn "KubeVirt CR(${KUBEVIRT_NS}/kubevirt)不存在, 跳过 permittedHostDevices 配置(未修改任何集群资源)"
    warn "  KubeVirt 由 cubestack-operator 安装后, 重跑 --steps sriov_passthrough 即可补齐(幂等, 无需 --fresh)"
    exit 0
fi

# 等 MetaX vendor stack 下发完成 + 目标节点 vfio-gpu 可分配; 失败不写 KubeVirt 白名单。
say "等待 MetaX vendor stack vfio-gpu 就绪(节点: ${NODE_NAMES[*]}, 资源: ${RESOURCE}, gpus=${METAX_VFIO_GPUS_EFF})..."
_vfio_wait="${METAX_VFIO_READY_TIMEOUT:-300}"
case "${_vfio_wait}" in ''|*[!0-9]*) _vfio_wait=300 ;; esac
_vfio_start=$(date +%s)
while ! _metax_stack_ready >/dev/null 2>&1; do
    if [ $(( $(date +%s) - _vfio_start )) -ge "${_vfio_wait}" ]; then
        _metax_stack_ready || true
        err "MetaX vendor stack 未在 ${_vfio_wait}s 内就绪(CR vendor/vfioConfig 或节点 ${RESOURCE} allocatable); 未修改 KubeVirt 配置"
        err "  排查: kubectl -n ${METAX_NS} get clusteroperator ${METAX_CO} -o yaml; kubectl get nodes -o json | jq '.items[].status.allocatable'"
        exit 1
    fi
    sleep 5
done
ok "MetaX vendor stack 就绪: vendor fields 0x9999/metax-tech.com/mxcd/metax, virtDriver=${METAX_VIRT_DRIVER}, ${RESOURCE}>0"

# 先写/校验 intents 登记再改 KubeVirt; 中断后可用支持的单组件卸载清理。
record_installed_component sriov_passthrough installing
_rec_rc=0
component_is_recorded sriov_passthrough || _rec_rc=$?
if [ "${_rec_rc}" -ne 0 ]; then
    err "无法写入/确认安装登记 sriov_passthrough(rc=${_rec_rc}); 拒绝修改 KubeVirt 配置"
    exit 1
fi
_apply_kubevirt_host_devices "${SELECTORS[@]}" || exit 1
record_installed_component sriov_passthrough
ok "KubeVirt permittedHostDevices: ${RESOURCE} ← ${SELECTORS[*]} (externalResourceProvider=${_KV_EXT_PROVIDER})"
