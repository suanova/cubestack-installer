#!/bin/bash
# ============================================================
# MODULE: amd_gpu
# DESC: 部署 AMD GPU Operator(ROCm 官方)—— 离线=镜像集推入集群内置 registry + vendored
#       chart 安装;在线=按 chart 定义(或 Harbor 镜像前缀)直接拉取。默认使用宿主 inbox 驱动。
# PHASE: addon
# DEFAULT: 0
# REPEAT: 0
# TOGGLE: AMD_GPU_OPERATOR_ENABLED
# ALIAS: amd_gpu_operator
# UNINSTALL: 1
# REQUIRES: k8s_deploy k8s_registry
# 说明:
#   · 版本/开关全部来自 cluster.conf(AMD_GPU_* / ONLINE_DEPLOY_AMD_GPU_OPERATOR / REGISTRY_* / NODES),
#     无硬编码; 版本变量由 versions/base.yaml 经 make sync-versions 生成。
#   · 驱动策略(AMD_GPU_DRIVER_DEPLOY):
#       auto(默认): 所有有卡节点 /dev/kfd 可用 → driver.enable=false + KMM 关闭(inbox);
#                   任一有卡节点缺宿主驱动 → fail-fast, 给出「装宿主驱动」或「显式 kmm」两条路;
#       inbox:      强制 driver.enable=false + KMM 关闭(缺宿主驱动仅告警, 由用户自行补);
#       kmm:        启用 KMM(driver.enable=true), 要求 CERT_MANAGER_ENABLED=true 且
#                   预编译驱动镜像 tag 已存在于 AMD_GPU_DRIVER_IMAGE; **不支持离线集群内构建**。
#   · 离线 / 在线模式(对齐 NVIDIA 模块):
#       false(默认/离线): 镜像集 = chart 渲染提取(tools/images/amd-chart-images.sh, 唯一来源)
#             → 从离线 tar 推入集群内置 registry 的 mirrors/<上游域>/<路径>
#             → 各组件 image/repository 覆写为集群 registry(节点只从 registry 拉);
#       true(在线): 不推不搬; 若配置 AMD_GPU_OPERATOR_ONLINE_IMAGE_BASE=<Harbor>/mirrors,
#             所有镜像覆写为该前缀; 留空则按 chart 定义直连 docker.io(逃生口)。
#   · chart: vendored 副本恒用(cubestack-addon/amd-gpu-operator/<tgz>+sha256 边车);
#     AMD_GPU_OPERATOR_CHART_SYNC=auto 仅在线部署(ONLINE_DEPLOY_AMD_GPU_OPERATOR=true)时探测
#     rocm.github.io 刷新; 默认离线部署固定 offline(纯本地, 不访问公网)。
#   · NFD: NFD_ENABLED=true(kubespray 已布 NFD)时自动 nfd.enabled=false;
#     否则 operator 自带 NFD(v0.18.3, 镜像在本集内)。
#   · Radeon 健康阈值兼容(2026-12-21 W7900D 实机): Radeon(消费级/工作站, Navi31)在宿主 GECC
#     未启用时, exporter 内置较新 amdsmi 读出的 GPU_ECC_UNCORRECT_UMC 会持续递增(假计数),
#     默认健康阈值 0 将其判 unhealthy → 节点 metricsexporter...state=unhealthy、allocatable=0;
#     检测到 Radeon 节点时自动下发 ConfigMap(amd-exporter-health-config) 放宽 UMC 阈值并让
#     DeviceConfig.metricsExporter.config 引用它; Instinct 等专业卡不启用该兼容。
#   · 支持边界(如实标注): DRA / test-runner / DCM / ANR(remediation) 默认关闭且未纳入离线镜像集;
#     KMM 离线仅支持预编译驱动镜像, 集群内构建需外网包源; 无 AMD 卡集群走组件级快路径。
#   · master placement(AMD_GPU_OPERATOR_MASTER_PLACEMENT, 默认 true): 非 DaemonSet 组件
#     (gpu-operator controller、KMM controller/webhook、内嵌 NFD master/gc 及 Helm hook Job)
#     通过 values-master-placement.yaml 强制调度到 master(control-plane required 亲和 +
#     control-plane/master/unschedulable toleration); DaemonSet 组件(device plugin /
#     node labeller / metrics exporter / NFD worker / KMM worker)不受约束。
#     remediation 恒关闭(remediation.enabled=false)且 chart 未暴露其 tolerations values,
#     不纳入该 values。
# 数据源: cluster.conf (AMD_GPU_* / ONLINE_DEPLOY_AMD_GPU_OPERATOR / NFD_ENABLED /
#         REGISTRY_* / NODES / SSH_KEY_NAME)
# 用法:   sudo ./deploy-cluster.sh --steps amd_gpu
# ============================================================
set -euo pipefail

# shellcheck source=lib-common.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/../../lib-common.sh"
load_config

# 清理 Helm release 遗留/孤儿的集群级资源(按 Helm 注记精确匹配 release-name + release-namespace)。
# 背景(2026-12-22 实机): helm uninstall --wait 会卡在带 finalizer 的 DeviceConfig 上超时;
# 随后命名空间被强制删除 → release secret 消失, Helm 无法再追踪, 但 chart 的集群级资源
# (ClusterRole/Binding、DeviceClass、NodeFeatureRule、webhook)仍带旧 release-namespace 注记,
# 换命名空间重装时 helm install 报 "invalid ownership metadata"。这里不依赖 release secret,
# 按注记幂等清理; 只删同时匹配 release-name 与 release-namespace 的资源, 不误伤同名 release。
_amd_cleanup_helm_cluster_resources() {   # <namespace> <release>
    local _ns="$1" _rel="$2" _kind _json _names
    for _kind in clusterrole clusterrolebinding \
                 deviceclasses.resource.k8s.io \
                 nodefeaturerules.nfd.k8s-sigs.io \
                 validatingwebhookconfigurations.admissionregistration.k8s.io \
                 mutatingwebhookconfigurations.admissionregistration.k8s.io; do
        _json="$( (SSH "${K}" get "${_kind}" -o json 2>/dev/null) || true )"
        [ -n "${_json}" ] || continue
        _names="$(printf '%s' "${_json}" | python3 -c '
import json, sys
rel, ns = sys.argv[1], sys.argv[2]
try:
    d = json.load(sys.stdin)
except Exception:
    sys.exit(0)
names = []
for it in d.get("items", []) or []:
    md = it.get("metadata", {}) or {}
    ann = md.get("annotations") or {}
    if ann.get("meta.helm.sh/release-name") == rel and ann.get("meta.helm.sh/release-namespace") == ns:
        name = md.get("name", "")
        if name:
            names.append(name)
if names:
    print(" ".join(names))
' "${_rel}" "${_ns}" 2>/dev/null || true)"
        [ -n "${_names}" ] || continue
        say "  amd: 清理遗留集群级资源 ${_kind}: ${_names}"
        # shellcheck disable=SC2086
        SSH "${K}" delete "${_kind}" ${_names} --ignore-not-found --wait=false >/dev/null 2>&1 </dev/null || true
    done
}

# 卸载分支(优雅覆盖): 位于 TOGGLE 检查之前(GPU 开关关掉也要能卸旧装)。
# 序列: 安装登记归属校验 → DeviceConfig(finalizer 预清) → helm uninstall(尽力)
#       → 集群级 Helm 遗留清理 → CRD → 命名空间。
# ⚠ 资源存在不构成所有权: 只有登记(cubestack-install-record 含 amd_gpu)才允许删除。
if [ "${CUBESTACK_MODULE_ACTION:-install}" = "uninstall" ]; then
    init_remote_kubectl || exit 1
    _ns="${AMD_GPU_OPERATOR_NAMESPACE:-amd-operator}"
    _rel="${AMD_GPU_OPERATOR_RELEASE:-amd-gpu-operator}"
    # ★ 归属判定(2026-12-21 CodeRabbit Major): 命名空间/DeviceConfig CRD 的存在**不能**
    #   当作所有权证据 —— 它们可能属于其它控制器(手工安装的同名 chart、共享 KMM/NFD),
    #   而本分支会删命名空间与集群级 CRD(不可恢复)。只有本安装器的安装登记
    #   (kube-system/cubestack-install-record 含 amd_gpu)才授权卸载。
    _owned=0
    _rec="$( (SSH "${K}" -n kube-system get cm cubestack-install-record -o json 2>/dev/null) || true )"
    if [ -n "${_rec}" ]; then
        _owned="$(printf '%s' "${_rec}" | python3 -c '
import json, sys
try:
    cm = json.load(sys.stdin)
    rec = json.loads((cm.get("data") or {}).get("record.json") or "{}")
except Exception:
    rec = {}
for c in (rec.get("components") or []):
    if isinstance(c, dict) and c.get("key") in ("amd_gpu", "amd_gpu_operator"):
        print(1); break
else:
    print(0)
