# CubeStack Operator 升级：installer ↔ release 共享契约

> 状态：Phase 1 实施契约 · 2026-12-03
>
> 上游设计：`docs/operator-upgrade-design.md`（`upgrade-cubestack` 分支，commit `e4f9b84`）。
> 本文件是两份实施计划的**唯一共享契约**：
> - installer 计划：`docs/superpowers/plans/2026-12-03-operator-upgrade-installer.md`
> - release 计划：`docs/superpowers/plans/2026-12-03-operator-upgrade-release.md`（目标仓库 `cubestack-release`，分支 `main`，基线 `bee623f`）
>
> 任一端修改本文件的 env/退出码/目录结构，必须同步修改另一端与本文。

---

## 1. 角色边界

| 层 | 仓库/入口 | Phase 1 职责 |
|---|---|---|
| 公共 installer | `cubestack-installer` / `deploy-cluster.sh --upgrade-operator` | 升级入口、只读预检、强制备份、`--fresh` 数据闸、Ceph 清理保护 |
| 私有 release | `cubestack-release` / `modules/deploy.sh --upgrade --steps cubestack_operator` | CRD 全量 apply、helm 硬失败、存储锁定、DB major 门禁、PVC UID 对比、升级后等待 |
| operator 本体 | `cubestack-operator`（本契约不实施） | Phase 2/3：CRD Manager / Storage Manager / upgrade status / 有序调和 |

**不变量（Phase 1 强制）**

1. 升级入口不删除、不重建任何数据 PVC；唯一允许删除数据 PVC 的入口是显式 `--delete-platform-data`。
2. 正常升级只做同一 Helm release 的 `helm upgrade` + 同一 CSC 的 patch；禁止 `helm uninstall`、删 CSC、`--fresh`。
3. CRD 必须先于对应控制器升级；组件子 chart 的 `crds/` 必须由 release 模块显式 apply。
4. PostgreSQL/Redis major 变化默认拒绝；显式允许后仍必须走独立 runbook。
5. 预检/备份/CRD/helm/健康检查任一失败必须非 0 退出；禁止 `|| warn` 后继续。
6. 数据 PVC 的 `namespace/name/uid` 升级前后必须一致；变化即失败。

---

## 2. installer → release 环境变量

`deploy-cluster.sh --upgrade-operator` 在调用 `modules/deploy.sh` 前导出：

```bash
CUBESTACK_MODULE_ACTION=upgrade
CUBESTACK_UPGRADE_MODE=operator
CUBESTACK_PLATFORM_STEPS=cubestack_operator
CUBESTACK_UPGRADE_FROM_VERSION=<已安装版本；可为空，由 release 模块从 helm 读取>
CUBESTACK_UPGRADE_TO_VERSION=<目标版本；默认取版本树 release.env 的 RELEASE_VERSION>
CUBESTACK_UPGRADE_BACKUP_DIR=<绝对路径；必须已存在且包含 READY>
CUBESTACK_UPGRADE_ALLOW_DB_MAJOR=false|true
CUBESTACK_UPGRADE_ALLOW_STORAGE_CHANGE=false|true
CUBESTACK_UPGRADE_ACCEPT_CONFIG_DRIFT=false|true
CUBESTACK_DATA_STORAGE_CLASS=ceph-rbd-durable        # Phase 2 生效；Phase 1 仅透传
CUBESTACK_DATA_RWX_STORAGE_CLASS=cephfs-durable     # Phase 2 生效；Phase 1 仅透传
CUBESTACK_PLATFORM_MODULES_DIR=<版本树 modules 绝对路径>
CUBESTACK_OPERATOR_CONF=<版本树 modules/config/cubestack-operator.conf 实际路径>
CLUSTER_CONF=<installer 的 cluster.conf 路径>
CUBESTACK_OFFLINE_ROOT=<版本树 offline-files 绝对路径>
```

规则：

- installer 只读预检与备份在调用 release 前完成；release 不重复做备份，但**必须**验证
  `CUBESTACK_UPGRADE_BACKUP_DIR/READY`，缺失直接退出 4。
- release 不得覆盖 `CUBESTACK_MODULE_ACTION`；它由 `deploy.sh` 统一导出给模块。
- 所有布尔值使用小写 `true|false`。
- 目标版本树必须提供 `<modules>/upgrade-contract`，内容至少包含一行 `version=1`；
  installer 预检在调用 release 前校验该文件（缺失/版本不匹配退出 2）。
  未实现该契约的版本树不能作为 Phase 1 升级目标。

---

## 3. release → installer 退出码

`modules/deploy.sh --upgrade` 必须把模块退出码原样传播到进程退出码：

| 退出码 | 含义 | installer 行为 |
|---|---|---|
| `0` | 成功 | 继续收尾/验证 |
| `2` | 预检阻塞（版本/身份/CRD/集群不可达） | 停止，不做修改；打印 release 输出 |
| `3` | 需要人工确认（DB major / 存储变更 / 配置漂移） | 停止；提示 `--allow-db-major-upgrade` / `--accept-storage-change` |
| `4` | 缺少备份或备份未 READY | 停止；提示重新执行备份 |
| `5` | 升级失败（CRD/helm/健康/PVC UID） | 停止；保留现场；打印 `helm history` 与回滚命令 |
| 其他非 0 | 未分类失败 | installer 按 `1` 处理并停止 |

`deploy-cluster.sh` 直接 `exit $?` 透传 release 退出码；不得把 3/4/5 压平成 1。

---

## 4. 备份目录结构

`platform-backup.sh create --backup-dir <dir>` 产出：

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
- Phase 1 只实现 `create` / `verify`；`restore` 在 Phase 2 实施（见 release 计划路线图）。

---

## 5. 升级阶段顺序（Phase 1）

```text
installer:
  1. 参数与身份校验（--upgrade-operator 与 --fresh/--with-k8s/--with-scale 互斥）
  2. operator-upgrade-preflight.sh（只读）
       - 版本/发布树完整性
       - helm release / CSC 身份
       - CRD 存在与 Established；目标 CRD server-side dry-run
       - 数据 PVC/SC/reclaimPolicy/accessModes/容量/local-path
       - PG/Redis 当前 major vs 目标 release.yaml tag
       - 备份能力（空间/工具）
  3. platform-backup.sh create（写 READY）
  4. 调用 release modules/deploy.sh --upgrade --steps cubestack_operator

release:
  5. 校验备份 READY；取升级锁
  6. 记录数据 PVC UID 快照
  7. CRD 全量 apply（operator chart + 组件子 chart）
  8. DB major 门禁（当前 CNPG/Redis 镜像 vs release.yaml）
  9. 锁定 cuberouter/cubepilot 现有存储值（SC/size/replicas/deployMode）
  9b. 配置漂移门禁（HA/registry/serviceExposeMode；默认拒绝，需显式接受）
 10. helm upgrade --install --atomic --cleanup-on-fail --wait；失败退出 5
 11. 等待真实 CSC Ready / CNPG Cluster Ready / RedisReplication Ready
 12. 数据 PVC UID 对比；变化退出 5
 13. 写 upgrade-result.json；释放锁

installer:
 14. 透传退出码；成功则打印备份目录与回滚命令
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
  "pvcUids": {"cubestack-system/cuberouter-postgres-1": "..."},
  "helmRevision": 7
}
```

失败时 `phase=Failed`，`blockedReasons` 填可读原因；文件仍写入，供 installer/运维读取。
