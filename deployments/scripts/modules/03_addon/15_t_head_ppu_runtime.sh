#!/bin/bash
# ============================================================
# MODULE: t_head_ppu_runtime
# DESC: 平头哥真武 PPU 节点运行时准备: 预检 KMD/SAIL SDK/设备节点, 可选从离线目录安装,
#       并给 PPU 节点打标签(thead.com/ppu.present: SSH 探测 fallback + NFD NodeFeatureRule 双源)
#       与 board-type(自动: ppu-smi -L 提取板卡型号如 ZW-M890P, 2026-12-10 用户口径; 不再配置)。
#       不创建任何 Kubernetes 工作负载; device plugin 由 16_t_head_ppu_device_plugin.sh 负责。
# PHASE: addon
# DEFAULT: 0
# REPEAT: 1
# TOGGLE: T_HEAD_PPU_ENABLED
# REQUIRES: k8s_deploy
# 说明:
#   · 默认只预检, **不自动改节点内核驱动/不自动装 SDK**。确认 runfile 与目标内核匹配后,
#     在 cluster.conf 打开 T_HEAD_PPU_INSTALL_KMD=true / T_HEAD_PPU_INSTALL_SDK=true,
#     模块才会从 T_HEAD_PPU_OFFLINE_DIR 取 runfile 安装。
#   · KMD 安装前置: /lib/modules/$(uname -r)/build、gcc、make、elfutils-libelf-devel 必须已就绪;
#     缺失时 fail-fast 并提示补离线内核头文件包, 不猜测内核矩阵。
#   · 节点探测顺序: ppu-smi -L → /dev/alixpu_ctl → PCI vendor 0x1ded; 允许在 KMD 尚未加载时
#     通过 PCI 发现卡, 以便首次安装 KMD。T_HEAD_PPU_NODES 显式指定时优先用该列表。
#   · SAIL SDK 只用于节点侧验证/运维, 缺失仅告警(ACK 镜像自带 PPU 用户态库;
#     2026-12-08 native 自研插件已移出 installer, 不再有 SDK 硬依赖场景)。
#   · 不卸载 KMD/SDK; 节点运行时不属于 cluster-teardown 的优雅覆盖范围。
# 数据源: cluster.conf (T_HEAD_PPU_* / NODES / SSH_KEY_NAME / SSH_USER)
# 用法:   sudo ./deploy-cluster.sh --enable t_head_ppu
#         sudo ./deploy-cluster.sh --steps t_head_ppu_runtime
# ============================================================
set -euo pipefail

# shellcheck source=lib-common.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/../../lib-common.sh"
load_config

# TOGGLE 取值口径(true/1/yes/on 启用, 其余关闭; 与 module_default_on 调度一致,
# 防"调度按 1 启用、模块自检按 =true 跳过"的分叉 —— CodeRabbit PR#222):
case "$(printf '%s' "${T_HEAD_PPU_ENABLED:-false}" | tr '[:upper:]' '[:lower:]')" in
    true|1|yes|on) : ;;
    *) say "T_HEAD_PPU_ENABLED=${T_HEAD_PPU_ENABLED:-false}, 跳过 T-Head PPU 节点运行时准备"; exit 0 ;;
esac

init_remote_kubectl || exit 1

# 离线目录(CodeRabbit PR#222): 显式 T_HEAD_PPU_OFFLINE_DIR 优先; 否则 release 模式
# **只用发布树**(与 nginx 等同口径, 绝不回落 dev 树), 非 release 用仓库目录。
if [ -n "${T_HEAD_PPU_OFFLINE_DIR:-}" ]; then
    OFFLINE_DIR="${T_HEAD_PPU_OFFLINE_DIR}"
elif [ -n "${CUBESTACK_RELEASE:-}" ] && [ -n "${OFFLINE_FILES_ROOT:-}" ]; then
    OFFLINE_DIR="${OFFLINE_FILES_ROOT}/t-head-ppu"
