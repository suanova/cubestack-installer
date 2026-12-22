#!/bin/bash
# ============================================================
# MODULE: cnao
# DESC: 部署 CNAO(仅 linuxBridge): cnv-bridge CNI + bridge-marker; 复用现有 Multus
# PHASE: addon
# DEFAULT: 0
# REPEAT: 0
# TOGGLE: CNAO_ENABLED
# UNINSTALL: 1
# REQUIRES: multus k8s_deploy k8s_registry
# 说明:
#   · 只认自己的归一化开关 CNAO_ENABLED(缺省跟随总开关 VM_SUPPORT_ENABLED, 显式 false 可跳过)。
#   · 默认模型 B: 复用 09_multus.sh 安装的 kube-multus-ds; CNAO CR 只写 linuxBridge。
#     CNAO 不能同时启用 multus(会与独立 Multus 冲突)。
#   · 本模块只做 Kubernetes 侧组件; OS 包(NetworkManager/KVM 模块)由 OS 团队/手动包负责。
#   · 离线镜像: offline-files/cnao/*.tar; 版本 pin 见 versions/base.yaml。
#   · 卸载: 删 NetworkAddonsConfig → operator → CRD; 不删 Multus/NAD。
# 数据源: cluster.conf (CNAO_ENABLED / CNAO_* / REGISTRY_* / NODES)
# 用法:   sudo ./deploy-cluster.sh --steps cnao
# ============================================================
set -euo pipefail

# shellcheck source=lib-common.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/../../lib-common.sh"
load_config

ADDON_DIR="${REPO_ROOT}/deployments/cubestack-addon/cnao"
SAVE_DIR="${CNAO_SAVE_DIR:-${REPO_ROOT}/deployments/offline-files/cnao}"

# 卸载分支在开关检查之前: 开关关掉后仍能清理。
if [ "${CUBESTACK_MODULE_ACTION:-install}" = "uninstall" ]; then
    init_remote_kubectl || exit 1
    say "  cnao: 删除 NetworkAddonsConfig/operator/CRD ..."
    SSH "${K} delete networkaddonsconfig cluster --ignore-not-found=true >/dev/null 2>&1 || true"
    [ -f "${ADDON_DIR}/cnao.yaml" ] && SSH "${K} delete --ignore-not-found -f -" < "${ADDON_DIR}/cnao.yaml" >/dev/null 2>&1 || true
    delete_crd_with_finalizer_cleanup networkaddonsconfigs.networkaddonsoperator.network.kubevirt.io
    ok "  cnao 已卸载(保留 Multus/NAD)"
    exit 0
fi

[ "${CNAO_ENABLED:-false}" = "true" ] || {
    say "CNAO_ENABLED=false, 跳过 CNAO"; exit 0; }

init_remote_kubectl || exit 1
REG_IP="${REGISTRY_IP:-$(first_master_ip)}"
REG_BASE="${REGISTRY_DOMAIN:-${REG_IP}}:${REGISTRY_PORT:-5000}"
REG_DIRECT="${REGISTRY_DIRECT:-${REG_IP}:${REGISTRY_PORT:-5000}}"

[ -f "${ADDON_DIR}/cnao.yaml" ] || { err "CNAO manifest 缺失: ${ADDON_DIR}/cnao.yaml"; exit 1; }

# 模型 B: 必须已有独立 Multus；CNAO 不建自己的 multus。
if ! SSH "${K}" -n kube-system get ds kube-multus-ds >/dev/null 2>&1; then
    err "CNAO(模型 B)需要现有 kube-system/kube-multus-ds; 请先 --steps multus"
    err "  或改用 CNAO 托管 Multus(模型 A, 本 PR 未实现)"
    exit 1
fi

DEPLOY_MODE="${VM_SUPPORT_DEPLOY_MODE:-offline}"
case "${DEPLOY_MODE}" in offline|online) ;; *) err "VM_SUPPORT_DEPLOY_MODE 非法: ${DEPLOY_MODE}(offline|online)"; exit 1 ;; esac
ONLINE=0
[ "${DEPLOY_MODE}" = "online" ] && ONLINE=1
ONLINE_BASE=""
if [ "${ONLINE}" = "1" ]; then
    ONLINE_BASE="${VM_SUPPORT_ONLINE_IMAGE_BASE:-}"
    case "${ONLINE_BASE}" in upstream|none|-) ONLINE_BASE="" ;; esac
    say "部署模式: online(镜像从 ${ONLINE_BASE:-上游 registry} 拉取; 不推内置 registry)"
