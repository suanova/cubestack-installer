# CubeStack 脚本使用手册(CLI)

> **本文档定位**:介绍 `deployments/scripts/` 下脚本的**调用方式与使用案例**。
> **部署套件总览**(支持的软件/架构/目录组织/离线镜像与虚拟机镜像路径):见 [`deployments/README.md`](../README.md)。
> **脚本开发规范**(模块命名/元数据/新增模块流程):见 [`docs/scripts-development-spec.md`](../../docs/scripts-development-spec.md)。

本目录脚本提供完整的**命令行自动化**能力:从宿主网络初始化、SSH 密钥、master 虚拟机创建与免密登录,到 kubespray 兼容 inventory 生成与(可选)K8s 离线部署。

所有脚本**统一读取** `config/cluster.conf`(**必改项 + 组件开关 + 高频变量**)与 `config/cluster.defaults.conf`(**高级/默认值层**, 2026-10-15 拆分, 随仓库分发)作为唯一数据源,不硬编码 IP / 用户名 / 密码 / 路径。配置优先级:**环境变量 > cluster.conf > cluster.defaults.conf(内置兜底)**。

> 断点续跑:每阶段完成自动保存状态到 `config/.deploy.state`;下次启动自动跳过已完成阶段;`--fresh` 清状态重新执行。

> UI 兼容性:统一配置结构清晰,`gen-inventory.sh` 同时产出后端风格的 `inventory.ini`,后期 installer 后端可复用同一份 `cluster.conf`。

---

## 1. 快速开始(CLI 容器一键部署)

> ⭐ **推荐方式**:宿主机只需 **Docker**,离线文件/配置/密钥都在容器外管理(挂载),换环境/多集群复用同一套 offline-files。

```bash
# ① 拉取 CLI 镜像(内置 kubespray 源码 + 全部部署脚本 + ansible/sshpass/virsh + 工具链
#    kubectl/helm/skopeo/yq/mc —— 2026-09-30 最终口径: 工具链**打进 base 层**(非登录 shell 也有);
#    运行期钩子只在工具缺失时从挂载的版本目录补齐、不覆盖(见 docs/kubespray-versioning/README.md §8);
#    部署流程仍用 bash -lc(既有口径))
# ① 拉取 CLI 镜像(CI 每次合并构建 sha-<commit>; release 版本树用 release.env 的 CUBESTACK_CLI_IMAGE)
CLI_IMAGE="harbor.isuanova.com/suanova/cubestack-installer-cli:sha-<commit>"
docker pull "${CLI_IMAGE}"

# ② 宿主机准备大磁盘离线目录(离线文件较大, 建议 ≥50GiB 空闲; 多集群可共用同一份)
mkdir -p /data/offline-files

# ③ 启动容器(后台 + network host): 把离线目录/配置/SSH 密钥挂进容器
sudo docker run -itd --name cubestack-install --network=host \
  -v /data/offline-files:/opt/cubestack-installer/deployments/offline-files \
  "${CLI_IMAGE}" bash

# ④ 进入容器(容器内已是 root, 无需 sudo)
sudo docker exec -it cubestack-install bash

# ⑤ 准备版本树(外部打包流程物化; 把 offline-files/ 挂进容器 offline-files, modules/ 挂到模块目录)

# ⑥ 首次: 从模板生成真实配置(cluster.conf 是唯一数据源, 所有 IP 不硬编码)
cd /opt/cubestack-installer
cp deployments/config/cluster.conf.example deployments/config/cluster.conf

# ⑦ 修改配置(必须改): SSH_DEFAULT_PASSWORD 密码 / NODES 节点 IP 等信息 / METALLB_POOL 地址池
vim deployments/config/cluster.conf

# ⑧ 一键部署(默认 = --with-cubestack 全量: 装全部组件 + kubespray 离线安装)
./deployments/scripts/deploy-cluster.sh
```

**为什么离线目录要挂载(不下载进容器)**:
- 离线文件不入镜像(20G+ 级), **挂载版本树的 `offline-files/` 到宿主机大磁盘**, 多集群/换环境复用;
- 容器内 `deploy-cluster.sh` 读的就是挂载目录(`/opt/cubestack-installer/deployments/offline-files`);
- `config/` 挂载: 宿主机编辑 `cluster.conf` 容器内即时生效, 真实配置(含密码)不进容器层。

**宿主机直跑替代**(不想用容器, 机器已装 ansible/skopeo/mc 等):直接 clone 本仓库, 在仓库根执行同样命令(第 ⑤ 步起), 离线文件默认落 `deployments/offline-files`, 脚本自动磁盘检查。

> **全裸金属集群(无虚拟机)**:跳过 VM 网络模块直接部署 → `sudo ./deployments/scripts/deploy-cluster.sh --skip net`(NODES 直接填裸机, 见 §8.7)。
> **需要创建虚拟机**:依赖宿主机 libvirt, 容器加 `--privileged` 或挂载 `/var/run/libvirt`(见 §5.14); 虚拟机镜像 `--sub virtual-machine` 按需拉取。
> **容器重建后复用**:`offline-files`/`config`/`.ssh` 都在宿主机, `docker rm -f cubestack-install` 后重跑 ③④ 即可, 离线文件免重下。

---

## 2. 目录与文件

