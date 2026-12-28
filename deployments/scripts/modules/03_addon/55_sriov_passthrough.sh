#!/bin/bash
# ============================================================
# MODULE: sriov_passthrough
# DESC: 可选 SR-IOV Network Operator + MetaX GPU vfio-passthrough(metax-tech.com/vfio-gpu)
# PHASE: addon
# DEFAULT: 0
# REPEAT: 1
# TOGGLE: SRIOV_PASSTHROUGH_ENABLED
# UNINSTALL: 1
# REQUIRES: metax_gpu vm_support k8s_deploy k8s_registry
# 说明:
#   · 单一 install-time opt-in: SRIOV_PASSTHROUGH_ENABLED=true; 默认完全 no-op
#     (不装 operator、不建 policy、不改 MetaX/KubeVirt 配置)。
#   · 依赖 VM_SUPPORT_ENABLED=true(VM 宿主/CNAO/nmstate) 与 METAX_GPU_ENABLED=true;
#     缺任一直接 fail-fast, 不装半套。
#   · 安装顺序: 离线镜像推送 → helm 安装 SR-IOV Network Operator →
#     逐节点 SriovNetworkNodePolicy(vfio-pci, pfNames/rootDevices) → 等 NodeState Succeeded →
#     allocatable 出现 <resourcePrefix>/<resourceName> → patch MetaX ClusterOperator
#     (virtDriver=vfio-pci + metax-vfio-config) → patch KubeVirt permittedHostDevices。
#   · 幂等可重复执行(REPEAT: 1): 模块排在平台层(54_platform_modules)之后; 平台模块
#     存在时等待 KubeVirt CR 出现(KUBEVIRT_CR_WAIT_TIMEOUT, 默认 120s)再 patch;
#     KubeVirt 仍未就绪时跳过 permittedHostDevices 并告警, 就绪后重跑
#     --steps sriov_passthrough (或再次全量部署)自动补齐, 无需 --fresh。
#   · master placement(SRIOV_MASTER_PLACEMENT, 默认 true): 非 DaemonSet 的 operator Deployment
#     通过 values 强制调度到 master(control-plane nodeSelector + required 亲和 +
#     master/control-plane/unschedulable toleration); DaemonSet(config-daemon/device-plugin/
#     metrics-exporter)不受约束。chart 默认 admissionControllers=false, 不生成 webhook/injector
#     组件; Helm pre-delete hook Job 为 chart 硬编码 preferred 亲和(仅卸载时短暂运行)。
#   · 镜像: offline-files/sriov/*.tar → 内置 registry <registry>/sriov; 版本钉见 versions/base.yaml。
#   · chart: vendored 原版 tgz 在 deployments/cubestack-addon/sriov/; 安装时临时解压
#     crds/ 预应用(SSA)并生成临时 values.yaml, helm 直接用 tgz 安装(仓库不存解压 YAML)。
#   · 节点 IOMMU/ACS/vfio-pci 内核模块不在本模块范围(节点 OS 配置 story); 只检查/告警。
# 数据源: cluster.conf (SRIOV_* / METAX_VFIO_* / KUBEVIRT_* / VM_HOSTS / REGISTRY_*)
# 用法:   sudo ./deploy-cluster.sh --steps sriov_passthrough
# ============================================================
set -euo pipefail

# shellcheck source=lib-common.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/../../lib-common.sh"
load_config

ADDON_DIR="${REPO_ROOT}/deployments/cubestack-addon/sriov"
CHART_VER="${SRIOV_VERSION#v}"
CHART_TGZ="${ADDON_DIR}/sriov-network-operator-chart-${CHART_VER}.tgz"
SAVE_DIR="${SRIOV_OFFLINE_DIR:-${REPO_ROOT}/deployments/offline-files/sriov}"

NS="${SRIOV_NAMESPACE:-sriov-network-operator}"
REL="${SRIOV_RELEASE_NAME:-sriov-network-operator}"
RES_PREFIX="${SRIOV_RESOURCE_PREFIX:-metax-tech.com}"
RES_NAME="${SRIOV_RESOURCE_NAME:-vfio-gpu}"
RESOURCE="${RES_PREFIX}/${RES_NAME}"
METAX_NS="${METAX_NAMESPACE:-metax-operator}"
METAX_CO="cluster-operator"
KUBEVIRT_NS="${KUBEVIRT_NAMESPACE:-kubevirt}"
MASTER_PLACEMENT="${SRIOV_MASTER_PLACEMENT:-true}"

# 从 KubeVirt CR 去掉本模块加入的 permittedHostDevices 条目(卸载/回滚共用)。
_uninstall_kubevirt_host_devices() {
    [ "${KUBEVIRT_PERMITTED_HOST_DEVICES_ENABLED:-true}" = "true" ] || return 0
    SSH "${K}" -n "${KUBEVIRT_NS}" get kubevirt kubevirt >/dev/null 2>&1 || return 0
    local _p
    _p="$(SSH "${K}" -n "${KUBEVIRT_NS}" get kubevirt kubevirt -o json 2>/dev/null \
        | python3 -c '
import json,sys
d=json.load(sys.stdin); target=sys.argv[1]
cfg=(d.get("spec",{}).get("configuration",{}) or {})
phd=(cfg.get("permittedHostDevices",{}) or {})
items=[x for x in (phd.get("pciHostDevices") or []) if x.get("resourceName")!=target]
print(json.dumps({"spec":{"configuration":{"permittedHostDevices":{"pciHostDevices":items}}}}))
' "${RESOURCE}" 2>/dev/null)" || return 0
    [ -n "${_p}" ] || return 0
    printf '%s' "${_p}" | SSH "${K}" -n "${KUBEVIRT_NS}" patch kubevirt kubevirt --type merge \
        --patch-file=/dev/stdin >/dev/null 2>&1 || true
}

