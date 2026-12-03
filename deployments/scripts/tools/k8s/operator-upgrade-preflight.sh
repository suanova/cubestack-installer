#!/bin/bash
# ============================================================
# TOOL: operator-upgrade-preflight
# DESC: operator/平台组件升级前只读预检(版本/身份/CRD/存储/DB/备份能力)
# 退出码: 0 通过; 2 预检阻塞; 3 需人工确认; 4 备份能力不足; 5 运行错误
# ============================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=../../lib-common.sh
source "${SCRIPT_DIR}/../../lib-common.sh"
load_config

FROM=""; TO=""; BACKUP_DIR=""
ALLOW_DB_MAJOR=false; ACCEPT_STORAGE_CHANGE=false
while [ $# -gt 0 ]; do
    case "$1" in
        --from-release) FROM="${2:?}"; shift 2 ;;
        --to-release) TO="${2:?}"; shift 2 ;;
        --backup-dir) BACKUP_DIR="${2:?}"; shift 2 ;;
        --allow-db-major) ALLOW_DB_MAJOR=true; shift ;;
        --accept-storage-change) ACCEPT_STORAGE_CHANGE=true; shift ;;
        *) err "未知参数: $1"; exit 5 ;;
    esac
done

NS="${CUBESTACK_OPERATOR_NAMESPACE:-cubestack-system}"
RELEASE="${CUBESTACK_OPERATOR_RELEASE:-cubestack-operator}"
OFFLINE="${CUBESTACK_OFFLINE_ROOT:-${OFFLINE_FILES_ROOT}}"
MANIFEST="${OFFLINE}/release.yaml"
CHART_DIR="${CUBESTACK_OPERATOR_OFFLINE_DIR:-${OFFLINE}/cubestack-operator}/charts"

blocked() { err "$*"; exit 2; }
confirm() { err "$*"; exit 3; }
run_err() { err "$*"; exit 5; }
backup_err() {
    err "$*"
    exit 4
}

image_major() {
    local ref="$1" tag last
    ref="${ref%%@*}"
    if printf '%s' "${ref}" | grep -qE '^v?[0-9]'; then
        tag="${ref}"
    else
        last="${ref##*/}"
        case "${last}" in
            *:*) tag="${last##*:}" ;;
            *) return 1 ;;
        esac
    fi
    tag="${tag#v}"
    printf '%s\n' "${tag}" | sed -nE 's/^([0-9]+).*/\1/p'
}

db_major_blockers() {
    local pg_live="$1" pg_tgt="$2" redis_live="$3" redis_tgt="$4" allow="${5:-false}"
    local pg_l pg_t r_l r_t blockers=""
    pg_l="$(image_major "${pg_live}" || true)"
    pg_t="$(image_major "${pg_tgt}" || true)"
    r_l="$(image_major "${redis_live}" || true)"
    r_t="$(image_major "${redis_tgt}" || true)"
    [ -n "${pg_l}" ] && [ -n "${pg_t}" ] && [ "${pg_l}" != "${pg_t}" ] \
        && blockers+="PostgreSQL ${pg_l}->${pg_t} "
    [ -n "${r_l}" ] && [ -n "${r_t}" ] && [ "${r_l}" != "${r_t}" ] \
        && blockers+="Redis ${r_l}->${r_t} "
    [ -z "${blockers}" ] && return 0
    if [ "${allow}" = "true" ]; then
        printf 'ALLOW %s\n' "${blockers}"; return 0
    fi
    printf 'BLOCK %s\n' "${blockers}" >&2
    return 3
}