else
    OFFLINE_DIR="${REPO_ROOT}/deployments/offline-files/t-head-ppu"
fi
NODE_LABEL="${T_HEAD_PPU_NODE_LABEL:-thead.com/ppu.present}"
INSTALL_KMD="${T_HEAD_PPU_INSTALL_KMD:-false}"
INSTALL_SDK="${T_HEAD_PPU_INSTALL_SDK:-false}"
ALLOW_NO_DEVICE="${T_HEAD_PPU_ALLOW_NO_DEVICE:-false}"

_ssh_node() {
    local ip="$1" user="$2"; shift 2
    ssh -i "${SSH_KEY}" -o BatchMode=yes -o StrictHostKeyChecking=no \
        -o UserKnownHostsFile=/dev/null -o ConnectTimeout=8 "${user}@${ip}" "$@"
}

_scp_node() {
    local src="$1" ip="$2" user="$3" dst="$4"
    scp -i "${SSH_KEY}" -o BatchMode=yes -o StrictHostKeyChecking=no \
        -o UserKnownHostsFile=/dev/null -o ConnectTimeout=8 "${src}" "${user}@${ip}:${dst}"
}

_node_is_ppu() {
    local ip="$1" user="$2" out
    out="$(_ssh_node "${ip}" "${user}" '
        if command -v ppu-smi >/dev/null 2>&1 && ppu-smi -L >/dev/null 2>&1; then
            echo yes
        elif [ -x /usr/local/PPU_SDK/bin/ppu-smi ] && /usr/local/PPU_SDK/bin/ppu-smi -L >/dev/null 2>&1; then
            echo yes
        elif [ -e /dev/alixpu_ctl ]; then
            echo yes
        elif grep -qi "0x1ded" /sys/bus/pci/devices/*/vendor 2>/dev/null; then
            echo yes
        else
            echo no
        fi' 2>/dev/null || echo unknown)"
    printf '%s\n' "${out:-unknown}"
}

_has_device() {
    local ip="$1" user="$2"
    [ "$(_ssh_node "${ip}" "${user}" '[ -e /dev/alixpu_ctl ] && echo yes || echo no' 2>/dev/null || echo no)" = "yes" ]
}

_has_sdk() {
    local ip="$1" user="$2"
    [ "$(_ssh_node "${ip}" "${user}" 'if command -v ppu-smi >/dev/null 2>&1 || [ -x /usr/local/PPU_SDK/bin/ppu-smi ]; then echo yes; else echo no; fi' 2>/dev/null || echo no)" = "yes" ]
}

# board-type 自动检测(2026-12-10 用户口径, 不再走 cluster.conf 配置): ppu-smi -L 输出
#   形如 "PPU 0: ZW-M890P (UUID: ...)", 提取首行板卡型号打 board-type 标签
#   (官方 Action 口径; 供 ppu-scheduler-action 计算每卡配比)。
#   取 ppu-smi 的路径顺序与探测/SDK 一致(PATH 内 → /usr/local/PPU_SDK/bin);
#   无 ppu-smi(PCI 探到卡但 SDK 未装)或 -L 失败时返回空, 调用方跳过打标(不失败)。
_ppu_board_type() {
    local ip="$1" user="$2" out
    out="$(_ssh_node "${ip}" "${user}" '
        _smi="$(command -v ppu-smi 2>/dev/null || printf "%s" /usr/local/PPU_SDK/bin/ppu-smi)"
        [ -x "${_smi}" ] || exit 0
        "${_smi}" -L 2>/dev/null | head -n1 | sed -n "s/^PPU[[:space:]]*[0-9]\+:[[:space:]]*\([^[:space:]]\+\).*/\1/p"' 2>/dev/null || true)"
    printf '%s\n' "${out:-}"
}

_find_runfile() {
    local var="$1" pattern="$2" explicit
    explicit="${!var:-}"
    if [ -n "${explicit}" ]; then
        printf '%s\n' "${explicit}"
        return 0
    fi
    ls -1 "${OFFLINE_DIR}"/${pattern} 2>/dev/null | head -1 || true
}

