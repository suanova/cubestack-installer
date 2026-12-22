#!/bin/bash
# ============================================================
# MODULE: ceph
# DESC: 部署 Rook-Ceph 存储集群(CephCluster; 自动检测裸盘 + node label 选节点 + 离线镜像/包 + 安全确认);
#       CEPH_MODE=internal 且单节点拓扑时自动分发到 ceph-single-node.sh(复用同一引擎)
# PHASE: addon
# DEFAULT: 0
# REPEAT: 0
# TOGGLE: CEPH_MODE=internal,external
# UNINSTALL: 1
# REQUIRES: k8s_deploy k8s_passwordless k8s_ntp
# 说明:
#   · 断点续跑: REPEAT:0 → 安装成功写入状态; --fresh 清状态重装。
#   · 方式: Rook Operator(离线 manifest, deployments/cubestack-addon/rook, 需先联网跑
#     tools/k8s/rook-fetch-manifests.sh)+ CephCluster CR(本模块按"检测到的节点+裸盘"生成)+
#     CephBlockPool/StorageClass 在模块 ceph_csi(08)创建。
#   · 存储节点选择(需求 3): CEPH_NODES(cluster.conf, hostname 逗号分隔; 非空则优先),
#     否则按 CEPH_NODE_ROLE 从 NODES 里选(**默认 master** — 默认只装在 master 节点)。
#     ⚠ 唯一实现是 lib-common.sh 的 ceph_storage_hosts(); 不要在这里另写一份判断。
#     模块给这些节点打 node label(CEPH_NODE_LABEL, 默认 ceph-storage=rook-ceph),
#     CephCluster 的 placement/storage.nodes 只包含这些节点。
#   · master 可调度(默认): kubespray 默认给 master 打 control-plane NoSchedule taint, Rook
#     mon/osd 调度到 master 会被卡住(3 台 mon 至少需 3 台可调度节点)。本模块在部署前默认去掉
#     master 的 control-plane taint(CEPH_ENABLE_MASTER_SCHEDULE=true, 幂等), 并给 CephCluster
#     placement 加 control-plane tolerations 双保险; 恢复 taint: kubectl taint nodes <master> node-role.kubernetes.io/control-plane=:NoSchedule。
#   · 裸盘自动检测(需求 1): tools/k8s/ceph-detect-disks.sh **分类**逐节点磁盘 →
#     free(未使用裸盘)∪ ceph(上次 Ceph 占用的 OSD 盘, 按强证据判定: bluestore 签名 /
#     ceph 分区 GUID 或分区名 / ceph-* LVM 卷)生成 CephCluster CR 的 per-node devices ——
#     精确盘名而非正则, 避免误选; inuse(挂载/非 ceph 文件系统/非 ceph LVM/系统盘)与
#     mixed(同盘既有 ceph 又有别的数据)一律不进 CR、不清理。
#     显式 CEPH_DATA_DISKS 指定同样做分类校验: 任意指定盘为 inuse/mixed → 条件不足,
#     预检回退 local-path(deploy-cluster.sh); 清理工具对 inuse/mixed/未知盘永不清理
#     (即使 --force; 见 ceph-cleanup.sh)。盘名支持裸名或 /dev/<name>, 尾部斜杠会自动规范化。
#     VM 集群请确保 VM 附加数据盘(默认 3×200GB, VM_DATA_DISKS)。
#   · 安全确认(需求 2): 应用 CR 前红底醒目列出"将使用的节点 + 各节点磁盘按类分组
#     (空闲 / 上次 Ceph 占用 / 在用 / 混合)+ 判定证据"。**交互终端必询问 [Y/n]**
#     (交互终端仍保留输入机会: 不被 --yes/ASSUME_YES 豁免 —— 等待 CEPH_CONFIRM_SLEEP
#     默认 30s 无输入自动继续, 显式 n 才中止; 0=立即继续);
#     非交互环境按 CEPH_CONFIRM_SLEEP(默认 30→confirm_yes_no 自动继续,
#     0→跳过)自动通过。
#   · 节点准备: 每台存储节点加载并持久化 rbd 内核模块; 检查 lvm2 是否存在
#     (由 OS 镜像/运维预装; installer 不安装 OS 包, 缺失直接失败)。
#   · 离线镜像(需求 5): 版本树的 offline-files/kubespray/<版本>/images/,
#     与 kubespray 镜像同目录) → k8s 阶段由 cluster.yml 内置预加载 play 统一同步到节点并 ctr import。
#   · registry 后端(需求 6): REGISTRY_STORAGE_CLASS=ceph-block(见 docs/ceph-rook.md)时,
#     registry 的 PVC 改走 ceph RBD(替代 local-path); 模块设计顺序在 registry 配置之前。
#   · 参考: docs/ceph-rook.md(Rook v1.21.1 / Ceph v20.2.2 生产设计: 3 副本 host 故障域 +
#     3 mon + 2 mgr; mon/osd/mgr/toolbox 全部按 label 钉在存储节点)
# 数据源: cluster.conf (CEPH_MODE / CEPH_TOPOLOGY / CEPH_NODES / CEPH_NODE_LABEL / CEPH_* / CEPH_IMAGE_DIR /
#                       CEPH_ROOK_MANIFEST_DIR / REGISTRY_STORAGE_CLASS / NODES / SSH_KEY_NAME)
# 用法:   sudo ./deploy-cluster.sh --enable ceph  或  cluster.conf 设 CEPH_MODE=internal/external
# 单节点: CEPH_MODE=internal + CEPH_TOPOLOGY=auto(存储节点 1 台)时自动 exec
#         tools/k8s/ceph-single-node.sh(独立入口, 复用本文件 ceph_engine_main 引擎)。
# ============================================================
set -euo pipefail

# shellcheck source=lib-common.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/../../lib-common.sh"
load_config

# 卸载分支(优雅覆盖): **活态判定** —— 集群内有无 CephCluster 决定动作(不看本次配置的
# CEPH_MODE, 防"旧集群是内部 ceph、新配置切成 external"时漏清理)。
#   · 无 CephCluster → 不动(外部 ceph 的数据非本安装器资产, 绝不触碰);
#   · 有 + CEPH_PRE_CLEANUP_EXISTING=true(默认) → 完整官方安全序(停消费者→unmap→销毁);
#   · 有 + false(恢复/认领路径) → 保留模式(--keep-pvcs): 只停消费者, 不删 PVC/不 unmap, **保留数据**。
# ⚠ 位于 TOGGLE 检查之前; ceph-cleanup.sh 自带 load_config/init。
ceph_engine_uninstall() {
    init_remote_kubectl || exit 1
    _cns="${CEPH_NAMESPACE:-rook-ceph}"
    _cc="$( (SSH "${K} -n ${_cns} get cephcluster --no-headers 2>/dev/null") || true)"
    if [ -z "${_cc}" ]; then
        say "  ceph: 集群内无 CephCluster(未装/internal 已删/external 模式), 跳过"
        exit 0
    fi
    # ★ 2026-10-26: external CephCluster(rook-ceph-external, spec.external.enable=true)
    #   是**外部 Ceph 的接入声明**, 不是本安装器创建的存储集群。ceph_csi 的官方导入路径
    #   会 apply cluster-external.yaml 创建它; 覆盖安装时绝不能把它当 internal 旧集群
    #   执行 --delete-cluster(否则会删外部 CR/依赖 CR, 甚至触发 Rook 擦盘流程)。
    _cc_ext_rows="$( (SSH "${K}" -n "${_cns}" get cephcluster \
        -o custom-columns=NAME:.metadata.name,EXT:.spec.external.enable --no-headers 2>/dev/null) || true )"
    _cc_ext="$(printf '%s\n' "${_cc_ext_rows}" | awk '$2=="true"{print $1}' | tr '\n' ' ')"
    if [ -n "${_cc_ext}" ]; then
        say "  ceph: 检测到 external CephCluster(${_cc_ext}) → 外部 Ceph 非本安装器资产, 跳过销毁"
        if [ "${CEPH_CLEANUP_ALLOW_EXTERNAL:-0}" = "1" ]; then
            warn "  CEPH_CLEANUP_ALLOW_EXTERNAL=1 → 继续销毁(危险: 可能破坏外部 Ceph 接入)"
        else
            warn "  如需清理集群内 internal CephCluster, 请先手工处理 external CR; 或显式 CEPH_CLEANUP_ALLOW_EXTERNAL=1(危险)"
            exit 0
        fi
    fi
    if [ "${CEPH_PRE_CLEANUP_EXISTING:-true}" = "true" ]; then
        say "  ceph: 完整安全序卸载(停消费者→unmap→删集群; OSD 数据销毁)"
        _cu_rc=0
        bash "${SCRIPT_DIR}/tools/k8s/ceph-cleanup.sh" --delete-cluster || _cu_rc=$?
        if [ "${_cu_rc}" -eq 3 ]; then
            # 平台数据保护: 卸载路径同样不得降级为 warn 后继续(优雅覆盖会进入 k8s reset)。
            err "  ceph: 平台数据保护拒绝销毁 Ceph(检测到平台数据 PVC 或无法确认) —— 中止卸载, 未做任何修改"
            err "  升级请使用 deploy-cluster.sh --upgrade-operator; 确认要销毁数据请显式加: --destroy-platform-data"
            exit 3
        elif [ "${_cu_rc}" -ne 0 ]; then
            warn "  ceph 卸载未完全收敛(擦盘兜底交给重装路径 7a)"
        fi
        unset _cu_rc
    else
        say "  ceph: CEPH_PRE_CLEANUP_EXISTING=false → 保留模式: 只停消费者, 不删 PVC/不 unmap(PVC 与集群数据全部保留; 恢复/认领路径)"
        bash "${SCRIPT_DIR}/tools/k8s/ceph-cleanup.sh" --stop-consumers --keep-pvcs \
            || warn "  ceph 停消费者未完全收敛(继续)"
    fi
    exit 0
}

# ---------------- Ceph 根盘空间 / mon_data_avail_warn 纯函数(便于离线回归) ----------------
# 根盘可用 GiB + 可用百分比解析(与 Ceph mon statfs 的 bavail/blocks 口径一致)
# 用法: ceph_root_avail_parse <total_mb> <avail_mb> → 输出 "<free_gib> <avail_pct>"(各一位小数)
# 返回: 0=成功; 2=输入非法/total<=0
ceph_root_avail_parse() {
    local _total_mb="${1:-}" _avail_mb="${2:-}"
    case "${_total_mb}" in ''|*[!0-9]*) return 2 ;; esac
    case "${_avail_mb}" in ''|*[!0-9]*) return 2 ;; esac
    [ "${_total_mb}" -gt 0 ] 2>/dev/null || return 2
    awk -v t="${_total_mb}" -v a="${_avail_mb}" \
        'BEGIN{printf "%.1f %.1f", a/1024, (a*100)/t}'
}

# Ceph mon_data_avail_warn 有效值(百分比整数 0-99)
# 用法: ceph_mon_data_avail_warn_effective <显式值> <拓扑 single|multi>
#   显式非空 → 校验并使用; 空 → single: 20, 其它: 30(Ceph 默认)
# 返回: 0=成功(打印有效值); 1=显式值非法
ceph_mon_data_avail_warn_effective() {
    local _raw="${1:-}" _topo="${2:-multi}"
    if [ -z "${_raw}" ]; then
        if [ "${_topo}" = "single" ]; then echo 20; else echo 30; fi
        return 0
    fi
    case "${_raw}" in
        *[!0-9]*) err "CEPH_MON_DATA_AVAIL_WARN 必须是 0-99 的整数: '${_raw}'"; return 1 ;;
    esac
    _raw=$((10#${_raw}))
    if [ "${_raw}" -gt 99 ]; then
        err "CEPH_MON_DATA_AVAIL_WARN 必须是 0-99 的整数: '${_raw}'"
        return 1
    fi
    echo "${_raw}"
}

# 存储节点根盘可用率预检阈值(百分比整数 1-99)
# 用法: ceph_node_min_free_pct_effective <显式值> <有效 mon_data_avail_warn>
#   显式非空 → 校验并使用; 空 → 有效 mon_data_avail_warn + 5(安全余量; 多节点默认 35, 单节点默认 25)
#   说明: 对照 Ceph mon_data_avail_warn 默认 30% 要求根盘可用率高于阈值, 避免进入 [7/8] 空等 900s。
# 返回: 0=成功(打印阈值); 1=显式值非法
ceph_node_min_free_pct_effective() {
    local _raw="${1:-}" _mon="${2:-30}" _p
    case "${_mon}" in ''|*[!0-9]*) _mon=30 ;; esac
    if [ -n "${_raw}" ]; then
        case "${_raw}" in *[!0-9]*) err "CEPH_NODE_MIN_FREE_PCT 必须是 1-99 的整数: '${_raw}'"; return 1 ;; esac
        _raw=$((10#${_raw}))
        if [ "${_raw}" -lt 1 ] || [ "${_raw}" -gt 99 ]; then
            err "CEPH_NODE_MIN_FREE_PCT 必须是 1-99 的整数: '${_raw}'"
            return 1
        fi
        echo "${_raw}"
        return 0
    fi
    _p=$(( _mon + 5 ))
    [ "${_p}" -gt 99 ] && _p=99
    echo "${_p}"
}

# ---------------- 共享 Rook-Ceph 部署引擎 ----------------
# 多节点(02 模块自身)与单节点(tools/k8s/ceph-single-node.sh)共用同一套引擎:
#   · 单节点脚本设置 profile(mon=1/mgr=1/size=1/CEPH_MIN_NODES=1)后
#     CUBESTACK_CEPH_ENGINE_ONLY=1 source 本文件, 再调用 ceph_engine_main;
#   · 引擎只依赖 CEPH_MODE / CEPH_MON_COUNT / CEPH_MGR_COUNT / CEPH_POOL_REPLICAS /
#     CEPH_MIN_NODES 等变量, 不假设节点数量 —— 单/多节点差异全部由调用方参数化,
#     不存在两份会漂移的部署逻辑。
ceph_engine_main() {
init_remote_kubectl || exit 1

# ★ 逐节点 SSH 公共函数(替代历史 4 处重复 NSSH() 定义): node_ssh <ip> <user> <cmd...>
#   user 传 NODE_USER / "$(ssh_user_for_ip <ip>)" 均可; 不依赖任何外层函数定义。
node_ssh() {
    local _nip="$1" _nuser="$2"
    shift 2
    ssh -i "${SSH_KEY}" ${SSH_OPTS} -o ConnectTimeout=8 \
        "${_nuser}@${_nip}" "$@"
}

# nbd 残留清理(共享: [3/8] 首防线 + [7/8] 自愈重放; 2026-10-14 实机根因)。
# 机制: ceph-volume inventory 会枚举**整机 /sys/block** 建 udev 数据; 节点上"已加载但零会话"的
#   nbd0..15 取不到 udev 数据 ⇒ 整个 ceph-volume 调用崩溃 ⇒ rook 判**全部盘**"无法确认可用"
#   ⇒ 0 OSD、HEALTH_WARN 永不 OK(实机: 192.0.2.214 集群)。卸载后同一套盘点立刻成功。
# ⚠ 黑名单只挡别名自动加载, **挡不住显式 modprobe**(实机: 清理后 nbd 在一小时后又被载入)——
#   故 [7/8] 自愈时必须**重放本清理**再重建 prepare。
# 安全口径: 仅当 nbd 零引用(/sys/module/nbd/refcnt=0, 无活跃会话)才卸载 + 持久黑名单;
#   有引用/refcnt 不可读 → 只告警不动(防误伤真实 nbd 用户)。
# 输出: CLEARED(=模块已加载且 0 设备) / UNLOADED(=未加载但设备已消失) / IN-USE / STILL-PRESENT / ?(未知)
_ceph_nbd_clear_one() {  # <ip> <user>
    # 2026-10-19 根因(加深): CSI RBD nodeplugin 会**在容器内显式 modprobe nbd** —— 容器里的
    #   modprobe 读不到宿主机 /etc/modprobe.d, 所以宿主机 `install nbd /bin/false` 挡不住它。
    #   即使先卸载, CSI 也会在 OSD prepare 前把 nbd 重新载入并生成 /dev/nbd0..15,
    #   ceph-volume inventory 扫到即崩溃 → 0 OSD(实机 23:14 CSI 启动 → 23:16 prepare 失败)。
    #   可靠做法: 以 **nbds_max=0** 预载 nbd(模块在、但零设备)。CSI 的 modprobe 见已加载
    #   即 no-op, 不会再生成 /sys/block/nbd*; OSD 就绪后由 _ceph_nbd_restore_one 恢复默认设备。
    ( (node_ssh "$1" "$2" "bash -s" <<'NBD_CLEAR_EOF'
set -u
conf=/etc/modprobe.d/blacklist-nbd.conf
printf 'blacklist nbd\ninstall nbd /bin/false\n' | sudo tee "${conf}" >/dev/null 2>&1 || true
if lsmod | grep -q '^nbd '; then
    rc="$(cat /sys/module/nbd/refcnt 2>/dev/null || echo "?")"
    if [ "${rc}" != "0" ]; then echo IN-USE; exit 0; fi
    sudo modprobe -r nbd 2>/dev/null || true
fi
sudo rm -f /dev/nbd* 2>/dev/null || true
# 临时移开 install 规则才能载入(它会令 modprobe 直接返回 1)
sudo mv "${conf}" "${conf}.nbd-clear" 2>/dev/null || true
sudo modprobe nbd nbds_max=0 >/dev/null 2>&1
_mrc=$?
sudo mv "${conf}.nbd-clear" "${conf}" 2>/dev/null || true
if ls /sys/block/nbd* >/dev/null 2>&1; then
    echo STILL-PRESENT
elif [ "${_mrc}" = "0" ] || lsmod | grep -q '^nbd '; then
    echo CLEARED
else
    echo UNLOADED
fi
NBD_CLEAR_EOF
) )
}

# OSD 就绪后恢复 nbd 默认设备(CSI RBD 的 krbd 需要 /dev/nbd*)。
# 只撤掉本工具的临时黑名单并重载; 有活跃会话(refcnt!=0)时不动。
# 输出: RESTORED / IN-USE / RESTORE-FAIL
_ceph_nbd_restore_one() {  # <ip> <user>
    ( (node_ssh "$1" "$2" "bash -s" <<'NBD_RESTORE_EOF'
set -u
conf=/etc/modprobe.d/blacklist-nbd.conf
if lsmod | grep -q '^nbd '; then
    rc="$(cat /sys/module/nbd/refcnt 2>/dev/null || echo "?")"
    if [ "${rc}" != "0" ]; then echo IN-USE; exit 0; fi
    sudo modprobe -r nbd 2>/dev/null || true
fi
sudo rm -f /dev/nbd* 2>/dev/null || true
sudo rm -f "${conf}" "${conf}.nbd-clear" 2>/dev/null || true
sudo modprobe nbd >/dev/null 2>&1
_rc=$?
if [ "${_rc}" = "0" ] && ls /sys/block/nbd0 >/dev/null 2>&1; then
    echo RESTORED
else
    echo RESTORE-FAIL
fi
NBD_RESTORE_EOF
) )
}

# ---------------- 派生变量(全部来自 cluster.conf) ----------------
CEPH_NAMESPACE="${CEPH_NAMESPACE:-rook-ceph}"
CEPH_VERSION="${CEPH_VERSION:-v20.2.2}"
CEPH_MON_COUNT="${CEPH_MON_COUNT:-3}"
# ★ 2026-09-24: mgr 默认 2(active + standby)。原来写死 1 —— 单 mgr 是**滚动单点**:
#   它所在节点一挂/被排空, 集群就进 "no active mgr"(dashboard/模块/PG autoscaler 全停摆,
#   且重新调度+选举期间 ceph -s 一直 HEALTH_WARN)。mgr 很轻(几十 MB~百 MB), 1→2 成本可忽略。
#   两个 mgr 都会被 placement.mgr 钉在存储节点上(见下方 CR 生成), 用 CEPH_MGR_COUNT 可覆盖。
CEPH_MGR_COUNT="${CEPH_MGR_COUNT:-2}"
CEPH_POOL_REPLICAS="${CEPH_POOL_REPLICAS:-3}"
CEPH_POOL_MIN_SIZE="${CEPH_POOL_MIN_SIZE:-2}"
# 池副本参数必须先校验再参与判断: REPLICAS=0 会让"OSD 数 < 副本数"恒为假, 放行 0-OSD 集群;
# MIN_SIZE>REPLICAS 是无效组合(Ceph 要求 1 <= min_size <= size)。
case "${CEPH_POOL_REPLICAS}" in ''|*[!0-9]*) err "CEPH_POOL_REPLICAS 必须是正整数: '${CEPH_POOL_REPLICAS}'"; exit 1 ;; esac
[ "${CEPH_POOL_REPLICAS}" -ge 1 ] || { err "CEPH_POOL_REPLICAS 必须 >=1(当前 ${CEPH_POOL_REPLICAS})"; exit 1; }
case "${CEPH_POOL_MIN_SIZE}" in ''|*[!0-9]*) err "CEPH_POOL_MIN_SIZE 必须是正整数: '${CEPH_POOL_MIN_SIZE}'"; exit 1 ;; esac
[ "${CEPH_POOL_MIN_SIZE}" -ge 1 ] || { err "CEPH_POOL_MIN_SIZE 必须 >=1(当前 ${CEPH_POOL_MIN_SIZE})"; exit 1; }
[ "${CEPH_POOL_MIN_SIZE}" -le "${CEPH_POOL_REPLICAS}" ] || {
    err "CEPH_POOL_MIN_SIZE(${CEPH_POOL_MIN_SIZE}) 不能大于 CEPH_POOL_REPLICAS(${CEPH_POOL_REPLICAS})"; exit 1; }
