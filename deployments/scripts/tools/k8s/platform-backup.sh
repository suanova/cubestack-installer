#!/bin/bash
# ============================================================
# TOOL: platform-backup
# DESC: 平台升级前备份(控制面 + PostgreSQL 逻辑备份 + Redis RDB/AOF)
# 用法: platform-backup.sh create --backup-dir <dir>
#       platform-backup.sh verify --backup-dir <dir>
# 退出码: 0 成功; 4 备份不可用/未 READY; 5 运行错误
# 说明: Phase 1 只实现 create/verify; restore 在 Phase 2 实施。
# ============================================================
set -euo pipefail
# errtrace: 让 ERR trap 也作用于函数内部(否则 kb/SSH 内的失败不触发 trap, 退出码会是 1 而不是契约要求的 5)
set -E
# 备份含控制面配置与 DB dump, 目录/文件默认仅属主可读
umask 077

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=../../lib-common.sh
source "${SCRIPT_DIR}/../../lib-common.sh"
load_config

backup_file_digest() { sha256sum "$1" | cut -d' ' -f1; }
backup_clear_ready() { rm -f "${1}/READY"; }
backup_mark_ready() { date -u +%Y-%m-%dT%H:%M:%SZ > "${1}/READY"; }

# CNPG Cluster 列表 JSON(stdin) → "pod<TAB>db<TAB>owner"
# 无 CNPG CR(成功空列表)时不输出; CR 存在但无 currentPrimary 时输出空 pod。
# initdb.database/owner 缺省按 CNPG 默认值 app 处理(否则 pg_dump 会收到 -U "" -d "")。
pg_conn_from_cluster() {
    python3 -c '
import json, sys
try:
    items = json.load(sys.stdin).get("items") or []
except Exception:
    sys.exit(2)
if not items:
    sys.exit(0)
c = items[0]
pod = ((c.get("status") or {}).get("currentPrimary") or "")
init = (((c.get("spec") or {}).get("bootstrap") or {}).get("initdb") or {})
print("%s\t%s\t%s" % (pod, init.get("database") or "app", init.get("owner") or "app"))
'
}

# Redis INFO persistence 文本 → 0 仅当 BGSAVE 已结束且成功
redis_bgsave_done() {
    local info="${1:-}" clean
    clean="$(printf '%s\n' "${info}" | tr -d '\r')"
    printf '%s\n' "${clean}" | grep -qx 'rdb_bgsave_in_progress:0' \
        && printf '%s\n' "${clean}" | grep -qx 'rdb_last_bgsave_status:ok'
}

backup_verify_manifest() {
    local dir="$1"
    [ -f "${dir}/meta.json" ] || { err "缺少 meta.json: ${dir}"; return 1; }
    python3 - "${dir}" <<'PY'
import hashlib, json, os, sys
root = sys.argv[1]
bad = []
try:
    with open(os.path.join(root, "meta.json"), encoding="utf-8") as fh:
        meta = json.load(fh)
except Exception as exc:
    print(f"meta.json 无法解析: {exc}", file=sys.stderr)
    sys.exit(1)
if not isinstance(meta, dict):
    print("meta.json 顶层必须是对象", file=sys.stderr)
    sys.exit(1)
required = ("createdAt", "fromVersion", "toVersion", "namespace", "release", "operatorChart")
missing = [k for k in required if k not in meta]
if missing:
    bad.append("meta 缺少字段: " + ",".join(missing))
files = meta.get("files")
if not isinstance(files, list) or not files:
    bad.append("meta.files 为空或类型错误")
    files = []
listed = set()
for item in files:
    if not isinstance(item, dict) or not all(k in item for k in ("path", "sha256", "size")):
        bad.append("meta.files 条目缺少 path/sha256/size")
        continue
    rel = str(item["path"])
    rel_n = os.path.normpath(rel)
    listed.add(rel_n)
    if os.path.isabs(rel) or rel_n == ".." or rel_n.startswith("../"):
        bad.append(f"非法路径 {rel}")
        continue
    path = os.path.join(root, rel)
    if not os.path.isfile(path):
        bad.append(f"missing {rel}")
        continue
    # 分块哈希: PostgreSQL dump/Redis RDB 可能很大, 避免一次读入内存
    h = hashlib.sha256()
    with open(path, "rb") as fh:
        for chunk in iter(lambda: fh.read(1024 * 1024), b""):
            h.update(chunk)
    h = h.hexdigest()
    if h != item["sha256"]:
        bad.append(f"sha256 {rel}: {h} != {item['sha256']}")
    if os.path.getsize(path) != item.get("size", -1):
        bad.append(f"size {rel}")
# 清单完整性: 备份目录内除 meta.json/READY 外的每个文件都必须在 files 里
for dirpath, _dirnames, filenames in os.walk(root):
    for name in filenames:
        rel = os.path.relpath(os.path.join(dirpath, name), root)
        if rel in ("meta.json", "READY"):
            continue
        if rel not in listed:
            bad.append(f"unlisted {rel}")
for line in bad:
    print(line, file=sys.stderr)
sys.exit(1 if bad else 0)
PY
}

