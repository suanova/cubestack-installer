# CubeStack Operator 升级改造设计（双视角）

> 状态：设计草案 · 2026-12-02 · 分支 `upgrade-cubestack`
>
> 分析基线：公共仓库 `89b2dea`；当前发布树 `/data/releases/2.1.0`。
> 本文只讨论 **cubestack-operator / 平台组件升级**，不涉及 K8s 基座原地升级（见 `docs/cluster-upgrade-path.md`）。
>
> 说明：cubestack-operator 源码不在本仓库。本文中“operator 侧应如何改”是基于当前
> CRD、chart、release manifest 与安装脚本可见行为提出的设计项，具体实现需在
> cubestack-operator / cubestack-release 仓库落地。

---

## 0. 结论与目标

当前安装链路能完成 `helm upgrade --install`，但还不是一次“可备份、可验证、可回滚、
数据安全”的平台升级。最关键的结论：

1. **升级 ≠ 重建。** `--fresh`、`cluster-teardown --uninstall`、`ceph-cleanup --delete-cluster`
   都是数据销毁路径，不能作为升级入口。
2. **数据面优先级最高。** cuberouter 的 PostgreSQL/Redis、cubepilot 的 PVC、Prometheus/Thanos
   的 PVC 必须默认 `Retain`，升级路径不得删除或重建 PVC。
3. **CRD 必须先于控制器升级。** Helm 不会在 upgrade 时更新 `crds/`；顶层 operator CRD 已有人工
   apply，但 CloudNativePG、redis-operator、Prometheus Operator、Gateway API、LWS 等组件的
   CRD 没有统一升级机制。
4. **数据库大版本必须单独处理。** PostgreSQL 16→17、Redis 7→8 不能交给普通滚动升级；
   必须备份、停机/迁移、验证后切换。
5. **升级必须是一个显式模式。** 有独立入口、预检、备份门禁、失败硬停、真实组件验收和回滚说明，
   而不是 `install` 路径的副作用。

本次改造的目标：

- 新增 `--upgrade-operator` 语义：只动 operator/平台组件，不碰 K8s、Ceph、节点。
- 升级前只读预检 + 强制备份；升级中失败即停；升级后验证真实 CSC、数据库、PVC。
- operator 侧建立版本/CRD/存储/健康/顺序/回滚的统一机制。
- installer/release modules 侧建立入口、预检、备份、存储保护、验证的完整契约。

---

## 1. 升级模型与核心不变量

### 1.1 升级模型

```text
目标 release 树
   │
   ├─ 预检（只读）: 版本/身份/CRD/存储/DB/备份
   ├─ 备份（控制面 + 数据面）
   ├─ 数据 PV reclaimPolicy → Retain
   ├─ apply CRDs（operator + 所有组件）
   ├─ upgrade operator（helm --atomic）
   ├─ operator 调和：按依赖顺序升级组件
   │     CRDs → 基础 operator → 数据库/中间件 → 应用/无状态组件
   ├─ 等真实 CSC Ready + DB/PVC 健康
   └─ 验证 + 报告 + 保留备份
```

### 1.2 不变量

| # | 不变量 | 说明 |
|---|---|---|
| I1 | 升级不删除数据 PVC | 任何组件 chart 升级/回滚都不能删除数据 PVC；删除只允许显式 `delete-data` |
| I2 | 数据 PVC 的 SC/accessModes/name 不可变 | 变更必须走“新建 PVC + 数据迁移”，不能原地升级 |
| I3 | 数据 PV 默认 Retain | 升级前 patch `persistentVolumeReclaimPolicy=Retain` |
| I4 | CRD 先于控制器 | 组件 chart 的 `crds/` 必须先 apply，再升级对应 operator/controller |
| I5 | DB major 不自动跨 | PG/Redis major 变化必须显式允许并走独立 runbook |
| I6 | 失败不静默 | 预检/备份/CRD/helm/健康检查失败必须非 0 退出，不能 `|| warn` 后继续 |
| I7 | 升级身份不变 | namespace/release/CR name 必须与现有实例一致，禁止创建第二套 |
| I8 | 真实组件验收 | 不用“全禁用冒烟 CR”代替真实 CSC/DB/PVC 验证 |

---

## 2. cubestack-operator 侧：各组件优化与 Gap 修复

### 2.1 Operator 核心机制改造（所有组件共用）

当前 operator 的能力主要是“按 catalog 安装/调和组件 + status”。升级场景缺少以下机制，
建议在 operator 层统一补齐，而不是每个组件各写一套。

#### 2.1.1 升级计划与状态

新增/扩展 CRD 字段（示意）：

```yaml
spec:
  releaseRef:
    name: cubestack-release-...
  upgrade:
    mode: auto | manual          # 默认 auto；manual 需人工推进
    allowDBMajorUpgrade: false   # 默认 false
    allowStorageChange: false    # 默认 false
    paused: false                # 备份/维护窗口可暂停调和
status:
  observedRelease: ...
  componentVersions:
    cuberouter:
      chart: 2.1.0-sha...
      postgresql: 16.15
      redis: 7.4.11
  upgrade:
    phase: Preflight | BackupRequired | ApplyingCRDs | UpgradingComponents | Verifying | Complete | Failed
    conditions: [...]
    blockedReasons: [...]
  storage:
    dataPVCs:
      - namespace: ...
        name: ...
        storageClass: ceph-rbd-ephemeral
        reclaimPolicy: Delete
        phase: Bound
```

作用：

- installer 可以读取 `status.upgrade.phase` 做统一等待，不再靠 sleep/rollout status。
- 任何组件升级阻塞都有结构化原因，便于自动预检和人工排障。
- `paused` 让 installer 在备份期间阻止 operator 继续调和。

#### 2.1.2 CRD Manager

问题：Helm 只在 CRD 不存在时创建 `crds/`，upgrade 不会更新已有 CRD。当前 installer 只
apply 顶层 operator chart 的 CRD；组件子 chart（CNPG/redis-operator）没有统一处理。

operator 侧建议：

1. 每个组件 chart 在升级前解包，提取 `crds/*.yaml`（包括 dependency subchart 的 `crds/`）。
2. 按依赖顺序 `kubectl apply --server-side --force-conflicts`。
3. 记录 CRD 名称/版本/存储版本到 `status.componentVersions.crds`。
4. CRD apply 失败 → 阻止该组件升级，`status.upgrade.blockedReasons` 给出 CRD 名称/错误。
5. **永不自动删除 CRD**；删除只允许显式运维动作。
6. 对带 conversion webhook 的 CRD，先确保 webhook 可用，再 apply 新版本。

组件 CRD 清单（当前发布树可见）：

| 组件 | CRD 来源 | 当前安装器是否显式 apply | 升级前必须 apply |
|---|---|---|---|
| cubestack-operator | `cubestack-operator-chart/crds/operator.cubestack.io_cubestackclusters.yaml` | **是（唯一）** | 是 |
| cubestackControllerManager | `cubestack-controller-manager-chart/crds/`（ai.cubestack.io / ipam.cubestack.io） | 否 | 是 |
| cubepilot | `cubepilot-chart/crds/`（ai.cubestack.io agent*） | 否 | 是 |
| cuberouter / CloudNativePG | `cuberouter-chart/charts/cloudnative-pg/crds/crds.yaml` | 否 | 是 |
| cuberouter / redis-operator | `cuberouter-chart/charts/redis-operator/crds/crds.yaml` | 否 | 是 |
| prometheus | Prometheus Operator CRDs（operator 内置 asset） | 否 | 是 |
| perses | Perses Operator CRDs（operator 内置 asset） | 否 | 是 |
| envoyGateway | Gateway API + Envoy Gateway CRDs（operator 内置 asset） | 否 | 是 |
| aiGateway | AI Gateway CRDs（operator 内置 asset） | 否 | 是 |
| lws | LWS CRDs（operator 内置 asset） | 否 | 是 |
| cubestackPortal / cubestackDocs | 无独立 CRD | — | — |
| observability / modelBundles | 复用 Prometheus/Perses/ai.cubestack.io CRD | — | — |
| exporters / ceph | 无独立 CRD（ceph 只 patch 现有 CephCluster） | — | — |

