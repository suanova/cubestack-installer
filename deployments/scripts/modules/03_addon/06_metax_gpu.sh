#!/bin/bash
# ============================================================
# MODULE: metax_gpu
# DESC: 部署沐曦 MetaX GPU Operator(镜像推送 + Helm 离线渲染安装 + GPU 资源验证)
# PHASE: addon
# DEFAULT: 0
# REPEAT: 0
# TOGGLE: METAX_GPU_ENABLED
# ALIAS: gpu_operator
# UNINSTALL: 1
# REQUIRES: k8s_deploy k8s_registry
# 命名(2026-11-27): GPU operator 统一 <vendor>_gpu(metax_gpu/nvidia_gpu/amd_gpu/t_head_gpu),
#   避免 gpu_operator 只指沐曦造成歧义; 旧名 gpu_operator 保留为模块别名。
#   配置开关: METAX_GPU_ENABLED(旧名 GPU_OPERATOR_ENABLED 已移除)。
# 说明:
#   · 断点续跑: REPEAT:0 → 安装成功写入状态, 重跑部署自动跳过(不重复重装); --fresh 清状态后重装。
#     (幂等的就绪检查类模块(metallb/local_path/k8s_registry)用 REPEAT:1 每次执行)
#   · 版本不硬编码: 全部版本/路径由 cluster.conf METAX_* 配置派生, 升级只改 METAX_VERSION。
#   · 镜像加载方式: tar —— 从 METAX_OFFLINE_DIR(默认 offline-files/metax-gpu)加载离线 tar,
#             逐镜像 skopeo 推送到集群内置 registry(tar 由版本树提供)。
#   · 镜像目标: 集群内置 registry 的 METAX_REGISTRY(默认 registry.cubestack.io:5000/metax);
#     模块自动把宿主机 /etc/hosts 的 registry.cubestack.io/k8s-api 解析到正确 IP(registry VIP / API 入口,
#     不留 192.0.2.37 这类过期条目), 宿主机即可按域名 push 与 helm 连集群(外部机器同理改 /etc/hosts)。
#   · METAX_LIST_IMAGES=true 可仅打印所需镜像的 docker pull+save 命令(离线 tar 预置清单), 不部署。
#   · MACA 默认安装(2026-12-14): 推送 maca 镜像(本地 docker / 离线 tar / 在线, 逐级),
#     helm 显式 maca.deploy=true + payload 指向集群 registry; maca DS 自己维护 maca.ready 标签。
#     METAX_MACA_DEPLOY=false 可关闭(此时由 _metax_maca_ready_fallback 兜底补打标签)。
#   · 内核驱动镜像不在核心组件 tar 内: 优先本地 docker / METAX_OFFLINE_DIR 离线 tar;
#     仅在线安装(CUBESTACK_ONLINE=1)才回退 cr.metax-tech.com 在线拉取, 离线部署默认禁止公网下载。
#   · 安装: 修复官方 chart 的已知 bug(deployment 缺 namespace / openshift.deploy 默认 false)后
#     用 helm upgrade --install 原生安装(helm 自动装 CRD + 命名空间); 每次重部署先清理残留
#     (CR/CRD/命名空间/default 旧资源) → 等 operator DS/Pods 就绪 → 验证 metax-tech.com/gpu allocatable。
#   · master 节点: 用 mx-smi 在宿主机检测 GPU 卡; 检测到 GPU 的 master 自动移除 control-plane 污点并
#     uncordon(使其可调度, 供 PD 分离等 pod 使用); 无沐曦 GPU 的 master 保持默认不可调度。
#   · 设备属主前置(2026-10-13): 检测到 GPU 节点后调用 tools/node/ensure-containerd-device-ownership.sh,
#     确保 containerd device_ownership_from_security_context=true(非 root 容器打不开 /dev/mxcd 的
#     根因: 设备属主 root ⇒ EACCES, 而 mx-smi/device_count 表面全正常; 幂等, 键变化才重启 containerd;
#     开关 CONTAINERD_DEVICE_OWNERSHIP 默认 true)。已运行容器需重建才生效 —— 详见该工具头注释。
#   · 验证: tools/k8s/verify-metax-gpu.sh 或 --steps verify_metax_gpu(节点清单/汇总 + **非 root
#     权限探针**: runAsUser:1000 真实 open 设备 + torch.cuda.is_available(), 不通过即 exit 1)。
#   · 驱动部署方式(2026-11-23 Ubuntu 24.04 实机): METAX_DRIVER_DEPLOY=auto(默认) 时, 若
#     **所有有沐曦 PCI 设备(vendor 0x9999)的节点** mx-smi 都可用(宿主驱动已安装且可用),
#     则 driver.deploy=false, **不部署容器驱动**; driver-image(3.8.1.6/3.9.0.14)不含内核  # secret-scan: allow(驱动版本号)
#     6.8.0-139-generic 的 kernel_module, driver-init.sh 会先 build_kernel_module 再启动
#     driver-manager → 旧行为下 metax-driver 必然 CrashLoop。无 GPU 的 master 的 mx-smi
#     不可用不参与该判断; 有 PCI 但 mx-smi 不可用的节点才需要容器驱动(镜像须含对应内核模块)。
#   · 参考: Kubernetes 沐曦GPU Operator部署文档(metax-gpu-k8s 0.15.3)
# 数据源: cluster.conf (METAX_GPU_ENABLED / METAX_* / METAX_DRIVER_DEPLOY / REGISTRY_* / NODES / SSH_KEY_NAME)
# 用法:   sudo ./deploy-cluster.sh --enable metax_gpu  或  METAX_GPU_ENABLED=true
# ============================================================
set -euo pipefail

# shellcheck source=lib-common.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/../../lib-common.sh"
load_config

# 远端调用薄包装: 不读 stdin(< /dev/null), 避免在循环/here-string 中吞掉调用方输入。
# lib-common 未提供该包装, 本模块本地定义(与 tools/k8s/ceph-cleanup.sh 同口径)。
SSH_N() { SSH "$@" </dev/null; }

