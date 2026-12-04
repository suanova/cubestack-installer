# CubeStack Operator 升级：installer ↔ release 共享契约

> 状态：Phase 1 解耦修订（contract v2）· 2026-12-04
>
> 上游设计：`docs/operator-upgrade-design.md`（`upgrade-cubestack` 分支，commit `e4f9b84`）。
> 本文件是两份实施计划的**唯一共享契约**：
> - installer 计划：`docs/superpowers/plans/2026-12-03-operator-upgrade-installer.md`
> - release 计划：`docs/superpowers/plans/2026-12-03-operator-upgrade-release.md`（目标仓库 `cubestack-release`，分支 `main`，基线 `bee623f`）
>
> **v2 变更**：installer 不再实现 operator 预检/备份/只读检查，也不再硬编码组件名/PVC 规则。
> 这些能力全部迁移到 release `modules/`；installer 只做通用编排（版本树解析、契约校验、
> env 导出、调用 `modules/deploy.sh`、通用数据闸）。
>
> 任一端修改本文件的 env/退出码/目录结构，必须同步修改另一端与本文。

---

## 1. 角色边界

| 层 | 仓库/入口 | 职责 |
|---|---|---|
| 公共 installer | `cubestack-installer` / `deploy-cluster.sh` | 参数/计划门禁、版本树解析、`upgrade-contract` v2 校验、导出 env、调用 release `modules/deploy.sh`、**通用**平台数据闸（label + registry + CSC 计数） |
| 私有 release | `cubestack-release` / `modules/deploy.sh` | 升级预检、备份、只读版本检查、平台数据组件感知守卫、CRD apply、helm、DB/存储/配置门禁、PVC UID 对比、升级后等待 |
| operator 本体 | `cubestack-operator`（本契约不实施） | Phase 2/3：CRD Manager / Storage Manager / upgrade status / 有序调和 |

**不变量（Phase 1 强制）**

1. 升级入口不删除、不重建任何数据 PVC；唯一允许删除数据 PVC 的入口是显式 `--delete-platform-data`。
2. 正常升级只做同一 Helm release 的 `helm upgrade` + 同一 CSC 的 patch；禁止 `helm uninstall`、删 CSC、`--fresh`。
3. CRD 必须先于对应控制器升级；组件子 chart 的 `crds/` 必须由 release 模块显式 apply。
4. 数据库 major 变化默认拒绝（由 release 判定）；显式允许后仍必须走独立 runbook。
5. 预检/备份/CRD/helm/健康检查任一失败必须非 0 退出；禁止 `|| warn` 后继续。
6. 数据 PVC 的 `namespace/name/uid` 升级前后必须一致；变化即失败。
7. installer 不实现任何 operator 组件知识：禁止硬编码 CRD 名、CNPG/Redis、cuberouter chart、
   组件 PVC 名；组件感知规则只存在于 release。
8. installer 不把 release 库当运行期依赖：只通过命令行 + 环境变量契约调用 release。

---

## 2. installer → release 环境变量

`deploy-cluster.sh --upgrade-operator` 在调用 `modules/deploy.sh` 前导出：

```bash
CUBESTACK_MODULE_ACTION=upgrade
CUBESTACK_UPGRADE_MODE=operator
CUBESTACK_UPGRADE_TO_VERSION=<目标版本；默认取版本树 release.env 的 RELEASE_VERSION>
CUBESTACK_UPGRADE_BACKUP_DIR=<绝对路径；installer 只给路径，不创建/不校验 READY>
CUBESTACK_UPGRADE_ALLOW_DB_MAJOR=false|true
CUBESTACK_UPGRADE_ALLOW_STORAGE_CHANGE=false|true
CUBESTACK_UPGRADE_ACCEPT_CONFIG_DRIFT=false|true
CUBESTACK_UPGRADE_ACCEPT_VERSION_CROSS=false|true
CUBESTACK_DATA_STORAGE_CLASS=ceph-rbd-durable        # Phase 2 生效；Phase 1 仅透传
CUBESTACK_DATA_RWX_STORAGE_CLASS=cephfs-durable     # Phase 2 生效；Phase 1 仅透传
CUBESTACK_PLATFORM_MODULES_DIR=<版本树 modules 绝对路径>
CUBESTACK_OPERATOR_CONF=<版本树 modules/config/cubestack-operator.conf 实际路径>
CLUSTER_CONF=<installer 的 cluster.conf 路径>
CUBESTACK_OFFLINE_ROOT=<版本树 offline-files 绝对路径>
```

规则：