```
deployments/scripts/
├── lib-common.sh              # 公共库:统一配置加载 + IP/MAC 工具(被所有脚本 source)
│                              #   register_node_to_conf(): awk 幂等注册节点到 cluster.conf
│                              #   save_state/get_state/clear_state: 断点续跑状态管理
│                              #   node_parse(): 统一解析 NODES(5字段, 不区分虚拟机/裸金属)
│                              #   统一读取 config/cluster.conf
├── lib-module.sh              # ★ 模块框架:递归自动发现 modules/<阶段>/*.sh + 元数据解析 + 调度
├── deploy-cluster.sh          # ★ 统一入口(薄壳: 参数解析 + 按模块框架调度, 不内联业务逻辑)
├── modules/                   # ★ 部署模块(按部署环境准备的阶段组织子目录, 自动发现)
│   ├── 01_env/                #   阶段一: 环境准备(发生在部署 kubespray 之前)
│   │   ├── 01_vm_network.sh   #     VM 宿主网络(bridge/nat; 默认关, 由 tools/vm/create-vms.sh 创建 VM 时自动执行)
│   │   ├── 02_vm_sshkey.sh    #     生成 SSH 密钥
│   │   ├── 03_vm_create.sh    #     创建虚拟机(默认关, 由 tools/vm/create-vms.sh 独立执行)
│   │   └── 04_harbor.sh       #     Harbor 镜像仓库(集群外私有仓库, 部署前就绪)
│   ├── 02_k8s/                #   阶段二: 离线部署 kubespray(不依赖 VM/裸金属)
│   │   ├── 01_k8s_passwordless.sh  # SSH 免密
│   │   ├── 03_k8s_hosts.sh         # 更新 /etc/hosts
│   │   ├── 04_k8s_inventory.sh     # 生成 inventory + 同步配置
│   │   ├── 05_k8s_ntp.sh           # NTP 时间同步
│   │   ├── 06_k8s_deploy.sh        # 部署 kubespray 基座(恒随全量部署; 完成后单节点集群自动解除 master 污点使其可调度)
│   │   ├── 07_k8s_scale.sh         # 扩容集群(仅 --with-scale / --steps k8s_scale 触发, 无开关; 扩容后单 control-plane 重新解除污点)
│   │   ├── 08_verify_kube_vip.sh   # 验证 API VIP 高可用(六项含漂移演练; --steps verify_kube_vip)
│   │   ├── 09_kube_vip.sh          # API Server VIP 高可用(默认关; 双向收敛: KUBE_VIP_ENABLED=true 装/修,
│   │   │                           #   =false 清理并校验无残留; DEFAULT:1 常驻全量运行; 见 docs/kube-vip-api-ha.md 第 18 节)
│   │   ├── 10_api_local_lb.sh      # 节点侧 API 本地代理(kubespray nginx-proxy 静态 Pod): 断言就位 +
│   │   │                           #   /etc/hosts 域名行收敛 + 关闭时清理残留; 默认开, 见 docs/api-ha/
│   │   ├── 11_verify_api_ha.sh     # 验证 API 入口高可用(七项; --steps verify_api_ha)
│   │   ├── 13_node_net_guard.sh    # 节点源策略路由/Calico rpfilter 冲突预检(默认只检查)
│   │   ├── 14_pre_install_check.sh # 安装前环境检查(SSH/sudo/chronyd/资源容量; 关键项失败即中止)
│   │   └── 15_k8s_asset_prefetch.sh # 离线资产预取(kubespray 之前)
│   └── 03_addon/              #   阶段三: 附加组件(集群部署后; 01~19 中间件, 20 起自研)
│       ├── 01_metallb.sh      #    MetalLB 负载均衡(基座, METALLB_ENABLED)
│       ├── 02_ceph.sh         #    Rook-Ceph 存储集群(P1-6, CEPH_ENABLED; 自动检测裸盘+node label+离线镜像, 见 docs/ceph-rook.md)
│       ├── 03_ceph_csi.sh     #    Ceph CSI: rbd-pool+StorageClass ceph-block, 可选 CephFS/RGW(P1-7, CEPH_CSI_ENABLED)
│       ├── 04_local_path.sh   #    local-path-provisioner 就绪检查(可选, LOCAL_PATH_ENABLED)
│       ├── 05_k8s_registry.sh #    集群内内置 registry addon(REGISTRY_ENABLED; 后端可用 ceph-block 替代 local-path)
│       ├── 06_metax_gpu.sh    #    沐曦 GPU Operator(P1-5, METAX_GPU_ENABLED)
│       ├── 08_nvidia_gpu.sh   #    NVIDIA GPU Operator(NVIDIA_GPU_OPERATOR_ENABLED)
│       ├── 11_keycloak.sh     #    [DEPRECATED] 旧 Keycloak 占位(Operator-managed auth 见 docs/operator-auth.md)
│       ├── 12_kueue.sh        #    Kueue 队列治理(P2-2 DEV-29, KUEUE_ENABLED)
│       ├── 14_lustre_csi.sh   #    Lustre CSI(P3-1 DEV-26, LUSTRE_CSI_ENABLED)
│       ├── 18_cnao.sh         #    CNAO linuxBridge(cnv-bridge + bridge-marker; CNAO_ENABLED, 缺省跟随 VM_SUPPORT_ENABLED)
│       ├── 19_nmstate.sh      #    kubernetes-nmstate(operator/handler; NMSTATE_ENABLED, 缺省跟随 VM_SUPPORT_ENABLED)
│       ├── 20_vm_support.sh   #    VM 宿主 label + NNCP + cni-static 就绪 label(OS 预检; 失败回退; VM_SUPPORT_ENABLED)
│       ├── 31_verify_vm_support.sh # VM 支持端到端验证(--steps verify_vm_support)
│       └── 2x_verify_*.sh     #    端到端验证(verify_metallb / verify_registry_storage / verify_metax_gpu
│                              #    / verify_ceph 等; --steps verify 全跑)
├── tools/                     # ★ 工具脚本(模块的底层实现, 按领域分目录)
│   ├── check-modules.sh       #   静态校验(全 19 项) — 开发期 + CI, 本地可一条命令复现
│   ├── check-manifests.sh     #   静态校验: 仓库自有 YAML 清单能否解析
│   ├── vm/                    #   虚拟机: create-libvirt-vm.sh / create-vm-template.sh / register-vm.sh
│   ├── net/                   #   网络: setup-vm-network.sh / verify-vm-network.sh / teardown-vm-network.sh / setup-libvirt-nat.sh
│   ├── node/                  #   节点: gen-ssh-key.sh / setup-passwordless.sh / prepare-workers.sh
│   │                         #        setup-ntp.sh / sync-hosts.sh / sync-ca*.sh / rebootstrap*.sh
│   ├── k8s/                   #   inventory/配置: gen-inventory.sh / sync-kubespray-config.sh / sync-addons-config.sh
│   ├── images/                #   镜像工具: nvidia-chart-images.sh(chart 反推镜像); netshoot Dockerfile 在仓库根 images/netshoot-rdma/
│   ├── offline/               #   离线完整性: verify-offline-files(校验) / build-verifier(.pyz 构建) / sync-to-container(开发同步)
│   └── lb/                    #   负载均衡/registry: sync-haproxy.sh / deploy-registry.sh / setup-registry-expose.sh
└── README.md                  # 本文件
```

### 模块化设计说明(规范见 docs/scripts-development-spec.md)

`deploy-cluster.sh` 只做两件事:**参数解析 + 按模块框架调度**,不内联任何业务逻辑。
每个部署功能 = `modules/<阶段目录>/NN_category_action.sh` 一个独立脚本(薄封装, 复用现有工具脚本)。

**目录 = 部署环境准备的阶段**:
- `01_env/` — 阶段一: 环境准备(VM/SSH/Harbor/HAProxy/Keepalived),**发生在部署 kubespray 之前**
- `02_k8s/` — 阶段二: 离线部署 kubespray(不依赖 VM 还是裸金属)
- `03_addon/` — 阶段三: 附加组件(集群部署后; 01~19 中间件, 20 起 CubeStack 自研模块)

**镜像仓库定位**(与部署阶段对应):
- 集群外私有仓库 → **Harbor**(`01_env/04_harbor.sh`, `HARBOR_ENABLED`),环境准备阶段于宿主机就绪
- 集群内 registry → kubespray addon(`03_addon/03_k8s_registry.sh`),**默认不部署**(`REGISTRY_ENABLED=0`)
- 原本地 docker registry(env_registry)已移除,由 Harbor 承担镜像仓库职责

模块头部用注释声明元数据,框架**自动发现**(递归扫描子目录, 按 目录序号+文件序号 排序):

```bash
# MODULE: ceph                # 模块 key(缺省=文件名去掉 NN_ 前缀)
# DESC: 部署 Rook-Ceph 存储集群 # 一句话描述
# PHASE: addon                # 阶段: env / k8s / addon
# DEFAULT: 0                  # 是否默认启用
# REPEAT: 0                   # 1=可重复执行(不写断点状态)
# TOGGLE: CEPH_ENABLED CEPH_CSI_ENABLED   # (可选) cluster.conf 变量, true 时自动启用
```

**新增模块**:
1. 在 `modules/<阶段目录>/` 新建 `NN_category_action.sh`(实现逻辑, 可调用 `tools/` 下工具脚本/kubectl)
2. 按上面格式写元数据头
3. 完成 —— 无需修改 `lib-module.sh` / `deploy-cluster.sh` / 任何注册表

**tools/ 工具脚本**:模块是"薄封装",具体动作(网络/SSH/装包/生成 inventory/配置同步等)在 `tools/<领域>/` 下的工具脚本中实现,被模块通过 `bash "${SCRIPT_DIR}/tools/<领域>/xxx.sh"` 复用。新增工具脚本放入对应领域目录即可(网络→`tools/net/`, 节点→`tools/node/`, inventory/配置→`tools/k8s/`, 负载均衡/registry→`tools/lb/`, 虚拟机→`tools/vm/`)。

**向后兼容**:旧模块名(`net`/`ssh_key`/`vm`/`ssh_passwordless`/`worker_bm`/`hosts`/`inventory`/`ntp`/`k8s`/`scale`)由 `lib-module.sh` 的 `MODULE_ALIAS` 自动映射,旧用法 `--steps vm,k8s` 仍然有效。

**额外模块目录**:`CUBESTACK_EXTRA_MODULES_DIRS` 可指定冒号分隔的目录,每个目录结构同 `modules/`。设置后框架把内置模块和这些目录合并到临时模块根再发现/执行;未设置时行为与原来完全一致。重复的模块文件名或 `MODULE` key 会直接报错。

**自包含平台安装器(2026-11-26)**:版本树 `modules/` 采用**扁平布局 + 顶层 `deploy.sh`**(模块顺序由 `# ORDER` 决定,不再有 `NN_*` 阶段目录)。框架**不合并**它,而是记录 `CUBESTACK_PLATFORM_MODULES_DIR`;全量部署末尾由 `03_addon/54_platform_modules.sh` 调用该 `deploy.sh`。适配模块在调用前会 `source` 并 `export` `cluster.conf` / `release.env`(同时导出 `CLUSTER_CONF`、`CLUSTER_DEFAULTS_CONF`、`CUBESTACK_OFFLINE_ROOT` 等),私有安装器的 `lib-common` 再按同一份 `cluster.conf` 取值。私有 `modules/` 运行期只 source 自带的 `tools/lib/lib-common.sh`,**不依赖 installer 代码**。调用前还会 **find** 实际 `cubestack-operator.conf`(默认 `deployments/modules/config`,也支持版本树/其他挂载路径),把实际路径作为 `CUBESTACK_OPERATOR_CONF` 传给私有层;该文件保持随 `modules/config/` **独立分发,不建软链/副本**。公共发布树没有该目录时适配模块 no-op;`--with-k8s` 会跳过它(`--steps platform_modules` 可单独执行)。

