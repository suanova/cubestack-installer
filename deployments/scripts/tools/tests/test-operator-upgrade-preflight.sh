#!/bin/bash
# test-operator-upgrade-preflight.sh — 预检纯函数(无集群)
set -uo pipefail
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../../.." && pwd)"
TOOL="${REPO_ROOT}/deployments/scripts/tools/k8s/operator-upgrade-preflight.sh"
[ -f "${TOOL}" ] || { echo "找不到被测工具: ${TOOL}"; exit 1; }
TMP="$(mktemp -d)"; trap 'rm -rf "${TMP}"' EXIT
fail=0
chk() { if [ "$2" = "$3" ]; then echo "  ok  $1"; else echo "  FAIL $1: 期望[$2] 实际[$3]"; fail=1; fi; }
chk_contains() { if [[ "$3" == *"$2"* ]]; then echo "  ok  $1"; else echo "  FAIL $1: 未包含 [$2]"; fail=1; fi; }

# 抽取纯函数, 不执行主流程
sed -n '/^image_major() {/,/^}/p' "${TOOL}" > "${TMP}/fn.sh"
sed -n '/^db_major_blockers() {/,/^}/p' "${TOOL}" >> "${TMP}/fn.sh"
sed -n '/^storage_change_blockers() {/,/^}/p' "${TOOL}" >> "${TMP}/fn.sh"
sed -n '/^backup_err() {/,/^}/p' "${TOOL}" >> "${TMP}/fn.sh"
sed -n '/^csc_storage_fields() {/,/^}/p' "${TOOL}" >> "${TMP}/fn.sh"
sed -n '/^csc_cuberouter_enabled() {/,/^}/p' "${TOOL}" >> "${TMP}/fn.sh"
sed -n '/^db_cr_rows() {/,/^}/p' "${TOOL}" >> "${TMP}/fn.sh"
sed -n '/^select_operator_chart() {/,/^}/p' "${TOOL}" >> "${TMP}/fn.sh"
sed -n '/^select_cuberouter_chart() {/,/^}/p' "${TOOL}" >> "${TMP}/fn.sh"
sed -n '/^cuberouter_storage_fields() {/,/^}/p' "${TOOL}" >> "${TMP}/fn.sh"
sed -n '/^require_upgrade_contract() {/,/^}/p' "${TOOL}" >> "${TMP}/fn.sh"
cat > "${TMP}/stub.sh" <<'EOS'
err() { echo "ERR $*" >&2; }
warn() { echo "WARN $*" >&2; }
EOS
run() { bash -c 'source "$1"; source "$2"; shift 2; "$@"' _ "${TMP}/stub.sh" "${TMP}/fn.sh" "$@"; }

chk "PG major" "16" "$(run image_major ghcr.io/cloudnative-pg/postgresql:16.15-system-trixie)"
chk "Redis major" "7" "$(run image_major quay.io/opstree/redis:v7.4.11)"
chk "tag only" "16" "$(run image_major 16.15-system-trixie)"
run image_major repo-without-tag >/dev/null 2>&1
chk "no tag rc=1" "1" "$?"

echo "== C5a: image_major ref/tag 判别(IP:port registry) =="
chk "IP:port tagged" "17" "$(run image_major 10.66.3.212:5000/cubestack/postgresql:17.2)"
chk "IP:port tagged + digest" "17" "$(run image_major 10.66.3.212:5000/cubestack/postgresql:17.2@sha256:cafe)"
run image_major 10.66.3.212:5000/cubestack/postgresql >/dev/null 2>&1
chk "IP registry tagless rc=1" "1" "$?"
run image_major 10.66.3.212:5000/cubestack/postgresql@sha256:cafe >/dev/null 2>&1
chk "IP registry tagless + digest rc=1" "1" "$?"
out="$(run db_major_blockers '10.66.3.212:5000/cubestack/postgresql:16.15' '16.15' 'redis:v7.4.11' 'v7.4.11' false 2>&1)"; rc=$?
chk "混合全 ref vs 裸 tag 同 major rc=0" "0" "${rc}"

