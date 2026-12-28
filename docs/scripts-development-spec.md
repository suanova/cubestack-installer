# CubeStack 部署脚本开发规范(Skill / 编码规范)

> 本文档是 `deployments/scripts/` 下所有部署脚本的**唯一开发规范**。新增/修改脚本前必读。
> 核心目标:**模块化、可插拔、单一配置源、修改一个模块不影响其他模块、无需重写全部脚本**。

---

## 1. 总览

### 1.1 设计原则

| 原则 | 说明 |
|---|---|
| **单一配置源** | 所有脚本只从 `config/cluster.conf` + `config/cluster.defaults.conf` 读取配置(环境变量可覆盖),**不硬编码** IP/用户名/密码/路径/版本 |
| **模块即文件** | 每个部署功能 = `modules/NN_category_action.sh` 一个文件;新增模块 = 放一个文件,无需改任何注册表/入口 |
| **自动发现** | `lib-module.sh` 扫描 `modules/*.sh`,按文件名序号排序、按头部元数据解析,`deploy-cluster.sh` 只做参数解析 + 调度 |
| **薄封装复用** | 模块是"薄封装",具体逻辑复用 `tools/` 下工具脚本(`tools/k8s/gen-inventory.sh` / `tools/*/sync-*.sh` / `tools/*/setup-*.sh` / `cubestack-offline.sh`),不重复实现 |
| **向后兼容** | 旧模块名(`net`/`vm`/`k8s`/`scale` 等)由 `lib-module.sh` 的 `MODULE_ALIAS` 自动映射,旧 CLI 用法不失效 |
| **幂等可重跑** | 模块尽可能幂等;可重复模块(REPEAT=1)每次执行且不写断点状态 |
| **断点续跑** | 每模块完成写状态(`config/.deploy.state`);失败后修复重跑自动跳过已完成模块(`--fresh` 清状态) |
| **构建自包含** | 镜像构建输入只来自仓库或网络:不读构建机 `PATH`/`offline-files/`/`bin/`;网络下载必须 pinned version + sha256 |
| **版本线单一来源** | 仓库根 `VERSION_LINE=X.Y` 表示当前版本线;CLI/netshoot dev 只推 `sha-<commit>`,不使用 `<X.Y>-latest` channel;`release-X.Y` 分支必须与文件一致 |

### 1.2 目录结构

```
deployments/scripts/
├── deploy-cluster.sh          # ★ 统一入口(薄壳: 参数解析 + 调度, 不内联业务)
├── lib-common.sh              # ★ 公共库(配置加载/工具函数, 所有脚本 source)
├── lib-module.sh              # ★ 模块框架(递归自动发现/元数据/调度/旧名别名)
├── modules/                   # ★ 部署模块(按环境准备阶段组织子目录, 自动发现)
│   ├── 01_env/                #   阶段一: 环境准备(发生在部署 kubespray 之前)
│   │   ├── 01_vm_network.sh   #     格式: <序号>_<分类>_<动作>.sh
│   │   └── 04_harbor.sh       #     Harbor(集群外私有仓库, 部署前就绪)
│   ├── 02_k8s/                #   阶段二: 离线部署 kubespray(不依赖 VM/裸金属)
│   └── 03_addon/              #   阶段三: 附加组件(01~19 中间件, 20 起自研模块)
├── tools/                     # ★ 工具脚本(模块的底层实现, 按领域分目录)
│   ├── vm/                    #   虚拟机: create-libvirt-vm.sh / create-vm-template.sh / register-vm.sh
│   ├── net/                   #   网络: setup-vm-network.sh / verify-vm-network.sh / teardown-vm-network.sh / setup-libvirt-nat.sh
│   ├── node/                  #   节点: gen-ssh-key.sh / setup-passwordless.sh / setup-ntp.sh / sync-hosts.sh / sync-ca*.sh / rebootstrap*.sh / prepare-workers.sh
│   ├── k8s/                   #   inventory/配置: gen-inventory.sh / sync-kubespray-config.sh / sync-addons-config.sh
│   └── lb/                    #   负载均衡/registry: sync-haproxy.sh / deploy-registry.sh / setup-registry-expose.sh
└── README.md
```

阶段(`PHASE` / 目录)划分:

| 目录 / PHASE | 含义 | 依赖 |
|---|---|---|
| `01_env` / `env` | 部署环境准备(宿主网络/SSH密钥/创建VM/Harbor) | 宿主机 |
| `02_k8s` / `k8s` | 离线部署 kubespray(不依赖 VM 还是裸金属) | env 之后 |
| `03_addon` / `addon` | 附加组件(集群部署后; 01~19 第三方中间件, 20 起 CubeStack 自研模块) | k8s 之后 |

