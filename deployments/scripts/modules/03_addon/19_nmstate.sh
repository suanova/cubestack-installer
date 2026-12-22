#!/bin/bash
# ============================================================
# MODULE: nmstate
# DESC: 部署 kubernetes-nmstate operator/handler; NMState CR 只调度到 VM 宿主
# PHASE: addon
# DEFAULT: 0
# REPEAT: 0
# TOGGLE: NMSTATE_ENABLED
# UNINSTALL: 1
# REQUIRES: k8s_deploy k8s_registry
# 说明:
#   · 只认自己的归一化开关 NMSTATE_ENABLED(缺省跟随总开关 VM_SUPPORT_ENABLED, 显式 false 可跳过)。
#   · 本模块只装 operator/CRD/CR; handler 由 NMState CR 拉起，等待由后续 VM 宿主/NNCP PR
#     在装好 NetworkManager/打好 label 后完成。
#   · OS 包(NetworkManager)由 OS 团队/手动包负责；本模块不安装宿主包。
#   · 离线镜像: offline-files/nmstate/*.tar; 版本 pin 见 versions/base.yaml。
# 数据源: cluster.conf (NMSTATE_ENABLED / NMSTATE_VERSION / VM_HOST_LABEL_*)
# 用法:   sudo ./deploy-cluster.sh --steps nmstate
# ============================================================
set -euo pipefail

# shellcheck source=lib-common.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/../../lib-common.sh"
load_config

ADDON_DIR="${REPO_ROOT}/deployments/cubestack-addon/nmstate"
SAVE_DIR="${NMSTATE_SAVE_DIR:-${REPO_ROOT}/deployments/offline-files/nmstate}"

if [ "${CUBESTACK_MODULE_ACTION:-install}" = "uninstall" ]; then
    init_remote_kubectl || exit 1
    say "  nmstate: 删除 NMState/operator/RBAC/CRD ..."
    SSH "${K} delete nmstate nmstate --ignore-not-found=true >/dev/null 2>&1 || true"
    [ -f "${ADDON_DIR}/nmstate.yaml" ] && SSH "${K} delete --ignore-not-found -f -" < "${ADDON_DIR}/nmstate.yaml" >/dev/null 2>&1 || true
    for crd in nmstates.nmstate.io nodenetworkstates.nmstate.io \
               nodenetworkconfigurationpolicies.nmstate.io nodenetworkconfigurationenactments.nmstate.io; do
        delete_crd_with_finalizer_cleanup "${crd}"
    done
    ok "  nmstate 已卸载(保留 NetworkManager)"
    exit 0
fi

[ "${NMSTATE_ENABLED:-false}" = "true" ] || {
    say "NMSTATE_ENABLED=false, 跳过 nmstate"; exit 0; }

init_remote_kubectl || exit 1
REG_IP="${REGISTRY_IP:-$(first_master_ip)}"
REG_BASE="${REGISTRY_DOMAIN:-${REG_IP}}:${REGISTRY_PORT:-5000}"
REG_DIRECT="${REGISTRY_DIRECT:-${REG_IP}:${REGISTRY_PORT:-5000}}"

[ -f "${ADDON_DIR}/nmstate.yaml" ] || { err "nmstate manifest 缺失: ${ADDON_DIR}/nmstate.yaml"; exit 1; }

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
    skopeo_require nmstate
    wait_registry_ready "http://${REG_DIRECT}/v2/" 30 || {
        err "集群内置 registry ${REG_DIRECT}/v2/ 30s 内不可达"; exit 1; }

    PUSH_REPO="${REG_DIRECT}/nmstate"
    _push_one() { # <name> <tag>
        local name="$1" tag="$2" tar
        if reg_has_tag "${PUSH_REPO}" "${name}" "${tag}"; then
            say "  registry 已有 nmstate/${name}:${tag}, 跳过推送"
            return 0
        fi
        tar="$(find_offline_tar "${name}:${tag}" "*.tar" "${SAVE_DIR}")" || tar=""
        [ -n "${tar}" ] || {
            err "缺少离线镜像: ${SAVE_DIR} 中找不到内容为 ${name}:${tag} 的 tar"
            return 1
        }
        push_image_skopeo "docker-archive:${tar}" "docker://${PUSH_REPO}/${name}:${tag}" \
            && ok "  已推送 nmstate/${name}:${tag}" \
            || { err "推送失败: nmstate/${name}:${tag}"; return 1; }
    }

    say "[1/4] 推送 nmstate 离线镜像到 ${PUSH_REPO} ..."
    _push_one kubernetes-nmstate-operator "${NMSTATE_VERSION}"
    _push_one kubernetes-nmstate-handler "${NMSTATE_VERSION}"
