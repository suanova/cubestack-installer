# CubeStack Operator 升级：cubestack-installer Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** 在 `cubestack-installer` 增加一条只动 operator/平台组件的 `--upgrade-operator` 升级入口：只读预检、强制备份、`--fresh` 数据闸、Ceph 清理保护，并把升级动作交给 release 树的 `modules/deploy.sh --upgrade`。

**Architecture:** `deploy-cluster.sh` 只做参数/计划门禁与阶段编排（预检 → 备份 → 调用 `platform_modules` 适配层 → 透传退出码）；预检与备份是独立工具，均可单独执行；数据 PVC 识别收敛到一个 Python 分类器，供预检、备份、`ceph-cleanup` 共用。所有安全门禁失败都非 0 退出，绝不降级为 install。

**Tech Stack:** Bash 5（`set -euo pipefail`）、kubectl/helm、Python 3 + PyYAML、现有 `lib-common.sh`/`lib-module.sh`、`tools/tests/*.sh` 离线回归、`check-modules.sh`。

**Spec:** `docs/operator-upgrade-design.md`（`upgrade-cubestack` 分支，`e4f9b84`）。
**Contract:** `docs/superpowers/plans/2026-12-03-operator-upgrade-contract.md`。

> **实施说明（2026-12-03）**：设计 §3.3 建议把备份作为 `18_platform_backup.sh` 模块参与升级计划；
> 本计划改由 `deploy-cluster.sh` 直接按“预检 → 备份 → release”顺序调用工具，模块仅保留为
> `--steps platform_backup` 的独立入口。原因：升级顺序必须严格固定，模块计划的 REQUIRES/状态
> 机制会把备份与适配层的顺序交给通用调度，反而更难保证“备份失败绝不调用 release”。

## Global Constraints

- 所有脚本 `set -euo pipefail`；`err()` 只打印不退出，失败分支显式 `exit`。
- 需要远端 kubectl 的脚本必须 `init_remote_kubectl`；禁止手抄 SSH 初始化。
- 升级入口只允许 `platform_modules`；`--fresh`、`--with-k8s`、`--with-scale`、`--phase`、`--only`、`--enable`、`--skip` 与 `--upgrade-operator` 互斥。
- 升级路径禁止调用 `ceph-cleanup.sh`、`cluster-teardown.sh`、`helm uninstall`。
- 数据 PVC 分类规则：名称 `cuberouter-postgres-*`、`cuberouter-redis-*`、`cubepilot-api-data`，或 label `cubestack.io/data=true`；`kube-system/registry-pvc` 永远保护。
- 预检/备份退出码：`0` 成功、`2` 预检阻塞、`3` 需人工确认、`4` 备份能力不足、`5` 运行错误。
- 新增/修改模块必须通过 `bash -n` 与 `bash deployments/scripts/tools/check-modules.sh`。
- 测试不依赖真实集群；需要集群数据的用例用 fixture JSON + 抽取纯函数。
- 不修改 `docs/operator-upgrade-design.md` 的结论；实现偏离设计时在本计划顶部记录理由。

---

### Task 1: `--upgrade-operator` 入口、计划门禁与阶段编排

**Files:**
- Modify: `deployments/scripts/deploy-cluster.sh`（参数区 ~200-250、配置加载后 ~288-300、计划解析后 ~469、`need_root` 后 ~560、模块循环 ~1053）
- Modify: `deployments/scripts/lib-module.sh`（`run_module` 失败返回码 ~670-710）
- Test: `deployments/scripts/tools/tests/test-upgrade-operator-cli.sh`（新建）
- Modify: `.github/workflows/ci-validate.yml`（注册测试，Task 6 统一做）

**Interfaces:**
- Produces: CLI flags `--upgrade-operator`、`--upgrade-dry-run`、`--from-release`、`--to-release`、`--backup-dir`、`--allow-db-major-upgrade`、`--accept-storage-change`、`--accept-config-drift`、`--destroy-platform-data`。
- Produces: 环境变量契约（见 contract §2）。
- Produces: `RUN_STEPS=(platform_modules)`（升级模式强制），`CUBESTACK_MODULE_ACTION=upgrade`。
- Produces: `run_module` 原样返回模块退出码（`2-5`），`deploy-cluster.sh` 以该码退出。
- Consumes: `tools/k8s/operator-upgrade-preflight.sh`（Task 2）、`tools/k8s/platform-backup.sh`（Task 3）。

- [ ] **Step 1: 写失败测试**

```bash
#!/bin/bash
# test-upgrade-operator-cli.sh — --upgrade-operator 参数/计划门禁
set -uo pipefail
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../../.." && pwd)"
DEPLOY="${REPO_ROOT}/deployments/scripts/deploy-cluster.sh"
TMP="$(mktemp -d)"; trap 'rm -rf "${TMP}"' EXIT
fail=0
chk() { if [ "$2" = "$3" ]; then echo "  ok  $1"; else echo "  FAIL $1: 期望[$3] 实际[$2]"; fail=1; fi; }
chk_contains() { if [[ "$3" == *"$2"* ]]; then echo "  ok  $1"; else echo "  FAIL $1: 未包含 [$2]"; fail=1; fi; }
chk_not_contains() { if [[ "$3" != *"$2"* ]]; then echo "  ok  $1"; else echo "  FAIL $1: 不应包含 [$2]"; fail=1; fi; }

mkdir -p "${TMP}/platform/config" "${TMP}/offline"
cat > "${TMP}/platform/deploy.sh" <<'EOF'
#!/bin/bash
exit 0
EOF
chmod +x "${TMP}/platform/deploy.sh"
cat > "${TMP}/offline/release.env" <<'EOF'
RELEASE_VERSION=9.9.9
KUBESPRAY_VERSION=v2.32.0
EOF
cat > "${TMP}/cluster.conf" <<'EOF'
NODES=()
SSH_USER="root"
EOF

run() {
    CLUSTER_CONF="${TMP}/cluster.conf" \
    CLUSTER_DEFAULTS_CONF="${REPO_ROOT}/deployments/config/cluster.defaults.conf" \
    CUBESTACK_PLATFORM_MODULES_DIR="${TMP}/platform" \
    OFFLINE_FILES_ROOT="${TMP}/offline" CUBESTACK_OFFLINE_ROOT="${TMP}/offline" \
    CUBESTACK_OPERATOR_ENABLED=true \
    bash "${DEPLOY}" "$@"
}

echo "== ① --upgrade-operator --list: 计划只有 platform_modules =="
out="$(run --upgrade-operator --list 2>&1)"; rc=$?
chk "rc=0" "0" "${rc}"
chk_contains "计划含 platform_modules" "platform_modules" "${out}"
chk_not_contains "计划不含 k8s_deploy" "k8s_deploy" "${out}"
chk_not_contains "计划不含 ceph" " ceph " "${out}"

echo "== ② 与 --fresh / --with-k8s / --with-scale 互斥 =="
out="$(run --upgrade-operator --fresh --list 2>&1)"; rc=$?
chk "--fresh rc=1" "1" "${rc}"
chk_contains "--fresh 报错" "互斥" "${out}"
out="$(run --upgrade-operator --with-k8s --list 2>&1)"; rc=$?
chk "--with-k8s rc=1" "1" "${rc}"
out="$(run --upgrade-operator --with-scale --list 2>&1)"; rc=$?
chk "--with-scale rc=1" "1" "${rc}"

echo "== ③ --steps 只允许 platform_modules =="
out="$(run --upgrade-operator --steps k8s_deploy --list 2>&1)"; rc=$?
chk "非法 --steps rc=1" "1" "${rc}"
chk_contains "非法 --steps 报错" "只允许 --steps platform_modules" "${out}"
out="$(run --upgrade-operator --steps platform_modules --list 2>&1)"; rc=$?
chk "合法 --steps rc=0" "0" "${rc}"

echo "== ④ 缺少版本树 platform installer 时 rc=2 =="
out="$(CUBESTACK_PLATFORM_MODULES_DIR="${TMP}/missing" \
    CLUSTER_CONF="${TMP}/cluster.conf" \
    OFFLINE_FILES_ROOT="${TMP}/offline" CUBESTACK_OFFLINE_ROOT="${TMP}/offline" \
    bash "${DEPLOY}" --upgrade-operator --list 2>&1)"; rc=$?
chk "缺 platform installer rc=2" "2" "${rc}"
chk_contains "缺 platform installer 提示" "需要版本树私有安装器" "${out}"

echo "== ⑤ 退出码透传挂点 =="
grep -q 'return "${rc}"' "${REPO_ROOT}/deployments/scripts/lib-module.sh" \
    && echo "  ok  lib-module run_module 透传 rc" \
    || { echo "  FAIL lib-module 未透传模块 rc"; fail=1; }
grep -q 'exit "${FAILED_RC}"' "${REPO_ROOT}/deployments/scripts/deploy-cluster.sh" \
    && echo "  ok  deploy-cluster 透传 FAILED_RC" \
    || { echo "  FAIL deploy-cluster 未透传 FAILED_RC"; fail=1; }

exit "${fail}"
```

