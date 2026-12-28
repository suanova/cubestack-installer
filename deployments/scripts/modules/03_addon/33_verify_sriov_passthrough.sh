#!/bin/bash
# ============================================================
# MODULE: verify_sriov_passthrough
# DESC: 验证 SR-IOV operator/policy/vfio 资源、MetaX ClusterOperator 与 KubeVirt permittedHostDevices
# PHASE: addon
# DEFAULT: 0
# REPEAT: 1
# REQUIRES: sriov_passthrough vm_support metax_gpu
# 说明:
#   · 以总开关 SRIOV_PASSTHROUGH_ENABLED 为门禁: 关闭直接 skip(默认部署完全 no-op)。
#   · 断言: operator/config-daemon Ready; 逐节点 policy 字段; NodeState Succeeded;
#     allocatable <prefix>/<name> >0; MetaX virtDriver=vfio-pci + metax-vfio-config;
#     KubeVirt permittedHostDevices(如已安装)。
#   · VMI 冒烟不在本脚本(需要可启动镜像); 文档给出手工 VMI 验证步骤。
#   · 节点 IOMMU/vfio-pci 内核前置只告警(节点 OS 配置不在本功能范围)。
# ============================================================
set -euo pipefail
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/../../lib-common.sh"
load_config

_sriov_on=0
case "${SRIOV_PASSTHROUGH_ENABLED:-false}" in
    true|True|1|yes|on) _sriov_on=1 ;;
esac
[ "${_sriov_on}" = "1" ] || { say "SRIOV_PASSTHROUGH_ENABLED=false, 跳过 verify_sriov_passthrough"; exit 0; }

init_remote_kubectl || exit 1
NS="${SRIOV_NAMESPACE:-sriov-network-operator}"
REL="${SRIOV_RELEASE_NAME:-sriov-network-operator}"
RES_PREFIX="${SRIOV_RESOURCE_PREFIX:-metax-tech.com}"
RES_NAME="${SRIOV_RESOURCE_NAME:-vfio-gpu}"
RESOURCE="${RES_PREFIX}/${RES_NAME}"
METAX_NS="${METAX_NAMESPACE:-metax-operator}"
KUBEVIRT_NS="${KUBEVIRT_NAMESPACE:-kubevirt}"

say "① SR-IOV operator / config-daemon / SriovOperatorConfig ..."
SSH "${K}" -n "${NS}" rollout status deploy/"${REL}" --timeout=5m >/dev/null 2>&1 \
    || { err "${NS}/deploy/${REL} 未 Ready"; exit 1; }
SSH "${K}" -n "${NS}" get sriovoperatorconfig default >/dev/null 2>&1 \
    || { err "SriovOperatorConfig/default 不存在"; exit 1; }
_ds_ready="$(SSH "${K}" -n "${NS}" get ds --no-headers 2>/dev/null | awk '$2>0 && $2==$4{n++} END{print n+0}')"
_ds_total="$(SSH "${K}" -n "${NS}" get ds --no-headers 2>/dev/null | wc -l)"
[ "${_ds_total:-0}" -ge 1 ] && [ "${_ds_ready:-0}" -ge "${_ds_total:-0}" ] \
    || { err "config-daemon/metrics DaemonSet 未全部 Ready(${_ds_ready:-0}/${_ds_total:-0})"; exit 1; }
_env_prefix="$(SSH "${K}" -n "${NS}" get deploy "${REL}" -o json 2>/dev/null | python3 -c '
import json,sys
d=json.load(sys.stdin)
for c in d.get("spec",{}).get("template",{}).get("spec",{}).get("containers",[]):
    for e in c.get("env") or []:
        if e.get("name")=="RESOURCE_PREFIX": print(e.get("value",""))
' 2>/dev/null || true)"
[ "${_env_prefix}" = "${RES_PREFIX}" ] \
    || { err "operator RESOURCE_PREFIX=${_env_prefix:-<空>} != ${RES_PREFIX}"; exit 1; }
ok "operator/config-daemon Ready, RESOURCE_PREFIX=${RES_PREFIX}"

