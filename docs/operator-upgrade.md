# Operator / 平台组件升级(Phase 1，installer 侧)

> 只升级 operator/平台组件，不动 K8s 基座与 Ceph。K8s 原地升级见 `docs/cluster-upgrade-path.md`。
>
> **解耦边界（contract v2）**：installer 只做通用编排 —— 版本树解析、`upgrade-contract`
> 校验、导出 env、调用版本树 `modules/deploy.sh`、通用平台数据闸。operator 预检、备份、
> 只读版本检查与组件感知守卫全部由 `cubestack-release` 的 `modules/` 实现；release 侧的
> 行为/退出码/回滚边界见 release 仓库 `docs/operator-upgrade.md`。installer 不再实现
> CRD/DB/存储/PVC 组件规则，也不在运行期 source release 库。
>
> **Phase 1 边界**：不提供 `restore` 子命令，不自动把数据 PV 改为 `Retain`，也尚未启用
> `ceph-rbd-durable` / `cephfs-durable` 数据面 StorageClass（Phase 2）。PVC 数据不会随
> helm/Kubernetes 回滚恢复；不要把回滚理解为"数据回到升级前"。

## 前置

- 已安装集群（`helm list -n cubestack-system` 可见 `cubestack-operator`）。
- 目标版本树已物化（`/data/releases/<ver>` 或挂载 offline-files）。升级需要**完整**
  版本树（`offline-files/` + `modules/`）；公共发布树（无 `modules/`）会在入口处以
  退出码 2 拒绝。`--release <ver>` 解析的是 `CUBESTACK_RELEASE_ROOT` 下的版本树
  （源码树默认 `offline-releases/`，部署容器/现场通常为 `/data/releases`）。
- 目标版本树必须实现升级契约 v2
  （`docs/superpowers/plans/2026-12-03-operator-upgrade-contract.md`）：
  - `<树根>/modules/deploy.sh` 存在；
  - `<树根>/modules/upgrade-contract` 存在且包含一行 `version=2`。
  installer 入口会做该握手，缺失/版本不匹配退出 2。只更新公共 installer 而没有对应的
  release 版本树，**不是可操作的升级路径**。
- 部署机可 SSH 到首个 master。installer 负责把 SSH/kubeconfig 引导就绪；release 的
  预检/备份随后只消费这份访问能力（helm/kubectl/python3 等由 release 侧检查）。
- `CUBESTACK_UPGRADE_BACKUP_DIR` 指向可写目录（默认
  `/var/lib/cubestack/upgrade-backup/<ts>`）。目录由 release 的 `upgrade_backup` 创建并
  写 `READY`；installer 只传路径。

## 检查是否有新 snapshot/daily

`--check-upgrade` 直接委托版本树 `modules/deploy.sh --check-upgrade`，installer 不解析
CSC/release.yaml/组件版本：

```bash
# 人类可读输出（目标版本树默认取 OFFLINE_FILES_ROOT）
sudo ./deploy-cluster.sh --check-upgrade

# 用 --release 选择已物化的目标版本树
sudo ./deploy-cluster.sh --check-upgrade --release 2.1-SNAPSHOT-20261202-a6cd2fd

# 机器可读 JSON（stdout）与落盘
sudo ./deploy-cluster.sh --check-upgrade-json
sudo ./deploy-cluster.sh --check-upgrade-output /tmp/upgrade-check.json

# 期望目标版本（透传 release --to-release；与目标树 release.env 不一致 -> BLOCKED/2）
sudo ./deploy-cluster.sh --check-upgrade --to-release 2.1-SNAPSHOT-20261202-a6cd2fd
```

installer 透传：

- `--offline-root <目标树 offline-files>`；
- `--namespace <ns>`（cluster.conf 配置了 `CUBESTACK_OPERATOR_NAMESPACE` 时）；
- `--to-release <ver>`、`--check-upgrade-json`、`--check-upgrade-output <file>`；
- release 的 stdout/JSON 与退出码（0/10/2/3/5）原样返回。

`--release <ver>` 按 `<CUBESTACK_RELEASE_ROOT（默认 <repo>/offline-releases）>/<ver>/offline-files`
定位目标树；检查模式不会进入 release-mode 对 `release.env` 的硬校验，目标树缺少
`modules/deploy.sh` 时 installer 直接退出 2。

当前版本与目标版本如何比较、JSON schema、DB major 报告规则均由 release 的
`upgrade-check.sh` 定义（见 release 仓库 `docs/operator-upgrade.md`）。

## 标准流程