CMD="${1:-}"
BACKUP_DIR=""
_BACKUP_OK=0
FILES_TSV=""
FIND_LIST=""

_cleanup_ready_on_exit() {
    if [ "${CMD:-}" = "create" ] && [ -n "${BACKUP_DIR:-}" ] \
       && [ "${BACKUP_DIR}" != "/" ] && [ "${_BACKUP_OK:-0}" != "1" ]; then
        rm -f "${BACKUP_DIR}/READY" 2>/dev/null || true
    fi
}
_on_backup_err() {
    local rc="${1:-$?}"
    [ -n "${FILES_TSV:-}" ] && rm -f "${FILES_TSV}" 2>/dev/null || true
    [ -n "${FIND_LIST:-}" ] && rm -f "${FIND_LIST}" 2>/dev/null || true
    if [ "${CMD:-}" = "create" ] && [ -n "${BACKUP_DIR:-}" ] && [ "${BACKUP_DIR}" != "/" ]; then
        rm -f "${BACKUP_DIR}/READY" 2>/dev/null || true
    fi
    err "备份失败(rc=${rc}): ${BACKUP_DIR:-<未指定>}"
    case "${rc}" in
        4) exit 4 ;;
        *) exit 5 ;;
    esac
}
# READY 是"备份完整"的唯一凭证: 参数校验失败/中断/异常退出也必须保证不残留旧 READY
trap '_cleanup_ready_on_exit' EXIT
trap '_cleanup_ready_on_exit; exit 130' INT
trap '_cleanup_ready_on_exit; exit 143' TERM

shift || true
while [ $# -gt 0 ]; do
    case "$1" in
        --backup-dir)
            BACKUP_DIR="${2:-}"
            [ -n "${BACKUP_DIR}" ] || { err "缺少 --backup-dir 的值"; exit 5; }
            shift 2 ;;
        *) err "未知参数: $1"; exit 5 ;;
    esac
done
[ -n "${BACKUP_DIR}" ] || { err "缺少 --backup-dir"; exit 5; }
# 去掉尾部斜杠: 清单里的 path 必须是相对备份根的路径(否则 ${f#${BACKUP_DIR}/} 匹配不上)
while [ "${BACKUP_DIR}" != "/" ] && [ "${BACKUP_DIR%/}" != "${BACKUP_DIR}" ]; do
    BACKUP_DIR="${BACKUP_DIR%/}"
done
if [ "${BACKUP_DIR}" = "/" ]; then
    err "--backup-dir 不能是 /"
    exit 5
fi

NS="${CUBESTACK_OPERATOR_NAMESPACE:-cubestack-system}"
RELEASE="${CUBESTACK_OPERATOR_RELEASE:-cubestack-operator}"
case "${CMD}" in
    verify)
        [ -f "${BACKUP_DIR}/READY" ] || { err "备份未 READY: ${BACKUP_DIR}"; exit 4; }
        backup_verify_manifest "${BACKUP_DIR}" || exit 4
        ok "备份校验通过: ${BACKUP_DIR}"
        exit 0
        ;;
    create)
        trap '_on_backup_err $?' ERR
        ;;
    *) err "用法: $0 create|verify --backup-dir <dir>"; exit 5 ;;