CEPH_NODE_MIN_FREE_GB="${CEPH_NODE_MIN_FREE_GB:-20}"          # 存储节点根盘最小可用空间(GiB); 低于此值/有 DiskPressure 时预检失败
CEPH_MON_DATA_AVAIL_WARN="${CEPH_MON_DATA_AVAIL_WARN:-}"      # Ceph mon root 可用率告警阈值(%); 空=auto: single 20 / multi 30(Ceph 默认)
CEPH_NODE_MIN_FREE_PCT="${CEPH_NODE_MIN_FREE_PCT:-}"          # 存储节点根盘可用率预检阈值(%); 空=auto: 有效 mon_data_avail_warn + 5
CEPH_CLEAN_STALE_LOCAL_PATH="${CEPH_CLEAN_STALE_LOCAL_PATH:-true}"  # true(默认)=预检时清理当前集群未引用且未挂载的 /opt/local-path-provisioner/pvc-*(旧集群残留); false=只告警并失败
CEPH_TOOLBOX_WAIT_SECONDS="${CEPH_TOOLBOX_WAIT_SECONDS:-300}" # toolbox ceph CLI 可用等待上限(秒)
CEPH_OSD_MEMORY_TARGET="${CEPH_OSD_MEMORY_TARGET:-12}"
CEPH_NODE_LABEL="${CEPH_NODE_LABEL:-ceph-storage=rook-ceph}"
LABEL_KEY="${CEPH_NODE_LABEL%%=*}"
CEPH_IMAGE_DIR="${CEPH_IMAGE_DIR:-${OFFLINE_FILES_DIR}/images}"
CEPH_ROOK_MANIFEST_DIR="${CEPH_ROOK_MANIFEST_DIR:-${REPO_ROOT}/deployments/cubestack-addon/rook}"
CEPH_CONFIRM_SLEEP="${CEPH_CONFIRM_SLEEP:-30}"
CEPH_PRE_CLEANUP_EXISTING="${CEPH_PRE_CLEANUP_EXISTING:-true}"   # 覆盖安装: 部署前完整清空上次 ceph 所用磁盘(OSD 盘数据销毁);
                                                                 #   false=保留旧盘数据(备份/恢复由独立模块 ceph_backup 处理, 见 15_ceph_backup.sh)
_CEPH_PRE_CLEANUP=0
[ "${CEPH_PRE_CLEANUP_EXISTING}" = "true" ] && _CEPH_PRE_CLEANUP=1
TOOLS_K8S="${SCRIPT_DIR}/tools/k8s"

# 有效阈值: mon_data_avail_warn(single 默认 20 / multi 30 / 显式覆盖) 与预检可用率阈值(+5 余量)
_CEPH_MON_AVAIL_WARN_EFF="$(ceph_mon_data_avail_warn_effective "${CEPH_MON_DATA_AVAIL_WARN:-}" "${CEPH_TOPOLOGY_EFFECTIVE:-multi}")" || exit 1
_CEPH_NODE_MIN_FREE_PCT_EFF="$(ceph_node_min_free_pct_effective "${CEPH_NODE_MIN_FREE_PCT:-}" "${_CEPH_MON_AVAIL_WARN_EFF}")" || exit 1

# 1) 候选 ceph 节点(hostname 列表) —— 选择规则统一在 lib-common 的 ceph_storage_hosts():
#    CEPH_NODES 显式 > CEPH_NODE_ROLE(默认 master, 即默认只装在 master 节点)
CEPH_NODES="${CEPH_NODES:-}"
CEPH_NODE_HOSTS=()
while IFS= read -r _h; do
    [ -n "${_h}" ] && CEPH_NODE_HOSTS+=("${_h}")
done < <(ceph_storage_hosts)
unset _h
[ "${#CEPH_NODE_HOSTS[@]}" -ge 1 ] || { err "未找到候选存储节点(检查 NODES / CEPH_NODES / CEPH_NODE_ROLE)"; exit 1; }

# ★ 节点<3 不建集群内 CephCluster(mon 需 3 节点法定人数, allowMultiplePerNode=false):
#   置 _CEPH_SKIP_CLUSTER=1 → 跳过 CephCluster CR 创建/等待(下方 [6/8]/[7/8] 分支);
#   csi-operator 仍按需安装(可连外部 Ceph: cluster.conf 设 CEPH_EXTERNAL_MONITORS)。
CEPH_MIN_NODES="${CEPH_MIN_NODES:-3}"
_CEPH_SKIP_CLUSTER=0
# ★ CEPH_MODE=external(外部 Ceph 接入) → 不创建集群内 CephCluster, 仅部署 operator/csi-operator,
#   由 ceph_csi 模块经 CephConnection 连外部集群。兼容旧配置: 仅设 CEPH_EXTERNAL_MONITORS 时
#   load_config 已把 CEPH_MODE 归一化为 external。
if [ "${CEPH_MODE:-internal}" = "external" ]; then
    say "CEPH_MODE=external → 不创建集群内 CephCluster(由 ceph_csi 模块接入外部 Ceph: ${CEPH_MONITORS:-<未配置>})"
    _CEPH_SKIP_CLUSTER=1
    # ★ 2026-09-10: external-ceph.env 检测 + 警告(部署前提示, 目标"一次性部署成功")
    #   · CEPH_EXTERNAL_ENV_FILE 未显式设置时探测默认目录 deployments/config/external-ceph.env;
    #   · 文件缺失 → 红底警告 + [Y/n] 确认(CEPH_ENV_CONFIRM_SLEEP=0 可跳过)——
    #     未检测到该文件, 部署可能失败(官方导入路径硬依赖; 手填路径不受影响但无健康上报/对象存储)。
    _EXT_ENV_FILE="${CEPH_EXTERNAL_ENV_FILE:-${REPO_ROOT}/deployments/config/external-ceph.env}"
    if [ -n "${CEPH_EXTERNAL_ENV_FILE:-}" ] || [ -f "${_EXT_ENV_FILE}" ]; then
        [ -f "${_EXT_ENV_FILE}" ] && say "  检测到 external-ceph.env: ${_EXT_ENV_FILE}(ceph_csi 将走官方导入路径)" \
            || warn "  CEPH_EXTERNAL_ENV_FILE=${CEPH_EXTERNAL_ENV_FILE} 不存在(ceph_csi 将回退手填路径)"
    else
        warn "  ⚠ 未检测到 external-ceph.env(默认路径: ${_EXT_ENV_FILE})"
        warn "    请先把提供方导出的 external-ceph.env 放到该路径(A 侧部署完自动导出; 或手工拷贝)"
        warn "    没有该文件, ceph_csi 外部接入可能部署失败(官方导入路径硬依赖; 手填 CEPH_MONITORS 等仍可用但无健康上报)"
        # ★ 2026-09-11: deploy-cluster.sh 部署开始前已确认过(CEPH_EXT_ENV_CONFIRMED=1)时
        #   不重复确认(仅保留告警), 避免整轮部署中同一确认出现两次; 单独 --steps ceph 仍会提示。
        if [ "${CEPH_EXT_ENV_CONFIRMED:-0}" != "1" ]; then
            _ENV_SLEEP="${CEPH_ENV_CONFIRM_SLEEP:-60}"
            if [ "${_ENV_SLEEP}" -gt 0 ] 2>/dev/null; then
                confirm_yes_no "未检测到 external-ceph.env, 仍要继续部署(建议先放好文件后重跑)?" 1 \
                    || { err "已取消: 请先放入 external-ceph.env 或配置 CEPH_MONITORS 后重跑"; exit 1; }
            fi
            unset _ENV_SLEEP
        fi
    fi
    unset _EXT_ENV_FILE _ENV_SLEEP
elif [ "${#CEPH_NODE_HOSTS[@]}" -lt "${CEPH_MIN_NODES}" ]; then
    warn "存储节点仅 ${#CEPH_NODE_HOSTS[@]} 台(<${CEPH_MIN_NODES}), 不创建集群内 CephCluster(mon 法定人数不足)"
    warn "  可选: ① 增加存储节点至 ≥${CEPH_MIN_NODES}; ② 或设 CEPH_MODE=external 连接外部 Ceph(见 docs/ceph-rook.md)"
    _CEPH_SKIP_CLUSTER=1
fi

# 前置: rook manifest 必须就绪(联网机已 fetch); 缺失给指引
[ -f "${CEPH_ROOK_MANIFEST_DIR}/operator.yaml" ] && [ -f "${CEPH_ROOK_MANIFEST_DIR}/csi-operator.yaml" ] || {
    err "Rook manifest 缺失: ${CEPH_ROOK_MANIFEST_DIR}(缺 operator.yaml/csi-operator.yaml)。请先联网执行 tools/k8s/rook-fetch-manifests.sh(默认 Rook ${ROOK_VERSION:-v1.21.1})后拷到部署机"
    exit 1
}

# 前置: lvm2 由 OS 镜像/运维预装; installer 只检查, 不安装。
#   存储节点缺 lvm2 时在下方 4b 硬失败, 避免"看起来部署成功、OSD 因无 lvm 无法激活"。

# ★ external 模式(CEPH_MODE=external): 不涉及本地裸盘/覆盖确认, 跳过裸盘选择与安全确认段;
#   仅 internal(集群内 Rook-Ceph)需要。operator/csi-operator 部署仍执行(供 CephConnection 使用)。
if [ "${CEPH_MODE:-internal}" != "external" ]; then
# 显式 CEPH_NODES/CEPH_DATA_DISKS 先做格式/节点名校验: 防止节点间误用逗号被静默解析成
# "第一个节点拥有全部盘、其余节点无盘"(2026-10-26 实机)。
ceph_validate_explicit_config || exit 1
# ---------------- 2) 裸盘选择(显式指定 或 自动检测) ----------------
# 需求: 裸盘可在 cluster.conf 显式指定(CEPH_DATA_DISKS); 未指定则自动检测。
#   explicit 格式: "hostname:盘名1,盘名2;hostname2:盘名3" —— hostname 可省略(无 ':' → 应用到全部存储节点,
#   不同环境盘名不同, 如 VM 为 /dev/vdb,/dev/vdc,/dev/vdd、裸金属为 /dev/sdb,/dev/sdc 时, 全节点同规格写法最省);
#   盘名可带或不带 /dev/ 前缀(自动补全)。
declare -A NODE_DISKS
# 分类结果原始 TSV(<设备>\t<分类>\t<证据>), 供确认屏按类分组显示 —— 旧版只有一个"裸盘"列表,
# 上次 Ceph 占用的盘被判为"在用"后无处显示, 屏幕上只剩 <未检测到>, 人工无从判断。
declare -A NODE_TSV
if [ -n "${CEPH_DATA_DISKS:-}" ]; then
    say "[1/8] 使用 cluster.conf 显式指定裸盘(CEPH_DATA_DISKS), 跳过自动检测..."
    # 两轮: 先处理"具体节点"条目(hostname:盘), 再处理"全部节点"条目(无 hostname)——
    # 使 hostname 条目优先, 不会被全节点条目覆盖(顺序无关)。
    _ALL_DISKS=""
    while IFS=';' read -ra _grp; do
        for _g in "${_grp[@]}"; do
            [ -z "${_g}" ] && continue
            _hn="${_g%%:*}"; _ds="${_g#*:}"
            [ -z "${_hn}" ] || [ "${_hn}" = "${_ds}" ] && { _ALL_DISKS="${_ALL_DISKS:+${_ALL_DISKS};}${_g}"; continue; }
            _norm=""
            for _d in ${_ds//,/ }; do            # 盘名规范化: 裸名补 /dev/, 去尾部斜杠
                _dn="$(ceph_norm_dev "${_d}")" \
                    || { err "CEPH_DATA_DISKS 非法盘名: ${_d}(节点 ${_hn})"; exit 1; }
                _norm="${_norm:+${_norm},}${_dn}"
            done
            NODE_DISKS["${_hn}"]="${_norm}"
        done
    done <<< "${CEPH_DATA_DISKS}"
    # 第二轮: "全部节点"条目(无 hostname), 仅填充尚未指定的节点
    while IFS=';' read -ra _grp; do
        for _g in "${_grp[@]}"; do
            [ -z "${_g}" ] && continue
            _hn="${_g%%:*}"; _ds="${_g#*:}"
            [ -z "${_hn}" ] || [ "${_hn}" = "${_ds}" ] || continue
            _norm=""
            for _d in ${_ds//,/ }; do
                _dn="$(ceph_norm_dev "${_d}")" \
                    || { err "CEPH_DATA_DISKS 非法盘名: ${_d}(全节点条目)"; exit 1; }
                _norm="${_norm:+${_norm},}${_dn}"
            done
            for _h2 in "${CEPH_NODE_HOSTS[@]}"; do
                [ -n "${NODE_DISKS[${_h2}]:-}" ] || NODE_DISKS["${_h2}"]="${_norm}"
            done
        done
    done <<< "${CEPH_DATA_DISKS}"
else
    # auto 策略: 逐存储节点**分类**磁盘(空闲裸盘 + 上次 Ceph 占用盘; 排除系统盘/在用盘)
    # ★ 2026-09-24: 旧版只取"未使用裸盘" → 上次 Ceph 用的**分区/LVM 型** OSD 盘被判为"在用"
    #   而漏选, 于是重装时那几台节点显示"未检测到可用裸盘"(清理工具也清不到它们, 等于空转)。
    #   现按分类取 free ∪ ceph: ceph 类由本模块 7a 清空后复用(覆盖安装)或直接交给 Rook 认领
    #   (保留数据模式); inuse/mixed 一律不进 CR、不清理。
    say "[1/8] 分类存储节点磁盘(空闲裸盘 + 上次 Ceph 占用盘; tools/k8s/ceph-detect-disks.sh)..."
    DETECT_ARGS=()
    for _hn in "${CEPH_NODE_HOSTS[@]}"; do DETECT_ARGS+=(--node "${_hn}"); done
    # 保留 stderr(不 2>/dev/null): detect 对"节点 SSH 失败/无裸盘"的 warn 必须可见, 否则人工无法判断检测是否可信
    DETECT_OUT="$(bash "${TOOLS_K8S}/ceph-detect-disks.sh" "${DETECT_ARGS[@]}" -m --classify)" || true
    if [ -z "${DETECT_OUT}" ]; then
        warn "  自动检测未返回结果; 若 VM 集群请确认 VM_DATA_DISKS>0 且已重建/附加数据盘; 可显式设 CEPH_DATA_DISKS 指定盘"
    fi
    while IFS=$'\t' read -r _hn _dev _cls _ev; do
        [ -n "${_hn}" ] && [ -n "${_dev}" ] || continue
        _dn="$(ceph_norm_dev "${_dev}")" \
            || { warn "  自动检测返回非法盘名, 已忽略: ${_hn} ${_dev}"; continue; }
        _dev="${_dn}"
        NODE_TSV["${_hn}"]="${NODE_TSV[${_hn}]:-}${_dev}"$'\t'"${_cls}"$'\t'"${_ev}"$'\n'
        case "${_cls}" in
            free|ceph)  NODE_DISKS["${_hn}"]="${NODE_DISKS[${_hn}]:-}${NODE_DISKS[${_hn}]:+,}${_dev}" ;;
        esac
    done <<< "${DETECT_OUT}"
fi
# 至少一个节点有盘才继续; 否则明确报错(避免生成无 OSD 集群)
_HAS_DISK=0
for _hn in "${CEPH_NODE_HOSTS[@]}"; do [ -n "${NODE_DISKS[${_hn}]:-}" ] && _HAS_DISK=1; done
if [ "${_HAS_DISK}" != "1" ]; then
    # 日志列出当前各节点磁盘与占用分类/证据(便于判断为何没选出裸盘)
    if [ -n "${DETECT_OUT:-}" ]; then
        warn "  当前磁盘分类(节点: 设备[分类: 证据]):"
        while IFS=$'\t' read -r _hn2 _dev2 _cls2 _ev2; do
            [ -n "${_hn2}" ] || continue
            warn "    ${_hn2}: ${_dev2} [${_cls2}] ${_ev2}"
        done <<< "${DETECT_OUT}"
    fi
    err "所有存储节点均未指定/检测到裸盘; 请显式设 CEPH_DATA_DISKS(\"hostname:盘名,盘名\", 或省略 hostname 应用到全部节点)或先为节点附加数据盘"
    exit 1
fi

# 每个存储节点都必须有盘: 否则该节点不会创建 OSD, 且旧 7a 清理循环会因
# NODE_DISKS[无盘节点] 未定义在 set -u 下直接 unbound variable(2026-11-11 实机:
# master01 .190 无数据盘, 盘在 worker01 .36; OSD 只剩 master02/03 → 2 OSD < 副本 3)。
# 这里在清盘前 fail-fast, 并给出"换 CEPH_NODES / 挂盘 / 少副本"三条处置。
_DISK_NODES=0
_NO_DISK_NODES=()
for _hn in "${CEPH_NODE_HOSTS[@]}"; do
    if [ -n "${NODE_DISKS[${_hn}]:-}" ]; then
        _DISK_NODES=$((_DISK_NODES + 1))
    else
        _NO_DISK_NODES+=("${_hn}")
    fi
done
if [ "${#_NO_DISK_NODES[@]}" -gt 0 ]; then
    warn "存储节点无可用裸盘: ${_NO_DISK_NODES[*]}(不会创建 OSD)"
    warn "  若并非预期: 检查 NODES 的 hostname/IP 映射, 确认数据盘已挂到存储节点(VM_DATA_DISKS>0)"
fi
# 统计可用 OSD 盘总数(自动副本参数与容量校验共用)
_OSD_TOTAL=0
for _hn in "${CEPH_NODE_HOSTS[@]}"; do
    [ -n "${NODE_DISKS[${_hn}]:-}" ] || continue
    _nd="$(printf '%s' "${NODE_DISKS[${_hn}]}" | tr ',' '\n' | grep -c . || true)"
    _OSD_TOTAL=$((_OSD_TOTAL + ${_nd:-0}))
done
# ★ 2026-11-27 自动池参数(用户目标: 尽量不手配副本):
#   - single: 按**可用 OSD 盘数**取 size=min(3,盘数), min_size=max(1,size-1), fd=osd
#     (3 盘→3/2, 2 盘→2/1, 1 盘→1/1);
#   - multi : 按**有盘存储主机数**取 size=min(3,主机数), min_size=max(1,size-1), fd=host;
#   - 用户显式 CEPH_POOL_REPLICAS/MIN_SIZE/FAILURE_DOMAIN 的项保持不变。
_auto_topo="${CEPH_TOPOLOGY_EFFECTIVE:-multi}"
if [ "${CEPH_EFF_FAILURE_DOMAIN:-host}" = "osd" ]; then
    _auto_cap="${_OSD_TOTAL}"
else
    _auto_cap="${_DISK_NODES}"
fi
if [ "${CEPH_EXPLICIT_REPLICAS:-0}" != "1" ] || [ "${CEPH_EXPLICIT_MIN_SIZE:-0}" != "1" ] \
   || [ "${CEPH_EXPLICIT_FAILURE_DOMAIN:-0}" != "1" ]; then
    if ceph_auto_pool_profile "${_auto_topo}" "${_auto_cap}"; then
        CEPH_POOL_REPLICAS="${CEPH_EFF_POOL_REPLICAS}"
        CEPH_POOL_MIN_SIZE="${CEPH_EFF_POOL_MIN_SIZE}"
        export CEPH_POOL_REPLICAS CEPH_POOL_MIN_SIZE
        say "  自动池参数: size=${CEPH_POOL_REPLICAS}/min_size=${CEPH_POOL_MIN_SIZE} 故障域=${CEPH_EFF_FAILURE_DOMAIN:-?}(依据 ${_auto_cap} 个$([ "${_auto_topo}" = "single" ] && echo "OSD 盘" || echo "有盘主机"); 显式设置项优先)"
    else
        err "  自动池参数计算失败(拓扑=${_auto_topo}, 可用资源=${_auto_cap}); 检查 CEPH_POOL_REPLICAS/MIN_SIZE/FAILURE_DOMAIN"
        err "  处置: 显式设置合法的 CEPH_POOL_REPLICAS/CEPH_POOL_MIN_SIZE, 或给存储节点增加数据盘"
        exit 1
    fi
fi
if [ "${CEPH_EFF_FAILURE_DOMAIN:-host}" = "osd" ]; then
    # 单节点/failureDomain=osd: 副本落在**本机多块盘**上 → 校验总磁盘数而非节点数。
    if [ "${_OSD_TOTAL}" -lt "${CEPH_POOL_REPLICAS}" ]; then
        err "可用 OSD 盘 ${_OSD_TOTAL} < CEPH_POOL_REPLICAS ${CEPH_POOL_REPLICAS}(failureDomain=osd): 无法创建足够 OSD"
        err "  处置: ① 给存储节点挂更多数据盘; ② 降低 CEPH_POOL_REPLICAS; ③ 改用 CEPH_MODE=external"
        exit 1
    fi
elif [ "${_DISK_NODES}" -lt "${CEPH_POOL_REPLICAS}" ]; then
    err "可用 OSD 节点 ${_DISK_NODES} < CEPH_POOL_REPLICAS ${CEPH_POOL_REPLICAS}: 无法创建足够 OSD(HEALTH_OK 不可达)"
    err "  处置(三选一):"
    err "    ① 给无盘存储节点挂数据盘后重跑;"
    err "    ② 用 CEPH_NODES 指定有盘的节点(如 CEPH_NODES=\"node1,node2,node3\");"
    err "    ③ 明确接受少副本: cluster.conf 设 CEPH_POOL_REPLICAS=${_DISK_NODES} CEPH_POOL_MIN_SIZE=1"
    exit 1
fi
unset _DISK_NODES _NO_DISK_NODES _hn _OSD_TOTAL _nd _auto_topo _auto_cap

# ---------------- 2.5) 存储节点磁盘压力/陈旧 local-path 数据预检 ----------------
# 2026-11-11 实机根因: 节点从 worker 复用为 master 后, /opt/local-path-provisioner 下残留
# 上个集群的 registry/平台组件 PV 数据(66G), 根盘 free 15G < kubelet eviction 阈值 15.58G
# → node.kubernetes.io/disk-pressure:NoSchedule。Rook 的 mon/osd placement 没有该 toleration:
#   · mon-c 被驱逐/Pending(hostNetwork, 只能回同节点);
#   · Rook 日志 "skipping creation of OSDs on nodes [master03]: placement settings do not match"
#     → master03 没有 OSD → 2 OSD < osd_pool_default_size=3 → HEALTH_WARN(TOO_FEW_OSDS)。
# 旧脚本只等 900s HEALTH_OK, 必然超时/误判。这里在部署前明确检查并给出可执行处置。
_ceph_node_root_avail() {   # <ip> <user> → 根文件系统可用 "GiB 百分比"(各一位小数); 2=无法读取
    local _raw _total_mb _avail_mb _rc=0
    _raw="$(node_ssh "$1" "$2" "df -Pm / | tail -1 | tr -s ' ' | cut -d' ' -f2,4" 2>/dev/null)" || _rc=$?
    [ "${_rc}" -eq 0 ] || return 2
    IFS=' ' read -r _total_mb _avail_mb <<< "${_raw}" || true
    ceph_root_avail_parse "${_total_mb:-}" "${_avail_mb:-}" || return 2
}

_ceph_node_has_disk_pressure() {   # <hostname> → 0=有 DiskPressure/taint; 1=无; 2=读取/解析失败
    local _js _rc=0 _prc=0
    _js="$(SSH "${K}" get node "$1" -o json 2>/dev/null)" || _rc=$?
    [ "${_rc}" -eq 0 ] || return 2
    [ -n "${_js}" ] || return 2
    printf '%s' "${_js}" | python3 -c '
import json, sys
try:
    d = json.load(sys.stdin)
except Exception:
    sys.exit(2)
conds = (d.get("status") or {}).get("conditions") or []
taints = (d.get("spec") or {}).get("taints") or []
dp = any(c.get("type") == "DiskPressure" and c.get("status") == "True" for c in conds)
tp = any(t.get("key") == "node.kubernetes.io/disk-pressure" for t in taints)
sys.exit(0 if (dp or tp) else 1)
' || _prc=$?
    case "${_prc}" in
        0|1) return "${_prc}" ;;
        *) return 2 ;;
    esac
}

