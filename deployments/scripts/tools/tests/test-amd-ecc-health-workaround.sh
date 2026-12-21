#!/bin/bash
# ============================================================
# test-amd-ecc-health-workaround.sh — Radeon UMC ECC 假计数健康阈值兼容回归
# 覆盖:
#   ① 16_amd_gpu.sh 内 _node_amd_gpu_is_radeon: Radeon 命中 / Instinct 不命中 / 探测失败不命中;
#   ② 模块会创建 amd-exporter-health-config ConfigMap(GPU_ECC_UNCORRECT_UMC 阈值)、
#      helm 写入 deviceConfig.spec.metricsExporter.config.name、并对存量 DeviceConfig patch 引用;
#   ③ verify_amd_gpu.sh 在 allocatable 为空时提示 metricsexporter unhealthy 排查线索。
# 隔离: 纯静态 + mock ssh, 不连集群/不联网。
# 用法: bash deployments/scripts/tools/tests/test-amd-ecc-health-workaround.sh
# ============================================================
set -uo pipefail
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../../.." && pwd)"
MOD="${REPO_ROOT}/deployments/scripts/modules/03_addon/16_amd_gpu.sh"
VERIFY="${REPO_ROOT}/deployments/scripts/modules/03_addon/31_verify_amd_gpu.sh"
TMP="$(mktemp -d)"; trap 'rm -rf "${TMP}"' EXIT
fail=0
chk() { if [ "$2" = "$3" ]; then echo "  ok  $1"; else echo "  FAIL $1: 期望[$2] 实际[$3]"; fail=1; fi; }
has() { grep -qF -- "$1" "$2" && echo 1 || echo 0; }

echo "== ① Radeon 探测函数 =="
awk '/^_node_amd_gpu_is_radeon\(\)/,/^}/' "${MOD}" > "${TMP}/fn.sh"
chk "函数可提取" "1" "$([ -s "${TMP}/fn.sh" ] && echo 1 || echo 0)"
ssh_user_for_ip() { echo ubuntu; }
SSH_KEY=/dev/null; SSH_OPTS=""
# shellcheck disable=SC1090
source "${TMP}/fn.sh"
chk "Radeon W7900D → 命中" "0" "$(ssh() { printf '%s\n' '03:00.0 VGA compatible controller [0300]: Advanced Micro Devices, Inc. [AMD/ATI] Navi 31 [Radeon Pro W7900D] [1002:744b]'; }; _node_amd_gpu_is_radeon 10.0.0.1 >/dev/null 2>&1; echo $?)"
chk "Instinct MI300X → 不命中" "1" "$(ssh() { printf '%s\n' '03:00.0 Processing accelerators [1200]: Advanced Micro Devices, Inc. [AMD/ATI] Instinct MI300X [1002:74a1]'; }; _node_amd_gpu_is_radeon 10.0.0.1 >/dev/null 2>&1; echo $?)"
chk "探测为空 → 不命中" "1" "$(ssh() { :; }; _node_amd_gpu_is_radeon 10.0.0.1 >/dev/null 2>&1; echo $?)"

echo "== ② 部署脚本下发 ConfigMap/DeviceConfig =="
chk "模块引用 GPU_ECC_UNCORRECT_UMC" "1" "$(has 'GPU_ECC_UNCORRECT_UMC' "${MOD}")"
chk "模块使用 amd-exporter-health-config" "1" "$(has 'amd-exporter-health-config' "${MOD}")"
chk "helm 写入 metricsExporter.config.name" "1" "$(has 'deviceConfig.spec.metricsExporter.config.name=' "${MOD}")"
chk "存量 DeviceConfig patch 引用" "1" "$(has 'patch deviceconfig default' "${MOD}")"
chk "仅 Radeon 节点启用兼容" "1" "$(has '_UMC_HEALTH_WORKAROUND' "${MOD}")"
chk "ConfigMap 含 config.json 键" "1" "$(has 'config.json: |' "${MOD}")"
chk "阈值 4294967295" "1" "$(has '4294967295' "${MOD}")"

echo "== ③ verify 排查提示 =="
chk "verify 提示 metricsexporter" "1" "$(has 'metricsexporter.amd.com.gpu.' "${VERIFY}")"
chk "verify 提示 amd-exporter-health-config" "1" "$(has 'amd-exporter-health-config' "${VERIFY}")"

echo ""
if [ "${fail}" = "0" ]; then echo "✅ test-amd-ecc-health-workaround: 全部通过"; else echo "❌ test-amd-ecc-health-workaround: 有失败"; fi
exit "${fail}"
