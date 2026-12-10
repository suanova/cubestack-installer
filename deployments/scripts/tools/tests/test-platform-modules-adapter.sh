#!/bin/bash
# ============================================================
# test-platform-modules-adapter.sh — 54_platform_modules 适配层回归
#
# 背景(2026-11-26): 版本树私有模块 refactor 为自包含安装器(扁平 modules/ + deploy.sh,
#   # ORDER 排序), 不再通过 CUBESTACK_EXTRA_MODULES_DIRS 软链进公共框架。公共 installer
#   用 54_platform_modules 适配: 发现 deploy.sh → source cluster.conf/release.env 并导出
#   → 调用私有入口; 公共发布树没有 modules/ → no-op。
# 覆盖:
#   ① 无平台目录: 正常跳过(rc=0, 不调用)
#   ② install: 收到 cluster.conf 变量(含未 export 的)、离线根、SSH 键名、私有 conf; LOG_FILE 不传
#   ③ 环境变量优先于 cluster.conf(cluster.conf 一律 ${VAR:-默认})
#   ④ CUBESTACK_MODULE_ACTION=uninstall/upgrade 转交对应参数
#   ⑤ 升级: CUBESTACK_PLATFORM_STEPS → --steps; 升级契约 env 透传; rc 2-5 透传/其他归一
#   ⑥ 私有 cubestack-operator.conf 保持独立: 适配层直接传实际路径, 不建软链
#   ⑦ 其他路径: 非 config/ 位置也能 find 到并传递实际路径
#
# 用法: bash deployments/scripts/tools/tests/test-platform-modules-adapter.sh
# ============================================================
set -uo pipefail
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../../.." && pwd)"
MODULE="${REPO_ROOT}/deployments/scripts/modules/03_addon/54_platform_modules.sh"
TMP="$(mktemp -d)"; trap 'rm -rf "${TMP}"' EXIT
fail=0
chk() { if [ "$2" = "$3" ]; then echo "  ok  $1"; else echo "  FAIL $1: 期望[$3] 实际[$2]"; fail=1; fi; }

[ -f "${MODULE}" ] || { echo "  FAIL 适配模块不存在: ${MODULE}"; exit 1; }

# ---- 夹具: 假平台安装器(把收到的环境/参数 dump 到文件) ----
mkdir -p "${TMP}/platform/config" "${TMP}/offline"
cat > "${TMP}/platform/config/cubestack-operator.conf" <<'EOF'
PRIVATE_CONF_VAR="${PRIVATE_CONF_VAR:-from-private-conf}"
EOF
cat > "${TMP}/platform/deploy.sh" <<'EOF'
#!/bin/bash
# 模拟私有 lib-common 的加载顺序: 私有 conf 由 $CUBESTACK_OPERATOR_CONF 提供
if [ -n "${CUBESTACK_OPERATOR_CONF:-}" ] && [ -f "${CUBESTACK_OPERATOR_CONF}" ]; then
    # shellcheck disable=SC1090
    source "${CUBESTACK_OPERATOR_CONF}"
fi
# 模拟私有 load_config: 再 source $CLUSTER_CONF 重建 NODES(数组不可跨进程 export, bash 5.1)
if [ -n "${CLUSTER_CONF:-}" ] && [ -f "${CLUSTER_CONF}" ]; then
    # shellcheck disable=SC1090
    source "${CLUSTER_CONF}"