# 统计节点上的沐曦 PCI 设备数(不依赖驱动; vendor ID 0x9999)。
# 用途: mx-smi 不可用时区分"无 GPU 的 master"(PCI=0, 不参与驱动决策)与
#       "有卡但缺宿主驱动"(PCI>0 且 mx-smi unknown → 必须部署容器驱动)。
_node_metax_pci_count() {   # <ip> [user]
    local _ip="$1" _u="${2:-$(ssh_user_for_ip "$1")}" _n
    _n="$(ssh -i "${SSH_KEY}" -o BatchMode=yes ${SSH_OPTS} -o ConnectTimeout=8 "${_u}@${_ip}" '
        n=0
        for f in /sys/bus/pci/devices/*/vendor; do
            [ "$(cat "$f" 2>/dev/null)" = "0x9999" ] && n=$((n+1))
        done
        echo "$n"
    ' 2>/dev/null || true)"
    case "${_n}" in ''|*[!0-9]*) echo unknown ;; *) echo "${_n}" ;; esac
}

# ★ maca.ready 兜底标签(2026-12-07 实机 135 根因修复; 2026-12-14 起 maca DS 默认部署, 本兜底仅
#   METAX_MACA_DEPLOY=false 时生效):
#   gpu-device 设备插件 nodeSelector 要求 metax-tech.com/maca.ready=true; 该标签由
#   metax-maca DS 打(maca.deploy=true 时)。若显式关闭 maca DS(METAX_MACA_DEPLOY=false)
#   → 标签缺失 → 设备插件 0 副本 → GPU 资源永不注册, 尽管容器驱动已 bind+ready。容器驱动
#   内置 MACA runtime, 驱动就绪(driver.ready=true)即等效 maca 就绪 → 本函数对"有沐曦 PCI
#   设备 + 驱动已就绪 + 缺 maca.ready"的节点补打标签, 让设备插件正常拉起。
#   _MACA_DEPLOY=true(独立 maca DS 模式, 默认)时跳过 — 标签由 maca DS 自己维护。
# ★ 2026-12-08 pre-install 自动检测(用户口径): 先探测节点**宿主驱动**(mx-smi 可用 /
#   /dev/mxdev* / /proc/driver/maca)—— 宿主驱动已在 ⇒ pre-install 模式, 无 metax-driver
#   pod(driver.ready 永远不会出现), 直接补打 maca.ready; 未检测到宿主驱动才走原
#   driver.ready 等待(容器驱动模式)。自动选择, 显式 METAX_HOST_DRIVER 覆盖。
_node_has_host_driver() {   # <ip> <user> → yes|no|unknown
    ssh -i "${SSH_KEY}" -o BatchMode=yes ${SSH_OPTS} -o ConnectTimeout=8 "$2@$1" '
        if command -v mx-smi >/dev/null 2>&1 && mx-smi -L >/dev/null 2>&1; then
            echo yes; exit 0
        fi
        [ -e /dev/mxdev_ctl ] || ls /dev/mxdev* >/dev/null 2>&1 && { echo yes; exit 0; }
        [ -d /proc/driver/maca ] && { echo yes; exit 0; }
        echo no' </dev/null 2>/dev/null || echo unknown
}
_metax_maca_ready_fallback() {
    [ "${_MACA_DEPLOY}" = "false" ] || return 0
    [ "${METAX_PCI_NODES:-0}" -gt 0 ] || return 0
    local _labeled=0
    for _line in "${NODES[@]:-}"; do
        [ -z "${_line}" ] && continue
        node_parse "${_line}"
        [ -n "${NODE_IP}" ] || continue
        local _pci
        _pci="$(_node_metax_pci_count "${NODE_IP}" "${NODE_USER}")"
        [ "${_pci}" != "unknown" ] && [ "${_pci:-0}" -gt 0 ] 2>/dev/null || continue
        # pre-install 自动检测: 宿主驱动已在 → 直接补打 maca.ready(宿主驱动即 runtime,
        # 不存在也不会出现 metax-driver pod); 容器驱动模式才等 driver.ready 标签。
        local _mode="" _drv=""
        case "${METAX_HOST_DRIVER:-auto}" in
            true|yes|1) _mode="host" ;;
            false|no|0) _mode="container" ;;
            *)
                case "$(_node_has_host_driver "${NODE_IP}" "${NODE_USER}")" in
                    yes) _mode="host" ;;
                    no)  _mode="container" ;;
                    *)   _mode="unknown" ;;
                esac
                ;;
        esac
        if [ "${_mode}" = "host" ]; then
            ok "  ${NODE_HOSTNAME}(${NODE_IP}): 宿主驱动已检测到(mx-smi//dev/mxdev*) → pre-install 模式, 直接补打 maca.ready(跳过 driver.ready 等待)"
        else
            if [ "${_mode}" = "unknown" ]; then
                warn "  ${NODE_HOSTNAME}(${NODE_IP}): 宿主驱动探测失败(mx-smi//dev/mxdev* 均不可达) → 按**容器驱动**模式等待 driver.ready"
            fi
            # 等驱动就绪(driver.ready 标签由 metax-driver pod 打; 最长 120s)
            local _i
            for _i in $(seq 1 24); do
                _drv="$( (SSH "${K} get node ${NODE_HOSTNAME} -o jsonpath='{.metadata.labels}' 2>/dev/null" || true) | command grep -o '"metax-tech.com/driver.ready":"true"' || true)"
                [ -n "${_drv}" ] && break
                sleep 5
            done
            [ -n "${_drv}" ] || { warn "  节点 ${NODE_HOSTNAME}(${NODE_IP}) 容器驱动 120s 内未就绪(缺 driver.ready 标签), 跳过 maca.ready 兜底"; continue; }
        fi
        local _maca
        _maca="$( (SSH "${K} get node ${NODE_HOSTNAME} -o jsonpath='{.metadata.labels}' 2>/dev/null" || true) | command grep -o '"metax-tech.com/maca.ready":"true"' || true)"
        if [ -z "${_maca}" ]; then
            if SSH "${K} label node ${NODE_HOSTNAME} metax-tech.com/maca.ready=true --overwrite >/dev/null 2>&1"; then
                ok "节点 ${NODE_HOSTNAME}(${NODE_IP}) 已补打 maca.ready=true(模式=${_mode}; 解锁 gpu-device 设备插件)"
                _labeled=$((_labeled + 1))
            else
                warn "  节点 ${NODE_HOSTNAME}(${NODE_IP}) maca.ready 标签打标失败(gpu-device 将保持 0 副本, 手动: kubectl label node ${NODE_HOSTNAME} metax-tech.com/maca.ready=true)"
            fi
        fi
    done
    [ "${_labeled}" -gt 0 ] || return 0
    # 有补打 → 等设备插件拉起(最长 120s)并确认资源注册
    local _dev_ready=0
    for _i in $(seq 1 24); do
        _dev_ready="$( (SSH "${K} -n ${METAX_NAMESPACE} get ds --no-headers 2>/dev/null" || true) | awk '$1 ~ /gpu-device$/ && $2>0 && $2==$4 {r=1} END{print r+0}' )"
        [ "${_dev_ready}" = "1" ] && break
        sleep 5
    done
    [ "${_dev_ready}" = "1" ] \
        && ok "gpu-device 设备插件已就绪(等待 metax-tech.com/gpu 资源注册...)" \
        || warn "gpu-device 设备插件 120s 内未 Ready(用 kubectl -n ${METAX_NAMESPACE} get ds,pods 复查)"
}

# ---------------- 宿主机 mx-smi shim(容器化驱动节点; 对齐 nvidia-smi shim 口径) ----------------
# 容器驱动(driver-image)把完整驱动栈共享到宿主 /usr/local/metax/mxdriver.container/(实测
# worker01: bin/mx-smi 存在), 但**不在宿主 PATH** —— 排障时不便。本 shim:
#   · 写 /usr/local/metax/bin/mx-smi(LD_LIBRARY_PATH 指向 .container 根)+ /etc/profile.d 注入
#     登录 shell PATH;
#   · ⚠ 绝不写 /usr/local/bin 等默认 PATH: 本模块的宿主驱动探测(node_gpu_probe 经非交互 SSH
#     `command -v mx-smi`)若命中 shim 会误判"宿主驱动可用" → driver.deploy=false → 容器驱动
#     被拆 → 节点失去驱动(对齐 nvidia-smi shim 的 LookPath 教训); profile.d 只进登录 shell,
#     非交互探测不受影响;
#   · 宿主已有原生 mx-smi(默认 PATH)或目标已有非本工具文件 → 跳过, 绝不覆盖;
#   · 驱动根未就绪时 shim 运行期给出明确报错(driver DS 起来后自动可用)。
# 只处理 _DRIVER_DEPLOY=true(容器驱动)的节点; 宿主驱动节点本就有原生 mx-smi。
_metax_host_smi_shim() {
    [ "${_DRIVER_DEPLOY}" = "true" ] || return 0
    [ "${METAX_HOST_SMI_SHIM_ENABLED:-true}" = "true" ] || return 0
    [ "${METAX_PCI_NODES:-0}" -gt 0 ] || return 0
    say "  宿主机 mx-smi shim(容器化驱动节点; /usr/local/metax/bin, 不进默认 PATH)..."
    _MX_SHIM='#!/bin/sh
# cubestack-mx-smi-shim: managed by cubestack-installer (MetaX containerized driver)
_MX_ROOT="/usr/local/metax/mxdriver.container"
if [ ! -x "${_MX_ROOT}/bin/mx-smi" ]; then
    echo "mx-smi: 容器驱动根未就绪(${_MX_ROOT}); 检查 metax-driver DaemonSet(driver-image 初始化)" >&2
    exit 1
fi
exec env LD_LIBRARY_PATH="${_MX_ROOT}/lib:${_MX_ROOT}/lib64:${_MX_ROOT}/usr/lib${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}" \
    "${_MX_ROOT}/bin/mx-smi" "$@"'
    _MX_PROFILE='# cubestack: 宿主机 mx-smi shim(MetaX 容器化驱动; 不放默认 PATH, 避免宿主驱动探测误判)
case ":$PATH:" in
  *":/usr/local/metax/bin:"*) ;;
  *) PATH="/usr/local/metax/bin:$PATH"; export PATH ;;
esac'
    _mx_shim_b64="$(printf '%s\n' "${_MX_SHIM}" | base64 | tr -d '\n')"
    _mx_prof_b64="$(printf '%s\n' "${_MX_PROFILE}" | base64 | tr -d '\n')"
    _n=0; _skip=0; _fail=0
    for _line in "${NODES[@]:-}"; do
        [ -z "${_line}" ] && continue
        node_parse "${_line}"
        [ -n "${NODE_IP}" ] || continue
        _pci="$(_node_metax_pci_count "${NODE_IP}" "${NODE_USER}")"
        [ "${_pci}" != "unknown" ] && [ "${_pci:-0}" -gt 0 ] 2>/dev/null || continue
        _res="$(ssh -i "${SSH_KEY}" -o BatchMode=yes ${SSH_OPTS} -o ConnectTimeout=8 "${NODE_USER}@${NODE_IP}" \
            "${NODE_USER:+sudo -n }sh -c 'set -e
if command -v mx-smi >/dev/null 2>&1; then echo SKIP_NATIVE; exit 0; fi
if [ -e /usr/local/metax/bin/mx-smi ] && ! grep -q cubestack-mx-smi-shim /usr/local/metax/bin/mx-smi; then echo SKIP_CUSTOM; exit 0; fi
mkdir -p /usr/local/metax/bin
echo ${_mx_shim_b64} | base64 -d > /usr/local/metax/bin/mx-smi
chmod 0755 /usr/local/metax/bin/mx-smi
echo ${_mx_prof_b64} | base64 -d > /etc/profile.d/cubestack-mx-smi.sh
chmod 0644 /etc/profile.d/cubestack-mx-smi.sh
echo INSTALLED'" 2>/dev/null || true)"
        case "${_res}" in
            INSTALLED) ok "  ${NODE_HOSTNAME}(${NODE_IP}): 已写入 /usr/local/metax/bin/mx-smi(+ profile.d; 登录 shell 生效)"; _n=$((_n + 1)) ;;
            SKIP_NATIVE) say "  ${NODE_HOSTNAME}(${NODE_IP}): 检测到原生 mx-smi → 跳过"; _skip=$((_skip + 1)) ;;
            SKIP_CUSTOM) say "  ${NODE_HOSTNAME}(${NODE_IP}): 目标已存在(非本工具) → 跳过"; _skip=$((_skip + 1)) ;;
            *) warn "  ${NODE_HOSTNAME}(${NODE_IP}): shim 写入失败(SSH/sudo/权限?)"; _fail=$((_fail + 1)) ;;
        esac
    done
    ok "  宿主机 mx-smi shim: 写入 ${_n} / 跳过 ${_skip} / 失败 ${_fail}"
    unset _MX_SHIM _MX_PROFILE _mx_shim_b64 _mx_prof_b64 _n _skip _fail _line _pci _res
}

# 探测 metax 命名空间状态, 区分"确认不存在"与"探针失败":
#   0=确认已不存在(kubectl NotFound); 1=仍然存在; 2=无法确认(超时/传输/其它错误)
# ⚠ 不能把 timeout/SSH 失败当成"已删除" —— 否则会在 namespace 仍 Terminating 时
#   提前继续 helm --create-namespace, 安装失败(CodeRabbit)。
_metax_ns_probe() {   # <ns>
    local ns="$1" out
    if out="$(SSH_N "timeout 10 ${K} get ns ${ns} -o name 2>&1" 2>&1)"; then
        return 1
    fi
    case "${out}" in
        *"(NotFound)"*) return 0 ;;
        *) return 2 ;;
    esac
}

# 清理 metax operator 残留(CR / CRD / 命名空间 / default 旧资源 / 集群级 RBAC)。
# 安装路径(重装前清场)与卸载段(cluster-teardown)共用同一序列, 幂等。
_metax_cleanup_residual() {
    local _mns="${METAX_NAMESPACE:-metax-operator}" _mrel="${METAX_RELEASE_NAME:-metax-gpu-operator}"
    say "  清理残留(CR / CRD / ${_mns} 命名空间 / default 旧资源)..."
    # ★ 2026-11-16 实机: 这里**必须 --wait=false**。ClusterOperator 带 operator finalizer,
    #   而 helm uninstall 后 operator 已不在 → finalizer 无人摘; kubectl delete 默认 wait=true
    #   会一直等 CR 消失, 把组件清理拖到 600s 超时(现象: 卡在 ssh delete ... cluster-operator)。
    SSH "timeout 30 ${K} delete clusteroperator -n ${_mns} cluster-operator --ignore-not-found --wait=false >/dev/null 2>&1" || true
    # 控制器已卸载: 显式摘 finalizer, 否则 CR 永远 Terminating, 后续 ns/CRD 删除也被拖住。
    SSH "timeout 30 ${K} -n ${_mns} patch clusteroperator cluster-operator --type=merge -p '{\"metadata\":{\"finalizers\":null}}' >/dev/null 2>&1" || true
    # 有界等待 CR 真正消失(最多 20s; 摘 finalizer 后通常立即完成)
    # CodeRabbit: 用 SECONDS 截止时间, 并给远端 kubectl 加 timeout —— 仅累计 sleep
    # 时, 一次卡住的 SSH/kubectl 会让"20s 上限"失效。
    local _wc_end=$((SECONDS + 20))
    while [ "${SECONDS}" -lt "${_wc_end}" ]; do
        SSH_N "timeout 10 ${K} -n ${_mns} get clusteroperator cluster-operator >/dev/null 2>&1" || break
        sleep 2
    done
    unset _wc_end
    # 共享助手: 先摘残留 CR 的 finalizer 再有界删除(防 CRD 卡在 customresourcecleanup; 2026-10-23)
    delete_crd_with_finalizer_cleanup clusteroperators.gpu.metax-tech.com
    SSH "${K} patch ns ${_mns} --type=merge -p '{\"metadata\":{\"finalizers\":null}}' >/dev/null 2>&1" || true
    SSH "timeout 30 ${K} delete ns ${_mns} --ignore-not-found --force --grace-period=0 --wait=false >/dev/null 2>&1" </dev/null || true
    # 有界等待命名空间真正消失(最多 60s): 摘掉 CR finalizer 后通常几秒完成;
    # 不等待就立刻 helm upgrade --create-namespace 会撞上 Terminating namespace(安装失败)。
    # 同上: SECONDS 截止 + 远端 kubectl timeout; 仅 NotFound 才算"已删除",
    # 超时/传输失败视为未知并继续重试(不能提前结束等待)。
    local _wn_end=$((SECONDS + 60)) _st=2
    while [ "${SECONDS}" -lt "${_wn_end}" ]; do
        # 必须在 if 里取状态: set -e 下裸调用返回 1/2 会直接退出模块
        if _metax_ns_probe "${_mns}"; then
            _st=0
        else
            _st=$?
        fi
        [ "${_st}" = "0" ] && break
        sleep 3
    done
    if [ "${_st}" = "1" ]; then
        warn "  ${_mns} 在 60s 内未删除(继续; helm --create-namespace 失败时需手工清理残留 finalizer)"
    elif [ "${_st}" = "2" ]; then
        warn "  ${_mns} 状态无法确认(探针超时/传输失败), 继续; helm --create-namespace 失败时需手工清理残留 finalizer"
    fi
    unset _wn_end _st
    # 清理集群级残留(ClusterRole/RoleBinding 无命名空间资源; 无 Helm 标签时 helm 无法接管 → 必须删掉)
    for _cr in $(SSH "${K} get clusterrole -o name 2>/dev/null" | grep -i 'metax' || true); do
        SSH "${K} delete ${_cr} --ignore-not-found >/dev/null 2>&1" || true
    done
    for _crb in $(SSH "${K} get clusterrolebinding -o name 2>/dev/null" | grep -i 'metax' || true); do
        SSH "${K} delete ${_crb} --ignore-not-found >/dev/null 2>&1" || true
    done
    for _res in "deployment ${_mrel}-metax-operator" "job metax-pre-delete" \
                "service controller-manager-metrics-service" "service upgrade-webhook-service" \
                "serviceaccount metax-operator" "serviceaccount metax-gpu-scheduler" \
                "serviceaccount metax-maca" "serviceaccount metax-pre-delete" \
                "configmap metax-pre-delete-configmap"; do
        SSH "${K} delete ${_res} -n default --ignore-not-found >/dev/null 2>&1" || true
    done
    SSH "${K} delete clusterrolebinding metax-operator-rolebinding metax-gpu-scheduler --ignore-not-found >/dev/null 2>&1" || true
    sleep 3
}

# 卸载分支(优雅覆盖): 存在性检查 → helm uninstall(尽力) → 残留清理序列(与安装前清场同款)。
# ⚠ 位于 TOGGLE 检查之前: METAX_GPU_ENABLED=false 时旧 operator 也要能卸。
if [ "${CUBESTACK_MODULE_ACTION:-install}" = "uninstall" ]; then
    init_remote_kubectl || exit 1
    _mns="${METAX_NAMESPACE:-metax-operator}"
    _mrel="${METAX_RELEASE_NAME:-metax-gpu-operator}"
    _have=0
    SSH "${K} -n ${_mns} get deploy ${_mrel}-metax-operator --no-headers >/dev/null 2>&1" && _have=1
    SSH "${K} get ns ${_mns} >/dev/null 2>&1" && _have=1
    SSH "${K} get crd clusteroperators.gpu.metax-tech.com >/dev/null 2>&1" && _have=1
    if [ "${_have}" = "0" ]; then
        say "  metax GPU operator 不存在, 跳过"
        exit 0
    fi
    if command -v helm >/dev/null 2>&1 && sync_kubeconfig >/dev/null 2>&1; then
        say "  metax: helm uninstall ${_mrel}(ns=${_mns})..."
        helm uninstall "${_mrel}" -n "${_mns}" --wait --timeout 180s >/dev/null 2>&1 \
            || warn "  helm uninstall 未完成(残留由清理序列兜底)"
    else
        warn "  helm 不可用 / kubeconfig 同步失败 → 跳过 helm uninstall, 直接残留清理"
    fi
    _metax_cleanup_residual
    ok "  metax GPU operator 已卸载"
    exit 0
fi

# ---------------- 镜像列表模式(METAX_LIST_IMAGES=true 仅打印离线 save 清单, 不部署) ----------------
# 离线 tar 方式需在联网机器 pull+save 到 METAX_OFFLINE_DIR, 本模式打印所需镜像与保存命令。
if [ "${METAX_LIST_IMAGES:-false}" = "true" ]; then
    _save_cmd() {
        local img="$1" fname
        fname="$(echo "${img}" | sed 's#/#_#g; s#:#_#g').tar"
        echo "  docker pull ${img}"
        echo "  docker save ${img} -o ${METAX_OFFLINE_DIR}/${fname}"
    }
    echo "=============================================="
    echo "沐曦 GPU Operator 所需镜像(版本 v${METAX_VERSION}, 目标仓库 ${METAX_REGISTRY})"
    echo "  核心组件(离线 tar 由版本树/镜像组提供, 见 versions/base.yaml 的 metax-gpu-operator 组):"
    for c in ${METAX_IMAGE_COMPONENTS}; do
        echo "    cr.metax-tech.com/cloud/${c}:${METAX_VERSION}"
    done
    echo "  MACA SDK(metax-maca DS payload; 源镜像 cr.metax-tech.com/public-library/${METAX_MACA_IMAGE#*:}):"
    _save_cmd "cr.metax-tech.com/public-library/${METAX_MACA_IMAGE}"
    echo "  内核驱动(不在核心组件 tar 内, 需手动 pull+save; 或 METAX_DRIVER_DEPLOY=false 用宿主机驱动免该镜像):"
    _save_cmd "cr.metax-tech.com/public-cloud-release/driver-image:${METAX_DRIVER_VERSION}"
    echo "=============================================="
    echo "  说明: tar 由版本树提供, 放入 METAX_OFFLINE_DIR=${METAX_OFFLINE_DIR}, 按 METAX_TAR_PATTERN=${METAX_TAR_PATTERN} 自动推送"
    echo "  METAX_MACA_DEPLOY=${METAX_MACA_DEPLOY:-true} 时 maca 镜像是硬依赖(缺失则部署失败)。"
    exit 0
fi

# ---- 开关 ----
[ "${METAX_GPU_ENABLED:-false}" = "true" ] \
    || { say "METAX_GPU_ENABLED=false, 跳过沐曦 GPU Operator"; exit 0; }

init_remote_kubectl || exit 1

# ---------------- 派生变量(全部来自 cluster.conf, 无硬编码) ----------------
CHART_DIR="${METAX_CHART_DIR:-${METAX_PKG_DIR}/metax-operator}"   # 修复后的 chart 目录(直接 helm 安装, 不重新解包)
WORK_DIR="${METAX_PKG_DIR}/_work"
RENDER_YAML="${WORK_DIR}/metax-render.yaml"
REGISTRY_BASE="${REGISTRY_DOMAIN}:${REGISTRY_PORT}"    # 集群内置 registry(registry.cubestack.io:5000, 节点/chart/宿主统一用域名)
# 推送到集群 registry 用直连端点(绕开宿主 DNAT 转发, 大镜像/大 blob 传输更稳, 避免 broken pipe):
#   REGISTRY_DIRECT = metallb→VIP:PORT / nodeport→首个 master:REGISTRY_NODEPORT(见 lib-common)
PUSH_REGISTRY="${REGISTRY_DIRECT}/metax"

# 推送 skopeo(脚本级重试 3 次): 大 blob(如 driver-image)连接中途断开时, skopeo 的 --retry-times
# 不覆盖 blob 上传阶段的失败, 这里整体重试 skopeo copy。用法: _push_skopeo <src> <dst>
_push_skopeo() {
    local src="$1" dst="$2" n=1 err
    # 本机(尤其 CLI 容器内)无 /etc/containers 时, skopeo 读 trust policy 会 fatal 报错;
    # policy 已在 lib-common.sh(ensure_skopeo_policy)source 时生成, 这里再兜底一次(幂等)。
    ensure_skopeo_policy
    for n in 1 2 3; do
        if skopeo copy --quiet --src-tls-verify=false --dest-tls-verify=false \
            --dest-no-creds "${src}" "${dst}" 2>/tmp/skopeo-err; then
            rm -f /tmp/skopeo-err; return 0
        fi
        err="$(tail -1 /tmp/skopeo-err 2>/dev/null || true)"
        if [ "${n}" -lt 3 ]; then
            warn "  推送失败(第 ${n}/3 次: ${err}), 3s 后重试整包..."
            sleep 3
        fi
    done
    rm -f /tmp/skopeo-err
    return 1
}

# registry 是否已有该 tag? 优先 skopeo inspect 目标 tag(与 push 同通道 PUSH_REGISTRY、同 repo,
# 大镜像只拉 manifest/config 不传 blob); skopeo 缺失时退回 curl 查 tags/list。
# 注意: tags/list 路径必须带命名空间 /metax(与 PUSH_REGISTRY 的仓库路径一致),
#       旧实现漏掉它打到 /v2/<comp> 404, 误判不存在 → 已推过的镜像又被重推(如大镜像 driver-image)。
_reg_has_tag() {   # <comp> <ver>
    local comp="$1" ver="$2" repo="${PUSH_REGISTRY#*/}"
    if command -v skopeo >/dev/null 2>&1; then
        skopeo inspect --tls-verify=false --no-creds "docker://${PUSH_REGISTRY}/${comp}:${ver}" >/dev/null 2>&1 && return 0
    fi
    curl -s -m 6 "http://${REGISTRY_DIRECT}/v2/${repo}/${comp}/tags/list" 2>/dev/null | grep -q "\"${ver}\""
}