storage_change_blockers() {
    local live_sc="$1" tgt_sc="$2" live_size="$3" tgt_size="$4"
    local live_am="$5" tgt_am="$6" allow="${7:-false}"
    local blockers="" shrink="" l t
    [ -n "${tgt_sc}" ] && [ "${live_sc}" != "${tgt_sc}" ] \
        && blockers+="storageClass ${live_sc:-<default>}->${tgt_sc}; "
    # live accessModes 未知(没有对应 PVC 行)时不误报; 已知且与目标不一致才阻断。
    [ -n "${tgt_am}" ] && [ -n "${live_am}" ] && [ "${live_am}" != "${tgt_am}" ] \
        && blockers+="accessModes ${live_am}->${tgt_am}; "
    l="${live_size%Gi}"; t="${tgt_size%Gi}"
    if [[ "${l}" =~ ^[0-9]+$ && "${t}" =~ ^[0-9]+$ ]] && [ "${t}" -lt "${l}" ]; then
        shrink="size shrink ${live_size}->${tgt_size}"
    fi
    [ -z "${blockers}${shrink}" ] && return 0
    # 缩容不可通过 --accept-storage-change 放开(Ceph RBD/CNPG 均不支持在线缩容)。
    if [ -n "${shrink}" ]; then
        printf 'BLOCK %s%s (缩容不可放开)\n' "${blockers}" "${shrink}" >&2
        return 3
    fi
    if [ "${allow}" = "true" ]; then
        printf 'ALLOW %s\n' "${blockers}"; return 0
    fi
    printf 'BLOCK %s\n' "${blockers}" >&2
    return 3
}

select_operator_chart() {  # <chart-dir>; stdout=唯一匹配路径; 0=成功, 2=零/多匹配
    local dir="$1" pattern="${CUBESTACK_OPERATOR_CHART_NAME:-cubestack-operator-chart*.tgz}"
    local -a matches=()
    local f
    case "${pattern}" in
        *.tgz|*'*'*|*'?'*|*'['*) ;;
        *) pattern="${pattern}.tgz" ;;
    esac
    if [ -n "${dir}" ] && [ -d "${dir}" ]; then
        while IFS= read -r f; do
            [ -n "${f}" ] && matches+=("${f}")
        done < <(find "${dir}" -maxdepth 1 -type f -size +0c -name "${pattern}" -print 2>/dev/null | sort)
    fi
    if [ "${#matches[@]}" -ne 1 ]; then
        err "operator chart 无法确定: ${dir:-<空>} 中匹配 ${pattern} 得到 ${#matches[@]} 个(需要恰好 1 个)"
        [ "${#matches[@]}" -gt 1 ] && printf '  候选: %s\n' "${matches[@]}" >&2
        return 2
    fi
    printf '%s\n' "${matches[0]}"
}

select_cuberouter_chart() {  # <chart-dir>; stdout=唯一匹配路径; 0=成功, 3=无法确定(不能校验存储)
    local dir="$1" pattern="${CUBESTACK_CUROUTER_CHART_NAME:-cuberouter-chart*.tgz}"
    local -a matches=()
    local f
    case "${pattern}" in
        *.tgz|*'*'*|*'?'*|*'['*) ;;
        *) pattern="${pattern}.tgz" ;;
    esac
    if [ -n "${dir}" ] && [ -d "${dir}" ]; then
        while IFS= read -r f; do
            [ -n "${f}" ] && matches+=("${f}")
        done < <(find "${dir}" -maxdepth 1 -type f -size +0c -name "${pattern}" -print 2>/dev/null | sort)
    fi
    if [ "${#matches[@]}" -ne 1 ]; then
        err "cuberouter chart 无法确定: ${dir:-<空>} 中匹配 ${pattern} 得到 ${#matches[@]} 个(需要恰好 1 个); 无法校验目标存储"
        [ "${#matches[@]}" -gt 1 ] && printf '  候选: %s\n' "${matches[@]}" >&2
        return 3
    fi
    printf '%s\n' "${matches[0]}"
}

cuberouter_storage_fields() {  # <values-file>; stdout=pgSC|pgSize|redisSC|redisSize
    python3 -c '
import sys,yaml
with open(sys.argv[1], encoding="utf-8") as fh:
    d=yaml.safe_load(fh) or {}
pg=d.get("postgresql") or {}
p=((d.get("redis") or {}).get("persistence") or {})
print("|".join(str(x or "") for x in (pg.get("storageClassName"), pg.get("storage"), p.get("storageClassName"), p.get("size"))))
' "$1"
}

