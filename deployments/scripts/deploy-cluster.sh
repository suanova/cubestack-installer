#!/bin/bash
# ============================================================
# CubeStack 一键部署统一入口(模块化编排, 自动发现)
# 职责: 参数解析 + 按模块框架(lib-module.sh)调度 modules/*.sh, 不做任何业务逻辑
# 每个部署功能 = modules/ 下一个独立脚本(自动发现, 无需注册表; 新增模块=放一个文件)
#
# 模块命名: modules/<NN_phase>/<NN>_<category>_<action>.sh
#   (头部注释声明元数据 MODULE/DESC/PHASE/DEFAULT/REPEAT/TOGGLE, 自动发现)
# 阶段目录(按部署环境准备的阶段组织):
#   01_env/    阶段一: 环境准备(VM/SSH/本地registry/HAProxy/Keepalived — 部署 kubespray 之前)
#   02_k8s/    阶段二: 离线部署 kubespray(不依赖 VM/裸金属)
#   03_addon/  阶段三: 附加组件(集群部署后: GPU/Harbor/Ceph/P2/P3)
#
# 模块(stages):
#   env 阶段:  vm_network vm_sshkey vm_create harbor
#   k8s 阶段:  k8s_passwordless k8s_hosts k8s_inventory k8s_ntp pre_install_check
#              node_net_guard k8s_asset_prefetch
#              k8s_deploy(基座, 恒随全量部署) k8s_scale(默认关)
#   addon 阶段: metax_gpu nvidia_gpu k8s_registry ceph ceph_csi ceph_backup
#              keycloak kueue lustre_csi   (01~19 中间件, 默认关)
#              20 起序号预留给外部提供的自研模块
#   验证:      verify_<组件>(自动发现; --steps verify 不指定 operator 默认执行全部 verify_*)
#   运维:      ceph_backup(Ceph 备份/恢复, 默认关, --steps ceph_backup 单独执行)
#
# vm / k8s_passwordless / k8s_hosts / k8s_inventory / pre_install_check 为可重复(幂等)模块。
# 断点续跑: 每模块完成后写入状态文件; --fresh 清状态重跑。
#
# 用法:
#   sudo ./deploy-cluster.sh                                # 默认 = --with-cubestack(全量: 基座 + cluster.conf 启用的全部 operator)
#   sudo ./deploy-cluster.sh --with-k8s                     # 仅部署 kubespray 基座(k8s + metallb/local-path/registry)
#   sudo ./deploy-cluster.sh --with-cubestack               # 全量: 基座 + cluster.conf 中已启用的 operator
#   sudo ./deploy-cluster.sh --steps vm_create,k8s_deploy   # 只跑指定模块
#   sudo ./deploy-cluster.sh --skip k8s_hosts --with-cubestack   # 跳过某模块的全量部署
#   sudo ./deploy-cluster.sh --enable metax_gpu,ceph       # 启用并立即部署(同时写配置)
#   sudo ./deploy-cluster.sh --enable metax_gpu --list     # 只读预览计划(不写配置、不部署)
# #   sudo ./deploy-cluster.sh --phase k8s                    # 仅运行 k8s 阶段
#   sudo ./deploy-cluster.sh --only <host> --with-k8s       # 仅处理指定节点
#   sudo ./deploy-cluster.sh --with-scale                   # 扩容(仅 k8s_scale; 先登录 master 核对后 diff 新节点, 填入 cluster.conf)
#   sudo ./deploy-cluster.sh --list / --list-steps / --fresh
# 数据源: config/cluster.conf(必改项+开关+高频) + config/cluster.defaults.conf(高级/默认值层, 自动加载)
#
# 兼容: 旧模块名(net/ssh_key/vm/ssh_passwordless/worker_bm/hosts/inventory/ntp/k8s/scale)自动映射到新名
# ============================================================
set -euo pipefail

# shellcheck source=lib-common.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib-common.sh"
# shellcheck source=lib-module.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib-module.sh"

# 先发现模块(help 需动态展示 verify_* 列表, 新增 verify step 后 --help 自动更新)
discover_modules || exit 1