else
    say "部署模式: offline(离线 tar → 内置 registry)"
fi

if [ "${ONLINE}" = "0" ]; then
    skopeo_require cnao
    wait_registry_ready "http://${REG_DIRECT}/v2/" 30 || {
        err "集群内置 registry ${REG_DIRECT}/v2/ 30s 内不可达"; exit 1; }

    # ---------------- 镜像推送 ----------------
    PUSH_REPO="${REG_DIRECT}/kubevirt"
    _push_one() { # <name> <tag>
        local name="$1" tag="$2" tar
        if reg_has_tag "${PUSH_REPO}" "${name}" "${tag}"; then
            say "  registry 已有 kubevirt/${name}:${tag}, 跳过推送"
            return 0
        fi
        tar="$(find_offline_tar "${name}:${tag}" "*.tar" "${SAVE_DIR}")" || tar=""
        [ -n "${tar}" ] || {
            err "缺少离线镜像: ${SAVE_DIR} 中找不到内容为 ${name}:${tag} 的 tar"
            err "  需要用 release 树/离线同步补齐 offline-files/cnao"
            return 1
        }
        push_image_skopeo "docker-archive:${tar}" "docker://${PUSH_REPO}/${name}:${tag}" \
            && ok "  已推送 kubevirt/${name}:${tag}" \
            || { err "推送失败: kubevirt/${name}:${tag}"; return 1; }
    }

    say "[1/4] 推送 CNAO 离线镜像到 ${PUSH_REPO} ..."
    _push_one cluster-network-addons-operator "${CNAO_VERSION}"
    _push_one cni-default-plugins "${CNAO_CNI_DEFAULT_PLUGINS_TAG}"
    _push_one bridge-marker "${CNAO_BRIDGE_MARKER_TAG}"
else
    say "[1/4] 在线模式: 跳过离线 tar 校验/推送"
fi

# ---------------- 渲染 + apply ----------------
TMP="$(mktemp -d)"; trap 'rm -rf "${TMP}"' EXIT
render() { # <src> <dst>
    local op_ver="${CNAO_VERSION#v}"
    if [ "${ONLINE}" = "1" ]; then
        if [ -n "${ONLINE_BASE}" ]; then
            # 顺序: 先把 digest 引用转成上游 tag、把 operator tag 换成配置版本(仍为上游地址),
            # 最后统一加一次 mirror 前缀(避免 prefix 被二次叠加)。
            sed -E \
              -e "s|quay\.io/kubevirt/cluster-network-addons-operator:[A-Za-z0-9._-]+|quay.io/kubevirt/cluster-network-addons-operator:${CNAO_VERSION}|g" \
              -e "s|quay\.io/kubevirt/cni-default-plugins@sha256:[0-9a-f]+|quay.io/kubevirt/cni-default-plugins:${CNAO_CNI_DEFAULT_PLUGINS_TAG}|g" \
              -e "s|quay\.io/kubevirt/bridge-marker@sha256:[0-9a-f]+|quay.io/kubevirt/bridge-marker:${CNAO_BRIDGE_MARKER_TAG}|g" \
              -e "s|(networkaddonsoperator\.network\.kubevirt\.io/version: )[A-Za-z0-9._-]+|\1${op_ver}|g" \
              -e "/name: OPERATOR_VERSION$/,/value:/ s|^([[:space:]]*value: ).*|\1${op_ver}|" \
              -e "s|quay\.io/kubevirt/|${ONLINE_BASE}/quay.io/kubevirt/|g" \
              -e "s|ghcr\.io/k8snetworkplumbingwg/|${ONLINE_BASE}/ghcr.io/k8snetworkplumbingwg/|g" \
              "$1" > "$2"
        else
            sed -E \
              -e "s|quay\.io/kubevirt/cluster-network-addons-operator:[A-Za-z0-9._-]+|quay.io/kubevirt/cluster-network-addons-operator:${CNAO_VERSION}|g" \
              -e "s|quay\.io/kubevirt/cni-default-plugins@sha256:[0-9a-f]+|quay.io/kubevirt/cni-default-plugins:${CNAO_CNI_DEFAULT_PLUGINS_TAG}|g" \
              -e "s|quay\.io/kubevirt/bridge-marker@sha256:[0-9a-f]+|quay.io/kubevirt/bridge-marker:${CNAO_BRIDGE_MARKER_TAG}|g" \
              -e "s|(networkaddonsoperator\.network\.kubevirt\.io/version: )[A-Za-z0-9._-]+|\1${op_ver}|g" \
              -e "/name: OPERATOR_VERSION$/,/value:/ s|^([[:space:]]*value: ).*|\1${op_ver}|" \
              "$1" > "$2"
        fi
    else
        sed -E \
          -e "s|quay\.io/kubevirt/cluster-network-addons-operator:[A-Za-z0-9._-]+|${REG_BASE}/kubevirt/cluster-network-addons-operator:${CNAO_VERSION}|g" \
          -e "s|quay\.io/kubevirt/cni-default-plugins@sha256:[0-9a-f]+|${REG_BASE}/kubevirt/cni-default-plugins:${CNAO_CNI_DEFAULT_PLUGINS_TAG}|g" \
          -e "s|quay\.io/kubevirt/bridge-marker@sha256:[0-9a-f]+|${REG_BASE}/kubevirt/bridge-marker:${CNAO_BRIDGE_MARKER_TAG}|g" \
          -e "s|(networkaddonsoperator\.network\.kubevirt\.io/version: )[A-Za-z0-9._-]+|\1${op_ver}|g" \
          -e "/name: OPERATOR_VERSION$/,/value:/ s|^([[:space:]]*value: ).*|\1${op_ver}|" \
          "$1" > "$2"
    fi
}
render "${ADDON_DIR}/cnao.yaml" "${TMP}/cnao.yaml"