##### 当前未显式 apply 的 operator / CRD 清单

当前 `cubestack_operator.sh` 只显式 apply 一个 CRD：

```text
cubestackclusters.operator.cubestack.io
  ← cubestack-operator-chart/crds/operator.cubestack.io_cubestackclusters.yaml
```

其余 operator/CRD 都**没有**走安装器的 `kubectl apply` 路径，而是依赖组件 chart 的
Helm `crds/`（首次 install 创建）或 operator 内置 asset：

| Operator / 组件 | CRD group | 主要 CRD | 当前实际部署方式 | 升级风险 |
|---|---|---|---|---|
| **CloudNativePG** | `postgresql.cnpg.io` | `Cluster`、`Backup`、`ScheduledBackup`、`Pooler`、`Database`、`DatabaseRole`、`ImageCatalog`、`ClusterImageCatalog`、`Publication`、`Subscription`、`FailoverQuorum`（11 个） | `cuberouter-chart/charts/cloudnative-pg/crds/crds.yaml`；Helm 首次安装创建，upgrade 不更新 | **最高**：DB 控制器/DB CRD |
| **redis-operator** | `redis.redis.opstreelabs.in` | `Redis`、`RedisCluster`、`RedisReplication`、`RedisSentinel`（4 个） | `cuberouter-chart/charts/redis-operator/crds/crds.yaml`；Helm 首次安装创建，upgrade 不更新 | **高**：DB 控制器 |
| **cubestack-controller-manager** | `ai.cubestack.io` | `Dataset`、`DevEnvironment`、`InferenceRuntimeProfile`、`InferenceService`、`ModelVersion`、`VMEnvironment`、`VMImage`（7 个） | `cubestack-controller-manager-chart/crds/`；组件 chart 安装时创建 | **高**：平台 CRD、VAP、immutable 字段 |
| **cubestack-controller-manager** | `ipam.cubestack.io` | `IPClaim`、`IPPool`（2 个） | 同上 | 中：网络 IPAM |
| **cubepilot** | `ai.cubestack.io` | `AgentInstance`、`AgentTemplate`、`Skill`、`TaskRun`、`Task`、`TaskTemplate`（6 个） | `cubepilot-chart/crds/`；组件 chart 安装时创建 | 中：Agent/Task CRD |
| **lws** | `leaderworkerset.x-k8s.io`（以目标 asset 为准） | LeaderWorkerSet 等 | operator 内置 asset | 高：CRD/controller |
| **envoyGateway** | `gateway.networking.k8s.io` + `gateway.envoyproxy.io`（以目标 asset 为准） | Gateway API、EnvoyProxy 等 | operator 内置 asset | 高：Gateway 控制器/CRD |
| **aiGateway** | `aigateway.envoyproxy.io`（以目标 asset 为准） | AI Gateway 相关 CRD | operator 内置 asset | 中：依赖 envoyGateway |
| **prometheus** | `monitoring.coreos.com` | Prometheus、Alertmanager、ServiceMonitor、PodMonitor、PrometheusRule、ThanosRuler 等 | operator 内置 asset | 高：监控 CRD/PVC |
| **perses** | `perses.dev`（以目标 asset 为准） | Perses、PersesDashboard 等 | operator 内置 asset | 中：Dashboard CRD |

说明：

- “operator 内置 asset”表示这些 CRD 不在当前 release 树的 5 个 first-party chart 里，
  由 `cubestack-operator` 镜像/资产安装；安装器侧没有显式 apply。operator 内部是否自行
  `kubectl apply` 需以其实现为准；如果内部同样使用 Helm `crds/`，则受同样的 upgrade 限制。
- `cubestackPortal`、`cubestackDocs` 没有 CRD；`observability` 复用 Prometheus/Perses CRD；
  `modelBundles` 复用 `ai.cubestack.io` CRD；`exporters`/`ceph` 没有独立 CRD。

##### Helm 的 CRD 语义（为什么必须手工 apply）

这是 **Helm 的设计决策/特性，不是某个 Helm 版本的 bug**。升级 Helm 小版本或大版本都不会
改变这个行为；也没有 `--upgrade-crds` 之类的开关。

| 操作 | Helm 对 `crds/` 的行为 |
|---|---|
| `helm install` | 在渲染模板前安装 `crds/`；已存在的 CRD 跳过（只告警），**不比较版本** |
| `helm upgrade` | **不创建、不更新、不删除** `crds/`；即使新 chart 新增了 CRD，也不会被安装 |
| `helm upgrade --install`（release 已存在） | 走 upgrade 路径，同上；只有 release 不存在时才走 install 路径 |
| `helm uninstall` | 不删除 CRD |
| `--dry-run` | 不处理 `crds/` |

Helm 官方文档原话：

> "There is no support at this time for upgrading or deleting CRDs using Helm. This was
> an explicit decision after much community discussion due to the danger for unintentional
> data loss."

设计原因是：CRD 是集群级 API，Helm 不想在 upgrade/uninstall 时自动改 schema 或删除 CRD，
避免误删数据/破坏其他使用该 CRD 的组件。该机制从 Helm 3 引入 `crds/` 目录（PR #6243）
时就定下；截至 Helm 4 仍沿用相同的 CRD 生命周期语义。

对本项目的影响：

- `cubestack_operator.sh:1186-1205` 的注释和做法正是对这个特性的规避：顶层 operator chart
  的 `crds/` 手工 `kubectl apply --server-side`；
- 但 `cuberouter-chart/charts/cloudnative-pg/crds/crds.yaml` 和
  `cuberouter-chart/charts/redis-operator/crds/crds.yaml` 属于组件子 chart，当前没有显式
  apply → 新版本 CRD 不会生效；
- **换 Helm 版本不能修复这个问题**；`--skip-crds` 只影响 install，`--force` 也不处理 CRD。

常见修复方式：

| 方案 | 做法 | 适用性 |
|---|---|---|
| **升级前手工 apply（当前设计采用）** | `kubectl apply --server-side -f <chart>/crds/`，包括 subchart `crds/` | 已有 release 的最小改动；需自行处理版本/转换 Webhook 顺序 |
| **独立 CRD-only chart（长期推荐）** | 把 CRD 拆成单独 chart/release，独立管理安装/升级/删除 | 最干净；需要改造 chart 打包与发布流程 |
| **CRD 放进 `templates/` + `keep`** | 用 `helm.sh/resource-policy: keep`，让 `helm upgrade` 像普通资源一样更新，`uninstall` 不删除 | 可随 chart 升级；需处理模板渲染、dry-run、安装顺序与 CRD 校验 |
| **Hook Job** | 用 pre-upgrade hook Job 执行 `kubectl apply` | 注意 CRD 与 CR 的 chicken-and-egg；权限/镜像/失败重试复杂 |

本项目建议：**Phase 1 采用手工 apply（覆盖 operator + 所有组件 subchart），Phase 3 再把
组件 CRD 抽成独立 CRD chart**，避免长期依赖安装脚本里的解包逻辑。

#### 2.1.3 Storage Manager

问题：默认 SC 是 `ceph-rbd-ephemeral`（`reclaimPolicy: Delete`），durable 类存在但不用；
PG/Redis/cubepilot 的存储值没有统一锁定。

