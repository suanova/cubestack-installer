#!/bin/bash
# test-operator-upgrade-check.sh — --check-upgrade 只读检查(离线夹具)
#
# 覆盖: CURRENT / UPGRADE_AVAILABLE / BLOCKED(目标缺失/非法/更旧/契约缺失) /
#       NEEDS_CONFIRMATION(跨 line/当前未知/DB major) / ERROR(SSH 失败) /
#       JSON 输出与 --output 落盘; 当前版本只从 CSC releaseRef + ConfigMap 读取。
set -uo pipefail
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../../.." && pwd)"
TOOL="${REPO_ROOT}/deployments/scripts/tools/k8s/operator-upgrade-check.sh"
PY="${REPO_ROOT}/deployments/scripts/tools/k8s/operator-upgrade-check.py"
DEPLOY="${REPO_ROOT}/deployments/scripts/deploy-cluster.sh"
[ -f "${TOOL}" ] || { echo "找不到被测工具: ${TOOL}"; exit 1; }
[ -f "${PY}" ] || { echo "找不到分类器: ${PY}"; exit 1; }
TMP="$(mktemp -d)"; trap 'rm -rf "${TMP}"' EXIT
fail=0
chk() { if [ "$2" = "$3" ]; then echo "  ok  $1"; else echo "  FAIL $1: 期望[$2] 实际[$3]"; fail=1; fi; }
chk_contains() { if [[ "$3" == *"$2"* ]]; then echo "  ok  $1"; else echo "  FAIL $1: 未包含 [$2](输出: $3)"; fail=1; fi; }
chk_not_contains() { if [[ "$3" != *"$2"* ]]; then echo "  ok  $1"; else echo "  FAIL $1: 不应包含 [$2]"; fail=1; fi; }
json_field() { python3 -c 'import json,sys
try:
    d=json.load(sys.stdin)
except Exception as exc:
    sys.stderr.write("invalid json: %s\n" % exc)
    sys.exit(1)
value=d
for part in sys.argv[1:]:
    if part.isdigit():
        value=value[int(part)]
    else:
        value=value.get(part) if isinstance(value, dict) else None
    if value is None:
        print("")
        sys.exit(0)
print(value if not isinstance(value, bool) else ("true" if value else "false"))' "$@"; }

TREE="${TMP}/tree"
OFFLINE="${TREE}/offline-files"
MODULES="${TREE}/modules"
REL_ROOT="${TMP}/releases"
FIX="${TMP}/fixtures"
BIN="${TMP}/bin"
mkdir -p "${OFFLINE}" "${MODULES}" "${REL_ROOT}" "${FIX}" "${BIN}" "${TMP}/home"
printf 'version=1\n' > "${MODULES}/upgrade-contract"

cat > "${TMP}/cluster.conf" <<'EOF'
SSH_USER="root"
NODES=(
  "master,node1,10.0.0.11,root,-"
)
EOF

# fake ssh: 按远端 kubectl 子命令返回夹具(工具只通过 SSH 访问集群)
cat > "${BIN}/ssh" <<'EOS'
#!/bin/bash
all="$*"
fix="${FIXTURE_DIR:?}"
printf '%s\n' "$all" >> "${fix}/ssh-args.log"
if [ "${FAKE_SSH_FAIL_CSC:-0}" = "1" ] && [[ "$all" == *"get csc "* ]]; then
    echo "ssh: connect to host 10.0.0.11 port 22: Connection refused" >&2
    exit 255
fi
case "$all" in
    *"get csc "*|*"get csc -A"*)
        cat "${fix}/csc.json" ;;
    *"get cm "*)
        if [ "${FAKE_CM_MISSING:-0}" = "1" ]; then
            echo 'Error from server (NotFound): configmaps "missing" not found' >&2
            exit 1
        fi
        cat "${fix}/cm.json" ;;
    *"get clusters.postgresql.cnpg.io"*)
        if [ "${FAKE_DB_MISSING:-0}" = "1" ]; then
            echo "error: the server doesn't have a resource type \"clusters\"" >&2
            exit 1
        fi
        cat "${fix}/pg.json" ;;
    *"get redisreplications.redis.redis.opstreelabs.in"*)
        if [ "${FAKE_DB_MISSING:-0}" = "1" ]; then
            echo "error: the server doesn't have a resource type \"redisreplications\"" >&2
            exit 1
        fi
        cat "${fix}/redis.json" ;;
    *)
        echo "unexpected ssh args: $all" >&2
        exit 255 ;;