_ceph_stale_local_path_is_current() {   # <pvc-uid_ns_name basename> → 0=当前集群同 UID PVC 仍存在; 1=确认不存在; 2=查询失败
    local _b="$1" _uid _ns _name _cur _msg _rc=0
    _b="${_b#pvc-}"
    IFS='_' read -r _uid _ns _name <<< "${_b}"
    [ -n "${_uid}" ] && [ -n "${_ns}" ] && [ -n "${_name}" ] || return 1
    _cur="$(SSH "${K}" -n "${_ns}" get pvc "${_name}" -o jsonpath='{.metadata.uid}' 2>/dev/null)" || _rc=$?
    if [ "${_rc}" -ne 0 ]; then
        # 失败时单独取 stderr 分类(成功路径不受 kubectl 告警输出污染)
        _msg="$(SSH "${K}" -n "${_ns}" get pvc "${_name}" -o jsonpath='{.metadata.uid}' 2>&1 >/dev/null)" || true
        case "${_msg}" in
            *NotFound*|*"not found"*) return 1 ;;   # 确认不存在 → 属于旧集群残留
            *) return 2 ;;                          # API/RBAC/SSH 失败 → 无法判断
        esac
    fi
    [ "${_cur}" = "${_uid}" ]
}

_ceph_storage_node_preflight() {
    local _hn _ip _user _free _min_gb _clean _pf_fail=0 _raw _sz _dir _stale_mb _stale_list
    local _cur_rc _free_rc _dp_rc _root_info _avail_pct _mon_warn _min_pct
    _min_gb="${CEPH_NODE_MIN_FREE_GB:-20}"
    case "${_min_gb}" in ''|*[!0-9]*) _min_gb=20 ;; esac
    _mon_warn="${_CEPH_MON_AVAIL_WARN_EFF:-}"
    if [ -z "${_mon_warn}" ]; then
        _mon_warn="$(ceph_mon_data_avail_warn_effective "${CEPH_MON_DATA_AVAIL_WARN:-}" "${CEPH_TOPOLOGY_EFFECTIVE:-multi}")" || exit 1
    fi
    _min_pct="${_CEPH_NODE_MIN_FREE_PCT_EFF:-}"
    if [ -z "${_min_pct}" ]; then
        _min_pct="$(ceph_node_min_free_pct_effective "${CEPH_NODE_MIN_FREE_PCT:-}" "${_mon_warn}")" || exit 1
    fi
    _clean="${CEPH_CLEAN_STALE_LOCAL_PATH:-true}"
    say "[1.5/8] 存储节点预检: 根盘空间/可用率(阈值 ${_min_pct}%, mon_data_avail_warn=${_mon_warn}%) / DiskPressure / 陈旧 local-path 数据 ..."
    for _hn in "${CEPH_NODE_HOSTS[@]}"; do
        _ip=""
        _user="${SSH_USER:-ubuntu}"
        for line in "${NODES[@]:-}"; do
            [ -z "${line}" ] && continue
            node_parse "${line}"
            [ "${NODE_HOSTNAME}" = "${_hn}" ] && { _ip="${NODE_IP}"; _user="${NODE_USER}"; break; }
        done
        if [ -z "${_ip}" ]; then
            err "  ${_hn}: 在 NODES 中找不到该主机, 无法执行存储预检"
            err "        检查 CEPH_NODES/CEPH_NODE_ROLE 与 NODES 的 hostname 是否一致"
            _pf_fail=1
            continue
        fi
        _root_info=""
        _free=""
        _avail_pct=""
        _free_rc=0
        _root_info="$(_ceph_node_root_avail "${_ip}" "${_user}")" || _free_rc=$?
        if [ "${_free_rc}" -ne 0 ]; then
            err "  ${_hn}: 无法读取根盘可用空间/可用率(df 失败/SSH 异常), 不能确认空间充足"
            _pf_fail=1
            continue
        fi
        read -r _free _avail_pct <<< "${_root_info}"
        _stale_mb=0
        _stale_list=""
        # du -sm 输出 "MB<TAB>path"; 只处理上个集群残留(当前集群无同 UID PVC)
        _raw="$(node_ssh "${_ip}" "${_user}" "timeout 60 sudo du -sm /opt/local-path-provisioner/pvc-*" 2>/dev/null || true)"
        while IFS=$'\t' read -r _sz _dir; do
            [ -n "${_dir}" ] || continue
            case "${_sz}" in ''|*[!0-9]*) _sz=0 ;; esac
            _cur_rc=0
            _ceph_stale_local_path_is_current "$(basename "${_dir}")" || _cur_rc=$?
            if [ "${_cur_rc}" -eq 2 ]; then
                err "  ${_hn}: 无法确认 ${_dir} 是否属于当前集群(PVC 查询失败), 跳过清理"
                _pf_fail=1
                continue
            elif [ "${_cur_rc}" -eq 0 ]; then
                continue
            fi
            _stale_mb=$((_stale_mb + _sz))
            _stale_list="${_stale_list}${_stale_list:+, }${_dir}(${_sz}MB)"
        done <<< "${_raw}"
        if [ "${_stale_mb}" -gt 0 ]; then
            if [ "${_clean}" = "true" ]; then
                warn "  ${_hn}: 发现 ${_stale_mb}MB 陈旧 local-path 数据, CEPH_CLEAN_STALE_LOCAL_PATH=true → 删除 ..."
                while IFS=$'\t' read -r _sz _dir; do
                    [ -n "${_dir}" ] || continue
                    _cur_rc=0
                    _ceph_stale_local_path_is_current "$(basename "${_dir}")" || _cur_rc=$?
                    if [ "${_cur_rc}" -eq 2 ]; then
                        err "    ${_hn}: 无法确认 ${_dir} 的 PVC 状态(查询失败), 跳过删除"
                        _pf_fail=1
                        continue
                    elif [ "${_cur_rc}" -eq 0 ]; then
                        continue
                    fi
                    # 安全门: 仍被挂载的目录绝不删除(可能是当前/外部正在使用的卷)
                    if node_ssh "${_ip}" "${_user}" "mount | command grep -qF '${_dir}'" >/dev/null 2>&1; then
                        warn "    ${_hn}: ${_dir} 仍被挂载, 跳过(不清理)"
                        continue
                    fi
                    node_ssh "${_ip}" "${_user}" "sudo rm -rf --one-file-system -- '${_dir}'" >/dev/null 2>&1 \
                        || warn "    ${_hn}: 删除失败 ${_dir}(可能被进程占用; 重启节点后重试)"
                done <<< "${_raw}"
                _free_rc=0
                _root_info="$(_ceph_node_root_avail "${_ip}" "${_user}")" || _free_rc=$?
                if [ "${_free_rc}" -ne 0 ]; then
                    err "  ${_hn}: 清理后无法读取根盘可用空间/可用率(df 失败/SSH 异常)"
                    _pf_fail=1
                    continue
                fi
                read -r _free _avail_pct <<< "${_root_info}"
            else
                err "  ${_hn}: 根盘有 ${_stale_mb}MB 陈旧 local-path 数据(上个集群残留): ${_stale_list}"
                err "        当前集群没有同 UID 的 PVC; 它会占用根盘并触发 kubelet DiskPressure → mon 被驱逐、OSD 被跳过"
                err "        处置: 设 CEPH_CLEAN_STALE_LOCAL_PATH=true 重跑 --steps ceph 自动删除,"
                err "              或手工清理: ssh <node> 'sudo rm -rf /opt/local-path-provisioner/pvc-*' (先确认无在用 PVC)"
                _pf_fail=1
            fi
        fi
        # 清理后 kubelet 需要一点时间撤 DiskPressure taint; 有界等待
        _dp_rc=0
        _ceph_node_has_disk_pressure "${_hn}" || _dp_rc=$?
        if [ "${_dp_rc}" -eq 2 ]; then
            err "  ${_hn}: 无法读取节点 DiskPressure 状态(API/SSH 查询失败), 不能确认可调度"
            _pf_fail=1
            continue
        elif [ "${_dp_rc}" -eq 0 ]; then
            for _w in $(seq 1 24); do
                _dp_rc=0
                _ceph_node_has_disk_pressure "${_hn}" || _dp_rc=$?
                [ "${_dp_rc}" -eq 0 ] || break
                sleep 5
            done
            if [ "${_dp_rc}" -eq 2 ]; then
                err "  ${_hn}: 等待期间无法读取节点 DiskPressure 状态"
                _pf_fail=1
                continue
            fi
        fi
        if [ "${_dp_rc}" -eq 0 ]; then
            err "  ${_hn}: 仍有 DiskPressure taint(node.kubernetes.io/disk-pressure)"
            err "        处理: 释放根盘空间后重跑; 排查: ssh <node> 'df -h /; sudo du -sh /opt/local-path-provisioner /var/lib/containerd /var/log'"
            _pf_fail=1
        elif [ -n "${_free}" ] && awk -v f="${_free}" -v m="${_min_gb}" 'BEGIN{exit !(f < m)}'; then
            err "  ${_hn}: 根盘可用 ${_free}GiB < 阈值 ${_min_gb}GiB(CEPH_NODE_MIN_FREE_GB)"
            err "        处理: 清理陈旧 local-path / containerd / 日志, 或扩大磁盘; 释放后重跑"
            _pf_fail=1
        elif [ -n "${_avail_pct}" ] && awk -v p="${_avail_pct}" -v m="${_min_pct}" 'BEGIN{exit !(p < m)}'; then
            err "  ${_hn}: 根盘可用率 ${_avail_pct}% < 阈值 ${_min_pct}%(有效 mon_data_avail_warn=${_mon_warn}% + 5% 安全余量; CEPH_NODE_MIN_FREE_PCT 可显式覆盖)"
            err "        当前根盘可用 ${_free}GiB; 低于阈值时 mon 会报 MON_DISK_LOW(HEALTH_WARN), 导致 [7/8] 等待 HEALTH_OK 空等 900s"
            err "        处理: 释放根盘空间(旧离线包/临时文件/日志)或扩大磁盘; 或显式设置 CEPH_MON_DATA_AVAIL_WARN(如 20)后重跑"
            _pf_fail=1
        else
            ok "  ${_hn}: 根盘可用 ${_free:-?}GiB(${_avail_pct:-?}%), 无 DiskPressure"
        fi
    done
    if [ "${_pf_fail}" = "1" ]; then
        err "Ceph 部署前预检失败: 存储节点磁盘压力/空间/可用率不足; 不进入 Ceph 部署(避免 mon 被驱逐/OSD 被跳过/MON_DISK_LOW 空等 900s)"
        exit 1
    fi
    ok "存储节点预检通过"
}
if [ "${_CEPH_SKIP_CLUSTER:-0}" != "1" ]; then
    _ceph_storage_node_preflight
    if [ "${CEPH_PREFLIGHT_ONLY:-false}" = "true" ]; then
        ok "CEPH_PREFLIGHT_ONLY=true → 预检完成, 跳过后续部署"
        exit 0
    fi
fi

# ---------------- 3) 醒目提醒 + sleep(防覆盖磁盘 double-check) ----------------
say "[2/8] 部署前安全确认 ..."
echo ""
echo -e "\033[43m\033[30m================================================================================\033[0m"
echo -e "\033[43m\033[30m ⚠⚠⚠  Ceph 集群部署确认(将使用以下节点与裸盘, 请仔细核对)      ⚠⚠⚠\033[0m"
echo -e "\033[43m\033[30m   Rook ${ROOK_VERSION:-v1.21.1} / Ceph ${CEPH_VERSION} / mon=${CEPH_MON_COUNT} / mgr=${CEPH_MGR_COUNT}\033[0m"
echo -e "\033[43m\033[30m   副本 size=${CEPH_POOL_REPLICAS} min_size=${CEPH_POOL_MIN_SIZE}(故障域 ${CEPH_EFF_FAILURE_DOMAIN:-host})\033[0m"
echo -e "\033[43m\033[30m   存储节点 label: ${CEPH_NODE_LABEL}   命名空间: ${CEPH_NAMESPACE}\033[0m"
# 确认屏用: 按分类逐行列出某节点的磁盘 + 证据(供人工核对到底动哪些盘)
_show_node_class() {   # <hostname> <分类> <标题> <颜色码>
    local _hn="$1" _want="$2" _title="$3" _color="$4" _d _c _e _list=""
    [ -n "${NODE_TSV[${_hn}]:-}" ] || return 0
    while IFS=$'\t' read -r _d _c _e; do
        [ -n "${_d}" ] || continue
        [ "${_c}" = "${_want}" ] || continue
        _list="${_list:+${_list},}${_d}"
    done <<< "${NODE_TSV[${_hn}]}"
    [ -n "${_list}" ] || return 0
    echo -e "${_color}   · ${_hn}  ${_title}: ${_list}\033[0m"
    while IFS=$'\t' read -r _d _c _e; do
        [ -n "${_d}" ] || continue
        [ "${_c}" = "${_want}" ] || continue
        echo -e "${_color}        ${_d} ← ${_e}\033[0m"
    done <<< "${NODE_TSV[${_hn}]}"
}

for _hn in "${CEPH_NODE_HOSTS[@]}"; do
    if [ -n "${NODE_TSV[${_hn}]:-}" ]; then
        _REDBG='\033[43m\033[30m'
        _show_node_class "${_hn}" free  "空闲裸盘(将作新 OSD)"            "${_REDBG}"
        _show_node_class "${_hn}" ceph  "上次 Ceph 占用(覆盖安装将清空复用)" "${_REDBG}"
        _show_node_class "${_hn}" mixed "混合盘(不清理, 需人工判断)"       "${_REDBG}"
        _show_node_class "${_hn}" inuse "在用盘(不会触碰)"                "${_REDBG}"
        _show_node_class "${_hn}" excluded "排除盘(系统盘/不参与 OSD)"     "${_REDBG}"
        [ -n "${NODE_DISKS[${_hn}]:-}" ] \
            || echo -e "${_REDBG}   · ${_hn}  →  <无可用盘! 该节点不会创建 OSD>\033[0m"
        unset _REDBG
    else
        echo -e "\033[43m\033[30m   · ${_hn}  →  裸盘(显式 CEPH_DATA_DISKS): ${NODE_DISKS[${_hn}]:-<无!>}\033[0m"
    fi
done
echo -e "\033[43m\033[30m ⚠ 确认要点: ① 盘名与节点一一对应正确(不会覆盖系统盘/在用盘)        \033[0m"
echo -e "\033[43m\033[30m   ② 「上次 Ceph 占用」的盘会被**清空数据**后复用(覆盖安装, 全新 fsid)\033[0m"
echo -e "\033[43m\033[30m      保留旧数据请设 CEPH_PRE_CLEANUP_EXISTING=false(交 Rook 认领)   \033[0m"
echo -e "\033[43m\033[30m   ③ 在用/混合盘永不清理(即使 explicit); 条件不足自动回退 local-path      \033[0m"
echo -e "\033[43m\033[30m   ④ CEPH_NODES 是你想部署的节点; 核对无误请直接回车/Y 继续       \033[0m"
echo -e "\033[43m\033[30m   有误请输入 n 中止, 修正后重跑                                     \033[0m"
echo -e "\033[43m\033[30m================================================================================\033[0m"
echo ""
if [ -t 0 ]; then
    # 交互终端: 红底确认。等待 CEPH_CONFIRM_SLEEP(默认 30s; 0=立即继续)
    # 秒内无输入 → 自动按 Y 继续; 显式输入 n 才中止。--yes/ASSUME_YES 不豁免
    # (输入机会始终存在, 避免无人值守误擦盘)。
    _cs="${CEPH_CONFIRM_SLEEP:-30}"
    case "${_cs}" in ''|*[!0-9]*) _cs=30 ;; esac
    printf '\033[41m\033[97m  ❓ 已核对上方 Ceph 存储节点/裸盘, 继续部署? [Y/n](%ss 无输入默认继续) \033[0m' "${_cs}"
    if ! read -r -t "${_cs}" _CONFIRM_ANS; then
        _CONFIRM_ANS=""
        say "等待 ${_cs}s 无输入, 默认继续部署"
    fi
    case "$(printf '%s' "${_CONFIRM_ANS:-Y}" | tr '[:upper:]' '[:lower:]' | tr -d '[:space:]')" in
        ""|y|yes|是) ok "    已确认, 继续部署" ;;
        *) err "已取消部署(Ceph 存储节点/裸盘确认输入 n)"; err "  修正 cluster.conf 后重跑"; exit 1 ;;
    esac
    unset _CONFIRM_ANS _cs
elif [ "${CEPH_CONFIRM_SLEEP:-30}" -gt 0 ] 2>/dev/null; then
    say "请核对上方 Ceph 存储节点/裸盘(有误中止; 非交互环境自动继续)..."
    confirm_yes_no "已核对上方 Ceph 存储节点/裸盘, 继续部署?" 1 \
        || { err "已取消部署(Ceph 存储节点/裸盘未确认)"; exit 1; }
else
    say "CEPH_CONFIRM_SLEEP=0, 跳过确认(非交互环境; 请确保配置已人工核对)"
fi

# ---------------- 3.5) 让 master 节点可调度(默认) ----------------
# Rook mon/osd 会调度到 master(存储节点默认含 master, 3 副本 mon 需要 ≥3 台可调度节点);
# kubespray 默认给 master 打了 control-plane NoSchedule taint → mon/osd 无法调度到 master,
# 只有 worker 时 mon 会因 anti-affinity 卡 Pending(3 台 mon 至少要 3 台可调度节点)。
# 默认去掉 master 的 control-plane taint(整个集群工作负载均可调度到 master, 符合"master 可调度"需求;
# 需恢复 taint 时: kubectl taint nodes <master> node-role.kubernetes.io/control-plane=:NoSchedule)。
if [ "${CEPH_ENABLE_MASTER_SCHEDULE:-true}" = "true" ]; then
    say "[2.5/8] 默认允许 master 调度: 去掉 control-plane NoSchedule taint(幂等)..."
    _MASTER_IPS=()
    for line in "${NODES[@]:-}"; do
        [ -z "${line}" ] && continue
        node_parse "${line}"
        [ "${NODE_ROLE}" = "master" ] && _MASTER_IPS+=("${NODE_IP}")
    done
    for _mip in "${_MASTER_IPS[@]:-}"; do
        _mhn=""
        for line in "${NODES[@]:-}"; do
            [ -z "${line}" ] && continue
            node_parse "${line}"
            [ "${NODE_IP}" = "${_mip}" ] && { _mhn="${NODE_HOSTNAME}"; break; }
        done
        [ -n "${_mhn}" ] || continue
        # 幂等: 有 taint 才去掉; 无 taint 直接 ok
        # (jsonpath 用命令替换取回, 避免双引号内 '$' 组合的解析坑)
        _TAINTS="$( (SSH "sudo kubectl --kubeconfig=/etc/kubernetes/admin.conf get node ${_mhn} -o jsonpath={.spec.taints} 2>/dev/null" || true) )"
        if printf '%s' "${_TAINTS}" | grep -q control-plane; then
            SSH "sudo kubectl --kubeconfig=/etc/kubernetes/admin.conf taint nodes ${_mhn} node-role.kubernetes.io/control-plane- 2>/dev/null" \
                && ok "  ${_mhn}(${_mip}) 已去掉 control-plane taint(master 可调度)" \
                || warn "  ${_mhn}(${_mip}) 去 taint 失败(手动: kubectl taint nodes ${_mhn} node-role.kubernetes.io/control-plane-)"
        else
            ok "  ${_mhn}(${_mip}) 无 control-plane taint(已可调度)"
        fi
        unset _TAINTS
    done
fi

fi