require_upgrade_contract() {  # <modules-dir>; release 版本树必须实现 Phase 1 升级契约
    local dir="$1" marker
    if [ -z "${dir}" ]; then
        err "目标版本树未实现 Phase 1 upgrade 契约: 无法确定 modules 目录"
        return 2
    fi
    marker="${dir}/upgrade-contract"
    [ -f "${marker}" ] \
        || { err "目标版本树未实现 Phase 1 upgrade 契约: ${marker} 不存在"; return 2; }
    grep -qx 'version=1' "${marker}" \
        || { err "目标版本树未实现 Phase 1 upgrade 契约: ${marker} 缺少 version=1"; return 2; }
    return 0
}

csc_storage_fields() {
    python3 -c '
import json,sys
try:
    d=json.load(sys.stdin)
except Exception:
    sys.exit(2)
items=(d.get("items") or []) if isinstance(d, dict) else []
if not items:
    sys.exit(0)
csc=items[0]
v=(((csc.get("spec") or {}).get("components") or {}).get("cuberouter") or {}).get("values") or {}
pg=v.get("postgresql") or {}; rd=v.get("redis") or {}; p=rd.get("persistence") or {}
print("|".join(str(x or "") for x in (pg.get("storageClassName"), pg.get("storage"), p.get("storageClassName"), p.get("size"))))
'
}

# ---- 环境/工具 ----
command -v helm >/dev/null 2>&1 || run_err "缺少 helm"
python3 -c 'import yaml' >/dev/null 2>&1 || run_err "缺少 PyYAML(python3-yaml): 升级预检与 release 模块都依赖它"
[ -d "${OFFLINE}" ] || blocked "版本树 offline-files 不存在: ${OFFLINE}"
[ -f "${MANIFEST}" ] || blocked "release.yaml 不存在: ${MANIFEST}"
[ -f "${OFFLINE}/release.env" ] || blocked "release.env 不存在: ${OFFLINE}/release.env"