```bash
# 1. 只读预检（release 的 upgrade_preflight；installer 不做预检/备份）
sudo ./deploy-cluster.sh --upgrade-operator --release <ver> --upgrade-dry-run

# 2. 正式升级（release 默认 plan：预检 → 备份 → operator）
sudo ./deploy-cluster.sh --upgrade-operator --release <ver> --yes

# 3. 查看结果
cat /var/lib/cubestack/upgrade-backup/<ts>/upgrade-result.json
```

`upgrade-result.json` 由版本树 release 模块在升级结束时写入（dry-run 阶段不存在）。
若文件缺失，先检查同目录的 `preflight.json`、`READY` 与 release 日志。

### 每一步实际发生什么

1. **installer 入口**：参数/计划门禁、解析版本树、校验 `<modules>/upgrade-contract`
   含 `version=2`、导出 `CUBESTACK_UPGRADE_*` 环境变量。
2. **`--upgrade-dry-run`**：installer 直接调用 `<modules>/deploy.sh --upgrade-dry-run`。
   release 只运行 `upgrade_preflight`（可能写 `preflight.json`），不备份、不占锁、
   不写 `upgrade-state`/`upgrade-result`；installer 不做额外预检。
3. **正式升级**：installer 经 `54_platform_modules.sh` 适配层调用
   `<modules>/deploy.sh --upgrade`（只传 `--upgrade`，默认 plan 由 release 决定）。
   release 依次执行 `upgrade_preflight → upgrade_backup → cubestack_operator`，
   包括备份 READY、CRD apply、DB major/存储/配置漂移门禁、`helm upgrade --atomic`、
   等待 CSC/组件 Ready、数据 PVC UID 对比，并写 `upgrade-result.json`。

可选参数：

- `--to-release <ver>`：目标版本；默认取版本树 `release.env` 的 `RELEASE_VERSION`。
- `--accept-version-cross`：显式接受跨 1 个 minor line（如 2.1 → 2.2）。
- `--backup-dir <dir>`：自定义备份目录（release 负责创建/空间检查/READY）。
- `--allow-db-major-upgrade`：显式允许数据库 major 变化（由 release 判定；仍需独立 runbook）。
- `--accept-storage-change`：显式接受存储变更（release 预检判定）。
- `--accept-config-drift`：显式接受 HA/registry/serviceExposeMode 等配置漂移。

当前版本不再通过 `--from-release` 指定：installer 不解析旧版本，release 只从集群
（CSC `releaseRef` → release ConfigMap）读取；旧集群没有 `releaseRef` 时，版本跨度
无法校验，预检会要求 `--accept-version-cross` 显式确认。

### 版本跨度策略

| 当前 → 目标 | 行为 |
|---|---|
| 同 line（2.1.x → 2.1.y，含 snapshot/daily/patch） | 直接升级 |
| 跨 1 个 minor line（2.1 → 2.2） | 需显式 `--accept-version-cross`；否则预检退出 3 |
| 跨多个 minor line（2.1 → 2.3） | 拒绝（退出 2）；必须逐级升级，最多一次跨 **1 个 minor line** |
| 跨 major line（2.x → 3.x） | 拒绝（退出 2）；标准 `--upgrade-operator` 不支持，需独立迁移 runbook |
| 当前版本未知（无 `releaseRef`） | 需 `--accept-version-cross` 显式确认 |
| 目标更旧 | 拒绝（退出 2） |

`--check-upgrade` 会按同一策略报告 `CURRENT / UPGRADE_AVAILABLE / NEEDS_CONFIRMATION /
BLOCKED`；正式升级预检会再次强制执行。

升级模式拒绝与破坏性/其他计划混用：`--fresh`、`--with-k8s`、`--with-scale`、
`--phase`、`--only`、`--enable`、`--skip` 均报错退出 1；`--steps` 只允许
`platform_modules`。需要回滚/重装时不要用 `--fresh` —— 它是破坏性覆盖安装。

`CUBESTACK_PLATFORM_STEPS` 是调试逃生口：显式设置时适配层会透传 `--steps`（例如
`CUBESTACK_PLATFORM_STEPS=upgrade_preflight` 单独重跑预检）；不设置时 release 走默认
完整 plan。

## 退出码

| 码 | 含义 | 处理 |
|---|---|---|
| 0 | 成功（dry-run 或升级完成） | dry-run 可继续正式升级；正式升级查看 `upgrade-result.json` |
| 1 | 参数/用法错误，或 release 返回未分类非 0 | 修正命令；看日志定位 |
| 2 | 预检阻塞/参数冲突（版本/身份/CRD/存储/DB/集群不可达/目标树未实现契约 v2/跨多个 minor/major/锁冲突） | 按输出修复；不修改集群 |
| 3 | 需人工确认（跨 1 个 minor line / 当前版本未知 / 数据库 major / 存储变更 / 配置漂移） | 确认后加 `--accept-version-cross` 或对应开关重跑 |
| 4 | 备份缺失/未 READY/备份能力不足 | 按 release 输出处理备份 |
| 5 | 升级失败（CRD/helm/健康/PVC UID） | 保留现场；按输出执行 `helm history` / 回滚 |
| 10 | `--check-upgrade`：同 line 有新版本 | 按输出决定是否升级 |