fi
{
    printf 'args=%s\n' "$*"
    printf 'CLUSTER_CONF=%s\n' "${CLUSTER_CONF:-}"
    printf 'CLUSTER_DEFAULTS_CONF=%s\n' "${CLUSTER_DEFAULTS_CONF:-}"
    printf 'CUBESTACK_OPERATOR_CONF=%s\n' "${CUBESTACK_OPERATOR_CONF:-}"
    printf 'CUBESTACK_OFFLINE_ROOT=%s\n' "${CUBESTACK_OFFLINE_ROOT:-}"
    printf 'RELEASE_ENV=%s\n' "${RELEASE_ENV:-}"
    printf 'OFFLINE_FILES_ROOT=%s\n' "${OFFLINE_FILES_ROOT:-}"
    printf 'SSH_KEY_NAME=%s\n' "${SSH_KEY_NAME:-}"
    printf 'ADAPTER_FIXTURE_VAR=%s\n' "${ADAPTER_FIXTURE_VAR:-}"
    printf 'RELEASE_FIXTURE_VAR=%s\n' "${RELEASE_FIXTURE_VAR:-}"
    printf 'CUBESTACK_OPERATOR_ENABLED=%s\n' "${CUBESTACK_OPERATOR_ENABLED:-}"
    printf 'PRIVATE_CONF_VAR=%s\n' "${PRIVATE_CONF_VAR:-}"
    printf 'LOG_FILE=%s\n' "${LOG_FILE:-<unset>}"
    printf 'CUBESTACK_UPGRADE_BACKUP_DIR=%s\n' "${CUBESTACK_UPGRADE_BACKUP_DIR:-}"
    printf 'CUBESTACK_UPGRADE_ALLOW_DB_MAJOR=%s\n' "${CUBESTACK_UPGRADE_ALLOW_DB_MAJOR:-}"
    printf 'PWD=%s\n' "${PWD}"
    # 模拟私有层 10 字段 node_parse(role,hostname,ip,mac,mem,cpu,disk,user,pw,type):
    # 第4位 MAC 形态或 "-" 且第8位非空 → 旧10字段; 否则新5字段(user=第4位)。
    _i=0
    for _line in "${NODES[@]:-}"; do
        [ -z "${_line}" ] && continue
        _i=$((_i + 1))
        IFS=, read -r _r _h _ip _f4 _f5 _f6 _f7 _f8 _f9 _f10 <<<"${_line}"
        if [[ "${_f4}" =~ ^([0-9A-Fa-f]{2}:){5}[0-9A-Fa-f]{2}$ ]] || { [ "${_f4}" = "-" ] && [ -n "${_f8}" ]; }; then
            printf 'NORM_RAW%d=%s\n' "${_i}" "${_line}"
            printf 'NORM_USER%d=%s\n' "${_i}" "${_f8}"
            printf 'NORM_FIELDS%d=%s|%s|%s|%s\n' "${_i}" "${_f4}" "${_f5}" "${_f6}" "${_f7}"
            printf 'NORM_TYPE%d=%s\n' "${_i}" "${_f10}"
        else
            printf 'NORM_USER%d=%s\n' "${_i}" "${_f4}"
            printf 'NORM_PW%d=%s\n' "${_i}" "${_f5}"
        fi
    done
} > "${ADAPTER_DUMP:?ADAPTER_DUMP required}"
exit "${ADAPTER_RC:-0}"
EOF
chmod +x "${TMP}/platform/deploy.sh"
cat > "${TMP}/cluster.conf" <<'EOF'
NODES=("master,m1,10.0.0.1,ubuntu,p")
CUBESTACK_OPERATOR_ENABLED="${CUBESTACK_OPERATOR_ENABLED:-true}"
ADAPTER_FIXTURE_VAR="from-cluster-conf"
EOF
cat > "${TMP}/offline/release.env" <<'EOF'
RELEASE_ENV="fixture"
RELEASE_FIXTURE_VAR="from-release-env"
EOF

dumpval_file() { sed -nE "s/^$2=//p" "$1" 2>/dev/null | head -1; }
dumpval() { dumpval_file "${TMP}/dump.txt" "$1"; }
run_adapter() {  # run_adapter <dumpfile> [VAR=value ...]
    local _dump="$1"; shift
    ( export CLUSTER_CONF="${TMP}/cluster.conf"
      export OFFLINE_FILES_ROOT="${TMP}/offline"
      export CUBESTACK_OFFLINE_ROOT="${TMP}/offline"
      export CUBESTACK_PLATFORM_MODULES_DIR="${TMP}/platform"
      export CUBESTACK_RELEASE_AUTO=false
      export LOG_FILE="${TMP}/installer.log"
      export ADAPTER_DUMP="${_dump}"
      export "$@"
      bash "${MODULE}" )
}