esac

mkdir -p "${BACKUP_DIR}"/{cluster,crds,storage,database}
chmod 700 "${BACKUP_DIR}"
backup_clear_ready "${BACKUP_DIR}"
FILES_TSV="$(mktemp)"
: > "${FILES_TSV}"

record() {  # record <abs-file> <relative-path>
    local f="$1" rel="$2" size
    size="$(stat -c%s "${f}")"
    printf '%s\t%s\t%s\n' "${rel}" "$(backup_file_digest "${f}")" "${size}" >> "${FILES_TSV}"
}

kb() { SSH "${K}" "$@"; }

init_remote_kubectl >/dev/null 2>&1 || { err "无法建立集群访问"; exit 5; }
sync_kubeconfig >/dev/null 2>&1 || { err "无法同步 kubeconfig(helm 需要本地集群访问)"; exit 5; }

say "备份控制面..."
kb get csc -A -o yaml > "${BACKUP_DIR}/cluster/csc.yaml"
kb get cm -n "${NS}" -o yaml > "${BACKUP_DIR}/cluster/release-configmaps.yaml"

# helm release 存在性 + 已安装 chart(operatorChart 写入 meta.json)
if ! HELM_LIST_YAML="$(helm list -n "${NS}" -o yaml)"; then
    err "helm list 失败(namespace=${NS})"
    exit 5
fi
printf '%s\n' "${HELM_LIST_YAML}" > "${BACKUP_DIR}/cluster/helm-list.yaml"
HELM_INFO="$(printf '%s' "${HELM_LIST_YAML}" | RELEASE="${RELEASE}" python3 -c '
import os, sys, yaml
rows = yaml.safe_load(sys.stdin) or []
if not isinstance(rows, list):
    rows = []
for row in rows:
    if isinstance(row, dict) and row.get("name") == os.environ["RELEASE"]:
        print("1\t" + str(row.get("chart") or ""))
        break
else:
    print("0\t")
')" || { err "解析 helm list 失败"; exit 5; }
RELEASE_EXISTS="$(printf '%s' "${HELM_INFO}" | cut -f1)"
OPERATOR_CHART="$(printf '%s' "${HELM_INFO}" | cut -f2)"
if [ "${RELEASE_EXISTS}" = "1" ]; then
    helm get values "${RELEASE}" -n "${NS}" -o yaml > "${BACKUP_DIR}/cluster/helm-values.yaml" \
        || { err "helm get values 失败(${RELEASE}@${NS})"; exit 5; }
    helm get manifest "${RELEASE}" -n "${NS}" > "${BACKUP_DIR}/cluster/helm-manifest.yaml" \
        || { err "helm get manifest 失败(${RELEASE}@${NS})"; exit 5; }
    helm history "${RELEASE}" -n "${NS}" > "${BACKUP_DIR}/cluster/helm-history.txt" \
        || { err "helm history 失败(${RELEASE}@${NS})"; exit 5; }
else
    warn "helm release ${RELEASE}@${NS} 不存在, values/manifest/history 留空(其余备份继续)"
    : > "${BACKUP_DIR}/cluster/helm-values.yaml"
    : > "${BACKUP_DIR}/cluster/helm-manifest.yaml"
    : > "${BACKUP_DIR}/cluster/helm-history.txt"
fi

say "备份 CRD/存储声明..."
kb get crd -o yaml \
    | python3 -c '
import sys,yaml
d=yaml.safe_load(sys.stdin) or {}
keep=[]
for i in d.get("items",[]):
    n=i.get("metadata",{}).get("name","")
    if n.endswith(".operator.cubestack.io") or ".cubestack.io" in n \
       or n.startswith(("clusters.postgresql.cnpg.io","redis","prometheuses.monitoring","gateway","leaderworkersets.","perses.")):
        keep.append(i)