退出码 2/3/4/5 由 release 原样产生并透传（`--upgrade-dry-run` 直调、正式升级经适配层）；
release 的其他非 0 退出码在 `54_platform_modules.sh` 中归一为 1。

## `--fresh` / Ceph 清理的通用数据闸

installer 仍保留一条**通用**数据安全闸（不依赖 release 也可运行）：

- 通用规则：PVC label `cubestack.io/data=true` 视为平台数据；`kube-system/registry-pvc`
  受保护但不算平台数据；另有 `CubeStackCluster` 计数。
- `--fresh` 前调用 `platform_data_guard`：版本树 `modules/deploy.sh` 可用时先调用
  release `--check-platform-data`（组件感知）；rc3 立即阻断；rc0/rc2/rc5 之后仍执行通用闸
  （rc2/5 额外告警）。通用闸始终运行，release 守卫只做增强。
- `ceph-cleanup.sh` 的 `--delete-cluster/--stop-consumers/--all` 与 7a 擦盘前同样先调用
  release `--check-platform-data`（可用时），rc3 阻断；其余 rc 继续执行通用闸（rc2/5 告警）。
- 显式 `--destroy-platform-data`（或 `--delete-platform-data`）会跳过守卫；这是删除
  平台数据的高危操作，升级/回滚场景禁止使用。

## 回滚边界

- `helm rollback` 只回滚 release 资源；CRD/CR 从 `<backup-dir>/crds`、`cluster/` 恢复。
- 数据库只能从 `<backup-dir>/database/` 恢复；Phase 1 尚未提供 `restore` 子命令
  （release `upgrade-backup.sh` 仅支持 `create` / `verify`）。
- PVC 数据不随 Kubernetes 回滚；不要用 `--fresh` 回滚。

具体操作：

```bash
# 控制面: 先看历史, 再回滚 release(只回滚 helm 管理的资源)
helm history cubestack-operator -n cubestack-system
helm rollback cubestack-operator <revision> -n cubestack-system

# CRD / 集群级 CR: 从备份手工核对后恢复(CRD 不由 helm 回滚)
kubectl apply -f /var/lib/cubestack/upgrade-backup/<ts>/crds/all-crds.yaml
kubectl apply -f /var/lib/cubestack/upgrade-backup/<ts>/cluster/csc.yaml

# 数据库: Phase 1 无 restore 子命令; 按 release 备份目录 database/ 中的转储手工恢复
#   (具体格式/步骤见 release 仓库 docs/operator-upgrade.md)
```

注意事项：

- `helm rollback` 不会撤销 release 侧已 apply 的 CRD，也不保证旧 operator 能处理新 CRD；
  回滚前先确认 `crds/all-crds.yaml` 与目标 revision 的兼容性。
- 回滚 helm release 后仍可能有新版本 operator 调和过的 CR/组件版本残留；需要人工核对
  CSC 与组件状态。
- 数据 PVC 的 `namespace/name/uid` 在升级前后必须一致（Phase 1 不变量）；任何 PVC
  重建都应视为失败现场，而不是回滚手段。
- `--fresh` 会触发平台数据闸：检测到平台数据即退出 3，只有显式
  `--destroy-platform-data` 才放行（该开关会删除数据，升级/回滚场景禁止使用）。

## Phase 1 验收检查

1. 命令退出码为 0。
2. `<backup-dir>/READY` 与 `meta.json` 存在；`meta.json.files[]` 的 sha256 与实际文件一致
   （release `upgrade-backup.sh verify --backup-dir <dir>` 可独立复核）。
3. `<backup-dir>/preflight.json` 的 `phase` 为 `PreflightPassed`，`blockedReasons` 为空。
4. `<backup-dir>/upgrade-result.json` 的 `phase` 为 `Complete`，`blockedReasons` 为空，
   `pvcUids` 与升级前快照一致（该文件由实现了升级契约的目标版本树写入；缺失说明
   目标树不符合契约，不能判定升级成功）。
5. `helm list -n cubestack-system` 中 `cubestack-operator` 为升级后的 revision；
   CubeStackCluster `Ready=True`，release 要求的数据组件均 Ready（判定细节见 release docs）。
