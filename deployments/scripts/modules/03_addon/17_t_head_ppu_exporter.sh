#!/bin/bash
# ============================================================
# MODULE: t_head_ppu_exporter
# DESC: 部署 T-Head 真武 PPU Prometheus exporter —— 官方 ACK
#       gpu-prometheus-exporter-ppu 镜像(dcgm-exporter + HGGC 适配层)。
#       推镜像到集群内置 registry → 应用 vendored DS → 等待 Ready → 校验指标端点。
# PHASE: addon
# DEFAULT: 0
# REPEAT: 0
# TOGGLE: T_HEAD_PPU_EXPORTER_ENABLED
# UNINSTALL: 1
# REQUIRES: k8s_deploy k8s_registry t_head_ppu_runtime
# 说明:
#   · 镜像来源双模式:
#     - 离线(默认): offline tar(docker-archive)→ skopeo 推内置 registry;
#     - 在线(T_HEAD_PPU_EXPORTER_SOURCE=upstream): 节点直拉 ACK 上游 registry
#       (实测 worker02 34s/288MB, 8.4MiB/s —— 部署机网络差而节点网络好的场景)。
#   · ★ libdcgm.so.4: 镜像自带 DCGM 3.0.41 全栈但 vendor 漏打 .4 软链;
#     DS args 启动时 ln .4→.3(HGGC 适配层只兼容 3.x —— 4.8.0 库实测触发
#     nvmlSystemEventSetCreate unsupported)。挂宿主 /opt/PPU_SDK(宿主预装)。
#   · nodeSelector: NFD pci-1ded / fallback 标签, 二者 OR(同 device plugin)。
#   · 指标端口 9400(hostNetwork); 交付 DS + Service(headless 逐 Pod 抓取),
#     ServiceMonitor 由 cubestack-operator 侧负责。
# 数据源: cluster.conf (T_HEAD_PPU_* / REGISTRY_* / NODES / SSH_KEY_NAME)
# 用法:   sudo ./deploy-cluster.sh --enable t_head_ppu_exporter
#         sudo ./deploy-cluster.sh --steps t_head_ppu_exporter
# ============================================================
set -euo pipefail

source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/../../lib-common.sh"
load_config

# 命名空间 hardcode(2026-12-10 用户口径): 与 vendored 清单一致, 不再经 cluster.conf 配置。
NS="thead-ppu"
_FALLBACK_LABEL="${T_HEAD_PPU_NODE_LABEL:-thead.com/ppu.present}"

# ---------------- 卸载分支 ----------------
if [ "${CUBESTACK_MODULE_ACTION:-install}" = "uninstall" ]; then
    init_remote_kubectl || exit 1
    say "  t_head_ppu_exporter: 删除 DS/Service..."
    SSH "${K}" -n "${NS}" delete ds ppu-exporter --ignore-not-found >/dev/null 2>&1 || true
    SSH "${K}" -n "${NS}" delete svc ppu-exporter --ignore-not-found >/dev/null 2>&1 || true
    ok "  T-Head PPU exporter 已卸载"
    exit 0
fi

# 开关不再暴露(2026-12-10 用户口径): exporter 默认随 PPU 一起部署; 显式环境变量
#   T_HEAD_PPU_EXPORTER_ENABLED=false 仍可关闭(高级逃生口, 不占 cluster.conf 变量名)。
case "$(printf '%s' "${T_HEAD_PPU_EXPORTER_ENABLED:-true}" | tr '[:upper:]' '[:lower:]')" in
    true|1|yes|on) : ;;
    *) say "T_HEAD_PPU_EXPORTER_ENABLED=${T_HEAD_PPU_EXPORTER_ENABLED:-true}, 跳过 T-Head PPU exporter"; exit 0 ;;
esac
if [ "$(get_state t_head_ppu_no_device)" = "true" ]; then
    say "15 探测到无 PPU 硬件(t_head_ppu_no_device 标记) → 跳过 T-Head PPU exporter"
    exit 0
fi

init_remote_kubectl || exit 1
skopeo_require

# 上游 ref(官方 ACK; 与 mirror catalog thead/gpu-prometheus-exporter-ppu 一致)
SRC_REF="${T_HEAD_PPU_EXPORTER_IMAGE:-registry-cn-wulanchabu.ack.aliyuncs.com/acs/gpu-prometheus-exporter-ppu:ppu-v4.5.3-1.12.16-4.8.2.1-2-0a7d2d1c-aliyun}"
# registry 变量(与 16 模块同口径): REG_DIRECT=推送目标, REG_BASE=节点侧引用
REG_DIRECT="${REGISTRY_DIRECT:-${REGISTRY_IP:-$(first_master_ip)}:${REGISTRY_PORT:-5000}}"
REG_BASE="${REGISTRY_DOMAIN:-${REGISTRY_IP}}:${REGISTRY_PORT:-5000}"