# 输出不属于本模块的 SR-IOV 自定义资源(<Kind> <ns>/<name>, 每行一个), 供卸载前保护检查。
# 归属: SriovNetworkNodePolicy 仅本命名空间且名称前缀 SRIOV_POLICY_NAME;
#       SriovOperatorConfig 仅 <NS>/default; SriovNetworkNodeState 仅 operator 命名空间内的状态对象;
#       其余 kind(SriovNetwork/SriovIBNetwork/OVSNetwork/SriovNetworkPoolConfig) 本模块不创建,
#       任意存在都算非本模块。
# CRD 未安装视为无资源; 其他查询/解析失败返回非 0(调用方必须中止卸载, fail-closed)。
_sriov_foreign_resources() {  # <namespace> <policy-name-prefix>
    local _ns="$1" _prefix="$2" _kind _out _errf _rc _err
    _errf="$(mktemp)"
    for _kind in sriovnetworknodepolicy sriovnetwork sriovibnetwork ovsnetwork \
                 sriovnetworkpoolconfig sriovoperatorconfig sriovnetworknodestate; do
        _rc=0
        _out="$(SSH "timeout 15 ${K} get ${_kind} -A -o json" 2>"${_errf}" </dev/null)" || _rc=$?
        if [ "${_rc}" -ne 0 ]; then
            _err="$(cat "${_errf}" 2>/dev/null || true)"
            case "${_err}" in
                *"the server doesn't have a resource type"*|*"could not find the requested resource"*|*"(NotFound)"*)
                    continue ;;
                *)
                    err "  查询 ${_kind} 失败, 无法确认是否存在非本模块 SR-IOV 资源 → 拒绝卸载"
                    [ -n "${_err}" ] && err "    $(printf '%s' "${_err}" | tail -1)"
                    rm -f "${_errf}"; return 1 ;;
            esac
        fi
        printf '%s' "${_out}" | python3 -c '
import json, sys
ns_ok, prefix, kind = sys.argv[1], sys.argv[2], sys.argv[3]
try:
    items = json.load(sys.stdin).get("items", []) or []
except Exception:
    sys.exit(2)
label = {
    "sriovnetworknodepolicy": "SriovNetworkNodePolicy",
    "sriovnetwork": "SriovNetwork",
    "sriovibnetwork": "SriovIBNetwork",
    "ovsnetwork": "OVSNetwork",
    "sriovnetworkpoolconfig": "SriovNetworkPoolConfig",
    "sriovoperatorconfig": "SriovOperatorConfig",
    "sriovnetworknodestate": "SriovNetworkNodeState",
}.get(kind, kind)
for item in items:
    md = item.get("metadata") or {}
    ns = md.get("namespace", "")
    name = md.get("name", "")
    if kind == "sriovnetworknodepolicy":
        owned = ns == ns_ok and name.startswith(prefix)
    elif kind == "sriovoperatorconfig":
        owned = ns == ns_ok and name == "default"
    elif kind == "sriovnetworknodestate":
        owned = ns == ns_ok
    else:
        owned = False
    if not owned:
        print("%s %s/%s" % (label, ns or "<cluster>", name or "?"))
' "${_ns}" "${_prefix}" "${_kind}" || { err "  解析 ${_kind} 资源列表失败 → 拒绝卸载"; rm -f "${_errf}"; return 1; }
    done
    rm -f "${_errf}"
    return 0
}

