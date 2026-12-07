#!/bin/bash
# ============================================================
# test-k8s-registry-storage.sh — registry 的 Ceph StorageClass 前置检查(issue #206)
# 覆盖:
#   ① 后端 SC 不存在时立即失败, 并提示先跑 ceph_csi / 改 local-path
#   ② 检查发生在 deploy-registry.sh 之前(不先创建 PVC/不空等)
# 隔离: 静态断言模块文本; 不连集群
# 用法: bash deployments/scripts/tools/tests/test-k8s-registry-storage.sh
# ============================================================
set -uo pipefail
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../../.." && pwd)"
MODULE="${REPO_ROOT}/deployments/scripts/modules/03_addon/05_k8s_registry.sh"
TMP="$(mktemp -d)"; trap 'rm -rf "${TMP}"' EXIT
fail=0
chk() { if [ "$2" = "$3" ]; then echo "  ok  $1"; else echo "  FAIL $1: 期望[$2] 实际[$3]"; fail=1; fi; }
chk_contains() { if grep -qF -- "$2" "$3" 2>/dev/null; then echo "  ok  $1"; else echo "  FAIL $1: [$3] 未包含 [$2]"; fail=1; fi; }

txt="$(cat "${MODULE}" 2>/dev/null)"
chk_contains "校验后端 StorageClass 存在" 'get storageclass "${REGISTRY_STORAGE_CLASS}"' "${MODULE}"
chk_contains "缺失时提示先跑 ceph_csi" '--steps ceph_csi' "${MODULE}"
chk_contains "给出 local-path 退路" 'REGISTRY_STORAGE_CLASS 改为 local-path' "${MODULE}"
chk_contains "已 Bound 的 PVC 跳过检查" '[ "${_reg_pvc_phase}" != "Bound" ]' "${MODULE}"

sc_line="$(printf '%s\n' "${txt}" | grep -n 'get storageclass "${REGISTRY_STORAGE_CLASS}"' | head -1 | cut -d: -f1)"
deploy_line="$(printf '%s\n' "${txt}" | grep -n '^[[:space:]]*bash .*deploy-registry\.sh' | head -1 | cut -d: -f1)"
init_line="$(printf '%s\n' "${txt}" | grep -n '^init_remote_kubectl' | head -1 | cut -d: -f1)"
chk "检查在 deploy-registry 之前" "1" "$([ -n "${sc_line}" ] && [ -n "${deploy_line}" ] && [ "${sc_line}" -lt "${deploy_line}" ] && echo 1 || echo 0)"
chk "检查在 init_remote_kubectl 之后" "1" "$([ -n "${sc_line}" ] && [ -n "${init_line}" ] && [ "${sc_line}" -gt "${init_line}" ] && echo 1 || echo 0)"

echo "== ② registry-pvc 缺失自愈(2026-12-07 实机 135) =="
# 背景: PVC 由 kubespray k8s 阶段创建; ceph 覆盖安装(k8s_registry 不在本次计划)后集群
# 重建/local-path SC 消失等场景下 PVC 可能不存在 → registry pod Pending(claimName 指向
# 不存在的 PVC) → NodePort 不可达 → 所有走集群 registry 的镜像 ImagePullBackOff。
# 修复: 模块在 SC 预检**通过后**幂等重建 PVC(存在不动; 缺失才建), SC 用当前派生值。
# ⚠ 顺序(CodeRabbit 2026-12-07): 自愈必须在 SC 预检**之后** —— 先建 PVC 再预检的话,
#   ceph-block SC 缺失时会先创建指向缺失 SC 的 PVC 再 exit; PVC 的 storageClassName
#   不可变, 用户改回 local-path 重跑后错误声明无法自愈 → registry 永久 Pending。
chk_contains "PVC 缺失时按当前 SC 幂等重建" '_ensure_registry_pvc' "${MODULE}"
_tail="$(printf '%s\n' "${txt}" | sed -n "${sc_line},\$p")"
if printf '%s' "${_tail}" | grep -qF '_ensure_registry_pvc'; then
    echo "  ok  自愈在 SC 预检之后(SC 缺失先失败, 不建错误声明)"
else
    echo "  FAIL 自愈应在 SC 预检之后"; fail=1
fi
_deploy_line="$(printf '%s\n' "${txt}" | grep -n '^[[:space:]]*bash .*deploy-registry\.sh' | head -1 | cut -d: -f1)"
_call_line="$(printf '%s\n' "${txt}" | grep -n '^[[:space:]]*_ensure_registry_pvc$' | head -1 | cut -d: -f1)"
chk "自愈调用在 deploy-registry 之前" "1" \
    "$([ -n "${_call_line}" ] && [ -n "${_deploy_line}" ] && [ "${_call_line}" -lt "${_deploy_line}" ] && echo 1 || echo 0)"
chk "自愈调用唯一(旧调用点已移除)" "1" "$(printf '%s\n' "${txt}" | grep -cE '^[[:space:]]*_ensure_registry_pvc$')"
chk_contains "重建的 PVC 挂当前 REGISTRY_STORAGE_CLASS" 'storageClassName: ${REGISTRY_STORAGE_CLASS:-local-path}' "${MODULE}"
chk_contains "SC 缺失时提示删除错误 SC 的存量 PVC(不可变)" 'delete pvc registry-pvc' "${MODULE}"

[ "${fail}" = "0" ] && echo "✅ test-k8s-registry-storage: 全部通过" || { echo "❌ 有失败项"; exit 1; }