- **升级默认 plan 由 release 决定**：`modules/deploy.sh --upgrade` 无 `--steps` 时执行
  `upgrade_preflight → upgrade_backup → cubestack_operator`。installer 不再设置
  `CUBESTACK_PLATFORM_STEPS=cubestack_operator`；只有调用方显式设置该变量时，
  `54_platform_modules.sh` 才透传 `--steps`（调试/断点重跑/外部 READY 备份）。
- installer 不创建备份目录、不写 `READY`、不做预检；release 的 `upgrade_backup` 负责备份并
  最后写 `READY`。release 只在计划**不含** `upgrade_backup` 时要求外部 `READY`。
- installer 不传递当前版本（没有 `--from-release`）；release 只从集群
  `CSC.spec.releaseRef.name → release ConfigMap data.release.yaml` 读取当前 product。
  旧集群没有 releaseRef 时，版本跨度无法校验，需 `ACCEPT_VERSION_CROSS=true`。
- 版本跨度策略（release 预检与 `--check-upgrade` 共用）：
  - 同 line（2.1.x → 2.1.y，snapshot/daily/patch）：允许；
  - 跨 1 个 minor line（2.1 → 2.2）：需 `ACCEPT_VERSION_CROSS=true`，否则退出 3；
  - 跨多个 minor line（2.1 → 2.3）：退出 2，必须逐级升级（最多跨 1 个 minor）；
  - 跨 major line（2.x → 3.x）：退出 2，需独立迁移 runbook；
  - 目标更旧：退出 2。
- release 不得覆盖 `CUBESTACK_MODULE_ACTION`；它由 `deploy.sh` 统一导出给模块。
- 所有布尔值使用小写 `true|false`。
- 目标版本树必须提供 `<modules>/upgrade-contract`，内容至少包含一行 `version=2`；
  installer 在 `--upgrade-operator` 入口校验该文件（缺失/版本不匹配退出 2），release
  预检/检查再次校验。未实现契约 v2 的版本树不能作为升级目标。

## 2.1 installer → release 只读模式

```bash
# 版本检查(直接委托)
modules/deploy.sh --check-upgrade [--offline-root DIR] [--namespace NS] \
                  [--to-release VER] [--check-upgrade-json] [--check-upgrade-output FILE]

# 平台数据守卫(通用闸之前的组件感知增强)
modules/deploy.sh --check-platform-data
```

`deploy-cluster.sh --check-upgrade` 只透传 `--offline-root`、已配置的 `--namespace`、
`--to-release`、`--check-upgrade-json`、`--check-upgrade-output` 与退出码；installer 不再
解析 CSC/release.yaml/组件版本。`--upgrade-dry-run` 直接调用 `deploy.sh --upgrade-dry-run`
（release 只跑预检；installer 不做预检/备份）。

---

## 3. release → installer 退出码

`modules/deploy.sh` 必须把退出码原样传播到进程退出码。各入口契约：

### 3.1 升级 / 预检(`--upgrade` / `--upgrade-dry-run`)

| 退出码 | 含义 | installer 行为 |
|---|---|---|
| `0` | 成功 / dry-run 预检通过 | 继续收尾/验证；dry-run 直接退出 |
| `2` | 预检阻塞（版本/身份/CRD/跨多个 minor/跨 major/集群不可达）/ 锁冲突 | 停止，不做修改；打印 release 输出 |
| `3` | 需要人工确认（跨 1 个 minor / 当前版本未知 / DB major / 存储变更 / 配置漂移） | 停止；提示 `--accept-version-cross` / `--allow-db-major-upgrade` / `--accept-storage-change` |
| `4` | 缺少备份或备份未 READY / 备份能力不足 | 停止；按 release 输出处理备份 |
| `5` | 升级失败（CRD/helm/健康/PVC UID） | 停止；保留现场；打印 `helm history` 与回滚命令 |
| 其他非 0 | 未分类失败 | installer 按 `1` 处理并停止 |

installer 通过 `--upgrade-dry-run` 直调、正式升级经 `54_platform_modules.sh` 适配层原样
透传 release 退出码 2-5；不得把 3/4/5 压平成 1。

### 3.2 只读版本检查(`--check-upgrade`)

| 退出码 | 状态 | 含义 |
|---|---|---|
| `0` | CURRENT | 当前 product 与目标 product 相同 |
| `10` | UPGRADE_AVAILABLE | 同 line 目标更新 |
| `2` | BLOCKED | 目标树 `release.yaml`/`release.env`/`upgrade-contract` 缺失或非法、目标更旧、跨多个 minor line、跨 major line、`--to-release` 不一致；installer 找不到目标树 `modules/deploy.sh` 时也返回 2 |
| `3` | NEEDS_CONFIRMATION | 跨 1 个 minor line、当前版本未知、DB major 变化 |
| `5` | ERROR | 运行错误（SSH/集群/解析） |