_sriov_csv_to_list() {
    local csv="${1:-}" re="${2:-}" _x; local IFS=','
    for _x in ${csv}; do
        _x="${_x#"${_x%%[![:space:]]*}"}"; _x="${_x%"${_x##*[![:space:]]}"}"
        [ -n "${_x}" ] || continue
        if [ -n "${re}" ] && ! printf '%s' "${_x}" | grep -Eq "${re}"; then
            err "非法列表项: '${_x}'"; return 1
        fi
        printf '%s\n' "${_x}"
    done
}
_k8s_node_name() {
    local _h="$1" _ip _n
    if SSH "${K}" get node "${_h}" >/dev/null 2>&1; then printf '%s\n' "${_h}"; return 0; fi
    if printf '%s' "${_h}" | grep -Eq '^[0-9.]+$'; then _ip="${_h}"; else
        _ip="$(node_ip_by_hostname "${_h}" 2>/dev/null || true)"
    fi
    [ -n "${_ip}" ] || return 1
    _n="$(SSH "${K}" get nodes -o wide --no-headers 2>/dev/null | awk -v ip="${_ip}" '$6==ip{print $1; exit}')"
    [ -n "${_n}" ] || return 1
    printf '%s\n' "${_n}"
}

_nodes_csv="${SRIOV_POLICY_NODES:-}"
if [ -z "${_nodes_csv}" ]; then
    _hosts_out="$(vm_hosts_resolve)" || exit 1
    _nodes_csv="$(printf '%s' "${_hosts_out}" | paste -sd, -)"
fi
[ -n "${_nodes_csv}" ] || { err "SRIOV_POLICY_NODES/VM_HOSTS 未选出直通节点"; exit 1; }
NODE_NAMES=()
if ! _out="$(_sriov_csv_to_list "${_nodes_csv}")"; then exit 1; fi
while IFS= read -r _h; do
    [ -n "${_h}" ] || continue
    _n="$(_k8s_node_name "${_h}")" || { err "无法解析节点 '${_h}'"; exit 1; }
    case " ${NODE_NAMES[*]:-} " in *" ${_n} "*) continue ;; esac
    NODE_NAMES+=("${_n}")
done <<< "${_out}"
[ "${#NODE_NAMES[@]}" -gt 0 ] || { err "直通节点为空"; exit 1; }

say "② policy / NodeState / allocatable(${RESOURCE}) ..."
for _n in "${NODE_NAMES[@]}"; do
    _pol="$(vm_host_nncp_name "${_n}" "${SRIOV_POLICY_NAME:-metax-vfio-passthrough}")"
    _pjson="$(SSH "${K}" -n "${NS}" get sriovnetworknodepolicy "${_pol}" -o json 2>/dev/null || true)"
    [ -n "${_pjson}" ] || { err "${_n}: SriovNetworkNodePolicy/${_pol} 不存在"; exit 1; }
    printf '%s' "${_pjson}" | python3 -c '
import json,sys
d=json.load(sys.stdin); s=d.get("spec",{}); node=sys.argv[1]
exp={"resourceName":sys.argv[2],"deviceType":"vfio-pci",
     "linkType":sys.argv[3],"isRdma":sys.argv[4]=="true","numVfs":int(sys.argv[5])}
bad=[]
for k,v in exp.items():
    if s.get(k)!=v: bad.append(f"{k}={s.get(k)!r}(期望 {v!r})")
if (s.get("nodeSelector") or {}).get("kubernetes.io/hostname")!=node: bad.append("nodeSelector.kubernetes.io/hostname 不匹配")
nic = s.get("nicSelector") or {}
if not nic.get("pfNames") and not nic.get("rootDevices"): bad.append("nicSelector.pfNames/rootDevices 均为空")
if bad: print("; ".join(bad)); sys.exit(1)
' "${_n}" "${RES_NAME}" "${SRIOV_LINK_TYPE:-eth}" "${SRIOV_IS_RDMA:-false}" "${SRIOV_NUM_VFS:-8}" \
        || { err "${_n}: policy ${_pol} 字段不符合配置"; exit 1; }
    _state="$(SSH "${K}" -n "${NS}" get sriovnetworknodestate "${_n}" -o json 2>/dev/null \
        | python3 -c 'import sys,json;print(json.load(sys.stdin).get("status",{}).get("syncStatus",""))' 2>/dev/null || true)"
    [ "${_state}" = "Succeeded" ] || { err "${_n}: NodeState syncStatus=${_state:-<空>} != Succeeded"; exit 1; }
    _alloc="$(SSH "${K}" get node "${_n}" -o json 2>/dev/null | python3 -c '