# ---------------- 前置检查 ----------------
say "检查沐曦 GPU Operator 前置条件..."
[ -d "${CHART_DIR}" ] || { err "修复后的 helm chart 目录不存在: ${CHART_DIR}(应放在 deployments/cubestack-addon/metax-gpu-operator/metax-operator)"; exit 1; }
command -v helm >/dev/null 2>&1 || { err "未找到 helm(需 3.0+); 请先安装 Helm"; exit 1; }
command -v skopeo >/dev/null 2>&1 || { warn "未找到 skopeo(离线 tar 推送将不可用)"; }
# skopeo 所需最小 trust policy 已在 lib-common.sh source 时自动生成(ensure_skopeo_policy)
# 宿主机 /etc/hosts 每次部署统一更新为正确 IP(不允许遗留 192.0.2.37 等过期条目):
#   REGISTRY_DOMAIN → REGISTRY_IP(集群内置 registry VIP, 供宿主按域名 push)
#   API_DOMAIN      → API_ENTRY_IP(API Server 入口: kube-vip 已绑 → VIP, 未绑 → 首个 master)
# 复用 lib-common 的 ensure_hosts_entry(先删旧行再写当前 IP, 无 grep 守卫 → 多集群不残留旧 IP)
API_ENTRY_IP="$(api_entry_ip)" || exit 1
ensure_hosts_entry "${REGISTRY_IP}" "${REGISTRY_DOMAIN}"
ensure_hosts_entry "${API_ENTRY_IP}" "${API_DOMAIN}"
grep -qE "^${REGISTRY_IP}[[:space:]]+${REGISTRY_DOMAIN}" /etc/hosts 2>/dev/null \
    || warn "无法写入宿主机 /etc/hosts(非 root?), ${REGISTRY_DOMAIN}/${API_DOMAIN} 可能无法从宿主按域名访问"