esac
EOS
chmod +x "${BIN}/ssh"

# write_current <product> <kind> <line> <created_at> <operator_chart>
write_current() {
    cat > "${FIX}/current-release.yaml" <<EOF
schemaVersion: 2
kind: $2
product: '$1'
line: '$3'
created_at: '$4'
operator:
  chart:
    repository: example/operator-chart
    version: '$5'
EOF
    python3 - "${FIX}/current-release.yaml" "${FIX}/cm.json" <<'PY'
import json, sys, yaml
text = open(sys.argv[1], encoding="utf-8").read()
with open(sys.argv[2], "w", encoding="utf-8") as fh:
    json.dump({"metadata": {"name": "cubestack-release-cur", "namespace": "cubestack-system"},
               "data": {"release.yaml": text}}, fh)
PY
}

# write_target <product> <kind> <line> <created_at> <operator_chart> [pg_tag] [redis_tag]
write_target() {
    local product="$1" kind="$2" line="$3" created="$4" chart="$5"
    local pg_tag="${6:-16.16-system-trixie}" redis_tag="${7:-v7.4.12}"
    cat > "${OFFLINE}/release.yaml" <<EOF
schemaVersion: 2
kind: ${kind}
product: '${product}'
line: '${line}'
created_at: '${created}'
components:
  cuberouter:
    images:
    - {name: postgresql, repository: mirrors/postgresql, tag: '${pg_tag}'}
    - {name: redis, repository: mirrors/redis, tag: '${redis_tag}'}
operator:
  chart:
    repository: example/operator-chart
    version: '${chart}'
EOF
    printf 'RELEASE_VERSION=%s\nKUBESPRAY_VERSION=v2.32.0\n' "${product}" > "${OFFLINE}/release.env"
}

write_csc() {  # <json contents>
    printf '%s\n' "$1" > "${FIX}/csc.json"
}

write_db_fixtures() {  # [pg_image] [redis_image]
    local pg_image="${1:-10.0.0.5:5000/cubestack/postgresql:16.15-system-trixie}"
    local redis_image="${2:-10.0.0.5:5000/cubestack/redis:v7.4.11}"
    python3 - "${FIX}/pg.json" "${FIX}/redis.json" "${pg_image}" "${redis_image}" <<'PY'
import json, sys
pg, redis, pg_image, redis_image = sys.argv[1:5]
json.dump({"items": [
    {"metadata": {"namespace": "cuberouter", "name": "cuberouter-postgres"},
     "spec": {"imageName": pg_image}},
]}, open(pg, "w", encoding="utf-8"))
json.dump({"items": [
    {"metadata": {"namespace": "cuberouter", "name": "cuberouter-redis"},
     "spec": {"kubernetesConfig": {"image": redis_image}}},
]}, open(redis, "w", encoding="utf-8"))
PY
}

write_csc '{"items":[{"metadata":{"namespace":"cubestack-system","name":"cubestack"},"spec":{"releaseRef":{"name":"cubestack-release-cur"}}}]}'
write_db_fixtures

run_tool() {
    PATH="${BIN}:${PATH}" \
    HOME="${TMP}/home" \
    FIXTURE_DIR="${FIX}" \
    CLUSTER_CONF="${TMP}/cluster.conf" \
    CLUSTER_DEFAULTS_CONF="${REPO_ROOT}/deployments/config/cluster.defaults.conf" \
    OFFLINE_FILES_ROOT="${OFFLINE}" \
    CUBESTACK_PLATFORM_MODULES_DIR="${MODULES}" \
    CUBESTACK_OPERATOR_NAMESPACE=cubestack-system \
    SSH_KEY_DIR="${TMP}/home" SSH_KEY_NAME=fake_key \
    bash "${TOOL}" "$@"
}