`--release` 模式下**无需手工设置**:`load_config` 解析出发布树根之后,会自动把 `<版本树根>/modules/`(与 `offline-files/` 同级)交给该机制;目录不存在则什么都不发生。旧 `NN_*` 阶段布局不再作为版本树 modules 模式支持。显式设置的环境变量优先。`--list-steps` 不展开私有模块,私有层统一以 `platform_modules` 出现在计划中;`--help` 在版本树加载前打印,其中不含这类模块,以 `--list-steps` 为准。

项目根目录 `scripts/` 下仅保留 roadmap 生成脚本；部署脚本统一在 `deployments/scripts/`。

统一配置:见 `config/cluster.conf`(真实,已 gitignore)、`config/cluster.conf.example`(主文件模板,提交)
与 `config/cluster.defaults.conf`(高级/默认值层,提交,自动加载)。
全阶段组件规划与进度追踪:见 `docs/cluster-components-plan.md`(P1/P2/P3)。

---

## 3. 统一配置文件(cluster.conf + cluster.defaults.conf)

**两层结构(2026-10-15 拆分/精简)**:`cluster.conf`(从 `.example` 复制)= **必改项 + VIP/入口 + 全部 `*_ENABLED` 开关 + 凭据(用户名/密码)**;
`cluster.defaults.conf`(随仓库分发, 一般不改)= 其余一切(版本基线/镜像版本钉子/PRELOAD 清单、组件深度参数、离线路径、NTP/CIDR、镜像源、Ceph 全套…)。
`load_config` 先加载主文件、后加载 defaults(全 `${VAR:-default}` 自默认)⇒ **要覆盖 defaults 里任意变量, 在 cluster.conf 写同名项即可**。

配置分五大块,字段含义见文件内注释(下表**粗体**= cluster.conf/cluster.conf.example 主文件; 其余在
`cluster.defaults.conf` 高级层, 需要时在 cluster.conf 写同名变量覆盖):

| 区块 | 关键项 | 说明 |
|---|---|---|
| **核心必改项** | `SSH_USER` `SSH_DEFAULT_PASSWORD` `NODES` `METALLB_POOL` | 节点安装用户(root/ubuntu)、默认密码、节点清单、MetalLB 地址池(文件顶部醒目位置) |
| 服务暴露 | `SERVICE_EXPOSE_MODE` | 对外暴露方式全局开关: `nodeport`(默认, NodePort, 自动关 MetalLB)/ `metallb`(生产, LoadBalancer VIP); 见 §5.8 |
| 宿主机 | `HOST_PHYS_IP` | 宿主机物理 IP(SNAT 源; 留空=自动检测) — *在 `cluster.defaults.conf`* |
| SSH | **`SSH_USER`** `SSH_KEY_NAME` | 节点安装用户(`root`/`ubuntu`, 默认 ubuntu; NODES 第4字段 `-` 跟随本值; **主文件**); 密钥名(`SSH_KEY_NAME` 在 defaults; 默认密码见核心必改项; 节点独立密码写 NODES 第5字段) |
| 节点规划 | `NODES=( ... )` | 每行一节点(5字段, 不区分虚拟机/裸金属); 虚拟机规格见 `tools/vm/vm-nodes.conf` |
| 离线文件 | `OFFLINE_FILES_DIR` `LOCAL_REPO_DIR` `MINIO_*` | 离线 binary/镜像目录与 MinIO 下载配置(§2.1b, **全部在 defaults**) |
| kubespray | `KUBESPRAY_INV_DIR` `KUBESPRAY_DIR` `UPDATE_ETC_HOSTS` | inventory/树路径、**部署机** hosts 更新开关(§2.7); 节点侧 NODES hostname→IP 由 k8s_hosts 无条件同步 — **全部在 defaults** |
| 版本 | `KUBESPRAY_VERSION` `K8S_VERSION` `KUBESPRAY_PROFILE` / 镜像版本钉子 | **全部在 defaults**(★ 升级入口; 见 defaults「版本基线/镜像版本」节) |
| NTP 时间同步 | `NTP_ENABLED` `NTP_SERVER` `NTP_UPSTREAM` `NTP_ALLOW` `NTP_MAX_OFFSET_MS` | k8s 部署前的节点时钟一致化(见 §5.8.2) |

> **虚拟机配置已独立**: 虚拟机创建/网络变量(`BASE_IMG` `VM_DISK_DIR` `VM_SSH_USERS` `VM_SUBNET`
> `BRIDGE` `NET_MODE` `NAT_*` 等)已从 cluster.conf **移至 `tools/vm/vm-nodes.conf`**(由 lib-common
> `load_config` 自动加载), cluster.conf 不再包含任何 VM 相关变量。

### 节点行格式(5字段, 不区分虚拟机/裸金属)

```
role,hostname,ip,ssh_user,ssh_password
```

- `role`: `master`(控制平面) | `worker`(工作节点)
- `ssh_user`: 节点 SSH 用户名。`-`(或留空) = **跟随全局 `SSH_USER`**(cluster.conf, 默认 `ubuntu`;
  切换安装用户只改 SSH_USER 一处即可); 显式写用户名 = 该节点覆盖(与全局不一致时部署启动会告警)
- `ssh_password`: `-` = 用默认密码 `SSH_DEFAULT_PASSWORD`(全节点默认一致); 显式密码 = 该节点用此密码(**支持裸金属不同密码场景**)

```bash
NODES=(
  "master,cubestack-k8s-master01,10.244.1.11,ubuntu,-"
  "worker,cubestack-k8s-worker01,10.244.2.11,ubuntu,-"
  "worker,cubestack-k8s-worker02,10.244.2.12,root,独立密码示例"   # 该节点用独立密码
)
```

> ⚠ **虚拟机规格不在此文件**: 需要**创建虚拟机**的节点在 `deployments/scripts/tools/vm/vm-nodes.conf`(10字段:
> `role,hostname,ip,mac,mem_g,cpu,disk_g,ssh_user,ssh_password,node_type`)中定义, 由
> **`tools/vm/create-vms.sh` 独立执行**(`sudo ./deployments/scripts/tools/vm/create-vms.sh`, 主程序默认不调度),
> 创建成功后**自动把 5 字段信息注入 cluster.conf 的 NODES**。
> 主程序(一键部署/各模块)**不判断节点是虚拟机还是裸金属**, 对所有节点一视同仁。旧 10 字段 NODES 格式仍被兼容解析(向后兼容)。

---

## 4. 双网络方案

| | 方案A `bridge`(默认) | 方案B `nat` |
|---|---|---|
| 网络类型 | 私有 Linux 网桥 `privbr0` | libvirt NAT 网络 |
| 特点 | **精准 SNAT** 仅对物理Worker网段伪装 + 回程路由,适配跨二层互通 | libvirt 自动建桥+全局MASQUERADE+dnsmasq,零手工 |
| 配置 | `NET_MODE=bridge`, `BRIDGE`/`VM_SUBNET`/`PHYS_WORKER_NET` | `NET_MODE=nat`, `NAT_NET_NAME`/`NAT_SUBNET`/`NAT_GATEWAY` |
| 初始化脚本 | `setup-vm-network.sh` | `setup-libvirt-nat.sh` |
| 验证/回滚 | `verify-vm-network.sh` / `teardown-vm-network.sh` | `virsh net-*` / `setup-libvirt-nat.sh --delete` |

---

## 5. 脚本用法详解

### 5.1 deploy-cluster.sh —— 一键部署统一入口(模块化)

