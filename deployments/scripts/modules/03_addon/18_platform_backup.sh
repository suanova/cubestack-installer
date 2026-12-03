#!/bin/bash
# ============================================================
# MODULE: platform_backup
# DESC: 平台升级前备份(预检+控制面/DB); 仅供 --steps platform_backup 或升级流程使用
# PHASE: addon
# DEFAULT: 0
# REPEAT: 1
# REQUIRES: k8s_deploy
# 说明: 正常全量安装不执行; 升级主流程由 deploy-cluster.sh 直接调用 platform-backup.sh,
#       本模块是单独重跑备份/校验的便捷入口。
# ============================================================
set -euo pipefail
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/../../lib-common.sh"
load_config

ACTION="${CUBESTACK_MODULE_ACTION:-install}"
[ "${ACTION}" = "upgrade" ] || { say "非升级模式(action=${ACTION}), 跳过 platform_backup"; exit 0; }
[ -n "${CUBESTACK_UPGRADE_BACKUP_DIR:-}" ] \
    || { err "缺少 CUBESTACK_UPGRADE_BACKUP_DIR"; exit 5; }

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
exec bash "${SCRIPT_DIR}/../../tools/k8s/platform-backup.sh" create \
    --backup-dir "${CUBESTACK_UPGRADE_BACKUP_DIR}"