d["items"]=keep
yaml.safe_dump(d, sys.stdout, sort_keys=False)
' > "${BACKUP_DIR}/crds/all-crds.yaml"
kb get pvc -A -o yaml > "${BACKUP_DIR}/storage/pvc.yaml"
kb get pv -o yaml > "${BACKUP_DIR}/storage/pv.yaml"
kb get sc -o yaml > "${BACKUP_DIR}/storage/sc.yaml"

say "备份 PostgreSQL(pg_dump -Fc)..."
if ! PG_CLUSTER_JSON="$(kb get clusters.postgresql.cnpg.io -n "${NS}" -o json 2>/dev/null)"; then
    err "无法读取 CNPG Cluster 列表(namespace=${NS})"
    exit 5
fi
PG_CONN="$(printf '%s' "${PG_CLUSTER_JSON}" | pg_conn_from_cluster)" \
    || { err "解析 CNPG Cluster 失败"; exit 5; }
if [ -z "${PG_CONN}" ]; then
    warn "未发现 CNPG Cluster, 跳过 PG 逻辑备份"
else
    PG_POD="$(printf '%s' "${PG_CONN}" | cut -f1)"
    PG_DB="$(printf '%s' "${PG_CONN}" | cut -f2)"
    PG_OWNER="$(printf '%s' "${PG_CONN}" | cut -f3)"
    [ -n "${PG_POD}" ] || { err "CNPG Cluster 无 currentPrimary, 拒绝跳过 PG 备份"; exit 5; }
    kb exec -n "${NS}" "${PG_POD}" -c postgres -- \
        pg_dump -Fc -U "${PG_OWNER}" -d "${PG_DB}" > "${BACKUP_DIR}/database/postgres.dump" \
        || { err "pg_dump 失败(${NS}/${PG_POD}, db=${PG_DB}, owner=${PG_OWNER})"; exit 5; }
    [ -s "${BACKUP_DIR}/database/postgres.dump" ] \
        || { err "pg_dump 输出为空(${NS}/${PG_POD})"; exit 5; }
fi

say "备份 Redis(BGSAVE + dump.rdb + AOF)..."
if ! REDIS_JSON="$(kb get redisreplications.redis.redis.opstreelabs.in -n "${NS}" -o json 2>/dev/null)"; then
    err "无法读取 RedisReplication 列表(namespace=${NS})"
    exit 5
fi
REDIS_PARSE="$(printf '%s' "${REDIS_JSON}" | python3 -c '
import json, sys
items = json.load(sys.stdin).get("items") or []
if not items:
    sys.exit(0)
i = items[0]
md = i.get("metadata") or {}
kc = (i.get("spec") or {}).get("kubernetesConfig") or {}
sec = kc.get("redisSecret") or {}
print("\t".join([md.get("name") or "", sec.get("name") or "", sec.get("key") or ""]))
')" || { err "解析 RedisReplication 失败"; exit 5; }
if [ -z "${REDIS_PARSE}" ]; then
    warn "未发现 RedisReplication, 跳过 Redis 备份"