# ---------------- 4) 存储节点准备(rbd 模块 + lvm2 + node label) ----------------
say "[3/8] 存储节点准备(rbd 内核模块 / lvm2 检查 / node label)..."
_CEPH_NBD_FAIL=0
for _hn in "${CEPH_NODE_HOSTS[@]}"; do
    _ip=""; _user="${SSH_USER:-ubuntu}"
    for line in "${NODES[@]:-}"; do
        [ -z "${line}" ] && continue
        node_parse "${line}"
        [ "${NODE_HOSTNAME}" = "${_hn}" ] && { _ip="${NODE_IP}"; _user="${NODE_USER}"; break; }
    done
    [ -n "${_ip}" ] || { warn "  ${_hn} 不在 cluster.conf NODES 中(仅打 label 会失败), 跳过"; continue; }
    say "  ── [${_hn}](${_ip}) ──"
    # 4a. rbd 内核模块(立即加载 + 持久化)
    node_ssh "${_ip}" "${_user}" "sudo modprobe rbd 2>/dev/null; grep -q '^rbd' /etc/modules-load.d/rbd.conf 2>/dev/null || echo 'rbd' | sudo tee /etc/modules-load.d/rbd.conf >/dev/null" \
        && ok "    rbd 内核模块就绪" || warn "    rbd 模块加载失败(VM 内核需支持, 检查 modprobe rbd)"
    # 4a-bis. nbd 残留清理(首防线; 机制/安全口径见 _ceph_nbd_clear_one 注释)。[7/8] 自愈会重放。
    case "$(_ceph_nbd_clear_one "${_ip}" "${_user}")" in
        CLEARED) ok "    nbd 已置为 nbds_max=0(模块在、零设备; CSI 再 modprobe 为 no-op)" ;;
        UNLOADED|ABSENT) ok "    nbd 未加载且设备已清除(已写入 install nbd /bin/false 防宿主机重载)" ;;
        IN-USE|STILL-PRESENT)
            err "    nbd 模块无法置零或仍有 /sys/block/nbd* —— ceph-volume inventory 会崩溃(0 OSD)"
            err "      现场: lsmod | grep nbd; ls -l /sys/block/nbd*; cat /sys/module/nbd/parameters/nbds_max"
            err "      处置: 先停 RBD CSI nodeplugin(kubectl -n ${CEPH_NAMESPACE} ...)或重启该节点后重跑"
            _CEPH_NBD_FAIL=1 ;;
        *)       : ;;
    esac
    # 4b. lvm2: 只检查, 不安装(OS 包由节点镜像/运维负责)
    if ! node_ssh "${_ip}" "${_user}" "command -v lvm >/dev/null 2>&1 && lvm version >/dev/null 2>&1" >/dev/null 2>&1; then
        err "存储节点 ${_ip} 缺少 lvm2；请先在节点安装 lvm2（installer 不安装 OS 包）"
        exit 1
    fi
    ok "    lvm2 已就绪"
    # 4c. node label(选择部署节点)
    SSH "${K} label node ${_hn} ${CEPH_NODE_LABEL} --overwrite >/dev/null 2>&1" \
        && ok "    node label 已打: ${CEPH_NODE_LABEL}" \
        || warn "    label 失败(节点 ${_hn} 可能尚未就绪?)"
done

if [ "${_CEPH_NBD_FAIL}" != "0" ]; then
    err "存储节点仍有 nbd 残留, 拒绝继续创建 CephCluster:"
    err "  nbd0 存在时 ceph-volume inventory 会抛 'No udev data could be retrieved',"
    err "  导致 /dev/vdb/vdc/vdd 全被跳过 → 0 OSD → HEALTH_WARN 且官方导出脚本永久等待。"
    err "  处置: ① 停/删 RBD CSI nodeplugin DaemonSet; ② 各节点 modprobe -r nbd;"
    err "        ③ 确认 ls /sys/block/nbd* 为空; ④ 重跑 --steps ceph"
    exit 1
fi

