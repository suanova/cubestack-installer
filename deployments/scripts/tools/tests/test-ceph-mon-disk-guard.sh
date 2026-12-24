#!/bin/bash
# ============================================================
# test-ceph-mon-disk-guard.sh — Ceph 根盘可用率预检 + mon_data_avail_warn 预调优回归
#
# 背景(2026-12-22 实机 10.66.3.91):
#   单节点 Rook-Ceph 部署卡在 [7/8] 等待 HEALTH_OK 900s:
#   ceph -s = HEALTH_WARN: MON_DISK_LOW mon a is low on available space (mon.a has 30% avail)
#   根因: mon 数据目录在根盘 /var/lib/rook, 根盘可用率 ~30% 触及 Ceph 默认
#   mon_data_avail_warn=30%; 旧预检只看绝对 GiB(20GiB)→放行, 旧预调优未下发阈值,
#   等待循环只打印 health=HEALTH_WARN 不打印具体告警, 超时分支只 warn 原因不明。
#
# 覆盖:
#   ① 纯函数: df(MB) → 可用 GiB/可用百分比; 有效 mon_data_avail_warn(单节点默认 20/多节点 30/显式)
#   ② 纯函数: 预检可用率阈值(有效 warn + 5; 显式 CEPH_NODE_MIN_FREE_PCT 覆盖; 非法值硬失败)
#   ③ 预检接线: 读取根盘可用百分比, 低于阈值时提前失败并给出清晰提示(MON_DISK_LOW/处置)
#   ④ CephCluster CR cephConfig + _CEPH_TUNED 预调优下发 mon_data_avail_warn
#   ⑤ HEALTH_WARN 等待状态行附带 ceph health detail 摘要
#   ⑥ 超时分支输出具体告警原因与处置命令
#
# 用法: bash deployments/scripts/tools/tests/test-ceph-mon-disk-guard.sh
# ============================================================
set -uo pipefail
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../../.." && pwd)"
MOD="${CEPH_MODULE:-${REPO_ROOT}/deployments/scripts/modules/03_addon/02_ceph.sh}"
DEFAULTS="${CEPH_DEFAULTS:-${REPO_ROOT}/deployments/config/cluster.defaults.conf}"
TMP="$(mktemp -d)"; trap 'rm -rf "${TMP}"' EXIT
fail=0
chk() { if [ "$2" = "$3" ]; then echo "  ok  $1"; else echo "  FAIL $1: 期望[$3] 实际[$2]"; fail=1; fi; }
chk_contains() { if grep -qF -- "$2" "$3" 2>/dev/null; then echo "  ok  $1"; else echo "  FAIL $1: [$3] 未包含 [$2]"; fail=1; fi; }
chk_absent() { if ! grep -qF -- "$2" "$3" 2>/dev/null; then echo "  ok  $1"; else echo "  FAIL $1: [$3] 不应包含 [$2]"; fail=1; fi; }

cat > "${TMP}/base.conf" <<'EOF'
NODES=("master,m1,10.0.0.1,root,-")
SSH_USER=root
KUBESPRAY_PROFILE=none
CEPH_MODE=internal
EOF

run_mod() {
    local code="$1"
    ( set +e +u
      export CUBESTACK_CEPH_ENGINE_ONLY=1
      export CLUSTER_CONF="${TMP}/base.conf"
      source "${REPO_ROOT}/deployments/scripts/lib-common.sh" >/dev/null 2>&1
      source "${MOD}" >/dev/null 2>&1
      eval "${code}"
    )
}
OUT=""; RC=0
run_out() {
    local code="$1"
    RC=0
    OUT="$(run_mod "${code}" 2>&1)" || RC=$?
}

echo "== ① 根盘可用 GiB/百分比解析 =="
run_out 'ceph_root_avail_parse 448066 135858'
chk "448066/135858 → 132.7GiB 30.3%" "${OUT}" "132.7 30.3"
run_out 'ceph_root_avail_parse 448066 135858'; chk "解析成功 rc=0" "${RC}" "0"
run_out 'ceph_root_avail_parse 0 0'; chk "total=0 拒绝" "${RC}" "2"
run_out 'ceph_root_avail_parse abc 100'; chk "非数字拒绝" "${RC}" "2"
run_out 'ceph_root_avail_parse 100 ""'; chk "空值拒绝" "${RC}" "2"