case "${SRC_REF}" in
    *"@"*) err "不支持 digest 引用: ${SRC_REF}(需要 tag)"; exit 1 ;;
    *"/"*":"*) ;;
    *) err "镜像 ref 非法(需要 <registry>/<path>:<tag>): ${SRC_REF}"; exit 1 ;;
esac
IMG_TAG="${SRC_REF##*:}"
IMG_PATH="${SRC_REF#*/}"
IMG_PATH="${IMG_PATH%:*}"
IMG_REF="${REG_BASE}/${IMG_PATH}:${IMG_TAG}"
IMG_TARGET="${REG_DIRECT}/${IMG_PATH}:${IMG_TAG}"
IMG_BASE="${IMG_PATH##*/}"

# 离线目录(与 15/16 同口径: 显式 > release 树 > 仓库目录)
if [ -n "${T_HEAD_PPU_EXPORTER_OFFLINE_DIR:-}" ]; then
    EXPORTER_OFFLINE_DIR="${T_HEAD_PPU_EXPORTER_OFFLINE_DIR}"
elif [ -n "${T_HEAD_PPU_OFFLINE_DIR:-}" ]; then
    EXPORTER_OFFLINE_DIR="${T_HEAD_PPU_OFFLINE_DIR}"
elif [ -n "${CUBESTACK_RELEASE:-}" ] && [ -n "${OFFLINE_FILES_ROOT:-}" ]; then
    EXPORTER_OFFLINE_DIR="${OFFLINE_FILES_ROOT}/t-head-ppu"
else
    EXPORTER_OFFLINE_DIR="${REPO_ROOT}/deployments/offline-files/t-head-ppu"
fi

# 离线镜像 tar 文件名(源 ref 转 _; 与 base.yaml t-head-ppu 条目的 tar 字段一致)
_OFFLINE_TAR="${EXPORTER_OFFLINE_DIR}/registry-cn-wulanchabu.ack.aliyuncs.com_acs_${IMG_BASE}_${IMG_TAG}.tar"

# ---------------- 1/4 镜像就位: 离线 tar 推送 / 在线直连 ----------------
say "[1/4] 推送 exporter 镜像到集群内置 registry..."
say "  上游: ${SRC_REF}"
say "  目标: ${IMG_REF}"

TAR_FILE=""
if [ -f "${_OFFLINE_TAR}" ]; then
    TAR_FILE="${_OFFLINE_TAR}"
    say "  tar: $(basename "${TAR_FILE}")"
    push_image_skopeo "docker-archive:${TAR_FILE}" "docker://${IMG_TARGET}" \
        || { err "镜像推送失败: ${IMG_TARGET}"; exit 1; }
    ok "  镜像已推送: ${IMG_REF}"
    DEPLOY_IMAGE="${IMG_REF}"
else
    # 在线兜底: 节点直拉上游(registry.cubestack.io 缓存不可用/无 tar 场景)。
    # 实测节点网络到 ACK registry 稳定(worker02 34s/288MB @ 8.4MiB/s)。
    if [ "${T_HEAD_PPU_EXPORTER_SOURCE:-offline}" = "upstream" ]; then
        DEPLOY_IMAGE="${SRC_REF}"
        say "  T_HEAD_PPU_EXPORTER_SOURCE=upstream → DS 直接引用上游 ref(节点直拉)"
    else
        err "离线镜像 tar 缺失: ${_OFFLINE_TAR}"
        err "  获取(联网机): skopeo copy … docker-archive: 把 ${SRC_REF} 导出到 ${EXPORTER_OFFLINE_DIR}"
        err "  或在线环境设 T_HEAD_PPU_EXPORTER_SOURCE=upstream(节点直拉 ACK registry)"
        exit 1
    fi
fi

# ---------------- 2/4 应用 manifest ----------------
say "[2/4] 应用 exporter DS(${EXPORTER_OFFLINE_DIR%/exporter-daemonset*} 所属清单)..."
MANIFEST_DIR="${REPO_ROOT}/deployments/cubestack-addon/t-head-ppu/ack"
[ -f "${MANIFEST_DIR}/exporter-daemonset.yaml" ] || { err "缺少 ${MANIFEST_DIR}/exporter-daemonset.yaml"; exit 1; }

