#!/bin/bash
# test-platform-data-pvcs.sh — 数据 PVC 分类器
set -uo pipefail
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../../.." && pwd)"
PY="${REPO_ROOT}/deployments/scripts/tools/k8s/platform-data-pvcs.py"
TMP="$(mktemp -d)"; trap 'rm -rf "${TMP}"' EXIT
fail=0
chk() { if [ "$2" = "$3" ]; then echo "  ok  $1"; else echo "  FAIL $1: 期望[$2] 实际[$3]"; fail=1; fi; }

cat > "${TMP}/pvc.json" <<'JSON'
{"items":[
 {"metadata":{"namespace":"cubestack-system","name":"cuberouter-postgres-1","labels":{}}},
 {"metadata":{"namespace":"cubestack-system","name":"cuberouter-redis-0","labels":{}}},
 {"metadata":{"namespace":"cubestack-system","name":"cubepilot-api-data","labels":{}}},
 {"metadata":{"namespace":"cubestack-system","name":"app-cache","labels":{"cubestack.io/data":"true"}},"spec":{"accessModes":["ReadWriteOnce"],"resources":{"requests":{"storage":"10Gi"}}},"status":{"phase":"Bound"}},
 {"metadata":{"namespace":"kube-system","name":"registry-pvc","labels":{"cubestack.io/data":"true"}}},
 {"metadata":{"namespace":"default","name":"scratch","labels":{}}}
]}
JSON

echo "== 数据 PVC =="
chk "data list" \
  "cubestack-system/cuberouter-postgres-1
cubestack-system/cuberouter-redis-0
cubestack-system/cubepilot-api-data
cubestack-system/app-cache" \
  "$(python3 "${PY}" --list-data < "${TMP}/pvc.json")"

echo "== 受保护 PVC(含 registry) =="
chk "protected list" \
  "cubestack-system/cuberouter-postgres-1
cubestack-system/cuberouter-redis-0
cubestack-system/cubepilot-api-data
cubestack-system/app-cache
kube-system/registry-pvc" \
  "$(python3 "${PY}" --list-protected < "${TMP}/pvc.json")"

echo "== JSON 明细(ns,name,sc,accessModes,size,phase) =="
chk "普通 PVC 不是数据" "" "$(python3 "${PY}" --list-data-json < "${TMP}/pvc.json" | grep scratch || true)"
chk "字段数" "6" "$(python3 "${PY}" --list-data-json < "${TMP}/pvc.json" | head -1 | awk -F'|' '{print NF}')"
chk "空 SC 明细" "cubestack-system|app-cache||ReadWriteOnce|10Gi|Bound" \
  "$(python3 "${PY}" --list-data-json < "${TMP}/pvc.json" | grep '^cubestack-system|app-cache|' || true)"

exit "${fail}"