```bash
sudo ./scripts/deploy-cluster.sh                       # 默认 = --with-cubestack(基座 + 全部启用的 operator)
sudo ./scripts/deploy-cluster.sh --with-k8s            # 仅 kubespray 基座(k8s + metallb/local-path/registry, 不含 operator)
sudo ./scripts/deploy-cluster.sh --steps vm,k8s        # 只运行指定模块(逗号分隔, 旧名自动映射)
sudo ./scripts/deploy-cluster.sh --skip hosts          # 跳过某模块
sudo ./scripts/deploy-cluster.sh --skip net --with-k8s  # 全裸金属:跳过网络模块, 部署 k8s
sudo ./scripts/deploy-cluster.sh --phase k8s           # 仅运行 k8s 阶段
sudo ./scripts/deploy-cluster.sh --enable metax_gpu,ceph  # 启用并立即部署(同时写配置)
sudo ./scripts/deploy-cluster.sh --only <host>         # 仅处理指定节点(可多次)
sudo ./scripts/deploy-cluster.sh --list-steps          # 查看全部模块(自动发现)
sudo ./scripts/deploy-cluster.sh --list                # 仅打印集群规划(只读)
sudo ./scripts/deploy-cluster.sh --fresh               # 清断点续跑状态重跑
```

流程按 `modules/*.sh` 文件序号自动发现并执行;每模块完成自动保存状态(断点续跑)。默认(无参数)= `--with-cubestack`:宿主机网络(按需) → SSH密钥 → SSH免密(全部节点)→ worker离线装包 → /etc/hosts(可选) → inventory → **NTP 时间同步(在 k8s 前)** → kubespray 部署 → 基座 + 启用的 operator。**虚拟机创建由 `tools/vm/create-vms.sh` 独立执行, 主程序不判断节点类型**。metax_gpu 默认启用;其余 operator 默认关,按需 `--enable`/`--steps`/`--phase` 或 cluster.conf 开关启用。

随时可只检查节点时钟偏差(只读, 不写任何东西):

```bash
sudo ./scripts/tools/node/setup-ntp.sh --check
```

### 5.2 gen-ssh-key.sh —— SSH 密钥对

```bash
./scripts/tools/node/gen-ssh-key.sh        # 生成 ~/.ssh/cubestack_k8s(ed25519, 幂等)
```

### 5.3 setup-passwordless.sh —— 免密登录

```bash
./scripts/tools/node/setup-passwordless.sh <IP> [user ...]        # user 缺省用配置 VM_SSH_USERS
./scripts/tools/node/setup-passwordless.sh 10.244.1.11            # root + ubuntu
./scripts/tools/node/setup-passwordless.sh 10.244.1.11 ubuntu     # 仅 ubuntu
```

用配置的默认密码(`SSH_DEFAULT_PASSWORD`)注入公钥到目标主机 `~/.ssh/authorized_keys`,随后验证纯密钥登录。要求:已执行 `gen-ssh-key.sh`;目标允许 SSH 密码登录。
工具会**先验证密钥是否已可用**(幂等重跑时不再要求密码);密钥不通才回退密码。密码被拒 / 网络不通会明确区分并**非零退出**(`k8s_passwordless` 模块据此中止部署, 不再"告警后继续")。

### 5.3.1 部署时的提前 SSH 就绪

`deploy-cluster.sh` 在**所有安装预检之前**(包括 Ceph 磁盘检测)统一调用 `ensure_node_ssh_access`, 对 `NODES` 全部节点:

- 默认配置(`SSH_KEY_DIR=~/.ssh`, `SSH_KEY_NAME=cubestack_k8s`)下先探测 `~/.ssh/id_rsa`; **仅当它对全部节点已可免密登录**时直接复用, 不生成新密钥、不改节点;
- 否则按现有方式生成/复用 `cubestack_k8s`, 逐节点用 NODES 密码注入公钥;
- 显式自定义 `SSH_KEY_DIR` / `SSH_KEY_NAME` 时**自定义优先**, 不自动探测 `id_rsa`;
- 日志会逐节点打印当前使用的 key 文件名(不打印密码/公钥), 成功/失败都会明确输出, 失败则在预检前中止。

这样 Ceph 预检不会再出现"SSH 密钥不存在, 将尝试节点密码认证"的提示。

### 5.4 gen-inventory.sh —— kubespray inventory

```bash
./scripts/tools/k8s/gen-inventory.sh                    # 生成全部节点
INV_ROLES=master ./scripts/tools/k8s/gen-inventory.sh   # 仅 master(先部署控制平面)
INV_EXCLUDE=node-1-232 ./scripts/tools/k8s/gen-inventory.sh  # 排除指定节点(逗号分隔)
```

生成:
- `deployments/kubespray/inventory/cubestack-cluster/hosts.yml` —— **kubespray 实际使用**(注意 kubespray 的 ansible.cfg 忽略 `.ini`)
- 同目录 `inventory.ini` —— 兼容 installer 后端风格(参考/后续 UI 用)
- 生成后**自动调用 `sync-kubespray-config.sh`**,从 cluster.conf 动态填充 group_vars 中的 IP(见 5.8)

master 写入 `ansible_ssh_private_key_file`(密钥免密);worker 若密钥存在同样优先用密钥,否则用 `ansible_password`(未配置则留注释)。

**单节点集群(仅 1 个 master、0 个 worker)**:`gen-inventory.sh` 自动把该 master 同时加入
`kube_node` 组,使 kubeadm 不给 control-plane 打 `NoSchedule` 污点(本身可调度)。部署完成
后 `06_k8s_deploy.sh`/`07_k8s_scale.sh` 还会**再次通过 kubectl 移除该节点污点并 uncordon**
(兜底, 对既存集群重跑也生效) —— 因为 kubespray 扩容会重新给 control-plane 打污点, 而
metallb/local-path/registry/gpu-operator 等普通 pod 无污点容忍, 单节点若不可调度会全部
Pending(registry 起不来 → 镜像推不进 → `ImagePullBackOff`)。

### 5.5 create-libvirt-vm.sh —— 单台虚拟机

```bash
./scripts/tools/vm/create-libvirt-vm.sh <主机名> <内存G> <CPU> <磁盘G> <MAC> <静态IP>
./scripts/tools/vm/create-libvirt-vm.sh cubestack-k8s-master01 16 8 50 52:54:00:3b:e9:d2 10.244.1.11
```

网络模式取配置 `NET_MODE`(bridge/nat);`AUTO_SETUP_NET=1` 时网络不存在会自动创建。IP 会校验必须落在虚拟机网段内。通常由 `deploy-cluster.sh` 调用,也可单独使用。

### 5.6 网络三件套(方案A桥接)

```bash
sudo ./scripts/tools/net/setup-vm-network.sh      # 建 privbr0 + 回程路由 + 精准SNAT + 开机自启
sudo ./scripts/tools/net/verify-vm-network.sh     # 9项检查 + 连通性指引
sudo ./scripts/tools/net/teardown-vm-network.sh   # 回滚(SNAT/路由/自启); REMOVE_BRIDGE=1 删网桥
```

### 5.7 网络(NAT方案)

```bash
sudo ./scripts/tools/net/setup-libvirt-nat.sh [网络名]         # 创建(幂等),默认 cubestack-nat/10.245.0.0/16
sudo ./scripts/tools/net/setup-libvirt-nat.sh --delete [网络名] # 删除回滚
```

### 5.8 sync-kubespray-config.sh —— 动态同步 kubespray IP 配置

**避免在 kubespray group_vars 中硬编码环境 IP**,从 `config/cluster.conf` 动态生成:

```bash
./scripts/tools/k8s/sync-kubespray-config.sh
```

自动同步项:

| 配置文件 | 字段 | 数据源 |
|---|---|---|
| `group_vars/all/all.yml` | `loadbalancer_apiserver.address` | `HOST_PHYS_IP`(宿主机物理 IP) |
| `group_vars/all/all.yml` | `supplementary_addresses_in_ssl_keys` | `HOST_PHYS_IP` + 所有 master IP + `lb.k8s.local` |
| `group_vars/k8s_cluster/k8s-net-calico.yml` | `calico_ip_auto_method` | 第一个 worker IP(`can-reach=`) |
| `group_vars/k8s_cluster/k8s-cluster.yml` | `kube_apiserver_extra_args.advertise-address` | `HOST_PHYS_IP` |
| `group_vars/k8s_cluster/addons.yml` | `metallb_config.address_pools.primary.ip_range` | `METALLB_POOL`(MetalLB 负载均衡地址池) |
| `group_vars/k8s_cluster/addons.yml` | `registry_service_loadbalancer_ip` | `REGISTRY_IP`(registry LoadBalancer 固定 VIP) |
| `group_vars/all/containerd.yml` | `containerd_registries_mirrors` | `REGISTRY_DOMAIN`/`REGISTRY_IP`/`REGISTRY_PORT`(节点 containerd HTTP 信任) |
| `group_vars/all/registry.yml` | `registry_domain`/`registry_ip`/`registry_port` | `REGISTRY_*`(供 patch-playbook 读取) |

