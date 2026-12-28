#!/bin/bash
# ============================================================
# MODULE: verify_sriov_passthrough
# DESC: 验证 MetaX vendor stack vfio 直通(ClusterOperator/vfioConfig/vfio-gpu 可分配)与 KubeVirt permittedHostDevices
# PHASE: addon
# DEFAULT: 0
# REPEAT: 1
# REQUIRES: sriov_passthrough vm_support metax_gpu
# 说明:
#   · 以总开关 SRIOV_PASSTHROUGH_ENABLED 为门禁: 关闭直接 skip(默认部署完全 no-op)。
#   · 断言: MetaX ClusterOperator vendor 字段(vendorID=0x9999/domain=metax-tech.com/
#     charDev=mxcd/driver=metax/virtDriver=vfio-pci)与 driver.cmInit.vfio.vfio 含目标节点及非空
#     gpus; MetaX 设备插件(gpu-device DaemonSet/目标节点 Ready Pod)归属 vendor stack;
#     目标节点 metax-tech.com/vfio-gpu allocatable>0; KubeVirt permittedHostDevices
#     与显式配置的 KUBEVIRT_PCI_VENDOR_SELECTOR / KUBEVIRT_HOST_DEVICE_EXTERNAL_PROVIDER 一致。
#   · VMI 冒烟不在本脚本(需要可启动镜像); 文档给出手工 VMI 验证步骤。
#   · 节点 IOMMU/vfio-pci 内核前置只告警(节点 OS 配置不在本功能范围)。
# ============================================================
set -euo pipefail
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/../../lib-common.sh"
load_config

if ! _sriov_on="$(bool_normalize "${SRIOV_PASSTHROUGH_ENABLED:-false}")"; then
    err "SRIOV_PASSTHROUGH_ENABLED=${SRIOV_PASSTHROUGH_ENABLED:-} 非法(仅支持 true|false/1|0/yes|no/on|off)"
    exit 1
fi
[ "${_sriov_on}" = "true" ] || { say "SRIOV_PASSTHROUGH_ENABLED=false, 跳过 verify_sriov_passthrough"; exit 0; }

if ! _KV_PHD_ENABLED="$(bool_normalize "${KUBEVIRT_PERMITTED_HOST_DEVICES_ENABLED:-true}")"; then
    err "KUBEVIRT_PERMITTED_HOST_DEVICES_ENABLED=${KUBEVIRT_PERMITTED_HOST_DEVICES_ENABLED:-} 非法"
    exit 1
fi
if ! _KV_EXT_PROVIDER="$(bool_normalize "${KUBEVIRT_HOST_DEVICE_EXTERNAL_PROVIDER:-true}")"; then
    err "KUBEVIRT_HOST_DEVICE_EXTERNAL_PROVIDER=${KUBEVIRT_HOST_DEVICE_EXTERNAL_PROVIDER:-} 非法"
    exit 1
fi

RES_PREFIX="${SRIOV_RESOURCE_PREFIX:-metax-tech.com}"
RES_NAME="${SRIOV_RESOURCE_NAME:-vfio-gpu}"
RESOURCE="${RES_PREFIX}/${RES_NAME}"
METAX_NS="${METAX_NAMESPACE:-metax-operator}"
METAX_CO="cluster-operator"
KUBEVIRT_NS="${KUBEVIRT_NAMESPACE:-kubevirt}"
METAX_VIRT_DRIVER="${METAX_VIRT_DRIVER:-vfio-pci}"
METAX_VFIO_GPUS_EFF="$(printf '%s' "${METAX_VFIO_GPUS:-all}" | tr -d '[:space:]')"

init_remote_kubectl || exit 1

if ! _targets="$(metax_vfio_targets_resolve)"; then
    err "无法解析 MetaX vfio 直通目标节点(检查 METAX_VFIO_NODES/SRIOV_POLICY_NODES/VM_HOSTS)"; exit 1
