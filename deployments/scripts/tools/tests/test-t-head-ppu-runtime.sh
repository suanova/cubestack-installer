#!/bin/bash
# ============================================================
# test-t-head-ppu-runtime.sh — T-Head PPU 节点运行时预检的探测/失败语义
# 覆盖:
#   ① 设备探测顺序(ppu-smi → SDK ppu-smi → /dev/alixpu_ctl → PCI 0x1ded)与 unknown≠no 区分
#   ② FOUND==0 三处置: 显式指定 fail-fast 先于 unknown fail-fast; 无卡标记只在确认 no 落盘
#   ③ 显式选中节点探测失败计入 FAILED(CodeRabbit 2026-12-09 Major): T_HEAD_PPU_NODES=w1,w2
#      时 w1 成功、w2 三次 unknown → 模块必须失败而非报成功(w2 否则无标签/无插件 Pod)
#   ④ 失败范围限定: 守卫要求 T_HEAD_PPU_NODES 非空(自动发现候选维持 UNKNOWN 语义)
# 隔离: 静态断言模块文本; 不连集群
# 用法: bash deployments/scripts/tools/tests/test-t-head-ppu-runtime.sh
# ============================================================
set -uo pipefail
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../../.." && pwd)"
MODULE="${REPO_ROOT}/deployments/scripts/modules/03_addon/15_t_head_ppu_runtime.sh"
TMP="$(mktemp -d)"; trap 'rm -rf "${TMP}"' EXIT
fail=0
chk() { if [ "$2" = "$3" ]; then echo "  ok  $1"; else echo "  FAIL $1: 期望[$2] 实际[$3]"; fail=1; fi; }
chk_contains() { if grep -qF -- "$2" "$3" 2>/dev/null; then echo "  ok  $1"; else echo "  FAIL $1: [$3] 未包含 [$2]"; fail=1; fi; }

txt="$(cat "${MODULE}" 2>/dev/null)"

echo "== ① 探测顺序与 unknown≠no 区分 =="
_smi_line="$(printf '%s\n' "${txt}" | grep -nF 'command -v ppu-smi >/dev/null 2>&1 && ppu-smi -L' | head -1 | cut -d: -f1)"
_sdk_smi_line="$(printf '%s\n' "${txt}" | grep -nF '/usr/local/PPU_SDK/bin/ppu-smi ] &&' | head -1 | cut -d: -f1)"
_dev_line="$(printf '%s\n' "${txt}" | grep -nF '/dev/alixpu_ctl ]' | head -1 | cut -d: -f1)"
_pci_line="$(printf '%s\n' "${txt}" | grep -nF 'grep -qi "0x1ded" /sys/bus/pci/devices' | head -1 | cut -d: -f1)"
chk "探测顺序 ppu-smi → SDK ppu-smi → 设备节点 → PCI" "1" \
    "$([ -n "${_smi_line}" ] && [ -n "${_sdk_smi_line}" ] && [ -n "${_dev_line}" ] && [ -n "${_pci_line}" ] && [ "${_smi_line}" -lt "${_sdk_smi_line}" ] && [ "${_sdk_smi_line}" -lt "${_dev_line}" ] && [ "${_dev_line}" -lt "${_pci_line}" ] && echo 1 || echo 0)"
chk_contains "unknown 重试 2 次(共 3 次探测)" 'for _retry in 1 2' "${MODULE}"
chk_contains "unknown 与确认无卡分开计数" 'UNKNOWN=$((UNKNOWN + 1))' "${MODULE}"
chk_contains "unknown 不写入确认无卡标记" '不计入"确认无卡"' "${MODULE}"

echo "== ② FOUND==0 三处置 =="
_explicit_line="$(printf '%s\n' "${txt}" | grep -nF '显式 T_HEAD_PPU_NODES 已指定但全部节点未探测到 PPU 卡' | head -1 | cut -d: -f1)"
_unkchk_line="$(printf '%s\n' "${txt}" | grep -nF 'if [ "${UNKNOWN}" -gt 0 ]; then' | head -1 | cut -d: -f1)"
_allow_line="$(printf '%s\n' "${txt}" | grep -nF 'if [ "${ALLOW_NO_DEVICE}" = "true" ]; then' | head -1 | cut -d: -f1)"
_unknownexit_line="$(printf '%s\n' "${txt}" | grep -nF '无法确认是否有 PPU 卡' | head -1 | cut -d: -f1)"
_marker_line="$(printf '%s\n' "${txt}" | grep -nF 'save_state t_head_ppu_no_device "true"' | head -1 | cut -d: -f1)"
chk "显式指定 fail-fast 先于 unknown 检查" "1" \
    "$([ -n "${_explicit_line}" ] && [ -n "${_unkchk_line}" ] && [ "${_explicit_line}" -lt "${_unkchk_line}" ] && echo 1 || echo 0)"