> 说明:`kube_service_addresses` / `kube_pods_subnet` 为集群内部 CIDR(10.233.x),属 kubespray 默认值,无需从环境同步。
> 说明:集群已默认启用 **MetalLB**(Layer2,地址池来自 `METALLB_POOL`);**Registry(集群内)默认不部署**(`REGISTRY_ENABLED=0`),集群外镜像仓库用 **Harbor**(`HARBOR_ENABLED`);**local-path-provisioner 默认不启动**(`LOCAL_PATH_ENABLED=false`,需本地 PVC 持久化时启用)。组件开关配置见 `group_vars/k8s_cluster/addons.yml`(由 `sync-addons-config.sh` 从 cluster.conf 生成)。
>
> **对外暴露方式(`SERVICE_EXPOSE_MODE`)**:默认 `nodeport` 用 NodePort 暴露(`sync-addons-config.sh` 自动**关闭 MetalLB**、registry→NodePort、ingress-nginx(若启用)→NodePort(30080/30081));设 `metallb`(生产)则部署 MetalLB 用 LoadBalancer VIP。

### 5.8.1 内置 Registry(镜像仓库)使用指南

kubespray 的 registry addon 以 MetalLB **LoadBalancer** 暴露(默认),对外统一域名 `REGISTRY_DOMAIN`(默认 `registry.cubestack.io`)、固定 VIP `REGISTRY_IP`(默认 `10.244.2.100`)、端口 `REGISTRY_PORT`(默认 `5000`,HTTP 无 TLS)。集群内拉镜像、集群外 push/pull 全走同一条链路:

```
 集群外 push 机                        宿主机(HOST_PHYS_IP)                       集群内
 ──────────────                        ─────────────────                        ──────
 /etc/hosts: HOST_PHYS_IP registry.cubestack.io
 docker push registry.cubestack.io:5000/… ──► DNAT: HOST_PHYS_IP:5000 ──► 10.244.2.100:5000 (MetalLB VIP)
                                          (setup-registry-expose.sh)   │  registry.cubestack.io:5000
 docker pull registry.cubestack.io:5000/… ◄──── 同上反向                        │  (registry pod, kube-system)
                                                                        │
  各节点 /etc/hosts: 10.244.2.100 registry.cubestack.io                        │
  各节点 containerd certs.d/registry.cubestack.io:5000 (HTTP + skip_verify) ◄──┘
  集群内 pod 引用 image: registry.cubestack.io:5000/<ns>/<img>:<tag> 直接拉取
```

`registry.cubestack.io` 是「**双解析**」域名:集群内解析为 MetalLB VIP(`10.244.2.100`),集群外解析为宿主机物理 IP(`HOST_PHYS_IP`)——两个网络各用各的解析,不要混用。

#### ① 集群内拉取镜像(部署 pod,主要场景)

1. 先把镜像 push 进仓库(见 ②/③);
2. Deployment / pod 中直接引用:

```yaml
image: registry.cubestack.io:5000/dev/myapp:v1.0.0
```

集群节点已在部署时自动写好 `/etc/hosts` 与 containerd `certs.d` 信任,任何能调度到该镜像的节点都可直接拉取。节点上也可手动验证:

```bash
curl -s http://registry.cubestack.io:5000/v2/            # 期望 {"repositories":[...]}
crictl pull registry.cubestack.io:5000/dev/myapp:v1.0.0  # 预拉到节点本地(可选, 拉取时不再联网)
```

**Pod 内解析**:节点 `/etc/hosts` 只对宿主机/containerd 生效。`sync-kubespray-config.sh` 会把
`dns_etchosts` 写成 `REGISTRY_IP REGISTRY_DOMAIN`(如 `10.244.2.100 registry.cubestack.io`),
kubespray 会同时渲染进 **CoreDNS 和 nodelocaldns** 的 hosts 插件(带 fallthrough)——
Pod 内 `nslookup registry.cubestack.io` 应直接命中,不需要再手工改 kube-system 的 ConfigMap。
`05_k8s_registry` 收尾会用预加载的 busybox Pod 真跑一次「解析 + `GET /v2/`」自检。
nodeport 模式下 Pod 可达的是 `REGISTRY_DOMAIN:<REGISTRY_NODEPORT>`(如 `:31148`),
域名本身仍解析到首个 master IP。

#### ①' ClusterDNS 上游(与 registry 解析无关,但同属 Pod DNS 链路)

`UPSTREAM_DNS_SERVERS`(cluster.conf,默认 `223.5.5.5`)决定 nodelocaldns/CoreDNS 对
**集群外域名**的上游。不要填节点 systemd-resolved 的 `127.0.0.53` stub(Pod 内不可达)或
`169.254.25.10`(nodelocaldns 自己),sync 会直接拒绝;断网环境保留默认即可,
集群内域名(含上面的 registry hosts 记录)不依赖上游可用性。

#### ② 集群外 push / pull(docker / containerd)

每个 push / pull 机一次性配置:

```bash
# ① 域名解析 → 宿主机物理 IP(注意是 HOST_PHYS_IP, 不是 VIP!)
echo "<HOST_PHYS_IP> registry.cubestack.io" | sudo tee -a /etc/hosts

# ② 让 docker 信任该 HTTP 仓库(无 TLS)
sudo mkdir -p /etc/docker
cat > /etc/docker/daemon.json <<'EOF'
{ "insecure-registries": ["registry.cubestack.io:5000"] }
EOF
sudo systemctl restart docker
```

push(与 docker.io 一致, `<namespace>` 即仓库一级目录):

```bash
docker tag myapp:v1.0.0 registry.cubestack.io:5000/dev/myapp:v1.0.0
docker push registry.cubestack.io:5000/dev/myapp:v1.0.0
```

pull / 验证:

```bash
docker pull registry.cubestack.io:5000/dev/myapp:v1.0.0
curl -s http://registry.cubestack.io:5000/v2/    # 5000 端口由宿主机 DNAT 转发进集群
```

> 需宿主机转发规则已启用:`sudo ./scripts/tools/lb/setup-registry-expose.sh --add`(部署流程已自动执行);撤销:`--delete`。

#### ③ 集群内节点 / pod 内 push(pod 内用 VIP, 不用域名)

节点上直接 push(containerd 客户端复用同一份 hosts.toml):

```bash
ctr -n k8s.io images pull docker.io/library/busybox:latest
ctr -n k8s.io images tag docker.io/library/busybox:latest registry.cubestack.io:5000/dev/busybox:latest
ctr -n k8s.io images push --plain-http registry.cubestack.io:5000/dev/busybox:latest
```

> 集群内 **pod 的 DNS 不解析** `registry.cubestack.io`(集群外域名)。pod 内若要 push,请改用固定 VIP `10.244.2.100:5000`(能路由到即可);跨网段不确定路由时,可把 registry 切成 NodePort 模式后经 `节点IP:REGISTRY_NODEPORT` 访问。

#### 部署 / 启用脚本

| 场景 | 操作 |
|---|---|
| 新集群安装 | 自动完成(kubespray addon + `cubestack-registry.yml` patch 写节点 hosts / containerd 信任) |
| 已部署集群补配(幂等) | `sudo ./scripts/deploy-registry.sh` —— 设 Service 暴露方式 + 各节点 hosts/certs.d + 宿主机 DNAT + 自检 |
| 仅对外转发 | `sudo ./scripts/tools/lb/setup-registry-expose.sh --add` / `--delete` |

关键配置(`cluster.conf`):

```bash
REGISTRY_ENABLED=1                 # 0 关闭 registry 信任/转发配置
REGISTRY_DOMAIN="registry.cubestack.io"   # 统一内部域名
REGISTRY_IP="10.244.2.100"         # 留空自动: nodeport 模式=首个 master IP(默认入口), metallb 模式=METALLB_POOL 首地址(VIP, 须在池内避开 .0/.255)
REGISTRY_PORT="5000"
REGISTRY_SERVICE_TYPE=""           # 留空=按 SERVICE_EXPOSE_MODE 自动(metallb→loadbalancer, nodeport→nodeport);
                                   # 显式覆盖: loadbalancer | nodeport(不依赖 MetalLB, 外部用 REGISTRY_NODEPORT) | clusterip
REGISTRY_NODEPORT="31148"            # nodeport 模式的固定 NodePort
```