echo "== ① 无平台目录 → no-op =="
out="$( CUBESTACK_PLATFORM_MODULES_DIR="${TMP}/missing" CLUSTER_CONF="${TMP}/cluster.conf" \
        CUBESTACK_RELEASE_AUTO=false \
        OFFLINE_FILES_ROOT="${TMP}/offline" CUBESTACK_OFFLINE_ROOT="${TMP}/offline" \
        bash "${MODULE}" 2>&1 )"; rc=$?
chk "无平台目录 rc=0" "0" "${rc}"
case "${out}" in *"跳过 platform_modules"*) echo "  ok  跳过提示可见" ;; *) echo "  FAIL 缺少跳过提示: ${out}"; fail=1 ;; esac

echo "== ② install: cluster.conf/release.env/私有 conf 传递 + LOG_FILE 隔离 =="
: > "${TMP}/dump.txt"
run_adapter "${TMP}/dump.txt" >/dev/null 2>&1; rc=$?
chk "install rc=0" "0" "${rc}"
chk "install 无参数" "" "$(dumpval args)"
# CLUSTER_CONF: 5字段 NODES 会被规范化成副本(⑦), 10字段/无NODES 原样 —— 两者都合规,
# 这里断言"指向存在且可读的 conf 文件"(② 夹具是 5 字段行 → 期望规范化副本)。
_dumped_conf="$(dumpval CLUSTER_CONF)"
case "${_dumped_conf}" in
    "${TMP}/cluster.conf") echo "  ok  CLUSTER_CONF 原样传递(未触发规范化)" ;;
    */cubestack-platform-nodes.*)
        # 适配层 EXIT trap 应已清理副本(部署后不残留含用户名的临时文件)
        chk "CLUSTER_CONF 指向规范化副本且部署后已清理" "1" "$([ -e "${_dumped_conf}" ] && echo 0 || echo 1)" ;;
    *) chk "CLUSTER_CONF 原样传递" "${_dumped_conf}" "${TMP}/cluster.conf" ;;
esac
chk "CLUSTER_DEFAULTS_CONF 传递" "${REPO_ROOT}/deployments/config/cluster.defaults.conf" "$(dumpval CLUSTER_DEFAULTS_CONF)"
chk "CUBESTACK_OFFLINE_ROOT 传递" "${TMP}/offline" "$(dumpval CUBESTACK_OFFLINE_ROOT)"
chk "OFFLINE_FILES_ROOT 传递" "${TMP}/offline" "$(dumpval OFFLINE_FILES_ROOT)"
chk "未 export 的 cluster.conf 变量可见" "from-cluster-conf" "$(dumpval ADAPTER_FIXTURE_VAR)"
chk "release.env 已 source" "from-release-env" "$(dumpval RELEASE_FIXTURE_VAR)"
chk "SSH_KEY_NAME 默认补全" "cubestack_k8s" "$(dumpval SSH_KEY_NAME)"
chk "CUBESTACK_OPERATOR_CONF 指向实际私有 conf" "${TMP}/platform/config/cubestack-operator.conf" "$(dumpval CUBESTACK_OPERATOR_CONF)"
chk "私有 conf 变量可见" "from-private-conf" "$(dumpval PRIVATE_CONF_VAR)"
chk "installer LOG_FILE 不传给私有安装器" "<unset>" "$(dumpval LOG_FILE)"
chk "在平台目录内执行" "${TMP}/platform" "$(dumpval PWD)"

echo "== ③ 环境变量优先于 cluster.conf =="
: > "${TMP}/dump.txt"
run_adapter "${TMP}/dump.txt" CUBESTACK_OPERATOR_ENABLED=false >/dev/null 2>&1
chk "env 覆盖 cluster.conf 默认" "false" "$(dumpval CUBESTACK_OPERATOR_ENABLED)"