> 重要:Harbor(`04_harbor`)属于**环境准备阶段**,在部署 kubespray 之前完成——镜像仓库是集群部署的前置条件。(原 `05_lb_haproxy`/`06_lb_keepalived` 方案已于 2026-10-14 整块移除, API 入口高可用改用 kube-vip, 见 `docs/kube-vip-api-ha.md`)
>
> 镜像仓库定位:集群外私有仓库 = **Harbor**(`01_env/04_harbor.sh`, 部署前于宿主机就绪);集群内 registry = kubespray addon(`03_addon/03_k8s_registry.sh`),**默认不部署**(`REGISTRY_ENABLED=0`)。原 `env_registry`(本地 docker registry)已移除,由 Harbor 承担。
>
> 序号约定:`03_addon/` 下 **01~19 为第三方中间件预留**(当前用到 01~11),**20 起序号预留给外部提供的自研模块**(本仓库不再内置)。

全阶段组件规划(P1/P2/P3)与进度追踪见 `docs/cluster-components-plan.md`。

---

## 2. 模块规范

### 2.1 命名规范

```
modules/<NN_phase>/<NN>_<category>_<action>.sh
```

- `NN_phase/`:阶段目录(`01_env`/`02_k8s`/`03_addon`),决定阶段归属与全局顺序。
- `NN`:两位序号,决定阶段内执行顺序(01 最早)。与目录序号共同决定全局顺序。
- `category`:模块分类。约定值:
  - `vm` — 虚拟机相关(测试环境准备)
  - `env` — 环境准备(registry 等)
  - `k8s` — kubespray 部署相关(与 VM/裸金属无关)
  - `gpu` — GPU 组件
  - `lb` — 负载均衡/高可用(HAProxy/Keepalived)
  - 其他:P1/P2/P3 组件用组件名作分类(如 `ceph`/`keycloak`/`multus`)
- `action`:模块动作(动词,如 `network`/`create`/`deploy`/`scale`/`registry`)。

示例:`modules/01_env/01_vm_network.sh`、`modules/02_k8s/06_k8s_deploy.sh`、`modules/03_addon/09_multus.sh`。

> ★ **GPU Operator 命名(2026-11-27)**:统一 `<vendor>_gpu` —— `metax_gpu` / `nvidia_gpu`,
> 未来厂商用 `amd_gpu` / `t_head_gpu`。**不要**再写 `gpu_operator`(只指沐曦, 已造成歧义)或
> `<vendor>_gpu_operator`(过长)。旧名用模块自声明 `# ALIAS: <旧名>` 兼容(如 `metax_gpu` 声明
> `ALIAS: gpu_operator`), 配置开关也用厂商前缀(`METAX_GPU_ENABLED` / `NVIDIA_GPU_OPERATOR_ENABLED`)。

### 2.2 模块元数据头(必填)

每个模块文件头部用注释声明元数据,框架自动解析:

```bash
#!/bin/bash
# ============================================================
# MODULE: ceph                # 模块 key(缺省=文件名去掉 NN_ 前缀)
# DESC: 部署 Rook-Ceph 存储集群 # 一句话描述(print_steps 显示)
# PHASE: addon                # 阶段: env | k8s | addon
# DEFAULT: 0                  # 1=默认启用; 0=需 --enable / TOGGLE / --steps
# REPEAT: 0                   # 1=可重复执行(每次执行且不写断点状态)
# TOGGLE: CEPH_ENABLED CEPH_CSI_ENABLED   # (可选) cluster.conf 变量名(空格分隔多变量=OR), 值为 true/1 时自动启用
# ALIAS: old_name             # (可选) --steps/--enable/--skip 的兼容旧名(逗号分隔; 不可覆盖内置别名)
# REQUIRES: k8s_deploy        # (可选) 依赖模块 key 列表(空格分隔), 执行前须已完成; 框架自动拓扑排序
# UNINSTALL: 1                # (可选) 声明该模块可被 cluster-teardown 反序优雅卸载
# 说明: <详细说明, 可选>
# ============================================================
set -euo pipefail

# shellcheck source=lib-common.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/../../lib-common.sh"
load_config
```

字段说明:

