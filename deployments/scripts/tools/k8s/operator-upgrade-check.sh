#!/bin/bash
# ============================================================
# TOOL: operator-upgrade-check
# DESC: 只读检查目标版本树是否有可升级的新 snapshot/daily
#       当前版本来自集群(CSC spec.releaseRef.name -> release ConfigMap),
#       目标版本来自 OFFLINE_FILES_ROOT/release.yaml + release.env。
#       不备份、不预检、不调用 helm、不写集群。
# 退出码: 0 CURRENT; 10 UPGRADE_AVAILABLE; 2 BLOCKED; 3 NEEDS_CONFIRMATION; 5 运行错误
# ============================================================
set -euo pipefail

# 注意: lib-common.sh 会设置 SCRIPT_DIR=deployments/scripts, 必须用独立变量保存本工具目录。
TOOL_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=../../lib-common.sh
source "${TOOL_DIR}/../../lib-common.sh"

PY="${TOOL_DIR}/operator-upgrade-check.py"
JSON=0
OUTPUT=""
TO_RELEASE=""
OFFLINE_OPT=""
NS_OPT=""

usage() {
    cat <<'EOF'
用法: operator-upgrade-check.sh [选项]

只读比较"集群里已安装的版本"与"目标版本树"，输出是否可升级。
当前版本: kubectl get csc -n <ns> -> spec.releaseRef.name -> ConfigMap data["release.yaml"]
目标版本: <offline-root>/release.yaml + release.env RELEASE_VERSION + modules/upgrade-contract

选项:
  --offline-root <dir>   目标版本树 offline-files 目录(默认 OFFLINE_FILES_ROOT/CUBESTACK_OFFLINE_ROOT)
  --namespace <ns>       CubeStackCluster/ConfigMap 所在命名空间(默认 cubestack-system)
  --to-release <ver>     期望的目标版本(必须等于 release.env RELEASE_VERSION)
  --json                 输出机器可读 JSON(默认输出人类可读报告)
  --output <file>        把 JSON 结果写入文件
  -h, --help             显示本帮助

退出码:
  0  CURRENT              当前版本与目标版本一致
  10 UPGRADE_AVAILABLE    同 line, 目标版本更新
  2  BLOCKED              目标 release.yaml 缺失/非法、目标更旧、upgrade-contract 缺失/非法
  3  NEEDS_CONFIRMATION   跨 line、当前版本未知(无 releaseRef)、DB major 变化
  5  ERROR                运行错误(SSH/集群/解析)
EOF
}

while [ $# -gt 0 ]; do
    case "$1" in
        --offline-root) OFFLINE_OPT="${2:?--offline-root 需要目录}"; shift 2 ;;
        --namespace)    NS_OPT="${2:?--namespace 需要命名空间}"; shift 2 ;;
        --to-release)   TO_RELEASE="${2:?--to-release 需要版本号}"; shift 2 ;;
        --json)         JSON=1; shift ;;
        --output)       OUTPUT="${2:?--output 需要文件路径}"; shift 2 ;;
        --help|-h)      usage; exit 0 ;;
        *)              err "未知参数: $1(用 --help 查看)"; exit 5 ;;
    esac
done

# 目标 release.env 由 Python 分类器直接读取; 绝不能走 load_config 的 release 模式 ——
# 那条路径会对缺失/不完整的 release.env(如缺 KUBESPRAY_VERSION)硬退出 rc 1,
# 而检查契约要求返回 2 + JSON。--offline-root 必须在 load_config 之前生效。
if [ -n "${OFFLINE_OPT}" ]; then
    export OFFLINE_FILES_ROOT="${OFFLINE_OPT}"
fi
export CUBESTACK_RELEASE_AUTO=false
unset CUBESTACK_RELEASE
# lib-common 的 say/warn 写 stdout; 本工具 --json 时 stdout 必须只有 JSON,
# 因此配置加载的诊断信息统一走 stderr(终端仍可见)。
load_config 1>&2

NS="${NS_OPT:-${CUBESTACK_OPERATOR_NAMESPACE:-cubestack-system}}"
OFFLINE="${OFFLINE_OPT:-${CUBESTACK_OFFLINE_ROOT:-${OFFLINE_FILES_ROOT:-}}}"
MODULES_DIR=""
if [ -n "${OFFLINE}" ]; then
    MODULES_DIR="${CUBESTACK_PLATFORM_MODULES_DIR:-$(dirname "${OFFLINE}")/modules}"
fi
MANIFEST="${OFFLINE:+${OFFLINE}/release.yaml}"
RELEASE_ENV="${OFFLINE:+${OFFLINE}/release.env}"

command -v python3 >/dev/null 2>&1 || { err "缺少 python3"; exit 5; }
python3 -c 'import yaml' >/dev/null 2>&1 \
    || { err "缺少 PyYAML(python3-yaml): 升级检查依赖它"; exit 5; }
