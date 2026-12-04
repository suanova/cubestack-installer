# Operator / 平台组件升级(Phase 1)

> 只升级 operator/平台组件，不动 K8s 基座与 Ceph。K8s 原地升级见 `docs/cluster-upgrade-path.md`。
>
> **Phase 1 边界**：本版本提供只读预检、强制备份、CRD/helm 升级与结果记录；
> **不提供** `restore` 子命令，**不自动**把数据 PV 改为 `Retain`，也**尚未**启用
> `ceph-rbd-durable` / `cephfs-durable` 数据面 StorageClass —— 这些属于 Phase 2
> （见 `docs/operator-upgrade-design.md` 路线图）。PVC 数据不会随 helm/Kubernetes
> 回滚恢复；不要把回滚理解为"数据回到升级前"。

## 前置

- 已安装集群（`helm list -n cubestack-system` 可见 `cubestack-operator`）。
- 目标版本树已物化（`/data/releases/<ver>` 或挂载 offline-files）。升级需要**完整**
  版本树（`offline-files/` + `modules/`）；公共发布树（无 `modules/`）会在入口处以
  退出码 2 拒绝。`--release <ver>` 解析的是 `CUBESTACK_RELEASE_ROOT` 下的版本树
  （源码树默认 `offline-releases/`，部署容器/现场通常为 `/data/releases`）。
- 目标版本树必须实现 Phase 1 升级契约
  （`docs/superpowers/plans/2026-12-03-operator-upgrade-contract.md`）：
  - `<树根>/modules/deploy.sh` 存在；
  - `<树根>/modules/upgrade-contract` 存在且包含一行 `version=1`。
  预检会做该握手，缺失/版本不匹配退出 2。只更新公共 installer（`upgrade-cubestack`
  分支）而没有对应的 release 版本树，**不是可操作的升级路径**。
- 部署机可 SSH 到首个 master；预检会同步 kubeconfig 并调用 `helm` / `kubectl`，
  还需要 `python3` 与 PyYAML（`python3-yaml`）。
- 备份目录所在磁盘有足够空间（默认至少 1GiB 余量，可用
  `CUBESTACK_UPGRADE_MIN_BACKUP_KB` 调整下限）。备份目录**不得**位于待升级 Ceph
  集群的 PVC 上；默认 `/var/lib/cubestack/upgrade-backup/<ts>`。
- 目标版本树内 `offline-files/release.env`、`release.yaml`、operator chart 与
  `cuberouter-chart.tgz` 齐全（后者用于读取目标存储值）。

## 检查是否有新 snapshot/daily

只读检查目标版本树是否比集群当前版本更新，不备份、不预检、不调用 helm、不写集群：

```bash
# 人类可读输出（目标版本树默认取 OFFLINE_FILES_ROOT）
sudo ./deploy-cluster.sh --check-upgrade

# 用 --release 选择已物化的目标版本树
sudo ./deploy-cluster.sh --check-upgrade --release 2.1-SNAPSHOT-20261202-a6cd2fd

# 机器可读 JSON（stdout）与落盘
sudo ./deploy-cluster.sh --check-upgrade-json
sudo ./deploy-cluster.sh --check-upgrade-output /tmp/upgrade-check.json
```

`--release <ver>` 按 `<CUBESTACK_RELEASE_ROOT（默认 <repo>/offline-releases）>/<ver>/offline-files`
定位目标树；检查模式不会进入 release-mode 对 `release.env` 的硬校验，目标树缺失或
`release.env` 不完整时按 `BLOCKED`/2 返回 JSON，而不是在分类前退出 1。

**当前版本只从集群读取**，不读旧 offline-files（旧版本树/旧文件可能已删除）：

1. `kubectl get csc -n <ns> -o json` → 必须恰好 1 个 CubeStackCluster；
2. 取 `spec.releaseRef.name`；
3. `kubectl -n <ns> get cm <ref> -o json` → `data["release.yaml"]`；
4. 从该清单解析 `product` / `kind` / `line` / `created_at` / `operator.chart.version`。