> **澄清：正常升级不应该是 uninstall/delete。**
> 正常路径只做 `helm upgrade` 同一 release + patch 同一 CR；`helm upgrade` 本身不会删除
> 仍然存在且仍被模板引用的 PVC。下面这些才是需要防住的“升级过程中删 PVC”路径：
>
> 1. **新 chart 删除或改名了 PVC/CR 资源**：Helm upgrade 会 prune 旧 release 中不再存在的
>    对象；如果 PVC 是 chart 模板资源（例如 cubepilot 的 `cubepilot-api-data`），新版本删除/
>    改名该 PVC 时，旧 PVC 会被 Helm 删除。
> 2. **operator 用 delete+recreate 实现升级**：为绕过不可变字段（StatefulSet
>    `volumeClaimTemplates`、storageClass、chart 改名/namespace 变化），先 `helm uninstall`
>    或删 CR 再重装；cuberouter chart 的 README 明确 `helm uninstall` 会删 PVC，DB operator
>    也可能随 CR 删除处理 PVC。
> 3. **升级失败后的 cleanup/rollback**：失败清理、人工回滚误用 uninstall/delete。
> 4. **CSC 删除级联**：chart values 的 `deletePolicy` 为 `uninstall`，误删 CSC、`--fresh`
>    或 teardown 会级联删组件和 PVC。
> 5. **DB CR 删除**：CNPG/Redis CR 删除时按 retentionPolicy 处理 PVC；默认/配置不当时会删。
>
> Storage Manager 的目标是：正常升级保持 release/CR/PVC identity 不变；即使异常路径发生，
> 也不得删数据 PVC。
>
> **reclaimPolicy 的触发时机**：`Delete` 只在 PVC/PV 被释放或删除时生效。同 release、
> 同 PVC 名称的纯 `helm upgrade` 不会删除 PVC/PV，因此 `Delete` 也不会触发，数据不会因为
> “仅仅 upgrade”被删。数据安全的前提是 upgrade 不导致 PVC 对象被 prune/重建；一旦新 chart
> 删除/改名 PVC、operator 用 uninstall+install/删 CR、或人为删 CSC，`Delete` 才会销毁后端
> 数据；`Retain` 则保留 PV（Released），但 PVC 仍需手工恢复/重新绑定。

operator 侧建议：

1. **数据 PVC 标识**：给所有数据面 PVC 打 label/annotation：
   ```yaml
   cubestack.io/data: "true"
   cubestack.io/component: cuberouter
   cubestack.io/retention: retain
   ```
2. **默认可保留**：数据面组件默认 `retentionPolicy: retain`；`deletePolicy` 只控制
   workloads/CR，不控制数据 PVC。新增 `spec.components.<x>.deleteData: false` 显式开关。
3. **PV Retain**：组件首次创建/PVC Bound 后，operator 可检查 PV
   `persistentVolumeReclaimPolicy`；若为 Delete，给出 condition 或按 `retentionPolicy`
   patch 为 Retain（更稳妥由 installer 预检做，operator 只告警）。
4. **不可变字段保护**：
   - 对比 live CR 的 `storageClassName`/`accessModes`/PVC 名称与目标值；
   - 变更时拒绝升级并给出 `StorageChangeRequiresMigration` 条件；
   - 容量增加检查 SC `allowVolumeExpansion`；禁止缩小；
   - 对 StatefulSet `volumeClaimTemplates` 不做原地修改。
5. **数据面 SC 选择**：
   - 新增 `global.dataStorageClass`（或 `spec.components.<x>.storageClass`）；
   - Ceph 场景默认 `ceph-rbd-durable`（RWO）/`cephfs-durable`（RWX），而不是 `*-ephemeral`；
   - local-path 用于数据面时给出 `LocalPathDataRisk` condition，默认阻止 DB。
6. **不重建 PVC**：组件升级只允许 `helm upgrade` 同一 release + patch 同一 CR；禁止
   uninstall+install、delete+recreate、改 release/namespace/PVC 名称。若必须重建 workload，
   先 orphan PVC 并确认新 workload 复用同一 PVC。

#### 2.1.4 有序调和与健康门

当前 operator 是 level-triggered 调和，但没有明确“升级顺序 + 等待门”。建议：

```text
1. CRDs（所有组件）
2. 基础 operator：CNPG、redis-operator、Prometheus Operator、Perses Operator、
   Envoy Gateway、LWS、cubestack-controller-manager
3. 中间件实例：CNPG Cluster、RedisReplication、Prometheus/Alertmanager/Thanos
4. 应用：cuberouter、cubepilot、portal、docs、ai-gateway
5. 资产：observability、modelBundles
```

每个阶段必须有 `Ready` 门：

- operator Deployment `Available`；
- CRD `Established`；
- CR `Ready`/`Healthy`；
- 数据 PVC `Bound`；
- 数据库 `readyInstances`/复制健康；
- 应用 readiness probe 通过。

未通过 → 停止后续阶段，`status.upgrade.phase=Failed`，保留现场，不自动回滚数据面。

#### 2.1.5 配置漂移与隐式缩容

当前 installer 会无条件纠正 `global.ha.enabled`、`imageRegistry`、`serviceExposeMode`、
cubepilot 存储等。升级时这些 patch 可能触发数据库缩容/迁移。operator 侧建议：

- 升级期间只接受 `releaseRef`/版本相关变更；
- 对 `global.ha`、registry、expose、storage 的差异，先写入
  `status.upgrade.blockedReasons`，要求显式 `spec.upgrade.allowConfigDrift=true`；
- 特别是 `ha.enabled` 变化会切换 cuberouter `deployMode`，必须与 DB 备份/缩容流程绑定。

#### 2.1.6 Secret / Webhook / 回滚

- **Secret**：组件 chart 依赖 Helm `lookup` 复用已有密码；operator 渲染时必须使用集群感知的
  Helm 渲染，否则 `lookup` 为空会轮换密码。operator 应在 `status` 暴露实际使用的 secret 名，
  升级前对比名称/键是否变化。
- **Webhook**：CRD apply、webhook 证书轮换、controller 升级三者顺序要正确；新 CRD 的
  conversion webhook 不可用时不得继续。
- **回滚**：保留上一版本 chart/values 和 `status.upgrade.history`；operator 可支持
  `spec.upgrade.rollbackTo`，但必须明确：CRD/DB 数据不会自动回滚，需要 installer 的备份。

### 2.2 组件矩阵

