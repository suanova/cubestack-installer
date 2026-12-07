#!/bin/bash
# ============================================================
# 集群节点 NTP 时间同步(在 kubespray 部署前保证各节点时钟一致)
#
# 权威时间源(默认: 第一个 master 节点):
#   · 多节点集群: 第一个 master 起 chrony 服务端(local stratum + 可选 NTP_UPSTREAM 公网上游),
#     其他 master/worker 作为 chrony/timesyncd 客户端指向第一个 master;
#   · **本工具只做同步, 不安装 OS 包**(2026-11-19 用户口径: NTP 同步必选、装包可选):
#     首 master 缺 chrony → 硬失败并提示运行手动脚本 / 由 OS 镜像预装;
#     客户端缺 chrony → 回退 systemd-timesyncd(项目支持的裸金属口径)。
#   · **不再用 installer 所在节点(宿主机 HOST_PHYS_IP)作 NTP 服务器** —— 部署机可能在 NAT 后/跨网段,
#     节点无法可靠访问; 以集群内第一个 master 为权威更稳。
#   · 单节点集群(仅 1 个 master + 0 个 worker): 无跨节点时间同步需求, **跳过 NTP**。
#   · 显式 NTP_SERVER 仍可覆盖(用户指定权威时间源, 如公司内 NTP)。
#   · 应用时对偏差 >1s 的节点一次性 date -s @权威epoch 硬对齐(即使 NTP 传输失败也保证部署时刻一致)
#   · 节点→权威 IP 可达性预检(2026-10-14 扩容事故新增): ping 不通即硬失败并给出明确诊断 ——
#     节点与权威不在可达网段时, 硬对齐/重对齐都不可能真正兜住, 早失败早定位(禁 ICMP 环境可 NTP_REACH_CHECK=0)
#   · 校验: 各节点与权威(第一个 master)偏差 ≤ NTP_MAX_OFFSET_MS, 超限退出码 1 → 部署在 kubespray 前中止
# 用法:
#   sudo ./setup-ntp.sh            # apply: 首master chrony服务端 + 各节点配置 + 硬对齐 + 校验(幂等)
#   sudo ./setup-ntp.sh --check    # 仅校验当前时钟偏差(零写入)
#   sudo ./setup-ntp.sh --delete   # 关闭节点时间同步服务(幂等)
# 兼容: ONLY_HOSTS(部署框架 / modules/02_k8s/05_k8s_ntp.sh / scale 传入, 只处理指定节点)
# 数据源: config/cluster.conf (NTP_ENABLED/NTP_SERVER/NTP_UPSTREAM/NTP_ALLOW/NTP_MAX_OFFSET_MS/NTP_REACH_CHECK/NODES)
# ============================================================
set -euo pipefail

# shellcheck source=lib-common.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/../../lib-common.sh"
load_config

ACTION="${1:-apply}"
case "${ACTION}" in
    apply|--check|--delete) : ;;
    *) err "用法: $0 [apply|--check|--delete]"; exit 1 ;;
esac

[ "${NTP_ENABLED:-1}" = "1" ] || { warn "NTP_ENABLED=0, 跳过时间同步(不推荐, k8s/etcd 对时钟偏差敏感)"; exit 0; }
[ "$(id -u)" -eq 0 ] || { err "需要 root 权限: sudo $0 ${ACTION}"; exit 1; }

# ---------------- 节点解析(ip:user:pw:hostname) ----------------
NODE_ENTRIES=()
FIRST_MASTER_IP=""
for line in "${NODES[@]:-}"; do
    [ -z "${line}" ] && continue
    node_parse "${line}"
    [ -n "${NODE_IP}" ] && [ -n "${NODE_USER}" ] || continue
    NODE_ENTRIES+=("${NODE_IP}:${NODE_USER}:${NODE_PW}:${NODE_HOSTNAME}")
    [ -z "${FIRST_MASTER_IP:-}" ] && [ "${NODE_ROLE}" = "master" ] && FIRST_MASTER_IP="${NODE_IP}"
done
[ "${#NODE_ENTRIES[@]}" -gt 0 ] || { err "cluster.conf NODES 为空"; exit 1; }
[ -n "${FIRST_MASTER_IP:-}" ] || { err "cluster.conf 中无 master 节点"; exit 1; }

# ---------------- 单节点判定: 仅 1 个 master 且 0 个 worker → 跳过 NTP ----------------
# (与 gen-inventory.sh 的 SINGLE_NODE 判定一致; 单节点无跨节点时间同步需求)
node_entries_count() {   # <role> → 该角色节点数
    local role="$1" n=0 line
    for line in "${NODES[@]:-}"; do
        [ -z "${line}" ] && continue
        node_parse "${line}"
        [ "${NODE_ROLE}" = "${role}" ] && n=$((n+1))
    done
    echo "${n}"
}
MASTER_CNT=$(node_entries_count master)
WORKER_CNT=$(node_entries_count worker)
if [ "${MASTER_CNT}" -eq 1 ] && [ "${WORKER_CNT}" -eq 0 ]; then
    say "单节点集群(1 个 master, 0 个 worker), 无跨节点时间同步需求, 跳过 NTP 同步"
    exit 0
fi

# 权威时间源 = 显式 NTP_SERVER, 否则第一个 master(不再用宿主机 HOST_PHYS_IP)
NTP_AUTHORITY="${NTP_SERVER:-${FIRST_MASTER_IP}}"
NTP_MAX_OFFSET_MS="${NTP_MAX_OFFSET_MS:-2000}"
# ★ 2026-11-21(Ubuntu 24.04): 镜像可能不带 chrony。若首 master 的 systemd-timesyncd
#   已 active 且已同步, 回退 timesyncd 模式: 首 master 继续作为校准基准, 客户端保留
#   节点默认 NTP 上游(不再把首 master 当 NTP 服务器 —— timesyncd 不提供 123 服务)。
NTP_TIMESYNCD_FALLBACK=0
NTP_TIMESYNCD_SERVER="${NTP_SERVER:-${NTP_AUTHORITY}}"
# ★ 2026-10-14: 节点→权威 IP 可达性预检开关(默认开)。仅"环境禁节点间 ICMP 但 NTP(UDP123) 可达"
#   这类特殊口径才置 0(先人工确认再关); 关闭后回到旧行为(靠硬对齐兜底 + 偏差校验收尾)。
NTP_REACH_CHECK="${NTP_REACH_CHECK:-1}"

say "NTP 时间同步(权威=${NTP_AUTHORITY}${NTP_SERVER:+[NTP_SERVER]}${NTP_SERVER:+[首master]}, 动作=${ACTION}, 阈值=${NTP_MAX_OFFSET_MS}ms) ..."

# ---------------- SSH 助手(与 deploy-registry.sh 一致: 密钥优先, 密码回退) ----------------
SSH_KEY="${SSH_KEY_DIR:-${HOME}/.ssh}/${SSH_KEY_NAME:-cubestack_k8s}"
SSH_OPTS=(-i "${SSH_KEY}" -o LogLevel=ERROR -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ConnectTimeout=8)

# 在节点以 root 执行单条命令(<ip> <user> <pw> <remote cmd...>)
# ★ 2026-10-26: root 用户不再套 sudo。实机 master02 在全量部署负载下
#   `sudo date` 延迟约 4s, 被 clock_offset 误判成"时钟偏差 4s"; root 本身已有权限,
#   去掉 sudo 同时消除 PAM/DNS/终端等延迟源。
node_cmd() {
    local ip="$1" u="$2" pw="$3"; shift 3
    local full
    if [ "${u}" = "root" ]; then
        full="$*"
    else
        full="sudo $*"
    fi
    if ssh "${SSH_OPTS[@]}" -o BatchMode=yes "${u}@${ip}" "$full" 2>/dev/null; then return 0; fi
    [ -n "${pw}" ] || return 1
    if [ "${u}" = "root" ]; then
        SSHPASS="${pw}" sshpass -e ssh -o LogLevel=ERROR -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null \
            -o PreferredAuthentications=password -o PubkeyAuthentication=no -o ConnectTimeout=8 \
            "${u}@${ip}" "$*"
    else
        SSHPASS="${pw}" sshpass -e ssh -o LogLevel=ERROR -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null \
            -o PreferredAuthentications=password -o PubkeyAuthentication=no -o ConnectTimeout=8 \
            "${u}@${ip}" "echo '${pw}' | sudo -S -p '' $*"
    fi
}