| 字段 | 必填 | 说明 |
|---|---|---|
| `MODULE` | 否 | 模块唯一标识;缺省 = 文件名去掉 `NN_` 前缀(如 `01_vm_network.sh` → `vm_network`) |
| `DESC` | 推荐 | 一句话描述,`--list-steps` 展示 |
| `PHASE` | 推荐 | `env`/`k8s`/`addon`,支持 `--phase` 过滤 |
| `DEFAULT` | 推荐 | `1`=默认执行;`0`=需显式启用。缺省视为 `0` |
| `REPEAT` | 推荐 | `1`=可重复执行(不写断点状态,每次收敛);`0`=断点续跑跳过 |
| `TOGGLE` | 否 | cluster.conf 变量名;值为 `true/1/yes/on` 时自动默认启用(如 `TOGGLE: METAX_GPU_ENABLED`) |
| `ALIAS` | 否 | `--steps`/`--enable`/`--skip` 兼容旧名(逗号分隔)。内置别名不可覆盖; 改名模块用它保留旧命令 |
| `REQUIRES` | 否 | 依赖模块 key 列表(空格分隔);执行前须已完成。框架按 REQUIRES 做稳定拓扑排序(无依赖模块保持文件顺序),循环依赖/引用未知模块会报错。`--steps` 精确模式还会自动把依赖加入执行列表 |

> ★ **远端 kubectl 统一初始化(2026-09-04 架构重构,强制)**:需要 SSH 到 master 执行 kubectl 的模块,在 `load_config` 之后**必须**调用 `init_remote_kubectl || exit 1`(lib-common.sh 幂等函数,提供 FIRST_MASTER/SSH_KEY/SSH()/K/SSH_CMD)。**禁止**在模块内手抄 `FIRST_MASTER=.../SSH() {...}/K="sudo kubectl..."` 初始化块 —— 历史事故: 新模块少复制一行 → set -u 下 `K: unbound variable`, 部署成功后崩溃。

> ★ **UNINSTALL 元数据(优雅覆盖,可选)**:声明 `# UNINSTALL: 1` 的模块必须实现 `CUBESTACK_MODULE_ACTION=uninstall` 卸载分支,且**位于 TOGGLE 跳过检查之前**(check-modules ⑲ 静态校验);卸载段要求见 `docs/graceful-overwrite/design.md` §3.2。

### 2.3 模块体内规范

1. **必须** `set -euo pipefail`(除少数 `|| true` 兜底处)。
2. **必须** source `lib-common.sh` 并 `load_config`(模块位于 `modules/<阶段>/`,相对路径为 `../../lib-common.sh`)。
3. 输出用 `say`(信息)/`ok`(成功)/`warn`(告警)/`err`(致命,exit 1),会同时写日志文件。
4. 开关类模块先检查 TOGGLE 变量,未启用则 `say "跳过..."` + `exit 0`(不要报错)。
5. **需要远端 kubectl 的模块必须 `init_remote_kubectl || exit 1`**(幂等;禁止手抄初始化块,见 §2.2)。
6. 复用逻辑:调用 `tools/` 下工具脚本 `bash "${SCRIPT_DIR}/tools/<领域>/xxx.sh"`(SCRIPT_DIR 由 lib-common 指向 scripts 目录)。
7. 支持 `--only` 过滤的模块:用 `node_matches "${hostname}"` 判断。
8. 模块退出码:0=成功/跳过,非 0=失败(调度器中断部署)。
9. 头部注释保留"数据源: cluster.conf 的哪些变量",便于排查。

### 2.4 helm chart 离线副本(强制)

**凡安装 helm chart 的模块,其 chart 必须有一份 vendored 在 `deployments/cubestack-addon/<组件>/`
下并随 git 分发;模块安装时恒用这份本地副本,在线只用于比对刷新。**

模板(定位/安装 chart 的模块):`deployments/scripts/modules/03_addon/02_ceph.sh` 与
`06_metax_gpu.sh` 展示了 chart 路径定位与 `helm upgrade --install` 的完整写法。

共享助手 `helm_chart_ensure`(用法见下面第 2 条)把"本地副本就绪 + digest 比对刷新"收敛到一处。
operator 模块与 NVIDIA GPU operator 模块均调用它 —— 新模块**应当**直接用它,不要再手写一套比对逻辑。

1. **一个 chart 一个子目录**:`deployments/cubestack-addon/<组件>/`。形态二选一,同一组件内保持一致:
   - **`.tgz`**:小 chart 用这个,并**同时提交 `<tgz>.digest` 边车**
     (写 helm 报告的 `Digest:` 值;经典 helm repo 的 digest 就是文件 sha256);
   - **解包源码目录**(含 `Chart.yaml`):大 chart 用这个(如 `rook-charts/rook-ceph` 带 `charts/` 子 chart)。