| 组件 | 数据面/CRD | 升级风险 | 当前 gap（operator 侧） | 修复建议 |
|---|---|---|---|---|
| **cuberouter** | PostgreSQL(CNPG) + Redis + CNPG/redis CRD；PG/Redis PVC | 最高：DB major、CRD、SC/容量、Secret、应用 migration | 无 DB 版本门禁；不 apply 子 chart CRD；不锁 PG/Redis 存储；不等待 DB Ready；不备份 | CNPG/Redis CRD 先行；DB major 门禁；存储值锁定；`retentionPolicy: retain`；按 CNPG/Redis/应用顺序升级；等待 `Cluster Healthy` + `RedisReplication Ready`；暴露 DB 版本/健康 status |
| **cubepilot** | PVC（api data + agents skill repo）；agent CRD | PVC 不可变；RWO/RWX；Deployment 滚动 Multi-Attach | installer 事后 pin SC；operator 未声明式保护 | 在 CR 中锁定 live SC/accessModes/PVC 名称；单 RWO Deployment 用 Recreate；PVC retain；升级前校验 CephFS 后端 |
| **prometheus** | Prometheus Operator CRD；Prometheus/Alertmanager/Thanos PVC | CRD 升级；PVC/retention；webhook | 未统一 apply CRD；未锁 PVC/retention | CRD 先行；保留 SC/容量/retention；扩容检查 SC；等待 StatefulSet Ready |
| **perses** | Perses Operator CRD；可能 PVC | CRD；dashboard 兼容 | 未统一 apply CRD | CRD 先行；保留 storage；等待 Ready |
| **observability** | 依赖 Prometheus/Perses CRD | CRD 未就绪导致资产 apply 失败 | 资产 apply 顺序无门 | 在 prometheus/perses Ready 后 apply；失败不阻塞核心组件但标 Degraded |
| **lws** | LWS CRD；无数据 | CRD/webhook；现有 LeaderWorkerSet 中断 | 未统一 apply CRD | CRD 先行；等待 controller/webhook；不重建现有 LWS |
| **envoyGateway** | Gateway API + Envoy Gateway CRD；webhook | CRD 版本/转换；Gateway/EnvoyProxy 配置 | 未统一 apply CRD；未保留 EnvoyProxy | CRD 先行；保留 Gateway/EnvoyProxy/Service 类型；等待数据面 Ready |
| **aiGateway** | AI Gateway CRD；依赖 envoyGateway | CRD；依赖顺序 | 未统一 apply CRD | 在 envoyGateway Ready 后升级；CRD 先行；等待 extproc |
| **cubestackControllerManager** | ai.cubestack.io / ipam CRD；VAP；现有 CR | CRD/VAP 更新；InferenceRuntimeProfile immutable；webhook | 未统一 apply CRD/VAP；immutable 迁移靠 installer 特判 | CRD/VAP 先行；对 immutable CR 提供迁移/重建策略；等待 controller Ready；备份 CR |
| **cubestackPortal** | 无 PVC；secret/ingress | secret/htpasswd；镜像 | 低风险 | 保留 secret；滚动升级；等待 readiness |
| **cubestackDocs** | 无 PVC | 镜像/文档内容 | 低风险 | 滚动升级；等待 readiness |
| **modelBundles** | ConfigMap 归档；依赖 controller-manager CRD | 归档变化；bundle 集合变化；旧 ConfigMap 残留 | 未清理旧 CM；未等 CRD | 用 digest 命名 immutable CM；`spec.bundles` 精确集合；CRD Ready 后 apply；清理旧 CM 只告警 |
| **exporters（bmc/metax）** | 无 PVC；secret；patch MetaX CR | secret 缺失；外部 operator 不存在 | MetaX patch 失败可能影响组件状态 | 保留 secret；patch 幂等；外部 operator 缺失时 Skipped 而非 Failed |
| **ceph** | 只 patch 现有 CephCluster monitoring；无数据 | 误改 Ceph 配置 | 无 | 幂等 patch；CephCluster 不存在时 Skipped；升级期间不切换 monitoring |
| **CubeStackCluster 核心** | releaseRef/deletePolicy/status | 身份、CRD、配置漂移、静默失败 | 无 upgrade 计划/状态；chart values 的 `deletePolicy` 默认 `uninstall`（CRD 默认 `retain`）；失败不阻断 | 增加 upgrade 状态机；数据面默认 retain；CRD Manager；Storage Manager；健康门；失败硬停 |

### 2.3 重点组件：cuberouter 的升级编排

cuberouter 是唯一同时具备“数据库 + 数据库 operator + CRD + PVC + Secret + 应用 migration”
的组件，建议 operator 单独实现升级策略：

```text
1. 校验 CNPG/Redis CRD 可 apply；记录旧 CRD 版本
2. apply cloudnative-pg/crds/crds.yaml、redis-operator/crds/crds.yaml
3. 升级 cloudnative-pg operator（等待 Deployment Available）
4. 升级 redis-operator（等待 Deployment Available）
5. 校验 PostgreSQL major：
   - 目标 imageName major == 当前 major → 允许滚动
   - 不一致 → status UpgradeBlocked(DBMajorUpgradeRequired)
6. 校验 Redis major 同理
7. 锁定 PG/Redis 存储：
   - storageClassName/accessModes/PVC name 不变
   - size 不变或仅允许扩容（SC allowVolumeExpansion）
   - deployMode/ha 不隐式切换
8. 升级 CNPG Cluster（primaryUpdateStrategy=switchover，避免主库直接重启）
9. 等待 Cluster Healthy、readyInstances==instances、复制正常
10. 升级 RedisReplication，等待 Ready、sentinel quorum 正常
11. 升级 cuberouter 应用（先确认 migration 策略；多副本滚动需 migration 锁）
12. 验证 SQL_DSN、Redis PING、/api/status、关键表数据量
```

其中第 5/6/7 步应在 `status.upgrade.blockedReasons` 里给出可读原因，让 installer 在
预检阶段就能拦住，而不是等 Helm/operator 失败。

### 2.4 首个升级 hop 的引导问题（bootstrap）

**结论**：2.1.2 的 CRD Manager、2.1.3 的 Storage Manager 可以在下一个 operator 版本实现，
但它们**只能从“已经装上新版本之后”的下一次升级开始生效**。第一次从当前版本升到新版本时，
当前 operator 没有这些机制，必须由 installer / release modules 代偿。

可以基于当前已部署的 CRD/PVC/PV 做原地升级，但需要满足以下前提：

1. **CRD 向后兼容**：目标 CRD 能 apply 到现有 CRD 上；现有 CR 不被 prune、不会因转换
   Webhook 缺失而读不到。
2. **operator 支持 adoption**：新 operator 使用现有 CSC/CR/PVC/PV，不要求重建；不得改
   PVC 名称、storageClassName、accessModes，不得缩小容量。
3. **存储不变**：PG/Redis/cubepilot 的现有存储值保持；如需扩容，SC 必须支持
   `allowVolumeExpansion`；如需换 SC/accessModes，必须先迁移，不能作为首跳。
4. **组件 CRD 先 apply**：CNPG/redis-operator 等组件 CRD 与现有 DB CR 兼容；先 apply
   新 CRD，再升级对应 operator。
5. **数据 PV 已 Retain + 备份完成**：首跳没有新 Storage Manager 的保护，必须由 installer
   先 patch PV `Retain`、完成逻辑备份/PVC 快照。
6. **新默认值兼容**：新 CRD/chart 的默认值（`deletePolicy`、`retentionPolicy`、`ha`、
   storage size）不得改变现有行为；特别是不能因默认值变化触发 DB 缩容/删除。
7. **新 operator 不把现有资源当 drift 重建**：Storage Manager 首次运行时必须是
   “adoption/只读识别”，不能因为现有 PVC 没有 `cubestack.io/data` 标签或 SC 是
   `*-ephemeral` 就重建/迁移。

首跳的推荐顺序：

```text
installer preflight（版本/CRD/存储/DB/备份）
  → 备份 + 数据 PV Retain
  → apply 新 CRD（operator + 所有组件 subchart）
  → helm upgrade operator（当前 operator → 目标版本）
  → 新 operator adoption：接管现有 CSC/CR/PVC/PV，不重建
  → 验证真实 CSC/DB/PVC UID
  → 后续升级再由新 operator 的 CRD Manager/Storage Manager 接管
```

风险与缓解：

| 风险 | 说明 | 缓解 |
|---|---|---|
| **Bootstrap 空窗** | 当前 operator 没有 CRD/Storage Manager，首跳没有内建保护 | installer/release modules 必须代偿：预检、备份、PV Retain、CRD apply、存储锁定、PVC UID 对比 |
| **CRD 版本偏斜** | 新 CRD 已 apply、旧 operator 仍在运行的窗口 | 优先做向后兼容的 CRD 变更（只加字段）；不兼容变更需停机窗口并评估 conversion webhook/CR 读取路径 |
| **Adoption 变成 recreate** | 新 operator 把现有资源当 drift，删除/重建 PVC/CR | 新 operator 首次接管必须走 adoption 模式；禁止 delete+recreate；PVC UID 前后对比 |
| **默认值变化** | 新 CRD/chart 默认 `deletePolicy`/retention/HA/storage 改变 | 升级前显式保留现有值；差异要求 `allowConfigDrift`/人工确认 |
| **CRD 不可回滚** | Helm/operator 回滚不会回滚 CRD/schema | 备份 CRD/CR；回滚只能恢复备份，不能靠 `helm rollback` |
| **组件 CRD/DB 兼容性** | CNPG/Redis CRD 与现有 CR 不兼容 | apply 前 dry-run/备份；先升级 CRD 再升级 operator；DB major 另走 runbook |
| **现有 PVC 无标签** | 当前 PVC 没有 `cubestack.io/data` 等标签 | Storage Manager 必须按组件/owner 识别 adoption，不能要求标签存在才保留 |
| **存储变更** | SC/accessModes/PVC 名称变化不可原地改 | 预检拒绝；走“新建 PVC + 数据迁移”，不混入首跳 |