_install_kmd() {
    local ip="$1" user="$2" host="$3" runfile="$4"
    [ -f "${runfile}" ] || { err "KMD runfile 不存在: ${runfile}"; return 1; }
    say "  安装 KMD: ${host} ← $(basename "${runfile}")"
    local kh
    kh="$(_ssh_node "${ip}" "${user}" 'test -d /lib/modules/$(uname -r)/build && echo yes || echo no' 2>/dev/null || echo no)"
    if [ "${kh}" != "yes" ]; then
        err "  ${host} 缺少 /lib/modules/$(uname -r)/build, KMD 无法本地编译"
        err "  请先把 linux-headers-$(uname -r) / gcc / make / elfutils-libelf-devel 离线包装到该节点"
        return 1
    fi
    _scp_node "${runfile}" "${ip}" "${user}" "/tmp/t-head-ppu-kmd.run" || { err "  scp KMD 失败"; return 1; }
    local out="/tmp/t-head-ppu-kmd-${ip//[^A-Za-z0-9]/_}.log"
    if ! _ssh_node "${ip}" "${user}" 'sudo chmod +x /tmp/t-head-ppu-kmd.run && sudo /tmp/t-head-ppu-kmd.run' >"${out}" 2>&1; then
        tail -20 "${out}" | sed 's/^/    /' || true
        err "  KMD 安装失败(${host}); 完整日志: ${out}"
        return 1
    fi
    if ! grep -q 'install succeed' "${out}"; then
        tail -20 "${out}" | sed 's/^/    /' || true
        err "  KMD 安装未输出 install succeed(${host}); 完整日志: ${out}"
        return 1
    fi
    _ssh_node "${ip}" "${user}" 'sudo rm -f /tmp/t-head-ppu-kmd.run' >/dev/null 2>&1 || true
    ok "  KMD 安装成功: ${host}"
}

_install_sdk() {
    local ip="$1" user="$2" host="$3" runfile="$4"
    [ -f "${runfile}" ] || { err "SAIL SDK runfile 不存在: ${runfile}"; return 1; }
    say " 安装 SAIL SDK: ${host} ← $(basename "${runfile}")"
    _scp_node "${runfile}" "${ip}" "${user}" "/tmp/t-head-ppu-sdk.run" || { err "  scp SDK 失败"; return 1; }
    local out="/tmp/t-head-ppu-sdk-${ip//[^A-Za-z0-9]/_}.log"
    if ! _ssh_node "${ip}" "${user}" 'sudo chmod +x /tmp/t-head-ppu-sdk.run && sudo /tmp/t-head-ppu-sdk.run --silent' >"${out}" 2>&1; then
        tail -20 "${out}" | sed 's/^/    /' || true
        err "  SAIL SDK 安装失败(${host}); 完整日志: ${out}"
        return 1
    fi
    _ssh_node "${ip}" "${user}" 'sudo rm -f /tmp/t-head-ppu-sdk.run' >/dev/null 2>&1 || true
    ok "  SAIL SDK 安装成功: ${host}"
}

say "T-Head PPU 节点运行时预检(ACK 官方插件; 自动安装 KMD=${INSTALL_KMD}, SDK=${INSTALL_SDK})..."
say "  离线目录: ${OFFLINE_DIR}"

KMD_RUNFILE="$(_find_runfile T_HEAD_PPU_KMD_RUNFILE 'ppu-driver-*.run')"
SDK_RUNFILE="$(_find_runfile T_HEAD_PPU_SDK_RUNFILE 'ppu_*.run')"