# 节点 sudo 是否可用(root 直接可用; 其他用户要求免密或密码回退可执行 sudo true)
node_sudo_ready() {
    local ip="$1" u="$2" pw="$3"
    [ "${u}" = "root" ] && return 0
    node_cmd "${ip}" "${u}" "${pw}" "true" >/dev/null 2>&1
}

# 复制本地脚本到节点(<local> <ip> <user> <pw> <remote_path>)
# ★ 上传前先清陈旧目标(2026-10-15 root 安装实机根因): 目标是**固定 /tmp 名** —— 若文件由
#   "其他用户"的历史运行遗留(实机: 昨天 ubuntu 运行留下 ubuntu:ubuntu 的文件), 今天新用户的
#   scp(O_CREAT|O_TRUNC 打开既有文件)会被 sticky /tmp 的 fs.protected_regular=2 拒为
#   "Permission denied"(实测 root 也不例外: ①拒 ②新路径过 ③先删再传过)。删除后 scp 新建
#   的文件属主=本次用户, 后续运行同类安全。
node_scp() {
    local l="$1" ip="$2" u="$3" pw="$4" r="$5"
    if [[ "${r}" == */ ]]; then
        node_cmd "${ip}" "${u}" "${pw}" "rm -rf '${r}' && mkdir -p '${r}'" >/dev/null 2>&1 || true
    else
        node_cmd "${ip}" "${u}" "${pw}" "rm -f '${r}'" >/dev/null 2>&1 || true
    fi
    if scp "${SSH_OPTS[@]}" -o BatchMode=yes -o ConnectTimeout=8 "$l" "${u}@${ip}:${r}" 2>/dev/null; then return 0; fi
    [ -n "${pw}" ] || return 1
    SSHPASS="${pw}" sshpass -e scp -o LogLevel=ERROR -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null \
        -o PreferredAuthentications=password -o PubkeyAuthentication=no -o ConnectTimeout=8 "$l" "${u}@${ip}:${r}"
}

# 节点→权威 IP 通路探测(<ip> <user> <pw>)。
# 返回码: 0=可达 / 1=SSH 通但 ping 权威不通 / 2=SSH 不通(节点本身连不上)。
# ★ 2026-10-14 扩容事故(worker13, VM 网络接入缺陷): 节点与权威完全无 IP 通路时, 旧行为是
#   反复"硬对齐 + 复测仍偏差超限"(6.5s→2.5s)的误导链, 完全掩盖真实故障。预检把它变成一条明确诊断。
# 口径: ping 有应答即算可达 —— 本平台 proxy-ARP fabric 上健康节点间 ICMP 实测可通(见 docs/troubleshooting.md §一.3);
#   若环境确属"仅禁 ICMP 而不禁 NTP", 置 NTP_REACH_CHECK=0 关闭本预检后重跑。
authority_reachable_from() {
    [ "${NTP_REACH_CHECK}" = "1" ] || return 0
    local ip="$1" u="$2" pw="$3"
    node_cmd "${ip}" "${u}" "${pw}" "true" >/dev/null 2>&1 || return 2
    node_cmd "${ip}" "${u}" "${pw}" "ping -n -c 2 -W 2 ${NTP_AUTHORITY} >/dev/null 2>&1" >/dev/null 2>&1
}

# ---------- 解析节点列表(ip:user:pw:hostname) ----------
NODE_ENTRIES=()
for line in "${NODES[@]:-}"; do
    [ -z "${line}" ] && continue
    node_parse "${line}"
    [ -n "${NODE_IP}" ] && [ -n "${NODE_USER}" ] || continue
    NODE_ENTRIES+=("${NODE_IP}:${NODE_USER}:${NODE_PW}:${NODE_HOSTNAME}")
done
[ "${#NODE_ENTRIES[@]}" -gt 0 ] || { err "cluster.conf NODES 为空"; exit 1; }

# 解析权威节点的 SSH 凭据(不能拿"当前被测节点"的 user/pw 去连权威 —— 节点独立密码时
# 会把权威采样读空/读慢, 进而把 SSH 延迟误判成时钟偏差)。
AUTH_USER="${SSH_USER:-ubuntu}"
AUTH_PW=""
resolve_authority_creds() {
    local e ip rest u pw
    AUTH_USER="${SSH_USER:-ubuntu}"; AUTH_PW=""
    for e in "${NODE_ENTRIES[@]:-}"; do
        ip="${e%%:*}"; [ "${ip}" = "${NTP_AUTHORITY}" ] || continue
        rest="${e#*:}"; u="${rest%%:*}"; rest="${rest#*:}"; pw="${rest%%:*}"
        AUTH_USER="${u}"; AUTH_PW="${pw}"; return 0
    done
}