' 2>/dev/null || echo 0)"
    fi
    if [ "${_owned}" != "1" ]; then
        say "  未发现本安装器的 amd_gpu 安装登记 → 不作为所有权证据, 跳过卸载"
        say "    保留命名空间 ${_ns}/CRD; 确认是残留需手工清理时见 docs/amd-gpu-operator.md 卸载节"
        exit 0
    fi
    # ★ 默认命名空间变更兼容(CodeRabbit Major 2026-12-22): 存量安装可能仍在旧默认
    #   kube-amd-gpu; 必须解析已登记 release 的实际命名空间再卸载/清理集群级遗留。
    _cfg_ns="${_ns}"
    _ns="$(resolve_helm_release_namespace "${_rel}" "${_cfg_ns}" "kube-amd-gpu")"
    if [ "${_ns}" != "${_cfg_ns}" ]; then
        say "  amd: 检测到存量 release 位于命名空间 ${_ns}(配置值 ${_cfg_ns}) → 使用现有命名空间卸载"
    fi
    # DeviceConfig 带 operator finalizer: 必须在 helm uninstall **之前**摘除并有界删除 ——
    # 否则 helm uninstall --wait 会卡在 finalizer 上超时, 随后命名空间被删、release secret
    # 消失, chart 的集群级资源(ClusterRole/Binding、DeviceClass、NodeFeatureRule)成为孤儿,
    # 换命名空间重装时报 Helm "invalid ownership metadata"。
    say "  预清理 DeviceConfig(finalizer)..."
    SSH "${K} -n ${_ns} patch deviceconfig default --type=merge -p '{\"metadata\":{\"finalizers\":null}}' >/dev/null 2>&1" || true
    SSH "timeout 30 ${K} -n ${_ns} delete deviceconfig default --ignore-not-found --wait=false >/dev/null 2>&1" || true
    if command -v helm >/dev/null 2>&1 && sync_kubeconfig >/dev/null 2>&1; then
        say "  amd: helm uninstall ${_rel}(ns=${_ns})..."
        helm uninstall "${_rel}" -n "${_ns}" --wait --timeout 180s >/dev/null 2>&1 \
            || warn "  helm uninstall 未完成(残留由下方清理兜底)"
    else
        warn "  helm 不可用 / kubeconfig 同步失败 → 跳过 helm uninstall, 直接残留清理"
    fi
    # 无论 helm uninstall 成功/超时/无 release, 都按 Helm 注记清理遗留的集群级资源(幂等)。
    _amd_cleanup_helm_cluster_resources "${_ns}" "${_rel}"
    say "  清理 CRD 与命名空间残留(幂等)..."
    for _crd in deviceconfigs.amd.com remediationworkflowstatuses.amd.com \
                modules.kmm.sigs.x-k8s.io nodemodulesconfigs.kmm.sigs.x-k8s.io; do
        delete_crd_with_finalizer_cleanup "${_crd}"
    done
    # NFD CRD 仅删除 operator 自带 NFD 的那一套; 集群级 NFD(NFD_ENABLED=true)归 kubespray 所有。
    if [ "${NFD_ENABLED:-false}" != "true" ]; then
        for _crd in nodefeaturegroups.nfd.k8s-sigs.io nodefeaturerules.nfd.k8s-sigs.io \
                    nodefeatures.nfd.k8s-sigs.io; do
            delete_crd_with_finalizer_cleanup "${_crd}"
        done
    fi
    SSH "${K} patch ns ${_ns} --type=merge -p '{\"metadata\":{\"finalizers\":null}}' >/dev/null 2>&1" || true
    SSH "timeout 30 ${K} delete ns ${_ns} --ignore-not-found --force --grace-period=0 --wait=false >/dev/null 2>&1" </dev/null || true
    ok "  AMD GPU Operator 已卸载"
    say "  注: 节点侧残留(已加载的 amdgpu 模块至重启前、/etc/modprobe.d 黑名单、containerd 配置)"
    say "      不在本分支清理范围 —— 详见 docs/amd-gpu-operator.md 卸载节"
    exit 0
fi

# ---------------- 派生变量(全部来自 cluster.conf) ----------------
NS="${AMD_GPU_OPERATOR_NAMESPACE:-amd-operator}"
RELEASE="${AMD_GPU_OPERATOR_RELEASE:-amd-gpu-operator}"
CHART_VER="${AMD_GPU_OPERATOR_VERSION:-v1.5.1}"
CHART_REF="${AMD_GPU_OPERATOR_CHART_REF:-gpu-operator-charts}"
CHART_REPO="${AMD_GPU_OPERATOR_CHART_REPO:-https://rocm.github.io/gpu-operator}"
CHART_DIR="${REPO_ROOT}/deployments/cubestack-addon/amd-gpu-operator"
CHART_TGZ="${CHART_DIR}/gpu-operator-charts-${CHART_VER}.tgz"
PLACEMENT_VALUES="${CHART_DIR}/values-master-placement.yaml"
MASTER_PLACEMENT="${AMD_GPU_OPERATOR_MASTER_PLACEMENT:-true}"
SYNC_MODE="${AMD_GPU_OPERATOR_CHART_SYNC:-auto}"
ONLINE_DEPLOY="${ONLINE_DEPLOY_AMD_GPU_OPERATOR:-false}"
PLUGIN_VER="${AMD_GPU_DEVICE_PLUGIN_VERSION:-1.31.0.12}"
NFD_TAG="${AMD_GPU_NFD_VERSION:-v0.18.3}"
BUSYBOX_TAG="${AMD_GPU_BUSYBOX_TAG:-1.36}"
ROCM_TERM_TAG="${AMD_GPU_ROCM_TERMINAL_TAG:-6.4}"
DRIVER_MODE="${AMD_GPU_DRIVER_DEPLOY:-auto}"
DRIVER_VERSION="${AMD_GPU_DRIVER_VERSION:-30.20.1}"
DRIVER_IMAGE="${AMD_GPU_DRIVER_IMAGE:-}"
ONLINE_IMAGE_BASE="${AMD_GPU_OPERATOR_ONLINE_IMAGE_BASE:-}"
OFFLINE_DIR="${AMD_GPU_OPERATOR_OFFLINE_DIR:-${OFFLINE_FILES_ROOT:-${REPO_ROOT}/deployments/offline-files}/amd-gpu-operator}"
REG_BASE="${REGISTRY_DOMAIN:-${REGISTRY_IP}}:${REGISTRY_PORT:-5000}"
REG_DIRECT="${REGISTRY_DIRECT:-${REGISTRY_IP:-$(first_master_ip)}:${REGISTRY_PORT:-5000}}"
IMG_TOOL="${SCRIPT_DIR}/tools/images/amd-chart-images.sh"
VERIFY_SAMPLE="docker.io/rocm/rocm-terminal:${ROCM_TERM_TAG}"
# Radeon 节点 exporter 健康阈值兼容 ConfigMap(见文件头说明)
EXPORTER_HEALTH_CM="${AMD_GPU_EXPORTER_HEALTH_CM:-amd-exporter-health-config}"
UMC_ECC_THRESHOLD="${AMD_GPU_EXPORTER_UMC_ECC_THRESHOLD:-4294967295}"