目标版本来自 `OFFLINE_FILES_ROOT/release.yaml` + `release.env` 的 `RELEASE_VERSION`，
并检查目标树 `modules/upgrade-contract` 是否存在且包含 `version=1`。
`modules` 的定位：优先 `CUBESTACK_PLATFORM_MODULES_DIR`，否则
`dirname(OFFLINE_FILES_ROOT)/modules`（即 `offline-files/` 的父目录下的 `modules/`）。
检查只通过 SSH 在首个 master 上执行远端 kubectl，不依赖本机 kubeconfig/hosts 条目，
也不需要版本树的 `modules/deploy.sh`。

数据库 major 只做**报告**：读取活体 CNPG `spec.imageName` 与 RedisReplication
`spec.kubernetesConfig.image`，与 `release.yaml` 的 `components.cuberouter.images`
中 `postgresql` / `redis` tag 比较；major 变化会要求确认。存储/PVC/SC 不在本检查范围，
由 `--upgrade-operator` 预检负责。例外：当 current 与 target 的 product 相同
（没有可升级版本）时，即使活体 DB major 与目标清单不同，状态仍为 `CURRENT`/0，
DB 差异只作为 `reasons` 中的提示，不会降级为 `NEEDS_CONFIRMATION`。

| 退出码 | 状态 | 含义 |
|---|---|---|
| 0 | `CURRENT` | 当前 product 与目标 product 相同 |
| 10 | `UPGRADE_AVAILABLE` | 同一 release line，目标版本更新（无 DB major 变化） |
| 2 | `BLOCKED` | 目标 `release.yaml` 缺失/非法、目标版本更旧、目标树缺少有效 `upgrade-contract`、`--to-release` 与 `release.env` 不一致 |
| 3 | `NEEDS_CONFIRMATION` | 跨 release line、当前版本未知（无 CSC / 无 `releaseRef` / ConfigMap 不可读）、DB major 变化 |
| 5 | `ERROR` | 运行错误（SSH/集群查询/JSON 或 YAML 解析） |

`--check-upgrade` 与部署/计划选择参数互斥：`--fresh`、`--with-k8s`、`--with-scale`、
`--phase`、`--only`、`--enable`、`--skip`、`--steps`、`--list`、`--list-steps`
以及 `--upgrade-operator`/`--upgrade-dry-run` 均报错退出 1；
允许与 `--release` / `--to-release` 组合。升级专用参数
`--from-release`、`--backup-dir`、`--allow-db-major-upgrade`、`--accept-storage-change`、
`--accept-config-drift`、`--destroy-platform-data` 同样报错退出 1：当前版本只从集群读取，
检查模式只读且不做备份/存储变更，不能静默忽略这些开关。JSON 结构：

```json
{"status":"UPGRADE_AVAILABLE","exitCode":10,
 "current":{"product":"2.1-SNAPSHOT-20261201-aaa","kind":"snapshot","line":"2.1",
            "createdAt":"2026-12-01T00:00:00+00:00","operatorChart":"2.1.0-shaaaaaaa",
            "source":"csc-releaseRef"},
 "target":{"product":"2.1-SNAPSHOT-20261202-bbb","kind":"snapshot","line":"2.1",
           "createdAt":"2026-12-02T00:00:00+00:00","operatorChart":"2.1.0-shabbbbbb",
           "contract":true},
 "reasons":["目标版本同 line(2.1)且更新: 2.1-SNAPSHOT-20261201-aaa -> 2.1-SNAPSHOT-20261202-bbb"],
 "db":{"postgresql":{"live":"...postgresql:16.15-system-trixie","target":"16.16-system-trixie"},
       "redis":{"live":"...redis:v7.4.11","target":"v7.4.12"}}}
```

## 标准流程