# ---------------- 第一个 master chrony 权威服务端配置(仅 apply 且未显式 NTP_SERVER 时) ----------------
# 不再用宿主机(installer 节点)作权威; 改由第一个 master 起 chrony 服务端,
# 其他节点作为客户端指向它。首 master 本身: 有 NTP_UPSTREAM 则同步公网上游,
# 否则 local stratum 10 离线兜底。
master_chrony_setup() {
    [ -z "${NTP_SERVER:-}" ] || return 0   # 显式 NTP_SERVER 时, 首 master 作为普通客户端, 不额外起服务端
    local m_ip m_user m_pw
    m_ip="${FIRST_MASTER_IP}"
    for e in "${NODE_ENTRIES[@]:-}"; do
        local ip rest u pw
        ip="${e%%:*}"; rest="${e#*:}"; u="${rest%%:*}"; rest="${rest#*:}"; pw="${rest%%:*}"
        [ "${ip}" = "${m_ip}" ] && { m_user="${u}"; m_pw="${pw}"; break; }
    done
    [ -n "${m_user:-}" ] || { warn "未找到第一个 master(${m_ip}) 连接信息, 跳过其 chrony 服务端配置"; return 0; }

    # ★ 2026-11-21(Ubuntu 24.04): 首 master 未预装 chrony 时, 若 systemd-timesyncd 已
    #   active 且已同步, 回退到 timesyncd 模式(不再硬失败)。首 master 仍作为时钟校准基准,
    #   其他节点使用各自默认 NTP 上游; 若 timesyncd 也未就绪则明确失败。
    if ! node_cmd "${m_ip}" "${m_user}" "${m_pw}" "bash -c 'command -v chronyd >/dev/null 2>&1'" >/dev/null 2>&1; then
        if node_cmd "${m_ip}" "${m_user}" "${m_pw}" \
            "bash -c 'systemctl is-active systemd-timesyncd >/dev/null 2>&1 && [ \"\$(timedatectl show -p NTPSynchronized --value 2>/dev/null)\" = yes ]'" >/dev/null 2>&1; then
            warn "第一个 master ${m_ip} 未安装 chrony; systemd-timesyncd 已启用且已同步 → 回退 timesyncd 模式"
            warn "  (首 master 仍作为时钟校准基准; 客户端不把首 master 当 NTP 服务器, 使用默认 NTP 上游)"
            NTP_TIMESYNCD_FALLBACK=1
            NTP_TIMESYNCD_SERVER=""
            return 0
        fi
        err "第一个 master ${m_ip} 缺 chrony, 且 systemd-timesyncd 未处于 active+已同步状态"
        err "  处置: ① 运行 tools/manual/install-os-packages.sh(默认含 chrony 专用集); 或 ② 确保节点 systemd-timesyncd 已同步后重跑"
        exit 1
    fi

    say "配置第一个 master ${m_ip} 为 NTP 权威服务端(local stratum + allow 集群网段) ..."
    # 权限前置: 非 root 用户必须 sudo 可用, 否则后面的 cp/systemctl/chronyc 全部静默失败,
    # 最终只表现为"权威没起来"或客户端偏差超限, 排查方向会被带偏。
    if ! node_sudo_ready "${m_ip}" "${m_user}" "${m_pw}"; then
        err "第一个 master ${m_ip} 的 ${m_user} 用户 sudo 不可用 —— 请设 SSH_USER=root,"
        err "  或在节点配置 sudoers: echo '${m_user} ALL=(ALL) NOPASSWD:ALL' > /etc/sudoers.d/90-cubestack"
        exit 1
    fi
    # ★ 2026-11-19(用户口径): 装包与同步解耦 —— 本工具**不再安装 OS 包**;
    #   chrony 由节点黄金镜像/运维预装, 或手动运行 tools/manual/install-os-packages.sh
    #   (默认含 chrony 专用集)。
    #   首 master 缺 chrony → 本步骤硬失败并给手动安装指引(不会静默跳过)。
    # ⚠ 配置用 scp 文件写入(真实换行), 不再用内联 heredoc —— 字面 \n 会把 chrony.conf 写坏
    local mconf_tmp mscript_tmp
    mconf_tmp="$(mktemp)"
    mscript_tmp="$(mktemp)"
    {
        echo "# === cubestack-managed ==="
        [ -n "${NTP_UPSTREAM:-}" ] && echo "${NTP_UPSTREAM}"
        echo "local stratum 10"
        # ★ allow 网段自动推导(2026-09-05 事故修复): NTP_ALLOW 为空时, 从 NODES 所有节点 IP
        #   推导所在网段(按 /16 粗粒度合并), 否则 chrony 只监听本机(local stratum 不对外),
        #   客户端永远连不上(^? Reach 0) → 时间偏差 0.5~1.2s 无法收敛。
        #   支持: 显式 NTP_ALLOW(覆盖) / 多子网(自动推导每个节点网段)。
        _allow_nets=()
        if [ -n "${NTP_ALLOW:-}" ]; then
            for net in ${NTP_ALLOW}; do _allow_nets+=("${net}"); done
        else
            for e in "${NODE_ENTRIES[@]:-}"; do
                local _nip _net
                _nip="${e%%:*}"
                case "${_nip}" in
                    *.*.*.*) _net="$(printf '%s' "${_nip}" | cut -d. -f1-2).0.0/16" ;;
                    *) continue ;;
                esac
                local _seen=0 _n2
                for _n2 in "${_allow_nets[@]:-}"; do [ "${_n2}" = "${_net}" ] && _seen=1; done
                [ "${_seen}" = "0" ] && _allow_nets+=("${_net}")
            done
        fi
        for net in "${_allow_nets[@]:-}"; do
            [ -n "${net}" ] && echo "allow ${net}"
        done
        echo "driftfile /var/lib/chrony/drift"
        echo "makestep 1 1"
        echo "rtcsync"
        echo "logdir /var/log/chrony"
    } > "${mconf_tmp}"
    # ★ 打印在重定向块外(say 走 stdout, 在 { } > 块内会被写进配置文件 → chrony 解析失败)
    [ "${#_allow_nets[@]}" -gt 0 ] && say "  chrony allow: ${_allow_nets[*]}(自动从 NODES 推导)"
    # ★ 2026-09-08 修复(权威不监听 123 事故根因): 配置+重启+自检全部放远程脚本, 经「单个 sudo bash」
    #   执行。旧实现把整条 && 链直接传给 node_cmd, 而 node_cmd 只给链的**第一个命令**(cp)加 sudo,
    #   后续 systemctl/chronyc 以普通用户执行 → 全部静默失败(`>/dev/null 2>&1 || true` 吞掉) →
    #   chrony 从未重启加载新配置 → 权威不监听 123 → 客户端全 Reach=0, 仅一次性 date 硬对齐兜底
    #   (偏差残留 ~1s, 超 2000ms 阈值即模块失败)。新版脚本内置自检(123 监听), 失败即硬失败。
    # 执行体: 只做配置/自检; 装包为手动步骤(tools/manual/install-os-packages.sh), 本工具不安装 OS 包。
    #   首 master 缺 chrony → 硬失败并给启用指引(不再静默继续)。
    { cat <<'EOF'
#!/bin/bash
# Auto-generated by setup-ntp.sh — master chrony authority setup(do not edit)
set -u
[ -f /tmp/cubestack-chrony.conf ] || { echo "MISSING-CONF"; exit 1; }
if ! command -v chronyd >/dev/null 2>&1; then
    echo "CHRONY-NOT-INSTALLED: 首 master 缺 chrony —— NTP 同步假设 chrony 已由 OS 镜像预装"
    echo "  可选装包: 手动运行 tools/manual/install-os-packages.sh(默认含 chrony 专用集)"
    exit 1
fi
cp /tmp/cubestack-chrony.conf /etc/chrony/chrony.conf
rm -f /tmp/cubestack-chrony.conf
systemctl disable --now systemd-timesyncd >/dev/null 2>&1 || true
systemctl enable chrony >/dev/null 2>&1 || true
systemctl restart chrony >/dev/null 2>&1 || systemctl restart chronyd >/dev/null 2>&1
sleep 2
chronyc -a makestep >/dev/null 2>&1 || true
# 自检: NTP 端口 123 监听(权威必须对外服务, 否则客户端全 Reach=0)
if ss -ulnp 2>/dev/null | grep -q ':123 '; then
    echo "NTP-LISTENING-OK"
else
    echo "NTP-LISTENING-FAIL"
    exit 1
fi
EOF
    } > "${mscript_tmp}"
    # 上传: ① chrony 配置 ② 远程脚本(必须先于执行; 2026-10-07 教训: 曾漏掉这两个 scp,
    #   节点跑的是上次失败的残留脚本 ⇒ MISSING-CONF)
    if ! node_scp "${mconf_tmp}" "${m_ip}" "${m_user}" "${m_pw}" "/tmp/cubestack-chrony.conf" >/dev/null 2>&1; then
        err "上传 cubestack-chrony.conf 到 ${m_ip} 失败, 停止 NTP 配置"
        rm -f "${mconf_tmp}" "${mscript_tmp}"
        exit 1
    fi
    if ! node_scp "${mscript_tmp}" "${m_ip}" "${m_user}" "${m_pw}" "/tmp/cubestack-chrony-master.sh" >/dev/null 2>&1; then
        err "上传 cubestack-chrony-master.sh 到 ${m_ip} 失败, 停止 NTP 配置"
        rm -f "${mconf_tmp}" "${mscript_tmp}"
        exit 1
    fi
    # 执行远程脚本并**保留输出**: 失败时打印诊断(tail)。旧实现 `>/dev/null 2>&1` 吞掉一切,
    # 只剩一句"未监听 NTP 123", 无从排查 —— 2026-10-07 教训。
    local _rout _mok
    _rout="$(node_cmd "${m_ip}" "${m_user}" "${m_pw}" "bash /tmp/cubestack-chrony-master.sh" 2>&1)" && _mok=1 || _mok=0
    if [ "${_mok}" = "1" ]; then
        node_cmd "${m_ip}" "${m_user}" "${m_pw}" "rm -f /tmp/cubestack-chrony-master.sh" >/dev/null 2>&1 || true
        # 二次确认(防自检误判): 无上游时权威必须 local stratum 10;
        # 有上游时允许已同步的任意 stratum(1-15), 但 Leap status 必须是 Normal。
        # `|| true`: node_cmd(ssh)一抖就会让管道非 0 → 赋值非 0 → set -e 结束模块;
        # 下面按空值走硬失败, 不再"warn 后继续"。
        _STRATUM="$(node_cmd "${m_ip}" "${m_user}" "${m_pw}" "chronyc tracking 2>/dev/null | awk '/Stratum/{print \$3}'" 2>/dev/null | tr -d ' \r' || true)"
        _LEAP="$(node_cmd "${m_ip}" "${m_user}" "${m_pw}" "chronyc tracking 2>/dev/null | awk -F: '/Leap status/{gsub(/^ +/,\"\",\$2); print \$2}'" 2>/dev/null | tr -d ' \r' || true)"
        _AUTH_READY=0
        if [ -n "${NTP_UPSTREAM:-}" ]; then
            if [ -n "${_STRATUM}" ] && [ "${_STRATUM}" -gt 0 ] 2>/dev/null && [ "${_LEAP}" = "Normal" ]; then
                _AUTH_READY=1
            fi
        else
            [ "${_STRATUM:-}" = "10" ] && _AUTH_READY=1
        fi
        if [ "${_AUTH_READY}" = "1" ]; then
            ok "  第一个 master ${m_ip} chrony 服务端已就绪(监听 123, stratum ${_STRATUM}${NTP_UPSTREAM:+, upstream})"
        else
            err "  第一个 master ${m_ip} chrony 未就绪: stratum=${_STRATUM:-?}, leap=${_LEAP:-?}(无上游时应为 stratum 10)"
            err "  诊断输出(chronyc/端口/journal):"
            node_cmd "${m_ip}" "${m_user}" "${m_pw}" \
                "chronyc tracking 2>&1; chronyc sources -v 2>&1; ss -lunp 2>/dev/null | grep ':123 ' || true; journalctl -u chrony -n 80 --no-pager 2>&1" 2>&1 \
                | grep -v '^Warning' | tail -40 | sed 's/^/      /' || true
            rm -f "${mconf_tmp}" "${mscript_tmp}"
            exit 1
        fi
    else
        err "第一个 master ${m_ip} chrony 服务端配置失败(未监听 NTP 123) —— 客户端将无法真正同步; 请检查后重跑本模块"
        printf '%s\n' "${_rout}" | grep -v '^Warning' | tail -12
        exit 1
    fi
    rm -f "${mconf_tmp}" "${mscript_tmp}"
}

