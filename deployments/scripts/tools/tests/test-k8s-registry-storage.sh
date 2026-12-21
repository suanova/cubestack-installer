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

echo "== ③ SC 迁移重试: 复用待恢复副本数记录(CodeRabbit 2026-12-09 Major) =="
# 场景: 上轮迁移失败(删 PVC 超时)且回滚 scale 也失败 → live rs 停在 0 而 STATE_FILE
#   仍记着迁移前副本数; 重试若读 live 会把正确记录覆盖成 0, 两条恢复路径(迁移成功
#   尾部/重建分支)都恢复到 0 → registry 永不上线 → 就绪等待永等。
# 修复: 有待恢复记录(含 0 —— 零可以是刻意的原状态)先复用; 仅无记录才读 live 并登记。
_state_line="$(printf '%s\n' "${txt}" | grep -nF 'get_state registry_prev_replicas' | head -1 | cut -d: -f1)"
_liveread_line="$(printf '%s\n' "${txt}" | grep -nF "get rs registry -o jsonpath='{.spec.replicas}'" | head -1 | cut -d: -f1)"
chk "迁移块先读 STATE_FILE 待恢复记录, 再考虑读 live" "1" \
    "$([ -n "${_state_line}" ] && [ -n "${_liveread_line}" ] && [ "${_state_line}" -lt "${_liveread_line}" ] && echo 1 || echo 0)"
chk_contains "复用记录分支显式告警(不读 live, 防 scale 0 污染)" '复用未完成的迁移恢复记录' "${MODULE}"
chk_contains "无记录时仍读 live 并登记持久化" 'save_state registry_prev_replicas "${_reg_prev_replicas}"' "${MODULE}"
# 零值保留: 登记值校验只把 空值/非数字 视为无效("0" 是合法数字), 不得把 0 回退成 1
chk_contains "复用值校验不把 0 当无效值(空值置空走 live 分支)" "case \"\${_reg_prev_replicas}\" in ''|*[!0-9]*) _reg_prev_replicas=\"\" ;; esac" "${MODULE}"
chk_contains "live 读校验不把 0 当无效值(仅空值/非数字回退 1)" "case \"\${_reg_prev_replicas}\" in ''|*[!0-9]*) _reg_prev_replicas=1 ;; esac" "${MODULE}"
chk "登记值校验不匹配字面 0(零可以是刻意原状态)" "0" \
    "$(printf '%s\n' "${txt}" | grep -cE '\*\[!0-9\]\*.*\|\|"0"|"0"\|.*\*\[!0-9\]\*' || true)"

echo "== ④ 共享副本恢复路径: 存量 PVC 不绕过(CodeRabbit 2026-12-09 Major) =="
# 场景: 上轮"重建 PVC 成功后中断 / 恢复 scale 失败"留下待恢复记录与 rs=0; 下次运行
#   PVC 已存在且 SC 匹配 → 旧代码 [ -n _exists ] && return 0 早退, 恢复整个被绕过 →
#   registry 永不上线。修复: 存量匹配与新建统一走 PVC 就位后的共享恢复点;
#   scale 成功才清记录(失败保留, 重跑续恢复)。
chk "存量 PVC 早退已移除(不再绕过恢复)" "0" \
    "$(printf '%s\n' "${txt}" | grep -cF '[ -n "${_exists}" ] && return 0' || true)"
_apply_line="$(printf '%s\n' "${txt}" | grep -nF 'apply -f -' | head -1 | cut -d: -f1)"
_shared_line="$(printf '%s\n' "${txt}" | grep -nF 'get_state registry_prev_replicas' | tail -1 | cut -d: -f1)"
chk "共享恢复路径在 PVC 重建(apply)之后(存量/新建都可达)" "1" \
    "$([ -n "${_apply_line}" ] && [ -n "${_shared_line}" ] && [ "${_shared_line}" -gt "${_apply_line}" ] && echo 1 || echo 0)"
chk "清除记录调用唯一(仅在 scale 成功分支)" "1" \
    "$(printf '%s\n' "${txt}" | grep -cF 'save_state registry_prev_replicas ""' || true)"
chk_contains "恢复失败保留记录(重跑续恢复)" '保留待恢复记录' "${MODULE}"
chk_contains "重建失败不恢复副本(记录保留)" 'PVC 未建成不恢复副本' "${MODULE}"
# 迁移成功尾部恢复已并入共享路径(单一恢复点), 旧的"迁移后"立即恢复文本不再存在
chk "迁移尾部独立恢复已并入共享路径" "0" \
    "$(printf '%s\n' "${txt}" | grep -cF '副本已恢复(${_reg_prev_replicas}; 迁移后)' || true)"

echo "== ⑤ Ceph 回退(临时降级)不得替换 Bound registry 卷(CodeRabbit 2026-12-21 Major) =="
# 场景: Ceph 预检瞬时失败(显式盘缺失/探测不可用)→ CUBESTACK_CEPH_FALLBACK=1 把本次后端
#   改为 local-path; 若存量 registry-pvc 仍 Bound 在 Ceph 卷上, 删旧重建会丢镜像
#   (Delete 回收策略下旧卷不可恢复)。回退只应影响新建/未绑定声明。
chk_contains "迁移前读取现有 PVC 相位" "jsonpath='{.status.phase}'" "${MODULE}"
chk_contains "回退标志参与迁移判定" '[ "${CUBESTACK_CEPH_FALLBACK:-0}" = "1" ]' "${MODULE}"
chk_contains "仅 Bound 且非 local-path 的存量卷受保护" '[ "${_cur_phase}" = "Bound" ]' "${MODULE}"
chk_contains "保留现有卷的明确告警" '保留现有卷, 不迁移' "${MODULE}"
chk_contains "迁移前把旧 PV 置 Retain(防 Delete 策略删旧卷)" 'persistentVolumeReclaimPolicy":"Retain' "${MODULE}"
_guard_line="$(printf '%s\n' "${txt}" | grep -nF '保留现有卷, 不迁移' | head -1 | cut -d: -f1)"
_retain_line="$(printf '%s\n' "${txt}" | grep -nF 'persistentVolumeReclaimPolicy":"Retain' | head -1 | cut -d: -f1)"
_del_line="$(printf '%s\n' "${txt}" | grep -nF 'delete pvc registry-pvc --wait=false' | head -1 | cut -d: -f1)"
chk "回退护栏在删除 PVC 之前" "1" \
    "$([ -n "${_guard_line}" ] && [ -n "${_del_line}" ] && [ "${_guard_line}" -lt "${_del_line}" ] && echo 1 || echo 0)"
chk "旧 PV 置 Retain 在删除 PVC 之前" "1" \
    "$([ -n "${_retain_line}" ] && [ -n "${_del_line}" ] && [ "${_retain_line}" -lt "${_del_line}" ] && echo 1 || echo 0)"

[ "${fail}" = "0" ] && echo "✅ test-k8s-registry-storage: 全部通过" || { echo "❌ 有失败项"; exit 1; }