- [ ] **Step 2: 运行确认失败**

Run: `bash deployments/scripts/tools/tests/test-upgrade-operator-cli.sh`
Expected: FAIL（`--upgrade-operator` 是未知参数）。

- [ ] **Step 3: 实现参数、门禁与编排**

在 `deploy-cluster.sh` 参数变量区（`FRESH=0; ...` 附近）新增：

```bash
UPGRADE_OPERATOR=0; UPGRADE_DRY_RUN=0
UPGRADE_FROM_RELEASE=""; UPGRADE_TO_RELEASE=""; UPGRADE_BACKUP_DIR=""
UPGRADE_ALLOW_DB_MAJOR=0; UPGRADE_ACCEPT_STORAGE_CHANGE=0; UPGRADE_ACCEPT_CONFIG_DRIFT=0
DESTROY_PLATFORM_DATA=0
```

在 `while [ $# -gt 0 ]` 的 `case` 中新增：

```bash
        --upgrade-operator)   UPGRADE_OPERATOR=1; shift ;;
        --upgrade-dry-run)    UPGRADE_OPERATOR=1; UPGRADE_DRY_RUN=1; shift ;;
        --from-release)       UPGRADE_FROM_RELEASE="${2:?--from-release 需要版本号}"; shift 2 ;;
        --to-release)         UPGRADE_TO_RELEASE="${2:?--to-release 需要版本号}"; shift 2 ;;
        --backup-dir)         UPGRADE_BACKUP_DIR="${2:?--backup-dir 需要目录}"; shift 2 ;;
        --allow-db-major-upgrade) UPGRADE_ALLOW_DB_MAJOR=1; shift ;;
        --accept-storage-change)  UPGRADE_ACCEPT_STORAGE_CHANGE=1; shift ;;
        --accept-config-drift)    UPGRADE_ACCEPT_CONFIG_DRIFT=1; shift ;;
        --destroy-platform-data)  DESTROY_PLATFORM_DATA=1; shift ;;
```

在 `load_config` 与 `cs_merge_modules_dirs` 之后（`--with-k8s` 段之前）插入升级门禁：

```bash
# ---------------- 平台升级模式(--upgrade-operator) ----------------
if [ "${UPGRADE_OPERATOR}" = "1" ]; then
    _up_err=0
    [ "${FRESH}" = "1" ] && { err "--upgrade-operator 与 --fresh 互斥: --fresh 是破坏性覆盖安装"; _up_err=1; }
    [ "${WITH_K8S}" = "1" ] && { err "--upgrade-operator 不支持 --with-k8s"; _up_err=1; }
    [ "${SCALE_ONLY}" = "1" ] && { err "--upgrade-operator 不支持 --with-scale"; _up_err=1; }
    [ -n "${PHASE_ARG}" ] && { err "--upgrade-operator 不接受 --phase"; _up_err=1; }
    [ -n "${ONLY_HOSTS}" ] && { err "--upgrade-operator 不接受 --only"; _up_err=1; }
    [ -n "${ENABLE_PERSIST_ARG}" ] && { err "--upgrade-operator 不接受 --enable"; _up_err=1; }
    [ -n "${SKIP_ARG}" ] && { err "--upgrade-operator 不接受 --skip"; _up_err=1; }
    if [ -n "${STEPS_ARG}" ] && [ "${STEPS_ARG}" != "platform_modules" ]; then
        err "--upgrade-operator 只允许 --steps platform_modules(当前: ${STEPS_ARG})"; _up_err=1
    fi
    [ "${_up_err}" = "1" ] && exit 1

    STEPS_ARG="platform_modules"; ENABLE_ARG=""
    PLATFORM_DEPLOY_PATH="${CUBESTACK_PLATFORM_MODULES_DIR:-${REPO_ROOT}/deployments/modules}/deploy.sh"
    if [ ! -f "${PLATFORM_DEPLOY_PATH}" ]; then
        err "--upgrade-operator 需要版本树私有安装器: ${PLATFORM_DEPLOY_PATH} 不存在"
        err "  请用 --release <版本> 或挂载版本树 modules/ 后重试"
        exit 2
    fi

    export CUBESTACK_MODULE_ACTION=upgrade
    export CUBESTACK_UPGRADE_MODE=operator
    export CUBESTACK_UPGRADE_FROM_VERSION="${UPGRADE_FROM_RELEASE}"
    if [ -z "${UPGRADE_TO_RELEASE}" ]; then
        UPGRADE_TO_RELEASE="$(sed -nE 's/^RELEASE_VERSION=["'\'']?([^"'\'']+)["'\'']?$/\1/p' "${OFFLINE_FILES_ROOT}/release.env" 2>/dev/null | head -1 || true)"
    fi
    if [ -z "${UPGRADE_TO_RELEASE}" ]; then
        err "--upgrade-operator 需要 --to-release 或版本树 release.env 的 RELEASE_VERSION"
        exit 2
    fi
    export CUBESTACK_UPGRADE_TO_VERSION="${UPGRADE_TO_RELEASE}"
    export CUBESTACK_UPGRADE_BACKUP_DIR="${UPGRADE_BACKUP_DIR:-/var/lib/cubestack/upgrade-backup/$(date +%Y%m%d-%H%M%S)}"
    export CUBESTACK_UPGRADE_ALLOW_DB_MAJOR="$([ "${UPGRADE_ALLOW_DB_MAJOR}" = "1" ] && echo true || echo false)"
    export CUBESTACK_UPGRADE_ALLOW_STORAGE_CHANGE="$([ "${UPGRADE_ACCEPT_STORAGE_CHANGE}" = "1" ] && echo true || echo false)"
    export CUBESTACK_UPGRADE_ACCEPT_CONFIG_DRIFT="$([ "${UPGRADE_ACCEPT_CONFIG_DRIFT}" = "1" ] && echo true || echo false)"
    export CUBESTACK_PLATFORM_STEPS="cubestack_operator"
    export CUBESTACK_DATA_STORAGE_CLASS="${CUBESTACK_DATA_STORAGE_CLASS:-ceph-rbd-durable}"
    export CUBESTACK_DATA_RWX_STORAGE_CLASS="${CUBESTACK_DATA_RWX_STORAGE_CLASS:-cephfs-durable}"
    say "升级模式: ${UPGRADE_FROM_RELEASE:-<自动识别>} → ${UPGRADE_TO_RELEASE}; 备份目录 ${CUBESTACK_UPGRADE_BACKUP_DIR}"
fi
```

在 `resolve_run_steps` 调用之后、`--with-scale` 覆盖之前插入：

```bash
# 升级模式: platform_modules 的 REQUIRES 闭包会把 k8s_deploy/k8s_registry 拉进 RUN_STEPS,
# 升级绝不能重装基座 —— 强制裁剪为只跑适配层。
if [ "${UPGRADE_OPERATOR}" = "1" ]; then
    RUN_STEPS=(platform_modules)
fi
```

**退出码透传（contract §3）**：`lib-module.sh` 的 `run_module` 失败分支改为返回模块真实退出码：

```bash
    if bash "${script}"; then
        [ "${repeat}" = "1" ] || save_state "${key}" "done"
        ok "模块 [${key}] 完成"
        return 0
    else
        local rc=$?
        err "模块 [${key}] 执行失败(${script}, rc=${rc})"
        return "${rc}"
    fi
```

