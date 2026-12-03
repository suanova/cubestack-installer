#!/bin/bash
# test-ceph-cleanup-protect.sh — ceph-cleanup 数据 PVC 保护
set -uo pipefail
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../../.." && pwd)"
TOOL="${REPO_ROOT}/deployments/scripts/tools/k8s/ceph-cleanup.sh"
# 被测函数用 SCRIPT_DIR 定位 platform-data-pvcs.py
export SCRIPT_DIR="${REPO_ROOT}/deployments/scripts/tools/k8s"
TMP="$(mktemp -d)"; trap 'rm -rf "${TMP}"' EXIT
fail=0
chk() { if [ "$2" = "$3" ]; then echo "  ok  $1"; else echo "  FAIL $1: 期望[$2] 实际[$3]"; fail=1; fi; }
chk_contains() { if [[ "$3" == *"$2"* ]]; then echo "  ok  $1"; else echo "  FAIL $1: 未包含 [$2]"; fail=1; fi; }

sed -n '/^_platform_data_guard_from_json() {/,/^}/p' "${TOOL}" > "${TMP}/fn.sh"
cat > "${TMP}/stub.sh" <<'EOS'
err() { echo "ERR $*" >&2; }
warn() { echo "WARN $*" >&2; }
say() { :; }
EOS
run() { bash -c 'source "$1"; source "$2"; shift 2; _platform_data_guard_from_json "$@"' _ "${TMP}/stub.sh" "${TMP}/fn.sh" "$@"; }

cat > "${TMP}/pvc.json" <<'JSON'
{"items":[{"metadata":{"namespace":"cubestack-system","name":"cuberouter-postgres-1","labels":{}}}]}
JSON
chk_contains "检测到数据 PVC 提示" "cuberouter-postgres-1" "$(run "${TMP}/pvc.json" 0 2>&1)"
run "${TMP}/pvc.json" 0 >/dev/null 2>&1; chk "未确认 rc=3" "3" "$?"
run "${TMP}/pvc.json" 1 >/dev/null 2>&1; chk "已确认 rc=0" "0" "$?"

exit "${fail}"
