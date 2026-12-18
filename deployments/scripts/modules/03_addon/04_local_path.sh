#!/bin/bash
# ============================================================
# MODULE: local_path
# DESC: 确保 local-path-provisioner 默认 StorageClass 就绪
#       作为 registry 等依赖本地 PVC 组件的前置检查, 排在 registry 之前。
# PHASE: addon
# DEFAULT: 0
# REPEAT: 1
# TOGGLE: LOCAL_PATH_ENABLED
# REQUIRES: k8s_deploy
# 说明:
#   · local-path-provisioner 由 kubespray addon(external_provisioner)安装;
#     本模块仅做**就绪校验**(幂等), 不重复安装。
#   · 依赖顺序: metallb → local-path(本模块)→ registry —— registry 的 PVC 用 local-path SC。
#   · 校验: storageclass.local-path 存在且为默认。
# 用法:   sudo ./deploy-cluster.sh --with-k8s(TOGGLE 自动启用) 或 --enable local_path
# ============================================================
set -euo pipefail

# shellcheck source=lib-common.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/../../lib-common.sh"
load_config

# 开关: 未启用 local-path 则跳过(不报错)
[ "${LOCAL_PATH_ENABLED:-true}" = "true" ] || { say "LOCAL_PATH_ENABLED=false, 跳过 local-path 就绪检查"; exit 0; }

# registry 后端走 ceph(REGISTRY_STORAGE_CLASS=ceph-block)时, registry 不依赖 local-path:
# 跳过本校验, 避免"ceph 替代 local-path"场景下误失败(此时 local-path 可不部署, LOCAL_PATH_ENABLED=false 更干净)
if [ -n "${REGISTRY_STORAGE_CLASS:-}" ] && [ "${REGISTRY_STORAGE_CLASS}" != "local-path" ]; then
    say "REGISTRY_STORAGE_CLASS=${REGISTRY_STORAGE_CLASS}(非 local-path), registry PVC 不依赖 local-path, 跳过就绪检查"
    say "  如需彻底不装 local-path: cluster.conf 设 LOCAL_PATH_ENABLED=false"
    exit 0
fi

init_remote_kubectl || exit 1

# local-path 根盘容量检查: 任一节点根盘 < LOCAL_PATH_MIN_ROOT_DISK_GB(默认 200GiB)
# → 红底警告"不满足条件, 有磁盘不足的风险"(只告警不阻断; 回退路径已在预检阶段检查过则跳过)。
if [ "${CUBESTACK_LOCALPATH_ROOT_DISK_CHECKED:-0}" != "1" ]; then
    localpath_check_root_disk || true
    CUBESTACK_LOCALPATH_ROOT_DISK_CHECKED=1
    export CUBESTACK_LOCALPATH_ROOT_DISK_CHECKED
fi

say "检查 local-path-provisioner 就绪(registry 等本地 PVC 组件的前置依赖)..."
SC="$(SSH "${K} get sc 2>/dev/null" || true)"
if ! grep -q '^local-path ' <<<"${SC}"; then
    err "未找到 StorageClass local-path。检查 addons.yml local_path_provisioner_enabled=true 且 kubespray 已部署 local-path-provisioner addon"
    exit 1
fi
if ! grep '^local-path ' <<<"${SC}" | grep -q 'default'; then
    warn "local-path SC 存在但非默认(default); 若 registry 的 PVC 显式指定 storageClass=local-path 则无碍, 否则请设为默认"
fi
ok "local-path StorageClass 就绪: $(grep '^local-path ' <<<"${SC}" | awk '{print $1, $2}')"

# 优雅覆盖登记(同 01_metallb; local_path 为 kubespray 资产, 无独立卸载动作)
record_installed_component "local_path"