else
    say "[1/4] 在线模式: 跳过离线 tar 校验/推送"
fi

TMP="$(mktemp -d)"; trap 'rm -rf "${TMP}"' EXIT
render() { # <src> <dst>
    local -a tag_rules=(
      -e "s|quay\.io/nmstate/kubernetes-nmstate-operator:[A-Za-z0-9._-]+|quay.io/nmstate/kubernetes-nmstate-operator:${NMSTATE_VERSION}|g"
      -e "s|quay\.io/nmstate/kubernetes-nmstate-handler:[A-Za-z0-9._-]+|quay.io/nmstate/kubernetes-nmstate-handler:${NMSTATE_VERSION}|g"
    )
    if [ "${ONLINE}" = "1" ]; then
        if [ -n "${ONLINE_BASE}" ]; then
            # 先写入选定版本(仍为上游地址), 再统一加 mirror 前缀
            sed -E "${tag_rules[@]}" \
              -e "s|quay\.io/nmstate/|${ONLINE_BASE}/quay.io/nmstate/|g" "$1" > "$2"
        else
            sed -E "${tag_rules[@]}" "$1" > "$2"
        fi
    else
        sed -E \
          -e "s|quay\.io/nmstate/kubernetes-nmstate-operator:[A-Za-z0-9._-]+|${REG_BASE}/nmstate/kubernetes-nmstate-operator:${NMSTATE_VERSION}|g" \
          -e "s|quay\.io/nmstate/kubernetes-nmstate-handler:[A-Za-z0-9._-]+|${REG_BASE}/nmstate/kubernetes-nmstate-handler:${NMSTATE_VERSION}|g" \
          "$1" > "$2"
    fi
}
render "${ADDON_DIR}/nmstate.yaml" "${TMP}/nmstate.yaml"

say "[2/4] 下发 nmstate namespace/CRD/RBAC/operator(merged manifest) ..."
SSH "${K} apply -f -" < "${TMP}/nmstate.yaml" >/dev/null
wait_crd_established "nmstates.nmstate.io" "nmstates" 24 || { err "nmstate CRD 未就绪"; exit 1; }
SSH "${K} -n nmstate rollout status deploy/nmstate-operator --timeout=5m" >/dev/null \
    || { err "nmstate-operator 未 Ready"; exit 1; }

say "[3/4] 创建 NMState CR(handler 只调度到 VM 宿主标签) ..."
SSH "${K} apply -f -" >/dev/null <<EOF
apiVersion: nmstate.io/v1
kind: NMState
metadata:
  name: nmstate
spec:
  # handler DaemonSet 仍按 VM 宿主标签调度
  nodeSelector:
    ${VM_HOST_LABEL_KEY:-cubestack.io/vm-host}: "${VM_HOST_LABEL_VALUE:-true}"
  # 非 DaemonSet 的 nmstate 组件(webhook/metrics/console-plugin)默认钉到 master
  infraNodeSelector:
    node-role.kubernetes.io/control-plane: ""
  infraTolerations:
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

say "[4/4] nmstate operator 已就绪; handler 等待后续 VM 宿主/NNCP PR 装 NM/打 label 后拉起"
record_installed_component nmstate
ok "kubernetes-nmstate 部署完成(operator Ready; handler 由 vm_support 阶段等待)"