run_deploy() {
    PATH="${BIN}:${PATH}" \
    HOME="${TMP}/home" \
    FIXTURE_DIR="${FIX}" \
    CLUSTER_CONF="${TMP}/cluster.conf" \
    CLUSTER_DEFAULTS_CONF="${REPO_ROOT}/deployments/config/cluster.defaults.conf" \
    OFFLINE_FILES_ROOT="${OFFLINE}" \
    CUBESTACK_RELEASE_ROOT="${REL_ROOT}" \
    CUBESTACK_PLATFORM_MODULES_DIR="${MODULES}" \
    CUBESTACK_OPERATOR_NAMESPACE=cubestack-system \
    SSH_KEY_DIR="${TMP}/home" SSH_KEY_NAME=fake_key \
    bash "${DEPLOY}" "$@"
}

run_deploy_release() {
    PATH="${BIN}:${PATH}" \
    HOME="${TMP}/home" \
    FIXTURE_DIR="${FIX}" \
    CLUSTER_CONF="${TMP}/cluster.conf" \
    CLUSTER_DEFAULTS_CONF="${REPO_ROOT}/deployments/config/cluster.defaults.conf" \
    OFFLINE_FILES_ROOT="${OFFLINE}" \
    CUBESTACK_RELEASE_ROOT="${REL_ROOT}" \
    CUBESTACK_OPERATOR_NAMESPACE=cubestack-system \
    SSH_KEY_DIR="${TMP}/home" SSH_KEY_NAME=fake_key \
    bash "${DEPLOY}" "$@"
}

echo "== ① 同 line 目标更新 -> UPGRADE_AVAILABLE (10) =="
write_current "2.1-SNAPSHOT-20261201-aaa" snapshot 2.1 "2026-12-01T00:00:00+00:00" 2.1.0-shaaaaaaa
write_target "2.1-SNAPSHOT-20261202-bbb" snapshot 2.1 "2026-12-02T00:00:00+00:00" 2.1.0-shabbbbbb
out="$(run_tool 2>"${TMP}/err1")"; rc=$?
chk "rc=10" "10" "${rc}"
chk_contains "状态行" "状态: UPGRADE_AVAILABLE (exit 10)" "${out}"
chk_contains "当前 product" "2.1-SNAPSHOT-20261201-aaa" "${out}"
chk_contains "目标 product" "2.1-SNAPSHOT-20261202-bbb" "${out}"
chk_contains "当前来源" "csc-releaseRef" "${out}"
chk_contains "契约通过" "upgrade-contract: yes" "${out}"
chk_contains "DB 报告" "postgresql: live=" "${out}"

echo "== ② --json 输出机器 JSON(状态/退出码/字段) =="
: > "${FIX}/ssh-args.log"
json="$(run_tool --json 2>"${TMP}/err2")"; rc=$?
chk "json rc=10" "10" "${rc}"
chk "CSC 查询带 -n <ns>" "yes" "$(grep -q -- 'get csc -n cubestack-system' "${FIX}/ssh-args.log" && echo yes || echo no)"
chk "ConfigMap 查询带 -n <ns>" "yes" "$(grep -q -- '-n cubestack-system get cm' "${FIX}/ssh-args.log" && echo yes || echo no)"
chk "status" "UPGRADE_AVAILABLE" "$(printf '%s' "${json}" | json_field status)"
chk "exitCode" "10" "$(printf '%s' "${json}" | json_field exitCode)"
chk "current.product" "2.1-SNAPSHOT-20261201-aaa" "$(printf '%s' "${json}" | json_field current product)"
chk "current.source" "csc-releaseRef" "$(printf '%s' "${json}" | json_field current source)"
chk "target.product" "2.1-SNAPSHOT-20261202-bbb" "$(printf '%s' "${json}" | json_field target product)"
chk "target.contract" "true" "$(printf '%s' "${json}" | json_field target contract)"
chk "db.postgresql.target" "16.16-system-trixie" "$(printf '%s' "${json}" | json_field db postgresql target)"
chk "db.redis.live 含活体镜像" "1" \
    "$(printf '%s' "${json}" | python3 -c 'import json,sys; d=json.load(sys.stdin); print(1 if "redis:v7.4.11" in d["db"]["redis"]["live"] else 0)')"