# ---------------- 帮助 ----------------
usage() {
    cat <<EOF
用法: sudo ./deploy-cluster.sh [选项]

统一入口,按模块框架(lib-module.sh)自动发现并调度 modules/<阶段>/NN_*.sh 部署模块。

⚠ 默认(不加任何参数) = sudo ./deploy-cluster.sh --with-cubestack
   = 全量部署: 基座(k8s+metallb+local-path+registry)+ cluster.conf 中 XXX_ENABLED=true 的全部 operator。
   仅基座用 --with-k8s, 单个立即部署用 --steps。虚拟机创建由 tools/vm/create-vms.sh 独立执行。

阶段目录与模块(自动发现):
  01_env  vm_network vm_sshkey vm_create harbor
          (默认执行 vm_sshkey; vm_network 默认关 — 宿主网络初始化改由 tools/vm/create-vms.sh 创建 VM 时自动执行; vm_create 默认关 — 虚拟机创建由 tools/vm/create-vms.sh 独立执行)
  02_k8s  k8s_passwordless k8s_hosts k8s_inventory k8s_ntp pre_install_check node_net_guard k8s_asset_prefetch  (默认执行)
          (通用 OS 包/chrony/可选 helm 均手动: tools/manual/install-os-packages.sh [--with-helm])
          k8s_deploy(基座, 恒随全量部署)  k8s_scale(默认关, --with-scale)
  03_addon 依赖顺序: metallb ceph ceph_csi(存储底座, 供 registry 等用 ceph 后端)
          cephfs_mount(CephFS → 每台节点 /mnt/cephfs/models, 默认随 CEPHFS_ENABLED)
          local_path(可选) k8s_registry 组件(全部可单独部署的组件见下方"组件单独部署"清单)
  验证(自动发现, 新增 verify step 后本段自动更新):
          --steps verify = 执行全部验证模块: $(_verify_meta_list)
          --steps verify_<组件> = 只验证指定组件(如 verify_metallb / verify_registry_storage)

单独安装某个组件(本段自动生成, 新增组件模块自动出现):
  · 命令: sudo ./deploy-cluster.sh --steps <组件>          # 例: --steps ceph
  · 只装该组件: 不跑基座(k8s_deploy/metallb/local_path/k8s_registry)与环境准备模块;
    组件自身依赖仍会带上(如 ceph_csi → ceph)。
  · 例外: --steps k8s_deploy 会保留只读的 pre_install_check 就绪检查(关键项失败即中止,
    且在优雅卸载之前执行); 显式 --skip pre_install_check 可跳过。
  · 集群接入自动处理: 本地 kubeconfig 能用(kubectl get nodes 通)→ 直接用, 不动集群;
    否则用 cluster.conf NODES 的 IP/用户名/密码引导: 生成密钥对 → 注入公钥 →
    从首个 master 取 admin.conf 到本地 ~/.kube/config。之后组件模块自己完成
    推送离线镜像进内置 registry(skopeo) → helm 部署。
  · 组件 → cluster.conf 开关(已实现, 可直接部署):
$(_component_meta_list)
  · 规划中未实现(伪代码占位, 打开开关也只有伪代码流程):
$(_component_meta_list stub)
  · GPU operator 命名: <vendor>_gpu(metax_gpu / nvidia_gpu / amd_gpu; t_head_gpu 规划中);
    旧名 gpu_operator / nvidia_gpu_operator 仍兼容
  · 重跑已装过的组件(REPEAT:0 会被断点续跑跳过): --steps <组件> --fresh
  · 部署后验证: sudo ./deploy-cluster.sh --steps verify_<组件>

三种使用方式(按场景选):
  ① 全新集群:          sudo ./deploy-cluster.sh               # 默认 = k8s + cluster.conf 中启用的全部组件
  ② 清状态重来:        sudo ./deploy-cluster.sh --fresh        # = ① 且**先清断点状态**(REPEAT:0 的模块强制重跑)
     · **已有集群上重装基座必须加 --fresh**(issue #205): 仅 --yes 不会授权 kubeadm reset, 运行会在
       检测到现有集群时直接中止并提示; --steps <组件> 则不会包含基座。
     · 覆盖安装遇到节点上的**旧集群残留**(跨小版本 / 旧 etcd 二进制)时, k8s_deploy 前置会自动清除它
       (交互 [Y/n] 确认, 输入 n 可中止; 在已加 --fresh 的前提下 --yes 可免交互)。原地升级未实现, 见 docs/cluster-upgrade-path.md
     · **优雅覆盖**(2026-10-11): K8s 覆盖实际将执行且集群可达时, 会先读集群内安装登记
       (ConfigMap cubestack-install-record)按首装序**反序优雅卸载**已装组件(先停消费者/CR 级联/
       helm uninstall, 再动 Ceph, 最后 K8s 覆盖) —— 非暴力重置。交互 [Y/n] 确认
       (TEARDOWN_CONFIRM_SLEEP=0 跳过); --yes 免交互。手动查看: tools/k8s/cluster-teardown.sh --list
       设计: docs/graceful-overwrite/design.md
  ③ 单独装组件:        sudo ./deploy-cluster.sh --steps ceph         # 只装该组件(不动基座; 集群接入自动处理)
  · state 文件 deployments/config/.deploy.state 只记录"本机装到哪一步": 全新容器没有它是正常的(等价①)。
  · ⚠ ② 是**重装集群**的路: 节点上已有的旧 K8s 会被 kubeadm reset; 没有 --fresh 时直接中止。
    只想装组件、**不动集群** → 用 ③(--steps <组件> 的计划里不含 k8s_deploy/metallb/registry 等基座)。
  · 前提: 容器里挂载 cluster.conf(含 NODES 的 IP/用户/密码)与 deployments/offline-files
    (镜像 tar 不入镜像; 见 README §容器化 CLI 的 docker run 挂载示例)。

注:
  · 第三方镜像由 container-image-mirror 仓库统一同步到 harbor.isuanova.com/mirrors/**;
    安装侧只使用版本树里的离线 tar, 不直接访问上游 registry。
  · cluster.conf 的 NODES(5字段: role,hostname,ip,ssh_user,ssh_password)不区分虚拟机/裸金属;
    ssh_user 写 "-" = 跟随全局 SSH_USER(cluster.conf, root|ubuntu, 默认 ubuntu —— 切换安装用户
    只改 SSH_USER 一处); 显式写用户名 = 该节点覆盖(与全局不一致时部署启动会点名告警)。
    主程序不判断节点类型 — 需要创建虚拟机的节点在 tools/vm/vm-nodes.conf(10字段)定义,
    由 sudo ./deployments/scripts/tools/vm/create-vms.sh 独立执行(创建后自动注入 NODES)。
  · --only/--skip 均支持; 宿主网络初始化(vm_network)默认不再执行, 改由创建虚拟机时
    (tools/vm/create-vms.sh)自动初始化; 需要手动单独跑用 --steps vm_network。

选项:
  --with-k8s            仅部署 kubespray 基座: k8s_deploy + kubespray 内置 addon(metallb/local-path/registry)
                        不含任何 operator(跳过全部 operator)
  --with-cubestack      全量部署: = 基座 + cluster.conf 中 XXX_ENABLED=true 的 operator(以 cluster.conf 为主)
                        (如设 METAX_GPU_ENABLED=true 即部署 metax_gpu)
  --with-scale          仅执行 k8s_scale 扩容模块(不连带 operator/已部署组件): 登录首个 master 核对
                        实际集群节点 → 自动 diff 新节点(新节点先写入 cluster.conf)→ 仅对新节点
                        环境准备/装包/NTP/registry → 更新 inventory(new_node 组)→ cubestack-offline scale
  --steps k1,k2         单独安装指定组件(只跑该组件 + 其非基座依赖; 集群接入自动处理)
                        verify=只跑验证模块; verify_<组件>=只验证该组件
  --skip k1,k2          跳过模块(verify=跳过全部验证模块)
  --enable k1,k2        启用并**立即部署**指定组件(同时写 cluster.conf 持久化);
                        单独执行 = 默认全量 + 这些组件; 与 --steps 组合 = 指定步骤 + 这些组件;
                        只读预览用 --enable k1,k2 --list(不写配置、不部署)。
                        ⚠ 已有集群上会按"全量部署"处理(重装基座需 --fresh); 只装组件请用 --steps
  --phase env|k8s|addon 仅运行指定阶段(可逗号分隔)
  --only HOST           仅处理指定节点(可多次; 支持 hostname 或 group 名)
  --profile <版本>      指定要部署的 kubespray 版本(版本面变量以该版本档案为准, 不写回 cluster.conf)
                        例: --profile v2.32.0; none = 不用档案(全部按 cluster.conf)
                        **不指定 = 部署最新版本**(max(仓库树, 有档案的版本目录); 本地临时版本须显式选)
                        见 docs/kubespray-versioning/
  --release <版本>      使用已物化的版本树(<CUBESTACK_RELEASE_ROOT>/<版本>/offline-files);
                        版本变量以目录内 release.env 为准; 也可直接挂载版本树的 offline-files/
                        例: --release 2.1.0; 等价于 cluster.conf 的 CUBESTACK_RELEASE="2.1.0"
  --verify-offline[=auto|quick|full|off]
                        离线文件完整性校验强度(默认 quick: 结构/覆盖率, 不做整树深度;
                        auto = 全量部署首次 full+校验戳; full = 强制深度)。
                        失败会在任何模块执行前停止。
  --no-verify-offline   跳过离线文件完整性校验(逃生口; 会打印醒目提示)
  --fresh, --refresh    默认流程 + **先清断点状态**(REPEAT:0 的模块强制重跑); 在已有集群上重装基座时
                        这是唯一授权 kubeadm reset 的开关(见"三种使用方式"②)
  --upgrade-operator    只升级 operator/平台组件(不碰 k8s/Ceph/节点); 与 --fresh 互斥
  --upgrade-dry-run     交给版本树 release 做只读预检(不备份/不升级/不改集群)
  --check-upgrade       委托版本树 deploy.sh --check-upgrade 只读检查当前/目标版本
                        (installer 不解析 CSC/release.yaml/组件版本; JSON/退出码透传):
                        当前版本来自集群 CSC releaseRef, 目标版本来自目标树 release.yaml/env。
                        与 --fresh/--with-k8s/--with-scale/--phase/--only/--enable/--skip/
                        --steps/--list/--list-steps 互斥; 允许与 --release/--to-release 组合;
                        也不能与 --upgrade-operator/--upgrade-dry-run 同时使用, 且不接受
                        --backup-dir/--allow-db-major-upgrade/
                        --accept-storage-change/--accept-config-drift/--destroy-platform-data
  --check-upgrade-json  同 --check-upgrade, 输出机器可读 JSON(隐含检查模式)
  --check-upgrade-output <file>  把 JSON 结果写入文件(隐含检查模式)
  --to-release <ver>    目标版本(默认取版本树 release.env 的 RELEASE_VERSION)
  --accept-version-cross    显式接受跨 1 个 minor line 的升级(如 2.1 → 2.2);
                        跨多个 minor line 或 major(2.x → 3.x)默认拒绝, 必须逐级/独立 runbook
  版本跨度策略: 同 line(snapshot/patch)直接升级; 2.1 → 2.2 需 --accept-version-cross;
                2.1 → 2.3 必须逐级(先 2.2, 再 2.3); 2.x → 3.x 需独立迁移 runbook
  --backup-dir <dir>    升级备份目录(默认 /var/lib/cubestack/upgrade-backup/<ts>)
  --allow-db-major-upgrade  显式允许数据库 major 变化(由 release 判定; 仍需独立 runbook)
  --accept-storage-change   显式接受存储变更(默认拒绝)
  --accept-config-drift     显式接受配置漂移(默认拒绝)
  --destroy-platform-data   允许 --fresh/清理路径删除平台数据 PVC(危险)
  --yes, -y             免交互: 所有 [Y/n] 确认自动回答 Y(无人值守/CI 必须显式给);
                        不会授权在已有集群上重装基座 —— 交互 [Y/n] 同样不会，必须 --fresh
  --list                仅打印集群规划(只读)
  --list-steps          列出全部模块/组件(含开关变量=当前值、别名、伪代码占位标记;
                        加 --verbose 看完整 DESC/文件/依赖)
  --help, -h            显示本帮助

示例:
  sudo ./deploy-cluster.sh                          # 默认 = --with-cubestack(全量部署)
  sudo ./deploy-cluster.sh --with-k8s              # 仅部署 kubespray 基座(k8s+metallb+local-path+registry)
  sudo ./deploy-cluster.sh --skip metax_gpu --fresh   # 覆盖安装但排除沐曦 GPU operator(--fresh 清状态)
  sudo ./deploy-cluster.sh --enable ceph            # 启用 Ceph 并立即部署(同时写 CEPH_MODE=internal)
  sudo ./deploy-cluster.sh --enable metax_gpu,nvidia_gpu   # 本次启用两台 GPU
  sudo ./deploy-cluster.sh --enable metax_gpu --list  # 只读预览计划(不写配置、不部署)
  sudo ./deploy-cluster.sh --steps ceph_single      # 等价 --steps ceph(按 CEPH_TOPOLOGY 自动分发单/多节点)
  sudo ./deploy-cluster.sh --steps ceph            # 单独装/重跑 Ceph(不动基座; 接入自动处理)
  sudo ./deploy-cluster.sh --steps cephfs_mount    # 把 CephFS models 挂到每台节点 /mnt/cephfs/models
  sudo ./deploy-cluster.sh --steps ceph --fresh     # 同上, 且清断点状态(REPEAT:0 模块重跑用)
  sudo ./deploy-cluster.sh --release 2.1.0          # 使用 2.1.0 版本树(<root>/2.1.0/offline-files)
  sudo ./deploy-cluster.sh --check-upgrade --release 2.1.0   # 只读检查是否有新 snapshot/daily
  sudo ./deploy-cluster.sh --check-upgrade-json     # 只读检查并输出机器 JSON
  sudo ./deploy-cluster.sh --steps platform_modules # 单独调用版本树私有平台安装器(modules/deploy.sh)
  sudo ./deploy-cluster.sh --skip platform_modules  # 全量但跳过私有平台层(operator/dev-lab 等)
  sudo ./deploy-cluster.sh --steps verify_ceph      # 只验证 Ceph(operator/CSI + ceph -s + RBD 块 I/O)
  sudo ./deploy-cluster.sh --with-scale             # 扩容: 仅 k8s_scale(先登录 master 核对集群→diff 新节点→只动新节点)
  sudo ./deploy-cluster.sh --with-scale --only worker02   # 扩容指定节点(--only 也先经集群核对)
  sudo ./deploy-cluster.sh --only worker02 --with-scale
  sudo ./deploy-cluster.sh --steps verify           # 只跑全部验证模块(端到端验证, 不拉基座)
  sudo ./deploy-cluster.sh --steps verify_metallb   # 只验证某个组件(验后自动清理)
  sudo ./deploy-cluster.sh --steps ceph_backup      # Ceph 备份(CR+secret+mon store → master 根盘)
  sudo CEPH_BACKUP_ACTION=restore ./deploy-cluster.sh --steps ceph_backup  # Ceph 恢复(认领旧 OSD 数据)
  sudo ./deploy-cluster.sh --steps multus              # 单个组件(精确模式; 见上方"单独安装某个组件"清单)
  sudo ./deploy-cluster.sh --list-steps                # 查看全部模块(分组紧凑)
  sudo ./deploy-cluster.sh --list-steps --verbose      # 完整 DESC / 文件 / 依赖

★ 提示: sudo ./deployments/scripts/deploy-cluster.sh --list-steps
        模块全清单(启用状态/依赖/序号/执行阶段) —— 选模块、看开关、排依赖, 都从这条命令开始

  ⚠ 本页只列本 installer 内置的模块。版本树(--release)附带的模块要装好版本树后才能读到,
    它们不会出现在 --help 里, 请用 --list-steps 查看完整清单。
EOF
    exit 0
}

# ---------------- 参数解析 ----------------
FRESH=0; LIST=0; LIST_STEPS=0; LIST_VERBOSE=0; ASSUME_YES=0
STEPS_ARG=""; SKIP_ARG=""; ENABLE_ARG=""; PHASE_ARG=""; ENABLE_PERSIST_ARG=""
SCALE_ONLY=0
WITH_K8S=0
ONLY_HOSTS=""
RELEASE_ARG=""
VERIFY_OFFLINE_ARG=""
NO_VERIFY_OFFLINE=0
# --upgrade-operator: 平台升级模式(只升级 operator/平台组件, 不碰 k8s/Ceph/节点)
UPGRADE_OPERATOR=0; UPGRADE_DRY_RUN=0
UPGRADE_TO_RELEASE=""; UPGRADE_BACKUP_DIR=""
UPGRADE_ALLOW_DB_MAJOR=0; UPGRADE_ACCEPT_STORAGE_CHANGE=0; UPGRADE_ACCEPT_CONFIG_DRIFT=0
UPGRADE_ACCEPT_VERSION_CROSS=0
DESTROY_PLATFORM_DATA=0
# --check-upgrade: 只读版本检查(不备份/不预检/不 helm/不写集群; 见 load_config 之后的检查段)
CHECK_UPGRADE=0; CHECK_UPGRADE_JSON=0; CHECK_UPGRADE_OUTPUT=""
while [ $# -gt 0 ]; do
    case "$1" in
        --fresh|--refresh) FRESH=1; shift ;;
        # --upgrade-operator 系列: 平台升级专用(见 load_config 之后的升级门禁段)
        # --dry-run 只做只读预检并打印计划, 不做任何修改
        --upgrade-operator)   UPGRADE_OPERATOR=1; shift ;;
        --upgrade-dry-run)    UPGRADE_OPERATOR=1; UPGRADE_DRY_RUN=1; shift ;;
        # --check-upgrade 系列: 只读版本检查(与部署/计划选择互斥; 门禁在 load_config 之后)
        --check-upgrade)      CHECK_UPGRADE=1; shift ;;
        --check-upgrade-json) CHECK_UPGRADE=1; CHECK_UPGRADE_JSON=1; shift ;;
        --check-upgrade-output)
            CHECK_UPGRADE=1
            CHECK_UPGRADE_OUTPUT="${2:?--check-upgrade-output 需要文件路径}"
            shift 2 ;;
        --to-release)         UPGRADE_TO_RELEASE="${2:?--to-release 需要版本号}"; shift 2 ;;
        --accept-version-cross) UPGRADE_ACCEPT_VERSION_CROSS=1; shift ;;
        --backup-dir)         UPGRADE_BACKUP_DIR="${2:?--backup-dir 需要目录}"; shift 2 ;;
        --allow-db-major-upgrade) UPGRADE_ALLOW_DB_MAJOR=1; shift ;;
        --accept-storage-change)  UPGRADE_ACCEPT_STORAGE_CHANGE=1; shift ;;
        --accept-config-drift)    UPGRADE_ACCEPT_CONFIG_DRIFT=1; shift ;;
        --destroy-platform-data)  DESTROY_PLATFORM_DATA=1; shift ;;
        # --yes = 免交互确认: 导出 CUBESTACK_ASSUME_YES=1 让所有 [Y/n] 确认自动 Y
        #   不含"在已有集群上重装基座": 那条路必须显式 --fresh(issue #205)。
        #   不给 --yes 时: 交互终端逐个询问 [Y/n]; 非交互环境 reset 类确认**拒绝执行**(避免无人值守误清集群)。
        --yes|-y) ASSUME_YES=1; shift ;;
        --list)     LIST=1; shift ;;
        --list-steps) LIST_STEPS=1; shift ;;
        # --verbose 仅配合 --list-steps/--list: 显示完整 DESC/文件/依赖(默认紧凑)
        --verbose|-v) LIST_VERBOSE=1; shift ;;
        # --with-k8s: 仅 kubespray 基座(k8s + metallb/local-path/registry), 不含任何 operator。
        #   排除名单在 load_config/discover_modules 之后按**自动派生**生成(见下方 WITH_K8S 段):
        #   硬编码列表曾漏掉后加的组件(如 nvidia_gpu), --with-k8s --enable nvidia_gpu 会把
        #   operator 一起部署, 越过"仅基座"边界(PR#223 CodeRabbit)。
        --with-k8s) ENABLE_ARG="${ENABLE_ARG},k8s"; WITH_K8S=1; shift ;;
        # --with-scale: 仅扩容模块(k8s_scale), 不连带 operator/外层重复模块 —— 见下方 SCALE_ONLY 过滤
        --with-scale) ENABLE_ARG="${ENABLE_ARG},scale"; SCALE_ONLY=1; shift ;;
        # --with-cubestack = 基座 + cluster.conf 中 XXX_ENABLED=true 的 operator(以 cluster.conf 为主, 不强制启用)
        --with-cubestack) ENABLE_ARG="${ENABLE_ARG},k8s"; shift ;;
        --steps)    STEPS_ARG="${2:?--steps 需要模块列表, 逗号分隔}"; shift 2 ;;
        --skip)     SKIP_ARG="${2:?--skip 需要模块列表, 逗号分隔}"; shift 2 ;;
        # --enable = 启用并立即部署(同时写 cluster.conf); --list 时只读预览
        --enable)   ENABLE_PERSIST_ARG="${ENABLE_PERSIST_ARG},${2:?--enable 需要模块列表, 逗号分隔}"; shift 2 ;;
        --phase)    PHASE_ARG="${2:?--phase 需要阶段名 env|k8s|addon}"; shift 2 ;;
        --only)     ONLY_HOSTS="${ONLY_HOSTS},${2:?--only 需要节点名}"; shift 2 ;;
        # --profile = 本次使用该版本套装档案(版本面变量以档案为准; 不写回 cluster.conf)。
        #   须在 load_config 之前 export —— load_config 读的是环境变量
        #   (none = 禁用档案, 全部按 cluster.conf)
        --profile)  PROFILE_ARG="${2:?--profile 需要版本名(如 v2.32.0; none=禁用档案)}"; shift 2 ;;
        # --release = 本次使用已物化的版本树(<CUBESTACK_RELEASE_ROOT>/<版本>/offline-files);
        #   须在 load_config 之前 export(load_config 读的是环境变量)
        --release)  RELEASE_ARG="${2:?--release 需要版本号(如 2.1.0)}"; shift 2 ;;
        # 离线文件完整性门禁: 默认 auto(首次 full, 之后走校验戳); 可强制 quick/full/off。
        --verify-offline) VERIFY_OFFLINE_ARG="auto"; shift ;;
        --verify-offline=) err "--verify-offline 需要取值(auto|quick|full|off)"; exit 1 ;;
        --verify-offline=*) VERIFY_OFFLINE_ARG="${1#*=}"; shift ;;
        --no-verify-offline) NO_VERIFY_OFFLINE=1; shift ;;
        --help|-h)  usage ;;
        *)          err "未知参数: $1(用 --help 查看)"; exit 1 ;;
    esac
done
ONLY_HOSTS="${ONLY_HOSTS#,}"
# --list/--list-steps 是只读展示: 从这里开始抑制 vlog [DEBUG] 噪音(含 --profile/--only 的调试行)
if [ "${LIST_STEPS}" = "1" ] || [ "${LIST}" = "1" ]; then
    LOG_VERBOSE=0
fi
# --profile: 在 load_config 之前 export(load_config 以环境变量优先读 KUBESPRAY_PROFILE)
if [ -n "${PROFILE_ARG:-}" ]; then
    export KUBESPRAY_PROFILE="${PROFILE_ARG}"
    vlog "  --profile ${PROFILE_ARG} → KUBESPRAY_PROFILE(本机 cluster.conf 不变)"
fi
# --release: 非检查模式在 load_config 之前 export(load_config 以环境变量优先读 CUBESTACK_RELEASE)。
# 检查模式只加载配置, **不做 release 激活**(CUBESTACK_RELEASE_SKIP_ACTIVATION=1):
# 目标树在 load_config 之后解析, CLI --release 优先于 cluster.conf。否则 cluster.conf 里
# 已删除的旧 release 会在 load_config 中触发严格校验 exit 1, 挡住 --check-upgrade(-json)。
if [ "${CHECK_UPGRADE}" = "1" ]; then
    export CUBESTACK_RELEASE_AUTO=false
    export CUBESTACK_RELEASE_SKIP_ACTIVATION=1
elif [ -n "${RELEASE_ARG:-}" ]; then
    export CUBESTACK_RELEASE="${RELEASE_ARG}"
    vlog "  --release ${RELEASE_ARG} → CUBESTACK_RELEASE(本机 cluster.conf 不变)"
fi
# 展开 --only 中的 group 名: NODE_GROUP_<name> 定义在 cluster.conf 中
if [ -n "${ONLY_HOSTS}" ]; then
    _resolved=""
    for _token in ${ONLY_HOSTS//,/ }; do
        _group_var="NODE_GROUP_${_token}"
        if [ -n "${!_group_var:-}" ]; then
            _resolved="${_resolved},${!_group_var}"
            vlog "  --only ${_token} → 展开为: ${!_group_var}"
        else
            _resolved="${_resolved},${_token}"
        fi
    done
    ONLY_HOSTS="${_resolved#,}"
    unset _resolved _token _group_var
fi
export ONLY_HOSTS

# ---------------- 配置加载 + 模块解析 ----------------
# --check-upgrade-json 的 stdout 必须是纯 JSON: 检查模式下把配置加载的诊断输出改走 stderr。
if [ "${CHECK_UPGRADE}" = "1" ]; then
    load_config 1>&2
    unset CUBESTACK_RELEASE_SKIP_ACTIVATION
    # 检查目标树在配置加载后解析: CLI --release 优先, 其次 cluster.conf/环境变量。
    # 不激活 release(不 source release.env); 树缺失/不完整交给下方检查契约返回 rc2。
    _CHECK_OFFLINE_ROOT=""
    _cu_release="${RELEASE_ARG:-${CUBESTACK_RELEASE:-}}"
    unset CUBESTACK_RELEASE
    if [ -n "${_cu_release}" ]; then
        _CHECK_OFFLINE_ROOT="${CUBESTACK_RELEASE_ROOT:-${REPO_ROOT}/offline-releases}/${_cu_release}/offline-files"
        export OFFLINE_FILES_ROOT="${_CHECK_OFFLINE_ROOT}"
        vlog "  检查目标 release=${_cu_release} → OFFLINE_FILES_ROOT=${OFFLINE_FILES_ROOT}(检查模式, 不做 release-mode 校验)"
    fi
    unset _cu_release
else
    load_config
fi
# 版本树里的私有模块只在 load_config 之后才知道位置。首次 discover_modules 发生在参数
# 解析之前, 那时额外目录还不存在, 所以这里重新合并 + 重新发现。公共版本没有额外目录,
# 这次调用是空操作。
# --check-upgrade 只读检查不需要版本树模块(deploy.sh/模块目录), 跳过合并 —— 否则一个
# 只带 modules/upgrade-contract 的目标树会在检查前被模块框架判成"非法模块目录"。
if [ -n "${CUBESTACK_EXTRA_MODULES_DIRS:-}" ] && [ "${CHECK_UPGRADE}" != "1" ]; then
    cs_merge_modules_dirs
    discover_modules || exit 1
fi

# ---------------- 只读升级检查(--check-upgrade) ----------------
# 必须在任何预检/备份/离线门禁/模块循环之前完成并退出: 只读、不加锁、不需要 root、
# 不要求版本树 modules/deploy.sh(公开 installer 也可检查目标树是否可升级)。
# 当前版本只从集群读取(CSC releaseRef -> ConfigMap), 不读旧 offline-files ——
# 旧版本树可能已删除; 目标版本来自本次挂载/--release 选中的版本树。
# 升级/检查模式共用的计划门禁: 拒绝与只读/升级冲突的部署选择(消息带模式名)。
_upgrade_reject_common_plan_flags() {  # <mode-label>; 冲突时置 _up_err=1
    local _label="$1"
    [ "${FRESH}" = "1" ] && { err "${_label} 与 --fresh 互斥: --fresh 是破坏性覆盖安装"; _up_err=1; }
    [ "${WITH_K8S}" = "1" ] && { err "${_label} 不支持 --with-k8s"; _up_err=1; }
    [ "${SCALE_ONLY}" = "1" ] && { err "${_label} 不支持 --with-scale"; _up_err=1; }
    [ -n "${PHASE_ARG}" ] && { err "${_label} 不接受 --phase"; _up_err=1; }
    [ -n "${ONLY_HOSTS}" ] && { err "${_label} 不接受 --only"; _up_err=1; }
    [ -n "${ENABLE_PERSIST_ARG}" ] && { err "${_label} 不接受 --enable"; _up_err=1; }
    [ -n "${SKIP_ARG}" ] && { err "${_label} 不接受 --skip"; _up_err=1; }
    return 0
}
if [ "${CHECK_UPGRADE}" = "1" ]; then
    _up_err=0
    _upgrade_reject_common_plan_flags "--check-upgrade"
    [ -n "${STEPS_ARG}" ] && { err "--check-upgrade 不接受 --steps"; _up_err=1; }
    [ "${LIST_STEPS}" = "1" ] && { err "--check-upgrade 不接受 --list-steps"; _up_err=1; }
    [ "${LIST}" = "1" ] && { err "--check-upgrade 不接受 --list"; _up_err=1; }
    [ "${UPGRADE_OPERATOR}" = "1" ] && { err "--check-upgrade 与 --upgrade-operator/--upgrade-dry-run 互斥"; _up_err=1; }
    # 当前版本只从集群读取; 其余升级专用开关在检查模式下无意义,
    # 明确拒绝而不是静默忽略(避免用户误以为检查会按这些开关判定)。
    [ -n "${UPGRADE_BACKUP_DIR}" ] && { err "--check-upgrade 不接受 --backup-dir"; _up_err=1; }
    [ "${UPGRADE_ACCEPT_VERSION_CROSS}" = "1" ] && { err "--check-upgrade 不接受 --accept-version-cross(检查只报告跨度)"; _up_err=1; }
    [ "${UPGRADE_ALLOW_DB_MAJOR}" = "1" ] && { err "--check-upgrade 不接受 --allow-db-major-upgrade(检查只报告 DB major)"; _up_err=1; }
    [ "${UPGRADE_ACCEPT_STORAGE_CHANGE}" = "1" ] && { err "--check-upgrade 不接受 --accept-storage-change(存储由预检负责)"; _up_err=1; }
    [ "${UPGRADE_ACCEPT_CONFIG_DRIFT}" = "1" ] && { err "--check-upgrade 不接受 --accept-config-drift"; _up_err=1; }
    [ "${DESTROY_PLATFORM_DATA}" = "1" ] && { err "--check-upgrade 不接受 --destroy-platform-data(检查模式只读)"; _up_err=1; }
    [ "${_up_err}" = "1" ] && exit 1
    unset _up_err

    # 版本树解析: 检查本身由 release 实现(modules/tools/k8s/upgrade-check.sh),
    # installer 不再解析 CSC/release.yaml/组件版本, 只透传参数与退出码。
    # 显式 --release 时优先目标树自己的 modules/; 否则用已发现的版本树模块目录。
    _cu_offline="${_CHECK_OFFLINE_ROOT:-${OFFLINE_FILES_ROOT:-}}"
    _cu_modules="$(platform_release_modules_dir "${_CHECK_OFFLINE_ROOT}" 2>/dev/null || true)"
    if [ -z "${_cu_modules}" ] || [ ! -f "${_cu_modules}/deploy.sh" ]; then
        err "--check-upgrade 需要完整版本树: ${_cu_modules:-<未找到>}/deploy.sh 不存在"
        err "  请用 --release <版本> 或挂载版本树(offline-files/ + modules/)后重试"
        exit 2
    fi

    _cu_args=( --check-upgrade )
    [ -n "${_cu_offline}" ] && _cu_args+=( --offline-root "${_cu_offline}" )
    [ -n "${CUBESTACK_OPERATOR_NAMESPACE:-}" ] && _cu_args+=( --namespace "${CUBESTACK_OPERATOR_NAMESPACE}" )
    [ -n "${UPGRADE_TO_RELEASE}" ] && _cu_args+=( --to-release "${UPGRADE_TO_RELEASE}" )
    [ "${CHECK_UPGRADE_JSON}" = "1" ] && _cu_args+=( --check-upgrade-json )
    [ -n "${CHECK_UPGRADE_OUTPUT}" ] && _cu_args+=( --check-upgrade-output "${CHECK_UPGRADE_OUTPUT}" )
    # 只读检查: stdout 必须只有 release 的输出(JSON 模式下尤其重要); 不写状态/不取锁。
    # LOG_FILE 不传给 release(其 deploy.sh 会截断日志)。
    (
        cd "${_cu_modules}" || exit 1
        unset LOG_FILE
        export CUBESTACK_PLATFORM_MODULES_DIR="${_cu_modules}"
        bash "${_cu_modules}/deploy.sh" "${_cu_args[@]}"
    ) || exit $?
    exit 0
fi

# ---------------- 平台升级模式(--upgrade-operator) ----------------
# installer 只做通用编排: 参数/计划门禁、版本树解析、upgrade 契约 v2 校验、
# 导出 CUBESTACK_UPGRADE_* 环境变量, 然后由 platform_modules 适配层调用版本树
# deploy.sh --upgrade。预检/备份/检查全部由 release 实现, installer 不再调用自己的
# preflight/backup/check 工具。
if [ "${UPGRADE_OPERATOR}" = "1" ]; then
    _up_err=0
    _upgrade_reject_common_plan_flags "--upgrade-operator"
    if [ -n "${STEPS_ARG}" ] && [ "${STEPS_ARG}" != "platform_modules" ]; then
        err "--upgrade-operator 只允许 --steps platform_modules(当前: ${STEPS_ARG})"; _up_err=1
    fi
    [ "${_up_err}" = "1" ] && exit 1
    unset _up_err

    STEPS_ARG="platform_modules"; ENABLE_ARG=""
    _up_modules="$(platform_release_modules_dir)" || {
        err "--upgrade-operator 需要完整版本树: modules/deploy.sh 不存在"
        err "  请用 --release <版本> 或挂载版本树(offline-files/ + modules/)后重试"
        exit 2
    }
    export CUBESTACK_PLATFORM_MODULES_DIR="${_up_modules}"
    # upgrade 契约握手: 目标版本树必须声明 version=2(预检/备份/检查/升级均已下沉到 release)。
    _up_contract="${_up_modules}/upgrade-contract"
    if [ ! -f "${_up_contract}" ] || ! grep -qx 'version=2' "${_up_contract}" 2>/dev/null; then
        err "--upgrade-operator 需要目标版本树实现 upgrade 契约 v2: ${_up_contract}"
        err "  文件缺失或不含 version=2 行; 该版本树不能作为升级目标"
        exit 2
    fi

    export CUBESTACK_MODULE_ACTION=upgrade
    # 当前版本只从集群读取(不再接受 --from-release); 清掉可能从环境继承的旧值。
    unset CUBESTACK_UPGRADE_FROM_VERSION
    if [ -z "${UPGRADE_TO_RELEASE}" ]; then
        UPGRADE_TO_RELEASE="$(sed -nE 's/^RELEASE_VERSION=["'\'']?([^"'\'']+)["'\'']?$/\1/p' "${OFFLINE_FILES_ROOT}/release.env" 2>/dev/null | head -1 || true)"
    fi
    if [ -z "${UPGRADE_TO_RELEASE}" ]; then
        err "--upgrade-operator 需要 --to-release 或版本树 release.env 的 RELEASE_VERSION"
        exit 2
    fi
    export CUBESTACK_UPGRADE_TO_VERSION="${UPGRADE_TO_RELEASE}"
    export CUBESTACK_UPGRADE_BACKUP_DIR="${UPGRADE_BACKUP_DIR:-/var/lib/cubestack/upgrade-backup/$(date +%Y%m%d-%H%M%S)}"
    export CUBESTACK_UPGRADE_ALLOW_DB_MAJOR="$([ "${UPGRADE_ALLOW_DB_MAJOR}" = "1" ] && echo true || echo false)"
    export CUBESTACK_UPGRADE_ALLOW_STORAGE_CHANGE="$([ "${UPGRADE_ACCEPT_STORAGE_CHANGE}" = "1" ] && echo true || echo false)"
    export CUBESTACK_UPGRADE_ACCEPT_CONFIG_DRIFT="$([ "${UPGRADE_ACCEPT_CONFIG_DRIFT}" = "1" ] && echo true || echo false)"
    export CUBESTACK_UPGRADE_ACCEPT_VERSION_CROSS="$([ "${UPGRADE_ACCEPT_VERSION_CROSS}" = "1" ] && echo true || echo false)"
    # 不再强制 CUBESTACK_PLATFORM_STEPS: release 默认 plan 已含
    # upgrade_preflight → upgrade_backup → operator 模块; 只有调用方显式设置时才透传 --steps。
    # 组件存储类等 Phase 2 变量属于 release 组件知识, installer 不再导出(契约不变量 7)。
    say "升级模式: <自动识别> → ${UPGRADE_TO_RELEASE}; 备份目录 ${CUBESTACK_UPGRADE_BACKUP_DIR}"
    say "  版本跨度: 同 line 直接升级; 2.1→2.2 需 --accept-version-cross; >1 minor 或 major 默认拒绝"
    say "  版本树: ${_up_modules}(installer 只编排; 预检/备份/检查由 release 执行)"
fi

# ---------------- 升级 dry-run: 直接交给版本树 release(只读预检) ----------------
# 不做 installer 预检/备份/集群接入门禁; 版本树 deploy.sh 自己做 root/集群访问检查,
# 退出码(0/2/3/4/5)原样透传。--list/--list-steps 仍走只读计划展示。
if [ "${UPGRADE_OPERATOR}" = "1" ] && [ "${UPGRADE_DRY_RUN}" = "1" ] \
   && [ "${LIST:-0}" != "1" ] && [ "${LIST_STEPS:-0}" != "1" ]; then
    # 版本树已在 --upgrade-operator 分支解析并导出; 这里只兜底(理论上不会走到)。
    _up_dir="${CUBESTACK_PLATFORM_MODULES_DIR:-$(platform_release_modules_dir 2>/dev/null || true)}"
    _up_dir="$(platform_modules_dir_effective "${_up_dir}")"
    if [ -z "${_up_dir}" ] || [ ! -f "${_up_dir}/deploy.sh" ]; then
        err "--upgrade-dry-run 需要完整版本树: modules/deploy.sh 不存在"
        err "  请用 --release <版本> 或挂载版本树(offline-files/ + modules/)后重试"
        exit 2
    fi
    # 与正式升级/platform_modules 共用同一配置加载顺序和认证校验/契约检查:
    # 关闭 release 自动激活时 load_config 不会读 release.env, adapter 却会再次 source;
    # dry-run 先补上同一顺序, 避免两入口派生不同 URL/realm/issuer。必须在直调 release 之前。
    platform_auth_preflight "${_up_dir}" || exit 1
    # release 加载器会再次 source CLUSTER_CONF。传入原文件会把 URL/realm 等字面量
    # 覆盖回旧值, 而 issuer 仍保留 installer 预检结果, 造成同一次预检内部不一致;
    # 这里生成"原配置 + installer 已解析值"的生效快照传给 release。
    _up_eff_conf="$(mktemp "${TMPDIR:-/tmp}/cubestack-upgrade-dry-run.XXXXXX")" || {
        err "无法创建升级 dry-run 临时配置文件"; exit 1;
    }
    chmod 600 "${_up_eff_conf}" 2>/dev/null || true
    if ! platform_write_effective_config "${_up_eff_conf}"; then
        rm -f "${_up_eff_conf}"
        err "无法写入升级 dry-run 生效配置文件"
        exit 1
    fi
    trap 'rm -f "${_up_eff_conf}"' EXIT
    say "只读预检: 调用版本树 ${_up_dir}/deploy.sh --upgrade-dry-run(installer 不做预检/备份)"
    # 2.2 默认启用 kubespray cert-manager addon(Gateway TLS 依赖): 只读校验离线树三镜像/
    # kubespray 树版本(与正式升级前置同一工具), 缺失时在 release 预检前阻塞(rc=2)。
    if bool_is_true "${CERT_MANAGER_ENABLED:-true}"; then
        bash "${SCRIPT_DIR}/tools/k8s/ensure-cert-manager-addon.sh" --check \
            || { err "升级预检失败: cert-manager 离线镜像/配置检查未通过(修复后重试, 或显式 CERT_MANAGER_ENABLED=false)"; exit 2; }
    fi
    (
        cd "${_up_dir}" || exit 1
        # release deploy.sh 会截断 LOG_FILE; 不把 installer 的日志路径传下去。
        unset LOG_FILE
        export CUBESTACK_PLATFORM_MODULES_DIR="${_up_dir}"
        export CLUSTER_CONF="${_up_eff_conf}"
        export CLUSTER_DEFAULTS_CONF
        export CUBESTACK_OFFLINE_ROOT="${CUBESTACK_OFFLINE_ROOT:-${OFFLINE_FILES_ROOT}}"
        export OFFLINE_FILES_ROOT
        [ -n "${SSH_KEY_DIR:-}" ] && export SSH_KEY_DIR
        [ -n "${SSH_KEY_NAME:-}" ] && export SSH_KEY_NAME
        [ -n "${CUBESTACK_SSH_KEY_DIR:-}" ] && export CUBESTACK_SSH_KEY_DIR
        [ -n "${CUBESTACK_SSH_KEY_NAME:-}" ] && export CUBESTACK_SSH_KEY_NAME
        bash "${_up_dir}/deploy.sh" --upgrade-dry-run
    ) || exit $?
    ok "预检通过(--upgrade-dry-run): 未做任何修改"
    exit 0
fi

# --with-k8s = 仅基座: 排除**全部 addon 阶段 operator**(自动派生, 新增 operator 无需改列表,
# 也不会再漏掉后加组件)。env/k8s 阶段的开关模块(kube_vip 等基座、HARBOR_ENABLED 等环境准备)
# 保持原行为 —— README 记载 "--with-k8s 配合 HARBOR_ENABLED=true 直接部署 Harbor"。
if [ "${WITH_K8S}" = "1" ]; then
    _with_k8s_skip=""
    for _i in "${!MODULE_KEY[@]}"; do
        [ -n "${MODULE_TOGGLE[$_i]:-}" ] || continue
        case " ${BASE_MODULES[*]} " in *" ${MODULE_KEY[$_i]} "*) continue ;; esac
        case "${MODULE_PHASE[$_i]:-}" in
            addon) _with_k8s_skip="${_with_k8s_skip}${MODULE_KEY[$_i]}," ;;
        esac
    done
    # 自包含平台安装器适配层不是 operator(无 TOGGLE), 但 --with-k8s 必须跳过它 ——
    # 否则会调用私有 deploy.sh 部署 operator/平台组件, 越过"仅基座"边界。
    if module_index platform_modules >/dev/null 2>&1; then
        _with_k8s_skip="${_with_k8s_skip}platform_modules,"
    fi
    [ -n "${_with_k8s_skip}" ] && SKIP_ARG="${SKIP_ARG},${_with_k8s_skip%,}"
    unset _with_k8s_skip _i
fi

# ---------------- 离线文件完整性门禁(2026-10-28) ----------------
# 默认 quick: 结构/覆盖率校验(不算 sha256/镜像层); 需要强校验设 auto 或 full
# (auto = release/sealed 首次 full, 之后走校验戳; 未 seal 开发树自动降级 quick)。
# 跳过: 只读列表 / 纯 verify_* 步骤(--enable 现在会真正部署, 不再跳过门禁)。
_verify_skip=0
if [ "${LIST_STEPS}" = "1" ] || [ "${LIST}" = "1" ]; then
    _verify_skip=1
fi
# 仅 --enable 查询类模块(verify_*/无 TOGGLE): 不会部署 → 无需跑离线门禁(与后面的提前退出同口径)。
if [ -n "${ENABLE_PERSIST_ARG}" ] && [ -z "${STEPS_ARG}" ] && [ -z "${ENABLE_ARG}" ] \
   && [ -z "${SKIP_ARG}" ] && [ -z "${PHASE_ARG}" ] && [ -z "${ONLY_HOSTS}" ]; then
    _enable_any_deploy=0
    for _es in ${ENABLE_PERSIST_ARG//,/ }; do
        [ -z "${_es}" ] && continue
        _ei="$(module_index "$(normalize_key "${_es}")" 2>/dev/null || true)"
        { [ -n "${_ei}" ] && [ "${_ei}" -ge 0 ]; } 2>/dev/null || continue
        [ -n "${MODULE_TOGGLE[$_ei]:-}" ] && { _enable_any_deploy=1; break; }
    done
    [ "${_enable_any_deploy}" = "0" ] && _verify_skip=1
    unset _enable_any_deploy _es _ei
fi
if [ -n "${STEPS_ARG}" ]; then
    _all_verify=1
    for _s in ${STEPS_ARG//,/ }; do
        [ -z "${_s}" ] && continue
        case "${_s}" in verify_*) ;; *) _all_verify=0 ;; esac
    done
    [ "${_all_verify}" = "1" ] && _verify_skip=1
fi
if [ "${_verify_skip}" = "0" ]; then
    _eff_mode="$(offline_verify_effective_mode "${OFFLINE_VERIFY_MODE:-auto}" "${STEPS_ARG}" "${NO_VERIFY_OFFLINE}" "${VERIFY_OFFLINE_ARG}")" || {
        err "--verify-offline 取值非法: ${VERIFY_OFFLINE_ARG}(可用 auto|quick|full|off)"; exit 1; }
    OFFLINE_VERIFY_MODE="${_eff_mode%%$'\n'*}"
    case "${_eff_mode}" in
        *$'\n'downgraded)
            warn "部分部署(--steps): 离线完整性门禁使用 quick(结构/覆盖率); 需要全树深度校验请加 --verify-offline full" ;;
    esac
    unset _eff_mode
    if ! verify_offline_gate; then
        err "离线文件完整性校验未通过, 已停止部署(逃生口: --no-verify-offline)"
        exit 1
    fi
