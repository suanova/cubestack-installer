# Rook-Ceph 离线部署设计(docs/ceph-rook.md)

> 在 Kubernetes 上以 **Rook Operator + Ceph** 提供企业级分布式存储(块 RBD / 文件 CephFS / 对象 RGW)。
> 硬性要求: 存储能承受单节点故障 → `size=3 + failureDomain=host + min_size=2`。
> 本仓库自动化入口: `modules/03_addon/02_ceph.sh`(集群)+ `03_ceph_csi.sh`(CSI 供给层)。

## 0. 组件版本(与参考设计一致)

| 组件 | 版本 | 说明 |
|---|---|---|
| Rook | **v1.21.1** | operator manifest(离线 vendoring: `deployments/cubestack-addon/rook/`) |
| Ceph | **v20.2.2** | `quay.io/ceph/ceph:v20.2.2`(mon/mgr/osd/工具) |
| ceph-csi-operator | **v1.1.0** | rook v1.21 **必须**(csi-operator.yaml), 跳过会静默破坏 CSI Provision |
| cephcsi | **v3.18.1** | CSI RBD/CephFS 驱动 |
| 时间同步 | chrony | Ceph 对时钟亚秒级敏感(仓库 NTP 模块已统一, 生产存储节点建议 chrony) |

## 1. 核心设计决策

| 项 | 值 | 原因 |
|---|---|---|
| 副本模型 | replicated **size=3, min_size=2** | 1 台主机故障池仍可写 |
| failureDomain | **host** | 每主机一份副本, 真正跨主机冗余(≥3 台存储节点) |
| mon | **3**(allowMultiplePerNode=false) | 3 台主机真实法定人数(奇数) |
| mgr | **2**(`CEPH_MGR_COUNT`, active+standby) | 单 mgr 是滚动单点: 它所在节点挂/被排空 → 集群进 `no active mgr`(dashboard/模块/PG autoscaler 停摆)。mgr 很轻, 1→2 成本可忽略 |
| 守护进程 placement | mon/**osd**/**mgr**(写在 `CephCluster.placement`)+ **mds**(写在 `CephFilesystem.metadataServer.placement`)+ **rgw**(写在 `CephObjectStore.gateway.placement`)各自显式写 nodeAffinity(`ceph-storage` label)+ control-plane toleration | 2026-09-24 事故: 只写了 mon/osd → **mgr 被调度到 worker**(还带出 crashcollector/exporter 往那台写 `/var/lib/rook`)。⭐ 2026-09-29 补齐 **mds/rgw**: 它们是**存储守护进程但不在 CephCluster 里**, 原先完全没有 placement ⇒ 实机 MDS 落到 node-3-36、`cubestack-ext-fs` 的 MDS 落到 3-32、RGW 落到 3-34(同样带出 crashcollector/exporter)。⚠ 不要改用 `placement.all`: Rook 会把 `all` 一并套到 **CSI daemonsets** 上, 把必须跑在**每个**节点的 rbd/cephfs nodeplugin 钉死在存储节点 → worker 上的 PVC 挂不上。**CSI nodeplugin 全节点是设计使然, 不属于"该约束"的范围** |
| toolbox | `rook-ceph-tools` 也 patch 上同一 nodeSelector | 它只是 CLI pod, 但同样属于"ceph 组件只在存储节点"的约定(实测 Rook reconcile 不会回滚该 patch) |
| 存储节点选择 | `CEPH_NODES`(显式, 优先)或 `CEPH_NODE_ROLE`(**默认 master**) + node label(`CEPH_NODE_LABEL`, 默认 `ceph-storage=rook-ceph`) | 只调度到指定的存储节点(**默认只装在 master 节点**) |
| 裸盘 | **自动分类**磁盘(`tools/k8s/ceph-detect-disks.sh`, 判定见 §4) | CR 取 `free ∪ ceph`(空闲 + 上次 Ceph 占用); `inuse`(在用)/`mixed`(混合)不选不清理; 精确盘名, 不用正则, 防误选 |
| 安全确认 | 部署前红底列出"节点+裸盘", **sleep 30s**(`CEPH_CONFIRM_SLEEP`) | 防覆盖系统盘/在用盘(CI 可 `CEPH_CONFIRM_SLEEP=0`); **k8s 部署阶段**(`k8s_deploy`)也预检一次 |
| 镜像 | 离线 tar → `ctr -n k8s.io import --no-unpack` | 保持原始 ref, 无需改 manifest; 多架构需 `--platform linux/amd64` 单架构拉取 |
| lvm2 | OS 镜像/运维预装 | 重启后 Rook OSD 逻辑卷需 lvm 激活; **installer 只检查, 不安装**(缺失时 `02_ceph` 硬失败) |
| registry 后端 | `REGISTRY_STORAGE_CLASS=ceph-block` | registry PVC 走 ceph RBD, **替代 local-path**(ceph 模块排在 registry 之前; 可 `LOCAL_PATH_ENABLED=false` 彻底不装 local-path) |

## 2. 前置离线物料(联网机准备, 部署机离线)

| 物料 | 工具 | 落到 |
|---|---|---|
| Rook manifests(crds/common/csi-operator/operator/toolbox) | `tools/k8s/rook-fetch-manifests.sh`(ROOK_VERSION=v1.21.1) | `deployments/cubestack-addon/rook/` |
| Ceph 镜像 tar(13 个) | 版本树 / `container-image-mirror` 同步 Harbor | `offline-files/kubespray/<版本>/images/`(与 kubespray 镜像同目录) |
| VM 数据盘 | `vm-nodes.conf` 的 `VM_DATA_DISKS=3`/`VM_DATA_DISK_SIZE=200` | 每台 VM 附加 3×200GB 裸盘(Guest: `/dev/vdb~vdX`) |

```
# 联网机一次性:
sudo ./deployments/scripts/tools/k8s/rook-fetch-manifests.sh
```

> **lvm2 由节点 OS 镜像/运维预装**: 2.1 起 installer 不下载、不安装 `lvm2` 及其依赖。
> 部署前用 `tools/online/check-os-packages.sh` 检查存储节点是否有 lvm2；
> `02_ceph` 在缺 lvm2 时直接失败，避免"OSD 因缺 lvm 无法激活"的隐性失败。

## 3. 启用与部署顺序

cluster.conf(单一开关, 大小写不敏感):
```bash
CEPH_MODE=internal                         # none=不装 | external=仅CSI接外部 | internal=集群内Ceph+CSI
CEPH_TOPOLOGY=auto                         # auto=1台走单节点、>=3台走多节点 | single | multi
# CEPH_NODES= "cubestack-k8s-master01,cubestack-k8s-worker01"  # 显式指定(优先); 留空则按 CEPH_NODE_ROLE 选, 默认 master
# REGISTRY_STORAGE_CLASS=ceph-block        # registry 后端走 ceph(替代 local-path)
# LOCAL_PATH_ENABLED=false                 # 建议: registry 走 ceph 后彻底不装 local-path
```

### 3.1 自动副本参数(推荐)

**通常不需要手写 `CEPH_POOL_REPLICAS`/`CEPH_POOL_MIN_SIZE`/`CEPH_POOL_FAILURE_DOMAIN`**:
- 单节点: 按可用 OSD 盘数自动选 `size=min(3, 盘数)`、`min_size=max(1,size-1)`、`failureDomain=osd`
  - 1 盘 → `1/1/osd`(无冗余; `HEALTH_WARN: POOL_NO_REDUNDANCY` 属预期, 安装器直接放行, 不再白等 900s)
  - 2 盘 → `2/1/osd`
  - 3+ 盘 → `3/2/osd`
- 多节点: 按有盘存储主机数自动选 `size=min(3, 主机数)`、`min_size=max(1,size-1)`、`failureDomain=host`
  - 3+ 主机 → `3/2/host`
- 显式设置的项优先; 自动值会通过 `CephCluster.spec.cephConfig` 创建期下发, `03_ceph_csi` /
  `ceph-expose-external` 读取集群实际 `osd_pool_default_*` 保持一致。

部署(03_addon 内按文件序号执行, ceph 在 k8s_registry **之前**; 全量默认 `--with-cubestack --skip-net`):
```bash
sudo ./deployments/scripts/deploy-cluster.sh          # 默认全量(含 ceph/ceph_csi 若已启用)
# 或只部署 ceph 相关:
sudo ./deployments/scripts/deploy-cluster.sh --steps ceph,ceph_csi
```

`02_ceph.sh` 流程: ① 确定存储节点(ceph_storage_hosts: CEPH_NODES 显式 > CEPH_NODE_ROLE, 默认 master) ② 逐节点自动检测裸盘
③ **红底确认 + sleep CEPH_CONFIRM_SLEEP(30s)** double-check 节点与盘名
④ 节点准备(modprobe rbd 持久化 + lvm2 离线安装 + 打 label `ceph-storage=rook-ceph`)
⑤ 把版本树里的镜像 tar 同步到存储节点并 `ctr import`
⑥ apply rook crds/common/csi-operator/operator, 等 operator Ready
⑦ 生成 CephCluster CR(mon=3 / mgr=2, storage.nodes[].devices=检测盘, mon·osd·**mgr** 各自按
   label 钉存储节点)并 apply, 等 `cephcluster phase=Ready` + `ceph -s HEALTH_OK`(最长 900s)
   —— 进等待前会先 **重启 toolbox 并确认 ceph CLI 可用**(旧集群 keyring 不会随已挂载卷刷新,
   否则 `ceph -s` 一直报 RADOS permission denied, 等待全程 `health=unknown`)⑧ 调优 osd_memory_target。