# registry(MetalLB VIP)就绪存在时序竞态: Service EXTERNAL-IP 出现后, speaker ARP 通告 /
# 数据面就绪需要数秒(metallb: kube-proxy DNAT/speaker 通告; nodeport: kube-proxy 规则) →
# 首次 curl 可能瞬时失败。重试 30s(每 2s 一次)。注: 不能依赖 ping(ICMP 无 DNAT 规则必回
# "port unreachable"), 只能 curl 服务端口。预检用 REGISTRY_DIRECT(直连端点, 见 lib-common)。
_registry_ready=0
for _t in $(seq 1 15); do
    if curl -s -m 8 "http://${REGISTRY_DIRECT}/v2/" >/dev/null 2>&1; then
        _registry_ready=1
        break
    fi
    say "  registry ${REGISTRY_DIRECT}/v2/ 未就绪, ${_t}/15 次重试中(${REGISTRY_SERVICE_TYPE:-nodeport} 数据面初始化) ..."
    sleep 2
done
[ "${_registry_ready}" = "1" ] \
    || { err "集群内置 registry ${REGISTRY_DIRECT}/v2/ 30s 内仍不可达(当前 REGISTRY_SERVICE_TYPE=${REGISTRY_SERVICE_TYPE:-nodeport}; nodeport 应能直连 <master>:${REGISTRY_NODEPORT:-31148}, metallb 检查 MetalLB VIP 与 registry Service 状态)"; exit 1; }
ok "registry ${REGISTRY_DIRECT}/v2/ 可达"
SSH "${K} get nodes --no-headers >/dev/null 2>&1" \
    || { err "无法访问集群(${FIRST_MASTER}); 检查 kubectl/集群状态"; exit 1; }
# helm 需要从宿主连 API Server: 下载集群 admin.conf 并同步到 ~/.kube/config
# (每次部署后执行, 确保安装机 kubectl/helm 可访问集群; 合并而非覆盖, 避免破坏其他集群配置)
# 宿主机 kubectl/helm 访问集群: 复用 lib-common 的 sync_kubeconfig(server→API_DOMAIN + 宿主机 DNAT)
sync_kubeconfig \
    && ok "宿主机 ~/.kube/config 已同步(admin.conf → API ${API_DOMAIN}→${API_ENTRY_IP})" \
    || { err "宿主机无法访问集群(admin.conf 下载/同步失败; 检查 ${FIRST_MASTER} 的 /etc/kubernetes/admin.conf, 以及 ${API_DOMAIN}→${API_ENTRY_IP} 解析)"; exit 1; }
ok "前置检查通过(registry=${REGISTRY_BASE}, API=${API_DOMAIN}→${API_ENTRY_IP})"

# ---------------- 0. GPU 厂商检测(NVIDIA PCI + 沐曦 mx-smi)决定等待路径 ----------------
# 逐节点探测三个厂商(2026-10-22 用户口径: 只有都未检测到, 才允许称"纯 CPU"):
#   · NVIDIA: PCI vendor 0x10de(sysfs, 不依赖驱动)
#   · 沐曦:   mx-smi 'Attached GPUs'(依赖驱动); mx-smi 不可用 → 状态未知, 不判定纯 CPU
#   · AMD:    PCI vendor 0x1002 + class 0x03xxxx, 或 /dev/kfd
#   · 有沐曦 GPU 节点 → 完整等待: 全部组件 DaemonSet Ready + 解除 master 污点 + allocatable 验证
#   · 无沐曦 GPU(即使有 NVIDIA/AMD GPU) → 快速路径: 只等 metax-gpu-operator deployment 与
#     metax-gpu-label DaemonSet Ready(不再等 driver/gpu-device/scheduler/topo)
say "检测集群 GPU 厂商(逐节点: NVIDIA PCI + 沐曦 mx-smi + 沐曦 PCI 0x9999 + AMD PCI)..."
HAS_GPU_NODE="0"; GPU_BOARD_COUNT="0"
HAS_NVIDIA_GPU="0"; HAS_AMD_GPU="0"; METAX_UNKNOWN="0"; AMD_UNKNOWN="0"
METAX_PCI_NODES="0"; METAX_PCI_NO_DRIVER="0"; METAX_PCI_UNKNOWN="0"
for _line in "${NODES[@]:-}"; do
    [ -z "${_line}" ] && continue
    node_parse "${_line}"
    [ -n "${NODE_IP}" ] || continue
    read -r _nv _mx _amd <<< "$(node_gpu_probe "${NODE_IP}" "" 1)"
    _nv="$(printf '%s' "${_nv:-0}" | tr -d '[:space:]' | grep -E '^[0-9]+$' || echo 0)"
    _amd="$(printf '%s' "${_amd:-unknown}" | tr -d '[:space:]')"
    _mxpci="$(_node_metax_pci_count "${NODE_IP}" "${NODE_USER}")"
    if [ "${_mxpci}" = "unknown" ]; then
        METAX_PCI_UNKNOWN="$((METAX_PCI_UNKNOWN + 1))"
    elif [ "${_mxpci}" -gt 0 ] 2>/dev/null; then
        METAX_PCI_NODES="$((METAX_PCI_NODES + 1))"
    fi
    if [ "${_mx:-unknown}" != "unknown" ] && [ "${_mx:-0}" -gt 0 ] 2>/dev/null; then
        HAS_GPU_NODE="1"; GPU_BOARD_COUNT="$((GPU_BOARD_COUNT + _mx))"
        ok "节点 ${NODE_HOSTNAME}(${NODE_IP}) 检测到 ${_mx} 张沐曦 GPU(PCI ${_mxpci})"
    else
        if [ "${_mxpci}" != "unknown" ] && [ "${_mxpci:-0}" -gt 0 ] 2>/dev/null; then
            # 有沐曦 PCI 设备但 mx-smi 不可用 = 缺宿主驱动 → 该节点需要容器驱动
            METAX_PCI_NO_DRIVER="$((METAX_PCI_NO_DRIVER + 1))"
            warn "节点 ${NODE_HOSTNAME}(${NODE_IP}) 有 ${_mxpci} 个沐曦 PCI 设备, 但 mx-smi 不可用(缺宿主驱动)"
        elif [ "${_nv}" -gt 0 ] 2>/dev/null; then
            HAS_NVIDIA_GPU="1"
            say "节点 ${NODE_HOSTNAME}(${NODE_IP}) 无沐曦 GPU(检测到 ${_nv} 个 NVIDIA PCI 设备; 非纯 CPU)"
        elif [ "${_amd:-unknown}" != "unknown" ] && [ "${_amd:-0}" -gt 0 ] 2>/dev/null; then
            HAS_AMD_GPU="1"
            say "节点 ${NODE_HOSTNAME}(${NODE_IP}) 无沐曦 GPU(检测到 ${_amd} 个 AMD GPU; 非纯 CPU)"
        elif [ "${_mx:-unknown}" = "unknown" ]; then
            METAX_UNKNOWN="1"
            say "节点 ${NODE_HOSTNAME}(${NODE_IP}) 无沐曦 PCI 设备(mx-smi 不可用; 不判定为纯 CPU)"
        elif [ "${_amd:-unknown}" = "unknown" ]; then
            AMD_UNKNOWN="1"
            say "节点 ${NODE_HOSTNAME}(${NODE_IP}) 无沐曦 GPU(AMD 探测不可用; 不判定为纯 CPU)"
        else
            say "节点 ${NODE_HOSTNAME}(${NODE_IP}) 无沐曦 GPU"
        fi
    fi
done
if [ "${HAS_GPU_NODE}" = "1" ]; then
    ok "检测到沐曦 GPU 节点(共 ${GPU_BOARD_COUNT} 张卡), 保持完整等待流程(全部组件 DS Ready + allocatable 验证)"
elif [ "${HAS_NVIDIA_GPU}" = "1" ]; then
    warn "集群无沐曦 GPU(检测到 NVIDIA GPU): 采用快速路径, 仅等 operator + gpu-label Ready 即完成"
elif [ "${HAS_AMD_GPU}" = "1" ]; then
    warn "集群无沐曦 GPU(检测到 AMD GPU): 采用快速路径, 仅等 operator + gpu-label Ready 即完成"
elif [ "${METAX_UNKNOWN}" = "1" ] || [ "${AMD_UNKNOWN}" = "1" ]; then
    warn "集群未检测到沐曦 GPU(有厂商探测不可用, 状态未知): 采用快速路径; 不判定为纯 CPU"