fi
unset _verify_skip _all_verify _s 2>/dev/null || true

# 离线文件就绪检查(缺失 → 醒目提示, 不阻断; 部署前请先准备, 版本树由外部打包流程提供)
# 只读列表/计划不检查(否则列表里会混入与展示无关的离线文件告警)
if [ "${LIST_STEPS}" != "1" ] && [ "${LIST}" != "1" ]; then
    check_offline_files
fi

# SSH 用户一致性点名(2026-10-15): NODES 逐行显式 ssh_user 与全局 SSH_USER(root|ubuntu 单一
# 旋钮)不一致时告警 —— 只在本统一入口打一次, 模块进程不再各自刷屏。
if [ "${LIST_STEPS}" != "1" ] && [ "${LIST}" != "1" ]; then
    warn_ssh_user_mismatch
fi

# --enable k1,k2 = 启用并**立即部署**这些组件, 同时把开关持久化到 cluster.conf。
# (2026-11-27 用户定案: 不再"只写配置不部署"; --list/--list-steps 为只读预览, 不写配置。)
# 无 TOGGLE 的模块(verify_*/ceph_backup 等)没有可持久化开关 → 只提示 --steps, 不触发部署。
_ENABLE_DEPLOY_KEYS=""
_enable_persist() {   # <key,...>
    local s nk idx tgl cur tgl_var tgl_val tgl_all
    for s in ${1//,/ }; do
        [ -z "${s}" ] && continue
        nk="$(normalize_key "${s}")"
        idx="$(module_index "${nk}")"
        [ "${idx}" -ge 0 ] || { err "未知模块: ${s}(可用 --list-steps 查看)"; exit 1; }
        tgl_all="${MODULE_TOGGLE[$idx]:-}"
        if [ -z "${tgl_all}" ]; then
            # 无 TOGGLE 的模块: DEFAULT:1(如 k8s_deploy 基座)恒随全量部署, 本就没有可写开关;
            #   其余(verify_*/运维模块)只能 --steps 立即执行, 无开关可持久化。
            if [ "${MODULE_DEFAULT[$idx]:-0}" = "1" ]; then
                ok "模块 ${nk} 已是默认启用(DEFAULT:1), 恒随全量部署, 无需写入配置"
            else
                warn "模块 ${nk} 无 cluster.conf 开关(TOGGLE 未定义, 如 verify 模块), 无法启用; 请用 --steps ${s} 直接执行"
            fi
            continue
        fi
        # 可部署组件: 加入本次计划(与 --steps 合并; 最终仍受 --skip/--phase 过滤)
        _ENABLE_DEPLOY_KEYS="${_ENABLE_DEPLOY_KEYS},${nk}"
        tgl="${tgl_all%% *}"   # TOGGLE 多变量(空格分隔=OR)时持久化第一个
        # TOGGLE 两种形态:
        #   布尔 `XXX_ENABLED`                → 写 XXX_ENABLED=true
        #   枚举 `CEPH_MODE=internal,external` → 写 CEPH_MODE=<第一个值>(如 --enable ceph → internal)
        tgl_var="${tgl%%=*}"
        tgl_val=""
        case "${tgl}" in
            *=*)
                tgl_val="${tgl#*=}"
                tgl_val="${tgl_val%%,*}"
                ;;
        esac
        cur="${!tgl_var:-false}"
        if [ -n "${tgl_val}" ]; then
            # 枚举: 已在列表内(如 external)视为已启用, 不覆盖用户选择
            case ",${tgl#*=}," in
                *",$(printf '%s' "${cur}" | tr -d '[:space:]' | tr '[:upper:]' '[:lower:]'),"*)
                    ok "${tgl_var}=${cur} 已启用(${CLUSTER_CONF})"; continue ;;
            esac
        else
            case "${cur,,}" in
                true|1|yes|on)
                    # 继承自总开关的 true 不算"已持久化": 显式落到 cluster.conf,
                    # 避免之后关掉总开关时把已 --enable 的子组件一起带关。
                    if ! cubestack_toggle_is_inherited "${tgl_var}"; then
                        ok "${tgl_var} 已是 true(${CLUSTER_CONF})"; continue
                    fi
                    ;;
            esac
            tgl_val="true"
        fi
        export "${tgl_var}=${tgl_val}"   # 同步到当前环境(同一次调用内再 --enable 同一模块幂等跳过)
        # 总开关/子开关联动(VM_SUPPORT_ENABLED → CNAO_ENABLED/NMSTATE_ENABLED):
        # 被显式启用的开关不再跟随总开关; 其余仍跟随的子开关同步到最新总开关值,
        # 保证 --enable vm_support 当次调度与重启后按 cluster.conf 加载的结果一致。
        cubestack_toggle_mark_explicit "${tgl_var}"
        cubestack_vm_reapply_inherited_toggles
        if [ "${_ENABLE_DRY_RUN:-0}" = "1" ]; then
            ok "预览(--list): ${nk} 将按 ${tgl_var}=${tgl_val} 部署(未写 cluster.conf)"
            continue
        fi
        if grep -qE "^${tgl_var}=" "${CLUSTER_CONF}" 2>/dev/null; then
            # 用 | 作 sed 分隔符(替换文本含 # 注释, 避开 # 分隔冲突)
            sed -i -E "s|^${tgl_var}=.*|${tgl_var}=${tgl_val}   # --enable ${nk} 持久化|" "${CLUSTER_CONF}"
        else
            printf '%s=%s   # --enable %s 持久化\n' "${tgl_var}" "${tgl_val}" "${nk}" >> "${CLUSTER_CONF}"
        fi
        ok "已写入 ${CLUSTER_CONF}: ${tgl_var}=${tgl_val}(${nk})"
        _ENABLE_PERSIST_WROTE=1
    done
}
if [ -n "${ENABLE_PERSIST_ARG}" ]; then
    _ENABLE_PERSIST_WROTE=0
    _ENABLE_DRY_RUN=0
    if [ "${LIST_STEPS}" = "1" ] || [ "${LIST}" = "1" ]; then
        _ENABLE_DRY_RUN=1   # 只读预览: 不写 cluster.conf、不部署
    fi
    _enable_persist "${ENABLE_PERSIST_ARG}"
    # 没有任何可部署组件, 且没有其它部署触发 → 说明只是查询类模块(verify 等), 直接退出不部署。
    if [ "${LIST_STEPS}" != "1" ] && [ "${LIST}" != "1" ] \
       && [ -z "${_ENABLE_DEPLOY_KEYS}" ] \
       && [ -z "${STEPS_ARG}" ] && [ -z "${ENABLE_ARG}" ] && [ -z "${SKIP_ARG}" ] \
       && [ -z "${PHASE_ARG}" ] && [ -z "${ONLY_HOSTS}" ]; then
        say "无可用启停的组件(见上方说明); 立即执行请用 --steps"
        exit 0
    fi