TARGET_VERSION="$(sed -nE 's/^RELEASE_VERSION=["'\'']?([^"'\'']+)["'\'']?$/\1/p' "${OFFLINE}/release.env" | head -1)" \
    || run_err "无法读取 release.env: ${OFFLINE}/release.env"
[ -n "${TARGET_VERSION}" ] || blocked "release.env 缺少 RELEASE_VERSION"
[ -n "${TO}" ] || TO="${TARGET_VERSION}"
[ "${TO}" = "${TARGET_VERSION}" ] \
    || blocked "--to-release=${TO} 与版本树 release.env RELEASE_VERSION=${TARGET_VERSION} 不一致"

# ---- 升级契约握手(I4): 只有实现了 Phase 1 契约的 release 版本树才能作为升级目标 ----
PLATFORM_MODULES_DIR="${CUBESTACK_PLATFORM_MODULES_DIR:-$(dirname "${OFFLINE}")/modules}"
require_upgrade_contract "${PLATFORM_MODULES_DIR}" || exit $?

# operator chart 从版本树 charts/ 中确定性选择(目录里有多个 chart, 不能取第一个 .tgz)。
CHART_TGZ="$(select_operator_chart "${CHART_DIR}")" || exit $?
# cuberouter chart 提供目标存储值; 选择失败在存储门禁处决定是否可显式接受。
CUROUTER_CHART_RC=0
CUROUTER_CHART="$(select_cuberouter_chart "${CHART_DIR}")" || CUROUTER_CHART_RC=$?

init_remote_kubectl >/dev/null 2>&1 || blocked "无法建立集群访问(检查 SSH 密钥/kubeconfig)"
# helm 需要本地 kubeconfig；从首个 master 取回 admin.conf（只写部署机 ~/.kube/config）。
sync_kubeconfig >/dev/null 2>&1 || blocked "无法同步 kubeconfig(helm 需要本地集群访问)"

# ---- 身份 ----
HELM_JSON="$(helm list -n "${NS}" -o json 2>/dev/null || true)"
[ -n "${HELM_JSON}" ] || blocked "helm list 失败(namespace=${NS})"
INSTALLED="$(printf '%s' "${HELM_JSON}" | python3 -c '
import json,sys
try: rows=json.load(sys.stdin)
except Exception: sys.exit(0)
for r in rows:
    if r.get("name")=="'"${RELEASE}"'":
        print(r.get("chart","")); break
')"
[ -n "${INSTALLED}" ] || blocked "未找到 helm release ${RELEASE}@${NS}"
[ -z "${FROM}" ] || [[ "${INSTALLED}" == *"${FROM}"* ]] \
    || blocked "已安装 chart=${INSTALLED}, 与 --from-release=${FROM} 不一致"

CSC_JSON="$(SSH "${K}" get csc -n "${NS}" -o json 2>/dev/null || true)"
CSC_COUNT="$(printf '%s' "${CSC_JSON}" | python3 -c 'import json,sys; print(len(json.load(sys.stdin).get("items",[])))' 2>/dev/null || echo 0)"
[ "${CSC_COUNT}" = "1" ] || blocked "期望 1 个 CubeStackCluster, 实际 ${CSC_COUNT}(禁止创建第二套)"
CSC_NAME="$(printf '%s' "${CSC_JSON}" | python3 -c 'import json,sys; print(json.load(sys.stdin)["items"][0]["metadata"]["name"])')"

# ---- CRD ----
CORE_CRDS=(
    cubestackclusters.operator.cubestack.io
    clusters.postgresql.cnpg.io
    redisreplications.redis.redis.opstreelabs.in
)
for crd in "${CORE_CRDS[@]}"; do
    est="$(SSH "${K}" get crd "${crd}" -o jsonpath='{.status.conditions[?(@.type=="Established")].status}' 2>/dev/null || true)"
    [ "${est}" = "True" ] || blocked "CRD 未 Established: ${crd}"
done

_work="$(mktemp -d)"
trap 'rm -rf "${_work}"' EXIT
tar -xzf "${CHART_TGZ}" -C "${_work}" || run_err "无法解包 operator chart: ${CHART_TGZ}"
while IFS= read -r crd; do
    if ! cat "${crd}" | SSH "${K}" apply --server-side --dry-run=server --force-conflicts -f - >/dev/null 2>&1; then
        blocked "目标 CRD server-side dry-run 失败: ${crd#"${_work}"/}"
    fi
done < <(find "${_work}" -type f -path '*/crds/*.yaml' | sort)

# ---- 存储 ----
PVC_JSON="$(SSH "${K}" get pvc -A -o json 2>/dev/null || true)"
[ -n "${PVC_JSON}" ] || blocked "无法读取 PVC 列表(kubectl get pvc -A 失败)"
DATA_ROWS="$(printf '%s' "${PVC_JSON}" | python3 "${SCRIPT_DIR}/platform-data-pvcs.py" --list-data-json)" \
    || run_err "PVC 分类器执行失败"
LIVE_STORAGE="$(printf '%s' "${CSC_JSON}" | csc_storage_fields)" \
    || run_err "解析 CSC 存储字段失败"
IFS='|' read -r LIVE_PG_SC LIVE_PG_SIZE LIVE_REDIS_SC LIVE_REDIS_SIZE <<<"${LIVE_STORAGE}" || true

# 数据 PVC 行的实际值: CSC 缺失时作为 live 回退, accessModes 只能从这里取。
LIVE_PG_PVC_NAME=""; LIVE_PG_PVC_SC=""; LIVE_PG_PVC_AM=""; LIVE_PG_PVC_SIZE=""
LIVE_REDIS_PVC_NAME=""; LIVE_REDIS_PVC_SC=""; LIVE_REDIS_PVC_AM=""; LIVE_REDIS_PVC_SIZE=""
while IFS='|' read -r ns name sc am size phase; do
    [ -n "${name}" ] || continue
    [ "${phase}" = "Bound" ] || blocked "数据 PVC 未 Bound: ${ns}/${name} (${phase})"
    if [ -z "${sc}" ]; then
        sc="$(SSH "${K}" get sc -o json 2>/dev/null | python3 -c '
import json,sys
for i in json.load(sys.stdin).get("items",[]):
    ann=(i.get("metadata") or {}).get("annotations") or {}
    if ann.get("storageclass.kubernetes.io/is-default-class")=="true":
        print((i.get("metadata") or {}).get("name","")); break
')" || run_err "读取默认 StorageClass 失败"
    fi
    [ -n "${sc}" ] || blocked "数据 PVC 没有 StorageClass 且集群无默认 SC: ${ns}/${name}"
    SSH "${K}" get sc "${sc}" >/dev/null 2>&1 || blocked "数据 PVC 的 SC 不存在: ${ns}/${name} -> ${sc}"
    case "${sc}" in
        *local-path*)
            if [ "${ACCEPT_STORAGE_CHANGE}" = "true" ]; then
                warn "数据 PVC 落在 local-path: ${ns}/${name} (${sc}); 已按 --accept-storage-change 继续(迁移风险自行承担)"
            else
                confirm "数据 PVC 落在 local-path: ${ns}/${name} (${sc}); 需迁移到 Ceph 后升级(或显式 --accept-storage-change 承担迁移风险)"
            fi
            ;;
    esac
    case "${name}" in
        cuberouter-postgres-*)
            if [ -z "${LIVE_PG_PVC_NAME}" ]; then
                LIVE_PG_PVC_NAME="${name}"; LIVE_PG_PVC_SC="${sc}"
                LIVE_PG_PVC_AM="${am}"; LIVE_PG_PVC_SIZE="${size}"
            fi
            ;;
        cuberouter-redis-*)
            if [ -z "${LIVE_REDIS_PVC_NAME}" ]; then
                LIVE_REDIS_PVC_NAME="${name}"; LIVE_REDIS_PVC_SC="${sc}"
                LIVE_REDIS_PVC_AM="${am}"; LIVE_REDIS_PVC_SIZE="${size}"
            fi
            ;;
    esac