`deploy-cluster.sh` 的模块循环改为记录并透传：

```bash
FAILED=0; FAILED_RC=0
for key in "${RUN_STEPS[@]:-}"; do
    # ... 原有 NTP/pre_check 跳过逻辑保持不变 ...
    run_module "${key}"; _rc=$?
    if [ "${_rc}" -ne 0 ]; then FAILED=1; FAILED_RC="${_rc}"; break; fi
done

# ---------------- 汇总 ----------------
if [ "${FAILED}" = "1" ]; then
    warn_unhealthy_pods
    err "部署中断: 模块 ${key} 失败(rc=${FAILED_RC}; 可用 --skip ${key} 跳过或修复后重跑)"
    # 只有升级模式透传 2-5; 普通安装保持历史行为(统一 1), 避免改变既有 CI/脚本语义。
    if [ "${UPGRADE_OPERATOR:-0}" = "1" ]; then
        exit "${FAILED_RC}"
    fi
    exit 1
fi
```

在 `need_root` 与 `LOG_FILE` 初始化之后、早停 SSH 段之前插入：

```bash
# ---------------- 升级: 预检 → 备份 → 交给 release ----------------
if [ "${UPGRADE_OPERATOR}" = "1" ] && [ "${LIST}" != "1" ] && [ "${LIST_STEPS}" != "1" ]; then
    _pf=( --to-release "${CUBESTACK_UPGRADE_TO_VERSION}" --backup-dir "${CUBESTACK_UPGRADE_BACKUP_DIR}" )
    [ -n "${CUBESTACK_UPGRADE_FROM_VERSION}" ] && _pf+=( --from-release "${CUBESTACK_UPGRADE_FROM_VERSION}" )
    [ "${CUBESTACK_UPGRADE_ALLOW_DB_MAJOR}" = "true" ] && _pf+=( --allow-db-major )
    [ "${CUBESTACK_UPGRADE_ALLOW_STORAGE_CHANGE}" = "true" ] && _pf+=( --accept-storage-change )
    bash "${SCRIPT_DIR}/tools/k8s/operator-upgrade-preflight.sh" "${_pf[@]}" || exit $?
    if [ "${UPGRADE_DRY_RUN}" = "1" ]; then
        ok "预检通过(--upgrade-dry-run): 未做任何修改"
        exit 0
    fi
    bash "${SCRIPT_DIR}/tools/k8s/platform-backup.sh" create \
        --backup-dir "${CUBESTACK_UPGRADE_BACKUP_DIR}" || exit $?
    unset _pf
fi
```

在 `usage()` 中补一段（放在 `--fresh` 说明之后）：

```text
  --upgrade-operator    只升级 operator/平台组件(不碰 k8s/Ceph/节点); 与 --fresh 互斥
  --upgrade-dry-run     只做只读预检并打印计划, 不做任何修改
  --from-release <ver>  可选: 期望的当前版本(缺失时由 release 模块从 helm 读取)
  --to-release <ver>    目标版本(默认取版本树 release.env 的 RELEASE_VERSION)
  --backup-dir <dir>    升级备份目录(默认 /var/lib/cubestack/upgrade-backup/<ts>)
  --allow-db-major-upgrade  显式允许 PG/Redis major 变化(仍需独立 runbook)
  --accept-storage-change   显式接受存储变更(默认拒绝)
  --accept-config-drift     显式接受配置漂移(默认拒绝)
  --destroy-platform-data   允许 --fresh/清理路径删除平台数据 PVC(危险)
```

- [ ] **Step 4: 运行测试确认通过**

Run: `bash deployments/scripts/tools/tests/test-upgrade-operator-cli.sh`
Expected: PASS。

Run: `bash -n deployments/scripts/deploy-cluster.sh`
Expected: 无输出、rc=0。

- [ ] **Step 5: Commit**

```bash
git add deployments/scripts/deploy-cluster.sh deployments/scripts/lib-module.sh \
  deployments/scripts/tools/tests/test-upgrade-operator-cli.sh
git commit -m "feat(upgrade): add --upgrade-operator entry and plan gate"
```

---

### Task 2: 只读预检工具与数据 PVC 分类器

**Files:**
- Create: `deployments/scripts/tools/k8s/operator-upgrade-preflight.sh`
- Create: `deployments/scripts/tools/k8s/platform-data-pvcs.py`
- Test: `deployments/scripts/tools/tests/test-operator-upgrade-preflight.sh`
- Test: `deployments/scripts/tools/tests/test-platform-data-pvcs.sh`

**Interfaces:**
- Produces: `operator-upgrade-preflight.sh` CLI：
  `--from-release <ver> --to-release <ver> --backup-dir <dir> [--allow-db-major] [--accept-storage-change]`；
  退出码 `0|2|3|4|5`；写 `<backup-dir>/preflight.json`。
- Produces: `platform-data-pvcs.py`：
  `--list-data` / `--list-protected` / `--list-data-json`，stdin 读 `kubectl get pvc -A -o json`。
- Produces（纯函数，供测试抽取）：
  `image_major <ref|tag>`、`db_major_blockers <live_pg> <target_pg> <live_redis> <target_redis> <allow>`、
  `storage_change_blockers <live_sc> <target_sc> <live_size> <target_size> <live_am> <target_am> <allow>`。

- [ ] **Step 1: 写失败测试（分类器 + 纯函数）**

```bash
#!/bin/bash
# test-platform-data-pvcs.sh — 数据 PVC 分类器
set -uo pipefail
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../../.." && pwd)"
PY="${REPO_ROOT}/deployments/scripts/tools/k8s/platform-data-pvcs.py"
TMP="$(mktemp -d)"; trap 'rm -rf "${TMP}"' EXIT
fail=0
chk() { if [ "$2" = "$3" ]; then echo "  ok  $1"; else echo "  FAIL $1: 期望[$2] 实际[$3]"; fail=1; fi; }

cat > "${TMP}/pvc.json" <<'JSON'
{"items":[
 {"metadata":{"namespace":"cubestack-system","name":"cuberouter-postgres-1","labels":{}}},
 {"metadata":{"namespace":"cubestack-system","name":"cuberouter-redis-0","labels":{}}},
 {"metadata":{"namespace":"cubestack-system","name":"cubepilot-api-data","labels":{}}},
 {"metadata":{"namespace":"cubestack-system","name":"app-cache","labels":{"cubestack.io/data":"true"}}},
 {"metadata":{"namespace":"kube-system","name":"registry-pvc","labels":{}}},
 {"metadata":{"namespace":"default","name":"scratch","labels":{}}}
]}
JSON

echo "== 数据 PVC =="
chk "data list" \
  "cubestack-system/cuberouter-postgres-1
cubestack-system/cuberouter-redis-0
cubestack-system/cubepilot-api-data
cubestack-system/app-cache" \
  "$(python3 "${PY}" --list-data < "${TMP}/pvc.json")"

echo "== 受保护 PVC(含 registry) =="
chk "protected list" \
  "cubestack-system/cuberouter-postgres-1
cubestack-system/cuberouter-redis-0
cubestack-system/cubepilot-api-data
cubestack-system/app-cache
kube-system/registry-pvc" \
  "$(python3 "${PY}" --list-protected < "${TMP}/pvc.json")"

echo "== JSON 明细(ns,name,sc,accessModes,size,phase) =="
chk "普通 PVC 不是数据" "" "$(python3 "${PY}" --list-data-json < "${TMP}/pvc.json" | grep scratch || true)"
chk "字段数" "6" "$(python3 "${PY}" --list-data-json < "${TMP}/pvc.json" | head -1 | awk -F'\t' '{print NF}')"

exit "${fail}"
```

```bash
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

exit "${fail}"
```

- [ ] **Step 2: 运行确认失败**

Run: `bash deployments/scripts/tools/tests/test-platform-data-pvcs.sh`
Expected: FAIL（脚本不存在）。

Run: `bash deployments/scripts/tools/tests/test-operator-upgrade-preflight.sh`
Expected: FAIL（工具不存在）。

- [ ] **Step 3: 实现 `platform-data-pvcs.py`**