```bash
# 1. 只读预检
sudo ./deploy-cluster.sh --upgrade-operator --release <ver> --upgrade-dry-run

# 2. 正式升级（预检 → 备份 → helm）
sudo ./deploy-cluster.sh --upgrade-operator --release <ver> --yes

# 3. 查看结果
cat /var/lib/cubestack/upgrade-backup/<ts>/upgrade-result.json
```

`upgrade-result.json` 由版本树 release 模块在升级结束时写入（dry-run 阶段不存在）。
若文件缺失，先检查同目录的 `preflight.json`、`READY` 与 release 日志。

### 每一步实际发生什么

1. **只读预检** `operator-upgrade-preflight.sh`：校验版本树与 `upgrade-contract`
   握手、helm release / CSC 身份（必须恰好 1 个 CubeStackCluster）、核心 CRD
   Established 与目标 CRD server-side dry-run（目标 chart 从 charts/ 中按
   `cubestack-operator-chart*.tgz` 唯一匹配）、数据 PVC/SC/容量/accessModes/local-path
   风险、PG/Redis major 与 release.yaml 目标 tag、备份目录可用空间。存储门禁读取
   `cuberouter-chart.tgz` 的 `postgresql` / `redis.persistence` 目标值，并与 CSC values
   或实际数据 PVC 行比较 SC/容量/accessModes；容量缩容**始终**退出 3，不能通过
   `--accept-storage-change` 放开。预检**不修改集群**，但会在备份目录写入
   `preflight.json`。通过后 `--upgrade-dry-run` 直接退出 0。
2. **强制备份** `platform-backup.sh create`：写 `cluster/`（CSC、release ConfigMap、
   helm list/values/manifest/history）、`crds/all-crds.yaml`（仅平台相关 CRD）、
   `storage/`（PVC/PV/SC）、`database/`（`postgres.dump`、`redis-dump.rdb`，存在 AOF 时
   还有 `redis-aof.tar.gz`），最后写 `meta.json` 与 `READY`。任一步失败都会先删除
   `READY` 再非 0 退出；`READY` 是备份完整的唯一凭证。
3. **调用版本树私有安装器**：`modules/deploy.sh --upgrade --steps cubestack_operator`
   （经 `54_platform_modules.sh` 适配层）。release 侧先校验 `READY`，再按
   `docs/superpowers/plans/2026-12-03-operator-upgrade-contract.md` 执行 CRD apply、
   DB major/存储/配置漂移门禁、`helm upgrade --atomic`、等待 CSC/CNPG/Redis Ready、
   数据 PVC UID 对比，并写 `upgrade-result.json`。

可选参数：

- `--from-release <ver>`：期望的当前版本；缺省由 release 侧从 helm 读取。
- `--to-release <ver>`：目标版本；必须等于版本树 `release.env` 的 `RELEASE_VERSION`
  （缺省即取该值；显式指定不一致时预检退出 2）。
- `--backup-dir <dir>`：自定义备份目录（仍会先做空间/可写预检）。

升级模式拒绝与破坏性/其他计划混用：`--fresh`、`--with-k8s`、`--with-scale`、
`--phase`、`--only`、`--enable`、`--skip` 均报错退出 1；`--steps` 只允许
`platform_modules`。需要回滚/重装时不要用 `--fresh` —— 它是破坏性覆盖安装。

## 退出码

| 码 | 含义 | 处理 |
|---|---|---|
| 0 | 成功（dry-run 或升级完成） | dry-run 可继续正式升级；正式升级查看 `upgrade-result.json` |
| 1 | 参数/用法错误，或 release 返回未分类非 0 | 修正命令；看日志定位 |
| 2 | 预检阻塞（版本/身份/CRD/存储/DB/集群不可达/目标树未实现 upgrade 契约） | 按输出修复；不修改集群 |
| 3 | 需人工确认（DB major / 存储变更 / local-path 数据 PVC / 配置漂移） | 确认后加对应开关重跑；local-path 需先迁移（或显式接受迁移风险）；缩容不可放开 |
| 4 | 备份缺失 | 备份能力不足（目录不可写/空间不足）或 `READY` 缺失；重新执行备份或检查备份目录 |
| 5 | 升级失败 | 运行错误或升级失败（CRD/helm/健康检查/PVC UID）；保留现场；按输出执行 `helm history` / 回滚 |