# ---------------- 5) Ceph 离线镜像就绪校验 ----------------
# ★ 镜像已由 k8s 阶段预加载 play(cluster.yml 内置)随 kubespray 镜像一起同步到全部节点并
#   ctr import(见 cubestack-offline.sh resolve_preload_image_files: CEPH_MODE!=none 时把
#   CEPH_IMAGE_DIR 的 *.tar 追加进 preload-images.lst)。此处不再重复同步, 只做就绪校验,
#   并给离线环境明确指引(缺失时 warn 并提示检查版本树, 不阻断)。
say "[4/8] 校验 ceph 离线镜像已预加载到节点(ctr -n k8s.io images ls)..."
# 源目录 CEPH_IMAGE_DIR 可能已删除(镜像已并入 k8s 阶段 images/ 预加载, 源目录仅为保存副本):
# 目录存在才逐节点校验缺失; 不存在则跳过校验(节点镜像由 k8s 阶段保证, 无需源目录)。
if [ -d "${CEPH_IMAGE_DIR}" ] && ls "${CEPH_IMAGE_DIR}"/*.tar >/dev/null 2>&1; then
    _MISSING=()
    for _hn in "${CEPH_NODE_HOSTS[@]}"; do
        _ip=""
        for line in "${NODES[@]:-}"; do
            [ -z "${line}" ] && continue
            node_parse "${line}"
            [ "${NODE_HOSTNAME}" = "${_hn}" ] && { _ip="${NODE_IP}"; break; }
        done
        [ -n "${_ip}" ] || continue
        # `|| true`: SSH 本身失败(节点瞬断)会让本地管道非 0 → 赋值非 0 → set -e 结束模块;
        # 下面本就按 `_has` 可空处理(空 = 视为缺镜像并给出补救指引)。
        _has="$(SSH "sudo ctr -n k8s.io images ls -q 2>/dev/null | grep -E 'rook/ceph:|ceph/ceph:|cephcsi' | wc -l" 2>/dev/null | tr -d ' ' || true)"
        if [ "${_has:-0}" -lt 3 ]; then
            _MISSING+=("${_hn}")
        else
            ok "  ${_hn} ceph 镜像已就绪(rook/ceph/cephcsi 均已在 containerd)"
        fi
    done
    if [ "${#_MISSING[@]}" -gt 0 ]; then
        warn "  以下节点未检测到 ceph 镜像: ${_MISSING[*]} —— 可能预加载未覆盖(需 CEPH_MODE=internal); 手工补救:"
        warn "    请检查版本树的 offline-files/kubespray/<版本>/images/ 是否完整"
        warn "    或确认 cluster.conf CEPH_MODE=internal 后重跑 k8s_deploy 阶段(全量覆盖安装: ./deploy-cluster.sh --fresh)"
    fi
else
    say "  ${CEPH_IMAGE_DIR} 不存在或无镜像 tar(源目录可删除); 节点镜像由 k8s 阶段 images/ 预加载保证, 跳过校验"
fi

# ---------------- 6) 部署 Rook operator(crds → common → csi-operator → operator) ----------------
# 离线镜像源: 镜像以 mirror 名提供时, 预加载后 containerd 里只有 mirror 名。Rook/CSI 的
# 上游清单写的是 docker.io/rook/ceph、quay.io/ceph/ceph、registry.k8s.io/... —— 断网环境直接
# ImagePullBackOff。这里在**应用前**把清单渲染到临时目录并把 image 引用重写成 mirror 名;
# HARBOR_MIRROR_ENABLED=false(直连上游)时保持原清单不动。
# 同时把 csi-operator 的 ImageSet ConfigMap 从"空 = 内建上游镜像"钉到预加载镜像(含版本),
# 否则 CSI 驱动 sidecar 仍会去 registry.k8s.io/quay.io 拉取(离线不可达)。
_rook_stage_manifests() {
    local dst="$1" f
    mkdir -p "${dst}"
    for f in crds.yaml common.yaml csi-operator.yaml operator.yaml toolbox.yaml; do
        [ -f "${CEPH_ROOK_MANIFEST_DIR}/${f}" ] || continue
        mirror_rewrite_image_refs "${CEPH_ROOK_MANIFEST_DIR}/${f}" "${dst}/${f}"
    done
    # toolbox 上游 tag 是浮动的 `v20`; 预加载的是钉死版本 CEPH_VERSION —— 统一到同一个 tag,
    # 否则 toolbox Pod 会去拉不存在的 :v20。
    if [ -f "${dst}/toolbox.yaml" ] && [ -n "${CEPH_VERSION:-}" ]; then
        sed -i -E "s#(image:[[:space:]]*)${_CEPH_MIRROR_BASE}/quay\.io/ceph/ceph(:[^[:space:]]+)?#\1${_CEPH_MIRROR_BASE}/quay.io/ceph/ceph:${CEPH_VERSION}#" \
            "${dst}/toolbox.yaml"
    fi
    # ImageSet 值格式 = 完整 repository:tag(ceph-csi-operator 文档); 版本取 versions/base.yaml
    # 派生的 ROOK_CSI_* / CEPHCSI_VERSION / CSIADDONS_SIDECAR_VERSION(与树内预加载 tar 一致)。
    python3 "${SCRIPT_DIR}/tools/k8s/render-csi-imageset.py" "${dst}/operator.yaml" "${_CEPH_MIRROR_BASE}" \
        "provisioner=registry.k8s.io/sig-storage/csi-provisioner=${ROOK_CSI_PROVISIONER_VERSION:-}" \
        "attacher=registry.k8s.io/sig-storage/csi-attacher=${ROOK_CSI_ATTACHER_VERSION:-}" \
        "resizer=registry.k8s.io/sig-storage/csi-resizer=${ROOK_CSI_RESIZER_VERSION:-}" \
        "snapshotter=registry.k8s.io/sig-storage/csi-snapshotter=${ROOK_CSI_SNAPSHOTTER_VERSION:-}" \
        "registrar=registry.k8s.io/sig-storage/csi-node-driver-registrar=${ROOK_CSI_NODE_DRIVER_REGISTRAR_VERSION:-}" \
        "snapshot-metadata=registry.k8s.io/sig-storage/csi-snapshot-metadata=${CSI_SNAPSHOT_METADATA_VERSION:-}" \
        "plugin=quay.io/cephcsi/cephcsi=${CEPHCSI_VERSION:-}" \
        "addons=quay.io/csiaddons/k8s-sidecar=${CSIADDONS_SIDECAR_VERSION:-}" \
        || { err "渲染 csi-operator ImageSet 失败"; exit 1; }
}

say "[5/8] 部署 Rook operator(manifest: ${CEPH_ROOK_MANIFEST_DIR})..."
REMOTE_DIR="/tmp/rook-manifests"
_ROOK_MANIFEST_SRC="${CEPH_ROOK_MANIFEST_DIR}"
_CEPH_MIRROR_BASE="$(harbor_mirror_base)"
if [ -n "${_CEPH_MIRROR_BASE}" ]; then
    _ROOK_MANIFEST_STAGE="$(mktemp -d)"
    trap 'rm -rf "${_ROOK_MANIFEST_STAGE:-}"' EXIT
    _rook_stage_manifests "${_ROOK_MANIFEST_STAGE}" || { err "渲染 Rook manifest(镜像源重写)失败"; exit 1; }
    _ROOK_MANIFEST_SRC="${_ROOK_MANIFEST_STAGE}"
    say "  Rook manifest 镜像引用 → ${_CEPH_MIRROR_BASE}/**(直连 containerd 预加载镜像)"
fi
# ★ 先建目录并立即 chown 给 SSH 用户: 此前 sudo mkdir 后目录属 root, 非 root 用户 scp 写不进去,
#   5 个 manifest 全没拷过去 → apply crds.yaml 报 path does not exist(错误被 || true 吞掉)。
#   ⚠ chown/scp 用**首个 master 的登录用户**(FIRST_MASTER_USER): root 部署=root, ubuntu 部署=ubuntu
SSH "sudo rm -rf ${REMOTE_DIR} && sudo mkdir -p ${REMOTE_DIR} && sudo chown ${FIRST_MASTER_USER}:${FIRST_MASTER_USER} ${REMOTE_DIR}" >/dev/null 2>&1
for f in crds.yaml common.yaml csi-operator.yaml operator.yaml toolbox.yaml; do
    [ -f "${_ROOK_MANIFEST_SRC}/${f}" ] || { warn "  缺 manifest: ${f}(重跑 rook-fetch-manifests.sh)"; continue; }
    scp -i "${SSH_KEY}" ${SSH_OPTS} -q \
        "${_ROOK_MANIFEST_SRC}/${f}" "${FIRST_MASTER_USER}@${FIRST_MASTER}:${REMOTE_DIR}/${f}" \
        || { err "  scp ${f} 到 master 失败(检查 SSH 密钥/节点连通)"; exit 1; }
done
SSH "sudo chown -R \$(id -un) ${REMOTE_DIR}" >/dev/null 2>&1 || true
# apply 顺序: crds → common → csi-operator(带 CRD: operatorconfigs.csi.ceph.io 等)
for f in crds.yaml common.yaml; do
    say "  apply ${f} ..."
    SSH "${K} apply --server-side -f ${REMOTE_DIR}/${f} >/dev/null 2>&1" \
        || SSH "${K} apply -f ${REMOTE_DIR}/${f} >/dev/null 2>&1" \
        || { err "  apply ${f} 失败"; exit 1; }
done
# ★ ceph-csi-operator 按需安装(需求: 已装则不装, 未装才装):
#   csi-operator 调和 CSI 驱动(集群内 CephCluster 或外部 Ceph 都需要)。
#   已存在 ceph-csi-operator 且 CSI 驱动(csi-rbdplugin DS)已就绪 **且镜像版本 == 当前钉子** → 跳过;
#   未就绪 或 版本落后 → 安装/升级(否则升级 Rook 时 csi-operator 永远停在旧版本)。
#   用 ssh 直连规避 "函数 + $(函数 \"串\")" 嵌套解析异常。
_CSI_OP="$(ssh -i "${SSH_KEY}" ${SSH_OPTS} -o ConnectTimeout=8 "${FIRST_MASTER_USER}@${FIRST_MASTER}" "${K} -n ${CEPH_NAMESPACE} get deploy ceph-csi-operator --no-headers 2>/dev/null")" || true
_CSI_DS="$(ssh -i "${SSH_KEY}" ${SSH_OPTS} -o ConnectTimeout=8 "${FIRST_MASTER_USER}@${FIRST_MASTER}" "${K} -n ${CEPH_NAMESPACE} get ds rook-ceph.rbd.csi.ceph.com-nodeplugin --no-headers 2>/dev/null")" || true
_CSI_IMG="$(ssh -i "${SSH_KEY}" ${SSH_OPTS} -o ConnectTimeout=8 "${FIRST_MASTER_USER}@${FIRST_MASTER}" "${K} -n ${CEPH_NAMESPACE} get deploy ceph-csi-operator -o jsonpath='{.spec.template.spec.containers[0].image}' 2>/dev/null")" || true
if [ -n "${_CSI_OP}" ] && [ -n "${_CSI_DS}" ] && [ "${_CSI_IMG##*:}" = "${CEPH_CSI_OPERATOR_VERSION}" ]; then
    say "  ceph-csi-operator ${CEPH_CSI_OPERATOR_VERSION} + CSI 驱动已存在, 跳过安装 csi-operator.yaml(不需要重复安装)"
else
    if [ -n "${_CSI_OP}" ] && [ "${_CSI_IMG##*:}" != "${CEPH_CSI_OPERATOR_VERSION}" ]; then
        say "  ceph-csi-operator 升级: ${_CSI_IMG##*:} → ${CEPH_CSI_OPERATOR_VERSION}, apply csi-operator.yaml ..."
    else
        say "  apply csi-operator.yaml ..."
    fi
    SSH "${K} apply --server-side -f ${REMOTE_DIR}/csi-operator.yaml >/dev/null 2>&1" \
        || SSH "${K} apply -f ${REMOTE_DIR}/csi-operator.yaml >/dev/null 2>&1" \
        || { err "  apply csi-operator.yaml 失败"; exit 1; }
fi
unset _CSI_OP _CSI_DS _CSI_IMG
# ★ operator.yaml 的 operatorconfig CR 依赖 csi-operator 提供的 CRD; CRD 未 Established 时
#   apply 会报 "no matches for kind"(竞态)。等 CRD Established 后再 apply, 失败留 stderr 便于定位。
say "  等待 csi-operator CRD Established(最长 120s)..."
_CRD_OK=0
for _i in $(seq 1 24); do
    if SSH "${K} get crd operatorconfigs.csi.ceph.io >/dev/null 2>&1" && \
       SSH "${K} wait --for condition=Established crd/operatorconfigs.csi.ceph.io --timeout=5s >/dev/null 2>&1"; then
        _CRD_OK=1; break
    fi
    sleep 5
done
[ "${_CRD_OK}" = "1" ] && ok "  operatorconfigs.csi.ceph.io CRD Established" \
    || warn "  CRD 120s 内未 Established(继续尝试 apply, 若失败查看下方 kubectl 报错)"
# 把 Rook operator 钉到 master, 并容忍 master cordon/control-plane。节点池 cordon 后
# operator 重调度仍能工作; patch 失败只告警(不影响已在 worker 运行的 operator)。
_patch_rook_operator_placement() {
    local _patch
    _patch='{"spec":{"template":{"spec":{"nodeSelector":{"node-role.kubernetes.io/control-plane":""},"tolerations":[{"key":"node-role.kubernetes.io/control-plane","operator":"Exists","effect":"NoSchedule"},{"key":"node.kubernetes.io/unschedulable","operator":"Exists","effect":"NoSchedule"},{"key":"node.kubernetes.io/unreachable","operator":"Exists","effect":"NoExecute","tolerationSeconds":5}]}}}}'
    if SSH "${K} -n ${CEPH_NAMESPACE} patch deploy rook-ceph-operator --type=strategic -p '${_patch}'" >/dev/null 2>&1; then
        ok "  Rook operator placement → master(容忍 control-plane/unschedulable)"
    else
        warn "  Rook operator placement patch 失败(不影响已运行 operator; 检查 RBAC)"
    fi
}

# ★ CSI provisioner(ctrlplugin)副本数按 **master 数**(Ceph 部署面)自动计算(2026-12-07):
#   rook CSI provisioner 默认 2 副本(按全节点数), 但平台把 controllerPlugin placement 钉到
#   control-plane + required podAntiAffinity —— "1 master + N worker"集群里 2 副本数学上
#   不可调度 ⇒ 永久 1/2 Pending(rook 上游已知类问题; https://github.com/rook/rook/issues/9552)。
#   权威修复路径(实测 135 验证): csi.ceph.io Driver CR 的 spec.controllerPlugin.replicas
#   (csi-operator 调和 Deployment 的唯一事实源; kubectl explain driver.spec.controllerPlugin
#   可见 replicas 字段)。双保险: Driver CR 不存在(旧 rook, ROOK_CREATE_CSI_OPERATOR_RESOURCES
#   =false)时退回 patch operator env ROOK_CSI_PROVISIONER_REPLICAS。
#   已显式配置 replicas 时**不覆盖**(显式优先)。
_patch_rook_csi_provisioner_replicas() {
    local _masters=0 _line _want _drv _dep_replicas _explicit=0
    for _line in "${NODES[@]:-}"; do
        [ -z "${_line}" ] && continue
        node_parse "${_line}"
        [ "${NODE_ROLE}" = "master" ] && _masters=$((_masters + 1))
    done
    [ "${_masters}" -ge 1 ] || _masters=1
    _want=$(( _masters < 2 ? _masters : 2 ))
    local _jp_drv='{.spec.controllerPlugin.replicas}' _jp_env='{.spec.template.spec.containers[0].env[*].name}' _jp_dep='{.spec.replicas}'
    for _line in rook-ceph.cephfs.csi.ceph.com rook-ceph.rbd.csi.ceph.com; do
        _drv="$(SSH "${K} -n ${CEPH_NAMESPACE} get driver ${_line} -o jsonpath=${_jp_drv} 2>/dev/null || true")"
        if [ -n "${_drv}" ] && [ "${_drv}" != "${_want}" ]; then
            # 已显式配置(_drv 非空)且非本次拓扑目标 → 尊重现有值, 不覆盖(连带不 scale)
            say "  Driver ${_line} controllerPlugin.replicas=${_drv}(已显式配置, 不覆盖)"
            _explicit=1
            continue
        fi
        if [ "${_drv}" = "${_want}" ]; then continue; fi
        if SSH "${K} -n ${CEPH_NAMESPACE} patch driver ${_line} --type=merge -p '{\"spec\":{\"controllerPlugin\":{\"replicas\":${_want}}}}'" >/dev/null 2>&1; then
            ok "  Driver ${_line} controllerPlugin.replicas → ${_want}(= min(master 节点数, 2); 防钉 control-plane + anti-affinity 死锁)"
        else
            # Driver CR 路径失败(旧 rook / CRD 缺字段)→ 退回 operator env
            if SSH "${K} -n ${CEPH_NAMESPACE} get deploy rook-ceph-operator -o jsonpath=${_jp_env}" 2>/dev/null \
                | command grep -q "ROOK_CSI_PROVISIONER_REPLICAS"; then
                say "  ROOK_CSI_PROVISIONER_REPLICAS 已显式配置, 不覆盖"
                continue
            fi
            if SSH "${K} -n ${CEPH_NAMESPACE} patch deploy rook-ceph-operator --type=strategic -p '{\"spec\":{\"template\":{\"spec\":{\"containers\":[{\"name\":\"rook-ceph-operator\",\"env\":[{\"name\":\"ROOK_CSI_PROVISIONER_REPLICAS\",\"value\":\"${_want}\"}]}]}}}}'" >/dev/null 2>&1; then
                ok "  rook operator env ROOK_CSI_PROVISIONER_REPLICAS → ${_want}(Driver CR 路径不可用, env 兜底)"
            else
                warn "  CSI provisioner 副本修正失败(ctrlplugin 可能 1/2 Pending; 手动: kubectl -n ${CEPH_NAMESPACE} patch driver ${_line} --type=merge -p '{\"spec\":{\"controllerPlugin\":{\"replicas\":${_want}}}}')"
            fi
        fi
    done
    # 任一 Driver 已显式配置 → 不做 deploy scale(尊重显式副本, 避免被拉回冲突)
    [ "${_explicit}" = "1" ] && return 0
    # 已存在 deployment 仍保持旧副本(csi-operator 调和有延迟)→ 直接 scale 兜底(幂等;
    # Driver CR 是事实源, csi-operator 后续按它维持)。
    # ★ best-effort: scale 失败只告警不传播非零 —— 本函数在 CephCluster 建立前裸调用,
    #   set -e 下非零返回会中止整个部署; 成功的 Driver patch 已保留, csi-operator 会
    #   按 Driver CR 的 replicas 调和 Deployment(scale 只是提前收敛的优化路径)。
    for _line in rook-ceph.cephfs.csi.ceph.com-ctrlplugin rook-ceph.rbd.csi.ceph.com-ctrlplugin; do
        _dep_replicas="$(SSH "${K} -n ${CEPH_NAMESPACE} get deploy ${_line} -o jsonpath=${_jp_dep} 2>/dev/null || true")"
        [ -n "${_dep_replicas}" ] || continue
        [ "${_dep_replicas}" != "${_want}" ] || continue
        if SSH "${K} -n ${CEPH_NAMESPACE} scale deploy ${_line} --replicas=${_want}" >/dev/null 2>&1; then
            ok "  deploy ${_line} scale → ${_want}(立即收敛, csi-operator 后续按 Driver CR 维持)"
        else
            warn "  deploy ${_line} scale 兜底失败(不阻塞; csi-operator 将按 Driver CR replicas=${_want} 调和)"
        fi
    done
    return 0
}

# Rook 不会把 CephCluster.spec.placement 的变更回写到**已存在**的 mon/mgr/osd Deployment 模板
# (2026-10-27 容器 c 实测: CR 已含 unschedulable, Deployment 仍只有 control-plane)。
# 节点池 cordon 后这些 daemon 重启会 Pending, 因此对存量 Deployment 直接补 toleration(幂等)。
_patch_ceph_daemon_placement() {
    local _d _list _tols _cur _cmd
    _CEPH_PLACEMENT_PATCHED=0
    _tols='{"key":"node-role.kubernetes.io/control-plane","operator":"Exists","effect":"NoSchedule"},{"key":"node.kubernetes.io/unschedulable","operator":"Exists","effect":"NoSchedule"}'
    _list="$(SSH "${K}" -n ${CEPH_NAMESPACE} get deploy --no-headers -o custom-columns=NAME:.metadata.name 2>/dev/null || true)"
    for _d in $(printf '%s\n' "${_list}" | awk '/^rook-ceph-(mon|mgr|osd)-/ {print $1}'); do
        _cur="$(SSH "${K}" -n ${CEPH_NAMESPACE} get deploy ${_d} -o json 2>/dev/null || true)"
        if printf '%s' "${_cur}" | grep -q 'node-role.kubernetes.io/control-plane' \
            && printf '%s' "${_cur}" | grep -q 'node.kubernetes.io/unschedulable'; then
            continue
        fi
        _cmd="${K} -n ${CEPH_NAMESPACE} patch deploy ${_d} --type=strategic -p '{\"spec\":{\"template\":{\"spec\":{\"tolerations\":[${_tols}]}}}}'"
        if SSH "${_cmd}" >/dev/null 2>&1; then
            ok "  ${_d} placement 已收敛(control-plane+unschedulable)"
            _CEPH_PLACEMENT_PATCHED=1
        else
            warn "  ${_d} placement patch 失败(不阻断; 检查 RBAC)"
        fi
    done
}

say "  apply operator.yaml ..."
# 普通 apply 也做重试(CRD 刚建立时 discovery 可能瞬时未刷新)
_OP_APPLY=0
for _i in 1 2 3; do
    if SSH "${K} apply --server-side -f ${REMOTE_DIR}/operator.yaml >/dev/null 2>&1" \
        || SSH "${K} apply -f ${REMOTE_DIR}/operator.yaml >/dev/null 2>&1"; then
        _OP_APPLY=1; break
    fi
    sleep 5
done
[ "${_OP_APPLY}" = "1" ] || {
    err "  apply operator.yaml 失败; kubectl 报错:"
    SSH "${K} apply -f ${REMOTE_DIR}/operator.yaml" 2>&1 | sed 's/^/    /' || true
    exit 1
}
unset _CRD_OK _OP_APPLY
say "  等待 rook-ceph-operator Running(最长 180s)..."
OP_OK=0
for i in $(seq 1 18); do
    OP_OK="$( (SSH "${K} -n ${CEPH_NAMESPACE} get deploy rook-ceph-operator -o jsonpath='{.status.readyReplicas}' 2>/dev/null" || true) )"
    [ "${OP_OK:-0}" -ge 1 ] 2>/dev/null && break
    sleep 10
done
[ "${OP_OK:-0}" -ge 1 ] 2>/dev/null || { warn "  rook operator 未就绪(检查 kubectl -n rook-ceph get pods)"; }
ok "  Rook operator 已部署"
# 官方 offline manifest 的 RBAC 不含 monitoring.coreos.com; 没有这条授权,
# Rook 即使被 operator patch 了 monitoring.enabled=true 也创建不了 ServiceMonitor。
say "  应用 Rook 监控 RBAC(monitoring.coreos.com)..."
if cat <<EOF | SSH "${K} apply -f -" >/dev/null 2>&1
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRole
metadata:
  name: rook-ceph-monitoring
rules:
  - apiGroups: ["monitoring.coreos.com"]
    resources: ["servicemonitors", "prometheusrules"]
    verbs: ["get", "list", "watch", "create", "update", "patch", "delete"]
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRoleBinding
metadata:
  name: rook-ceph-monitoring
roleRef:
  apiGroup: rbac.authorization.k8s.io
  kind: ClusterRole
  name: rook-ceph-monitoring
subjects:
  - kind: ServiceAccount
    name: rook-ceph-system
    namespace: ${CEPH_NAMESPACE}
EOF
then
    ok "  Rook 监控 RBAC 已就绪"
else
    warn "  Rook 监控 RBAC 应用失败(ServiceMonitor 可能无法创建; 检查 RBAC)"
fi
_patch_rook_operator_placement
_patch_rook_csi_provisioner_replicas
SSH "${K} -n ${CEPH_NAMESPACE} rollout status deploy/rook-ceph-operator --timeout=180s" >/dev/null 2>&1 \
    || warn "  Rook operator patch 后 180s 内未 Ready(检查 master 标签/taint 与 operator pod 事件)"

# ---------------- 7) 生成并应用 CephCluster CR(按节点+裸盘) ----------------
# ★ 重装策略(2026-09-07 简化: 备份/恢复已拆出为独立模块 ceph_backup, 部署脚本只保留覆盖安装/清理):
#   ① 集群内已有 CephCluster → 幂等更新(不重建);
#   ② 无 CephCluster + CEPH_PRE_CLEANUP_EXISTING=true(默认)→ 清盘覆盖安装, 全新 fsid;
#   ③ 无 CephCluster + PRE_CLEANUP=false(保留数据)→ 不wipe不清理:
#      namespace 残留 rook-ceph-mon secret(含 fsid+keyring)时 Rook 自动认领旧 OSD 数据;
#      无 secret(整 ns 重建)→ 全新 fsid。整 ns 重建后需认领旧数据时, 先单独执行
#      --steps ceph_backup(CEPH_BACKUP_ACTION=restore)从节点根盘备份恢复 secret+mon store,
#      再以 PRE_CLEANUP=false 重跑本模块 —— 认领凭证是 secret, 不是 CR 字段
#      (CephCluster CRD 无 spec.fsid, 向 CR 注入会被 API 拒绝)。
#   绝不整份恢复旧 CR: 旧 CR 的 storage.nodes/devices/placement 来自上一代环境, apply 后
#   ① 盘名/节点过时(历史残留 /dev/rbd0 → OSD 永不创建) ② 残留 mon store(/var/lib/rook/mon-*,
#   集群无关路径)被新 mon 直接复用, monmap 还是旧集群的死 IP → quorum 永久卡死。
_HAS_CC_NOW="$( (SSH "${K} -n ${CEPH_NAMESPACE} get cephcluster rook-ceph --no-headers 2>/dev/null" || true) )"
# ★ 2026-10-26: external CephCluster(rook-ceph-external, spec.external.enable=true) 不是
#   本安装器资产; 覆盖安装/幂等清理都不能把它当 internal 旧集群删除。
#   ⚠ 但"internal 集群是否存在"必须**只看 internal 名 rook-ceph**: 同命名空间并存
#     rook-ceph-external 时, 若把"存在 external CR"当成"没有 internal 集群", 会在 internal
#     集群仍运行时进入 7a 物理清盘(磁盘数据被抹) —— 这正是本判定只认 rook-ceph 的原因。
if [ -n "${_HAS_CC_NOW}" ]; then
    _CC_EXT_NOW="$( (SSH "${K}" -n "${CEPH_NAMESPACE}" get cephcluster rook-ceph \
        -o jsonpath='{.spec.external.enable}' 2>/dev/null) || true )"
    if [ "${_CC_EXT_NOW}" = "true" ]; then
        say "  检测到 external CephCluster(rook-ceph) → 跳过集群内 CephCluster 销毁/幂等清理"
        _HAS_CC_NOW=""
    fi
fi
# ★ 幂等卸载(2026-09-05 重构): PRE_CLEANUP=true(覆盖安装)且检测到已有 CephCluster 时,
#   先走标准卸载流程删旧集群(Rook cleanupPolicy yes-really-destroy-data 擦盘), 再走下方 7a 物理清盘。
#   支持两种幂等场景:
#     ① 只重装 Ceph(K8s 保留): --steps ceph,ceph_csi → 自动删旧集群+清盘 → 全新 fsid;
#     ② K8s 重装后盘复用: k8s 重装中 rook ns 已清(_HAS_CC_NOW 空)→ 跳过本步, 7a 直接清盘。
#   PRE_CLEANUP=false(保留数据模式)→ 不删不wipe, 保留盘上旧数据(见下方认领说明)。
if [ -n "${_HAS_CC_NOW}" ] && [ "${_CEPH_PRE_CLEANUP}" = "1" ]; then
    say "  检测到已有 CephCluster($(echo "${_HAS_CC_NOW}" | awk '{print $1}')) + CEPH_PRE_CLEANUP_EXISTING=true → 幂等卸载旧集群(Rook 擦盘)..."
    _pc_rc=0
    bash "${SCRIPT_DIR}/tools/k8s/ceph-cleanup.sh" --delete-cluster || _pc_rc=$?
    if [ "${_pc_rc}" -eq 3 ]; then
        # 平台数据保护: 不得 warn-and-continue —— 下方 7a 会物理清盘, 数据将不可恢复。
        err "  平台数据保护拒绝销毁旧 Ceph(检测到平台数据 PVC 或无法确认) —— 中止, 未做任何修改"
        err "  升级请使用 deploy-cluster.sh --upgrade-operator; 确认要销毁数据请显式加: --destroy-platform-data"
        exit 3
    elif [ "${_pc_rc}" -ne 0 ]; then
        warn "  旧集群删除超时/失败(继续, 7a 将物理清盘兜底)"
    fi
    unset _pc_rc
    # 复核 internal(rook-ceph)是否真的消失: 只看 rook-ceph, 外部接入 CR(rook-ceph-external)
    # 是否残留与本安装器的 internal 集群无关(否则会误跳过 7a/7b, 留下 mon store 残骸)。
    _HAS_CC_NOW="$( (SSH "${K} -n ${CEPH_NAMESPACE} get cephcluster rook-ceph --no-headers 2>/dev/null" || true) )"
fi
if [ -n "${_HAS_CC_NOW}" ]; then
    say "  集群内已有 CephCluster($(echo "${_HAS_CC_NOW}" | awk '{print $1}')), 用当前 CR 幂等更新(不重建)"
else
    # ★ 覆盖/保留决策(备份恢复走独立模块 ceph_backup, 见 15_ceph_backup.sh):
    #   · 覆盖安装(CEPH_PRE_CLEANUP_EXISTING=true, 默认)→ 完整清空旧盘, 全新 fsid(7a 执行 wipe);
    #   · 保留数据模式(PRE_CLEANUP=false)→ 不wipe不清理, 检查 namespace 残留的 rook-ceph-mon secret:
    #       - secret 在 → 直接复用, Rook 自动认领旧 OSD 数据(无需任何注入);
    #       - secret 不在(如整 ns 重建)→ 全新 fsid; 如需认领旧数据, 先 --steps ceph_backup
    #         (CEPH_BACKUP_ACTION=restore)恢复 secret+mon store 后重跑本模块。
    if [ "${_CEPH_PRE_CLEANUP}" = "1" ]; then
        say "  覆盖安装(默认): 完整清空旧盘 → 全新 fsid(不认领旧 OSD 数据)"
    else
        _MON_SECRET="$( (SSH "${K} -n ${CEPH_NAMESPACE} get secret rook-ceph-mon --no-headers 2>/dev/null" || true) )"
        if [ -n "${_MON_SECRET}" ]; then
            _SECRET_FSID="$( (SSH "${K} -n ${CEPH_NAMESPACE} get secret rook-ceph-mon -o jsonpath='{.data.fsid}' 2>/dev/null" || true) | base64 -d 2>/dev/null )"
            say "  保留数据模式 → 检测到残留 rook-ceph-mon secret(fsid=${_SECRET_FSID:-?}) → 直接复用, Rook 自动认领旧 OSD 数据"
        else
            warn "  保留数据模式但 namespace 无 rook-ceph-mon secret(整 ns 重建)→ 全新 fsid(不认领旧 OSD 数据)"
            warn "  如需认领旧数据: 先 --steps ceph_backup(CEPH_BACKUP_ACTION=restore)从节点根盘备份恢复, 再重跑本模块"
        fi
    fi
fi

# ★ 节点<3 → 跳过集群内 CephCluster 创建(mon 法定人数不足; csi-operator 仍按需安装, 可连外部 Ceph)
if [ "${_CEPH_SKIP_CLUSTER}" = "1" ]; then
    if [ "${CEPH_MODE:-internal}" = "external" ]; then
        say "  CEPH_MODE=external → 不创建集群内 CephCluster(由 ceph_csi 模块经 CephConnection 接入外部 Ceph: ${CEPH_MONITORS:-<未配置>})"
        say "  operator/csi-operator 已部署; 等待 operator Ready(供 CephConnection/CSI 使用)..."
        _OP_OK=0
        for _oi in $(seq 1 30); do
            _OP_RDY="$( (SSH "${K} -n ${CEPH_NAMESPACE} get deploy rook-ceph-operator -o jsonpath={.status.readyReplicas} 2>/dev/null" || true) )"
            [ "${_OP_RDY}" = "1" ] && { _OP_OK=1; break; }
            [ "$((_oi % 6))" -eq 0 ] && say "  rook-ceph-operator 未 Ready(等待第 ${_oi}/30 次)..."
            sleep 10
        done
        unset _OP_RDY
        if [ "${_OP_OK}" = "1" ]; then
            ok "  rook-ceph-operator Ready(外部 Ceph 接入就绪, 继续 ceph_csi 模块)"
        else
            warn "  rook-ceph-operator 300s 内未 Ready(检查 operator pod 日志; ceph_csi 模块仍会重试)"
        fi
        unset _OP_OK _oi
    else
        say "  存储节点 <${CEPH_MIN_NODES}, 跳过生成 CephCluster CR(未创建集群内 CephCluster)"
        say "  可选: 设 CEPH_MODE=external 由 ceph_csi 模块连接外部 Ceph 并创建 StorageClass"
    fi
else
    # ★ 全新部署(无现存 CephCluster)先清理各存储节点残留: 磁盘数据 + mon store + 遗留 rbd 设备。
    if [ -z "${_HAS_CC_NOW}" ]; then
        # --- 7a) CEPH_PRE_CLEANUP_EXISTING=true → 完整清空上次部署 ceph 所用的所有磁盘 ---
        # 只按"本模块 [1/8] 分类出的盘"清(不依赖旧 CR 的 storage 列表 —— 旧 CR 过时时其列表无效,
        # 曾导致 15 块盘未被 wipe, 新集群 OSD 因 "belonging to a different ceph cluster" 全部被跳过)。
        # 分两步:
        #   ① ceph-cleanup.sh --wipe-disks: 标准 Ceph 清除步骤(停进程/解 LVM·VG·dm/签名/分区表);
        #   ② 下方逐盘彻底擦除兜底(bluestore_wipe_dev): 官方 zap-device 清掉 label 的**全部副本**
        #      + 候选偏移 dd + 逐处校验。两步都保留: ① 解 LVM 才能让 ② 落到裸盘上, ② 才是
        #      "label 真没了"的保证; 只擦头尾会漏 locations → ceph-volume 仍报 "already prepared"
        #      → 0 OSD(★ 2026-09-24 实机事故根因, 详见 lib-common.sh 的 bluestore_wipe_remote_lib)。
        if [ "${_CEPH_PRE_CLEANUP}" = "1" ]; then
            # ★ 平台数据保护(Task 5 review): 7a 会物理擦盘销毁 Ceph 数据; 擦盘前再做一次只读确认,
            #   防止非 --fresh 路径(--steps ceph / 模块直调)绕过 deploy-cluster 入口数据闸。
            #   rc 3 = 检测到平台数据 PVC 且未显式 --destroy-platform-data → 必须中止(不得 warn 后继续)。
            _pd_rc=0
            bash "${TOOLS_K8S}/ceph-cleanup.sh" --check-platform-data || _pd_rc=$?
            if [ "${_pd_rc}" -eq 3 ]; then
                err "  平台数据保护拒绝擦盘/销毁 Ceph(检测到平台数据 PVC 或无法确认); 7a 未执行, 未做任何修改"
                err "  升级请使用 deploy-cluster.sh --upgrade-operator; 确认要销毁数据请显式加: --destroy-platform-data"
                exit 3
            elif [ "${_pd_rc}" -ne 0 ]; then
                warn "  平台数据预检失败(rc=${_pd_rc}; 继续, 7a 自带磁盘分类护栏)"
            fi
            unset _pd_rc
            _WIPE_FAIL=""
            _WIPE_SKIP_NODES=""
            # 7a-① 标准 Ceph 清除步骤(停进程 → 解 LVM/VG/dm-mapper → wipefs/分区表/bluestore 签名 →
            #   清 /var/lib/rook 等残留), 默认只作用于**被判为 Ceph 占用/空闲**的盘 —— 工具自带护栏,
            #   在用盘/混合盘/未知盘永不清理(即使显式 CEPH_DATA_DISKS + --force 也不越过)。
            #   旧版 7a 只有下面的 dd 擦除, 于是残留在盘上的 ceph VG/LV 没人解绑 → Rook/osd-prepare
            #   认到旧 LVM 元数据报 "already prepared" / 0 OSD。
            say "  7a) 标准清除上次 Ceph 占用的磁盘(停进程/解 LVM/dm/签名/分区表; tools/k8s/ceph-cleanup.sh)..."
            # ★ 2026-12-18(用户口径): 不再按 CEPH_DATA_DISK_POLICY=explicit 默认推导 --force。
            #   盘是否可用由 deploy-cluster 预检(ceph_installable_check --probe)分类判定:
            #   显式盘若为 inuse/mixed/未知 → 条件不足自动回退 local-path(保护在用盘)。
            #   CEPH_WIPE_FORCE=true 仅作兼容透传; ceph-cleanup 的护栏已不可越过。
            _CEPH_WIPE_FORCE_ON=0
            case "$(printf '%s' "${CEPH_WIPE_FORCE:-}" | tr '[:upper:]' '[:lower:]')" in
                1|true|yes|on)
                    _CEPH_WIPE_FORCE_ON=1
                    warn "  CEPH_WIPE_FORCE=true 已指定, 但在用/混合/未知盘护栏不可越过(仅空闲/旧 Ceph 盘会被清理)"
                    ;;
                0|false|no|off) _CEPH_WIPE_FORCE_ON=0 ;;
                "") : ;;   # 默认关闭(不再按 CEPH_DATA_DISK_POLICY=explicit 推导 --force)
                *) _CEPH_WIPE_FORCE_ON=0 ;;
            esac
            if [ "${_CEPH_WIPE_FORCE_ON}" = "1" ] && [ -z "${CEPH_DATA_DISKS:-}" ]; then
                warn "  CEPH_WIPE_FORCE 已开启但 CEPH_DATA_DISKS 未显式配置 → 自动选盘不加 --force(仅显式盘允许透传)"
            fi
            for _hn in "${CEPH_NODE_HOSTS[@]}"; do
                [ -n "${NODE_DISKS[${_hn}]:-}" ] || continue
                _ip=""
                for line in "${NODES[@]:-}"; do
                    [ -z "${line}" ] && continue
                    node_parse "${line}"
                    [ "${NODE_HOSTNAME}" = "${_hn}" ] && { _ip="${NODE_IP}"; break; }
                done
                [ -n "${_ip}" ] || continue
                _cleanup_args=(--wipe-node "${_ip}" --disks "${NODE_DISKS[${_hn}]}")
                if [ "${_CEPH_WIPE_FORCE_ON}" = "1" ] && [ -n "${CEPH_DATA_DISKS:-}" ]; then
                    _cleanup_args+=(--force)
                fi
                _cleanup_rc=0
                timeout 900 bash "${TOOLS_K8S}/ceph-cleanup.sh" "${_cleanup_args[@]}" || _cleanup_rc=$?
                if [ "${_cleanup_rc}" -eq 2 ]; then
                    # 分类/存活集群护栏拒绝或无法确认: 未擦任何盘。7a-② 不得兜底,
                    # 否则会绕过护栏对 inuse/mixed/未知盘或存活集群 OSD 执行 wipefs + dd
                    # (2026-11-24 CodeRabbit)。
                    warn "    ${_hn}: 标准清除被分类/存活集群护栏拒绝(未擦任何盘); 跳过 7a-② 兜底擦除"
                    _WIPE_SKIP_NODES="${_WIPE_SKIP_NODES} ${_hn}"
                elif [ "${_cleanup_rc}" -ne 0 ]; then
                    warn "    ${_hn}: 标准清除未全部成功(见上方输出); 继续走下面的签名擦除兜底"
                fi
            done
            # 7a-② 逐盘彻底擦除兜底(★ 2026-09-24 事故修复: 这里原来手写 dd 只擦
            #   头 64MB/1GB/size÷20/size÷2/尾 64MB, 与 Ceph v20 **实际**的 label 副本位置
            #   (10GiB/100GiB/1000GiB, 见 `ceph-bluestore-tool show-label` 的 locations)对不上
            #   → 副本残留 → `ceph-volume raw list` 仍认得出旧 OSD(旧 fsid) → Rook osd-prepare
            #   判 "Raw device ... is already prepared" → 认领别的集群的 OSD 被跳过 →
            #   **新集群 0 OSD**(CephCluster 依然 Ready, 只报 HEALTH_WARN "OSD count 0"),
            #   部署却在 [7/8] 等待里超时/中断。现改用共享实现 lib-common.sh::
            #   bluestore_wipe_remote_lib(官方 zap-device 读 label 自带 locations, 版本无关 +
            #   候选偏移 dd 兜底 + 逐处校验; ceph-cleanup.sh 用的是同一份), 校验不过即失败。
            for _hn in "${CEPH_NODE_HOSTS[@]}"; do
                case " ${_WIPE_SKIP_NODES:-} " in
                    *" ${_hn} "*) warn "  ${_hn}: 7a-① 分类护栏拒绝, 跳过 7a-② 兜底擦除"; continue ;;
                esac
                _ip=""
                for line in "${NODES[@]:-}"; do
                    [ -z "${line}" ] && continue
                    node_parse "${line}"
                    [ "${NODE_HOSTNAME}" = "${_hn}" ] && { _ip="${NODE_IP}"; break; }
                done
                [ -n "${_ip}" ] || continue
                # 无盘存储节点: 该节点不会创建 OSD, 7a-② 无盘可擦; 直接跳过。
                # (旧代码在 set -u 下展开 NODE_DISKS[无盘节点] 会 unbound variable 中断部署)
                if [ -z "${NODE_DISKS[${_hn}]:-}" ]; then
                    warn "  ${_hn}: 无可用裸盘, 跳过 7a-② 擦除(不会创建 OSD)"
                    continue
                fi
                for _d in ${NODE_DISKS[${_hn}]//,/ }; do
                    say "  wipe ${_hn} ${_d}(官方 zap-device 清 label 副本 + 头/分区表/尾, 逐处校验)..."
                    # ⚠ 2026-10-13 实机修复: 内层 `bash -c` 是**独立子壳** —— 外层 `bash -s` 里
                    #   remote_lib 定义的函数/变量不会自动继承。原来只 declare 了 bluestore_wipe_dev,
                    #   导致子壳里 `_bstore_offsets: command not found`(候选偏移 dd 整段静默跳过)、
                    #   `_BSTORE_IMG` 为空(官方 zap 也被跳过)—— ② 只剩 wipefs+校验在跑。现补全:
                    #   函数一并 declare(远端展开)、镜像 ref 以环境前缀随调用注入(值无引号/空格, 安全)。
                    node_ssh "${_ip}" "$(ssh_user_for_ip "${_ip}")" "sudo bash -s -- ${_d}" \
                        <<< "$(bluestore_wipe_remote_lib; printf '\ntimeout -k 10 600 bash -c "$(declare -f _bstore_offsets bluestore_wipe_dev); _BSTORE_IMG="${_BSTORE_IMG}" bluestore_wipe_dev $1 || exit 1" _ "$1" || exit 1\n')" \
                        && ok "    ${_hn} ${_d} 已彻底清空(无 bluestore label 残留)" \
                        || { warn "    ${_hn} ${_d} 清盘未通过校验(上方已打印残留偏移)"; _WIPE_FAIL="${_WIPE_FAIL} ${_hn}:${_d}"; }
                done
                # 遗留 rbd 设备: 曾导致 osd-prepare 的 show-label 扫到挂起 IO(AIO 读 D 状态) → prepare 永久卡死
                node_ssh "${_ip}" "$(ssh_user_for_ip "${_ip}")" "ls /dev/rbd* >/dev/null 2>&1 && { sudo rm -f /dev/rbd* && echo '  残留 rbd 设备节点已删(/dev/rbd*)'; } || true" \
                    | grep -v '^$' || true
            done
            if [ -n "${_WIPE_FAIL}" ]; then
                err "7a) 以下磁盘 bluestore 擦除校验失败:${_WIPE_FAIL}"
                err "     继续部署会导致 0 OSD/部分 OSD; 请按上方残留偏移修复后重跑"
                exit 1
            fi
        fi

        # --- 7b) 清理 /var/lib/rook 残留(mon store + osd 元数据 + config/keyring) ---
        # mon 数据在集群无关路径 <dataDirHostPath>/mon-*(如 /var/lib/rook/mon-a), 上一代集群删除后
        # 仍残留; 新 mon 复用后从旧 store 恢复旧 monmap(死 IP)→ quorum 永久卡死(此前事故根因)。
        # 覆盖安装(默认)连 osd 元数据/配置一起清(盘已 wipe, 元数据无保留价值);
        # 保留数据模式(PRE_CLEANUP=false)只清 mon-*, 保留 osd 元数据辅助 Rook 认领。
        for _hn in "${CEPH_NODE_HOSTS[@]}"; do
            _ip=""
            for line in "${NODES[@]:-}"; do
                [ -z "${line}" ] && continue
                node_parse "${line}"
                [ "${NODE_HOSTNAME}" = "${_hn}" ] && { _ip="${NODE_IP}"; break; }
            done
            [ -n "${_ip}" ] || continue
            if [ "${_CEPH_PRE_CLEANUP}" = "1" ]; then
                say "  清理 ${_hn} /var/lib/rook 残留(mon-* + rook-ceph/osd 元数据 + config/keyring)..."
                node_ssh "${_ip}" "$(ssh_user_for_ip "${_ip}")" "sudo rm -rf /var/lib/rook/mon-* /var/lib/rook/rook-ceph 2>/dev/null; true" \
                    && ok "    ${_hn} /var/lib/rook 已清空" || warn "    ${_hn} /var/lib/rook 清理失败"
            else
                say "  清理 ${_hn} 残留 mon store(/var/lib/rook/mon-*, 全新 mon 状态; osd 元数据保留辅助认领)..."
                node_ssh "${_ip}" "$(ssh_user_for_ip "${_ip}")" "sudo rm -rf /var/lib/rook/mon-*" || warn "    ${_hn} mon store 清理失败(节点全新无残留可忽略)"
            fi
        done
    fi
    # 生成并应用 CephCluster CR(当前节点/裸盘)。
    # ★ 认领旧数据不依赖 CR: Rook 凭 namespace 残留的 rook-ceph-mon secret(fsid+keyring)
    #   自动复用 fsid 认领盘上旧 OSD 数据 —— CR 无需也不允许注入 spec.fsid(CRD 无此字段)。
    #   无论是否认领, 都必须走到下方 [7/8] 就绪等待 —— 此前 toolbox/[7/8] 等待/调优只写在部分
    #   分支里, 曾导致"apply 完 CR 直接宣布完成(集群仍在 Progressing), ceph_csi 一进来就报错打断部署"。
    say "[6/8] 生成并应用 CephCluster CR(mon=${CEPH_MON_COUNT}, 副本=${CEPH_POOL_REPLICAS}/${CEPH_POOL_MIN_SIZE})..."
    LOCAL_CR="$(mktemp)"
{
    echo "apiVersion: ceph.rook.io/v1"
    echo "kind: CephCluster"
    echo "metadata:"
    echo "  name: rook-ceph"
    echo "  namespace: ${CEPH_NAMESPACE}"
    echo "spec:"
    echo "  cephVersion:"
    echo "    image: $(mirror_image_ref "quay.io/ceph/ceph:${CEPH_VERSION}")"
    echo "    allowUnsupported: false"
    echo "  dataDirHostPath: /var/lib/rook"
    # ★ 2026-11-27 优化(optimize-single-ceph): 把"创建期就该正确"的全局配置放进 CR,
    #   由 Rook 在 mon/mgr 启动时下发, 避免 mgr 先用默认值(host 故障域/size=3/0.05s)
    #   创建内部池(.mgr 等)后, 再靠 [7/8] 的 post-Ready 修补触发 PG 重收敛 —— 单节点上
    #   这一步会让 HEALTH_OK 迟迟不出现。pool size/min_size 与 CEPH_POOL_* 保持一致。
    echo "  cephConfig:"
    echo "    global:"
    echo "      mon_clock_drift_allowed: \"1.5\""
    echo "      mon_data_avail_warn: \"${_CEPH_MON_AVAIL_WARN_EFF}\""
    echo "      osd_pool_default_size: \"${CEPH_POOL_REPLICAS}\""
    echo "      osd_pool_default_min_size: \"${CEPH_POOL_MIN_SIZE}\""
    if [ "${CEPH_TOPOLOGY_EFFECTIVE:-}" = "single" ]; then
        echo "      mon_max_pg_per_osd: \"${CEPH_SINGLE_MAX_PG_PER_OSD:-500}\""
    fi
    echo "  mon:"
    echo "    count: ${CEPH_MON_COUNT}"
    echo "    allowMultiplePerNode: false"
    echo "  mgr:"
    echo "    count: ${CEPH_MGR_COUNT}"
    echo "    modules:"
    echo "      - name: pg_autoscaler"
    echo "        enabled: true"
    echo "  crashCollector:"
    echo "    disable: false"
    echo "  dashboard:"
    echo "    enabled: ${CEPH_DASHBOARD_ENABLED:-true}"
    echo "    ssl: true"
    echo "  network:"
    echo "    provider: \"\""
    # ★ hostNetwork(2026-09-09): CEPH_HOST_NETWORK=true(默认)时, mon/osd/mgr 直接监听节点 IP;
    #   CephCluster spec.network.hostNetwork=true → mon 公告节点 IP:6789(v1)/3300(v2),
    #   外部 ceph-csi-operator / 上层 *-external NodePort 直连 mon 完整 msgr 帧不再受
    #   kube-proxy DNAT 影响(历史: NodePort 环 v1 握手发 auth 后无响应 —— CNI fabric +
    #   SNAT 对 mon 长连接 msgr 帧损坏)。hostNetwork 下对外暴露走 CEPH_EXPOSE_HOSTNETWORK
    #   (tools/k8s/ceph-expose-external.sh 改为对节点 IP 直连端口)。
    echo "    hostNetwork: $(echo "${CEPH_HOST_NETWORK:-true}" | tr '[:upper:]' '[:lower:]')"
    echo "  placement:"
    # ★ 2026-09-24 修复: 每个 Ceph **守护进程**都要显式钉到存储节点 —— 原来只手写了 mon/osd,
    #   于是 mgr(真 daemon, 也往宿主机 /var/lib/rook 写数据)被调度到 worker 上(实机: mgr-a
    #   落在 node-3-36), 还被 Rook 带出 crashcollector-node-3-36 / exporter-node-3-36 两个
    #   伴生 pod 一起写到 worker 的 /var/lib/rook —— 与文档 docs/ceph-rook.md §2"只调度到指定
    #   的存储节点(默认只装在 master 节点)"直接冲突, 也让重装清理(只清存储节点)在 worker 上留残留。
    #   ⚠ 不要图省事改用 `placement.all`: Rook 会把 `all` 一并套到 **CSI daemonsets** 上,
    #     把 rbd/cephfs nodeplugin 也钉死在存储节点 —— 那些 nodeplugin 必须跑在**每个**可能挂
    #     ceph 卷的节点(worker 上的 PVC 全靠它), 钉死 = worker 上的卷挂不上。只逐个 daemon 写。
    _emit_placement() {   # <daemon 名> → 统一的"容忍 master taint/cordon + 只调度到存储节点"
        echo "    $1:"
        echo "      tolerations:"
        echo "        - key: node-role.kubernetes.io/control-plane"
        echo "          operator: Exists"
        echo "          effect: NoSchedule"
        echo "        - key: node.kubernetes.io/unschedulable"
        echo "          operator: Exists"
        echo "          effect: NoSchedule"
        echo "      nodeAffinity:"
        echo "        requiredDuringSchedulingIgnoredDuringExecution:"
        echo "          nodeSelectorTerms:"
        echo "            - matchExpressions:"
        echo "                - key: ${LABEL_KEY}"
        echo "                  operator: In"
        echo "                  values:"
        echo "                    - ${CEPH_NODE_LABEL#*=}"
    }
    _emit_placement mon
    _emit_placement osd
    _emit_placement mgr
    unset -f _emit_placement
    echo "  storage:"
    echo "    useAllNodes: false"
    echo "    nodes:"
    for _hn in "${CEPH_NODE_HOSTS[@]}"; do
        _ds="${NODE_DISKS[${_hn}]:-}"
        [ -n "${_ds}" ] || continue
        echo "      - name: ${_hn}"
        echo "        devices:"
        for _d in ${_ds//,/ }; do
            echo "          - name: ${_d}"
        done
    done
} > "${LOCAL_CR}"
SSH "sudo rm -f /tmp/cephcluster.yaml" >/dev/null 2>&1 || true   # 清陈旧目标(fs.protected_regular: 他人遗留文件会让 scp 被拒)
scp -i "${SSH_KEY}" ${SSH_OPTS} -q \
    "${LOCAL_CR}" "${FIRST_MASTER_USER}@${FIRST_MASTER}:/tmp/cephcluster.yaml" >/dev/null 2>&1
SSH "${K} apply -f /tmp/cephcluster.yaml" || { rm -f "${LOCAL_CR}"; err "应用 CephCluster CR 失败(检查 /tmp/cephcluster.yaml 与 rook operator 日志)"; exit 1; }
SSH "rm -f /tmp/cephcluster.yaml" >/dev/null 2>&1 || true   # 用完即删(2026-10-16): 不留固定名残留(失败路径保留供诊断, 下次预清兜底)
rm -f "${LOCAL_CR}"

    # toolbox(ceph CLI; 供 [7/8] 就绪检查与调优使用)
    # ★ 2026-11-27 优化(optimize-single-ceph): 记录 apply 前是否已有 toolbox。
    #   全新安装时 Deployment 尚不存在, 新 Pod 天然挂载**当前** keyring, 无需再 rollout
    #   restart(旧代码无条件重启, 单节点上要多等一次 Pod 重建/就绪); 只有上一轮已存在的
    #   旧 Pod 才需要重启刷新 keyring。
    _TB_EXISTED=0
    SSH "${K} -n ${CEPH_NAMESPACE} get deploy rook-ceph-tools >/dev/null 2>&1" && _TB_EXISTED=1
    say "  部署 toolbox(ceph CLI)..."
    # ★ toolbox.yaml 官方 manifest 写的是浮动 tag ceph:v20, 而离线 tar 保存的是精确版本
    #   v20.2.2(节点 containerd 无 v20 这个 tag) → ImagePullBackOff。apply 前统一改写为 CEPH_VERSION。
    SSH "sed -i 's|quay.io/ceph/ceph:[a-zA-Z0-9._-]*|quay.io/ceph/ceph:${CEPH_VERSION}|g' ${REMOTE_DIR}/toolbox.yaml" \
        && SSH "${K} apply -f ${REMOTE_DIR}/toolbox.yaml >/dev/null 2>&1" || true
    # ★ 2026-09-24: toolbox 也钉到存储节点(与 mon/osd/mgr 同一个道理)。
    #   toolbox.yaml 是上游 manifest(无亲和性), 不钉的话它会落在 worker 上(实机落在 3-35),
    #   于是"ceph 只装在 master"这个约定看起来没生效 —— 用户实际提过这个问题。
    #   它不写本地数据、不影响数据面, 所以失败只 warn 不阻断。
    #   ⚠ 实测: Rook reconcile 不会回滚这里 patch 的 nodeSelector(改 CR 注解触发 reconcile 后仍在),
    #     故直接 patch deployment 即可, 不必往 toolbox.yaml 里塞(nodeSelector 里放 label)。
    _TB_PATCH="{\"spec\":{\"template\":{\"spec\":{\"nodeSelector\":{\"${LABEL_KEY}\":\"${CEPH_NODE_LABEL#*=}\"},\"tolerations\":[{\"key\":\"node-role.kubernetes.io/control-plane\",\"operator\":\"Exists\",\"effect\":\"NoSchedule\"}]}}}}"
    SSH "${K} -n ${CEPH_NAMESPACE} patch deploy rook-ceph-tools --type=merge -p '${_TB_PATCH}' >/dev/null 2>&1" \
        && ok "  toolbox 已钉到存储节点(${CEPH_NODE_LABEL})" \
        || warn "  toolbox 钉节点失败(不影响部署; 它只是 CLI pod, 可能落到非存储节点)"
    unset _TB_PATCH
    # ★ 2026-09-24 事故修复: toolbox 必须重启 + 确认 ceph CLI 真的可用, 再进 [7/8]。
    #   幂等卸载旧集群时 Rook 会**删除并重建** rook-ceph-mon Secret, 而**已挂载**到旧 toolbox
    #   Pod 的 keyring 不会随 kubelet 刷新(实机: 同一 Pod 里 ceph.conf 更新到 04:55, keyring
    #   仍停在 04:17=旧集群) → 之后每次 `exec deploy/rook-ceph-tools -- ceph ...` 都报
    #   "[errno 13] RADOS permission denied"(stderr, 被下面的 2>/dev/null 吞掉, stdout 为空),
    #   后果三连: ① 预调优(clock skew / osd_memory_target)静默失效; ② [7/8] 永远等不到
    #   HEALTH_OK(白等 900s 后误报"Ready 但未 HEALTH_OK", 明明集群是好的); ③ 旧版还会因
    #   空输出把 grep 管道打成非 0 → set -e 当场中断部署(就是本轮中断的直接原因)。
    #   重启让 Pod 重新挂载新 keyring, 并在此显式确认 ceph -s 可执行 —— 后面 [7/8] 的
    #   "phase=Ready 即 toolbox 可用" 假设才成立。
    if [ "${_TB_EXISTED}" = "1" ]; then
        say "  重启已有 toolbox(刷新旧集群 keyring)并确认 ceph CLI 可用..."
        SSH "${K} -n ${CEPH_NAMESPACE} rollout restart deploy/rook-ceph-tools >/dev/null 2>&1" || true
    else
        say "  全新 toolbox(无需重启), 等待 ceph CLI 可用..."
    fi
    _tb_wait="${CEPH_TOOLBOX_WAIT_SECONDS:-300}"
    case "${_tb_wait}" in ''|*[!0-9]*) _tb_wait=300 ;; esac
    _tb_tries=$(( _tb_wait / 5 )); [ "${_tb_tries}" -ge 1 ] || _tb_tries=1
    _TB_OK=0
    for _ti in $(seq 1 "${_tb_tries}"); do
        if SSH "${K} -n ${CEPH_NAMESPACE} exec deploy/rook-ceph-tools -- timeout 10 ceph -s >/dev/null 2>&1"; then
            _TB_OK=1; break
        fi
        sleep 5
    done
    [ "${_TB_OK}" = "1" ] && ok "  toolbox ceph CLI 可用" \
        || warn "  toolbox ${_tb_wait}s 内 ceph -s 仍不可用(集群仍会继续等待; 状态行可能显示 health=unknown) —— 可手工: kubectl -n ${CEPH_NAMESPACE} rollout restart deploy/rook-ceph-tools"
    unset _TB_OK _ti _tb_wait _tb_tries _TB_EXISTED

    # ★ 2026-11-20 单节点/osd 故障域: Ceph 启动时 mgr 会用**默认 CRUSH 规则**(replicated_rule,
    #   host 故障域)创建 `.mgr` 池。单节点只有 1 个 host, size>1 时该 PG 永远 undersized/
    #   inactive → HEALTH_WARN, 且 MDS/外部 CephFilesystem 可能卡 creating(实机 10.66.3.165)。
    #   这里在首次 phase=Ready 时确保 osd 域规则存在, 把它设为 osd_pool_default_crush_rule,
    #   并纠正已存在的 `.mgr` 池; 后续默认池也走 osd 域。
    _ceph_ensure_osd_crush_default() {
        local _rules _rule_id
        _rules="$( (SSH "${K}" -n "${CEPH_NAMESPACE}" exec deploy/rook-ceph-tools -- \
            timeout 15 ceph osd crush rule ls 2>/dev/null) || true )"
        if ! printf '%s\n' "${_rules}" | grep -qx 'cubestack-osd'; then
            SSH "${K}" -n "${CEPH_NAMESPACE}" exec deploy/rook-ceph-tools -- \
                timeout 15 ceph osd crush rule create-replicated cubestack-osd default osd >/dev/null 2>&1 \
                || return 1
        fi
        _rule_id="$( (SSH "${K}" -n "${CEPH_NAMESPACE}" exec deploy/rook-ceph-tools -- \
            timeout 15 ceph osd crush rule dump cubestack-osd -f json 2>/dev/null) || true )"
        _rule_id="$(printf '%s' "${_rule_id}" | sed -n 's/.*"rule_id"[[:space:]]*:[[:space:]]*\([0-9][0-9]*\).*/\1/p' | head -1)"
        [ -n "${_rule_id}" ] || return 1
        SSH "${K}" -n "${CEPH_NAMESPACE}" exec deploy/rook-ceph-tools -- \
            timeout 15 ceph config set global osd_pool_default_crush_rule "${_rule_id}" >/dev/null 2>&1 || return 1
        # ★ 2026-11-28(CodeRabbit): 不能把"查询超时/失败"当成"池不存在"。
        #   旧写法 `if SSH ... timeout 15 ceph osd pool get .mgr size; then` 中, timeout(124)
        #   或 exec/ssh 失败都会走 else 分支 → 跳过纠正并 return 0 → 调用方置 _CEPH_TUNED=1
        #   不再重试, 单个 .mgr 池可能永远停在 host 规则(单节点 size>1 时 PG 永远 inactive)。
        #   现在: 只有明确读到 ENOENT(池确实不存在)才跳过; 其余失败一律返回非 0 让下一轮重试。
        local _mgr_rc=0 _mgr_out=""
        _mgr_out="$( (SSH "${K}" -n "${CEPH_NAMESPACE}" exec deploy/rook-ceph-tools -- \
            timeout 15 ceph osd pool get .mgr size 2>&1) )" || _mgr_rc=$?
        if [ "${_mgr_rc}" -eq 0 ]; then
            # ⚠ 实机: `osd pool set <pool> crush_rule <数字ID>` 报 "crush rule N does not exist";
            #   用规则名才生效(2026-11-20)。osd_pool_default_crush_rule 仍用数字 ID(config 语义)。
            # ⚠ 已存在的 .mgr 池不会跟随 osd_pool_default_size/min_size(那两项只影响后续新建池),
            #   必须显式纠正 size/min_size; 否则单节点 size=3/min_size=2 时 PG 永远 inactive,
            #   HEALTH_OK 等不到。任一项失败都返回非 0, 让等待循环下一轮重试(幂等)。
            local _mgr_size_flag=""
            [ "${CEPH_POOL_REPLICAS:-3}" -eq 1 ] && _mgr_size_flag="--yes-i-really-mean-it"
            SSH "${K}" -n "${CEPH_NAMESPACE}" exec deploy/rook-ceph-tools -- \
                timeout 15 ceph osd pool set .mgr crush_rule cubestack-osd >/dev/null 2>&1 || return 1
            SSH "${K}" -n "${CEPH_NAMESPACE}" exec deploy/rook-ceph-tools -- \
                timeout 15 ceph osd pool set .mgr size "${CEPH_POOL_REPLICAS}" ${_mgr_size_flag} >/dev/null 2>&1 || return 1
            SSH "${K}" -n "${CEPH_NAMESPACE}" exec deploy/rook-ceph-tools -- \
                timeout 15 ceph osd pool set .mgr min_size "${CEPH_POOL_MIN_SIZE}" >/dev/null 2>&1 || return 1
        elif ! printf '%s' "${_mgr_out}" | grep -qE 'ENOENT.*(pool|\.mgr)|unrecognized pool'; then
            # 非 ENOENT 的失败(超时 124 / exec·ssh 255 / keyring 未刷新等): 无法确认池不存在,
            # 不能跳过纠正(CodeRabbit 2026-11-28)
            return 1
        fi
        return 0
    }

    # ★ 2026-11-20 单节点 PG 上限: 单节点 3 OSD 上 18 个池(内部 RBD/CephFS + RGW + 外部池)
    #   总 PG 345, size=3 时每 OSD 有效 PG=345 > Ceph 默认 mon_max_pg_per_osd=250 →
    #   HEALTH_WARN "too many PGs per OSD"(实机 10.66.3.165)。单节点统一放宽到
    #   CEPH_SINGLE_MAX_PG_PER_OSD(默认 500); 多节点保持 Ceph 默认。
    _ceph_apply_single_node_pg_limit() {
        local _max="${CEPH_SINGLE_MAX_PG_PER_OSD:-500}"
        case "${_max}" in ''|*[!0-9]*) _max=500 ;; esac
        [ "${CEPH_TOPOLOGY_EFFECTIVE:-}" = "single" ] || return 0
        SSH "${K}" -n "${CEPH_NAMESPACE}" exec deploy/rook-ceph-tools -- \
            timeout 15 ceph config set global mon_max_pg_per_osd "${_max}" >/dev/null 2>&1 || return 1
        return 0
    }

    # 等待 CephCluster Ready + HEALTH_OK(最长 900s; 备份恢复认领旧 OSD 数据比新建更慢)
    # 每 10s 轮询; Ready 后经 toolbox 执行 ceph -s 提取关键行(health/mon/osd/pgs),
    # 每 30s 打印一行状态到终端(= 完整部署日志 /tmp/cubestack-cluster-install.log), 便于观察收敛进度。
    say "[7/8] 等待 Ceph 集群就绪(最长 900s, ceph -s HEALTH_OK)..."
    CLUSTER_OK=0
    CLUSTER_EXPECTED_WARN=0   # 单盘无冗余(size=1)时 POOL_NO_REDUNDANCY 属预期, 视为可用
    _CEPH_TUNED=0   # 阈值预调优标记(第一次 phase=Ready 时设, 避免 clock skew 卡等待)
    _CEPH_OSD_RETRIED=0   # 0-OSD 自愈一次性标记(见下方 2026-10-14 修复)
    _OSD_SHORT_STREAK=0   # OSD 不足连续观测次数(仅在 OSD 数不再增加时累加)
    _OSD_LAST_N=0         # 上一轮观测到的 OSD 数(用于识别仍在启动)
    for i in $(seq 1 90); do
        _ph="$( (SSH "${K} -n ${CEPH_NAMESPACE} get cephcluster rook-ceph -o jsonpath='{.status.phase}' 2>/dev/null" || true) )"
        if [ "${_ph}" = "Ready" ]; then
            # ★ 2026-09-06 修复: 阈值在等待**开始前**就设置, 否则等待期间用默认 0.05s,
            #   mon 初始偏差 0.5~1.2s → 恒 HEALTH_WARN clock skew → 白等 900s 或超时。
            #   phase=Ready 即 mon 已起, 立即放宽阈值, 之后轮询才可能到 HEALTH_OK。
            #   (toolbox 是否可用由 [6/8] 的重启+闸门保证 —— 2026-09-24 起不再假设"Ready 就等于
            #    ceph CLI 能跑通", 旧 keyring 场景下这个假设是错的。)
            if [ "${_CEPH_TUNED:-0}" = "0" ]; then
                say "  预调优: mon clock skew 阈值 → 1.5s, mon_data_avail_warn → ${_CEPH_MON_AVAIL_WARN_EFF}%(在等待前设置, 避免卡 900s)..."
                SSH "${K} -n ${CEPH_NAMESPACE} exec deploy/rook-ceph-tools -- \
                    timeout 15 ceph config set mon mon_clock_drift_allowed 1.5 >/dev/null 2>&1" || true
                SSH "${K} -n ${CEPH_NAMESPACE} exec deploy/rook-ceph-tools -- \
                    timeout 15 ceph config set osd osd_memory_target $((CEPH_OSD_MEMORY_TARGET * 1024 * 1024 * 1024)) >/dev/null 2>&1" || true
                # 池默认副本数跟随 CEPH_POOL_REPLICAS: 2-OSD 小集群需显式设 2, 否则 Ceph 默认
                # osd_pool_default_size=3 → 恒 HEALTH_WARN(TOO_FEW_OSDS)。min_size 同步。
                # ★ 只有两项都真正生效才置 _CEPH_TUNED=1: toolbox 在 phase=Ready 瞬间可能尚不可用,
                #   旧实现在失败时也标记已调优 → 2 副本集群停在默认 size=3, 白等 900s 才告警
                #   (CodeRabbit 2026-11-11)。未生效则保持 0, 下一轮重试。
                _pool_tuned=0
                if SSH "${K} -n ${CEPH_NAMESPACE} exec deploy/rook-ceph-tools -- \
                    timeout 15 ceph config set global osd_pool_default_size ${CEPH_POOL_REPLICAS} >/dev/null 2>&1"; then
                    if SSH "${K} -n ${CEPH_NAMESPACE} exec deploy/rook-ceph-tools -- \
                        timeout 15 ceph config set global osd_pool_default_min_size ${CEPH_POOL_MIN_SIZE} >/dev/null 2>&1"; then
                        _pool_tuned=1
                    fi
                fi
                # mon 根盘可用率告警阈值: 单节点默认 20 / 多节点 30(Ceph 默认) / 显式 CEPH_MON_DATA_AVAIL_WARN;
                # 与预检同口径。失败同样不置 _CEPH_TUNED, 下一轮重试(避免阈值未下发, 根盘 ~30% 时白等 900s)。
                if [ "${_pool_tuned}" = "1" ]; then
                    SSH "${K} -n ${CEPH_NAMESPACE} exec deploy/rook-ceph-tools -- \
                        timeout 15 ceph config set global mon_data_avail_warn "${_CEPH_MON_AVAIL_WARN_EFF}" >/dev/null 2>&1" \
                        || _pool_tuned=0
                fi
                if [ "${_pool_tuned}" = "1" ]; then
                    _ceph_apply_single_node_pg_limit || _pool_tuned=0
                fi
                if [ "${_pool_tuned}" = "1" ] && [ "${CEPH_EFF_FAILURE_DOMAIN:-host}" = "osd" ]; then
                    _ceph_ensure_osd_crush_default || _pool_tuned=0
                fi
                if [ "${_pool_tuned}" = "1" ]; then
                    _CEPH_TUNED=1
                else
                    warn "  池副本/CRUSH 配置(size=${CEPH_POOL_REPLICAS}/min_size=${CEPH_POOL_MIN_SIZE}, fd=${CEPH_EFF_FAILURE_DOMAIN:-host})未生效, 下一轮重试 ..."
                fi
            fi
            _CEPH_SUM="$( (SSH "${K} -n ${CEPH_NAMESPACE} exec deploy/rook-ceph-tools -- timeout 15 ceph -s 2>/dev/null" || true) )"
            # ★★ 2026-09-24 事故修复(部署中断的直接原因): 下面每个 grep 都必须带 `|| true`。
            #   本脚本是 `set -euo pipefail`: grep 无匹配 → 管道整体非 0 → `_hl="$(...)"` 这个
            #   **赋值语句**也返回非 0 → set -e 当场终止模块(退出码 1), 日志上就是
            #   "[7/8] 等待… → 预调优… → 【错误】模块 [ceph] 执行失败", 中间什么都没有。
            #   而"ceph -s 取不到输出"是会真实发生的: 实机复现——phase 刚翻 Ready 的那一瞬
            #   toolbox 的 exec 还没通, ceph -s 返回空输出(错误在 stderr, 被 2>/dev/null 吞掉),
            #   于是一次瞬时抖动变成了整轮部署失败。语义上它只该表示"还没就绪, 继续等下一轮"。
            _hl="$(printf '%s\n' "${_CEPH_SUM}" | grep -oE 'HEALTH_(OK|WARN|ERR)' | head -1 || true)"
            _osd="$(printf '%s\n' "${_CEPH_SUM}" | grep -E '^\s+osd:' | sed 's/^\s*//' || true)"
            _osd_n="$(printf '%s' "${_osd}" | sed -nE 's/.*osd: ([0-9]+) osds:.*/\1/p')"
            # ★ 2026-10-19 实机根因: 新建集群 mon/mgr 刚起、OSD prepare 尚未完成时 ceph -s 可能
            #   短暂 HEALTH_OK(此时还没有 PG/OSD 状态)。旧逻辑据此提前放行 → 实际 0 OSD,
            #   继而 registry PVC 永久 Pending / rbd ls 挂起 / 整轮 --fresh 失败。
            #   就绪判据必须是 HEALTH_OK **且 OSD>0**。
            # 就绪判据: HEALTH_OK 且 OSD 数 >= 配置的池副本数(CEPH_POOL_REPLICAS)。
            # 旧判据只要求 OSD>0: Rook 在 OSD 刚 in、尚未更新 health 的瞬间可能短暂 HEALTH_OK,
            # 随后因 "OSD count 2 < osd_pool_default_size 3" 变 HEALTH_WARN, 旧逻辑提前放行,
            # 后面的 clock-skew/daemon 滚动等待再空等 600s(2026-11-11 实机)。
            _pool_n="${CEPH_POOL_REPLICAS:-3}"
            # ★ 2026-11-27(单盘场景): size=1 时 Ceph **必然**报
            #   HEALTH_WARN: POOL_NO_REDUNDANCY (N pool(s) have no replicas configured) ——
            #   单盘物理上无法有冗余, 该告警不会自行消失。旧逻辑会白等 900s 后降级继续。
            #   这里在已调优且没有其他告警时, 把"仅 POOL_NO_REDUNDANCY"视为预期可用。
            _expected_warn=0
            if [ "${_hl}" = "HEALTH_WARN" ] && [ "${_CEPH_TUNED:-0}" = "1" ] \
               && [ "${_pool_n}" -eq 1 ] 2>/dev/null; then
                _health_detail="$( (SSH "${K}" -n "${CEPH_NAMESPACE}" exec deploy/rook-ceph-tools -- \
                    timeout 15 ceph health detail 2>/dev/null) || true )"
                if printf '%s' "${_health_detail}" | grep -q 'POOL_NO_REDUNDANCY\|no replicas configured'; then
                    _other_warn="$(printf '%s\n' "${_health_detail}" \
                        | grep -E '^\[(WRN|ERR)\]' | grep -v 'POOL_NO_REDUNDANCY' || true)"
                    [ -z "${_other_warn}" ] && _expected_warn=1
                fi
            fi
            if [ "${_hl}" = "HEALTH_OK" ] && [ "${_osd_n:-0}" -ge "${_pool_n}" ] 2>/dev/null; then
                ok "  Ceph 集群 HEALTH_OK(${_osd_n} OSD, pool size ${_pool_n})"
                CLUSTER_OK=1
                break
            elif [ "${_expected_warn}" = "1" ]; then
                warn "  Ceph 可用: HEALTH_WARN(POOL_NO_REDUNDANCY) 属单盘无冗余拓扑预期(不再等待 900s)"
                CLUSTER_OK=1
                CLUSTER_EXPECTED_WARN=1
                break
            fi
            # ★ 2026-11-11(CodeRabbit): OSD 是逐个起来的 —— 新建 3-OSD 集群在第一个 OSD
            #   in 时 ceph 就会报 "1 < osd_pool_default_size 3"(TOO_FEW_OSDS), 此时其余
            #   prepare 可能仍在进行。旧逻辑首次观测即 exit 1, 会把正常启动误判为永久不足。
            #   现在: OSD 数仍在增加 → 重置计数继续等; 只有"连续 >=60s 无增长 + 已无
            #   prepare 在跑"才提前失败, 否则继续轮询(最长仍受 900s 上限约束)。
            _osd_short=0
            if [ "${_osd_n:-0}" -ge 1 ] 2>/dev/null && [ "${_osd_n:-0}" -lt "${_pool_n}" ] 2>/dev/null \
                && printf '%s' "${_CEPH_SUM}" | grep -qE 'TOO_FEW_OSDS|OSD count [0-9]+ < osd_pool_default_size'; then
                _osd_short=1
            fi
            if [ "${_osd_n:-0}" -gt "${_OSD_LAST_N:-0}" ] 2>/dev/null; then
                _OSD_LAST_N="${_osd_n:-0}"
                _OSD_SHORT_STREAK=0
            elif [ "${_osd_short}" = "1" ]; then
                _OSD_SHORT_STREAK=$(( ${_OSD_SHORT_STREAK:-0} + 1 ))
            else
                _OSD_SHORT_STREAK=0
            fi
            if [ "${_osd_short}" = "1" ] && [ "${_OSD_SHORT_STREAK:-0}" -ge 6 ]; then
                _prep_rc=0
                _prep_json="$(SSH "${K}" -n ${CEPH_NAMESPACE} get pods -o json 2>/dev/null)" || _prep_rc=$?
                if [ "${_prep_rc}" -ne 0 ]; then
                    say "  OSD 不足(${_osd_n}/${_pool_n})但无法读取 prepare 状态(查询失败), 继续等待"
                else
                    _prep_busy="$(printf '%s' "${_prep_json}" | python3 -c '