out="$(run db_major_blockers 'postgresql:16.15' '16.15' 'redis:v7.4.11' 'v7.4.11' false)"; rc=$?
chk "major 不变 rc=0" "0" "${rc}"
out="$(run db_major_blockers 'postgresql:16.15' '17.0' 'redis:v7.4.11' 'v7.4.11' false 2>&1)"; rc=$?
chk "PG major 变化 rc=3" "3" "${rc}"
chk_contains "PG major 提示" "PostgreSQL 16->17" "${out}"
out="$(run db_major_blockers 'postgresql:16.15' '17.0' 'redis:v7.4.11' 'v8.0' false 2>&1)"; rc=$?
chk "Redis major 变化 rc=3" "3" "${rc}"
out="$(run db_major_blockers 'postgresql:16.15' '17.0' 'redis:v7.4.11' 'v8.0' true 2>&1)"; rc=$?
chk "显式允许 rc=0" "0" "${rc}"
chk_contains "显式允许提示" "ALLOW" "${out}"

out="$(run storage_change_blockers ceph-rbd-ephemeral ceph-rbd-durable 10Gi 10Gi ReadWriteOnce ReadWriteOnce false 2>&1)"; rc=$?
chk "SC 变化 rc=3" "3" "${rc}"
chk_contains "SC 变化提示" "storageClass" "${out}"
out="$(run storage_change_blockers ceph-rbd-ephemeral ceph-rbd-ephemeral 10Gi 5Gi ReadWriteOnce ReadWriteOnce false 2>&1)"; rc=$?
chk "缩容 rc=3" "3" "${rc}"
chk_contains "缩容提示" "size shrink" "${out}"
out="$(run storage_change_blockers ceph-rbd-ephemeral ceph-rbd-ephemeral 10Gi 20Gi ReadWriteOnce ReadWriteOnce false 2>&1)"; rc=$?
chk "扩容 rc=0" "0" "${rc}"
out="$(run storage_change_blockers ceph-rbd-ephemeral ceph-rbd-durable 10Gi 10Gi ReadWriteOnce ReadWriteOnce true 2>&1)"; rc=$?
chk "显式接受存储变更 rc=0" "0" "${rc}"

echo "== 备份能力/ CSC 存储字段 =="
run backup_err "备份能力不足" >/dev/null 2>&1; rc=$?
chk "backup_err rc=4" "4" "${rc}"
_csc='{"items":[{"spec":{"components":{"cuberouter":{"values":{"postgresql":{"storageClassName":"ceph-rbd-durable","storage":"10Gi"},"redis":{"persistence":{"storageClassName":"ceph-rbd-durable","size":"5Gi"}}}}}}}]}'
chk "csc storage fields" "ceph-rbd-durable|10Gi|ceph-rbd-durable|5Gi" \
  "$(printf '%s' "${_csc}" | run csc_storage_fields)"
chk "csc storage fields {}" "" "$(printf '%s' '{}' | run csc_storage_fields)"
chk "csc storage fields items[]" "" "$(printf '%s' '{"items":[]}' | run csc_storage_fields)"

echo "== C5b: cuberouter enabled 探测 =="
chk "enabled=true" "true" \
  "$(printf '%s' '{"items":[{"spec":{"components":{"cuberouter":{"enabled":true}}}}]}' | run csc_cuberouter_enabled)"
chk "enabled=false" "false" \
  "$(printf '%s' '{"items":[{"spec":{"components":{"cuberouter":{"enabled":false}}}}]}' | run csc_cuberouter_enabled)"
chk "enabled=\"false\"" "false" \
  "$(printf '%s' '{"items":[{"spec":{"components":{"cuberouter":{"enabled":"false"}}}}]}' | run csc_cuberouter_enabled)"