else
    warn "集群未检测到 NVIDIA/沐曦/AMD GPU(纯 CPU): 采用快速路径, 仅等 operator + gpu-label Ready 即完成"
fi

# ---------------- 0.4 驱动部署方式(宿主驱动优先; 2026-11-23 Ubuntu 24.04 实机) ----------------
# 根因: driver-image(3.8.1.6 / 3.9.0.14)均不含 Ubuntu 24.04 当前内核  # secret-scan: allow(驱动版本号)
#   6.8.0-139-generic 的 kernel_module; driver-init.sh **先** build_kernel_module(拷贝
#   metax.ko/mxgvm.ko)**再**启动 driver-manager → 即使节点已装并加载宿主驱动(3.9.1.33),  # secret-scan: allow(驱动版本号)
#   metax-driver 仍 CrashLoopBackOff(pushd: .../6.8.0-139-generic: No such file)。
# 修法: 所有"有沐曦 PCI 设备"的节点 mx-smi 都可用时 → driver.deploy=false ——
#   CRD 支持 deploy 布尔量, operator 不再创建 metax-driver DS, 设备插件继续用宿主驱动。
#   注意: master 通常无 GPU(PCI=0), 其 mx-smi 不可用**不**代表缺驱动; 只看有 PCI 的节点。
#   有 PCI 但 mx-smi 不可用的节点才需要容器驱动(此时要求 driver-image 含对应内核模块)。
#   任一节点 PCI 探测失败(METAX_PCI_UNKNOWN>0)时状态未知, 保留容器驱动兜底。
_DRIVER_DEPLOY="${METAX_DRIVER_DEPLOY:-auto}"
# MACA 组件(#234 精简默认 false): 容器驱动 driver-image 已内置 MACA runtime —— 精简模式下
# 不再部署独立 metax-maca DS。⚠ 但 gpu-device 设备插件的 nodeSelector 要求
# `metax-tech.com/maca.ready=true`, 该标签原本由 maca DS 打 —— 精简模式下没人打 →
# 设备插件 0 副本 → GPU 资源永不注册(2026-12-07 实机 135: 透传/驱动/容器全就绪, 只缺此标签)。
# 兜底见 _metax_maca_ready_fallback(METAX_MACA_DEPLOY=false 时由本模块补打)。
# 2026-12-14 起默认部署独立 maca DS(METAX_MACA_DEPLOY=true, 镜像 maca:3.9.1.2-ubuntu24.04-amd64),
# 标签由 maca DS 自己维护, 兜底自动跳过。
_MACA_DEPLOY="${METAX_MACA_DEPLOY:-true}"
case "${_DRIVER_DEPLOY}" in
    true|false) ;;
    auto)
        # 只有"所有有沐曦 PCI 的节点 mx-smi 都可用"才切宿主驱动; 任一节点 PCI 探测失败
        # (状态未知)都必须保留容器驱动兜底, 否则可能把缺宿主驱动的节点误判为可用。
        if [ "${HAS_GPU_NODE}" = "1" ] && [ "${METAX_PCI_NO_DRIVER}" = "0" ] \
            && [ "${METAX_PCI_UNKNOWN}" = "0" ]; then
            _DRIVER_DEPLOY="false"
        else
            _DRIVER_DEPLOY="true"
        fi
        ;;
    *) err "METAX_DRIVER_DEPLOY=${_DRIVER_DEPLOY} 非法(可用 auto|true|false)"; exit 1 ;;
esac
if [ "${_DRIVER_DEPLOY}" = "false" ]; then
    ok "宿主驱动可用(${METAX_PCI_NODES} 个有沐曦 PCI 的节点 mx-smi 正常) → driver.deploy=false, 不部署容器驱动"
else
    say "driver.deploy=true(需要容器驱动 driver-image:${METAX_DRIVER_VERSION})"
    if [ "${METAX_PCI_NO_DRIVER}" -gt 0 ] 2>/dev/null; then
        warn "  ${METAX_PCI_NO_DRIVER} 个有沐曦 PCI 的节点 mx-smi 不可用(缺宿主驱动)"
        warn "  容器驱动镜像必须包含这些节点的内核模块, 否则 driver-init 会失败"
    elif [ "${METAX_PCI_UNKNOWN}" -gt 0 ] 2>/dev/null; then
        warn "  ${METAX_PCI_UNKNOWN} 个节点 PCI 探测失败, 无法确认宿主驱动状态"
    fi
fi

# ---------------- 0.5 节点运行时前置: 设备属主(非 root 访问 GPU 必需) ----------------
# 2026-10-13 实机根因: 设备插件注入的 /dev/mxcd 属主 = root(root:root 0600) ⇒ runAsUser:1000
# 的环境 open() EACCES、torch.cuda.is_available()=False —— 而 mx-smi/device_count 等表面检查
# 全部"正常"(详见 tools/node/ensure-containerd-device-ownership.sh 头注释)。
# 修复 = 节点 containerd device_ownership_from_security_context=true(按容器 runAsUser chown)。
# 仅对有 GPU 的节点执行(mx-smi 过滤在工具内部); 幂等; 仅在键变化时重启 containerd。
# ⚠ 厂商安装器(mx-ctk-installer)可能重写 config.toml —— 每次部署重跑本步兜底。
if [ "${HAS_GPU_NODE}" = "1" ]; then
    bash "${SCRIPT_DIR}/tools/node/ensure-containerd-device-ownership.sh" \
        || warn "  设备属主前置有失败节点(见上方清单) —— 非 root GPU 容器可能仍 EACCES; 可在节点上单独重跑本工具"
else
    say "  无沐曦 GPU 节点, 跳过设备属主前置(集群不跑 Metax 工作负载)"
fi

# ---------------- 1. 确认资源(修复后的 chart + 镜像 tar 来源) ----------------
say "[1/5] 确认资源: 修复后的 helm chart + 镜像 tar 来源 ..."
[ -f "${CHART_DIR}/Chart.yaml" ] || { err "修复后的 helm chart 不存在: ${CHART_DIR}(应放在 deployments/cubestack-addon/metax-gpu-operator/metax-operator)"; exit 1; }
mkdir -p "${WORK_DIR}"

# 修复官方 chart 的已知 bug(幂等; 修正后 helm install 才正确):
#   ① deployment 模板缺显式 namespace → 补 .Release.Namespace
#   ② clusteroperator 模板 openshift.deploy 无默认 → 默认 false(否则 CRD 要求 spec.openshift 有值而渲染为空)
#   ③ vendor.config 的 domain/charDev/driver/virtDriver 未加 | quote → 空值时渲染 null, CRD 要求 string
_patch_chart() {
    local d="${CHART_DIR}" ok=1
    grep -q 'namespace: {{ .Release.Namespace }}' "${d}/templates/deployment.yaml" 2>/dev/null \
        || sed -i '/^  name: {{ include "metax-operator.fullname" . }}$/a\  namespace: {{ .Release.Namespace }}' "${d}/templates/deployment.yaml" \
        || ok=0
    grep -q 'default false (.Values.openshift).deploy' "${d}/templates/clusteroperator.yaml" 2>/dev/null \
        || python3 - "${d}/templates/clusteroperator.yaml" << 'PY'
import re, sys
p = sys.argv[1]
s = open(p).read()
old = re.compile(r'\n  openshift:\n    \{\{- if \(hasKey \.Values\.openshift "deploy"\) \}\}\n    deploy:.*?\n    \{\{- end \}\}', re.S)
s = old.sub('\n  openshift:\n    deploy: {{ (default false (.Values.openshift).deploy) }}', s)
open(p, 'w').write(s)
PY
    grep -q 'default false (.Values.openshift).deploy' "${d}/templates/clusteroperator.yaml" 2>/dev/null || ok=0
    # ③ vendor 字段空值加 | quote(避免渲染 null)
    grep -q 'domain: {{ \$vendorConfig.domain | quote }}' "${d}/templates/_helpers.tpl" 2>/dev/null \
        || python3 - "${d}/templates/_helpers.tpl" << 'PY'
import re, sys
p = sys.argv[1]
s = open(p).read()
for k in ('domain', 'charDev', 'driver', 'virtDriver'):
    s = s.replace('{0}: {{ $vendorConfig.{0} }}\n'.format(k), '{0}: {{ $vendorConfig.{0} | quote }}\n'.format(k))
open(p, 'w').write(s)
PY
    grep -q 'domain: {{ \$vendorConfig.domain | quote }}' "${d}/templates/_helpers.tpl" 2>/dev/null || ok=0
    [ "${ok}" = "1" ] && say "  chart 已修复(namespace / openshift.deploy=false / vendor 引号)" \
                     || warn "  chart 修复可能未完全生效, 请检查 ${d}/templates"
}
# chart 为修复版(cubestack-addon/metax-gpu-operator/metax-operator), 幂等补丁兜底(重新解包/未修复场景自动修复)
_patch_chart
ok "资源就绪: chart=${CHART_DIR}(已修复) + 镜像来源=离线 tar"

# ---------------- 2. 镜像推送 ----------------
# 大 blob(如 driver-image)推送前先应用宿主 TCP 调优, 缓解 "connection reset by peer"(幂等, 失败不阻塞)
bash "${SCRIPT_DIR}/tools/node/net-tune.sh" >/dev/null 2>&1 \
    && say "  已应用宿主 TCP 网络调优(tools/node/net-tune.sh)" || true
say "[2/5] 推送沐曦镜像 → ${METAX_REGISTRY}(方式: 离线 tar) ..."

