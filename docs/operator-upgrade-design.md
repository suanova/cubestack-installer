# Operator / 平台组件升级设计（installer 侧）

> 状态：Phase 1 已实现并实机验证（2026-12）。
> 本文只说明 **cubestack-installer 侧**的入口、命令、检查方式与编排边界；
> release 侧模块（`modules/deploy.sh`、预检/备份/检查工具、门禁与回滚）见
> cubestack-release 仓库
> [`docs/operator-upgrade.md`](https://github.com/suanova/cubestack-release/blob/main/docs/operator-upgrade.md)。

## 1. 目标与边界

- 只升级 operator/平台组件，**不动 K8s 基座与 Ceph**；K8s 原地升级见
  `docs/cluster-upgrade-path.md`。
- installer 只做通用编排：参数/计划门禁、版本树解析、`upgrade-contract` v2 校验、
  导出环境变量、调用版本树 `modules/deploy.sh`、通用平台数据闸。
- operator 预检、备份、只读版本检查、CRD/DB/存储/配置门禁、PVC UID 对比全部由
  release `modules/` 实现；installer 运行期不 source release 代码。

**不变量（Phase 1）**

1. 升级入口不删除、不重建数据 PVC；唯一允许删除数据 PVC 的是显式 `--destroy-platform-data`。
2. 正常升级只做同一 Helm release 的 `helm upgrade` + 同一 CSC 的 patch；禁止 `helm uninstall`、删 CSC、`--fresh`。
3. installer 不硬编码 operator 组件知识（CRD 名/CNPG/Redis/组件 PVC 名），组件规则只在 release。
4. 数据 PVC 的 `namespace/name/uid` 升级前后必须一致。

## 2. 版本树与升级契约 v2

升级目标是**完整版本树**（`offline-files/` + `modules/`）：

```
<版本树>/
  offline-files/release.env、release.yaml、组件资产…
  modules/deploy.sh
  modules/upgrade-contract   # 至少包含一行 version=2
```

选择版本树：

```bash
# ① 命令行（本次生效；等价于 cluster.conf 的 CUBESTACK_RELEASE）
sudo ./deploy-cluster.sh --upgrade-operator --release 2.1-SNAPSHOT-20261208-b1f58d2 --yes

# ② 直接挂载 offline-files（load_config 自动识别 release.env）
#    <树根>/modules 与 offline-files 同级时，platform_modules 自动发现
```

`CUBESTACK_RELEASE_ROOT`、`CUBESTACK_RELEASE_AUTO` 是运行期环境覆盖项（默认不由
`cluster.defaults.conf` 声明）。

入口会校验 `<modules>/upgrade-contract` 含 `version=2`；缺失/不匹配退出 2。
只更新 installer 而没有对应 release 版本树，不是可操作的升级路径。

## 3. 检查是否有可升级版本（只读）

installer 只透传参数与退出码，检查由 release `upgrade-check.sh` 完成：

```bash
# 人类可读；目标版本树默认取 OFFLINE_FILES_ROOT
sudo ./deploy-cluster.sh --check-upgrade

# 指定目标版本树
sudo ./deploy-cluster.sh --check-upgrade --release 2.1-SNAPSHOT-20261208-b1f58d2

# 机器可读 JSON（stdout）与落盘
sudo ./deploy-cluster.sh --check-upgrade-json
sudo ./deploy-cluster.sh --check-upgrade-output /tmp/upgrade-check.json

# 期望目标版本（与目标树 release.env 不一致 → BLOCKED/2）
sudo ./deploy-cluster.sh --check-upgrade --to-release 2.1-SNAPSHOT-20261208-b1f58d2
```

退出码：

| 码 | 状态 | 含义 |
|---|---|---|
| 0 | CURRENT | 当前版本与目标一致 |
| 10 | UPGRADE_AVAILABLE | 同 line，目标更新 |
| 2 | BLOCKED | 目标树非法/更旧、契约缺失、跨 minor 超上限、跨 major |
| 3 | NEEDS_CONFIRMATION | 跨 minor（未超过 `MAX_MINOR_SPAN`）、当前版本未知、DB major |
| 5 | ERROR | SSH/集群/解析错误 |

JSON schema（节选）：

```json
{"status":"UPGRADE_AVAILABLE","exitCode":10,
 "current":{"product":"2.1-SNAPSHOT-20261206-58b7928","line":"2.1"},
 "target":{"product":"2.1-SNAPSHOT-20261208-b1f58d2","line":"2.1","contract":true},
 "reasons":["..."],
 "db":{"postgresql":{"live":"...","target":"..."},"redis":{...}}}
```

`--check-upgrade` 是只读路径：不加锁、不需要 root/备份目录，不写升级状态；
需要目标版本树含 `modules/deploy.sh`（installer 找不到时退出 2）。

## 4. 执行升级

```bash
# 1) 只读预检（release 的 upgrade_preflight；可能写 preflight.json，不备份/不升级）
sudo ./deploy-cluster.sh --upgrade-operator --release <目标版本> --upgrade-dry-run

# 2) 正式升级（release 默认 plan：预检 → 备份 → operator）
sudo ./deploy-cluster.sh --upgrade-operator --release <目标版本> --yes
```

> **2.1 → 2.2 cert-manager 前置**：2.2 默认启用 kubespray cert-manager addon(Gateway
> HTTPS/TLS 证书签发依赖)。`--upgrade-dry-run` 会先只读校验离线树含 cert-manager
> v1.15.3 三镜像及 kubespray 树版本一致(`ensure-cert-manager-addon.sh --check`)；正式
> 升级在调用 release 的 operator 升级前自动按当前 NODES 生成并校验 inventory `hosts.yml`、
> 同步 addons.yml/placement、预加载镜像并按配置仓库名补镜像 tag 别名、应用 kubespray
> `cert_manager` role 并等待 CRD 与 `cert-manager`/`cert-manager-cainjector`/
> `cert-manager-webhook` 三个 Deployment 就绪，确保 operator TLS bootstrap 时 cert-manager
> 已可用(缺离线镜像/未就绪时升级直接失败，退出码 2/5)。显式 `CERT_MANAGER_ENABLED=false`
> 可跳过该步骤(同时 Gateway TLS 引导会跳过)。

可选参数：

| 参数 | 作用 |
|---|---|
| `--to-release <ver>` | 目标版本；默认取版本树 `release.env` 的 `RELEASE_VERSION` |
| `--backup-dir <dir>` | 自定义备份目录（默认 `/var/lib/cubestack/upgrade-backup/<ts>`） |
| `--accept-version-cross` | 显式接受跨 minor（默认最多 1 个；见下方例外） |
| `--allow-db-major-upgrade` | 允许 PG/Redis major 变化（仍需独立 runbook） |
| `--accept-storage-change` | 接受存储变更（release 预检判定） |
| `--accept-config-drift` | 接受 HA/registry/serviceExposeMode 漂移 |

**版本跨度策略**

| 当前 → 目标 | 默认行为 |
|---|---|
| 同 line（2.1.x → 2.1.y） | 允许 |
| 跨 1 个 minor（2.1 → 2.2） | 需 `--accept-version-cross`，否则退出 3 |
| 跨多个 minor（2.1 → 2.3） | 默认退出 2；例外：`CUBESTACK_UPGRADE_MAX_MINOR_SPAN=2` + `--accept-version-cross` 放行（退出 3 → 加 flag 后通过） |
| 跨 major（2.x → 3.x） | 永远退出 2（提高 MAX_MINOR_SPAN 也不放行），需独立迁移 runbook |

例外示例（2.1.0 → 2.3.0）：

```bash
# cluster.conf（installer 会透传给 release）
CUBESTACK_UPGRADE_MAX_MINOR_SPAN=2

sudo ./deploy-cluster.sh --upgrade-operator --release <2.3 目标树> \
  --accept-version-cross --yes
```

升级模式与其他计划互斥：`--fresh`、`--with-k8s`、`--with-scale`、`--phase`、
`--only`、`--enable`、`--skip` 均退出 1；`--steps` 只允许 `platform_modules`。
`CUBESTACK_PLATFORM_STEPS` 是调试逃生口（显式设置才透传 `--steps`）。

> 重装基座门禁：若集群已存在且未加 `--fresh`，默认部署会中止，并提示
> `--check-upgrade`（只读检查版本）与 `--upgrade-operator`（不动 K8s 基座）两条路径。

## 5. installer → release 环境变量契约

`deploy-cluster.sh --upgrade-operator` 在调用 `modules/deploy.sh` 前导出：

```bash
CUBESTACK_MODULE_ACTION=upgrade
CUBESTACK_UPGRADE_TO_VERSION=<目标版本>
CUBESTACK_UPGRADE_BACKUP_DIR=<绝对路径>
CUBESTACK_UPGRADE_ALLOW_DB_MAJOR=false|true
CUBESTACK_UPGRADE_ALLOW_STORAGE_CHANGE=false|true
CUBESTACK_UPGRADE_ACCEPT_CONFIG_DRIFT=false|true
CUBESTACK_UPGRADE_ACCEPT_VERSION_CROSS=false|true
CUBESTACK_UPGRADE_MAX_MINOR_SPAN=1            # 例外跨版本(2.1->2.3 设 2)
CUBESTACK_UPGRADE_PUSH_EXTRA_IMAGES=true|false # 升级时只推送新增的 dev-lab/model 镜像(默认 true)
CUBESTACK_PLATFORM_MODULES_DIR=<版本树 modules 路径>
CUBESTACK_OPERATOR_CONF=<版本树 modules/config/cubestack-operator.conf>
CLUSTER_CONF=<installer cluster.conf>
CUBESTACK_OFFLINE_ROOT=<版本树 offline-files>
```

约定：

- 布尔值统一小写 `true|false`；
- release 不得覆盖 `CUBESTACK_MODULE_ACTION`；
- `modules/config/cubestack-operator.conf` 只放**静态、基本不改**的配置；当前为空，
  所有可调项由代码 `${VAR:-默认}` + 环境变量/cluster.conf 覆盖；
- 当前版本只从集群读取（CSC `releaseRef` → release ConfigMap），不接受 `--from-release`。

## 6. installer 编排实现

| 位置 | 职责 |
|---|---|
| `deployments/scripts/deploy-cluster.sh` | `--upgrade-operator` / `--check-upgrade` / `--upgrade-dry-run` 参数与计划门禁；版本树解析；契约 v2 握手；env 导出；Ceph 确认/数据闸/重装门禁提示；升级前置 cert-manager addon 编排与 dry-run 预检 |
| `deployments/scripts/tools/k8s/ensure-cert-manager-addon.sh` | 升级前置：离线三镜像 RepoTag/kubespray 树版本检查(`--check` 只读)、同步 addons.yml placement、按 NODES 生成并校验 hosts.yml、预加载并应用 cert-manager addon(含配置仓库名 tag 别名)、等待 CRD + 三 Deployment 就绪 |
| `modules/03_addon/54_platform_modules.sh` | 适配层：NODES 5→10 字段规范化；升级动作转交 `--upgrade`；导出契约变量；退出码 2–5 透传 |
| `deployments/scripts/lib-common.sh` | `platform_release_modules_dir` 版本树定位；`platform_data_guard` 通用数据闸（优先调 release `--check-platform-data`） |
| `deployments/scripts/lib-module.sh` | 模块退出码传播；优雅覆盖/teardown 数据保护 rc=3 致命 |

`--check-upgrade` 只读：installer 不做预检/备份，解析目标树 `modules/deploy.sh` 后
直接调用 release `deploy.sh --check-upgrade`，原样透传 stdout/JSON/退出码。

## 7. 结果、备份与回滚（摘要）

- 结果文件：`<backup-dir>/upgrade-result.json`（成功 `phase=Complete`，失败 `phase=Failed`）；
- 备份目录：`READY`、`meta.json`、`cluster/`、`crds/`、`storage/`、`database/`；
- 回滚：`helm rollback` 只回滚 Helm 资源；CRD/CR 与数据库需从备份目录手工恢复；
  Phase 1 不提供 `restore` 子命令；不要用 `--fresh` 回滚。

完整字段/退出码/门禁细节见 release 文档。

## 8. 验收检查

1. `--upgrade-operator --yes` 退出码 0；
2. `<backup-dir>/READY` 与 `meta.json` 存在，`meta.json.files[]` sha256 与文件一致；
3. `<backup-dir>/preflight.json`：`phase=PreflightPassed`、`blockedReasons=[]`；
4. `<backup-dir>/upgrade-result.json`：`phase=Complete`、`blockedReasons=[]`、`pvcUids` 与升级前一致；
5. `helm list -n cubestack-system` revision 前进；CSC `Ready=True`，数据组件 Ready。

## 9. 非目标（Phase 2）

- 不自动把数据 PV 改为 `Retain`，不启用 `ceph-rbd-durable`/`cephfs-durable` 数据面 SC；
- 不提供备份 `restore` 工具；
- Operator 本体（CRD/Storage Manager、升级状态、有序调和）属于后续阶段。

> 原双视角设计稿中的 operator 侧/组件矩阵/文件级改动清单已并入实现或迁移到
> release 仓库文档；本文以当前 installer 可执行行为为准。