chk "enabled 缺省 true" "true" \
  "$(printf '%s' '{"items":[{"spec":{"components":{}}}]}' | run csc_cuberouter_enabled)"
chk "CSC 不可读缺省 true" "true" "$(printf '%s' 'not json' | run csc_cuberouter_enabled)"

echo "== C5b: DB CR 必须 -A 全量评估(CR 在 NS 之外) =="
cat > "${TMP}/pg-crs.json" <<'JSON'
{"items":[
 {"metadata":{"namespace":"cuberouter","name":"cuberouter-postgres"},
  "spec":{"imageName":"10.66.3.212:5000/cubestack/postgresql:16.15"}},
 {"metadata":{"namespace":"other-ns","name":"extra-pg"},
  "spec":{"imageName":"10.66.3.212:5000/cubestack/postgresql:17.2"}}
]}
JSON
out="$(run db_cr_rows pg 'CNPG Cluster' true < "${TMP}/pg-crs.json")"; rc=$?
chk "跨命名空间 CR 提取 rc=0" "0" "${rc}"
chk "跨命名空间 CR 全量提取" \
  $'10.66.3.212:5000/cubestack/postgresql:16.15\n10.66.3.212:5000/cubestack/postgresql:17.2' "${out}"
cat > "${TMP}/redis-crs.json" <<'JSON'
{"items":[{"metadata":{"namespace":"cuberouter","name":"cuberouter-redis"},
           "spec":{"kubernetesConfig":{"image":"10.66.3.212:5000/cubestack/redis:7.4.11"}}}]}
JSON
chk "Redis CR 跨命名空间提取" "10.66.3.212:5000/cubestack/redis:7.4.11" \
  "$(run db_cr_rows redis 'RedisReplication' true < "${TMP}/redis-crs.json")"

_pg_multi=$'10.66.3.212:5000/cubestack/postgresql:16.15\n10.66.3.212:5000/cubestack/postgresql:17.2'
out="$(run db_major_blockers "${_pg_multi}" '16.15' '' 'v7.4.11' false 2>&1)"; rc=$?
chk "多 CR 任一 major 变化 rc=3" "3" "${rc}"
chk_contains "多 CR major 变化提示" "PostgreSQL 17->16" "${out}"
out="$(run db_major_blockers "${_pg_multi}" '17.2' '' 'v7.4.11' false 2>&1)"; rc=$?
chk_contains "多 CR 中 16 也参与比较" "PostgreSQL 16->17" "${out}"
chk "多 CR 目标 17 时 16 也阻断" "3" "${rc}"

echo "== C5b: DB 门禁失败关闭 =="
out="$(printf '%s' '{"items":[]}' | run db_cr_rows pg 'CNPG Cluster' true 2>&1)"; rc=$?
chk "enabled + CRD 存在但无 CR rc=5" "5" "${rc}"
chk_contains "enabled + 无 CR 提示" "未找到任何 CR" "${out}"
out="$(printf '%s' '{"items":[]}' | run db_cr_rows pg 'CNPG Cluster' false 2>&1)"; rc=$?
chk "cuberouter 未启用 + 无 CR rc=0" "0" "${rc}"
out="$(printf '%s' '{"items":[{"metadata":{"namespace":"cuberouter","name":"pg"},"spec":{}}]}' \
  | run db_cr_rows pg 'CNPG Cluster' true 2>&1)"; rc=$?