else
    REDIS_NAME="$(printf '%s' "${REDIS_PARSE}" | cut -f1)"
    REDIS_SECRET_SPEC="$(printf '%s' "${REDIS_PARSE}" | cut -f2)"
    REDIS_KEY_SPEC="$(printf '%s' "${REDIS_PARSE}" | cut -f3)"
    [ -n "${REDIS_NAME}" ] || { err "RedisReplication 缺少 metadata.name"; exit 5; }
    REDIS_POD="${REDIS_NAME}-0"
    AUTH_REQUIRED=0
    if [ -n "${REDIS_SECRET_SPEC}" ]; then
        REDIS_SECRET_NAME="${REDIS_SECRET_SPEC}"; AUTH_REQUIRED=1
    else
        REDIS_SECRET_NAME="${REDIS_NAME}-auth"
    fi
    REDIS_SECRET_KEY="${REDIS_KEY_SPEC:-password}"
    REDIS_PASS=""
    if SECRET_B64="$(kb get secret -n "${NS}" "${REDIS_SECRET_NAME}" \
            -o jsonpath="{.data.${REDIS_SECRET_KEY}}" 2>/dev/null)"; then
        [ -n "${SECRET_B64}" ] \
            || { err "Redis auth secret 为空: ${NS}/${REDIS_SECRET_NAME} key=${REDIS_SECRET_KEY}"; exit 5; }
        REDIS_PASS="$(printf '%s' "${SECRET_B64}" | base64 -d)" \
            || { err "Redis auth secret 解码失败: ${NS}/${REDIS_SECRET_NAME} key=${REDIS_SECRET_KEY}"; exit 5; }
        [ -n "${REDIS_PASS}" ] || { err "Redis auth secret 解码结果为空"; exit 5; }
    elif [ "${AUTH_REQUIRED}" = "1" ]; then
        err "无法读取 Redis auth secret: ${NS}/${REDIS_SECRET_NAME} key=${REDIS_SECRET_KEY}(spec 指定了 redisSecret)"
        exit 5
    else
        warn "未找到 Redis auth secret(${NS}/${REDIS_SECRET_NAME}), 按无密码模式继续"
    fi

    redis_cli() {
        if [ -n "${REDIS_PASS}" ]; then
            kb exec -n "${NS}" "${REDIS_POD}" -- redis-cli -a "${REDIS_PASS}" "$@"
        else
            kb exec -n "${NS}" "${REDIS_POD}" -- redis-cli "$@"
        fi
    }

    if ! LASTSAVE_RAW="$(redis_cli LASTSAVE)"; then
        err "Redis LASTSAVE 失败(${NS}/${REDIS_POD})"
        exit 5
    fi
    LASTSAVE_BEFORE="$(printf '%s' "${LASTSAVE_RAW}" | tr -cd '0-9')"
    case "${LASTSAVE_BEFORE}" in
        ''|*[!0-9]*) err "Redis LASTSAVE 返回值非法: ${LASTSAVE_RAW}"; exit 5 ;;
    esac
    redis_cli BGSAVE >/dev/null || { err "Redis BGSAVE 失败(${NS}/${REDIS_POD})"; exit 5; }
    BGSAVE_TIMEOUT="${CUBESTACK_REDIS_BGSAVE_TIMEOUT:-120}"
    case "${BGSAVE_TIMEOUT}" in ''|*[!0-9]*) BGSAVE_TIMEOUT=120 ;; esac
    _bg_deadline=$((SECONDS + BGSAVE_TIMEOUT))
    while :; do
        if ! INFO_TEXT="$(redis_cli INFO persistence)"; then
            err "Redis INFO persistence 失败(${NS}/${REDIS_POD})"
            exit 5
        fi
        if redis_bgsave_done "${INFO_TEXT}"; then
            break
        fi
        if [ "${SECONDS}" -ge "${_bg_deadline}" ]; then
            err "Redis BGSAVE 超时(${BGSAVE_TIMEOUT}s): rdb_bgsave_in_progress 未归零或状态非 ok"
            exit 5
        fi
        sleep 2
    done
    if ! LASTSAVE_RAW="$(redis_cli LASTSAVE)"; then
        err "Redis LASTSAVE 复核失败(${NS}/${REDIS_POD})"
        exit 5
    fi
    LASTSAVE_AFTER="$(printf '%s' "${LASTSAVE_RAW}" | tr -cd '0-9')"
    case "${LASTSAVE_AFTER}" in
        ''|*[!0-9]*) err "Redis LASTSAVE 复核返回值非法: ${LASTSAVE_RAW}"; exit 5 ;;
    esac
    [ "${LASTSAVE_AFTER}" -gt "${LASTSAVE_BEFORE}" ] \
        || { err "Redis BGSAVE 后 LASTSAVE 未推进(${LASTSAVE_BEFORE} -> ${LASTSAVE_AFTER})"; exit 5; }

    # 用 exec + cat 落到部署机文件（kubectl cp 需要本地/远端同路径，经 SSH 执行时不可用）。
    if ! kb exec -n "${NS}" "${REDIS_POD}" -- cat /data/dump.rdb \
            > "${BACKUP_DIR}/database/redis-dump.rdb"; then
        rm -f "${BACKUP_DIR}/database/redis-dump.rdb"
        err "复制 Redis dump.rdb 失败(${NS}/${REDIS_POD})"
        exit 5
    fi
    [ -s "${BACKUP_DIR}/database/redis-dump.rdb" ] \
        || { rm -f "${BACKUP_DIR}/database/redis-dump.rdb"; err "Redis dump.rdb 为空"; exit 5; }

    # AOF: Redis 7 → /data/appendonlydir; 旧版 → /data/appendonly.aof。探测退出 3 = AOF 未启用。
    AOF_RC=0
    AOF_PATH="$(kb exec -n "${NS}" "${REDIS_POD}" -- sh -c \
        "'if [ -d /data/appendonlydir ]; then echo /data/appendonlydir; exit 0; fi; if [ -f /data/appendonly.aof ]; then echo /data/appendonly.aof; exit 0; fi; exit 3'" \
        2>/dev/null)" || AOF_RC=$?
    if [ "${AOF_RC}" -eq 3 ]; then
        say "  未发现 Redis AOF, 跳过 database/redis-aof.tar.gz"
    elif [ "${AOF_RC}" -ne 0 ]; then
        err "Redis AOF 探测失败(rc=${AOF_RC}, ${NS}/${REDIS_POD})"
        exit 5
    elif [ -z "${AOF_PATH}" ]; then
        err "Redis AOF 探测输出为空(${NS}/${REDIS_POD})"
        exit 5
    else
        if ! kb exec -n "${NS}" "${REDIS_POD}" -- \
                tar -C "${AOF_PATH%/*}" -czf - "${AOF_PATH##*/}" \
                > "${BACKUP_DIR}/database/redis-aof.tar.gz"; then
            rm -f "${BACKUP_DIR}/database/redis-aof.tar.gz"
            err "Redis AOF 打包失败(${AOF_PATH})"
            exit 5
        fi
        [ -s "${BACKUP_DIR}/database/redis-aof.tar.gz" ] \
            || { rm -f "${BACKUP_DIR}/database/redis-aof.tar.gz"; err "Redis AOF 归档为空"; exit 5; }
    fi