FOUND=0
FAILED=0
UNKNOWN=0   # 探测失败(SSH 不通/输出异常)的节点数 —— 与"确认无卡"区分(CodeRabbit 再审)
UNKNOWN_HOSTS=""
for _line in "${NODES[@]:-}"; do
    [ -z "${_line}" ] && continue
    node_parse "${_line}"
    [ -n "${NODE_IP}" ] || continue

    _selected=1
    # --only 过滤(CodeRabbit PR#222): CLI 导出 ONLY_HOSTS 但不过滤 NODES,
    # 不加过滤会在受限目标外探测/装 KMD。node_matches 对空 ONLY_HOSTS 恒真。
    node_matches "${NODE_HOSTNAME}" || { vlog "  跳过 ${NODE_HOSTNAME}(--only 不含)"; continue; }
    if [ -n "${T_HEAD_PPU_NODES:-}" ]; then
        _selected=0
        _want=" $(printf '%s' "${T_HEAD_PPU_NODES}" | tr ',' ' ') "
        case " ${_want} " in
            *" ${NODE_HOSTNAME} "*|*" ${NODE_IP} "*) _selected=1 ;;
        esac
    fi
    [ "${_selected}" = "1" ] || continue

    _user="$(ssh_user_for_ip "${NODE_IP}")"
    _state="$(_node_is_ppu "${NODE_IP}" "${_user}")"
    # ★ 探测失败(unknown)≠ 确认无卡(no)(CodeRabbit 再审): SSH 抖动会把"可能有卡"
    #   误判成"确认无卡" → 16/17 被跳过。unknown 先重试 2 次, 仍未知则计 UNKNOWN
    #   (FOUND=0 且 UNKNOWN>0 时 fail 而非记"无卡跳过")。
    if [ "${_state}" = "unknown" ]; then
        for _retry in 1 2; do
            sleep 5
            _state="$(_node_is_ppu "${NODE_IP}" "${_user}")"
            [ "${_state}" != "unknown" ] && break
        done
        if [ "${_state}" = "unknown" ]; then
            warn "  节点 ${NODE_HOSTNAME}(${NODE_IP}) 探测失败(SSH 3 次均 unknown), 不计入"确认无卡""
            UNKNOWN=$((UNKNOWN + 1))
            UNKNOWN_HOSTS="${UNKNOWN_HOSTS:+${UNKNOWN_HOSTS},}${NODE_HOSTNAME}"
            # ★ 显式选中的节点探测失败 → 计入 FAILED(CodeRabbit Major 2026-12-09):
            #   T_HEAD_PPU_NODES=w1,w2 时 w1 准备成功、w2 三次 unknown, 旧逻辑只计
            #   UNKNOWN 即 continue —— FOUND>0 令 FOUND==0 分支里的 UNKNOWN 检查不再
            #   执行, 模块报成功, w2 无标签/无 device plugin Pod(16 靠 w1 的资源即可
            #   通过)。显式指定的意图是"这些节点必须有卡", 探测失败等同该节点准备
            #   失败; 自动发现候选维持 UNKNOWN 语义(FOUND==0 时统一 fail-fast,
            #   不写无卡标记), 不受本分支影响。
            if [ -n "${T_HEAD_PPU_NODES:-}" ] && [ "${_selected}" = "1" ]; then
                err "  ${NODE_HOSTNAME}(${NODE_IP}) 在 T_HEAD_PPU_NODES 中显式指定但探测失败 → 计入失败"
                FAILED=$((FAILED + 1))
            fi
            continue
        fi
    fi
    if [ "${_state}" != "yes" ]; then
        if [ -n "${T_HEAD_PPU_NODES:-}" ]; then
            warn "  节点 ${NODE_HOSTNAME}(${NODE_IP}) 未探测到 PPU(${_state}), 但它在 T_HEAD_PPU_NODES 中, 继续尝试"
        else
            vlog "  跳过非 PPU 节点 ${NODE_HOSTNAME}(${NODE_IP}): ${_state}"
            continue
        fi
    fi

    FOUND=$((FOUND + 1))
    say "  节点 ${NODE_HOSTNAME}(${NODE_IP})..."

    if ! _has_device "${NODE_IP}" "${_user}"; then
        if [ "${INSTALL_KMD}" = "true" ] && [ -n "${KMD_RUNFILE}" ]; then
            _install_kmd "${NODE_IP}" "${_user}" "${NODE_HOSTNAME}" "${KMD_RUNFILE}" || { FAILED=$((FAILED + 1)); continue; }
        else
            err "  ${NODE_HOSTNAME}: KMD 未加载(/dev/alixpu_ctl 不存在)"
            err "    处理: 把匹配内核的 ppu-driver-*.run 放入 ${OFFLINE_DIR}, 并设置 T_HEAD_PPU_INSTALL_KMD=true"
            FAILED=$((FAILED + 1)); continue
        fi
    fi
    if ! _has_device "${NODE_IP}" "${_user}"; then
        err "  ${NODE_HOSTNAME}: KMD 安装后 /dev/alixpu_ctl 仍不存在; 检查 dmesg/驱动版本/内核头文件"
        FAILED=$((FAILED + 1)); continue
    fi

    if ! _has_sdk "${NODE_IP}" "${_user}"; then
        if [ "${INSTALL_SDK}" = "true" ] && [ -n "${SDK_RUNFILE}" ]; then
            _install_sdk "${NODE_IP}" "${_user}" "${NODE_HOSTNAME}" "${SDK_RUNFILE}" || { FAILED=$((FAILED + 1)); continue; }
        else
            warn "  ${NODE_HOSTNAME}: 未发现 SAIL SDK(ppu-smi); ACK 镜像自带用户态库, 仅影响节点侧验证/运维"
        fi
    fi

    # 设备节点/驱动映射检查(插件用 /proc 做 UUID→minor 证明; 缺失时插件会退回 index/minor 候选)
    _devs="$(_ssh_node "${NODE_IP}" "${_user}" 'ls -1 /dev/alixpu_ppu* 2>/dev/null | wc -l' 2>/dev/null || echo 0)"
    _proc="$(_ssh_node "${NODE_IP}" "${_user}" 'test -d /proc/driver/alixpu/ppus && echo yes || echo no' 2>/dev/null || echo no)"
    ok "  ${NODE_HOSTNAME}: 设备节点 ${_devs} 个; /proc/driver/alixpu/ppus=${_proc}"
    [ "${_proc}" = "yes" ] || warn "  ${NODE_HOSTNAME}: 无 /proc/driver/alixpu/ppus; 插件将退回 index/minor 设备节点候选"

    # 标签: fallback 选择标签 + 官方 board-type(供 ppu-scheduler-action 计算每卡配比)
    # 打标失败计入 FAILED(CodeRabbit PR#222): fallback 标签是 DS 调度的必要条件之一,
    # 静默 warn 会让 16 模块"部分节点成功"地部署, 失败节点永远收不到插件 Pod。
    _label_rc=0
    if ! SSH "${K} label node ${NODE_HOSTNAME} ${NODE_LABEL}=true --overwrite" >/dev/null 2>&1; then
        # 重试一次(kubelet 注册竞态: 节点可能刚加入)
        sleep 3
        SSH "${K} label node ${NODE_HOSTNAME} ${NODE_LABEL}=true --overwrite" >/dev/null 2>&1 || _label_rc=1
    fi
    if [ "${_label_rc}" = "0" ]; then
        vlog "  已打标签 ${NODE_HOSTNAME}: ${NODE_LABEL}=true"
    else
        err "  打标签失败: ${NODE_HOSTNAME} ${NODE_LABEL}=true(两次尝试均失败; DS 调度将不含该节点)"
        FAILED=$((FAILED + 1))
        continue
    fi
    # 2026-12-08 标签改名迁移: 清理旧占位标签(ppu.example.com/device), 只保留新名
    SSH "${K} label node ${NODE_HOSTNAME} ppu.example.com/device- >/dev/null 2>&1" || true
    # board-type 标签(自动检测): 从 ppu-smi -L 提取板卡型号(如 ZW-M890P)。
    # 检测不到(ppu-smi 缺失/输出意外)只 vlog 不失败 —— fallback 选择标签才是 DS
    # 调度的必要条件; board-type 仅供 ppu-scheduler-action 计算每卡配比。
    _board_type="$(_ppu_board_type "${NODE_IP}" "${_user}")"
    if [ -n "${_board_type}" ]; then
        if SSH "${K} label node ${NODE_HOSTNAME} board-type=${_board_type} --overwrite" >/dev/null 2>&1; then
            vlog "  已打标签 ${NODE_HOSTNAME}: board-type=${_board_type}(ppu-smi 自动检测)"
        else
            warn "  打 board-type 标签失败: ${NODE_HOSTNAME}(board-type=${_board_type})"
        fi
    else
        vlog "  ${NODE_HOSTNAME}: 未能从 ppu-smi 提取板卡型号, 跳过 board-type 标签"
    fi