chk "CR 镜像为空 rc=5" "5" "${rc}"
chk_contains "CR 镜像为空提示" "镜像为空" "${out}"
cat > "${TMP}/pg-mixed-empty.json" <<'JSON'
{"items":[
 {"metadata":{"namespace":"cuberouter","name":"pg-ok"},"spec":{"imageName":"postgresql:16.15"}},
 {"metadata":{"namespace":"other-ns","name":"pg-empty"},"spec":{}}
]}
JSON
out="$(run db_cr_rows pg 'CNPG Cluster' true < "${TMP}/pg-mixed-empty.json" 2>&1)"; rc=$?
chk "后续 CR 镜像为空也失败关闭 rc=5" "5" "${rc}"
chk_contains "后续 CR 镜像为空提示" "other-ns/pg-empty" "${out}"
printf '%s' 'not json' | run db_cr_rows pg 'CNPG Cluster' true >/dev/null 2>&1; rc=$?
chk "CR 列表 JSON 非法 rc=5" "5" "${rc}"
out="$(run db_major_blockers 'postgresql:latest' '16.15' '' 'v7.4.11' false 2>&1)"; rc=$?
chk "CR 镜像不可解析 rc=5" "5" "${rc}"
chk_contains "CR 镜像不可解析提示" "无法解析 major" "${out}"
out="$(run db_major_blockers 'postgresql:latest' '16.15' '' 'v7.4.11' true 2>&1)"; rc=$?
chk "不可解析 + --allow-db-major 仍 rc=5" "5" "${rc}"

echo "== C1: operator chart 确定性选择 =="
mkdir -p "${TMP}/charts" "${TMP}/charts-zero" "${TMP}/charts-multi"
printf 'portal' > "${TMP}/charts/cubestack-portal-chart.tgz"
printf 'operator' > "${TMP}/charts/cubestack-operator-chart-2.1.0.tgz"
printf 'router' > "${TMP}/charts/cuberouter-chart-2.1.0.tgz"
chk "选中 operator chart(忽略 portal)" "${TMP}/charts/cubestack-operator-chart-2.1.0.tgz" \
  "$(run select_operator_chart "${TMP}/charts")"
printf 'portal' > "${TMP}/charts-zero/cubestack-portal-chart.tgz"
out="$(run select_operator_chart "${TMP}/charts-zero" 2>&1)"; rc=$?
chk "零匹配 rc=2" "2" "${rc}"
chk_contains "零匹配提示" "无法确定" "${out}"
printf 'operator-a' > "${TMP}/charts-multi/cubestack-operator-chart-a.tgz"
printf 'operator-b' > "${TMP}/charts-multi/cubestack-operator-chart-b.tgz"
out="$(run select_operator_chart "${TMP}/charts-multi" 2>&1)"; rc=$?
chk "多匹配 rc=2" "2" "${rc}"
chk_contains "多匹配提示" "需要恰好 1 个" "${out}"
chk "名称覆盖(精确文件名)" "${TMP}/charts-multi/cubestack-operator-chart-b.tgz" \
  "$( export CUBESTACK_OPERATOR_CHART_NAME='cubestack-operator-chart-b.tgz'; run select_operator_chart "${TMP}/charts-multi" )"
chk "名称覆盖(免 .tgz 后缀)" "${TMP}/charts-multi/cubestack-operator-chart-a.tgz" \
  "$( export CUBESTACK_OPERATOR_CHART_NAME='cubestack-operator-chart-a'; run select_operator_chart "${TMP}/charts-multi" )"

echo "== C2: cuberouter chart 选择与目标存储提取 =="
chk "选中 cuberouter chart" "${TMP}/charts/cuberouter-chart-2.1.0.tgz" \
  "$(run select_cuberouter_chart "${TMP}/charts")"
out="$(run select_cuberouter_chart "${TMP}/charts-zero" 2>&1)"; rc=$?
chk "cuberouter 零匹配 rc=3" "3" "${rc}"
chk_contains "cuberouter 零匹配提示" "无法校验目标存储" "${out}"
printf 'router-a' > "${TMP}/charts-multi/cuberouter-chart-a.tgz"
printf 'router-b' > "${TMP}/charts-multi/cuberouter-chart-b.tgz"
out="$(run select_cuberouter_chart "${TMP}/charts-multi" 2>&1)"; rc=$?
chk "cuberouter 多匹配 rc=3" "3" "${rc}"
chk "cuberouter 名称覆盖" "${TMP}/charts-multi/cuberouter-chart-b.tgz" \
  "$( export CUBESTACK_CUROUTER_CHART_NAME='cuberouter-chart-b.tgz'; run select_cuberouter_chart "${TMP}/charts-multi" )"
