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
- 目标版本树已物化（`/data/releases/<ver>` 或挂载 offline-files）。
  版本树必须带私有平台安装器 `<树根>/modules/deploy.sh`；公共发布树（无 `modules/`）
  会在入口处以退出码 2 拒绝。`--release <ver>` 解析的是 `CUBESTACK_RELEASE_ROOT` 下的
  版本树（源码树默认 `offline-releases/`，部署容器/现场通常为 `/data/releases`）。
  版本树的 release 模块需实现
  `docs/superpowers/plans/2026-12-03-operator-upgrade-contract.md` 中的升级契约；
  旧版本树不支持 `--upgrade` 时按非 0 退出。
- 部署机可 SSH 到首个 master；预检会同步 kubeconfig 并调用 `helm` / `kubectl`，
  还需要 `python3` 与 PyYAML（`python3-yaml`）。
- 备份目录所在磁盘有足够空间（默认至少 1GiB 余量，可用
  `CUBESTACK_UPGRADE_MIN_BACKUP_KB` 调整下限）。备份目录**不得**位于待升级 Ceph
  集群的 PVC 上；默认 `/var/lib/cubestack/upgrade-backup/<ts>`。
- 目标版本树内 `offline-files/release.env`、`release.yaml` 与 operator chart 齐全。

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

1. **只读预检** `operator-upgrade-preflight.sh`：校验版本树、helm release / CSC 身份
   （必须恰好 1 个 CubeStackCluster）、核心 CRD Established 与目标 CRD server-side
   dry-run、数据 PVC/SC/容量/local-path 风险、PG/Redis major 与 release.yaml 目标 tag、
   备份目录可用空间。预检**不修改集群**，但会在备份目录写入 `preflight.json`。
   通过后 `--upgrade-dry-run` 直接退出 0。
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
- `--to-release <ver>`：目标版本；缺省取版本树 `release.env` 的 `RELEASE_VERSION`。
- `--backup-dir <dir>`：自定义备份目录（仍会先做空间/可写预检）。

升级模式拒绝与破坏性/其他计划混用：`--fresh`、`--with-k8s`、`--with-scale`、
`--phase`、`--only`、`--enable`、`--skip` 均报错退出 1；`--steps` 只允许
`platform_modules`。需要回滚/重装时不要用 `--fresh` —— 它是破坏性覆盖安装。

## 退出码

| 码 | 含义 | 处理 |
|---|---|---|
| 0 | 成功（dry-run 或升级完成） | dry-run 可继续正式升级；正式升级查看 `upgrade-result.json` |
| 1 | 参数/用法错误，或 release 返回未分类非 0 | 修正命令；看日志定位 |
| 2 | 预检阻塞（版本/身份/CRD/存储/DB/集群不可达） | 按输出修复；不修改集群 |
| 3 | 需人工确认（DB major / 存储变更 / 配置漂移） | 确认后加对应开关重跑 |
| 4 | 备份缺失 | 备份能力不足（目录不可写/空间不足）或 `READY` 缺失；重新执行备份或检查备份目录 |
| 5 | 升级失败 | 运行错误或升级失败（CRD/helm/健康检查/PVC UID）；保留现场；按输出执行 `helm history` / 回滚 |

退出码 2/3/4/5 由预检、备份工具或 release 侧原样透传；release 的其他非 0 退出码在
`54_platform_modules.sh` 中归一为 1。确认类开关：

- `--allow-db-major-upgrade`：显式允许 PostgreSQL/Redis major 变化（仍需独立 runbook）。
- `--accept-storage-change`：显式接受 SC/accessModes/容量变化（不允许缩容）。
- `--accept-config-drift`：显式接受 HA/registry/serviceExposeMode 等配置漂移。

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
   `pvcUids` 与升级前快照一致（该文件由版本树 release 模块写入；若版本树未实现，
   以 release 日志与 `helm history` 为准）。
5. `helm list -n cubestack-system` 中 `cubestack-operator` 为升级后的 revision；
   CubeStackCluster `Ready=True`，CNPG Cluster / RedisReplication Ready。