fi
NODE_NAMES=()
while IFS= read -r _n; do
    [ -n "${_n}" ] || continue
    NODE_NAMES+=("${_n}")
done <<< "${_targets}"
[ "${#NODE_NAMES[@]}" -gt 0 ] || { err "MetaX vfio 直通目标节点为空"; exit 1; }

SELECTORS=()
if [ "${_KV_PHD_ENABLED}" = "true" ]; then
    _sel_csv="${KUBEVIRT_PCI_VENDOR_SELECTOR:-}"
    if [ -z "${_sel_csv}" ]; then
        err "SRIOV_PASSTHROUGH_ENABLED=true 需要显式设置 KUBEVIRT_PCI_VENDOR_SELECTOR(逗号分隔 VVVV:DDDD)"
        err "  MetaX MXC500 示例: KUBEVIRT_PCI_VENDOR_SELECTOR=\"9999:4001\""
        exit 1
    fi
    IFS=','
    for _x in ${_sel_csv}; do
        _x="${_x#"${_x%%[![:space:]]*}"}"; _x="${_x%"${_x##*[![:space:]]}"}"
        [ -n "${_x}" ] || continue
        printf '%s' "${_x}" | grep -Eq '^[0-9A-Fa-f]{4}:[0-9A-Fa-f]{4}$' \
            || { err "KUBEVIRT_PCI_VENDOR_SELECTOR 非法列表项: '${_x}'"; exit 1; }
        _x="$(printf '%s' "${_x}" | tr '[:lower:]' '[:upper:]')"
        case " ${SELECTORS[*]:-} " in *" ${_x} "*) continue ;; esac
        SELECTORS+=("${_x}")
    done
    unset IFS
    [ "${#SELECTORS[@]}" -gt 0 ] || { err "KUBEVIRT_PCI_VENDOR_SELECTOR 未解析出 selector"; exit 1; }
fi