fi

# 默认模式(未指定任何部署方式): 等价于 sudo ./deploy-cluster.sh --with-cubestack
#   = 全量部署: 基座(k8s+metallb+local-path+registry)+ cluster.conf 中 XXX_ENABLED=true 的全部 operator。
#   vm_network(VM 桥/NAT 网络初始化)已移出默认执行序列 —— 局域网初始化改为在
#   tools/vm/create-vms.sh 创建虚拟机时自动执行, 主程序不再初始化宿主网络(不区分 VM/裸金属)。
#   零参数、或仅带 --skip/--phase/--fresh/--list* 时生效
#     (--list/--list-steps 展示默认全量计划); --steps/--with-*/--only/--help 明确指定时不触发。
#   --enable 是部署触发(--enable 组件 = 全量 + 该组件); 因此这里仍补 k8s 基座。
if [ -z "${STEPS_ARG}" ] && [ -z "${ENABLE_ARG}" ] && [ -z "${ONLY_HOSTS}" ]; then
    ENABLE_ARG="k8s"
    # 只读列表/计划不打印默认模式提示(避免混入 --list-steps 输出)
    if [ "${LIST_STEPS}" != "1" ] && [ "${LIST}" != "1" ]; then
        say "默认模式: 等价于 --with-cubestack — 基座 + cluster.conf 中启用的全部 operator"
    fi
fi

# --enable 的组件与 --with-*/基座一起进入本次计划
_RESOLVE_ENABLE_ARG="${ENABLE_ARG}${_ENABLE_DEPLOY_KEYS}"
if ! resolve_run_steps "${STEPS_ARG}" "${SKIP_ARG}" "${_RESOLVE_ENABLE_ARG}" "${PHASE_ARG}"; then
    exit 1
fi

# 升级模式: platform_modules 的 REQUIRES 闭包会把 k8s_deploy/k8s_registry 拉进 RUN_STEPS,
# 升级绝不能重装基座 —— 强制裁剪为只跑适配层。
if [ "${UPGRADE_OPERATOR}" = "1" ]; then
    RUN_STEPS=(platform_modules)
fi

# ★ 扩容专用模式(--with-scale): 只执行 k8s_scale 模块(内部自包含: 登录首 master 核对集群 →
#   自动 diff 新节点 → 仅对新节点环境准备/装包/NTP/registry → 重生成 inventory(new_node 组)
#   → cubestack-offline.sh scale)。
#   过滤掉外层默认模块(metallb/local_path/k8s_registry 等)与 operator —— 扩容不重跑已部署组件,
#   更不连带 metax_gpu/ceph 等 operator(历史事故: --with-scale 连带全部 TOGGLE=true 的
#   operator, 扩容变成"全量部署 + 扩容")。--steps 显式指定时以用户为准(不覆盖)。
if [ "${SCALE_ONLY}" = "1" ] && [ -z "${STEPS_ARG}" ]; then
    RUN_STEPS=(k8s_scale)
    say "扩容模式(--with-scale): 仅执行 k8s_scale(不连带 operator/已部署组件)"
fi

# --enable 与排除条件冲突可见化: --skip / --phase / --with-k8s / --with-scale 优先。
if [ -n "${_ENABLE_DEPLOY_KEYS}" ]; then
    for _ek in ${_ENABLE_DEPLOY_KEYS//,/ }; do
        [ -z "${_ek}" ] && continue
        case " ${RUN_STEPS[*]:-} " in
            *" ${_ek} "*) ;;
            *) warn "组件 ${_ek} 已启用, 但被 --skip/--phase/--with-k8s/--with-scale 排除 → 本次不部署" ;;
        esac
    done
    unset _ek
fi

# 让显式启用的模块真正生效: 为 RUN_STEPS 中带 TOGGLE 的模块导出 TOGGLE=true。
# 否则 --enable metax_gpu / --with-cubestack 只把模块加入执行列表, 模块内部 `[ "${TOGGLE}" = true ]`
# 自检读的是 cluster.conf 默认 false → 会跳过。导出后子进程模块脚本自检通过。
# ⚠ 只对**非默认启用**的模块导出。默认启用的模块其 TOGGLE 本来就已是 true, 导出是空操作;
#   而 DEFAULT: 1 + TOGGLE 的模块(kube_vip)恰恰**要靠开关为 false 才走清理分支** ——
#   无条件导出会把用户在 cluster.conf 里写的 false 冲成 true, 于是"关掉开关"永远清不掉残留。
#   显式 --enable <模块> 仍然有效: 那条路径会把开关**持久化写回 cluster.conf**(见上文 --enable 处理)。
for i in "${!MODULE_KEY[@]}"; do
    tgl="${MODULE_TOGGLE[$i]:-}"
    [ -n "${tgl}" ] || continue
    module_default_on "${i}" && continue
    tgl="${tgl%% *}"   # TOGGLE 多变量(空格分隔=OR)时取第一个
    # 枚举 TOGGLE(CEPH_MODE=internal,external)不在此自动开启: Ceph 是破坏性组件,
    # --steps ceph 在 CEPH_MODE=none 时必须显式 --enable/改配置, 不能静默触发磁盘清理。
    case "${tgl}" in *=*) continue ;; esac
    for k in "${RUN_STEPS[@]:-}"; do
        [ "${k}" = "${MODULE_KEY[$i]}" ] && { export "${tgl}=true"; break; }
    done
done

# ★ 并发锁: 防两个 deploy-cluster.sh 实例同时运行 —— 状态文件 .deploy.state 是 grep+mv
#   非原子写, 曾出现并发实例互相覆盖状态。--list/--list-steps 只读, 不加锁。
#   锁文件常驻(.deploy.state.lock, 空文件), 由 fd 关闭自动释放, 不删除(删除会引入竞态)。
if [ "${LIST_STEPS}" != "1" ] && [ "${LIST}" != "1" ]; then
    exec 9>"${STATE_FILE}.lock"
    if ! flock -n 9; then
        err "检测到已有部署进程在运行(锁: ${STATE_FILE}.lock)"
        err "  请等待其完成; 若确认无残留进程(ps aux | grep deploy-cluster), 可手工删除锁文件后重试"
        exit 1
    fi
fi

# ---------------- 输出(只读路径) ----------------
# ⚠ 必须在 --fresh 清状态**之前**: --list/--list-steps 是只读命令, 不能因为顺手带了 --fresh
#   就把断点状态清掉(否则"只看一眼计划"会毁掉断点续跑信息)。
if [ "${LIST_STEPS}" = "1" ]; then print_steps; exit 0; fi
if [ "${LIST}" = "1" ]; then print_plan; exit 0; fi