# 离线 tar 查找: 版本树 tar 的 RepoTag 是上游全名(docker.io/rocm/...);
# 本地 docker save 的 RepoTag 是短名(rocm/...、busybox:tag)。两种都接受。
_find_amd_tar() {   # <img> <repo_name> <tag>
    local _img="$1" _repo="$2" _tag="$3" _t=""
    _t="$(find_offline_tar "${_img}" "*${_repo}_${_tag}*.tar*" "${OFFLINE_DIR}" 2>/dev/null || true)"
    [ -n "${_t}" ] && { printf '%s' "${_t}"; return 0; }
    case "${_img}" in
        docker.io/*)
            _t="$(find_offline_tar "${_img#docker.io/}" "*${_repo}_${_tag}*.tar*" "${OFFLINE_DIR}" 2>/dev/null || true)"
            [ -n "${_t}" ] && { printf '%s' "${_t}"; return 0; }
            ;;
    esac
    case "${_img}" in
        docker.io/library/*)
            _t="$(find_offline_tar "${_img#docker.io/library/}" "*${_repo}_${_tag}*.tar*" "${OFFLINE_DIR}" 2>/dev/null || true)"
            [ -n "${_t}" ] && { printf '%s' "${_t}"; return 0; }
            ;;
    esac
    return 1
}

# 固定版本 + 组件开关(--set 同时喂"渲染提取"与"helm 安装", 保证推送集/运行引用零漂移)。
_SET_PIN=(
    --set "controllerManager.manager.image.tag=${CHART_VER}"
    --set "deviceConfig.spec.commonConfig.initContainerImage=docker.io/library/busybox:${BUSYBOX_TAG}"
    --set "deviceConfig.spec.commonConfig.utilsContainer.image=docker.io/rocm/gpu-operator-utils:${CHART_VER}"
    --set "deviceConfig.spec.devicePlugin.devicePluginImage=docker.io/rocm/k8s-device-plugin:${PLUGIN_VER}"
    --set "deviceConfig.spec.devicePlugin.nodeLabellerImage=docker.io/rocm/k8s-device-plugin:labeller-${PLUGIN_VER}"
    --set "deviceConfig.spec.metricsExporter.image=docker.io/rocm/device-metrics-exporter:${CHART_VER}"
    --set "deviceConfig.spec.devicePlugin.enableDevicePlugin=true"
    --set "deviceConfig.spec.devicePlugin.enableNodeLabeller=true"
    --set "deviceConfig.spec.metricsExporter.enable=true"
    --set "deviceConfig.spec.testRunner.enable=false"
    --set "deviceConfig.spec.configManager.enable=false"
    --set "deviceConfig.spec.draDriver.enable=false"
    --set "deviceConfig.spec.remediationWorkflow.enable=false"
    --set "remediation.enabled=false"
    --set "node-feature-discovery.image.tag=${NFD_TAG}"
)

# Radeon(消费级/工作站, 如 Navi31 W7900D) 在宿主 GECC 未启用时, exporter 报告
# GPU_ECC_UNCORRECT_UMC 递增假计数; 检测到 Radeon 显卡时下发健康阈值 ConfigMap 放宽 UMC 阈值。
_node_amd_gpu_is_radeon() {   # <ip> → 0=检测到 Radeon, 1=否/未知
    local _ip="$1" _u _out
    _u="$(ssh_user_for_ip "$_ip")"
    # 远端只采集原始输出, 匹配在本地做(避免 SSH wrapper 合并参数导致远端管道串被拆坏)
    _out="$(ssh -i "${SSH_KEY}" ${SSH_OPTS} -o BatchMode=yes -o ConnectTimeout=8 "${_u}@${_ip}" '
        if command -v lspci >/dev/null 2>&1; then
            lspci -nn 2>/dev/null || true
        fi
        if command -v amd-smi >/dev/null 2>&1; then
            sudo -n amd-smi static --asic 2>/dev/null || amd-smi static --asic 2>/dev/null || true
        fi' 2>/dev/null || true)"
    [ -n "${_out}" ] || return 1
    printf '%s\n' "${_out}" | grep -qi "radeon" && return 0
    return 1
}

# ---------------- 镜像列表模式(AMD_LIST_IMAGES=true 仅打印备料清单, 不部署) ----------------
if [ "${AMD_LIST_IMAGES:-false}" = "true" ]; then
    [ -f "${CHART_TGZ}" ] || { err "chart 缺失: ${CHART_TGZ}(先在联网机 helm pull 并提交)"; exit 1; }
    _nfd_bool=true
    [ "${NFD_ENABLED:-false}" = "true" ] && _nfd_bool=false
    echo "=============================================="
    echo "AMD GPU Operator 所需镜像(chart ${CHART_VER}, device plugin ${PLUGIN_VER})"
    echo "  组件镜像(chart 渲染提取, 唯一来源):"
    bash "${IMG_TOOL}" "${CHART_TGZ}" \
        "${_SET_PIN[@]}" \
        --set "kmm.enabled=false" --set "kmm.watch=false" \
        --set "node-feature-discovery.enabled=${_nfd_bool}" \
        --set "deviceConfig.spec.driver.enable=false" \
        | sed 's/^/    /'
    echo "  验证样例镜像(verify 模块用):"
    echo "    ${VERIFY_SAMPLE}"
    echo "  KMM 可选镜像(AMD_GPU_DRIVER_DEPLOY=kmm 时由模块自动纳入):"
    echo "    docker.io/rocm/kernel-module-management-operator:${CHART_VER}"
    echo "    docker.io/rocm/kernel-module-management-webhook-server:${CHART_VER}"
    echo "    docker.io/rocm/kernel-module-management-worker:${CHART_VER}"
    echo "    docker.io/rocm/kernel-module-management-signimage:${CHART_VER}"
    echo "=============================================="
    echo "  备料: 版本树的 offline-files/amd-gpu-operator/(第三方镜像由 container-image-mirror 同步)"
    echo "       (或 docker pull + docker save 至 ${OFFLINE_DIR}, tar 命名 <域>_<路径>_<tag>.tar)"
    exit 0
fi

# ---- 开关 ----
_amd_enabled="${AMD_GPU_OPERATOR_ENABLED:-true}"
_amd_enabled="${_amd_enabled//[[:space:]]/}"
case "${_amd_enabled,,}" in
    true|1|yes|on) ;;
    *) say "AMD_GPU_OPERATOR_ENABLED=${AMD_GPU_OPERATOR_ENABLED:-true}, 跳过 AMD GPU Operator"; exit 0 ;;
esac
unset _amd_enabled

init_remote_kubectl || exit 1
# ★ 默认命名空间变更兼容(CodeRabbit Major 2026-12-22): 已登记存量安装若在旧默认
#   kube-amd-gpu, 沿用它实际 release 命名空间升级, 避免重复安装在 amd-operator。
#   component_is_recorded 返回 2(读取登记失败)必须中止, 绝不能当"未登记"落到新默认命名空间。
_amd_rec_rc=0
component_is_recorded amd_gpu amd_gpu_operator || _amd_rec_rc=$?
case "${_amd_rec_rc}" in
    0)
        _cfg_ns="${NS}"
        NS="$(resolve_helm_release_namespace "${RELEASE}" "${_cfg_ns}" "kube-amd-gpu")"
        if [ "${NS}" != "${_cfg_ns}" ]; then
            say "  检测到存量 amd_gpu release 位于命名空间 ${NS}(配置值 ${_cfg_ns}) → 沿用现有命名空间升级"
        fi
        ;;
    1)
        ;;
    *)
        err "  读取安装登记(cubestack-install-record)失败(rc=${_amd_rec_rc}) → 中止安装(无法判断存量 amd_gpu 命名空间)"
        err "  → 检查集群/SSH 连通性后重试; 避免误在 amd-operator 重复安装触发 Helm 所有权冲突"
        exit 1
        ;;
esac
command -v helm >/dev/null 2>&1 || { err "未找到 helm(需 3.0+); CLI 镜像已内置, 宿主手工跑请先安装"; exit 1; }
skopeo_require "amd_gpu"
[ -f "${CHART_TGZ}" ] || { err "vendored chart 缺失: ${CHART_TGZ}"; exit 1; }

# master placement(默认启用): 非 DaemonSet 组件钉 master; 显式 false 时按 chart 默认调度。
if ! _MASTER_PLACEMENT_MODE="$(bool_normalize "${MASTER_PLACEMENT}")"; then
    err "AMD_GPU_OPERATOR_MASTER_PLACEMENT 仅支持 true|false(当前=${MASTER_PLACEMENT})"; exit 1
fi
_PLACEMENT_ARGS=()
case "${_MASTER_PLACEMENT_MODE}" in
    true)
        [ -f "${PLACEMENT_VALUES}" ] \
            || { err "master placement values 缺失: ${PLACEMENT_VALUES}"; exit 1; }
        _PLACEMENT_ARGS=( -f "${PLACEMENT_VALUES}" )
        ;;
    false)
        warn "  AMD_GPU_OPERATOR_MASTER_PLACEMENT=false: 非 DaemonSet 组件不强制调度到 master(按 chart 默认)"
        ;;
esac

# ---------------- [1/6] 前置检查 + AMD 卡探测 + 驱动裁决 ----------------
say "[1/6] 前置检查(registry/集群/kubeconfig) + AMD 卡探测 ..."
API_ENTRY_IP="$(api_entry_ip)" || exit 1
ensure_hosts_entry "${REGISTRY_IP}" "${REGISTRY_DOMAIN}"
ensure_hosts_entry "${API_ENTRY_IP}" "${API_DOMAIN}"
# registry 直连端点自适应(与 NVIDIA 模块同款: VIP 抖动时降级 NodePort)
_probe_reg() { curl -s -m 6 -o /dev/null "http://$1/v2/" 2>/dev/null; }
if ! _probe_reg "${REG_DIRECT}"; then
    _np="$( (SSH "${K}" -n kube-system get svc registry -o jsonpath='{.spec.ports[0].nodePort}' 2>/dev/null) || true )"
    if [ -n "${_np}" ] && _probe_reg "$(first_master_ip):${_np}"; then
        warn "  registry VIP ${REG_DIRECT} 暂不可达(fabric 抖动), 已降级直连 NodePort: $(first_master_ip):${_np}"
        REG_DIRECT="$(first_master_ip):${_np}"
    fi
fi
unset -f _probe_reg
wait_registry_ready "http://${REG_DIRECT}/v2/" \
    || { err "集群内置 registry ${REG_DIRECT}/v2/ 不可达(检查 REGISTRY_* 与 k8s_registry 模块)"; exit 1; }
SSH "${K} get nodes --no-headers >/dev/null 2>&1" \
    || { err "无法访问集群(${FIRST_MASTER}); 检查 kubectl/集群状态"; exit 1; }
sync_kubeconfig >/dev/null 2>&1 \
    || { err "宿主机 kubeconfig 同步失败(admin.conf 下载失败?); helm 无法连集群"; exit 1; }
ok "  前置检查通过(registry=${REG_DIRECT}, API=${API_DOMAIN}→${API_ENTRY_IP})"

# AMD 卡探测: PCI vendor 0x1002 + class 0x03xxxx, 或 /dev/kfd(sysfs, 不依赖 rocm-smi)。
# 同时取内核与 OS(KMM 预编译驱动 tag = ubuntu-<os>-<kernel>-<driverVersion>)。
GPU_NODES=()          # "<hostname> <ip> <kernel> <osid>"
declare -A GPU_HOST_DRIVER=()   # hostname -> yes/no/unknown
AMD_UNKNOWN="0"
_UMC_HEALTH_WORKAROUND="0"
_RADEON_GPU_NODES=()
for _line in "${NODES[@]:-}"; do
    [ -z "${_line}" ] && continue
    node_parse "${_line}"
    [ -n "${NODE_IP:-}" ] || continue
    _n="$(node_amd_gpu_pci_count "${NODE_IP}")"
    if [ "${_n}" = "unknown" ]; then
        AMD_UNKNOWN="1"
        say "  节点 ${NODE_HOSTNAME}(${NODE_IP}) AMD 探测不可用(SSH/权限?)"
        continue
    fi
    if [ "${_n}" -gt 0 ] 2>/dev/null; then
        _info="$(ssh -i "${SSH_KEY}" -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ConnectTimeout=8 \
            "$(ssh_user_for_ip "${NODE_IP}")@${NODE_IP}" \
            "k=\$(uname -r); . /etc/os-release 2>/dev/null; echo \"\$k \$VERSION_ID\"" 2>/dev/null || echo "unknown unknown")"
        _kern="${_info%% *}"; _osid="${_info#* }"
        _hostdrv="$(node_host_amd_driver_works "${NODE_IP}")"
        GPU_HOST_DRIVER["${NODE_HOSTNAME}"]="${_hostdrv}"
        if [ "${_hostdrv}" = "yes" ]; then
            ok "  节点 ${NODE_HOSTNAME}(${NODE_IP}) 检测到 ${_n} 个 AMD GPU(内核 ${_kern}, OS ${_osid}; /dev/kfd 可用)"
        else
            warn "  节点 ${NODE_HOSTNAME}(${NODE_IP}) 检测到 ${_n} 个 AMD GPU(内核 ${_kern}, OS ${_osid}; /dev/kfd 不可用)"
        fi
        GPU_NODES+=("${NODE_HOSTNAME} ${NODE_IP} ${_kern} ${_osid}")
        if _node_amd_gpu_is_radeon "${NODE_IP}"; then
            _RADEON_GPU_NODES+=("${NODE_HOSTNAME}(${NODE_IP})")
        fi
    else
        say "  节点 ${NODE_HOSTNAME}(${NODE_IP}) 无 AMD GPU"
    fi
done
if [ "${#_RADEON_GPU_NODES[@]}" -gt 0 ]; then
    _UMC_HEALTH_WORKAROUND="1"
    say "  检测到 Radeon GPU 节点: ${_RADEON_GPU_NODES[*]} → 将下发 exporter UMC ECC 健康阈值 ConfigMap(${EXPORTER_HEALTH_CM}; GPU_ECC_UNCORRECT_UMC=${UMC_ECC_THRESHOLD})"
fi

# 驱动裁决
_DRIVER_RESOLVED="inbox"
_KMM="false"
_DRIVER_ENABLE="false"
_DRIVER_TLS_INSECURE="false"
case "${DRIVER_MODE}" in
    inbox)
        if [ "${#GPU_NODES[@]}" -gt 0 ]; then
            for _gn in "${GPU_NODES[@]}"; do
                _ghost="${_gn%% *}"
                case "${GPU_HOST_DRIVER[$_ghost]:-unknown}" in
                    yes) : ;;
                    no)  warn "  AMD_GPU_DRIVER_DEPLOY=inbox: 有卡节点 ${_ghost} 缺宿主驱动(/dev/kfd); 设备插件可能无法注册 GPU" ;;
                    *)   warn "  AMD_GPU_DRIVER_DEPLOY=inbox: 有卡节点 ${_ghost} 宿主驱动探测不可用; 请人工确认 /dev/kfd" ;;
                esac
            done
        fi
        ;;
    kmm)
        _DRIVER_RESOLVED="kmm"; _KMM="true"; _DRIVER_ENABLE="true"
        [ -n "${DRIVER_IMAGE}" ] \
            || { err "AMD_GPU_DRIVER_DEPLOY=kmm 需要 AMD_GPU_DRIVER_IMAGE(预编译/构建驱动镜像仓库, 不含 tag)"; exit 1; }
        case "${DRIVER_IMAGE##*/}" in
            *:*) err "AMD_GPU_DRIVER_IMAGE 不能带 tag(驱动 tag 由 KMM 按 OS/内核/驱动版本组合): ${DRIVER_IMAGE}"; exit 1 ;;
        esac
        # 驱动镜像仓库传输方式: 内置集群 registry 为明文 HTTP(DeviceConfig 需 insecure=true,
        # 否则 operator 的镜像存在性检查按 HTTPS 失败); 外部 HTTPS registry 保持默认 TLS。
        # 可用 AMD_GPU_DRIVER_REGISTRY_INSECURE=true|false 显式覆盖。
        _driver_host="${DRIVER_IMAGE%%/*}"
        case "${AMD_GPU_DRIVER_REGISTRY_INSECURE:-auto}" in
            true|1|yes|on) _DRIVER_TLS_INSECURE="true" ;;
            false|0|no|off) _DRIVER_TLS_INSECURE="false" ;;
            *)
                case "${_driver_host}" in
                    "${REG_BASE}"|"${REG_DIRECT}"|"${REGISTRY_DOMAIN:-}:${REGISTRY_PORT:-5000}"|"${REGISTRY_IP:-}:${REGISTRY_NODEPORT:-31148}")
                        _DRIVER_TLS_INSECURE="true" ;;
                esac
                ;;
        esac
        unset _driver_host
        SSH "${K} get crd certificates.cert-manager.io >/dev/null 2>&1" \
            && SSH "${K} get crd issuers.cert-manager.io >/dev/null 2>&1" \
            || { err "KMM 需要 cert-manager: 未找到 certificates.cert-manager.io / issuers.cert-manager.io"; \
                 err "  → 在 cluster.conf 设 CERT_MANAGER_ENABLED=true 并先完成 k8s addon; 或改用 AMD_GPU_DRIVER_DEPLOY=inbox"; exit 1; }
        ok "  cert-manager CRD 已就绪(KMM webhook 依赖)"
        if SSH "${K} -n cert-manager rollout status deployment/cert-manager-webhook --timeout=90s" >/dev/null 2>&1; then
            ok "  cert-manager-webhook 已就绪"
        else
            warn "  cert-manager-webhook 未在 90s 内就绪(KMM 安装可能失败; 检查 kubectl -n cert-manager get pods)"
        fi
        if [ "${#GPU_NODES[@]}" -gt 0 ]; then
            for _gn in "${GPU_NODES[@]}"; do
                read -r _ghost _gip _gkern _gosid <<< "${_gn}"
                _tag="ubuntu-${_gosid}-${_gkern}-${DRIVER_VERSION}"
                if skopeo inspect --tls-verify=false --no-creds "docker://${DRIVER_IMAGE}:${_tag}" >/dev/null 2>&1; then
                    ok "  预编译驱动镜像存在: ${DRIVER_IMAGE}:${_tag}"
                else
                    err "  有卡节点 ${_ghost} 的预编译驱动镜像不存在: ${DRIVER_IMAGE}:${_tag}"
                    err "  → 离线不支持 KMM 集群内构建(需外网包源); 请先在联网机构建并导入:"
                    err "      skopeo copy --dest-tls-verify=false docker-archive:<driver.tar> docker://${DRIVER_IMAGE}:${_tag}"
                    exit 1
                fi
            done
        fi
        ;;
    auto)
        if [ "${#GPU_NODES[@]}" -eq 0 ]; then
            say "  未检测到 AMD 卡 → 组件级部署, 驱动模式 inbox(KMM 关闭)"
        else
            _miss=""; _unknown=""
            for _gn in "${GPU_NODES[@]}"; do
                _ghost="${_gn%% *}"
                case "${GPU_HOST_DRIVER[$_ghost]:-unknown}" in
                    yes) : ;;
                    no)  _miss="${_miss} ${_ghost}" ;;
                    *)   _unknown="${_unknown} ${_ghost}" ;;
                esac
            done
            if [ -n "${_miss}" ]; then
                err "  以下有卡节点缺宿主 AMD 驱动(/dev/kfd):${_miss}"
                err "  → 二选一: ① 在节点安装 amdgpu 驱动(ROCm 官方 dkms)后重跑;"
                err "            ② 显式 AMD_GPU_DRIVER_DEPLOY=kmm + AMD_GPU_DRIVER_IMAGE + cert-manager, 使用预编译驱动镜像"
                exit 1
            fi
            if [ -n "${_unknown}" ]; then
                warn "  以下有卡节点宿主驱动探测不可用(SSH 抖动?):${_unknown}"
                warn "    不足以判定缺驱动 → 按 inbox 继续; 请人工确认节点 /dev/kfd 可用, 否则 verify 会失败"
            fi
            ok "  所有有卡节点宿主驱动可用 → inbox(driver.enable=false, KMM 关闭)"
        fi
        ;;
    *)
        err "AMD_GPU_DRIVER_DEPLOY 仅支持 auto|inbox|kmm(当前=${DRIVER_MODE})"; exit 1 ;;
