#!/bin/bash
# ============================================================
# MODULE: kubevirt
# DESC: [DEPRECATED shim] KubeVirt 已由 cubestack-operator 的 kubevirt 组件交付, 本模块不再安装任何资源。
# PHASE: addon
# DEFAULT: 0
# REPEAT: 1
# TOGGLE: KUBEVIRT_ENABLED
# 说明:
#   · 真正的 KubeVirt 由版本树 cubestack-operator 组件管理(25-kubevirt.yaml)。
#   · 本模块保留仅为旧配置兼容; 不会 apply 任何 KubeVirt manifest。
#   · 启用 VM 支持请用 VM_SUPPORT_ENABLED=true(CNAO/nmstate/VM 宿主) + operator CR 联动。
# ============================================================
set -euo pipefail

# shellcheck source=lib-common.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/../../lib-common.sh"
load_config

warn "13_kubevirt.sh 已弃用: KubeVirt 由 cubestack-operator 组件管理"
warn "  正确方式: VM_SUPPORT_ENABLED=true 时自动启用 kubevirt/cdi; 或 kubectl patch csc 改 spec.components.kubevirt.enabled"
warn "  本模块不执行任何安装/卸载, 直接退出"
exit 0