#### 运维注意

- **无认证、无 TLS**:`registry_htpasswd` 默认空(匿名读写)。如需鉴权,在 `group_vars/k8s_cluster/addons.yml` 配 `registry_htpasswd`(htpasswd 格式)。
- **单副本 + RWO PVC**:镜像数据在 registry pod 所在节点的 local-path(`/opt/local-path-provisioner/`),默认 10Gi。**重建 VM / 迁移节点会丢镜像,需重新 push**。
- **存储类**:`registry_storage_class: "local-path"`(需 `LOCAL_PATH_ENABLED=true` 启动 local-path-provisioner 才能创建 PVC),可改为其他 SC(如 Ceph CSI)。
- **镜像命名**:`<namespace>/<image>:<tag>` 组织成仓库一级目录(如 `dev/`、`prod/`),与 docker.io 习惯一致。
- **跨网段 worker 拉镜像**:走集群内解析(→VIP),勿指向宿主机 DNAT 入口。

### 5.8.2 NTP 时间同步(09_k8s_ntp / setup-ntp.sh)—— 部署 k8s 前保证节点时钟一致

kubeadm / etcd 对节点间时钟偏差敏感,若节点时间不一致会导致证书校验、心跳、日志时间线等故障。`modules/02_k8s/05_k8s_ntp.sh` 位于 k8s 阶段**部署模块之前**,为默认启用的可重复模块,一键部署与扩容时自动执行。

> **2026-11-23**: installer **不安装 OS 包** —— chrony 由节点黄金镜像/运维预装, 或手动运行
> `tools/manual/install-os-packages.sh`(默认含 chrony 专用集, 可 `--skip-chrony`)。
> `k8s_ntp` **只负责同步**并假设 chrony 已存在 —— 权威(首 master)缺 chrony → **硬失败**并提示
> 手动安装/预装; 客户端缺 chrony 回退 `systemd-timesyncd`。
> 全量部署的 NTP 阶段在 **SSH 免密之后、Ceph/其他 operator 卸载/安装之前**执行。

原理与机制:

- **权威时间源 = 第一个 master(默认)**:`setup-ntp.sh` 在首 master 配置 chrony 服务端(`local stratum 10`,无公网上游时以本机时钟兜底,离线友好);**不再用宿主机(installer 节点)作权威** —— 部署机可能在 NAT 后/跨网段,节点无法可靠访问。`NTP_SERVER` 显式指定时为首 master 之外的权威服务器(此时首 master 作为普通客户端)。
- **单节点集群(仅 1 master + 0 worker)**:无跨节点时间同步需求,**自动跳过 NTP**。
- **节点客户端**:
  - VM 节点(黄金镜像已预装 chrony)→ 改写 `/etc/chrony/chrony.conf` 为 `server <权威> iburst`,禁用冲突的 systemd-timesyncd,强制步进;
  - 裸金属 worker(离线仓无 chrony 包)→ 用系统自带 `systemd-timesyncd` 指向权威。
- **一次性硬对齐**:应用时对偏差 >1s 的节点用 `date -s @权威epoch` 直接校时(经 SSH 通道传递,即使 NTP 传输失败也保证部署时刻一致)。
- **校验门禁**:全节点与权威(首 master/NTP_SERVER)偏差 ≤ `NTP_MAX_OFFSET_MS`(`2000`ms 默认);超限本步 `exit 1`,部署在 kubespray **之前中止**,避免带病上集群。

用法:

```bash
sudo ./scripts/tools/node/setup-ntp.sh            # apply: 首master chrony 服务端 + 节点客户端 + 硬对齐 + 校验(幂等)
sudo ./scripts/tools/node/setup-ntp.sh --check    # 仅校验各节点时钟偏差(零写入)
sudo ./scripts/tools/node/setup-ntp.sh --delete   # 关闭节点时间同步服务(幂等)
sudo ./scripts/deploy-cluster.sh --only worker02   # 仅处理指定节点(框架 --only 透传)
```

关键配置(`cluster.conf`):

```bash
NTP_ENABLED="${NTP_ENABLED:-1}"                       # 0=跳过时间同步(不推荐)
NTP_SERVER="${NTP_SERVER:-}"                          # 权威时间源 IP; 留空=第一个 master 为权威
NTP_UPSTREAM="${NTP_UPSTREAM:-}"                      # 权威(首 master)的公网上游(如 "pool ntp.aliyun.com iburst"); 留空=离线
NTP_ALLOW="${NTP_ALLOW:-}"                            # 权威 chrony allow 子网; 默认空=仅本机(多子网节点填 "192.168.100.0/24")
NTP_MAX_OFFSET_MS="${NTP_MAX_OFFSET_MS:-2000}"        # 节点-权威偏差阈值(ms); 超限→中止 k8s 部署
```

>> 离线排障要点:
> - 首 master 没有 chrony 且无法 apt 安装(离线)→ 脚本降级以该节点本机时钟为权威,仍做一次性 `date` 硬对齐 + 校验,仅 warn。
> - 裸金属 worker 无 chrony → 自动用 `systemd-timesyncd`;若无法到达权威 UDP/123,会靠一次性硬对齐保证部署时刻一致,并显示偏差告警。
> - 若节点启用 ufw/iptables,需放行 `udp/123`(chrony server 端口)。
> - 新 VM 从黄金镜像快照出来时,时钟停在镜像制作时间 → apply 步骤的硬对齐 + `makestep` 会自动修正,校验不通过会中止部署提示修复。
> - 时间同步只校时钟,不修改时区(VM 已默认 Asia/Shanghai)。

### 5.8.3 安装前环境检查(14_pre_install_check / pre-install-check.sh)

`modules/02_k8s/14_pre_install_check.sh`(默认启用、可重复)在 kubespray **真正安装之前**对 `NODES` 中全部 master/worker 做只读体检;逻辑在 `tools/node/pre-install-check.sh`,可单独运行:

> **2026-11-17(CodeRabbit)**: 默认全量部署中, 本模块在 **NTP 之后、优雅卸载/覆盖安装之前**提前执行;
> 关键项失败会中止, 现有组件不会被 `cluster-teardown.sh --uninstall` 拆除。模块循环会跳过重复执行。
> `--steps k8s_deploy` 精确模式也会保留本检查(显式 `--skip pre_install_check` 可跳过)。
> 扩容时 `07_k8s_scale.sh` 也会在 SSH 免密/NTP 之后、inventory/join 之前只对新节点执行本检查。

```bash
bash ./scripts/tools/node/pre-install-check.sh --check            # 检查全部节点
bash ./scripts/tools/node/pre-install-check.sh --check --only worker02
sudo ./scripts/deploy-cluster.sh --skip pre_install_check ...     # 明确跳过本步
```

检查项与分级:

- **关键项(失败即中止,退出码 1)**:SSH 免密/密码均不可达、非 root 无免密 sudo(root 无 sudo)、`NTP_ENABLED≠0` 时 chronyd 未安装/未运行/Leap status 未同步(`Not synchronised`)/偏差 > `NTP_MAX_OFFSET_MS`(本地权威: 首 master 且无 `NTP_SERVER`/`NTP_UPSTREAM`, 只要求服务运行; 无 chrony 的节点按项目口径允许 `systemd-timesyncd` 回退,但需 active + 已同步)、CPU < `PRE_INSTALL_MIN_CPU`、内存 < `PRE_INSTALL_MIN_MEM_MB`、`/var/lib` 可用 < `PRE_INSTALL_MIN_DISK_GB`。
- **建议项(只告警)**:CPU < `PRE_INSTALL_RECOMMENDED_CPU`、内存 < `PRE_INSTALL_RECOMMENDED_MEM_MB`、`/var/lib` 可用 < `PRE_INSTALL_RECOMMENDED_DISK_GB`、chronyd 未开机自启、SSH 仅密码回退可用。
- **跳过条件**:单节点集群(1 master / 0 worker)或 `NTP_ENABLED=0` 时,chronyd 同步检查自动跳过(建议项)。
- 阈值默认值见 `cluster.defaults.conf` §2.2b,可在 `cluster.conf` 写同名变量覆盖。