chk_not_contains "JSON 不含人类表头" "CubeStack 升级检查" "${json}"

echo "== ③ --output 落盘 JSON; deploy-cluster --check-upgrade 接线 =="
out_file="${TMP}/check-result.json"
run_tool --json --output "${out_file}" >/dev/null 2>&1; rc=$?
chk "output rc=10" "10" "${rc}"
chk "output 文件 status" "UPGRADE_AVAILABLE" "$(json_field status < "${out_file}")"
json="$(run_deploy --check-upgrade --check-upgrade-json 2>"${TMP}/err3")"; rc=$?
chk "deploy --check-upgrade-json rc=10" "10" "${rc}"
chk "deploy JSON status" "UPGRADE_AVAILABLE" "$(printf '%s' "${json}" | json_field status)"

echo "== ④ 相同 product -> CURRENT (0) =="
write_current "2.1-SNAPSHOT-20261202-bbb" snapshot 2.1 "2026-12-02T00:00:00+00:00" 2.1.0-shabbbbbb
json="$(run_tool --json 2>/dev/null)"; rc=$?
chk "rc=0" "0" "${rc}"
chk "status" "CURRENT" "$(printf '%s' "${json}" | json_field status)"
write_current "v2.1.0" ga 2.1 "2026-12-02T00:00:00+00:00" 2.1.0
write_target "2.1.0" ga 2.1 "2026-12-02T00:00:00+00:00" 2.1.0
json="$(run_tool --json 2>/dev/null)"; rc=$?
chk "语义相同(v 前缀) rc=0" "0" "${rc}"
chk "语义相同 status" "CURRENT" "$(printf '%s' "${json}" | json_field status)"

echo "== ⑤ 目标更旧 -> BLOCKED (2) =="
write_current "2.1-SNAPSHOT-20261202-bbb" snapshot 2.1 "2026-12-02T00:00:00+00:00" 2.1.0-shabbbbbb
write_target "2.1-SNAPSHOT-20261201-aaa" snapshot 2.1 "2026-12-01T00:00:00+00:00" 2.1.0-shaaaaaaa
out="$(run_tool 2>/dev/null)"; rc=$?
chk "rc=2" "2" "${rc}"
chk_contains "状态" "状态: BLOCKED (exit 2)" "${out}"
chk_contains "更旧原因" "目标版本更旧" "${out}"

echo "== ⑥ 跨 line -> NEEDS_CONFIRMATION (3) =="
write_current "2.0.0" ga 2.0 "2026-11-01T00:00:00+00:00" 2.0.0
write_target "2.1.0" ga 2.1 "2026-12-01T00:00:00+00:00" 2.1.0
out="$(run_tool 2>/dev/null)"; rc=$?
chk "rc=3" "3" "${rc}"
chk_contains "状态" "状态: NEEDS_CONFIRMATION (exit 3)" "${out}"
chk_contains "跨 line 原因" "跨 release line: 2.0 -> 2.1" "${out}"

echo "== ⑦ 当前无 releaseRef -> NEEDS_CONFIRMATION (3) =="
write_current "2.1-SNAPSHOT-20261201-aaa" snapshot 2.1 "2026-12-01T00:00:00+00:00" 2.1.0-shaaaaaaa
write_target "2.1-SNAPSHOT-20261202-bbb" snapshot 2.1 "2026-12-02T00:00:00+00:00" 2.1.0-shabbbbbb
write_csc '{"items":[{"metadata":{"namespace":"cubestack-system","name":"cubestack"},"spec":{}}]}'
json="$(run_tool --json 2>/dev/null)"; rc=$?
chk "rc=3" "3" "${rc}"
chk "status" "NEEDS_CONFIRMATION" "$(printf '%s' "${json}" | json_field status)"
chk "current.source" "unknown" "$(printf '%s' "${json}" | json_field current source)"