_PUSHED=0
# 从 METAX_OFFLINE_DIR(优先)/METAX_IMAGE_DIR 找匹配 tar, 逐镜像 skopeo 推送到集群内置 registry
ARCH="$(uname -m)"; case "${ARCH}" in x86_64|amd64) ARCH=amd64;; aarch64|arm64) ARCH=arm64;; *) ARCH=amd64;; esac
shopt -s nullglob
_TARS=("${METAX_OFFLINE_DIR}"/*.tar "${METAX_IMAGE_DIR}"/*.tar)
shopt -u nullglob
for t in "${_TARS[@]:-}"; do
    [ -f "${t}" ] || continue
    case "$(basename "${t}")" in *"${METAX_TAR_PATTERN}"*) ;; *) continue ;; esac
    src="$(tar_first_image_tag "${t}")"
    [ -n "${src}" ] || { warn "  跳过 $(basename "${t}"): 无法读取源镜像名(manifest.json)"; continue; }
    comp="${src%%:*}"; comp="${comp##*/}"     # .../cloud/gpu-label → gpu-label
    ver="${src##*:}"
    # 只推当前 gpu operator 需要的版本: maca/driver 只推配置版本, 核心组件只推本机架构的 METAX_VERSION
    case "${comp}" in
        maca)
            [ "${ver}" = "${METAX_MACA_IMAGE#*:}" ] || { say "  跳过非当前所需 ${comp}:${ver}"; continue; }
            ;;
        driver-image)
            [ "${ver}" = "${METAX_DRIVER_VERSION}" ] || { say "  跳过非当前所需 ${comp}:${ver}"; continue; }
            ;;
        *)
            case "${ver}" in
                ${METAX_VERSION}-${ARCH}|${METAX_VERSION}) ;;
                *) say "  跳过非当前所需 ${comp}:${ver}"; continue ;;
            esac
            ;;
    esac
    # 核心组件镜像带架构后缀(如 0.15.3-amd64 / 0.15.3-arm64): 单 arch 集群只推本机架构, 并去掉后缀
    # (chart 引用的是无后缀 ref: metax/gpu-label:0.15.3); driver 的版本后缀是 tag 一部分, 不处理。
    case "${ver}" in
        ${METAX_VERSION}-amd64|${METAX_VERSION}-arm64)
            _arch="${ver##*-}"
            [ "${_arch}" = "${ARCH}" ] || { say "  跳过非本机架构 ${comp}:${ver}"; continue; }
            ver="${METAX_VERSION}"
            ;;
    esac
    say "  推 ${comp}:${ver} ← $(basename "${t}")"
    _push_skopeo "docker-archive:${t}" "docker://${PUSH_REGISTRY}/${comp}:${ver}" \
        || { err "推送失败(3 次重试后) ${t} → ${PUSH_REGISTRY}/${comp}:${ver}"; exit 1; }
    _PUSHED=$((_PUSHED+1))
done
[ "${_PUSHED}" -gt 0 ] || { err "METAX_OFFLINE_DIR=${METAX_OFFLINE_DIR} / METAX_IMAGE_DIR=${METAX_IMAGE_DIR} 未找到匹配 ${METAX_TAR_PATTERN} 的 tar(请检查版本树, 或改 METAX_TAR_PATTERN)"; exit 1; }

# 驱动镜像(不在核心组件 tar 内): registry 已有 → 本地 docker → 离线 tar → 在线, 逐级尝试
push_extra() {   # <comp> <源镜像>  (如 driver-image cr.metax-tech.com/public-cloud-release/driver-image:<tag>)
    local comp="$1" src="$2" t found="" docker_src=""
    # ⓪ registry 已有该 tag → 跳过(避免重复推送大镜像); 只有确认不存在才走下方 docker/tar/在线重试链
    if _reg_has_tag "${comp}" "${src##*:}"; then
        ok "  ${comp}:${src##*:} 已在 registry, 跳过"; return 0
    fi
    # ① 本地 docker daemon 已有该镜像(按 名字:tag 精确匹配; 兼容无 registry 前缀的 maca:tag)
    #    → docker save 成临时 tar + skopeo docker-archive 推送(注: skopeo docker-daemon 传输在此 docker 上 API 版本过旧不可用)
    docker_src=""
    while IFS= read -r _ref; do
        case "${_ref}" in
            "${comp}:${src##*:}"|*/"${comp}:${src##*:}") docker_src="${_ref}"; break ;;
        esac
    done < <(sudo docker images --format '{{.Repository}}:{{.Tag}}' 2>/dev/null || true)
    if [ -n "${docker_src}" ]; then
        _tmp="/tmp/metax-${comp}-${src##*:}.tar"
        say "  推 ${comp}:${src##*:} ← 本地 docker(${docker_src})"
        if sudo docker save "${docker_src}" -o "${_tmp}" >/dev/null 2>&1 \
           && _push_skopeo "docker-archive:${_tmp}" "docker://${PUSH_REGISTRY}/${comp}:${src##*:}" >/dev/null 2>&1; then
            rm -f "${_tmp}"
            ok "  ${comp} 已就绪(本地 docker)"; return 0
        fi
        rm -f "${_tmp}"
        warn "  ${comp} docker 推送失败, 尝试 tar/在线..."
    fi
    # ② 离线 tar(METAX_OFFLINE_DIR + METAX_IMAGE_DIR): 按 tar 内 RepoTag 校验组件+tag,
    #    跳过旧版 maca/driver tar(否则会把旧镜像复制成当前 tag, 内容与 tag 不符)
    local _tar_ref _tar_comp _tar_tag
    for _td in "${METAX_OFFLINE_DIR}" "${METAX_IMAGE_DIR}"; do
        [ -d "${_td}" ] || continue
        for t in "${_td}"/*.tar; do
            [ -f "${t}" ] || continue
            case "$(basename "${t}")" in *"${comp}"*) ;; *) continue ;; esac
            _tar_ref="$(tar_first_image_tag "${t}")" || continue
            [ -n "${_tar_ref}" ] || continue
            _tar_comp="${_tar_ref%%:*}"; _tar_comp="${_tar_comp##*/}"
            _tar_tag="${_tar_ref##*:}"
            if [ "${_tar_comp}" = "${comp}" ] && [ "${_tar_tag}" = "${src##*:}" ]; then
                found="${t}"; break
            fi
            say "  跳过不匹配的 tar: $(basename "${t}")(内容 ${_tar_ref})"
        done
        [ -n "${found}" ] && break
    done
    if [ -n "${found}" ]; then
        say "  推 ${comp} ← $(basename "${found}")"
        _push_skopeo "docker-archive:${found}" "docker://${PUSH_REGISTRY}/${comp}:${src##*:}" \
            && { ok "  ${comp} 已就绪(离线 tar)"; return 0; }
        warn "  ${comp} tar 推送失败, 尝试在线..."
    fi
    # ③ 在线 skopeo(仅在线安装显式开启 CUBESTACK_ONLINE=1; 离线部署默认禁止公网下载)
    if [ "${CUBESTACK_ONLINE:-0}" = "1" ]; then
        say "  尝试在线拉取推送 ${src} → ${PUSH_REGISTRY}/${comp}:${src##*:}"
        if _push_skopeo "docker://${src}" "docker://${PUSH_REGISTRY}/${comp}:${src##*:}" 2>/dev/null; then
            ok "  ${comp} 已在线就绪"; return 0
        fi
        warn "  ${comp} 镜像未就绪(本地 docker/tar 均无且在线不可达)。请先 docker pull ${src} 或放离线 tar 到 ${METAX_IMAGE_DIR}"
    else
        warn "  ${comp} 镜像未就绪(离线部署不回退公网拉取; 本地 docker/离线 tar 均无)。请先放离线 tar 到 ${METAX_IMAGE_DIR}"
    fi
    return 0
}
# MACA 镜像(metax-maca DS payload; 不在核心组件 tar 内): registry 已有 → 本地 docker → 离线 tar → 在线, 逐级尝试
if [ "${_MACA_DEPLOY}" = "true" ]; then
    push_extra "maca" "cr.metax-tech.com/public-library/${METAX_MACA_IMAGE}"
    # fail-closed: maca DS 会拉该镜像, 未就绪则节点上 DS 必然 ImagePullBackOff(离线无外网) →
    # 与其装一半, 不如在推送阶段明确失败并给出修复指引。
    _maca_tag="${METAX_MACA_IMAGE#*:}"
    _reg_has_tag "maca" "${_maca_tag}" \
        || { err "maca 镜像 maca:${_maca_tag} 未就绪(本地 docker / 离线 tar / 在线均失败)。修法: ① 上传 ${METAX_MACA_IMAGE} 到 Harbor 后同步到镜像组(versions/base.yaml 的 metax-maca 条目); ② 或放离线 tar 到 ${METAX_OFFLINE_DIR}; ③ 或 METAX_MACA_DEPLOY=false 关闭 maca DS(由 maca.ready 兜底补打标签)"; exit 1; }
else
    say "  跳过 maca 镜像推送(METAX_MACA_DEPLOY=false, 由 maca.ready 兜底补打标签)"
fi
if [ "${_DRIVER_DEPLOY}" = "true" ]; then
    push_extra "driver-image" "cr.metax-tech.com/public-cloud-release/driver-image:${METAX_DRIVER_VERSION}"
    # 兼容独立驱动包 metax-k8s-driver-image.*.run
    DRV_RUN="$(ls "${METAX_PKG_DIR}"/metax-k8s-driver-image*.run 2>/dev/null | head -1 || true)"
    if [ -n "${DRV_RUN}" ]; then
        say "  发现驱动包 ${DRV_RUN}, 执行 push ..."
        ( cd "${METAX_PKG_DIR}" && "${DRV_RUN}" ctr push "${METAX_REGISTRY}" -- --plain-http ) 2>/dev/null \
            && ok "  驱动包镜像已推送" || warn "  驱动包推送失败(忽略, 可改 METAX_DRIVER_DEPLOY_POLICY=PreferHost 用宿主机驱动)"
    fi
else
    say "  跳过 driver-image 推送(使用宿主驱动, driver.deploy=false)"
fi
ok "镜像推送完成(共推送 ${_PUSHED} 个组件镜像 → ${METAX_REGISTRY})"

# ---------------- 3. 获取集群版本 ----------------
say "[3/5] 获取集群版本 + 准备 helm 安装 ..."
K8S_VERSION="$(SSH "${K} version -o json" 2>/dev/null | python3 -c 'import json,sys
try: print(json.load(sys.stdin)["serverVersion"]["gitVersion"])
except Exception: pass' || true)"
[ -n "${K8S_VERSION}" ] || K8S_VERSION="v1.28.0"

# ---------------- 4. helm 原生安装(取代 kubectl apply) ----------------
# GPU 直通(可选): SRIOV_PASSTHROUGH_ENABLED=true 时由 MetaX vendor stack(本模块为唯一 writer)
# 把 ClusterOperator 切到 vfio-pci: 写 vendor 身份字段 + virtDriver + driver.vfioConfig;
# KubeVirt permittedHostDevices 白名单由 55_sriov_passthrough.sh 在平台层就绪后独立 patch。
# 关闭时显式清空 chart 自带的 worker-node1 样例, 保证"默认安装不存在直通配置"。
_SRIOV_PT=0
if [ -n "${SRIOV_PASSTHROUGH_ENABLED:-}" ]; then
    if ! _sriov_pt_norm="$(bool_normalize "${SRIOV_PASSTHROUGH_ENABLED}")"; then
        err "SRIOV_PASSTHROUGH_ENABLED=${SRIOV_PASSTHROUGH_ENABLED} 非法(仅支持 true|false/1|0/yes|no/on|off)"
        exit 1
    fi
    [ "${_sriov_pt_norm}" = "true" ] && _SRIOV_PT=1