`03_ceph_csi.sh`: ① 等 ceph-csi 控制器/插件就绪 ② 建 CephBlockPool `rbd-pool` + StorageClass
`ceph-block`(WaitForFirstConsumer) ③ 可选 CephFilesystem+`cephfs`(CEPHFS_ENABLED) ④ 可选 RGW(CEPH_RGW_ENABLED)。

> ⚠ registry 用 ceph: kubespray 的 registry addon 在 k8s 阶段已创建 PVC(指定 storageClass)。
> 设 `REGISTRY_STORAGE_CLASS=ceph-block` 后 PVC 会等待 `ceph-block` SC 出现自动绑定;
> 若 registry 已用 local-path 建好 PVC, 删除旧 PVC(registry 重建)即可切到 ceph。
> `--with-k8s` 只跑基座、会跳过 `ceph_csi`; 此时 registry 模块发现 `ceph-block` SC 不存在会立即
> 失败, 先执行 `--steps ceph_csi` 再重跑(issue #206)。

### 3.1 双模式: 集群内 Rook-Ceph / 外部已有 Ceph(CEPH_MODE)

`CEPH_MODE` 统一开关三选一(默认 `internal`, 大小写不敏感; 兼容旧配置自动迁移):

| 模式 | CEPH_MODE | 行为 |
|---|---|---|
| **集群内(默认, 单/多节点)** | `internal` | 部署 CephCluster CR + 本地 OSD(裸盘检测/确认); 拓扑按 `CEPH_TOPOLOGY`(1 台=单节点, ≥3 台=多节点); registry 走集群内 ceph-block |
| **关闭** | `none` | 不部署 Ceph 集群/CSI, registry 走 local-path |
| **外部接入** | `external` | **不创建集群内 CephCluster**, 02 仅部署 rook operator/csi-operator; 03 经 ceph-csi-operator 的 `CephConnection` 连外部已有 Ceph, 建指向外部的 `StorageClass ceph-block` |

**external 模式配置**(cluster.conf):
```bash
CEPH_MODE=external
CEPH_MONITORS="192.168.100.21:6789,192.168.100.22:6789"   # 外部 Ceph monitors(必填)
CEPH_POOL="rbd"                                    # 外部 RBD pool(外部集群已有)
CEPH_USER="admin"                                  # 外部认证用户
CEPH_KEYRING="AQCxxx=="                            # 外部认证 keyring(必填)
REGISTRY_STORAGE_CLASS=ceph-block                  # registry 走外部 ceph-block(与 internal 一致)
```

**external 模式下**:
- `02_ceph.sh` 跳过裸盘检测/覆盖确认/CR 生成, 仅部署 operator + csi-operator 并等 operator Ready
- `03_ceph_csi.sh` 创建 `CephConnection` + `rook-csi-rbd-*` secret + `StorageClass ceph-block`
  (pool/认证指向外部), 跳过集群内 pool/cephfs/rgw 创建
- `deploy-cluster.sh` 预检跳过裸盘/已有集群清理, 但会在**K8s 集群部署开始前**红底列出外部连接参数
  (external-ceph.env / monitors / pool / user)并倒计时确认(`CEPH_ENV_CONFIRM_SLEEP`, 默认 60s;
  未配置 monitors 会红底强调"ceph_csi 将报错", 供部署前 Ctrl-C 修正 —— 2026-09-11)
- registry 等下游继续用 `ceph-block` SC(无需改动)

**兼容旧配置**: 仅设了旧变量 `CEPH_EXTERNAL_MONITORS`(旧外部开关)会自动视为 `external`,
并把 `CEPH_EXTERNAL_POOL/USER/KEYRING` 迁移到 `CEPH_POOL/USER/KEYRING`(lib-common load_config 归一化)。

> ⏱ **顺序与等待**: addon 阶段按文件序号执行 `metallb → ceph → ceph_csi → local_path → registry`,
> 满足"ceph cluster → ceph-csi operator → registry"的依赖链:
> - `02_ceph` 等 `cephcluster phase=Ready` + `ceph -s HEALTH_OK`(最长 600s);
> - `03_ceph_csi` 等 ceph-csi 控制器/插件就绪(最长 240s), 然后创建 `CephBlockPool rbd-pool` + `StorageClass ceph-block`;
> - `05_k8s_registry` 配置完成后**额外等待** `registry-pvc Bound + pod Ready + /v2/ 可达`
>   (默认 `REGISTRY_WAIT_SECONDS=600`, 覆盖首次 RBD 卷创建 + 镜像下载);
>   任一层未就绪即硬失败并给出排查指引 —— 避免后续 push 镜像的模块(metax_gpu/...)
>   ImagePullBackOff 且难以定位。
>
> 就绪判定链完整覆盖 ceph 集群 → csi → registry 三级依赖, 无需人工 sleep:
> 各模块内部已内建轮询等待(见上), `05_k8s_registry` 是链上最后一道门。

### 3.3 对外暴露(供集群外 ceph-csi-operator 接入; 默认开启)

**目标**: 允许**其他 K8s 集群**的 ceph-csi-operator 以 `CEPH_MODE=external` 连接本集群的 CephCluster
(mon 端点 + pool + 认证), 实现跨集群共享存储。

**默认行为**(2026-09-07 YAML 化重构 + 完整预定义): 部署 `ceph_csi` 模块时, 若 `CEPH_EXTERNAL_EXPOSE=true`(默认)
自动完成 4 步(预定义 ceph-csi-operator 连接所需的**全部信息**):

1. **网络层**: 从 `cubestack-addon/rook/external/{01-mon,02-rgw}-external.yaml` 模板生成并 `kubectl apply`
   独立 `*-external` Service(selector 指向 mon/RGW pod, **不碰 Rook 自管 ClusterIP svc** ——
   operator 会调和回滚对自管 svc 的修改, 独立 svc 无回滚/时序问题):
   - `rook-ceph-mon-<a|b|c>-external`(port 6789, 按 `rook-ceph-mon-endpoints` CM 实际 mon 列表展开)
   - `rook-ceph-rgw-s3-store-external`(port 80, `CEPH_RGW_ENABLED=true` 且 RGW 模式非 clusterip 时)
   - nodePort **自动分配**(30000-32767; 显式 6789 超出 `service-node-port-range` 会失败),
     apply 后读取实际端口写入导出配置
2. **资源层**(与集群内资源隔离, 对齐外部 csi 需求): 外部专用 RBD pool `cubestack-ext-rbd-pool`
   (32 PG, application=rbd); `CEPHFS_ENABLED=true` 时另建外部 CephFilesystem
   `cubestack-ext-fs`(meta 16 PG + data 32 PG, application=cephfs)
3. **认证层**: 外部专用用户(profile caps, 非 admin):
   - `cubestack-ext-rbd`: `mon 'profile rbd' osd 'profile rbd pool=cubestack-ext-rbd-pool' mgr 'profile rbd pool=…'`
   - `cubestack-ext-cephfs`(provisioner 角色): `mon 'allow r' mds 'allow rw fsname=cubestack-ext-fs' osd 'allow rw pool=cubestack-ext-fs-metadata'`
     —— 只给 **metadata** 池 rw(建删 subvolume 用); **不给 data 池**(Rook 命名约定: 外部
     csi-cephfs 两角色 caps 不同, provisioner 被限定 metadata, node 才拿 data)
   - `cubestack-ext-cephfs-node`(node 角色, 2026-09-10 Bug A 分用户):`mon 'allow r' mds 'allow rw fsname=cubestack-ext-fs' osd 'allow rw pool=cubestack-ext-fs-metadata, allow rw pool=cubestack-ext-fs-cubestack-ext-cephfs-data'`
     —— 挂载 fs 承载全部文件 I/O, 需要 **meta+data** 两池 rw
4. **导出**: 写 `deployments/config/external-ceph-self-define-access.conf` —— 全部连接信息
   (CEPH_MONITORS=真实可达 ip:port / FSID / RBD: USER+KEYRING+POOL / CephFS: **provisioner+node 双用户**+KEYRING+FS+两池 / RGW 端点),
   拷贝到目标集群 `cluster.conf` 设 `CEPH_MODE=external` 即可接入
   > ⚠ CephFS **必须双用户分开指定**(`CEPHFS_USER`=provisioner / `CEPHFS_NODE_USER`=node):
   > 共用同一凭据会导致: ① 只有 provisioner caps(无 data) → PVC 建卷成功但**挂载后写 EPERM**;
   > ② 只有 node caps → **建卷失败**(RADOS permission error)。详见 §外部接入常见故障。

**暴露模式**(大小写不敏感, 均经 `tr` 转小写归一):
- 默认 `host-network`(`CEPH_EXPOSE_MODE` 默认值): mon 直接监听节点 IP 原生 6789/3300, 绕开 kube-proxy;
  仅当 `CEPH_EXPOSE_MODE` 也为空时, 才按 `CEPH_HOST_NETWORK`(true→host-network) / `SERVICE_EXPOSE_MODE`
  (nodeport→NodePort / metallb→LoadBalancer VIP) 兜底
- `CEPH_EXTERNAL_EXPOSE_MODE=host-network|nodeport|loadbalancer|metallb|clusterip` 显式覆盖全部;
  `clusterip/off` = 不对外暴露(仅集群内可达)
- 优先级: `--mode` > `CEPH_EXTERNAL_EXPOSE_MODE` > `CEPH_EXPOSE_MODE` > `CEPH_HOST_NETWORK`/`SERVICE_EXPOSE_MODE`
- `CEPH_RGW_EXPOSE_MODE` 仅覆盖 RGW(mon 仍随主模式); `CEPH_RGW_NODEPORT` 固定 RGW NodePort(空=自动)

**配置**(cluster.conf):
```bash
CEPH_EXTERNAL_EXPOSE=true                       # 总开关(默认 true)
CEPH_EXTERNAL_EXPOSE_MODE=""                    # 空=随 CEPH_EXPOSE_MODE(默认 host-network), 再空才随 SERVICE_EXPOSE_MODE
CEPH_RGW_EXPOSE_MODE=""                         # RGW 独立覆盖(默认随主模式)
```

**手动操作 / 自检(5 层, 含外部客户端协议级测试)**:
```bash
bash deployments/scripts/tools/k8s/ceph-expose-external.sh apply [--mode host-network|nodeport|loadbalancer|metallb|clusterip]  # 重新暴露+预定义(幂等)
bash deployments/scripts/tools/k8s/ceph-expose-external.sh show     # 当前暴露状态
bash deployments/scripts/tools/k8s/ceph-expose-external.sh status   # 5 层自检:
#    [1/5] mon 网络可达(集群外 TCP) [2/5] 认证用户(profile caps) [3/5] 外部资源(pool/fs/app tag)
#    [4/5] fsid+CephFS [5/5] 外部客户端协议级测试(模拟 ceph-csi-operator 从集群外连接:
#    mon msgr 握手 + cephx 认证 + rbd ls/create/rm 写路径; 客户端=images/installer-cli/Dockerfile 预装 ceph-common)
sudo ./deploy-cluster.sh --steps verify_ceph                        # ⑨ 自动跑 status(含 [5/5])
```
> images/installer-cli/Dockerfile 已预装 `ceph-common`(部署容器内自带 ceph/rbd 客户端); 旧容器未重建时
> [5/5] 自动回退为 toolbox 内经外部端点测试(连接路径经 kube-proxy DNAT, 与外部一致)。

**接入方集群**(目标集群, 消费本集群 Ceph): `cluster.conf` 设 `CEPH_MODE=external` +
`CEPH_MONITORS/CEPH_POOL/CEPH_USER/CEPH_KEYRING/CEPH_FSID`(值来自 `external-ceph-self-define-access.conf`),
详见上表"外部接入"行与 §3.1。

---

### 3.4 两集群 A/B 共享 Ceph 完整流程(2026-09-08)

**场景**: 两套独立 K8s 集群, 共享一套 Ceph 存储。集群 A 自建 Rook-Ceph(internal 模式)并对外暴露;
集群 B 只部署 ceph csi operator(external 模式)接入 A 的 Ceph, **不创建 CephCluster/pool/磁盘**。两集群存储供给层使用**同名同类的 6 个 StorageClass**, 应用/平台可无差别使用。

#### 3.4.1 集群 A(存储提供方, internal)

1. 打开 `cluster.conf`, 确认关键项:
   ```bash
   CEPH_MODE="internal"                        # 集群 A = 自建 Ceph
   CEPH_EXTERNAL_EXPOSE=true                # 默认开: 部署完自动对外暴露 + 导出配置
   CEPH_RGW_ENABLED=true                    # 可选: 需要 S3 时
   CEPHFS_ENABLED=true                      # 可选: 需要外部 CephFS 时(给 B 提供 cephfs-ephemeral/durable)
   CEPH_MON_NODEPORT_BASE=30100             # 规律 NodePort(默认; ≤ apiserver range)
   # SERVICE_EXPOSE_MODE 决定对外端口: nodeport→ IP:30100/30101/30102(规律);
   #                                metallb(默认)→ VIP:6789 等 Ceph 原生端口
   ```
2. 部署:
   ```bash
   sudo ./deploy-cluster.sh --with-cubestack       # 全量; 或 --steps ceph,ceph_csi(只 Ceph 相关)
   ```
   完成后自动:
   - 创建 mon/RGW *-external Service + 外部专用 pool + 用户(§3.3)
   - 导出外部接入配置 **`deployments/config/external-ceph-self-define-access.conf`**(自研格式, 手填路径用)
   - **★ 自动导出官方 `deployments/config/external-ceph.env`**(2026-09-10):
     ceph-expose-external.sh 经 toolbox 运行官方 `create-external-cluster-resources.py`
     (vendored, v1.21.1)—— 在 A 上创建官方 CSI 双角色用户(csi-rbd-node/provisioner +
     csi-cephfs-node/provisioner)+ client.healthchecker + rgw-admin-ops-user(RGW 启用时),
     `--format bash` 输出 export 行。该文件含真实 key(gitignore), **拷给集群 B 即可**。
   - 安装末尾总结打印配置路径 + 入口行
3. 自检(5 层, 含外部客户端协议级测试, 模拟 B 的 csi 从集群外连接):
   ```bash
   bash deployments/scripts/tools/k8s/ceph-expose-external.sh status
   ```

#### 3.4.2 集群 B(存储消费方, external)

**两条路径**(2026-09-10 双轨, 主路径 = 官方导入):

##### 路径一: 官方导入(推荐, 全自动)

提供方 **A 集群部署完自动导出**(§3.4.1, ceph-expose-external.sh 经 toolbox 运行官方
`create-external-cluster-resources.py` —— 已创建官方 CSI 双角色用户/healthchecker/RGW admin
密钥, 无需手工执行导出脚本)。手工重导出(可选):

```bash
# A 集群(需要时手工重导出; 常规部署已自动完成):
python3 create-external-cluster-resources.py --rbd-data-pool-name rbd-pool \
  --cephfs-filesystem-name cephfs --cephfs-data-pool-name cephfs-data0 \
  --cephfs-metadata-pool-name cephfs-metadata \
  --rgw-endpoint <RGW 端点 ip:port> --rgw-realm-name s3-store \
  --rgw-zonegroup-name s3-store --rgw-zone-name s3-store \
  --namespace rook-ceph --format bash --output external-ceph.env
```

把 A 导出的 `external-ceph.env` 拷到 **B 集群部署机的默认目录** `deployments/config/external-ceph.env`
(或任意路径 + `CEPH_EXTERNAL_ENV_FILE` 显式指定), 在 B 的 `cluster.conf` 只设 **3 行**:

```bash
CEPH_MODE=external
CEPH_EXTERNAL_ENV_FILE=""         # 留空 = 自动探测默认目录 deployments/config/external-ceph.env
```

**部署前检测(2026-09-11 起在 deploy-cluster.sh, K8s 集群部署开始前)**: `CEPH_MODE=external` 时
检查 env 文件(默认目录 `deployments/config/external-ceph.env` 或 `CEPH_EXTERNAL_ENV_FILE`)——
存在则显示其真实 monitors/user 并提示"将走官方导入路径"; **未检测到(且 `CEPH_MONITORS` 未填)→
红底强调 "ceph_csi 模块将报错" + 倒计时**(默认 60s, `CEPH_ENV_CONFIRM_SLEEP` 可调/CI 设 0):
"请先放置 external-ceph.env, 或 cluster.conf 设 CEPH_MONITORS/CEPH_KEYRING"。倒计时期间可
Ctrl-C 修正配置再重跑, 不必等整轮 K8s 部署跑完才发现(02_ceph 模块仍保留同款告警,
但 deploy-cluster 已确认过时不再重复倒计时)。

`03_ceph_csi.sh` 检测到 env 文件后全自动完成(无需任何手工 kubectl):

1. source env → 建 `rook-ceph-mon` secret + `rook-ceph-mon-endpoints` CM +
   4 个 CSI secret(**双角色凭据天然分开** = Bug A 官方路径天然成立)+
   `rgw-admin-ops-user` secret(env 带 RGW 密钥时);
2. apply `common-external.yaml` + `cluster-external.yaml`(vendored, v1.21.1)→
   Rook operator 自动建 `CephConnection`/`ClientProfile` 并做 mon 健康检查;
3. 等 `CephCluster rook-ceph-external` **STATE=Connected**(官方 healthCheck 机制,
   §3.4.5 已知限制在本路径不适用);
3.5. **滚动重启 provisioner + 确认 config.json 已挂载**(2026-09-11, 与手填路径同款防线):
   ceph-csi-config CM 生成 ≠ provisioner pod 可见(kubelet 投递延迟 ~60-90s),
   不等待直接 provision 会撞 config.json 缺失 → infeasible 毒化 → PVC 永不 Bound;
4. 建 **6 个 StorageClass(与提供方/手填路径完全一致, 2026-09-11)**: `ceph-block`(WFFC) /
   `ceph-rbd-ephemeral`(**default**, WFFC) / `ceph-rbd-ephemeral-immediate`(Immediate) /
   `ceph-rbd-durable`(Retain, WFFC) / `cephfs-ephemeral`(Immediate) / `cephfs-durable`(Retain,
   Immediate, env 带 CephFS 时);clusterID=rook-ceph(官方导入的 csi-config), pool/fsName 取 env;
5. env 带 `RGW_ADMIN_OPS_USER_*` + `RGW_ENDPOINT` → 自动建 `CephObjectStore external-store`
   (externalRgwEndpoints → 提供方 RGW), 应用可经 S3 端点读写对象(§6);
5.5. **对象存储供给层**(2026-09-11, 用户要求): bucket SC `rook-ceph-bucket`(provisioner
   `rook-ceph.ceph.rook.io/bucket`, operator 内建, 指向 external-store)+ `model-repo`
   ObjectBucketClaim(`generateBucketName: model`)→ 等 OBC Phase=Bound(凭证 Secret 自动生成);
6. (**可选, 默认关**)数据面冒烟测试(RBD + CephFS 真实写读)。开启方式:
   `CEPH_EXTERNAL_PROVISION_SMOKE=true` —— 会真建 1Gi scratch PVC + busybox 写读
   (RBD 与 CephFS 两段, 每段最长 180s), 失败**硬失败整个模块**; 关掉(默认)则不跑,
   提供方问题会推迟到实际挂卷时才暴露。★ 2026-09-24 由默认开改为默认关。

##### 路径二: 手填(存量兼容)

`CEPH_EXTERNAL_ENV_FILE` 未设且默认目录也无 env 文件时走原路径(ceph-csi-operator
`CephConnection`/`ClientProfile`, 02 模块会先倒计时警告)。打开 B 的 `cluster.conf`,
把 A 导出的 `external-ceph-self-define-access.conf` 关键值拷入下述字段(只改这些):

```bash
CEPH_MODE=external                          # 切到外部接入(02 会 "仅部署 operator/csi-operator")
# --- 以下来自集群 A 的 external-ceph-self-define-access.conf(按实际值替换) ---
CEPH_MONITORS="10.244.1.31:30100,10.244.1.31:30101,10.244.1.31:30102"   # A 导出的 mon 端点(规律端口)
CEPH_POOL="cubestack-ext-rbd-pool"          # pool 必须与 A 导出一致
CEPH_USER="cubestack-ext-rbd"
CEPH_KEYRING="AQx...=="                      # A 导出的 RBD key
# --- 可选: CEPHFS(外部 A 有 CephFilesystem 时才需要; 双用户分别指定, 2026-09-10) ---
CEPHFS_FS="cubestack-ext-fs"
CEPHFS_DATA_POOL="cubestack-ext-fs-cubestack-ext-cephfs-data"
CEPHFS_USER="cubestack-ext-cephfs"          # provisioner 角色(建删 subvolume)
CEPHFS_KEYRING="AQa...=="                    # A 导出的 CephFS provisioner key
CEPHFS_NODE_USER="cubestack-ext-cephfs-node" # node 角色(挂载 fs/文件 I/O; ★ 必须与 provisioner 分开)
CEPHFS_NODE_KEYRING="AQb...=="               # A 导出的 CephFS node key
# ⚠ 若只填 CEPHFS_USER/CEPHFS_KEYRING(2026-09-10 前配置): node 回退同一凭据 —— provisioner caps
#   无 data 池写权限时 PVC 能建但**挂载后写 EPERM**。升级配置: 见 §3.3 认证层双用户。
# --- 不要设置以下内部部署相关(它们只用于集群 A) ---
# CEPH_NODES CEPH_DATA_DISK_POLICY CEPH_MON_COUNT CEPH_LVM...
```

部署(只跑 Ceph 两个模块, REQUIRES 自动带上 operator):
```bash
sudo ./deploy-cluster.sh --steps ceph,ceph_csi
```

`02_ceph`(external): 不建 CephCluster/不碰磁盘, 只部署 rook operator + csi-operator 并等 Ready;
`03_ceph_csi`(external): 创建 `CephConnection ceph-connection`(clusterID=ceph-connection, monitors=CEPH_MONITORS)
+ RBD secret ×2 + CephFS secret ×2(仅 CEPHFS_FS 时)+ **6 个 StorageClass**(clusterID/pool/fsName/secret 指向外部集):

| StorageClass | 类型 | reclaim | binding | clusterID |
|---|---|---|---|---|
| `ceph-block` | RBD | Delete | WFFC | ceph-connection |
| `ceph-rbd-ephemeral`(default) | RBD | Delete | WFFC | ceph-connection |
| `ceph-rbd-ephemeral-immediate` | RBD | Delete | Immediate | ceph-connection |
| `ceph-rbd-durable` | RBD | Retain | WFFC | ceph-connection |
| `cephfs-ephemeral`* | CephFS | Delete | Immediate | ceph-connection |
| `cephfs-durable`* | CephFS | Retain | Immediate | ceph-connection |
> \\* 仅当 `CEPHFS_FS` 非空时生成; 否则 B 只有 4 个 RBD SC。`CEPHFS_FS` 已设但 `CEPHFS_DATA_POOL` 为空 → 模块硬失败并提示缺字段(避免静默缺 SC)。

#### 3.4.3 切换/回退与安全性
- 两集群使用**同一命名空间 `rook-ceph`**(不再引入 `rook-ceph-external`, 简化)。
- B 的 CephFS/RBD secret 与 SC 全部在 `rook-ceph` 下, clusterID=ceph-connection 是唯一指向 A 的标识。
- A 的导出文件 **包含 `CEPH_FSID`**, 但经 `CephConnection` 接入时 csi-operator 从 monitors 自动读 fsid, 无需手动向 B 提供 fsid; 若 B 需要 fsid(如 `ceph fsid` 检测)可直接由 A 提供。
- **共享注意**: 外部 pool 只能同时被一个 ceph-csi-operator 强一致使用, 若两个集群同时写同一 pool 会有镜像/动态卷冲突 —— 设计上一个 Ceph 集群服务一个 Kubernetes 集群的卷; 若需多集群共享, 用 CephFilesystem 而非 RBD, 且注意 MDS 并发访问语义。

#### 3.4.4 发现提供方真实 CephX 用户名(Bug E 修复, 2026-09-10)

> ⚠ Rook v1.20 会给内部 CSI 用户加**数字后缀**(如 `client.csi-cephfs-node.1`), 文档/脚本里不带
> 后缀的名字(如 `client.csi-rbd-provisioner`)**在提供方集群上并不存在** —— 不要照抄名字填
> `CEPH_USER/CEPHFS_USER`。本项目推荐的做法是**使用提供方导出的专用用户**(§3.3, 无后缀,
> 由 ceph-expose-external.sh 创建并导出真实 key), 不必碰 Rook 内部 CSI 用户。

在提供方集群上发现真实用户名的命令(A 侧, toolbox 或任一 mon 节点):

```bash
# 列出全部 cephx 实体(含后缀的真实 CSI 用户)
kubectl -n rook-ceph exec deploy/rook-ceph-tools -- ceph auth ls --format json | jq -r '.[].entity'

# 取某用户的 key(提供方/被接入方确认凭据用)
kubectl -n rook-ceph exec deploy/rook-ceph-tools -- ceph auth get client.csi-cephfs-node.1
kubectl -n rook-ceph exec deploy/rook-ceph-tools -- ceph auth get-key client.csi-cephfs-node.1

# 验证某用户的实际 caps(区分: provisioner 应只有 metadata rw, node 应有 meta+data rw)
kubectl -n rook-ceph exec deploy/rook-ceph-tools -- ceph auth print-key client.csi-cephfs-node.1
kubectl -n rook-ceph exec deploy/rook-ceph-tools -- ceph auth caps client.csi-cephfs-node.1
```

排查指引(消费者 B 侧):
- `PVC 建卷成功但挂载后写 EPERM` → node 角色 caps 无 data 池写权限(多半 node/provisioner 共用
  了 provisioner 凭据) → 换/补 `CEPHFS_NODE_USER/CEPHFS_NODE_KEYRING`。
- `ceph fs subvolume create 报 RADOS permission error` → provisioner 角色 caps 不足
  (node caps 只有 metadata) → 换用 provisioner 凭据。

#### 3.4.5 已知限制: 手填路径无 health-check / STATE 上报(Bug D, 2026-09-10 确认; 官方导入路径已解决)

**现象(仅手填路径)**: 消费者集群的 `CephConnection`/`ClientProfile` 无 `cephx` 块; Rook 提供方导出的
`ROOK_EXTERNAL_USERNAME`(client.healthchecker)/`ROOK_EXTERNAL_USER_SECRET` 在消费者侧**无处接线**。

**根因(已核实, 非接线遗漏)**: 手填路径走 **ceph-csi-operator**(`csi.ceph.io` 组 v1.1.0,
`CephConnection`/`ClientProfile` CRD)——两个 CRD 的 structured schema **没有 `cephx`/`healthCheck`
字段**(`CephConnection.spec` 仅 `monitors`/`rbdMirrorDaemonCount`/`readAffinity`;
`ClientProfile.spec` 仅 `cephConnectionRef`/`cephFs`/`nfs`/`nvmeof`/`rbd`)。硬塞 `cephx:` 会被
CRD 校验拒绝, 破坏 apply。

**★ 官方导入路径已解决(§3.4.2 路径一, 2026-09-10)**: 设 `CEPH_EXTERNAL_ENV_FILE` 后走
Rook 官方 import 流程 —— 消费者侧 apply `cluster-external.yaml`(`CephCluster` CR external 模式,
`spec.healthCheck.daemonHealth.mon` 开启), Rook operator 经 `rook-ceph-mon` secret 的
`ceph-username=client.healthchecker.<gen>`/`ceph-secret` 做 mon 健康检查 →
`kubectl -n rook-ceph get cephcluster` 显示 **STATE=Connected** / 健康上报。同时 Rook operator
还会自动创建 `CephConnection`/`ClientProfile`(与手填路径同名资源, 名字=命名空间), csi 配置照常生成。

**影响面**: 手填路径无功能影响 —— csi-operator 的 provision 与挂载不依赖 health-checker;
历史 "failed-to-fetch-monitor-list" 根因是缺 `ClientProfile`(已修复), 与缺 healthcheck 无关。

**结论**: 手填路径保留现状(无 health-check, 已如实标注); 需要健康上报/对象存储的部署改用
官方导入路径(§3.4.2 路径一)。

## 4. 裸盘检测与分类(需求)

`tools/k8s/ceph-detect-disks.sh [--node <hostname|ip>...] [-m] [--classify]`

逐节点把顶层磁盘**分类**(判定实现 = 同目录 `ceph-disk-classify.py`, 纯函数、可离线单测):

| 分类 | 含义 | 部署/清理行为 |
|---|---|---|
| `free` | 未使用裸盘(无分区/无 FSTYPE/未挂载, 非系统盘) | 写入 CR 作新 OSD |
| `ceph` | **被上次 Ceph 占用**(OSD 数据盘) | 写入 CR; 覆盖安装先清空复用, 保留数据模式交 Rook 认领 |
| `inuse` | 被别的方式占用(挂载中/非 ceph 文件系统/非 ceph VG·LV/RAID 成员/系统盘) | **绝不写入 CR、绝不清理** |
| `mixed` | 同盘既有 Ceph 物证又有别的数据 | 只报告, 不自动清理(人工判断) |

**判定只认强证据**(任一命中即算, 证据串会打印出来供人工复核):

1. `FSTYPE ∈ {ceph_bluestore, ceph, ceph_journal, ceph_luks}` —— 整盘 raw 模式 OSD 与
   LVM 模式 OSD 的 LV 都会命中(lsblk 会探测 dm 设备);
2. GPT 分区类型 GUID 是 Ceph 专用类型(`4FBD7E29-…` data / `45B0969E-…` journal /
   `30CD0809-…` block / `5CE17FCE-…` block.db / `FB3AABF9-…` block.wal / `89C57F98-…` ceph-volume);
3. 分区名(`PARTLABEL`)以 `ceph ` 开头(`ceph data` / `block` / `block.db` / `block.wal` / `journal`;
   **必须有那个空格** —— `ceph-backup` 这类人工起的名字不算, 否则会误擦);
4. LVM: VG 名以 `ceph-` 开头 / VG·LV 带 `ceph.*` 标签 / dm 名以 `ceph--` 开头(Rook 的
   `ceph-volume lvm` 命名 `ceph--<fsid>-osd--block--<uuid>`);
5. **BlueStore label 副本探针**(2026-09-24 新增): 逐盘读 10GiB/100GiB/1000GiB 三处各 4KB, 命中
   `ceph osd volume` magic 即判 ceph —— 上面 1~4 全都依赖 `lsblk`/`blkid`, 而它们**只看 offset 0**:
   "头被擦过、副本还在"的盘会四条全不命中 → 误判 `free` → 进 CR → Rook 判 `already prepared` →
   **0 OSD**。探针由 `ceph-detect-disks.sh` 的 `LABEL_PROBE_CMD` 采集, 作为第 4 个位置参数传给
   分类器(取不到就只少这一条证据, **绝不**据此判 ceph)。

> ⚠ **"有 LVM 签名但认不出归属" 判 `inuse`, 绝不判 `free`**。磁盘/分区上只要出现 `LVM2_member`,
> 或该设备本身出现在 `pvs` 里(VG 未激活也查得到 —— **新装机器还没装 lvm2 时就是这种状态**),
> 而四条证据一条都没命中 → 判 `inuse`。整盘 PV(无分区表)尤其危险: 它在 `lsblk` 里无子设备、
> 无文件系统, 只按"看着干净"判会当成空闲盘擦掉, **而它可能装着任意业务数据**(旧版直接把
> `LVM2_member` 排除在候选外, 等价于 inuse)。反过来, 未激活的 `ceph-*` VG 也能靠 `pvs` 认出来
> → 该清的盘照样清得到(否则又是"清理空转")。

> ⚠ 明确**不用**启发式猜测。"有分区 + 未挂载"曾被当作"典型 OSD 盘", 但一块"刚分区还没格式化"
> 的业务数据盘长得一模一样 → 已弃用。名字里带 `osd-block-` 但 VG 不是 `ceph-*` 的卷也**不算**
> (用户自己的卷可能这么起名), 宁可按 `inuse` 漏判, 也不猜着擦。

> ⚠ **`nbd*` 恒为 `inuse`, 永不清理/永不进 CR**。nbd 是网络块设备, 现场很可能是 ceph `rbd-nbd`
> 的映射(实测一台机器上有 `nbd0..nbd15`)→ 擦它会直接写穿到背后的 RBD 卷销毁真实数据。
> `CEPH_DETECT_EXCLUDE` 默认值不含 `nbd`, **不能靠配置兜底**, 已在分类器里硬编码。
> 解除映射: `rbd unmap` 或重启节点。

输出:
- 默认 → 人工可读(按分类分组 + 证据);
- `-m` → 每节点一行 `hostname:/dev/vdb,/dev/vdc` = **可作为 OSD 的盘(free ∪ ceph)**;
- `-m --classify` → 每行 `<hostname>\t<设备>\t<分类>\t<证据>`(清理工具与部署预检据此选盘/展示)。

节点 SSH 密钥优先、失败自动回退节点密码(NODES 第 5 字段), 密钥分支带 `BatchMode=yes`+`</dev/null`
防 SIGTTIN 卡死(见 troubleshooting)。LVM 佐证用 `sudo -n`(不可交互)取 `pvs`/`lvs`, 取不到只少一条
证据(lsblk 侧物证仍足以判定)。

**VM 测试集群**: `vm-nodes.conf` 设 `VM_DATA_DISKS=3 VM_DATA_DISK_SIZE=200`,
重跑 `tools/vm/create-vms.sh`(仅新 VM 生效)后节点内出现 `/dev/vdb~vdX` 裸盘。

**清理(退役/重装前)**: `tools/k8s/ceph-cleanup.sh --list`(只读计划)→ `--wipe-disks`
(只清 `ceph` 类盘)/ `--all`(先删 CephCluster 再清)。显式指定盘时 `--wipe-node <ip> --disks "..."`
**拒绝**被判为 `inuse`/`mixed`/未知的盘(整批不擦, 返回 2); **`--force` 也不能越过该护栏**
(2026-12-18 起, 防止显式盘误指数据盘时被擦毁)。

> 部署模块 7a 的标准清理只清 `free`/`ceph` 类盘; 在用/混合盘永不清理。
> 显式 `CEPH_DATA_DISKS` 若指向在用盘, 由预检回退 local-path(2026-12-18 口径), 不再按
> `CEPH_DATA_DISK_POLICY=explicit` 默认透传 `--force`(旧口径已废弃; `CEPH_WIPE_FORCE` 仅兼容)。
> 盘名支持裸名或 `/dev/<name>`, 尾部 `/` 会自动规范化;
> 显式盘仍会在 7a-② 做 bluestore label 残留校验, 校验失败即中止部署(不再带残留进入 CR)。
>
> ⚠ `--wipe-node`/`--wipe-disks` 在集群内仍有 **internal CephCluster** 时会直接拒绝
> (2026-11-24 事故: 对运行中的集群误擦 OSD 盘, 分类器把 live OSD 判为 `ceph` 而放行)。
> 确需强擦设 `CEPH_CLEANUP_ALLOW_LIVE=1`; `--delete-cluster`/`--all` 不受此限制(它们本身就是销毁流程)。

清盘步骤里的 LVM/dm 解除**按盘收敛**: 只 `lvremove/vgremove` **目标盘上** PV 所属的 VG, 只拆
**目标盘之上**的 dm/crypt 层 —— 不按名字正则扫全节点(`... | grep ceph` 会误伤 `data-vg/cephbackup`
这类名字里恰好带 ceph 的无关卷), 也不用 `dmsetup remove_all`(那会拆掉本节点所有 dm 映射)。
这段现在跑在**默认部署流程**(02_ceph.sh 7a)里, 所以作用域必须严格。

## 5. 手动(参考)安装要点 —— Rook v1.20

若不用模块而要手工验证(在线/已有 manifest), 参考官方步骤:
```bash
kubectl create -f rook/deploy/examples/crds.yaml
kubectl create -f rook/deploy/examples/common.yaml
kubectl create -f rook/deploy/examples/csi-operator.yaml    # ⚠ v1.20 必须
kubectl create -f rook/deploy/examples/operator.yaml
# 等 operator + ceph-csi-controller Running → 创建 CephCluster(mon=3/size=3)…
```
CephCluster 关键字段(与模块生成一致):
```yaml
spec:
  cephVersion: {image: "quay.io/ceph/ceph:v20.2.2"}
  mon: {count: 3, allowMultiplePerNode: false}
  storage: {useAllNodes: false, nodes: [{name: <node>, devices: [{name: "/dev/vdb"}]}]}
```
OSD 内存目标(大盘): `ceph config set osd osd_memory_target 12884901888`(12GiB/7TB 盘; 200G 盘默认 4GiB)。

## 6. 验证(端到端, 对应 verify 思路)

```bash
kubectl -n rook-ceph exec deploy/rook-ceph-tools -- ceph -s      # HEALTH_OK
kubectl -n rook-ceph exec deploy/rook-ceph-tools -- ceph osd tree # 每主机 OSD up
kubectl -n rook-ceph get cephcluster,cephblockpool               # Ready
kubectl get sc ceph-block                                        # StorageClass
# 冒烟: 建 PVC(storageClassName: ceph-block, volumeMode: Block)→ dd 读写
```

## 7. 卸载 / 重装(清盘)

```bash
kubectl -n rook-ceph patch cephcluster rook-ceph --type merge -p \
  '{"spec":{"cleanupPolicy":{"confirmation":"yes-really-destroy-data"}}}'
kubectl -n rook-ceph delete cephcluster rook-ceph                # operator 保留, 清理数据
# 各节点(推荐直接用仓库工具, 它负责"擦干净并校验"):
#   bash deployments/scripts/tools/k8s/ceph-cleanup.sh --wipe-disks      # 只清判为 Ceph 占用的盘
#   bash deployments/scripts/tools/k8s/ceph-cleanup.sh --wipe-node <ip> --disks "/dev/nvme1n1,..."
kubectl delete -f deployments/cubestack-addon/rook/operator.yaml  # 完全卸载 operator(可选)
```

> ⚠ **清盘不能只擦磁盘头尾**(2026-09-24 实机事故, 直接导致新集群 **0 OSD**): Ceph v20 把 bdev
> label **复制到固定偏移 10GiB / 100GiB / 1000GiB**(`ceph-bluestore-tool show-label` 的
> `locations`, 头副本存在时该列表里还有 `0x0`)。只擦头/尾/`size÷20`/`size÷2` 会留下这些副本 →
> 而 `blkid`/`wipefs`/`ceph-volume inventory` **都只看 offset 0**, 于是盘"看起来是干净的", 但
> `ceph-volume raw list` 仍读得出旧 OSD(旧 fsid)→ Rook osd-prepare 判 `Raw device ... is already
> prepared` → 认领"属于别的集群"的 OSD 被跳过 → **0 OSD**(CephCluster 照样 Ready, 只
> `HEALTH_WARN OSD count 0`)。
>
> 正确做法 = `ceph-bluestore-tool zap-device --dev <盘> --yes-i-really-really-mean-it`(它读 label
> 自带的 `locations` 逐处清零, 与版本/偏移方案无关)。宿主机没有 ceph 工具, 但**预加载的 ceph
> 镜像**就在节点 containerd 里, 用 `ctr -n k8s.io run --rm --privileged --mount
> type=bind,src=/dev,dst=/dev,options=rbind:rw <ceph 镜像> <名> ceph-bluestore-tool zap-device ...`
> 即可, 全程离线 —— 这正是 `lib-common.sh::bluestore_wipe_dev` 的做法(ceph-cleanup.sh 与
> 02_ceph.sh 7a 共用同一份, 擦完还会**逐处校验**, 残留就报错而不是假装成功)。

> ⚠ **非存储节点上的 ceph 残留不在自动清理范围内**(2026-09-24 补注): `02_ceph.sh` 7b 只清
> `CEPH_NODE_HOSTS` 各节点的 `/var/lib/rook`。历史上 ceph 曾在 worker 上跑过(那时 CR 没约束
> mgr → mgr + 伴生 crashcollector/exporter 落到了 worker), 那类机器会留下
> `/var/lib/rook/{exporter,rook-ceph}`(mgr 的 `.asok`、crash、log)与 `/dev/rbd*` 设备节点。
> 现在 mgr/toolbox 都已按 label 钉在存储节点, 不会再产生新的此类残留; 若要清历史残留:
> 逐台 `sudo rm -rf /var/lib/rook /var/lib/ceph /etc/ceph /run/ceph` + 重启持有内核 rbd 映射
> 的节点(`ceph-rbd-cleanup.sh` 会先试两套 sysfs 接口, EBUSY 就说明只能重启)。

## 8. 常见问题速查(详细见 docs/troubleshooting.md)

- OSD 一直 Prepare/CrashLoop: 裸盘残留文件系统签名 → wipefs/sgdisk 清理; 或 lvm2 缺失(重启后逻辑卷无法激活)。
- 镜像 ImagePullBackOff: 未 ctr import 或 import 多架构 tar 报 digest → 用 `--platform linux/amd64` 单架构 + `--no-unpack`;
  或 tar 残缺(如 quay.io/ceph/ceph:v20.2.2 仅 7.6KB 的 index-only 产物)→ 重新物化版本树(打包侧会校验 tar 完整性)。
- HEALTH_WARN clock skew: 存储节点时钟 → chrony 对齐(仓库 NTP 模块)。
- `[7/8]` 等 HEALTH_OK 900s / `MON_DISK_LOW mon a is low on available space`: mon 在根盘,
  根盘可用率触及 `mon_data_avail_warn`(默认 30%); 预检已按百分比提前拦截(见 §3.5),
  手工可调低阈值 `CEPH_MON_DATA_AVAIL_WARN` 或执行
  `ceph config set global mon_data_avail_warn 20`, 或释放根盘空间。
- registry PVC Pending: 等 `ceph-block` SC 由 03_ceph_csi 创建后自动绑定。
- mon/osd 未调度到目标节点: 检查节点 label `ceph-storage=rook-ceph` 与 CEPH_NODES。

## 9. 关键文件

`deployments/cubestack-addon/rook/`(manifests + CUBESTACK.md)、`02_ceph.sh`、`03_ceph_csi.sh`、
`tools/k8s/ceph-detect-disks.sh`、`tools/k8s/ceph-disk-classify.py`(分类判定唯一实现)、
`tools/k8s/ceph-cleanup.sh`(`--list`/`--wipe-disks`/`--all`/`--wipe-node`)、
`tools/k8s/rook-fetch-manifests.sh`、cluster.conf `CEPH_*` 配置段。

> 更完整的手工操作手册(池播种/PG 调优/CephFS/RGW/快照/风险)见参考设计文档(按 Rook v1.21.1 官方 + 生产实践编写)。

### 3.2 条件不足自动回退 local-path(CEPH_FALLBACK_TO_LOCALPATH)

`CEPH_MODE=internal/external` 但实际不具备安装条件时,**默认回退 local-path**
(`CEPH_FALLBACK_TO_LOCALPATH` 默认 `true`; 设 `false` 恢复硬失败):

- 预检阶段(在优雅覆盖/teardown **之前**)真实探测:
  - internal: rook manifest / 拓扑节点数(单节点 1 台、多节点 ≥`CEPH_MIN_NODES`)/
    逐节点 SSH 磁盘分类(空闲 ∪ 旧 Ceph 盘)/ lvm2 / 根盘可用空间
  - **显式 `CEPH_DATA_DISKS` 同样逐盘分类校验**: 任意指定盘为 `inuse`(挂载中/非 ceph 文件系统等)或
    `mixed`, 或设备不存在/无法确认 → 条件不足(触发回退), **不会清理在用盘**;
    类 `ceph`(上次 Ceph 占用的盘)仍允许覆盖安装(清空复用); 预检失败日志会列出各节点当前
    全部磁盘及占用分类/证据(如 `/dev/vda[excluded: ...]; /dev/vdb[inuse: 已挂载 /data（ext4）]`)
  - 自动检测无 `free`/`ceph` 可用盘(全为 `inuse`/`mixed` 或探测失败) → 条件不足(触发回退),
    日志同样列出当前磁盘与占用
  - external: `external-ceph.env` 必填项,或手填 `CEPH_MONITORS` + `CEPH_USER` + `CEPH_KEYRING`
- **local-path 根盘容量检查**: 回退/启用 local-path 时逐节点检查根文件系统总容量
  (`df -Pk /`) ≥ `LOCAL_PATH_MIN_ROOT_DISK_GB`(默认 **200GiB**); 不足或无法探测时输出
  **红底警告**「local-path 条件不满足 / 有磁盘不足的风险」(只告警, 不阻断回退)
- 不足 → 红底横幅列出不满足项,本次运行置 `CEPH_MODE=none` +
  `REGISTRY_STORAGE_CLASS=local-path` + `LOCAL_PATH_ENABLED=true`,
  重新解析执行计划(移除 ceph 相关模块、纳入 local_path)
- registry 等下游用 local-path 正常部署, 部署不中断
- **存量 registry 卷保护**: 回退是临时降级, 不是"替换已有 registry 存储"的授权 —— 若
  `registry-pvc` 仍 Bound 在 Ceph 后端, registry 模块**保留现有卷不迁移**(删旧重建会丢镜像);
  确需迁移时(`REGISTRY_STORAGE_CLASS` 显式变更), 迁移前会尽量把旧 PV 置 `Retain`,
  旧数据保留供人工恢复/清理
- 条件备齐后: 把 cluster.conf 改回 `CEPH_MODE=internal`(或 external)重跑即可

> **2026-12-18 实机事故(已修, 未实机复验)**: 显式 `CEPH_DATA_DISKS` 指向在用数据盘
> (`/data` ext4)时, 旧预检在显式模式下跳过磁盘分类, 且 `CEPH_DATA_DISK_POLICY=explicit`
> 默认推导 `--force`, 7a 擦毁了在用盘 → Ceph `Ready` 但 OSD=0。现行规则: 显式盘同样逐盘
> 分类(在用/混合/缺失 → 条件不足回退 local-path); `ceph-cleanup.sh` 的 inuse/mixed/未知
> 护栏**不可被 `--force` 越过**; 回退/启用 local-path 时检查根盘容量(见上)。

> ⚠ 回退在 k8s_deploy **之前**的预检阶段生效, 保证 local-path-provisioner 随 k8s 一起部署;
> 若 k8s_deploy 已跑过(local-path 未装), 回退后需 `--fresh` 或手工补 local-path SC。
> ⚠ 回退运行**不会**把旧 Ceph 集群当作计划内组件销毁(保护 OSD 数据)。

### 3.5 单节点 Ceph(CEPH_TOPOLOGY=auto/single, 2026-11-20)

`CEPH_MODE=internal` 时按 `CEPH_TOPOLOGY` 选择拓扑:

| 存储节点数 | `auto` 结果 | 说明 |
|---|---|---|
| 1 | `single` | 自动 exec `tools/k8s/ceph-single-node.sh` |
| ≥3 | `multi` | 原多节点流程(行为不变) |
| 0 / 2 | 不满足 | 回退 local-path(默认); 2 台可用 `CEPH_NODES` 指定其中 1 台走单节点 |

`single` 也可显式指定(必须恰好 1 台存储节点)。单节点使用独立入口脚本,但**复用同一套
Rook 部署引擎**(`02_ceph.sh` 的 `ceph_engine_main`),不存在两份会漂移的逻辑;差异只在 profile:

| 参数 | 单节点 | 多节点 |
|---|---|---|
| mon / mgr | 1 / 1 | 3 / 2 |
| pool size / min_size | 1 / 1 | 3 / 2 |
| failureDomain | **osd** | host |
| requireSafeReplicaSize | false(size<3) | true |
| CephFS MDS | activeCount=1, 无热备 | activeCount=2 + 热备 |
| RGW instances | 1 | 2 |

- 默认值可通过 `CEPH_MON_COUNT`(单节点强制 1)、`CEPH_MGR_COUNT`、`CEPH_POOL_REPLICAS`、
  `CEPH_POOL_MIN_SIZE`、`CEPH_POOL_FAILURE_DOMAIN`、`CEPHFS_MDS_ACTIVE_COUNT`、
  `CEPHFS_MDS_ACTIVE_STANDBY`、`CEPH_RGW_INSTANCES` 覆盖(留空=按拓扑 auto)。
- 单节点 `size>1` 仅在本机有足够多块盘且 `failureDomain=osd` 时有效;引擎按**总磁盘数**校验。
- StorageClass 与多节点完全一致(`ceph-rbd-ephemeral` 为默认 SC),平台/应用无感。
- 根盘可用率与 mon 告警阈值: 根盘预检统一按可用百分比判定(不再有绝对 GiB 阈值),
  要求根盘可用率 ≥ `CEPH_NODE_MIN_FREE_PCT`(空=auto: 有效
  `mon_data_avail_warn` + 5%; 多节点默认 35%、单节点默认 25%), 低于阈值时提前失败并提示
  `MON_DISK_LOW` 根因/处置, 不再进入 `[7/8]` 空等 900s。该有效阈值在 `lib-common.sh` 的共享预检
  (`ceph_installable_check --probe`)与 `02_ceph.sh` 模块预检(复检)同口径执行 —— 共享预检先于
  回退判定/旧集群清理, 避免"清理完旧集群才发现根盘可用率不足"。`CEPH_MON_DATA_AVAIL_WARN`
  (空=auto: 单节点默认 **20**、多节点 30=Ceph 默认; 显式可设 0-99) 由 CephCluster
  `cephConfig.global` 与 `[7/8]` 预调优下发(预调优失败下一轮重试); 等待循环在 `HEALTH_WARN`
  时附带 `ceph health detail` 摘要, 超时分支输出具体 WARN/ERR 与处置命令。
- ⚠ 单节点是**降级拓扑**(无跨主机冗余);生产建议 3 节点起。
- 优雅卸载/覆盖安装与多节点共用同一 live-state 安全序(`ceph-cleanup.sh --delete-cluster`)。
- ⚠ 拓扑切换(单↔多)会走覆盖安装: 默认 `CEPH_PRE_CLEANUP_EXISTING=true` 删除旧集群并清盘;
  想保留旧 OSD 数据认领, 设 `CEPH_PRE_CLEANUP_EXISTING=false`, 并**同时保留旧 `rook-ceph-mon`
  secret 与各节点 mon store(`/var/lib/rook/mon-*`)**。只保留 secret 不够: OSD 本地 bluestore
  缓存的 osdmap epoch 高于新 mon, 缺 mon store 时 OSD 无法 boot。完整备份/恢复步骤见
  `docs/ceph-backup-restore.md`(其中 mon store 恢复路径尚未做过端到端验证)。

```bash
# 单节点示例(cluster.conf)
CEPH_MODE=internal
CEPH_TOPOLOGY=auto        # 或 single
CEPH_NODES="node1"        # 可选; 留空按 CEPH_NODE_ROLE(默认 master)
```

## 9. 新设计指引(§9-§21, 存储资源已文件化)

> 完整设计文档(`docs/ceph-workspace.md` 工作区 + `docs/ceph-backup-restore.md` 备份恢复)与
> 资源 YAML(`deployments/cubestack-addon/rook/{rbd,cephfs,rgw}/`)对齐 §9-§21 规划。
> 本文档 §1-§8 保留基础设计, 新能力汇总如下:

### §9 CephFS subvolume groups(ephemeral / durable)
- 资源: `rook/cephfs/03-subvolumegroups.yaml`(由 03_ceph_csi.sh 自动 apply)
- 动态 SC 路由到 group: `tools/k8s/cephfs-group-route.sh apply`(取 group clusterID → patch SC)

### §10 Model 仓库(RGW / S3)
- `rook/rgw/01-cephobjectstore-s3-store.yaml`(preservePoolsOnDelete)+
  `02-cephobjectstoreuser-model.yaml`(rgw-model-admin / rgw-model-reader)
- per-model 桶只读策略: `rook/rgw/reader-policy.json`(建桶/授权 = Model Controller 职责, §10.3)

### §11 工作区 / 平台共享 / 镜像
- DevEnvironment /workspace(RWX): `cephfs/pvc-templates/05-*`
- Agent(RWO 隔离): `cephfs/pvc-templates/06-*`
- Skill Marketplace(RWX, durable): `cephfs/pvc-templates/07-*`
- Image Registry(RBD Filesystem, Retain): `rbd/pvc-templates/07-*`

### §12 CephFS 宿主机共享挂载(cephfs_mount, 默认随 CephFS 启用)
把 CephFS 内子目录(默认 `models`)挂到**每台节点**的宿主机路径(默认 `/mnt/cephfs/models`),
供宿主机进程与容器(hostPath)共享模型等大文件。模块 `03_addon/07_cephfs_mount.sh`,
默认随 `CEPHFS_ENABLED=true` 启用(`CEPHFS_ENABLED` 默认 true, `CEPH_MODE=none` 时由 load_config 强制关闭,
Ceph 全关时不会排进部署计划);单独执行: `sudo ./deploy-cluster.sh --steps cephfs_mount`。

**实现方式**(节点无需安装 `ceph-common`):
- 用集群已部署的 cephcsi 镜像(自带 `mount.ceph`)跑 DaemonSet `cephfs-models-mount`(rook-ceph);
- 容器内 `mount -t ceph <mons>:/models`,hostPath 目标带 `mountPropagation: Bidirectional`
  ⇒ 挂载传播到宿主机同名路径;节点重启由 DaemonSet 自动重挂(不写 fstab/systemd);
- 子目录不存在时(rw 模式)自动临时挂 FS 根 → `mkdir` + `chmod`(默认 `0777`)→ 再挂子目录;
  只读模式(`CEPHFS_MOUNT_READ_ONLY=true`)不创建, 要求子目录已存在并在日志中明确提示;
- 容器循环自愈: 手动 umount / Ceph 短暂不可用 → 最多 30s 后自动重挂;
- **readinessProbe = 真实挂载态**(2026-11-02): mounter 常驻循环, 无探针时 kubelet 在进程
  启动瞬间即判 Ready, `rollout status` 会在 `mount -t ceph` 完成前返回成功(实机 worker03
  首次挂载竞态)。现在 readiness 仅当目标路径最上层 `fstype=ceph`(只读时含 `ro`)才通过,
  `DaemonSet 已滚动完成` 即代表每台节点目标路径已真实挂载;
- 逐节点校验**有界重试**(2026-11-02): 首次挂载需 `modprobe ceph` + 建 mon 会话(全新节点
  约 5s+), 单次 SSH 校验会在窗口内读到 ext4 误报 `NOT_MOUNTED`。模块按
  `CEPHFS_MOUNT_VERIFY_TIMEOUT` / `CEPHFS_MOUNT_VERIFY_INTERVAL` 轮询, 持续失败才判异常;
- 是否已挂载按 **fstype=ceph** 判断(hostPath 在容器里本身是 bind mount, 不能据此拒绝挂载);
  同一路径的挂载栈取最上层(`findmnt -T | tail -1`), 避免重复叠加。

**配置**(`cluster.defaults.conf`; 在 `cluster.conf` 写同名变量可覆盖):

| 变量 | 默认 | 说明 |
|---|---|---|
| `CEPHFS_MOUNT_ENABLED` | 跟随 `CEPHFS_ENABLED` | 总开关 |
| `CEPHFS_MOUNT_PATH` | `/mnt/cephfs/models` | 宿主机挂载点 |
| `CEPHFS_MOUNT_SUBDIR` | `models` | CephFS 内子目录(自动创建) |
| `CEPHFS_MOUNT_DIR_MODE` | `0777` | 子目录权限(只读模式不创建/不改权限) |
| `CEPHFS_MOUNT_USER` | `cubestack-cephfs-models` | internal 专用 cephx 用户 |
| `CEPHFS_MOUNT_IMAGE` | 空(自动取 cephfs CSI nodeplugin 镜像) | 运行镜像 |
| `CEPHFS_MOUNT_ENV_FILE` | 空(自动探测 `deployments/config/external-cephfs.env`) | external 挂载专用 env(**该文件出现的变量优先**) |
| `CEPHFS_MS_MODE` | 空(内核默认连接模式; external 非 6789-6799 端口自动 `prefer-secure`) | 显式覆盖 msgr 模式; 6789-6799/msgr1 的 mon 不要设 |
| `CEPHFS_MOUNT_READ_ONLY` | `false` | `true`=`mount -o ro`;不创建子目录;验证只读+`ls` |
| `CEPHFS_MOUNT_ROLLOUT_TIMEOUT` | `300` | 秒;等 DaemonSet readiness(真实挂载)的总时长 |
| `CEPHFS_MOUNT_VERIFY_TIMEOUT` | `90` | 秒;单节点逐次 SSH 校验的有界重试窗口 |
| `CEPHFS_MOUNT_VERIFY_INTERVAL` | `5` | 秒;逐节点校验重试间隔 |

**凭据**:
- internal: 模块用 toolbox 创建专用用户 `client.<CEPHFS_MOUNT_USER>`:
  `mon 'allow r'` / `mds 'allow rw fsname=cephfs'` /
  `osd 'allow rw tag cephfs metadata=cephfs, allow rw tag cephfs data=cephfs'`;
  密钥写入 `Secret/cephfs-models-client`(rook-ceph),容器用 `secretfile=` 挂载(不进命令行)。
- external: 复用 `CEPHFS_NODE_USER/CEPHFS_NODE_KEYRING`(缺省回退 `CEPHFS_USER/CEPHFS_KEYRING`、
  `CEPH_USER/CEPH_KEYRING`),mon 地址取 `CEPH_MONITORS`。
  **未显式配置时自动从提供方 `external-ceph.env` 派生**(2026-10-27, 容器 d 实机验证):
  - `CEPH_MONITORS` ← `ROOK_EXTERNAL_CEPH_MON_DATA`(如 `a=192.0.2.213:6789` → `192.0.2.213:6789`);
  - `CEPHFS_FS` ← `CEPHFS_FS_NAME`(如 `cubestack-ext-fs`);
  - `CEPHFS_NODE_USER` ← `CSI_CEPHFS_NODE_SECRET_NAME` + `.<CEPHX_KEY_GENERATION>`
    (generation 非空/非 0 时; 与 `03_ceph_csi.sh` 的 `_ext_uid` 同口径, 如 `csi-cephfs-node.1`);
  - `CEPHFS_NODE_KEYRING` ← `CSI_CEPHFS_NODE_SECRET`;无 CSI secret 时回退
    `ROOK_EXTERNAL_USERNAME`/`ROOK_EXTERNAL_USER_SECRET`(healthchecker, 通常只读)。
  - ⚠ `CEPHFS_NODE_USER`/`CEPHFS_NODE_KEYRING` **成对派生**(2026-10-28): 只要显式给了其中
    一个(含专用 `external-cephfs.env` 里的值), 另一个就**不再**从 `external-ceph.env` 借用;
    缺 keyring 会在「external 模式缺凭据」预检明确失败, 而不是把另一个身份的 key 写进
    Secret、到 mount 阶段才认证失败。显式用户名若与 Rook 导出同一身份, 需同时显式给 keyring。
  - ⚠ 专用 `external-cephfs.env` 只覆盖 `CEPHFS_NODE_USER`(改成不同名)、却**没有**同时给
    `CEPHFS_NODE_KEYRING`, 而 keyring 已由 cluster.conf/env 提供 → **硬失败**
    (用户与 key 可能属于不同 CephX 身份); 同名覆盖、或该文件成对提供 user+key 仍接受。
  **多 FS 环境必须显式选 FS**: 挂载选项带 `mds_namespace=<CEPHFS_FS>`, 否则内核会挂默认 FS
  (容器 d 的 external 集群同时有 `cephfs` 与 `cubestack-ext-fs`, 实测必须指定后者)。
- external 只做宿主机挂载(不导入 CSI)时 `REQUIRES` 改为 `k8s_deploy`(集群必须先存在), 不再强拉
  `ceph_csi`; 已部署集群上 `k8s_deploy` 状态为 done(REPEAT:0) → `--steps cephfs_mount` 不会重跑它,
  全新集群则先部署 k8s。可用专用
  `deployments/config/external-cephfs.env` 提供 mon/FS/只读用户/key(该文件含 key, 已 gitignore;
  模板 `external-cephfs.env.example`)。文件里出现的变量优先于 cluster.conf/defaults。

**external 只读提供方示例**(如提供方给 `client.linux-host-ro`, 只读 caps):
```bash
# deployments/config/external-cephfs.env (chmod 600; 不要提交)
cat > deployments/config/external-cephfs.env <<'EOF'
CEPH_MONITORS="192.0.2.46:6789"
CEPHFS_FS="cephfs"
CEPHFS_NODE_USER="linux-host-ro"
CEPHFS_NODE_KEYRING="<提供方给的裸 key>"
CEPHFS_MOUNT_READ_ONLY="true"
EOF
CEPH_MODE=external CEPHFS_MOUNT_ENABLED=true \
  sudo ./deployments/scripts/deploy-cluster.sh --steps cephfs_mount
```
- 只读模式不创建子目录: `CEPHFS_MOUNT_SUBDIR`(默认 `models`)必须已在 FS 内存在; 否则 DaemonSet
  日志会明确报"子目录不存在(只读模式不创建)", 请先在 CephFS 内建好。
- 只读验证: `findmnt -o OPTIONS` 含 `ro` + `ls` 可读; 写操作由本地 VFS(`ro`)与提供方 caps 双重拦截。
- ⚠ msgr 模式: 6789-6799 的 mon 不传 `ms_mode`, 使用内核默认连接模式(不是 `prefer-crc`); 其他端口沿用旧的
  `prefer-secure`(msgr2-only/NodePort 场景)。需要强制时用 `CEPHFS_MS_MODE` 覆盖。对 6789/msgr1
  的 mon 强行 prefer-secure 会 mount 挂住或报 `no mds is up`(2026-11-20 实测)。
- 容器 d 实测(2026-10-27): `192.0.2.46:/models` 以 `ro,mds_namespace=cephfs` 挂载成功,
  `ls` 可见模型目录, `touch` 返回 `Read-only file system`。
- ⚠ 常见错误(容器 d 实测): external 挂载用 `csi-cephfs-node`(漏 `CEPHX_KEY_GENERATION` 后缀)会报
  `mount error: no mds is up` / `RADOS permission denied`。核对实际 userID:
  `kubectl -n rook-ceph get secret rook-csi-cephfs-node -o jsonpath='{.data.userID}' | base64 -d`
  (应为 `csi-cephfs-node.1` 这类带 generation 的名字); 不要用 healthchecker 或
  CSI provisioner 的 key 做宿主机挂载(通常 caps 不足)。
- ⚠ 多 FS 集群不指定 `mds_namespace` 时内核会挂默认 FS(通常是 `cephfs`), 不是 `CEPHFS_FS`;
  模块已固定写入 `mds_namespace=<CEPHFS_FS>`。
- ⚠ **更换 `CEPHFS_FS` 后旧挂载不会自动消失**: DS 的 `mounted_ok` 只按 `fstype=ceph` 判断
  "已挂载"; 模块在 apply DS 前会比对现有挂载的 `mds_namespace`(缺失也算不匹配)与只读状态,
  不一致即 lazy umount, 让 DS 按新 FS 重挂; 逐节点最终验证也要求
  `findmnt OPTIONS` 含 `mds_namespace=<CEPHFS_FS>`(实测内核 5.15 可见该选项), 避免
  "脚本报新 FS 成功、消费者实际读旧 FS 数据"。

**验证**:
```bash
sudo ./deploy-cluster.sh --steps cephfs_mount        # 部署 + 逐节点真实写读探针(只读模式则 ro+ls)
# rollout status 成功 = 各节点 mounter readiness 通过(目标路径最上层 fstype=ceph)
# 首次挂载较慢/大集群: 调 CEPHFS_MOUNT_ROLLOUT_TIMEOUT / CEPHFS_MOUNT_VERIFY_TIMEOUT / _INTERVAL
ssh <node> 'findmnt -T /mnt/cephfs/models -o TARGET,FSTYPE,SOURCE,OPTIONS'
# 只读模式应看到 ro、mds_namespace=<FS>; touch 预期 Read-only file system
kubectl -n rook-ceph get ds cephfs-models-mount
kubectl -n rook-ceph logs ds/cephfs-models-mount --tail=50
bash deployments/scripts/tools/tests/test-cephfs-mount.sh   # 离线桩式回归(无需集群)
```
> ⚠ 验证边界: 模块只验证**挂载可见 + 单节点写读**; 不做多节点并发写/性能/配额测试。

**卸载**: `cluster-teardown.sh` 按登记反序调用模块 uninstall 分支 → 删 DaemonSet + **逐节点显式
`umount`**(实测: 传播到宿主机的挂载不会必然随 Pod 退出消失) + Secret + internal 专用 cephx 用户;
**保留 CephFS 内数据与宿主机空目录**。

> ⚠ **非优雅拆除**: 若旧集群直接消失/未执行本模块 uninstall, 宿主机 `/mnt/cephfs/models` 的 ceph
> 挂载会残留; mons 不可达时它会卡死 `fuser`/其他系统操作。
> 重装前必须重启节点(`systemctl stop kubelet containerd; systemctl reboot -f`);
> installer 不再做节点包对账, 部署前请自行确认残留挂载已清理。

> ⚠ mon 地址在 apply 时写入 DaemonSet(来自 `rook-ceph-mon-endpoints`);Rook 更新该 ConfigMap 后,
> 重跑 `--steps cephfs_mount` 即可刷新(mon 地址在 hostNetwork 模式下通常稳定为节点 IP)。

### 命令清单(§21.1 对应)
```bash
# 03_ceph_csi.sh 已自动创建: rbd-pool / 6×SC(4 RBD + 2 CephFS) / cephfs+subvolumegroups / s3-store+Model用户
# 部署后补做:
sudo ./deployments/scripts/tools/k8s/cephfs-group-route.sh apply   # SC 路由到 ephemeral/durable group
kubectl apply -f <platform>/image-registry-pvc.yaml               # Image Registry(§11.9)
kubectl apply -f <platform>/skill-marketplace-pvc.yaml            # Skill Marketplace(§11.8)
```
