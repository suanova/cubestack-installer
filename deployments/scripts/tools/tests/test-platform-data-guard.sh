#!/bin/bash
# test-platform-data-guard.sh — --fresh 数据闸
set -uo pipefail
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../../.." && pwd)"
TMP="$(mktemp -d)"; trap 'rm -rf "${TMP}"' EXIT
fail=0
chk() { if [ "$2" = "$3" ]; then echo "  ok  $1"; else echo "  FAIL $1: 期望[$2] 实际[$3]"; fail=1; fi; }
chk_contains() { if [[ "$3" == *"$2"* ]]; then echo "  ok  $1"; else echo "  FAIL $1: 未包含 [$2]"; fail=1; fi; }

cat > "${TMP}/pvc.json" <<'JSON'
{"items":[
 {"metadata":{"namespace":"cubestack-system","name":"cuberouter-postgres-1","labels":{}}},
 {"metadata":{"namespace":"kube-system","name":"registry-pvc","labels":{}}}
]}
JSON

run() {
    bash -c '
      source "$1" >/dev/null 2>&1
      PLATFORM_DATA_PVC_JSON="$2" \
      platform_data_guard "$3"
    ' _ "${REPO_ROOT}/deployments/scripts/lib-common.sh" "${TMP}/pvc.json" "$1" 2>&1
}

echo "== ① 检测到数据 PVC + 未确认 → 拒绝 =="
out="$(run 0)"; rc=$?
chk "rc=3" "3" "${rc}"
chk_contains "提示升级入口" "--upgrade-operator" "${out}"
chk_contains "提示显式销毁" "--destroy-platform-data" "${out}"

echo "== ② 显式确认 → 放行 =="
run 1 >/dev/null 2>&1; chk "rc=0" "0" "$?"

echo "== ③ 无数据 PVC → 放行 =="
printf '{"items":[]}' > "${TMP}/empty.json"
bash -c '
  source "$1" >/dev/null 2>&1
  PLATFORM_DATA_PVC_JSON="$2" platform_data_guard 0
' _ "${REPO_ROOT}/deployments/scripts/lib-common.sh" "${TMP}/empty.json" >/dev/null 2>&1
chk "rc=0" "0" "$?"

exit "${fail}"