### 3.3 平台数据守卫(`--check-platform-data`)

| 退出码 | 含义 |
|---|---|
| `0` | 无平台数据 PVC，可安全继续 |
| `3` | 检测到平台数据 PVC（列出），破坏性操作必须阻断 |
| `2` | 无法查询集群/PVC，不能确认安全 |
| `5` | 运行错误（缺 python3/分类器） |

`--fresh` / `ceph-cleanup` 的规则：release 守卫 rc3 立即阻断；rc0/rc2/rc5 之后
**仍必须执行** installer 通用闸（label `cubestack.io/data=true` + `kube-system/registry-pvc`
排除 + CSC 计数；rc2/5 额外告警）。通用闸始终运行，release 守卫只做组件感知增强。

---

## 4. 备份目录结构（release 负责）

`cubestack-release` 的 `modules/tools/k8s/upgrade-backup.sh create --backup-dir <dir>` 产出：

```text
<dir>/
  READY                        # 最后写入；存在即表示备份完整
  meta.json                    # 时间/版本/集群/operator/文件 sha256
  cluster/
    csc.yaml
    release-configmaps.yaml
    helm-list.yaml
    helm-values.yaml
    helm-manifest.yaml
    helm-history.txt
  crds/
    all-crds.yaml              # 仅平台相关 CRD，避免整集群转储
  storage/
    pvc.yaml
    pv.yaml
    sc.yaml
  database/
    postgres.dump              # pg_dump -Fc
    redis-dump.rdb             # BGSAVE 后复制
    redis-aof.tar.gz           # 存在 AOF 目录时
```

规则：

- `READY` 必须最后写入；任何一步失败先删 `READY` 再非 0 退出。
- `meta.json` 至少包含：`createdAt`、`fromVersion`、`toVersion`、`namespace`、`release`、
  `operatorChart`、`files[] {path,sha256,size}`。
- 备份目录不得位于待升级 Ceph 集群的 PVC 上；默认 `/var/lib/cubestack/upgrade-backup/<ts>`。
- installer 只提供 `CUBESTACK_UPGRADE_BACKUP_DIR` 路径，不创建目录/不写 READY/不校验；
  默认计划由 release `upgrade_backup` 生成 READY。
- Phase 1 只实现 `create` / `verify`；`restore` 在 Phase 2 实施。

---

## 5. 升级阶段顺序（Phase 1，解耦后）

```text
installer:
  1. 参数与身份校验（--upgrade-operator 与 --fresh/--with-k8s/--with-scale 互斥）
  2. 版本树解析 + upgrade-contract version=2 握手（失败退出 2）
  3. 导出 CUBESTACK_UPGRADE_* / CUBESTACK_PLATFORM_MODULES_DIR / CLUSTER_CONF 等 env
  4. --upgrade-dry-run: 直接调用 release deploy.sh --upgrade-dry-run 并透传退出码
  5. 正式升级: 经 54_platform_modules.sh 调用 deploy.sh --upgrade（默认 plan 由 release 决定）

release（deploy.sh --upgrade 默认 plan）:
  6. upgrade_preflight（只读预检：版本/身份/CRD/存储/DB/备份能力/契约 v2）
  7. upgrade_backup（控制面 + DB 备份，最后写 READY）
  8. cubestack_operator（校验 READY；取升级锁；CRD apply；DB major/存储/配置漂移门禁；
     helm upgrade --atomic；等待 CSC/组件 Ready；数据 PVC UID 对比；写 upgrade-result.json）
  9. 退出码 0/2/3/4/5 原样传回 installer

installer:
 10. 透传退出码；成功则打印备份目录与回滚命令
```

---

## 6. 升级结果文件

release 在 `<backup-dir>/upgrade-result.json` 写入：

```json
{
  "phase": "Complete",
  "fromVersion": "2.1.0",
  "toVersion": "2.2.0",
  "startedAt": "2026-12-03T10:00:00+08:00",
  "finishedAt": "2026-12-03T10:12:00+08:00",
  "components": {"operator": "2.2.0-sha..."},
  "blockedReasons": [],
  "pvcUids": {"<namespace>/<data-pvc>": "..."},
  "helmRevision": 7
}
```

失败时 `phase=Failed`，`blockedReasons` 填可读原因；文件仍写入，供 installer/运维读取。