import json, sys
try:
    d = json.load(sys.stdin)
except Exception:
    sys.exit(0)
for p in d.get("items", []):
    n = (p.get("metadata") or {}).get("name", "")
    ph = (p.get("status") or {}).get("phase", "")
    if "osd-prepare" in n and ph in ("Pending", "Running"):
        print(n)
' || true)"
                    if [ -n "${_prep_busy}" ]; then
                        say "  OSD 不足(${_osd_n}/${_pool_n})但 prepare 仍在进行(${_prep_busy%%$'\n'*}); 继续等待"
                    else
                        err "  Ceph 只有 ${_osd_n} 个 OSD < 池副本数 ${_pool_n}(osd_pool_default_size): 集群不会 HEALTH_OK"
                        err "  已连续 ${_OSD_SHORT_STREAK} 轮(约 $(( _OSD_SHORT_STREAK * 10 ))s)无增长且无 prepare 在跑"
                        err "  常见根因: 某存储节点 DiskPressure/taint → Rook 跳过该节点 OSD(mon 也可能被驱逐)"
                        err "  核对: kubectl -n ${CEPH_NAMESPACE} get pods -o wide; kubectl -n ${CEPH_NAMESPACE} logs deploy/rook-ceph-operator | grep -E 'skipping creation of OSDs|placement settings do not match'"
                        err "  处置(二选一):"
                        err "    ① 释放/清理该节点根盘后重跑 --steps ceph(推荐, 恢复 ${_pool_n} 副本);"
                        err "    ② 明确接受 ${_osd_n} 副本: cluster.conf 设 CEPH_POOL_REPLICAS=${_osd_n} CEPH_POOL_MIN_SIZE=1 后重跑"
                        exit 1
                    fi
                fi
            fi
            if [ "${i}" -eq 1 ] || [ $((i % 3)) -eq 0 ]; then
                # 同上: 每个 grep 都带 `|| true`(set -e + pipefail 下无匹配会致命; 这几行只在
                # 取到 ceph -s 输出时才走到, 但输出可能是残缺的, 不能假设字段一定在)
                _mon="$(printf '%s\n' "${_CEPH_SUM}" | grep -E '^\s+mon:' | sed 's/^\s*//' || true)"
                _osd="$(printf '%s\n' "${_CEPH_SUM}" | grep -E '^\s+osd:' | sed 's/^\s*//' || true)"
                _pgs="$(printf '%s\n' "${_CEPH_SUM}" | grep -E '^\s+pgs:' | sed 's/^\s*//' || true)"
                _warn_summary=""
                if [ "${_hl}" = "HEALTH_WARN" ]; then
                    _hd_warn="$( (SSH "${K}" -n "${CEPH_NAMESPACE}" exec deploy/rook-ceph-tools -- \
                        timeout 15 ceph health detail 2>/dev/null) || true )"
                    _warn_summary="$(printf '%s\n' "${_hd_warn}" \
                        | grep -E '^\[(WRN|ERR)\]' | head -1 | sed -E 's/^\[(WRN|ERR)\] //' || true)"
                fi
                say "  [${i}/90] phase=${_ph} health=${_hl:-unknown}; ${_mon:-mon:?} ${_osd:-osd:?} ${_pgs:-pgs:?}${_warn_summary:+; 告警: ${_warn_summary}}(继续等待)"
                # ★ 2026-10-14 自愈(实机 0-OSD 事故): phase=Ready 但 OSD 恒为 0 —— osd-prepare
                #   是**一次性 Job**, 盘点被跳过(如 ceph-volume inventory 因 nbd 残留崩溃)时它
                #   已 Completed, 单纯等待永远不会出现 OSD。此处**一次性**重触发: 删除已完成的
                #   osd-prepare Job(按名字 grep, 不依赖 label), operator 会自动重建并重跑盘点
                #   (前提条件已由 [3/8] 的 nbd 清理等修复)。只做一次, 不与 operator 循环对抗。
                if [ "${_CEPH_OSD_RETRIED}" = "0" ] && [ "${i}" -ge 6 ] \
                    && printf '%s' "${_osd}" | grep -q 'osd: 0 osds:'; then
                    warn "  phase=Ready 但 OSD 恒为 0(>60s): 自愈重放(清 nbd 残留 → 删 prepare Job → 重启 operator)..."
                    # 完整配方(2026-10-14 实机验证三步, 缺一不可):
                    #   ① nbd 残留可能被**显式 modprobe**重新载入(黑名单只挡别名自动加载), 自愈需重放清理;
                    #   ② 删除已完成的 osd-prepare Job(按名字 grep, 不依赖 label);
                    #   ③ **重启 operator 强制重建** —— 实机: 仅删 Job 时 operator 不会自动重建, 必须踢一步。
                    _nbd_cleared=0
                    for _hn2 in "${CEPH_NODE_HOSTS[@]}"; do
                        _ip2=""; _user2="${SSH_USER:-ubuntu}"
                        for line in "${NODES[@]:-}"; do
                            [ -z "${line}" ] && continue
                            node_parse "${line}"
                            [ "${NODE_HOSTNAME}" = "${_hn2}" ] && { _ip2="${NODE_IP}"; _user2="${NODE_USER}"; break; }
                        done
                        [ -n "${_ip2}" ] || continue
                        case "$(_ceph_nbd_clear_one "${_ip2}" "${_user2}")" in
                            CLEARED|UNLOADED|ABSENT) warn "    ${_hn2}: nbd 已置零/清除(CSI 再 modprobe 为 no-op)"; _nbd_cleared=$((_nbd_cleared + 1)) ;;
                            IN-USE|STILL-PRESENT) warn "    ${_hn2}: nbd 仍无法置零(0 OSD 根因; 需停 CSI nodeplugin 或重启)" ;;
                            *) : ;;
                        esac
                    done
                    for _pj in $( (SSH "${K} -n ${CEPH_NAMESPACE} get jobs -o name 2>/dev/null" || true) | grep osd-prepare || true); do
                        SSH "${K} -n ${CEPH_NAMESPACE} delete ${_pj} --ignore-not-found >/dev/null 2>&1" || true
                    done
                    SSH "${K} -n ${CEPH_NAMESPACE} rollout restart deploy/rook-ceph-operator >/dev/null 2>&1" || true
                    warn "    自愈重放完成(nbd 清理 ${_nbd_cleared} 台); operator 重建 prepare 后应出现 OSD"
                    unset _hn2 _ip2 _user2 _pj _nbd_cleared
                    _CEPH_OSD_RETRIED=1
                fi
            fi
        elif [ "${i}" -eq 1 ] || [ $((i % 6)) -eq 0 ]; then
            say "  [${i}/90] phase=${_ph:-未知}(尚未 Ready, 继续等待)..."
        fi
        sleep 10
    done
    if [ "${CLUSTER_OK}" = "1" ]; then
        if [ "${CLUSTER_EXPECTED_WARN:-0}" = "1" ]; then
            warn "  Ceph 集群可用(HEALTH_WARN: POOL_NO_REDUNDANCY, 单盘无冗余属预期)"
        else
            ok "  Ceph 集群 HEALTH_OK"
        fi
    else
        # 区分失败性质: Ready 但 HEALTH_WARN(如个别 OSD down)→ 可用, 警告继续;
        # 未 Ready(Progressing/Error)→ 硬失败 —— 否则 ceph_csi 模块必然报"未 Ready"且信息不如这里明确
        _ph_now="$( (SSH "${K} -n ${CEPH_NAMESPACE} get cephcluster rook-ceph -o jsonpath='{.status.phase}' 2>/dev/null" || true) )"
        if [ "${_ph_now}" = "Ready" ]; then
            # ★ 2026-10-19: Ready 但 OSD=0 不能只 warn 继续 —— 否则会进入 ceph-expose-external
            #   的官方导出, 在 0 OSD/PG inactive 上无限等待(实机 pending 15min+)。
            _osd_now="$( (SSH "${K} -n ${CEPH_NAMESPACE} exec deploy/rook-ceph-tools -- timeout 15 ceph -s 2>/dev/null") || true )"
            _osd_now="$(printf '%s\n' "${_osd_now}" | grep -E '^\s+osd:' | sed 's/^\s*//' || true)"
            [ -n "${_osd_now}" ] || _osd_now="${_osd:-}"
            if printf '%s' "${_osd_now}" | grep -q 'osd: 0 osds:'; then
                err "  Ceph 集群 Ready 但 OSD=0 —— 不能继续(官方导出会永久等待, CSI/PVC 必失败)"
                err "  常见根因: nbd 残留使 ceph-volume inventory 崩溃(No udev data for /sys/block/nbd0)"
                err "  排查: kubectl -n ${CEPH_NAMESPACE} logs job/rook-ceph-osd-prepare-<node> --tail=50"
                err "  处置: ① 停/删 RBD CSI nodeplugin; ② 各节点 modprobe -r nbd;"
                err "        ③ 确认 ls /sys/block/nbd* 为空; ④ 删 prepare Job + 重启 rook-ceph-operator;"
                err "        ⑤ 重跑 --steps ceph"
                exit 1
            fi
            _hd_now="$( (SSH "${K}" -n "${CEPH_NAMESPACE}" exec deploy/rook-ceph-tools -- \
                timeout 15 ceph health detail 2>/dev/null) || true )"
            _warn_now="$(printf '%s\n' "${_hd_now}" | grep -E '^\[(WRN|ERR)\]' | head -5 || true)"
            if [ -n "${_warn_now}" ]; then
                warn "  Ceph 集群 Ready 但未 HEALTH_OK; 当前告警:"
                while IFS= read -r _wl; do warn "    ${_wl}"; done <<< "${_warn_now}"
            else
                warn "  Ceph 集群 Ready 但未 HEALTH_OK(未取到 ceph health detail; ceph -s 见健康告警, 多数场景可继续)"
            fi
            warn "  查看完整告警: kubectl -n ${CEPH_NAMESPACE} exec deploy/rook-ceph-tools -- timeout 15 ceph health detail"
            if printf '%s' "${_hd_now}" | grep -q 'MON_DISK_LOW'; then
                warn "  MON_DISK_LOW(根盘可用率低)处置: 释放根盘空间, 或放宽阈值: kubectl -n ${CEPH_NAMESPACE} exec deploy/rook-ceph-tools -- timeout 15 ceph config set global mon_data_avail_warn 20(可按需调整 CEPH_MON_DATA_AVAIL_WARN)"
            else
                warn "  处置: 按上述告警处理后再执行; 多数场景可继续, 部署后可复查 ceph -s"
            fi
            unset _hd_now _warn_now _wl 2>/dev/null || true
        else
            err "  Ceph 集群 900s 内未 Ready(phase=${_ph_now:-未知}); 查看: kubectl -n ${CEPH_NAMESPACE} get cephcluster,pods / ceph -s; 常见: 磁盘未清理/内存不足/镜像未同步"
            exit 1
        fi
        unset _ph_now
    fi

    # ★ 2026-10-19: OSD 已就绪 → 把 nbd 从 nbds_max=0 恢复为默认设备。
    #   [3/8] 预载 nbds_max=0 是为了挡住 CSI 在 prepare 前重载出 /dev/nbd*; 此时 OSD 已稳定,
    #   CSI RBD 的 krbd 挂载需要 /dev/nbd*, 必须恢复(否则 PVC 挂载会失败)。
    say "  恢复各节点 nbd 默认设备(CSI RBD krbd 需要)..."
    for _hn4 in "${CEPH_NODE_HOSTS[@]}"; do
        _ip4=""; _user4="${SSH_USER:-ubuntu}"
        for line in "${NODES[@]:-}"; do
            [ -z "${line}" ] && continue
            node_parse "${line}"
            [ "${NODE_HOSTNAME}" = "${_hn4}" ] && { _ip4="${NODE_IP}"; _user4="${NODE_USER}"; break; }
        done
        [ -n "${_ip4}" ] || continue
        case "$(_ceph_nbd_restore_one "${_ip4}" "${_user4}")" in
            RESTORED) ok "    ${_hn4}: nbd 已恢复默认设备" ;;
            IN-USE)   warn "    ${_hn4}: nbd 有活跃会话, 跳过恢复(不打断在用卷)" ;;
            *)        warn "    ${_hn4}: nbd 恢复默认设备失败(CSI RBD 卷可能失败; 手工 modprobe nbd 后重跑)" ;;
        esac
    done
    unset _hn4 _ip4 _user4

    # ★ 备份/恢复已拆出为独立模块(2026-09-07): 部署不再自动备份, 降低部署复杂度。
    #   需要备份时单独执行: --steps ceph_backup(CEPH_BACKUP_ACTION=save), 见 15_ceph_backup.sh。

    # ★ 残留 rbd 映射清理(2026-09-07): 集群重建/删 ns 后, 旧集群的 CSI RBD 卷映射残留在
    #   内核(/sys/bus/rbd/devices/*), 用旧 keyring 持续认证新集群 → 内核日志刷屏
    #   "libceph: auth protocol 'cephx' authorization to osd failed: -13"。此处自动清理
    #   (保留在用卷, 如 registry-pvc); 手动重跑: tools/k8s/ceph-rbd-cleanup.sh
    say "  清理残留 rbd 内核映射(旧集群遗留, 避免 -13 认证刷屏)..."
    bash "${SCRIPT_DIR}/tools/k8s/ceph-rbd-cleanup.sh" \
        || warn "  rbd 残留清理失败(可手工 tools/k8s/ceph-rbd-cleanup.sh; 或重启节点清除)"

    # 调优 osd_memory_target / mon clock skew 阈值 —— 已在 [7/8] 等待循环第一次 phase=Ready 时
    # 预调优(_CEPH_TUNED=1), 这里仅兜底(集群超时未 Ready 等极端场景才重复设置, 幂等无害)。
    if [ "${_CEPH_TUNED:-0}" = "0" ]; then
        say "  设置 OSD osd_memory_target=${CEPH_OSD_MEMORY_TARGET}GiB(经 toolbox)..."
        SSH "${K} -n ${CEPH_NAMESPACE} exec deploy/rook-ceph-tools -- timeout 15 ceph config set osd osd_memory_target $((CEPH_OSD_MEMORY_TARGET * 1024 * 1024 * 1024)) >/dev/null 2>&1" || true
        # 放宽 mon 时钟偏差告警阈值(默认 0.05s 太严: NTP 同步后节点偏差仍可能 0.2~0.5s → 恒 HEALTH_WARN;
        # 2026-09-05 实测: 新 VM 时钟初始偏差可达 0.5~1.2s, chrony 收敛前会超 0.5s 阈值 → 恒 WARN。
        # 设 1.5s 消除误报(≤1.5s 对 Ceph 安全: mon 心跳/租约毫秒级, 1.5s 不影响 quorum);
        # 真实偏差由 chrony 持续收敛(见 setup-ntp.sh makestep 1 1 秒级对齐)。)
        say "  设置 mon clock skew 阈值=1.5s(默认 0.05s 过严, VM 初始偏差 0.5~1.2s 实测)..."
        SSH "${K} -n ${CEPH_NAMESPACE} exec deploy/rook-ceph-tools -- timeout 15 ceph config set mon mon_clock_drift_allowed 1.5 >/dev/null 2>&1" || true
        # ★ 池副本配置同样兜底(CodeRabbit 2026-11-11): 等待循环里 toolbox 若始终不可用,
        #   _CEPH_TUNED 会保持 0。不能带着 Ceph 默认 osd_pool_default_size=3 继续 —— 少 OSD
        #   集群会持续 TOO_FEW_OSDS/降级。两项都成功才完成; 仍失败则硬失败, 不再静默继续。
        _pool_tuned=0
        if SSH "${K} -n ${CEPH_NAMESPACE} exec deploy/rook-ceph-tools -- \
            timeout 15 ceph config set global osd_pool_default_size ${CEPH_POOL_REPLICAS} >/dev/null 2>&1"; then
            if SSH "${K} -n ${CEPH_NAMESPACE} exec deploy/rook-ceph-tools -- \
                timeout 15 ceph config set global osd_pool_default_min_size ${CEPH_POOL_MIN_SIZE} >/dev/null 2>&1"; then
                _pool_tuned=1
            fi
        fi
        if [ "${_pool_tuned}" = "1" ]; then
            _ceph_apply_single_node_pg_limit || _pool_tuned=0
        fi
        if [ "${_pool_tuned}" = "1" ]; then
            SSH "${K}" -n ${CEPH_NAMESPACE} exec deploy/rook-ceph-tools -- \
                timeout 15 ceph config set global mon_data_avail_warn "${_CEPH_MON_AVAIL_WARN_EFF}" >/dev/null 2>&1 \
                || _pool_tuned=0
        fi
        if [ "${_pool_tuned}" = "1" ] && [ "${CEPH_EFF_FAILURE_DOMAIN:-host}" = "osd" ]; then
            _ceph_ensure_osd_crush_default || _pool_tuned=0
        fi
        if [ "${_pool_tuned}" = "1" ]; then
            _CEPH_TUNED=1
        else
            err "  Ceph 池副本/CRUSH 配置未能应用(size=${CEPH_POOL_REPLICAS}/min_size=${CEPH_POOL_MIN_SIZE}, fd=${CEPH_EFF_FAILURE_DOMAIN:-host}); 不继续"
            err "        默认 size=3 会让少 OSD 集群持续降级; 处置: 确认 toolbox 可用后重跑 --steps ceph"
            err "        排查: kubectl -n ${CEPH_NAMESPACE} get deploy rook-ceph-tools; kubectl -n ${CEPH_NAMESPACE} logs deploy/rook-ceph-tools --tail=50"
            exit 1
        fi
    fi
    # ★ 清残留 clock skew 告警(2026-09-05 事故): 时间已同步但 ceph 仍报 MON_CLOCK_SKEW ——
    #   chrony 收敛前记录的 skew 被 mon 缓存, timecheck 不会自动重采样刷新(恒定值如 1.233s)。
    #   消除方法: ① 全节点 chronyc makestep 硬对齐 ② 重启 mon deployments 触发 timecheck 重检。
    # ★ 2026-11-27 优化(optimize-single-ceph): 旧实现**无条件**重启全部 mon —— 即使 [7/8]
    #   已经拿到 HEALTH_OK。单节点只有 1 个 mon, 重启 = quorum 完全中断 + 健康重新收敛,
    #   会让"健康检查"看起来非常慢(明明已经 OK, 又被自己重启成 WARN 再等)。现在:
    #     · HEALTH_OK → 直接跳过(没有任何 clock skew 告警可清);
    #     · 仅在 ceph health detail 确实含 MON_CLOCK_SKEW 时才 makestep + 重启 mon;
    #     · 所有 ceph 查询加 timeout, 防 mon 卡死时 exec 永久阻塞整个等待循环。
    if [ "${CLUSTER_OK:-0}" = "1" ]; then
        if [ "${CLUSTER_EXPECTED_WARN:-0}" = "1" ]; then
            ok "  Ceph 已可用(仅 POOL_NO_REDUNDANCY 预期告警) → 跳过 clock skew 清理与 mon 重启"
        else
            ok "  Ceph 已 HEALTH_OK → 跳过 clock skew 清理与 mon 重启(避免单节点 quorum 重建)"
        fi
    else
        say "  清 mon clock skew 残留告警(chronyc makestep + 必要时重启 mon)..."
        for _hn3 in "${CEPH_NODE_HOSTS[@]}"; do
            _ip3=""
            for line in "${NODES[@]:-}"; do
                [ -z "${line}" ] && continue
                node_parse "${line}"
                [ "${NODE_HOSTNAME}" = "${_hn3}" ] && { _ip3="${NODE_IP}"; break; }
            done
            [ -n "${_ip3}" ] || continue
            node_ssh "${_ip3}" "$(ssh_user_for_ip "${_ip3}")" "sudo chronyc makestep >/dev/null 2>&1 || true; sudo chronyc -a makestep >/dev/null 2>&1 || true" || true
        done
        # 只在确有 MON_CLOCK_SKEW 时重启 mon; 其它 WARN(如 PG_DEGRADED/OSD_DOWN)重启 mon
        # 不会改善, 反而制造一次 quorum 重建 → 跳过。
        _need_mon_restart=0
        _hd="$( (SSH "${K}" -n "${CEPH_NAMESPACE}" exec deploy/rook-ceph-tools -- \
            timeout 15 ceph health detail 2>/dev/null) || true )"
        printf '%s\n' "${_hd}" | grep -q 'MON_CLOCK_SKEW' && _need_mon_restart=1
        if [ "${_need_mon_restart}" = "1" ]; then
            # 重启 mon deployments 触发 timecheck 重新采样(Rook 会重建, quorum 短暂重建, 不影响存储)。
            # ★ 2026-11-20: 只重启**实际存在**的 mon(单节点只有 mon-a; 写死 a/b/c 会对不存在的
            #   Deployment 报错并空等 rollout status)。
            _MON_DEPLOYS="$(SSH "${K}" -n "${CEPH_NAMESPACE}" get deploy --no-headers \
                -o custom-columns=NAME:.metadata.name 2>/dev/null | awk '/^rook-ceph-mon-/' || true)"
            for _md in ${_MON_DEPLOYS}; do
                SSH "${K} -n ${CEPH_NAMESPACE} rollout restart deploy/${_md} >/dev/null 2>&1" || true
            done
            for _md in ${_MON_DEPLOYS}; do
                SSH "${K} -n ${CEPH_NAMESPACE} rollout status deploy/${_md} --timeout=120s >/dev/null 2>&1" || true
            done
            unset _MON_DEPLOYS _md
            # 重启后等 timecheck 重检(最多 60s)
            _SKEW_CLEAR=0
            for _i2 in $(seq 1 6); do
                _hl2="$( (SSH "${K}" -n "${CEPH_NAMESPACE}" exec deploy/rook-ceph-tools -- \
                    timeout 15 ceph -s 2>/dev/null || true) | grep -oE 'HEALTH_(OK|WARN)' | head -1 || true)"
                [ "${_hl2}" = "HEALTH_OK" ] && { _SKEW_CLEAR=1; break; }
                sleep 10
            done
            if [ "${_SKEW_CLEAR}" = "1" ]; then
                ok "  Ceph 集群 HEALTH_OK(clock skew 已清除)"
            else
                warn "  clock skew 未完全清除(可手工: 全节点 chronyc makestep 后 kubectl -n rook-ceph rollout restart deploy/rook-ceph-mon-a)"
            fi
        else
            warn "  Ceph 未 HEALTH_OK 但 health detail 无 MON_CLOCK_SKEW → 跳过 mon 重启(重启不会改善当前告警)"
        fi
        unset _need_mon_restart _hd _i2 _hl2 _SKEW_CLEAR 2>/dev/null || true
    fi