# ---------------- 卸载(优雅覆盖; 位于开关检查之前) ----------------
if [ "${CUBESTACK_MODULE_ACTION:-install}" = "uninstall" ]; then
    init_remote_kubectl || exit 1
    # 归属前置: 只有本安装器登记过的安装才卸载; 且卸载会删除全部 7 个 SR-IOV CRD,
    # 任何非本模块资源存在时必须在改动前中止, 避免误删共享/用户资源。
    _rec_rc=0
    component_is_recorded sriov_passthrough || _rec_rc=$?
    case "${_rec_rc}" in
        0) ;;
        1)
            say "  sriov_passthrough: 未发现本安装器的安装登记 → 不做所有权推定, 跳过卸载(保留全部资源)"
            say "    如确认是本安装器残留但登记缺失: 核对 kubectl -n ${NS} get deploy,sriovnetworknodepolicy,sriovoperatorconfig 后手工处理"
            exit 0 ;;
        *)
            err "  sriov_passthrough: 读取安装登记失败 → 无法确认归属, 中止卸载(未做任何修改)"
            exit 1 ;;
    esac
    _pol_prefix="${SRIOV_POLICY_NAME:-metax-vfio-passthrough}"
    _foreign=""
    if ! _foreign="$(_sriov_foreign_resources "${NS}" "${_pol_prefix}")"; then
        err "  sriov_passthrough: 无法确认 SR-IOV 资源归属 → 中止卸载(未做任何修改)"
        exit 1
    fi
    if [ -n "${_foreign}" ]; then
        err "  sriov_passthrough: 检测到非本模块管理的 SR-IOV 资源, 中止卸载(未做任何修改)"
        printf '%s\n' "${_foreign}" | sed 's/^/    /'
        err "  卸载会删除全部 7 个 SR-IOV CRD 及其下所有自定义资源(集群级, 非仅本模块 policy)"
        err "  本模块仅拥有: SriovNetworkNodePolicy(${NS}, 名称前缀 ${_pol_prefix})、"
        err "    SriovOperatorConfig(${NS}/default) 与 operator 生成的 SriovNetworkNodeState(${NS})"
        err "  请先备份/删除/迁移以上非本模块资源, 再重跑卸载"
        exit 1
    fi
    say "  sriov_passthrough: 删除 policy / helm release / CRD ..."
    # 先删 policy: 停掉 config-daemon 的 VF 配置循环, 再卸 operator。
    _pols="$(SSH "${K}" -n "${NS}" get sriovnetworknodepolicy -o name 2>/dev/null || true)"
    while IFS= read -r _p; do
        [ -n "${_p}" ] || continue
        case "${_p##*/}" in
            "${SRIOV_POLICY_NAME:-metax-vfio-passthrough}"*) SSH "${K}" -n "${NS}" delete "${_p}" --ignore-not-found=true >/dev/null 2>&1 || true ;;
        esac
    done <<< "${_pols}"
    # SR-IOV 卸载前先撤销 MetaX 的 virtDriver, 避免 ClusterOperator 指向不再存在的 vfio 配置。
    printf '%s' '{"spec":{"vendor":{"virtDriver":""},"driver":{"cmInit":{"vfio":{"vfio":""}}}}}' \
        | SSH "${K}" -n "${METAX_NS}" patch clusteroperator "${METAX_CO}" --type merge \
            --patch-file=/dev/stdin >/dev/null 2>&1 || true
    _uninstall_kubevirt_host_devices || true
    if command -v helm >/dev/null 2>&1 && sync_kubeconfig >/dev/null 2>&1; then
        helm uninstall "${REL}" -n "${NS}" --wait --timeout 180s >/dev/null 2>&1 \
            || warn "  helm uninstall ${REL} 未完成(残留由 CRD 清理兜底)"
    else
        warn "  helm 不可用 / kubeconfig 同步失败 → 跳过 helm uninstall, 直接清理 CRD"
    fi
    for _crd in sriovnetworknodepolicies.sriovnetwork.openshift.io \
                sriovnetworknodestates.sriovnetwork.openshift.io \
                sriovoperatorconfigs.sriovnetwork.openshift.io \
                sriovnetworks.sriovnetwork.openshift.io \
                sriovibnetworks.sriovnetwork.openshift.io \
                ovsnetworks.sriovnetwork.openshift.io \
                sriovnetworkpoolconfigs.sriovnetwork.openshift.io; do
        delete_crd_with_finalizer_cleanup "${_crd}"
    done
    ok "  sriov_passthrough 已卸载(MetaX virtDriver 与 KubeVirt permittedHostDevices 已撤销)"
    exit 0
fi

_sriov_on=0
case "${SRIOV_PASSTHROUGH_ENABLED:-false}" in
    true|True|1|yes|on) _sriov_on=1 ;;
esac
[ "${_sriov_on}" = "1" ] || { say "SRIOV_PASSTHROUGH_ENABLED=false, 跳过 SR-IOV 直通"; exit 0; }

[ "${VM_SUPPORT_ENABLED:-false}" = "true" ] \
    || { err "SRIOV_PASSTHROUGH_ENABLED=true 需要 VM_SUPPORT_ENABLED=true(VM 宿主/CNAO/nmstate 前置)"; exit 1; }
[ "${METAX_GPU_ENABLED:-false}" = "true" ] \
    || { err "SRIOV_PASSTHROUGH_ENABLED=true 需要 METAX_GPU_ENABLED=true(MetaX GPU Operator 前置)"; exit 1; }

init_remote_kubectl || exit 1
REG_IP="${REGISTRY_IP:-$(first_master_ip)}"
REG_BASE="${REGISTRY_DOMAIN:-${REG_IP}}:${REGISTRY_PORT:-5000}"
REG_DIRECT="${REGISTRY_DIRECT:-${REG_IP}:${REGISTRY_PORT:-5000}}"
PUSH_REPO="${REG_DIRECT}/sriov"
IMAGE_BASE="${REG_BASE}/sriov"

[ -f "${CHART_TGZ}" ] \
    || { err "vendored chart 缺失: ${CHART_TGZ}（deployments/cubestack-addon/sriov/）"; exit 1; }
command -v helm >/dev/null 2>&1 || { err "未找到 helm(需 3.0+); 请先安装 Helm"; exit 1; }
command -v skopeo >/dev/null 2>&1 || { err "未找到 skopeo(离线镜像推送必需)"; exit 1; }

case "${SRIOV_DEVICE_TYPE:-vfio-pci}" in
    vfio-pci) ;;
    *) err "SRIOV_DEVICE_TYPE=${SRIOV_DEVICE_TYPE:-} 非法; 本功能只支持 vfio-pci(故事范围)"; exit 1 ;;
esac
case "${SRIOV_LINK_TYPE:-eth}" in
    eth|ib) ;;
    *) err "SRIOV_LINK_TYPE=${SRIOV_LINK_TYPE:-} 非法(eth|ib)"; exit 1 ;;
esac
case "${SRIOV_IS_RDMA:-false}" in
    true|false) ;;
    *) err "SRIOV_IS_RDMA=${SRIOV_IS_RDMA:-} 非法(true|false)"; exit 1 ;;