echo "== ② mon_data_avail_warn / 预检阈值有效值 =="
run_out 'ceph_mon_data_avail_warn_effective "" single'; chk "单节点默认 20" "${OUT}" "20"
run_out 'ceph_mon_data_avail_warn_effective "" multi'; chk "多节点默认 30" "${OUT}" "30"
run_out 'ceph_mon_data_avail_warn_effective "25" single'; chk "显式值优先" "${OUT}" "25"
run_out 'ceph_mon_data_avail_warn_effective "0" multi'; chk "显式 0 允许" "${OUT}" "0"
run_out 'ceph_mon_data_avail_warn_effective abc single'
chk "非法 mon 阈值 rc=1" "${RC}" "1"
case "${OUT}" in *CEPH_MON_DATA_AVAIL_WARN*) echo "  ok  非法 mon 阈值报错信息";; *) echo "  FAIL 缺少变量名提示: ${OUT}"; fail=1;; esac
run_out 'ceph_mon_data_avail_warn_effective 100 multi'; chk "mon 阈值 >99 拒绝" "${RC}" "1"
run_out 'ceph_node_min_free_pct_effective "" 20'; chk "单节点阈值 20+5=25" "${OUT}" "25"
run_out 'ceph_node_min_free_pct_effective "" 30'; chk "多节点阈值 30+5=35" "${OUT}" "35"
run_out 'ceph_node_min_free_pct_effective "40" 30'; chk "显式预检阈值优先" "${OUT}" "40"
run_out 'ceph_node_min_free_pct_effective "" 99'; chk "阈值上限 99" "${OUT}" "99"
run_out 'ceph_node_min_free_pct_effective 0 30'; chk "预检阈值 0 拒绝" "${RC}" "1"
run_out 'ceph_node_min_free_pct_effective abc 30'
chk "非法预检阈值 rc=1" "${RC}" "1"
case "${OUT}" in *CEPH_NODE_MIN_FREE_PCT*) echo "  ok  非法预检阈值报错信息";; *) echo "  FAIL 缺少变量名提示: ${OUT}"; fail=1;; esac
chk_contains "defaults 声明 CEPH_MON_DATA_AVAIL_WARN" 'CEPH_MON_DATA_AVAIL_WARN="${CEPH_MON_DATA_AVAIL_WARN:-}"' "${DEFAULTS}"
chk_contains "defaults 声明 CEPH_NODE_MIN_FREE_PCT" 'CEPH_NODE_MIN_FREE_PCT="${CEPH_NODE_MIN_FREE_PCT:-}"' "${DEFAULTS}"
chk_absent "defaults 不再声明 CEPH_NODE_MIN_FREE_GB" "CEPH_NODE_MIN_FREE_GB" "${DEFAULTS}"
chk_absent "模块不再使用 CEPH_NODE_MIN_FREE_GB" "CEPH_NODE_MIN_FREE_GB" "${MOD}"

echo "== ③ 预检接线: 根盘可用率检查 + 清晰提示 =="
chk_contains "读取根盘可用率的远端函数" '_ceph_node_root_avail()' "${MOD}"
chk_contains "预检读取可用率" '_ceph_node_root_avail' "${MOD}"
chk_contains "预检解析可用百分比" 'read -r _free _avail_pct' "${MOD}"
chk_contains "预检百分比阈值比较" '_avail_pct' "${MOD}"
chk_contains "预检使用有效阈值变量" '_CEPH_NODE_MIN_FREE_PCT_EFF' "${MOD}"
chk_contains "预检错误说明 MON_DISK_LOW 根因" 'MON_DISK_LOW' "${MOD}"
chk_contains "预检错误给出阈值覆盖变量" 'CEPH_NODE_MIN_FREE_PCT' "${MOD}"
chk_contains "预检错误给出 mon 阈值覆盖变量" 'CEPH_MON_DATA_AVAIL_WARN' "${MOD}"
chk_contains "预检失败提示先于 Ceph 部署" '不进入 Ceph 部署' "${MOD}"

echo "== ④ CR/预调优下发 mon_data_avail_warn =="
chk_contains "CR cephConfig 下发 mon_data_avail_warn" 'mon_data_avail_warn: \"${_CEPH_MON_AVAIL_WARN_EFF}\"' "${MOD}"
_cnt="$(grep -cF 'ceph config set global mon_data_avail_warn' "${MOD}" || true)"
if [ "${_cnt:-0}" -ge 2 ]; then echo "  ok  [7/8] 预调优 + 兜底分支均下发(${_cnt} 处)"; else echo "  FAIL 预调优/兜底下发不足: ${_cnt:-0}"; fail=1; fi
chk_contains "预调优使用有效阈值变量" '_CEPH_MON_AVAIL_WARN_EFF' "${MOD}"

echo "== ⑤ 等待循环 HEALTH_WARN 打印 health detail 摘要 =="
chk_contains "等待循环 HEALTH_WARN 分支" 'if [ "${_hl}" = "HEALTH_WARN" ]; then' "${MOD}"
chk_contains "等待循环取 health detail(带 timeout)" 'timeout 15 ceph health detail' "${MOD}"
chk_contains "状态行附带告警摘要" '告警: ${_warn_summary}' "${MOD}"
chk_contains "摘要过滤 WRN/ERR 行" "grep -E '^\\[(WRN|ERR)\\]'" "${MOD}"

echo "== ⑥ 超时分支输出具体告警与处置命令 =="
chk_contains "超时分支打印当前告警" '当前告警:' "${MOD}"
chk_contains "超时分支给出处置命令" 'ceph config set global mon_data_avail_warn 20' "${MOD}"
chk_contains "超时分支给出查看完整告警命令" '查看完整告警' "${MOD}"
chk_contains "超时分支按 MON_DISK_LOW 识别" 'MON_DISK_LOW' "${MOD}"

[ "${fail}" = "0" ] && echo "✅ test-ceph-mon-disk-guard: 全部通过" || { echo "❌ 有失败项"; exit 1; }