# 校验 ${RESOURCE} 由 MetaX vendor stack 的设备插件注册:
#   · ClusterOperator spec.devicePlugin 启用且 image.name 指向设备插件(默认 gpu-device);
#   · METAX_NS 中存在对应 DaemonSet 且容器镜像仓库名为该设备插件名;
#   · 每个目标节点均有该 DaemonSet 的 Ready Pod(镜像仍属 MetaX stack)。
_verify_metax_device_plugin_owner() {  # <clusteroperator-json>
    local _cjson="$1" _dp_info _dp_name _dp_deploy _ds_json _ds_names _pods_json
    _dp_info="$(printf '%s' "${_cjson}" | python3 -c '
import json, sys
try:
    d = json.load(sys.stdin)
except Exception:
    sys.exit(2)
spec = d.get("spec") or {}
dp = spec.get("devicePlugin") or {}
img = dp.get("image") or {}
name = str(img.get("name") or "gpu-device").strip() or "gpu-device"
deploy = dp.get("deploy")
if deploy is None:
    enabled = True
elif isinstance(deploy, str):
    enabled = deploy.strip().lower() in ("true", "1", "yes", "on")
else:
    enabled = bool(deploy)
print(name)
print("true" if enabled else "false")
')" || { err "解析 MetaX ClusterOperator devicePlugin 配置失败"; return 1; }
    _dp_name="$(printf '%s\n' "${_dp_info}" | sed -n '1p')"
    _dp_deploy="$(printf '%s\n' "${_dp_info}" | sed -n '2p')"
    [ -n "${_dp_name}" ] || { err "MetaX devicePlugin.image.name 为空"; return 1; }
    [ "${_dp_deploy}" = "true" ] \
        || { err "MetaX ClusterOperator spec.devicePlugin.deploy=${_dp_deploy}(期望 true) → ${RESOURCE} 不是由 MetaX vendor stack 注册"; return 1; }
    _ds_json="$(SSH "${K}" -n "${METAX_NS}" get daemonsets -o json 2>/dev/null)" \
        || { err "读取 ${METAX_NS} DaemonSet 失败 → 无法确认 ${RESOURCE} 归属 MetaX vendor stack"; return 1; }
    _ds_names="$(printf '%s' "${_ds_json}" | python3 -c '
import json, sys
dp = sys.argv[1]
try:
    items = json.load(sys.stdin).get("items", [])
except Exception:
    sys.exit(2)
def repo(image):
    return str(image).split("@", 1)[0].rsplit("/", 1)[-1].split(":", 1)[0]
names = []
for ds in items:
    md = ds.get("metadata") or {}
    name = md.get("name") or ""
    if name != dp and not name.endswith("-" + dp):
        continue
    containers = (((ds.get("spec") or {}).get("template") or {}).get("spec") or {}).get("containers") or []
    images = [c.get("image", "") for c in containers]
    if not any(repo(i) == dp for i in images):
        print("DaemonSet %s 镜像不属于 MetaX 设备插件 %s: %s" % (name, dp, ", ".join(images) or "<none>"), file=sys.stderr)
        sys.exit(1)
    names.append(name)
if not names:
    print("未找到 MetaX 设备插件 DaemonSet(期望 %s 或 *-%s)" % (dp, dp), file=sys.stderr)
    sys.exit(1)
print(json.dumps(names))
' "${_dp_name}")" \
        || { err "MetaX 设备插件 DaemonSet(${_dp_name}) 不存在或镜像非 MetaX stack → 无法确认 ${RESOURCE} 归属"; return 1; }
    _pods_json="$(SSH "${K}" -n "${METAX_NS}" get pods -o json 2>/dev/null)" \
        || { err "读取 ${METAX_NS} Pod 失败 → 无法确认 ${RESOURCE} 归属 MetaX vendor stack"; return 1; }
    printf '%s' "${_pods_json}" | python3 -c '
import json, sys
dp = sys.argv[1]
ds_names = set(json.loads(sys.argv[2]))
targets = sys.argv[3:]
def repo(image):
    return str(image).split("@", 1)[0].rsplit("/", 1)[-1].split(":", 1)[0]
try:
    items = json.load(sys.stdin).get("items", [])
except Exception:
    sys.exit(2)
ready_nodes = set()
for p in items:
    md = p.get("metadata") or {}
    owners = md.get("ownerReferences") or []
    if not any(o.get("kind") == "DaemonSet" and o.get("name") in ds_names for o in owners):
        continue
    spec = p.get("spec") or {}
    st = p.get("status") or {}
    node = spec.get("nodeName") or ""
    if node not in targets or st.get("phase") != "Running":
        continue
    conds = st.get("conditions") or []
    if not any(c.get("type") == "Ready" and c.get("status") == "True" for c in conds):
        continue
    imgs = [c.get("image", "") for c in (spec.get("containers") or [])]
    if not any(repo(i) == dp for i in imgs):
        continue
    ready_nodes.add(node)
missing = [n for n in targets if n not in ready_nodes]
if missing:
    print("目标节点缺少 MetaX 设备插件 %s Ready Pod: %s" % (dp, ", ".join(missing)), file=sys.stderr)
    sys.exit(1)
' "${_dp_name}" "${_ds_names}" "${NODE_NAMES[@]}" \
        || { err "目标节点缺少 MetaX ${_dp_name} 设备插件 Ready Pod → 无法确认 ${RESOURCE} 归属 MetaX vendor stack"; return 1; }
    ok "MetaX 设备插件归属: ${_dp_name} DaemonSet(${_ds_names}) 在目标节点 Ready: ${NODE_NAMES[*]}"
    return 0
}