2. **安装恒用本地副本**,不要直接装刚拉下来的那份。走共享助手收敛:
   ```bash
   helm_chart_ensure <组件名> <本地tgz路径> <版本> <online|offline> <ref> [repoURL] || exit 1
   ```
   它负责:online 拉远端 → 取 `Digest:` 与边车比对 → 未变继续用本地、变了原子替换本地副本、
   拉取失败降级回退本地;offline 完全不联网;最后判一次本地副本在不在。
   `ref` 传 `oci://…` 或经典 repo 的 chart 名(后者要同时给 `repoURL`)。
   ⚠ 本地副本若在 `offline-files/` 下,刷新提示是"跑同步工具上传 MinIO",不再提示 `git commit`。
3. **离线副本缺失 = 致命错误**(`err` + 退出),提示里必须给出获取方法;不要静默降级成"用线上那份"。
4. **刷新走显式工具**,不要靠部署过程自动落盘:
   - chart(operator):随版本树分发(外部打包流程物化);
   - chart(其它组件):手工 `helm pull` 覆盖 vendored 副本后 commit,并同步 `<tgz>.digest` 边车;
   - 镜像:第三方镜像由 `container-image-mirror` 同步到 Harbor mirrors,离线 tar 由版本树提供。
5. **`bash tools/check-modules.sh` 的第 ⑩ 项会强制校验这条**(行首是 helm 安装命令的模块,
   其引用的 `cubestack-addon/**` 下必须能定位到 `.tgz` 或 `Chart.yaml`;或按上述窄例外,
   在 `offline-files/<集合>/` 下且 README 被跟踪)。合入前必须全绿。

> 为什么定成"恒用本地副本"而不是"线上优先":曾有模块**写了**
> "私服拉取失败就回退本地 chart",但仓库里压根没有那份文件 —— 私服一抖动,回退就是空转。
> 回退逻辑只有在**本地确实有一份**时才有意义,所以那份副本必须是仓库(或离线包)的一部分,
> 不能只在部署时临时拉到盘上。

### 2.5 镜像与离线目录(强制)