esac
case "${SRIOV_NUM_VFS:-}" in
    ''|*[!0-9]*|0) err "SRIOV_NUM_VFS=${SRIOV_NUM_VFS:-} 非法(需正整数)"; exit 1 ;;
esac
case "${RES_PREFIX}" in
    ''|*[!a-z0-9.-]*|.*|*.) err "SRIOV_RESOURCE_PREFIX=${RES_PREFIX} 非法(小写 DNS 域)"; exit 1 ;;
esac
case "${RES_NAME}" in
    ''|*[!a-z0-9-]*) err "SRIOV_RESOURCE_NAME=${RES_NAME} 非法(小写字母/数字/-)"; exit 1 ;;
esac
if ! _MASTER_PLACEMENT_MODE="$(bool_normalize "${MASTER_PLACEMENT}")"; then
    err "SRIOV_MASTER_PLACEMENT 仅支持 true|false(当前=${MASTER_PLACEMENT})"; exit 1
fi
if [ -z "${SRIOV_PF_NAMES:-}" ] && [ -z "${SRIOV_ROOT_DEVICES:-}" ]; then
    err "SRIOV_PASSTHROUGH_ENABLED=true 需要 SRIOV_PF_NAMES 或 SRIOV_ROOT_DEVICES 至少一项"
    err "  · GPU/加速卡无 netdev 时用 SRIOV_ROOT_DEVICES(PCI BDF, 逗号分隔, 如 0000:3b:00.0)"
    err "  · 网卡 PF 用 SRIOV_PF_NAMES(如 eth0; 支持 eth0#0-7 写法)"
    exit 1
fi

_sriov_csv_to_list() {  # <csv> [validate-regex] → 每行一项(trim/去空); 失败返回 1
    local csv="${1:-}" re="${2:-}" _x
    local IFS=','
    for _x in ${csv}; do
        _x="${_x#"${_x%%[![:space:]]*}"}"; _x="${_x%"${_x##*[![:space:]]}"}"
        [ -n "${_x}" ] || continue
        if [ -n "${re}" ] && ! printf '%s' "${_x}" | grep -Eq "${re}"; then
            err "非法列表项: '${_x}'"; return 1
        fi
        printf '%s\n' "${_x}"
    done
}
_sriov_csv_array() {  # <varname> <csv> <desc> [regex]
    local _var="$1" _csv="$2" _desc="$3" _re="${4:-}" _out
    if ! _out="$(_sriov_csv_to_list "${_csv}" "${_re}")"; then
        err "${_desc} 解析失败"; exit 1
    fi
    if [ -z "${_out}" ]; then
        eval "${_var}=()"
    else
        mapfile -t "${_var}" <<< "${_out}"
    fi
}
_sriov_csv_array PF_NAMES "${SRIOV_PF_NAMES:-}" "SRIOV_PF_NAMES" '^[A-Za-z0-9_.-]{1,15}(#[0-9]+-[0-9]+)?$'
_sriov_csv_array ROOT_DEVS "${SRIOV_ROOT_DEVICES:-}" "SRIOV_ROOT_DEVICES" '^[0-9A-Fa-f]{4}:[0-9A-Fa-f]{2}:[0-9A-Fa-f]{2}\.[0-7]$'

# ---------------- 目标节点解析(hostname/IP → K8s node name) ----------------
_k8s_node_name() {  # <hostname-or-ip>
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

_POLICY_NODES_CSV="${SRIOV_POLICY_NODES:-}"
if [ -z "${_POLICY_NODES_CSV}" ]; then
    _hosts_out="$(vm_hosts_resolve)" || exit 1
    _POLICY_NODES_CSV="$(printf '%s' "${_hosts_out}" | paste -sd, -)"
fi
[ -n "${_POLICY_NODES_CSV}" ] || { err "SRIOV_POLICY_NODES 为空且 VM_HOSTS 未选出节点"; exit 1; }
NODE_NAMES=()
_sriov_csv_array POLICY_HOSTS "${_POLICY_NODES_CSV}" "SRIOV_POLICY_NODES"
for _h in "${POLICY_HOSTS[@]}"; do
    [ -n "${_h}" ] || continue
    _n="$(_k8s_node_name "${_h}")" || { err "无法把 '${_h}' 解析为 K8s node(检查 SRIOV_POLICY_NODES/VM_HOSTS)"; exit 1; }
    case " ${NODE_NAMES[*]:-} " in *" ${_n} "*) continue ;; esac
    NODE_NAMES+=("${_n}")
done
[ "${#NODE_NAMES[@]}" -gt 0 ] || { err "SRIOV_POLICY_NODES 未解析出节点"; exit 1; }

for _n in "${NODE_NAMES[@]}"; do
    SSH "${K}" get node "${_n}" -o json 2>/dev/null | python3 -c '
import json,sys
d=json.load(sys.stdin)
print("1" if (d.get("status",{}).get("capacity",{}) or {}).get("metax-tech.com/gpu") else "0")
' 2>/dev/null | grep -qx 1 \
        || warn "  ${_n}: 未看到 metax-tech.com/gpu capacity(直通仍可继续, 但请确认节点是 MetaX GPU 宿主)"
done

# ---------------- 离线镜像推送 ----------------
skopeo_require sriov
wait_registry_ready "http://${REG_DIRECT}/v2/" 30 \
    || { err "集群内置 registry ${REG_DIRECT}/v2/ 30s 内不可达"; exit 1; }
_push_one() {  # <name> <tag>
    local name="$1" tag="$2" tar
    if reg_has_tag "${PUSH_REPO}" "${name}" "${tag}"; then
        say "  registry 已有 sriov/${name}:${tag}, 跳过推送"
        return 0
    fi
    tar="$(find_offline_tar "${name}:${tag}" "*.tar" "${SAVE_DIR}")" || tar=""
    [ -n "${tar}" ] || {
        err "缺少离线镜像: ${SAVE_DIR} 中找不到内容为 ${name}:${tag} 的 tar"
        err "  请由 release 树/离线同步补齐 offline-files/sriov(versions/base.yaml 的 sriov 组)"
        return 1
    }
    push_image_skopeo "docker-archive:${tar}" "docker://${PUSH_REPO}/${name}:${tag}" \
        && ok "  已推送 sriov/${name}:${tag}" \
        || { err "推送失败: sriov/${name}:${tag}"; return 1; }
}
say "[1/5] 推送 SR-IOV 离线镜像到 ${PUSH_REPO} ..."
_push_one sriov-network-operator "${SRIOV_VERSION}"
_push_one sriov-network-operator-config-daemon "${SRIOV_VERSION}"
_push_one sriov-network-operator-webhook "${SRIOV_VERSION}"
_push_one sriov-cni "${SRIOV_CNI_VERSION}"
_push_one ib-sriov-cni "${SRIOV_IB_CNI_VERSION}"
_push_one ovs-cni-plugin "${SRIOV_OVS_CNI_VERSION}"
_push_one rdma-cni "${SRIOV_RDMA_CNI_VERSION}"
_push_one sriov-network-device-plugin "${SRIOV_DEVICE_PLUGIN_VERSION}"
_push_one network-resources-injector "${SRIOV_NRI_VERSION}"
_push_one sriov-network-metrics-exporter "${SRIOV_METRICS_EXPORTER_VERSION}"
_push_one kube-rbac-proxy "${SRIOV_KUBE_RBAC_PROXY_VERSION}"

# ---------------- helm 安装 operator(恒用 vendored 原版 chart tgz) ----------------
say "[2/5] helm 安装 ${REL} → ${NS}(chart=$(basename "${CHART_TGZ}"), registry=${REG_BASE}) ..."
API_ENTRY_IP="$(api_entry_ip)" || exit 1
ensure_hosts_entry "${REG_IP}" "${REGISTRY_DOMAIN}"
ensure_hosts_entry "${API_ENTRY_IP}" "${API_DOMAIN}"
sync_kubeconfig \
    && ok "  宿主机 ~/.kube/config 已同步(API ${API_DOMAIN}→${API_ENTRY_IP})" \
    || { err "宿主机无法访问集群(admin.conf 同步失败)"; exit 1; }

_DISABLE_DRAIN="${SRIOV_DISABLE_DRAIN:-false}"
case "${_DISABLE_DRAIN}" in true|false) ;; *) err "SRIOV_DISABLE_DRAIN 非法(true|false)"; exit 1 ;; esac
_CONFIG_MODE="${SRIOV_CONFIGURATION_MODE:-daemon}"
case "${_CONFIG_MODE}" in daemon|systemd) ;; *) err "SRIOV_CONFIGURATION_MODE 非法(daemon|systemd)"; exit 1 ;; esac