esac

# NFD: 集群级 NFD 优先; 否则用 chart 自带 NFD(v0.18.3)。
_NFD_BOOL="true"; _SET_NFD=()
if [ "${NFD_ENABLED:-false}" = "true" ]; then
    _NFD_BOOL="false"
    say "  检测到集群级 NFD(NFD_ENABLED=true): operator 内嵌 NFD 关闭"
    SSH "${K} get crd nodefeaturerules.nfd.k8s-sigs.io >/dev/null 2>&1" \
        || warn "  ⚠ 未找到 NodeFeatureRule CRD: 集群级 NFD 可能未就绪, AMD 节点标签会缺失"
else
    say "  使用 operator 自带 NFD(v${NFD_TAG#v}); 集群 NFD_ENABLED=false"
fi
_SET_NFD=( --set "node-feature-discovery.enabled=${_NFD_BOOL}" )

_SET_KMM=( --set "kmm.enabled=${_KMM}" --set "kmm.watch=${_KMM}" )
_SET_DRIVER=( --set "deviceConfig.spec.driver.enable=${_DRIVER_ENABLE}" --set "deviceConfig.spec.driver.blacklist=false" )
if [ "${_DRIVER_RESOLVED}" = "kmm" ]; then
    _SET_DRIVER+=(
        --set "deviceConfig.spec.driver.version=${DRIVER_VERSION}"
        --set "deviceConfig.spec.driver.image=${DRIVER_IMAGE}"
    )
    if [ "${_DRIVER_TLS_INSECURE}" = "true" ]; then
        _SET_DRIVER+=( --set "deviceConfig.spec.driver.imageRegistryTLS.insecure=true" )
    fi