fi
_METAX_VIRT_DRIVER=""
_METAX_EXPECTED_RESOURCE="metax-tech.com/gpu"
_METAX_VENDOR_ARGS=(
    --set "vendor.vendorID=" --set "vendor.driver=" --set "vendor.domain="
    --set "vendor.charDev=" --set "vendor.virtDriver="
)
_METAX_VFIO_NODE_NAMES=()
_METAX_VFIO_GPUS_EFF=""
# 必须写到临时目录: WORK_DIR 在 METAX_PKG_DIR(=版本树 offline-files/metax-gpu)内,
# 写入会被离线完整性门禁判成 extra_file(sealed release 树只读语义)。
_METAX_VFIO_VALUES="$(mktemp "${TMPDIR:-/tmp}/metax-vfio-values.XXXXXX")"
if [ "${_SRIOV_PT}" = "1" ]; then
    [ "${VM_SUPPORT_ENABLED:-false}" = "true" ] \
        || { err "SRIOV_PASSTHROUGH_ENABLED=true 需要 VM_SUPPORT_ENABLED=true(VM 宿主/CNAO/nmstate 前置)"; exit 1; }
    _METAX_VIRT_DRIVER="${METAX_VIRT_DRIVER:-vfio-pci}"
    case "${_METAX_VIRT_DRIVER}" in
        vfio-pci) ;;
        *) err "METAX_VIRT_DRIVER=${_METAX_VIRT_DRIVER} 非法; MetaX vendor stack 直通只支持 vfio-pci"; exit 1 ;;
    esac
    _vfio_gpus="${METAX_VFIO_GPUS:-all}"
    _vfio_gpus="$(printf '%s' "${_vfio_gpus}" | tr -d '[:space:]')"
    case "${_vfio_gpus}" in
        all) ;;
        *)
            printf '%s' "${_vfio_gpus}" | grep -Eq '^[0-9]+(,[0-9]+)*$' \
                || { err "METAX_VFIO_GPUS=${METAX_VFIO_GPUS:-} 非法(需 all 或逗号分隔 GPU 编号, 如 0,1,2)"; exit 1; }
            ;;
    esac
    _METAX_VFIO_GPUS_EFF="${_vfio_gpus}"
    _vfio_resolved="$(metax_vfio_targets_resolve)" \
        || { err "无法解析 MetaX vfio 直通目标节点(检查 METAX_VFIO_NODES/SRIOV_POLICY_NODES/VM_HOSTS)"; exit 1; }
    mapfile -t _METAX_VFIO_NODE_NAMES <<< "${_vfio_resolved}"
    [ "${#_METAX_VFIO_NODE_NAMES[@]}" -gt 0 ] || { err "MetaX vfio 直通目标节点为空"; exit 1; }
    for _n in "${_METAX_VFIO_NODE_NAMES[@]}"; do
        [ -n "${_n}" ] || continue
        _ip_node="$(SSH "${K}" get node "${_n}" -o jsonpath='{.status.addresses[?(@.type=="InternalIP")].address}' 2>/dev/null || true)"
        [ -n "${_ip_node}" ] || { err "  ${_n}: 无法读取节点 InternalIP"; exit 1; }
        _pci_n="$(_node_metax_pci_count "${_ip_node}" "$(ssh_user_for_ip "${_ip_node}")")"
        case "${_pci_n}" in
            ''|*[!0-9]*) err "  ${_n}: MetaX PCI 设备探测失败(SSH/探测异常), 拒绝写入 vfio 目标"; exit 1 ;;
            0) err "  ${_n}: 未发现 MetaX PCI 设备(vendor 0x9999), 不能作为 MetaX vfio 直通目标"; exit 1 ;;
        esac
    done
    _METAX_EXPECTED_RESOURCE="${SRIOV_RESOURCE_PREFIX:-metax-tech.com}/${SRIOV_RESOURCE_NAME:-vfio-gpu}"
    python3 - "${_METAX_VFIO_VALUES}" "${_METAX_VFIO_GPUS_EFF}" "${_METAX_VFIO_NODE_NAMES[@]}" <<'PY' || { err "生成 MetaX vfioConfig overlay 失败"; exit 1; }
import json, sys
out, gpus, nodes = sys.argv[1], sys.argv[2], sys.argv[3:]
with open(out, "w") as f:
    f.write("driver:\n  vfioConfig:\n")
    for n in nodes:
        f.write(f"  - nodeName: {json.dumps(n)}\n    gpus: {json.dumps(gpus)}\n")
PY
    _METAX_VENDOR_ARGS=(
        --set "vendor.vendorID=0x9999" --set "vendor.driver=metax"
        --set "vendor.domain=metax-tech.com" --set "vendor.charDev=mxcd"
        --set "vendor.virtDriver=${_METAX_VIRT_DRIVER}"
    )
    say "  GPU 直通开启(MetaX vendor stack): vendorID=0x9999, virtDriver=${_METAX_VIRT_DRIVER}, vfio 节点=${_METAX_VFIO_NODE_NAMES[*]}, gpus=${_METAX_VFIO_GPUS_EFF}"
else
    printf 'driver:\n  vfioConfig: []\n' > "${_METAX_VFIO_VALUES}"
fi

say "[4/5] helm 安装 ${METAX_RELEASE_NAME} → ${METAX_NAMESPACE}(registry=${METAX_REGISTRY}, k8s=${K8S_VERSION}) ..."
_metax_cleanup_residual
# 说明: 使用修复过的 chart(已补 deployment namespace + openshift.deploy=false);
# helm 自动安装 crds/ 目录的 CRD、自动把资源放进 release 命名空间(不再需要手工 CRD/kubectl apply)。
# 注: dataExporter(mx-exporter 指标导出, 原 MX_EXPORTER_ENABLED 开关)已随可观测性栈整体移除
#     (2026-09-23), chart 默认 dataExporter.deploy=false, 此处不再 --set 打开。
helm upgrade --install "${METAX_RELEASE_NAME}" "${CHART_DIR}" \
    --namespace "${METAX_NAMESPACE}" --create-namespace \
    --set "registry=${METAX_REGISTRY}" \
    --set "cluster.type=${METAX_CLUSTER_TYPE}" \
    --set "cluster.version=${K8S_VERSION}" \
    --set "driver.deploy=${_DRIVER_DEPLOY}" \
    --set "driver.deployPolicy=${METAX_DRIVER_DEPLOY_POLICY}" \
    --set "driver.payload.version=${METAX_DRIVER_VERSION}" \
    --set "maca.deploy=${_MACA_DEPLOY}" \
    --set "maca.payload.registry=${METAX_REGISTRY}" \
    --set "maca.payload.images[0]=${METAX_MACA_IMAGE}" \
    "${_METAX_VENDOR_ARGS[@]}" \
    -f "${_METAX_VFIO_VALUES}" \
    --wait --timeout 300s \
    || warn "  helm 安装/等待超时(检查 --set 与 chart; 资源可能已创建, 继续等待 DS)..."
rm -f "${_METAX_VFIO_VALUES}"

# ---------------- 5. 等待就绪 + 验证 ----------------
# 有 GPU 节点: 保持原有完整等待(全部 DS Ready + 解除 master + 打标 + allocatable 验证)
# 无沐曦 GPU 节点: 快速路径, 只需 operator deployment + metax-gpu-label DaemonSet Ready, 不再等其余组件
if [ "${HAS_GPU_NODE}" = "1" ]; then
# ───────────────── 有 GPU 节点: 完整等待流程 ─────────────────
say "[5/5] 等待 GPU Operator 组件就绪(最长 300s)..."
SSH "${K} rollout status deployment -n ${METAX_NAMESPACE} ${METAX_RELEASE_NAME}-metax-operator --timeout=120s" >/dev/null 2>&1 \
    || warn "  operator deployment rollout 未在 120s 内完成(继续等待 DS)..."
DS_READY=0; DS_TOTAL=0
for _i in $(seq 1 60); do
    # ⚠ (SSH ... || true) 必须加括号: `A || true | awk` 会被解析为 A || (true|awk), awk 收不到 SSH 输出
    DS_READY="$( (SSH "${K} -n ${METAX_NAMESPACE} get ds --no-headers 2>/dev/null" || true) | awk '$2==$4 && $2>0 {n++} END{print n+0}' )"
    DS_TOTAL="$( (SSH "${K} -n ${METAX_NAMESPACE} get ds --no-headers 2>/dev/null" || true) | wc -l )"
    [ "${DS_TOTAL:-0}" -ge 1 ] && [ "${DS_READY:-0}" -ge "${DS_TOTAL:-0}" ] && [ "${DS_READY:-0}" -ge 1 ] && break
    sleep 5
done
[ "${DS_TOTAL}" -ge 1 ] || { err "metax-operator 命名空间无 DaemonSet(检查 apply 结果与 operator 日志)"; exit 1; }
if [ "${DS_READY}" -ge "${DS_TOTAL}" ] && [ "${DS_READY}" -ge 1 ]; then
    ok "DaemonSet 就绪 ${DS_READY}/${DS_TOTAL}"
else
    warn "DaemonSet 未全部 Ready(${DS_READY}/${DS_TOTAL}), 稍后重查: kubectl get pods,ds -n ${METAX_NAMESPACE}"
fi

# 条件解除 master 不可调度: 仅当宿主机用 mx-smi 检测到沐曦 GPU 卡的 master 才 uncordon(移除 control-plane/master 污点)。
# 无沐曦 GPU 的 master 保持默认不可调度; 检测直接在节点上跑 mx-smi, 不依赖集群 label(避免"先有鸡还是蛋")。
say "  检测 master 节点 GPU(mx-smi)并条件解除不可调度 ..."
_MASTER_GPU_SEEN=0
for _line in "${NODES[@]:-}"; do
    [ -z "${_line}" ] && continue
    node_parse "${_line}"
    [ "${NODE_ROLE}" = "master" ] && [ -n "${NODE_IP}" ] || continue
    _GPUCNT="$(ssh -i "${SSH_KEY}" ${SSH_OPTS} -o ConnectTimeout=8 \
        "$(ssh_user_for_ip "${NODE_IP}")@${NODE_IP}" "sudo mx-smi 2>/dev/null | grep 'Attached GPUs' | awk '{print \$NF}'" 2>/dev/null || echo 0)"
    _GPUCNT="$(echo "${_GPUCNT:-0}" | tr -d '[:space:]')"
    if [ "${_GPUCNT:-0}" -gt 0 ] 2>/dev/null; then
        _MASTER_GPU_SEEN=1
        SSH "${K} taint nodes ${NODE_HOSTNAME} node-role.kubernetes.io/control-plane- >/dev/null 2>&1" || true
        SSH "${K} taint nodes ${NODE_HOSTNAME} node-role.kubernetes.io/master- >/dev/null 2>&1" || true
        SSH "${K} uncordon ${NODE_HOSTNAME} >/dev/null 2>&1" || true
        ok "  master ${NODE_HOSTNAME}(${NODE_IP}) 检测到 ${_GPUCNT} 张 GPU, 已解除不可调度"
    else
        say "  master ${NODE_HOSTNAME}(${NODE_IP}) 未检测到 GPU, 保持默认不可调度"
    fi