echo "== ⑧ releaseRef 指向的 ConfigMap 缺失 -> NEEDS_CONFIRMATION (3) =="
write_csc '{"items":[{"metadata":{"namespace":"cubestack-system","name":"cubestack"},"spec":{"releaseRef":{"name":"missing-cm"}}}]}'
out="$(FAKE_CM_MISSING=1 run_tool 2>/dev/null)"; rc=$?
chk "rc=3" "3" "${rc}"
chk_contains "CM 不可读原因" "release ConfigMap 不可读" "${out}"

echo "== ⑨ DB major 变化 -> NEEDS_CONFIRMATION (3) =="
write_csc '{"items":[{"metadata":{"namespace":"cubestack-system","name":"cubestack"},"spec":{"releaseRef":{"name":"cubestack-release-cur"}}}]}'
write_current "2.1-SNAPSHOT-20261201-aaa" snapshot 2.1 "2026-12-01T00:00:00+00:00" 2.1.0-shaaaaaaa
write_target "2.1-SNAPSHOT-20261202-bbb" snapshot 2.1 "2026-12-02T00:00:00+00:00" 2.1.0-shabbbbbb 17.2-system-trixie v7.4.12
json="$(run_tool --json 2>/dev/null)"; rc=$?
chk "rc=3" "3" "${rc}"
chk "status" "NEEDS_CONFIRMATION" "$(printf '%s' "${json}" | json_field status)"
chk_contains "DB major 原因" "PostgreSQL 16->17" "$(printf '%s' "${json}" | json_field reasons)"
chk "db target tag" "17.2-system-trixie" "$(printf '%s' "${json}" | json_field db postgresql target)"
write_target "2.1-SNAPSHOT-20261202-bbb" snapshot 2.1 "2026-12-02T00:00:00+00:00" 2.1.0-shabbbbbb

echo "== ⑩ DB CRD 缺失(live 读不到)只报告, 不影响升级判定 =="
out="$(FAKE_DB_MISSING=1 run_tool --json 2>/dev/null)"; rc=$?
chk "rc=10" "10" "${rc}"
chk "status" "UPGRADE_AVAILABLE" "$(printf '%s' "${out}" | json_field status)"
chk "db live 为空" "" "$(printf '%s' "${out}" | json_field db postgresql live)"

echo "== ⑪ CSC 查询 SSH 失败 -> ERROR (5) =="
json="$(FAKE_SSH_FAIL_CSC=1 run_tool --json 2>/dev/null)"; rc=$?
chk "rc=5" "5" "${rc}"
chk "status" "ERROR" "$(printf '%s' "${json}" | json_field status)"
chk "exitCode" "5" "$(printf '%s' "${json}" | json_field exitCode)"
chk_contains "runtime 原因" "无法读取 CubeStackCluster" "$(printf '%s' "${json}" | json_field reasons)"

echo "== ⑫ 目标 release.yaml 缺失/非法 -> BLOCKED (2) =="
write_current "2.1-SNAPSHOT-20261201-aaa" snapshot 2.1 "2026-12-01T00:00:00+00:00" 2.1.0-shaaaaaaa
mv "${OFFLINE}/release.yaml" "${TMP}/release.yaml.bak"
json="$(run_tool --json 2>/dev/null)"; rc=$?
chk "缺失 rc=2" "2" "${rc}"
chk "缺失 status" "BLOCKED" "$(printf '%s' "${json}" | json_field status)"
chk_contains "缺失原因" "目标 release.yaml 不存在" "$(printf '%s' "${json}" | json_field reasons)"
printf 'product: [unclosed\n' > "${OFFLINE}/release.yaml"
json="$(run_tool --json 2>/dev/null)"; rc=$?
chk "非法 rc=2" "2" "${rc}"
chk "非法 status" "BLOCKED" "$(printf '%s' "${json}" | json_field status)"
chk_contains "非法原因" "无法解析" "$(printf '%s' "${json}" | json_field reasons)"
mv "${TMP}/release.yaml.bak" "${OFFLINE}/release.yaml"

