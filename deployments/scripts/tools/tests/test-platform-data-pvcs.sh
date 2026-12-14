#!/bin/bash
# test-platform-data-pvcs.sh — installer 通用数据 PVC 分类器
#
# installer 只按 label `cubestack.io/data=true` 分类; 组件名规则由 cubestack-release
# 的组件感知守卫维护, 不在 installer 硬编码。
set -uo pipefail
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../../.." && pwd)"
PY="${REPO_ROOT}/deployments/scripts/tools/k8s/platform-data-pvcs.py"
TMP="$(mktemp -d)"; trap 'rm -rf "${TMP}"' EXIT
fail=0
chk() { if [ "$2" = "$3" ]; then echo "  ok  $1"; else echo "  FAIL $1: 期望[$2] 实际[$3]"; fail=1; fi; }

cat > "${TMP}/pvc.json" <<'JSON'
{"items":[
 {"metadata":{"namespace":"cubestack-system","name":"legacy-db-1","labels":{}}},
 {"metadata":{"namespace":"cubestack-system","name":"legacy-cache-0","labels":{}}},
 {"metadata":{"namespace":"cubestack-system","name":"legacy-app-data","labels":{}}},
 {"metadata":{"namespace":"cubestack-system","name":"app-cache","labels":{"cubestack.io/data":"true"}},"spec":{"accessModes":["ReadWriteOnce"],"resources":{"requests":{"storage":"10Gi"}}},"status":{"phase":"Bound"}},
 {"metadata":{"namespace":"kube-system","name":"registry-pvc","labels":{"cubestack.io/data":"true"}}},
 {"metadata":{"namespace":"default","name":"scratch","labels":{}}}
]}
JSON

echo "== 数据 PVC 只认 label(组件名不再由 installer 推断) =="
chk "data list" \
  "cubestack-system/app-cache" \
  "$(python3 "${PY}" --list-data < "${TMP}/pvc.json")"

echo "== 受保护 PVC(=数据 + registry) =="
chk "protected list" \
  "cubestack-system/app-cache
kube-system/registry-pvc" \
  "$(python3 "${PY}" --list-protected < "${TMP}/pvc.json")"

echo "== registry-pvc 即使带数据标签也不算数据 =="
chk "registry 不在 data list" "" \
  "$(python3 "${PY}" --list-data < "${TMP}/pvc.json" | grep registry-pvc || true)"

echo "== JSON 明细(ns,name,sc,accessModes,size,phase) =="
chk "普通 PVC 不是数据" "" "$(python3 "${PY}" --list-data-json < "${TMP}/pvc.json" | grep scratch || true)"
chk "字段数" "6" "$(python3 "${PY}" --list-data-json < "${TMP}/pvc.json" | head -1 | awk -F'|' '{print NF}')"
chk "空 SC 明细" "cubestack-system|app-cache||ReadWriteOnce|10Gi|Bound" \
  "$(python3 "${PY}" --list-data-json < "${TMP}/pvc.json" | grep '^cubestack-system|app-cache|' || true)"

echo "== 非法输入 fail-closed =="
printf 'not-json\n' | python3 "${PY}" --list-data >/dev/null 2>&1
chk "非法 JSON rc=1" "1" "$?"

exit "${fail}"