done

# 探测到卡 → 清除历史跳过标记(防上轮无卡写入的 true 残留, 让本轮 16/17 误跳)
save_state t_head_ppu_no_device ""
# ★ 同步失效 16/17 的 done 记录(CodeRabbit 再审): 16/17 是 REPEAT:0 —— 上轮
#   "无卡跳过"也被 run_module 存成 done; 本轮探测到卡时若不清除, 调度器在脚本
#   启动前就把它们跳过(670-672), PPU 硬件后装/插卡场景永远装不上。失效后本轮
#   16/17 会真正执行(全量部署正常路径); 已装好的集群重跑也无害(apply 幂等)。
#   ★ API 口径(CodeRabbit Major 2026-12-09): 模块进程只 source lib-common.sh,
#   没有 lib-module 侧的 module_get_state —— 旧写法两处调用都 command-not-found,
#   条件恒 false, 失效从未生效过; 改用语义相同的 get_state。失效用**按键覆盖写**
#   (save_state <key> "" → get_state 变空, 调度器 670 的 =done 判定不再命中),
#   不能用整文件清除 —— clear_state 无视参数 rm 掉整个 STATE_FILE, 会把其他
#   模块的断点记录全部抹掉。
if [ "$(get_state t_head_ppu)" = "done" ] || [ "$(get_state t_head_ppu_exporter)" = "done" ]; then
    save_state t_head_ppu ""
    save_state t_head_ppu_exporter ""
    ok "PPU 模块链存在完成记录 → 已失效 t_head_ppu/t_head_ppu_exporter 的完成记录(本轮按探测结果重新部署)"