因此：

- **下一个版本实现即可**：对“新版本之后”的日常升级成立；
- **首次升级不能只依赖新机制**：必须由 installer/release modules 完成首跳保护；
- **可以基于当前 CRD/PVC/PV 升级**：前提是兼容/adoption/存储不变/有备份；
- **潜在风险是真实的**：CRD 偏斜、默认值变化、adoption 变重建、存储不可变、回滚不可逆，
  都需要在首跳预检中显式拦住。

---

## 3. cubestack-installer 侧：公共脚本改造

### 3.1 入口与编排

#### 3.1.1 新增 `--upgrade-operator`

文件：`deployments/scripts/deploy-cluster.sh`

建议参数：

```text
--upgrade-operator              只升级 operator/平台组件
--from-release <ver>            可选：期望的当前版本
--to-release <ver>              目标版本（默认读取 release.env）
--backup-dir <dir>              备份目录（默认 /var/lib/cubestack/upgrade-backup/<ts>）
--dry-run                       只预检 + 打印计划，不做修改
--yes                           免交互（仍需预检/备份通过）
--allow-db-major-upgrade        显式允许 PG/Redis major 变化（仍走独立 runbook）
--accept-storage-change         显式接受存储变更（默认拒绝）
```

行为：

1. 与 `--fresh` 互斥；同时出现直接报错。
2. 强制计划只包含 `platform_modules`（或 release 的 `cubestack_operator` + verify），
   不允许包含 `k8s_deploy`/`ceph`/`ceph_csi`/`cephfs_mount`/`local_path`。
3. 设置并导出：
   ```bash
   CUBESTACK_MODULE_ACTION=upgrade
   CUBESTACK_UPGRADE_MODE=operator
   CUBESTACK_PLATFORM_STEPS=cubestack_operator
   CUBESTACK_UPGRADE_FROM_VERSION=...
   CUBESTACK_UPGRADE_TO_VERSION=...
   CUBESTACK_UPGRADE_BACKUP_DIR=...
   ```
4. 顺序：预检 → 备份 → 委托 release `deploy.sh --upgrade --steps cubestack_operator`
   → 等待/验证 → 报告。
5. 任何阶段失败非 0 退出；不自动删除备份。

#### 3.1.2 适配层传递最小步骤

文件：`deployments/scripts/modules/03_addon/54_platform_modules.sh`

当前它只支持 `CUBESTACK_MODULE_ACTION=upgrade` 转 `--upgrade`，但公共 CLI 没有调用方，
且不传 `--steps`，会跑私有默认模块（含 `dev_lab`/`model_images`）。

改造：

- 新增 `CUBESTACK_PLATFORM_STEPS`（默认空 = 私有默认集合）。
- 升级模式必须传 `--steps cubestack_operator`（或 release 约定的 upgrade step 集合）。
- 把 `CUBESTACK_UPGRADE_*` 环境变量显式 export 给私有层。
- 如果私有 `deploy.sh` 不支持 `--upgrade`，适配层在升级模式下直接报错，不降级为 install。

#### 3.1.3 `--fresh` 数据保护闸

文件：`deployments/scripts/deploy-cluster.sh`

在覆盖/卸载之前检测：

- 是否存在 `cubestackcluster.operator.cubestack.io`；
- 是否存在 label `cubestack.io/data=true` 的 PVC；
- 是否存在 `cuberouter`/`redis`/`cubepilot` 数据 PVC。

如果存在且没有 `--destroy-platform-data`，直接 abort，并打印：

```text
检测到平台数据 PVC:
  cuberouter-postgres-1 ...
  cuberouter-redis-0 ...
  cubepilot-api-data ...
--fresh 会删除这些数据。升级请使用 --upgrade-operator。
```

### 3.2 升级预检

新增：`deployments/scripts/tools/k8s/operator-upgrade-preflight.sh`

只读检查项：

| 类别 | 检查 |
|---|---|
| 版本/身份 | 已安装 helm release/chart/appVersion；目标 release.env/release.yaml；namespace/release/CR name 一致 |
| 发布树 | operator chart 存在且版本匹配；组件 chart 全部存在；组件镜像 tar/registry 可解析；release manifest 完整 |
| CRD | 顶层 + 组件 CRD 清单/版本；CRD Established；conversion webhook 可用 |
| 存储 | 数据 PVC 清单、SC、reclaimPolicy、accessModes、容量、bound node；SC 是否 allowVolumeExpansion；是否 local-path |
| 数据库 | PG/Redis 当前 major vs 目标 major；CNPG/Redis 健康/复制；Secret 名称/键 |
| 健康 | CSC Ready；组件无 Degraded；PVC 无 Terminating/Pending；无卡死 finalizer |
| 备份 | 备份目录/标记存在；备份产物大小/校验；必要时恢复演练 |

退出码约定：

```text
0  通过
2  预检阻塞（打印 blockedReasons）
3  需要人工确认（例如 DB major / 存储变更）
4  缺少备份
5  其他错误
```

### 3.3 备份模块

新增：`deployments/scripts/modules/03_addon/18_platform_backup.sh`
+ `deployments/scripts/tools/k8s/platform-backup.sh`

备份内容：

```text
<backup-dir>/
  meta.json                       # 时间/版本/集群/操作者
  crds/                           # operator + 组件 CRD
  cluster/
    csc.yaml
    release-configmaps.yaml
    helm-values.yaml
    helm-history.txt
    helm-manifest.yaml
  storage/
    pvc.yaml
    pv.yaml
    sc.yaml
  database/
    postgres.dump                 # pg_dump -Fc
    redis-dump.rdb
    redis-aof.tar.gz              # 如启用
  snapshots/
    <volume-snapshot>.yaml        # VolumeSnapshot / RBD snap 记录
```

要求：

- PostgreSQL：优先 `pg_dump -Fc`；条件允许再加 CNPG `Backup`/VolumeSnapshot。
- Redis：`BGSAVE` 后复制 `dump.rdb`；AOF 目录一并打包。
- PVC：VolumeSnapshot（需 CSI snapshotter + VolumeSnapshotClass）或 Ceph `rbd snap create`。
- 备份完成写 `meta.json` + `READY` 标记；升级入口只认 `READY`。
- 备份目录不能在待升级的 Ceph 集群内（避免 Ceph 事故连带丢失）。

### 3.4 存储保护

#### 3.4.1 数据面 StorageClass

文件：`deployments/scripts/modules/03_addon/03_ceph_csi.sh`

- 保留现有 6 个 SC；
- 新增/明确数据面选择：
  ```bash
  CUBESTACK_DATA_STORAGE_CLASS="${CUBESTACK_DATA_STORAGE_CLASS:-ceph-rbd-durable}"
  CUBESTACK_DATA_RWX_STORAGE_CLASS="${CUBESTACK_DATA_RWX_STORAGE_CLASS:-cephfs-durable}"
  ```
- `ceph-rbd-ephemeral` 继续作为默认 SC 供普通临时卷使用，但平台数据面必须显式用 durable。
- 安装/升级时对数据面 PVC 打 label：
  `cubestack.io/data=true`、`cubestack.io/retention=retain`。

#### 3.4.2 清理保护

文件：`deployments/scripts/tools/k8s/ceph-cleanup.sh`