# ---------------- 生成节点侧脚本(占位符经 sed 替换, 防止宿主展开节点变量) ----------------
# 注意: 硬对齐基准 HOST_MS 由外层(apply)传入 —— 已改为「权威(首 master / NTP_SERVER)的 epoch」,
# 不再用宿主机(installer)时钟。
NODE_SCRIPT="$(mktemp)"
REMOTE_SCRIPT="/tmp/cubestack-ntp-node.sh"
{
cat <<'EOF'
#!/bin/bash
# Auto-generated by setup-ntp.sh — do not edit
set -u
MODE="${1:-apply}"
SERVER="__AUTHORITY__"
TIMESYNCD_SERVER="__TIMESYNCD_SERVER__"
HOST_MS="${2:-0}"
CHRONY_OK=0   # 1=chrony 已即时精调成功(跳过易引入误差的一次性 date 覆盖)
DAEMON_OK=0   # 1=chrony 或 systemd-timesyncd 已 active(有持久时间服务)

if [ "${MODE}" = "delete" ]; then
    systemctl disable --now chrony chronyd systemd-timesyncd >/dev/null 2>&1 || true
    timedatectl set-ntp false >/dev/null 2>&1 || true
    exit 0
fi

if [ -n "${SERVER}" ]; then
    # 不安装 OS 包; 缺 chrony 时回退 systemd-timesyncd。
    if ! command -v chronyd >/dev/null 2>&1 || ! command -v chronyc >/dev/null 2>&1; then
        echo "CHRONY-NOT-INSTALLED: install chrony on the node (installer does not install OS packages); falling back to systemd-timesyncd"
    fi
    if command -v chronyd >/dev/null 2>&1 && command -v chronyc >/dev/null 2>&1; then
        # chrony 客户端(节点镜像/运维预装)
        systemctl disable --now systemd-timesyncd >/dev/null 2>&1 || true
        cat > /etc/chrony/chrony.conf <<CFG
# === cubestack-managed ===
server ${SERVER} iburst
__UPSTREAM_LINE__
driftfile /var/lib/chrony/drift
makestep 1 1
rtcsync
logdir /var/log/chrony
CFG
        systemctl enable chrony >/dev/null 2>&1 || true
        systemctl restart chrony >/dev/null 2>&1 || systemctl restart chronyd >/dev/null 2>&1 || true
        if systemctl is-active chrony >/dev/null 2>&1 || systemctl is-active chronyd >/dev/null 2>&1; then
            DAEMON_OK=1
        fi
        # ★ 2026-09-08: 刚重启的 chronyd 在首轮 iburst 收到响应前, makestep 必失败
        #   ("No suitable source for synchronisation") → 重试 3 次(间隔 2s;
        #   局域网 iburst 足够完成首轮同步), 提高真正 NTP 同步命中率(而非 date 硬对齐兜底)
        CHRONY_OK=0
        for _nt in 1 2 3; do
            chronyc -a makestep >/dev/null 2>&1 && { CHRONY_OK=1; break; }
            sleep 2
        done
    else
        # 无 chrony 包 → systemd-timesyncd 客户端; 必须确认它真的 active,
        # 不能像旧实现那样 restart 失败也继续。
        # ⚠ 幂等清理: 删除历史追加产生的重复 [Time] 段与 NTP 行(每次运行只保留一个干净 [Time]
        #   段 —— 旧实现只删 NTP= 不删 [Time], 累积几十个 [Time] 段后 timesyncd 变 Idle 不再同步)
        sed -i '/^\[Time\]/d; /^NTP=/d; /^FallbackNTP=/d' /etc/systemd/timesyncd.conf 2>/dev/null || true
        # fallback 模式(首 master 无 chrony, 不提供 123): TIMESYNCD_SERVER 为空 →
        # 保留镜像/DHCP 默认 NTP 上游, 不要把首 master 写成 NTP 服务器。
        if [ -n "${TIMESYNCD_SERVER}" ]; then
            printf '\n[Time]\nNTP=%s\n' "${TIMESYNCD_SERVER}" >> /etc/systemd/timesyncd.conf
        fi
        timedatectl set-ntp true >/dev/null 2>&1 || true
        systemctl enable --now systemd-timesyncd >/dev/null 2>&1 || systemctl restart systemd-timesyncd >/dev/null 2>&1 || true
        if systemctl is-active systemd-timesyncd >/dev/null 2>&1; then
            # 已 active 不等于已同步; 有界等待 NTPSynchronized=yes, 否则不算成功。
            for _i in {1..30}; do
                [ "$(timedatectl show -p NTPSynchronized --value 2>/dev/null)" = "yes" ] && break
                /bin/sleep 1
            done
            if [ "$(timedatectl show -p NTPSynchronized --value 2>/dev/null)" = "yes" ]; then
                DAEMON_OK=1
            else
                echo "TIMESYNCD-NOT-SYNCHRONIZED(active but NTPSynchronized != yes)"
            fi
        fi
    fi
    if [ "${DAEMON_OK}" != "1" ]; then
        echo "NO-TIME-DAEMON(chrony 未安装/未启动, systemd-timesyncd 也未 active)"
    fi
else
    # fallback 模式(首 master 只有 timesyncd, 不提供 123): 不重写任何上游配置;
    # 必须确保时间服务在运行且 **timesyncd 已同步** —— 只 is-active 或一次性 date -s
    # 不能算 NTP 通过。chrony active 时由后续 verify_clocks 的 ^* 源检查负责。
    _time_active=0
    _chrony_active=0
    if systemctl is-active chrony >/dev/null 2>&1 \
        || systemctl is-active chronyd >/dev/null 2>&1; then
        _chrony_active=1
        _time_active=1
    fi
    if [ "${_chrony_active}" != "1" ] \
        && systemctl is-active systemd-timesyncd >/dev/null 2>&1; then
        if [ "$(timedatectl show -p NTPSynchronized --value 2>/dev/null)" = "yes" ]; then
            _time_active=1
        else
            echo "TIMESYNCD-NOT-SYNCHRONIZED(active but NTPSynchronized != yes)"
        fi
    fi
    if [ "${_time_active}" != "1" ] && [ "${_chrony_active}" != "1" ] \
        && ! systemctl is-active systemd-timesyncd >/dev/null 2>&1; then
        if command -v chronyd >/dev/null 2>&1 || command -v chronyc >/dev/null 2>&1; then
            systemctl enable --now chrony >/dev/null 2>&1 \
                || systemctl enable --now chronyd >/dev/null 2>&1 || true
        fi
        if systemctl is-active chrony >/dev/null 2>&1 \
            || systemctl is-active chronyd >/dev/null 2>&1; then
            _time_active=1
        else
            systemctl enable --now systemd-timesyncd >/dev/null 2>&1 || true
            if systemctl is-active systemd-timesyncd >/dev/null 2>&1; then
                # timesyncd 启动后需要等它真正同步(NTPSynchronized=yes), 有界 30s。
                for _i in {1..30}; do
                    [ "$(timedatectl show -p NTPSynchronized --value 2>/dev/null)" = "yes" ] && break
                    /bin/sleep 1
                done
                if [ "$(timedatectl show -p NTPSynchronized --value 2>/dev/null)" = "yes" ]; then
                    _time_active=1
                else
                    echo "TIMESYNCD-NOT-SYNCHRONIZED(started but NTPSynchronized != yes)"
                fi
            fi
        fi
    fi
    [ "${_time_active}" = "1" ] && DAEMON_OK=1
fi

# 一次性硬对齐: 仅当 chrony 未能即时精调(makestep 失败/无 chrony)时,
# 用权威时钟 epoch 兜底覆盖偏差 >1s 的时钟。注意 HOST_MS 采集于连接建立之前(含网络延迟),
# 直接 date 覆盖会引入与延迟等量的虚假偏差, 故不得用于干扰正常同步的时钟。
STEPPED=0
OFF_ABS=0
if [ "${CHRONY_OK}" != "1" ]; then
    NODE_MS="$(date +%s%3N)"
    OFF=$(( NODE_MS - HOST_MS ))
    OFF_ABS=${OFF#-}
    if [ "${OFF_ABS}" -gt 1000 ]; then
        if date -s "@$(( HOST_MS / 1000 ))" >/dev/null 2>&1; then
            STEPPED=1
            echo "date-stepped-by-${OFF}ms"
            # ★ 步进后重收敛窗口(2026-12-07 实机 135): date -s 会使 timesyncd 短暂丢
            #   NTPSynchronized 状态(内核时钟被外置步进, 守护进程需重新收敛), 后续
            #   verify 立即读会撞上瞬时 "no" → 误报失败(此前安装漂移 ≤1s 不步进, 故未现)。
            #   有界等待回 yes(90s; timesyncd iburst 周期秒级) — 超时如实降级报告。
            if systemctl is-active --quiet systemd-timesyncd 2>/dev/null \
               && ! systemctl is-active --quiet chrony 2>/dev/null; then
                _RESYNC_OK=0
                for _ri in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20 21 22 23 24 25 26 27 28 29 30; do
                    [ "$(timedatectl show -p NTPSynchronized --value 2>/dev/null)" = "yes" ] && { _RESYNC_OK=1; break; }
                    /bin/sleep 3
                done
                [ "${_RESYNC_OK}" = "1" ] && echo "post-step-resync-yes" || echo "post-step-resync-timeout"
            fi
        else
            echo "date-step-failed"
        fi
    fi
fi

# 明确成功信号: 必须有 active 的时间守护进程(chrony/timesyncd), 且
# chrony makestep 成功 / 偏差本就 ≤1s / date -s 成功。
# 没有守护进程时, 一次性 date -s 不算成功(旧实现会误报 SYNC-OK)。
if [ "${DAEMON_OK}" = "1" ] \
   && { [ "${CHRONY_OK}" = "1" ] || [ "${STEPPED}" = "1" ] || [ "${OFF_ABS}" -le 1000 ]; }; then
    echo "SYNC-OK"
else
    echo "SYNC-FAIL"
fi

# 返回最终 epoch(ms)
date +%s%3N
EOF
} > "${NODE_SCRIPT}"
chmod +x "${NODE_SCRIPT}"
# 模板渲染: apply 必须等 master_chrony_setup 完成 fallback 判定后再调用(见主流程);
# --check/--delete 不探测 master, 使用默认权威/上游。
render_node_script() {  # <client-server> <timesyncd-server> <upstream>
    local _srv="$1" _ts="$2" _up="$3"
    sed -i "s|__AUTHORITY__|${_srv}|g" "${NODE_SCRIPT}"
    if [ -n "${_up}" ]; then
        sed -i "s|__UPSTREAM_LINE__|${_up}|g" "${NODE_SCRIPT}"
    else
        sed -i "/__UPSTREAM_LINE__/d" "${NODE_SCRIPT}"
    fi
    sed -i "s|__TIMESYNCD_SERVER__|${_ts}|g" "${NODE_SCRIPT}"
}

# 读取单节点时钟偏差(优先 chrony 自身 offset; 回退 RTT 补偿的 SSH date)
# 权威基准: 第一个 master(或显式 NTP_SERVER)的时钟, 不再用宿主机(installer)时钟。
# <ip> <user> <pw> → stdout: 偏差ms(绝对值), 全部样本读取失败输出 -1
clock_offset() {
    local ip="$1" u="$2" pw="$3"
    local hb ha node_ms auth_ms s samples=() vals
    local tracking sys leap reach _chrony_note
    local nb na ab ae node_mid auth_mid

    # 权威自身: 无上游时它就是基准。不要再 SSH 自测 —— 否则 SSH/sudo 抖动
    # 会被当成 0.2-0.6s 的"偏差", 把阈值预算白白吃掉。
    if [ "${ip}" = "${NTP_AUTHORITY}" ] && [ -z "${NTP_UPSTREAM:-}" ]; then
        echo 0
        return
    fi

    # 1) 优先 chrony 自身口径: System time + Leap status + 选中源 Reach。
    #    这样 master02 这类"SSH/sudo 慢 4s 但时钟其实已同步"的节点不会被误判。
    #    同时区分"chrony 未安装"与"已安装但未选中源", 便于定位缺包问题。
    if node_cmd "${ip}" "${u}" "${pw}" "bash -c 'command -v chronyc >/dev/null 2>&1'" >/dev/null 2>&1; then
        tracking="$(node_cmd "${ip}" "${u}" "${pw}" "chronyc tracking 2>/dev/null" 2>/dev/null || true)"
        if [ -n "${tracking}" ]; then
            sys="$(printf '%s\n' "${tracking}" | awk '/^System time/{for(i=1;i<=NF;i++) if($i ~ /^-?[0-9]+([.][0-9]+)?([eE][+-]?[0-9]+)?$/) {print $i; exit}}')"
            leap="$(printf '%s\n' "${tracking}" | awk -F: '/^Leap status/{gsub(/^ +/,"",$2); print $2; exit}')"
            reach="$(node_cmd "${ip}" "${u}" "${pw}" \
                "chronyc sources 2>/dev/null | awk '\$1==\"^*\"{print \$5; exit}'" 2>/dev/null | tr -d ' \r' || true)"
            # Reach>0 且已选中 ^* 源即说明 NTP 已在工作; 37/377 只是"收敛稳定"的更高标准,
            # 刚重启 chrony 时通常要几十秒才到 377, 不能因此判失败。
            if [ -n "${sys}" ] && [ "${leap}" = "Normal" ] && [ -n "${reach}" ] && [ "${reach}" -ge 1 ] 2>/dev/null; then
                awk -v s="${sys}" 'BEGIN{d=s; if(d<0)d=-d; printf "%.0f", d*1000}'
                return
            fi
        fi
        _chrony_note="chrony 已安装但未选中源/Reach=0"
    else
        _chrony_note="chrony 未安装(chronyc not found)"
    fi

    # 2) 回退: SSH date 对比。用两个采样的中点对齐, 减少 SSH/负载延迟造成的假偏差;
    #    权威采样用权威自己的 user/pw, 不用被测节点的凭据。
    # ⚠ warn 必须显式 >&2: 本函数在 $(...) 中调用, stdout 只能留最终数字。
    warn "  ${ip}: ${_chrony_note}, 回退 SSH date 测量(受 SSH/负载延迟影响)" >&2
    for _ in 1 2 3; do
        nb="$(date +%s%3N)"
        node_ms="$(node_cmd "${ip}" "${u}" "${pw}" "date +%s%3N" 2>/dev/null || true)"
        na="$(date +%s%3N)"
        [ -z "${node_ms:-}" ] && continue
        ab="$(date +%s%3N)"
        auth_ms="$(node_cmd "${NTP_AUTHORITY}" "${AUTH_USER:-${u}}" "${AUTH_PW:-${pw}}" \
            "date +%s%3N" 2>/dev/null || true)"
        ae="$(date +%s%3N)"
        [ -z "${auth_ms:-}" ] && continue
        node_mid=$(( (nb + na) / 2 ))
        auth_mid=$(( (ab + ae) / 2 ))
        s=$(( node_ms - auth_ms - (node_mid - auth_mid) )); [ "${s}" -lt 0 ] && s=$(( -s ))
        samples+=("${s}")
    done
    [ "${#samples[@]}" -eq 0 ] && { echo -1; return; }
    vals=($(printf '%s\n' "${samples[@]}" | sort -n))
    echo "${vals[$(( ${#vals[@]} / 2 ))]}"
}

# ---------------- 校验全节点与权威的时钟偏差(所有模式共用; 超限 → exit 1) ----------------
# apply 模式下 AUTO_SYNC_ON_FAIL=1: 超限节点自动重新下发同步(重对齐)并复测一次,
# 吸收部署高峰期的瞬时波动(见 apply 硬对齐注释: 过期的权威时间戳/chrony 收敛窗口);
# --check 模式保持零写入, 超限直接失败。
# 权威基准 = 第一个 master(或显式 NTP_SERVER), 不再用宿主机(installer)。
verify_clocks() {
    say "校验各节点与权威(${NTP_AUTHORITY})时钟偏差(阈值 ${NTP_MAX_OFFSET_MS}ms) ..."
    # ★ 2026-10-14 实机(192.0.2.203 二次中断的根因): 校准**基准**= 权威节点时钟 —— 权威的
    #   sshd 一旦不可达, clock_offset 里"权威 epoch"读取全空 ⇒ **每个节点都被误报
    #   "无法读取时钟(SSH/sudo 失败?)"**(真实故障在权威身上, 报错却指向全部节点 ⇒ 排查方向全错)。
    #   先定向探测权威可达性: 不可达 → 一条明确的权威级错误 + 退出(不再逐节点空转误报)。
    resolve_authority_creds
    if ! node_sudo_ready "${NTP_AUTHORITY}" "${AUTH_USER}" "${AUTH_PW}"; then
        err "  NTP 权威 ${NTP_AUTHORITY} sudo 不可用(user=${AUTH_USER}) —— 请设 SSH_USER=root,"
        err "  或在节点配置 sudoers: echo '${AUTH_USER} ALL=(ALL) NOPASSWD:ALL' > /etc/sudoers.d/90-cubestack"
        exit 1
    fi
    if ! node_cmd "${NTP_AUTHORITY}" "${AUTH_USER:-ubuntu}" "${AUTH_PW:-}" "true" >/dev/null 2>&1; then
        err "  NTP 权威 ${NTP_AUTHORITY} 不可达(SSH 失败/连接拒绝)—— 校准基准缺失, 其余节点读数必然全部失败"
        err "  请先在该节点控制台检查 ssh 服务(systemctl status ssh; 典型: sshd 未运行/节点异常),"
        err "  恢复后重跑本步骤; 亦可用 NTP_SERVER 显式指定其他校准基准"
        exit 1
    fi
    local FAIL=0 FAIL_LIST=""
    for e in "${NODE_ENTRIES[@]:-}"; do
        local ip rest u pw hn _chrony_live
        ip="${e%%:*}"; rest="${e#*:}"; u="${rest%%:*}"; rest="${rest#*:}"; pw="${rest%%:*}"; rest="${rest#*:}"; hn="${rest%%:*}"
        node_matches "${hn}" || continue
        if ! node_sudo_ready "${ip}" "${u}" "${pw}"; then
            err "  ${hn}(${ip}) sudo 不可用(user=${u}) —— 请设 SSH_USER=root 或在节点配置 NOPASSWD"
            FAIL=1; FAIL_LIST="${FAIL_LIST}${hn} "
            continue
        fi
        # 时间服务判定: chrony active → 后续 ^* 源检查; 否则 timesyncd 必须 active **且已同步**
        #   (NTPSynchronized=yes)。一次性 date -s / 小偏差不能单独算 NTP 通过。
        # ⚠ bash -c 包住整条链: node_cmd 对非 root 会前置 sudo, `sudo command -v` 无法执行内建。
        _chrony_live=0
        if node_cmd "${ip}" "${u}" "${pw}" \
            "bash -c 'systemctl is-active --quiet chrony || systemctl is-active --quiet chronyd'" >/dev/null 2>&1; then
            _chrony_live=1
        fi
        if [ "${_chrony_live}" != "1" ]; then
            if ! node_cmd "${ip}" "${u}" "${pw}" \
                "bash -c 'systemctl is-active --quiet systemd-timesyncd'" >/dev/null 2>&1; then
                err "  ${hn}(${ip}) 无可用时间守护进程(chrony 未运行且 systemd-timesyncd 未运行)"
                err "    修复: 在节点安装 chrony（installer 不安装 OS 包）, 或 systemctl enable --now systemd-timesyncd 后重跑"
                FAIL=1; FAIL_LIST="${FAIL_LIST}${hn} "
                continue
            fi
            # ★ 步进后重收敛窗口(2026-12-07): date -s 硬对齐后 timesyncd 短暂
            #   NTPSynchronized=no 是预期瞬态 —— 单次立即读会误报(实机 135 竞态)。
            #   有界重试 90s; 仍 no 才判失败(真正的时间源/网络故障撑不满这个窗口)。
            _ntp_ok=0
            for _nti in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20 21 22 23 24 25 26 27 28 29 30; do
                if node_cmd "${ip}" "${u}" "${pw}" \
                    "bash -c '[ \"\$(timedatectl show -p NTPSynchronized --value 2>/dev/null)\" = yes ]'" >/dev/null 2>&1; then
                    _ntp_ok=1; break
                fi
                /bin/sleep 3
            done
            if [ "${_ntp_ok}" != "1" ]; then
                err "  ${hn}(${ip}) systemd-timesyncd 未同步(NTPSynchronized != yes, 90s 重试后) —— 一次性 date/小偏差不能算 NTP 通过"
                err "    修复: 检查 timesyncd 上游/DNS/网络, 待 timedatectl show 显示 NTPSynchronized=yes 后重跑"
                FAIL=1; FAIL_LIST="${FAIL_LIST}${hn} "
                continue
            fi
        fi
        # ★ 2026-10-14: 节点→权威 IP 通路预检(与 apply 同一口径)。--check 模式由此获得明确诊断,
        #   不再把"无 IP 通路"呈现为"无法读取时钟"/"偏差超限"这类指向错误方向的报错。
        local _rr=0
        authority_reachable_from "${ip}" "${u}" "${pw}" || _rr=$?
        if [ "${_rr}" -ne 0 ]; then
            if [ "${_rr}" -eq 2 ]; then
                err "  ${hn}(${ip}) SSH 不可达 —— 检查密钥/密码/节点状态"
            else
                err "  ${hn}(${ip}) 与 NTP 权威 ${NTP_AUTHORITY} 无 IP 通路(ping 不通) —— 检查该节点虚拟网络接入(与正常节点对比; 见 setup-ntp.sh 2026-10-14 注释)"
            fi
            FAIL=1; FAIL_LIST="${FAIL_LIST}${hn} "
            continue
        fi
        off="$(clock_offset "${ip}" "${u}" "${pw}")"
        # 防御: clock_offset 的 stdout 必须只有数字。任何诊断(warn/say)都必须走 stderr;
        # 否则 off 会变成"⚠ ... 3986", 后续 [ -eq/-gt ] 报 integer expression expected,
        # 并且两个比较都失败后会被误走到"✓ 通过"分支。
        if ! [[ "${off}" =~ ^-?[0-9]+$ ]]; then
            err "  ${hn}(${ip}) 时钟偏差解析失败(非数字): ${off}"
            FAIL=1; FAIL_LIST="${FAIL_LIST}${hn} "
            continue
        fi
        if [ "${off}" -eq -1 ]; then
            warn "  ${hn}(${ip}) 无法读取时钟(SSH/sudo 失败?)"
            FAIL=1; FAIL_LIST="${FAIL_LIST}${hn} "
            continue
        fi
        if [ "${off}" -gt "${NTP_MAX_OFFSET_MS}" ]; then
            if [ "${AUTO_SYNC_ON_FAIL:-0}" = "1" ]; then
                warn "  ${hn}(${ip}) 偏差 ${off}ms ✗(>${NTP_MAX_OFFSET_MS}ms), 自动重对齐并复测 ..."
                # ★ 2026-09-08 修复: 重对齐基准必须用**权威时钟**(与 apply 主流程一致)——
                #   旧实现取部署机(installer)时钟, 与权威偏差可能数百 ms, 会把节点设到错误基准
                local hms _hb _ha _aut _rout
                # ★ 2026-10-14 修复(扩容实机: 新 VM 偏 6.5s; 重对齐后复测仍 2493ms 失败):
                #   ① 硬对齐基准 = **采集时刻**的权威 epoch, scp+脚本启动延迟未补偿 ⇒ 落点必然
                #      偏迟数百 ms~数秒。改为**中点半程补偿**(同 clock_offset 口径; 权威不可达时
                #      退回控制器时钟, 不做补偿)。
                _hb="$(date +%s%3N)"
                _aut="$(node_cmd "${NTP_AUTHORITY}" "${AUTH_USER}" "${AUTH_PW}" "date +%s%3N" 2>/dev/null || true)"
                _ha="$(date +%s%3N)"
                if [ -n "${_aut}" ]; then hms=$(( _aut + (_ha - _hb) / 2 )); else hms="$(date +%s%3N)"; fi
                if node_scp "${NODE_SCRIPT}" "${ip}" "${u}" "${pw}" "${REMOTE_SCRIPT}" \
                    && _rout="$(node_cmd "${ip}" "${u}" "${pw}" "bash ${REMOTE_SCRIPT} apply ${hms} 0" 2>&1)" \
                    && printf '%s' "${_rout}" | command grep -q 'SYNC-OK'; then
                    #   ② 旧实现复测只等 1s: chrony 客户端首个 iburst 样本还没到, 尚未自我纠正。
                    #      改为**有界收敛等待**(每 5s 复测, ≤6 次): 正常节点一两个 NTP 样本内步进到
                    #      ms 级直接通过; 真故障节点仍在 ~40s 内有界失败。
                    off=-1
                    for _t in 1 2 3 4 5 6; do
                        sleep 5
                        off="$(clock_offset "${ip}" "${u}" "${pw}")"
                        if [ "${off}" -ne -1 ] && [ "${off}" -le "${NTP_MAX_OFFSET_MS}" ]; then break; fi
                    done
                    unset _t
                fi
                node_cmd "${ip}" "${u}" "${pw}" "rm -f ${REMOTE_SCRIPT}" >/dev/null 2>&1 || true   # 用完即删(2026-10-16)
                unset _hb _ha _aut
                if [ "${off}" -eq -1 ] || [ "${off}" -gt "${NTP_MAX_OFFSET_MS}" ]; then
                    [ -n "${_rout:-}" ] && warn "    远端输出: $(printf '%s' "${_rout}" | tail -3 | tr '\n' ' ')"
                    warn "  ${hn}(${ip}) 复测仍偏差 ${off}ms ✗(>${NTP_MAX_OFFSET_MS}ms)"
                    FAIL=1; FAIL_LIST="${FAIL_LIST}${hn} "
                else
                    ok "  ${hn}(${ip}) 自动重对齐后偏差 ${off}ms ✓"
                fi
                unset _rout
            else
                warn "  ${hn}(${ip}) 偏差 ${off}ms ✗(>${NTP_MAX_OFFSET_MS}ms)"
                FAIL=1; FAIL_LIST="${FAIL_LIST}${hn} "
            fi
        else
            ok "  ${hn}(${ip}) 偏差 ${off}ms ✓"
            # ★ NTP 同步有效性验证(2026-09-05 事故修复): 偏差小 ≠ NTP 在工作 —— chrony 服务端
            #   缺 allow 时客户端永远 ^?(Reach 0), 只有一次性 makestep 兜底, 后续漂移无收敛。
            #   客户端若是 chrony 且权威为首 master, 校验 sources 里权威源的 Reach(期望 377)。
            if [ "${ip}" != "${NTP_AUTHORITY}" ] && node_cmd "${ip}" "${u}" "${pw}" \
                "bash -c 'command -v chronyc >/dev/null 2>&1 && { systemctl is-active --quiet chrony || systemctl is-active --quiet chronyd; }'" 2>/dev/null; then
                # Reach 是 `chronyc sources` 的第 5 列(1=^*, 2=源, 3=stratum, 4=poll, 5=reach);
                # 旧实现取 $6(LastRx), 阈值判断没有意义 —— 这里修正为 $5。
                _reach="$(node_cmd "${ip}" "${u}" "${pw}" \
                    "chronyc sources 2>/dev/null | awk '\$1==\"^*\"{print \$5; exit}'" 2>/dev/null | tr -d ' \r' || true)"
                if [ -z "${_reach}" ] || ! [ "${_reach}" -ge 1 ] 2>/dev/null; then
                    warn "  ${hn}(${ip}) 无 ^* 源或 Reach=0, 强制 makestep 后复检 ..."
                    node_cmd "${ip}" "${u}" "${pw}" "chronyc -a makestep >/dev/null 2>&1 || true" >/dev/null 2>&1 || true
                    sleep 3
                    _reach="$(node_cmd "${ip}" "${u}" "${pw}" \
                        "chronyc sources 2>/dev/null | awk '\$1==\"^*\"{print \$5; exit}'" 2>/dev/null | tr -d ' \r' || true)"
                    if [ -z "${_reach}" ] || ! [ "${_reach}" -ge 1 ] 2>/dev/null; then
                        warn "  ${hn}(${ip}) NTP 源仍无 ^* 源/Reach=0(检查: 权威 chrony 是否 allow 节点网段 / chronyc sources)"
                        FAIL=1; FAIL_LIST="${FAIL_LIST}${hn} "
                    fi
                elif [ "${_reach}" -lt 37 ] 2>/dev/null; then
                    # Reach 17/33 等说明已经收到过权威响应、NTP 正在收敛; 不阻塞部署。
                    warn "  ${hn}(${ip}) NTP 源 Reach=${_reach}(收敛中, 已选中 ^* 源; 继续)"
                fi
            fi
        fi
    done
    if [ "${FAIL}" = "1" ]; then
        err "时钟偏差超限: ${FAIL_LIST}(阈值 ${NTP_MAX_OFFSET_MS}ms); 请修复时间源/网络后重跑本步骤, 避免 k8s/etcd 时间敏感故障"
        return 1
    fi
    ok "全节点时钟一致(≤${NTP_MAX_OFFSET_MS}ms)"
}

# ---------------- 主流程 ----------------
case "${ACTION}" in
    --check)
        render_node_script "${NTP_AUTHORITY}" "${NTP_TIMESYNCD_SERVER}" "${NTP_UPSTREAM:-}"
        verify_clocks || exit $?
        ;;
    --delete)
        say "关闭节点时间同步服务(chrony/timesyncd, 幂等) ..."
        for e in "${NODE_ENTRIES[@]:-}"; do
            ip="${e%%:*}"; rest="${e#*:}"; u="${rest%%:*}"; rest="${rest#*:}"; pw="${rest%%:*}"; rest="${rest#*:}"; hn="${rest%%:*}"
            node_matches "${hn}" || continue
            if node_scp "${NODE_SCRIPT}" "${ip}" "${u}" "${pw}" "${REMOTE_SCRIPT}" \
                && node_cmd "${ip}" "${u}" "${pw}" "bash ${REMOTE_SCRIPT} delete" >/dev/null 2>&1; then
                ok "  ${hn}(${ip}) 时间同步已关闭"
            else
                warn "  ${hn}(${ip}) 关闭失败(检查密钥/密码/连通性)"
            fi
            node_cmd "${ip}" "${u}" "${pw}" "rm -f ${REMOTE_SCRIPT}" >/dev/null 2>&1 || true   # 用完即删(2026-10-16)
        done
        ;;
    apply)
        master_chrony_setup
        # fallback(首 master 仅 timesyncd)时不能把 chrony 客户端指向它:
        # 清空 SERVER 让节点保留既有 chrony 上游; timesyncd 客户端也保留默认上游。
        _client_server="${NTP_AUTHORITY}"
        if [ "${NTP_TIMESYNCD_FALLBACK}" = "1" ]; then
            _client_server=""
            NTP_TIMESYNCD_SERVER=""
        fi
        render_node_script "${_client_server}" "${NTP_TIMESYNCD_SERVER}" "${NTP_UPSTREAM:-}"
        unset _client_server
        resolve_authority_creds
        say "下发并执行节点时间同步(chrony/timesyncd + 一次性硬对齐, 权威=${NTP_AUTHORITY}) ..."
        REACH_FAIL=""
        APPLY_FAIL=""
        for e in "${NODE_ENTRIES[@]:-}"; do
            ip="${e%%:*}"; rest="${e#*:}"; u="${rest%%:*}"; rest="${rest#*:}"; pw="${rest%%:*}"; rest="${rest#*:}"; hn="${rest%%:*}"
            node_matches "${hn}" || continue
            # 权限前置: 非 root 的 sudo 不可用时, 后续 scp/脚本/chronyc 都会失败,
            # 且容易被误报成"时间同步失败"; 这里直接点名。
            if ! node_sudo_ready "${ip}" "${u}" "${pw}"; then
                err "  ${hn}(${ip}) sudo 不可用(user=${u}) —— 请设 SSH_USER=root 或在节点配置 NOPASSWD"
                APPLY_FAIL="${APPLY_FAIL}${hn} "
                continue
            fi
            # 权威 = 第一个 master(或显式 NTP_SERVER); 首 master 自身若未显式 NTP_SERVER,
            # 已是权威服务端, 不再向自己同步(跳过), 其余节点作为客户端指向它。
            if [ -z "${NTP_SERVER:-}" ] && [ "${ip}" = "${FIRST_MASTER_IP}" ]; then
                ok "  ${hn}(${ip}) 为 NTP 权威(首 master), 跳过自我同步"
                continue
            fi
            # ★ 2026-10-14 扩容事故(worker13): 节点↔权威无 IP 通路时, 同步/硬对齐都不可能建立,
            #   旧流程还会拖进 verify 的"重对齐+复测"表演。此处提前点名, 跳过该节点的同步尝试,
            #   循环后统一硬失败(不再浪费 40s 收敛等待)。
            _rr=0
            authority_reachable_from "${ip}" "${u}" "${pw}" || _rr=$?
            if [ "${_rr}" -ne 0 ]; then
                if [ "${_rr}" -eq 2 ]; then
                    err "  ${hn}(${ip}) SSH 不可达 —— 检查密钥/密码/节点状态后重跑"
                else
                    err "  ${hn}(${ip}) 与 NTP 权威 ${NTP_AUTHORITY} 无 IP 通路(ping 不通) —— 时间同步不可能建立, 该节点接入集群后同样不可用"
                    err "    典型原因: 该 VM 的网络接入与集群其余节点不同段/被隔离(2026-10-14 扩容实机案例);"
                    err "    排查: 在该节点手工 ping ${NTP_AUTHORITY}(并反向 ping), 与正常节点的虚拟网络配置对比;"
                    err "    若环境仅禁 ICMP 而 NTP(UDP123) 可达: 置 NTP_REACH_CHECK=0 关闭本预检"
                fi
                REACH_FAIL="${REACH_FAIL}${hn} "
                continue
            fi
            # 一次性硬对齐基准: 权威时钟 epoch(权威自己的 user/pw, 不用被测节点凭据)。
            # ★ 2026-10-14: 采样加**中点半程补偿**(消除 SSH RTT 偏迟; scp+脚本启动的小段残余
            #   延迟由 verify_clocks 的收敛等待窗口吸收)。
            _hb="$(date +%s%3N)"
            _aut="$(node_cmd "${NTP_AUTHORITY}" "${AUTH_USER}" "${AUTH_PW}" "date +%s%3N" 2>/dev/null || true)"
            _ha="$(date +%s%3N)"
            if [ -n "${_aut}" ]; then HOST_MS=$(( _aut + (_ha - _hb) / 2 )); else HOST_MS="$(date +%s%3N)"; fi
            unset _hb _ha _aut
            if node_scp "${NODE_SCRIPT}" "${ip}" "${u}" "${pw}" "${REMOTE_SCRIPT}"; then
                _rout="$(node_cmd "${ip}" "${u}" "${pw}" "bash ${REMOTE_SCRIPT} apply ${HOST_MS}" 2>&1)" && _rok=1 || _rok=0
                if [ "${_rok}" = "1" ] && printf '%s' "${_rout}" | command grep -q 'SYNC-OK'; then
                    ok "  ${hn}(${ip}) 时间已同步"
                else
                    warn "  ${hn}(${ip}) 同步失败: $(printf '%s' "${_rout}" | tail -3 | tr '\n' ' ')"
                    APPLY_FAIL="${APPLY_FAIL}${hn} "
                fi
            else
                warn "  ${hn}(${ip}) 无法上传脚本(检查密钥/密码)"
                APPLY_FAIL="${APPLY_FAIL}${hn} "
            fi
            unset _rout _rok
            node_cmd "${ip}" "${u}" "${pw}" "rm -f ${REMOTE_SCRIPT}" >/dev/null 2>&1 || true   # 用完即删(2026-10-16)
        done
        if [ -n "${REACH_FAIL}" ] || [ -n "${APPLY_FAIL}" ]; then
            [ -n "${REACH_FAIL}" ] && err "存在无法与权威建立通路的节点: ${REACH_FAIL}(原因见上); 网络修复前时间同步不可能成功"
            [ -n "${APPLY_FAIL}" ] && err "以下节点时间同步执行失败: ${APPLY_FAIL}(查看上方 SYNC-FAIL/date-step-failed 输出)"
            rm -f "${NODE_SCRIPT}"
            exit 1
        fi
        echo "---------------------------------------------"
        AUTO_SYNC_ON_FAIL=1 verify_clocks || exit $?
        rm -f "${NODE_SCRIPT}"
        ;;
esac

ok "NTP 时间同步步骤完成"