done <<<"${DATA_ROWS}"

# CSC values 为权威 live 值; 缺失字段回退到数据 PVC 行(升级前实际生效的 SC/容量)。
[ -n "${LIVE_PG_SC}" ] || LIVE_PG_SC="${LIVE_PG_PVC_SC}"
[ -n "${LIVE_PG_SIZE}" ] || LIVE_PG_SIZE="${LIVE_PG_PVC_SIZE}"
[ -n "${LIVE_REDIS_SC}" ] || LIVE_REDIS_SC="${LIVE_REDIS_PVC_SC}"
[ -n "${LIVE_REDIS_SIZE}" ] || LIVE_REDIS_SIZE="${LIVE_REDIS_PVC_SIZE}"

# 目标存储值来自 cuberouter-chart(operator chart 没有 postgresql/redis 键)。
TARGET_STORAGE_AVAILABLE=0
TGT_PG_SC=""; TGT_PG_SIZE=""; TGT_REDIS_SC=""; TGT_REDIS_SIZE=""
if [ "${CUROUTER_CHART_RC}" -eq 0 ] && [ -n "${CUROUTER_CHART}" ]; then
    CUROUTER_VALUES="${_work}/cuberouter-values.yaml"
    helm show values "${CUROUTER_CHART}" > "${CUROUTER_VALUES}" 2>/dev/null \
        || run_err "读取 cuberouter chart values 失败: ${CUROUTER_CHART}"
    TARGET_STORAGE="$(cuberouter_storage_fields "${CUROUTER_VALUES}")" \
        || run_err "解析 cuberouter chart 存储字段失败"
    IFS='|' read -r TGT_PG_SC TGT_PG_SIZE TGT_REDIS_SC TGT_REDIS_SIZE <<<"${TARGET_STORAGE}" || true
    TARGET_STORAGE_AVAILABLE=1