退出码 2/3/4/5 由预检、备份工具或 release 侧原样透传；release 的其他非 0 退出码在
`54_platform_modules.sh` 中归一为 1。确认类开关：

- `--allow-db-major-upgrade`：显式允许 PostgreSQL/Redis major 变化（仍需独立 runbook）。
- `--accept-storage-change`：显式接受 SC/accessModes 变化与 local-path 数据 PVC 的
  迁移风险；容量缩容始终退出 3，该开关不能放开。
- `--accept-config-drift`：显式接受 HA/registry/serviceExposeMode 等配置漂移。

数据 PVC 落在 local-path 时的处理：推荐先迁移到 Ceph 存储并确认数据完整，再执行升级；
仅当明确接受迁移风险时才加 `--accept-storage-change` 继续。

## 回滚边界

- `helm rollback` 只回滚 release 资源；CRD/CR 从 `<backup-dir>/crds`、`cluster/` 恢复。
- 数据库只能从 `<backup-dir>/database/` 恢复；Phase 1 尚未提供 `restore` 子命令
  （`platform-backup.sh` 仅支持 `create` / `verify`）。
- PVC 数据不随 Kubernetes 回滚；不要用 `--fresh` 回滚。

具体操作：

```bash
# 控制面: 先看历史, 再回滚 release(只回滚 helm 管理的资源)
helm history cubestack-operator -n cubestack-system
helm rollback cubestack-operator <revision> -n cubestack-system

# CRD / 集群级 CR: 从备份手工核对后恢复(CRD 不由 helm 回滚)
kubectl apply -f /var/lib/cubestack/upgrade-backup/<ts>/crds/all-crds.yaml
kubectl apply -f /var/lib/cubestack/upgrade-backup/<ts>/cluster/csc.yaml

# 数据库: Phase 1 无 restore 子命令; 按备份文件手工恢复
#   database/postgres.dump      -> pg_restore
#   database/redis-dump.rdb     -> Redis 停机后替换 dump
#   database/redis-aof.tar.gz   -> 解包替换 appendonlydir
```

注意事项：

- `helm rollback` 不会撤销 release 侧已 apply 的 CRD，也不保证旧 operator 能处理新 CRD；
  回滚前先确认 `crds/all-crds.yaml` 与目标 revision 的兼容性。
- 回滚 helm release 后仍可能有新版本 operator 调和过的 CR/组件版本残留；需要人工核对
  CSC 与组件状态。
- 数据 PVC 的 `namespace/name/uid` 在升级前后必须一致（Phase 1 不变量）；任何 PVC
  重建都应视为失败现场，而不是回滚手段。
- `--fresh` 会触发平台数据闸：检测到平台数据 PVC 即退出 3，只有显式
  `--destroy-platform-data` 才放行（该开关会删除数据，升级/回滚场景禁止使用）。

## Phase 1 验收检查

1. 命令退出码为 0。
2. `<backup-dir>/READY` 与 `meta.json` 存在；`meta.json.files[]` 的 sha256 与实际文件一致
   （`platform-backup.sh verify --backup-dir <dir>` 可独立复核）。
3. `<backup-dir>/preflight.json` 的 `phase` 为 `PreflightPassed`，`blockedReasons` 为空。
4. `<backup-dir>/upgrade-result.json` 的 `phase` 为 `Complete`，`blockedReasons` 为空，
   `pvcUids` 与升级前快照一致（该文件由实现了升级契约的目标版本树写入；缺失说明
   目标树不符合契约，不能判定升级成功）。
5. `helm list -n cubestack-system` 中 `cubestack-operator` 为升级后的 revision；
   CubeStackCluster `Ready=True`，CNPG Cluster / RedisReplication Ready。
