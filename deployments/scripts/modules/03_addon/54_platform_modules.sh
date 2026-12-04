#!/bin/bash
# ============================================================
# MODULE: platform_modules
# DESC: 调用版本树私有平台安装器(deployments/modules/deploy.sh; refactor 自包含布局)
# PHASE: addon
# DEFAULT: 1
# REPEAT: 1
# UNINSTALL: 1
# REQUIRES: k8s_deploy k8s_registry
# 说明:
#   · 版本树私有模块(operator/平台组件/dev-lab)自 2026-11-26 起为**自包含安装器**:
#     <树根>/modules/deploy.sh + 扁平模块(执行顺序由模块头 # ORDER 决定), 不再通过
#     CUBESTACK_EXTRA_MODULES_DIRS 软链进公共模块框架(扁平目录没有 NN_* 阶段目录)。
#     本模块是公共 installer 与该入口的**适配层**:
#       公共发布树(无 deployments/modules/) → 直接跳过(no-op);
#       私有版本树(挂载 modules/)          → 调用 deploy.sh, 由它按自己的 ORDER 调度平台模块。
#   · 解耦边界: 私有 modules/ 运行期只 source 它自己的 tools/lib/lib-common.sh,
#     **不依赖** installer 的 lib-common.sh / deploy-cluster.sh; 本适配层只通过
#     环境变量 + 命令行契约调用它。
#   · 变量传递(关键): 调用前 source cluster.conf + release.env 并 export, 让 installer
#     解析的配置/开关/凭据/离线根传给私有安装器; 同时导出 CLUSTER_CONF /
#     CLUSTER_DEFAULTS_CONF / CUBESTACK_OFFLINE_ROOT —— 私有 lib-common 会再次 source
#     cluster.conf(未 export 的变量在子进程内也可见)。
#     ⚠ LOG_FILE 不传: 私有 deploy.sh 启动时 `: > ${LOG_FILE}` 会清空 installer 的部署日志,
#       让它用自己的 /tmp/cubestack-platform-install.log。
#   · 私有配置入口: cubestack-operator.conf 保持**独立文件**(随私有 modules/ 分发,
#     默认 <平台目录>/config/cubestack-operator.conf)。适配层只 find 它的实际路径并通过
#     CUBESTACK_OPERATOR_CONF 传给私有层, **不创建软链/不复制**; 查找顺序:
#     显式 CUBESTACK_OPERATOR_CONF > 平台目录 config/ > 默认挂载点 > release 树 >
#     平台目录内有界 find。
#   · 卸载: CUBESTACK_MODULE_ACTION=uninstall(cluster-teardown.sh 反序优雅覆盖)时转交
#     deploy.sh --uninstall; 私有安装器按自己的 installed.tsv 反序卸载(未登记则 no-op)。
#   · --with-k8s(仅基座)已在 deploy-cluster.sh 的参数解析里跳过本模块。
# 数据源: cluster.conf / release.env / deployments/modules(deploy.sh)
# ============================================================
set -euo pipefail

# shellcheck source=lib-common.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/../../lib-common.sh"
load_config

PLATFORM_DIR="${CUBESTACK_PLATFORM_MODULES_DIR:-${REPO_ROOT}/deployments/modules}"
PLATFORM_DEPLOY="${PLATFORM_DIR}/deploy.sh"

if [ ! -f "${PLATFORM_DEPLOY}" ]; then
    say "未发现私有平台安装器 ${PLATFORM_DEPLOY}(公共发布树), 跳过 platform_modules"
    exit 0
fi

# 私有安装器的配置契约: 环境变量 > installer 的 cluster.conf > 私有 cubestack-operator.conf。
# installer 已 source 过 cluster.conf/release.env 但未 export; 这里显式导出并把两份文件
# 在 set -a 下再 source 一次(cluster.conf 一律 ${VAR:-默认}, 不会覆盖已导出的运行时值)。
export CLUSTER_CONF="${CLUSTER_CONF:-${REPO_ROOT}/deployments/config/cluster.conf}"
export CLUSTER_DEFAULTS_CONF="${CLUSTER_DEFAULTS_CONF:-${REPO_ROOT}/deployments/config/cluster.defaults.conf}"
export CUBESTACK_OFFLINE_ROOT="${CUBESTACK_OFFLINE_ROOT:-${OFFLINE_FILES_ROOT}}"
export OFFLINE_FILES_ROOT
export SSH_KEY_DIR="${SSH_KEY_DIR:-${HOME}/.ssh}"
export SSH_KEY_NAME="${SSH_KEY_NAME:-cubestack_k8s}"
[ -n "${CUBESTACK_RELEASE:-}" ] && export CUBESTACK_RELEASE
[ -n "${CUBESTACK_RELEASE_ROOT:-}" ] && export CUBESTACK_RELEASE_ROOT