elif [ "${ACCEPT_STORAGE_CHANGE}" = "true" ]; then
    warn "无法确定 cuberouter chart(rc=${CUROUTER_CHART_RC}); 无法校验目标存储变更; 已按 --accept-storage-change 继续"
else
    confirm "无法确定 cuberouter chart(${CHART_DIR}); 无法校验存储变更; 确认继续请显式加 --accept-storage-change"
fi
if [ "${TARGET_STORAGE_AVAILABLE}" = "1" ] \
   && [ -z "${LIVE_PG_SC}${LIVE_PG_SIZE}${LIVE_REDIS_SC}${LIVE_REDIS_SIZE}${TGT_PG_SC}${TGT_PG_SIZE}${TGT_REDIS_SC}${TGT_REDIS_SIZE}" ]; then
    if [ "${ACCEPT_STORAGE_CHANGE}" = "true" ]; then
        warn "无法从 CSC/cuberouter chart 提取存储字段; 已按 --accept-storage-change 继续"
    else
        confirm "无法从 CSC/cuberouter chart 提取存储字段; 存储变更门禁可能失效"
    fi
fi
if [ "${TARGET_STORAGE_AVAILABLE}" = "1" ]; then
    # 目标 chart 模板: PG(CNPG Cluster 默认)与 Redis 都是 ReadWriteOnce。
    TGT_PG_AM="ReadWriteOnce"; TGT_REDIS_AM="ReadWriteOnce"
    storage_change_blockers "${LIVE_PG_SC}" "${TGT_PG_SC}" "${LIVE_PG_SIZE}" "${TGT_PG_SIZE}" \
        "${LIVE_PG_PVC_AM}" "${TGT_PG_AM}" "${ACCEPT_STORAGE_CHANGE}" || exit $?
    storage_change_blockers "${LIVE_REDIS_SC}" "${TGT_REDIS_SC}" "${LIVE_REDIS_SIZE}" "${TGT_REDIS_SIZE}" \
        "${LIVE_REDIS_PVC_AM}" "${TGT_REDIS_AM}" "${ACCEPT_STORAGE_CHANGE}" || exit $?
fi

# ---- 数据库 major ----
if ! PG_JSON="$(SSH "${K}" get clusters.postgresql.cnpg.io -n "${NS}" -o json 2>/dev/null)"; then
    run_err "无法读取 CNPG 集群列表(检查 RBAC/命名空间/CRD)"
fi
PG_IMAGE="$(printf '%s' "${PG_JSON}" | python3 -c '
import json,sys
for i in json.load(sys.stdin).get("items",[]):
    img=((i.get("spec") or {}).get("imageName") or "")
    if img: print(img); break
')" || run_err "解析 CNPG 集群失败"
if ! REDIS_JSON="$(SSH "${K}" get redisreplications.redis.redis.opstreelabs.in -n "${NS}" -o json 2>/dev/null)"; then
    run_err "无法读取 RedisReplication 列表(检查 RBAC/命名空间/CRD)"
fi
REDIS_IMAGE="$(printf '%s' "${REDIS_JSON}" | python3 -c '
import json,sys
for i in json.load(sys.stdin).get("items",[]):
    img=(((i.get("spec") or {}).get("kubernetesConfig") or {}).get("image") or "")
    if img: print(img); break
')" || run_err "解析 RedisReplication 失败"
TGT_PG_TAG="$(python3 - "${MANIFEST}" <<'PY'
import sys,yaml
d=yaml.safe_load(open(sys.argv[1])) or {}
for i in ((d.get("components") or {}).get("cuberouter") or {}).get("images") or []:
    if i.get("name")=="postgresql":
        print(i.get("tag","")); break
PY
)" || run_err "解析 release.yaml 失败"
TGT_REDIS_TAG="$(python3 - "${MANIFEST}" <<'PY'
import sys,yaml
d=yaml.safe_load(open(sys.argv[1])) or {}
for i in ((d.get("components") or {}).get("cuberouter") or {}).get("images") or []:
    if i.get("name")=="redis":
        print(i.get("tag","")); break