fi

say "写清单与 READY..."
FIND_LIST="$(mktemp)"
if ! find "${BACKUP_DIR}" -type f ! -path "${BACKUP_DIR}/READY" ! -path "${BACKUP_DIR}/meta.json" \
        > "${FIND_LIST}"; then
    err "枚举备份文件失败: ${BACKUP_DIR}"
    exit 5
fi
while IFS= read -r f; do
    [ -n "${f}" ] || continue
    record "${f}" "${f#"${BACKUP_DIR}/"}"
done < "${FIND_LIST}"
rm -f "${FIND_LIST}"
FIND_LIST=""
python3 - "${BACKUP_DIR}" "${FILES_TSV}" "${CUBESTACK_UPGRADE_FROM_VERSION:-}" "${CUBESTACK_UPGRADE_TO_VERSION:-}" \
    "${NS}" "${RELEASE}" "${OPERATOR_CHART:-}" <<'PY'
import datetime, json, os, sys
root, files_tsv, frm, to, ns, release, operator_chart = sys.argv[1:8]
files = []
with open(files_tsv, encoding="utf-8") as fh:
    for line in fh:
        rel, sha, size = line.rstrip("\n").split("\t")
        files.append({"path": rel, "sha256": sha, "size": int(size)})
meta = {
    "createdAt": datetime.datetime.now(datetime.timezone.utc).isoformat(),
    "fromVersion": frm, "toVersion": to,
    "namespace": ns, "release": release,
    "operatorChart": operator_chart,
    "files": sorted(files, key=lambda x: x["path"]),
}
with open(os.path.join(root, "meta.json"), "w") as fh:
    json.dump(meta, fh, indent=2, sort_keys=True)
PY
rm -f "${FILES_TSV}"
FILES_TSV=""
backup_verify_manifest "${BACKUP_DIR}" || exit 5
backup_mark_ready "${BACKUP_DIR}"
_BACKUP_OK=1
ok "备份完成: ${BACKUP_DIR}(READY)"