# Operator-managed auth 预检: 计划已确定, 在 --fresh 清状态 / need_root / SSH / 优雅卸载,
# 以及任何破坏性操作之前先 fail-fast; 目标 release 还必须声明 auth-contract v1。
# 直接执行 platform_modules 时适配层仍会再次校验。
case " ${RUN_STEPS[*]:-} " in
    *" platform_modules "*)
        platform_auth_preflight || exit 1
        ;;
esac

[ "${FRESH}" = "1" ] && { clear_state; say "已清除断点续跑状态(--fresh)" ; }
# --yes: 导出 CUBESTACK_ASSUME_YES=1 → lib-common 的 confirm_yes_no 全部自动 Y
#   (已有集群上的基座重装不在此列: 必须显式 --fresh, 见 base_redeploy_needs_fresh)
[ "${ASSUME_YES}" = "1" ] && { export CUBESTACK_ASSUME_YES=1; say "已开启免交互确认(--yes): 所有 [Y/n] 确认将自动继续"; }

need_root() { [ "$(id -u)" -eq 0 ] || { err "需要 root 权限,请执行: sudo $0"; exit 1; }; }
need_root

# 启动全量日志(提前到 SSH 就绪/预检之前 —— 免密配置的 key/密码提示也要进日志)
LOG_FILE="/tmp/cubestack-cluster-install.log"
rm -f "${LOG_FILE}" 2>/dev/null || true
export LOG_FILE
say "完整部署日志: ${LOG_FILE}"

# ★ SSH 免密提前就绪(2026-11-17 用户要求): 必须在**所有安装预检之前**完成 ——
#   典型问题: Ceph 预检的磁盘检测要 SSH 到节点, 但原来 k8s_passwordless 在模块循环里,
#   预检时还没有密钥, 只能回退节点密码并打印 "SSH 密钥不存在" 的误导性提示。
#   · 默认配置下优先复用已可用的 ~/.ssh/id_rsa; 否则生成/复用项目密钥并密码注入;
#   · 覆盖 NODES 全部节点(--only 只影响后续模块);
#   · **仅当计划包含 k8s 阶段节点步骤或 ceph/ceph_csi 时触发**:
#     API-only 组件(--steps <addon 组件>)保留 ensure_cluster_access 的
#     kubeconfig-first 路径, 不再被"某台节点不可达/无密码"挡住;
#   · 纯 verify 步骤跳过(仅验证通常已有 kubeconfig, 不强制节点密码)。
_need_early_ssh=0
if [ "${#RUN_STEPS[@]}" -gt 0 ]; then
    for _k in "${RUN_STEPS[@]:-}"; do
        # 纯 verify 模块不强制节点 SSH
        case "${_k}" in verify_*) continue ;; esac
        _idx="$(module_index "${_k}")"
        # k8s 阶段 = 节点准备/集群基座(k8s_passwordless/hosts/inventory/ntp/
        # pre_install_check/k8s_deploy/k8s_scale ...)
        if [ "${_idx}" -ge 0 ] && [ "${MODULE_PHASE[$_idx]:-}" = "k8s" ]; then
            _need_early_ssh=1
            break
        fi
        # Ceph 预检(磁盘检测)需要节点 SSH, 即使 ceph 属 addon 阶段
        case " ceph ceph_csi " in
            *" ${_k} "*) _need_early_ssh=1; break ;;
        esac
    done
fi
if [ "${_need_early_ssh}" = "1" ]; then
    say "==== 安装前准备: SSH 免密登录(NODES 全部节点, 早于所有预检) ===="
    ensure_node_ssh_access || exit 1
fi
unset _need_early_ssh _idx _k

# ★ 平台数据闸(Task 5): --fresh 是破坏性覆盖(clear_state + 授权 kubeadm reset / Ceph 清理),
#   在**任何节点变更之前**确认集群里没有平台数据 PVC/CubeStackCluster。检测到即退出 3、
#   不做任何修改; 显式 --destroy-platform-data 才放行。
#   · 版本树 modules/ 可用时, 先调用 release `deploy.sh --check-platform-data`(组件感知);
#     rc3 阻断, rc0 继续, rc2/5 回退 installer 通用闸并告警。
#   · 通用闸始终保留: label cubestack.io/data=true + kube-system/registry-pvc 排除 + CSC 计数。
#   ⚠ 必须在 ensure_node_ssh_access **之后**: 新容器里 SSH 密钥可能尚未就绪, 提前调用会
#     把"连不上"误判为"没有数据", 放行后直接销毁平台数据(fail-open 事故)。
#     计划不需要提前 SSH 时(纯 API/verify 步骤), 用已有的密钥走 guard 自己的 init 路径。
#   kube-system/registry-pvc 受保护但不算平台数据, 不会单独阻断 --fresh。
if [ "${FRESH}" = "1" ] && [ "${UPGRADE_OPERATOR}" != "1" ]; then
    platform_data_guard "${DESTROY_PLATFORM_DATA}" || exit $?
fi
# --destroy-platform-data 必须贯穿到 ceph-cleanup(它可能由 k8s_deploy 的优雅覆盖间接调用,
# 也可能由 02_ceph 模块/预检以子进程方式调用; 环境变量是其传递通道)。
[ "${DESTROY_PLATFORM_DATA}" = "1" ] && export CEPH_CLEANUP_DELETE_PLATFORM_DATA=1

# ★ Ceph 安装条件预检 + 默认回退 local-path(2026-11-20):
#   必须在**优雅覆盖/teardown 之前**执行 —— 否则回退后 RUN_STEPS 仍含 ceph,
#   覆盖安装会把旧 Ceph 集群当成"计划内"销毁(数据事故)。回退后重新解析计划,
#   移除 ceph/ceph_csi/cephfs_mount 并把 local_path 排进本次运行(registry 依赖它)。
#   探测项: external 凭据/ env 文件; internal manifest + 拓扑节点数 + 裸盘/lvm2/根盘空间。
_ceph_plan_relevant=0
case " ${RUN_STEPS[*]:-} " in
    *" ceph "*|*" ceph_csi "*|*" k8s_deploy "*) _ceph_plan_relevant=1 ;;
esac
if [ "${_ceph_plan_relevant}" = "1" ] && [ "${CEPH_MODE:-internal}" != "none" ]; then
    _ceph_fb_rc=0
    ceph_apply_fallback_decision || _ceph_fb_rc=$?
    if [ "${_ceph_fb_rc}" = "1" ]; then
        exit 1
    fi
    if [ "${_ceph_fb_rc}" = "10" ]; then
        say "回退生效: 重新解析执行计划(移除 ceph 相关模块, 纳入 local_path)..."
        resolve_run_steps "${STEPS_ARG}" "${SKIP_ARG}" "${_RESOLVE_ENABLE_ARG}" "${PHASE_ARG}" || exit 1
        _ceph_kept=()
        for _k in "${RUN_STEPS[@]:-}"; do
            case "${_k}" in ceph|ceph_csi|cephfs_mount) continue ;; esac
            _ceph_kept+=("${_k}")
        done
        RUN_STEPS=("${_ceph_kept[@]}")
        unset _ceph_kept
        # local-path 必须进本次计划(kubespray addon 安装 + 04_local_path 就绪检查);
        # registry REQUIRES local_path, _topo_sort_requires 会把 local_path 排到 registry 之前。
        case " ${RUN_STEPS[*]:-} " in
            *" local_path "*) : ;;
            *" k8s_deploy "*) RUN_STEPS+=(local_path); _topo_sort_requires || exit 1 ;;
            *) say "本次计划不含 k8s_deploy: 已存在集群请手工确认 local-path-provisioner 已安装" ;;
        esac
    fi
    unset _ceph_fb_rc
fi
unset _ceph_plan_relevant

# ★ 覆盖安装可见化(实现见 lib-module.sh notify_base_redeploy; --list/--list-steps 只读路径不探测集群,
#   改由 print_plan 打印提示行)。默认全量运行 = 覆盖安装(2026-09-17 定案), 但**重装基座**必须
#   显式 --fresh(issue #205): --yes 只授权免交互确认, 不能顺带清空现有集群。
#   ⚠ 判定点: 上方 ensure_node_ssh_access 已在所有预检之前就绪 SSH 密钥 →
#   此处 cluster_exists 可正常探测; run_module(执行 k8s_deploy 之前)的挂点 B 仍作为兜底。
# reset 授权只在显式 --fresh 时成立: kubespray 侧据此拒绝 --yes 自动 reset(issue #205)。
export CUBESTACK_RESET_GUARD=1
if [ "${FRESH}" = "1" ]; then
    export CUBESTACK_ALLOW_K8S_RESET=1
else
    unset CUBESTACK_ALLOW_K8S_RESET
fi
if base_redeploy_needs_fresh; then
    err "检测到已有 Kubernetes 集群，但本次运行准备重新执行 k8s_deploy。"
    err "继续会清理节点上的旧集群(kubeadm reset)，现有工作负载与数据会丢失。"
    err "  · 确认要重装基座: 加 --fresh 重跑(清除断点状态并授权 reset)"
    err "  · 只想安装/修复组件: 用 --steps <组件>(计划里不含 k8s_deploy)"
    err "  · 检查是否有可升级的平台版本(只读, 不改集群): sudo ./deploy-cluster.sh --check-upgrade"
    err "  · 平台组件升级(不重建 K8s 基座): sudo ./deploy-cluster.sh --upgrade-operator [--release <目标版本>] --yes"
    # 目标版本树可用时做一次只读版本检查: 检测到同 line 新版本 → 额外强调。
    if _upg_dir="$(platform_release_modules_dir 2>/dev/null || true)"; then
        _upg_rc=0
        (
            cd "${_upg_dir}" || exit 1
            export CUBESTACK_PLATFORM_MODULES_DIR="${_upg_dir}"
            export CLUSTER_CONF CLUSTER_DEFAULTS_CONF
            export CUBESTACK_OFFLINE_ROOT="${CUBESTACK_OFFLINE_ROOT:-${OFFLINE_FILES_ROOT}}"
            export OFFLINE_FILES_ROOT
            bash "${_upg_dir}/deploy.sh" --check-upgrade >/dev/null 2>&1
        ) || _upg_rc=$?
        if [ "${_upg_rc}" = "10" ]; then
            err "  ⚠ 当前目标版本树检测到可升级的新版本(详见 --check-upgrade 输出)"
        fi
        unset _upg_rc _upg_dir
    fi
    exit 1
fi
notify_base_redeploy

# ★ Ceph 消费者异常退出兜底(2026-10-13, CodeRabbit): 覆盖预检/优雅卸载把 registry(kubespray
#   裸 RS)与 cubestack-operator 停机(scale 0 + 标注原副本数)后, 若整轮部署**异常退出**
#   (模块失败/超时/Ctrl-C), 成功路径的 02_ceph.sh 7.9 不会执行 → 消费者会停在 0。
#   此处按停机标记契约恢复(见 lib-common.sh stop_restore_known_consumers): 只恢复带
#   cubestack.io/pre-stop-replicas 标注的对象; 无标记 = 无事可做(静默 no-op —— 成功路径
#   7.9 已恢复并清标, 钩子天然跳过, **不改成功路径行为**)。
#   停机只可能由"本次计划含 ceph"(预检 stop_consumers / ceph 模块自清理)或"含 k8s_deploy"
#   (优雅覆盖链: ceph 卸载 / 05 registry 卸载分支)的运行造成 → 仅这两种计划挂钩子,
#   组件 --steps(如 verify_*)运行不触碰停机标记。集群不可达(早段失败/首装)时静默跳过。
_restore_marked_consumers_on_fail() {   # EXIT 钩子: 仅非 0 退出(含 Ctrl-C)执行
    local _rc="$?"
    [ "${_rc}" = "0" ] && return 0
    init_remote_kubectl >/dev/null 2>&1 || return 0
    # SSH 都不通时不要再去 get/annotate —— 否则失败日志末尾会刷出两条
    # "Permission denied"(2026-10-22 实机: 密码错误时比真因更抢眼)。
    if ! SSH true >/dev/null 2>&1; then
        say "  集群 SSH 不可达 → 跳过 Ceph 消费者恢复(无标记=无操作)"
        return 0
    fi
    say "  异常退出(rc=${_rc}) → 恢复本次停机登记的 Ceph 消费者(无标记=无操作)..."
    stop_restore_known_consumers || true
    return 0
}
_has_ceph_step=0; _has_k8s_step=0
for _hc_k in "${RUN_STEPS[@]:-}"; do
    [ "${_hc_k}" = "ceph" ] && _has_ceph_step=1
    [ "${_hc_k}" = "k8s_deploy" ] && _has_k8s_step=1
done
unset _hc_k
if [ "${_has_ceph_step}" = "1" ] || [ "${_has_k8s_step}" = "1" ]; then
    trap '_restore_marked_consumers_on_fail' EXIT
    # ⚠ 必须同时转发 INT/TERM: bash 被 SIGINT/SIGTERM **杀死时不执行 EXIT trap**(2026-10-13
    #   独立实测), 否则 Ctrl-C / kill 会绕过兜底; 转发成 exit → EXIT trap 可靠执行
    #   (实测 Ctrl-C 语义 rc=130, kill 语义 rc=143)。
    trap 'exit 130' INT
    trap 'exit 143' TERM
fi
unset _has_ceph_step _has_k8s_step

# ★ 集群接入预检(仅 --steps 精确模式: 单独装组件 / 跑验证):
#   本地 kubeconfig 可用则直接用; 否则用 cluster.conf NODES 的密码引导(生成密钥 → 注入公钥 →
#   取 admin.conf 到本地)。全量部署/覆盖安装由各自的基座模块处理接入, 不走这里。
#   ⚠ 例外 —— **"集群存在之前就该跑"的模块**(PRE_CLUSTER_STEPS): 它们的用途正是"集群还没起来时
#     先把节点修好"(其余是建集群本身的前置)。通用 OS 包/可选 helm 由预检提示后用手动脚本安装,
#     不在本流程自动装包; 通用 OS 包/chrony 由 OS 镜像预装或手动脚本安装。
#     对**全部请求步骤都属于这一类**的情形, 接入改为**尽力而为**: 能接上就接,
#     接不上只提示不拦停 —— 否则 `--steps pre_install_check` 在一台集群尚未起来的机器上永远跑不动。
#     只要请求里**有任何一个**需要集群的步骤, 仍走原来的硬门(exit 1)。
PRE_CLUSTER_STEPS="pre_install_check k8s_passwordless k8s_hosts k8s_inventory k8s_ntp"
if [ -n "${STEPS_ARG}" ]; then
    _all_pre=1
    for _s in ${STEPS_ARG//,/ }; do
        _s="$(normalize_key "${_s}")"
        case " ${PRE_CLUSTER_STEPS} " in
            *" ${_s} "*) ;;
            *) _all_pre=0 ;;
        esac
    done
    if [ "${_all_pre}" = "1" ]; then
        say "本次 --steps 只含\"集群存在前\"的节点前置模块 → 集群接入改为尽力而为(失败不拦停)"
        ensure_cluster_access || warn "  集群暂不可达(这些步骤不依赖集群 API, 继续执行)"
    else
        ensure_cluster_access || exit 1
    fi
fi

# ---------------- 升级: 交给版本树 release ----------------
# installer 不做任何预检/备份: 正式升级由 platform_modules 适配层调用
# `deploy.sh --upgrade`(release 默认 plan: upgrade_preflight → upgrade_backup →
# operator 模块)。--upgrade-dry-run 已在配置加载后直接委托 release 并退出。
# 位置保持在 ensure_cluster_access 之后: 新容器里 installer 仍负责把 SSH/kubeconfig
# 引导就绪, release 的预检/备份只消费这份访问能力。

print_plan

# ★ 安装前 NTP 阶段(2026-11-17 用户要求): 必须在 SSH 免密之后, 且早于 Ceph/其他 operator 的
#   卸载/安装(下方优雅覆盖、Ceph 预检、模块循环)。只在本次计划包含 k8s_ntp 时触发
#   (默认全量 / --with-k8s / --with-cubestack / 扩容)。
#   ⚠ 模块循环里的 k8s_ntp 仍保留, 做一次幂等复核(不改变计划/断点语义)。
_early_ntp=0
if [ "${NTP_ENABLED:-1}" = "1" ]; then
    for _k in "${RUN_STEPS[@]:-}"; do
        [ "${_k}" = "k8s_ntp" ] && { _early_ntp=1; break; }
    done