chk "无卡跳过标记只写两处(放行臂/确认 no 落空分支)" "2" "$(printf '%s\n' "${txt}" | grep -cF 'save_state t_head_ppu_no_device "true"')"
chk "unknown 分支内的标记写入位于放行臂(失败臂不写)" "1" \
    "$([ -n "${_marker_line}" ] && [ -n "${_allow_line:-}" ] && [ "${_allow_line}" -lt "${_marker_line}" ] && [ "${_marker_line}" -lt "${_unknownexit_line}" ] && echo 1 || echo 0)"

echo "== ③ 显式选中节点探测失败计入 FAILED(CodeRabbit 2026-12-09 Major) =="
# 场景: T_HEAD_PPU_NODES=w1,w2, w1 准备成功(FOUND=1), w2 三次探测均 unknown ——
#   旧逻辑只计 UNKNOWN 即 continue, FOUND>0 使 FOUND==0 分支的 UNKNOWN 检查不执行,
#   模块报成功; w2 无标签/无 device plugin Pod, 16 模块靠 w1 的资源即可通过。
# 修复: unknown 分支内, 显式选中的节点额外计入 FAILED(最终 FAILED>0 → exit 1)。
_unk_line="$(printf '%s\n' "${txt}" | grep -nF 'UNKNOWN=$((UNKNOWN + 1))' | head -1 | cut -d: -f1)"
_cont_rel="$(printf '%s\n' "${txt}" | sed -n "${_unk_line},\$p" | grep -n '^[[:space:]]*continue$' | head -1 | cut -d: -f1)"
_slice="$(printf '%s\n' "${txt}" | sed -n "${_unk_line},$((_unk_line + _cont_rel - 1))p")"
chk_contains "unknown 分支内含显式选中告警" '在 T_HEAD_PPU_NODES 中显式指定但探测失败' "${MODULE}"
_slice_file="${TMP}/slice.txt"; printf '%s\n' "${_slice}" > "${_slice_file}"
chk_contains "告警落在 unknown 分支内(UNKNOWN→FAILED→continue)" '在 T_HEAD_PPU_NODES 中显式指定但探测失败' "${_slice_file}"
chk_contains "unknown 分支内计 FAILED" 'FAILED=$((FAILED + 1))' "${_slice_file}"
chk_contains "守卫要求 T_HEAD_PPU_NODES 非空(范围限定)" '[ -n "${T_HEAD_PPU_NODES:-}" ]' "${_slice_file}"
chk_contains "守卫要求节点被选中(双条件)" '[ "${_selected}" = "1" ]' "${_slice_file}"
chk_contains "最终失败信息带探测失败节点清单" '探测失败节点: ${UNKNOWN_HOSTS}' "${MODULE}"

echo "== ④ 自动发现语义保持 =="
# 自动发现(T_HEAD_PPU_NODES 空)的 unknown 候选仍只计 UNKNOWN —— FOUND==0 时统一
# fail-fast 且不写无卡标记; FOUND>0 时不因候选节点 SSH 抖动而中断。
chk_contains "FOUND==0 的 unknown fail-fast 保留" '探测失败: ${UNKNOWN} 个候选节点 SSH 3 次均 unknown' "${MODULE}"
chk_contains "unknown fail-fast 不写无卡标记的说明保留" '不写无卡标记, 防误跳 16/17' "${MODULE}"
# 显式指定的"确认 no"节点仍走设备检查计入 FAILED(原有语义不回退)
chk_contains "显式选中但确认无卡 → 继续尝试(设备检查兜底)" '但它在 T_HEAD_PPU_NODES 中, 继续尝试' "${MODULE}"

echo "== ⑤ done 记录失效: 模块进程可用的 state API(CodeRabbit 2026-12-09 Major) =="
# 模块进程只 source lib-common.sh —— module_get_state 是 lib-module 的调度器侧 API,
# 模块里调用 = command-not-found → 失效条件恒 false(硬件后装场景 16/17 永远被跳过)。
# clear_state 无视参数 rm 掉整个 STATE_FILE —— 失效必须用按键覆盖写(save_state <key> "")。
chk "模块内不调用调度器侧 module_get_state(仅注释提及不算)" "0" \
    "$(printf '%s\n' "${txt}" | grep -cE '^[[:space:]]*module_get_state' || true)"
chk "模块内不调用 clear_state(会 rm 整个状态文件)" "0" \
    "$(printf '%s\n' "${txt}" | grep -cE '^[[:space:]]*clear_state' || true)"