say "[2/4] 下发 CNAO namespace/CRD/operator(merged manifest) ..."
SSH "${K} apply -f -" < "${TMP}/cnao.yaml" >/dev/null
wait_crd_established "networkaddonsconfigs.networkaddonsoperator.network.kubevirt.io" \
    "networkaddonsconfigs" 24 || { err "CNAO CRD 未就绪"; exit 1; }
SSH "${K} -n cluster-network-addons rollout status deploy/cluster-network-addons-operator --timeout=5m" >/dev/null \
    || { err "CNAO operator 未 Ready"; exit 1; }

say "[3/4] 创建 NetworkAddonsConfig(仅 linuxBridge, 复用现有 Multus) ..."
SSH "${K} apply -f -" >/dev/null <<'EOF'
apiVersion: networkaddonsoperator.network.kubevirt.io/v1
kind: NetworkAddonsConfig
metadata:
  name: cluster
spec:
  linuxBridge: {}
  # 非 DaemonSet 的 CNAO 基础设施组件默认钉到 master; 不设 workloads, 让
  # bridge-marker 等 DaemonSet 保持默认全节点调度。
  placementConfiguration:
    infra:
      nodeSelector:
        node-role.kubernetes.io/control-plane: ""
      tolerations:
        - key: node-role.kubernetes.io/control-plane
          operator: Exists
          effect: NoSchedule
        - key: node-role.kubernetes.io/master
          operator: Exists
          effect: NoSchedule
        - key: node.kubernetes.io/unschedulable
          operator: Exists
          effect: NoSchedule
EOF

say "[4/4] 等待 NetworkAddonsConfig Available ..."
SSH "${K}" wait --for=condition=Available networkaddonsconfig/cluster --timeout=10m >/dev/null \
    || { err "NetworkAddonsConfig 10m 内未 Available"; exit 1; }

# 守卫: CNAO 不应创建自己的 multus DS
_n="$(SSH "${K}" -n cluster-network-addons get ds -l app=multus --no-headers 2>/dev/null | wc -l)"
[ "${_n:-0}" -eq 0 ] || { err "CNAO 创建了 multus DS(${_n}); 模型 B 必须只开 linuxBridge"; exit 1; }

record_installed_component cnao
ok "CNAO(linuxBridge)部署完成: NetworkAddonsConfig/cluster Available; 复用 kube-multus-ds"