# chart 只保留原版 tgz: 临时解压取 crds/ 预应用(SSA 幂等), values.yaml 临时生成。
_WORK="$(mktemp -d)"
trap 'rm -rf "${_WORK}"' EXIT
tar -xzf "${CHART_TGZ}" -C "${_WORK}" \
    || { err "解压 chart 失败: ${CHART_TGZ}"; exit 1; }
CHART_DIR="$(find "${_WORK}" -mindepth 1 -maxdepth 1 -type d | head -1 || true)"
[ -n "${CHART_DIR}" ] && [ -d "${CHART_DIR}/crds" ] \
    || { err "chart 内未找到 crds/ 目录(${CHART_TGZ} 结构异常?)"; exit 1; }

say "  预应用 chart CRD(crds/ 目录, SSA 幂等) ..."
for _crd in "${CHART_DIR}"/crds/*.yaml; do
    [ -f "${_crd}" ] || continue
    if cat "${_crd}" | SSH "${K}" apply --server-side --force-conflicts -f - >/dev/null 2>&1; then
        ok "  CRD 已应用: $(basename "${_crd}")"
    else
        err "CRD apply 失败: $(basename "${_crd}")"; exit 1
    fi
done

VALUES_FILE="${_WORK}/values.yaml"
cat > "${VALUES_FILE}" <<EOF
operator:
  fullnameOverride: "${REL}"
  clusterType: kubernetes
  resourcePrefix: "${RES_PREFIX}"
EOF
if [ "${_MASTER_PLACEMENT_MODE}" = "true" ]; then
    cat >> "${VALUES_FILE}" <<'EOF'
  nodeSelector:
    node-role.kubernetes.io/control-plane: ""
  affinity:
    nodeAffinity:
      requiredDuringSchedulingIgnoredDuringExecution:
        nodeSelectorTerms:
          - matchExpressions:
              - key: node-role.kubernetes.io/control-plane
                operator: Exists
  tolerations:
    - key: node-role.kubernetes.io/master
      operator: Exists
      effect: NoSchedule
    - key: node-role.kubernetes.io/control-plane
      operator: Exists
      effect: NoSchedule
    - key: node.kubernetes.io/unschedulable
      operator: Exists
      effect: NoSchedule
EOF
else
    warn "  SRIOV_MASTER_PLACEMENT=false: 非 DaemonSet operator Pod 不强制调度到 master(按 chart 默认)"
fi
cat >> "${VALUES_FILE}" <<EOF
sriovOperatorConfig:
  deploy: true
  disableDrain: ${_DISABLE_DRAIN}
  configurationMode: "${_CONFIG_MODE}"
  # kubespray 节点无 node-role.kubernetes.io/worker label; 用 os=linux 让 config-daemon 在所有 Linux 节点调度
  configDaemonNodeSelector:
    kubernetes.io/os: "linux"
images:
  operator: "${IMAGE_BASE}/sriov-network-operator:${SRIOV_VERSION}"
  sriovConfigDaemon: "${IMAGE_BASE}/sriov-network-operator-config-daemon:${SRIOV_VERSION}"
  webhook: "${IMAGE_BASE}/sriov-network-operator-webhook:${SRIOV_VERSION}"
  sriovCni: "${IMAGE_BASE}/sriov-cni:${SRIOV_CNI_VERSION}"
  ibSriovCni: "${IMAGE_BASE}/ib-sriov-cni:${SRIOV_IB_CNI_VERSION}"
  ovsCni: "${IMAGE_BASE}/ovs-cni-plugin:${SRIOV_OVS_CNI_VERSION}"
  rdmaCni: "${IMAGE_BASE}/rdma-cni:${SRIOV_RDMA_CNI_VERSION}"
  sriovDevicePlugin: "${IMAGE_BASE}/sriov-network-device-plugin:${SRIOV_DEVICE_PLUGIN_VERSION}"
  resourcesInjector: "${IMAGE_BASE}/network-resources-injector:${SRIOV_NRI_VERSION}"
  metricsExporter: "${IMAGE_BASE}/sriov-network-metrics-exporter:${SRIOV_METRICS_EXPORTER_VERSION}"
  metricsExporterKubeRbacProxy: "${IMAGE_BASE}/kube-rbac-proxy:${SRIOV_KUBE_RBAC_PROXY_VERSION}"
EOF

helm upgrade --install "${REL}" "${CHART_TGZ}" \
    --namespace "${NS}" --create-namespace \
    -f "${VALUES_FILE}" \
    --wait --timeout 300s \
    || { err "helm 安装 ${REL} 失败/超时(检查镜像推送与 chart values)"; exit 1; }
SSH "${K}" -n "${NS}" rollout status deploy/"${REL}" --timeout=5m >/dev/null 2>&1 \
    || { err "SR-IOV operator Deployment 未 Ready"; exit 1; }
wait_crd_established "sriovnetworknodepolicies.sriovnetwork.openshift.io" "sriovnetworknodepolicies" 24 \
    || { err "SriovNetworkNodePolicy CRD 未就绪"; exit 1; }
ok "  operator Ready, CRD 就绪"

# ---------------- policy(逐节点) ----------------
say "[3/5] 创建 SriovNetworkNodePolicy(${RESOURCE}, deviceType=${SRIOV_DEVICE_TYPE:-vfio-pci}) ..."
# 收敛旧 policy: 同名前缀但已不在本次节点集合中的条目(节点缩容/改名后 --fresh 重跑)。
_expected=" "
for _n in "${NODE_NAMES[@]}"; do
    _expected+="$(vm_host_nncp_name "${_n}" "${SRIOV_POLICY_NAME:-metax-vfio-passthrough}") "
done
_pols="$(SSH "${K}" -n "${NS}" get sriovnetworknodepolicy -o name 2>/dev/null || true)"
while IFS= read -r _p; do
    [ -n "${_p}" ] || continue
    _pn="${_p##*/}"
    case "${_pn}" in
        "${SRIOV_POLICY_NAME:-metax-vfio-passthrough}"*)
            case " ${_expected} " in
                *" ${_pn} "*) ;;
                *) SSH "${K}" -n "${NS}" delete "${_p}" --ignore-not-found=true >/dev/null 2>&1 || true
                   say "  已删除不再需要的旧 policy ${_pn}" ;;
            esac ;;
    esac
