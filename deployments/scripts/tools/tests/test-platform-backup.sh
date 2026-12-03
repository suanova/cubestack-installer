#!/bin/bash
# test-platform-backup.sh — 备份清单/校验逻辑(无集群)
set -uo pipefail
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../../.." && pwd)"
TOOL="${REPO_ROOT}/deployments/scripts/tools/k8s/platform-backup.sh"
[ -f "${TOOL}" ] || { echo "找不到被测工具: ${TOOL}"; exit 1; }
TMP="$(mktemp -d)"; trap 'rm -rf "${TMP}"' EXIT
fail=0
chk() { if [ "$2" = "$3" ]; then echo "  ok  $1"; else echo "  FAIL $1: 期望[$2] 实际[$3]"; fail=1; fi; }

sed -n '/^backup_file_digest() {/,/^}/p' "${TOOL}" > "${TMP}/fn.sh"
sed -n '/^backup_verify_manifest() {/,/^}/p' "${TOOL}" >> "${TMP}/fn.sh"
sed -n '/^pg_conn_from_cluster() {/,/^}/p' "${TOOL}" >> "${TMP}/fn.sh"
sed -n '/^redis_bgsave_done() {/,/^}/p' "${TOOL}" >> "${TMP}/fn.sh"
cat > "${TMP}/stub.sh" <<'EOS'
err() { echo "ERR $*" >&2; }
warn() { echo "WARN $*" >&2; }
EOS
run() { bash -c 'source "$1"; source "$2"; shift 2; "$@"' _ "${TMP}/stub.sh" "${TMP}/fn.sh" "$@"; }

# <dir> <sha> <size>: 写一份满足必填元数据/清单结构的最小 meta.json
meta_ok() {
    cat > "$1/meta.json" <<JSON
{"createdAt":"2026-12-03T00:00:00Z","fromVersion":"2.1.0","toVersion":"2.2.0","namespace":"cubestack-system","release":"cubestack-operator","operatorChart":"cubestack-operator-2.1.0","files":[{"path":"a.txt","sha256":"$2","size":$3}]}
JSON
}

echo "== ① digest =="
printf 'hello\n' > "${TMP}/a.txt"
SHA="$(sha256sum "${TMP}/a.txt" | cut -d' ' -f1)"
chk "sha256" "${SHA}" "$(run backup_file_digest "${TMP}/a.txt")"

echo "== ② 清单校验 =="
mkdir -p "${TMP}/b"
cp "${TMP}/a.txt" "${TMP}/b/a.txt"
meta_ok "${TMP}/b" "${SHA}" 6
run backup_verify_manifest "${TMP}/b" >/dev/null 2>&1
chk "完整清单 rc=0" "0" "$?"
printf 'tampered\n' > "${TMP}/b/a.txt"
run backup_verify_manifest "${TMP}/b" >/dev/null 2>&1
chk "篡改清单 rc=1" "1" "$?"

mkdir -p "${TMP}/m-empty-meta"; echo '{}' > "${TMP}/m-empty-meta/meta.json"
run backup_verify_manifest "${TMP}/m-empty-meta" >/dev/null 2>&1
chk "空 meta rc=1" "1" "$?"
mkdir -p "${TMP}/m-empty-files"; echo '{"files":[]}' > "${TMP}/m-empty-files/meta.json"
run backup_verify_manifest "${TMP}/m-empty-files" >/dev/null 2>&1
chk "files=[] rc=1" "1" "$?"

mkdir -p "${TMP}/m-missing-key"
cp "${TMP}/a.txt" "${TMP}/m-missing-key/a.txt"
cat > "${TMP}/m-missing-key/meta.json" <<JSON
{"fromVersion":"2.1.0","toVersion":"2.2.0","namespace":"cubestack-system","release":"cubestack-operator","operatorChart":"cubestack-operator-2.1.0","files":[{"path":"a.txt","sha256":"${SHA}","size":6}]}
JSON
run backup_verify_manifest "${TMP}/m-missing-key" >/dev/null 2>&1
chk "缺必需字段 rc=1" "1" "$?"

mkdir -p "${TMP}/m-unlisted"
cp "${TMP}/a.txt" "${TMP}/m-unlisted/a.txt"
meta_ok "${TMP}/m-unlisted" "${SHA}" 6
printf 'extra\n' > "${TMP}/m-unlisted/extra.txt"
run backup_verify_manifest "${TMP}/m-unlisted" >/dev/null 2>&1
chk "未登记文件 rc=1" "1" "$?"

echo "== ③ pg_conn_from_cluster =="
PG_EXPLICIT='{"items":[{"metadata":{"name":"pg"},"spec":{"bootstrap":{"initdb":{"database":"mydb","owner":"myowner"}}},"status":{"currentPrimary":"pg-1"}}]}'
chk "显式 db/owner" "$(printf 'pg-1\tmydb\tmyowner')" \
    "$(printf '%s' "${PG_EXPLICIT}" | run pg_conn_from_cluster)"
PG_DEFAULT='{"items":[{"metadata":{"name":"pg"},"status":{"currentPrimary":"pg-1"}}]}'
chk "缺省 initdb → app/app" "$(printf 'pg-1\tapp\tapp')" \
    "$(printf '%s' "${PG_DEFAULT}" | run pg_conn_from_cluster)"
PG_NOPOD='{"items":[{"metadata":{"name":"pg"},"status":{}}]}'
chk "无 currentPrimary → 空 pod" "$(printf '\tapp\tapp')" \
    "$(printf '%s' "${PG_NOPOD}" | run pg_conn_from_cluster)"
PG_EMPTY='{"items":[]}'
chk "空列表 → 无输出" "" \
    "$(printf '%s' "${PG_EMPTY}" | run pg_conn_from_cluster)"

echo "== ④ redis_bgsave_done =="
run redis_bgsave_done $'# Persistence\r\nrdb_bgsave_in_progress:0\r\nrdb_last_bgsave_status:ok\r\n'
chk "完成 rc=0" "0" "$?"
run redis_bgsave_done $'rdb_bgsave_in_progress:1\r\nrdb_last_bgsave_status:ok\r\n'
chk "进行中 rc=1" "1" "$?"
run redis_bgsave_done $'rdb_bgsave_in_progress:0\r\nrdb_last_bgsave_status:err\r\n'
chk "保存失败 rc=1" "1" "$?"
run redis_bgsave_done ""
chk "空 INFO rc=1" "1" "$?"

echo "== ⑤ READY 必须最后写 =="
mkdir -p "${TMP}/c"
run backup_mark_ready "${TMP}/c"
chk "READY 存在" "1" "$([ -f "${TMP}/c/READY" ] && echo 1 || echo 0)"
run backup_clear_ready "${TMP}/c"
chk "READY 可清除" "0" "$([ -f "${TMP}/c/READY" ] && echo 1 || echo 0)"

echo "== ⑥ CLI 参数/失败不留 READY =="
bash "${TOOL}" create --backup-dir >/dev/null 2>&1
chk "缺 --backup-dir 值 rc=5" "5" "$?"
bash "${TOOL}" create --backup-dir / >/dev/null 2>&1
chk "拒绝 / rc=5" "5" "$?"
mkdir -p "${TMP}/stale"; : > "${TMP}/stale/READY"
bash "${TOOL}" create --backup-dir "${TMP}/stale" --bogus >/dev/null 2>&1
chk "参数错误 rc=5" "5" "$?"
chk "参数错误后无 READY" "0" "$([ -f "${TMP}/stale/READY" ] && echo 1 || echo 0)"

exit "${fail}"