**installer 不再维护镜像清单或镜像同步。** 第三方镜像由
[`container-image-mirror`](https://github.com/suanova/container-image-mirror) 统一同步到
`harbor.isuanova.com/mirrors/**`; 版本/组件 pin 由外部打包流程冻结, 打包好的 tar 随版本树
`offline-files/<group>/` 交付。

模块侧只需要:

1. **按文件名找 tar**:沿用 `lib-common.sh` 的 `find_offline_tar` / 各模块约定的命名
   (`<域>_<路径>_<tag>.tar`),路径以版本树为准。
2. **README 说明消费契约**:新增组件目录时可在 `deployments/offline-files/<group>/` 放 README
   说明该目录由版本树提供,但 **tar/清单不入库**。
3. **不要新增镜像清单/同步工具**:新镜像加到 `container-image-mirror` 的 `images/*.yaml`
   (source / target / tag / digest),升级是一次可评审的 PR。

> 为什么强制:版本树里的 tar 是唯一运行时输入;清单和同步都发生在发布侧,installer 重复维护
> 必然漂移。

**Pod 的镜像引用必须与 containerd 里的名字一致(断网部署)。** 镜像以 mirror 名提供时
(`<harbor>/mirrors/<上游全名>`),`ctr import` 后 containerd 里**只有 mirror 名**;继续写上游名
(`docker.io/...`)在断网环境必然 `ImagePullBackOff`。约定:

- kubespray 管理的镜像:由 `sync-kubespray-config.sh` 把 `docker/quay/kube/github/gcr_image_repo`
  指向 mirror 前缀 —— 清单、kubeadm `imageRepository` 和 download 缓存文件名随之统一。
  镜像 tar 的文件名必须与 `repo:tag` 派生结果一致(download role 按它找缓存);
  local-path helper 用原生 `local_path_provisioner_helper_image_repo/_tag`(由 sync 写入)。
- Rook/CSI 清单:应用前用 `mirror_rewrite_image_refs`(lib-common)把 `image:` 行重写到 mirror 名,
  csi-operator 的 ImageSet ConfigMap 用 `tools/k8s/render-csi-imageset.py` 钉到预加载镜像;
- 统一走 `harbor_mirror_base` / `mirror_image_ref`,受 `HARBOR_MIRROR_ENABLED` 与
  `CUBESTACK_IMAGE_NAMING` 控制(上游命名时不动引用)。命名默认自动判定:
  `CUBESTACK_ONLINE=1`(在线安装物化的 tar 用上游 RepoTag)→ upstream, 否则 mirror;
  显式 `CUBESTACK_IMAGE_NAMING=mirror|upstream` 优先。

> 与 §2.4 的分工:chart 通常是**随 git 入仓**的 vendored 副本(`cubestack-addon/`);
> 镜像 tar 是**不入仓**的大文件(只登记 + 备料,`offline-files/`)。
> 共同点:**首次就把资产放到约定目录**,不许靠部署过程自动落盘。

---

## 3. cluster.conf 规范(单一配置源)

### 3.1 规则

- 配置分**两层(2026-10-15 拆分)**:
  - `config/cluster.conf`(模板 `cluster.conf.example`; 真实配置含密码,已 gitignore)= **必改项 + 组件启停开关 + 高频变量**;
  - `config/cluster.defaults.conf`(随仓库分发; 一般不改)= **高级/默认值层**(组件深度参数、离线路径、NTP/CIDR、镜像源、Ceph 全套…)。
  - 加载顺序 = 主文件先、defaults 后;每个变量**只许有一个声明处**(check-modules ⑦-b 断言两文件变量集互斥)。
- 所有变量写法:`VAR="${VAR:-default}"`(环境变量 > cluster.conf > cluster.defaults.conf)。
- 新增配置项流程:① 判断归属(开关/必改/高频 → `cluster.conf.example`;其余 → `cluster.defaults.conf`)并加带注释的默认声明 → ② 相关脚本引用该变量 → ③ 如需同步到 kubespray group_vars,在 `sync-kubespray-config.sh` / `sync-addons-config.sh` 增加同步逻辑。

### 3.2 组件开关(推荐)

| 变量 | 默认 | 作用对象 | 说明 |
|---|---|---|---|
| `REGISTRY_ENABLED` | `0` | addons.yml `registry_enabled` / `k8s_registry` 模块 | 集群内 registry(kubespray addon),**默认不部署** |
| `HARBOR_ENABLED` | `false` | `harbor` 模块 | 集群外私有仓库(Harbor, P1-4),替代本地 docker registry |
| `METALLB_ENABLED` | `true` | addons.yml `metallb_enabled` | MetalLB |
| `LOCAL_PATH_ENABLED` | `false` | addons.yml `local_path_provisioner_enabled` | local-path-provisioner,**默认不启动**;需本地 PVC 持久化时启用 |
| `METRICS_SERVER_ENABLED` | `true` | addons.yml | metrics-server |
| `HELM_ENABLED` | `true` | addons.yml | Helm |
| `INGRESS_NGINX_ENABLED` | `false` | addons.yml | ingress-nginx |
| `DASHBOARD_ENABLED` | `false` | addons.yml | dashboard |
| `CERT_MANAGER_ENABLED` | `true` | addons.yml | cert-manager(kubespray addon;**2.2 默认启用**, Gateway HTTPS/TLS 证书签发依赖;可显式 false 关闭)。`sync-addons-config.sh` 同时写入 `cert_manager_tolerations`/`cert_manager_nodeselector`(跟随 `NODE_POOL_PLATFORM_PLACEMENT`, 默认容忍 control-plane/master/unschedulable taint) |
| `GATEWAY_API_ENABLED` | `false` | addons.yml | Gateway API |
| `METAX_GPU_ENABLED` | `false` | `metax_gpu` 模块 | 沐曦 GPU Operator |

> 镜像仓库双定位:集群外 = Harbor(`HARBOR_ENABLED`,唯一方案);集群内 = kubespray registry addon(`REGISTRY_ENABLED`,默认不部署)。
> `k8s_deploy`(基座)无开关:恒随全量部署(默认/--with-k8s/--with-cubestack);`--steps` 单组件模式不含基座。
> (2026-10-16 移除原 `K8S_ENABLED` —— 它实际不控制任何调度路径,旧 cluster.conf 残留该行无副作用。)
> 扩容 `k8s_scale` 同样无开关: 仅经 `--with-scale` / `--steps k8s_scale` 触发(2026-10-16 移除 `K8S_SCALE_ENABLED`)。
> addons.yml 的组件开关由 `sync-addons-config.sh` 从上述变量生成(幂等),其余组件配置(地址池/存储类等)保留在 addons.yml 手工维护。

---

## 4. 新增模块的标准流程(8 步)

以新增"某某组件安装"为例:

1. **建文件**:`modules/<阶段>/NN_<category>_<action>.sh`(序号取当前阶段最大 +1)。
2. **写元数据头**:按 §2.2 模板填写 MODULE/DESC/PHASE/DEFAULT/REPEAT/TOGGLE,需要依赖顺序时加 `REQUIRES`。
3. **统一远端初始化**:需要 SSH 到 master 执行 kubectl 的模块调用 `init_remote_kubectl || exit 1`(见 §2.2,禁止手抄初始化块)。
4. **实现逻辑**:复用现有工具脚本或写新逻辑(§2.3)。
   - 装 helm chart → chart 必须 vendored 到 `deployments/cubestack-addon/<组件>/`(§2.4,check-modules 第 ⑩ 项强制);
   - 拉容器镜像 → 加到 `container-image-mirror`; 离线 tar 由版本树提供(§2.5)。
5. **加开关**(可选):在 `cluster.conf.example`(常用组件开关)或 `cluster.defaults.conf`(子开关/细节开关)加 `XXX_ENABLED` 变量,TOGGLE 指向它(check-modules ⑦ 校验两文件之一)。
6. **完成**:**无需改任何注册表** —— operator 由框架自动派生(有 `TOGGLE` 且不在 `BASE_MODULES`(k8s_deploy/k8s_scale/metallb/local_path/k8s_registry)即 operator),新增 operator 写 TOGGLE 即自动进入 `--steps`/`--enable` 调度。
7. **登记(装进集群的组件)**:在安装成功点调用 `record_installed_component "<key>"` 登记(优雅覆盖用;写失败仅告警,不影响部署)。
8. **声明可卸载(可卸载的组件)**:头部声明 `# UNINSTALL: 1` + 实现卸载分支(`CUBESTACK_MODULE_ACTION=uninstall`,位于 TOGGLE 检查之前;幂等/有界/告警不中止),供 cluster-teardown 反序优雅卸载 —— 设计见 docs/graceful-overwrite/design.md。

> 验证:`bash deployments/scripts/tools/check-modules.sh`(静态校验, 必须 exit 0);
> `sudo ./deploy-cluster.sh --list-steps` 应出现新模块(紧凑列表: 状态/↻/←N;
> 完整 DESC/文件/依赖用 `--list-steps --verbose`);
> `sudo ./deploy-cluster.sh --steps <key>` 可单独执行(--steps 精确模式: 只跑指定的模块 + REQUIRES 闭包依赖, 不预置任何默认启用模块——既不带上默认启用的其他 operator, 也不带上 `DEFAULT:1` 且无 `TOGGLE` 的 addon 适配层)。
>
> ⭐ 专项可执行流程见 `.claude/skills/cubestack-add-module/SKILL.md`(历史事故警示 + 测试用例)。

### 4.1 未实现组件的伪代码占位(推荐)

尚未实现真实逻辑的组件模块,统一用 `lib-common.sh` 的 **`addon_stub`** 框架编写伪代码占位,保证:
- 一键流程可"跑通"(打印步骤,不真正执行);`ADDON_STUB_EXEC=1` 时试执行伪代码命令
- 实现真实逻辑时只需把 `addon_stub` 替换为真实命令,其余结构不变

模板:

```bash
init_remote_kubectl || exit 1   # ★ 统一远端初始化(幂等: FIRST_MASTER/SSH_KEY/SSH()/K/SSH_CMD)

# ── 伪代码步骤(占位): 替换为真实实现 ──
MY_COMPONENT_STEPS=(
  "创建命名空间|${SSH_CMD} \"${K} create ns my-component 2>/dev/null || true\""
  "部署组件(离线 manifest)|${SSH_CMD} \"${K} apply -f /opt/cubestack/addons/my-component.yaml 2>/dev/null || true\""
  "验证就绪|${SSH_CMD} \"${K} -n my-component get pods -o wide 2>/dev/null || true\""
)
addon_stub "my_component" MY_COMPONENT_STEPS
```

> ⚠ 旧写法 `FIRST_MASTER="$(first_master_ip)"...` + `SSH="ssh -i ... ubuntu@${FIRST_MASTER}"` + `K="sudo kubectl ..."` 已在 2026-09-04 架构重构中废弃:统一改 `init_remote_kubectl`(字符串式用 `${SSH_CMD}`), 防止新模块少复制一行导致 `K: unbound variable` 崩溃。

> 现有占位模块(伪代码, 已用 `addon_stub`, 按 `grep -rl addon_stub deployments/scripts/modules/` 核实):
> - `01_env/`: `harbor`(集群外仓库, 宿主机部署)
> - `03_addon/`: `keycloak` / `kueue` / `lustre_csi`
> 其余模块(metax_gpu / k8s_registry / ceph / ceph_csi 等)已是真实实现。
> 每个占位模块头部 `TODO` 注释即实现指引。

### 4.2 组件功能验证模块模板(verify_<组件>.sh)

部署完某个 operator/组件后,做**真实功能验证**(而非仅 pod Running)。参考实现:`03_addon/21_verify_metallb.sh`。

**命名与元数据**:文件 `modules/03_addon/2N_verify_<组件>.sh`,MODULE= `verify_<组件>`,PHASE= `addon`,DEFAULT= `0`,REPEAT= `1`。
⚠ **不要设 `TOGGLE`**:`module_default_on` 对 TOGGLE=true 的模块自动启用,会让 verify 模块被安装流程带上;verify 应保持 `DEFAULT:0`、无 TOGGLE,仅安装后 `--steps verify_<组件>` 单独执行。

**验证骨架**(核心是第 ⑤ 步真实功能验证,不是 `get pods` 完事):

```bash
set -euo pipefail
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/../../lib-common.sh"
load_config
[ "${<TOGGLE>:-true}" = "true" ] || { say "跳过(未启用)"; exit 0; }
init_remote_kubectl || exit 1   # ★ 统一远端初始化(幂等: FIRST_MASTER/SSH_KEY/SSH()/K)
trap cleanup EXIT   # 失败也清理测试资源

# ① 组件 pod Ready → ② 核心 CR/资源存在
# ③ 建测试资源(用已预加载离线镜像如 busybox:latest httpd / nginx, 避免离线拉取失败)
# ④ 等待关键状态(如 LoadBalancer 分配到池内 VIP, 轮询最长 N s)
# ⑤ 真实功能访问(如 curl http://VIP → HTTP 可达 / 调组件 API / 查业务数据), 才算通过
# ⑥ trap cleanup EXIT 清理测试命名空间(前缀 verify-)
```

**规范要点**:
- 第 ⑤ 步必须做**真实业务可达性**验证(访问/调用/查询能通),仅 pod Running 不算;
- 测试后端镜像用已预加载的离线镜像(`busybox:latest` 起 httpd / `nginx`),避免离线环境拉取失败;
- 测试命名空间固定 `verify-<组件>`;`trap cleanup EXIT` 保证失败也清理;
- VIP 在池内、HTTP 状态码判定等可抽成小函数(`_ip_in_pool` 等)便于复用与测试;
- 每个 operator 一个 `verify_<组件>.sh`,以 `verify_metallb` 为模板复制改造即可。

---

## 5. 统一入口用法

```bash
sudo ./deploy-cluster.sh                                # 默认 env+k8s 基础模块
sudo ./deploy-cluster.sh --with-k8s                     # 仅 kubespray 基座(k8s + metallb/local-path/registry)
sudo ./deploy-cluster.sh --with-cubestack               # 基座 + cluster.conf 中 XXX_ENABLED=true 的 operator(以 cluster.conf 为主)
sudo ./deploy-cluster.sh --with-scale                   # 扩容
sudo ./deploy-cluster.sh --steps k8s_deploy,k8s_ntp  # 只跑指定模块(旧名自动映射)
sudo ./deploy-cluster.sh --skip k8s_hosts --with-cubestack  # 跳某模块的全量部署(k8s_hosts 为 no-op, 可省略)
sudo ./deploy-cluster.sh --phase k8s                    # 仅 k8s 阶段
sudo ./deploy-cluster.sh --steps metax_gpu          # 只部署该 operator(精确模式; 不重跑基座)
sudo ./deploy-cluster.sh --enable metax_gpu         # 启用并立即部署(同时写 cluster.conf)
sudo ./deploy-cluster.sh --only <host> --with-scale     # 仅处理指定节点
sudo ./deploy-cluster.sh --list-steps | --list | --fresh
```

模块也可**独立执行**(绕过入口):`sudo bash modules/02_k8s/06_k8s_deploy.sh`(模块自含 load_config)。

---

## 6. 最佳实践

### 6.1 修改一个模块不影响其他模块

- 模块之间**不允许**互相 source(只允许调用工具脚本);如需复用,把公共逻辑下沉到 `lib-common.sh` 或独立工具脚本。
- 模块内变量用 `local`;全局临时变量加前缀(如 `_tmp_xxx`)避免污染。
- 修改模块 A 时,不改变模块 B 的元数据/文件名/TOGGLE 变量。
- 删除模块 = 删除文件即可;序号空隙不影响(框架按文件名排序)。

### 6.2 幂等性

- 创建类操作前先检查存在性(如 VM `virsh list`、registry 容器 `docker ps`)。
- 配置文件生成类操作可全量重写(如 hosts.yml/addons.yml),不必增量。
- 服务重启类操作尽量"仅首次"或"校验后再重启"。

### 6.3 错误处理与日志

- `set -euo pipefail`;预计可能失败且可容忍的命令用 `|| warn` / `|| true`。
- 模块失败应 `err "原因"` + 返回非 0,调度器会中断并提示 `--skip`/`--fresh`。
- 日志:所有 say/ok/warn/err 自动写入 `LOG_FILE`(`deploy-cluster.sh` 启动时设置)。

### 6.4 问题解决 → 沉淀到 troubleshooting(强制)

每次解决完一个部署/运行问题,找到**真正的 root cause** 后,必须按 `docs/troubleshooting.md` 模板新增条目(症状 → 根因 → 解法(根治) → 验证 → 相关命令),并把新知识点同步到 `SKILL.md` 相应章节。根因要以证据为准(日志/抓包/计数器),不只写表象。同类问题下次直接命中根因,不用重新排查。

### 6.5 安全

- 不把密码写入日志;`sshpass` 场景用 `SSHPASS` 环境变量(`sshpass -e`)。
- 需要 root 的模块:开头 `[ "$(id -u)" -eq 0 ] || { err "需要 root: sudo $0"; exit 1; }`。

---

## 6.6 版本目录规范(2026-09-30 起)

离线资产按 **`offline-files/<组件>/<版本>/`** 组织(版本名 = 上游 tag 全名);kubespray 基座另有
版本档案(`config/profiles/<版本>.profile`)与物化树(`deployments/kubespray/versions/<版本>/`,
运行期产物、不进 git/镜像/MinIO)。

- 完整机制与操作规程:**[`docs/kubespray-versioning/README.md`](../kubespray-versioning/README.md)**
  (产出新版本 / 选版部署 / 只下载指定版本 / operator 接入规范);
- 设计决策:D1–D8 见 [`design.md`](../kubespray-versioning/design.md);
- 静态校验:`check-modules.sh` ⑱(逐版本档案 ↔ 树表值、版本目录自检);
- **新增/迁移一个"按版本选"的组件时, 资产目录与版本开关一起改**(版本目录 / 版本开关 /
  版本树落点), 详见上述手册 §5。

## 7. 静态校验与 CI(提交前必过)

三支**开发期 + CI 两用**的校验脚本(只读、不联网、无需 root);PR 由 GitHub Actions 自动跑
(`.github/workflows/ci-validate.yml`,触发于 `pull_request` 与 `push: main`):

| 脚本 | 管什么 |
|---|---|
| `deployments/scripts/tools/check-modules.sh` | 全 19 项:模块元数据 / `REQUIRES` 拓扑 / `bash -n` / TOGGLE 声明 / helm 离线副本 / kubespray 补丁在位 / 离线回归套件 / 版本钉子闭环 / 凭据卫生 |
| `deployments/scripts/tools/k8s/sync-versions.py` | 从 `versions/base.yaml` 生成 defaults/profile/inventory; CI 用 `make check-versions` 拒绝过期文件 |
| `deployments/scripts/tools/check-manifests.sh` | 仓库自有 YAML 能否解析(排除 vendored 上游树 / chart 的 Go 模板 / INI 格式 inventory) |
| 优雅覆盖/UNINSTALL | 见 [`docs/graceful-overwrite/`](../graceful-overwrite/)(design / README):安装登记(`record_installed_component`)+ 反序优雅卸载(cluster-teardown.sh);check-modules ⑲ 静态校验 |

一条命令本地复现 CI 全口径(失败即 `exit 1`):

```bash
bash deployments/scripts/tools/check-modules.sh \
  && bash deployments/scripts/tools/check-manifests.sh
```

CI 只做**静态**验证(语法 / 元数据 / 依赖 / 清单 / 补丁在位);集群侧的真实功能验证仍是各模块的
`verify_*` 与 `tools/k8s/verify-*.sh`(需真集群),**不在 CI 范围内**。

**离线回归套件**:`tools/tests/test-*.sh`(补丁层重放器 / 收编映射 / API 入口模式 / 本地代理)
由 `check-modules.sh` 第 ⑮ 项实跑 ⇒ 每次 PR 都会跑到。新增回归套件请放进该目录,并**保持零夹具、
零生产标识** —— 仓库根 `.gitignore` 只放行 `test-*.sh`,夹具(含生产集群标识)仍不入库,
要用夹具的套件请沿用 `ceph-disk-tests.sh` 那种非 `test-` 前缀命名。

---

## 8. 常见问题

- **新增模块没出现在 `--list-steps`**:检查文件名是否匹配 `[0-9][0-9]_*.sh` 且元数据头格式正确。
- **旧命令失效**:检查模块 key 是否被 `MODULE_ALIAS` 覆盖;旧名(`net/vm/k8s/...`)应仍可用。
- **TOGGLE 不生效**:确认 cluster.conf 中变量值为 `true/1/yes/on` 且模块头 `TOGGLE:` 拼写一致。
- **模块重复执行**:确认 `REPEAT: 1`,否则断点状态会跳过。