_inv_line="$(printf '%s\n' "${txt}" | grep -nF 'get_state t_head_ppu' | head -1 | cut -d: -f1)"
_inv_w1="$(printf '%s\n' "${txt}" | grep -nF 'save_state t_head_ppu ""' | head -1 | cut -d: -f1)"
_inv_w2="$(printf '%s\n' "${txt}" | grep -nF 'save_state t_head_ppu_exporter ""' | head -1 | cut -d: -f1)"
chk "两个键都用 get_state 检查" "1" \
    "$([ -n "${_inv_line}" ] && [ -n "${_inv_w2}" ] && printf '%s\n' "${txt}" | grep -cF 'get_state t_head_ppu_exporter' | grep -qE '^[1-9]' && echo 1 || echo 0)"
chk "失效为按键覆盖写(save_state <key> \"\")且在检查之后" "1" \
    "$([ -n "${_inv_w1}" ] && [ -n "${_inv_w2}" ] && [ "${_inv_w1}" -gt "${_inv_line}" ] && echo 1 || echo 0)"
chk_contains "失效有显式 ok 说明" '已失效 t_head_ppu/t_head_ppu_exporter 的完成记录' "${MODULE}"

echo "== ⑥ ALLOW_NO_DEVICE 逃生口: unknown 放行(CodeRabbit 2026-12-09 Major) =="
# 自动发现 + 候选探测失败 + T_HEAD_PPU_ALLOW_NO_DEVICE=true: 旧行为无条件 exit 1
# (开关只出现在文案里, 代码从未消费) → 部署被卡死, 与报错文案自相矛盾。
# 修复: 放行分支先于失败判定 —— flag=true 按"确认无卡"同款收尾(写无卡标记, 16/17 跳过);
# flag=false 维持 fail-fast; 显式 T_HEAD_PPU_NODES 的 fail-fast 不受逃生口影响。
chk "放行分支存在于 unknown 检查之内且先于失败退出" "1" \
    "$([ -n "${_allow_line}" ] && [ -n "${_unkchk_line}" ] && [ "${_allow_line}" -gt "${_unkchk_line}" ] && [ "${_allow_line}" -lt "${_unknownexit_line}" ] && echo 1 || echo 0)"
chk_contains "放行分支写无卡标记并成功退出" 'T_HEAD_PPU_ALLOW_NO_DEVICE=true → 放行' "${MODULE}"
chk_contains "flag=false 的 fail-fast 文案保留" '不写无卡标记, 防误跳 16/17' "${MODULE}"
chk_contains "显式 T_HEAD_PPU_NODES fail-fast 仍在逃生口之前" '显式 T_HEAD_PPU_NODES 已指定但全部节点未探测到 PPU 卡' "${MODULE}"

echo "== ⑦ board-type 标签自动检测(2026-12-10 用户口径) =="
# T_HEAD_PPU_BOARD_TYPE 参数移除: 模块从 ppu-smi -L 提取板卡型号(如 ZW-M890P)自动打标;
# 检测不到(ppu-smi 缺失/-L 失败)只 vlog 不失败 —— fallback 选择标签才是 DS 调度必要条件。
chk_contains "_ppu_board_type 检测函数存在" '_ppu_board_type() {' "${MODULE}"
chk "旧 BOARD_TYPE 读取已移除" "0" "$(printf '%s\n' "${txt}" | grep -cF 'BOARD_TYPE="${T_HEAD_PPU_BOARD_TYPE' || true)"
chk_contains "board-type 打标走自动检测值" 'board-type=${_board_type}' "${MODULE}"
_board_line="$(printf '%s\n' "${txt}" | grep -nF '_board_type="$(_ppu_board_type' | head -1 | cut -d: -f1)"
_fallback_line="$(printf '%s\n' "${txt}" | grep -nF '${NODE_LABEL}=true' | grep -v '^\s*#' | head -1 | cut -d: -f1)"
chk "检测在 fallback 标签打标之后(同循环尾部)" "1" \
    "$([ -n "${_board_line}" ] && [ -n "${_fallback_line}" ] && [ "${_board_line}" -gt "${_fallback_line}" ] && echo 1 || echo 0)"
chk_contains "检测失败不失败(仅 vlog 跳过)" '跳过 board-type 标签' "${MODULE}"
chk_contains "远端 ppu-smi 不可达容错(|| true)" 'exit 0' "${MODULE}"

[ "${fail}" = "0" ] && echo "✅ test-t-head-ppu-runtime: 全部通过" || { echo "❌ 有失败项"; exit 1; }