echo "== ④ 生命周期动作转交 =="
: > "${TMP}/dump.txt"
run_adapter "${TMP}/dump.txt" CUBESTACK_MODULE_ACTION=uninstall >/dev/null 2>&1
chk "uninstall → --uninstall" "--uninstall" "$(dumpval args)"
: > "${TMP}/dump.txt"
run_adapter "${TMP}/dump.txt" CUBESTACK_MODULE_ACTION=upgrade >/dev/null 2>&1
chk "upgrade → --upgrade" "--upgrade" "$(dumpval args)"

echo "== ⑤ 升级步骤、环境与退出码透传 =="
: > "${TMP}/dump.txt"
run_adapter "${TMP}/dump.txt" CUBESTACK_MODULE_ACTION=upgrade CUBESTACK_PLATFORM_STEPS=upgrade_preflight >/dev/null 2>&1
chk "upgrade + steps → --upgrade --steps upgrade_preflight" \
    "--upgrade --steps upgrade_preflight" "$(dumpval args)"

: > "${TMP}/dump.txt"
run_adapter "${TMP}/dump.txt" CUBESTACK_MODULE_ACTION=upgrade \
    CUBESTACK_UPGRADE_BACKUP_DIR=/tmp/backup CUBESTACK_UPGRADE_ALLOW_DB_MAJOR=true >/dev/null 2>&1
chk "upgrade env 透传 backup dir" "/tmp/backup" "$(dumpval CUBESTACK_UPGRADE_BACKUP_DIR)"
chk "upgrade env 透传 allow db major" "true" "$(dumpval CUBESTACK_UPGRADE_ALLOW_DB_MAJOR)"

: > "${TMP}/dump.txt"
run_adapter "${TMP}/dump.txt" CUBESTACK_MODULE_ACTION=upgrade ADAPTER_RC=4 >/dev/null 2>&1; rc=$?
chk "upgrade rc=4 原样透传" "4" "${rc}"
run_adapter "${TMP}/dump.txt" CUBESTACK_MODULE_ACTION=upgrade ADAPTER_RC=7 >/dev/null 2>&1; rc=$?
chk "非契约 rc=7 归一为 1" "1" "${rc}"

echo "== ⑥ cubestack-operator.conf 保持独立(不建软链) =="
if [ ! -e "${REPO_ROOT}/deployments/config/cubestack-operator.conf" ]; then
    echo "  ok  仓库内无 conf 软链/文件"
else
    echo "  FAIL 仓库内仍存在 deployments/config/cubestack-operator.conf"; fail=1
fi
if ! grep -q 'CUBESTACK_OPERATOR_CONF_LINK' "${MODULE}"; then
    echo "  ok  适配层无软链方法(CUBESTACK_OPERATOR_CONF_LINK)"
else
    echo "  FAIL 适配层仍包含 CUBESTACK_OPERATOR_CONF_LINK"; fail=1
fi

echo "== ⑦ 其他路径: 非 config/ 位置也能 find 并传实际路径 =="
mkdir -p "${TMP}/nested/platform/modules/custom/conf" "${TMP}/nested/offline"
cp "${TMP}/platform/deploy.sh" "${TMP}/nested/platform/modules/deploy.sh"
cat > "${TMP}/nested/platform/modules/custom/conf/cubestack-operator.conf" <<'EOF'
PRIVATE_CONF_VAR="${PRIVATE_CONF_VAR:-from-nested-conf}"
EOF
cp "${TMP}/offline/release.env" "${TMP}/nested/offline/release.env"
: > "${TMP}/dump2.txt"
run_adapter "${TMP}/dump2.txt" \
    CUBESTACK_PLATFORM_MODULES_DIR="${TMP}/nested/platform/modules" \
    OFFLINE_FILES_ROOT="${TMP}/nested/offline" CUBESTACK_OFFLINE_ROOT="${TMP}/nested/offline" \
    >/dev/null 2>&1
