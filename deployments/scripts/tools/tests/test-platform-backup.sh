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
cat > "${TMP}/stub.sh" <<'EOS'
err() { echo "ERR $*" >&2; }
warn() { echo "WARN $*" >&2; }
EOS
run() { bash -c 'source "$1"; source "$2"; shift 2; "$@"' _ "${TMP}/stub.sh" "${TMP}/fn.sh" "$@"; }

echo "== ① digest =="
printf 'hello\n' > "${TMP}/a.txt"
chk "sha256" "$(sha256sum "${TMP}/a.txt" | cut -d' ' -f1)" "$(run backup_file_digest "${TMP}/a.txt")"

echo "== ② 清单校验 =="
mkdir -p "${TMP}/b"
cp "${TMP}/a.txt" "${TMP}/b/a.txt"
cat > "${TMP}/b/meta.json" <<JSON
{"files":[{"path":"a.txt","sha256":"$(sha256sum "${TMP}/a.txt" | cut -d' ' -f1)","size":6}]}
JSON
run backup_verify_manifest "${TMP}/b" >/dev/null 2>&1
chk "完整清单 rc=0" "0" "$?"
printf 'tampered\n' > "${TMP}/b/a.txt"
run backup_verify_manifest "${TMP}/b" >/dev/null 2>&1
chk "篡改清单 rc=1" "1" "$?"

echo "== ③ READY 必须最后写 =="
mkdir -p "${TMP}/c"
run backup_mark_ready "${TMP}/c"
chk "READY 存在" "1" "$([ -f "${TMP}/c/READY" ] && echo 1 || echo 0)"
run backup_clear_ready "${TMP}/c"
chk "READY 可清除" "0" "$([ -f "${TMP}/c/READY" ] && echo 1 || echo 0)"

exit "${fail}"