fi

if [ "${FOUND}" -eq 0 ]; then
    # ★ 无 PPU 硬件的三种处置(CodeRabbit PR#222 复审):
    #   a) 显式 T_HEAD_PPU_NODES 选了设备节点却探测失败 → **fail-fast**(用户意图明确)
    #   b) 显式 T_HEAD_PPU_ALLOW_NO_DEVICE=true → 原空跑放行
    #   c) 自动发现(未选节点)无卡 → 默认链仍调度本模块(T_HEAD_PPU_ENABLED 默认 true),
    #      **跳过写标记**,16/17 读标记同步跳过 —— 非 PPU 机型(CPU/NVIDIA/沐曦 only)的
    #      全量部署不因 PPU 探测空跑而中断。
    if [ -n "${T_HEAD_PPU_NODES:-}" ]; then
        err "显式 T_HEAD_PPU_NODES 已指定但全部节点未探测到 PPU 卡(PCI 1ded/ppu-smi//dev/alixpu_ctl 均无) → 中止"
        err "  处置: 核对 ① 节点已插 PPU 卡 ② KMD/驱动已装(ppu-smi 可用) ③ T_HEAD_PPU_NODES 节点名/IP 正确"
        exit 1
    fi
    # ★ 有探测失败(unknown)的候选节点 → 不写"确认无卡"标记(可能漏掉 PPU 节点),
    #   fail-fast 让用户修网络/SSH 后重跑; 全部候选确认 no 才写跳过标记。
    #   ★ 逃生口先于失败(CodeRabbit Major 2026-12-09): T_HEAD_PPU_ALLOW_NO_DEVICE=true
    #   是明示的"允许无卡空跑"开关(此前只在文案里宣传、代码从未消费) —— 用户确认
    #   无卡/接受空跑时不因 SSH 抖动卡死部署: 按"确认无卡"同款收尾(写无卡标记,
    #   16/17 读标记同步跳过; 后续插卡重跑本模块即恢复探测并失效 16/17 的 done)。
    #   flag=false 维持 fail-fast 不变。
    if [ "${UNKNOWN}" -gt 0 ]; then
        if [ "${ALLOW_NO_DEVICE}" = "true" ]; then
            warn "探测失败: ${UNKNOWN} 个候选节点 SSH 3 次均 unknown(${UNKNOWN_HOSTS}), 但 T_HEAD_PPU_ALLOW_NO_DEVICE=true → 放行(写无卡标记, 16/17 同步跳过; 修复 SSH 后重跑本模块可恢复探测)"
            save_state t_head_ppu_no_device "true"
            exit 0
        fi
        err "探测失败: ${UNKNOWN} 个候选节点 SSH 3 次均 unknown(${UNKNOWN_HOSTS}), 无法确认是否有 PPU 卡 → 中止(不写无卡标记, 防误跳 16/17)"
        err "  处置: 修复节点网络/SSH 后重跑 --steps t_head_ppu_runtime; 确认无 PPU 卡可设 T_HEAD_PPU_ALLOW_NO_DEVICE=true 跳过"
        exit 1
    fi
    warn "未发现 PPU 节点(PCI 1ded/ppu-smi//dev/alixpu_ctl 均无; 全部候选探测确认 no) → 跳过 PPU 模块链(16/17 同步跳过; 显式 --enable 部署不受影响)"
    save_state t_head_ppu_no_device "true"
    exit 0
