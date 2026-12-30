#!/bin/bash
# ============================================================
# MODULE: keycloak
# DESC: 旧 Keycloak 占位(已弃用)
# PHASE: addon
# DEFAULT: 0
# REPEAT: 0
# TOGGLE: KEYCLOAK_ENABLED
# REQUIRES: k8s_deploy k8s_registry local_path
# 说明:
#   【P2-1 规划模块·伪代码占位】Keycloak:
#   · 与 Operator-managed auth 互斥; 新安装不要启用本开关。
#   · 启用前需确认 CUBESTACK_AUTH_ENABLED=false, 否则直接报错。
#   · 接入方法: 将下方 STEPS 伪代码替换为真实命令, 或 ADDON_STUB_EXEC=1 试执行
# 数据源: cluster.conf (KEYCLOAK_ENABLED / NODES)
# ============================================================
set -euo pipefail

# shellcheck source=lib-common.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/../../lib-common.sh"
load_config

if ! _keycloak_enabled="$(bool_normalize "${KEYCLOAK_ENABLED:-false}")"; then
    err "KEYCLOAK_ENABLED 取值非法: ${KEYCLOAK_ENABLED:-<unset>}"
    err "  允许 true/false/1/0/yes/no/on/off"
    exit 1
fi
if [ "${_keycloak_enabled}" != "true" ]; then
    say "跳过 Keycloak(配置 KEYCLOAK_ENABLED=true 可启用)"
    exit 0
fi

if ! _auth_enabled="$(bool_normalize "${CUBESTACK_AUTH_ENABLED:-false}")"; then
    err "CUBESTACK_AUTH_ENABLED 取值非法: ${CUBESTACK_AUTH_ENABLED:-<unset>}"
    err "  允许 true/false/1/0/yes/no/on/off"
    exit 1
fi
if [ "${_auth_enabled}" = "true" ]; then
    err "KEYCLOAK_ENABLED=true 与 CUBESTACK_AUTH_ENABLED=true 互斥"
    err "  旧 Keycloak 占位已弃用; 请关闭 KEYCLOAK_ENABLED, 使用 Operator-managed auth"
    exit 1
fi
unset _keycloak_enabled _auth_enabled

init_remote_kubectl || exit 1

# ── 伪代码步骤(占位): 替换为真实实现 ──
KEYCLOAK_STEPS=(
  "创建 keycloak 命名空间|${SSH_CMD} \"${K} create ns keycloak 2>/dev/null || true\""
  "部署 Keycloak(离线 helm, 指定存储类/密码)|${SSH_CMD} \"helm install keycloak /opt/cubestack/addons/keycloak -n keycloak --set auth.adminPassword=<ADMIN_PW> --set postgresql.persistence.storageClass=${LOCAL_PATH_ENABLED:+local-path} 2>/dev/null || true\""
  "等待 Keycloak 就绪|${SSH_CMD} \"${K} -n keycloak rollout status deploy/keycloak --timeout=5m 2>/dev/null || true\""
  "创建 Realm 与 Client(统一认证域)|${SSH_CMD} \"${K} -n keycloak exec deploy/keycloak -- kcadm.sh create realms -s realm=cubestack 2>/dev/null || true\""
  "验证统一登录与鉴权流程|${SSH_CMD} \"curl -s -o /dev/null -w '%{http_code}' https://<gateway>/auth 2>/dev/null || true\""
)
addon_stub "keycloak" KEYCLOAK_STEPS