```python
#!/usr/bin/env python3
"""平台数据 PVC 分类器。

输入: kubectl get pvc -A -o json (stdin)
输出:
  --list-data          每行 ns/name
  --list-protected     每行 ns/name (含 kube-system/registry-pvc)
  --list-data-json     TSV: ns, name, storageClassName, accessModes, size, phase
"""
import argparse
import json
import re
import sys

NAME_PATTERNS = (
    re.compile(r"^cuberouter-postgres-"),
    re.compile(r"^cuberouter-redis-"),
    re.compile(r"^cubepilot-api-data$"),
)


def is_data(pvc: dict) -> bool:
    meta = pvc.get("metadata") or {}
    name = meta.get("name") or ""
    labels = meta.get("labels") or {}
    if labels.get("cubestack.io/data") == "true":
        return True
    return any(p.match(name) for p in NAME_PATTERNS)


def is_protected(pvc: dict) -> bool:
    meta = pvc.get("metadata") or {}
    if meta.get("namespace") == "kube-system" and meta.get("name") == "registry-pvc":
        return True
    return is_data(pvc)


def rows(doc: dict):
    for pvc in doc.get("items") or []:
        meta = pvc.get("metadata") or {}
        spec = pvc.get("spec") or {}
        status = pvc.get("status") or {}
        yield pvc, meta, spec, status


def main() -> int:
    ap = argparse.ArgumentParser()
    group = ap.add_mutually_exclusive_group(required=True)
    group.add_argument("--list-data", action="store_true")
    group.add_argument("--list-protected", action="store_true")
    group.add_argument("--list-data-json", action="store_true")
    args = ap.parse_args()

    try:
        doc = json.load(sys.stdin)
    except Exception as exc:  # noqa: BLE001 - CLI 边界
        print(f"invalid PVC JSON: {exc}", file=sys.stderr)
        return 1
    if not isinstance(doc, dict) or "items" not in doc:
        print("invalid PVC JSON: missing items[]", file=sys.stderr)
        return 1

    for pvc, meta, spec, status in rows(doc):
        ns, name = meta.get("namespace", ""), meta.get("name", "")
        if args.list_data and is_data(pvc):
            print(f"{ns}/{name}")
        elif args.list_protected and is_protected(pvc):
            print(f"{ns}/{name}")
        elif args.list_data_json and is_data(pvc):
            sc = spec.get("storageClassName") or ""
            am = ",".join(spec.get("accessModes") or [])
            size = ((spec.get("resources") or {}).get("requests") or {}).get("storage") or ""
            phase = status.get("phase") or ""
            print("\t".join((ns, name, sc, am, size, phase)))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
```

- [ ] **Step 4: 实现 `operator-upgrade-preflight.sh`**

```bash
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
    local blockers="" l t
    [ -n "${tgt_sc}" ] && [ "${live_sc}" != "${tgt_sc}" ] \
        && blockers+="storageClass ${live_sc:-<default>}->${tgt_sc}; "
    [ -n "${tgt_am}" ] && [ "${live_am}" != "${tgt_am}" ] \
        && blockers+="accessModes ${live_am}->${tgt_am}; "
    l="${live_size%Gi}"; t="${tgt_size%Gi}"
    if [[ "${l}" =~ ^[0-9]+$ && "${t}" =~ ^[0-9]+$ ]] && [ "${t}" -lt "${l}" ]; then
        blockers+="size shrink ${live_size}->${tgt_size}; "
    fi
    [ -z "${blockers}" ] && return 0
    if [ "${allow}" = "true" ]; then
        printf 'ALLOW %s\n' "${blockers}"; return 0
    fi
    printf 'BLOCK %s\n' "${blockers}" >&2
    return 3
}

# ---- 环境/工具 ----
command -v helm >/dev/null 2>&1 || run_err "缺少 helm"
python3 -c 'import yaml' >/dev/null 2>&1 || run_err "缺少 PyYAML(python3-yaml): 升级预检与 release 模块都依赖它"
[ -d "${OFFLINE}" ] || blocked "版本树 offline-files 不存在: ${OFFLINE}"
[ -f "${MANIFEST}" ] || blocked "release.yaml 不存在: ${MANIFEST}"
[ -f "${OFFLINE}/release.env" ] || blocked "release.env 不存在: ${OFFLINE}/release.env"

TARGET_VERSION="$(sed -nE 's/^RELEASE_VERSION=["'\'']?([^"'\'']+)["'\'']?$/\1/p' "${OFFLINE}/release.env" | head -1)"
[ -n "${TO}" ] || TO="${TARGET_VERSION}"
[ "${TO}" = "${TARGET_VERSION}" ] \
    || blocked "--to-release=${TO} 与版本树 release.env RELEASE_VERSION=${TARGET_VERSION} 不一致"
CHART_TGZ="$(find "${CHART_DIR}" -maxdepth 1 -name '*.tgz' -print -quit 2>/dev/null || true)"
[ -n "${CHART_TGZ}" ] || blocked "operator chart 缺失: ${CHART_DIR}/*.tgz"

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
tar -xzf "${CHART_TGZ}" -C "${_work}"
while IFS= read -r crd; do
    if ! cat "${crd}" | SSH "${K}" apply --server-side --dry-run=server --force-conflicts -f - >/dev/null 2>&1; then
        blocked "目标 CRD server-side dry-run 失败: ${crd#"${_work}"/}"
    fi
done < <(find "${_work}" -type f -path '*/crds/*.yaml' | sort)

# ---- 存储 ----
PVC_JSON="$(SSH "${K}" get pvc -A -o json 2>/dev/null || true)"
[ -n "${PVC_JSON}" ] || blocked "无法读取 PVC 列表(kubectl get pvc -A 失败)"
DATA_ROWS="$(printf '%s' "${PVC_JSON}" | python3 "${SCRIPT_DIR}/platform-data-pvcs.py" --list-data-json)"
LIVE_STORAGE="$(printf '%s' "${CSC_JSON}" | python3 -c '
import json,sys
d=json.load(sys.stdin)["items"][0]
v=(((d.get("spec") or {}).get("components") or {}).get("cuberouter") or {}).get("values") or {}
pg=v.get("postgresql") or {}; rd=v.get("redis") or {}; p=rd.get("persistence") or {}
print("|".join(str(x or "") for x in (pg.get("storageClassName"), pg.get("storage"), p.get("storageClassName"), p.get("size"))))
')"
IFS='|' read -r LIVE_PG_SC LIVE_PG_SIZE LIVE_REDIS_SC LIVE_REDIS_SIZE <<<"${LIVE_STORAGE}"

while IFS=$'\t' read -r ns name sc am size phase; do
    [ -n "${name}" ] || continue
    [ "${phase}" = "Bound" ] || blocked "数据 PVC 未 Bound: ${ns}/${name} (${phase})"
    if [ -z "${sc}" ]; then
        sc="$(SSH "${K}" get sc -o json 2>/dev/null | python3 -c '
import json,sys
for i in json.load(sys.stdin).get("items",[]):
    ann=(i.get("metadata") or {}).get("annotations") or {}
    if ann.get("storageclass.kubernetes.io/is-default-class")=="true":
        print((i.get("metadata") or {}).get("name","")); break
')"
    fi
    [ -n "${sc}" ] || blocked "数据 PVC 没有 StorageClass 且集群无默认 SC: ${ns}/${name}"
    SSH "${K}" get sc "${sc}" >/dev/null 2>&1 || blocked "数据 PVC 的 SC 不存在: ${ns}/${name} -> ${sc}"
    case "${sc}" in
        *local-path*) confirm "数据 PVC 落在 local-path: ${ns}/${name} (${sc}); 需迁移到 Ceph 后升级";;
    esac
done <<<"${DATA_ROWS}"

TARGET_STORAGE="$(helm show values "${CHART_TGZ}" 2>/dev/null | python3 -c '
import sys,yaml
d=yaml.safe_load(sys.stdin) or {}
pg=d.get("postgresql") or {}; p=((d.get("redis") or {}).get("persistence") or {})
print("|".join(str(x or "") for x in (pg.get("storageClassName"), pg.get("storage"), p.get("storageClassName"), p.get("size"))))
')"
IFS='|' read -r TGT_PG_SC TGT_PG_SIZE TGT_REDIS_SC TGT_REDIS_SIZE <<<"${TARGET_STORAGE}"
storage_change_blockers "${LIVE_PG_SC}" "${TGT_PG_SC}" "${LIVE_PG_SIZE}" "${TGT_PG_SIZE}" "" "" "${ACCEPT_STORAGE_CHANGE}" \
    || exit $?
storage_change_blockers "${LIVE_REDIS_SC}" "${TGT_REDIS_SC}" "${LIVE_REDIS_SIZE}" "${TGT_REDIS_SIZE}" "" "" "${ACCEPT_STORAGE_CHANGE}" \
    || exit $?

# ---- 数据库 major ----
PG_IMAGE="$(SSH "${K}" get clusters.postgresql.cnpg.io -n "${NS}" -o json 2>/dev/null | python3 -c '
import json,sys
try: items=json.load(sys.stdin).get("items",[])
except Exception: items=[]
for i in items:
    img=((i.get("spec") or {}).get("imageName") or "")
    if img: print(img); break
')"
REDIS_IMAGE="$(SSH "${K}" get redisreplications.redis.redis.opstreelabs.in -n "${NS}" -o json 2>/dev/null | python3 -c '
import json,sys
try: items=json.load(sys.stdin).get("items",[])
except Exception: items=[]
for i in items:
    img=(((i.get("spec") or {}).get("kubernetesConfig") or {}).get("image") or "")
    if img: print(img); break
')"
TGT_PG_TAG="$(python3 - "${MANIFEST}" <<'PY'
import sys,yaml
d=yaml.safe_load(open(sys.argv[1])) or {}
for i in ((d.get("components") or {}).get("cuberouter") or {}).get("images") or []:
    if i.get("name")=="postgresql":
        print(i.get("tag","")); break
PY
)"
TGT_REDIS_TAG="$(python3 - "${MANIFEST}" <<'PY'
import sys,yaml
d=yaml.safe_load(open(sys.argv[1])) or {}
for i in ((d.get("components") or {}).get("cuberouter") or {}).get("images") or []:
    if i.get("name")=="redis":
        print(i.get("tag","")); break
PY
)"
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
mkdir -p "${BACKUP_DIR}" || run_err "无法创建备份目录: ${BACKUP_DIR}"
[ -w "${BACKUP_DIR}" ] || run_err "备份目录不可写: ${BACKUP_DIR}"
AVAIL_KB="$(df -Pk "${BACKUP_DIR}" | awk 'NR==2{print $4}')"
NEED_KB="${CUBESTACK_UPGRADE_MIN_BACKUP_KB:-1048576}"   # 默认 1GiB 下限; 实际大小由备份工具复核
[ "${AVAIL_KB}" -ge "${NEED_KB}" ] \
    || run_err "备份目录空间不足: 可用 ${AVAIL_KB}KiB, 需要至少 ${NEED_KB}KiB"

# ---- 报告 ----
python3 - "${BACKUP_DIR}/preflight.json" "${FROM}" "${TO}" "${NS}" "${RELEASE}" "${CSC_NAME}" \
    "${INSTALLED}" "${PG_IMAGE}" "${TGT_PG_TAG}" "${REDIS_IMAGE}" "${TGT_REDIS_TAG}" <<'PY'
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
```