fi
if [ "${_early_ntp}" = "1" ]; then
    say "==== 安装前 NTP 阶段(SSH 免密之后, Ceph/operator 卸载/安装之前) ===="
    run_module k8s_ntp || { err "安装前 NTP 同步失败"; exit 1; }
    CUBESTACK_EARLY_NTP_DONE=1   # 仅本进程: 模块循环据此跳过重复执行(不导出, scale 直接调用不受影响)
fi
unset _early_ntp _k

# ★ 安装前就绪检查(2026-11-17 CodeRabbit): 必须在优雅卸载/覆盖安装之前 ——
#   否则 pre_install_check 在模块循环里失败时, 现有组件已被 cluster-teardown 拆除。
#   只在计划包含 pre_install_check 时触发; 放在 NTP 阶段之后(检查 chronyd 的真实状态)。
#   本模块为只读检查, 节点已运行集群时结果与模块循环内一致。
_early_pre_check=0
for _k in "${RUN_STEPS[@]:-}"; do
    [ "${_k}" = "pre_install_check" ] && { _early_pre_check=1; break; }
done
if [ "${_early_pre_check}" = "1" ]; then
    say "==== 安装前就绪检查(早于优雅卸载/覆盖安装) ===="
    run_module pre_install_check || {
        err "安装前就绪检查失败 → 中止覆盖流程(现有组件尚未卸载)"
        exit 1
    }
    CUBESTACK_EARLY_PRE_CHECK_DONE=1   # 仅本进程: 模块循环据此跳过重复执行
fi
unset _early_pre_check _k

# ⚠ Ceph 部署前强制确认([Y/n], 防覆盖磁盘 double-check 的兜底):
#   print_plan 的红底提醒无确认(纯提示); 02_ceph 模块内部的确认在 k8s 部署之后,
#   k8s_deploy 已被断点标记 done 跳过时会丢失 —— 这里在**真正开始部署前**再确认一次:
#   CEPH_MODE=internal/external 且本次会执行 ceph 相关模块(k8s_deploy/ceph/ceph_csi)时,
#   交互询问 [Y/n](CEPH_CONFIRM_SLEEP=0 跳过)供人工 double-check 存储节点/裸盘。
#   (条件不足的回退已在更早的 ceph_apply_fallback_decision 处理; 这里只处理真正要装 Ceph 的情况)
#   计划无关时必须跳过: --upgrade-operator(RUN_STEPS=platform_modules)不触碰 Ceph,
#   不能因 cluster.conf 写了 CEPH_MODE=external/internal 就弹确认(否则交互升级会被误停)。
_ceph_plan_relevant=0
for _ck in "${RUN_STEPS[@]:-}"; do
    case "${_ck}" in k8s_deploy|ceph|ceph_csi) _ceph_plan_relevant=1; break ;; esac