echo "== ⑫b 目标 YAML 结构非法 -> BLOCKED 2(不是 rc 5 traceback) =="
python3 - "${OFFLINE}/release.yaml" <<'PY'
import sys, yaml
path = sys.argv[1]
doc = yaml.safe_load(open(path, encoding="utf-8"))
doc["components"] = []
yaml.safe_dump(doc, open(path, "w", encoding="utf-8"), sort_keys=False)
PY
json="$(run_tool --json 2>/dev/null)"; rc=$?
chk "components 非 mapping rc=2" "2" "${rc}"
chk "components 非 mapping status" "BLOCKED" "$(printf '%s' "${json}" | json_field status)"
chk_contains "components 非 mapping 原因" "components 不是 mapping" "$(printf '%s' "${json}" | json_field reasons)"
python3 - "${OFFLINE}/release.yaml" <<'PY'
import sys, yaml
path = sys.argv[1]
doc = yaml.safe_load(open(path, encoding="utf-8"))
doc["components"] = {"cuberouter": {"images": "not-a-list"}}
yaml.safe_dump(doc, open(path, "w", encoding="utf-8"), sort_keys=False)
PY
json="$(run_tool --json 2>/dev/null)"; rc=$?
chk "images 非 list rc=2" "2" "${rc}"
chk_contains "images 非 list 原因" "images 不是 list" "$(printf '%s' "${json}" | json_field reasons)"
write_target "2.1-SNAPSHOT-20261202-bbb" snapshot 2.1 "2026-12-02T00:00:00+00:00" 2.1.0-shabbbbbb

echo "== ⑬ upgrade-contract 缺失/版本不符 -> BLOCKED (2) =="
mv "${MODULES}/upgrade-contract" "${TMP}/upgrade-contract.bak"
json="$(run_tool --json 2>/dev/null)"; rc=$?
chk "契约缺失 rc=2" "2" "${rc}"
chk_contains "契约缺失原因" "upgrade 契约" "$(printf '%s' "${json}" | json_field reasons)"
printf 'version=2\n' > "${MODULES}/upgrade-contract"
json="$(run_tool --json 2>/dev/null)"; rc=$?
chk "契约版本不符 rc=2" "2" "${rc}"
chk_contains "version=1 原因" "缺少 version=1" "$(printf '%s' "${json}" | json_field reasons)"
mv "${TMP}/upgrade-contract.bak" "${MODULES}/upgrade-contract"

echo "== ⑭ --to-release 与 release.env 不一致 -> BLOCKED (2); 一致 -> 10 =="
json="$(run_tool --json --to-release 9.9.9 2>/dev/null)"; rc=$?
chk "不一致 rc=2" "2" "${rc}"
chk_contains "不一致原因" "--to-release=9.9.9" "$(printf '%s' "${json}" | json_field reasons)"
json="$(run_tool --json --to-release 2.1-SNAPSHOT-20261202-bbb 2>/dev/null)"; rc=$?
chk "一致 rc=10" "10" "${rc}"

echo "== ⑮ 同日期不同 commit 用 created_at 判定 =="
write_current "2.1-SNAPSHOT-20261202-aaa" snapshot 2.1 "2026-12-02T01:00:00+00:00" 2.1.0-shaaaaaaa
write_target "2.1-SNAPSHOT-20261202-bbb" snapshot 2.1 "2026-12-02T02:00:00+00:00" 2.1.0-shabbbbbb
json="$(run_tool --json 2>/dev/null)"; rc=$?
chk "created_at 更新 rc=10" "10" "${rc}"
write_current "2.1-SNAPSHOT-20261202-aaa" snapshot 2.1 "2026-12-02T03:00:00+00:00" 2.1.0-shaaaaaaa
json="$(run_tool --json 2>/dev/null)"; rc=$?
chk "created_at 更旧 rc=2" "2" "${rc}"