- `PROTECT` 集合从仅 `registry-pvc` 扩展为：
  - `cuberouter-postgres-*`
  - `cuberouter-redis-*`
  - `cubepilot-api-data`
  - label `cubestack.io/data=true` 的所有 PVC；
  - Prometheus/Thanos/Alertmanager 数据 PVC（按实际 namespace/label）。
- `--delete-cluster` 默认保留数据 PVC；只有 `--delete-platform-data` 才允许删除。
- 升级模式禁止调用 `ceph-cleanup`；如果检测到升级标记，直接拒绝。

#### 3.4.3 PV Retain

预检/升级脚本对数据 PV 执行：

```bash
kubectl patch pv <pv> --type=merge \
  -p '{"spec":{"persistentVolumeReclaimPolicy":"Retain"}}'
```

记录 patch 前后的值；如果 PV 已 Retain，跳过。

#### 3.4.4 local-path 防护

- 数据面 PVC 落在 local-path 时，预检给出 `LocalPathDataRisk`，默认阻止升级；
- 如用户显式接受，要求先迁移到 Ceph RBD 或接受节点绑定风险；
- 检查 SC `allowVolumeExpansion`，local-path 不支持扩容时禁止容量变更。

### 3.5 升级后验证

新增/扩展：`deployments/scripts/modules/03_addon/55_verify_platform_upgrade.sh`
（或复用 `verify_cubestack_operator.sh` 的升级模式）

验证项：

| 类别 | 检查 |
|---|---|
| operator | Deployment Ready；镜像 tag/digest == release manifest |
| CSC | 真实 CSC Ready=True；无 Degraded；`observedRelease` 正确 |
| 数据库 | CNPG Cluster Ready、readyInstances、复制延迟；RedisReplication Ready、master/sentinel；`SELECT 1` / `PING` |
| 应用 | cuberouter `/api/status`；关键 API/数据量 |
| 存储 | 所有数据 PVC Bound；UID 与升级前一致；SC/reclaim 符合预期 |
| CRD | 所有组件 CRD Established；版本符合目标 |
| 数据 | 关键表行数/校验和；可选业务冒烟 |

特别要求：**不使用全禁用冒烟 CR 作为升级验收**。冒烟 CR 只验证 operator 调和链路，
不能证明真实平台/数据库可用。

### 3.6 文件级改动清单（installer）

| 文件 | 改动 |
|---|---|
| `deployments/scripts/deploy-cluster.sh` | 新增 `--upgrade-operator`；与 `--fresh` 互斥；计划门禁；数据保护闸；委托升级 |
| `deployments/scripts/modules/03_addon/54_platform_modules.sh` | 传递 `CUBESTACK_PLATFORM_STEPS` / `CUBESTACK_UPGRADE_*`；升级模式不降级 install |
| `deployments/scripts/tools/k8s/operator-upgrade-preflight.sh` | 新增：版本/CRD/存储/DB/备份预检 |
| `deployments/scripts/modules/03_addon/18_platform_backup.sh` | 新增：平台数据备份模块 |
| `deployments/scripts/tools/k8s/platform-backup.sh` | 新增：备份/恢复实现 |
| `deployments/scripts/modules/03_addon/03_ceph_csi.sh` | 数据面 durable SC；数据 PVC label |
| `deployments/scripts/tools/k8s/ceph-cleanup.sh` | 数据 PVC 保护；`--delete-platform-data` 显式开关 |
| `deployments/scripts/modules/03_addon/04_local_path.sh` | 数据面 local-path 风险提示/阻止 |
| `deployments/scripts/tools/offline/verifier/archive.py` | 组件 chart/镜像完整性校验 |
| `deployments/scripts/tools/check-modules.sh` | 升级模块静态校验 |
| `deployments/scripts/tools/tests/*` | 新增预检/备份/存储保护/升级入口测试 |
| `docs/operator-upgrade-design.md` | 本文档 |

---

## 4. cubestack-release modules 侧：发布树模块改造

发布树位于 `/data/releases/<version>/modules/`，是自包含安装器。以下改造需要在
cubestack-release 仓库落地。

### 4.1 `modules/deploy.sh`

当前：

- 支持 `--install`/`--upgrade`/`--uninstall`；
- `--upgrade` 只导出 `CUBESTACK_MODULE_ACTION=upgrade`；
- 默认模块集合包含 `cubestack_operator`、`dev_lab`、`model_images`。

改造：

1. **升级步骤白名单**：`--upgrade` 默认只跑 `cubestack_operator` + 升级验证；
   `dev_lab`/`model_images` 仅在显式 `--steps` 时执行。
2. **升级前置钩子**：
   - 检查 `CUBESTACK_UPGRADE_BACKUP_DIR/READY`；
   - 检查目标 release 元数据（`release.yaml` 的 `upgrade:` 块）；
   - 检查当前版本/目标版本兼容性。
3. **失败语义**：任何模块失败 `exit 1`；不要“告警继续”。
4. **锁与状态**：
   - `.upgrade.lock` 防并发；
   - `.upgrade-state` 记录阶段，支持 `--resume`。
5. **退出码**：与 installer 预检约定一致（0/2/3/4/5）。
6. **不跑默认大件**：升级模式禁止 `dev_lab`/`model_images` 的隐式推送。

### 4.2 `modules/cubestack_operator.sh`

这是 release 侧最关键的模块。当前问题：

- upgrade 只校验 release 存在（`:585-593`）；
- `helm upgrade ... || warn`（`:1319-1323`）；
- 只 apply 顶层 operator chart CRD（`:1186-1205`）；
- 只锁定 cubepilot 存储（`:653-760`），未锁 cuberouter；
- 没有 DB/CRD/存储预检、备份、真实等待。

改造项：

1. **升级入口**
   - `_OP_ACTION=upgrade` 时：
     - 比较已安装 chart/appVersion 与目标 `CUBESTACK_OPERATOR_CHART_VERSION`；
     - 校验 namespace/release/CR name 与现有实例一致；
     - 校验 `release.yaml` 的 `upgrade.minSourceVersion`；
     - 校验备份标记；缺失直接 exit 4。
2. **CRD 全量 apply**
   - 顶层 operator chart `crds/`；
   - 每个组件 chart 的 `crds/`，包括 subchart：
     - `cuberouter-chart/charts/cloudnative-pg/crds/crds.yaml`
     - `cuberouter-chart/charts/redis-operator/crds/crds.yaml`
   - 对其他内置组件（prometheus/perses/envoy/lws）从 operator 资产或 release 资产提取；
   - 失败即停，打印 CRD 名称。
3. **helm 升级硬失败**
   - `helm upgrade --install --atomic --cleanup-on-fail --wait --timeout=<可配>`；
   - 失败打印 `helm history`/`helm status`/回滚命令并 exit 5；
   - 成功后在 `status`/日志记录 release revision。
4. **存储锁定**
   - 对 cuberouter 读取活体 CSC：
     - `spec.components.cuberouter.values.postgresql.storageClassName`
     - `...postgresql.storage`
     - `...postgresql.replicas`
     - `...redis.persistence.storageClassName`
     - `...redis.persistence.size`
     - `spec.components.cuberouter.values.deployMode`
   - 升级时回注这些值；
   - 目标 chart/manifest 若改变 SC/accessModes/PVC 名称/缩小容量：
     - 默认拒绝，exit 3；
     - 只有 `CUBESTACK_UPGRADE_ALLOW_STORAGE_CHANGE=true` 才继续；
   - 容量增加时检查 SC `allowVolumeExpansion`。
5. **DB 版本门禁**
   - 读取当前 CNPG Cluster `spec.imageName` 的 PostgreSQL major；
   - 读取目标 release manifest 的 `postgresql` tag major；
   - 读取 Redis 当前/目标 major；
   - major 不一致且未设置 `CUBESTACK_UPGRADE_ALLOW_DB_MAJOR=true` → exit 3，打印
     `PostgreSQL major upgrade requires dedicated runbook`。