fi

# chart 同步模式(auto: 仅在线部署探测 rocm.github.io; 离线部署默认固定 offline, 不访问公网)
_rocm_reachable() {
    local code
    code="$(curl -s -o /dev/null -m 6 -w '%{http_code}' "https://rocm.github.io/gpu-operator/index.yaml" 2>/dev/null || true)"
    [ -n "${code}" ] && [ "${code}" != "000" ]
}
case "${SYNC_MODE}" in
    auto)
        if [ "${ONLINE_DEPLOY}" = "true" ] && _rocm_reachable; then _MODE=online; else _MODE=offline; fi ;;
    online|offline) _MODE="${SYNC_MODE}" ;;
    *) err "AMD_GPU_OPERATOR_CHART_SYNC 仅支持 auto|online|offline(当前=${SYNC_MODE})"; exit 1 ;;
esac
unset -f _rocm_reachable

# 镜像源前缀:
#   离线            → ${REG_BASE}/mirrors(第三方镜像仓库路径 = mirrors/<上游注册域>/<路径>)
#   在线 + BASE     → ${ONLINE_IMAGE_BASE}(Harbor 镜像前缀, 同一布局)
#   在线 无 BASE    → 空(chart 定义 docker.io / registry.k8s.io, 不覆盖)
if [ "${ONLINE_DEPLOY}" = "true" ]; then
    _MIRROR="${ONLINE_IMAGE_BASE}"
else
    _MIRROR="${REG_BASE}/mirrors"
fi

# ---------------- [2/6] chart 离线副本就绪(在线则按 sha256 比对刷新) ----------------
say "[2/6] chart 离线副本就绪(sync=${SYNC_MODE} → ${_MODE})..."
helm_chart_ensure "${RELEASE}" "${CHART_TGZ}" "${CHART_VER}" "${_MODE}" \
    "${CHART_REF}" "${CHART_REPO}" sha256 || exit 1
ok "  chart 就绪: $(basename "${CHART_TGZ}")(本地副本, 部署恒用它)"

# ---------------- [3/6] 镜像集构造 + 推送(离线)/跳过(在线) ----------------
say "[3/6] 构造镜像集(渲染提取)..."
# 显式捕获提取器退出码(原进程替换会吞掉失败, 随后 append 样例镜像还会让空集检查失效)
if ! _extract_out="$(bash "${IMG_TOOL}" "${CHART_TGZ}" \
        "${_SET_PIN[@]}" "${_SET_KMM[@]}" "${_SET_NFD[@]}" "${_SET_DRIVER[@]}")"; then
    err "  镜像集提取失败(chart 渲染/完整性检查未通过; 手工确认: bash ${IMG_TOOL} ${CHART_TGZ})"
    exit 1
fi
SRC_IMAGES=()
while IFS= read -r _l; do
    [ -n "${_l}" ] && SRC_IMAGES+=("${_l}")
done <<< "${_extract_out}"
unset _extract_out
[ "${#SRC_IMAGES[@]}" -gt 0 ] || { err "镜像集为空(chart 渲染失败? 手工确认: bash ${IMG_TOOL} ${CHART_TGZ})"; exit 1; }
SRC_IMAGES+=("${VERIFY_SAMPLE}")
say "  镜像集共 ${#SRC_IMAGES[@]} 个:"
for _img in "${SRC_IMAGES[@]}"; do say "    ${_img}"; done

if [ "${ONLINE_DEPLOY}" = "true" ]; then
    say "[3/6] 在线部署: 跳过镜像推送 —— 按 chart 定义${_MIRROR:+ / 前缀 ${_MIRROR}}拉取"