# 私有配置入口: find 实际 cubestack-operator.conf, 直接把路径交给私有层。
# 不建立软链、不复制文件 —— cubestack-operator.conf 保持随 modules/ 独立分发。
_find_operator_conf() {
    local cand _root
    # ① 显式指定(环境变量优先)
    if [ -n "${CUBESTACK_OPERATOR_CONF:-}" ] && [ -f "${CUBESTACK_OPERATOR_CONF}" ]; then
        printf '%s\n' "${CUBESTACK_OPERATOR_CONF}"; return 0
    fi
    # ② 选定的平台目录优先: 标准 config/ 快路径, 再在平台目录内有界 find
    #    (自定义布局可能把 conf 放在别的子目录; 它的优先级应高于默认挂载点)
    if [ -f "${PLATFORM_DIR}/config/cubestack-operator.conf" ]; then
        printf '%s\n' "${PLATFORM_DIR}/config/cubestack-operator.conf"; return 0
    fi
    if [ -d "${PLATFORM_DIR}" ]; then
        cand="$(find "${PLATFORM_DIR}" -maxdepth 5 -type f -name cubestack-operator.conf -print -quit 2>/dev/null || true)"
        [ -n "${cand}" ] && { printf '%s\n' "${cand}"; return 0; }
    fi
    # ③ 默认挂载点 / release 树标准路径
    for cand in \
        "${REPO_ROOT}/deployments/modules/config/cubestack-operator.conf" \
        "${OFFLINE_FILES_ROOT%/}/../modules/config/cubestack-operator.conf" \
        "${CUBESTACK_RELEASE_ROOT:-}/modules/config/cubestack-operator.conf" \
        "${CUBESTACK_RELEASE_ROOT:-}/${CUBESTACK_RELEASE:-}/modules/config/cubestack-operator.conf"; do
        [ -n "${cand}" ] || continue
        [ -f "${cand}" ] && { printf '%s\n' "${cand}"; return 0; }
    done
    # ④ release 树内有界查找
    for _root in "${CUBESTACK_RELEASE_ROOT:-}"; do
        [ -n "${_root}" ] && [ -d "${_root}" ] || continue
        cand="$(find "${_root}" -maxdepth 5 -type f -name cubestack-operator.conf -print -quit 2>/dev/null || true)"
        [ -n "${cand}" ] && { printf '%s\n' "${cand}"; return 0; }
    done
    return 1
}

_operator_conf="$(_find_operator_conf || true)"
if [ -n "${_operator_conf}" ] && [ -z "${CUBESTACK_OPERATOR_CONF:-}" ]; then
    export CUBESTACK_OPERATOR_CONF="${_operator_conf}"
fi

# 私有 deploy.sh 启动时会截断 LOG_FILE; 不把 installer 的日志路径传下去。
unset LOG_FILE

set -a
# shellcheck disable=SC1090
if [ -f "${CLUSTER_CONF}" ]; then
    source "${CLUSTER_CONF}"
fi
# release.env: 私有模块依赖其中钉死的镜像/chart tag(CUBESTACK_OPERATOR_IMAGE_TAG 等)
if [ -f "${OFFLINE_FILES_ROOT}/release.env" ]; then
    # shellcheck disable=SC1090
    source "${OFFLINE_FILES_ROOT}/release.env"
fi
set +a

_platform_action="${CUBESTACK_MODULE_ACTION:-install}"
case "${_platform_action}" in
    uninstall) _platform_args=(--uninstall) ;;
    upgrade)   _platform_args=(--upgrade) ;;
    install|*) _platform_args=() ;;
esac

# 升级默认调用 `--upgrade`(release 默认 plan: upgrade_preflight → upgrade_backup →
# operator 模块)。只有调用方显式设置 CUBESTACK_PLATFORM_STEPS 时才透传 --steps
# (调试/断点重跑/使用外部已 READY 备份)。installer 不再硬编码升级步骤。
if [ "${_platform_action}" = "upgrade" ] && [ -n "${CUBESTACK_PLATFORM_STEPS:-}" ]; then
    _platform_args+=( --steps "${CUBESTACK_PLATFORM_STEPS}" )
fi

# 升级契约变量必须显式导出给私有层(即使父进程只设置了未 export 的版本)。
for _v in CUBESTACK_UPGRADE_FROM_VERSION CUBESTACK_UPGRADE_TO_VERSION \
          CUBESTACK_UPGRADE_BACKUP_DIR CUBESTACK_UPGRADE_ALLOW_DB_MAJOR \
          CUBESTACK_UPGRADE_ALLOW_STORAGE_CHANGE CUBESTACK_UPGRADE_ACCEPT_CONFIG_DRIFT \
          CUBESTACK_UPGRADE_ACCEPT_VERSION_CROSS \
          CUBESTACK_DATA_STORAGE_CLASS CUBESTACK_DATA_RWX_STORAGE_CLASS; do
    [ -n "${!_v:-}" ] && export "${_v?}"
done

say "调用私有平台安装器: ${PLATFORM_DEPLOY} ${_platform_args[*]:-}(action=${_platform_action})"
_rc=0
( cd "${PLATFORM_DIR}" && bash "${PLATFORM_DEPLOY}" ${_platform_args[@]+"${_platform_args[@]}"} ) || _rc=$?
if [ "${_rc}" -ne 0 ]; then
    err "私有平台安装器失败: ${PLATFORM_DEPLOY}(rc=${_rc})"
    # 契约 §3: 2=预检阻塞 3=需确认 4=缺备份 5=升级失败; 其他非 0 归一为 1。
    [ "${_rc}" -ge 2 ] && [ "${_rc}" -le 5 ] || _rc=1
    exit "${_rc}"
fi

ok "私有平台安装器完成(${PLATFORM_DEPLOY})"
exit 0