fi
if [ "${FAILED}" -gt 0 ]; then
    err "${FAILED}/${FOUND} 个 PPU 节点运行时准备失败${UNKNOWN_HOSTS:+; 探测失败节点: ${UNKNOWN_HOSTS}}; 修复后重跑 --steps t_head_ppu_runtime"
    exit 1
fi

ok "T-Head PPU 节点运行时准备完成: ${FOUND} 个节点"

# ---------------- NFD NodeFeatureRule(存在性标签, 2026-12-08) ----------------
# NFD(kubespray 独立部署, NFD_ENABLED 默认 true)按 PCI vendor 1ded 打
# ${NODE_LABEL}=true —— 与上面的 SSH 探测打标**同名同值**(双源: NFD 未部署时
# 靠 SSH fallback; NFD 在管时账本接管, 同值无冲突)。CRD 缺失(NFD 关闭)→ 跳过。
if SSH "${K} get crd nodefeaturerules.nfd.k8s-sigs.io >/dev/null 2>&1"; then
    cat <<EOF | SSH "${K} apply -f -" >/dev/null 2>&1 \
        && ok "已应用 NodeFeatureRule(thead-ppu-presence): PCI vendor 1ded → ${NODE_LABEL}=true(NFD 管理)" \
        || warn "NodeFeatureRule apply 失败(不影响部署: SSH fallback 标签已就位)"
apiVersion: nfd.k8s-sigs.io/v1alpha1
kind: NodeFeatureRule
metadata:
  name: thead-ppu-presence
spec:
  rules:
    - name: thead.ppu.present
      labels:
        ${NODE_LABEL}: "true"
      matchFeatures:
        - feature: pci.device
          matchExpressions:
            vendor: {op: In, value: ["1ded"]}
EOF
else
    warn "NFD NodeFeatureRule CRD 不存在(NFD_ENABLED=false?) → 跳过规则, 仅 SSH fallback 标签"
fi

echo "  下一步: sudo ./deploy-cluster.sh --steps t_head_ppu   # 部署 ACK device plugin"