PY
)" || run_err "解析 release.yaml 失败"
[ -n "${TGT_PG_TAG}" ] || blocked "release.yaml 缺少 cuberouter:postgresql 镜像 tag"
[ -n "${TGT_REDIS_TAG}" ] || blocked "release.yaml 缺少 cuberouter:redis 镜像 tag"
if [ -n "${PG_IMAGE}" ] || [ -n "${REDIS_IMAGE}" ]; then
    db_major_blockers "${PG_IMAGE}" "${TGT_PG_TAG}" "${REDIS_IMAGE}" "${TGT_REDIS_TAG}" "${ALLOW_DB_MAJOR}" \
        || exit $?
else
    warn "未发现 CNPG/Redis CR; 按 operator-only 升级继续(数据库门禁跳过)"
fi

# ---- 健康 ----
READY="$(printf '%s' "${CSC_JSON}" | python3 -c '
import json,sys
d=json.load(sys.stdin)["items"][0]
for c in ((d.get("status") or {}).get("conditions") or []):
    if c.get("type")=="Ready": print(c.get("status","")); break
')"
[ "${READY}" = "True" ] || blocked "CubeStackCluster ${CSC_NAME} 未 Ready(当前: ${READY:-<无 Ready condition>})"

# ---- 备份能力 ----
[ -n "${BACKUP_DIR}" ] || run_err "缺少 --backup-dir"
mkdir -p "${BACKUP_DIR}" || backup_err "无法创建备份目录: ${BACKUP_DIR}"
[ -w "${BACKUP_DIR}" ] || backup_err "备份目录不可写: ${BACKUP_DIR}"
NEED_KB="${CUBESTACK_UPGRADE_MIN_BACKUP_KB:-1048576}"   # 默认 1GiB 下限; 实际大小由备份工具复核
case "${NEED_KB}" in ''|*[!0-9]*) run_err "CUBESTACK_UPGRADE_MIN_BACKUP_KB 必须是非负整数: ${NEED_KB}" ;; esac
if ! AVAIL_KB="$(df -Pk "${BACKUP_DIR}" | awk 'NR==2{print $4}')"; then
    backup_err "无法读取备份目录空间: ${BACKUP_DIR}"
fi
case "${AVAIL_KB}" in ''|*[!0-9]*) backup_err "无法读取备份目录空间: ${BACKUP_DIR}" ;; esac
[ "${AVAIL_KB}" -ge "${NEED_KB}" ] \
    || backup_err "备份目录空间不足: 可用 ${AVAIL_KB}KiB, 需要至少 ${NEED_KB}KiB"

# ---- 报告 ----
python3 - "${BACKUP_DIR}/preflight.json" "${FROM}" "${TO}" "${NS}" "${RELEASE}" "${CSC_NAME}" \
    "${INSTALLED}" "${PG_IMAGE}" "${TGT_PG_TAG}" "${REDIS_IMAGE}" "${TGT_REDIS_TAG}" <<'PY' || run_err "写入 preflight.json 失败"
import json,sys,datetime
out = {
    "phase": "PreflightPassed",
    "checkedAt": datetime.datetime.now(datetime.timezone.utc).isoformat(),
    "fromVersion": sys.argv[2], "toVersion": sys.argv[3],
    "namespace": sys.argv[4], "release": sys.argv[5], "csc": sys.argv[6],
    "installedChart": sys.argv[7],
    "blockedReasons": [],
    "database": {"postgresql": {"live": sys.argv[8], "target": sys.argv[9]},
                 "redis": {"live": sys.argv[10], "target": sys.argv[11]}},
}
json.dump(out, open(sys.argv[1], "w"), indent=2, sort_keys=True)
PY

ok "预检通过: ${FROM:-<auto>} → ${TO}; CSC=${CSC_NAME}; 备份目录=${BACKUP_DIR}"