6. **配置漂移保护**
   - 升级 action 下，不无条件 patch `global.ha`/`imageRegistry`/`serviceExposeMode`；
   - 先比较活体 CR 与目标值，差异打印并要求显式 `CUBESTACK_UPGRADE_ACCEPT_CONFIG_DRIFT=true`；
   - `ha.enabled` 变化涉及 DB 缩容时默认拒绝。
7. **真实等待/验证**
   - 等 operator Deployment rollout，断言镜像 tag/digest == 目标；
   - 等真实 CSC Ready（不是冒烟 CR）；
   - 等 CNPG Cluster/RedisReplication Ready；
   - 校验数据 PVC UID 与升级前一致（升级前记录 UID 清单）。
8. **数据 PVC 保护**
   - 升级前记录数据 PVC 的 `namespace/name/uid`；
   - 升级后对比；任何 UID 变化/缺失 → exit 5，禁止继续；
   - 不调用 uninstall/cleanup。

### 4.3 `modules/verify_cubestack_operator.sh`

当前只做 operator/CRD/镜像/全禁用冒烟 CR/placement。升级场景需要新增：

- `verify_upgrade` 模式（或新模块 `verify_platform_upgrade.sh`）：
  - 真实 CSC Ready；
  - 真实组件无 Degraded；
  - CNPG/Redis Ready；
  - 数据 PVC Bound + UID 不变；
  - operator/组件镜像版本符合 release manifest；
  - cuberouter `/api/status`、DB `SELECT 1`、Redis `PING`；
  - 关键表数据量/校验和。
- 保留现有冒烟 CR 作为“operator 调和链路”测试，但升级验收必须跑真实检查。

### 4.4 `modules/tools/lib/lib-common.sh`

新增/扩展 helper：

| Helper | 作用 |
|---|---|
| `helm_release_info` | `helm list/get values/history` 读取版本/revision |
| `crd_apply_from_chart <tgz>` | 解包 chart + subchart，按顺序 apply `crds/` |
| `pvc_inventory` | 输出数据 PVC 的 ns/name/uid/sc/accessModes/capacity/node |
| `pvc_uid_diff` | 升级前后对比，发现重建/缺失 |
| `db_health_check` | CNPG Cluster/RedisReplication 状态解析 |
| `db_major_from_image` | 从镜像 tag 解析 PG/Redis major |
| `pv_set_retain` | patch PV reclaimPolicy=Retain |
| `backup_ready_check` | 校验备份目录/READY/meta |
| `upgrade_lock` | 文件锁/状态 |
| `wait_csc_ready` | 等真实 CSC Ready（带超时/条件解析） |

### 4.5 `modules/tools/k8s/lib-component-assets.sh`

- `chart_cr_key` 从硬编码改为 manifest/配置驱动；未知 chart 在 release 模式直接报错，
  不再 `warn` 后跳过。
- 新增 `component_crds <chart-tgz>`：提取 chart 及 subchart 的 CRD。
- 新增 `component_storage_paths <component>`：返回 PG/Redis/PVC 的 values 路径，
  供存储锁定使用。

### 4.6 `modules/tools/k8s/lib-release-manifest.sh`

- 解析 `release.yaml` 新增 `upgrade:` 块：
  ```yaml
  upgrade:
    minSourceVersion: 2.1.0
    requiresBackup: true
    db:
      postgresqlMajor: 16
      redisMajor: 7
    storage:
      allowsClassChange: false
      allowsSizeShrink: false
  ```
- 提供 `release_upgrade_field` / `release_db_major` / `release_storage_policy` 查询函数。

### 4.7 `dev_lab.sh` / `model_images.sh`

- 升级模式默认跳过（除非显式 `--steps`）。
- 如果显式执行：
  - 只推新 release 的镜像；
  - 检测旧 tar/旧 tag 残留并告警；
  - 不参与 operator/DB 升级顺序。

### 4.8 `modules/config/cubestack-operator.conf`

新增升级相关默认值：

```bash
CUBESTACK_UPGRADE_ALLOW_DB_MAJOR="${CUBESTACK_UPGRADE_ALLOW_DB_MAJOR:-false}"
CUBESTACK_UPGRADE_ALLOW_STORAGE_CHANGE="${CUBESTACK_UPGRADE_ALLOW_STORAGE_CHANGE:-false}"
CUBESTACK_UPGRADE_ACCEPT_CONFIG_DRIFT="${CUBESTACK_UPGRADE_ACCEPT_CONFIG_DRIFT:-false}"
CUBESTACK_DATA_STORAGE_CLASS="${CUBESTACK_DATA_STORAGE_CLASS:-ceph-rbd-durable}"
CUBESTACK_DATA_RWX_STORAGE_CLASS="${CUBESTACK_DATA_RWX_STORAGE_CLASS:-cephfs-durable}"
```

### 4.9 文件级改动清单（release modules）

| 文件 | 改动 |
|---|---|
| `modules/deploy.sh` | 升级白名单/预检钩子/锁/状态/退出码 |
| `modules/cubestack_operator.sh` | 升级硬失败；CRD 全量 apply；存储/DB/配置漂移门禁；真实等待；PVC UID 对比 |
| `modules/verify_cubestack_operator.sh` | 新增真实升级验证模式 |
| `modules/tools/lib/lib-common.sh` | 新增 helm/CRD/PVC/DB/备份/锁 helper |
| `modules/tools/k8s/lib-component-assets.sh` | chart 映射 manifest 化；CRD 提取；存储路径 |
| `modules/tools/k8s/lib-release-manifest.sh` | 解析 `upgrade:` 元数据 |
| `modules/config/cubestack-operator.conf` | 升级开关/数据面 SC 默认值 |
| `modules/dev_lab.sh` / `model_images.sh` | 升级模式默认跳过；镜像残留检测 |
| `modules/tools/tests/*` | 新增升级单测/夹具 |

---

## 5. 两端契约（installer ↔ release modules）

### 5.1 installer → release

```bash
CUBESTACK_MODULE_ACTION=upgrade
CUBESTACK_UPGRADE_MODE=operator
CUBESTACK_PLATFORM_STEPS=cubestack_operator
CUBESTACK_UPGRADE_FROM_VERSION=<installed>
CUBESTACK_UPGRADE_TO_VERSION=<target release.env>
CUBESTACK_UPGRADE_BACKUP_DIR=<dir with READY>
CUBESTACK_UPGRADE_ALLOW_DB_MAJOR=false
CUBESTACK_UPGRADE_ALLOW_STORAGE_CHANGE=false
CUBESTACK_UPGRADE_ACCEPT_CONFIG_DRIFT=false
CUBESTACK_DATA_STORAGE_CLASS=ceph-rbd-durable
CUBESTACK_DATA_RWX_STORAGE_CLASS=cephfs-durable
CUBESTACK_OPERATOR_CONF=<path>
CLUSTER_CONF=<path>
CUBESTACK_OFFLINE_ROOT=<path>
```

### 5.2 release → installer

- 退出码：
  ```text
  0  成功
  2  预检阻塞
  3  需要人工确认（DB major / 存储变更 / 配置漂移）
  4  缺少备份
  5  升级失败（helm/CRD/健康检查）
  ```
- 状态文件：`<backup-dir>/upgrade-result.json` 或 release 树 `.upgrade-state`：
  ```json
  {
    "phase": "Complete",
    "fromVersion": "...",
    "toVersion": "...",
    "components": {...},
    "blockedReasons": [],
    "pvcUids": {...}
  }
  ```
- Kubernetes status：`CubeStackCluster.status.upgrade.phase/conditions/blockedReasons`
  供 installer 与运维共同读取。

---

## 6. 端到端升级时序