say "① MetaX ClusterOperator / vfioConfig(${METAX_NS}/${METAX_CO}) ..."
_cjson="$(SSH "${K}" -n "${METAX_NS}" get clusteroperator "${METAX_CO}" -o json 2>/dev/null || true)"
[ -n "${_cjson}" ] || { err "MetaX ClusterOperator ${METAX_NS}/${METAX_CO} 不存在"; exit 1; }
printf '%s' "${_cjson}" | python3 -c '
import json, re, sys
d = json.load(sys.stdin)
spec = d.get("spec") or {}
vendor = spec.get("vendor") or {}
exp = {"vendorID": "0x9999", "domain": "metax-tech.com", "charDev": "mxcd",
       "driver": "metax", "virtDriver": sys.argv[1]}
bad = []
for k, w in exp.items():
    got = str(vendor.get(k, "") or "")
    if got.strip().lower() != w:
        bad.append("vendor.%s=%r(期望 %r)" % (k, got, w))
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
        bad.append("vfioConfig 缺少节点 %s" % n)
    elif not got[n]:
        bad.append("节点 %s gpus 为空" % n)
    elif gpus_want and got[n] != gpus_want:
        bad.append("节点 %s gpus=%r(期望 %r)" % (n, got[n], gpus_want))
if bad:
    print("; ".join(bad), file=sys.stderr); sys.exit(1)
' "${METAX_VIRT_DRIVER}" "${METAX_VFIO_GPUS_EFF}" "${NODE_NAMES[@]}" \
    || { err "MetaX ClusterOperator vendor/vfioConfig 不符合期望"; exit 1; }
if _cm="$(SSH "${K}" -n "${METAX_NS}" get configmap metax-vfio-config -o json 2>/dev/null)"; then
    printf '%s' "${_cm}" | python3 -c '
import json, sys
d = json.load(sys.stdin)
v = (d.get("data") or {}).get("vfio", "")
if not str(v).strip():
    print("⚠ metax-vfio-config ConfigMap data.vfio 为空(MetaX operator 可能尚未填充; 以 CR/节点资源为准)", file=sys.stderr)
' || true
else
    warn "  ${METAX_NS}/metax-vfio-config ConfigMap 不存在(MetaX operator 版本差异?)"
fi
ok "ClusterOperator vendor fields=0x9999/metax-tech.com/mxcd/metax, virtDriver=${METAX_VIRT_DRIVER}, vfio 节点: ${NODE_NAMES[*]}, gpus=${METAX_VFIO_GPUS_EFF}"

say "② 节点 ${RESOURCE} allocatable ..."
_nodes_json="$(SSH "${K}" get nodes -o json 2>/dev/null || true)"
[ -n "${_nodes_json}" ] || { err "无法获取节点列表"; exit 1; }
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
bad = []
for n in want:
    try:
        c = int(alloc.get(n, "0"))
    except Exception:
        c = 0
    if c <= 0:
        bad.append("%s=%s" % (n, alloc.get(n, "0")))
if bad:
    print("allocatable %s 非正: %s" % (res, ", ".join(bad)), file=sys.stderr); sys.exit(1)
' "${RESOURCE}" "${NODE_NAMES[@]}" || { err "目标节点 ${RESOURCE} allocatable 未就绪"; exit 1; }
ok "目标节点 ${RESOURCE} allocatable>0: ${NODE_NAMES[*]}"

say "②b MetaX 设备插件归属(${RESOURCE} ← MetaX vendor stack gpu-device) ..."
_verify_metax_device_plugin_owner "${_cjson}" || exit 1

say "③ KubeVirt permittedHostDevices ..."
if [ "${_KV_PHD_ENABLED}" = "true" ]; then
    if SSH "${K}" -n "${KUBEVIRT_NS}" get kubevirt kubevirt >/dev/null 2>&1; then
        SSH "${K}" -n "${KUBEVIRT_NS}" get kubevirt kubevirt -o json 2>/dev/null | python3 -c '