done <<< "${_pols}"
for _n in "${NODE_NAMES[@]}"; do
    _pol="$(vm_host_nncp_name "${_n}" "${SRIOV_POLICY_NAME:-metax-vfio-passthrough}")"
    vm_nncp_name_valid "${_pol}" || { err "policy 名非法: ${_pol}"; exit 1; }
    python3 - "${_n}" "${_pol}" "${RES_NAME}" "${SRIOV_NUM_VFS:-8}" \
        "${SRIOV_DEVICE_TYPE:-vfio-pci}" "${SRIOV_LINK_TYPE:-eth}" "${SRIOV_IS_RDMA:-false}" \
        "${PF_NAMES[*]:-}" "${ROOT_DEVS[*]:-}" "${NS}" <<'PY' \
        | SSH "${K}" apply -f - >/dev/null
import json, sys
node, name, res, numvfs, devtype, linktype, isrdma, pfs, roots, ns = sys.argv[1:11]
spec = {
    "resourceName": res,
    "deviceType": devtype,
    "linkType": linktype,
    "isRdma": isrdma == "true",
    "numVfs": int(numvfs),
    "nodeSelector": {"kubernetes.io/hostname": node},
}
nic = {}
if pfs.strip():
    nic["pfNames"] = pfs.split()
if roots.strip():
    nic["rootDevices"] = roots.split()
if nic:
    spec["nicSelector"] = nic