- [ ] **Step 5: 运行测试确认通过**

Run: `bash deployments/scripts/tools/tests/test-platform-data-pvcs.sh`
Expected: PASS。

Run: `bash deployments/scripts/tools/tests/test-operator-upgrade-preflight.sh`
Expected: PASS。

Run: `bash -n deployments/scripts/tools/k8s/operator-upgrade-preflight.sh`
Expected: rc=0。

- [ ] **Step 6: Commit**

```bash
git add deployments/scripts/tools/k8s/operator-upgrade-preflight.sh \
  deployments/scripts/tools/k8s/platform-data-pvcs.py \
  deployments/scripts/tools/tests/test-operator-upgrade-preflight.sh \
  deployments/scripts/tools/tests/test-platform-data-pvcs.sh
git commit -m "feat(upgrade): add read-only operator upgrade preflight"
```

---

### Task 3: 备份工具与 `platform_backup` 模块

**Files:**
- Create: `deployments/scripts/tools/k8s/platform-backup.sh`
- Create: `deployments/scripts/modules/03_addon/18_platform_backup.sh`
- Test: `deployments/scripts/tools/tests/test-platform-backup.sh`

**Interfaces:**
- Produces: `platform-backup.sh create --backup-dir <dir>` / `verify --backup-dir <dir>`；
  退出码 `0|4|5`；目录结构见 contract §4。
- Produces: 模块 `platform_backup`（`DEFAULT: 0`、`REPEAT: 1`），只在升级 action 下执行备份；
  供 `--steps platform_backup` 单独使用；升级主流程由 `deploy-cluster.sh` 直接调用工具，保证
  “预检 → 备份 → release”顺序。
- Consumes: `platform-data-pvcs.py`（Task 2）。

- [ ] **Step 1: 写失败测试**

```bash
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
```

- [ ] **Step 2: 运行确认失败**

Run: `bash deployments/scripts/tools/tests/test-platform-backup.sh`
Expected: FAIL（工具不存在）。

- [ ] **Step 3: 实现 `platform-backup.sh`**

```bash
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
    h = hashlib.sha256(open(path, "rb").read()).hexdigest()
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

init_remote_kubectl >/dev/null 2>&1 || { err "无法建立集群访问"; exit 5; }
sync_kubeconfig >/dev/null 2>&1 || { err "无法同步 kubeconfig(helm 需要本地集群访问)"; exit 5; }
mkdir -p "${BACKUP_DIR}"/{cluster,crds,storage,database}
backup_clear_ready "${BACKUP_DIR}"
FILES_TSV="${BACKUP_DIR}/.files.tsv"
: > "${FILES_TSV}"

record() {  # record <abs-file> <relative-path>
    local f="$1" rel="$2" size
    size="$(stat -c%s "${f}")"
    printf '%s\t%s\t%s\n' "${rel}" "$(backup_file_digest "${f}")" "${size}" >> "${FILES_TSV}"
}

kb() { SSH "${K}" "$@"; }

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
import json, os, sys
root, files_tsv, frm, to, ns, release = sys.argv[1:7]
files = []
for line in open(files_tsv, encoding="utf-8"):
    rel, sha, size = line.rstrip("\n").split("\t")
    files.append({"path": rel, "sha256": sha, "size": int(size)})
meta = {
    "createdAt": __import__("datetime").datetime.now(__import__("datetime").timezone.utc).isoformat(),
    "fromVersion": frm, "toVersion": to,
    "namespace": ns, "release": release,
    "operatorChart": "",
    "files": sorted(files, key=lambda x: x["path"]),
}
json.dump(meta, open(os.path.join(root, "meta.json"), "w"), indent=2, sort_keys=True)
PY
backup_verify_manifest "${BACKUP_DIR}" || exit 5
backup_mark_ready "${BACKUP_DIR}"
ok "备份完成: ${BACKUP_DIR}(READY)"
```

模块 `18_platform_backup.sh`：

```bash
#!/bin/bash
# ============================================================
# MODULE: platform_backup
# DESC: 平台升级前备份(预检+控制面/DB); 仅供 --steps platform_backup 或升级流程使用
# PHASE: addon
# DEFAULT: 0
# REPEAT: 1
# REQUIRES: k8s_deploy
# 说明: 正常全量安装不执行; 升级主流程由 deploy-cluster.sh 直接调用 platform-backup.sh,
#       本模块是单独重跑备份/校验的便捷入口。
# ============================================================
set -euo pipefail
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/../../lib-common.sh"
load_config

ACTION="${CUBESTACK_MODULE_ACTION:-install}"
[ "${ACTION}" = "upgrade" ] || { say "非升级模式(action=${ACTION}), 跳过 platform_backup"; exit 0; }
[ -n "${CUBESTACK_UPGRADE_BACKUP_DIR:-}" ] \
    || { err "缺少 CUBESTACK_UPGRADE_BACKUP_DIR"; exit 5; }

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
exec bash "${SCRIPT_DIR}/../../tools/k8s/platform-backup.sh" create \
    --backup-dir "${CUBESTACK_UPGRADE_BACKUP_DIR}"
```

