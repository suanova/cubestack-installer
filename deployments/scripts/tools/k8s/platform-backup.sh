#!/bin/bash
# ============================================================
# TOOL: platform-backup
# DESC: 平台升级前备份(控制面 + PostgreSQL 逻辑备份 + Redis RDB)
# 用法: platform-backup.sh create --backup-dir <dir>
#       platform-backup.sh verify --backup-dir <dir>
# 退出码: 0 成功; 4 备份不可用/未 READY; 5 运行错误
# 说明: Phase 1 只实现 create/verify; restore 在 Phase 2 实施。
# ============================================================
set -euo pipefail
# errtrace: 让 ERR trap 也作用于函数内部(否则 kb/SSH 内的失败不触发 trap, 退出码会是 1 而不是契约要求的 5)
set -E

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=../../lib-common.sh
source "${SCRIPT_DIR}/../../lib-common.sh"
load_config

CMD="${1:-}"; shift || true
BACKUP_DIR=""
while [ $# -gt 0 ]; do
    case "$1" in
        --backup-dir) BACKUP_DIR="${2:?}"; shift 2 ;;
        *) err "未知参数: $1"; exit 5 ;;
    esac
done
[ -n "${BACKUP_DIR}" ] || { err "缺少 --backup-dir"; exit 5; }
# 去掉尾部斜杠: 清单里的 path 必须是相对备份根的路径(否则 ${f#${BACKUP_DIR}/} 匹配不上)
while [ "${BACKUP_DIR}" != "/" ] && [ "${BACKUP_DIR%/}" != "${BACKUP_DIR}" ]; do
    BACKUP_DIR="${BACKUP_DIR%/}"
done

backup_file_digest() { sha256sum "$1" | cut -d' ' -f1; }
backup_clear_ready() { rm -f "${1}/READY"; }
backup_mark_ready() { date -u +%Y-%m-%dT%H:%M:%SZ > "${1}/READY"; }

backup_verify_manifest() {
    local dir="$1"
    [ -f "${dir}/meta.json" ] || { err "缺少 meta.json: ${dir}"; return 1; }
    python3 - "${dir}" <<'PY'
import hashlib, json, os, sys
root = sys.argv[1]
meta = json.load(open(os.path.join(root, "meta.json")))
bad = []
for item in meta.get("files") or []:
    path = os.path.join(root, item["path"])
    if not os.path.isfile(path):
        bad.append(f"missing {item['path']}"); continue
    # 分块哈希: PostgreSQL dump/Redis RDB 可能很大, 避免一次读入内存
    h = hashlib.sha256()
    with open(path, "rb") as fh:
        for chunk in iter(lambda: fh.read(1024 * 1024), b""):
            h.update(chunk)
    h = h.hexdigest()
    if h != item["sha256"]:
        bad.append(f"sha256 {item['path']}: {h} != {item['sha256']}")
    if os.path.getsize(path) != item.get("size", -1):
        bad.append(f"size {item['path']}")
for line in bad:
    print(line, file=sys.stderr)
sys.exit(1 if bad else 0)
PY
}

NS="${CUBESTACK_OPERATOR_NAMESPACE:-cubestack-system}"
RELEASE="${CUBESTACK_OPERATOR_RELEASE:-cubestack-operator}"
case "${CMD}" in
    verify)
        [ -f "${BACKUP_DIR}/READY" ] || { err "备份未 READY: ${BACKUP_DIR}"; exit 4; }
        backup_verify_manifest "${BACKUP_DIR}" || exit 4
        ok "备份校验通过: ${BACKUP_DIR}"
        exit 0
        ;;
    create) ;;
    *) err "用法: $0 create|verify --backup-dir <dir>"; exit 5 ;;
esac

# 任何失败都必须让备份目录**没有 READY**(先摘掉旧 READY, 再开始做任何事)。
# 未预期的命令失败统一映射为退出码 5, 并确保不留下 READY。
backup_clear_ready "${BACKUP_DIR}" 2>/dev/null || true
_on_backup_err() {
    local rc=$?
    backup_clear_ready "${BACKUP_DIR}" 2>/dev/null || true
    err "备份失败(rc=${rc}): ${BACKUP_DIR}"
    [ "${rc}" -eq 4 ] && exit 4
    exit 5
}
trap '_on_backup_err' ERR

mkdir -p "${BACKUP_DIR}"/{cluster,crds,storage,database}
backup_clear_ready "${BACKUP_DIR}"
FILES_TSV="$(mktemp)"
trap 'rm -f "${FILES_TSV:-}"; _on_backup_err' ERR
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
helm list -n "${NS}" -o yaml > "${BACKUP_DIR}/cluster/helm-list.yaml" 2>/dev/null \
    || : > "${BACKUP_DIR}/cluster/helm-list.yaml"
helm get values "${RELEASE}" -n "${NS}" -o yaml > "${BACKUP_DIR}/cluster/helm-values.yaml" 2>/dev/null \
    || : > "${BACKUP_DIR}/cluster/helm-values.yaml"
helm get manifest "${RELEASE}" -n "${NS}" > "${BACKUP_DIR}/cluster/helm-manifest.yaml" 2>/dev/null \
    || : > "${BACKUP_DIR}/cluster/helm-manifest.yaml"