print(json.dumps({
    "apiVersion": "sriovnetwork.openshift.io/v1",
    "kind": "SriovNetworkNodePolicy",
    "metadata": {"name": name, "namespace": ns},
    "spec": spec,
}))
PY
done

# ---------------- 等 NodeState/资源可分配 ----------------
_timeout="${SRIOV_READY_TIMEOUT:-600}"
for _n in "${NODE_NAMES[@]}"; do
    _start="$(date +%s)"
    _ok=0
    while :; do
        _state="$(SSH "${K}" -n "${NS}" get sriovnetworknodestate "${_n}" -o json 2>/dev/null \
            | python3 -c 'import sys,json;d=json.load(sys.stdin);print(d.get("status",{}).get("syncStatus",""))' 2>/dev/null || true)"
        [ "${_state}" = "Succeeded" ] && { _ok=1; break; }
        [ $(( $(date +%s) - _start )) -lt "${_timeout}" ] || break
        sleep 5
    done
    [ "${_ok}" = "1" ] || {
        _pol="$(vm_host_nncp_name "${_n}" "${SRIOV_POLICY_NAME:-metax-vfio-passthrough}")"
        err "  ${_n}: SriovNetworkNodeState 在 ${_timeout}s 内未 Succeeded(当前: ${_state:-未知})"
        err "  排查: kubectl -n ${NS} get sriovnetworknodepolicy ${_pol} -o yaml; kubectl -n ${NS} logs ds/sriov-network-config-daemon"
        exit 1
    }
    _alloc=""
    for _i in $(seq 1 24); do
        _alloc="$(SSH "${K}" get node "${_n}" -o json 2>/dev/null | python3 -c '
import json,sys
d=json.load(sys.stdin)
print((d.get("status",{}).get("allocatable",{}) or {}).get(sys.argv[1],""))
' "${RESOURCE}" 2>/dev/null || true)"
        [ -n "${_alloc}" ] && [ "${_alloc}" != "0" ] && break
        sleep 5
    done
    [ -n "${_alloc}" ] && [ "${_alloc}" != "0" ] \
        || { err "  ${_n}: allocatable ${RESOURCE} 未出现(device plugin/config-daemon 未注册)"; exit 1; }
    ok "  ${_n}: policy Succeeded, allocatable ${RESOURCE}=${_alloc}"
done

# ---------------- MetaX ClusterOperator vfio 配置 ----------------
say "[4/5] patch MetaX ClusterOperator(${METAX_NS}/${METAX_CO}: virtDriver=vfio-pci) ..."
_vfio_nodes_csv="${METAX_VFIO_NODES:-}"
[ -n "${_vfio_nodes_csv}" ] || _vfio_nodes_csv="$(printf '%s,' "${NODE_NAMES[@]}")"
VFIO_NODES=()
_sriov_csv_array VFIO_HOSTS "${_vfio_nodes_csv}" "METAX_VFIO_NODES"
for _h in "${VFIO_HOSTS[@]}"; do
    [ -n "${_h}" ] || continue
    _n="$(_k8s_node_name "${_h}")" || { err "无法解析 METAX_VFIO_NODES 项 '${_h}'"; exit 1; }
    VFIO_NODES+=("${_n}")
done
[ "${#VFIO_NODES[@]}" -gt 0 ] || { err "MetaX vfio 配置没有节点"; exit 1; }
_vfio_patch="$(python3 - "${METAX_VIRT_DRIVER:-vfio-pci}" "${METAX_VFIO_GPUS:-}" "${VFIO_NODES[@]}" <<'PY'
import json, sys
driver, gpus, nodes = sys.argv[1], sys.argv[2], sys.argv[3:]
text = "".join(f'- nodeName: {n}\n  gpus: "{gpus}"\n' for n in nodes)
print(json.dumps({"spec": {"vendor": {"virtDriver": driver},
                           "driver": {"cmInit": {"vfio": {"vfio": text}}}}}))
PY
)"
SSH "${K}" -n "${METAX_NS}" get clusteroperator "${METAX_CO}" >/dev/null 2>&1 \
    || { err "MetaX ClusterOperator ${METAX_NS}/${METAX_CO} 不存在; 请先 --steps metax_gpu"; exit 1; }
printf '%s' "${_vfio_patch}" | SSH "${K}" -n "${METAX_NS}" patch clusteroperator "${METAX_CO}" --type merge \
    --patch-file=/dev/stdin >/dev/null \
    || { err "patch MetaX ClusterOperator vfio 配置失败"; exit 1; }
ok "  ClusterOperator virtDriver=${METAX_VIRT_DRIVER:-vfio-pci}, vfio 节点: ${VFIO_NODES[*]}"