- [ ] **Step 4: 运行测试确认通过**

Run: `bash deployments/scripts/tools/tests/test-platform-backup.sh`
Expected: PASS。

Run: `bash -n deployments/scripts/tools/k8s/platform-backup.sh`
Run: `bash -n deployments/scripts/modules/03_addon/18_platform_backup.sh`
Expected: rc=0。

- [ ] **Step 5: Commit**

```bash
git add deployments/scripts/tools/k8s/platform-backup.sh \
  deployments/scripts/modules/03_addon/18_platform_backup.sh \
  deployments/scripts/tools/tests/test-platform-backup.sh
git commit -m "feat(upgrade): add platform backup tool and module"
```

---

### Task 4: `54_platform_modules` 传递升级步骤、环境与退出码

**Files:**
- Modify: `deployments/scripts/modules/03_addon/54_platform_modules.sh`（`_platform_action` 段 ~117-128 与私有 deploy.sh 调用段）
- Modify: `deployments/scripts/tools/tests/test-platform-modules-adapter.sh`（生命周期动作段）

**Interfaces:**
- Consumes: `CUBESTACK_PLATFORM_STEPS`（逗号分隔，空=私有默认集合）。
- Produces: 调用 `deploy.sh --upgrade --steps <CUBESTACK_PLATFORM_STEPS>`；未设置时只传 `--upgrade`。
- Produces: 所有 `CUBESTACK_UPGRADE_*` 变量原样传给私有层（已被 `set -a` 覆盖，但需显式保证）。
- Produces: **私有 `deploy.sh` 的退出码 2-5 原样返回**（契约 §3）；其他非 0 归一为 1。
  这是 installer → release 退出码链路的关键一环，缺了它上游 `run_module → deploy-cluster`
  的透传只能看到 1。

- [ ] **Step 1: 写失败测试（追加到现有测试）**

在 `test-platform-modules-adapter.sh` 的“④ 生命周期动作转交”后追加：

```bash
: > "${TMP}/dump.txt"
run_adapter "${TMP}/dump.txt" CUBESTACK_MODULE_ACTION=upgrade CUBESTACK_PLATFORM_STEPS=cubestack_operator >/dev/null 2>&1
chk "upgrade + steps → --upgrade --steps cubestack_operator" \
    "--upgrade --steps cubestack_operator" "$(dumpval args)"

: > "${TMP}/dump.txt"
run_adapter "${TMP}/dump.txt" CUBESTACK_MODULE_ACTION=upgrade \
    CUBESTACK_UPGRADE_BACKUP_DIR=/tmp/backup CUBESTACK_UPGRADE_ALLOW_DB_MAJOR=true >/dev/null 2>&1
chk "upgrade env 透传 backup dir" "/tmp/backup" "$(dumpval CUBESTACK_UPGRADE_BACKUP_DIR)"
chk "upgrade env 透传 allow db major" "true" "$(dumpval CUBESTACK_UPGRADE_ALLOW_DB_MAJOR)"
```

并在夹具 `deploy.sh` 的 dump 列表中补：

```bash
    printf 'CUBESTACK_UPGRADE_BACKUP_DIR=%s\n' "${CUBESTACK_UPGRADE_BACKUP_DIR:-}"
    printf 'CUBESTACK_UPGRADE_ALLOW_DB_MAJOR=%s\n' "${CUBESTACK_UPGRADE_ALLOW_DB_MAJOR:-}"
```

并把夹具 `deploy.sh` 的结尾改为可控退出码：

```bash
exit "${ADAPTER_RC:-0}"
```

追加退出码透传用例：

```bash
: > "${TMP}/dump.txt"
run_adapter "${TMP}/dump.txt" CUBESTACK_MODULE_ACTION=upgrade ADAPTER_RC=4 >/dev/null 2>&1; rc=$?
chk "upgrade rc=4 原样透传" "4" "${rc}"
run_adapter "${TMP}/dump.txt" CUBESTACK_MODULE_ACTION=upgrade ADAPTER_RC=7 >/dev/null 2>&1; rc=$?
chk "非契约 rc=7 归一为 1" "1" "${rc}"
```

- [ ] **Step 2: 运行确认失败**

Run: `bash deployments/scripts/tools/tests/test-platform-modules-adapter.sh`
Expected: FAIL（`args` 只有 `--upgrade`，缺 `--steps`；env 未出现在 dump；`ADAPTER_RC=4` 被压成 1）。

- [ ] **Step 3: 实现透传**

```bash
_platform_action="${CUBESTACK_MODULE_ACTION:-install}"
case "${_platform_action}" in
    uninstall) _platform_args=(--uninstall) ;;
    upgrade)   _platform_args=(--upgrade) ;;
    install|*) _platform_args=() ;;
esac

# 升级步骤白名单由 installer 决定: 默认只跑 cubestack_operator, 不跑 dev_lab/model_images。
if [ "${_platform_action}" = "upgrade" ] && [ -n "${CUBESTACK_PLATFORM_STEPS:-}" ]; then
    _platform_args+=( --steps "${CUBESTACK_PLATFORM_STEPS}" )
fi

# 升级契约变量必须显式导出给私有层(即使父进程只设置了未 export 的版本)。
for _v in CUBESTACK_UPGRADE_FROM_VERSION CUBESTACK_UPGRADE_TO_VERSION \
          CUBESTACK_UPGRADE_BACKUP_DIR CUBESTACK_UPGRADE_ALLOW_DB_MAJOR \
          CUBESTACK_UPGRADE_ALLOW_STORAGE_CHANGE CUBESTACK_UPGRADE_ACCEPT_CONFIG_DRIFT \
          CUBESTACK_DATA_STORAGE_CLASS CUBESTACK_DATA_RWX_STORAGE_CLASS; do
    [ -n "${!_v:-}" ] && export "${_v?}"
done

say "调用私有平台安装器: ${PLATFORM_DEPLOY} ${_platform_args[*]:-}(action=${_platform_action})"
_rc=0
( cd "${PLATFORM_DIR}" && bash "${PLATFORM_DEPLOY}" ${_platform_args[@]+"${_platform_args[@]}"} ) || _rc=$?
if [ "${_rc}" -ne 0 ]; then
    err "私有平台安装器失败: ${PLATFORM_DEPLOY}(rc=${_rc})"
    # 契约 §3: 2=预检阻塞 3=需确认 4=缺备份 5=升级失败; 其他非 0 归一为 1。
    [ "${_rc}" -ge 2 ] && [ "${_rc}" -le 5 ] || _rc=1
    exit "${_rc}"
fi
ok "私有平台安装器完成(${PLATFORM_DEPLOY})"
exit 0
```

- [ ] **Step 4: 运行测试确认通过**

Run: `bash deployments/scripts/tools/tests/test-platform-modules-adapter.sh`
Expected: PASS。

- [ ] **Step 5: Commit**

```bash
git add deployments/scripts/modules/03_addon/54_platform_modules.sh \
  deployments/scripts/tools/tests/test-platform-modules-adapter.sh
git commit -m "feat(upgrade): pass upgrade steps and env to release installer"
```

---

### Task 5: `--fresh` 数据闸与 Ceph 清理数据保护

**Files:**
- Modify: `deployments/scripts/deploy-cluster.sh`（`--fresh` 后、模块循环前调用数据闸）
- Modify: `deployments/scripts/tools/k8s/ceph-cleanup.sh`（参数、`delete-cluster`/`all` 分支、保护函数）
- Test: `deployments/scripts/tools/tests/test-platform-data-guard.sh`（新建）
- Test: `deployments/scripts/tools/tests/test-ceph-cleanup-protect.sh`（新建）

**Interfaces:**
- Produces: `platform_data_guard` 函数（放 `lib-common.sh` 或新 `tools/k8s/platform-data-guard.sh`，二者择一；
  本计划放 `lib-common.sh`，供 `deploy-cluster.sh` 直接调用）。
