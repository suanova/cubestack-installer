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

exit "${fail}"