[ -f "${PY}" ] || { err "缺少检查分类器: ${PY}"; exit 5; }

WORK="$(mktemp -d)"
trap 'rm -rf "${WORK}"' EXIT

# ---- 远端 kubectl(只用 SSH, 不依赖本机 kubeconfig/hosts) ----
RUNTIME_ERRORS=()
if ! init_remote_kubectl >/dev/null 2>&1; then
    RUNTIME_ERRORS+=("无法初始化远端 kubectl(检查 cluster.conf NODES/SSH 密钥)")
fi

CSC_RC=0
CSC_JSON="${WORK}/csc.json"
CM_JSON="${WORK}/cm.json"
CM_RC=-1
REF=""
if [ "${#RUNTIME_ERRORS[@]}" -eq 0 ]; then
    SSH "${K}" get csc -n "${NS}" -o json > "${CSC_JSON}" 2> "${WORK}/csc.err" || CSC_RC=$?
    if [ "${CSC_RC}" -ne 0 ]; then
        _err_line="$(head -1 "${WORK}/csc.err" 2>/dev/null || true)"
        RUNTIME_ERRORS+=("无法读取 CubeStackCluster(kubectl get csc -n ${NS}, rc=${CSC_RC}${_err_line:+: ${_err_line}})")
    else
        _ref_rc=0
        REF="$(python3 "${PY}" release-ref --csc "${CSC_JSON}")" || _ref_rc=$?
        if [ "${_ref_rc}" -ne 0 ]; then
            # 分类器会再解析一次并给出具体原因(runtime/parse -> rc 5)。
            CSC_RC=5
            REF=""
        elif [ -n "${REF}" ]; then
            CM_RC=0
            SSH "${K}" -n "${NS}" get cm "${REF}" -o json > "${CM_JSON}" 2> "${WORK}/cm.err" || CM_RC=$?
        fi
        unset _ref_rc
    fi
else
    CSC_RC=5
fi

# ---- DB major(仅报告): CNPG/Redis 活体镜像 ----
PG_RC=0
REDIS_RC=0
if [ "${CSC_RC}" -eq 0 ] && [ "${#RUNTIME_ERRORS[@]}" -eq 0 ]; then
    SSH "${K}" get clusters.postgresql.cnpg.io -A -o json > "${WORK}/pg.json" 2> "${WORK}/pg.err" || PG_RC=$?
    if [ "${PG_RC}" -ne 0 ] && grep -qE "doesn't have a resource type|could not find the requested resource" "${WORK}/pg.err" 2>/dev/null; then
        printf '{"items":[]}\n' > "${WORK}/pg.json"
        PG_RC=0
    fi
    SSH "${K}" get redisreplications.redis.redis.opstreelabs.in -A -o json > "${WORK}/redis.json" 2> "${WORK}/redis.err" || REDIS_RC=$?
    if [ "${REDIS_RC}" -ne 0 ] && grep -qE "doesn't have a resource type|could not find the requested resource" "${WORK}/redis.err" 2>/dev/null; then
        printf '{"items":[]}\n' > "${WORK}/redis.json"
        REDIS_RC=0
    fi
else
    # 集群不可达/查询失败: DB 只是报告项, 给出"未判定"原因即可。
    PG_RC=1
    REDIS_RC=1
fi

# ---- 分类(纯 Python: 当前/目标提取 + 版本比较 + DB major) ----
CLASSIFY_ARGS=(
    classify
    --csc "${CSC_JSON}" --csc-rc "${CSC_RC}"
    --cm "${CM_JSON}" --cm-rc "${CM_RC}"
    --manifest "${MANIFEST}" --release-env "${RELEASE_ENV}" --modules-dir "${MODULES_DIR}"
    --pg "${WORK}/pg.json" --pg-rc "${PG_RC}"
    --redis "${WORK}/redis.json" --redis-rc "${REDIS_RC}"
    --target-root "${OFFLINE}"
)
[ -n "${TO_RELEASE}" ] && CLASSIFY_ARGS+=( --to-release "${TO_RELEASE}" )
if [ "${#RUNTIME_ERRORS[@]}" -gt 0 ]; then
    for _re in "${RUNTIME_ERRORS[@]}"; do
        CLASSIFY_ARGS+=( --runtime-error "${_re}" )
    done
    unset _re
fi
[ "${JSON}" = "1" ] || CLASSIFY_ARGS+=( --human )
[ -n "${OUTPUT}" ] && CLASSIFY_ARGS+=( --json-out "${OUTPUT}" )

RC=0
python3 "${PY}" "${CLASSIFY_ARGS[@]}" || RC=$?
case "${RC}" in
    0|2|3|5|10) ;;
    *) err "升级检查内部失败(rc=${RC})"; exit 5 ;;
esac
exit "${RC}"