chk "find 到非默认路径 conf" "from-nested-conf" "$(dumpval_file "${TMP}/dump2.txt" PRIVATE_CONF_VAR)"
chk "CUBESTACK_OPERATOR_CONF 指向实际路径" "${TMP}/nested/platform/modules/custom/conf/cubestack-operator.conf" \
    "$(dumpval_file "${TMP}/dump2.txt" CUBESTACK_OPERATOR_CONF)"

echo "== ⑦ NODES 规范化: 5字段(installer)→10字段(私有层契约, 解耦 2026-12-07) =="
# 背景: 私有安装器 lib 的 node_parse/ssh_user_for_ip 只认旧 10 字段
# (role,hostname,ip,mac,mem,cpu,disk,user,password,node_type); installer cluster.conf 是新
# 5 字段(role,hostname,ip,ssh_user,ssh_password)。适配层直接 export CLUSTER_CONF → 私有层
# 第 4 位用户名被当 MAC、user 回退全局 SSH_USER → SSH 连错用户(publickey denied, 实机 135)。
# 解耦原则: installer 修改自己的 NODES 格式**不得依赖** release 树同步升级 —— 适配层负责
# 把 NODES 规范化成私有层契约(10 字段)再传递; 已是 10 字段的行原样保留(幂等)。
mkdir -p "${TMP}/norm/platform" "${TMP}/norm/offline"
cp "${TMP}/platform/deploy.sh" "${TMP}/norm/platform/deploy.sh"
cp "${TMP}/offline/release.env" "${TMP}/norm/offline/release.env"
cat > "${TMP}/norm5.conf" <<'EOF'
SSH_USER="${SSH_USER:-ubuntu}"
NODES=(
  "master,cubestack-k8s-master01,10.6.7.135,root,-"
  "worker,cubestack-k8s-worker01,10.66.3.171,-,-"
)
EOF
cat > "${TMP}/norm10.conf" <<'EOF'
NODES=(
  "master,m1,10.0.0.1,aa:bb:cc:dd:ee:01,8,4,100,ubuntu,-,bm"
)
EOF
: > "${TMP}/dump3.txt"
run_adapter "${TMP}/dump3.txt" \
    CLUSTER_CONF="${TMP}/norm5.conf" \
    CUBESTACK_PLATFORM_MODULES_DIR="${TMP}/norm/platform" \
    OFFLINE_FILES_ROOT="${TMP}/norm/offline" CUBESTACK_OFFLINE_ROOT="${TMP}/norm/offline" \
    >/dev/null 2>&1
chk "5字段: 显式 user 平移到第8位" "$(dumpval_file "${TMP}/dump3.txt" NORM_USER1)" "root"
chk "5字段: \"-\" user 解析为全局 SSH_USER" "$(dumpval_file "${TMP}/dump3.txt" NORM_USER2)" "ubuntu"
chk "5字段: mac/mem/cpu/disk 填无信息占位" "$(dumpval_file "${TMP}/dump3.txt" NORM_FIELDS2)" "-|-|-|-"
chk "5字段: node_type=auto(由私有层 node_is_vm 默认兜底)" "$(dumpval_file "${TMP}/dump3.txt" NORM_TYPE2)" "auto"
: > "${TMP}/dump4.txt"
run_adapter "${TMP}/dump4.txt" \
    CLUSTER_CONF="${TMP}/norm10.conf" \
    CUBESTACK_PLATFORM_MODULES_DIR="${TMP}/norm/platform" \
    OFFLINE_FILES_ROOT="${TMP}/norm/offline" CUBESTACK_OFFLINE_ROOT="${TMP}/norm/offline" \
    >/dev/null 2>&1
chk "10字段行原样保留(幂等, 不重排)" "$(dumpval_file "${TMP}/dump4.txt" NORM_RAW1)" \
    "master,m1,10.0.0.1,aa:bb:cc:dd:ee:01,8,4,100,ubuntu,-,bm"

exit "${fail}"