echo "== ⑯ 不依赖旧 offline-files: 当前版本仍从集群 CSC/ConfigMap 读取 =="
# 目标树换到另一个目录, 原目录不再作为目标树(仅绕过, 不删除); 当前版本仍应来自 fake ssh。
mkdir -p "${TMP}/target-only"
cp "${OFFLINE}/release.yaml" "${OFFLINE}/release.env" "${TMP}/target-only/"
cp -r "${MODULES}" "${TMP}/target-modules"
OLD_OFFLINE="${OFFLINE}"
OFFLINE="${TMP}/target-only"; MODULES="${TMP}/target-modules"
write_current "2.1-SNAPSHOT-20261201-aaa" snapshot 2.1 "2026-12-01T00:00:00+00:00" 2.1.0-shaaaaaaa
json="$(run_tool --json 2>/dev/null)"; rc=$?
chk "换目标树仍读到集群当前版本 rc=10" "10" "${rc}"
chk "current.product 来自集群" "2.1-SNAPSHOT-20261201-aaa" "$(printf '%s' "${json}" | json_field current product)"
chk "current.source" "csc-releaseRef" "$(printf '%s' "${json}" | json_field current source)"
OFFLINE="${OLD_OFFLINE}"; MODULES="${TREE}/modules"

echo "== ⑰ deploy-cluster 检查模式门禁(互斥/只读) =="
out="$(run_deploy --check-upgrade --fresh 2>&1)"; rc=$?
chk "--fresh rc=1" "1" "${rc}"
chk_contains "--fresh 报错" "互斥" "${out}"
out="$(run_deploy --check-upgrade --list 2>&1)"; rc=$?
chk "--list rc=1" "1" "${rc}"
chk_contains "--list 报错" "不接受 --list" "${out}"
out="$(run_deploy --check-upgrade --steps verify 2>&1)"; rc=$?
chk "--steps rc=1" "1" "${rc}"
chk_contains "--steps 报错" "不接受 --steps" "${out}"
out="$(run_deploy --check-upgrade --from-release 2.0.0 2>&1)"; rc=$?
chk "--from-release rc=1" "1" "${rc}"
chk_contains "--from-release 报错" "不接受 --from-release" "${out}"
out="$(run_deploy --check-upgrade --allow-db-major-upgrade 2>&1)"; rc=$?
chk "--allow-db-major-upgrade rc=1" "1" "${rc}"
out="$(run_deploy --check-upgrade --destroy-platform-data 2>&1)"; rc=$?
chk "--destroy-platform-data rc=1" "1" "${rc}"
chk_contains "--destroy-platform-data 报错" "不接受 --destroy-platform-data" "${out}"

echo "== ⑱ 检查模式不要求版本树 modules/deploy.sh =="
rm -rf "${TMP}/target-modules"
mkdir -p "${TMP}/target-modules"
printf 'version=1\n' > "${TMP}/target-modules/upgrade-contract"
OFFLINE="${TMP}/target-only"; MODULES="${TMP}/target-modules"
out="$(run_tool 2>&1)"; rc=$?
chk "无 deploy.sh 仍可检查 rc=10" "10" "${rc}"
chk_contains "仍输出状态" "UPGRADE_AVAILABLE" "${out}"
OFFLINE="${OLD_OFFLINE}"; MODULES="${TREE}/modules"

echo "== ⑲ 目标 release.env 缺 KUBESPRAY_VERSION -> BLOCKED 2 + JSON =="
write_current "2.1-SNAPSHOT-20261201-aaa" snapshot 2.1 "2026-12-01T00:00:00+00:00" 2.1.0-shaaaaaaa
write_target "2.1-SNAPSHOT-20261202-bbb" snapshot 2.1 "2026-12-02T00:00:00+00:00" 2.1.0-shabbbbbb
cp "${OFFLINE}/release.env" "${TMP}/release.env.full"
grep -v '^KUBESPRAY_VERSION=' "${TMP}/release.env.full" > "${OFFLINE}/release.env"
json="$(run_tool --json 2>/dev/null)"; rc=$?
chk "tool 缺 KUBESPRAY_VERSION rc=2" "2" "${rc}"
chk "tool 缺 KUBESPRAY_VERSION status" "BLOCKED" "$(printf '%s' "${json}" | json_field status)"
chk_contains "tool 缺 KUBESPRAY_VERSION 原因" "缺少 KUBESPRAY_VERSION" "$(printf '%s' "${json}" | json_field reasons)"
mv "${TMP}/release.env.full" "${OFFLINE}/release.env"