```text
[Installer]
  1. 解析目标 release；校验 release.env/release.yaml
  2. 只读预检：版本/身份/CRD/存储/DB/健康/备份
  3. 若 operator 支持 spec.upgrade.paused，先暂停调和
  4. 备份控制面 + 数据面；写 READY
  5. 数据 PV → Retain
  6. 委托 release modules: CUBESTACK_MODULE_ACTION=upgrade
       │
       [Release modules]
       7. apply CRDs（operator + 组件）
       8. helm upgrade operator --atomic
       9. 等 operator rollout / 镜像版本断言
       10. operator 按阶段升级组件：
           CRDs → 基础 operator → DB/中间件 → 应用 → 资产
       11. 每阶段健康门；失败停在该阶段
       │
  12. installer 等真实 CSC Ready + DB/PVC/应用验收
  13. 恢复调和（paused=false）
  14. 输出报告/回滚命令；备份保留观察期
```

失败处理：

- 预检失败：不做任何修改。
- 备份失败：不进入升级。
- CRD/helm 失败：保留现场，打印 `helm history`/CRD 状态/回滚命令。
- 组件健康失败：`status.upgrade.phase=Failed`，installer 非 0 退出；不自动删除 PVC/CR。
- 回滚：`helm rollback` + 恢复 CSC/CRD + 数据库备份恢复；数据库 schema 不自动回滚。

---

## 7. 分阶段实施

### Phase 0：契约与文档（本次）

- 本文档；
- installer/release 的 env/退出码/备份目录契约；
- 升级组件清单与验收矩阵。

### Phase 1：P0 安全门禁

- `--upgrade-operator` 入口 + `--fresh` 数据保护闸；
- 预检脚本（版本/CRD/存储/DB/备份）；
- 备份模块（至少控制面 + PG 逻辑备份 + Redis RDB）；
- helm 失败硬停；
- `ceph-cleanup` 数据 PVC 保护；
- release `cubestack_operator.sh` 升级分支硬化（CRD/存储/失败）。
- 验收：预检能拦住 SC 变更/PG major/无备份；升级失败非 0；数据 PVC 不丢。

### Phase 2：P1 数据面与验证

- operator CRD Manager / Storage Manager / upgrade status；
- cuberouter 存储锁定与 DB 健康门；
- 真实升级验证（CSC/DB/PVC/应用）；
- PV Retain / durable SC；
- release verify 升级模式。
- 验收：PG/Redis 升级后 Ready；PVC UID 不变；Data 校验通过。

### Phase 3：P2 发布与运维

- release `upgrade:` 元数据 + 兼容矩阵；
- 组件 chart/镜像完整性校验；
- 原子发布树切换；
- 升级锁/断点续跑/历史；
- 文档与 CI 测试矩阵。

---

## 8. 验收标准与测试矩阵

| 场景 | 期望 |
|---|---|
| 全新安装 | 不受影响；数据面默认 durable/Retain（或显式告警） |
| operator-only 升级（同组件） | 预检通过；helm 成功；operator 镜像正确；真实 CSC Ready |
| 组件 chart 升级（新 CRD） | CRD 先 apply；控制器/CR Ready；无 CRD 相关错误 |
| PG/Redis minor 升级 | 备份完成；滚动升级；Cluster/RedisReplication Ready；数据校验通过 |
| PG major 升级 | 默认拒绝；显式 `--allow-db-major-upgrade` 后走独立 runbook；有备份/回滚 |
| 存储 SC 变更 | 默认拒绝；提示迁移方案 |
| 存储扩容 | SC 支持 expansion 时允许；检查 PVC/PV 容量；local-path 拒绝 |
| 存储缩容 | 拒绝 |
| 数据 PVC 被重建 | 升级后 UID 对比发现 → 失败并告警 |
| 中断/重跑 | 锁/状态文件支持续跑；不重复备份/不重复破坏 |
| 回滚 | helm rollback + CR 恢复 + DB 备份恢复；文档明确数据不可自动回滚 |
| 离线/在线模式 | 两种模式都能预检/备份/升级/验证 |
| 单节点/多节点 | HA/placement 不隐式改变 DB 副本；单节点 Recreate 正常 |

---

## 9. 风险与回滚

| 风险 | 影响 | 缓解 |
|---|---|---|
| Helm CRD 不升级 | 新旧控制器/CRD 不匹配 | CRD Manager 先 apply；失败即停 |
| PVC/SC 不可变 | StatefulSet/operator upgrade 失败 | 预检锁定；变更走迁移 |
| 默认 Delete SC | 删 PVC 即丢数据 | PV Retain + durable SC + cleanup 保护 |
| `--fresh` 误用 | 删平台数据 | 数据保护闸 + 显式 `--destroy-platform-data` |
| DB major | 数据目录不兼容 | 独立 runbook；默认拒绝 |
| Secret 轮换 | 应用/DB 认证失败 | 确认 lookup 渲染；保留 secret；验证 |
| 配置漂移 | DB 缩容/重建 | 升级期间禁止隐式 patch；显式确认 |
| 备份不可用 | 无法回滚 | 备份门禁 + 恢复演练 |
| 双 operator | 两套控制器争用 | 身份校验（namespace/release/CR name） |
| 超时/失败静默 | 现场不一致 | 硬失败 + 状态机 + 报告 |

回滚原则：

1. 先停/冻结应用写入（数据库场景）。
2. `helm rollback` 只回滚 release 资源；CRD/CR 需从备份恢复。
3. 数据库优先从升级前备份恢复；不要依赖镜像降级。
4. PVC 数据不能靠 Kubernetes 回滚；只能靠备份/快照。
5. 回滚后重新跑真实验证，不能只看 Pod Running。

---

## 10. 附录：当前基线证据

| 结论 | 证据 |
|---|---|
| 公共 CLI 无升级入口 | `deployments/scripts/deploy-cluster.sh:103`；`docs/cluster-upgrade-path.md:1` |
| 适配层支持 upgrade 但无调用方 | `deployments/scripts/modules/03_addon/54_platform_modules.sh:117-123` |
| 私有 upgrade 只校验 release 存在 | `/data/releases/2.1.0/modules/cubestack_operator.sh:585-593` |
| helm 失败只 warn | `.../cubestack_operator.sh:1319-1323` |
| 只 apply 顶层 CRD | `.../cubestack_operator.sh:1186-1205` |
| 只锁定 cubepilot 存储 | `.../cubestack_operator.sh:653-760` |
| 冒烟 CR 全组件禁用 | `/data/releases/2.1.0/modules/verify_cubestack_operator.sh:150-190` |
| 默认 SC 是 Delete | `deployments/scripts/modules/03_addon/03_ceph_csi.sh:702-708` |
| durable SC 存在但不用 | `.../03_ceph_csi.sh:723-730` |
| Ceph 清理只保护 registry PVC | `deployments/scripts/tools/k8s/ceph-cleanup.sh:361-405,379` |
| Ceph 卸载默认 delete-cluster | `deployments/scripts/modules/03_addon/02_ceph.sh:89-93` |
| PG/Redis 版本 | `/data/releases/2.1.0/offline-files/release.yaml:53-87` |
| cuberouter 存储/备份默认值 | `cuberouter-chart.tgz` 内 `values.yaml:21,183-200,225-236,273-276` |
| 子 chart CRD 不随 Helm upgrade | `cuberouter-chart.tgz` 内 `README.md:462-469` |
| Helm CRD 语义（设计而非版本 bug） | [Helm Chart Best Practices — CRDs](https://helm.sh/docs/chart_best_practices/custom_resource_definitions/)；[Helm PR #6243](https://github.com/helm/helm/pull/6243) |
| 组件 CRD 清单/数量 | 解包 5 个 first-party chart 的 `crds/` 统计：CNPG 11、redis-operator 4、ai.cubestack.io 7+6、ipam 2（2026-12-03） |
| helm uninstall 删 PVC | `cuberouter-chart.tgz` 内 `README.md:493-495` |