fi   # _CEPH_SKIP_CLUSTER=1 → 跳过集群内 CephCluster 创建

# ---------------- 7.9) 恢复被"覆盖预检/优雅卸载"停用的 Ceph 卷消费者(2026-10-10; 2026-10-13 修订) ----------------
# 覆盖安装时, ceph-cleanup.sh ⓪ 步与 05_k8s_registry 卸载分支会 scale 0 registry 与
# cubestack-operator(消灭在飞 IO / 防重建竞态)。停机方在 scale 0 前用注解
# cubestack.io/pre-stop-replicas 记下原副本数(stop_mark_replicas, 见 lib-common.sh),
# 此处**只恢复带注解的对象**到记录值, 恢复后清除注解:
#   · --fresh 路径: 旧集群已整簇重建, 新 registry 由 k8s_deploy 拉起(恢复 = no-op);
#   · --steps ceph(K8s 保留): 把停掉的消费者拉回, 避免"停了不恢复"。
# ⚠ 2026-10-13(CodeRabbit 评审修复): 旧实现"对象存在即 replicas=1"会在**任何** ceph 模块
#   成功时执行 —— 普通 --steps ceph(本轮从未停机)也会把运维手动调整的副本数静默压回 1,
#   且停机前副本数非 1 时恢复丢失原值。标记驱动后: 无注解 = 从未被本工具停机 → 一律不动。
# ⚠ registry 是 kubespray 建的**裸 ReplicaSet**(`rs/registry`; 2026-10-13 实机验证: `deploy
#   registry` 不存在 —— 旧代码的停机/恢复对 registry 全部静默空转), 故与停机侧对称走 rs。
# ⚠ 失败路径兜底(2026-10-13 CodeRabbit): 本模块若在 7.9 之前 exit 1(如集群 900s 未 Ready),
#   或整轮部署异常退出, 由 deploy-cluster.sh 的 EXIT 钩子调用**同一函数**
#   stop_restore_known_consumers 恢复 —— 消费者不会因一次失败停在 0。
_patch_ceph_daemon_placement
# 存量 daemon 模板 patch 会触发滚动(mon/osd/mgr); 等 Ceph 恢复 HEALTH_OK 再继续, 避免
# ceph_csi/registry 在恢复期创建卷。全新安装时模板已带 toleration → 上面跳过 → 无额外等待。
if [ "${CEPH_MODE:-internal}" = "internal" ] && [ "${_CEPH_SKIP_CLUSTER:-0}" = "0" ]; then
    # ★ 2026-11-27 优化(optimize-single-ceph): 只有真的 patch 了 daemon 模板(会触发
    #   mon/mgr/osd 滚动)才需要等健康恢复; 全新安装模板已带 toleration → 无滚动 →
    #   跳过这段等待(单节点上它是又一圈"健康检查"空转)。
    if [ "${_CEPH_PLACEMENT_PATCHED:-0}" = "1" ]; then
        say "等待 Ceph daemon 滚动后恢复 HEALTH_OK(最长 600s)..."
        _HL_OK=0
        for _i in $(seq 1 60); do
            _hl="$(SSH "${K}" -n ${CEPH_NAMESPACE} exec deploy/rook-ceph-tools -- timeout 15 ceph -s 2>/dev/null || true)"
            _hl="$(printf '%s\n' "${_hl}" | grep -oE 'HEALTH_(OK|WARN|ERR)' | head -1 || true)"
            [ "${_hl}" = "HEALTH_OK" ] && { _HL_OK=1; break; }
            sleep 10
        done
        if [ "${_HL_OK}" = "1" ]; then
            ok "  Ceph daemon 滚动后 HEALTH_OK"
        else
            warn "  Ceph daemon 滚动后未 HEALTH_OK(继续; 部署后用 ceph -s 复查)"
        fi
        unset _HL_OK _hl _i
    else
        say "  Ceph daemon placement 无需变更 → 跳过滚动后健康等待"
    fi