done
if [ "${CEPH_MODE:-internal}" != "none" ] && [ "${_ceph_plan_relevant}" = "1" ]; then
    # ★ CEPH_MODE=external(由 load_config 归一化): 接入外部已有 Ceph, 不涉及本地裸盘/
    #   覆盖确认 —— 跳过存储节点/裸盘检测、已有 CephCluster 清理, 仅提示外部连接。
    # ★ 2026-09-11(用户要求): external 模式部署前**[Y/n] 确认**(与 internal 裸盘确认对称)——
    #   在 K8s 集群部署**开始前**检查 external-ceph.env / CEPH_MONITORS 并供人工核对;
    #   02_ceph 模块内的确认在 k8s_deploy 之后(太晚), 未配置时等整个集群装完才发现
    #   ceph_csi 报错, 浪费整轮部署。此处未配置 → 红底强调"将报错", 供用户输入 n 中止修正。
    if [ "${CEPH_MODE:-internal}" = "external" ]; then
        _EXT_ENV_FILE="${CEPH_EXTERNAL_ENV_FILE:-${REPO_ROOT}/deployments/config/external-ceph.env}"
        _EXT_MONS="${CEPH_MONITORS:-}"
        _EXT_USER="${CEPH_USER:-admin}"
        echo -e "\033[43m\033[30m================================================================================\033[0m"
        echo -e "\033[43m\033[30m ⚠⚠⚠  CEPH_MODE=external — 接入外部已有 Ceph 集群(不创建集群内 CephCluster) ⚠⚠⚠\033[0m"
        if [ -f "${_EXT_ENV_FILE}" ]; then
            # 官方导入路径文件已就绪 → 展示其真实连接参数(mon 端点/用户名, 供人工核对)
            _EXT_ENV_MONS="$( (source "${_EXT_ENV_FILE}" 2>/dev/null && printf '%s' "${ROOK_EXTERNAL_CEPH_MON_DATA:-}") )"
            _EXT_ENV_USER="$( (source "${_EXT_ENV_FILE}" 2>/dev/null && printf '%s' "${ROOK_EXTERNAL_USERNAME:-}") )"
            [ -n "${_EXT_MONS}" ] || _EXT_MONS="${_EXT_ENV_MONS}"
            [ -n "${_EXT_ENV_USER}" ] && _EXT_USER="${_EXT_ENV_USER}"
            echo -e "\033[43m\033[30m   ✅ 官方 external-ceph.env 已就绪: ${_EXT_ENV_FILE}\033[0m"
        else
            echo -e "\033[43m\033[30m   ⚠ 未检测到 external-ceph.env(默认路径: ${_EXT_ENV_FILE})\033[0m"
        fi
        echo -e "\033[43m\033[30m   monitors: ${_EXT_MONS:-<未配置, ceph_csi 模块将报错>}\033[0m"
        echo -e "\033[43m\033[30m   pool: ${CEPH_POOL:-rbd}   user: ${_EXT_USER:-admin}\033[0m"
        if [ -f "${_EXT_ENV_FILE}" ]; then
            echo -e "\033[43m\033[30m   ceph_csi 将走官方导入路径读取 env 文件(优先于手填 CEPH_MONITORS); 不执行裸盘检测/覆盖确认\033[0m"
        else
            echo -e "\033[43m\033[30m   未放文件时请 cluster.conf 设 CEPH_MONITORS/CEPH_KEYRING(手填路径可用, 但无健康上报)      \033[0m"
            echo -e "\033[43m\033[30m   不执行裸盘检测/覆盖确认; 由 ceph_csi 模块经 CephConnection 连外部集群  \033[0m"
        fi
        echo -e "\033[43m\033[30m================================================================================\033[0m"
        # ★ 部署前确认(与 internal 裸盘确认对称): 供人工核对外部连接参数;
        #   CEPH_ENV_CONFIRM_SLEEP(默认 60s, 设 0 跳过)现为兼容开关: 非 0 时询问 [Y/n](不再等待)。
        #   monitors 未配置 → 红底强调"将失败"。
        _env_cs="${CEPH_ENV_CONFIRM_SLEEP:-60}"
        if [ -z "${_EXT_MONS}" ]; then
            say "⚠ external-ceph.env / CEPH_MONITORS 未配置 → ceph_csi 模块将报错; 请输入 n 中止并修正连接配置后重跑"
        else
            say "Ceph(external)已启用: 请核对上方外部连接参数(有误输入 n 中止; CEPH_ENV_CONFIRM_SLEEP=0 可跳过)..."
        fi
        if [ "${_env_cs}" -gt 0 ] 2>/dev/null; then
            confirm_yes_no "已核对上方外部 Ceph 连接参数, 继续部署?" 1 \
                || { err "已取消部署(external Ceph 连接参数未确认)"; exit 1; }
        else
            say "CEPH_ENV_CONFIRM_SLEEP=0, 跳过确认(请务必已人工核对上方外部连接参数)"
        fi
        unset _env_cs
        export CEPH_EXT_ENV_CONFIRMED=1   # 02_ceph 模块识别"deploy-cluster 已确认过" → 跳过其重复确认
        unset _EXT_ENV_FILE _EXT_MONS _EXT_USER _EXT_ENV_MONS _EXT_ENV_USER
    else
        _ceph_confirm_in=""
        for k in "${RUN_STEPS[@]:-}"; do
            case "${k}" in k8s_deploy|ceph) _ceph_confirm_in=1; break ;; esac
        done
        if [ -n "${_ceph_confirm_in}" ]; then
        _ceph_cs="${CEPH_CONFIRM_SLEEP:-30}"
        echo ""
        echo -e "\033[43m\033[30m================================================================================\033[0m"
        echo -e "\033[43m\033[30m ⚠⚠⚠  CEPH_MODE=${CEPH_MODE} — 部署开始前最后确认存储节点/裸盘(避免覆盖磁盘) ⚠⚠⚠\033[0m"
        echo -e "\033[43m\033[30m   node label: ${CEPH_NODE_LABEL:-ceph-storage=rook-ceph}   裸盘策略: ${CEPH_DATA_DISK_POLICY:-auto}\033[0m"
        echo -e "\033[43m\033[30m   存储节点与将使用的裸盘(SSH 直连自动检测/或 CEPH_DATA_DISKS 显式):\033[0m"
        # 候选存储节点(hostname): 统一走 ceph_storage_hosts(CEPH_NODES 显式 > CEPH_NODE_ROLE)
        declare -A _CEPH_CONFIRM_DISKS
        # 分类原始 TSV(<设备>\t<分类>\t<证据>): 确认框按类分组显示, 让"上次 Ceph 占用的盘"
        # 与"空闲盘"分开列出 —— 旧版只有一个裸盘列表, Ceph 存量盘被判为"在用"后只显示
        # <未检测到>, 人工看不出到底是"没有盘"还是"盘被上次部署占着"。
        declare -A _CEPH_CONFIRM_TSV
        _CEPH_CONFIRM_HOSTS=()
        while IFS= read -r _h; do
            [ -n "${_h}" ] && _CEPH_CONFIRM_HOSTS+=("${_h}")
        done < <(ceph_storage_hosts)
        unset _h
        _CEPH_CONFIRM_DETECT_FAIL=0
        _DETECT_ERR=""
        # 显式 CEPH_NODES/CEPH_DATA_DISKS 先校验: 节点之间必须用分号, 不能误用逗号把
        # 三块盘都解析到第一个节点(2026-10-26 实机)。
        ceph_validate_explicit_config \
            || { err "Ceph 节点/裸盘配置非法, 请修正 deployments/config/cluster.conf 后重跑"; exit 1; }
        if [ -n "${CEPH_DATA_DISKS:-}" ]; then
            # 显式指定: 与 ceph 模块两轮解析一致(hostname 条目优先, 全节点条目仅填充未指定)
            while IFS=';' read -ra _grp; do
                for _g in "${_grp[@]}"; do
                    [ -z "${_g}" ] && continue
                    _hn="${_g%%:*}"; _ds="${_g#*:}"
                    [ -z "${_hn}" ] || [ "${_hn}" = "${_ds}" ] && continue
                    _norm=""
                    for _d in ${_ds//,/ }; do _norm="${_norm:+${_norm},}/dev/${_d#/dev/}"; done
                    _CEPH_CONFIRM_DISKS["${_hn}"]="${_norm}"
                done
            done <<< "${CEPH_DATA_DISKS}"
            while IFS=';' read -ra _grp; do
                for _g in "${_grp[@]}"; do
                    [ -z "${_g}" ] && continue
                    _hn="${_g%%:*}"; _ds="${_g#*:}"
                    [ -z "${_hn}" ] || [ "${_hn}" = "${_ds}" ] || continue
                    _norm=""
                    for _d in ${_ds//,/ }; do _norm="${_norm:+${_norm},}/dev/${_d#/dev/}"; done
                    for _h2 in "${_CEPH_CONFIRM_HOSTS[@]}"; do
                        [ -n "${_CEPH_CONFIRM_DISKS[${_h2}]:-}" ] || _CEPH_CONFIRM_DISKS["${_h2}"]="${_norm}"
                    done
                done
            done <<< "${CEPH_DATA_DISKS}"
        else
            # 自动检测(SSH 直连, 与 ceph 模块同工具); 节点免密未配置/无盘 → 降级提示
            # stderr 先落临时文件: 检测工具的 load_config/vlog 日志不得插进红底确认横幅,
            # 横幅结束后再以灰色输出(LOG_VERBOSE=1 时), 保持黄色告警内容连续。
            _DETECT_ARGS=()
            for _h in "${_CEPH_CONFIRM_HOSTS[@]}"; do _DETECT_ARGS+=(--node "${_h}"); done
            _DETECT_ERR="$(mktemp "${TMPDIR:-/tmp}/cubestack-ceph-detect.XXXXXX")"
            _DETECT_OUT="$(LOG_VERBOSE=0 bash "${SCRIPT_DIR}/tools/k8s/ceph-detect-disks.sh" "${_DETECT_ARGS[@]}" -m --classify 2>"${_DETECT_ERR}")" || true
            if [ -n "${_DETECT_OUT}" ]; then
                while IFS=$'\t' read -r _hn _dev _cls _ev; do
                    [ -n "${_hn}" ] && [ -n "${_dev}" ] || continue
                    _CEPH_CONFIRM_TSV["${_hn}"]="${_CEPH_CONFIRM_TSV[${_hn}]:-}${_dev}"$'\t'"${_cls}"$'\t'"${_ev}"$'\n'
                    # 将写入 CR 的盘 = 空闲 + 上次 Ceph 占用(覆盖安装会先清空), 与 02_ceph.sh 同一口径
                    case "${_cls}" in
                        free|ceph) _CEPH_CONFIRM_DISKS["${_hn}"]="${_CEPH_CONFIRM_DISKS[${_hn}]:-}${_CEPH_CONFIRM_DISKS[${_hn}]:+,}${_dev}" ;;
                    esac
                done <<< "${_DETECT_OUT}"
            else
                _CEPH_CONFIRM_DETECT_FAIL=1
            fi
        fi
        # 按分类分组显示各节点磁盘(含判定证据); 显式 CEPH_DATA_DISKS 路径没有分类数据,
        # 退回单行显示(那条路径盘名是人指定的, 本来就不需要分类)
        _ceph_show_cls() {   # <hostname> <分类> <标题>
            local _sh="$1" _sw="$2" _st="$3" _sd _sc _se _slist=""
            [ -n "${_CEPH_CONFIRM_TSV[${_sh}]:-}" ] || return 0
            while IFS=$'\t' read -r _sd _sc _se; do
                [ -n "${_sd}" ] || continue
                [ "${_sc}" = "${_sw}" ] || continue
                _slist="${_slist:+${_slist},}${_sd}"
            done <<< "${_CEPH_CONFIRM_TSV[${_sh}]}"
            [ -n "${_slist}" ] || return 0
            echo -e "\033[43m\033[30m   · ${_sh}  ${_st}: ${_slist}\033[0m"
            while IFS=$'\t' read -r _sd _sc _se; do
                [ -n "${_sd}" ] || continue
                [ "${_sc}" = "${_sw}" ] || continue
                echo -e "\033[43m\033[30m        ${_sd} ← ${_se}\033[0m"
            done <<< "${_CEPH_CONFIRM_TSV[${_sh}]}"
        }
        for _h in "${_CEPH_CONFIRM_HOSTS[@]:-}"; do
            _ip=""
            for _line in "${NODES[@]:-}"; do
                [ -z "${_line}" ] && continue
                node_parse "${_line}"
                [ "${NODE_HOSTNAME}" = "${_h}" ] && { _ip="${NODE_IP}"; break; }
            done
            if [ -n "${_CEPH_CONFIRM_TSV[${_h}]:-}" ]; then
                echo -e "\033[43m\033[30m  ── ${_h}${_ip:+(${_ip})} ──\033[0m"
                _ceph_show_cls "${_h}" free  "空闲裸盘(将作新 OSD)"
                _ceph_show_cls "${_h}" ceph  "上次 Ceph 占用(覆盖安装将清空复用)"
                _ceph_show_cls "${_h}" mixed "混合盘(不清理, 需人工判断)"
                _ceph_show_cls "${_h}" inuse "在用盘(不会触碰)"
                [ -n "${_CEPH_CONFIRM_DISKS[${_h}]:-}" ] \
                    || echo -e "\033[43m\033[30m     <无可用盘! 该节点不会创建 OSD>\033[0m"
            else
                echo -e "\033[43m\033[30m   · ${_h}${_ip:+(${_ip})}  →  裸盘(显式): ${_CEPH_CONFIRM_DISKS[${_h}]:-<未检测到>}\033[0m"
            fi
        done
        unset -f _ceph_show_cls
        if [ "${_CEPH_CONFIRM_DETECT_FAIL}" = "1" ]; then
            echo -e "\033[43m\033[30m   ⚠ 自动检测未返回(节点 SSH 免密可能未配置); 将在 ceph 模块部署时(SSH 就绪后)再确认盘名\033[0m"
        fi
        if [ -n "${REGISTRY_STORAGE_CLASS:-}" ] && [ "${REGISTRY_STORAGE_CLASS}" != "local-path" ]; then
            echo -e "\033[43m\033[30m   registry 后端: REGISTRY_STORAGE_CLASS=${REGISTRY_STORAGE_CLASS}(PVC 等 ceph 就绪后自动绑定)\033[0m"
        fi
        echo -e "\033[43m\033[30m   auto 自动分类磁盘 = 空闲裸盘 + 上次 Ceph 占用盘(后者覆盖安装会清空复用)\033[0m"
        echo -e "\033[43m\033[30m   在用盘(挂载中/非 ceph 文件系统/非 ceph LVM/系统盘)与混合盘一律不选不清理\033[0m"
        echo -e "\033[43m\033[30m   判定证据见各盘下方(判定按强证据, 不做猜测); 显式用 CEPH_DATA_DISKS 可指定盘\033[0m"
        echo -e "\033[43m\033[30m   有误请输入 n 中止, 修正 ${CLUSTER_CONF} 后重跑                    \033[0m"
        echo -e "\033[43m\033[30m================================================================================\033[0m"
        # 检测过程的 stderr(load_config/进度/失败原因)放在黄色横幅之后输出, 避免打断告警内容。
        if [ -s "${_DETECT_ERR}" ] && [ "${LOG_VERBOSE}" = "1" ]; then
            echo -e "\033[90m[Ceph 磁盘检测输出]\033[0m"
            while IFS= read -r _dl; do
                if [ -n "${_dl}" ]; then echo -e "\033[90m${_dl}\033[0m"; fi
            done < "${_DETECT_ERR}"
        fi
        if [ -n "${_DETECT_ERR}" ]; then rm -f "${_DETECT_ERR}"; fi
        unset _dl _DETECT_ERR _DETECT_ARGS _DETECT_OUT

        # ★ 检测已有 CephCluster(覆盖 K8s 重装时决定"清理销毁"还是"保留数据"):
        #   默认清理(CEPH_PRE_CLEANUP_EXISTING=true): 重装前完整清空上次 ceph 所用磁盘, 旧数据销毁;
        #   保留旧 OSD 数据用另一开关: CEPH_RESTORE_BACKUP=true(02_ceph 从备份 CR 提取 status.fsid
        #   注入新 CR 的 spec.fsid, Rook 凭 fsid 认领旧盘)。检测失败不阻断(SSH 免密未就绪/集群不可达 → 降级提示)。
        _CEPH_EXIST=""
        _FM_IP="$(first_master_ip 2>/dev/null || true)"
        _CEPH_SSH_KEY="${SSH_KEY_DIR:-${HOME}/.ssh}/${SSH_KEY_NAME:-cubestack_k8s}"
        if [ -n "${_FM_IP}" ] && [ -f "${_CEPH_SSH_KEY}" ]; then
            _CEPH_EXIST="$(ssh -i "${_CEPH_SSH_KEY}" ${SSH_OPTS} -o ConnectTimeout=5 "$(ssh_user_for_ip "${_FM_IP}")@${_FM_IP}" "sudo kubectl --kubeconfig=/etc/kubernetes/admin.conf -n rook-ceph get cephcluster --no-headers 2>/dev/null" 2>/dev/null || true)"
        fi
        if [ -n "${_CEPH_EXIST}" ]; then
            _CEPH_STATE="$(get_state "ceph")"
            echo ""
            # 黄底黑字(33/30): 覆盖安装提示是**需要人工核对**的告知, 不是致命错误
            # (done=断点续跑更非问题; 2026-12-07 用户口径: 红色保留给真失败)
            echo -e "\033[43m\033[30m================================================================================\033[0m"
            echo -e "\033[43m\033[30m ⚠⚠⚠  检测到已有 CephCluster: $(echo "${_CEPH_EXIST}" | awk '{print $1}') ⚠⚠⚠\033[0m"
            if [ "${_CEPH_STATE}" = "done" ]; then
                # ★ 断点续跑保护: ceph 上次已成功(done) → 不清理不覆盖, 保留现有数据
                echo -e "\033[43m\033[30m   ✅ ceph 已部署成功(done) → 断点续跑: 跳过清理/覆盖, 保留现有 Ceph 数据  \033[0m"
                echo -e "\033[43m\033[30m   如需重装 Ceph: --fresh(全量) 或 CEPH_PRE_CLEANUP_EXISTING=true + 清状态    \033[0m"
            elif [ "${CEPH_PRE_CLEANUP_EXISTING:-true}" = "true" ]; then                echo -e "\033[43m\033[30m   覆盖 K8s 前将清理旧 Ceph(mon/osd/池, OSD 数据将销毁) —— 仅显式启用时  \033[0m"
            else
                echo -e "\033[43m\033[30m   默认【全新部署】: 重装生成新 fsid, 不认领旧 OSD 数据(盘上残留旧数据会被拒绝用) \033[0m"
                echo -e "\033[43m\033[30m   销毁旧数据: CEPH_PRE_CLEANUP_EXISTING=true(覆盖安装); 备份/恢复: --steps ceph_backup \033[0m"
            fi
            echo -e "\033[43m\033[30m   保留 csi-operator(重装不再重复安装); 检测不影响其他 operator 部署    \033[0m"
            echo -e "\033[43m\033[30m================================================================================\033[0m"
            # ★ 断点续跑保护: ceph 已 done 时不清理不覆盖(备份/恢复已拆出为独立模块 ceph_backup,
            #   部署预检不再自动备份 —— 需要时单独执行 --steps ceph_backup, 见 15_ceph_backup.sh)
            if [ "${_CEPH_STATE}" != "done" ]; then
                say "Ceph 备份/恢复已独立: 重装前如需保留旧数据, 先执行 --steps ceph_backup(CEPH_BACKUP_ACTION=save)"
            fi
        fi

        if [ -t 0 ]; then
            # 交互终端: 红底确认。等待 CEPH_CONFIRM_SLEEP(默认 30s; 0=立即继续)
            # 秒内无输入 → 自动按 Y 继续; 显式输入 n 才中止。--yes/ASSUME_YES 不豁免
            # (输入机会始终存在, 避免无人值守误擦盘)。
            case "${_ceph_cs}" in ''|*[!0-9]*) _ceph_cs=30 ;; esac
            printf '\033[41m\033[97m  ❓ 已核对上方 Ceph 存储节点/裸盘, 继续部署? [Y/n](%ss 无输入默认继续) \033[0m' "${_ceph_cs}"
            if ! read -r -t "${_ceph_cs}" _ceph_ans; then
                _ceph_ans=""
                say "等待 ${_ceph_cs}s 无输入, 默认继续部署"
            fi
            case "$(printf '%s' "${_ceph_ans:-Y}" | tr '[:upper:]' '[:lower:]' | tr -d '[:space:]')" in
                ""|y|yes|是) ok "    已确认, 继续部署" ;;
                *) err "已取消部署(Ceph 存储节点/裸盘确认输入 n)"; err "  修正 deployments/config/cluster.conf 后重跑"; exit 1 ;;
            esac
            unset _ceph_ans
        elif [ "${_ceph_cs}" -gt 0 ] 2>/dev/null; then
            say "Ceph 已启用: 请核对上方节点/裸盘(非交互环境自动继续)..."
            confirm_yes_no "已核对上方 Ceph 存储节点/裸盘, 继续部署?" 1 \
                || { err "已取消部署(Ceph 存储节点/裸盘未确认)"; exit 1; }
        else
            say "CEPH_CONFIRM_SLEEP=0, 跳过确认(非交互环境; 请确保配置已人工核对)"
        fi

        # 已有 CephCluster 且显式允许销毁 → 覆盖 k8s 前卸载旧 Ceph(OSD 数据销毁)
        # ★ 2026-09-06 事故: `--steps ceph_csi` 的 REQUIRES 闭包会把 ceph 加回 RUN_STEPS,
        #   导致按 RUN_STEPS 判断"含 ceph"误删现有集群。改为判断**显式指定**:
        #   · --steps 模式: 仅当 STEPS_ARG 显式含 ceph 时才清理(补建类 --steps ceph_csi 不删);
        #   · 默认/全量模式(非 --steps): RUN_STEPS 含 ceph(真正重装)时清理。
        _RUN_CEPH=0
        if [ -n "${STEPS_ARG}" ]; then
            for _rk in ${STEPS_ARG//,/ }; do
                _rk="$(normalize_key "${_rk}")"
                [ "${_rk}" = "ceph" ] && _RUN_CEPH=1
            done
        else
            for _rk in "${RUN_STEPS[@]:-}"; do [ "${_rk}" = "ceph" ] && _RUN_CEPH=1; done
        fi
        # ★ 断点续跑保护(2026-09-06): ceph 上次已成功(状态 done)时**绝不清理覆盖**。
        #   断点重跑(其他模块失败续跑)时 ceph 模块会被 run_module 按状态跳过,
        #   预检块若照常清理会把已就绪的 Ceph 删掉 → 数据丢失事故。
        #   仅当 ceph 未完成/失败(状态非 done; --fresh 清状态后为空, 同样满足)时才覆盖清理。
        _CEPH_STATE="$(get_state "ceph")"
        if [ -n "${_CEPH_EXIST}" ] && [ "${_RUN_CEPH}" = "1" ] \
            && [ "${CEPH_PRE_CLEANUP_EXISTING:-true}" = "true" ] \
            && [ "${_CEPH_STATE}" != "done" ]; then
            # ★ 2026-10-10 修复(顺序按官方推荐; 用户口径): 旧实现此处是**内联三连删**(patch
            #   cleanupPolicy → delete cephblockpool → delete cephcluster), 缺"先把 Bound 的
            #   ceph PVC 删掉触发 CSI 正常 unmap、再删 rbd nodeplugin 让节点内核 rbd unmap"
            #   这两个前置 —— 正是 ceph-cleanup.sh 里记录的 09-05 事故路径(直接删集群 →
            #   节点上内核 rbd 映射无人 unmap → 持锁残留 / 把在飞 IO 写死在死设备上, **只能重启**;
            #   10-09 覆盖安装挂死事故的起点). 现改调 ceph-cleanup.sh --delete-cluster
            #   (同一套官方安全序: PVC → nodeplugin → pool/cluster; 含 registry-pvc 保护与
            #   300s 等待; Rook 擦盘兜底仍由模块 7a 物理清盘承担).
            # ★ 破坏性 Ceph 清理(会删除 Bound 的 Ceph PVC)之前, 先取得优雅覆盖(teardown)
            #   确认: 否则用户随后在优雅卸载确认处回答 n 时, 本轮会在数据已删除后才退出 3
            #   (CodeRabbit PR#237)。cluster-teardown --confirm 只做登记表/拆序展示 + [Y/n]
            #   确认, 不执行任何卸载; 确认成功后正式卸载以 --yes 免除二次询问。
            if [ "${ASSUME_YES}" != "1" ] && [ -t 0 ]; then
                _te_pending=0
                if [ "$(get_state k8s_deploy)" != "done" ]; then
                    for _ok_k in "${RUN_STEPS[@]:-}"; do
                        [ "${_ok_k}" = "k8s_deploy" ] && _te_pending=1
                    done
                fi
                unset _ok_k
                if [ "${_te_pending}" = "1" ] && cluster_exists; then
                    # 与正式卸载同一计划上下文(不含 ceph 的计划会跳过 ceph 展示/卸载)
                    export CUBESTACK_TEARDOWN_PLAN_STEPS="${RUN_STEPS[*]:-}"
                    _te_confirm_rc=0
                    bash "${SCRIPT_DIR}/tools/k8s/cluster-teardown.sh" --uninstall --confirm || _te_confirm_rc=$?
                    if [ "${_te_confirm_rc}" -eq 3 ]; then
                        err "已取消优雅卸载 → 中止本次覆盖安装(Ceph 数据尚未清理)"
                        exit 3
                    elif [ "${_te_confirm_rc}" -ne 0 ]; then
                        err "优雅卸载预确认失败(rc=${_te_confirm_rc}) —— 无法确认覆盖流程, 中止(Ceph 数据尚未清理)"
                        exit 3
                    else
                        _TE_PRECONFIRMED=1
                    fi
                    unset _te_confirm_rc
                fi
                unset _te_pending
            fi
            say "清理已有 Ceph(官方安全序: 删 ceph PVC → CSI 正常 unmap → 删 rbd nodeplugin → 删 pool/cluster)..."
            _ceph_cleanup_rc=0
            bash "${REPO_ROOT}/deployments/scripts/tools/k8s/ceph-cleanup.sh" --delete-cluster || _ceph_cleanup_rc=$?
            if [ "${_ceph_cleanup_rc}" -eq 3 ]; then
                # 平台数据保护(rc 3): 不得当作"删除失败但继续" —— 后续 7a 会物理清盘销毁数据。
                err "平台数据保护拒绝销毁 Ceph(检测到平台数据 PVC 或无法确认) —— 已中止, 未做任何销毁"
                err "  升级请使用 --upgrade-operator; 确认要销毁这些数据请显式加: --destroy-platform-data"
                exit 3
            elif [ "${_ceph_cleanup_rc}" -ne 0 ]; then
                warn "旧 Ceph 删除失败/超时(继续; 模块 7a 将物理清盘兜底)"
            fi
            unset _ceph_cleanup_rc
            ok "旧 Ceph 资源清理流程完成(物理清盘见模块 7a)"
        fi
        unset _CEPH_EXIST _FM_IP _CEPH_SSH_KEY _CEPH_GONE _CEPH_STATE
        unset _ceph_cs _CEPH_CONFIRM_HOSTS _CEPH_CONFIRM_DISKS _CEPH_CONFIRM_TSV _CEPH_CONFIRM_DETECT_FAIL _h _ip _line _l _ds _hn _g _grp _norm _h2 _d
        fi   # if [ -n "${_ceph_confirm_in}" ](internal 模式确认块)
    fi   # else(external 模式跳过确认)
    unset _ceph_confirm_in _ck _ceph_plan_relevant
fi
# ★ 优雅覆盖(2026-10-11 用户口径, 设计 docs/graceful-overwrite/): K8s 覆盖**实际将发生**时
#   (RUN_STEPS 含 k8s_deploy 且实际状态非 done —— --fresh 清状态后天然成立), 且集群可达时:
#   先读安装登记 → 按首装序反序优雅卸载已装组件(卸载段在各自模块内)。上方的 Ceph 确认块
#   (含旧 CephCluster 清理)已先执行 → 优雅卸载时 ceph 预检自然看到"无 CephCluster"(其删除
#   分支空转)。SSH 免密已由上方 ensure_node_ssh_access 提前就绪,
#   NTP 也已在优雅卸载前完成 → 这里的 cluster_exists/卸载不再缺前置。
if [ "$(get_state k8s_deploy)" != "done" ]; then
    _OVERWRITE_PENDING=0
    for _ok_k in "${RUN_STEPS[@]:-}"; do
        [ "${_ok_k}" = "k8s_deploy" ] && _OVERWRITE_PENDING=1
    done
    unset _ok_k
    if [ "${_OVERWRITE_PENDING}" = "1" ] && cluster_exists; then
        if [ "${FRESH}" != "1" ]; then
            err "检测到已有集群，但本次运行没有 --fresh 授权; 拒绝覆盖卸载"
            err "  · 确认重装基座: 加 --fresh 重跑"
            exit 1
        fi
        _te_args=()
        { [ "${ASSUME_YES}" = "1" ] || [ "${_TE_PRECONFIRMED:-0}" = "1" ]; } && _te_args=(--yes)
        say "检测到集群已存在且本次将覆盖重装 → 先执行「优雅覆盖」: 按安装登记反序卸载已装组件"
        say "  (设计顺序: Ceph 确认先于优雅卸载执行)"
        # 计划感知(I1): 引擎据此跳过"非本次计划"的拆除(尤其不含 ceph 时保留 Ceph 集群/OSD 数据)
        export CUBESTACK_TEARDOWN_PLAN_STEPS="${RUN_STEPS[*]:-}"
        _te_rc=0
        bash "${SCRIPT_DIR}/tools/k8s/cluster-teardown.sh" --uninstall "${_te_args[@]}" || _te_rc=$?
        if [ "${_te_rc}" -eq 3 ]; then
            # rc 3 有两种来源: 用户在优雅卸载确认处回答 n; 或组件卸载被平台数据保护拒绝
            # (ceph-cleanup 检测到平台数据 PVC)。两者都必须整体中止, 不再进入 Ceph 确认/部署,
            # 更不能继续 k8s reset / 7a 擦盘 —— 保持 guard 契约退出码 3。
            err "优雅卸载中止(用户取消或组件平台数据保护拒绝; rc=3) → 终止本次覆盖安装(不做任何后续销毁)"
            exit 3
        elif [ "${_te_rc}" -ne 0 ]; then
            warn "优雅卸载未完成(rc=${_te_rc}; 继续; ceph 安全序与 k8s 覆盖流程兜底)"
        fi
        unset _te_rc
        export CUBESTACK_TEARDOWN_DONE=1
    fi
    unset _OVERWRITE_PENDING
fi


# ---------------- 升级前置: cert-manager addon(2.2 Gateway TLS) ----------------
# 2.1 → 2.2 升级必须先在集群里完成 cert-manager addon 安装并等待 CRD + 三个
# Deployment 就绪, 再执行 operator 升级/TLS bootstrap; 否则 operator envoy-gateway
# preflight 会持续 Degraded, 且 TLS bootstrap 只能跳过。只读 --list/--upgrade-dry-run
# 不执行(后者已在上面做 --check 只读预检)。
if [ "${UPGRADE_OPERATOR:-0}" = "1" ] && [ "${UPGRADE_DRY_RUN:-0}" != "1" ] \
   && [ "${LIST_STEPS:-0}" != "1" ] && [ "${LIST:-0}" != "1" ] \
   && bool_is_true "${CERT_MANAGER_ENABLED:-true}"; then
    say "升级前置: 确保 cert-manager addon 已安装并就绪(Gateway TLS 依赖)..."
    _cm_rc=0
    bash "${SCRIPT_DIR}/tools/k8s/ensure-cert-manager-addon.sh" || _cm_rc=$?
    if [ "${_cm_rc}" -ne 0 ]; then
        err "cert-manager addon 准备失败(rc=${_cm_rc}); 中止升级(避免 operator TLS 持续 Degraded)"
        [ "${_cm_rc}" -ge 2 ] && [ "${_cm_rc}" -le 5 ] || _cm_rc=1
        exit "${_cm_rc}"
    fi
    unset _cm_rc
fi

# ---------------- 调度: 按模块文件顺序执行选中的模块 ----------------
say "==== 开始一键部署(共 ${#RUN_STEPS[@]} 个模块) ===="
FAILED=0; FAILED_RC=0
for key in "${RUN_STEPS[@]:-}"; do
    # 安装前 NTP 阶段已执行过的步骤, 循环里跳过(避免重复同步; 不影响 scale 模块的直接调用)。
    if [ "${CUBESTACK_EARLY_NTP_DONE:-0}" = "1" ] && [ "${key}" = "k8s_ntp" ]; then
        say "[${key}] 已在安装前 NTP 阶段完成, 跳过重复执行"
        continue
    fi
    if [ "${CUBESTACK_EARLY_PRE_CHECK_DONE:-0}" = "1" ] && [ "${key}" = "pre_install_check" ]; then
        say "[${key}] 已在安装前就绪检查阶段完成, 跳过重复执行"
        continue
    fi
    # run_module 原样返回模块退出码(升级契约 2-5); 用 || 捕获, 避免 set -e 提前退出丢掉码。
    _rc=0
    run_module "${key}" || _rc=$?
    if [ "${_rc}" -ne 0 ]; then FAILED=1; FAILED_RC="${_rc}"; break; fi
done

# ---------------- 汇总 ----------------
echo "============================================="
if [ "${FAILED}" = "1" ]; then
    warn_unhealthy_pods   # 2026-10-12: 失败也巡检一眼(仅告警; 不可达静默跳过)
    err "部署中断: 模块 ${key} 失败(rc=${FAILED_RC}; 可用 --skip ${key} 跳过或修复后重跑, --fresh 清状态重跑)"
    # 只有升级模式透传 release 退出码; 契约 §3 只定义 0/2/3/4/5, 其余非 0 一律按 1 处理。
    # 普通安装保持历史行为(统一 1), 避免改变既有 CI/脚本语义。
    if [ "${UPGRADE_OPERATOR:-0}" = "1" ]; then
        case "${FAILED_RC}" in
            2|3|4|5) exit "${FAILED_RC}" ;;
            *)       exit 1 ;;
        esac
    fi
    exit 1