# ---------------- KubeVirt permittedHostDevices ----------------
say "[5/5] patch KubeVirt permittedHostDevices(${RESOURCE}) ..."
_KV_DEFERRED=0
if [ "${KUBEVIRT_PERMITTED_HOST_DEVICES_ENABLED:-true}" = "true" ]; then
    if ! SSH "${K}" -n "${KUBEVIRT_NS}" get kubevirt kubevirt >/dev/null 2>&1; then
        # 平台 operator 通过 CubeStackCluster CR 异步创建 KubeVirt CR; 平台模块存在时
        # 短暂等待其出现, 让全量离线安装一步到位(KUBEVIRT_CR_WAIT_TIMEOUT=0 可关闭)。
        _kv_wait="${KUBEVIRT_CR_WAIT_TIMEOUT:-120}"
        case "${_kv_wait}" in ''|*[!0-9]*) _kv_wait=120 ;; esac
        _platform_deploy="${CUBESTACK_PLATFORM_MODULES_DIR:-${REPO_ROOT}/deployments/modules}/deploy.sh"
        if [ -f "${_platform_deploy}" ] && [ "${_kv_wait}" -gt 0 ]; then
            say "  等待 KubeVirt CR(${KUBEVIRT_NS}/kubevirt) 由平台 operator 创建(最长 ${_kv_wait}s)..."
            _kv_deadline=$(( $(date +%s) + _kv_wait ))
            while ! SSH "${K}" -n "${KUBEVIRT_NS}" get kubevirt kubevirt >/dev/null 2>&1; do
                [ "$(date +%s)" -lt "${_kv_deadline}" ] || break
                sleep 5
            done
        fi
    fi
    if ! SSH "${K}" -n "${KUBEVIRT_NS}" get kubevirt kubevirt >/dev/null 2>&1; then
        _KV_DEFERRED=1
        warn "KubeVirt CR(${KUBEVIRT_NS}/kubevirt)不存在, 跳过 permittedHostDevices"
        warn "  KubeVirt 由 cubestack-operator 安装后, 重跑 --steps sriov_passthrough 即可补齐"
        warn "  (本模块幂等可重复执行, 重试无需 --fresh; --fresh 会清空全部断点状态并触发覆盖/数据保护门禁)"
    else
        _selectors_csv="${KUBEVIRT_PCI_VENDOR_SELECTOR:-}"
        if [ -z "${_selectors_csv}" ]; then
            _selector_detect_err() {  # <reason>: 自动采集不可信时 fail-fast, 绝不写入 partial selector
                err "无法自动采集 MetaX PCI selector($1)"
                err "  请显式设置 KUBEVIRT_PCI_VENDOR_SELECTOR=9999:<device>, 或在直通节点执行: lspci -Dn | awk '\$3 ~ /^9999:/ {print \$3}'"
                exit 1
            }
            _detect=""
            for _n in "${NODE_NAMES[@]}"; do
                _ip="$(SSH "${K}" get node "${_n}" -o jsonpath='{.status.addresses[?(@.type=="InternalIP")].address}' 2>/dev/null || true)"
                [ -n "${_ip}" ] || _selector_detect_err "${_n}: 无法获取 InternalIP"
                _u="$(ssh_user_for_ip "${_ip}")"
                if ! _out="$(ssh -i "${SSH_KEY}" -o BatchMode=yes ${SSH_OPTS} -o ConnectTimeout=8 "${_u}@${_ip}" \
                    "out=\$(sudo lspci -Dn 2>/dev/null) || exit 1; printf '%s\\n' \"\$out\" | awk 'tolower(\$3) ~ /^9999:/ {print tolower(\$3)}'" </dev/null 2>/dev/null)"; then
                    _selector_detect_err "${_n}: SSH/lspci 采集失败"
                fi
                [ -n "${_out}" ] && _detect="${_detect}${_out}
"
            done
            _detect="$(printf '%s' "${_detect}" | awk 'NF' | sort -u)"
            [ -n "${_detect}" ] || _selector_detect_err "直通节点未发现 9999:* PCI 设备"
            _selectors_csv="$(printf '%s\n' "${_detect}" | paste -sd, -)"
        fi
        _sriov_csv_array _selectors "${_selectors_csv}" "KUBEVIRT_PCI_VENDOR_SELECTOR" '^[0-9A-Fa-f]{4}:[0-9A-Fa-f]{4}$'
        [ "${#_selectors[@]}" -gt 0 ] || { err "KUBEVIRT_PCI_VENDOR_SELECTOR 未解析出 selector"; exit 1; }
        _kv_patch="$(SSH "${K}" -n "${KUBEVIRT_NS}" get kubevirt kubevirt -o json 2>/dev/null | \
            python3 -c '
import json,sys
d=json.load(sys.stdin); res=sys.argv[1]; sels=sys.argv[2:]
cfg=(d.get("spec",{}).get("configuration",{}) or {})
phd=cfg.get("permittedHostDevices",{}) or {}
items=[x for x in (phd.get("pciHostDevices") or []) if x.get("resourceName")!=res]
for s in sels:
    items.append({"pciVendorSelector": s.upper(), "resourceName": res, "externalResourceProvider": True})
print(json.dumps({"spec":{"configuration":{"permittedHostDevices":{"pciHostDevices":items}}}}))
' "${RESOURCE}" "${_selectors[@]}")" || { err "生成 KubeVirt patch 失败"; exit 1; }
        printf '%s' "${_kv_patch}" | SSH "${K}" -n "${KUBEVIRT_NS}" patch kubevirt kubevirt --type merge \
            --patch-file=/dev/stdin >/dev/null \
            || { err "patch KubeVirt permittedHostDevices 失败"; exit 1; }
        ok "  permittedHostDevices: ${RESOURCE} ← ${_selectors[*]}"
    fi
else
    say "KUBEVIRT_PERMITTED_HOST_DEVICES_ENABLED=false, 跳过 KubeVirt patch"
fi

record_installed_component sriov_passthrough
if [ "${_KV_DEFERRED}" = "1" ]; then
    ok "SR-IOV 直通主体完成(operator/policy/vfio); KubeVirt permittedHostDevices 待就绪后重跑 --steps sriov_passthrough 补齐"
else
    ok "SR-IOV 直通配置完成: ${RESOURCE} 可分配而节点 ${NODE_NAMES[*]}; MetaX virtDriver=vfio-pci"
fi