done
# 等 DS 调度到已解除的 master 并给有 GPU 的 master 打标(gpu-label 先跑)。
# 无 master 有 GPU(常见: 卡只在 worker)时无需等待 —— 否则每次都白等 300s。
if [ "${_MASTER_GPU_SEEN}" = "1" ]; then
say "  等待 gpu-label 给有 GPU 的 master 打标(最长 300s)..."
for _i in $(seq 1 60); do
    # 用标签选择器只取匹配节点名(轻量; 避免 `get nodes -o json` 在大集群(如 500 节点)返回巨大数据)
    _GMASTERS="$( (SSH "${K} get nodes -l node-role.kubernetes.io/control-plane,metax-tech.com/gpu.installed=true --no-headers 2>/dev/null" || true) | wc -l )"
    [ "${_GMASTERS:-0}" -ge 1 ] && { ok "  ${_GMASTERS} 个 master 已获得 gpu.installed 标签"; break; }
    sleep 5
done
else
    say "  无 master 检测到 GPU, 跳过 master gpu-label 等待"
fi
unset _MASTER_GPU_SEEN

# 验证节点 GPU allocatable(默认 metax-tech.com/gpu; 直通模式为 vendor 暴露的 vfio-gpu)
say "  验证节点 GPU 资源 allocatable(${_METAX_EXPECTED_RESOURCE}) ..."
# ⚠ 等待 gpu-device DaemonSet 把设备插件注册进 kubelet(最长 300s)再查 allocatable:
#   DS Ready ≠ 扩展资源已注册 —— 设备插件启动→ListAndWatch→kubelet 刷新 node status 有
#   秒级~几十秒时延, 立即查询会误报"未发现 GPU"(2026-09-16 实测此竞态)。
#   把"取 allocatable" 做成函数, 有 GPU 就绪 / 超时才往下走。
# 注: jsonpath 的 ["metax-tech.com/gpu"] 在 kubectl 会报 invalid array index, 改用 python 解析
#      ⚠ (SSH ... || true) 必须加括号, 否则 `A || true | python3` 会让 python3 收不到 SSH 输出
_gpu_allocatable() {
    (SSH "${K} get nodes -o json 2>/dev/null" || true) | python3 -c 'import json,sys
try:
    res=sys.argv[1]
    d=json.load(sys.stdin)
    for n in d["items"]:
        g=(n.get("status",{}).get("allocatable",{}) or {}).get(res)
        if g: print(n["metadata"]["name"], g)
except Exception: pass' "${_METAX_EXPECTED_RESOURCE}"
}
GPU_NODES=""
# 精简模式 maca.ready 兜底(全路径同样适用: 宿主驱动场景 gpu-label 不打 maca.ready 时补打)
_metax_maca_ready_fallback
_metax_host_smi_shim
for _gpui in $(seq 1 60); do   # 最长 300s(每 5s; 设备插件注册通常数秒内完成)
    GPU_NODES="$(_gpu_allocatable)"
    [ -n "${GPU_NODES}" ] && break
    [ "${_gpui}" -lt 60 ] && sleep 5
done
unset -f _gpu_allocatable
# 分两种结果明确提示, 避免"无沐曦 GPU 的集群"误以为 GPU 已可用:
#   · 有沐曦 GPU → 正常流程: 列出已发现 GPU 的节点, 确认资源可调度
#   · 无沐曦 GPU → operator 部署仍算成功(组件已就绪), 但明确"暂未发现沐曦 GPU 卡", 不误导
if [ -n "${GPU_NODES}" ]; then
    GPU_CNT="$(echo "${GPU_NODES}" | wc -l | tr -d ' ')"
    ok "节点已发现 GPU 资源, 可调度:"
    echo "    ${GPU_NODES}" | sed 's/^/    /'
else
    warn "暂未发现 GPU 资源(${_METAX_EXPECTED_RESOURCE} allocatable 为空): 当前节点没有对应 GPU 资源, GPU Operator 组件已就绪但暂无 GPU 资源可调度"
    warn "  后续插入 GPU 卡并确保驱动就绪后, 用 --steps verify_metax_gpu 复查节点是否发现 GPU 资源"
fi

echo "---------------------------------------------"
if [ -n "${GPU_NODES}" ]; then
    ok "沐曦 GPU Operator 部署完成, ${GPU_CNT} 个节点已发现 GPU 资源(可调度)"
else
    ok "沐曦 GPU Operator 部署完成(暂未发现沐曦 GPU 卡, 仅 operator 组件就绪; 节点暂无 GPU 资源)"
fi
echo "  namespace:   ${METAX_NAMESPACE}"
echo "  镜像仓库:    ${METAX_REGISTRY}"
if [ "${_DRIVER_DEPLOY}" = "false" ]; then
    echo "  驱动:        使用宿主驱动(driver.deploy=false, 未部署 metax-driver)"
else
    echo "  驱动:        容器驱动 driver-image:${METAX_DRIVER_VERSION}(driver.deploy=true)"
fi
echo "  资源查看:    kubectl get pods,ds -n ${METAX_NAMESPACE}"
echo "  节点 GPU:    kubectl get nodes -o json | jq '.items[].status.allocatable | with_entries(select(.key|startswith(\"metax\")))'"
echo "  GPU 任务测试: 参考文档 §5 gpu-task.yaml(vectorAdd), 需工作负载镜像自带 MXMACA 运行时(平台默认部署 metax-maca, 镜像经集群 registry 分发)"
echo "  卸载:        删除 ${METAX_NAMESPACE} 与 CRD(gpu.metax-tech.com) 后重跑本模块"

# ───────────────── 无沐曦 GPU 节点: 快速路径等待 ─────────────────
else
say "[5/5] 等待 GPU Operator 核心组件就绪(快速路径, 无沐曦 GPU 节点)..."
# 只需 operator deployment + metax-gpu-label DaemonSet Ready, 不再等 driver/container-runtime/
# gpu-device/gpu-scheduler/topo 等组件(它们依赖沐曦 GPU 卡, 无沐曦 GPU 的集群不会就绪)。
# 注: gpu-label DaemonSet 名实测为 metax-gpu-label(部分版本/环境可能是 gpu-label),
#     用正则匹配结尾 gpu-label 的 DS, 兼容两种命名。
SSH "${K} rollout status deployment -n ${METAX_NAMESPACE} ${METAX_RELEASE_NAME}-metax-operator --timeout=120s" >/dev/null 2>&1 \
    || warn "  operator deployment rollout 未在 120s 内完成(继续等 gpu-label DS)..."
GPU_LABEL_READY=0
for _i in $(seq 1 24); do   # 最长 120s(gpu-label 是轻量打标 DS, 通常几十秒内就绪)
    # ⚠ (SSH ... || true) 必须加括号, 否则 `A || true | awk` 会让 awk 收不到 SSH 输出
    GPU_LABEL_READY="$( (SSH "${K} -n ${METAX_NAMESPACE} get ds --no-headers 2>/dev/null" || true) | awk '$1 ~ /gpu-label$/ && $2>0 && $2==$4 {r=1} END{print r+0}' )"
    [ "${GPU_LABEL_READY}" = "1" ] && break
    sleep 5
done
if [ "${GPU_LABEL_READY}" = "1" ]; then
    ok "gpu-label DaemonSet Ready(operator + gpu-label 就绪, 快速路径完成)"
else
    warn "gpu-label DaemonSet 120s 内未 Ready(不阻塞; 用 kubectl -n ${METAX_NAMESPACE} get ds,pods 复查)"
fi
# 精简模式 maca.ready 兜底: 有沐曦 PCI 设备但 mx-smi 不可用(容器驱动路径)的集群,
# 驱动就绪后补打标签解锁 gpu-device → GPU 资源注册(否则快速路径结束仍无资源)。
_metax_maca_ready_fallback
_metax_host_smi_shim
echo "---------------------------------------------"
if [ "${HAS_NVIDIA_GPU}" = "1" ]; then
    ok "沐曦 GPU Operator 部署完成(无沐曦 GPU, 但检测到 NVIDIA GPU: operator + gpu-label 已就绪, 无沐曦 GPU 资源)"
elif [ "${HAS_AMD_GPU}" = "1" ]; then
    ok "沐曦 GPU Operator 部署完成(无沐曦 GPU, 但检测到 AMD GPU: operator + gpu-label 已就绪, 无沐曦 GPU 资源)"
elif [ "${METAX_UNKNOWN}" = "1" ] || [ "${AMD_UNKNOWN}" = "1" ]; then
    ok "沐曦 GPU Operator 部署完成(未检测到沐曦 GPU, 厂商探测状态未知: operator + gpu-label 已就绪; 未判定纯 CPU)"
else
    ok "沐曦 GPU Operator 部署完成(纯 CPU 集群: operator + gpu-label 已就绪, 无 GPU 资源)"
fi
echo "  namespace:   ${METAX_NAMESPACE}"
echo "  镜像仓库:    ${METAX_REGISTRY}"
if [ "${_DRIVER_DEPLOY}" = "false" ]; then
    echo "  驱动:        使用宿主驱动(driver.deploy=false, 未部署 metax-driver)"
else
    echo "  驱动:        容器驱动 driver-image:${METAX_DRIVER_VERSION}(driver.deploy=true)"
fi
echo "  资源查看:    kubectl get pods,ds -n ${METAX_NAMESPACE}"
echo "  说明:       当前集群无沐曦 GPU 节点, 已跳过 driver/device/scheduler 等 GPU 组件等待;"
[ "${HAS_NVIDIA_GPU}" = "1" ] && echo "              检测到 NVIDIA GPU: 本集群不是纯 CPU 环境; 沐曦 GPU 资源仍不可用。"
echo "              后续插入沐曦 GPU 卡并确保驱动就绪后, 用 --steps verify_metax_gpu 复查节点是否发现 GPU 资源"
fi

# 优雅覆盖登记(仅安装路径到达此处)
record_installed_component "metax_gpu"