fi
echo -e "\033[32m✅ 一键部署流程完成(配置: ${CLUSTER_CONF})\033[0m"
echo "  配置: ${CLUSTER_CONF}"
echo "  本次执行: ${RUN_STEPS[*]}"
echo "  完整日志: ${LOG_FILE:-<未保存, 可用 pipe 保存>}"
echo "  SSH 密钥:   ${SSH_KEY_NAME:-cubestack_k8s}"
echo "  Kubeconfig: ${KUBESPRAY_INV_DIR}/artifacts/admin.conf"
echo "              用法: kubectl --kubeconfig=${KUBESPRAY_INV_DIR}/artifacts/admin.conf get nodes"
_SHOW_PW_STATE="<未设置>"; [ -n "${SSH_DEFAULT_PASSWORD:-}" ] && _SHOW_PW_STATE="<已设置>"
echo "  管理凭证:   无 kubeadmin 密码, 管理员权限=admin.conf(客户端证书); 节点 SSH 默认密码: ${_SHOW_PW_STATE}"
unset _SHOW_PW_STATE
# 服务暴露方式醒目提示: 当前模式(metallb / nodeport)+ 各自注意事项
_C_BOLD="\033[1m"; _C_YELLOW="\033[33m"; _C_GREEN="\033[32m"; _C_OFF="\033[0m"
_NIP="$(first_node_ip 2>/dev/null || echo '<节点IP>')"
if [ "${SERVICE_EXPOSE_MODE:-metallb}" = "nodeport" ]; then
    echo -e "${_C_BOLD}${_C_YELLOW}⚠ 服务暴露方式: 当前为 NodePort 模式(SERVICE_EXPOSE_MODE=nodeport, 未部署 MetalLB)${_C_OFF}"
    echo "  访问入口 = 任意节点 IP + NodePort(自动取集群第一个节点 IP: ${_NIP}, 跨节点自动转发):"
    echo "  ⚠ NodePort 注意事项:"
    echo "               · 端口默认 30000-32767, 超出需改 kube-apiserver --service-node-port-range"
    echo "               · 无固定 VIP, 入口=单节点 IP, 节点重启/换 IP 后入口会变(部署时自动取新 IP)"
    echo "               · 对外服务用单节点 IP 有单点风险; 需要固定入口或生产环境请改用 MetalLB"
    echo "                 (SERVICE_EXPOSE_MODE=metallb, 需提供同网段空闲的 METALLB_POOL)"
else
    echo -e "${_C_BOLD}${_C_GREEN}✅ 服务暴露方式: 当前为 MetalLB LoadBalancer 模式(SERVICE_EXPOSE_MODE=metallb, 生产默认)${_C_OFF}"
    echo "  访问入口 = LoadBalancer VIP(ingress 经各自 LoadBalancer VIP)"
    echo "  ⚠ MetalLB 注意事项:"
    echo "               · METALLB_POOL 必须与节点同网段、不含网络/广播地址(.0/.255), 且地址空闲"
    echo "               · 地址池建议 >1 个地址, 否则新建 LoadBalancer 可能无 VIP 可分配(verify_metallb 会校验)"
    echo "               · 改池后需重跑 tools/k8s/sync-kubespray-config.sh 并重新 apply 池 CR 再验证"
    echo "               · 测试环境无空闲地址时可用 nodeport(SERVICE_EXPOSE_MODE=nodeport)"
fi
# registry 入口独立于全局暴露模式(默认 NodePort, 不占 MetalLB VIP)
if [ "${REGISTRY_SERVICE_TYPE:-nodeport}" = "nodeport" ]; then
    echo "  registry 入口: http://${_NIP}:${REGISTRY_NODEPORT:-31148}/ (NodePort, 默认; 与 SERVICE_EXPOSE_MODE 解耦)"
else
    echo "  registry 入口: http://${REGISTRY_IP:-<自动派生>}:${REGISTRY_PORT:-5000}/ (${REGISTRY_SERVICE_TYPE})"
fi
# CubeStack Web UI(Envoy Gateway; 所有模块/镜像推送完成后动态发现)
# 平台 operator 现由版本树 modules/deploy.sh 部署(platform_modules 适配层), RUN_STEPS
# 不再包含平台 operator 模块。仅当私有平台安装器确实存在时才探测 UI, 避免公共发布树
# (无 modules/)白白等待 30s 并打印误导性提示。
# 版本树 operator 模块自 release 5e51861 起 DEFAULT:1 且内联默认 enabled=true(不再由
# cubestack-operator.conf 提供默认), 因此这里缺省也按 true —— 只有显式 false 才跳过探测,
# 与私有层的实际部署口径一致。
_platform_deploy="${CUBESTACK_PLATFORM_MODULES_DIR:-${REPO_ROOT}/deployments/modules}/deploy.sh"
if [ "${CUBESTACK_OPERATOR_ENABLED:-true}" = "true" ] \
   && [[ " ${RUN_STEPS[*]:-} " == *" platform_modules "* ]] \
   && [ -f "${_platform_deploy}" ]; then
    _ui_out="$(KUBESPRAY_INV_DIR="${KUBESPRAY_INV_DIR:-}" bash "${SCRIPT_DIR}/tools/k8s/cubestack-ui-url.sh" --wait 30 2>/dev/null || true)"
    if [ -n "${_ui_out}" ]; then
        echo "${_ui_out}"
    else
        echo "  CubeStack Web UI: 尚未发现(Envoy Gateway/HTTPRoute 可能尚未就绪; 稍后重跑: bash ${SCRIPT_DIR}/tools/k8s/cubestack-ui-url.sh)"
    fi
fi
# NVIDIA GPU Operator: 宿主机 nvidia-smi 路径提示(用户要求放在安装末尾/Portal 链接附近)。
# 仅本次计划含 nvidia_gpu 且开关启用时提示; 容器化驱动的有卡节点由模块 [6.7/6] 写入该 shim,
# 原生驱动(pre-installed)节点直接用系统自带的 nvidia-smi。
if [ "${NVIDIA_GPU_OPERATOR_ENABLED:-true}" = "true" ] \
   && [[ " ${RUN_STEPS[*]:-} " == *" nvidia_gpu "* ]]; then
    echo "  nvidia-smi:   宿主机默认路径 /usr/local/nvidia/bin/nvidia-smi(登录 shell 已在 PATH; 非登录 shell 用绝对路径; 容器化驱动的有卡节点)"
fi
echo "  下一步: 扩容用 --with-scale; 立即部署单个用 --steps metax_gpu,ceph(...); 启用并部署用 --enable ...; 验证用 --steps verify"

# ★ 外部 Ceph 接入信息(用户要求: 放安装末尾总结; 仅集群内 Ceph 且本次执行过暴露时提示)
#   03_ceph_csi 已打印/导出, 此处收敛到"文件路径 + 单行入口", 不再重复打印含 key 的全文。
#   ⚠ 2026-09-11(用户要求): CEPH_MODE=external 时是**消费方**, 不导出自身接入配置 ——
#   跳过整段(否则会误导打印"已导出 external-ceph.env"; 该文件是提供方拷来的真实文件,
#   导出/覆盖会毁掉官方导入路径的输入)。
if [ "${CEPH_MODE:-internal}" = "internal" ] && [ -f "${REPO_ROOT}/deployments/config/external-ceph-self-define-access.conf" ]; then
    echo -e "${_C_BOLD}${_C_GREEN}★ 外部 ceph-csi operator 接入信息(完整配置在文件里):${_C_OFF}"
    echo "  配置路径: ${REPO_ROOT}/deployments/config/external-ceph-self-define-access.conf"
    echo "              拷贝到目标集群 cluster.conf 设 CEPH_MODE=external 即可接入;"
    echo "              含 CEPH_MONITORS / CEPH_FSID / RBD(user+key+pool) / CephFS(user+key+fs) / RGW 端点"
    echo "              入口(模式=${SERVICE_EXPOSE_MODE:-metallb}: nodeport→IP+规律NodePort / metallb→VIP+Ceph原生端口6789):"
    echo "              $(grep '^CEPH_MONITORS=' "${REPO_ROOT}/deployments/config/external-ceph-self-define-access.conf" 2>/dev/null | cut -d= -f2- | tr -d '\"')"
    echo "  一键查看: cat ${REPO_ROOT}/deployments/config/external-ceph-self-define-access.conf"
    echo "  5 层自检(含外部客户端协议级测试): bash ${SCRIPT_DIR}/tools/k8s/ceph-expose-external.sh status"
    # ★ 官方导入路径(2026-09-10): env 文件导出成功时提示 —— 目标集群设 CEPH_EXTERNAL_ENV_FILE
    #   即走官方导入(health-check/STATE=Connected + 自动 RGW/S3 对象存储), 见 docs §3.4.2 路径一。
    if [ -f "${REPO_ROOT}/deployments/config/external-ceph.env" ]; then
        echo -e "${_C_BOLD}${_C_GREEN}★ 官方 external-ceph.env(推荐接入方式):${_C_OFF}"
        echo "  已导出: ${REPO_ROOT}/deployments/config/external-ceph.env"
        echo "              (含官方 CSI 双角色 secret / healthchecker / RGW admin 密钥; gitignore 勿提交)"
        echo "  目标集群用法: 把该文件拷到目标集群部署机, cluster.conf 设 CEPH_MODE=external +"
        echo "              CEPH_EXTERNAL_ENV_FILE=<路径>(或放默认目录 deployments/config/ 自动检测)→"
        echo "              全自动官方导入(STATE=Connected 健康上报 + 对象存储 S3 接入)"
    fi
fi
# ★ 2026-10-12(用户要求): 收尾健康巡检 —— 未成功运行的 Pod 仅告警(集群可达时; 不可达静默跳过)
warn_unhealthy_pods
# ★ 收尾再汇总一次"本次未部署的组件"(与计划开始时同一函数, 见 lib-module.sh):
#   防"部署全绿结束、但某组件资源根本不存在"被漏看 —— TOGGLE 关闭的模块全流程 0 行输出
#   (2026-09-17 实例: 某组件 TOGGLE=false → 模块不进计划, 事后才发现)。
print_undeployed_summary
echo "============================================="