else
    say "[3/6] 推送镜像 → ${REG_BASE}/mirrors/**(节点只从集群 registry 拉)..."
    _N_PUSH=0; _N_SKIP=0; _N_WARN=0
    for _img in "${SRC_IMAGES[@]}"; do
        _path="${_img%%:*}"                 # docker.io/rocm/gpu-operator
        _tag="${_img##*:}"
        _repo_dir="$(dirname "${_path}")"   # docker.io/rocm
        _repo_name="$(basename "${_path}")" # gpu-operator
        _pr="${REG_DIRECT}/mirrors/${_repo_dir}"
        _dst="docker://${_pr}/${_repo_name}:${_tag}"
        if reg_has_tag "${_pr}" "${_repo_name}" "${_tag}"; then
            _N_SKIP=$((_N_SKIP+1)); continue
        fi
        _tar="$(_find_amd_tar "${_img}" "${_repo_name}" "${_tag}" || true)"
        _pushed=0
        if [ -n "${_tar}" ]; then
            say "  推 ${_img} ← $(basename "${_tar}")"
            if push_image_skopeo "docker-archive:${_tar}" "${_dst}" >/dev/null 2>&1; then _pushed=1; fi
        fi
        if [ "${_pushed}" = "0" ]; then
            # 本地 docker 名兼容: 上游全名 / docker.io 去掉后的名字 / library 官方镜像短名
            _local_names=("${_img}" "${_img#docker.io/}")
            case "${_img}" in docker.io/library/*) _local_names+=("${_img#docker.io/library/}") ;; esac
            for _ln in "${_local_names[@]}"; do
                _local="$(sudo docker images --format '{{.Repository}}:{{.Tag}}' 2>/dev/null | grep -Fx "${_ln}" | head -1 || true)"
                [ -n "${_local}" ] || continue
                _tmp="/tmp/amd-gpu-op-$$.tar"
                say "  推 ${_img} ← 本地 docker(${_local})"
                if sudo docker save "${_local}" -o "${_tmp}" >/dev/null 2>&1 \
                   && push_image_skopeo "docker-archive:${_tmp}" "${_dst}" >/dev/null 2>&1; then _pushed=1; fi
                rm -f "${_tmp}"
                break
            done
        fi
        # 离线部署(ONLINE_DEPLOY=false)绝不回退上游拉取: 缺离线 tar/local docker 即硬失败,
        # 避免"离线部署偷偷访问 docker.io"导致 air-gap 不可复现(对齐 NVIDIA 模块)。
        if [ "${_pushed}" = "0" ] && [ "${_MODE}" = "online" ] && [ "${ONLINE_DEPLOY}" = "true" ]; then
            say "  推 ${_img} ← 上游直拉(chart-online)"
            push_image_skopeo "docker://${_img}" "${_dst}" >/dev/null 2>&1 && _pushed=1 || true
        fi
        if [ "${_pushed}" = "1" ]; then
            _N_PUSH=$((_N_PUSH+1))
        else
            if [ "${_img}" = "${VERIFY_SAMPLE}" ]; then
                _N_WARN=$((_N_WARN+1))
                warn "  验证样例镜像未就绪(verify_amd_gpu 的端到端步会跳过): ${_img}"
                warn "    补料: 把镜像 tar 放入版本树的 ${OFFLINE_DIR}/"
            else
                err "镜像推送失败: ${_img}"
                _why="离线 tar 缺 + 本地 docker 无"
                [ "${_MODE}" = "online" ] && _why="${_why} + 上游不可达"
                err "  可用源都不成立(${_why})"
                err "  修法: ① 检查版本树 offline-files/amd-gpu-operator/ 是否完整"
                err "        ② 或把 ${_img} 手工 pull/save 到 ${OFFLINE_DIR}/ 后重跑"
                exit 1
            fi
        fi
    done
    _summary="  镜像就绪: 新推 ${_N_PUSH} 个, 已在 registry 跳过 ${_N_SKIP} 个"
    [ "${_N_WARN}" -gt 0 ] && _summary="${_summary}, 未就绪 ${_N_WARN} 个(见告警)"
    ok "${_summary}"
fi

# ---------------- 安装用镜像覆写(与提取同参 + 镜像前缀) ----------------
_SET_MIRROR=( --set "controllerManager.manager.imagePullPolicy=IfNotPresent" )
if [ -n "${_MIRROR}" ]; then
    _SET_MIRROR+=(
        --set "controllerManager.manager.image.repository=${_MIRROR}/docker.io/rocm/gpu-operator"
        --set "deviceConfig.spec.commonConfig.initContainerImage=${_MIRROR}/docker.io/library/busybox:${BUSYBOX_TAG}"
        --set "deviceConfig.spec.commonConfig.utilsContainer.image=${_MIRROR}/docker.io/rocm/gpu-operator-utils:${CHART_VER}"
        --set "deviceConfig.spec.devicePlugin.devicePluginImage=${_MIRROR}/docker.io/rocm/k8s-device-plugin:${PLUGIN_VER}"
        --set "deviceConfig.spec.devicePlugin.nodeLabellerImage=${_MIRROR}/docker.io/rocm/k8s-device-plugin:labeller-${PLUGIN_VER}"
        --set "deviceConfig.spec.metricsExporter.image=${_MIRROR}/docker.io/rocm/device-metrics-exporter:${CHART_VER}"
    )
    if [ "${_NFD_BOOL}" = "true" ]; then
        _SET_MIRROR+=(
            --set "node-feature-discovery.image.repository=${_MIRROR}/registry.k8s.io/nfd/node-feature-discovery"
        )
    fi
    if [ "${_KMM}" = "true" ]; then
        _SET_MIRROR+=(
            --set "kmm.controller.manager.image.repository=${_MIRROR}/docker.io/rocm/kernel-module-management-operator"
            --set "kmm.controller.manager.image.tag=${CHART_VER}"
            --set "kmm.controller.manager.imagePullPolicy=IfNotPresent"
            --set "kmm.webhookServer.webhookServer.image.repository=${_MIRROR}/docker.io/rocm/kernel-module-management-webhook-server"
            --set "kmm.webhookServer.webhookServer.image.tag=${CHART_VER}"
            --set "kmm.webhookServer.webhookServer.imagePullPolicy=IfNotPresent"
            --set "kmm.controller.manager.env.relatedImageWorker=${_MIRROR}/docker.io/rocm/kernel-module-management-worker:${CHART_VER}"
            --set "kmm.controller.manager.env.relatedImageSign=${_MIRROR}/docker.io/rocm/kernel-module-management-signimage:${CHART_VER}"
        )
    fi
fi
_SET_EXPORTER_HEALTH=()
if [ "${_UMC_HEALTH_WORKAROUND}" = "1" ]; then
    _SET_EXPORTER_HEALTH=( --set "deviceConfig.spec.metricsExporter.config.name=${EXPORTER_HEALTH_CM}" )
fi
_ALL_SET=( "${_SET_PIN[@]}" "${_SET_KMM[@]}" "${_SET_NFD[@]}" "${_SET_DRIVER[@]}" "${_SET_MIRROR[@]}" )
if [ "${#_SET_EXPORTER_HEALTH[@]}" -gt 0 ]; then
    _ALL_SET+=( "${_SET_EXPORTER_HEALTH[@]}" )
fi

# ---------------- [4/6] CRD 预应用(chart crds/, SSA 幂等) ----------------
say "[4/6] 应用 chart 内 CRD(crds/ 目录)..."
_WORK="$(mktemp -d)"
trap 'rm -rf "${_WORK}"' EXIT
tar -xzf "${CHART_TGZ}" -C "${_WORK}"
CRD_DIR="$(find "${_WORK}" -maxdepth 2 -type d -name crds | head -1 || true)"
if [ -n "${CRD_DIR}" ] && ls "${CRD_DIR}"/*.yaml >/dev/null 2>&1; then
    for _crd in "${CRD_DIR}"/*.yaml; do
        if cat "${_crd}" | SSH "${K} apply --server-side --force-conflicts -f -" >/dev/null 2>&1; then
            ok "  CRD 已应用: $(basename "${_crd}")"
        else
            err "CRD apply 失败: $(basename "${_crd}")"; exit 1
        fi
    done
else
    warn "  chart 内未找到 crds/ 目录(跳过; chart 结构异常?)"
fi

# ---------------- [5/6] helm upgrade --install ----------------
say "[5/6] helm upgrade --install ${RELEASE} → ${NS} ..."
SSH "${K} get ns ${NS} >/dev/null 2>&1 || ${K} create namespace ${NS} >/dev/null 2>&1" || true
SSH "${K} label ns ${NS} pod-security.kubernetes.io/enforce=privileged --overwrite >/dev/null 2>&1" || true
if [ "${_UMC_HEALTH_WORKAROUND}" = "1" ]; then
    _exp_cm_tmp="$(mktemp)"
    cat > "${_exp_cm_tmp}" <<EOF
apiVersion: v1
kind: ConfigMap
metadata:
  name: ${EXPORTER_HEALTH_CM}
  namespace: ${NS}
data:
  config.json: |
    {
      "GPUConfig": {
        "HealthThresholds": {
          "GPU_ECC_UNCORRECT_UMC": ${UMC_ECC_THRESHOLD}
        }
      }
    }
EOF
    if SSH "${K} -n ${NS} apply -f -" < "${_exp_cm_tmp}" >/dev/null 2>&1; then
        ok "  已应用 exporter 健康阈值 ConfigMap(${EXPORTER_HEALTH_CM}; GPU_ECC_UNCORRECT_UMC=${UMC_ECC_THRESHOLD})"
    else
        warn "  exporter 健康阈值 ConfigMap 应用失败(${EXPORTER_HEALTH_CM}); Radeon GPU 可能仍被误判 unhealthy"
    fi
    rm -f "${_exp_cm_tmp}"
fi
_helm_log="$(mktemp)" || _helm_log=""
_helm_rc=0
if [ -n "${_helm_log}" ]; then
    helm upgrade --install "${RELEASE}" "${CHART_TGZ}" \
        --namespace "${NS}" --create-namespace \
        "${_ALL_SET[@]}" \
        "${_PLACEMENT_ARGS[@]}" \
        --wait --timeout 300s 2>&1 | tee "${_helm_log}" || _helm_rc=$?
else
    helm upgrade --install "${RELEASE}" "${CHART_TGZ}" \
        --namespace "${NS}" --create-namespace \
        "${_ALL_SET[@]}" \
        "${_PLACEMENT_ARGS[@]}" \
        --wait --timeout 300s || _helm_rc=$?
fi
if [ "${_helm_rc}" -ne 0 ]; then
    # 仅"等待超时"可降级为告警(资源可能已创建, 下面 rollout 会给最终裁决);
    # 其它 helm 错误(渲染/API/冲突)必须中止 —— 旧 controller 仍可能 Ready, 不能据此成功。
    if [ -n "${_helm_log}" ] && grep -qi 'timed out waiting for the condition' "${_helm_log}" 2>/dev/null; then
        warn "  helm 等待超时(资源已创建; 继续由组件就绪检查裁决); 排查: helm status ${RELEASE} -n ${NS}"
    else
        err "  helm 安装/升级失败(rc=${_helm_rc}) → 中止(不登记完成状态, 便于修复后重试):"
        [ -n "${_helm_log}" ] && tail -5 "${_helm_log}" | sed 's/^/    /'
        rm -f "${_helm_log}"
        exit 1
    fi
fi
rm -f "${_helm_log}"

# ---------------- [6/6] 就绪等待 + 活体自检 + 登记 ----------------
say "[6/6] 等待组件就绪 ..."
_operator_deploy="$( (SSH "${K} -n ${NS} get deploy -l app.kubernetes.io/name=gpu-operator-charts -o jsonpath='{.items[0].metadata.name}' 2>/dev/null") || true )"
[ -n "${_operator_deploy}" ] || _operator_deploy="${RELEASE}-gpu-operator-charts-controller-manager"
if ! SSH "${K} -n ${NS} rollout status deployment/${_operator_deploy} --timeout=180s" >/dev/null 2>&1; then
    err "  operator Deployment ${_operator_deploy} 未在 180s 内就绪 → 中止(不登记完成状态, 便于重试)"
    exit 1
fi
ok "  operator Deployment ${_operator_deploy} 已就绪"

if [ "${_NFD_BOOL}" = "true" ]; then
    _nfd_ok=0
    for _i in $(seq 1 36); do
        _nfd_ok="$( (SSH "${K}" -n "${NS}" get ds --no-headers 2>/dev/null) || true )"$'\n'
        _nfd_ok="$(printf '%s' "${_nfd_ok}" | awk '/node-feature-discovery-worker/ && $2>0 && $2==$4 {n++} END{print n+0}')"
        [ "${_nfd_ok:-0}" -ge 1 ] && break
        sleep 5
    done
    [ "${_nfd_ok:-0}" -ge 1 ] && ok "  NFD worker DaemonSet 就绪" \
        || warn "  NFD worker DaemonSet 未在 180s 内 Ready(检查: kubectl -n ${NS} get ds,pods)"
fi

# 有卡节点等待 NFD 标签(DeviceConfig selector 依赖)
if [ "${#GPU_NODES[@]}" -gt 0 ]; then
    _labeled=0
    for _i in $(seq 1 36); do
        _labeled="$( (SSH "${K} get nodes -l feature.node.kubernetes.io/amd-gpu=true -o name 2>/dev/null | head -1") || true )"
        [ -n "${_labeled}" ] && break
        sleep 5
    done
    if [ -n "${_labeled}" ]; then
        ok "  NFD 已为有卡节点打上 amd-gpu 标签(${_labeled})"
    else
        warn "  未在 180s 内看到 feature.node.kubernetes.io/amd-gpu=true 标签(DeviceConfig 可能 NoMatchingNodes)"
        warn "    排查: kubectl -n ${NS} get ds,pods; kubectl get nodefeaturerules"
    fi
fi

# DeviceConfig 状态(Ready=True 或 无卡时的 NoMatchingNodes 都算预期)
_dc_name="default"
_dc_json=""
for _i in $(seq 1 60); do
    _dc_json="$( (SSH "${K}" -n "${NS}" get deviceconfig "${_dc_name}" -o json 2>/dev/null) || true )"
    [ -n "${_dc_json}" ] && break
    sleep 5
done
if [ -z "${_dc_json}" ]; then
    err "  300s 内未发现 DeviceConfig ${_dc_name}(chart 的 defaultCR 未创建? 检查 helm status ${RELEASE} -n ${NS})"
    err "  → 中止, 不登记完成状态(便于修复后重试)"
    exit 1
fi
# 对账 installer 拥有的 DeviceConfig 字段: chart 的 crds.defaultCR.upgrade=false 在升级时
# 不会重新渲染 DeviceConfig(新驱动模式/镜像 tag/配置引用会丢); 这里只覆盖本模块管理的字段,
# 保留用户自定义的其它 spec 字段。
if [ -n "${_dc_json}" ]; then
    _dc_live_tmp="$(mktemp)" || _dc_live_tmp=""
    _dc_patch_tmp="$(mktemp)" || _dc_patch_tmp=""
    if [ -n "${_dc_live_tmp}" ] && [ -n "${_dc_patch_tmp}" ]; then
        printf '%s' "${_dc_json}" > "${_dc_live_tmp}"
        _img_prefix=""
        [ -n "${_MIRROR}" ] && _img_prefix="${_MIRROR}/"
        _dc_changed="$(python3 - "${_dc_live_tmp}" "${_dc_patch_tmp}" \
            "${_img_prefix}" "${BUSYBOX_TAG}" "${CHART_VER}" "${PLUGIN_VER}" \
            "${_DRIVER_ENABLE}" "${_DRIVER_RESOLVED}" "${DRIVER_VERSION}" "${DRIVER_IMAGE}" \
            "${_DRIVER_TLS_INSECURE}" "${_UMC_HEALTH_WORKAROUND}" "${EXPORTER_HEALTH_CM}" <<'PY'
import json
import sys

(live_path, out_path, img_prefix, busybox_tag, chart_ver, plugin_ver,
 driver_enable, driver_resolved, driver_version, driver_image,
 driver_tls_insecure, umc_workaround, exporter_cm) = sys.argv[1:14]

try:
    with open(live_path, encoding="utf-8") as f:
        d = json.load(f)
except Exception:
    sys.exit(1)
spec = d.get("spec") or {}
patch_spec = {}
changed = []


def rec(obj, patch_obj, key, val, label):
    if obj.get(key) != val:
        patch_obj[key] = val
        changed.append(label)


def attach(patch_obj, key, sub):
    if sub:
        patch_obj[key] = sub


common = spec.get("commonConfig") or {}
common_p = {}
rec(common, common_p, "initContainerImage",
    f"{img_prefix}docker.io/library/busybox:{busybox_tag}", "commonConfig.initContainerImage")
utils = common.get("utilsContainer") or {}
utils_p = {}
rec(utils, utils_p, "image",
    f"{img_prefix}docker.io/rocm/gpu-operator-utils:{chart_ver}", "commonConfig.utilsContainer.image")
attach(common_p, "utilsContainer", utils_p)
attach(patch_spec, "commonConfig", common_p)

dp = spec.get("devicePlugin") or {}
dp_p = {}
rec(dp, dp_p, "devicePluginImage",
    f"{img_prefix}docker.io/rocm/k8s-device-plugin:{plugin_ver}", "devicePlugin.devicePluginImage")
rec(dp, dp_p, "nodeLabellerImage",
    f"{img_prefix}docker.io/rocm/k8s-device-plugin:labeller-{plugin_ver}", "devicePlugin.nodeLabellerImage")
rec(dp, dp_p, "enableDevicePlugin", True, "devicePlugin.enableDevicePlugin")
rec(dp, dp_p, "enableNodeLabeller", True, "devicePlugin.enableNodeLabeller")
attach(patch_spec, "devicePlugin", dp_p)

me = spec.get("metricsExporter") or {}
me_p = {}
rec(me, me_p, "image",
    f"{img_prefix}docker.io/rocm/device-metrics-exporter:{chart_ver}", "metricsExporter.image")
rec(me, me_p, "enable", True, "metricsExporter.enable")
cfg = me.get("config") or {}
if umc_workaround == "1":
    cfg_p = {}
    rec(cfg, cfg_p, "name", exporter_cm, "metricsExporter.config.name")
    attach(me_p, "config", cfg_p)
elif cfg.get("name") == exporter_cm:
    # Radeon 节点已不在: 撤回本安装器加的兼容引用(merge patch null=删键), 保留用户其它配置。
    me_p["config"] = {"name": None}
    changed.append("metricsExporter.config.name(撤回 Radeon 兼容引用)")
attach(patch_spec, "metricsExporter", me_p)

for comp in ("testRunner", "configManager", "draDriver", "remediationWorkflow"):
    comp_p = {}
    rec(spec.get(comp) or {}, comp_p, "enable", False, f"{comp}.enable")
    attach(patch_spec, comp, comp_p)

drv = spec.get("driver") or {}
drv_p = {}
is_kmm = driver_resolved == "kmm"
rec(drv, drv_p, "enable", driver_enable == "true", "driver.enable")
rec(drv, drv_p, "blacklist", False, "driver.blacklist")
if is_kmm:
    rec(drv, drv_p, "version", driver_version, "driver.version")
    rec(drv, drv_p, "image", driver_image, "driver.image")
    tls = drv.get("imageRegistryTLS") or {}
    tls_p = {}
    rec(tls, tls_p, "insecure", driver_tls_insecure == "true", "driver.imageRegistryTLS.insecure")
    attach(drv_p, "imageRegistryTLS", tls_p)
attach(patch_spec, "driver", drv_p)

if changed:
    with open(out_path, "w", encoding="utf-8") as f:
        # 只写 installer 拥有的字段(最小 merge patch), 不回写整份早期读取的 spec。
        json.dump({"spec": patch_spec}, f)
print(" ".join(changed))
PY
)" || _dc_changed="__ERR__"
        if [ "${_dc_changed}" = "__ERR__" ]; then
            err "  DeviceConfig 字段对账失败(python 解析/生成补丁异常)"
            rm -f "${_dc_live_tmp}" "${_dc_patch_tmp}"
            exit 1
        elif [ -n "${_dc_changed}" ]; then
            if SSH "${K} -n ${NS} patch deviceconfig default --type=merge --patch-file=/dev/stdin" < "${_dc_patch_tmp}" >/dev/null 2>&1; then
                ok "  DeviceConfig default 已对账 installer 字段: ${_dc_changed}"
            else
                err "  DeviceConfig default 字段对账失败(patch 未生效)"
                rm -f "${_dc_live_tmp}" "${_dc_patch_tmp}"
                exit 1
            fi
        else
            ok "  DeviceConfig default 字段已与期望一致(保留用户自定义项)"
        fi
    else
        warn "  无法创建 DeviceConfig 对账临时文件(跳过字段对账)"
    fi
    rm -f "${_dc_live_tmp}" "${_dc_patch_tmp}"
fi
# ★ 前缀纠偏必须基于对账后的最新 CR(2026-12-21 CodeRabbit Major): 对账前快照的 image tag
#   可能是旧值; 升级同时改镜像前缀+tag 时, 用旧快照会重建出"新前缀+旧 tag"并写回, 模块却报成功。
#   这里复核读取; 读取失败则跳过前缀纠偏(绝不回退过期快照)。
_dc_fresh_json=""
if [ -n "${_dc_json}" ]; then
    _dc_fresh_json="$( (SSH "${K}" -n "${NS}" get deviceconfig "${_dc_name}" -o json 2>/dev/null) || true )"
    [ -n "${_dc_fresh_json}" ] \
        || warn "  DeviceConfig 复核读取失败 → 跳过镜像前缀自检(不使用对账前快照)"
fi
_dc_state=""
_dc_errmsg=""
if [ -n "${_dc_json}" ]; then
    _dc_info="$(printf '%s' "${_dc_json}" | python3 -c '
import json, sys
try:
    d = json.load(sys.stdin)
except Exception:
    print("unknown|none|"); sys.exit(0)
ready = None; err = None
for c in (d.get("status", {}) or {}).get("conditions", []) or []:
    if c.get("type") == "Ready":
        ready = c
    elif c.get("type") == "Error":
        err = c
if ready is None:
    print("unknown|none|" + (str(err.get("message", "")) if err else ""))
else:
    print(str(ready.get("status", "")) + "|" + str(ready.get("reason", "")) + "|" +
          (str(err.get("message", "")) if err and str(err.get("status", "")) == "True" else ""))
')"
    IFS='|' read -r _dc_status _dc_reason _dc_errmsg <<< "${_dc_info}"
else
    _dc_status="unknown"; _dc_reason="none"
fi
if [ "${_dc_status}" = "True" ]; then
    ok "  DeviceConfig ${_dc_name} 状态: Ready"
elif [ "${_dc_reason}" = "NoMatchingNodes" ]; then
    if [ "${#GPU_NODES[@]}" -gt 0 ]; then
        warn "  DeviceConfig ${_dc_name}: NoMatchingNodes(有 AMD 卡但标签未就绪; verify 会复核)"
    else
        ok "  DeviceConfig ${_dc_name}: NoMatchingNodes(集群无 AMD 卡, 预期)"
    fi
else
    warn "  DeviceConfig ${_dc_name} 状态: ${_dc_status:-未知}/${_dc_reason:-未知}(未 Ready; 排查: kubectl -n ${NS} describe deviceconfig ${_dc_name})"
    [ -n "${_dc_errmsg}" ] && warn "    operator Error: ${_dc_errmsg}"
fi

# 活体 CR 镜像前缀自检 + 纠偏(在线↔离线切换后 CR 可能残留旧前缀)
# 基于对账后的复核快照 _dc_fresh_json; 复核失败时为空 → 跳过(不用对账前旧快照)。
if [ -n "${_MIRROR}" ] && [ -n "${_dc_fresh_json}" ]; then
    _patch_file="$(mktemp)" || _patch_file=""
    if [ -z "${_patch_file}" ]; then
        warn "  无法创建临时 patch 文件(mktemp 失败); 跳过 CR 镜像前缀自检"
    else
    _changed="$(printf '%s' "${_dc_fresh_json}" | python3 -c '
import copy
import json
import sys
base = sys.argv[1].rstrip("/")
outfile = sys.argv[2]
known = ("docker.io", "quay.io", "registry.k8s.io", "gcr.io")
try:
    d = json.load(sys.stdin)
except Exception:
    print(""); sys.exit(0)
spec = d.get("spec", {})
orig = copy.deepcopy(spec)
ch = []
def has_tag(v):
    last = v.rsplit("/", 1)[-1]
    return ":" in last and not last.endswith(":")
def norm(v, is_repo):
    # 已知上游注册域: 保留域及其后路径, 重建为 <base>/<上游路径>。
    # 不做 startswith(base) 早退: 双前缀值也能被重建; 已干净的值重建后不变。
    for up in known:
        idx = v.find(up + "/")
        if idx >= 0:
            tail = v[idx:]
            if not is_repo and not has_tag(tail):
                return None          # image 占位(无 tag, 如 driver.image 构建仓库)
            return base + "/" + tail
    if is_repo or not has_tag(v):
        return None
    # 短名: rocm/foo:tag -> docker.io/rocm/foo:tag; busybox:tag -> docker.io/library/busybox:tag
    if "/" in v:
        return base + "/docker.io/" + v
    return base + "/docker.io/library/" + v
def walk(o, p):
    if isinstance(o, dict):
        for k, v in list(o.items()):
            is_repo = (k == "repository")
            if (is_repo or k == "image" or k.lower().endswith("image")) \
                    and isinstance(v, str) and v:
                nv = norm(v, is_repo)
                if nv is not None and nv != v:
                    ch.append("/".join(p + [k])); o[k] = nv
            else:
                walk(v, p + [k])
    elif isinstance(o, list):
        for i, x in enumerate(o):
            walk(x, p + [str(i)])
walk(spec, [])

def diff(a, b):
    # 只输出变化子树; 列表按整体输出(merge patch 对列表是替换语义)。
    if isinstance(a, dict) and isinstance(b, dict):
        out = {}
        for k, v in b.items():
            if k in a and a[k] == v:
                continue
            sub = diff(a[k], v) if k in a and isinstance(a[k], type(v)) else None
            out[k] = sub if sub is not None else v
        return out
    if isinstance(a, list) and isinstance(b, list) and a != b:
        return b
    return b if a != b else None

if ch:
    open(outfile, "w").write(json.dumps({"spec": diff(orig, spec) or {}}))
print(" ".join(ch))
' "${_MIRROR}" "${_patch_file}" 2>/dev/null || true)"
    if [ -n "${_changed}" ]; then
        warn "  CR 镜像前缀漂移(残留旧值): ${_changed}"
        say "  → kubectl patch 纠偏为 ${_MIRROR}/** ..."
        if SSH "${K}" -n "${NS}" patch deviceconfig "${_dc_name}" --type=merge --patch-file=/dev/stdin < "${_patch_file}" >/dev/null 2>&1; then
            ok "  CR 已纠偏(operator 将按新前缀滚动组件)"
        else
            warn "  CR 纠偏失败(手工: kubectl -n ${NS} get deviceconfig ${_dc_name} -o yaml; 期望前缀 ${_MIRROR})"
        fi
    else
        ok "  CR 镜像前缀自检通过(全部指向 ${_MIRROR}/**)"
    fi
    rm -f "${_patch_file}"
    fi
fi

# GPU 资源(有卡时等设备插件注册)
if [ "${#GPU_NODES[@]}" -gt 0 ]; then
    _gpu_allocatable() {
        (SSH "${K}" get nodes -o json 2>/dev/null || true) | python3 -c 'import json,sys
try:
    d=json.load(sys.stdin)
    for n in d["items"]:
        g=n["status"]["allocatable"].get("amd.com/gpu")
        try:
            cnt=int(str(g).strip())
        except Exception:
            cnt=0
        if cnt > 0:
            print(n["metadata"]["name"], cnt)
except Exception: pass'
    }
    GPU_ALLOC=""
    for _gpui in $(seq 1 60); do
        GPU_ALLOC="$(_gpu_allocatable)"
        [ -n "${GPU_ALLOC}" ] && break
        [ "${_gpui}" -lt 60 ] && sleep 5
    done
    unset -f _gpu_allocatable
    if [ -n "${GPU_ALLOC}" ]; then
        ok "  节点已发现 GPU 资源(amd.com/gpu allocatable):"
        echo "${GPU_ALLOC}" | sed 's/^/    /'
    else
        warn "  暂未发现 amd.com/gpu allocatable(设备插件注册有秒级~分钟级时延; 稍后复查)"
        warn "    复查: kubectl get nodes -o json | grep -A2 'amd.com/gpu' / --steps verify_amd_gpu"
    fi
fi

echo "---------------------------------------------"
if [ "${#GPU_NODES[@]}" -gt 0 ]; then
    ok "AMD GPU Operator 部署完成(检测到 ${#GPU_NODES[@]} 个有卡节点)"
elif [ "${AMD_UNKNOWN}" = "1" ]; then
    ok "AMD GPU Operator 部署完成(部分节点 AMD 探测不可用, 未判定纯 CPU; 组件级就绪)"
else
    ok "AMD GPU Operator 部署完成(未检测到 AMD GPU 节点; 组件级就绪; 插入 AMD 卡后重跑本模块或 verify 复查)"
fi
echo "  namespace:   ${NS}"
echo "  部署模式:    $([ "${ONLINE_DEPLOY}" = "true" ] && echo "在线(按 chart 定义${_MIRROR:+ / ${_MIRROR}})恒拉" || echo "离线(镜像已推 ${REG_BASE}/mirrors/**)")"
echo "  驱动:        ${_DRIVER_RESOLVED}$([ "${_DRIVER_RESOLVED}" = "kmm" ] && echo "(KMM, 驱动 ${DRIVER_VERSION}, 镜像仓库 ${DRIVER_IMAGE})" || echo "(driver.enable=false, 使用宿主 amdgpu)")"
echo "  master 调度: $([ "${#_PLACEMENT_ARGS[@]}" -gt 0 ] && echo "已启用(非 DaemonSet 组件钉 master; DaemonSet 不受约束)" || echo "未启用(按 chart 默认)")"
[ "${_UMC_HEALTH_WORKAROUND}" = "1" ] && echo "  ECC 健康:    Radeon 兼容已启用(${EXPORTER_HEALTH_CM}: GPU_ECC_UNCORRECT_UMC 阈值=${UMC_ECC_THRESHOLD})"
echo "  资源查看:    kubectl -n ${NS} get pods,ds; kubectl -n ${NS} get deviceconfig ${_dc_name}"
echo "  端到端验证:  sudo ./deploy-cluster.sh --steps verify_amd_gpu"
echo "  卸载:        cluster-teardown 反序优雅卸载, 或 helm uninstall ${RELEASE} -n ${NS}"

# 优雅覆盖登记(仅安装路径到达此处)
record_installed_component "amd_gpu"