cat > "${TMP}/cuberouter-values.yaml" <<'YAML'
postgresql:
  storageClassName: ceph-rbd-durable
  storage: 10Gi
redis:
  persistence:
    storageClassName: ceph-rbd-durable
    size: 5Gi
YAML
chk "提取 cuberouter 目标存储" "ceph-rbd-durable|10Gi|ceph-rbd-durable|5Gi" \
  "$(run cuberouter_storage_fields "${TMP}/cuberouter-values.yaml")"
: > "${TMP}/empty-values.yaml"
chk "空 values → 空字段" "|||" "$(run cuberouter_storage_fields "${TMP}/empty-values.yaml")"

echo "== I2: 缩容始终阻断 / accessModes 参与比较 =="
out="$(run storage_change_blockers ceph-rbd-durable ceph-rbd-durable 10Gi 5Gi ReadWriteOnce ReadWriteOnce true 2>&1)"; rc=$?
chk "缩容 + accept 仍 rc=3" "3" "${rc}"
chk_contains "缩容不可放开提示" "缩容不可放开" "${out}"
out="$(run storage_change_blockers ceph-rbd-durable ceph-rbd-durable 10Gi 10Gi ReadWriteOnce ReadWriteMany false 2>&1)"; rc=$?
chk "accessModes 变化 rc=3" "3" "${rc}"
chk_contains "accessModes 变化提示" "accessModes" "${out}"
out="$(run storage_change_blockers ceph-rbd-durable ceph-rbd-durable 10Gi 10Gi ReadWriteOnce ReadWriteMany true 2>&1)"; rc=$?
chk "accessModes 变化 + accept rc=0" "0" "${rc}"
chk_contains "accessModes 显式接受提示" "ALLOW" "${out}"
out="$(run storage_change_blockers ceph-rbd-durable ceph-rbd-durable 10Gi 10Gi "" ReadWriteOnce false 2>&1)"; rc=$?
chk "live accessModes 未知不误报" "0" "${rc}"

echo "== I4: release 版本树 upgrade-contract 握手 =="
mkdir -p "${TMP}/mod-ok" "${TMP}/mod-bad" "${TMP}/mod-missing"
printf 'version=1\n' > "${TMP}/mod-ok/upgrade-contract"
printf 'version=2\n' > "${TMP}/mod-bad/upgrade-contract"
run require_upgrade_contract "${TMP}/mod-ok" >/dev/null 2>&1
chk "version=1 rc=0" "0" "$?"
out="$(run require_upgrade_contract "${TMP}/mod-missing" 2>&1)"; rc=$?
chk "契约缺失 rc=2" "2" "${rc}"
chk_contains "契约缺失提示" "目标版本树未实现 Phase 1 upgrade 契约" "${out}"
out="$(run require_upgrade_contract "${TMP}/mod-bad" 2>&1)"; rc=$?
chk "契约版本不匹配 rc=2" "2" "${rc}"
chk_contains "契约版本提示" "version=1" "${out}"

echo "== 工具目录不被 lib-common 的 SCRIPT_DIR 覆盖 =="
grep -q 'TOOL_DIR=.*BASH_SOURCE' "${TOOL}" \
    && echo "  ok  TOOL_DIR 独立定义" || { echo "  FAIL 缺 TOOL_DIR"; fail=1; }
grep -q '"${TOOL_DIR}/platform-data-pvcs.py"' "${TOOL}" \
    && echo "  ok  分类器用 TOOL_DIR 定位" || { echo "  FAIL 分类器仍用 SCRIPT_DIR"; fail=1; }

exit "${fail}"