- Produces: `ceph-cleanup.sh --delete-platform-data`；未显式给该参数时，检测到数据 PVC 直接退出 3，不做任何修改。
- Consumes: `platform-data-pvcs.py`（Task 2）。

- [ ] **Step 1: 写失败测试**

```bash
#!/bin/bash
# test-platform-data-guard.sh — --fresh 数据闸
set -uo pipefail
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../../.." && pwd)"
TMP="$(mktemp -d)"; trap 'rm -rf "${TMP}"' EXIT
fail=0
chk() { if [ "$2" = "$3" ]; then echo "  ok  $1"; else echo "  FAIL $1: 期望[$2] 实际[$3]"; fail=1; fi; }
chk_contains() { if [[ "$3" == *"$2"* ]]; then echo "  ok  $1"; else echo "  FAIL $1: 未包含 [$2]"; fail=1; fi; }

cat > "${TMP}/pvc.json" <<'JSON'
{"items":[
 {"metadata":{"namespace":"cubestack-system","name":"cuberouter-postgres-1","labels":{}}},
 {"metadata":{"namespace":"kube-system","name":"registry-pvc","labels":{}}}
]}
JSON

run() {
    bash -c '
      source "$1" >/dev/null 2>&1
      PLATFORM_DATA_PVC_JSON="$2" \
      platform_data_guard "$3"
    ' _ "${REPO_ROOT}/deployments/scripts/lib-common.sh" "${TMP}/pvc.json" "$1" 2>&1
}

echo "== ① 检测到数据 PVC + 未确认 → 拒绝 =="
out="$(run 0)"; rc=$?
chk "rc=3" "3" "${rc}"
chk_contains "提示升级入口" "--upgrade-operator" "${out}"
chk_contains "提示显式销毁" "--destroy-platform-data" "${out}"

echo "== ② 显式确认 → 放行 =="
run 1 >/dev/null 2>&1; chk "rc=0" "0" "$?"

echo "== ③ 无数据 PVC → 放行 =="
printf '{"items":[]}' > "${TMP}/empty.json"
bash -c '
  source "$1" >/dev/null 2>&1
  PLATFORM_DATA_PVC_JSON="$2" platform_data_guard 0
' _ "${REPO_ROOT}/deployments/scripts/lib-common.sh" "${TMP}/empty.json" >/dev/null 2>&1
chk "rc=0" "0" "$?"

exit "${fail}"
```

```bash
#!/bin/bash
# test-ceph-cleanup-protect.sh — ceph-cleanup 数据 PVC 保护
set -uo pipefail
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../../.." && pwd)"
TOOL="${REPO_ROOT}/deployments/scripts/tools/k8s/ceph-cleanup.sh"
# 被测函数用 SCRIPT_DIR 定位 platform-data-pvcs.py
export SCRIPT_DIR="${REPO_ROOT}/deployments/scripts/tools/k8s"
TMP="$(mktemp -d)"; trap 'rm -rf "${TMP}"' EXIT
fail=0
chk() { if [ "$2" = "$3" ]; then echo "  ok  $1"; else echo "  FAIL $1: 期望[$2] 实际[$3]"; fail=1; fi; }
chk_contains() { if [[ "$3" == *"$2"* ]]; then echo "  ok  $1"; else echo "  FAIL $1: 未包含 [$2]"; fail=1; fi; }

sed -n '/^_platform_data_guard_from_json() {/,/^}/p' "${TOOL}" > "${TMP}/fn.sh"
cat > "${TMP}/stub.sh" <<'EOS'
err() { echo "ERR $*" >&2; }
warn() { echo "WARN $*" >&2; }
say() { :; }
EOS
run() { bash -c 'source "$1"; source "$2"; shift 2; _platform_data_guard_from_json "$@"' _ "${TMP}/stub.sh" "${TMP}/fn.sh" "$@"; }

cat > "${TMP}/pvc.json" <<'JSON'
{"items":[{"metadata":{"namespace":"cubestack-system","name":"cuberouter-postgres-1","labels":{}}}]}
JSON
chk_contains "检测到数据 PVC 提示" "cuberouter-postgres-1" "$(run "${TMP}/pvc.json" 0 2>&1)"
run "${TMP}/pvc.json" 0 >/dev/null 2>&1; chk "未确认 rc=3" "3" "$?"
run "${TMP}/pvc.json" 1 >/dev/null 2>&1; chk "已确认 rc=0" "0" "$?"

exit "${fail}"
```

- [ ] **Step 2: 运行确认失败**

Run: `bash deployments/scripts/tools/tests/test-platform-data-guard.sh`
Expected: FAIL（`platform_data_guard` 未定义）。

Run: `bash deployments/scripts/tools/tests/test-ceph-cleanup-protect.sh`
Expected: FAIL（`_platform_data_guard_from_json` 未定义）。

- [ ] **Step 3: 实现 `platform_data_guard`（`lib-common.sh`）**

```bash
# platform_data_guard <allow_destroy:0|1>
# 返回: 0=可继续; 3=检测到数据 PVC 且未显式确认
# 说明: 集群不可达时返回 0（新容器/首次覆盖安装的正常场景），由后续模块自行处理。
platform_data_guard() {
    local allow="${1:-0}" json csc_json protected csc_count
    [ "${allow}" = "1" ] && return 0
    json="${PLATFORM_DATA_PVC_JSON:-}"
    csc_json="${PLATFORM_CSC_JSON:-}"
    if [ -z "${json}" ]; then
        # 只在集群可达时查询; 失败不阻断（与 --fresh 在全新容器上的行为一致）。
        if ! init_remote_kubectl >/dev/null 2>&1; then
            vlog "platform_data_guard: 集群不可达, 跳过数据 PVC 检测"
            return 0
        fi
        json="$(SSH "${K}" get pvc -A -o json 2>/dev/null || true)"
        csc_json="$(SSH "${K}" get csc -A -o json 2>/dev/null || true)"
        [ -n "${json}" ] || return 0
    fi
    csc_count="$(printf '%s' "${csc_json}" | python3 -c 'import json,sys; print(len(json.load(sys.stdin).get("items",[])))' 2>/dev/null || echo 0)"
    protected="$(printf '%s' "${json}" | python3 "${SCRIPT_DIR}/tools/k8s/platform-data-pvcs.py" --list-data 2>/dev/null || true)"
    [ -n "${protected}" ] || [ "${csc_count}" -gt 0 ] || return 0
    err "检测到平台实例/平台数据, 拒绝执行破坏性覆盖/清理:"
    [ "${csc_count}" -gt 0 ] && err "  CubeStackCluster: ${csc_count} 个"
    [ -n "${protected}" ] && printf '%s\n' "${protected}" | while IFS= read -r _p; do [ -n "${_p}" ] && err "  ${_p}"; done
    err "  升级请使用: deploy-cluster.sh --upgrade-operator"
    err "  确认要销毁这些数据请显式加: --destroy-platform-data"
    return 3
}
```

在 `deploy-cluster.sh` 的 `--fresh` 处理之后、模块循环之前调用：

```bash
if [ "${FRESH}" = "1" ] && [ "${UPGRADE_OPERATOR}" != "1" ]; then
    platform_data_guard "${DESTROY_PLATFORM_DATA}" || exit $?
fi
# --destroy-platform-data 必须贯穿到 ceph-cleanup(它可能由 k8s_deploy 的优雅覆盖间接调用)。
[ "${DESTROY_PLATFORM_DATA}" = "1" ] && export CEPH_CLEANUP_DELETE_PLATFORM_DATA=1
```

- [ ] **Step 4: 实现 `ceph-cleanup.sh` 保护**

新增参数解析（环境变量是 `deploy-cluster.sh --destroy-platform-data` 的传递通道）：

```bash
DELETE_PLATFORM_DATA="${CEPH_CLEANUP_DELETE_PLATFORM_DATA:-0}"
...
        --delete-platform-data) DELETE_PLATFORM_DATA=1; shift ;;
```

新增纯函数（便于测试）：