# 前置自足(CodeRabbit 再审): 单跑 --steps t_head_ppu_exporter 不含 16(其建 ns/SA),
#   这里幂等补齐 —— SA 与 device plugin 共用(同一节点同插件语义)。
SSH "${K}" create ns "${NS}" --dry-run=client -o yaml 2>/dev/null | SSH "${K}" apply -f - >/dev/null 2>&1 || true
SSH "${K}" -n "${NS}" create sa ppu-device-plugin --dry-run=client -o yaml 2>/dev/null | SSH "${K}" apply -f - >/dev/null 2>&1 || true

_render_exp() {
    local tmp
    tmp="$(mktemp)"
    # namespace 不再 sed 替换(2026-12-10): vendored 清单已直接写 thead-ppu。
    sed -e "s#@@IMAGE@@#${DEPLOY_IMAGE}#g" \
        -e "s#@@FALLBACK_LABEL@@#${_FALLBACK_LABEL}#g" \
        "${MANIFEST_DIR}/exporter-daemonset.yaml" > "${tmp}"
    SSH "${K}" apply -f - < "${tmp}" || { rm -f "${tmp}"; return 1; }
    rm -f "${tmp}"
    return 0
}
_render_exp || { err "exporter DaemonSet/Service apply 失败"; exit 1; }
ok "  DaemonSet ppu-exporter + Service 已应用(ServiceMonitor 由 cubestack-operator 负责)"

# ---------------- 3/4 等待 DS Ready ----------------
say "[3/4] 等待 ppu-exporter DaemonSet Ready..."
if ! SSH "${K}" -n "${NS}" rollout status ds/ppu-exporter --timeout=180s >/dev/null 2>&1; then
    warn "  DaemonSet 180s 内未 Ready; 当前状态:"
    SSH "${K}" -n "${NS}" get pods -l app.kubernetes.io/name=ppu-exporter -o wide 2>/dev/null | sed 's/^/    /' || true
    warn "  最近日志:"
    SSH "${K}" -n "${NS}" logs -l app.kubernetes.io/name=ppu-exporter --tail=30 2>/dev/null | sed 's/^/    /' || true
    err "ppu-exporter 未就绪; 常见原因: /opt/PPU_SDK 缺失 / libdcgm symlink 失败 / 设备不可访问"
    exit 1
fi
ok "  DaemonSet 已 Ready"

# ---------------- 4/4 校验指标端点 ----------------
say "[4/4] 校验 Prometheus 指标端点..."
_EXP_POD="$(SSH "${K}" -n "${NS}" get pods -l app.kubernetes.io/name=ppu-exporter -o jsonpath='{.items[0].metadata.name}' 2>/dev/null || true)"
_EXP_NODE="$(SSH "${K}" -n "${NS}" get pods -l app.kubernetes.io/name=ppu-exporter -o jsonpath='{.items[0].spec.nodeName}' 2>/dev/null || true)"
[ -n "${_EXP_POD}" ] || { err "ppu-exporter pod 不存在"; exit 1; }
# ★ 校验结构: curl 在 pod 内, **grep 在本地**(SSH wrapper 会合并参数 —— 带管道的
#   远端 sh -c 串会被剥引号解析错乱, 2026-12-09 实测)。
_METRIC_COUNT=0
for _try in 1 2 3 4 5; do
    _METRIC_OUT="$(SSH "${K}" -n "${NS}" exec "${_EXP_POD}" -c ppu-exporter -- curl -s -m 5 localhost:9400/metrics 2>/dev/null || true)"
    _METRIC_COUNT="$(printf '%s\n' "${_METRIC_OUT}" | grep -c '^DCGM_FI' || true)"
    [ "${_METRIC_COUNT:-0}" -ge 100 ] && break
    sleep 5
done
case "${_METRIC_COUNT}" in
    ''|*[!0-9]*) _METRIC_COUNT=0 ;;
esac
if [ "${_METRIC_COUNT:-0}" -lt 100 ]; then
    err "指标端点返回 ${_METRIC_COUNT} 条 DCGM 指标(<100, 疑似采集失败); pod 日志:"
    SSH "${K}" -n "${NS}" logs "${_EXP_POD}" --tail=20 2>/dev/null | sed 's/^/    /' || true
    exit 1
fi
ok "  指标端点正常: ${_METRIC_COUNT} 条 DCGM 指标(节点 ${_EXP_NODE})"

ok "T-Head PPU exporter 部署完成(镜像=${DEPLOY_IMAGE})"
echo "  指标端点: http://<PPU节点IP>:9400/metrics(hostNetwork)"