import json,sys
d=json.load(sys.stdin); print((d.get("status",{}).get("allocatable",{}) or {}).get(sys.argv[1],"0"))
' "${RESOURCE}" 2>/dev/null || true)"
    [ -n "${_alloc}" ] && [ "${_alloc}" != "0" ] \
        || { err "${_n}: allocatable ${RESOURCE}=${_alloc:-0}"; exit 1; }
    _gpu_alloc="$(SSH "${K}" get node "${_n}" -o json 2>/dev/null | python3 -c '
import json,sys
d=json.load(sys.stdin); print((d.get("status",{}).get("allocatable",{}) or {}).get("metax-tech.com/gpu","0"))
' 2>/dev/null || true)"
    [ "${_gpu_alloc:-0}" != "0" ] || warn "  ${_n}: metax-tech.com/gpu allocatable=0(VF 直通后 PF 资源可能不可用; 在文档确认边界)"
    ok "  ${_n}: policy/NodeState/allocatable OK(${RESOURCE}=${_alloc})"
done

say "③ MetaX ClusterOperator / metax-vfio-config ..."
_cjson="$(SSH "${K}" -n "${METAX_NS}" get clusteroperator cluster-operator -o json 2>/dev/null || true)"
[ -n "${_cjson}" ] || { err "MetaX ClusterOperator ${METAX_NS}/cluster-operator 不存在"; exit 1; }
printf '%s' "${_cjson}" | python3 -c '
import json,sys
d=json.load(sys.stdin); spec=d.get("spec",{})
driver=(spec.get("vendor",{}) or {}).get("virtDriver","")
vfio=(((spec.get("driver",{}) or {}).get("cmInit",{}) or {}).get("vfio",{}) or {}).get("vfio","")
nodes=[l.split("nodeName:",1)[1].strip() for l in vfio.splitlines() if "nodeName:" in l]
if driver!=sys.argv[1]: print(f"virtDriver={driver!r}(期望 {sys.argv[1]!r})"); sys.exit(1)
for n in sys.argv[2:]:
    if n not in nodes: print(f"vfio 配置缺少节点 {n}"); sys.exit(1)
' "${METAX_VIRT_DRIVER:-vfio-pci}" "${NODE_NAMES[@]}" \
    || { err "ClusterOperator virtDriver/metax-vfio-config 内容不符合期望"; exit 1; }
SSH "${K}" -n "${METAX_NS}" get configmap metax-vfio-config >/dev/null 2>&1 \
    || { err "${METAX_NS}/metax-vfio-config ConfigMap 不存在"; exit 1; }
ok "ClusterOperator virtDriver=${METAX_VIRT_DRIVER:-vfio-pci}, metax-vfio-config 含 ${NODE_NAMES[*]}"

say "④ KubeVirt permittedHostDevices ..."
if [ "${KUBEVIRT_PERMITTED_HOST_DEVICES_ENABLED:-true}" = "true" ]; then
    if SSH "${K}" -n "${KUBEVIRT_NS}" get kubevirt kubevirt >/dev/null 2>&1; then
        if ! _sel="$(SSH "${K}" -n "${KUBEVIRT_NS}" get kubevirt kubevirt -o json 2>/dev/null | python3 -c '
import json,sys
d=json.load(sys.stdin); res=sys.argv[1]
cfg=(d.get("spec",{}).get("configuration",{}) or {})
devs=((cfg.get("permittedHostDevices",{}) or {}).get("pciHostDevices") or [])
hit=[x for x in devs if x.get("resourceName")==res and (x.get("pciVendorSelector") or "").lower().startswith("9999:")]
if not hit:
    print("缺少 permittedHostDevices 条目", file=sys.stderr); sys.exit(1)
for x in hit:
    if x.get("externalResourceProvider") is not True:
        print("externalResourceProvider != true", file=sys.stderr); sys.exit(1)
print(",".join(x.get("pciVendorSelector","") for x in hit))
' "${RESOURCE}")"; then
            err "KubeVirt permittedHostDevices 未配置 ${RESOURCE}(vendor 9999)"; exit 1
        fi
        ok "permittedHostDevices: ${RESOURCE} ← ${_sel}"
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

say "⑤ 节点 IOMMU/vfio-pci 前置(只检查/告警, 不配置) ..."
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