helm history "${RELEASE}" -n "${NS}" > "${BACKUP_DIR}/cluster/helm-history.txt" 2>/dev/null \
    || : > "${BACKUP_DIR}/cluster/helm-history.txt"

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
PG_CLUSTER_JSON="$(kb get clusters.postgresql.cnpg.io -n "${NS}" -o json 2>/dev/null || true)"
if [ -n "${PG_CLUSTER_JSON}" ]; then
    PG_POD=""; PG_DB=""; PG_OWNER=""
    read -r PG_POD PG_DB PG_OWNER < <(printf '%s' "${PG_CLUSTER_JSON}" | python3 -c '
import json,sys
items=json.load(sys.stdin).get("items",[])
for i in items:
    st=i.get("status") or {}; pod=st.get("currentPrimary") or ""
    init=(((i.get("spec") or {}).get("bootstrap") or {}).get("initdb") or {})
    db=init.get("database") or ""; owner=init.get("owner") or ""
    if pod:
        print(pod, db, owner); break
') || true
    if [ -n "${PG_POD:-}" ]; then
        kb exec -n "${NS}" "${PG_POD}" -c postgres -- \
            pg_dump -Fc -U "${PG_OWNER}" -d "${PG_DB}" > "${BACKUP_DIR}/database/postgres.dump" \
            || { err "pg_dump 失败(${NS}/${PG_POD})"; exit 5; }
    else
        warn "未找到 CNPG 主库 Pod, 跳过 PG 逻辑备份"
    fi
else
    warn "未发现 CNPG Cluster, 跳过 PG 逻辑备份"
fi

say "备份 Redis(BGSAVE + dump.rdb)..."
REDIS_JSON="$(kb get redisreplications.redis.redis.opstreelabs.in -n "${NS}" -o json 2>/dev/null || true)"
if [ -n "${REDIS_JSON}" ]; then
    REDIS_NAME=""; REDIS_POD=""
    read -r REDIS_NAME REDIS_POD < <(printf '%s' "${REDIS_JSON}" | python3 -c '
import json,sys
items=json.load(sys.stdin).get("items",[])
for i in items:
    n=i.get("metadata",{}).get("name","")
    if n: print(n, n+"-0"); break
') || true
    if [ -n "${REDIS_POD:-}" ]; then
        REDIS_PASS="$(kb get secret -n "${NS}" "${REDIS_NAME}-auth" -o jsonpath='{.data.password}' 2>/dev/null | base64 -d || true)"
        if [ -n "${REDIS_PASS}" ]; then
            kb exec -n "${NS}" "${REDIS_POD}" -- redis-cli -a "${REDIS_PASS}" BGSAVE >/dev/null || true
        else
            kb exec -n "${NS}" "${REDIS_POD}" -- redis-cli BGSAVE >/dev/null || true
        fi
        # 用 exec + cat 落到部署机文件（kubectl cp 需要本地/远端同路径，经 SSH 执行时不可用）。
        if kb exec -n "${NS}" "${REDIS_POD}" -- cat /data/dump.rdb \
            > "${BACKUP_DIR}/database/redis-dump.rdb" 2>/dev/null; then
            :
        else
            rm -f "${BACKUP_DIR}/database/redis-dump.rdb"
            warn "复制 Redis dump.rdb 失败(可能未开启 RDB); 继续"
        fi
    else
        warn "未找到 Redis Pod, 跳过 Redis 备份"
    fi
else
    warn "未发现 RedisReplication, 跳过 Redis 备份"
fi

say "写清单与 READY..."
while IFS= read -r f; do
    [ -n "${f}" ] || continue
    record "${f}" "${f#"${BACKUP_DIR}/"}"
done < <(find "${BACKUP_DIR}" -type f ! -name '.files.tsv' ! -name 'meta.json' ! -name 'READY' | sort)
python3 - "${BACKUP_DIR}" "${FILES_TSV}" "${CUBESTACK_UPGRADE_FROM_VERSION:-}" "${CUBESTACK_UPGRADE_TO_VERSION:-}" \
    "${NS}" "${RELEASE}" <<'PY'
import datetime, json, os, sys
root, files_tsv, frm, to, ns, release = sys.argv[1:7]
files = []
with open(files_tsv, encoding="utf-8") as fh:
    for line in fh:
        rel, sha, size = line.rstrip("\n").split("\t")
        files.append({"path": rel, "sha256": sha, "size": int(size)})
meta = {
    "createdAt": datetime.datetime.now(datetime.timezone.utc).isoformat(),
    "fromVersion": frm, "toVersion": to,
    "namespace": ns, "release": release,
    "operatorChart": "",
    "files": sorted(files, key=lambda x: x["path"]),
}
with open(os.path.join(root, "meta.json"), "w") as fh:
    json.dump(meta, fh, indent=2, sort_keys=True)
PY
rm -f "${FILES_TSV}"
backup_verify_manifest "${BACKUP_DIR}" || exit 5
backup_mark_ready "${BACKUP_DIR}"
ok "备份完成: ${BACKUP_DIR}(READY)"