import json, sys
d = json.load(sys.stdin); res = sys.argv[1]; ext = sys.argv[2] == "true"
want = {s.upper() for s in sys.argv[3:]}
cfg = d.get("spec", {}).get("configuration", {}) or {}
devs = ((cfg.get("permittedHostDevices", {}) or {}).get("pciHostDevices") or [])
got = [x for x in devs if (x.get("resourceName") or "") == res]
by = {str(x.get("pciVendorSelector", "")).upper(): x for x in got}
bad = []
for s in sorted(want):
    x = by.get(s)
    if x is None:
        bad.append("缺少 selector %s" % s)
    elif bool(x.get("externalResourceProvider")) != ext:
        bad.append("%s externalResourceProvider 不匹配(期望 %s)" % (s, ext))
for s, x in by.items():
    if s not in want:
        bad.append("存在未配置 selector %s" % s)
if bad:
    print("; ".join(bad), file=sys.stderr); sys.exit(1)
' "${RESOURCE}" "${_KV_EXT_PROVIDER}" "${SELECTORS[@]}" \
            || { err "KubeVirt permittedHostDevices 与配置不一致(${RESOURCE})"; exit 1; }
        ok "permittedHostDevices: ${RESOURCE} ← ${SELECTORS[*]} (externalResourceProvider=${_KV_EXT_PROVIDER})"
        _gates="$(SSH "${K}" -n "${KUBEVIRT_NS}" get kubevirt kubevirt -o json 2>/dev/null | python3 -c '
import json,sys
d=json.load(sys.stdin)
print(",".join(((d.get("spec",{}).get("configuration",{}) or {}).get("developerConfiguration",{}) or {}).get("featureGates") or []))
' 2>/dev/null || true)"
        case ",${_gates}," in *,HostDevices,*) ok "  KubeVirt featureGates 含 HostDevices" ;; *)
            warn "  KubeVirt CR 未显式列 HostDevices; 由 cubestack-operator kubevirt chart 默认开启, 若 VMI 调度失败请检查" ;; esac
    else
        warn "KubeVirt(${KUBEVIRT_NS}/kubevirt)未安装, 跳过 permittedHostDevices 检查"
        warn "  cubestack-operator 安装 KubeVirt 后重跑 --steps sriov_passthrough 补齐(幂等, 无需 --fresh), 再 --steps verify_sriov_passthrough 复验"
    fi
else
    say "  KUBEVIRT_PERMITTED_HOST_DEVICES_ENABLED=false, 跳过"
fi

say "④ 节点 IOMMU/vfio-pci 前置(只检查/告警, 不配置) ..."
for _n in "${NODE_NAMES[@]}"; do
    _ip="$(SSH "${K}" get node "${_n}" -o jsonpath='{.status.addresses[?(@.type=="InternalIP")].address}' 2>/dev/null || true)"
    [ -n "${_ip}" ] || continue
    _u="$(ssh_user_for_ip "${_ip}")"
    _out="$(ssh -i "${SSH_KEY}" -o BatchMode=yes ${SSH_OPTS} -o ConnectTimeout=8 "${_u}@${_ip}" \
        'if [ -d /sys/kernel/iommu_groups ] && [ "$(ls /sys/kernel/iommu_groups 2>/dev/null | wc -l)" -gt 0 ]; then echo iommu=on; else echo iommu=off; fi; if modinfo vfio-pci >/dev/null 2>&1; then echo vfio=available; else echo vfio=missing; fi' </dev/null 2>/dev/null || true)"
    printf '%s\n' "${_out}" | grep -qx 'iommu=on' || warn "  ${_n}: IOMMU 未开启(iommu_groups 为空; 节点 OS 前置, 不属于本模块)"
    printf '%s\n' "${_out}" | grep -qx 'vfio=available' || warn "  ${_n}: vfio-pci 模块不可用(节点 OS 前置)"
done

ok "verify_sriov_passthrough 通过(${RESOURCE}: ${NODE_NAMES[*]})"