### 5.9 register-vm.sh —— 注册已存在 VM

VM 已通过其他方式创建时,用此脚本将其注册到 `cluster.conf` 的 NODES:

```bash
./scripts/tools/vm/register-vm.sh <role> <hostname> <ip> <mac> <mem> <cpu> <disk> [user] [password]
./scripts/tools/vm/register-vm.sh worker cubestack-k8s-worker01 10.244.1.21 52:54:00:aa:bb:21 16 8 50
```

幂等(已存在则跳过),内部复用 `lib-common.sh` 的 `register_node_to_conf()`(awk 实现)。

### 5.10 节点前置包检查与可选离线安装

节点前置包（iputils-ping / rsync / iptables / curl / ca-certificates / lvm2 / chrony 等）
由 OS 黄金镜像或运维预装。**默认 installer 不下载、不安装 OS 包**，只由
`14_pre_install_check` 在部署前做 warn-only 存在性检查：

```bash
./scripts/tools/online/check-os-packages.sh \
  --baseline versions/base.yaml --hosts ubuntu@<IP> --warn-only
```

缺包时按清单在节点上安装后重跑；`--warn-only` 只告警，`--check-os-packages` 阻断。

通用 OS 包与可选节点 helm 均为**手动安装**（不接入 deploy-cluster）：

```bash
./scripts/tools/manual/install-os-packages.sh --install
./scripts/tools/manual/install-os-packages.sh --install --with-helm   # 额外安装节点 helm
```

⚠ installer 不自动安装通用 OS 包/chrony（相关自动装包模块已移除，`*_PKGS_ENABLED` 不再识别）：
OS 包由黄金镜像预装或手动安装。worker 运行时如需手动安装：
`tools/node/install-worker-packages.sh <IP> [user]`。

`.deb` 来源为 `offline-files/os/packages/ubuntu-<VERSION_ID>/`（需自行预置）。
`install-worker-packages.sh` 的 fresh 节点清理（系统 `containerd`/`containerd.io`/`runc`）默认不做，需显式
`CUBESTACK_FRESH_NODE=1`（或直接调用工具时 `--fresh-node`）；kubelet 未运行只是额外条件，
**不是** fresh 判据——维护中的已加入 worker 不会被误 purge。同时要求 kubelet 状态**可确认安全**
（`inactive` 或单元不存在）；`systemctl` 无法给出状态（空输出/无响应）时跳过清理并报告。
**移除许可与 fresh 声明分离**：只有"显式声明 fresh **且** kubelet 状态可确认安全"时，远端
修复段与收尾的 `apt-get install -f` 才允许移除包；否则一律以 `--no-remove` 运行，破损包清理
也会跳过 `containerd`/`containerd.io`/`runc`——单凭 `--fresh-node` 或 kubelet 状态未知都不会
放开移除，修复流程同样不会移除容器运行时包。收尾 `apt-get install -f` 的退出码会回传：失败即令
本次装包失败（`/tmp/packages` 仍会清理），不会再误报安装完成。
`install-chrony-packages.sh` 只从 `offline-files/os/packages/chrony/` 装包（不配置 NTP），
需手动运行；`k8s_ntp` 同步时假设 chrony 已由 OS 镜像预装。

### 5.11 版本树(offline-files)消费

2.1 起发布打包由外部流程完成, 本仓库只消费物化好的版本树(见 `docs/release-management.md`):

```text
<root>/<version>/
  cubestack-installer-cli.tar
  modules/                 # 私有平台模块
  offline-files/           # release.env + tree.tsv + SHA256SUMS + 镜像/chart tar
```

```bash
# 版本树根 + 版本号
sudo ./deployments/scripts/deploy-cluster.sh --release 2.1.0

# 或直接把版本树的 offline-files/ 挂到默认位置(自动读取 release.env)
export OFFLINE_FILES_ROOT=<root>/2.1.0/offline-files
```

- **完整性**: `release.env` 先经 `SHA256SUMS` 预校验, 再用 `verify-offline-files.sh` 校验整树;
- **模块**: 平台模块由版本树的 `modules/` 提供,`--release` 会自动发现并合并(见上文「额外模块目录」);
- **不再提供**: MinIO 拉取/推送/trim 工具与旧 `--release` 布局。

### 5.14 容器化部署(补充说明)

宿主机不想装工具链时的完整流程见 **§1 快速开始**(pull → run → exec → fetch → config → deploy)。本节补充:

- **`--network host` 必须**:容器内 ssh 直连节点/集群/registry(默认桥接网段无法访问)。
- **创建虚拟机(依赖宿主机 libvirt)**:加 `--privileged` 或挂载 `/var/run/libvirt`;纯裸金属离线部署无需额外特权。
- **后台运行 + `docker exec`**(非交互式启动):`sudo docker run -itd --name cubestack-install --network host ...` 后 `sudo docker exec -it cubestack-install bash`(见 §1 步骤③④)。
- **离线文件不下载进容器**:离线镜像/二进制不入镜像,由版本树挂载目录共享,多集群/换环境复用。
- 根 `README.md` §十四 还有镜像构建(`build-cli-image.sh`)与挂载参数说明。

---

## 6. 环境变量覆盖(示例)

```bash
# 网络方案切换
VM_NET_MODE=bridge ./scripts/tools/vm/create-libvirt-vm.sh ...     # 覆盖 NET_MODE
# 单次指定密码 / 密钥
SSH_DEFAULT_PASSWORD='xxx' ./scripts/tools/node/setup-passwordless.sh 10.244.1.11
# 指定配置文件(变量经 env 传给 root: sudo 默认 env_reset 会清掉 "VAR=... sudo" 前置赋值)
sudo env CLUSTER_CONF=/path/to/cluster.conf ./scripts/deploy-cluster.sh --list
```

---

## 7. 常见问题

- **`net.ipv4.route_localnet` 设置失败(No such file)** — 老内核无此参数,本方案不依赖,脚本已自动跳过并仅告警,可忽略。
- **worker 连通性检查失败** — 需在 `config/cluster.conf` 配置 `SSH_DEFAULT_PASSWORD`(或 NODES 第5字段节点独立密码),脚本才用密码测试连通。
- **创建 VM 报"网桥不存在"** — 先 `sudo ./scripts/tools/net/setup-vm-network.sh`,或 `AUTO_SETUP_NET=1` 自动建。
- **kubespray 部署** — `--with-k8s` 需宿主机已装 `ansible-playbook` 且 `KUBESPRAY_DIR` 指向完整 kubespray 仓库(含 `cluster.yml` 与 `group_vars`)。
- **离线部署 kube-proxy 报 ImagePullBackOff** — 需先预加载离线镜像到节点 containerd(见第 8 节,`cubestack-offline.sh scale` 已内置此逻辑)。
- **部署中止在 ntp 模块(时钟偏差超限)** — `NTP_MAX_OFFSET_MS` 超限说明某节点与权威时钟偏差过大(如新 VM 从快照出来、NTP 端口被防火墙挡),应先修复时间源/网络后重跑 `setup-ntp.sh` 或整个部署;该门禁是为避免 etcd/kubeadm 时间敏感故障。
- **节点时间不收敛 / chrony 无输出** — 检查权威(首 master/`NTP_SERVER`)是否在 **udp/123** 监听且 `NTP_ALLOW` 覆盖了节点子网;裸金属 worker 走 `systemd-timesyncd` 时确认能到达权威服务器(如跨网段路由)。
- **只查不改** — `sudo ./scripts/tools/node/setup-ntp.sh --check` 只校验零写入;`--delete` 可整体关闭节点时间同步(不建议)。

---

## 8. 从 0 到 1:离线部署 kubespray 集群

完整流程(全部通过脚本自动完成,无人工干预):

### 8.1 前置条件

**前置条件(宿主机 / 部署机)**:Ubuntu 22.04 + Docker(CLI 容器方式, 见 §1)或已装 `ansible-playbook / skopeo / mc / sshpass / virsh`(宿主机直跑);以下以宿主机直跑为例。

### 8.2 配置(cluster.conf 为唯一数据源)

```bash
cp config/cluster.conf.example config/cluster.conf
# 修改(必改): SSH_DEFAULT_PASSWORD / NODES(每行一个节点)/ METALLB_POOL
vim config/cluster.conf
```