echo "== ⑳ deploy --release 允许组合 / 目标树缺失 -> 2 + JSON =="
json="$(run_deploy --check-upgrade --check-upgrade-json --release 9.9.9 2>/dev/null)"; rc=$?
chk "缺失 --release 树 rc=2" "2" "${rc}"
chk "缺失 --release 树 status" "BLOCKED" "$(printf '%s' "${json}" | json_field status)"
chk_contains "缺失 --release 树原因" "目标 release.yaml 不存在" "$(printf '%s' "${json}" | json_field reasons)"

REL_VER="2.1-SNAPSHOT-20261202-bbb"
mkdir -p "${REL_ROOT}/${REL_VER}"
ln -sfn "${TREE}/offline-files" "${REL_ROOT}/${REL_VER}/offline-files"
ln -sfn "${TREE}/modules" "${REL_ROOT}/${REL_VER}/modules"
json="$(run_deploy --check-upgrade --check-upgrade-json --release "${REL_VER}" 2>/dev/null)"; rc=$?
chk "合法 --release 组合 rc=10" "10" "${rc}"
chk "合法 --release 组合 status" "UPGRADE_AVAILABLE" "$(printf '%s' "${json}" | json_field status)"
chk "合法 --release current 来自集群" "2.1-SNAPSHOT-20261201-aaa" \
    "$(printf '%s' "${json}" | json_field current product)"

# 目标版本树带 release.yaml 但没有 release.env -> 2 + JSON(不能是 load_config rc1)
mkdir -p "${REL_ROOT}/9.9.8/offline-files" "${REL_ROOT}/9.9.8/modules"
cp "${OFFLINE}/release.yaml" "${REL_ROOT}/9.9.8/offline-files/release.yaml"
printf 'version=1\n' > "${REL_ROOT}/9.9.8/modules/upgrade-contract"
json="$(run_deploy --check-upgrade --check-upgrade-json --release 9.9.8 2>/dev/null)"; rc=$?
chk "缺 release.env rc=2" "2" "${rc}"
chk "缺 release.env status" "BLOCKED" "$(printf '%s' "${json}" | json_field status)"
chk_contains "缺 release.env 原因" "目标 release.env 不存在" "$(printf '%s' "${json}" | json_field reasons)"

# 目标版本树 release.env 缺 KUBESPRAY_VERSION -> 2 + JSON(同样绕过 release-mode)
mkdir -p "${REL_ROOT}/9.9.7/offline-files" "${REL_ROOT}/9.9.7/modules"
cp "${OFFLINE}/release.yaml" "${REL_ROOT}/9.9.7/offline-files/release.yaml"
printf 'RELEASE_VERSION=%s\n' "${REL_VER}" > "${REL_ROOT}/9.9.7/offline-files/release.env"
printf 'version=1\n' > "${REL_ROOT}/9.9.7/modules/upgrade-contract"
json="$(run_deploy --check-upgrade --check-upgrade-json --release 9.9.7 2>/dev/null)"; rc=$?
chk "deploy 目标缺 KUBESPRAY_VERSION rc=2" "2" "${rc}"
chk "deploy 目标缺 KUBESPRAY_VERSION status" "BLOCKED" "$(printf '%s' "${json}" | json_field status)"
chk_contains "deploy 缺 KUBESPRAY_VERSION 原因" "缺少 KUBESPRAY_VERSION" "$(printf '%s' "${json}" | json_field reasons)"

if [ "${fail}" = "0" ]; then
    echo "ALL PASS"
else
    echo "FAILED"
fi
exit "${fail}"