```bash
_platform_data_guard_from_json() {  # <json-file> <allow:0|1>
    local json_file="$1" allow="${2:-0}" protected
    [ "${allow}" = "1" ] && return 0
    protected="$(python3 "${SCRIPT_DIR}/platform-data-pvcs.py" --list-data < "${json_file}" 2>/dev/null || true)"
    [ -n "${protected}" ] || return 0
    err "检测到平台数据 PVC, 拒绝销毁 Ceph:"
    printf '%s\n' "${protected}" | while IFS= read -r _p; do [ -n "${_p}" ] && err "  ${_p}"; done
    err "  确认要删除平台数据请显式加 --delete-platform-data"
    return 3
}

_assert_platform_data_safe() {
    [ "${DELETE_PLATFORM_DATA}" = "1" ] && return 0
    local tmp rc=0
    tmp="$(mktemp)"
    if ! SSH_N "${K}" get pvc -A -o json > "${tmp}" 2>/dev/null; then
        rm -f "${tmp}"; return 0
    fi
    _platform_data_guard_from_json "${tmp}" "${DELETE_PLATFORM_DATA}" || rc=$?
    rm -f "${tmp}"
    return "${rc}"
}
```

在 `case "${ACTION}"` 中：

```bash
    delete-cluster) KEEP_PVCS=0; _assert_platform_data_safe || exit $?; delete_cluster ;;
    # stop-consumers 默认也会删 Bound 的 ceph PVC(除非 --keep-pvcs); 同样保护数据面。
    stop-consumers)
        [ "${KEEP_PVCS}" = "1" ] || _assert_platform_data_safe || exit $?
        stop_consumers ;;
    all)            KEEP_PVCS=0; _assert_platform_data_safe || exit $?; cleanup_all ;;
```

在 `usage()` 中补：

```text
  --delete-platform-data                               # 危险: 允许 --delete-cluster/--all 删除平台数据 PVC
```

- [ ] **Step 5: 运行测试确认通过**

Run: `bash deployments/scripts/tools/tests/test-platform-data-guard.sh`
Expected: PASS。

Run: `bash deployments/scripts/tools/tests/test-ceph-cleanup-protect.sh`
Expected: PASS。

Run: `bash -n deployments/scripts/lib-common.sh`
Run: `bash -n deployments/scripts/tools/k8s/ceph-cleanup.sh`
Expected: rc=0。

- [ ] **Step 6: Commit**

```bash
git add deployments/scripts/lib-common.sh \
  deployments/scripts/deploy-cluster.sh \
  deployments/scripts/tools/k8s/ceph-cleanup.sh \
  deployments/scripts/tools/tests/test-platform-data-guard.sh \
  deployments/scripts/tools/tests/test-ceph-cleanup-protect.sh
git commit -m "feat(upgrade): guard platform data PVCs on overwrite and ceph cleanup"
```

---

### Task 6: CI 注册、文档与 Phase 1 验收

**Files:**
- Modify: `.github/workflows/ci-validate.yml`
- Modify: `docs/cluster-upgrade-path.md`（顶部指向 operator 升级）
- Create: `docs/operator-upgrade.md`（Phase 1 运维 runbook）
- Modify: `docs/operator-upgrade-design.md`（仅在实现偏离时补“实施修订”段；默认不改）

**Interfaces:**
- Produces: CI 跑新增测试；runbook 给出 `--upgrade-operator` 的标准操作、退出码、回滚边界。

- [ ] **Step 1: 注册 CI 测试**

在 `.github/workflows/ci-validate.yml` 的 shell 回归步骤中追加：

```yaml
      - name: Operator 升级门禁回归
        run: |
          set -euo pipefail
          bash deployments/scripts/tools/tests/test-upgrade-operator-cli.sh
          bash deployments/scripts/tools/tests/test-platform-data-pvcs.sh
          bash deployments/scripts/tools/tests/test-operator-upgrade-preflight.sh
          bash deployments/scripts/tools/tests/test-platform-backup.sh
          bash deployments/scripts/tools/tests/test-platform-modules-adapter.sh
          bash deployments/scripts/tools/tests/test-platform-data-guard.sh
          bash deployments/scripts/tools/tests/test-ceph-cleanup-protect.sh
```

- [ ] **Step 2: 写 runbook**

`docs/operator-upgrade.md` 至少包含：

```markdown
# Operator / 平台组件升级(Phase 1)

> 只升级 operator/平台组件，不动 K8s 基座与 Ceph。K8s 原地升级见 `docs/cluster-upgrade-path.md`。

## 前置

- 已安装集群（`helm list -n cubestack-system` 可见 `cubestack-operator`）。
- 目标版本树已物化（`/data/releases/<ver>` 或挂载 offline-files）。
- 备份目录所在磁盘有足够空间（默认至少 1GiB 余量）。

## 标准流程

```bash
# 1. 只读预检
sudo ./deploy-cluster.sh --upgrade-operator --release <ver> --upgrade-dry-run

# 2. 正式升级（预检 → 备份 → helm）
sudo ./deploy-cluster.sh --upgrade-operator --release <ver> --yes

# 3. 查看结果
cat /var/lib/cubestack/upgrade-backup/<ts>/upgrade-result.json
```

## 退出码

| 码 | 含义 | 处理 |
|---|---|---|
| 2 | 预检阻塞 | 按输出修复；不修改集群 |
| 3 | 需人工确认 | DB major / 存储变更 / 配置漂移；确认后加对应开关重跑 |
| 4 | 备份缺失 | 重新执行备份或检查备份目录 |
| 5 | 升级失败 | 保留现场；按输出执行 `helm history` / 回滚 |

## 回滚边界

- `helm rollback` 只回滚 release 资源；CRD/CR 从 `<backup-dir>/crds`、`cluster/` 恢复。
- 数据库只能从 `<backup-dir>/database/` 恢复；Phase 1 尚未提供 `restore` 子命令。
- PVC 数据不随 Kubernetes 回滚；不要用 `--fresh` 回滚。
```

- [ ] **Step 3: 更新 `docs/cluster-upgrade-path.md` 顶部**

在文件顶部说明后补一行：

```markdown
> 平台/operator 组件升级（不动 K8s 基座）已提供 Phase 1 入口：
> `deploy-cluster.sh --upgrade-operator`，见 `docs/operator-upgrade.md` 与
> `docs/operator-upgrade-design.md`。本文仅讨论 K8s 基座原地升级。
```

- [ ] **Step 4: 全量验收**

Run: `bash deployments/scripts/tools/check-modules.sh`
Expected: 全绿（含新模块元数据/依赖/语法）。

Run: 逐个执行 Task 1-5 的测试脚本。
Expected: 全部 PASS。

Run: `bash -n` 所有改动脚本。
Expected: rc=0。

- [ ] **Step 5: Commit**

```bash
git add .github/workflows/ci-validate.yml docs/operator-upgrade.md docs/cluster-upgrade-path.md
git commit -m "docs(upgrade): add operator upgrade runbook and CI gate"
```

---

## Phase 2/3 路线图（本次不实施）

### Phase 2：数据面加固与真实验证

- [ ] `03_ceph_csi.sh`：数据面默认 `ceph-rbd-durable` / `cephfs-durable`；数据 PVC 打 `cubestack.io/data=true`。
- [ ] `platform-backup.sh restore`：PG `pg_restore`、Redis RDB/AOF 恢复、控制面恢复。
- [ ] 预检对数据 PV 自动 patch `persistentVolumeReclaimPolicy=Retain`（记录 patch 前后）。
- [ ] `04_local_path.sh`：数据面 local-path 风险条件与阻止。
- [ ] 新增 `55_verify_platform_upgrade.sh`：真实 CSC/CNPG/Redis/PVC UID/应用 API 验证。
- [ ] release `verify_cubestack_operator.sh` 增加 `verify_upgrade` 模式。

### Phase 3：发布与运维

- [ ] release.yaml `upgrade:` 元数据（`minSourceVersion`、`requiresBackup`、`db`、`storage`）与 schema 校验。
- [ ] 组件 chart/镜像完整性校验（verifier 覆盖 `cuberouter-chart/charts/*/crds/`）。
- [ ] 原子发布树切换、升级锁续跑、升级历史。
- [ ] CI 升级矩阵（单节点/多节点、在线/离线、单/多 master）。
- [ ] operator 侧 CRD Manager / Storage Manager / upgrade status 落地后，installer 预检改为读取 `status.upgrade.blockedReasons`。