fi
unset _CEPH_PLACEMENT_PATCHED 2>/dev/null || true
stop_restore_known_consumers

# ---------------- 8) 汇总 ----------------
echo "---------------------------------------------"
ok "Ceph 存储集群部署完成(Rook ${ROOK_VERSION:-v1.21.1} / Ceph ${CEPH_VERSION})"
echo "  命名空间:    ${CEPH_NAMESPACE}"
if [ "${CEPH_MODE:-internal}" = "external" ]; then
    echo "  模式:        CEPH_MODE=external(外部 Ceph, 无集群内 CephCluster)"
    echo "  外部连接:    monitors=${CEPH_MONITORS:-<未配置>}  pool=${CEPH_POOL:-rbd}  user=${CEPH_USER:-admin}"
    echo "  资源查看:    kubectl -n ${CEPH_NAMESPACE} get deploy,cephconnection,csi.ceph.io"
    echo "  下一步:      部署模块 ceph_csi(CEPH_MODE=${CEPH_MODE} 自动调度, 创建 StorageClass ceph-block 指向外部 Ceph)"
else
    echo "  存储节点 label: ${CEPH_NODE_LABEL}"
    echo "  存储节点与裸盘:"
    for _hn in "${CEPH_NODE_HOSTS[@]}"; do echo "    ${_hn}: ${NODE_DISKS[${_hn}]:-<无>}"; done
    echo "  资源查看:    kubectl -n ${CEPH_NAMESPACE} get cephcluster,pods;  exec deploy/rook-ceph-tools -- ceph -s"
fi
echo "  下一步:      部署模块 ceph_csi(CEPH_MODE=${CEPH_MODE} 自动调度, 创建 rbd-pool + StorageClass ceph-block)"
echo "  registry 后端: REGISTRY_STORAGE_CLASS=ceph-block 时 registry PVC 走 ceph RBD(替代 local-path)"
echo "  使用文档:    docs/ceph-rook.md"
echo "  卸载:        先删 CephCluster(cleanupPolicy yes-really-destroy-data), 见 docs/ceph-rook.md §卸载"

# 优雅覆盖登记(到达此处=集群内 ceph 体系部署/`external 接入)成功)
record_installed_component "ceph"
}

# ---------------- 模块入口: 卸载 / 模式门禁 / 单节点分发 / 多节点引擎 ----------------
# CUBESTACK_CEPH_ENGINE_ONLY=1: 被单节点脚本 source 时只定义函数, 不执行入口逻辑。
if [ "${CUBESTACK_CEPH_ENGINE_ONLY:-0}" != "1" ]; then
    if [ "${CUBESTACK_MODULE_ACTION:-install}" = "uninstall" ]; then
        ceph_engine_uninstall
        exit $?
    fi
    case "${CEPH_MODE:-internal}" in
        none)
            say "CEPH_MODE=none, 跳过 Ceph"; exit 0 ;;
        internal|external) : ;;
        *)
            err "CEPH_MODE 非法: '${CEPH_MODE}'(只允许 none|external|internal)"; exit 1 ;;
    esac
    # internal + 单节点拓扑 → 交给独立脚本(它复用本文件的引擎, 设置单节点 profile)。
    if [ "${CEPH_MODE}" = "internal" ]; then
        _entry_hosts=()
        while IFS= read -r _h; do
            [ -n "${_h}" ] && _entry_hosts+=("${_h}")
        done < <(ceph_storage_hosts)
        unset _h
        if ! _entry_topo="$(ceph_topology_resolve "${CEPH_TOPOLOGY:-auto}" "${#_entry_hosts[@]}" "${CEPH_MIN_NODES:-3}")"; then
            err "Ceph 拓扑不满足: ${_entry_topo}"
            err "  可选: ① 调整 CEPH_NODES/CEPH_TOPOLOGY; ② CEPH_MODE=external 接入外部 Ceph; ③ CEPH_FALLBACK_TO_LOCALPATH=true 回退 local-path"
            exit 1
        fi
        if [ "${_entry_topo}" = "single" ]; then
            say "CEPH_TOPOLOGY=${CEPH_TOPOLOGY:-auto} → 单节点 Ceph(独立脚本, 复用同一部署引擎)"
            exec bash "${SCRIPT_DIR}/tools/k8s/ceph-single-node.sh"
        fi
        ceph_apply_effective_spec multi || exit 1
        if [ "${CEPH_EFF_MON_COUNT}" -gt "${#_entry_hosts[@]}" ]; then
            err "CEPH_MON_COUNT=${CEPH_EFF_MON_COUNT} > 存储节点 ${#_entry_hosts[@]} 台(allowMultiplePerNode=false): mon 无法全部调度"
            err "  处置: 降低 CEPH_MON_COUNT, 或增加 CEPH_NODES/调整 CEPH_TOPOLOGY"
            exit 1
        fi
        unset _entry_hosts _entry_topo
    fi
    ceph_engine_main
fi