节点格式(5字段, 不区分虚拟机/裸金属):`role,hostname,ip,ssh_user,ssh_password`(密码 `-` = 默认 `SSH_DEFAULT_PASSWORD`);
需要创建虚拟机的节点在 `tools/vm/vm-nodes.conf`(10字段, 含 mac/内存/CPU/磁盘)定义, 创建后自动注入 NODES。

**离线镜像预加载(最小集合)**:部署前只把"kubespray 必需镜像"同步到节点 containerd,避免全量 rsync 无关镜像(cilium/flannel/ingress-nginx/dashboard 等)拖慢部署。通过 `cluster.conf` 的 `PRELOAD_IMAGE_PATTERNS` 配置:

```bash
# 空格分隔的匹配条目; 含 ".tar" 为精确文件名匹配(如 quay.io_calico_node_v3.29.3.tar), 否则为文件名包含匹配(如 calico)
# 留空 = 全量同步 images/ 目录; 默认值为内置最小集合(见 cluster.conf.example)
PRELOAD_IMAGE_PATTERNS="calico_cni calico_kube-controllers calico_node etcd kube-apiserver \
kube-controller-manager kube-proxy kube-scheduler coredns cluster-proportional-autoscaler \
k8s-dns-node-cache metrics-server pause"
```

> 也可在 `inventory/<cluster>/preload-images.conf` 中单独覆盖(standalone 运行 `cubestack-offline.sh` 时生效;`PRELOAD_IMAGE_PATTERNS=""` 即全量同步)。

> **所有 IP 不硬编码**:kubespray group_vars 中的宿主机 IP、master IP、Calico can-reach 等均由 `sync-kubespray-config.sh` 从 cluster.conf 动态生成。

### 8.3 一键部署(推荐)

```bash
# 全流程: 宿主网络 → SSH密钥 → master/worker VM 创建+注册 → 免密 → inventory → 时间同步 → 安装前环境检查 → kubespray 离线部署
sudo ./scripts/deploy-cluster.sh --with-k8s
```

该命令自动完成(SSH 免密会在最前面统一就绪, 可能复用已有 `~/.ssh/id_rsa`, 见 5.3.1):
1. `setup-vm-network.sh` 初始化 privbr0 网桥 + SNAT
2. `gen-ssh-key.sh` 生成 SSH 密钥(仅在需要项目密钥时)
3. 按 NODES 创建 master/worker 虚拟机(基础镜像已由 `create-vm-template.sh` 预制 kubespray 所需包, 创建 VM 不安装任何组件, 离线环境安全)
4. `setup-passwordless.sh` 注入公钥
5. 检查 worker 节点前置包（默认只检查；缺失时用 manual 脚本或手动 worker 工具安装）
6. `gen-inventory.sh` + `sync-kubespray-config.sh` 生成 inventory 与配置
7. `setup-ntp.sh`(modules/02_k8s/05_k8s_ntp)同步各节点时间到权威(首 master), 校验偏差 ≤ `NTP_MAX_OFFSET_MS`(在 kubespray 之前)
8. `pre-install-check.sh`(modules/02_k8s/14_pre_install_check)只读检查 SSH/sudo/chronyd/资源容量; 关键项失败即中止
9. `cubestack-offline.sh install` 执行 kubespray 离线部署

### 8.4 分步部署(可精细控制)

```bash
# ① 初始化宿主网络(bridge 方案)
sudo ./scripts/tools/net/setup-vm-network.sh

# ② 生成 SSH 密钥
./scripts/tools/node/gen-ssh-key.sh

# ③ 创建 master VM(3 台)+ 注册到 cluster.conf + 免密
sudo AUTO_REGISTER_CLUSTER=1 ./scripts/tools/vm/create-libvirt-vm.sh cubestack-k8s-master01 16 8 50 52:54:00:3b:e9:d2 10.244.1.11
SSH_DEFAULT_PASSWORD='CHANGE_ME' ./scripts/tools/node/setup-passwordless.sh 10.244.1.11 ubuntu   # CHANGE_ME 替换为真实密码
# ... 重复 master02 / master03 ...

# ④ 生成 inventory + 同步 kubespray 配置
INV_ROLES=master ./scripts/tools/k8s/gen-inventory.sh        # 先只生成 master

# ⑤ 离线部署 kubespray(先下载离线资源,再安装)
cd deployments/kubespray
CUBESTACK_INVENTORY_DIR=$PWD/inventory/cubestack-cluster \
CUBESTACK_LOCAL_REPO_DIR=$PWD/../offline-files/kubespray/cubestack-cluster \
CUBESTACK_KUBESPRAY_DIR=$PWD/kubespray \
  bash cubestack-offline.sh install
```

### 8.5 扩容(新增 worker 节点)

```bash
# ① 创建 worker VM + 注册(或编辑 cluster.conf NODES 追加 worker 行)
sudo AUTO_REGISTER_CLUSTER=1 ./scripts/tools/vm/create-libvirt-vm.sh cubestack-k8s-worker01 16 8 50 52:54:00:aa:bb:21 10.244.1.21
SSH_DEFAULT_PASSWORD='CHANGE_ME' ./scripts/tools/node/setup-passwordless.sh 10.244.1.21 ubuntu   # CHANGE_ME 替换为真实密码

# ② 生成含新 worker 的 inventory(排除跨网段节点可加 INV_EXCLUDE)
./scripts/tools/k8s/gen-inventory.sh

# ③ 扩容: 预加载镜像到 worker → 执行 scale.yml
cd deployments/kubespray
CUBESTACK_INVENTORY_DIR=$PWD/inventory/cubestack-cluster \
CUBESTACK_LOCAL_REPO_DIR=$PWD/../offline-files/kubespray/cubestack-cluster \
CUBESTACK_KUBESPRAY_DIR=$PWD/kubespray \
  bash cubestack-offline.sh scale --limit kube_node
```

> `cubestack-offline.sh scale` 已内置:先按 `PRELOAD_IMAGE_PATTERNS` 将最小镜像集合(默认 13 个,如 kube-*、etcd、coredns、calico、metrics-server、pause)rsync 到 worker 并 `ctr image import` 预加载,再执行 `scale.yml`,避免 kube-proxy 等镜像 ImagePullBackOff。

### 8.6 bare-metal worker(跨网段)

```bash
# ① 先通过密码注入 SSH 公钥(免密)
export SSHPASS='<worker密码>'
sshpass -e ssh ubuntu@<workerIP> "mkdir -p ~/.ssh && cat >> ~/.ssh/authorized_keys" < ~/.ssh/cubestack_k8s.pub

# ② 确认节点前置包已安装（默认只检查；缺失时用 manual 脚本安装；节点 helm 可选 --with-helm）
./scripts/tools/online/check-os-packages.sh \
  --baseline versions/base.yaml --hosts ubuntu@<workerIP> --warn-only

# ③ 加入 inventory 后扩容
#    注意: worker 通过宿主机 IP:6443(DNAT)访问 API Server,需确保 /etc/hosts 与证书 SAN 配置正确(见 5.8)
./scripts/tools/k8s/gen-inventory.sh
bash deployments/kubespray/cubestack-offline.sh scale --limit kube_node
```

### 8.7 全裸金属集群(无虚拟机)

master 和 worker 全部为裸金属服务器(同网段互通),无需创建 VM 和 VM 网桥网络。

**配置要点**:
- `cluster.conf` 的 NODES 直接填节点(5字段); **不**在 `tools/vm/vm-nodes.conf` 定义任何节点(无 VM)
- 网络模式 `NET_MODE=bridge`(同网段互通,无需 SNAT); VM 相关变量已随 vm-nodes.conf 独立, cluster.conf 无需再删改
- SSH 密码需配置正确(`SSH_DEFAULT_PASSWORD`; 节点密码不同时用 NODES 第5字段独立密码)

**部署命令**:
```bash
# 查看集群规划
sudo ./deployments/scripts/deploy-cluster.sh --list

# 一键部署(默认 = --with-cubestack)
sudo ./deployments/scripts/deploy-cluster.sh
```

宿主网络初始化(VM 网桥/NAT)由 `tools/vm/create-vms.sh` 在创建虚拟机前自动执行(有 VM 定义时才初始化,已存在的网桥/网络幂等跳过);纯裸金属集群无需初始化。
vm-nodes.conf 无节点时不执行任何虚拟机创建(主程序默认不调度 vm_create / vm_network)。
