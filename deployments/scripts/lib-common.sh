#!/bin/bash
# ============================================================
# CubeStack 公共库: 统一配置加载 + 通用工具函数
# 所有 deployments/scripts/*.sh 在 set -euo pipefail 之后 source 本文件
# 配置统一来源: deployments/config/cluster.conf
# 优先级: 环境变量 > 配置文件 > 内置默认值(内置默认值在配置文件中声明)
# 说明: 本库不执行任何宿主修改,仅供各脚本复用
# ============================================================

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/../.." && pwd)"          # deployments/scripts/ → 根目录

# 本库位置交给外部工具: 版本树附带的模块/工具(source 本库)可以据此再定位这里的原语,
# 而不必复制一份、也不必猜相对路径。installer 只提供通用能力, 具体业务脚本在调用方。
export CUBESTACK_SCRIPTS_DIR="${SCRIPT_DIR}"

# 离线文件校验器定位/自举(不依赖本库, 供 deploy/fetch/cubestack-offline 共用)
# shellcheck source=tools/offline/lib-offline-verify.sh
source "${SCRIPT_DIR}/tools/offline/lib-offline-verify.sh"

# 离线文件门禁/release.env 预校验(独立模块; 依赖 lib-offline-verify + warn/err)
# shellcheck source=tools/offline/lib-offline-gate.sh
source "${SCRIPT_DIR}/tools/offline/lib-offline-gate.sh"

# 真实用户 home(sudo bash 下 HOME=/root 会出错, 用 SUDO_USER 定位真实用户)
REAL_USER="${SUDO_USER:-${USER:-$(id -un)}}"
REAL_HOME="$(getent passwd "${REAL_USER}" 2>/dev/null | cut -d: -f6)"
[ -n "${REAL_HOME}" ] || REAL_HOME="${HOME}"
export REAL_HOME REAL_USER
# 统一 HOME 为真实用户(sudo bash 下 HOME=/root, 会导致配置里 ${HOME}/.ssh 等解析错误)
[ -n "${REAL_HOME}" ] && export HOME="${REAL_HOME}"

# ---------------- 配置文件: 统一读取 cluster.conf ----------------
CLUSTER_CONF="${CLUSTER_CONF:-${REPO_ROOT}/deployments/config/cluster.conf}"
export CLUSTER_CONF

# 高级/默认值层配置(2026-10-15 拆分, 唯一配置源的**默认值半边**):
#   cluster.conf         = 必改项 + 组件启停开关 + 高频变量(用户日常编辑; gitignored)
#   cluster.defaults.conf = 高级/自定义变量(随仓库分发; 全部 ${VAR:-default} 自默认写法)
# 加载顺序(**cluster.conf 先, defaults 后**)⇒ 优先级: 环境变量 > cluster.conf > cluster.defaults.conf。
CLUSTER_DEFAULTS_CONF="${CLUSTER_DEFAULTS_CONF:-${REPO_ROOT}/deployments/config/cluster.defaults.conf}"
export CLUSTER_DEFAULTS_CONF

# ---------------- 配置漂移门禁工具(2026-10-26) ----------------
# k8s_deploy 在启动时一次性 load_config; 若用户在 30s 倒计时/长时间 kubespray 运行期间
# 修改 cluster.conf, 后续 addon 模块会重新 load_config 看到新值, 而 addons.yml 仍是旧值
# (实机: nodeport→metallb, addons metallb_enabled=false → metallb 模块失败).
# 这两个 helper 供 k8s_deploy/metallb 门禁复用; 只读, 不修改配置.
config_fingerprint() {
    local conf="${CLUSTER_CONF:-${REPO_ROOT}/deployments/config/cluster.conf}"
    [ -f "${conf}" ] || { printf 'missing\n'; return 0; }
    # 只对"生效行"取指纹: 注释/空行变化不算配置漂移, 避免无谓中止.
    command grep -vE '^[[:space:]]*(#|$)' "${conf}" 2>/dev/null \
        | sha256sum | awk '{print $1}' || true
}
addons_metallb_enabled() {
    local yml="${1:-${KUBESPRAY_INV_DIR:-${REPO_ROOT}/deployments/kubespray/inventory/${CLUSTER_NAME}}/group_vars/k8s_cluster/addons.yml}"
    [ -f "${yml}" ] || { printf 'missing\n'; return 0; }
    awk -F':[[:space:]]*' '
        /^[[:space:]]*metallb_enabled:/ {
            v=$2; gsub(/["[:space:]]/, "", v); print v; found=1; exit
        }
        END { if (!found) print "missing" }
    ' "${yml}"
}

# ---------------- 集群名(固定默认, 单集群) ----------------
# 默认集群名 cubestack-cluster, 用于 inventory/offline-files 目录与日志命名; 环境变量可覆盖
CLUSTER_NAME="${CLUSTER_NAME:-cubestack-cluster}"
export CLUSTER_NAME

# ---------------- 宿主机物理 IP 自动检测 ----------------
# 不 hardcode: 自动检测宿主机物理网卡 IP(排除虚拟网桥 docker0/privbr0/virbr0 等)
# ★ 方法 2/3 的管道必须带 `|| true`: 本仓库脚本普遍 `set -euo pipefail`, 而"所有 IP 都被
#   过滤掉"时 grep 退出码非 0 → `ip="$(...)"` 这个**赋值**也非 0 → set -e 直接把调用方
#   (整轮部署)带走。语义上这里只该表示"这个方法没找到", 交给下一个方法 / 兜底 127.0.0.1。
detect_host_ip() {
    local ip=""
    # 方法1: 默认路由出口源 IP(最可靠)
    ip="$(ip route get 1.1.1.1 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="src"){print $(i+1); exit}}')"
    [ -n "${ip}" ] && echo "${ip}" && return 0
    # 方法2: hostname -I 过滤虚拟网桥/保留地址
    ip="$(hostname -I 2>/dev/null | tr ' ' '\n' | grep -vE '^(10\.244\.|10\.245\.|172\.1[6-9]\.|172\.2[0-9]\.|172\.3[0-1]\.|192\.168\.122\.|127\.|169\.254\.)' | head -1 || true)"
    [ -n "${ip}" ] && echo "${ip}" && return 0
    # 方法3: 枚举物理网卡 IP
    ip="$(ip -4 addr show 2>/dev/null | grep -oP 'inet \K[0-9.]+' | grep -vE '^(10\.244\.|10\.245\.|172\.1[6-9]\.|172\.2[0-9]\.|172\.3[0-1]\.|192\.168\.122\.|127\.|169\.254\.)' | head -1 || true)"
    [ -n "${ip}" ] && echo "${ip}" || echo "127.0.0.1"
}

# 从地址池取首个可用地址(供 REGISTRY_IP 自动派生): 支持 起止区间 / CIDR / 单地址
# 区间/单地址 → 首地址本身; CIDR → 网络首地址 +1(首个可用)
# 用法: first_pool_addr "<METALLB_POOL>" → 首个可用地址
first_pool_addr() {
    python3 - "${1:-}" << 'PY'
import ipaddress, sys
p = (sys.argv[1] or "").strip()
if not p:
    sys.exit(0)
if "/" in p:
    try:
        net = ipaddress.ip_network(p, strict=False)
        print(str(net.network_address + 1)); sys.exit(0)
    except Exception:
        pass
if "-" in p:
    print(p.split("-", 1)[0].strip()); sys.exit(0)
print(p)
PY
}

# 读 docker-save tar 的源镜像名(manifest.json RepoTags[0]); 无则输出空
# ★ 2026-10-12: .tar / .tar.gz 均可 —— python tarfile "r" 模式自动识别压缩
# 用法: tar_first_image_tag <tar文件> → 源镜像 ref(如 cr.metax-tech.com/cloud/gpu-label:0.15.3)
# 供 tar 离线加载模式推导目标 repo/tag(与 docker save 生成的 tar 兼容)
tar_first_image_tag() {
    python3 - "${1:-}" << 'PY'
import json, sys, tarfile
p = sys.argv[1]
try:
    tags = []
    with tarfile.open(p, "r") as t:
        try:
            m = t.extractfile("manifest.json")
            tags = (json.load(m) or [{}])[0].get("RepoTags") or []
        except (KeyError, TypeError, IndexError, json.JSONDecodeError):
            pass
    # 优先取带冒号 tag、非 digest 引用的条目
    for tag in tags:
        if tag and ":" in tag and "@sha256" not in tag:
            print(tag); sys.exit(0)
    if tags:
        print(tags[0]); sys.exit(0)
except Exception:
    sys.exit(0)
PY
}

# ---------------- 断点续跑: 状态文件 ----------------
# 统一的状态文件,记录已完成的任务阶段
# 用法: save_state <phase> <value>; get_state <phase>; clear_state
STATE_FILE="${REPO_ROOT}/deployments/config/.deploy.state"
save_state() {
    local key="$1" val="$2"
    # 移除旧记录再写入(避免重复)
    grep -vF "${key}=" "${STATE_FILE}" 2>/dev/null > "${STATE_FILE}.tmp" || true
    echo "${key}=${val}" >> "${STATE_FILE}.tmp"
    mv "${STATE_FILE}.tmp" "${STATE_FILE}"
}
get_state() {
    # ⚠ || true: 状态文件可能不存在(--fresh 清状态后)或该 key 无记录 → 返回空且退出码 0,
    #   否则 set -euo pipefail 下管道(grep 找不到文件)非零, 裸赋值处脚本静默退出
    #   (曾致 --fresh 时部署在 ceph 预检块无报错中断)。
    grep -F "$1=" "${STATE_FILE}" 2>/dev/null | tail -1 | cut -d= -f2- || true
}
clear_state() {
    rm -f "${STATE_FILE}"
}
# 检查是否所有 phases 都已完成 → 上次部署成功
is_state_completed() {
    local phases=("$@")
    for p in "${phases[@]}"; do
        [ "$(get_state "$p")" = "done" ] || return 1
    done
    return 0
}

# ---------------- 优雅覆盖: 安装登记(写集群内 ConfigMap) ----------------
# 设计: docs/graceful-overwrite/design.md(方案 A)。--fresh 等覆盖场景由 cluster-teardown.sh
# 读这份登记 → 按**首装序**反序调用各模块卸载段(模块头部 `# UNINSTALL: 1`)。
# 写失败**绝不阻断部署**(warn 即可; 覆盖时自会走探测降级路径)。
# 用法: record_installed_component <key> [status]   (status 默认 done; 可在首次变更前写 installing 表意图; 需已 init_remote_kubectl)
RECORD_CM_NS="kube-system"
RECORD_CM_NAME="cubestack-install-record"

# 纯函数: stdin=当前 record JSON(可空/可坏) → stdout=合并后的新 record JSON
#   · 新组件: seq = 现存 max+1(首装序 —— 反序卸载的排序键);
#   · 已存在: seq 保留(REPEAT:1 模块重跑不改变首装序), 只更新 lastSeenAt/status。
_record_merge_json() {
    local key="$1" status="${2:-done}"
    KEY="${key}" STATUS="${status}" CLUSTER_NAME="${CLUSTER_NAME:-unknown}" python3 -c '
import json, os, sys
from datetime import datetime, timezone
key = os.environ["KEY"]
try:
    rec = json.load(sys.stdin)
    if not isinstance(rec.get("components"), list):
        rec = {"schema": 1, "components": []}
except Exception:
    rec = {"schema": 1, "components": []}
now = datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
hit = None
for c in rec["components"]:
    if isinstance(c, dict) and c.get("key") == key:
        hit = c; break
if hit is None:
    seqs = [c.get("seq", 0) for c in rec["components"] if isinstance(c, dict)]
    hit = {"key": key, "seq": (max(seqs) if seqs else 0) + 1, "firstInstalledAt": now}
    rec["components"].append(hit)
hit["lastSeenAt"] = now
hit["status"] = os.environ["STATUS"]
rec["schema"] = rec.get("schema", 1)
rec.setdefault("cluster", os.environ.get("CLUSTER_NAME", "unknown"))
print(json.dumps(rec, ensure_ascii=False))
'
}

# record JSON → 完整 ConfigMap JSON(apply 用)
_record_cm_json() {
    CM_NAME="${RECORD_CM_NAME}" CM_NS="${RECORD_CM_NS}" python3 -c '
import json, os, sys
rec = json.load(sys.stdin)
cm = {"apiVersion": "v1", "kind": "ConfigMap",
      "metadata": {"name": os.environ["CM_NAME"], "namespace": os.environ["CM_NS"],
                   "labels": {"app.kubernetes.io/managed-by": "cubestack-installer"}},
      "data": {"record.json": json.dumps(rec, ensure_ascii=False)}}
print(json.dumps(cm, ensure_ascii=False))
'
}

record_installed_component() {   # <key> [status=done]
    local key="$1" status="${2:-done}" cur merged
    [ -n "${key}" ] || return 0
    if [ "${_INIT_REMOTE_KUBECTL:-0}" != "1" ]; then
        warn "登记跳过(远端 kubectl 未初始化): ${key}"
        return 0
    fi
    # 读现有登记(CM 不存在/读失败 → 空登记起步)
    cur="$( (SSH "${K} -n ${RECORD_CM_NS} get cm ${RECORD_CM_NAME} -o json 2>/dev/null") || true)"
    if [ -n "${cur}" ]; then
        cur="$(printf '%s' "${cur}" | python3 -c 'import json,sys
try: print(json.loads(sys.stdin.read()).get("data",{}).get("record.json") or "{}")
except Exception: print("{}")')"
    fi
    merged="$(printf '%s' "${cur:-{\}}" | _record_merge_json "${key}" "${status}")" \
        || { warn "登记合并失败: ${key}(不影响部署)"; return 0; }
    printf '%s' "${merged}" | _record_cm_json | SSH "${K} apply -f -" >/dev/null 2>&1 \
        || warn "登记写入失败: ${key}(不影响部署; 覆盖时将走探测降级路径)"
    return 0
}

# ---------------- SSH 批量连接公共参数(全仓唯一事实源, 2026-12-07) ----------------
# 三件套: 静音 banner(LogLevel=ERROR, 只压 "Permanently added" 类提示, 真实错误照常
# 输出) + 免交互主机钥匙信任(覆盖安装场景; 独立的主机密钥信任改进另线推进)。
# 用法: ssh -i "${SSH_KEY}" ${SSH_OPTS} -o BatchMode=yes -o ConnectTimeout=8 user@host cmd
#   · BatchMode/ConnectTimeout 因场景差异大(探测 5s/部署 8s/长任务 30s)由调用点自定;
#   · ${SSH_OPTS} 为普通字符串, 未加引号展开即按空白分词成独立选项(值内无空白);
#   · 本变量覆盖所有 source lib-common 的模块/工具(47 处调用点);
#     独立执行的节点侧脚本(pre-install-check 等)用各自已有的本地数组;
#   · ⚠ 不得放进单引号字符串(${VAR} 不展开)。
SSH_OPTS="-o LogLevel=ERROR -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null"

# ---------------- 输出函数(同时写入日志文件) ----------------
# 日志文件路径: 设置 LOG_FILE 后, 所有输出同时写入该文件
# 用法: sudo env LOG_FILE=/tmp/deploy.log ./deploy-cluster.sh ...
#   (变量经 env 传给 root: sudo 默认 env_reset 会清掉 export/前置赋值)
# 日志开关: LOG_VERBOSE=1 显示详细日志(默认) / 0 仅显示关键信息
LOG_VERBOSE="${LOG_VERBOSE:-1}"
_log_file() { [ -n "${LOG_FILE:-}" ] && echo -e "$*" >> "${LOG_FILE}" 2>/dev/null || true; }
say()  { local m="→  $*"; echo -e "\033[36m${m}\033[0m"; _log_file "${m}"; }
ok()   { local m="✅ $*"; echo -e "\033[32m${m}\033[0m"; _log_file "${m}"; }
warn() { local m="⚠  $*"; echo -e "\033[33m${m}\033[0m"; _log_file "${m}"; }
err()  { local m="【错误】$*"; echo -e "\033[31m${m}\033[0m" >&2; _log_file "${m}"; }

# ---------------- 交互确认([Y/n]) ----------------
# 替代旧的 sleep 倒计时: 交互终端遵循 Linux 惯例 [Y/n]。
# 用法: confirm_yes_no "<要确认的事>" [非交互环境默认: 1=继续(旧倒计时语义), 0=中止]
# 返回: 0=继续; 1=拒绝/无法确认
confirm_yes_no() {
    local _msg="$1" _nonint_default="${2:-1}" _ans _norm
    if [ "${CUBESTACK_ASSUME_YES:-0}" = "1" ]; then
        say "已开启 --yes/自动确认 → 继续: ${_msg}"
        return 0
    fi
    if [ ! -t 0 ]; then
        if [ "${_nonint_default}" = "1" ]; then
            warn "非交互环境: ${_msg} → 自动继续(旧倒计时语义; 需要人工确认请在交互终端运行)"
            return 0
        fi
        err "非交互环境且未确认: ${_msg} → 中止"
        err "  确认要继续请加 --yes, 或设置 CUBESTACK_ASSUME_YES=1"
        return 1
    fi
    while true; do
        printf '\033[41m\033[97m  ❓ %s [Y/n] \033[0m' "${_msg}"
        if ! read -r _ans; then
            printf '\n'
            err "未读取到确认输入 → 中止"
            return 1
        fi
        _norm="$(printf '%s' "${_ans}" | tr '[:upper:]' '[:lower:]' | tr -d '[:space:]')"
        case "${_norm}" in
            ""|yes|y|是) return 0 ;;
            no|n|否)     return 1 ;;
            *) printf '  ⚠ 请输入 Y 或 n(直接回车=Y; 收到: %s)\n' "${_ans:-<空>}" ;;
        esac
    done
}

# ⚠ vlog 必须走 stderr —— 它是诊断输出, 而 "$(...)" 命令替换**只捕获 stdout**。
#   历史事故(2026-09-22 实机): kube_vip_resolve_target 内部的 vlog 走了 stdout,
#   于是 api_addr="$(kube_vip_resolve_target)" 抓到 "[DEBUG] …\n<master01>" 两行,
#   该值组进 sed 表达式时换行把表达式截断 → "unterminated `s' command" →
#   k8s_inventory 在写 all.yml 处中断, 整个部署(含 kube-vip)根本没开始。
#   约定: 值函数(返回地址/列表者)的 stdout 只允许出现"值"本身, 出口用 emit_ip 兜底。
vlog() { [ "${LOG_VERBOSE}" = "1" ] && { local m="[DEBUG] $*"; echo -e "\033[90m${m}\033[0m" >&2; _log_file "${m}"; } || true; }

# 值函数出口(与 vlog 同一条约定): 只把一个 IPv4 字面量写进 stdout。
# 用法: emit_ip "${vip}" || return 1
# 双重作用: ① 保证 stdout 干净(无颜色码/无换行); ② 兜底校验 —— 万一将来又有诊断输出
# 混进 stdout, 这里明确报"非 IPv4", 而不是让它流进 sed/YAML 变成静默错配(见 vlog 注释里的事故)。
emit_ip() {
    if [[ ! "${1:-}" =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]]; then
        err "内部错误: 期望 IPv4 地址, 实得 '${1:-}'"
        err "  多半是某个函数把诊断输出写进了 stdout 而被 \$(...) 捕获 —— 见本文件 vlog 的注释"
        return 1
    fi
    printf '%s\n' "$1"
}

# ---------------- skopeo 运行时最小 trust policy(/etc/containers/policy.json) ----------------
# 本机(尤其 CLI 容器内)无容器运行时 daemon 配置目录时, skopeo copy/inspect 会因读不到
# policy.json 而 fatal: "Error loading trust policy: open /etc/containers/policy.json: no such file or directory"。
# 所有用 skopeo 的模块(tar 镜像推送: metax_gpu/ceph/... )source 本库后即自动就绪。
# 幂等: 已存在则不覆盖。insecureAcceptAnything 与本仓库离线内网 registry(--tls-verify=false)语义一致。
ensure_skopeo_policy() {
    [ -f "/etc/containers/policy.json" ] && return 0
    if ! mkdir -p /etc/containers 2>/dev/null; then
        warn "无法创建 /etc/containers(无写权限): skopeo 推送可能因缺 policy.json 失败(容器需 root / 可写 /etc)"
        return 1
    fi
    cat > /etc/containers/policy.json <<'POLICY_EOF'
{
    "default": [
        {
            "type": "insecureAcceptAnything"
        }
    ],
    "transports": {}
}
POLICY_EOF
    ok "已生成 skopeo 最小 trust policy: /etc/containers/policy.json"
}
ensure_skopeo_policy

# ---------------- 共享 skopeo 推送助手(tar → 集群内置 registry) ----------------
# metax_gpu / metax-load 曾各自复制同一份 _push_skopeo/_reg_has_tag;
# 集中到本库供新代码复用, 已有 metax/gpu 维持原状避免回归。
# 全部为**新符号**, 不改任何现有调用方。

# 前置检查: 缺失 skopeo 时给明确指引(而非 3 次重试后误报"未找到镜像")
# 用法: skopeo_require <组件名>
skopeo_require() {
    command -v skopeo >/dev/null 2>&1 && return 0
    err "未找到 skopeo(推送镜像到集群内置 registry 必需)。请安装 skopeo, 或使用项目 CLI 镜像"
    err "  (tools/docker/build-cli-image.sh 内置 skopeo-1.16.1-amd64)"
    exit 1
}

# 3 次整包重试的 skopeo copy(大 blob 连接中断时 skopeo 的 --retry-times 不覆盖)
# 额外参数原样透传(如 --image-parallel-copies / --dest-precompute-digests)。
# 错误文件按 **BASHPID** 隔离(并行安全): 子 shell 的 $$ 仍是父 PID, 用 $$ 会让并行 worker
# 互相覆盖错误文件(大镜像并行化后实测必要)。
# 用法: push_image_skopeo <src> <dst> [extra skopeo copy args...]
push_image_skopeo() {
    local src="$1" dst="$2"; shift 2
    local -a extra=("$@")
    local n=1 errf="/tmp/skopeo-err-$$-${BASHPID:-$$}" err
    for n in 1 2 3; do
        if skopeo copy --quiet --src-tls-verify=false --dest-tls-verify=false \
            --dest-no-creds ${extra[@]+"${extra[@]}"} "${src}" "${dst}" 2>"${errf}"; then
            rm -f "${errf}"; return 0
        fi
        err="$(tail -1 "${errf}" 2>/dev/null || true)"
        if [ "${n}" -lt 3 ]; then
            warn "  推送失败(第 ${n}/3 次: ${err}), 3s 后重试整包..."
            sleep 3
        fi
    done
    rm -f "${errf}"; return 1
}

# 大镜像 push 额外参数(dev_lab / release model_images 使用; 其他模块保持原行为):
#   IMAGE_PUSH_PARALLEL_LAYERS    单镜像内并发层数(1=串行; 默认 4)
#   IMAGE_PUSH_PRECOMPUTE_DIGESTS 跳过 registry 已有层(默认 true)
#   IMAGE_PUSH_RETRY_TIMES        skopeo 内部重试次数(默认 5; 0=不传)
# 结果写入全局数组 IMAGE_PUSH_ARGS, 由调用方透传给 push_image_skopeo。
# 注意: skopeo 1.16.1 的 --dest-compress-level/--dest-compress-format 在 docker:// 推送中
#   不生效(实测目标仍为默认 gzip), 因此这里不暴露压缩参数; 加速靠层/镜像并行 + precompute。
# 用法: image_push_args_init; push_image_skopeo src dst "${IMAGE_PUSH_ARGS[@]}"
image_push_args_init() {
    IMAGE_PUSH_ARGS=()
    local n="${IMAGE_PUSH_PARALLEL_LAYERS:-4}" r="${IMAGE_PUSH_RETRY_TIMES:-5}"
    case "${n}" in ''|*[!0-9]*) n=1 ;; *) n=$((10#${n})) ;; esac
    [ "${n}" -gt 1 ] 2>/dev/null && IMAGE_PUSH_ARGS+=(--image-parallel-copies "${n}")
    case "${IMAGE_PUSH_PRECOMPUTE_DIGESTS:-true}" in
        true|1|yes|on) IMAGE_PUSH_ARGS+=(--dest-precompute-digests) ;;
    esac
    case "${r}" in ''|*[!0-9]*) r=0 ;; *) r=$((10#${r})) ;; esac
    [ "${r}" -gt 0 ] 2>/dev/null && IMAGE_PUSH_ARGS+=(--retry-times "${r}")
    return 0
}

# 有界并行: 对每个参数启动一个后台函数(在子 shell 执行), 同时最多 <max> 个。
# 调用方负责汇总结果(父 shell 变量不会被 worker 回写; worker 应写结果文件)。
# 用途: 大镜像并行推送(36/37)等。
# 用法: parallel_run <max> <func> <arg>...
parallel_run() {
    local max="$1" func="$2"; shift 2
    case "${max}" in ''|*[!0-9]*|0) max=1 ;; *) max=$((10#${max})) ;; esac
    local task
    for task in "$@"; do
        while [ "$(jobs -rp | wc -l)" -ge "${max}" ]; do sleep 0.5; done
        "${func}" "${task}" &
    done
    wait || true
}

# 幂等检查: registry 是否已有 <repo>:<tag>(优先 skopeo inspect, 缺失时 curl tags/list)
# 需调用方先设置 REGISTRY_BASE(各模块/load 脚本在 load_config 后派生)。
# 用法: reg_has_tag <push_registry> <repo> <tag>
reg_has_tag() {
    # 注意: path 依赖 pr, 须与 pr 分行 local —— bash 同一 local 语句的 RHS 按旧作用域
    # 展开(set -u 下引用同语句未赋值变量会报 unbound variable, 如: local pr="$1" ... path="${pr#*/}")
    local pr="$1" repo="$2" ver="$3"
    local path="${pr#*/}"
    if command -v skopeo >/dev/null 2>&1; then
        skopeo inspect --tls-verify=false --no-creds "docker://${pr}/${repo}:${ver}" >/dev/null 2>&1 && return 0
    fi
    curl -s -m 6 "http://${REGISTRY_DIRECT:-${REGISTRY_BASE}}/v2/${path}/${repo}/tags/list" 2>/dev/null | grep -q "\"${ver}\""
}

# ---------------- 镜像源重写: 内置 registry 就绪前的 addon 直连本地镜像 ----------------
# 镜像以 mirror 名提供时, tar 的 RepoTags 形如
# <HARBOR_MIRROR_REGISTRY>/<HARBOR_MIRROR_PROJECT>/<上游全名>; ctr import 后 containerd 里
# **只有 mirror 名**。内置 registry 起来之前的 addon(local-path / registry / rook-ceph 等)
# 无法从它拉镜像, 只能命中 containerd 里的 mirror 名 —— 所以这些 addon 的 image 引用
# 必须重写成 mirror 名; 继续写上游名(docker.io/...)在断网环境必然 ImagePullBackOff。
#
# ⚠ 是否重写取决于镜像以什么名字提供(不能只看 HARBOR_MIRROR_ENABLED):
#   · mirror: tar 的 RepoTag 是 mirror 名(预置镜像树);
#   · upstream: 在线安装物化时 tar 用上游名。
# 用法: naming="$(cubestack_image_naming)"   # mirror | upstream
#   CUBESTACK_IMAGE_NAMING=mirror|upstream 显式覆盖;
#   未显式设置时:CUBESTACK_ONLINE=1 → upstream, 否则 mirror。
cubestack_image_naming() {
    case "${CUBESTACK_IMAGE_NAMING:-}" in
        mirror|upstream) printf '%s' "${CUBESTACK_IMAGE_NAMING}"; return 0 ;;
    esac
    if bool_is_true "${CUBESTACK_ONLINE:-0}"; then
        printf 'upstream'
    else
        printf 'mirror'
    fi
}

# 用法: base="$(harbor_mirror_base)"   # 空 = 不重写
harbor_mirror_base() {
    [ "$(cubestack_image_naming)" = "mirror" ] || return 0
    bool_is_true "${HARBOR_MIRROR_ENABLED:-true}" || return 0
    local reg="${HARBOR_MIRROR_REGISTRY:-harbor.isuanova.com}"
    local proj="${HARBOR_MIRROR_PROJECT:-mirrors}"
    [ -n "${reg}" ] && [ -n "${proj}" ] && printf '%s/%s' "${reg}" "${proj}"
}

# 写入/清理 kubespray 镜像仓库前缀块(group_vars/all/all.yml)。
# kubespray 的 Pod 清单、kubeadm imageRepository 和 download 缓存文件名都由
# docker/quay/kube/github/gcr_image_repo 派生; 镜像以 mirror 名提供时整体切到 mirror 前缀。
# 在线安装(上游名)或 HARBOR_MIRROR_ENABLED=false 时不写块(并清掉旧块), kubespray 保持默认。
# 用法: update_kubespray_image_repos_yml <all.yml>
update_kubespray_image_repos_yml() {
    local path="${1:-}" base
    [ -n "${path}" ] && [ -f "${path}" ] || return 1
    base="$(harbor_mirror_base)"
    python3 - "${path}" "${base}" <<'PYEOF'
import sys
path, base = sys.argv[1:3]
B = '# >>> cubestack: kubespray image repositories (managed by sync-kubespray-config.sh) >>>'
E = '# <<< cubestack: kubespray image repositories <<<'
lines = open(path).read().split('\n')
out, i = [], 0
while i < len(lines):
    if lines[i].strip() == B:
        i += 1
        while i < len(lines) and lines[i].strip() != E:
            i += 1
        i += 1
        continue
    out.append(lines[i]); i += 1
if base:
    while out and out[-1].strip() == '':
        out.pop()
    out += ['', B,
            f'docker_image_repo: "{base}/docker.io"',
            f'quay_image_repo: "{base}/quay.io"',
            f'kube_image_repo: "{base}/registry.k8s.io"',
            f'github_image_repo: "{base}/ghcr.io"',
            f'gcr_image_repo: "{base}/gcr.io"',
            E]
result = '\n'.join(out)
if not result.endswith('\n'):
    result += '\n'
open(path, 'w').write(result)
PYEOF
}

# 用法: mirror_image_ref <上游全名[:tag]>  → <mirror base>/<上游全名[:tag]>
#   已是 mirror 形态 / 非已知上游注册域 / mirror 关闭 → 原样输出(幂等, 可重复调用)
mirror_image_ref() {
    local ref="${1:-}" base host
    [ -n "${ref}" ] || return 0
    base="$(harbor_mirror_base)"
    [ -n "${base}" ] || { printf '%s' "${ref}"; return 0; }
    case "${ref}" in "${base}"/*) printf '%s' "${ref}"; return 0 ;; esac
    host="${ref%%/*}"
    case "${host}" in
        docker.io|quay.io|ghcr.io|registry.k8s.io|gcr.io)
            printf '%s/%s' "${base}" "${ref}" ;;
        *) printf '%s' "${ref}" ;;
    esac
}

# 把清单里 `image: <上游注册域>/...` 的值重写成 mirror 名, 其余内容逐字节保留。
# 只匹配 YAML 字段 `image:`(可带 "- " 列表前缀/引号); CRD description 等文本里的示例不受影响。
# mirror 关闭时原样复制。用法: mirror_rewrite_image_refs <src.yaml> <dst.yaml>
mirror_rewrite_image_refs() {
    local src="$1" dst="$2" base
    base="$(harbor_mirror_base)"
    if [ -z "${base}" ]; then
        cp -f "${src}" "${dst}"
        return 0
    fi
    sed -E "s#^([[:space:]]*(-[[:space:]]+)?image:[[:space:]]*[\"']?)(docker\.io|quay\.io|ghcr\.io|registry\.k8s\.io|gcr\.io)/#\1${base}/\3/#" \
        "${src}" > "${dst}"
}

# 离线 tar 内容识别: 文件名 glob 快路径 + tar_first_image_tag 内容校验; glob 未命中时
# 扫描全部 *.tar 按内容兜底(兼容改名/异常命名)。读不出内容时**信任 glob 不否决**,
# 仅明确不匹配才跳过并告警。用法: find_offline_tar <ref后缀> <文件名glob> <dir...>
#   ref 后缀带前导 /(如 /gateway:v1.9.1), 防 /foo/gateway:v1.9.1 误匹配
# 镜像 digest(规范化比对用): 多架构 index → 取 amd64/linux 条目 digest; 单架构清单 → 清单字节 sha256。
# ⚠ skopeo **不支持 --override-arch**(CLI 镜像 1.16.1 实测): index 上 {{.Digest}} 是 index 自身摘要,
#   与"推过去的单架构镜像"不可比 —— 故自解析 --raw。取不到输出空(调用方保守: 不相等即走推送)。
# 用法: d="$(image_digest_raw docker://ref)"   或   d="$(image_digest_raw docker-archive:/path.tar)"
image_digest_raw() {   # <docker://ref | docker-archive:path>
    local ref="$1" raw=""
    raw="$(skopeo inspect --raw --tls-verify=false "${ref}" 2>/dev/null || true)"
    [ -n "${raw}" ] || return 0
    printf '%s' "${raw}" | python3 -c '
import hashlib, json, sys
raw = sys.stdin.buffer.read()
try:
    d = json.loads(raw)
except Exception:
    sys.exit(0)
ms = d.get("manifests")
if isinstance(ms, list):                 # 多架构 index → amd64/linux 条目
    for m in ms:
        p = m.get("platform") or {}
        if p.get("architecture") == "amd64" and p.get("os") == "linux":
            print(m.get("digest", "")); break
else:                                     # 单架构清单 → 字节 sha256 = 它自己的 digest
    print("sha256:" + hashlib.sha256(raw).hexdigest())
' 2>/dev/null || true
}

# 镜像内容身份(config digest): 比 manifest digest 更适合**幂等判断** ——
#   docker-archive → registry 的 push 会重新压缩层(实测 skopeo 1.16.1: 源层 81MB→31.8MB),
#   manifest/layer digest 会变; 但 config blob 的 digest 不变(源/目标一致)。
#   多架构 index 无法在此单层取 config digest → 输出空, 调用方回退 manifest digest/直接推送。
# 用法: c="$(image_config_digest_raw docker-archive:/path.tar)"  或  docker://ref
image_config_digest_raw() {   # <docker://ref | docker-archive:path>
    local ref="$1" raw=""
    raw="$(skopeo inspect --raw --tls-verify=false "${ref}" 2>/dev/null || true)"
    [ -n "${raw}" ] || return 0
    printf '%s' "${raw}" | python3 -c '
import json, sys
try:
    d = json.load(sys.stdin)
except Exception:
    sys.exit(0)
if isinstance(d.get("manifests"), list):
    sys.exit(0)          # 多架构 index: 调用方回退
print((d.get("config") or {}).get("digest", ""))
' 2>/dev/null || true
}

# Top-level digest of a registry ref (manifest or index). image_digest_raw is for
# content comparison; use this one for repo@digest references.
# Usage: d="$(image_manifest_digest docker://repo:tag)"
image_manifest_digest() {
    local ref="$1" digest=""
    digest="$(skopeo inspect --format '{{.Digest}}' \
        --tls-verify=false --no-creds "${ref}" 2>/dev/null || true)"
    [[ "${digest}" =~ ^sha256:[0-9a-f]{64}$ ]] || return 0
    printf '%s\n' "${digest}"
}

# Push an image and print its digest-pinned reference (repo@sha256:...).
# <anchor> only keeps the manifest reachable and makes retries idempotent;
# callers must consume the printed digest, never the anchor tag.
# Usage: ref="$(push_image_digest <src> <repo> <anchor> [skopeo copy args...])"
push_image_digest() {
    local src="${1:-}" repo="${2:-}" anchor="${3:-}"
    shift "$(( $# < 3 ? $# : 3 ))"
    repo="${repo#docker://}"
    if [ -z "${src}" ] || [ -z "${repo}" ] || [ -z "${anchor}" ]; then
        err "push_image_digest: src/repo/anchor 不能为空"
        return 1
    fi
    case "${repo}" in
        *"@"*|*" "*) err "push_image_digest: repo 不能带 digest/tag: ${repo}"; return 1 ;;
    esac
    case "${repo##*/}" in
        *:*) err "push_image_digest: repo 不能带 tag: ${repo}"; return 1 ;;
    esac
    case "${anchor}" in
        latest|*-latest) err "push_image_digest: 不允许 channel tag: ${anchor}"; return 1 ;;
    esac
    [[ "${anchor}" =~ ^[A-Za-z0-9_][A-Za-z0-9._-]{0,127}$ ]] \
        || { err "push_image_digest: 非法 tag: ${anchor}"; return 1; }

    local dst="docker://${repo}:${anchor}" need_push=1
    local src_cfg dst_cfg
    src_cfg="$(image_config_digest_raw "${src}")"
    dst_cfg="$(image_config_digest_raw "${dst}")"
    if [ -n "${src_cfg}" ] && [ "${src_cfg}" = "${dst_cfg}" ]; then
        need_push=0
    elif [ -z "${src_cfg}" ] || [ -z "${dst_cfg}" ]; then
        # Multi-arch index or unreadable config: fall back to manifest digest.
        local src_manifest dst_manifest
        src_manifest="$(image_digest_raw "${src}")"
        dst_manifest="$(image_digest_raw "${dst}")"
        [ -n "${src_manifest}" ] && [ "${src_manifest}" = "${dst_manifest}" ] && need_push=0
    fi
    if [ "${need_push}" = "1" ]; then
        push_image_skopeo "${src}" "${dst}" "$@" \
            || { err "push_image_digest: 推送失败 ${repo}:${anchor}"; return 1; }
    else
        vlog "push_image_digest: 内容未变, 跳过推送 ${repo}:${anchor}"
    fi

    local digest
    digest="$(image_manifest_digest "${dst}")"
    [ -n "${digest}" ] || { err "push_image_digest: 无法解析目标 digest ${repo}:${anchor}"; return 1; }
    printf '%s@%s\n' "${repo}" "${digest}"
}

find_offline_tar() {
    local suffix="$1" glob="$2"; shift 2
    local d t src
    for d in "$@"; do
        [ -d "${d}" ] || continue
        # 快路径: 文件名 glob 候选 + 内容校验
        # 注意: ${glob} 不能加引号(引号会抑制路径展开, 快路径永远匹配不到文件, 只剩内容兜底)
        for t in "${d}"/${glob}; do
            [ -f "${t}" ] || continue
            src="$(tar_first_image_tag "${t}")"
            if [ -z "${src}" ]; then
                echo "${t}"; return 0
            fi
            case "${src}" in
                *"${suffix}") echo "${t}"; return 0 ;;
                # 告警走 stderr: 调用方可能在 $(...) 里调本函数(如 load 脚本), stdout 会被吞
                *) warn "  $(basename "${t}") 内容为 ${src}, 非 ${suffix}, 跳过" >&2 ;;
            esac
        done
        # 兜底: 无 glob 命中时扫描全部 *.tar 按内容匹配
        for t in "${d}"/*.tar; do
            [ -f "${t}" ] || continue
            case "$(tar_first_image_tag "${t}")" in
                *"${suffix}") echo "${t}"; return 0 ;;
            esac
        done
        # ★ 2026-10-12: .tar.gz 支持(大件就地 gzip 省盘)—— **文件名匹配, 不做内容检查**:
        #   · gzip 不可反向寻址, 而 docker-archive 的 manifest.json 在**归档末尾**
        #     ⇒ 任何内容检查 = 整卷解压(11G 级 ~90s/次, 逐镜像调用不可承受; 实测);
        #   · tar 文件名是权威(上游 ref 的 /,: → _; 平台模块同此约定),
        #     内容校验由生产侧(harbor-save)与 plain .tar 路径(可随机寻址, 毫秒级)承担。
        #   文件名形如 <域>_<路径(段内 _)>_<tag>.tar.gz —— 归一化 suffix 后做尾部匹配。
        _ns="$(printf '%s' "${suffix}" | tr '/:' '__')"
        for t in "${d}"/*.tar.gz; do
            [ -f "${t}" ] || continue
            case "$(basename "${t}")" in
                *"_${_ns}.tar.gz") echo "${t}"; return 0 ;;
            esac
        done
    done
    return 1
}

# ---------------- Helm chart 离线副本助手(全仓库唯一实现) ----------------
# 规则(见 docs/scripts-development-spec.md §2.4): **每个 helm chart 都必须在
# deployments/cubestack-addon/<组件>/ 下有一份随 git 分发的离线副本**(.tgz 或解包源码目录),
# 且**安装一律用这份本地副本** —— 线上拉到的东西不直接装。缺了它, 私服/上游一抖动就装不上
# (曾有模块就是这样: 回退代码写好了, 却压根没有可回退的文件)。
# (离线 tar 类的大文件不入 git, 由内网同步机上传播; 本助手通过传入路径自然支持, 不另开分支。)
#
# 本助手把"本地副本就绪"这件事收敛到一处:
#   online : helm pull 到临时目录 → 取远端 digest, 与 <tgz>.digest 边车比对
#              未变 → 丢弃刚拉的文件, 继续用本地那份(**仓库保持干净**)
#              变了 → 覆盖本地副本 + 更新边车并**提示 commit**(会弄脏工作区, 但这是有意的:
#                      vendored 副本的刷新必须落到版本库里才有意义)
#              拉取失败 → **降级**回退本地副本(告警不中断)
#   offline: 完全不联网, 直接用本地副本
#   两种模式收尾都判一次"本地副本在不在"—— 不在就 err 并给出获取方法。
#
# 用法: helm_chart_ensure <组件名> <本地tgz路径> <版本> <online|offline> <ref> [repoURL] [digest_mode]
#         ref : oci://host/proj/chart  或  chart 名(需同时给 repoURL)
#         repoURL 非空 → helm pull <ref> --repo <repoURL> --version <版本>(经典 helm repo)
#         digest_mode: helm(默认)=比对 helm pull 输出的 Digest: 行; sha256=比对 tgz 文件 sha256
#                      (经典 HTTP Helm 仓库不输出 OCI Digest, 只能按文件 sha256 钉边车)
#       返回 0 = 本地副本就绪(调用方直接 helm install <本地tgz路径>); 1 = 缺失且无法获取
#       ⚠ 本函数进度消息一律走 stderr(与 ensure_registry_nginx 同理), 便于将来在 $(...) 中使用;
#         err() 只打印不退出, 由本函数 return 1 / 调用方 || exit 1 决定是否中断。
# 依赖: load_config 已执行; online 模式另需 helm。digest 边车缺失视为"未知"→ 刷新(安全默认,
#       与镜像 tar 的 <tar>.digest 同一约定)。
helm_chart_ensure() {
    local comp="$1" tgz="$2" version="$3" mode="$4" ref="$5" repo="${6:-}" digest_mode="${7:-helm}"
    local dgfile="${tgz}.digest" tmpd="" pulled="" rdig="" ldig="" out="" args=() _coll=""

    case "${mode}" in
        online|offline) ;;
        *) err "helm_chart_ensure: 模式仅支持 online|offline(当前=${mode})"; return 1 ;;
    esac
    case "${digest_mode}" in
        helm|sha256) ;;
        *) err "helm_chart_ensure: digest_mode 仅支持 helm|sha256(当前=${digest_mode})"; return 1 ;;
    esac

    if [ "${mode}" = "online" ]; then
        # 只在真的要落盘时建目录: offline 模式下拼错的显式路径不应凭空多出一个空目录。
        mkdir -p "$(dirname "${tgz}")"
        if ! command -v helm >/dev/null 2>&1; then
            warn "  未找到 helm, 跳过在线校验(改用本地离线副本: $(basename "${tgz}"))" >&2
        else
            tmpd="$(mktemp -d)"
            if [ -n "${repo}" ]; then
                args=( "${ref}" --repo "${repo}" --version "${version}" --destination "${tmpd}" )
            else
                args=( "${ref}" --version "${version}" --destination "${tmpd}" )
            fi
            if out="$(helm pull "${args[@]}" 2>&1)"; then
                pulled="$(ls -1t "${tmpd}"/*.tgz 2>/dev/null | head -1 || true)"
                case "${digest_mode}" in
                    helm)
                        # helm 各版本把 "Digest:" 写 stdout 还是 stderr 不一致 → 上面已合并捕获
                        rdig="$(printf '%s\n' "${out}" | sed -n 's/^Digest:[[:space:]]*//p' | head -1)"
                        ;;
                    sha256)
                        # 经典 HTTP Helm 仓库不打印 OCI Digest; 边车按 tgz 文件 sha256 钉。
                        if [ -n "${pulled}" ] && command -v sha256sum >/dev/null 2>&1; then
                            rdig="sha256:$(sha256sum "${pulled}" | awk '{print $1}')"
                        else
                            rdig=""
                        fi
                        ;;
                esac
                [ -f "${dgfile}" ] && ldig="$(cat "${dgfile}" 2>/dev/null || true)"
                # 边车兼容裸 hex(旧手工写入)与 sha256:<hex>(工具写入)两种形态。
                case "${ldig}" in
                    ''|sha256:*) : ;;
                    *) ldig="sha256:${ldig}" ;;
                esac
                if [ -n "${pulled}" ] && [ -n "${rdig}" ] && [ -n "${ldig}" ] && [ "${rdig}" = "${ldig}" ]; then
                    ok "  ${comp} chart 远端 digest 未变, 继续用本地离线副本(仓库保持干净)" >&2
                elif [ -n "${pulled}" ]; then
                    mv -f "${pulled}" "${tgz}"
                    # 覆盖原因必须如实区分: "远端确实变了" 与 "没法比对所以按变了处理" 是两回事,
                    # 后者会误伤(把本地那份未经证实的覆盖掉), 混为一谈会让人查不出真相。
                    if [ -z "${rdig}" ]; then
                        warn "  ${comp} chart 未取到远端 digest(无法比对, 按已变更处理) → 已用刚拉取的覆盖 $(basename "${tgz}")" >&2
                    elif [ -z "${ldig}" ]; then
                        warn "  ${comp} chart 本地无边车 $(basename "${dgfile}")(无法比对, 按已变更处理) → 已覆盖 $(basename "${tgz}")" >&2
                    else
                        warn "  ${comp} chart 远端有更新 → 已覆盖离线副本 $(basename "${tgz}")" >&2
                    fi
                    [ -n "${rdig}" ] && printf '%s' "${rdig}" > "${dgfile}"
                    case "${tgz}" in
                        */deployments/offline-files/*)
                            warn "    ⚠ 已更新离线包本地副本(该 tgz 不入 git); 部署包请由外部打包流程重新物化" >&2 ;;
                        *)
                            warn "    ⚠ 该文件是仓库内的 vendored 副本, 请 git add/commit 固化; 不提交则下次部署又回到旧版本" >&2 ;;
                    esac
                fi
            else
                printf '%s\n' "${out}" | tail -3 | sed 's/^/    /' >&2
                warn "  ${comp} chart 远端拉取失败, **回退使用本地离线副本** $(basename "${tgz}")" >&2
            fi
            rm -rf "${tmpd}"; unset out
        fi
    fi

    if [ ! -f "${tgz}" ]; then
        err "  ${comp} 离线 chart 缺失: ${tgz}"
        case "${tgz}" in
            */offline-files/*)
                err "    该 chart 应由外部打包流程随版本树提供; 请检查版本树是否完整或重新物化" ;;
        esac
        err "    获取(在线/手工): helm pull ${ref}${repo:+ --repo ${repo}} --version ${version} -d $(dirname "${tgz}")"
        if [ "${digest_mode}" = "sha256" ]; then
            err "          并把 tgz 文件的 sha256 写入 $(basename "${tgz}").digest(sha256:<hex>); tgz 不入 git"
        else
            err "          并把 helm 输出的 Digest: 写入 $(basename "${tgz}").digest(不要用 sha256sum); tgz 不入 git"
        fi
        return 1
    fi
    return 0
}

# ---------------- operator 镜像 tag 决策(helm 用) ----------------
# 原则(2026-10-22 用户口径): 默认**完全跟随 chart 自带版本**;
#   installer 只保留一个显式逃生口, 且**只覆盖 operator 自身的镜像 tag**。
#   - 显式 CUBESTACK_OPERATOR_IMAGE_TAG_OVERRIDE 非空 → 用它;
#   - release 模式由模块传入 release.env / release.yaml 的 tag → 用它
#     (release chart 的 appVersion=latest, 不传就渲染出 :latest, issue #190);
#   - 两者都为空 → 输出空 → helm 用 chart 自带(appVersion / values.image.tag)。
# 用法: operator_image_tag_for_helm <override> [release-default]
operator_image_tag_for_helm() {
    # ⚠ 必须恒返回 0: 调用方是 `x="$(operator_image_tag_for_helm ...)"` + set -e,
    #   空 override 时若返回 1 会让整个模块静默退出(2026-10-22 实机)。
    if [ -n "${1:-}" ]; then
        printf '%s\n' "$1"
    elif [ -n "${2:-}" ]; then
        printf '%s\n' "$2"
    fi
    return 0
}

# ---------------- CubeStack operator chart 定位(release 版本无关) ----------------
# 在目录中定位 operator chart, 不要求 installer 预先写死版本:
#   文件名可以是带版本号的 <name>-<ver>.tgz, 也可以是 release 树里的无版本号
#   <name>.tgz —— 后者是常态: tree.tsv 不重命名制品, 版本只在 Chart.yaml(issue #183)。
#   ① <name>-<desired>.tgz 存在 → 用它(desired 可空)
#   ② release 模式(<release> 非空)或指定了 desired: 优先 <name>-<release>.tgz /
#      <name>-<desired>.tgz; 否则扫描候选文件, 读取 Chart.yaml 顶层 version, 匹配
#      <release> 或 <desired>; 唯一命中即用
#   ③ 目录中只有一个候选 → 用它(版本以 chart 自身为准)
#   ④ 否则返回 1(调用方列出候选并报错)
# 输出(stdout): "<tgz路径>\t<chart版本>"
# 说明: 只读 tar, 不联网; 供 installer 模块与打包工具共用。
operator_chart_version() {
    local _tgz="$1" _y
    # 子 chart 也可能带 Chart.yaml; 取层级最浅的那份(= 父 chart 根清单)。
    _y="$(tar -tzf "${_tgz}" 2>/dev/null \
          | command grep -E '/Chart.yaml$' \
          | awk -F/ '{print NF "\t" $0}' | sort -n -k1,1 | head -1 | cut -f2- || true)"
    [ -n "${_y}" ] || return 0
    # 只认根级 version(顶层无缩进), 去掉 YAML 引号。
    tar -xOf "${_tgz}" "${_y}" 2>/dev/null \
        | awk '/^version:[[:space:]]*/{print $2; exit}' | tr -d "\"'"
}

resolve_operator_chart_tgz() {   # <dir> <chart-name> [desired-version] [release-version]
    local _dir="$1" _name="$2" _desired="${3:-}" _release="${4:-}"
    local _files=() _versioned=() _f _v _hit="" _ver="" _ng=0
    [ -d "${_dir}" ] || return 1
    shopt -q nullglob && _ng=1
    shopt -s nullglob
    _versioned=("${_dir}/${_name}-"*.tgz)
    _files=("${_versioned[@]}")
    if [ -f "${_dir}/${_name}.tgz" ]; then
        _files+=("${_dir}/${_name}.tgz")
    fi
    [ "${_ng}" = "1" ] || shopt -u nullglob
    [ "${#_files[@]}" -gt 0 ] || return 1

    # release 模式优先按发布版本定位(即使默认的 desired=1.0.0-latest 仍在, 也不能抢跑)
    if [ -n "${_release}" ] && [ -f "${_dir}/${_name}-${_release}.tgz" ]; then
        _hit="${_dir}/${_name}-${_release}.tgz"
    elif [ -n "${_desired}" ] && [ -f "${_dir}/${_name}-${_desired}.tgz" ]; then
        _hit="${_dir}/${_name}-${_desired}.tgz"
    elif [ -n "${_release}" ] || [ -n "${_desired}" ]; then
        # 无版本号文件名无法从名字判断版本, 只能读 Chart.yaml。
        # 每个比较都要求对应参数非空, 否则空 release/desired 会匹配空版本。
        for _f in "${_files[@]}"; do
            _v="$(operator_chart_version "${_f}")"
            if { [ -n "${_release}" ] && [ "${_v}" = "${_release}" ]; } \
               || { [ -n "${_desired}" ] && [ "${_v}" = "${_desired}" ]; }; then
                _hit="${_f}"; break
            fi
        done
    fi
    # 兜底只在非 release 模式生效: release 树必须按 release.env 的版本命中,
    # 不能把唯一一份版本不符的 chart 猜着装上(那是 verifier 应拦下的错误)。
    if [ -z "${_hit}" ] && [ -z "${_release}" ] && [ "${#_files[@]}" -eq 1 ]; then
        _hit="${_files[0]}"
    fi
    # 兼容"带版本号 chart + 无版本号残留"的 dev/过渡树: 取唯一的带版本号 chart。
    if [ -z "${_hit}" ] && [ -z "${_release}" ] && [ "${#_versioned[@]}" -eq 1 ] \
       && [ "${#_files[@]}" -gt 1 ]; then
        _hit="${_versioned[0]}"
    fi
    [ -n "${_hit}" ] || return 1

    _ver="$(operator_chart_version "${_hit}")"
    if [ -z "${_ver}" ]; then
        # 只有带版本号的文件名才能反推版本; <name>.tgz 反推出来是 chart 名, 不是版本。
        case "$(basename "${_hit}")" in
            "${_name}-"*.tgz)
                _ver="$(basename "${_hit}")"
                _ver="${_ver#${_name}-}"
                _ver="${_ver%.tgz}" ;;
        esac
    fi
    printf '%s\t%s\n' "${_hit}" "${_ver}"
}

# release 树的 charts/ 只允许当前版本 operator chart: 增量刷新/--resume staging 会
# 留下旧版本 tgz, 不清掉会被一并上传并写进 SHA256SUMS. extras 每行输出一个多余文件名.
operator_chart_dir_extras() {   # <charts-dir> <chart-name> <keep-tgz-basename>
    local _dir="$1" _name="$2" _keep="$3" _f _b _ng=0
    [ -d "${_dir}" ] || return 0
    shopt -q nullglob && _ng=1
    shopt -s nullglob
    local -a _files=("${_dir}/${_name}-"*.tgz "${_dir}/${_name}-"*.tgz.digest)
    if [ -f "${_dir}/${_name}.tgz" ]; then
        _files+=("${_dir}/${_name}.tgz")
    fi
    if [ -f "${_dir}/${_name}.tgz.digest" ]; then
        _files+=("${_dir}/${_name}.tgz.digest")
    fi
    [ "${_ng}" = "1" ] || shopt -u nullglob
    for _f in "${_files[@]}"; do
        _b="${_f##*/}"
        case "${_b}" in "${_keep}"|"${_keep}.digest") continue ;; esac
        printf '%s\n' "${_b}"
    done
}

prune_operator_chart_dir() {   # <charts-dir> <chart-name> <keep-tgz-basename>; 输出删除个数
    local _dir="$1" _b _n=0
    # 只清理 staging 内真实目录, 避免符号链接把删除带到别处.
    if [ -L "${_dir}" ]; then
        printf '拒绝清理符号链接 charts 目录: %s\n' "${_dir}" >&2
        return 1
    fi
    while IFS= read -r _b; do
        [ -n "${_b}" ] || continue
        rm -f "${_dir}/${_b}" || { printf '删除旧 chart 失败: %s\n' "${_dir}/${_b}" >&2; return 1; }
        _n=$((_n + 1))
    done < <(operator_chart_dir_extras "$@")
    printf '%s' "${_n}"
}

# ---------------- 共享 nginx 校验镜像助手(verify 模块测试后端共用) ----------------
# verify_metallb / verify_ceph 等的测试后端
# 统一用 **nginx**(测试 HTTP 后端, 静态页/JSON mock 皆可), 曾用 busybox httpd(依赖节点
# containerd 预加载, 漏预加载即 Pending)。统一收敛到本助手:
# 幂等确保 nginx 已推送进集群内置 registry, echo 出 **K8s 可见镜像 ref**(调用方在 $(...) 捕获,
# 故本函数进度消息一律走 stderr, 与 find_offline_tar 的 warn >&2 同理), pod 直接走集群 registry
# 拉取(离线可用, 不依赖节点状态)。
# 来源: ① 本地 docker daemon → ② 离线 tar(deployments/offline-files/nginx/nginx.tar 优先,
#       也兼容 LOCAL_REPO_DIR/images) → ③ 在线(仅 VERIFY_IMAGE_ONLINE=true, 离线部署默认禁止)。
# 用法: TEST_IMAGE="$(ensure_registry_nginx)" || exit 1   # 默认 tag=latest; 可 ensure_registry_nginx <tag>
# 依赖: load_config 已执行(REGISTRY_* / LOCAL_REPO_DIR / OFFLINE_FILES_DIR / REPO_ROOT); 推送需 skopeo。
ensure_registry_nginx() {
    local tag="${1:-latest}"
    # 推送走 IP 直连(REGISTRY_DIRECT: metallb→VIP:PORT / nodeport→master:REGISTRY_NODEPORT, 无 DNS 依赖);
    # 返回的 ref 用 REGISTRY_DOMAIN(K8s 节点可解析)
    local pr="${REGISTRY_DIRECT}/verify"
    local ref="${REGISTRY_DOMAIN:-${REGISTRY_IP}}:${REGISTRY_PORT}/verify/nginx:${tag}"
    # reg_has_tag 的 curl 兜底(无 skopeo 时)依赖 REGISTRY_BASE, 先确保已派生(set -u 下未赋值即报错)
    REGISTRY_BASE="${REGISTRY_BASE:-${REGISTRY_DOMAIN:-${REGISTRY_IP}}:${REGISTRY_PORT}}"
    # 幂等: registry 已有直接返回(无需 skopeo)
    reg_has_tag "${pr}" "nginx" "${tag}" && { echo "${ref}"; return 0; }
    skopeo_require "verify"
    local src="" _tmp="" _t
    # 离线 tar 搜索目录: release 模式**只用发布树** —— 绝不回落到 dev/latest offline-files,
    # 否则 2.0 验证可能拿到 latest 的 nginx(违反"release 与 latest 互不影响")。
    local -a _nginx_dirs=()
    if [ -n "${CUBESTACK_RELEASE:-}" ]; then
        _nginx_dirs=("${OFFLINE_FILES_ROOT}/nginx" "${LOCAL_REPO_DIR}/images")
    else
        _nginx_dirs=("${REPO_ROOT}/deployments/offline-files/nginx" \
                     "${OFFLINE_FILES_ROOT:-${REPO_ROOT}/deployments/offline-files}/nginx" \
                     "${LOCAL_REPO_DIR}/images")
    fi
    # ① 本地 docker daemon(仅 dev 模式快路径; release 模式必须走发布树, 避免掩盖缺失的离线件)
    if [ -z "${CUBESTACK_RELEASE:-}" ]; then
        src="$(sudo docker images --format '{{.Repository}}:{{.Tag}}' 2>/dev/null | grep -E '(/|^)nginx:(latest|[0-9.]+)$' | head -1 || true)"
        if [ -n "${src}" ]; then
            echo "  [nginx] 从本地 docker 推送: ${src}" >&2
            _tmp="$(mktemp)"
            if sudo docker save "${src}" -o "${_tmp}" >/dev/null 2>&1 \
               && push_image_skopeo "docker-archive:${_tmp}" "docker://${pr}/nginx:${tag}" >/dev/null 2>&1; then
                rm -f "${_tmp}"; echo "${ref}"; return 0
            fi
            rm -f "${_tmp}"; echo "  [nginx] 本地 docker 推送失败, 尝试离线 tar..." >&2
        fi
    fi
    # ② 离线 tar: suffix 用 "nginx:latest"(无前导 /——find_offline_tar 的前导 / 约定只匹配带
    # registry 前缀的全格式, 库镜像短格式如 "nginx:latest" 会漏; glob nginx*.tar 已限定候选)。
    # find_offline_tar 是 endswith 语义, 版本化 tag(nginx:1.31.4)不命中, 下方按内容兜底。
    _t="$(find_offline_tar "nginx:latest" "nginx*.tar" "${_nginx_dirs[@]}")" || _t=""
    if [ -z "${_t}" ]; then
        # 兜底: 版本化 tag(如 nginx:1.31.4)按内容匹配(含 "nginx:" 即接受)
        for _d in "${_nginx_dirs[@]}"; do
            [ -d "${_d}" ] || continue
            for _f in "${_d}"/nginx*.tar; do
                [ -f "${_f}" ] || continue
                case "$(tar_first_image_tag "${_f}")" in
                    *"nginx:"*) _t="${_f}"; break 2 ;;
                esac
            done
        done
    fi
    if [ -n "${_t}" ]; then
        echo "  [nginx] 从离线 tar 推送: $(basename "${_t}")" >&2
        if push_image_skopeo "docker-archive:${_t}" "docker://${pr}/nginx:${tag}" >/dev/null 2>&1; then
            echo "${ref}"; return 0
        fi
        echo "  [nginx] 离线 tar 推送失败" >&2
    fi
    # ③ 在线(仅显式允许; 离线部署默认禁止, 给明确指引)
    if [ "${VERIFY_IMAGE_ONLINE:-false}" = "true" ]; then
        echo "  [nginx] 在线拉取并推送(VERIFY_IMAGE_ONLINE=true)..." >&2
        if push_image_skopeo "docker://docker.io/library/nginx:latest" "docker://${pr}/nginx:${tag}" >/dev/null 2>&1; then
            echo "${ref}"; return 0
        fi
        echo "  [nginx] 在线拉取失败" >&2
    fi
    err "集群 registry 无 nginx(${ref}), 测试后端无法拉起。请任选其一:"
    err "  ① 准备离线 nginx 镜像 tar 放到 ${REPO_ROOT}/deployments/offline-files/nginx/nginx.tar(联网机: sudo docker pull nginx:latest && sudo docker save nginx:latest -o .../nginx.tar, 拷到部署机);"
    err "     release 模式请放到 ${OFFLINE_FILES_ROOT:-${REPO_ROOT}/deployments/offline-files}/nginx/nginx.tar;"
    err "  ② 部署机本地 docker 有 nginx:latest(sudo docker pull nginx:latest);"
    err "  ③ 允许在线拉取: VERIFY_IMAGE_ONLINE=true 重跑"
    return 1
}

# 仓库当前 kubespray 树版本(带 v 前缀; 取不到输出空) —— 供 KUBESPRAY_VERSION 默认值机械派生
# (不写死版本号: 换树后自动跟随; 见 docs/kubespray-versioning/design.md §4.1)
kubespray_tree_version() {
    local galaxy="${REPO_ROOT}/deployments/kubespray/kubespray/galaxy.yml"
    [ -f "${galaxy}" ] || return 0
    awk '/^version:/{print "v"$2; exit}' "${galaxy}"
}

# 默认部署版本 = **最新版本** = max(仓库树版本, **有入库档案**的版本目录)
#   · 只认"有入库档案"的版本: 档案是版本面变量的接管凭证; 没有档案 ⇒ 钉子仍按 cluster.conf,
#     拿别的版本的资产配本版本的钉子 = 静默错配(设计 §3.2 要防的正是这个)
#     ⇒ 本地临时版本(有 LOCAL_ONLY / 无档案)不进默认, 必须显式 --profile / KUBESPRAY_VERSION
#   · 用户口径(2026-09-30): 不指定 --profile 时默认部署最新版本; 原部署模式(默认全量、参数语义)不变
kubespray_latest_version() {
    local prof_dir="${REPO_ROOT}/deployments/config/profiles"
    {
        kubespray_tree_version
        if [ -d "${prof_dir}" ]; then
            local f
            for f in "${prof_dir}"/*.profile; do
                [ -f "${f}" ] || continue
                sed -nE 's/^[[:space:]]*KUBESPRAY_VERSION=([^[:space:]#]+).*/\1/p' "${f}" | head -1
            done
        fi
    } | sed '/^$/d' | sort -V | tail -1
}

# ---------------- Ceph 配置归一化(2026-11-20 单一开关 CEPH_MODE) ----------------
# Ceph 只保留 CEPH_MODE=none|external|internal 一个启停开关:
#   · none     = 不安装 Ceph 集群/CSI, registry 走 local-path;
#   · external = 只安装 Rook operator/ceph-csi, 接入外部已有 Ceph;
#   · internal = 集群内 Rook-Ceph + CSI。
# 所有值大小写不敏感(NOne/None/NONE 等价), 布尔值统一归一化为 true/false。
# 旧变量 CEPH_ENABLED/CEPH_CSI_ENABLED 仍被识别一次(自动映射 + 弃用告警), 随后 unset。
ceph_norm_lower() { printf '%s' "${1:-}" | tr -d '[:space:]' | tr '[:upper:]' '[:lower:]'; }

# 布尔归一化: 1/true/yes/y/on → true; 0/false/no/n/off/空 → false。
# 未知值返回 false(调用方 ceph_normalize_ceph_vars 会告警)。
ceph_norm_bool() {
    case "$(ceph_norm_lower "${1:-}")" in
        1|true|yes|y|on)     printf 'true' ;;
        0|false|no|n|off|'') printf 'false' ;;
        *)                   printf 'false' ;;
    esac
}

# ceph_resolve_mode <mode> <legacy_enabled> <legacy_csi> <mode_was_set>
# stdout: none|external|internal。mode 非法 → 返回 1。
# mode_was_set=1 时 CEPH_MODE 权威; 否则按旧开关组合映射(兼容旧 cluster.conf):
#   (true,true)→internal; (false,true)→external; (true,false)→internal; 其余→none。
ceph_resolve_mode() {
    local mode legacy_e legacy_c was_set
    mode="$(ceph_norm_lower "${1:-}")"
    legacy_e="$(ceph_norm_bool "${2:-false}")"
    legacy_c="$(ceph_norm_bool "${3:-false}")"
    was_set="${4:-0}"
    if [ "${was_set}" = "1" ]; then
        case "${mode}" in
            none|external|internal) printf '%s' "${mode}"; return 0 ;;
            *) return 1 ;;
        esac
    fi
    if [ "${legacy_e}" = "true" ] && [ "${legacy_c}" = "true" ]; then
        printf 'internal'
    elif [ "${legacy_c}" = "true" ]; then
        printf 'external'
    elif [ "${legacy_e}" = "true" ]; then
        printf 'internal'
    else
        printf 'none'
    fi
}

# 就地归一化所有 Ceph 布尔/枚举变量(当前 shell + export)。
ceph_normalize_ceph_vars() {
    local _v _val _norm _low
    for _v in CEPH_FALLBACK_TO_LOCALPATH CEPHFS_ENABLED CEPH_RGW_ENABLED \
              CEPH_DASHBOARD_ENABLED CEPH_HOST_NETWORK CEPH_ENABLE_MASTER_SCHEDULE \
              CEPH_CLEAN_STALE_LOCAL_PATH CEPH_EXTERNAL_EXPOSE CEPHFS_MOUNT_ENABLED \
              CEPHFS_MOUNT_READ_ONLY CEPH_EXTERNAL_PROVISION_SMOKE CEPH_PRE_CLEANUP_EXISTING \
              CEPH_CLEANUP_ALLOW_EXTERNAL CEPHFS_MDS_ACTIVE_STANDBY; do
        eval "_val=\"\${${_v}:-}\""
        [ -n "${_val}" ] || continue
        _low="$(ceph_norm_lower "${_val}")"
        case "${_low}" in
            true|false|1|0|yes|no|y|n|on|off) : ;;
            *) warn "${_v}='${_val}' 不是布尔值(按 false 处理; 可用 true/false/1/0/yes/no/on/off)" ;;
        esac
        _norm="$(ceph_norm_bool "${_val}")"
        printf -v "${_v}" '%s' "${_norm}"
        export "${_v}"
    done
    for _v in CEPH_TOPOLOGY CEPH_DATA_DISK_POLICY CEPH_EXPOSE_MODE \
              CEPH_EXTERNAL_EXPOSE_MODE CEPH_RGW_EXPOSE_MODE CEPH_POOL_FAILURE_DOMAIN; do
        eval "_val=\"\${${_v}:-}\""
        [ -n "${_val}" ] || continue
        _norm="$(ceph_norm_lower "${_val}")"
        printf -v "${_v}" '%s' "${_norm}"
        export "${_v}"
    done
}

# ---------------- Ceph 拓扑与有效参数(2026-11-20 单/多节点解耦) ----------------
# ceph_topology_resolve <desired> <node_count> <min_nodes>
#   stdout: single|multi|ineligible；原因写 stderr。返回 0=可部署, 1=不满足。
#   auto: 1 台→single, >=min_nodes 台→multi, 0/2 台→ineligible(2 台需显式 CEPH_NODES 选 1 台或调整 min)。
ceph_topology_resolve() {
    local desired count min
    desired="$(ceph_norm_lower "${1:-auto}")"
    count="${2:-0}"; min="${3:-3}"
    case "${count}" in ''|*[!0-9]*) count=0 ;; esac
    case "${min}" in ''|*[!0-9]*) min=3 ;; esac
    case "${desired}" in
        single)
            if [ "${count}" -eq 1 ]; then printf 'single'; return 0; fi
            printf '单节点拓扑(CEPH_TOPOLOGY=single)要求存储节点恰好 1 台(当前 %s 台)\n' "${count}" >&2
            printf 'ineligible'; return 1 ;;
        multi)
            if [ "${count}" -ge "${min}" ]; then printf 'multi'; return 0; fi
            printf '多节点拓扑要求存储节点 >= %s 台(当前 %s 台)\n' "${min}" "${count}" >&2
            printf 'ineligible'; return 1 ;;
        auto)
            if [ "${count}" -eq 1 ]; then printf 'single'; return 0; fi
            if [ "${count}" -ge "${min}" ]; then printf 'multi'; return 0; fi
            printf '存储节点 %s 台不满足 Ceph 拓扑: 1 台=单节点, >=%s 台=多节点(2 台请用 CEPH_NODES 指定 1 台或调整 CEPH_MIN_NODES)\n' \
                "${count}" "${min}" >&2
            printf 'ineligible'; return 1 ;;
        *)
            printf 'CEPH_TOPOLOGY 非法: %s(只允许 auto|single|multi)\n' "${desired}" >&2
            printf 'ineligible'; return 1 ;;
    esac
}

# 严格正整数校验(失败返回 1)
ceph_require_pos_int() {  # <value> <name>
    case "${1:-}" in ''|*[!0-9]*) err "${2} 必须是正整数: '${1:-}'"; return 1 ;; esac
    [ "${1}" -ge 1 ] || { err "${2} 必须 >=1(当前 ${1})"; return 1; }
}

# ceph_apply_effective_spec <single|multi>
# 依据拓扑与用户显式覆盖(CEPH_EXPLICIT_*)设置 CEPH_EFF_*:
#   single: mon=1, mgr=1, size=1, min_size=1, failureDomain=osd,
#           MDS active=1/standby=false, RGW=1
#   multi : 沿用 CEPH_MON_COUNT/CEPH_MGR_COUNT/CEPH_POOL_REPLICAS/CEPH_POOL_MIN_SIZE 等
# requireSafeReplicaSize: size>=3 → true(与多节点现状一致); size<3 → false(Rook 拒绝不安全副本)。
ceph_apply_effective_spec() {
    local topo
    topo="$(ceph_norm_lower "${1:-multi}")"
    case "${topo}" in
        single|multi) : ;;
        *) err "ceph_apply_effective_spec: 拓扑非法 '${topo}'(只允许 single|multi)"; return 1 ;;
    esac
    CEPH_TOPOLOGY_EFFECTIVE="${topo}"
    if [ "${topo}" = "single" ]; then
        CEPH_EFF_MON_COUNT=1
        if [ "${CEPH_EXPLICIT_MGR:-0}" = "1" ]; then CEPH_EFF_MGR_COUNT="${CEPH_MGR_COUNT}"; else CEPH_EFF_MGR_COUNT=1; fi
        if [ "${CEPH_EXPLICIT_REPLICAS:-0}" = "1" ]; then CEPH_EFF_POOL_REPLICAS="${CEPH_POOL_REPLICAS}"; else CEPH_EFF_POOL_REPLICAS=1; fi
        if [ "${CEPH_EXPLICIT_MIN_SIZE:-0}" = "1" ]; then CEPH_EFF_POOL_MIN_SIZE="${CEPH_POOL_MIN_SIZE}"; else CEPH_EFF_POOL_MIN_SIZE=1; fi
        if [ "${CEPH_EXPLICIT_FAILURE_DOMAIN:-0}" = "1" ] && [ -n "${CEPH_POOL_FAILURE_DOMAIN:-}" ]; then
            CEPH_EFF_FAILURE_DOMAIN="${CEPH_POOL_FAILURE_DOMAIN}"
        else
            CEPH_EFF_FAILURE_DOMAIN=osd
        fi
        if [ "${CEPH_EXPLICIT_MDS:-0}" = "1" ]; then CEPH_EFF_MDS_ACTIVE_COUNT="${CEPHFS_MDS_ACTIVE_COUNT}"; else CEPH_EFF_MDS_ACTIVE_COUNT=1; fi
        if [ "${CEPH_EXPLICIT_MDS_STANDBY:-0}" = "1" ]; then CEPH_EFF_MDS_ACTIVE_STANDBY="${CEPHFS_MDS_ACTIVE_STANDBY}"; else CEPH_EFF_MDS_ACTIVE_STANDBY=false; fi
        if [ "${CEPH_EXPLICIT_RGW:-0}" = "1" ]; then CEPH_EFF_RGW_INSTANCES="${CEPH_RGW_INSTANCES}"; else CEPH_EFF_RGW_INSTANCES=1; fi
    else
        CEPH_EFF_MON_COUNT="${CEPH_MON_COUNT:-3}"
        CEPH_EFF_MGR_COUNT="${CEPH_MGR_COUNT:-2}"
        CEPH_EFF_POOL_REPLICAS="${CEPH_POOL_REPLICAS:-3}"
        CEPH_EFF_POOL_MIN_SIZE="${CEPH_POOL_MIN_SIZE:-2}"
        CEPH_EFF_FAILURE_DOMAIN="${CEPH_POOL_FAILURE_DOMAIN:-host}"
        if [ "${CEPH_EXPLICIT_MDS:-0}" = "1" ]; then CEPH_EFF_MDS_ACTIVE_COUNT="${CEPHFS_MDS_ACTIVE_COUNT}"; else CEPH_EFF_MDS_ACTIVE_COUNT=2; fi
        if [ "${CEPH_EXPLICIT_MDS_STANDBY:-0}" = "1" ]; then CEPH_EFF_MDS_ACTIVE_STANDBY="${CEPHFS_MDS_ACTIVE_STANDBY}"; else CEPH_EFF_MDS_ACTIVE_STANDBY=true; fi
        if [ "${CEPH_EXPLICIT_RGW:-0}" = "1" ]; then CEPH_EFF_RGW_INSTANCES="${CEPH_RGW_INSTANCES}"; else CEPH_EFF_RGW_INSTANCES=2; fi
    fi
    ceph_require_pos_int "${CEPH_EFF_MON_COUNT}" CEPH_MON_COUNT || return 1
    ceph_require_pos_int "${CEPH_EFF_MGR_COUNT}" CEPH_MGR_COUNT || return 1
    ceph_require_pos_int "${CEPH_EFF_POOL_REPLICAS}" CEPH_POOL_REPLICAS || return 1
    ceph_require_pos_int "${CEPH_EFF_POOL_MIN_SIZE}" CEPH_POOL_MIN_SIZE || return 1
    ceph_require_pos_int "${CEPH_EFF_MDS_ACTIVE_COUNT}" CEPHFS_MDS_ACTIVE_COUNT || return 1
    ceph_require_pos_int "${CEPH_EFF_RGW_INSTANCES}" CEPH_RGW_INSTANCES || return 1
    [ "${CEPH_EFF_POOL_MIN_SIZE}" -le "${CEPH_EFF_POOL_REPLICAS}" ] || {
        err "CEPH_POOL_MIN_SIZE(${CEPH_EFF_POOL_MIN_SIZE}) 不能大于 CEPH_POOL_REPLICAS(${CEPH_EFF_POOL_REPLICAS})"
        return 1
    }
    case "${CEPH_EFF_FAILURE_DOMAIN}" in
        host|osd) : ;;
        *) err "CEPH_POOL_FAILURE_DOMAIN 非法: '${CEPH_EFF_FAILURE_DOMAIN}'(只允许 host|osd)"; return 1 ;;
    esac
    if [ "${CEPH_EFF_POOL_REPLICAS}" -ge 3 ]; then
        CEPH_EFF_REQUIRE_SAFE_REPLICA_SIZE=true
    else
        CEPH_EFF_REQUIRE_SAFE_REPLICA_SIZE=false
    fi
    export CEPH_TOPOLOGY_EFFECTIVE CEPH_EFF_MON_COUNT CEPH_EFF_MGR_COUNT \
           CEPH_EFF_POOL_REPLICAS CEPH_EFF_POOL_MIN_SIZE CEPH_EFF_FAILURE_DOMAIN \
           CEPH_EFF_REQUIRE_SAFE_REPLICA_SIZE CEPH_EFF_MDS_ACTIVE_COUNT \
           CEPH_EFF_MDS_ACTIVE_STANDBY CEPH_EFF_RGW_INSTANCES
}

# ceph_auto_pool_profile <single|multi> <capacity>
#   在用户**未显式设置**副本参数时, 按实际可用资源自动选择"最佳"池副本:
#     single: capacity = 可用 OSD 盘数 → size=min(3, capacity), min_size=max(1,size-1), fd=osd
#     multi : capacity = 有盘存储主机数 → size=min(3, capacity), min_size=max(1,size-1), fd=host
#   显式 CEPH_EXPLICIT_REPLICAS/MIN_SIZE/FAILURE_DOMAIN 优先, 本函数只补未设置项。
#   例: 单节点 3 盘自动 3/2(osd), 2 盘自动 2/1(osd), 1 盘自动 1/1;
#       3 节点自动 3/2(host)。返回 1 = capacity 非法或 min_size > replicas。
ceph_auto_pool_profile() {
    local topo cap size eff min fd
    topo="$(ceph_norm_lower "${1:-}")"
    cap="${2:-0}"
    case "${topo}" in single|multi) : ;; *) return 1 ;; esac
    case "${cap}" in ''|*[!0-9]*) return 1 ;; esac
    [ "${cap}" -ge 1 ] || return 1
    if [ "${topo}" = "single" ]; then fd="osd"; else fd="host"; fi
    size=$(( cap < 3 ? cap : 3 ))
    eff="${size}"
    if [ "${CEPH_EXPLICIT_REPLICAS:-0}" = "1" ]; then
        eff="${CEPH_EFF_POOL_REPLICAS:-${CEPH_POOL_REPLICAS:-${size}}}"
        CEPH_EFF_POOL_REPLICAS="${eff}"
    else
        CEPH_EFF_POOL_REPLICAS="${size}"
    fi
    min=$(( eff > 1 ? eff - 1 : 1 ))
    if [ "${CEPH_EXPLICIT_MIN_SIZE:-0}" = "1" ]; then
        CEPH_EFF_POOL_MIN_SIZE="${CEPH_EFF_POOL_MIN_SIZE:-${CEPH_POOL_MIN_SIZE:-${min}}}"
    else
        CEPH_EFF_POOL_MIN_SIZE="${min}"
    fi
    if [ "${CEPH_EXPLICIT_FAILURE_DOMAIN:-0}" = "1" ] && [ -n "${CEPH_POOL_FAILURE_DOMAIN:-}" ]; then
        CEPH_EFF_FAILURE_DOMAIN="${CEPH_EFF_FAILURE_DOMAIN:-${CEPH_POOL_FAILURE_DOMAIN}}"
    else
        CEPH_EFF_FAILURE_DOMAIN="${fd}"
    fi
    case "${CEPH_EFF_POOL_REPLICAS:-}" in ''|*[!0-9]*) return 1 ;; esac
    case "${CEPH_EFF_POOL_MIN_SIZE:-}" in ''|*[!0-9]*) return 1 ;; esac
    [ "${CEPH_EFF_POOL_MIN_SIZE}" -le "${CEPH_EFF_POOL_REPLICAS}" ] || return 1
    if [ "${CEPH_EFF_POOL_REPLICAS}" -ge 3 ]; then
        CEPH_EFF_REQUIRE_SAFE_REPLICA_SIZE=true
    else
        CEPH_EFF_REQUIRE_SAFE_REPLICA_SIZE=false
    fi
    export CEPH_EFF_POOL_REPLICAS CEPH_EFF_POOL_MIN_SIZE CEPH_EFF_FAILURE_DOMAIN \
           CEPH_EFF_REQUIRE_SAFE_REPLICA_SIZE
    return 0
}

# cert-manager 开关归一化: load_config 和版本树平台配置重载都必须调用, 确保
# auth 预检、基座 k8s_deploy、升级前置和 addons.yml 同步读到同一个 true/false。
normalize_cert_manager_enabled() {
    local _v="${CERT_MANAGER_ENABLED:-true}"
    _v="${_v//[[:space:]]/}"
    case "${_v,,}" in
        true|1|yes|on) CERT_MANAGER_ENABLED="true" ;;
        *)             CERT_MANAGER_ENABLED="false" ;;
    esac
    export CERT_MANAGER_ENABLED
}

# ---------------- 统一配置加载 ----------------
# 环境变量优先: 配置文件内使用 ${VAR:-default},已导出的环境变量不会被覆盖
load_config() {
    if [ -f "${CLUSTER_CONF}" ]; then
        # shellcheck disable=SC1090
        source "${CLUSTER_CONF}"
    else
        warn "未找到配置文件 ${CLUSTER_CONF},使用内置默认值"
        warn "建议: cp ${REPO_ROOT}/deployments/config/cluster.conf.example ${CLUSTER_CONF}"
    fi
    # ★ 捕获 Ceph 显式覆盖标志(**必须在 defaults 之前**): defaults 会给这些变量填默认值,
    #   之后无法区分"用户写了"还是"默认值"。单/多节点有效参数(CEPH_EFF_*)据此决定
    #   是尊重用户覆盖, 还是采用拓扑 profile(单节点 size=1 等)。
    #   幂等: 同一进程重复调用 load_config 时不再捕获(否则 defaults 值会被误判为显式覆盖)。
    #   ⚠ defaults **必须每次加载**(子进程会继承本 guard 变量; 把 source defaults 放进
    #     guard 里会让子进程跳过 defaults → BUSYBOX_TAG 等默认值丢失)。
    if [ -z "${CUBESTACK_CEPH_EXPLICIT_CAPTURED:-}" ]; then
        _ceph_pre_mon="${CEPH_MON_COUNT:-}"
        _ceph_pre_mgr="${CEPH_MGR_COUNT:-}"
        _ceph_pre_rep="${CEPH_POOL_REPLICAS:-}"
        _ceph_pre_min="${CEPH_POOL_MIN_SIZE:-}"
        _ceph_pre_fd="${CEPH_POOL_FAILURE_DOMAIN:-}"
        _ceph_pre_mds="${CEPHFS_MDS_ACTIVE_COUNT:-}"
        _ceph_pre_std="${CEPHFS_MDS_ACTIVE_STANDBY:-}"
        _ceph_pre_rgw="${CEPH_RGW_INSTANCES:-}"
    fi
    # 高级/默认值层(2026-10-15): **必须在 cluster.conf 之后**(见文件头 CLUSTER_DEFAULTS_CONF 注释
    # 的优先级: 环境变量 > cluster.conf > defaults)。全文件 ${VAR:-default} 自默认写法,
    # 只补未定义变量 ⇒ 用户在 cluster.conf 写的同名覆盖项天然生效。
    if [ -f "${CLUSTER_DEFAULTS_CONF}" ]; then
        # shellcheck disable=SC1090
        source "${CLUSTER_DEFAULTS_CONF}"
    else
        warn "未找到高级默认值层 ${CLUSTER_DEFAULTS_CONF}(部分高级变量将回退内置兜底; 该文件应随仓库分发)"
    fi
    if [ -z "${CUBESTACK_CEPH_EXPLICIT_CAPTURED:-}" ]; then
        [ -n "${_ceph_pre_mon:-}" ] && CEPH_EXPLICIT_MON=1 || CEPH_EXPLICIT_MON=0
        [ -n "${_ceph_pre_mgr:-}" ] && CEPH_EXPLICIT_MGR=1 || CEPH_EXPLICIT_MGR=0
        [ -n "${_ceph_pre_rep:-}" ] && CEPH_EXPLICIT_REPLICAS=1 || CEPH_EXPLICIT_REPLICAS=0
        [ -n "${_ceph_pre_min:-}" ] && CEPH_EXPLICIT_MIN_SIZE=1 || CEPH_EXPLICIT_MIN_SIZE=0
        [ -n "${_ceph_pre_fd:-}" ] && CEPH_EXPLICIT_FAILURE_DOMAIN=1 || CEPH_EXPLICIT_FAILURE_DOMAIN=0
        [ -n "${_ceph_pre_mds:-}" ] && CEPH_EXPLICIT_MDS=1 || CEPH_EXPLICIT_MDS=0
        [ -n "${_ceph_pre_std:-}" ] && CEPH_EXPLICIT_MDS_STANDBY=1 || CEPH_EXPLICIT_MDS_STANDBY=0
        [ -n "${_ceph_pre_rgw:-}" ] && CEPH_EXPLICIT_RGW=1 || CEPH_EXPLICIT_RGW=0
        export CEPH_EXPLICIT_MON CEPH_EXPLICIT_MGR CEPH_EXPLICIT_REPLICAS CEPH_EXPLICIT_MIN_SIZE \
               CEPH_EXPLICIT_FAILURE_DOMAIN CEPH_EXPLICIT_MDS CEPH_EXPLICIT_MDS_STANDBY CEPH_EXPLICIT_RGW
        CUBESTACK_CEPH_EXPLICIT_CAPTURED=1   # 仅当前 shell: 不 export(子进程需按自己的配置重新捕获)
    fi
    unset _ceph_pre_mon _ceph_pre_mgr _ceph_pre_rep _ceph_pre_min _ceph_pre_fd \
          _ceph_pre_mds _ceph_pre_std _ceph_pre_rgw
    # NVIDIA GPU Operator 默认安装(2026-11-30 用户口径): 显式 false 才跳过;
    # 存量 cluster.conf 未写该变量时也按 true 生效(cluster.conf 已先 source, false 优先)。
    # 取值口径与 module_default_on 一致(true/1/yes/on=启用, 其余=关闭), 防止
    # "调度按 1 启用、模块自检按 !=true 跳过"的分叉。
    _nv_eff="${NVIDIA_GPU_OPERATOR_ENABLED:-true}"
    _nv_eff="${_nv_eff//[[:space:]]/}"
    case "${_nv_eff,,}" in
        true|1|yes|on) NVIDIA_GPU_OPERATOR_ENABLED="true" ;;
        *)             NVIDIA_GPU_OPERATOR_ENABLED="false" ;;
    esac
    unset _nv_eff
    export NVIDIA_GPU_OPERATOR_ENABLED
    # NFD / T-Head PPU(含 exporter 子开关)默认生效化(CodeRabbit PR#222): 声明在
    # cluster.conf.example, 但 load_config 不读 example —— 存量 cluster.conf 未写这些
    # 变量时会回退内置语义(PPU 关/NFD 关), 与文档宣称的默认相反。此处把默认值写进
    # 环境(true 归一), 显式 false/0/no/off 的覆盖仍优先(cluster.conf 已先 source)。
    for _pair in "NFD_ENABLED:true" "T_HEAD_PPU_ENABLED:true" "T_HEAD_PPU_EXPORTER_ENABLED:true"; do
        _k="${_pair%%:*}"; _d="${_pair##*:}"
        _v="$(eval "printf '%s' \"\${${_k}:-${_d}}\"")"
        _v="${_v//[[:space:]]/}"
        case "${_v,,}" in
            true|1|yes|on) printf -v "${_k}" '%s' "true" ;;
            *)             printf -v "${_k}" '%s' "false" ;;
        esac
        export "${_k}"
    done
    unset _pair _k _d _v
    # VM 支持开关(2026-12-22 review 定案): 三个模块各管各的归一化开关 ——
    #   18_cnao.sh→CNAO_ENABLED, 19_nmstate.sh→NMSTATE_ENABLED, 20_vm_support.sh→VM_SUPPORT_ENABLED;
    #   VM_SUPPORT_ENABLED 是总开关, 同时是子开关的默认值来源: CNAO_ENABLED/NMSTATE_ENABLED
    #   未显式配置(空/未设)时跟随总开关, 显式 true/false 独立生效。
    #   CUBESTACK_VM_INHERITED_TOGGLES 记录"仍在跟随总开关"的子开关, 供 --enable 进程内
    #   把 VM_SUPPORT_ENABLED 写成 true 后同步(cubestack_vm_reapply_inherited_toggles)。
    #   ⚠ 重载(如 install-online.sh 先 load_config 再 exec deploy-cluster.sh):
    #     继承派生的子开关值只在本进程使用, **不导出**到子进程环境(export -n); 子进程
    #     load_config 从空值/配置/显式环境覆盖重新判定。显式子开关(包括与继承值相同的
    #     显式 false)始终导出保留, 不能靠"值相等"推断继承(会吞掉显式 override)。
    # 取值口径与 module_default_on 一致(true/1/yes/on=启用, 其余=关闭)。
    _vm_sup="${VM_SUPPORT_ENABLED:-false}"
    CUBESTACK_VM_INHERITED_TOGGLES=""
    for _vm_sub in CNAO_ENABLED NMSTATE_ENABLED; do
        if [ -z "${!_vm_sub:-}" ]; then
            printf -v "${_vm_sub}" '%s' "${_vm_sup}"
            CUBESTACK_VM_INHERITED_TOGGLES="${CUBESTACK_VM_INHERITED_TOGGLES} ${_vm_sub}"
        fi
    done
    CUBESTACK_VM_INHERITED_TOGGLES="${CUBESTACK_VM_INHERITED_TOGGLES# }"
    for _k in VM_SUPPORT_ENABLED CNAO_ENABLED NMSTATE_ENABLED; do
        _v="$(eval "printf '%s' \"\${${_k}:-false}\"")"
        _v="${_v//[[:space:]]/}"
        case "${_v,,}" in
            true|1|yes|on) printf -v "${_k}" '%s' "true" ;;
            *)             printf -v "${_k}" '%s' "false" ;;
        esac
    done
    export VM_SUPPORT_ENABLED
    for _k in CNAO_ENABLED NMSTATE_ENABLED; do
        case " ${CUBESTACK_VM_INHERITED_TOGGLES} " in
            *" ${_k} "*) export -n "${_k}" ;;   # 派生值不导出, 子进程按配置/显式 override 重新派生
            *) export "${_k}" ;;
        esac
    done
    export CUBESTACK_VM_INHERITED_TOGGLES
    unset _vm_sup _vm_sub _k _v
    # 节点 SSH 用户(2026-10-15): 全局安装用户单一旋钮(root|ubuntu, 默认 ubuntu)——
    # 决定免密注入 / 即席 SSH / kubespray ansible_user 的口径。
    #   · NODES 每行第4字段写 "-"(或留空) → 跟随本值(node_parse 归一);
    #   · 显式写用户名 → 该节点覆盖(进阶场景; 与全局不一致时 deploy-cluster.sh 会点名告警)。
    # ⚠ sudo 默认清掉未列入 env_keep 的环境变量: 想用环境变量传参要写 `sudo SSH_USER=root ./deploy-cluster.sh`
    #   (赋值放在 sudo **之后**)或直接写进 cluster.conf(推荐)。
    SSH_USER="${SSH_USER:-ubuntu}"
    export SSH_USER
    # 镜像 tar 命名(mirror|upstream)要被**子进程**消费(sync-kubespray → bash sync-addons-config.sh),
    # cluster.conf/defaults 里 source 进来的值默认不导出 ⇒ 显式 export(lib-common 的
    # cubestack_image_naming 负责空值时的自动判定, 见镜像源重写一节)。
    export CUBESTACK_IMAGE_NAMING CUBESTACK_ONLINE
    # ---- release 模式: 消费外部打包流程物化好的版本树 ----
    # 版本树结构: <root>/<版本>/{offline-files/, modules/} + cubestack-installer-cli.tar。
    # 也支持直接把版本树的 offline-files/ 挂到 OFFLINE_FILES_ROOT(自动探测其 release.env)。
    OFFLINE_FILES_ROOT="${OFFLINE_FILES_ROOT:-${REPO_ROOT}/deployments/offline-files}"
    _auto_rel_env="${OFFLINE_FILES_ROOT}/release.env"
    # CUBESTACK_RELEASE_SKIP_ACTIVATION=1: 只加载配置, 不做 release 激活(供 --check-upgrade
    # 使用)。检查模式由调用方在 load_config 之后解析目标树(CLI --release 优先), 缺失/
    # 不完整的树交给检查契约返回 rc2+JSON —— 不能在这里因为 cluster.conf 里的旧
    # CUBESTACK_RELEASE 树已被删除就 exit 1, 也不做 release.env 自动探测(其缺字段同样
    # 会 exit 1)。变量仅在 load_config 调用期间设置, 调用方随后立即 unset。
    if [ "${CUBESTACK_RELEASE_SKIP_ACTIVATION:-0}" != "1" ] \
       && [ "${CUBESTACK_RELEASE_AUTO:-true}" = "true" ] \
       && [ -z "${CUBESTACK_RELEASE:-}" ] && [ -f "${_auto_rel_env}" ]; then
        _auto_ver="$(sed -nE 's/^RELEASE_VERSION=([^[:space:]#]+).*$/\1/p' "${_auto_rel_env}" | head -1)"
        [ -n "${_auto_ver}" ] || { err "自动检测到 ${_auto_rel_env}, 但缺少 RELEASE_VERSION"; exit 1; }
        CUBESTACK_RELEASE="${_auto_ver}"
        vlog "自动检测 release.env: ${_auto_rel_env} → release=${CUBESTACK_RELEASE}"
    fi
    if [ -n "${CUBESTACK_RELEASE:-}" ] && [ "${CUBESTACK_RELEASE_SKIP_ACTIVATION:-0}" != "1" ]; then
        # 版本名参与路径并用于 source release.env; 只允许安全字符, 防止路径穿越/任意脚本执行。
        if ! [[ "${CUBESTACK_RELEASE}" =~ ^[0-9A-Za-z][0-9A-Za-z._-]*$ ]]; then
            err "CUBESTACK_RELEASE 格式非法: '${CUBESTACK_RELEASE}'(只允许字母数字开头, 后接字母数字/点/下划线/连字符)"
            exit 1
        fi
        CUBESTACK_RELEASE_ROOT="${CUBESTACK_RELEASE_ROOT:-${REPO_ROOT}/offline-releases}"
        if [ -f "${CUBESTACK_RELEASE_ROOT}/${CUBESTACK_RELEASE}/offline-files/release.env" ]; then
            OFFLINE_FILES_ROOT="${CUBESTACK_RELEASE_ROOT}/${CUBESTACK_RELEASE}/offline-files"
        elif [ -f "${OFFLINE_FILES_ROOT}/release.env" ]; then
            # 直接挂载版本树的 offline-files/ —— 不需要版本子目录。
            CUBESTACK_RELEASE_ROOT=""
        else
            _guard="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/tools/offline/check-release-tree.sh"
            bash "${_guard}" "${CUBESTACK_RELEASE_ROOT}" "${CUBESTACK_RELEASE}" || exit 1
            unset _guard
            err "未找到发布版本 ${CUBESTACK_RELEASE}: 需要以下之一"
            err "  · ${CUBESTACK_RELEASE_ROOT}/${CUBESTACK_RELEASE}/offline-files/release.env(版本树)"
            err "  · 或直接把版本树的 offline-files/ 挂到 ${OFFLINE_FILES_ROOT}"
            exit 1
        fi
        if ! verify_release_env_precheck "${OFFLINE_FILES_ROOT}"; then
            exit 1
        fi
        source "${OFFLINE_FILES_ROOT}/release.env"
        if [ "${RELEASE_VERSION:-}" != "${CUBESTACK_RELEASE}" ]; then
            err "release.env 版本不符: RELEASE_VERSION=${RELEASE_VERSION:-<空>} CUBESTACK_RELEASE=${CUBESTACK_RELEASE}"
            exit 1
        fi
        if [ -z "${KUBESPRAY_VERSION:-}" ]; then
            err "release.env 缺少 KUBESPRAY_VERSION(${OFFLINE_FILES_ROOT}/release.env)"
            exit 1
        fi
        # 这些变量默认写死指向 dev offline-files; release 模式统一重定向到版本树。
        METAX_OFFLINE_DIR="${OFFLINE_FILES_ROOT}/metax-gpu"
        METAX_PKG_DIR="${METAX_OFFLINE_DIR}"
        CUBESTACK_OPERATOR_OFFLINE_DIR="${OFFLINE_FILES_ROOT}/cubestack-operator"
        MULTUS_SAVE_DIR="${OFFLINE_FILES_ROOT}/multus"
        CNAO_SAVE_DIR="${OFFLINE_FILES_ROOT}/cnao"
        NMSTATE_SAVE_DIR="${OFFLINE_FILES_ROOT}/nmstate"
        NVIDIA_GPU_OPERATOR_OFFLINE_DIR="${OFFLINE_FILES_ROOT}/nvidia-gpu-operator"
        AMD_GPU_OPERATOR_OFFLINE_DIR="${OFFLINE_FILES_ROOT}/amd-gpu-operator"
        RDMA_SAVE_DIR="${OFFLINE_FILES_ROOT}/rdma"
        NETSHOOT_SAVE_DIR="${OFFLINE_FILES_ROOT}/netshoot"
        NETSHOOT_BASE_TAR="${OFFLINE_FILES_ROOT}/os/netshoot.tar"
        MODEL_IMAGES_SAVE_DIR="${OFFLINE_FILES_ROOT}/model-collection"
        CEPH_IMAGE_DIR="${OFFLINE_FILES_ROOT}/kubespray/${KUBESPRAY_VERSION}/images"
        export CUBESTACK_RELEASE_ROOT METAX_OFFLINE_DIR METAX_PKG_DIR \
               CUBESTACK_OPERATOR_OFFLINE_DIR MULTUS_SAVE_DIR \
               CNAO_SAVE_DIR NMSTATE_SAVE_DIR \
               NVIDIA_GPU_OPERATOR_OFFLINE_DIR AMD_GPU_OPERATOR_OFFLINE_DIR RDMA_SAVE_DIR \
               NETSHOOT_SAVE_DIR NETSHOOT_BASE_TAR \
               MODEL_IMAGES_SAVE_DIR CEPH_IMAGE_DIR
        vlog "release 模式生效: ${CUBESTACK_RELEASE}(OFFLINE_FILES_ROOT=${OFFLINE_FILES_ROOT})"
        # 版本树里可能带私有模块: 布局固定为 <版本树根>/{offline-files/, modules/}。
        # 这里只把位置告诉模块框架, 是否真正发现/执行由 lib-module.sh 决定。
        # 公共版本没有 modules/, 因此什么都不发生。
        _release_modules_dir="$(dirname "${OFFLINE_FILES_ROOT}")/modules"
        if [ -d "${_release_modules_dir}" ]; then
            # 追加而不是覆盖: 调用方可能已指定额外的模块目录(调试/非常规布局), 两者都该
            # 生效 —— 否则"设了变量"会静默让版本树的模块整体消失, 那是最难排查的失败。
            case ":${CUBESTACK_EXTRA_MODULES_DIRS:-}:" in
                *":${_release_modules_dir}:"*) : ;;   # 已在列表里
                *) CUBESTACK_EXTRA_MODULES_DIRS="${CUBESTACK_EXTRA_MODULES_DIRS:+${CUBESTACK_EXTRA_MODULES_DIRS}:}${_release_modules_dir}"
                   export CUBESTACK_EXTRA_MODULES_DIRS
                   vlog "发现版本树私有模块: ${_release_modules_dir}" ;;
            esac
        fi
        unset _rel_root _layout _auto_rel_env _auto_ver _release_modules_dir
    fi
    # 版本档案接管(2026-09-30): 选定 KUBESPRAY_PROFILE 后, 该版本的**版本面变量**以档案为准
    # (档案 > cluster.conf > cluster.defaults.conf; 见 docs/kubespray-versioning/design.md §3.2 —— 否则 --profile v2.28.0
    #  会静默变成"v2.28 的资产 + v1.35.8 的钉子")
    #   显式选择(明写了 KUBESPRAY_PROFILE, 或明写了 KUBESPRAY_VERSION)且档案缺失 → 硬失败:
    #     绝不静默退化成"别的版本的钉子"。err() 只打印不退出, 故这里显式 exit 1
    #     (133 处调用点全是裸 load_config, 顶层退出即停住整个脚本)
    #   隐式默认(版本靠树派生)→ 档案缺失只 warn: 换树/首次升级时不该把每个脚本都卡死
    #   none → 不用档案(全部按 cluster.conf, 等价历史行为)
    # 有效版本与档案名:
    #   ① 先捕获"显式性"(必须在下面填默认值**之前**): 明写了 KUBESPRAY_VERSION 或 KUBESPRAY_PROFILE
    #      ⇒ 档案缺失要**硬失败**(绝不静默退化成"别的版本的钉子")
    #   ② 有效版本: 显式 KUBESPRAY_VERSION > **最新版本**(用户口径 2026-09-30: 不指定 --profile 时
    #      默认部署最新版本; 默认仍是完整全量流程, 原部署模式不变)
    #   ③ 档案名: 显式 KUBESPRAY_PROFILE > 跟随有效版本; 该版本无档案时, 显式选才报错, 隐式默认只告警
    _prof_explicit=0
    [ -n "${KUBESPRAY_PROFILE:-}" ] && _prof_explicit=1
    [ -n "${KUBESPRAY_VERSION:-}" ] && _prof_explicit=1
    if [ -z "${KUBESPRAY_VERSION:-}" ]; then
        KUBESPRAY_VERSION="$(kubespray_latest_version)"
        vlog "未指定版本 → 采用最新版本: ${KUBESPRAY_VERSION}(可用 KUBESPRAY_VERSION/--profile 指定)"
    fi
    _prof_name="${KUBESPRAY_PROFILE:-${KUBESPRAY_VERSION}}"
    if [ -n "${_prof_name}" ] && [ "${_prof_name}" != "none" ]; then
        _prof_file="${REPO_ROOT}/deployments/config/profiles/${_prof_name}.profile"
        # 回退: 版本目录**自带的** VERSION.profile(设计 §3.2 的"自包含副本")——
        #   本地临时版本按 D4 **不入库档案**, 但也必须能显式部署(v2.28 本地验证路径);
        #   在库版本两份应当一致(check-modules ⑱ 逐键断言), 故回退不引入歧义。
        _prof_dir_copy="${OFFLINE_FILES_ROOT:-${REPO_ROOT}/deployments/offline-files}/kubespray/${_prof_name}/VERSION.profile"
        if [ -f "${_prof_file}" ]; then
            # shellcheck disable=SC1090
            source "${_prof_file}"
            vlog "版本档案生效: ${_prof_file}"
        elif [ -f "${_prof_dir_copy}" ]; then
            # shellcheck disable=SC1090
            source "${_prof_dir_copy}"
            vlog "版本档案生效(版本目录自带副本): ${_prof_dir_copy}"
        elif [ "${_prof_explicit}" = "1" ]; then
            err "版本档案不存在: ${_prof_file}(也没有版本目录副本 ${_prof_dir_copy}; KUBESPRAY_PROFILE=${_prof_name}; 用 KUBESPRAY_PROFILE=none 可禁用档案)"
            exit 1
        else
            warn "未找到版本档案 ${_prof_file}(也没有版本目录副本), 按 cluster.conf 继续(当前版本 ${_prof_name})"
        fi
        unset _prof_file _prof_dir_copy
    fi
    KUBESPRAY_PROFILE="${_prof_name}"
    unset _prof_name _prof_explicit

    # 宿主机物理 IP 自动检测(不 hardcode): 仅当未显式设置或仍是占位符时覆盖
    if [ -z "${HOST_PHYS_IP:-}" ] || [ "${HOST_PHYS_IP}" = "CHANGE_ME" ]; then
        HOST_PHYS_IP="$(detect_host_ip)"
        export HOST_PHYS_IP
        vlog "自动检测宿主机物理 IP: ${HOST_PHYS_IP}"
    fi
    # API 入口地址默认取第一个 master IP(VM 与裸金属统一, 不再使用宿主机物理 IP):
    # 宿主机/节点都直接连第一个 master 的 6443 —— 桥接模式宿主可达 VM 网段, NAT 模式宿主经
    # libvirt 可达, 裸金属同网段直连, 均无需把 API 入口指向宿主机再做 DNAT。
    # 显式设置 APISERVER_ADDRESS(如 HAProxy)时保留。
    if [ -z "${APISERVER_ADDRESS:-}" ]; then
        for line in "${NODES[@]:-}"; do
            [ -z "${line}" ] && continue
            node_parse "${line}"
            [ "${NODE_ROLE}" = "master" ] && [ -n "${NODE_IP}" ] && { APISERVER_ADDRESS="${NODE_IP}"; export APISERVER_ADDRESS; vlog "API 入口=第一个 master: ${NODE_IP}"; break; }
        done
    fi
    # 全局派生变量(由 cluster.conf 变量派生, 各脚本直接引用, 不各自设置本地变量):
    #   API_IP       API 入口地址 = APISERVER_ADDRESS(默认第一个 master IP; 显式设置时保留)
    #                ⚠ "能通 NodePort 的节点 IP"语义 —— registry mirror 与 DNAT 判定依赖它。
    #                要写 API_DOMAIN 的域名解析时**别用它**, 用 api_entry_ip()(见该函数说明)。
    #   API_DOMAIN   API Server 域名(跨网段统一入口), 默认 k8s-api.cubestack.io
    #                (其解析地址 = api_entry_ip(): kube-vip 已绑 → VIP, 否则首个 master)
    API_IP="${API_IP:-${APISERVER_ADDRESS:-}}"
    API_DOMAIN="${API_DOMAIN:-${APISERVER_DOMAIN:-k8s-api.cubestack.io}}"
    export API_IP API_DOMAIN
    # 全局派生变量(续): 离线文件路径 —— 2026-09-30 起按**版本目录**组织
    # (设计: docs/kubespray-versioning/design.md §4; 目录名 = 上游 tag 全名, 决策 D8)
    #   OFFLINE_FILES_ROOT  offline-files **真根**(各组件目录的共同父目录)
    #   KUBESPRAY_VERSION   kubespray 版本开关(单一入口); 默认 = 仓库当前树版本(galaxy.yml 派生)
    #   OFFLINE_FILES_DIR   k8s **资产目录** = <root>/kubespray/<版本>(裸二进制 + images/ + packages/)
    #   LOCAL_REPO_DIR      = OFFLINE_FILES_DIR —— 交给 kubespray 当 local_release_dir,
    #                       ⚠ 必须恰好是"裸二进制 + images/ + packages/"的那一层(树内 dest 全按扁平名读)
    #   KUBESPRAY_BASE_DIR  运行根(交给 cubestack-offline.sh 当 BASE_DIR)
    #   ⚠ 显式设置的值一律保留(运维脚本/容器挂载按显式值走), 不回写
    OFFLINE_FILES_ROOT="${OFFLINE_FILES_ROOT:-${REPO_ROOT}/deployments/offline-files}"
    if [ -z "${KUBESPRAY_VERSION:-}" ]; then
        KUBESPRAY_VERSION="$(kubespray_latest_version)"
    fi
    OFFLINE_FILES_DIR="${OFFLINE_FILES_DIR:-${OFFLINE_FILES_ROOT}/kubespray/${KUBESPRAY_VERSION}}"
    if [ -z "${LOCAL_REPO_DIR:-}" ]; then
        LOCAL_REPO_DIR="${OFFLINE_FILES_DIR}"
    fi
    if [ -z "${KUBESPRAY_BASE_DIR:-}" ]; then
        if [ "${KUBESPRAY_VERSION}" = "$(kubespray_tree_version)" ]; then
            KUBESPRAY_BASE_DIR="${REPO_ROOT}/deployments/kubespray"
        else
            KUBESPRAY_BASE_DIR="${REPO_ROOT}/deployments/kubespray/versions/${KUBESPRAY_VERSION}"
        fi
    fi
    # 布局路径在代码里派生(配置层不再声明; 在 cluster.conf 写同名变量仍然优先):
    #   KUBESPRAY_INV_DIR/KUBESPRAY_DIR 被若干模块**裸引用**(${VAR}, 无 :-), 必须在 load_config 就有值。
    #   METAX_* 由 06_metax_gpu.sh 消费且该模块无本地 fallback:
    #     · METAX_CHART_DIR 必须指向 vendored 修复版 chart(不是 ${METAX_PKG_DIR}/metax-operator)。
    KUBESPRAY_INV_DIR="${KUBESPRAY_INV_DIR:-${REPO_ROOT}/deployments/kubespray/inventory/${CLUSTER_NAME}}"
    KUBESPRAY_DIR="${KUBESPRAY_DIR:-${REPO_ROOT}/deployments/kubespray/kubespray}"
    METAX_OFFLINE_DIR="${METAX_OFFLINE_DIR:-${OFFLINE_FILES_ROOT}/metax-gpu}"
    METAX_PKG_DIR="${METAX_PKG_DIR:-${METAX_OFFLINE_DIR}}"
    METAX_IMAGE_DIR="${METAX_IMAGE_DIR:-${LOCAL_REPO_DIR}/images}"
    METAX_CHART_DIR="${METAX_CHART_DIR:-${REPO_ROOT}/deployments/cubestack-addon/metax-gpu-operator/metax-operator}"
    export OFFLINE_FILES_ROOT KUBESPRAY_VERSION OFFLINE_FILES_DIR LOCAL_REPO_DIR KUBESPRAY_BASE_DIR \
           OFFLINE_VERIFY_MODE OFFLINE_VERIFY_JOBS \
           KUBESPRAY_INV_DIR KUBESPRAY_DIR METAX_OFFLINE_DIR METAX_PKG_DIR \
           METAX_IMAGE_DIR METAX_CHART_DIR
    # 全局派生变量(续): REGISTRY_IP 留空时从 METALLB_POOL 自动取池内首地址作为 LoadBalancer VIP
    # (cluster.conf 约定 "留空 = 自动派生", 与 sync-kubespray-config.sh 写入 addons.yml 的规则一致;
    #  centralized 于此, 让 deploy-registry.sh / setup-registry-expose.sh 等所有消费者拿到同一值)
    # 标记是否显式指定(供 deploy-registry.sh 冲突检测: 显式设置不再提示)
    export REGISTRY_IP_EXPLICIT="${REGISTRY_IP_EXPLICIT:-0}"
    # 服务暴露方式归一化: SERVICE_EXPOSE_MODE ∈ {metallb, nodeport}
    # 默认 **metallb**(生产); nodeport 仅作显式降级。
    # 大小写不敏感: 判断前先 tr 转小写, 任何大小写组合(nodeport/NodePort/nodePort/NODEPORT...)均接受
    # 下游 sync-addons-config / sync-kubespray-config / verify / 部署汇总统一按此分支。
    _EXPOSE_MODE="$(echo "${SERVICE_EXPOSE_MODE:-metallb}" | tr '[:upper:]' '[:lower:]')"
    case "${_EXPOSE_MODE}" in
        nodeport) SERVICE_EXPOSE_MODE="nodeport" ;;
        *)        SERVICE_EXPOSE_MODE="metallb" ;;
    esac
    unset _EXPOSE_MODE
    export SERVICE_EXPOSE_MODE
    # registry 暴露方式: **默认 nodeport, 与 SERVICE_EXPOSE_MODE 解耦**
    #   - 显式 REGISTRY_SERVICE_TYPE=loadbalancer|nodeport|clusterip 时尊重显式值
    #   - 即使全局是 metallb, registry 默认仍走 NodePort(直连首个 master, 不占 MetalLB VIP)
    if [ -z "${REGISTRY_SERVICE_TYPE:-}" ]; then
        REGISTRY_SERVICE_TYPE="nodeport"
        export REGISTRY_SERVICE_TYPE
        vlog "REGISTRY_SERVICE_TYPE 留空, 默认 nodeport(与 SERVICE_EXPOSE_MODE=${SERVICE_EXPOSE_MODE} 解耦)"
    fi
    # REGISTRY_IP: 与 registry Service 类型保持一致
    #   nodeport     → 首个 master IP(NodePort 入口)
    #   loadbalancer → METALLB_POOL 池内首地址(固定 VIP)
    if [ -z "${REGISTRY_IP:-}" ]; then
        if [ "${REGISTRY_SERVICE_TYPE}" = "nodeport" ]; then
            REGISTRY_IP="$(first_master_ip)" || REGISTRY_IP="$(first_pool_addr "${METALLB_POOL:-}")"
            vlog "REGISTRY_IP 留空, registry=nodeport → 首个 master IP ${REGISTRY_IP}"
        else
            REGISTRY_IP="$(first_pool_addr "${METALLB_POOL:-}")"
            vlog "REGISTRY_IP 留空, registry=${REGISTRY_SERVICE_TYPE} → METALLB_POOL 首地址 ${REGISTRY_IP}"
        fi
        export REGISTRY_IP
    else
        export REGISTRY_IP_EXPLICIT=1
    fi
    # registry 宿主侧直连端点(预检 curl / skopeo push 用), 与镜像名 DOMAIN:PORT 解耦:
    #   nodeport     → REGISTRY_IP:REGISTRY_NODEPORT
    #   loadbalancer → REGISTRY_IP:REGISTRY_PORT
    # 镜像名统一 registry.cubestack.io:5000(节点经 containerd hosts.toml 改写连接), 端口无需统一;
    # 显式设 REGISTRY_DIRECT 可覆盖(如经代理/别名推送)。
    # ⚠ nodeport 分支复用 REGISTRY_IP 而非直接 first_master_ip:
    #   create-vms.sh 等场景 load_config 时 NODES 可能已被清空 → first_master_ip 返回 1,
    #   在 set -euo pipefail 下命令替换失败会传导给赋值 → load_config 静默退出, 卡死 VM 创建。
    #   REGISTRY_IP 自带 first_master_ip || first_pool_addr 兜底(见上), 此处直接复用其值。
    if [ "${REGISTRY_SERVICE_TYPE}" = "nodeport" ]; then
        REGISTRY_DIRECT="${REGISTRY_DIRECT:-${REGISTRY_IP}:${REGISTRY_NODEPORT:-31148}}"
    else
        REGISTRY_DIRECT="${REGISTRY_DIRECT:-${REGISTRY_IP}:${REGISTRY_PORT:-5000}}"
    fi
    export REGISTRY_DIRECT
    # ---------------- Ceph 模式统一归一化(2026-11-20 单一开关 CEPH_MODE) ----------------
    # CEPH_MODE ∈ {none, external, internal}(大小写不敏感):
    #   · none     = 不安装 Ceph 集群/CSI, registry 走 local-path;
    #   · external = 只装 Rook operator/ceph-csi, 经 CephConnection 接入外部已有 Ceph;
    #   · internal = 集群内 Rook-Ceph(internal+单节点拓扑由 02_ceph 分发到单节点脚本)。
    # 兼容旧配置:
    #   · CEPH_ENABLED/CEPH_CSI_ENABLED → 自动映射为 CEPH_MODE 并告警, 随后 unset;
    #   · 仅设了 CEPH_EXTERNAL_MONITORS(旧外部模式开关, 且无任何 CEPH_ENABLED/
    #     CEPH_CSI_ENABLED)→ 自动视为 external, 并把 CEPH_EXTERNAL_* 迁移到
    #     CEPH_MONITORS/POOL/USER/KEYRING(显式模式=external 时同样补缺)。
    # 统一由本处归一化, 各模块只读 CEPH_MODE / CEPH_MONITORS / CEPH_POOL / CEPH_USER / CEPH_KEYRING。
    _ceph_mode_set=0
    [ -n "${CEPH_MODE+set}" ] && _ceph_mode_set=1
    _ceph_legacy_seen=0
    if [ -n "${CEPH_ENABLED+set}" ] || [ -n "${CEPH_CSI_ENABLED+set}" ]; then
        _ceph_legacy_seen=1
    fi
    # 仅当既未写 CEPH_MODE、也未出现任何旧开关时, 才从旧 CEPH_EXTERNAL_MONITORS
    # 推导 external; 旧开关显式 false/false + 残留 monitors 必须保持 none(尊重 opt-out)。
    if [ "${_ceph_mode_set}" = "0" ] && [ "${_ceph_legacy_seen}" = "0" ] \
        && [ -n "${CEPH_EXTERNAL_MONITORS:-}" ]; then
        CEPH_MODE="external"
        _ceph_mode_set=1
    fi
    # 连接字段迁移与模式推导解耦: 只要有效模式是 external(含显式 CEPH_MODE=external),
    # 就把旧别名补进 canonical 字段; canonical 已显式赋值时不覆盖。
    if [ "${_ceph_mode_set}" = "1" ] \
        && [ "$(ceph_norm_lower "${CEPH_MODE:-}")" = "external" ]; then
        CEPH_MONITORS="${CEPH_MONITORS:-${CEPH_EXTERNAL_MONITORS:-}}"
        CEPH_POOL="${CEPH_POOL:-${CEPH_EXTERNAL_POOL:-rbd}}"
        CEPH_USER="${CEPH_USER:-${CEPH_EXTERNAL_USER:-admin}}"
        CEPH_KEYRING="${CEPH_KEYRING:-${CEPH_EXTERNAL_KEYRING:-}}"
    fi
    # ★ 2026-11-20 用户口径: 默认 CEPH_MODE=internal(不是 none)。
    #   仅当配置**既未写 CEPH_MODE、也未出现任何旧开关**时才落到默认 internal;
    #   旧配置显式写 CEPH_ENABLED=false+CEPH_CSI_ENABLED=false 仍映射 none(保持原意)。
    if [ "${_ceph_mode_set}" = "0" ] && [ "${_ceph_legacy_seen}" = "0" ]; then
        CEPH_MODE="internal"
        _ceph_mode_set=1
    fi
    ceph_normalize_ceph_vars
    _ceph_mode_raw="${CEPH_MODE:-}"
    if ! CEPH_MODE="$(ceph_resolve_mode "${_ceph_mode_raw}" "${CEPH_ENABLED:-false}" "${CEPH_CSI_ENABLED:-false}" "${_ceph_mode_set}")"; then
        err "CEPH_MODE 非法: '${_ceph_mode_raw}'(只允许 none|external|internal, 大小写不敏感)"
        exit 1
    fi
    if [ "${_ceph_legacy_seen}" = "1" ]; then
        if [ "${_ceph_mode_set}" = "1" ]; then
            warn "CEPH_ENABLED/CEPH_CSI_ENABLED 已弃用并被忽略; 以 CEPH_MODE=${CEPH_MODE} 为准"
        else
            warn "CEPH_ENABLED/CEPH_CSI_ENABLED 已弃用; 已自动映射为 CEPH_MODE=${CEPH_MODE}"
            if [ "$(ceph_norm_bool "${CEPH_ENABLED:-false}")" = "true" ] \
                && [ "$(ceph_norm_bool "${CEPH_CSI_ENABLED:-false}")" != "true" ]; then
                warn "  旧配置 CEPH_ENABLED=true + CEPH_CSI_ENABLED=false → internal: CSI 现在也会安装(单一开关语义)"
            fi
            warn "  请把 cluster.conf 改成只写 CEPH_MODE=none|external|internal"
        fi
    fi
    unset CEPH_ENABLED CEPH_CSI_ENABLED _ceph_legacy_seen _ceph_mode_set _ceph_mode_raw
    # ★ 回退标志(仅本次运行, deploy-cluster 导出): 即使 cluster.conf 字面量仍写
    #   CEPH_MODE=internal / LOCAL_PATH_ENABLED=false, 子模块 load_config 也必须看到
    #   本次运行的有效决定(否则回退只对父进程生效, local_path 模块仍被关掉)。
    if [ "${CUBESTACK_CEPH_FALLBACK:-0}" = "1" ]; then
        CEPH_MODE="none"
    fi
    # external/internal 统一兜底(显式 CEPH_MODE 未设 CEPH_POOL/USER 时也生效)
    CEPH_POOL="${CEPH_POOL:-rbd}"
    CEPH_USER="${CEPH_USER:-admin}"
    # none 模式: 强制关闭所有 Ceph 子能力(即使 cluster.conf 残留 true)
    if [ "${CEPH_MODE}" = "none" ]; then
        CEPHFS_ENABLED="false"
        CEPH_RGW_ENABLED="false"
        CEPHFS_MOUNT_ENABLED="false"
    fi
    export CEPH_MODE CEPH_MONITORS CEPH_POOL CEPH_USER CEPH_KEYRING \
           CEPHFS_ENABLED CEPH_RGW_ENABLED CEPHFS_MOUNT_ENABLED
    # ---------------- local-path / ceph 二选一(互斥, 集中派生) ----------------
    # 单一事实来源 = CEPH_MODE:
    #   · internal/external → registry 后端强制 ceph-block, 并关闭 local-path(ceph 替代 local-path;
    #     addons.yml local_path_provisioner_enabled 同步为 false)。
    #   · none → registry 默认 local-path, local-path-provisioner 默认启用。
    # ⚠ 即使显式写了 REGISTRY_STORAGE_CLASS / LOCAL_PATH_ENABLED 也会被本规则覆盖(二选一, 不并存);
    #   想用 local-path 就设 CEPH_MODE=none。
    # ★ CEPH_FALLBACK_TO_LOCALPATH 条件不足回退时, deploy-cluster.sh 预检把本次运行 CEPH_MODE 置 none
    #   → 此处自然走 local-path 分支, 无需额外逻辑。检测函数见 ceph_installable_check(下方)。
    if [ "${CEPH_MODE}" != "none" ]; then
        # registry 后端默认(2026-12-09 用户口径): CEPH 场景默认 **ceph-rbd-durable**
        # (Retain; 原 ceph-block 为 Delete)。cluster.conf 显式写了 REGISTRY_STORAGE_CLASS
        # → 尊重用户值; 显式写了 local-path → 保留旧强制覆盖(local-path 与 ceph 不并存,
        # PVC 会 Pending)。
        if grep -qE '^[[:space:]]*REGISTRY_STORAGE_CLASS=.*local-path' "${CLUSTER_CONF}" 2>/dev/null; then
            warn "CEPH_MODE=${CEPH_MODE} → REGISTRY_STORAGE_CLASS 强制 ceph-rbd-durable(local-path 被替代)"
            REGISTRY_STORAGE_CLASS="ceph-rbd-durable"
        elif ! grep -qE '^[[:space:]]*REGISTRY_STORAGE_CLASS=' "${CLUSTER_CONF}" 2>/dev/null; then
            # ⚠ 走 stderr: say 是 stdout, 会污染下游 stdout 消费者(teardown --list --raw 实测)
            echo "registry 后端未显式指定 → 默认 ceph-rbd-durable(Retain)" >&2
            REGISTRY_STORAGE_CLASS="ceph-rbd-durable"
        fi
        if grep -qE '^[[:space:]]*LOCAL_PATH_ENABLED=(true|1|yes|on)' "${CLUSTER_CONF}" 2>/dev/null; then
            warn "CEPH_MODE=${CEPH_MODE} → LOCAL_PATH_ENABLED 强制 false(local-path 与 ceph 二选一, 不再安装 local-path)"
        fi
        LOCAL_PATH_ENABLED="false"
    else
        LOCAL_PATH_ENABLED="${LOCAL_PATH_ENABLED:-true}"
        [ -n "${REGISTRY_STORAGE_CLASS:-}" ] || REGISTRY_STORAGE_CLASS="local-path"
    fi
    # 回退运行: 无论 cluster.conf 字面量如何, 本次一律 local-path
    if [ "${CUBESTACK_CEPH_FALLBACK:-0}" = "1" ]; then
        CEPH_MODE="none"
        CEPHFS_ENABLED="false"
        CEPH_RGW_ENABLED="false"
        CEPHFS_MOUNT_ENABLED="false"
        REGISTRY_STORAGE_CLASS="local-path"
        LOCAL_PATH_ENABLED="true"
    fi
    export REGISTRY_STORAGE_CLASS LOCAL_PATH_ENABLED
    # 虚拟机配置(独立于 cluster.conf): source vm-nodes.conf 提供 VM 创建/网络变量
    vm_conf_load
    # ★ 运行时 SSH 密钥覆盖(2026-11-17 CodeRabbit): ensure_node_ssh_access 选中 id_rsa 后,
    #   若 cluster.conf 里存在**字面量** SSH_KEY_NAME="cubestack_k8s", 子工具每次 load_config
    #   都会把 exported 的值覆盖回去 → 子工具仍用 cubestack_k8s, 只有 id_rsa 授权时会失败。
    #   这里在配置加载**完成后**应用独立的运行时覆盖变量, 保证子工具使用已验证的密钥,
    #   同时不修改 cluster.conf 的配置值(用户仍可看到原始配置)。
    if [ -n "${CUBESTACK_SSH_KEY_DIR:-}" ]; then
        SSH_KEY_DIR="${CUBESTACK_SSH_KEY_DIR}"
        export SSH_KEY_DIR
    fi
    if [ -n "${CUBESTACK_SSH_KEY_NAME:-}" ]; then
        SSH_KEY_NAME="${CUBESTACK_SSH_KEY_NAME}"
        export SSH_KEY_NAME
    fi

    normalize_cert_manager_enabled
}

# ---------------- Ceph 安装条件检测(供回退判定) ----------------
# 检测当前环境是否**具备安装 Ceph** 的条件, 供 deploy-cluster.sh 预检在
# CEPH_FALLBACK_TO_LOCALPATH=true 时决定是否回退到 local-path 模式。
# 返回 0=具备(可装 ceph), 1=不具备(可回退); 不满足项输出到 stdout 供提示。
# 判定(与 02_ceph.sh / 03_ceph_csi.sh 的前置校验一致):
#   · external: external-ceph.env(或默认文件)含 FSID/MON_DATA/USERNAME/USER_SECRET;
#     手填路径要求 CEPH_MONITORS/CEPH_USER/CEPH_KEYRING, CephFS 凭据成对。
#   · internal: rook manifest(operator.yaml/csi-operator.yaml)存在; 拓扑节点数满足;
#     --probe 时逐节点 SSH 探测: 磁盘分类(free/ceph/inuse/mixed)、lvm2、根盘可用空间。
#     显式 CEPH_DATA_DISKS 同样逐盘校验分类: 任意指定盘为 inuse/mixed/缺失 → 不具备
#     (触发回退 local-path; 绝不允许擦除在用盘)。
# ceph_preflight_node_ssh <ip> <remote-cmd>
#   ⚠ ConnectTimeout 只约束建连/握手; 远端命令自身卡住(df/lvs hang)时调用方会一直等。
#   用 wall-clock timeout 包住整条 SSH 命令, 超时按"探测失败"返回非 0, 由调用方走回退判定。
CPH_SSH_TIMEOUT="${CEPH_PREFLIGHT_SSH_TIMEOUT:-20}"
case "${CPH_SSH_TIMEOUT}" in ''|*[!0-9]*) CPH_SSH_TIMEOUT=20 ;; esac
ceph_preflight_node_ssh() {   # <ip> <remote-cmd>
    timeout "${CPH_SSH_TIMEOUT}" ssh -i "${SSH_KEY_DIR:-${HOME}/.ssh}/${SSH_KEY_NAME:-cubestack_k8s}" \
        ${SSH_OPTS} -o BatchMode=yes \
        -o ConnectTimeout=8 "$(ssh_user_for_ip "$1")@$1" "$2" </dev/null
}

_ceph_host_ip() {   # <hostname> → stdout IP; 未找到返回 1
    local _hn="$1" _line
    for _line in "${NODES[@]:-}"; do
        [ -z "${_line}" ] && continue
        node_parse "${_line}"
        [ "${NODE_HOSTNAME}" = "${_hn}" ] && { printf '%s' "${NODE_IP}"; return 0; }
    done
    return 1
}

# ---------------- Ceph 根盘空间 / mon_data_avail_warn 纯函数(共享: 预检 + 02_ceph.sh 复检) ----------------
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

ceph_installable_check() {
    local _probe=0 _miss="" _hn _ip _out _out_line _disk_nodes=0 _osd_total=0 _n _min_pct _mon_warn="" _root_out="" _total_mb="" _avail_mb="" _avail_pct="" _parse_rc=0 _parsed="" _skip_disk=0 _cephfs_eff="" _capacity="" _capacity_desc="" _cls="" _exp_disks="" _d="" _inv_all="" _inv_line="" _ev=""
    [ "${1:-}" = "--probe" ] && _probe=1
    # ---------------- external ----------------
    if [ "${CEPH_MODE:-internal}" = "external" ]; then
        local _env="${CEPH_EXTERNAL_ENV_FILE:-${REPO_ROOT}/deployments/config/external-ceph.env}"
        if [ -f "${_env}" ]; then
            local _k
            for _k in ROOK_EXTERNAL_FSID ROOK_EXTERNAL_CEPH_MON_DATA \
                      ROOK_EXTERNAL_USERNAME ROOK_EXTERNAL_USER_SECRET; do
                grep -qE "^[[:space:]]*(export[[:space:]]+)?${_k}=." "${_env}" 2>/dev/null \
                    || _miss="${_miss} ${_k}(env)"
            done
        else
            [ -n "${CEPH_MONITORS:-}" ] || _miss="${_miss} CEPH_MONITORS"
            [ -n "${CEPH_USER:-}" ]     || _miss="${_miss} CEPH_USER"
            [ -n "${CEPH_KEYRING:-}" ]  || _miss="${_miss} CEPH_KEYRING"
            # CephFS 启用时 provisioner 凭据成对(node 可回退, 不强制)。
            # ⚠ 必须同时看有效开关: cluster.conf 保留 CEPHFS_FS 但 CEPHFS_ENABLED=false
            #   (或 CEPH_EXTERNAL_CEPHFS=false)时, 不应因残留 FS 名误报缺凭据。
            _cephfs_eff="$(ceph_norm_bool "${CEPHFS_ENABLED:-false}")"
            [ "$(ceph_norm_bool "${CEPH_EXTERNAL_CEPHFS:-false}")" = "true" ] && _cephfs_eff=true
            if [ "${_cephfs_eff}" = "true" ] && [ -n "${CEPHFS_FS:-}" ] \
                && { [ -z "${CEPHFS_USER:-}" ] || [ -z "${CEPHFS_KEYRING:-}" ]; }; then
                _miss="${_miss} CEPHFS_USER/CEPHFS_KEYRING(成对)"
            fi
        fi
        if [ -n "${_miss}" ]; then
            echo "外部 Ceph 参数缺失/不成对:${_miss}"
            return 1
        fi
        return 0
    fi
    # ---------------- internal ----------------
    if [ ! -f "${CEPH_ROOK_MANIFEST_DIR:-${REPO_ROOT}/deployments/cubestack-addon/rook}/operator.yaml" ] \
        || [ ! -f "${CEPH_ROOK_MANIFEST_DIR:-${REPO_ROOT}/deployments/cubestack-addon/rook}/csi-operator.yaml" ]; then
        echo "Rook manifest 缺失(${CEPH_ROOK_MANIFEST_DIR:-${REPO_ROOT}/deployments/cubestack-addon/rook})"
        return 1
    fi
    # 拓扑/节点数(与 02_ceph.sh 同源: 统一走 ceph_storage_hosts)
    local _cn _topo _exp_host
    _cn="$(ceph_storage_host_count)"
    if ! _topo="$(ceph_topology_resolve "${CEPH_TOPOLOGY:-auto}" "${_cn}" "${CEPH_MIN_NODES:-3}" 2>/dev/null)"; then
        echo "存储节点 ${_cn} 台不满足 CEPH_TOPOLOGY=${CEPH_TOPOLOGY:-auto}(单节点需 1 台, 多节点需 >=${CEPH_MIN_NODES:-3} 台)"
        return 1
    fi
    # 与 02_ceph.sh 同源的有效 profile: 预检也用 CEPH_EFF_*(单节点 size=1 等),
    # 否则会把默认 size=3 当成单节点要求而误回退。
    if ! ceph_apply_effective_spec "${_topo}" >/dev/null 2>&1; then
        echo "Ceph 有效 profile 非法(检查 CEPH_MON_COUNT/CEPH_POOL_REPLICAS/CEPH_POOL_MIN_SIZE/CEPH_POOL_FAILURE_DOMAIN)"
        return 1
    fi
    # mon 放置: 与 02_ceph.sh 入口同一约束(allowMultiplePerNode=false, mon 数不能超过存储节点数)
    if [ "${CEPH_EFF_MON_COUNT}" -gt "${_cn}" ]; then
        echo "CEPH_MON_COUNT=${CEPH_EFF_MON_COUNT} > 存储节点 ${_cn} 台(mon 无法全部调度)"
        return 1
    fi
    # 显式磁盘: 结构与节点名校验; 仍继续探测 lvm2/根盘(显式磁盘不代表节点已就绪)
    if [ -n "${CEPH_DATA_DISKS:-}" ]; then
        if ! ceph_validate_explicit_config >/dev/null 2>&1; then
            echo "CEPH_DATA_DISKS 格式/节点校验失败"
            return 1
        fi
        _skip_disk=1
        # 显式磁盘跳过自动探测, 但单节点仍必须满足有效副本数的 OSD 数
        # (引擎在 apply CephCluster 前会按磁盘数拒绝 size>盘数, 预检必须同口径)。
        if [ "${_topo}" = "single" ]; then
            _exp_host="$(ceph_storage_hosts | head -1)"
            _osd_total="$(ceph_explicit_disk_count "${_exp_host}")"
            [ "${_osd_total}" -ge "${CEPH_EFF_POOL_REPLICAS}" ] \
                || { echo "单节点显式磁盘 ${_osd_total} < CEPH_POOL_REPLICAS=${CEPH_EFF_POOL_REPLICAS}(节点 ${_exp_host})"; return 1; }
        fi
    fi
    if [ "${_probe}" != "1" ]; then
        if [ "${_skip_disk}" = "1" ]; then return 0; fi
        echo "未显式指定 CEPH_DATA_DISKS(自动检测需 --probe 节点 SSH 探测)"
        return 1
    fi
    # 逐节点探测: 磁盘分类(显式盘校验是否为在用/混合/缺失; 自动模式取 free ∪ ceph)
    #   + lvm2 + 根盘可用率
    # 与 02_ceph.sh 预检同口径的有效根盘可用率阈值(有效 mon_data_avail_warn + 5% 余量):
    # 必须在清理旧 Ceph 集群之前拦截, 否则会出现"预检放行 → 删除旧集群 → 模块复检失败"的半破坏状态。
    # 显式 CEPH_MON_DATA_AVAIL_WARN / CEPH_NODE_MIN_FREE_PCT 覆盖与模块一致; 非法值按不具备处理。
    _mon_warn="$(ceph_mon_data_avail_warn_effective "${CEPH_MON_DATA_AVAIL_WARN:-}" "${_topo}" 2>/dev/null)" || {
        echo "CEPH_MON_DATA_AVAIL_WARN 非法(需 0-99 整数)"
        return 1
    }
    _min_pct="$(ceph_node_min_free_pct_effective "${CEPH_NODE_MIN_FREE_PCT:-}" "${_mon_warn}" 2>/dev/null)" || {
        echo "CEPH_NODE_MIN_FREE_PCT 非法(需 1-99 整数)"
        return 1
    }
    while IFS= read -r _hn; do
        [ -n "${_hn}" ] || continue
        _ip="$(_ceph_host_ip "${_hn}" || true)"
        if [ -z "${_ip}" ]; then _miss="${_miss} 节点IP未找到@${_hn}"; continue; fi
        # ⚠ </dev/null 必须加: ceph-detect-disks.sh 内部会调用 ssh, 而 ssh 默认读取 stdin;
        #   否则第一次探测会吞掉 while 循环的剩余 host 列表, 只统计第一台 →
        #   多节点被误判"有盘主机 1 < 副本数"并错误回退 local-path(2026-11-21 24.04 实机)。
        # 2026-12-18: 显式 CEPH_DATA_DISKS 也必须探测分类(旧逻辑 _skip_disk=1 完全跳过 →
        #   显式盘实际挂载在 /data 仍判"具备", 不触发回退, 随后 --force 擦掉了在用盘)。
        _out="$(timeout 60 bash "${REPO_ROOT}/deployments/scripts/tools/k8s/ceph-detect-disks.sh" \
                    --node "${_hn}" -m --classify 2>/dev/null </dev/null || true)"
        # 节点磁盘清单(设备[分类: 证据]): 探测失败/无可用裸盘时原样打进日志,
        # 让人看到当前存在哪些盘、哪些被占用(挂载/非 ceph fs/系统盘/旧 Ceph 盘等)。
        _inv_line="$(printf '%s\n' "${_out}" | awk -F'\t' -v h="${_hn}" '
            $1==h {
                ev=$4; gsub(/[[:space:]]+/," ",ev);
                if (length(ev) > 120) ev=substr(ev,1,117) "...";
                s = s (s ? "; " : "") $2 "[" $3 ": " ev "]"
            }
            END { if (s) print s }')"
        _inv_all="${_inv_all}  ${_hn}: ${_inv_line:-<无物理磁盘/探测失败>}"$'\n'
        if [ "${_skip_disk}" = "1" ]; then
            _exp_disks="$(ceph_explicit_disks_for_host "${_hn}")"
            if [ -n "${_exp_disks}" ]; then
                if ! printf '%s\n' "${_out}" | grep -qE "^${_hn}"$'\t'; then
                    _miss="${_miss} 显式盘探测失败@${_hn}"
                else
                    for _d in ${_exp_disks//,/ }; do
                        _cls="$(printf '%s\n' "${_out}" | awk -F'\t' -v h="${_hn}" -v dev="${_d}" '$1==h && $2==dev {print $3; exit}')"
                        _ev="$(printf '%s\n' "${_out}" | awk -F'\t' -v h="${_hn}" -v dev="${_d}" '$1==h && $2==dev {print $4; exit}')"
                        case "${_cls}" in
                            free|ceph) : ;;
                            "") _miss="${_miss} 显式盘不存在/无法确认@${_hn}:${_d}" ;;
                            *)  _miss="${_miss} 显式盘在用/不可用@${_hn}:${_d}(${_cls}${_ev:+: ${_ev}})" ;;
                        esac
                    done
                fi
            fi
        else
            # 只认本节点的机器行, 防任何诊断/弃用告警污染(2026-11-20 多节点误回退根因)
            _out_line="$(printf '%s\n' "${_out}" | grep -E "^${_hn}"$'\t' | head -1 || true)"
            if [ -z "${_out_line}" ]; then
                _miss="${_miss} 磁盘探测失败@${_hn}"
            else
                _n="$(printf '%s\n' "${_out}" | awk -F'\t' -v h="${_hn}" \
                        '$1==h && ($3=="free" || $3=="ceph") {n++} END{print n+0}')"
                case "${_n}" in ''|*[!0-9]*) _n=0 ;; esac
                if [ "${_n}" -gt 0 ]; then
                    _disk_nodes=$((_disk_nodes + 1))
                    _osd_total=$((_osd_total + _n))
                fi
            fi
        fi
        ceph_preflight_node_ssh "${_ip}" 'command -v lvs >/dev/null 2>&1 || [ -x /usr/sbin/lvs ] || [ -x /sbin/lvs ]' >/dev/null 2>&1 \
            || _miss="${_miss} lvm2@${_hn}"
        # 与 02_ceph.sh 的 _ceph_node_root_avail 同命令/同口径(df -Pm: total_mb avail_mb)
        _root_out="$(ceph_preflight_node_ssh "${_ip}" "df -Pm / | awk 'NR==2{print \$2, \$4}'" 2>/dev/null || true)"
        _total_mb=""; _avail_mb=""; _avail_pct=""
        read -r _total_mb _avail_mb <<< "${_root_out}" || true
        _parse_rc=0
        _parsed="$(ceph_root_avail_parse "${_total_mb:-}" "${_avail_mb:-}" 2>/dev/null)" || _parse_rc=$?
        if [ "${_parse_rc}" -ne 0 ]; then
            _miss="${_miss} 根盘空间未知@${_hn}"
        else
            _avail_pct="${_parsed##* }"
            if awk -v p="${_avail_pct}" -v m="${_min_pct}" 'BEGIN{exit !(p < m)}'; then
                _miss="${_miss} 根盘可用率${_avail_pct}%<${_min_pct}%(mon_data_avail_warn=${_mon_warn}%+5%; CEPH_NODE_MIN_FREE_PCT 可覆盖)@${_hn}"
            fi
        fi
    done < <(ceph_storage_hosts)
    if [ "${_skip_disk}" = "0" ]; then
        [ "${_disk_nodes}" -gt 0 ] || {
            echo "未检测到空闲/旧 Ceph 裸盘(在用/混合盘不可用或磁盘探测失败)${_miss:+:${_miss}}"
            [ -n "${_inv_all}" ] && printf '当前磁盘分类:\n%s' "${_inv_all}"
            return 1
        }
        if [ "${_topo}" = "multi" ]; then
            # 容量必须按有效故障域计量: host 看有盘主机数, osd 看可用 OSD 总数
            # (3 台主机、3 块盘分在 2 台 = osd 域可满足 3 副本, 不应按主机数误拒)。
            if [ "${CEPH_EFF_FAILURE_DOMAIN:-host}" = "host" ]; then
                _capacity="${_disk_nodes}"
                _capacity_desc="有盘主机"
            else
                _capacity="${_osd_total}"
                _capacity_desc="可用 OSD"
            fi
            [ "${_capacity}" -ge "${CEPH_EFF_POOL_REPLICAS}" ] \
                || { echo "${_capacity_desc} ${_capacity} < CEPH_POOL_REPLICAS=${CEPH_EFF_POOL_REPLICAS}(故障域 ${CEPH_EFF_FAILURE_DOMAIN:-host})"; return 1; }
        else
            [ "${_osd_total}" -ge "${CEPH_EFF_POOL_REPLICAS}" ] \
                || { echo "单节点可用盘 ${_osd_total} < CEPH_POOL_REPLICAS=${CEPH_EFF_POOL_REPLICAS}"; return 1; }
        fi
    fi
    if [ -n "${_miss}" ]; then
        echo "缺失:${_miss}"
        [ -n "${_inv_all}" ] && printf '当前磁盘分类:\n%s' "${_inv_all}"
        return 1
    fi
    return 0
}

# localpath_check_root_disk
# local-path 根盘容量检查: 逐 NODES 节点读取根文件系统总容量(df -Pk /), 要求 >=
# LOCAL_PATH_MIN_ROOT_DISK_GB(默认 200GiB)。低于阈值或无法探测 → 红底警告
# "不满足条件 / 有磁盘不足的风险"(不中止: local-path 是回退后的最后存储方案)。
# 返回: 0=全部满足; 1=存在低于阈值或无法确认(调用方只告警, 不阻断)。
localpath_check_root_disk() {
    local _min="${LOCAL_PATH_MIN_ROOT_DISK_GB:-200}" _line _entry _hn _ip _out
    local _total_kb _avail_kb _total_gb _avail_gb _bad=0
    case "${_min}" in ''|*[!0-9]*) _min=200 ;; esac
    local -a _nodes=()
    while IFS= read -r _line; do
        [ -n "${_line}" ] || continue
        node_parse "${_line}"
        [ -n "${NODE_HOSTNAME}" ] && _nodes+=("${NODE_HOSTNAME}|${NODE_IP}")
    done < <(for _l in "${NODES[@]:-}"; do [ -n "${_l}" ] && printf '%s\n' "${_l}"; done)
    for _entry in "${_nodes[@]:-}"; do
        [ -n "${_entry}" ] || continue
        _hn="${_entry%%|*}"; _ip="${_entry#*|}"
        _out="$(ceph_preflight_node_ssh "${_ip}" "df -Pk / | awk 'NR==2{print \$2, \$4}'" 2>/dev/null || true)"
        _total_kb=""; _avail_kb=""
        read -r _total_kb _avail_kb <<< "${_out}" || true
        case "${_total_kb:-}" in
            ''|*[!0-9]*)
                echo -e "\033[41m\033[97m ⚠⚠⚠  local-path 条件不满足: ${_hn}(${_ip}) 根盘容量未知(SSH/df 探测失败) —— 有磁盘不足的风险  ⚠⚠⚠\033[0m"
                _bad=1
                continue
                ;;
        esac
        _total_gb=$(( _total_kb / 1048576 ))
        _avail_gb=0
        case "${_avail_kb:-}" in ''|*[!0-9]*) : ;; *) _avail_gb=$(( _avail_kb / 1048576 )) ;; esac
        if [ "${_total_kb}" -lt $(( _min * 1024 * 1024 )) ]; then
            echo -e "\033[41m\033[97m ⚠⚠⚠  local-path 条件不满足: ${_hn} 根盘容量 ${_total_gb}GiB(可用 ${_avail_gb}GiB) < ${_min}GiB —— 有磁盘不足的风险  ⚠⚠⚠\033[0m"
            _bad=1
        else
            say "  local-path 根盘容量检查通过: ${_hn} 根盘 ${_total_gb}GiB(可用 ${_avail_gb}GiB) >= ${_min}GiB"
        fi
    done
    return "${_bad}"
}

# ceph_apply_fallback_decision
# 返回: 0=无需回退/条件具备; 10=已回退 local-path; 1=条件不足且回退关闭(硬失败)
# 说明: 仅改**本次运行**的 CEPH_MODE/registry 后端, 不写回 cluster.conf。
ceph_apply_fallback_decision() {
    [ "${CEPH_MODE:-internal}" != "none" ] || return 0
    local _orig="${CEPH_MODE}" _miss="" _fallback _chk_rc=0
    _fallback="$(ceph_norm_bool "${CEPH_FALLBACK_TO_LOCALPATH:-true}")"
    _miss="$(ceph_installable_check --probe 2>/dev/null)" || _chk_rc=$?
    # rc=0 才算具备; rc!=0 即使输出为空也按"条件不足"处理(防御探测函数漏输出)
    [ "${_chk_rc}" = "0" ] && return 0
    [ -n "${_miss}" ] || _miss="条件探测未通过(原因未知, 见上方日志)"
    echo ""
    # 黄底黑字(33/30): 回退 local-path 是**降级运行**不是致命错误 —— 红色会让人误读为
    # 部署失败(2026-12-07 用户口径); fallback 关闭的中止分支才是硬失败, 保留红底。
    if [ "${_fallback}" = "true" ]; then
        echo -e "\033[43m\033[30m================================================================================\033[0m"
        echo -e "\033[43m\033[30m ⚠⚠⚠  Ceph 安装条件不足 → 自动回退 local-path(CEPH_MODE=${_orig})  ⚠⚠⚠\033[0m"
        echo -e "\033[43m\033[30m   不满足项: ${_miss}\033[0m"
        echo -e "\033[43m\033[30m   本次运行改为: CEPH_MODE=none, registry 后端 local-path, 启用 local-path-provisioner\033[0m"
        echo -e "\033[43m\033[30m   条件备齐后把 cluster.conf 改回 CEPH_MODE=${_orig} 重跑即可\033[0m"
        echo -e "\033[43m\033[30m================================================================================\033[0m"
    else
        echo -e "\033[41m\033[97m================================================================================\033[0m"
        echo -e "\033[41m\033[97m ⚠⚠⚠  Ceph 安装条件不足且 CEPH_FALLBACK_TO_LOCALPATH=false → 中止  ⚠⚠⚠\033[0m"
        echo -e "\033[41m\033[97m   不满足项: ${_miss}\033[0m"
        echo -e "\033[41m\033[97m================================================================================\033[0m"
    fi
    if [ "${_fallback}" != "true" ]; then
        err "Ceph 条件不足; 修复上述项, 或设 CEPH_FALLBACK_TO_LOCALPATH=true 允许回退"
        return 1
    fi
    CEPH_MODE="none"
    CEPHFS_ENABLED="false"
    CEPH_RGW_ENABLED="false"
    CEPHFS_MOUNT_ENABLED="false"
    REGISTRY_STORAGE_CLASS="local-path"
    LOCAL_PATH_ENABLED="true"
    CUBESTACK_CEPH_FALLBACK=1
    export CEPH_MODE CEPHFS_ENABLED CEPH_RGW_ENABLED CEPHFS_MOUNT_ENABLED \
           REGISTRY_STORAGE_CLASS LOCAL_PATH_ENABLED CUBESTACK_CEPH_FALLBACK
    # 回退 local-path 前检查根盘容量: < LOCAL_PATH_MIN_ROOT_DISK_GB(默认 200GiB) 红底警告
    # "不满足条件 / 有磁盘不足的风险"; 只告警不阻断(回退是最后可用存储方案)。
    if [ "${CUBESTACK_LOCALPATH_ROOT_DISK_CHECKED:-0}" != "1" ]; then
        localpath_check_root_disk || true
        CUBESTACK_LOCALPATH_ROOT_DISK_CHECKED=1
        export CUBESTACK_LOCALPATH_ROOT_DISK_CHECKED
    fi
    return 10
}

# ---------------- 指定节点过滤(--only) ----------------
# 仅在 ONLY_HOSTS(逗号分隔, 由 deploy-cluster.sh --only 收集)非空时过滤
# --only 过滤: 支持全名精确匹配或短名后缀匹配
# (如 --only worker02 可匹配 cubestack-k8s-worker02)
node_matches() {
    [ -z "${ONLY_HOSTS:-}" ] && return 0
    local h
    for h in ${ONLY_HOSTS//,/ }; do
        [ "$h" = "$1" ] && return 0
        case "$1" in
            *"-${h}") return 0 ;;   # 短名后缀: cubestack-k8s-worker02 匹配 worker02
        esac
    done
    return 1
}

# SSH 端口探测(免认证,仅确认就绪)
ssh_port_open() { timeout 3 bash -c "echo > /dev/tcp/$1/22" 2>/dev/null; }

# ---------------- SSH 免密提前就绪(任何安装预检之前) ----------------
# 用户口径(2026-11-17):
#   ① 若已能免密登录, 优先复用用户默认 ~/.ssh/id_rsa —— 仅当 SSH_KEY_DIR/SSH_KEY_NAME
#      仍是默认值(~/.ssh + cubestack_k8s)且 id_rsa 对 NODES **全部节点**验证通过;
#   ② 否则按现有方式: 生成/复用项目密钥(cubestack_k8s), 逐节点密码注入公钥;
#   ③ 必须在 Ceph 磁盘检测等安装预检之前完成, 且覆盖 NODES 全部节点
#      (--only 只影响后续模块, 不影响本次就绪检查)。
# 说明:
#   · 显式自定义 SSH_KEY_DIR / SSH_KEY_NAME 时**不做** id_rsa 自动探测(自定义配置优先);
#   · id_rsa 存在但未覆盖全部节点时**不会**注入它的公钥 —— 避免动用户个人密钥,
#     按当前方式回退到项目密钥;
#   · 成功后就地 export SSH_KEY_DIR/SSH_KEY_NAME, 并设置 CUBESTACK_SSH_KEY_* 运行时覆盖
#     (子工具 load_config 完成后应用, 防 cluster.conf 字面量把它覆盖回项目密钥)。
# 返回: 0=全部节点免密就绪; 1=存在无法免密且无密码可注入的节点(调用方应在预检前中止)
ensure_node_ssh_access() {
    local default_dir="${HOME}/.ssh" default_name="cubestack_k8s"
    local key_dir key_name key key_label reason explicit=0 line host ip user pw failed=0 all_ok=1 _out

    [ -n "${NODES[*]:-}" ] || { err "cluster.conf NODES 为空, 无法配置 SSH 免密"; return 1; }

    key_dir="${SSH_KEY_DIR:-${default_dir}}"
    key_name="${SSH_KEY_NAME:-${default_name}}"
    # 非默认 dir/name = 显式自定义 → 自定义优先, 不探测 id_rsa
    [ "${key_dir}" != "${default_dir}" ] && explicit=1
    [ "${key_name}" != "${default_name}" ] && explicit=1
    reason="未检测到默认 ~/.ssh/id_rsa"
    [ "${explicit}" = "1" ] && reason="使用显式自定义密钥配置(SSH_KEY_DIR/SSH_KEY_NAME)"
    [ "${explicit}" = "0" ] && [ -f "${default_dir}/id_rsa" ] && reason="默认 ~/.ssh/id_rsa 未覆盖全部节点"

    # ① 默认 ~/.ssh/id_rsa 已可免密 → 全节点复用, 不改动任何节点
    if [ "${explicit}" = "0" ] && [ -f "${default_dir}/id_rsa" ]; then
        for line in "${NODES[@]:-}"; do
            [ -z "${line}" ] && continue
            node_parse "${line}"
            case "${NODE_ROLE}" in master|worker) ;; *) continue ;; esac
            [ -n "${NODE_IP}" ] || continue
            if ! ssh -i "${default_dir}/id_rsa" -F /dev/null -o IdentitiesOnly=yes \
                    -o BatchMode=yes ${SSH_OPTS} -o ConnectTimeout=8 \
                    "${NODE_USER}@${NODE_IP}" true 2>/dev/null; then
                all_ok=0
                break
            fi
        done
        if [ "${all_ok}" = "1" ]; then
            SSH_KEY_DIR="${default_dir}"
            SSH_KEY_NAME="id_rsa"
            export SSH_KEY_DIR SSH_KEY_NAME
            # 运行时覆盖: 子工具 load_config 完成后再应用(防 cluster.conf 字面量覆盖回项目密钥)
            CUBESTACK_SSH_KEY_DIR="${default_dir}"
            CUBESTACK_SSH_KEY_NAME="id_rsa"
            export CUBESTACK_SSH_KEY_DIR CUBESTACK_SSH_KEY_NAME
            key_label="${SSH_KEY_NAME}"
            for line in "${NODES[@]:-}"; do
                [ -z "${line}" ] && continue
                node_parse "${line}"
                case "${NODE_ROLE}" in master|worker) ;; *) continue ;; esac
                [ -n "${NODE_IP}" ] || continue
                ok "  ${NODE_HOSTNAME:-${NODE_IP}}(${NODE_IP}, user=${NODE_USER}) 免密设置成功(key: ${key_label}, 复用默认密钥)"
            done
            ok "SSH 免密登录设置成功(NODES 全部节点; key: ${key_label})"
            NODE_SSH_READY=1   # 供同进程的 ensure_cluster_access 跳过重复配置
            return 0
        fi
    fi

    # ② 项目/自定义密钥: 生成(幂等) + 逐节点密钥验证/密码注入
    SSH_KEY_DIR="${key_dir}"
    SSH_KEY_NAME="${key_name}"
    export SSH_KEY_DIR SSH_KEY_NAME
    # 运行时覆盖: 与父进程实际选用的密钥保持一致(子工具 load_config 后应用)
    CUBESTACK_SSH_KEY_DIR="${key_dir}"
    CUBESTACK_SSH_KEY_NAME="${key_name}"
    export CUBESTACK_SSH_KEY_DIR CUBESTACK_SSH_KEY_NAME
    key="${SSH_KEY_DIR}/${SSH_KEY_NAME}"
    key_label="${SSH_KEY_NAME}"   # 日志只展示 key 文件名, 不展示完整路径/密码/公钥内容
    say "SSH 免密登录配置: 使用密钥 ${key_label}(${reason})"
    LOG_VERBOSE=0 bash "${REPO_ROOT}/deployments/scripts/tools/node/gen-ssh-key.sh" --quiet \
        || { err "生成 SSH 密钥失败: ${key}"; return 1; }

    for line in "${NODES[@]:-}"; do
        [ -z "${line}" ] && continue
        node_parse "${line}"
        case "${NODE_ROLE}" in master|worker) ;; *) continue ;; esac
        [ -n "${NODE_IP}" ] || continue
        host="${NODE_HOSTNAME:-${NODE_IP}}"; ip="${NODE_IP}"; user="${NODE_USER}"; pw="${NODE_PW:-}"
        say "  ${host}(${ip}, user=${user}) 配置免密 ..."
        # 捕获工具输出: 成功时只打印本节点成功提示(不显示 key/密码/公钥内容), 失败时展开诊断。
        if _out="$(LOG_VERBOSE=0 SSH_DEFAULT_PASSWORD="${pw}" \
            bash "${REPO_ROOT}/deployments/scripts/tools/node/setup-passwordless.sh" "${ip}" "${user}" 2>&1)"; then
            ok "  ${host}(${ip}, user=${user}) 免密设置成功(key: ${key_label})"
        else
            err "  SSH 免密配置失败: ${host}(${ip}, user=${user})"
            printf '%s\n' "${_out}" | sed 's/^/    /' >&2
            failed=1
        fi
    done
    if [ "${failed}" -ne 0 ]; then
        err "SSH 免密未全部就绪 —— 已在安装预检之前中止"
        err "  处置: 核对 cluster.conf NODES 的密码 / sshd 密码登录开关, 或预先配置好 ~/.ssh/id_rsa"
        return 1
    fi
    ok "SSH 免密登录设置成功(NODES 全部节点; key: ${key_label})"
    NODE_SSH_READY=1   # 供同进程的 ensure_cluster_access 跳过重复配置
    return 0
}

# ---------------- IP / CIDR 工具 ----------------
ip2int() { local a b c d; IFS=. read -r a b c d <<<"$1"; echo $(( (a<<24) + (b<<16) + (c<<8) + d )); }
int2ip() { local n=$1; echo "$(( (n>>24)&255 )).$(( (n>>16)&255 )).$(( (n>>8)&255 )).$(( n&255 ))"; }
mask2int() { local n=0 p; for p in $(echo "$1" | tr '.' ' '); do n=$(( (n<<8) | p )); done; echo $(( n & 0xFFFFFFFF )); }
# <IP> <CIDR> → 退出码 0=在网段内
cidr_contains() {
    local net="${2%%/*}" prefix="${2#*/}" ip_int net_int mask
    ip_int=$(ip2int "$1"); net_int=$(ip2int "$net")
    mask=$(( (0xFFFFFFFF << (32 - prefix)) & 0xFFFFFFFF ))
    [ $(( ip_int & mask )) -eq $(( net_int & mask )) ]
}

# ---------------- kube-vip: API Server VIP 推导与校验 ----------------
# 详见 docs/kube-vip-api-ha.md。关键约束(任一违反都是确定性故障, 故为硬失败):
#   (原 ① HAPROXY_ENABLED/KEEPALIVED_ENABLED 互斥已随该方案整块移除, 2026-10-14)
#   ② VIP 不得落在 METALLB_POOL 内 —— 否则 MetalLB 可能把同一个 IP 分配给某个 Service, 抢走控制平面入口
#   ③ VIP 不得等于任一节点 IP —— 会与真实网卡地址冲突(ARP 打架)

# <IP> → 退出码 0=落在 METALLB_POOL 内(支持 起止区间 / CIDR / 单地址; 留空视为不冲突)
metallb_pool_contains() {
    local ip="$1" pool="${METALLB_POOL:-}"
    [ -n "${pool}" ] || return 1
    local ipint lo hi
    ipint=$(ip2int "${ip}")
    case "${pool}" in
        *-*)
            lo=$(ip2int "${pool%%-*}"); hi=$(ip2int "${pool##*-}")
            [ "${ipint}" -ge "${lo}" ] && [ "${ipint}" -le "${hi}" ]
            ;;
        */*) cidr_contains "${ip}" "${pool}" ;;
        *)   [ "$(ip2int "${pool}")" -eq "${ipint}" ] ;;
    esac
}

# 由节点主机名反查其 IP(供 SSH/端口探测复用)。
# ⚠ 必须用 IP 而不是主机名去做 SSH: 部署容器里通常没有各节点的 /etc/hosts 解析,
#   用主机名会**静默连不上**(stderr 被丢弃时尤其难查)。09_kube_vip 曾因此误报镜像缺失。
# 用法: ip="$(node_ip_by_hostname node-1-147)"
node_ip_by_hostname() {
    local want="$1" line
    [ -n "${want}" ] || return 1
    for line in "${NODES[@]:-}"; do
        [ -z "${line}" ] && continue
        node_parse "${line}"
        if [ "${NODE_HOSTNAME}" = "${want}" ] && [ -n "${NODE_IP}" ]; then
            printf '%s' "${NODE_IP}"
            return 0
        fi
    done
    return 1
}

# 收集全部 master 主机名(空格分隔; 供逐台 SSH 探测复用)
# ⚠ 用显式 if 而非 `A && B && printf`: 后者在条件不成立时整条返回 1, 在 set -e 下
# 会让 `X=$(master_hosts)` 这种命令替换**静默中止调用方**(09_kube_vip 曾因此死掉)。
master_hosts() {
    local line
    for line in "${NODES[@]:-}"; do
        [ -z "${line}" ] && continue
        node_parse "${line}"
        if [ "${NODE_ROLE}" = "master" ] && [ -n "${NODE_HOSTNAME}" ]; then
            printf '%s ' "${NODE_HOSTNAME}"
        fi
    done
    return 0
}

# 收集全部 master 的 **IP**(空格分隔; 供逐台 SSH 探测复用)
#
# ⚠ 与 master_hosts 的分工(2026-09-28 实机事故, 别再混用):
#   · master_hosts 给的是**主机名** —— 只可用于"要名字"的场合(如 vip_nodename);
#   · **凡是要 SSH 的场合必须用本函数(IP)** —— 部署容器里通常没有节点名的 /etc/hosts 解析
#     (`getent hosts node-3-28` 实测失败), 拿主机名 SSH 会**静默连不上**, 而调用方常把
#     "连不上"当成"条件不成立": kube_vip_is_bound 曾因此恒判"VIP 未绑定" ⇒ api_entry_ip()
#     永远回落首个 master ⇒ 宿主机与全部节点的 k8s-api.cubestack.io 都指向单点 Master,
#     kube-vip 白装(实机: VIP 192.0.2.240 明明已绑在 node-3-28, 判定却说"未绑定")。
#   08/09 两个 kube-vip 模块早就是这么做的(node_ip_by_hostname 转 IP 再 SSH), 这里补齐。
master_ips() {
    local line
    for line in "${NODES[@]:-}"; do
        [ -z "${line}" ] && continue
        node_parse "${line}"
        if [ "${NODE_ROLE}" = "master" ] && [ -n "${NODE_IP}" ]; then
            printf '%s ' "${NODE_IP}"
        fi
    done
    return 0
}

# 收集全部节点 IP(空格分隔; 供 VIP 冲突判定复用)
all_node_ips() {
    local line
    for line in "${NODES[@]:-}"; do
        [ -z "${line}" ] && continue
        node_parse "${line}"
        if [ -n "${NODE_IP}" ]; then
            printf '%s ' "${NODE_IP}"
        fi
    done
    return 0
}

# 静态校验(无网络交互): kube-vip 开关与取值的一致性
# 硬失败项直接 err+exit 1; 通过则返回 0
# 用法: kube_vip_validate_config || exit 1   (须已 load_config)
kube_vip_validate_config() {
    # 入口来源互斥(external ↔ kube-vip / HAProxy+KA / 非法 IPv4)先行 —— 放在早退**之前**,
    # 否则 KUBE_VIP_ENABLED≠true 时直接 return 0, external 的几项就永远验不到。
    api_entry_validate_config || return 1

    # ⚠ 2026-09-28 rebase 取舍: 这里的兜底默认取 main 的 `false`(9832975 已把 kube-vip 默认
    #   翻成关, 全仓 11 处一起翻); api-ha 分支那版 `:-true` 是翻之前的写法, 不能照搬。
    [ "${KUBE_VIP_ENABLED:-false}" = "true" ] || return 0

    local vip="${K8S_API_VIP:-}"

    # ② VIP 不在 MetalLB 池内
    if [ -n "${vip}" ] && metallb_pool_contains "${vip}"; then
        err "K8S_API_VIP=${vip} 落在 METALLB_POOL=${METALLB_POOL} 内 —— MetalLB 可能把该地址分配给"
        err "某个 LoadBalancer Service, 直接抢走 API 控制平面入口。请改用池外地址。"
        return 1
    fi

    # ③ VIP 不等于任一节点 IP
    if [ -n "${vip}" ]; then
        local _ips _ip
        _ips="$(all_node_ips)"
        for _ip in ${_ips}; do
            if [ "${_ip}" = "${vip}" ]; then
                err "K8S_API_VIP=${vip} 与节点 IP 冲突(节点 IP 不能同时作 VIP: ARP 会打架)"
                return 1
            fi
        done
    fi

    # ④ master 数量(单 master 无高可用可言, 但不算错误 —— 只提示)
    local _master_count=0 _line
    for _line in "${NODES[@]:-}"; do
        [ -z "${_line}" ] && continue
        node_parse "${_line}"
        [ "${NODE_ROLE}" = "master" ] && _master_count=$((_master_count + 1))
    done
    if [ "${_master_count}" -lt 3 ]; then
        warn "kube-vip 已启用但仅 ${_master_count} 台 master —— VIP 只能在现存 master 之间漂移,"
        warn "少于 3 台时无真正的多数派容错(建议 3 台及以上)"
    fi

    # ⑤ 本地代理: 旧开关 KUBE_VIP_LOCAL_PROXY 已并入 API_LOCAL_LB_ENABLED, 本方案起**真正生效**
    #    (实现路径 = 摘掉 all.yml 的 loadbalancer_apiserver 块, 让上游按 localhost 分支分派,
    #     见 docs/api-ha/04-decision.md §2 与 sync-kubespray-config.sh 的模式分派)
    if bool_is_true "${KUBE_VIP_LOCAL_PROXY:-false}" && [ -n "${API_LOCAL_LB_ENABLED:-}" ] \
       && ! bool_is_true "${API_LOCAL_LB_ENABLED}"; then
        err "KUBE_VIP_LOCAL_PROXY=true 但 API_LOCAL_LB_ENABLED=false —— 两个开关冲突, 请只留一个"
        return 1
    fi
    return 0
}

# 读取 all.yml 里当前已生效的 API 入口地址(loadbalancer_apiserver.address) —— **只读库存事实, 不回退**。
# 用途: 让 VIP 在多次运行间保持稳定(复用逻辑在 kube_vip_derive 第 2 步)。
# ⚠ 语义必须保持**窄**(读不到就输出空串): 另两个消费者把它当"库存里当前生效的入口"用,
#   一旦它在读不到时伪造出一个值, 这两处安全判定都会 fail-open —— 要回退请下沉到 kube_vip_derive:
#     · modules/02_k8s/09_kube_vip.sh#kube_vip_cleanup 清理护栏: 入口"非空且非节点 IP"即拒绝清理,
#       伪造值会让"明明没有入口"的集群永远清不掉 kube-vip(而它给的解法在本地代理模式下也走不通)
#     · modules/02_k8s/06_k8s_deploy.sh 阶段二切换确认门: _KV_OLD==_KV_VIP 会**静默跳过**红底倒计时
# 用法: cur="$(kube_vip_current_entry)"   (无库存/读不到时输出空串)
kube_vip_current_entry() {
    local all_yml="${KUBESPRAY_INV_DIR:-${REPO_ROOT}/deployments/kubespray/inventory/cubestack-cluster}/group_vars/all/all.yml"
    [ -f "${all_yml}" ] || return 0
    awk '/^loadbalancer_apiserver:/{f=1; next} f && /^[[:space:]]+address:/{print $2; exit}' "${all_yml}" 2>/dev/null
}

# 读取 inventory 里记录的 kube-vip VIP(addons.yml 的 kube_vip_address)
# 用途: 关闭态清理时的"阶段二"判定 —— 若 API 入口仍指向这个地址, 就绝不能删 manifest。
# ⚠ 这个键与 kube_vip_enabled 开关**无关**(它只喂 apiserver 证书 SAN), 所以关闭态下它依然在,
#   正好可以当"这台集群的 VIP 是哪个"的记录来用。
# 用法: vip="$(kube_vip_recorded_address)"   (无库存/读不到时输出空串)
kube_vip_recorded_address() {
    local addons="${KUBESPRAY_INV_DIR:-${REPO_ROOT}/deployments/kubespray/inventory/cubestack-cluster}/group_vars/k8s_cluster/addons.yml"
    [ -f "${addons}" ] || return 0
    awk '/^kube_vip_address:/{print $2; exit}' "${addons}" 2>/dev/null
}

# VIp 是否是一个"可以当 VIP 用"的候选(排掉节点自身 IP 与 MetalLB 池内地址)
# 用法: kube_vip_is_viable_candidate <ip>
kube_vip_is_viable_candidate() {
    local ip="$1" _ip
    [ -n "${ip}" ] || return 1
    for _ip in $(all_node_ips); do [ "${_ip}" = "${ip}" ] && return 1; done
    metallb_pool_contains "${ip}" && return 1
    return 0
}

# VIP 自动推导: 在各 master 上探测, 找同网段的空闲地址
# 判定"空闲" = ICMP 无应答(地址真的没被占) 且 6443 端口连不上(不是别的集群的 API VIP)
# ⚠ 探测必须在各 master 上经 SSH 执行 —— 部署机不一定有到节点网段的路由, 从部署机探测会把
#   "路由不通"误判成"地址空闲", 这比不探测更危险(会把别人的 IP 当 VIP 用)。
# 推导顺序(确保幂等): 已写入 all.yml 的地址 > K8S_API_VIP / APISERVER_ADDRESS 显式值 > 从 .210 起探测
# ⚠ "复用 all.yml 现值"有个陷阱: 存量集群首跑时现值是 master01 —— 那是**节点 IP**, 不是 VIP。
#   若照抄会得到"VIP = master01"这种自相矛盾的配置(等于让 kube-vip 去抢一个真实节点地址),
#   且阶段判定会短路成"已切换"。故复用时必须过 kube_vip_is_viable_candidate 校验。
# 用法: vip="$(kube_vip_derive)" || exit 1     (输出推导出的 VIP; 失败 err 并返回 1)
kube_vip_derive() {
    local node_ips; node_ips="$(all_node_ips)"
    local m1; m1="$(first_master_ip)" || { err "无 master 节点, 无法推导 VIP"; return 1; }
    local base="${m1%.*}" ssh_key="${SSH_KEY_DIR:-${HOME}/.ssh}/${SSH_KEY_NAME:-cubestack_k8s}"

    # 探测器(在目标机上执行): 0 = 该地址空闲
    #   -c1 -W1   : ICMP 一次, 最多等 1s
    #   /dev/tcp  : bash 内建 TCP 连接, 1s 超时(节点上不保证装了 nc)
    local probe='
        ip="__IP__"
        ping -c1 -W1 "$ip" >/dev/null 2>&1 && exit 1
        timeout 1 bash -c "echo > /dev/tcp/$ip/6443" 2>/dev/null && exit 1
        exit 0'

    # 候选地址是否可用(排除节点 IP / MetalLB 池 / 被占用)
    _kube_vip_candidate_free() {
        local ip="$1" _ip
        for _ip in ${node_ips}; do [ "${_ip}" = "${ip}" ] && return 1; done
        metallb_pool_contains "${ip}" && return 1
        local _host _u
        # ★ IP 而非主机名(同上): 容器解析不了节点名 ⇒ 拿主机名 SSH 恒失败 ⇒ 会把每个候选地址
        #   都误判成"被占用" ⇒ VIP 自动推导失效(显式 K8S_API_VIP 不受影响)
        for _host in $(master_ips); do
            _u="$(ssh_user_for_ip "${_host}")"
            ssh -i "${ssh_key}" -o BatchMode=yes ${SSH_OPTS} -o ConnectTimeout=8 \
                "${_u}@${_host}" "${probe//__IP__/${ip}}" >/dev/null 2>&1 || return 1
        done
        return 0
    }

    # 1) 显式指定优先(cluster.conf K8S_API_VIP; APISERVER_ADDRESS 仅作兼容兜底)
    local seed="${K8S_API_VIP:-}"
    [ -n "${seed}" ] || seed="$(nonnumeric_entry "${KUBESPRAY_INV_DIR:-${REPO_ROOT}/deployments/kubespray/inventory/cubestack-cluster}/group_vars/all/all.yml" 2>/dev/null || true)"
    if [ -z "${seed}" ] && [ "${KUBE_VIP_SWITCH_CONFIRMED:-0}" != "1" ]; then
        # 阶段一里 APISERVER_ADDRESS 常被显式设成第一个 master(用于固定入口)—— 那不是 VIP, 不能当种子
        seed=""
    fi
    if [ -n "${seed}" ]; then emit_ip "${seed}" || return 1; return 0; fi

    # 2) 库存里已有**可当 VIP 用**的地址 —— 直接复用(保证幂等, 不因重跑而漂移)
    #    ⚠ 不再因 KUBE_VIP_SWITCH_CONFIRMED=1 跳过复用: 那会退回第 3 步的逐地址探测, 而
    #      **当前已绑定的 VIP 在探测口径里恰恰是"被占用"** → 每确认一次就换一个地址(VIP 漂移, 见 R8)。
    #      "要换地址"的诉求由第 1 步的显式 K8S_API_VIP 承担, 不需要在这里重新推导。
    local cur; cur="$(kube_vip_current_entry)"
    # 本地代理模式下 all.yml 的 loadbalancer_apiserver 块保持注释 → 回退到 addons.yml 记录值,
    # 让 VIP 在多次运行间保持稳定(不因重跑漂移)。⚠ **只在这一步回退**:
    # kube_vip_current_entry 的其它消费者(清理护栏/切换确认门)需要它保持"all.yml 事实"的窄语义。
    [ -n "${cur}" ] || cur="$(kube_vip_recorded_address)"
    if [ -n "${cur}" ]; then
        if kube_vip_is_viable_candidate "${cur}"; then
            vlog "沿用已生效的 API 入口地址: ${cur}"
            emit_ip "${cur}" || return 1; return 0
        fi
        vlog "当前入口 ${cur} 不是可用 VIP(节点 IP 或落在 MetalLB 池内)→ 重新推导"
    fi

    # 3) 自动探测: 从 K8S_API_VIP_START(默认 210)到 .254
    local start="${K8S_API_VIP_START:-210}"
    # ⚠ >&2: 本函数是值函数(返回值走 stdout), 进度提示绝不能混进 $(...) 的捕获结果
    say "推导 API VIP(起于 ${base}.${start}, 逐个探测直至 .254)..." >&2
    local i ip
    for i in $(seq "${start}" 254); do
        ip="${base}.${i}"
        if _kube_vip_candidate_free "${ip}"; then
            vlog "VIP 候选 ${ip} 空闲(已排除节点 IP 与 MetalLB 池)"
            emit_ip "${ip}" || return 1; return 0
        fi
    done

    err "在 ${base}.${start}-${base}.254 范围内未找到空闲 VIP(全部被占用/被排除)"
    err "请在 ${CLUSTER_CONF} 显式指定 K8S_API_VIP=<同网段空闲地址>"
    return 1
}

# 探测: 集群是否已经在运行(首个 master 上能列出 Node)。
# 用途: kube_vip 模块的前置自检 —— 它需要一个已存在的集群才能动手(VIP 是给 API 用的)。
# 用法: if is_cluster_live; then ... fi     (探测失败一律视为"未运行")
is_cluster_live() {
    local m1; m1="$(first_master_ip)" || return 1
    local ssh_key="${SSH_KEY_DIR:-${HOME}/.ssh}/${SSH_KEY_NAME:-cubestack_k8s}"
    local _user; _user="$(ssh_user_for_ip "${m1}")"
    ssh -i "${ssh_key}" -o BatchMode=yes ${SSH_OPTS} -o ConnectTimeout=8 "${_user}@${m1}" \
        "command -v kubectl >/dev/null 2>&1 && sudo kubectl --kubeconfig=/etc/kubernetes/admin.conf get nodes -o name 2>/dev/null | head -1" \
        2>/dev/null | grep -q .
}

# 探测: VIP 是否已真实绑定在某台 master 的网卡上(kube-vip 已就位)。
# ⚠ 必须经 SSH 在各 master 上探测: 部署机不一定有到节点网段的路由, 从部署机探测会把"路由不通"
#   误判成"VIP 未就绪" —— 而对存量集群来说, 这个误判会让切换被无谓拦停(fail-closed 方向是对的,
#   但会一直卡住)。用路由表查法(ip route get)而非 ping: 不需要 ICMP 可达, 只看本机是否持有该地址。
# 用法: if kube_vip_is_bound "<VIP>"; then ... fi
kube_vip_is_bound() {
    local vip="${1:-}"
    [ -n "${vip}" ] || return 1
    local ssh_key="${SSH_KEY_DIR:-${HOME}/.ssh}/${SSH_KEY_NAME:-cubestack_k8s}"
    local _host _user
    # ★ 用 master_ips() 而非 master_hosts(): 部署容器解析不了节点名, 拿主机名 SSH 会静默失败
    #   —— 那时本函数**恒返回 1("VIP 未绑定")**, 哪怕 VIP 明明已绑(2026-09-28 实机, 见 master_ips 注释)
    for _host in $(master_ips); do
        _user="$(ssh_user_for_ip "${_host}")"
        if ssh -i "${ssh_key}" -o BatchMode=yes ${SSH_OPTS} -o ConnectTimeout=8 "${_user}@${_host}" \
               "ip route get '${vip}' 2>/dev/null | grep -q 'local ${vip} '" 2>/dev/null; then
            vlog "VIP ${vip} 已绑定在 ${_host}"
            return 0
        fi
    done
    return 1
}

# API 入口地址(**域名解析专用**)= kube-vip 已绑 → VIP; 否则第一个 master。
#
# ⚠ 与 API_IP 的分工, 二者**不可互换**:
#   API_IP        = "一个能通 NodePort 的**节点** IP", 恒为首个 master。registry 的 containerd
#                   mirror(`http://${REGISTRY_IP:-${API_IP}}:${REGISTRY_NODEPORT}`; REGISTRY_IP
#                   显式指定时按配置, 缺省回退该节点 IP)与 setup-api-expose 的 DNAT 判定都依赖
#                   "这是一台真实节点"。若用 VIP 会坏两处:
#                     ① VIP 不代理 NodePort → 扩容的新节点拉不到 registry 镜像;
#                     ② 宿主机被装一条 `DNAT VIP:6443 → master01:6443`, 把 kube-vip 的高可用打回单点。
#   API_ENTRY_IP  = "集群 API 该从哪个地址进" —— /etc/hosts 里 API_DOMAIN 的解析、kubeconfig 用。
#                   本函数只服务后者; 写域名的调用点用它, 其余一律继续用 API_IP。
#
# 判据与两阶段切换同款(见 kube_vip_resolve_target): **VIP 此刻是否真的绑上了**。
#   VIP 已绑 → 用 VIP(域名真正指向高可用入口)
#   VIP 未绑 → 首个 master —— 全新集群首次部署时 kube-vip 还没起来(k8s_hosts 早于 k8s_deploy),
#              此时指向 VIP 等于指向一个空地址, 会把首次部署自己搞挂。
#
# 成本: kube_vip_is_bound 要 SSH 逐台 master 探测, 故本函数**不进 load_config 热路径**,
#   由调用方按需调用 + 一次运行内缓存。且只对"已知的 VIP"(K8S_API_VIP 或库存记录)探测 ——
#   不做候选地址扫描(那是 kube_vip_derive 的活, 代价高, 属安装期行为)。
# 用法: API_ENTRY_IP="$(api_entry_ip)" || exit 1
api_entry_ip() {
    [ -n "${API_ENTRY_IP_CACHE:-}" ] && { printf '%s' "${API_ENTRY_IP_CACHE}"; return 0; }
    local m1; m1="$(first_master_ip)" || return 1
    local entry="${API_ENTRY_IP:-}"          # cluster.conf 显式设置优先

    if [ -z "${entry}" ] && bool_is_true "${KUBE_VIP_ENABLED:-false}"; then
        local vip="${K8S_API_VIP:-}"
        [ -n "${vip}" ] || vip="$(kube_vip_recorded_address)"
        # 排除自相矛盾的配置(VIP 实为节点 IP / 落在 MetalLB 池内)后才值得去探测
        if [ -n "${vip}" ] && [ "${vip}" != "${m1}" ] \
           && kube_vip_is_viable_candidate "${vip}" \
           && kube_vip_is_bound "${vip}"; then
            entry="${vip}"
        elif [ -n "${vip}" ]; then
            vlog "API 域名: VIP ${vip} 未绑定 → 仍指向首个 master ${m1}(未绑定时指向 VIP 等于指向空地址)"
        fi
    fi

    API_ENTRY_IP_CACHE="${entry:-${m1}}"
    printf '%s' "${API_ENTRY_IP_CACHE}"
}

# 阶段判定: 决定本次运行 API 入口地址取什么值(两阶段切换的核心, 见 docs/kube-vip-api-ha.md 第 7 节)
# 输出: 要写入 all.yml 的 loadbalancer_apiserver.address; 同时设置 API_ENTRY_PHASE(0/1/2)
#
#   与"集群是不是新建"无关, 只看一件事: **VIP 此刻是否已经真的绑上了**。
#   原因是 kubespray 的时序: 写 /etc/hosts 的任务(历史: preinstall 角色的 0090-etchosts.yml ——
#   **v2.32 树已删除该任务**, 现由本仓库 modules/02_k8s/03_k8s_hosts.sh 写)与拉起 kube-vip 的
#   kubernetes/node 角色之间隔着 etcd 安装;收编后 kube-vip 清单更早落盘、但**绑定完成**仍晚于 hosts 写入。
#   所以无论新建还是存量, 只要 VIP 还没绑, 把入口指向 VIP 就等于指向一个不存在的地址。
#
#   VIP 未绑 → 阶段一: 写 master01(既有行为, 零风险); 本轮的唯一产出是让 kube-vip 就位
#   VIP 已绑 → 阶段二: 写 VIP(切换入口)
#
# ★ 阶段怎么取(2026-09-24 修): 调用方通常写成 `api_addr="$(kube_vip_resolve_target)"` —— 而
#   **命令替换是子 shell**: 函数里 `API_ENTRY_PHASE=` 的赋值**回不到调用方**(2026-09-22 已知未修)。
#   后果不是"少个变量", 而是**"切到 VIP 需人工确认"那道 fail-closed 护栏静默失效**(阶段恒为
#   未设 → 护栏与"阶段二"分支永不成立), 地址却照样按 VIP 写下去。
#   所以阶段同时**落盘**, 调用方一律用 `api_entry_phase()` 回读:
#     api_addr="$(kube_vip_resolve_target)" || exit 1
#     phase="$(api_entry_phase)"          # ← 必须紧跟其后回读(别用丢失的 $API_ENTRY_PHASE)
API_ENTRY_PHASE_FILE="${API_ENTRY_PHASE_FILE:-${TMPDIR:-/tmp}/.cubestack-api-entry-phase}"

_api_entry_phase_set() {   # <0|1|2> 记录阶段(全局 + 落盘, 后者供子 shell 调用方回读)
    API_ENTRY_PHASE="$1"
    printf '%s' "$1" > "${API_ENTRY_PHASE_FILE}" 2>/dev/null || true
}

api_entry_phase() {        # → 回读最近一次 kube_vip_resolve_target 判定的阶段(取不到=0)
    local f="${API_ENTRY_PHASE_FILE}"
    if [ -s "${f}" ]; then cat "${f}"; else echo 0; fi
}

kube_vip_resolve_target() {
    _api_entry_phase_set 1

    # kube-vip 未启用 → 维持既有行为(第一个 master), 不引入任何新路径
    if [ "${KUBE_VIP_ENABLED:-false}" != "true" ]; then
        _api_entry_phase_set 0
        local _m; _m="$(first_master_ip)" || return 1
        emit_ip "${_m}" || return 1; return 0
    fi

    local vip; vip="$(kube_vip_derive)" || return 1
    local master01; master01="$(first_master_ip)" || return 1

    if [ "${vip}" = "${master01}" ]; then
        _api_entry_phase_set 0
        emit_ip "${master01}" || return 1; return 0
    fi

    if kube_vip_is_bound "${vip}"; then
        _api_entry_phase_set 2
        emit_ip "${vip}" || return 1; return 0
    fi

    vlog "VIP ${vip} 尚未绑定 → 阶段一(本轮仅就位 VIP, API 入口保持 ${master01})"
    emit_ip "${master01}" || return 1; return 0
}

# 布尔归一化(cluster.conf 里 true/1/yes/on 都算开) —— 与 sync-kubespray-config.sh 的 _bool 同语义
bool_is_true() { case "${1:-0}" in 1|true|yes|on) return 0;; *) return 1;; esac; }

# 严格布尔归一化(空白/大小写不敏感): 输出 true|false; 非法值返回 1(供需要校验非法配置的开关使用)。
bool_normalize() {
    local _v="${1:-}"
    _v="${_v//[[:space:]]/}"
    case "${_v,,}" in
        true|1|yes|on) printf 'true' ;;
        false|0|no|off) printf 'false' ;;
        *) return 1 ;;
    esac
}

# Operator-managed CubeStack auth 输入校验(config load 之后调用; 不访问集群)。
# 通过后导出可直接交给版本树 operator 模块的派生值:
#   CUBESTACK_AUTH_GATEWAY_PATH  ← Keycloak 外部 URL 的 path
#   CUBESTACK_AUTH_ISSUER        ← <URL>/realms/<realm>
# 说明: 实际创建 Secret / 设置 CubeStackCluster CR 属版本树私有平台模块; 本函数只做
#       installer 侧 fail-fast。CUBESTACK_AUTH_ENABLED=false 时保持空操作。
# 用法: auth_validate_config || exit 1
auth_validate_config() {
    local _enabled _keycloak_enabled _operator_enabled _cert_enabled _meta _url _path _issuer _realm
    if ! _enabled="$(bool_normalize "${CUBESTACK_AUTH_ENABLED:-false}")"; then
        err "CUBESTACK_AUTH_ENABLED 取值非法: ${CUBESTACK_AUTH_ENABLED:-<unset>}"
        err "  允许 true/false/1/0/yes/no/on/off"
        return 1
    fi
    CUBESTACK_AUTH_ENABLED="${_enabled}"
    export CUBESTACK_AUTH_ENABLED

    if ! bool_is_true "${CUBESTACK_AUTH_ENABLED}"; then
        return 0
    fi

    if ! _keycloak_enabled="$(bool_normalize "${KEYCLOAK_ENABLED:-false}")"; then
        err "KEYCLOAK_ENABLED 取值非法: ${KEYCLOAK_ENABLED:-<unset>}"
        err "  允许 true/false/1/0/yes/no/on/off"
        return 1
    fi
    if [ "${_keycloak_enabled}" = "true" ]; then
        err "KEYCLOAK_ENABLED=true 是旧 Keycloak 占位开关, 与 CUBESTACK_AUTH_ENABLED=true 互斥"
        err "  请关闭 KEYCLOAK_ENABLED; Keycloak 由 Operator-managed auth 组件交付"
        return 1
    fi

    if ! _operator_enabled="$(bool_normalize "${CUBESTACK_OPERATOR_ENABLED:-true}")"; then
        err "CUBESTACK_OPERATOR_ENABLED 取值非法: ${CUBESTACK_OPERATOR_ENABLED:-<unset>}"
        return 1
    fi
    CUBESTACK_OPERATOR_ENABLED="${_operator_enabled}"
    export CUBESTACK_OPERATOR_ENABLED
    if ! bool_is_true "${CUBESTACK_OPERATOR_ENABLED}"; then
        err "CUBESTACK_AUTH_ENABLED=true 需要 Operator (CUBESTACK_OPERATOR_ENABLED=true)"
        return 1
    fi

    if ! _cert_enabled="$(bool_normalize "${CERT_MANAGER_ENABLED:-true}")"; then
        err "CERT_MANAGER_ENABLED 取值非法: ${CERT_MANAGER_ENABLED:-<unset>}"
        return 1
    fi
    CERT_MANAGER_ENABLED="${_cert_enabled}"
    export CERT_MANAGER_ENABLED
    if ! bool_is_true "${CERT_MANAGER_ENABLED}"; then
        err "CUBESTACK_AUTH_ENABLED=true 需要 cert-manager (CERT_MANAGER_ENABLED=true)"
        err "  Gateway HTTPS 证书由 kubespray cert-manager addon 签发"
        return 1
    fi

    if ! _meta="$(python3 "${SCRIPT_DIR}/tools/k8s/validate-auth-config.py" \
        --url "${CUBESTACK_AUTH_EXTERNAL_URL:-}" \
        --realm "${CUBESTACK_AUTH_REALM:-cubestack}" \
        --proxy-trusted-addresses "${CUBESTACK_AUTH_PROXY_TRUSTED_ADDRESSES:-}")"; then
        return 1
    fi
    IFS=$'\t' read -r _url _path _issuer _realm <<<"${_meta}" || {
        err "认证配置校验结果异常(无法解析 validator 输出)"
        return 1
    }
    if [ -z "${_url}" ] || [ -z "${_path}" ] || [ -z "${_issuer}" ] || [ -z "${_realm}" ]; then
        err "认证配置校验结果不完整"
        return 1
    fi

    # validator 已把 URL/path/realm 规范化; 用同一份结果覆盖, 避免下游取值漂移。
    CUBESTACK_AUTH_EXTERNAL_URL="${_url}"
    CUBESTACK_AUTH_REALM="${_realm}"
    CUBESTACK_AUTH_GATEWAY_PATH="${_path}"
    CUBESTACK_AUTH_ISSUER="${_issuer}"
    export CUBESTACK_AUTH_EXTERNAL_URL CUBESTACK_AUTH_REALM CUBESTACK_AUTH_GATEWAY_PATH CUBESTACK_AUTH_ISSUER \
           CUBESTACK_AUTH_PROXY_TRUSTED_ADDRESSES
    return 0
}

# 版本树平台层配置加载顺序(与 54_platform_modules 适配层一致): cluster.conf 先, release.env 后,
# set -a 导出给私有层。本函数会改当前进程环境, 只应由适配器(需要导出给私有层)或
# platform_auth_preflight(在隔离 subshell 中)调用; 主流程不得直接调用, 以免覆盖已解析的
# CEPH_MODE 等配置。
# cluster.conf 可能含字面量 OFFLINE_FILES_ROOT/旧 release 路径; 重载时必须保留
# installer 已解析/选定的运行参数, 以当前 OFFLINE_FILES_ROOT 的目标版本树加载 release.env。
platform_layer_load_config() {
    local _name _rc=0
    local -a _protected=(
        OFFLINE_FILES_ROOT CUBESTACK_RELEASE CUBESTACK_RELEASE_ROOT CUBESTACK_OFFLINE_ROOT
        CUBESTACK_PLATFORM_MODULES_DIR CUBESTACK_EXTRA_MODULES_DIRS
        METAX_OFFLINE_DIR METAX_PKG_DIR CUBESTACK_OPERATOR_OFFLINE_DIR MULTUS_SAVE_DIR
        CNAO_SAVE_DIR NMSTATE_SAVE_DIR NVIDIA_GPU_OPERATOR_OFFLINE_DIR AMD_GPU_OPERATOR_OFFLINE_DIR
        RDMA_SAVE_DIR NETSHOOT_SAVE_DIR NETSHOOT_BASE_TAR MODEL_IMAGES_SAVE_DIR CEPH_IMAGE_DIR
    )
    local -A _protected_set=() _protected_value=()
    for _name in "${_protected[@]}"; do
        if [ -n "${!_name+x}" ]; then
            _protected_set["${_name}"]=1
            _protected_value["${_name}"]="${!_name}"
        else
            _protected_set["${_name}"]=0
        fi
    done

    set -a
    # shellcheck disable=SC1090
    if [ -f "${CLUSTER_CONF:-}" ]; then
        if source "${CLUSTER_CONF}"; then
            :
        else
            _rc=$?
            set +a
            return "${_rc}"
        fi
    fi
    # 恢复目标 release/离线根等运行参数, 防止 cluster.conf 字面量把 --release 选定的树切回旧版。
    for _name in "${_protected[@]}"; do
        if [ "${_protected_set[${_name}]:-0}" = "1" ]; then
            printf -v "${_name}" '%s' "${_protected_value[${_name}]}"
            export "${_name}"
        else
            unset "${_name}"
        fi
    done
    # release.env 必须来自当前选定的目标根(而不是 cluster.conf 覆盖后的旧路径)。
    if [ -n "${OFFLINE_FILES_ROOT:-}" ] && [ -f "${OFFLINE_FILES_ROOT}/release.env" ]; then
        # shellcheck disable=SC1090
        if source "${OFFLINE_FILES_ROOT}/release.env"; then
            :
        else
            _rc=$?
            set +a
            return "${_rc}"
        fi
    fi
    set +a
    # 配置重载后重新归一 cert-manager; 即使认证关闭也不能被 cluster.conf 里的大写字面量绕过。
    normalize_cert_manager_enabled
}

# 主流程认证预检: 在隔离 subshell 里加载目标 release 配置并校验,
# 只把认证相关结果和选定平台目录带回父 shell, 不覆盖已用于制定安装计划的 CEPH_MODE 等配置。
# 用法: platform_auth_preflight [modules-dir] || exit 1
platform_auth_preflight() {
    local _dir="${1:-}" _assign _name _rc=0
    local -a _vars=(
        CUBESTACK_AUTH_ENABLED CUBESTACK_OPERATOR_ENABLED CERT_MANAGER_ENABLED
        CUBESTACK_AUTH_EXTERNAL_URL CUBESTACK_AUTH_REALM CUBESTACK_AUTH_GATEWAY_PATH
        CUBESTACK_AUTH_ISSUER CUBESTACK_AUTH_PROXY_TRUSTED_ADDRESSES
        CUBESTACK_PLATFORM_MODULES_DIR
    )
    _assign="$(
        platform_layer_load_config >/dev/null || exit $?
        platform_auth_validate "${_dir}" >/dev/null || exit $?
        for _name in "${_vars[@]}"; do
            if [ -n "${!_name+x}" ]; then
                printf '%s=%q\n' "${_name}" "${!_name}"
            fi
        done
    )" || _rc=$?
    if [ "${_rc}" -ne 0 ]; then
        return "${_rc}"
    fi
    eval "${_assign}"
    for _name in "${_vars[@]}"; do
        if [ -n "${!_name+x}" ]; then
            export "${_name}"
        fi
    done
    return 0
}

# 写一份用于 release 子进程的生效 cluster.conf: 原 cluster.conf + installer 已解析/归一后的
# 认证、release/离线根、平台目录、版本和关键开关。release 加载器会再次 source CLUSTER_CONF;
# 若不覆盖, 字面量配置会把 URL/realm/issuer、平台目录和 release 目标拆回旧值。
# 调用方负责临时文件权限(0600)与删除。
# 用法: platform_write_effective_config <out-file>
platform_write_effective_config() {
    local _out="${1:-}" _name
    local -a _vars=(
        CUBESTACK_AUTH_ENABLED CUBESTACK_AUTH_EXTERNAL_URL CUBESTACK_AUTH_REALM
        CUBESTACK_AUTH_GATEWAY_PATH CUBESTACK_AUTH_ISSUER
        CUBESTACK_AUTH_PROXY_TRUSTED_ADDRESSES CUBESTACK_OPERATOR_ENABLED
        CERT_MANAGER_ENABLED CEPH_MODE LOCAL_PATH_ENABLED REGISTRY_STORAGE_CLASS
        OFFLINE_FILES_ROOT CUBESTACK_RELEASE CUBESTACK_RELEASE_ROOT CUBESTACK_OFFLINE_ROOT
        CUBESTACK_PLATFORM_MODULES_DIR CUBESTACK_EXTRA_MODULES_DIRS
        RELEASE_VERSION KUBESPRAY_VERSION
        METAX_OFFLINE_DIR METAX_PKG_DIR CUBESTACK_OPERATOR_OFFLINE_DIR MULTUS_SAVE_DIR
        CNAO_SAVE_DIR NMSTATE_SAVE_DIR NVIDIA_GPU_OPERATOR_OFFLINE_DIR AMD_GPU_OPERATOR_OFFLINE_DIR
        RDMA_SAVE_DIR NETSHOOT_SAVE_DIR NETSHOOT_BASE_TAR MODEL_IMAGES_SAVE_DIR CEPH_IMAGE_DIR
    )
    [ -n "${_out}" ] || return 1
    if [ -n "${CLUSTER_CONF:-}" ] && [ -f "${CLUSTER_CONF}" ]; then
        cat "${CLUSTER_CONF}" > "${_out}" || return 1
    else
        : > "${_out}" || return 1
    fi
    printf '\n' >> "${_out}" || return 1
    for _name in "${_vars[@]}"; do
        if [ -n "${!_name+x}" ]; then
            printf '%s=%q\n' "${_name}" "${!_name}" >> "${_out}" || return 1
        fi
    done
    return 0
}

# 平台模块目录解析: 显式 CUBESTACK_PLATFORM_MODULES_DIR 优先(即使路径无效, 不静默改用别处);
# 否则按版本树布局从 OFFLINE_FILES_ROOT 的同级 modules/ 等位置查找。
# 供 auth 预检和 54_platform_modules 适配层共用, 避免预检通过的目录与实际安装目录不一致。
platform_modules_dir_effective() {
    local _d="${1:-}"
    if [ -z "${_d}" ]; then
        if [ -n "${CUBESTACK_PLATFORM_MODULES_DIR:-}" ]; then
            _d="${CUBESTACK_PLATFORM_MODULES_DIR}"
        else
            _d="$(platform_release_modules_dir 2>/dev/null || true)"
        fi
    fi
    [ -n "${_d}" ] || return 0
    if [ -d "${_d}" ]; then
        # 相对路径必须在预检时固化为绝对路径: 后续适配层会 cd 进该目录再执行脚本,
        # 若继续传相对路径会变成 "<dir>/<dir>/deploy.sh" 而找不到脚本。
        (cd "${_d}" && pwd) 2>/dev/null || printf '%s\n' "${_d}"
    else
        printf '%s\n' "${_d}"
    fi
}

# Operator-managed auth 的版本树契约门禁: 只有目标 release 声明 auth-contract v1 时,
# 才允许开放 CUBESTACK_AUTH_ENABLED。当前 cubestack-release 还没有声明该契约时,
# 这里 fail-closed, 避免"安装成功但认证组件没人部署"。
# 用法: platform_auth_validate [modules-dir] || exit 1
platform_auth_validate() {
    local _dir="${1:-}" _contract
    auth_validate_config || return 1
    bool_is_true "${CUBESTACK_AUTH_ENABLED}" || return 0
    _dir="$(platform_modules_dir_effective "${_dir}")"
    if [ -z "${_dir}" ] || [ ! -f "${_dir}/deploy.sh" ]; then
        err "CUBESTACK_AUTH_ENABLED=true 需要版本树私有平台模块(deploy.sh)"
        err "  请使用包含 modules/ 的 release 版本树, 或关闭 CUBESTACK_AUTH_ENABLED"
        return 1
    fi
    _contract="${_dir}/auth-contract"
    if [ ! -f "${_contract}" ] || ! grep -qx 'version=1' "${_contract}" 2>/dev/null; then
        err "目标版本树未声明认证配置契约 ${_contract} (需要 version=1)"
        err "  请使用支持 CUBESTACK_AUTH_* 的 release 版本树, 或关闭 CUBESTACK_AUTH_ENABLED"
        return 1
    fi
    # 预检通过的目录必须传给后续 --fresh/安装流程, 否则适配器可能回退到源码树目录。
    export CUBESTACK_PLATFORM_MODULES_DIR="${_dir}"
    return 0
}

# ---------------- API 入口: 模式判定与地址解析(见 docs/api-ha/04-decision.md §2) ----------------

# 节点侧本地代理(kubespray nginx-proxy 静态 Pod)是否启用。
# 兼容别名: 旧开关 KUBE_VIP_LOCAL_PROXY(新方案起并入本开关, 见 cluster.conf 注释)。
# 用法: api_local_lb_enabled && echo 开
api_local_lb_enabled() {
    if [ -n "${API_LOCAL_LB_ENABLED:-}" ]; then
        bool_is_true "${API_LOCAL_LB_ENABLED}"
    else
        bool_is_true "${KUBE_VIP_LOCAL_PROXY:-false}"
    fi
}

# 入口模式三选一(优先级: external > vip > node)。纯函数, 只读开关。
# 用法: mode="$(api_entry_mode)"
api_entry_mode() {
    if [ -n "${API_EXTERNAL_ADDR:-}" ]; then printf 'external\n'; return 0; fi
    if bool_is_true "${KUBE_VIP_ENABLED:-false}"; then printf 'vip\n'; return 0; fi
    printf 'node\n'; return 0
}

# 当前生效的 API 入口地址(全部返回值都是 IPv4 字面量, 供 /etc/hosts、kubeconfig 等消费)。
#   external → API_EXTERNAL_ADDR
#   vip      → kube_vip_resolve_target(内含两阶段: 未绑=首 master / 已绑=VIP)
#   node     → 第一个 master IP(无 HA —— 不拦停, 但 api_entry_validate_config 会**显式 warn**)
# 用法: addr="$(api_entry_addr)" || exit 1
api_entry_addr() {
    # ⚠ 2026-09-28 rebase 合并: 原先 vip/node 两条各调 kube_vip_resolve_target / first_master_ip,
    #   与 api_entry_ip 是**两套并行机制**(它们不认显式 API_ENTRY_IP, 也不做 VIP 可用性体检)。
    #   现在只留一条: external 走外部入口, 其余一律委托 api_entry_ip。
    if [ "$(api_entry_mode)" = "external" ]; then
        emit_ip "${API_EXTERNAL_ADDR}" || return 1
        return 0
    fi
    api_entry_ip
}

# 入口配置的硬校验(互斥 + 取值合法性 + node 模式的"无 HA"提示)。失败即 err 并 return 1。
# 用法: api_entry_validate_config || exit 1   (须已 load_config)
#
# ⚠ **调用点必须是语句上下文, 不得写成 `x="$(api_entry_validate_config)"`** ——
#   本函数在 node 模式下会 warn, 而 say/ok/warn 写的是 **stdout**(只有 vlog/err 走 stderr),
#   被 `$(...)` 捕获就会把提示文字混进返回值(与 vlog 写 stdout 那次部署中断同源, 见本文件顶部注释)。
#   全仓库调用点(2026-09-28 核查, 两个生产调用点均为语句上下文, 无捕获):
#     · `kube_vip_validate_config()` 内(紧随本函数定义之后)   `api_entry_validate_config || return 1`
#     · `tools/k8s/sync-kubespray-config.sh` 顶部              `api_entry_validate_config || exit 1`
#     · 测试桩 `tools/tests/test-api-entry-mode.sh` **有意**在 `$(...)` 里捕获(为了断言"node 模式确实
#       打印了提示")—— 那是观察手段, 捕获到的提示**不是**被消费的返回值
#   ⚠ **可见性**: sync-kubespray-config.sh 的 stdout 在 `06_k8s_deploy.sh` 里被 `>/dev/null 2>&1` 吞掉
#     (两处调用皆如此), 那条路径**看不到**本提示; 但 `gen-inventory.sh` 调用它时**不重定向**
#     (06_k8s_deploy.sh 第一步就会跑它), 所以正常全量部署里这条 warn 是**可见**的。
api_entry_validate_config() {
    if [ -n "${API_EXTERNAL_ADDR:-}" ]; then
        if bool_is_true "${KUBE_VIP_ENABLED:-false}"; then
            err "API_EXTERNAL_ADDR=${API_EXTERNAL_ADDR} 与 KUBE_VIP_ENABLED=true 互斥 —— 入口只能有一个来源:"
            err "  复用环境已有 LB/VIP → 请设 KUBE_VIP_ENABLED=false"
            err "  由本方案自带 VIP → 请清空 API_EXTERNAL_ADDR"
            return 1
        fi
        emit_ip "${API_EXTERNAL_ADDR}" >/dev/null 2>&1 || {
            err "API_EXTERNAL_ADDR 不是合法 IPv4 字面量: ${API_EXTERNAL_ADDR}"
            return 1
        }
    fi
    if bool_is_true "${KUBE_VIP_LOCAL_PROXY:-false}" && [ -n "${API_LOCAL_LB_ENABLED:-}" ] \
       && ! bool_is_true "${API_LOCAL_LB_ENABLED}"; then
        err "KUBE_VIP_LOCAL_PROXY=true 与 API_LOCAL_LB_ENABLED=false 冲突:"
        err "  KUBE_VIP_LOCAL_PROXY 已是 API_LOCAL_LB_ENABLED 的兼容别名, 只保留其中一个"
        return 1
    fi

    # ⑤ node 模式(既无 kube-vip VIP, 也无 API_EXTERNAL_ADDR) → 外部/管理入口回退第一个 master。
    #   这**正是本方案要消灭的静默单点**(D5 / §2.2 判定图, docs/api-ha/04-decision.md) ——
    #   不拦停(无 VIP 是可接受的现场条件), 但绝不允许悄无声息: 否则运维会以为拿到了高可用入口。
    #   放这里的原因: 本函数是全部部署路径共同的静态入口关(sync / 09_kube_vip / 06_k8s_deploy 都经过);
    #   只把它放进某一个模块, 别的入口(如单独跑 sync)就漏掉了。
    #   ⚠ 去重: 同一进程内只提示一次 —— 单次部署会经过本函数 2~4 次(见上方调用点), 刷屏只会让人无视它。
    #     去重是**进程内**的: 各脚本是独立进程, 因此"可见的那次"不会被隐藏的那次吞掉(06 里 sync 两次重定向,
    #     gen-inventory 那次不重定向 → 提示仍可见)。
    if [ "$(api_entry_mode)" = "node" ] && [ "${_API_ENTRY_NODE_WARNED:-0}" != "1" ]; then
        _API_ENTRY_NODE_WARNED=1
        local _fm=""; _fm="$(first_master_ip)" || _fm="<第一个 master>"
        warn "API 入口模式 = node: 外部/管理入口回退到第一个 master(${_fm}) —— **无 HA**"
        warn "  该 master 宕机 ⇒ kubectl/CI/外部系统失联(节点侧不受影响, 仍走各节点本地代理)"
        warn "  如需外部入口高可用: 设 KUBE_VIP_ENABLED=true(自带浮动 VIP), 或 API_EXTERNAL_ADDR=<环境已有 LB/VIP>"
    fi
    return 0
}

# all.yml 里"非数值的 API 入口地址"(如 kube-vip 启用后的 VIP 走的是 Jinja 表达式)。
# 现有的 sed 同步只认 [0-9.]+ 字面量, 这类值不会被误覆盖; 但仍需在写入前确认,
# 否则一次误改就会把真正生效的表达式抹掉。
# 用法: nonnumeric_entry "<all.yml 路径>" → 输出该值(无则空)
nonnumeric_entry() {
    local f="$1" v
    v="$(awk '/^loadbalancer_apiserver:/{f=1; next} f && /^[[:space:]]+address:/{print $2; exit}' "${f}" 2>/dev/null)"
    case "${v}" in
        ""|*[!0-9.]*) printf '%s' "${v}" ;;   # 含非数字/点字符 → 不是字面 IP
        *) printf '' ;;
    esac
}

# 重写 addons.yml 的 kube-vip 配置块(幂等)
# 以 "# Kube VIP" 行为锚点: 丢弃旧块(锚点行 + 紧随其后的注释行 + 其后连续的 kube_vip_*/loadbalancer_apiserver 行),
# 再按当前配置重写。用 awk 脚本文件而非内联程序 —— 内联的复杂引号规则经 shell 传递易被破坏。
# 用法: update_kube_vip_addons_yml "<addons.yml 路径>" "<VIP>"
#
# ⚠ **2026-09-28 收编(本函数的语义已反转)**: 写入的 kube_vip_enabled **跟随 KUBE_VIP_ENABLED** ——
#   静态 Pod 清单改由 **kubespray 自己**在 "Install Kubernetes nodes" 里渲染
#   (roles/kubernetes/node/tasks/loadbalancer/kube-vip.yml), 我们不再代劳。
#   历史(2026-09-22 ~ 09-28): 该键曾**恒写 false**("单一写入者契约", 静态 Pod 由 09_kube_vip.sh 独占),
#   起因是**双写者**并存 —— 上游对**首台** master 把 hostPath 渲染成 super-admin.conf、其余 admin.conf,
#   而我们的渲染器恒用 admin.conf ⇒ 同一路径被两方轮流改写、每次全量运行清单改两次、Pod 重启两次。
#   收编后写入者只剩上游一家, 那份分叉本身是**稳定**的 ⇒ 契约不需要, 自持渲染器已删除(见
#   docs/api-ha/07-kube-vip-upstream-assessment.md)。上游做不到的部分仍由我们兜:
#   VIP 推导 / 入口与 hosts / 关闭清理 / 验证(模块 09 / 03 / 10 / 08 / 11)。
update_kube_vip_addons_yml() {
    local f="$1" vip="${2:-}"
    [ -f "${f}" ] || { warn "未找到 ${f}, 跳过 kube-vip 同步"; return 1; }
    grep -q '^# Kube VIP' "${f}" || { warn "${f} 中未找到 '# Kube VIP' 锚点行, 跳过 kube-vip 同步"; return 1; }

    local kv_on; bool_is_true "${KUBE_VIP_ENABLED:-false}" && kv_on=true || kv_on=false
    local tmp; tmp="$(mktemp)"
    awk '
        function is_block_line(s) {
            return (s ~ /^[[:space:]]*#/ || s ~ /^[[:space:]]*kube_vip_/ ||
                    s ~ /^[[:space:]]*loadbalancer_apiserver:/ || s ~ /^[[:space:]]*address:/ ||
                    s ~ /^[[:space:]]*port:/)
        }
        /^# Kube VIP/ { dropping = 1; next }
        dropping && is_block_line($0) { next }
        dropping { dropping = 0 }
        { print }
    ' "${f}" > "${tmp}"

    {
        echo "# Kube VIP"
        # 跟随开关键: kubespray 据此决定是否渲染 kube-vip 静态 Pod(node/tasks/main.yml:19-24)
        echo "kube_vip_enabled: ${kv_on}"
        # kube_vip_address 与开关**无关**: 它只喂 apiserver 证书 SAN
        # (control-plane/tasks/kubeadm-setup.yml:49 的 sans_kube_vip_address, 只看它是否定义,
        #  不看 kube_vip_enabled)。**KUBE_VIP_ENABLED=false 时也保留它** → 关掉 kube-vip 后再开回来
        #  不必重签证书(阶段二切换的主要代价之一就是证书 SAN 重签, 能省则省)。
        [ -n "${vip}" ] && echo "kube_vip_address: ${vip}"
        # 以下键 = 收编前自持渲染器钉死的策略(render-kube-vip-manifest.py:90-116), 现把同样的策略
        # 喂给上游渲染器, 使上游渲染结果与收编前逐项等价。上游这些键的默认值与本策略**不同**,
        # 缺一项就会渲染出行为不同的清单, 故必须显式写:
        echo "kube_vip_arp_enabled: true"          # 上游默认 false; 且 kube_vip_leader_election_enabled 由它派生(不写=选举关闭)
        echo "kube_vip_controlplane_enabled: true" # 上游默认 false; 不写就没有控制面 VIP
        # apiserver 进程级故障检测: 开启后 kube-vip 探本机 apiserver /healthz, 探失败即把自身健康置假
        # → 不再续租 → 约 5s(租约时长)后 VIP 漂走。这是"节点活着但 apiserver 死了"这一场景唯一的
        # 快速切换手段(关闭时只能等租约自然过期, 与节点宕机同速)。
        echo "kube_vip_cp_detect: $(bool_is_true "${KUBE_VIP_CP_DETECT:-false}" && echo true || echo false)"
        # 服务 LB 归 MetalLB —— 两者都实现 LoadBalancer 语义, 同时开会让 kube-vip 抢走 MetalLB 的
        # 地址分配权(实机已验证的分工, 见 docs/kube-vip-api-ha.md 决策 D1)。显式写 false 作护栏。
        echo "kube_vip_services_enabled: false"
        # 不开控制面负载均衡(决策 D4)。⚠ 不是"收益有限"那么含糊 —— kube_vip_lb_fwdmethod 的默认值
        # local 在内核里等于 ip_vs_null_xmit(包原样交回本机栈, 根本不转发); 要真 LB 得换 masquerade,
        # 那又要 privileged + kube-vip-iptables 镜像 + kube-proxy excludeCIDRs 与 VIP 同步。
        # 详见 docs/kube-vip-api-ha.md 决策 D4 与 docs/troubleshooting.md 三.11。
        echo "kube_vip_lb_enable: false"
        [ -n "${KUBE_VIP_INTERFACE:-}" ] && echo "kube_vip_interface: ${KUBE_VIP_INTERFACE}"
    } >> "${tmp}"

    cat "${tmp}" > "${f}"
    rm -f "${tmp}"

    if [ "${kv_on}" = "true" ]; then
        [ -n "${vip}" ] || { err "kube-vip 已启用但 VIP 为空 —— 不能写入 kube_vip_address"; return 1; }
    fi
    if [ -n "${vip}" ]; then
        local wrote; wrote="$(awk '/^kube_vip_address:/{print $2; exit}' "${f}")"
        [ "${wrote}" = "${vip}" ] || { err "kube_vip_address 写入校验失败(期望 ${vip}, 实际 ${wrote})"; return 1; }
    fi
    # 收编后的写入校验: 开关值必须与 KUBE_VIP_ENABLED 一致(上游据此渲染/不渲染静态 Pod)
    local _en; _en="$(awk '/^kube_vip_enabled:/{print $2; exit}' "${f}")"
    [ "${_en}" = "${kv_on}" ] || { err "kube_vip_enabled 写入校验失败(期望 ${kv_on}, 实际 '${_en}')"; return 1; }
    return 0
}

# 把 k8s-cluster.yml 的 advertise-address 修为"按节点各写各的"(幂等修复, 非同步)
# 原实现统一写死第一个 master IP → 三个 apiserver 都对外宣告同一地址 →
# kubernetes Service 的 EndpointSlice 只有一条 → 集群内经 Service 访问 API 同样单点。
# ⚠ 这是独立于 kube-vip 的一处单点修复, 详见 docs/kube-vip-api-ha.md 2.5 节。
#   值必须保持 Jinja 表达式, 改成具体 IP 会直接抵消本修复。
# 用法: update_advertise_address_yml "<k8s-cluster.yml 路径>"
update_advertise_address_yml() {
    local f="$1" want='  advertise-address: "{{ kube_apiserver_address }}"'
    [ -f "${f}" ] || { warn "未找到 ${f}, 跳过 advertise-address 同步"; return 1; }

    if grep -qE '^[[:space:]]+advertise-address:[[:space:]]*' "${f}"; then
        grep -qF "${want}" "${f}" && return 0    # 已是目标值 → 幂等跳过
        sed -i -E 's|^([[:space:]]+advertise-address:).*|\1 "{{ kube_apiserver_address }}"|' "${f}"
        say "  advertise-address 已修正为按节点取值(原为固定 IP, 会造成 kubernetes Service 单点)"
    else
        sed -i -E "/^kube_apiserver_extra_args:/a\\${want}" "${f}"
    fi
    grep -qF "${want}" "${f}" || { err "advertise-address 写入校验失败"; return 1; }
    return 0
}

# ---------------- MAC 生成 ----------------
# 未显式指定 MAC 时,按主机名确定性生成(幂等,重复部署 MAC 不变)
# <hostname> → 52:54:00:xx:xx:xx
mac_from_name() {
    local hex
    hex="$(printf '%s' "$1" | md5sum | cut -c1-6)"
    echo "52:54:00:${hex:0:2}:${hex:2:2}:${hex:4:2}"
}

# ---------------- 节点解析(统一, 兼容新5字段/旧10字段) ----------------
# cluster.conf NODES 新格式(5字段, 不区分 vm/bm): role,hostname,ip,ssh_user,ssh_password
#   · ssh_password 为 "-" 或空 → 用默认密码 SSH_DEFAULT_PASSWORD(全节点默认一致)
#   · ssh_password 为显式值   → 该节点用此密码(支持裸金属不同密码场景)
# 旧格式(10字段, 向后兼容): role,hostname,ip,mac,mem_g,cpu,disk_g,ssh_user,ssh_password,node_type
# 用法: node_parse <NODES行> → 设置全局变量:
#   NODE_ROLE / NODE_HOSTNAME / NODE_IP / NODE_USER / NODE_PW(已归一为真实密码)
#   NODE_MAC / NODE_MEM / NODE_CPU / NODE_DISK / NODE_TYPE(仅旧格式/VM 配置行有值)
node_parse() {
    local line="$1" f4 f5
    NODE_ROLE=""; NODE_HOSTNAME=""; NODE_IP=""; NODE_USER=""; NODE_PW=""
    NODE_MAC=""; NODE_MEM=""; NODE_CPU=""; NODE_DISK=""; NODE_TYPE=""
    IFS=, read -r NODE_ROLE NODE_HOSTNAME NODE_IP f4 f5 _f6 _f7 _f8 _f9 _f10 <<<"${line}"
    # 格式判定: 旧10字段第4位=MAC(或 "-" 且存在第8位用户); 新5字段第4位=SSH 用户名
    if [[ "${f4}" =~ ^([0-9A-Fa-f]{2}:){5}[0-9A-Fa-f]{2}$ ]] || { [ "${f4}" = "-" ] && [ -n "${_f8}" ]; }; then
        NODE_MAC="${f4}"; NODE_MEM="${f5}"; NODE_CPU="${_f6}"; NODE_DISK="${_f7}"
        NODE_USER="${_f8}"; NODE_PW="${_f9}"; NODE_TYPE="${_f10:-}"
    else
        NODE_USER="${f4}"; NODE_PW="${f5}"
    fi
    # ssh_user 为 "-"/空 → 跟随全局 SSH_USER(root|ubuntu 单一旋钮; 见 load_config 注释)。
    # 显式写了用户名 = 该节点覆盖(逐行覆盖优先)。
    if [ -z "${NODE_USER}" ] || [ "${NODE_USER}" = "-" ]; then
        NODE_USER="${SSH_USER:-ubuntu}"
    fi
    # 密码归一: 显式密码优先; "-"/空 → 默认密码(全节点默认一致)
    if [ -z "${NODE_PW}" ] || [ "${NODE_PW}" = "-" ]; then
        NODE_PW="$(node_default_pw "${NODE_ROLE}")"
    fi
    # ⚠ 显式 return 0: 本函数是纯解析器, 上面的 if 分支未命中时退出码会是 1。
    # 调用方(set -e 下的模块)若写成 `X=$(...)` 就会**静默退出** —— 曾致 09_kube_vip
    # 在遍历到 worker 节点时无任何报错直接死掉(排查花掉很久)。解析成功就该返回 0。
    return 0
}

# 默认密码: 全节点默认一致(SSH_DEFAULT_PASSWORD); 节点独立密码在 NODES 第5字段显式填写
# 用法: node_default_pw [role] → 默认密码(可空; role 仅保留签名兼容旧调用)
node_default_pw() {
    echo "${SSH_DEFAULT_PASSWORD:-}"
}

# 旧接口(向后兼容): node_password <role> <explicit_pw> → 解析后密码
#   explicit_pw 非 "-" 且非空 → 原样返回(节点独立密码); 否则 → 默认密码
node_password() {
    local pw="$2"
    if [ -n "${pw}" ] && [ "${pw}" != "-" ]; then echo "${pw}"; else node_default_pw "$1"; fi
}

# ---------------- 拓扑判定(共享) ----------------
# 单节点 all-in-one = cluster.conf NODES 原始清单里恰好 1 个 master 且 0 个 worker。
# ⚠ 按 **NODES 原始清单**计数, 不看 gen-inventory 的 INV_ROLES/INV_EXCLUDE 过滤结果 ——
#   cluster.conf 声明单机就是单节点; 分阶段把未来 worker 先写进 NODES 的场景不在判定内。
# 单节点没有跨节点 HA 语义(副本 2 + required anti-affinity 会留下永远 Pending 的第二个副本),
# 调用方据此把单副本/无 HA 设为默认。
#
# node_parse 会写 NODE_* 全局变量, 故计数在**子 shell** 内完成 —— 本函数直接调用也不会
# 污染调用方已经解析好的 NODE_* 状态。
# 用法: is_single_node_topology && ...
node_role_count() {   # <master|worker> → 节点数
    local role="$1"
    (
        local line n=0
        for line in "${NODES[@]:-}"; do
            [ -z "${line}" ] && continue
            node_parse "${line}"
            [ "${NODE_ROLE}" = "${role}" ] && n=$((n + 1))
        done
        printf '%s' "${n}"
    )
}

is_single_node_topology() {
    [ "$(node_role_count master)" -eq 1 ] && [ "$(node_role_count worker)" -eq 0 ]
}

# 部署机自身是否就是 NODES 中的一台节点(单节点安装 / 在 master 上就地部署)。
# 判据: hostname 与 NODES hostname 相同, 或本机某个 IP 与 NODES IP 相同。
# 用途: 部署机本身是节点时, 它的 /etc/hosts 同时是节点解析的一部分 ——
#   API_DOMAIN 必须可解析, 否则 kubeadm 之后创建 bootstrap token 会 no such host
#   (单节点安装实机事故, 见 03_k8s_hosts.sh 顶部注释)。
# 注意: 容器安装(--network host)下 hostname -I 仍是宿主 IP, 判据同样成立。
deploy_host_is_node() {
    (
        local line hn ips
        hn="$(hostname 2>/dev/null || true)"
        ips=" $(hostname -I 2>/dev/null || true) "
        for line in "${NODES[@]:-}"; do
            [ -z "${line}" ] && continue
            node_parse "${line}"
            [ -n "${hn}" ] && [ "${NODE_HOSTNAME}" = "${hn}" ] && return 0
            # NODE_IP 必须非空: 空 IP 时下面的通配（"  " 两个空格）会匹配任意主机。
            [ -n "${NODE_IP}" ] || continue
            case "${ips}" in *" ${NODE_IP} "*) return 0 ;; esac
        done
        return 1
    )
}

# ---------------- Ceph 存储节点选择(唯一实现) ----------------
# ⚠ 这段逻辑**曾在本仓库散落 5 处各写一遍**(02_ceph.sh / lib-common 的预检 / deploy-cluster.sh
#   两处 / ceph-cleanup.sh), 改一处漏一处就会出现"预检说 3 台、真装却装到别的节点"这类不一致。
#   统一收敛到这里, 所有消费方都调本函数。
#
# 选择规则(优先级从上到下):
#   ① CEPH_NODES 非空      → 显式列表优先(hostname, 逗号分隔), 不做任何过滤
#   ② CEPH_NODE_ROLE=all   → NODES 全量(2026-09-18 之前的旧默认行为)
#   ③ 其它                 → 只取 NODES 中 role == CEPH_NODE_ROLE 的节点
#                            (**默认 master**: 即"ceph 默认只装在 master 节点")
# 输出: hostname 每行一个(调用方用 mapfile/while read 接)。
# ⚠ 在**命令替换**中调用($(...)), 内部 node_parse 设的全局变量不会污染调用方 —— 这是有意的,
#   避免把 NODE_* 全局态留在调用者的 shell 里。
ceph_storage_hosts() {
    local _h _line _role="${CEPH_NODE_ROLE:-master}" _seen=" "
    # ★ 去重(2026-11-21 CodeRabbit): CEPH_NODES=node0,node0,node0 曾会被当成 3 台,
    #   让拓扑误判为 multi、磁盘探测重复计数。同一 hostname 只输出一次, 3 个不同
    #   hostname 仍按 3 台处理。这里去重而不是硬失败, 兼容历史配置的重复项。
    if [ -n "${CEPH_NODES:-}" ]; then
        for _h in ${CEPH_NODES//,/ }; do
            [ -n "${_h}" ] || continue
            case "${_seen}" in *" ${_h} "*) continue ;; esac
            _seen="${_seen}${_h} "
            echo "${_h}"
        done
        return 0
    fi
    for _line in "${NODES[@]:-}"; do
        [ -z "${_line}" ] && continue
        node_parse "${_line}"
        [ -n "${NODE_HOSTNAME}" ] || continue
        if [ "${_role}" = "all" ] || [ "${NODE_ROLE}" = "${_role}" ]; then
            case "${_seen}" in *" ${NODE_HOSTNAME} "*) continue ;; esac
            _seen="${_seen}${NODE_HOSTNAME} "
            echo "${NODE_HOSTNAME}"
        fi
    done
    return 0
}

# ---------------- VM 支持开关 master/sub 继承(--enable 进程内同步) ----------------
# load_config 记录"未显式配置、跟随 VM_SUPPORT_ENABLED"的子开关(CUBESTACK_VM_INHERITED_TOGGLES)。
# deploy-cluster --enable 在进程内持久化开关后调用下面两个 helper, 使本次 RUN_STEPS 的调度结果
# 与重新加载 cluster.conf 一致:
#   · cubestack_toggle_mark_explicit <VAR>: 被 --enable 显式写入的开关转为显式(不再跟随);
#   · cubestack_vm_reapply_inherited_toggles: 其余仍跟随的子开关同步到当前总开关值。
cubestack_toggle_mark_explicit() {   # <VAR>
    local _var="${1:-}" _keep="" _v
    [ -n "${_var}" ] || return 0
    for _v in ${CUBESTACK_VM_INHERITED_TOGGLES:-}; do
        [ "${_v}" = "${_var}" ] || _keep="${_keep} ${_v}"
    done
    CUBESTACK_VM_INHERITED_TOGGLES="${_keep# }"
    export CUBESTACK_VM_INHERITED_TOGGLES
}

cubestack_toggle_is_inherited() {   # <VAR> → 0=仍在跟随总开关
    local _v
    for _v in ${CUBESTACK_VM_INHERITED_TOGGLES:-}; do
        [ "${_v}" = "${1:-}" ] && return 0
    done
    return 1
}

cubestack_vm_reapply_inherited_toggles() {
    local _v _keep="" _master="${VM_SUPPORT_ENABLED:-false}"
    case "${_master,,}" in true|1|yes|on) _master="true" ;; *) _master="false" ;; esac
    for _v in ${CUBESTACK_VM_INHERITED_TOGGLES:-}; do
        case "${_v}" in
            CNAO_ENABLED|NMSTATE_ENABLED)
                printf -v "${_v}" '%s' "${_master}"
                export -n "${_v}"   # 派生值不导出: 子进程按当前总开关重新派生
                _keep="${_keep} ${_v}"
                ;;
        esac
    done
    CUBESTACK_VM_INHERITED_TOGGLES="${_keep# }"
    export CUBESTACK_VM_INHERITED_TOGGLES
}

# ---------------- VM 宿主选择(唯一实现) ----------------
# 输出: 规范化 hostname，每行一个。失败返回非 0 并 err 说明。
# VM_SUPPORT_ENABLED=false 时直接返回 0(空输出)，便于模块在开关关闭时 no-op。
vm_hosts_resolve() {
    local _h _line _hit _role _seen=" "
    local -a _out=()
    [ "${VM_SUPPORT_ENABLED:-false}" = "true" ] || return 0
    [ -n "${VM_HOSTS:-}" ] || { err "VM_SUPPORT_ENABLED=true 但 VM_HOSTS 为空; 请显式选择 VM 宿主(hostname 或 IP, 逗号分隔)"; return 1; }
    for _h in ${VM_HOSTS//,/ }; do
        [ -n "${_h}" ] || continue
        _hit=""; _role=""
        for _line in "${NODES[@]:-}"; do
            [ -z "${_line}" ] && continue
            node_parse "${_line}"
            if [ "${NODE_HOSTNAME}" = "${_h}" ] || [ "${NODE_IP}" = "${_h}" ]; then
                _hit="${NODE_HOSTNAME}"; _role="${NODE_ROLE}"; break
            fi
        done
        [ -n "${_hit}" ] || { err "VM_HOSTS 含未知节点: ${_h}(只写 hostname 或 IP, 不要写角色前缀)"; return 1; }
        if [ "${_role}" = "master" ] && [ "${VM_HOST_ALLOW_CONTROL_PLANE:-false}" != "true" ]; then
            err "VM_HOSTS 含 control-plane 节点 ${_hit}; 默认禁止(会迁移 API/etcd 网络)"
            err "  确认要选 master 时显式设置 VM_HOST_ALLOW_CONTROL_PLANE=true"
            return 1
        fi
        case "${_seen}" in *" ${_hit} "*) continue ;; esac
        _seen="${_seen}${_hit} "
        _out+=("${_hit}")
    done
    # 完整校验通过后才输出: 防止 mapfile < <(...) 忽略进程替换退出码时消费到部分前缀
    [ "${#_out[@]}" -gt 0 ] && printf '%s\n' "${_out[@]}"
    return 0
}

# ---------------- K8s 节点名解析 / 直通目标节点解析 ----------------
# 将 hostname 或 IP 解析为 K8s node name。前置: init_remote_kubectl 已执行(SSH/K)。
# 顺序: 直接当节点名命中 → 按 NODES/地址反查 IP → 匹配节点 InternalIP。
k8s_node_name_for_host() {  # <hostname-or-ip>
    local _h="${1:-}" _ip _n
    [ -n "${_h}" ] || return 1
    if SSH "${K}" get node "${_h}" >/dev/null 2>&1; then
        printf '%s\n' "${_h}"; return 0
    fi
    if printf '%s' "${_h}" | grep -Eq '^[0-9.]+$'; then
        _ip="${_h}"
    else
        _ip="$(node_ip_by_hostname "${_h}" 2>/dev/null || true)"
    fi
    [ -n "${_ip}" ] || return 1
    _n="$(SSH "${K}" get nodes -o json 2>/dev/null | python3 -c '
import json,sys
ip=sys.argv[1]
try:
    items=json.load(sys.stdin).get("items",[])
except Exception:
    sys.exit(2)
for n in items:
    md=n.get("metadata") or {}
    for a in (n.get("status") or {}).get("addresses") or []:
        if a.get("type")=="InternalIP" and a.get("address")==ip:
            print(md.get("name","")); sys.exit(0)
sys.exit(1)
' "${_ip}" 2>/dev/null)" || return 1
    [ -n "${_n}" ] || return 1
    printf '%s\n' "${_n}"
}

# 解析 MetaX VFIO 直通目标节点为去重后的 K8s node name(每行一个)。
# 输入优先级: METAX_VFIO_NODES > SRIOV_POLICY_NODES(兼容旧配置) > VM_HOSTS(经 vm_hosts_resolve)。
# 前置: init_remote_kubectl 已执行。任一节点无法解析返回非 0。
metax_vfio_targets_resolve() {
    local _csv="${METAX_VFIO_NODES:-${SRIOV_POLICY_NODES:-}}" _h _n _seen=" " _out=""
    if [ -n "${_csv}" ]; then
        _csv="$(printf '%s' "${_csv}" | tr ',' '\n' | sed -E 's/^[[:space:]]+//; s/[[:space:]]+$//' | awk 'NF')"
    else
        _csv="$(vm_hosts_resolve)" || return 1
    fi
    [ -n "${_csv}" ] || return 1
    while IFS= read -r _h; do
        [ -n "${_h}" ] || continue
        # 独立 stdin: 防止 SSH 读取并吞掉本循环的后续目标节点
        _n="$(k8s_node_name_for_host "${_h}" </dev/null)" || {
            err "无法把 '${_h}' 解析为 K8s node(检查 METAX_VFIO_NODES/SRIOV_POLICY_NODES/VM_HOSTS)"
            return 1
        }
        case "${_seen}" in *" ${_n} "*) continue ;; esac
        _seen="${_seen}${_n} "
        _out="${_out}${_n}"$'\n'
    done <<< "${_csv}"
    [ -n "${_out}" ] || return 1
    printf '%s' "${_out}"
    return 0
}

# 解析 MetaX VFIO GPU 选择: 仅未设置时默认 all; 显式空值/非法格式 fail-fast。
# 输出归一化后的值(all 或逗号分隔 GPU 编号)。
metax_vfio_gpus_resolve() {
    local _raw _v
    if [ "${METAX_VFIO_GPUS+x}" = "x" ]; then
        _raw="${METAX_VFIO_GPUS}"
    else
        _raw="all"
    fi
    _v="$(printf '%s' "${_raw}" | tr -d '[:space:]')"
    case "${_v}" in
        all) ;;
        *)
            printf '%s' "${_v}" | grep -Eq '^[0-9]+(,[0-9]+)*$' \
                || { err "METAX_VFIO_GPUS=${_raw} 非法(需 all 或逗号分隔 GPU 编号, 如 0,1,2; 不允许空)"; return 1; }
            ;;
    esac
    printf '%s\n' "${_v}"
    return 0
}

# ---------------- VM 宿主网络命名校验(唯一实现) ----------------
# Linux 接口名(IFNAMSIZ=16 → 最长 15 字符); 仅接受常用安全字符, 避免 NNCP apply 期才失败。
# 用法: vm_iface_name_valid <name>
vm_iface_name_valid() {
    local n="${1:-}"
    [ "${#n}" -ge 1 ] && [ "${#n}" -le 15 ] || return 1
    [[ "${n}" =~ ^[A-Za-z0-9_.-]+$ ]] || return 1
    case "${n}" in .|..) return 1 ;; esac
    return 0
}

# VM 宿主 NNCP 名: <bridge>-<sanitized-node>(对齐 <bridge>-<node> 约定, 如 br0-10-66-3-43)。
# K8s 资源名只允许小写字母/数字/'-'/'.'; 节点名中的 '.'/'/'/'_' 等统一转 '-', 保证合法。
# 用法: vm_host_nncp_name <node> [bridge]
vm_host_nncp_name() {
    local node="${1:-}" bridge="${2:-${VM_HOST_BRIDGE:-br0}}"
    local safe_node safe_bridge
    safe_node="$(printf '%s' "${node}" | tr '[:upper:]' '[:lower:]' \
        | sed -E 's/[^a-z0-9-]+/-/g; s/^-+//; s/-+$//')"
    safe_bridge="$(printf '%s' "${bridge}" | tr '[:upper:]' '[:lower:]' \
        | sed -E 's/[^a-z0-9-]+/-/g; s/^-+//; s/-+$//')"
    printf '%s-%s\n' "${safe_bridge}" "${safe_node}"
}

# NNCP metadata.name(K8s DNS-1123 subdomain): 小写字母数字/'-'/'.', 首尾字母数字, <=253。
vm_nncp_name_valid() {
    local n="${1:-}"
    [ "${#n}" -ge 1 ] && [ "${#n}" -le 253 ] || return 1
    [[ "${n}" =~ ^[a-z0-9]([-a-z0-9.]*[a-z0-9])?$ ]] || return 1
    return 0
}

# 校验一组节点生成的 NNCP 名互不冲突(如 worker.a 与 worker-a 都会归一成 br0-worker-a)。
# 用法: vm_host_nncp_names_validate <node>...
vm_host_nncp_names_validate() {
    local i j n1 n2 name1 name2
    local -a _nodes=("$@")
    for i in "${!_nodes[@]}"; do
        name1="$(vm_host_nncp_name "${_nodes[$i]}")"
        for ((j = i + 1; j < ${#_nodes[@]}; j++)); do
            n1="${_nodes[$i]}"; n2="${_nodes[$j]}"
            name2="$(vm_host_nncp_name "${n2}")"
            if [ "${name1}" = "${name2}" ]; then
                err "NNCP 名冲突: 节点 ${n1} 与 ${n2} 均生成 '${name1}'; 请避免仅靠 . _ 等字符区分的节点名"
                return 1
            fi
        done
    done
    return 0
}

# 从 key=value 多行探测输出中取字段(不存在或空值均输出空)。
# 用法: v="$(probe_field "${raw}" nm_global_dns)"
probe_field() {
    printf '%s\n' "${1:-}" | sed -n "s/^${2:-}=//p" | head -1
}

# ---------------- VM 宿主 DNS 探测(唯一实现) ----------------
# 输出可拼进 ssh "bash -s" 输入的远端片段。调用方需先设置 target_iface(当前默认路由
# 接口; 已迁移节点为 bridge)。输出 key=value:
#   nm_global_dns=yes|no        NM 配置文件存在 [global-dns*] 段(NNCP 写 dns-resolver 会冲突)
#   nm_global_dns_servers=...   [global-dns-domain-*] servers=(真正的 NM 全局 DNS)
#   resolved_global_dns=...     systemd-resolved 生效的全局 DNS(resolvectl)
#   nm_dns_none=yes|no          NM dns=none(resolv.conf 由外部静态管理)
#   iface_dns=...               target_iface 的 NM 连接 IPv4/IPv6 DNS
#   resolv_dns=...              /etc/resolv.conf 中非 127.0.0.53/::1 的 nameserver
#   dns_global=yes|no           迁移后可存活的全局 DNS(以上任一项)
#   dns_ok=yes|no               dns_global=yes 或 iface_dns 非空(apply 后校验用)
# 说明: kubespray 的 /etc/NetworkManager/conf.d/dns.conf 只写 [global-dns] searches/options,
#   没有 servers=, 不能仅凭段存在判定“DNS 已全局配置”; 必须看 servers=/resolved/DNS。
vm_host_dns_probe_snippet() {
    cat <<'REMOTE_DNS'
target_iface="${target_iface:-}"
_as_root() {
  if [ "$(id -u)" -eq 0 ]; then "$@"; else sudo -n "$@" 2>/dev/null; fi
}
_nm_cfg_paths="/etc/NetworkManager/NetworkManager.conf /etc/NetworkManager/conf.d /run/NetworkManager/conf.d /usr/lib/NetworkManager/conf.d"
_nm_gd_conf=no
if _as_root grep -rqsE '^[[:space:]]*\[global-dns' ${_nm_cfg_paths}; then _nm_gd_conf=yes; fi
_nm_gd_servers="$(_as_root grep -rhsE '^[[:space:]]*servers[[:space:]]*=' ${_nm_cfg_paths} 2>/dev/null \
  | sed -E 's/^[^=]*=[[:space:]]*//' | tr ',' '\n' | tr -d '[:space:]' | grep -v '^$' | paste -sd, -)"
_nm_dns_none=no
if _as_root grep -rqsE '^[[:space:]]*dns[[:space:]]*=[[:space:]]*none([[:space:]]|$)' \
    /etc/NetworkManager/NetworkManager.conf /etc/NetworkManager/conf.d \
    /run/NetworkManager/conf.d /usr/lib/NetworkManager/conf.d 2>/dev/null; then _nm_dns_none=yes; fi
_resolved_gd=""
if systemctl is-active --quiet systemd-resolved 2>/dev/null && command -v resolvectl >/dev/null 2>&1; then
  _resolved_gd="$(LC_ALL=C resolvectl dns 2>/dev/null | sed -n 's/^Global:[[:space:]]*//p' | head -1 \
    | tr -s '[:space:]' ',' | sed 's/^,//; s/,$//')"
fi
_iface_dns=""
if [ -n "${target_iface}" ] && command -v nmcli >/dev/null 2>&1; then
  _con="$(nmcli -t -f NAME,DEVICE connection show --active 2>/dev/null \
    | awk -F: -v d="${target_iface}" '$2==d{print $1; exit}')"
  if [ -n "${_con}" ]; then
    _d4="$(nmcli -t -f ipv4.dns connection show "${_con}" 2>/dev/null | sed -n 's/^ipv4\.dns://p')"
    _d6="$(nmcli -t -f ipv6.dns connection show "${_con}" 2>/dev/null | sed -n 's/^ipv6\.dns://p')"
    _iface_dns="$(printf '%s,%s' "${_d4}" "${_d6}" | sed 's/,,*/,/g; s/^,//; s/,$//')"
  fi
fi
_resolv_dns="$(_as_root grep -E '^[[:space:]]*nameserver[[:space:]]+' /etc/resolv.conf 2>/dev/null \
  | awk '{print $2}' | grep -vE '^(127\.0\.0\.53|::1)$' | head -3 | paste -sd, -)"
_dns_global=no
[ -n "${_nm_gd_servers}" ] && _dns_global=yes
[ -n "${_resolved_gd}" ] && _dns_global=yes
if [ "${_nm_dns_none}" = "yes" ] && [ -n "${_resolv_dns}" ]; then _dns_global=yes; fi
_dns_ok=no
[ "${_dns_global}" = "yes" ] && _dns_ok=yes
[ -n "${_iface_dns}" ] && _dns_ok=yes
printf 'nm_global_dns=%s\n' "${_nm_gd_conf}"
printf 'nm_global_dns_servers=%s\n' "${_nm_gd_servers}"
printf 'resolved_global_dns=%s\n' "${_resolved_gd}"
printf 'nm_dns_none=%s\n' "${_nm_dns_none}"
printf 'iface_dns=%s\n' "${_iface_dns}"
printf 'resolv_dns=%s\n' "${_resolv_dns}"
printf 'dns_global=%s\n' "${_dns_global}"
printf 'dns_ok=%s\n' "${_dns_ok}"
REMOTE_DNS
}

# DNS 校验目标(域名或 '-')合法性: 仅字母/数字/./-, 防止拼进远端脚本时注入。
# 用法: vm_host_dns_check_name_valid <name>
vm_host_dns_check_name_valid() {
    local n="${1:-}"
    [ "${n}" = "-" ] && return 0
    [ -n "${n}" ] || return 1
    [ "${#n}" -le 253 ] || return 1
    [[ "${n}" =~ ^[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?$ ]]
}

# DNS server CSV 合法性(IPv4/IPv6, 逗号分隔; 空=用系统 resolver)。
# 用法: vm_host_dns_servers_valid <csv>
vm_host_dns_servers_valid() {
    local s="${1:-}"
    [ -z "${s}" ] && return 0
    [[ "${s}" =~ ^[0-9A-Fa-f:.,]+$ ]]
}

# 远端解析校验片段: 调用方先设置 check_name(域名; 空/'-'=跳过) 与 dns_servers
# (逗号分隔; 空=系统 resolver)。有 dig/nslookup 且给了 server 时直接向这些 server 查询;
# 否则用 getent ahostsv4。输出 resolve=ok|fail|skip 与 resolve_detail=...
vm_host_dns_resolve_snippet() {
    cat <<'REMOTE_DNS'
check_name="${check_name:-}"
dns_servers="${dns_servers:-}"
_resolve_ok=no
_resolve_detail=""
if [ -z "${check_name}" ] || [ "${check_name}" = "-" ]; then
  echo "resolve=skip"
  echo "resolve_detail=disabled"
else
  _direct=no
  if [ -n "${dns_servers}" ] && { command -v dig >/dev/null 2>&1 || command -v nslookup >/dev/null 2>&1; }; then
    _direct=yes
    _old_ifs="${IFS}"; IFS=','
    for _s in ${dns_servers}; do
      [ -n "${_s}" ] || continue
      _got=""
      if command -v dig >/dev/null 2>&1; then
        _got="$(timeout 6 dig +short +time=2 +tries=1 "@${_s}" "${check_name}" A 2>/dev/null \
          | grep -E '^[0-9]+(\.[0-9]+){3}$' | head -1)"
      else
        _got="$(timeout 6 nslookup "${check_name}" "${_s}" 2>/dev/null \
          | awk '/^Name:/{f=1} f && /^Address:/{print $2; exit}')"
      fi
      if [ -n "${_got}" ]; then _resolve_ok=yes; _resolve_detail="${_s} -> ${_got}"; break; fi
    done
    IFS="${_old_ifs}"
  fi
  if [ "${_resolve_ok}" != "yes" ] && [ "${_direct}" = "no" ]; then
    _got="$(timeout 10 getent ahostsv4 "${check_name}" 2>/dev/null | awk '{print $1; exit}')"
    [ -n "${_got}" ] && { _resolve_ok=yes; _resolve_detail="system -> ${_got}"; }
  fi
  if [ "${_resolve_ok}" = "yes" ]; then
    echo "resolve=ok"
  else
    echo "resolve=fail"
    [ -n "${_resolve_detail}" ] || _resolve_detail="无法解析 ${check_name}"
  fi
  echo "resolve_detail=${_resolve_detail}"
fi
REMOTE_DNS
}

# 规范化 Ceph 磁盘设备名: 兼容裸名(nvme0n1)、/dev/ 前缀、尾部斜杠(/dev/nvme0n1/)。
# 返回: stdout=/dev/<name>; 1=空值或非法字符(路径分隔符/空格/通配符等)。
# 背景(2026-11-24 实机): CEPH_DATA_DISKS 写成 /dev/nvme0n1/ 时, lsblk/bluestore wipe 按
#   "设备不存在"处理 → 擦盘失败; 统一在解析入口收敛, 避免各调用点各写一份。
ceph_norm_dev() {
    local d="${1:-}"
    d="${d#/dev/}"
    while [ "${d%/}" != "${d}" ]; do d="${d%/}"; done
    case "${d}" in
        ''|*[!A-Za-z0-9._-]*) return 1 ;;
    esac
    printf '/dev/%s\n' "${d}"
}

# 校验显式 Ceph 节点/裸盘配置(CEPH_NODES / CEPH_DATA_DISKS)。
# 目的: 防止 "node0:/dev/vdb,node1:/dev/vdb,node2:/dev/vdb" 这种**节点间用逗号**的写法
# 被解析器静默当成 node0 的三块盘(2026-10-26 实机: 三块盘全显示在第一个节点, 另外两台
# <未检测到>)。必须用分号分隔节点, 逗号只分隔同一节点的多块盘。
# 返回: 0=通过; 1=格式/节点名非法(err 已打印原因)。
ceph_validate_explicit_config() {
    local _line _h _g _grp _hn _ds _d _ncolon
    local -a _hosts=() _grps=()
    # 合法节点名来自 NODES; node_parse 放子 shell, 避免污染调用方 NODE_* 全局态。
    while IFS= read -r _h; do
        [ -n "${_h}" ] && _hosts+=("${_h}")
    done < <(for _line in "${NODES[@]:-}"; do
        [ -z "${_line}" ] && continue
        node_parse "${_line}"
        [ -n "${NODE_HOSTNAME}" ] && printf '%s\n' "${NODE_HOSTNAME}"
    done)

    # CEPH_NODES: 裸 hostname 逗号分隔, 不允许 role 前缀/未知节点。
    if [ -n "${CEPH_NODES:-}" ]; then
        for _h in ${CEPH_NODES//,/ }; do
            [ -n "${_h}" ] || continue
            if ! printf '%s\n' "${_hosts[@]:-}" | command grep -qxF -- "${_h}"; then
                err "CEPH_NODES 含未知节点: ${_h}(NODES 中不存在; 只写 hostname, 不要写 master/worker 角色前缀)"
                return 1
            fi
        done
    fi

    # CEPH_DATA_DISKS: 节点之间用 ;, 同一节点多盘用 ,
    if [ -n "${CEPH_DATA_DISKS:-}" ]; then
        while IFS=';' read -ra _grps; do
            for _g in "${_grps[@]:-}"; do
                [ -n "${_g}" ] || continue
                _ncolon="$(printf '%s' "${_g}" | tr -cd ':' | wc -c)"
                if [ "${_ncolon}" -gt 1 ]; then
                    err "CEPH_DATA_DISKS 格式错误: 节点之间必须用分号 ; 分隔, 逗号只用于同一节点的多块盘"
                    err "  问题项: ${_g}"
                    err "  正确示例: node0:/dev/vdb;node1:/dev/vdb;node2:/dev/vdb"
                    err "  或全节点同盘: /dev/vdb"
                    return 1
                fi
                _hn="${_g%%:*}"; _ds="${_g#*:}"
                if [ "${_hn}" != "${_ds}" ]; then
                    if ! printf '%s\n' "${_hosts[@]:-}" | command grep -qxF -- "${_hn}"; then
                        err "CEPH_DATA_DISKS 含未知节点: ${_hn}(NODES 中不存在; 只写 hostname, 不要写角色前缀)"
                        return 1
                    fi
                fi
                for _d in ${_ds//,/ }; do
                    [ -n "${_d}" ] || continue
                    case "${_d}" in
                        *:*) err "CEPH_DATA_DISKS 磁盘项含 ':' (${_d}); 节点之间请用分号 ;, 不要用逗号"; return 1 ;;
                    esac
                    ceph_norm_dev "${_d}" >/dev/null \
                        || { err "CEPH_DATA_DISKS 磁盘项非法: ${_d}(只支持 /dev/<name>, 不允许路径/空格/通配符)"; return 1; }
                done
            done
        done <<< "${CEPH_DATA_DISKS}"
    fi
    return 0
}

# ceph_explicit_disks_for_host <hostname> → stdout: 该节点在 CEPH_DATA_DISKS 中生效的盘
# (逗号分隔, 规范化 /dev/<name>; 无则空)。语义与 02_ceph.sh 显式解析一致:
# 具体节点条目优先, 全节点条目(无 hostname)仅填充尚未指定的节点。
ceph_explicit_disks_for_host() {
    local _host="${1:-}" _grp _hn _ds _d _dn _norm _specific="" _global=""
    [ -n "${CEPH_DATA_DISKS:-}" ] || return 0
    local -a _grps
    while IFS=';' read -ra _grps; do
        for _grp in "${_grps[@]:-}"; do
            [ -n "${_grp}" ] || continue
            _hn="${_grp%%:*}"; _ds="${_grp#*:}"
            if [ -n "${_hn}" ] && [ "${_hn}" != "${_ds}" ] && [ "${_hn}" != "${_host}" ]; then
                continue
            fi
            _norm=""
            for _d in ${_ds//,/ }; do
                [ -n "${_d}" ] || continue
                _dn="$(ceph_norm_dev "${_d}")" || continue
                _norm="${_norm:+${_norm},}${_dn}"
            done
            if [ -z "${_hn}" ] || [ "${_hn}" = "${_ds}" ]; then
                [ -n "${_global}" ] || _global="${_norm}"   # 全节点条目: 首个生效(与 02_ceph 一致)
            else
                _specific="${_norm}"                        # 具体节点条目: 覆盖全节点条目
            fi
        done
    done <<< "${CEPH_DATA_DISKS}"
    if [ -n "${_specific}" ]; then printf '%s' "${_specific}"; else printf '%s' "${_global}"; fi
}

# ceph_explicit_disk_count <hostname> → stdout: 该节点在 CEPH_DATA_DISKS 中显式列出的盘数。
# 支持两种写法:
#   · `/dev/vdb,/dev/vdc`                —— 全节点同盘, 对所有存储节点生效;
#   · `node0:/dev/vdb;node1:/dev/vdc`    —— 按节点列出(节点间分号, 同节点多盘逗号)。
ceph_explicit_disk_count() {
    local _disks
    _disks="$(ceph_explicit_disks_for_host "${1:-}")"
    [ -n "${_disks}" ] || { echo 0; return 0; }
    printf '%s' "${_disks}" | tr ',' '\n' | grep -c . || true
}

# Ceph 存储节点数量(复用上面的选择规则; 供预检/提示用)
ceph_storage_host_count() {
    local n
    n="$(ceph_storage_hosts | grep -c . || true)"
    echo "${n:-0}"
}

# ---------------- BlueStore 磁盘彻底擦除(共享: ceph-cleanup.sh 与 ceph 模块 7a) ----------------
# ★ 为什么不能只 dd 头/尾(2026-09-24 实机事故, 直接导致新集群 0 OSD):
#   Ceph v20(本仓库 CEPH_VERSION=v20.2.2)把 bdev label **复制到固定偏移 10GiB / 100GiB / 1000GiB**
#   —— 见 `ceph-bluestore-tool show-label --dev <盘>` 输出里的 locations 字段(实机 verify:
#   三处副本各含 "bluestore block device" + "ceph osd volume v026")。
#   旧实现只擦 头/尾/1GB/size÷20/size÷2, 这三处副本原样留下; 而 blkid / wipefs /
#   `ceph-volume inventory` 全都只看 offset 0 → 盘"看起来是干净的", 但 `ceph-volume raw list`
#   仍读得出旧 OSD(带旧 fsid)→ Rook osd-prepare 判 "Raw device ... is already prepared" →
#   试图认领这些(属于别的集群的)OSD → "belonging to a different ceph cluster" 全部跳过 →
#   **0 OSD**(CephCluster 还是 Ready, 只是 HEALTH_WARN "OSD count 0"), 重装必失败且看不出原因。
# ★ 首选官方 zap: `ceph-bluestore-tool zap-device --yes-i-really-really-mean-it` 读 label 自带的
#   locations 逐处清零, 与 Ceph 版本/偏移方案无关 —— **别再往脚本里写死偏移量**(写死正是本次根因)。
#   ceph 工具宿主机上没有(这正是旧版退回 dd 的原因), 但**预加载的 ceph 镜像**在节点 containerd 里
#   (kubespray 预加载 / k8s 阶段保证), 用 ctr 起来跑即可, 全程不联网。
# ★ 兜底: 镜像不可得(单独使用清理工具等)→ 按**已知候选偏移** dd(头 + 10/100/1000GiB + 旧方案的
#   size÷20, size÷2 + 尾)。无论走哪条路, 最后都擦一遍候选偏移并**校验** —— 残留时返回非 0,
#   由调用方明确报错, 绝不"假装擦干净了"(那正是本次 0 OSD 的成因)。
# 用法(部署机侧; 片段走 SSH stdin 送到节点执行):
#   ssh <节点> "sudo bash -s -- <盘>" <<< "$(bluestore_wipe_remote_lib; echo 'bluestore_wipe_dev "$@"')"
bluestore_wipe_remote_lib() {   # 只输出节点端函数定义, 不在本机执行
    cat <<'WIPELIB'
# 预加载的 ceph 镜像(用于官方 zap; 空 = 镜像不可得 → 走 dd 兜底)
_BSTORE_IMG="$( (ctr -n k8s.io images ls -q 2>/dev/null || true) | grep -m1 -E '^(quay\.io/ceph/ceph|docker\.io/ceph/ceph):' || true)"
[ -n "${_BSTORE_IMG}" ] || _BSTORE_IMG="$( (ctr -n k8s.io images ls -q 2>/dev/null || true) | grep -m1 -E '(^|/)ceph/ceph:' || true)"

_bstore_offsets() {   # <盘> → 候选偏移(MiB, 每行一个): 头 + label 副本 10/100/1000GiB + 尾(含旧方案比例位)
    local sz
    sz="$(blockdev --getsize64 "$1" 2>/dev/null || echo 0)"
    printf '%s\n' 0 10240 102400 1024000
    [ "${sz:-0}" -gt 0 ] 2>/dev/null || return 0
    printf '%s\n' "$((sz/1048576/20))" "$((sz/1048576/2))" "$(( sz/1048576 > 64 ? sz/1048576 - 64 : 0 ))"
}

bluestore_wipe_dev() {   # <盘> → 0=已擦净(校验通过); 非 0=仍有 bluestore 残留(调用方须报错)
    local d="$1" o r=0
    [ -b "$d" ] || return 1
    # ① 官方 zap(读 label 的 locations 逐处清零; 失败不致命 —— ② 会兜底并校验)
    if [ -n "${_BSTORE_IMG}" ]; then
        ctr -n k8s.io containers rm cubestack-bstore-zap >/dev/null 2>&1 || true
        ctr -n k8s.io run --rm --privileged \
            --mount type=bind,src=/dev,dst=/dev,options=rbind:rw \
            "${_BSTORE_IMG}" cubestack-bstore-zap \
            ceph-bluestore-tool zap-device --dev "$d" --yes-i-really-really-mean-it \
            </dev/null >/dev/null 2>&1 || true
    fi
    # ② 签名/分区表 + 候选偏移 dd(始终执行: zap 只管 label 位置, 不管 offset 0 的
    #    "bluestore block device" 魔法/GPT; 也是镜像不可得时的唯一手段)
    wipefs -a -f "$d" >/dev/null 2>&1 || true
    # ⚠ **禁用 `sgdisk --zap-all`**(2026-10-10 实机根因): 它退出时做**全局 `sync()`** ——
    #   内核若残留死 IO(历史事故的 D 状态写), sync 会遍历全部超级块、**永久挂死**(实测 5h50m,
    #   不可杀, 部署无限 pending)。GPT 头/备份表 + bluestore 标签区已由下方 dd 候选偏移覆盖
    #   (offset 0 与贴尾各 64MiB), 分区表重读由末尾 `partprobe`(BLKRRPART ioctl, **设备本地**)
    #   完成 —— 全程只碰目标盘, 不做任何全局 sync。**别把它加回来。**
    for o in $(_bstore_offsets "$d"); do
        dd if=/dev/zero of="$d" bs=1M seek="$o" count=64 conv=fsync status=none >/dev/null 2>&1 || true
    done
    partprobe "$d" >/dev/null 2>&1 || true
    # ③ 校验: 逐处读回, 找 bluestore 物证; 还在 → 非 0(把"静默 0 OSD"变成清盘期就报错)
    for o in 0 10240 102400 1024000; do
        if dd if="$d" bs=1M skip="$o" count=4 status=none 2>/dev/null \
             | grep -qaE 'bluestore block device|ceph osd volume'; then
            echo "    !! ${d} 偏移 $(( o / 1024 ))GiB 仍有 bluestore label 残留(未擦净)"
            r=1
        fi
    done
    return "$r"
}
# 毒化预检(有界 ≤10s, 只告警不阻断; 脚本顶层、每节点一次): 内核若残留死 IO, 全局 sync 会被
# 拖住 —— 检出即给"择机重启清毒"指引(本库其余步骤已全部设备本地化, 不受其影响)。
# ⚠ 2026-10-14 实机(卡 15h): 后台 sync 必须**重定向 fd** —— 死 IO 下 sync 永不退出(D 态,
#   TERM/KILL 皆无效), 若它继承着 SSH 的 stdout/stderr 管道, ssh 会一直等管道关闭 ⇒
#   `node_ssh ... bash -s` **永不返回**, 整个部署无限挂起(判据: 本函数已打完"本步已全部设备
#   本地化"的告警、后续却再无输出)。重定向后 sync 卡死只留在节点上, 不再攥住会话。
sync >/dev/null 2>&1 & _sp=$!
_sp_ok=0
for _si in 1 2 3 4 5 6 7 8 9 10; do kill -0 "$_sp" 2>/dev/null || { _sp_ok=1; break; }; sleep 1; done
[ "${_sp_ok}" = "1" ] || echo "    ⚠ 该节点内核存在残留死 IO(全局 sync 被拖住>10s; 历史事故产物): 本步已全部设备本地化、不受影响; 建议择机重启清毒"
unset _sp _sp_ok _si
WIPELIB
}

# ---------------- 节点离线 deb 安装原语(专用安装集, 如 os/packages/chrony) ----------------
# 2.1 的普通装包步骤只处理 os/packages 顶层对账集; chrony 等**专用安装集**放在子目录,
# 由 NTP 模块按需离线安装。这里恢复 2.0 的远端安装原语(互斥预卸/已装即跳/逐包隔离)。
# ⚠ 禁止在破损态节点自动跑 `apt-get --fix-broken install`(会移除/改版系统包; 离线时纯风险)。
pkg_conflict_providers() {   # <包名> → 输出其互斥提供者(空格分隔; 无 → 空)
    case "$1" in
        chrony|systemd-timesyncd|openntpd|ntp)
            echo "chrony openntpd ntp systemd-timesyncd" | tr ' ' '\n' | grep -vx "$1" | tr '\n' ' ' ;;
        *) : ;;
    esac
}

# 节点侧安装原语(文本随远程脚本一起执行; install_debs_offline <deb目录> <关注包...>)。
deb_install_remote_lib() {
    cat <<'DEBLIB'
# 节点级装包工作目录: root 独占(0700), 存放 flock 锁文件与安装明细日志。
# ⚠ 不能放 /tmp(世界可写): 预置 FIFO 会让 open 阻塞在 600s 锁等待之外; 预置符号链接
#   会让 root 的 open/truncate 写到任意文件; 预置目录会让 open 直接失败(2026-11-19 CodeRabbit).
_DEB_WORK_DIR=/run/cubestack-deb-install

# 互斥提供者表(⚠ 与 lib-common::pkg_conflict_providers 同步)
_pkg_conflict_providers() {
    case "$1" in
        chrony|systemd-timesyncd|openntpd|ntp)
            echo "chrony openntpd ntp systemd-timesyncd" | tr ' ' '\n' | grep -vx "$1" | tr '\n' ' ' ;;
        *) : ;;
    esac
}

# 版本比较(dpkg 语义): op 为空 = 无版本约束
_deb_ver_ok() { # <op> <要求版本> <实际版本>
    [ -z "$1" ] && return 0
    [ -n "$3" ] || return 1
    dpkg --compare-versions "$3" "$1" "$2" 2>/dev/null
}

# 解析 Provides 字段 → 记录行 "prov<TAB>包名<TAB>版本"(无版本 Provides 版本列为空)。
# dpkg 语义: 无版本 Provides 不满足带版本约束的依赖。
_deb_emit_provides() { # <provides 字段>
    local e n v
    printf '%s\n' "$1" | tr ',' '\n' | while IFS= read -r e; do
        e="$(printf '%s' "$e" | sed -E 's/^[[:space:]]+//; s/[[:space:]]+$//')"
        [ -n "$e" ] || continue
        case "$e" in
            *'('*)
                n="${e%%(*}"; v="${e#*(}"; v="${v%%)*}"
                n="$(printf '%s' "$n" | tr -d '[:space:]')"
                v="$(printf '%s' "$v" | tr -d '[:space:]')"
                v="${v#=}"; v="$(printf '%s' "$v" | tr -d '[:space:]')"
                printf 'prov\t%s\t%s\n' "$n" "$v" ;;
            *)
                printf 'prov\t%s\t\n' "$e" ;;
        esac
    done
}

# 记录集(已装包 ∪ 随包 deb)中是否有满足版本约束的备选提供者
_deb_alt_ok() { # <记录文件> <包名> <op> <要求版本>
    local f="$1" want="$2" op="$3" req="$4" kind n v
    while IFS=$'\t' read -r kind n v; do
        [ "$n" = "$want" ] || continue
        if [ "$kind" = "pkg" ]; then
            _deb_ver_ok "$op" "$req" "$v" && return 0
        elif [ -z "$op" ]; then
            return 0
        elif [ -n "$v" ] && _deb_ver_ok "$op" "$req" "$v"; then
            return 0
        fi
    done < "$f"
    return 1
}

# 离线依赖闭包预检(版本感知): 每个待装 deb 的 Pre-Depends/Depends 备选必须有一个由
# "已装包 ∪ 本批次待装 deb"以**满足版本约束**的方式提供(包名与 Provides 均按 dpkg 语义)。
# ⚠ 提供者只算本批次待装 deb: install_debs_offline 会跳过"包名已装"的 deb(不看版本),
#   目录里存在但不在待装列表的 deb 不会被安装, 不能当作版本提供者。
# ⚠ 已装侧排除 `_DEB_PURGE_EXCLUDE` 里列出的包: 它们是本次会被**预卸**的互斥提供者
#   (如 systemd-timesyncd), 不能用来满足依赖 —— 否则预检通过、purge 之后依赖悬空。
# 本检查在预卸互斥提供者之前执行: 依赖缺失/版本不满足时直接拒绝, 不会先卸掉
# 当前时间提供者再被 dpkg 打回(半替换窗口)。
_deb_set_missing() { # <待装 deb 文件...>
    local avail inst f p deps grp alt dn op req inner ok missing=""
    local -a _groups _alts
    avail="$(mktemp)"; inst="$(mktemp)"
    {
        for f in "$@"; do
            [ -f "${f}" ] || continue
            p="$(dpkg-deb -f "${f}" Package 2>/dev/null || true)"
            [ -n "${p}" ] && printf 'pkg\t%s\t%s\n' "${p}" \
                "$(dpkg-deb -f "${f}" Version 2>/dev/null || true)"
            _deb_emit_provides "$(dpkg-deb -f "${f}" Provides 2>/dev/null || true)"
        done
    } > "${avail}" || true
    dpkg-query -W -f='${Status}\t${Package}\t${Version}\t${Provides}\n' 2>/dev/null \
        | while IFS=$'\t' read -r _st _p _v _pv; do
            [ "${_st}" = "install ok installed" ] || continue
            # 即将被预卸的互斥提供者不能算"可用已装"(其 Provides 也一并排除)
            case " ${_DEB_PURGE_EXCLUDE:-} " in
                *" ${_p} "*) continue ;;
            esac
            printf 'pkg\t%s\t%s\n' "${_p}" "${_v}"
            _deb_emit_provides "${_pv}"
        done > "${inst}" || true
    for f in "$@"; do
        [ -f "${f}" ] || continue
        p="$(dpkg-deb -f "${f}" Package 2>/dev/null || true)"
        deps="$(dpkg-deb -f "${f}" Pre-Depends 2>/dev/null || true),$(dpkg-deb -f "${f}" Depends 2>/dev/null || true)"
        deps="$(printf '%s' "${deps}" | tr '\n' ',')"
        while IFS=',' read -ra _groups; do
            for grp in "${_groups[@]}"; do
                [ -n "${grp// /}" ] || continue
                ok=0
                IFS='|' read -ra _alts <<< "${grp}"
                for alt in "${_alts[@]}"; do
                    dn="$(printf '%s' "${alt}" | sed -E 's/^[[:space:]]*([A-Za-z0-9+.-]+).*/\1/')"
                    op=""; req=""
                    case "${alt}" in
                        *'('*)
                            inner="${alt#*(}"; inner="${inner%%)*}"
                            inner="$(printf '%s' "${inner}" | tr -d '[:space:]')"
                            op="$(printf '%s' "${inner}" | sed -E 's/^([<>=]+).*/\1/')"
                            req="${inner#"${op}"}"
                            ;;
                    esac
                    if _deb_alt_ok "${avail}" "${dn}" "${op}" "${req}" \
                       || _deb_alt_ok "${inst}" "${dn}" "${op}" "${req}"; then
                        ok=1; break
                    fi
                done
                [ "${ok}" = "1" ] || missing="${missing} ${p}->${grp}"
            done
        done <<< "${deps}"
    done
    rm -f "${avail}" "${inst}"
    if [ -n "${missing}" ]; then
        echo "  [deb-install] 离线依赖不完整(已装/随包均无满足版本约束的提供者):${missing}" >&2
        return 1
    fi
    return 0
}

# Pre-Depends 安装顺序校验/重排: Pre-Depends 在 **unpack 时**就必须就绪, 只能由
# "已装包(排除本次将预卸的互斥提供者) ∪ 排在前面的同批 deb"满足。Depends 可以在
# 后续 configure 阶段补齐, 不受本顺序限制。stdout 输出空格分隔的安装顺序;
# 某组找不到可用提供者或出现循环依赖 → 返回 1(调用方在预卸之前中止)。
_deb_pre_depends_order() { # <deb文件...>
    local f p deps grp alt dn op req inner missing=""
    local n i j k k2 _sat _prov
    local -a _debs=("$@")
    local -a _groups _alts _prov_files=() _ef=() _et=() _indeg=() _emitted=() _done=()
    local _tmp _inst
    n=${#_debs[@]}
    _tmp="$(mktemp -d)"
    _inst="${_tmp}/inst"
    : > "${_inst}"
    for ((i=0; i<n; i++)); do
        f="${_debs[$i]}"
        _prov_files+=("${_tmp}/avail.$i")
        : > "${_prov_files[$i]}"
        p="$(dpkg-deb -f "${f}" Package 2>/dev/null || true)"
        [ -n "${p}" ] && printf 'pkg\t%s\t%s\n' "${p}" \
            "$(dpkg-deb -f "${f}" Version 2>/dev/null || true)" > "${_prov_files[$i]}"
        _deb_emit_provides "$(dpkg-deb -f "${f}" Provides 2>/dev/null || true)" >> "${_prov_files[$i]}"
    done
    dpkg-query -W -f='${Status}\t${Package}\t${Version}\t${Provides}\n' 2>/dev/null \
        | while IFS=$'\t' read -r _st _p _v _pv; do
            [ "${_st}" = "install ok installed" ] || continue
            case " ${_DEB_PURGE_EXCLUDE:-} " in
                *" ${_p} "*) continue ;;
            esac
            printf 'pkg\t%s\t%s\n' "${_p}" "${_v}"
            _deb_emit_provides "${_pv}"
        done > "${_inst}" || true
    for ((i=0; i<n; i++)); do
        f="${_debs[$i]}"
        deps="$(dpkg-deb -f "${f}" Pre-Depends 2>/dev/null || true)"
        [ -n "${deps}" ] || continue
        deps="$(printf '%s' "${deps}" | tr '\n' ',')"
        p="$(dpkg-deb -f "${f}" Package 2>/dev/null || true)"
        while IFS=',' read -ra _groups; do
            for grp in "${_groups[@]}"; do
                [ -n "${grp// /}" ] || continue
                IFS='|' read -ra _alts <<< "${grp}"
                # ① 已装(排除预卸)满足 → 无需调整顺序
                _sat=0
                for alt in "${_alts[@]}"; do
                    dn="$(printf '%s' "${alt}" | sed -E 's/^[[:space:]]*([A-Za-z0-9+.-]+).*/\1/')"
                    op=""; req=""
                    case "${alt}" in
                        *'('*)
                            inner="${alt#*(}"; inner="${inner%%)*}"
                            inner="$(printf '%s' "${inner}" | tr -d '[:space:]')"
                            op="$(printf '%s' "${inner}" | sed -E 's/^([<>=]+).*/\1/')"
                            req="${inner#"${op}"}"
                            ;;
                    esac
                    if _deb_alt_ok "${_inst}" "${dn}" "${op}" "${req}"; then _sat=1; break; fi
                done
                [ "${_sat}" = "1" ] && continue
                # ② 必须来自同批 deb: 选一个满足的提供者并加边 provider→i
                _prov=-1
                for alt in "${_alts[@]}"; do
                    dn="$(printf '%s' "${alt}" | sed -E 's/^[[:space:]]*([A-Za-z0-9+.-]+).*/\1/')"
                    op=""; req=""
                    case "${alt}" in
                        *'('*)
                            inner="${alt#*(}"; inner="${inner%%)*}"
                            inner="$(printf '%s' "${inner}" | tr -d '[:space:]')"
                            op="$(printf '%s' "${inner}" | sed -E 's/^([<>=]+).*/\1/')"
                            req="${inner#"${op}"}"
                            ;;
                    esac
                    for ((j=0; j<n; j++)); do
                        [ "${j}" -eq "${i}" ] && continue
                        if _deb_alt_ok "${_prov_files[$j]}" "${dn}" "${op}" "${req}"; then
                            _prov=$j; break 2
                        fi
                    done
                done
                if [ "${_prov}" -lt 0 ]; then
                    missing="${missing} ${p}->${grp}"
                else
                    _ef+=("${_prov}"); _et+=("${i}")
                fi
            done
        done <<< "${deps}"
    done
    if [ -n "${missing}" ]; then
        echo "  [deb-install] Pre-Depends 无可用提供者(已装/随包):${missing}" >&2
        rm -rf "${_tmp}"
        return 1
    fi
    # Kahn 稳定拓扑排序(每次取下标最小的入度 0 节点, 尽量保持原顺序)
    for ((i=0; i<n; i++)); do _indeg[i]=0; _done[i]=0; done
    if [ "${#_et[@]}" -gt 0 ]; then
        for k in "${!_et[@]}"; do
            i="${_et[$k]}"
            _indeg[i]=$((_indeg[i] + 1))
        done
    fi
    for ((k=0; k<n; k++)); do
        i=-1
        for ((j=0; j<n; j++)); do
            [ "${_done[$j]}" = "1" ] && continue
            [ "${_indeg[$j]}" -eq 0 ] && { i=$j; break; }
        done
        if [ "${i}" -lt 0 ]; then
            echo "  [deb-install] Pre-Depends 存在循环依赖, 无法确定安全安装顺序(拒绝预卸)" >&2
            rm -rf "${_tmp}"
            return 1
        fi
        _done[i]=1
        _emitted+=("${_debs[$i]}")
        if [ "${#_ef[@]}" -gt 0 ]; then
            for k2 in "${!_ef[@]}"; do
                if [ "${_ef[$k2]}" = "${i}" ]; then
                    j="${_et[$k2]}"
                    _indeg[j]=$((_indeg[j] - 1))
                fi
            done
        fi
    done
    printf '%s\n' "${_emitted[*]}"
    rm -rf "${_tmp}"
    return 0
}

# 预卸前备份互斥时间提供者: 回滚 deb + 全部 conffiles。
# 回滚 deb **必须与已装版本一致**（${d}/rollback/、${d}/、apt archives 任一来源）:
# 不同版本的归档不能把节点恢复到原状态(且可能依赖离线集里没有的旧依赖),
# 与"回滚包缺失"同等对待 —— 预卸前拒绝, 不进入半替换窗口。
_time_daemon_backup() { # <提供者包名> <deb目录> <备份根>
    local c="$1" d="$2" root="$3"
    local dir="${root}/${c}" f deb="" ver
    rm -rf "${dir}"; mkdir -p "${dir}/conffiles"
    ver="$(dpkg-query -W -f='${Version}' "${c}" 2>/dev/null || true)"
    for f in "${d}/rollback/${c}_"*.deb "${d}/${c}_"*.deb \
             /var/cache/apt/archives/"${c}_"*.deb; do
        [ -f "${f}" ] || continue
        if [ -n "${ver}" ] && [ "$(dpkg-deb -f "${f}" Version 2>/dev/null || true)" = "${ver}" ]; then
            deb="${f}"; break
        fi
    done
    if [ -z "${deb}" ]; then
        echo "  [deb-install] 未找到 ${c} 与已装版本(${ver:-未知})一致的回滚 deb(需放 ${d}/rollback/、${d}/ 或 /var/cache/apt/archives); 拒绝预卸" >&2
        return 1
    fi
    cp -a "${deb}" "${dir}/rollback.deb" || return 1
    dpkg-query -W -f='${Conffiles}' "${c}" 2>/dev/null > "${dir}/conffiles.list" || true
    while read -r f _; do
        [ -n "${f}" ] || continue
        [ -f "${f}" ] || continue
        mkdir -p "${dir}/conffiles$(dirname "${f}")"
        cp -a "${f}" "${dir}/conffiles${f}" || return 1
    done < "${dir}/conffiles.list"
    echo "  [deb-install] 已备份 ${c} 回滚包($(basename "${deb}"))与 $(wc -l < "${dir}/conffiles.list" | tr -d ' ') 个配置文件"
    return 0
}

# 替换失败时恢复旧时间提供者: 重装回滚 deb → 回填 conffiles → 启动服务。
_time_daemon_restore() { # <提供者包名> <备份根>
    local c="$1" root="$2"
    local dir="${root}/${c}" f
    local log="${_DEB_WORK_DIR}/install.log"
    if [ ! -f "${dir}/rollback.deb" ]; then
        echo "  [deb-install] 缺少 ${c} 回滚包, 无法恢复" >&2
        return 1
    fi
    dpkg --purge "${c}" >>"${log}" 2>&1 || true
    if ! dpkg -i --force-confold "${dir}/rollback.deb" >>"${log}" 2>&1; then
        echo "  [deb-install] 恢复 ${c} 失败(回滚包: ${dir}/rollback.deb)" >&2
        tail -8 "${log}" | sed 's/^/      /' >&2
        return 1
    fi
    if [ -f "${dir}/conffiles.list" ]; then
        while read -r f _; do
            [ -n "${f}" ] || continue
            [ -f "${dir}/conffiles${f}" ] || continue
            mkdir -p "$(dirname "${f}")"
            cp -a "${dir}/conffiles${f}" "${f}" || true
        done < "${dir}/conffiles.list"
    fi
    systemctl enable --now "${c}" >/dev/null 2>&1 \
        || systemctl restart "${c}" >/dev/null 2>&1 || true
    if systemctl is-active "${c}" >/dev/null 2>&1; then
        echo "  [deb-install] 已恢复 ${c} 及配置(时间同步提供者已回滚)" >&2
        return 0
    fi
    echo "  [deb-install] 已重装 ${c}, 但服务未 active; 请人工检查" >&2
    return 1
}

# 安装一批离线 deb: 预检依赖 → 备份/预卸互斥 → 批量 dpkg → 失败逐包隔离 → 必要时回滚。
# 并发安全(2026-11-19): 同一节点可能被并发触发(重跑/多入口同时下发), 替换流程绝不能交错
# —— 节点级 flock 串行化(等待上限 600s); 锁文件与日志放在 root 独占目录 _DEB_WORK_DIR
# (不用世界可写的 /tmp, 防 FIFO/符号链接/目录预置); 回滚目录按**本次运行**私有(mktemp -d),
# 不再共享 /tmp/cubestack-time-daemon-rollback, 防止另一运行 reset 掉本运行的备份;
# 成功后清理私有目录, 失败保留现场(回滚 deb/配置)供人工复核。
install_debs_offline() {
    # 锁目录: root 独占(0700)。创建失败/锁路径异常时直接失败, 绝不带着不可靠的锁继续。
    if ! mkdir -p -m 0700 "${_DEB_WORK_DIR}" 2>/dev/null; then
        echo "  [deb-install] 无法创建锁目录 ${_DEB_WORK_DIR}; 中止(无法串行化装包)" >&2
        return 1
    fi
    chown root:root "${_DEB_WORK_DIR}" 2>/dev/null || true
    chmod 0700 "${_DEB_WORK_DIR}" 2>/dev/null || true
    # 锁文件必须是普通文件: FIFO 会让 open 永久阻塞(在 flock/600s 之外), 符号链接会写到别处,
    # 目录会让 open 失败。异常残留一律拒绝并提示人工清理(不自动删除, 避免换 inode 竞态)。
    if [ -L "${_DEB_WORK_DIR}/install.lock" ] \
       || { [ -e "${_DEB_WORK_DIR}/install.lock" ] && [ ! -f "${_DEB_WORK_DIR}/install.lock" ]; }; then
        echo "  [deb-install] 锁文件异常(非普通文件): ${_DEB_WORK_DIR}/install.lock; 请人工清理后重试" >&2
        return 1
    fi
    (
        flock -w 600 9 || { echo "  [deb-install] 等待装包锁超时(另一进程正在本节点装包)" >&2; exit 1; }
        _install_debs_offline_impl "$@"
    ) 9>"${_DEB_WORK_DIR}/install.lock"
}

_install_debs_offline_impl() {
    local d="$1"; shift
    local want="$*"
    local dlog="${_DEB_WORK_DIR}/install.log" p c f pk list="" n_skip=0 ordered=""
    local rollback_root=""
    local target_ok=1 _has=0 _seen=0 _pc=""
    local -a purge_providers=()
    # 直接调用 impl(绕过 wrapper)时也保证工作目录存在; 失败则交给后续 open 报错
    mkdir -p -m 0700 "${_DEB_WORK_DIR}" 2>/dev/null || true
    : >"${dlog}"
    # 1) 先算待装列表。全部已装 → 不预卸任何互斥包。
    for f in "${d}"/*.deb; do
        [ -f "${f}" ] || continue
        pk="$(dpkg-deb -f "${f}" Package 2>/dev/null || true)"
        [ -n "${pk}" ] || continue
        if [ -n "$(dpkg-query -W -f='${Status}' "${pk}" 2>/dev/null | grep -o 'install ok installed' || true)" ]; then
            n_skip=$((n_skip + 1)); continue
        fi
        list="${list} ${f}"
    done
    if [ -z "${list}" ]; then
        echo "  [deb-install] 全部已装(跳过 ${n_skip} 个), 无需安装"
        return 0
    fi
    # 2) 预卸之前验证离线集: 关注包必须有 deb; 并先**只读**算出将被预卸的互斥提供者,
    #    再从依赖预检的"已装提供者"里排除它们 —— 不能拿马上要被 purge 的包满足依赖
    #    (例: 待装集里某包 Depends: systemd-timesyncd, 而它会为装 chrony 被预卸)。
    for p in ${want}; do
        if dpkg-query -W -f='${Status}' "${p}" 2>/dev/null | grep -q "install ok installed"; then
            continue
        fi
        _has=0
        for f in "${d}/${p}_"*.deb; do [ -f "${f}" ] && { _has=1; break; }; done
        if [ "${_has}" != "1" ]; then
            echo "  [deb-install] 离线集缺少 ${p} 的 deb; 中止(未预卸任何互斥包)" >&2
            return 1
        fi
    done
    # 预卸集合(只读判定, 不改节点): 与步骤 3 的备份/步骤 4 的 purge 使用同一份列表
    for p in ${want}; do
        dpkg-query -W -f='${Status}' "${p}" 2>/dev/null | grep -q "install ok installed" && continue
        for c in $(_pkg_conflict_providers "${p}"); do
            case " ${want} " in *" ${c} "*) continue ;; esac
            dpkg-query -W -f='${Status}' "${c}" 2>/dev/null | grep -q "install ok installed" || continue
            _seen=0
            for _pc in ${purge_providers[@]+"${purge_providers[@]}"}; do
                [ "${_pc}" = "${c}" ] && { _seen=1; break; }
            done
            [ "${_seen}" = "1" ] && continue
            purge_providers+=("${c}")
        done
    done
    # shellcheck disable=SC2086
    _DEB_PURGE_EXCLUDE="${purge_providers[*]:-}"
    if ! _deb_set_missing ${list}; then
        unset _DEB_PURGE_EXCLUDE
        return 1
    fi
    # Pre-Depends 必须在 **unpack 时**就绪: 只能由"已装(排除预卸) ∪ 排在前面的同批 deb"
    # 满足。这里按该约束重排安装顺序(同批提供者提前); 无提供者/循环依赖 → 预卸前拒绝。
    # (Depends 可延后到 configure 阶段补齐, 不要求顺序。)
    if ! ordered="$(_deb_pre_depends_order ${list})"; then
        unset _DEB_PURGE_EXCLUDE
        return 1
    fi
    unset _DEB_PURGE_EXCLUDE
    list="${ordered}"
    # 3) 预卸前备份将被替换的互斥提供者(回滚包+配置文件); 任一缺失则拒绝预卸。
    for c in ${purge_providers[@]+"${purge_providers[@]}"}; do
        # 本次运行私有的回滚目录(懒创建): 并发/重跑不会互相清掉备份
        if [ -z "${rollback_root}" ]; then
            rollback_root="$(mktemp -d /tmp/cubestack-time-daemon-rollback.XXXXXX)" || return 1
        fi
        _time_daemon_backup "${c}" "${d}" "${rollback_root}" || return 1
    done
    # 4) 预卸互斥包(失败即中止; 未安装目标包)
    for c in ${purge_providers[@]+"${purge_providers[@]}"}; do
        echo "  [deb-install] 预卸互斥包 ${c}(与待装 ${want} 冲突, dpkg 级直卸)"
        if ! dpkg --purge "${c}" >>"${dlog}" 2>&1; then
            echo "  [deb-install] 预卸 ${c} 失败; 中止安装(未安装 ${want})" >&2
            tail -8 "${dlog}" | sed 's/^/      /' >&2
            _time_daemon_restore "${c}" "${rollback_root}" || true
            echo "  [deb-install] 回滚现场保留: ${rollback_root}(回滚 deb/配置未删除)" >&2
            return 1
        fi
    done
    # 5) 批量安装
    # shellcheck disable=SC2086
    local ok_n=0 fail_n=0
    if dpkg -i ${list} >>"${dlog}" 2>&1; then
        # dpkg 返回 0 也不代表目标包已配置完成(postinst 失败可能留下 unpacked/half-configured);
        # 目标包未就绪时继续走逐包修复, 不能提前报成功.
        if assert_pkgs_ready ${want}; then
            echo "  [deb-install] dpkg 直装成功(跳过已装 ${n_skip}; 安装 $(echo ${list} | wc -w) 个)"
            [ -n "${rollback_root}" ] && rm -rf "${rollback_root}"
            return 0
        fi
        echo "  [deb-install] dpkg 返回成功但目标包未就绪(半装); 进入逐包修复..." >&2
    else
        echo "  [deb-install] 批量安装部分失败, 逐包隔离重试(明细: ${dlog}):"
    fi
    for f in ${list}; do
        if dpkg -i "${f}" >>"${dlog}" 2>&1; then ok_n=$((ok_n + 1)); else fail_n=$((fail_n + 1)); fi
    done
    echo "  [deb-install] 隔离结果: 成功 ${ok_n} / 失败 ${fail_n}"
    # 6) 目标包未就绪且预卸过旧提供者 → 清理半装目标并回滚旧提供者
    target_ok=1
    for p in ${want}; do
        dpkg-query -W -f='${Status}' "${p}" 2>/dev/null | grep -q "install ok installed" || target_ok=0
    done
    if [ "${target_ok}" != "1" ] && [ "${#purge_providers[@]}" -gt 0 ]; then
        echo "  [deb-install] 替换失败, 回滚时间同步提供者: ${purge_providers[*]}" >&2
        for p in ${want}; do
            dpkg-query -W -f='${Status}' "${p}" 2>/dev/null | grep -q "install ok installed" \
                || dpkg --purge --force-depends "${p}" >>"${dlog}" 2>&1 || true
        done
        for c in ${purge_providers[@]+"${purge_providers[@]}"}; do
            _time_daemon_restore "${c}" "${rollback_root}" || true
        done
    fi
    [ "${fail_n}" -gt 0 ] && tail -8 "${dlog}" | sed 's/^/      /'
    if [ "${target_ok}" = "1" ] && [ "${fail_n}" -eq 0 ]; then
        [ -n "${rollback_root}" ] && rm -rf "${rollback_root}"
        return 0
    fi
    if [ -n "${rollback_root}" ]; then
        echo "  [deb-install] 回滚现场保留: ${rollback_root}(回滚 deb/配置未删除)" >&2
    fi
    return 1
}

assert_pkgs_ready() {
    local p
    for p in "$@"; do
        dpkg-query -W -f='${Status}' "${p}" 2>/dev/null | grep -q "install ok installed" \
            || { echo "PKG-MISSING:${p}"; return 1; }
    done
    return 0
}
DEBLIB
}

# ---------------- 共用 MetalLB VIP 的约定(多服务共用一个 IP、不同端口) ----------------
# 默认关闭: 共用 VIP 需要**每个共用方**都带同一个 sharing key 注解, MetalLB 才肯把同一地址
# 分给多个 Service。约定集中在这里, 是因为它必须**三处完全一致**, 分散写必有一处漂移:
#   ① tools/k8s/sync-kubespray-config.sh —— 写进 registry 的 kubespray manifest(registry_service_annotations)
#   ② 将来若要再让某个 Service 与 registry 共用 VIP(如统一网关数据面), 复用同一组变量即可
# ⚠ 注解键名随 MetalLB 版本演进: v0.13.x 用 metallb.universe.tf/allow-shared-ip,
#   新版(v0.14+)改 metallb.io/allow-shared-ip。本集群实测 v0.13.9 → 用前者(可用变量覆盖)。
# ⚠ 共用的硬前提(缺一不可): 端口不重叠 / externalTrafficPolicy 一致(都 Cluster) /
#   两边都显式请求同一 IP(spec.loadBalancerIP)。
SHARED_VIP_ANNOTATION="${SHARED_VIP_ANNOTATION:-metallb.universe.tf/allow-shared-ip}"
SHARED_VIP_KEY="${SHARED_VIP_KEY:-cubestack-shared-vip}"

# ---------------- 规律 NodePort 分配(共享, 供各类 *-external/NodePort 服务复用) ----------------
# 让"连续规律端口"(mon a/b/c → 30100/30101/30102)与"自动分配"统一走一个入口,
# 其他模块回调本函数即可得到同样的端口序列(base 连续 + 上限校验)。
# 用法: nodeport_alloc <base> <count> <max> [off]
#   base  = 起始端口; 空/0 → 自动分配(输出空字符串, 由 kube-apiserver 随机)
#   count = 需要的端口个数(用于 base+0..base+count-1 的总上限校验)
#   max   = 硬上限(一般 = kube-apiserver --service-node-port-range 上限; 扩 range 时调大)
#   off   = (可选)本次要第几个偏移量(0 起); 输出 base+off; 省略 → 输出 base+count-1(即最后一个, 便于校验)
# ⚠ 校验: base..base+count-1 全部 ≤ max, 且 base >= 30000(K8s 默认下限), 超则 err + exit 1。
# 示例:
#   nodeport_alloc 30100 3 32767        # → 30102(校验 base..base+2 ≤ 32767 后打印最后一个)
#   nodeport_alloc 30100 3 32767 1      # → 30101
#   nodeport_alloc "" 3 32767 0         # → (空)
nodeport_alloc() {
    local base="$1" count="$2" max="$3" off="$4" np
    if [ -z "${base}" ]; then
        echo ""; return 0
    fi
    # 校验: base..base+count-1 全部 ≤ max, 且 base ≥ 30000(默认下限)
    if [ -n "${count}" ] && [ "${count}" -gt 0 ] 2>/dev/null \
       && [ "$(( base + count - 1 ))" -gt "${max}" ] 2>/dev/null; then
        err "规律 NodePort 超上限: base=${base} count=${count} 末端口=$(( base + count - 1 )) > max=${max}; 需先扩 apiserver service-node-port-range, 或调小 base/count"; exit 1
    fi
    [ "${base}" -lt 30000 ] 2>/dev/null \
        && err "规律 NodePort base=${base} < 30000(K8s 默认 service-node-port-range 下限); 请用 30000-40000 区间" && exit 1
    if [ -z "${off}" ]; then
        echo "$(( base + count - 1 ))"     # 省略 off: 打印区间末端口(base+count-1)
    else
        echo "$(( base + off ))"           # 指定 off: 打印 base+off
    fi
}

# ---------------- CRD Established 等待(共享, 防 apply 竞态) ----------------
# CRD 同批 apply 后 API server 需要时间注册 group/version(Established), 期间 apply
# 依赖该 CRD 的资源会报 "no matches for kind" / "server doesn't have a resource type"
# (discovery 未刷新)。所有"先 apply CRD manifest、后建 CR 资源"的模块统一用本函数
# 等待: ① CRD 对象 Established; ② discovery 已能看到该资源(plural 验证)。
# 前置: 已调用 init_remote_kubectl(需要 SSH/K)。
# 用法: wait_crd_established <crd名> <plural资源名> [重试次数=24(每次5s)] → 退出码 0=就绪
wait_crd_established() {
    local crd="$1" plural="$2" tries="${3:-24}" t ok=0
    for t in $(seq 1 "${tries}"); do
        # ① CRD Established(对象可见 + 条件就绪)
        if SSH "${K} wait --for condition=Established crd/${crd} --timeout=5s >/dev/null 2>&1"; then
            # ② discovery 可见该资源(kubectl 缓存/聚合层可能瞬时未刷新, 单独验证)
            if SSH "${K} get ${plural} -A >/dev/null 2>&1"; then
                ok=1; break
            fi
        fi
        [ "${t}" -lt "${tries}" ] && sleep 5
    done
    [ "${ok}" = "1" ] || { warn "  CRD ${crd} 在 $((tries * 5))s 内未就绪(Established/discovery); 用 kubectl get crd ${crd} 复查"; return 1; }
    return 0
}

# ---------------- 集群内置 registry 就绪等待(共享, 防 MetalLB 竞态) ----------------
# MetalLB Layer2 VIP 出现后, speaker ARP 通告与 kube-proxy DNAT 规则需时间才生效;
# kubespray 刚部署完时 speaker 冷启动可能被 liveness 误杀重启, registry pod 可能仍在拉镜像,
# → 所有连 registry 的模块统一用本函数重试(默认 90s, 每 2s), 避免误报不可达。
# 注: 不能用 ping VIP 判活(ICMP 无 DNAT 规则必回 "port unreachable"), 只能 curl 服务端口。
# 用法: wait_registry_ready <url> [重试次数=45] → 退出码 0=可达
wait_registry_ready() {
    local url="$1" tries="${2:-45}" t
    for t in $(seq 1 "${tries}"); do
        curl -s -m 8 "${url}" >/dev/null 2>&1 && return 0
        [ "${t}" -lt "${tries}" ] && { say "  ${url} 未就绪, 等待第 ${t}/${tries} 次(MetalLB 数据面/registry pod 初始化) ..."; sleep 2; }
    done
    return 1
}

# ---------------- 宿主机 /etc/hosts 收敛(共享, 防多集群残留 + 防重复行) ----------------
# 多套集群/换环境时, 同一域名(registry.cubestack.io / k8s-api.cubestack.io / 节点主机名)会在
# /etc/hosts 残留多个旧 IP 行; getent 命中旧 IP → push/helm/kubectl 打到旧集群 → 误报失败。
# 固定套路: 【先无条件删除该域名所有旧行, 再追加当前 IP 一行】。
# ⚠ 不要加 "grep 已匹配则跳过" 的幂等守卫: 守卫会因第一行旧 IP 已匹配而跳过追加,
#   新 IP 永远写不进去 —— 正是多行残留累积的根因(历史 _ensure_hosts 的 bug)。
# 用法: ensure_hosts_entry <ip> <domain>; 非 root 时静默失败, 调用方用 grep 校验 + warn。
#
# ★ bind-mount 安全: 不能用 sed -i / awk -i inplace(它们=写临时文件再 rename 覆盖)。
#   容器(cli 镜像/installer)内 /etc/hosts 是 docker bind-mount, rename 会
#   "Device or resource busy" 失败 → 旧行删不掉、只剩追加 → 同一域名多行残留(历史根因)。
#   【优先用】sed '/<域名>/d' /etc/hosts | sponge /etc/hosts(moreutils, CLI 镜像已预装)
#   做"删旧行→原地覆盖写"; 非容器环境(宿主机/节点, 未必有 sponge)回退
#   "sed 过滤 → 临时文件 + cat 覆盖写"(同样不 rename, bind-mount 与普通 FS 都安全)。
#   两种分支都是先删该域名【所有】旧行, 再追加当前 IP 一行。
# 删除 hosts 中"某个字段**完整等于** <域名>"的字段; 同一行的其它 hostname/别名与注释保留,
# 只有整行 hostname 都被删空时才丢弃该行。
# ★ 不能再用 sed "/${dom}/d" 的子串匹配: 节点 hostname 是 'k8s' 时会把刚写的
#   k8s-api.cubestack.io 行一起删掉; 而整行删除会连带丢掉同行其它别名(CodeRabbit 2026-11-19)。
# 用法: _hosts_filter_domain <domain> < /etc/hosts > filtered
_hosts_filter_domain() {
    awk -v d="$1" '
        /^[[:space:]]*(#|$)/ { print; next }
        {
            out = $1
            kept = 0
            for (i = 2; i <= NF; i++) {
                if ($i ~ /^#/) {
                    for (j = i; j <= NF; j++) out = out " " $j
                    break
                }
                if ($i == d) continue
                out = out " " $i
                kept = 1
            }
            if (kept) print out
        }'
}

ensure_hosts_entry() {
    local ip="$1" dom="$2"
    [ -n "${ip}" ] && [ -n "${dom}" ] || return 0
    local t="/etc/hosts.$$"
    if command -v sponge >/dev/null 2>&1; then
        _hosts_filter_domain "${dom}" < /etc/hosts | sponge /etc/hosts 2>/dev/null || return 0
    else
        _hosts_filter_domain "${dom}" < /etc/hosts > "${t}" 2>/dev/null || return 0
        cat "${t}" > /etc/hosts 2>/dev/null || { rm -f "${t}"; return 0; }
        rm -f "${t}"
    fi
    printf '%s %s\n' "${ip}" "${dom}" >> /etc/hosts 2>/dev/null || true
}

# 取域名解析到的 IPv4(优先 ahostsv4, 避免 AAAA 记录抢先让 getent hosts 返回 IPv6;
# 不支持 ahostsv4 的系统回退 getent hosts)。解析不到输出空。
# 用法: ip="$(resolve_host_ipv4 <domain>)"
resolve_host_ipv4() {
    local dom="$1"
    [ -n "${dom}" ] || return 0
    { getent ahostsv4 "${dom}" 2>/dev/null || getent hosts "${dom}" 2>/dev/null; } | awk '{print $1; exit}'
}

# 幂等追加【整块】宿主机 hosts 条目(与 ensure_hosts_entry 同套防重复理念, 适用于多行块):
#   · 命中任意主机名(含 k8s-api.cubestack.io / k8s-api.nova.local / nova-k8s-* / node-* 旧版裸条目)即视为已有该块,
#     【先删除旧块标记段 + 匹配主机名的裸行, 再追加新块】, 主机名→IP 永不重复。
#   · 块标记仅保留一段, 重复追加(历史版本多次写入)也会被收敛成一段。
#   · bind-mount 安全(同 ensure_hosts_entry): 过滤→sponge 或临时文件+cat 覆盖写。
# 用法: ensure_hosts_block <块首注释> <块尾注释> <<< 块内容(以 EOF 结尾)
ensure_hosts_block() {
    local start="$1" end="$2" content
    content="$(cat)"
    [ -n "${content}" ] || return 0
    local t="/etc/hosts.$$"
    if command -v sponge >/dev/null 2>&1; then
        sed -e "/${start}/,/${end}/d" \
            -e '/nova-k8s-\(master\|node\)/d' \
            -e '/node-[0-9]/d' \
            -e '/k8s-api\.\(nova\.local\|cubestack\.io\)/d' \
            /etc/hosts | sponge /etc/hosts 2>/dev/null || return 0
    else
        sed -e "/${start}/,/${end}/d" \
            -e '/nova-k8s-\(master\|node\)/d' \
            -e '/node-[0-9]/d' \
            -e '/k8s-api\.\(nova\.local\|cubestack\.io\)/d' \
            /etc/hosts > "${t}" 2>/dev/null || return 0
        cat "${t}" > /etc/hosts 2>/dev/null || { rm -f "${t}"; return 0; }
        rm -f "${t}"
    fi
    printf '%s\n' "${content}" >> /etc/hosts 2>/dev/null || true
}

# ---------------- 节点侧 /etc/hosts: 把 NODES 的 hostname → IP 同步到所有节点 ----------------
# 背景(2026-10-23 实机 MCCL/RoCE): NODES 的 hostname 是 kubespray inventory / K8s 节点名,
#   但 installer 此前只写**部署机** /etc/hosts, 节点侧没有这些 hostname 的解析。hostNetwork
#   Pod 按 hostname 找对端(MCCL socket)时 getent 失败 → 回退 127.0.0.1 → 多机通信失败。
# 做法(幂等, 不碰 /etc/hostname):
#   · 每台节点先删除**任一字段**等于受管 hostname 的旧行(含 127.0.1.1 / 换 IP 残留), 再追加当前映射;
#   · 重复执行每个 hostname 恰好一行; 不改节点实际主机名, 只加 alias;
#   · 远端写入用 SSH + sudo(密钥优先, 失败回退 sshpass 密码), 与扩容模块同款;
#   · 任一节点失败 → 打印节点清单并 return 1(调用方必须中止或显式告警, 不得静默成功)。
# 前置: load_config 已执行(NODES / SSH_KEY_* / SSH_DEFAULT_PASSWORD)。
# 用法: sync_nodes_hosts_remote || exit 1
sync_nodes_hosts_remote() {
    local line hn ip user pw key tmp e
    local -a entries=() targets=()
    local -A seen=()
    for line in "${NODES[@]:-}"; do
        [ -z "${line}" ] && continue
        node_parse "${line}"
        [ -n "${NODE_IP}" ] && [ -n "${NODE_HOSTNAME}" ] || continue
        [ "${NODE_HOSTNAME}" = "-" ] && continue
        [ -n "${seen[${NODE_HOSTNAME}]:-}" ] && continue
        seen["${NODE_HOSTNAME}"]=1
        entries+=("${NODE_IP} ${NODE_HOSTNAME}")
        targets+=("${NODE_HOSTNAME}|${NODE_IP}|${NODE_USER}|${NODE_PW}")
    done
    # ★ issue #187: API/registry 域名也写到**每个节点**, 而不只是部署机。
    #   kubeadm join / bootstrap token 在节点上执行, 节点 /etc/hosts 缺 API_DOMAIN 会
    #   `lookup k8s-api.cubestack.io: no such host`; 容器安装(--network host)时部署机的
    #   /etc/hosts 是容器私有 bind-mount, 写不到节点, 只能靠这里远端写入。
    #   入口地址用 api_entry_addr(): 显式外部 LB(API_EXTERNAL_ADDR) > 已绑 VIP > 首个 master,
    #   与 10_api_local_lb / 07_k8s_scale 的"节点域名行指向当前入口"口径一致。
    if [ -n "${API_DOMAIN:-}" ]; then
        _api_entry="$(api_entry_addr 2>/dev/null || true)"
        [ -n "${_api_entry}" ] && entries+=("${_api_entry} ${API_DOMAIN}")
    fi
    if [ -n "${REGISTRY_DOMAIN:-}" ] && [ -n "${REGISTRY_IP:-}" ]; then
        entries+=("${REGISTRY_IP} ${REGISTRY_DOMAIN}")
    fi
    unset _api_entry
    if [ "${#entries[@]}" -eq 0 ]; then
        warn "  NODES 无可同步的 hostname/IP, 跳过节点侧 /etc/hosts"
        return 0
    fi
    local managed=""
    for e in "${entries[@]}"; do managed="${managed} ${e#* }"; done
    managed="${managed# }"
    key="${SSH_KEY_DIR:-${HOME}/.ssh}/${SSH_KEY_NAME:-cubestack_k8s}"

    # 远端脚本: 过滤旧行(任一字段命中受管 hostname) + 追加当前映射, 原地覆盖写(不 rename)
    tmp="$(mktemp)"
    {
        cat <<'EOS'
#!/bin/bash
set -e
tmp="$(mktemp)"
trap 'rm -f "$tmp"' EXIT
EOS
        printf 'managed=%q\n' "${managed}"
        cat <<'EOS'
awk -v managed="$managed" 'BEGIN { n=split(managed, a, " "); for (i=1;i<=n;i++) m[a[i]]=1 }
/^[[:space:]]*(#|$)/ { print; next }
{ out=$1; kept=0
  for (i=2;i<=NF;i++) { if ($i ~ /^#/) { for (j=i;j<=NF;j++) out=out" "$j; break }
                        if (!m[$i]) { out=out" "$i; kept=1 } }
  if (kept) print out }' /etc/hosts > "$tmp"
EOS
        for e in "${entries[@]}"; do
            printf 'printf "%%s\\n" %q >> "$tmp"\n' "${e}"
        done
        printf 'cat "$tmp" > /etc/hosts\n'
    } > "${tmp}"

    local failed="" rcmd
    for line in "${targets[@]}"; do
        IFS='|' read -r hn ip user pw <<< "${line}"
        rcmd="sudo bash -s"; [ "${user}" = "root" ] && rcmd="bash -s"
        if [ -f "${key}" ] && ssh -i "${key}" -o BatchMode=yes ${SSH_OPTS} -o ConnectTimeout=8 \
                "${user}@${ip}" "${rcmd}" < "${tmp}" >/dev/null 2>&1; then
            continue
        fi
        if [ -n "${pw}" ] && command -v sshpass >/dev/null 2>&1 && \
            env SSHPASS="${pw}" sshpass -e ssh ${SSH_OPTS} \
                -o ConnectTimeout=8 -o PreferredAuthentications=password -o PubkeyAuthentication=no \
                "${user}@${ip}" "${rcmd}" < "${tmp}" >/dev/null 2>&1; then
            continue
        fi
        warn "  ${hn}(${ip}) 节点侧 /etc/hosts 写入失败(密钥/密码均不可达)"
        failed="${failed} ${hn}(${ip})"
    done
    rm -f "${tmp}"
    if [ -n "${failed}" ]; then
        err "  节点侧 /etc/hosts 同步失败:${failed}"
        err "  → 修复 SSH/免密后重跑; 否则 hostNetwork Pod 可能无法按 hostname 解析对端(回退 127.0.0.1)"
        return 1
    fi
    ok "  节点侧 /etc/hosts 同步完成(${#entries[@]} 个 hostname/域名 → ${#targets[@]} 个节点)"
    return 0
}

# ---------------- 宿主机 kubectl/helm 访问集群(共享, 防 TLS/DNAT 坑) ----------------
# 从第一个 master 下载 /etc/kubernetes/admin.conf 并同步到 ~/.kube/config, 同时:
#   ① server 改写为证书 SAN 内的 API_DOMAIN(k8s-api.cubestack.io) —— admin.conf 默认
#      直连 master IP, 证书 SAN 常不含该 IP → 宿主机 kubectl 会 TLS x509 校验失败;
#   ② 调用 tools/lb/setup-api-expose.sh 幂等配置宿主机 6443→first master 的 DNAT
#      (PREROUTING + OUTPUT), 让 API_DOMAIN 从宿主机可访问。
# 所有连 API 的模块(metax_gpu/ceph_*/...)统一复用本函数, 不各自复制。
# 用法: sync_kubeconfig → 退出码 0=宿主机可访问集群
sync_kubeconfig() {
    local tmp newctx
    tmp="$(mktemp)"
    local fm="${FIRST_MASTER:-$(first_master_ip)}"
    [ -n "${fm}" ] || { rm -f "${tmp}"; err "未找到 master 节点(无法下载 admin.conf)"; return 1; }
    # admin.conf 属 root(600), scp 会 Permission denied → 用 ssh + sudo cat 读取
    # BatchMode=yes: 密钥失败立即返回(不读 tty 密码提示; 交互终端下读 tty 会 SIGTTIN
    #   永久卡死, 见 ceph-detect-disks.sh 2026-09-09 注释)
    local _fm_user; _fm_user="$(ssh_user_for_ip "${fm}")"
    ssh -i "${SSH_KEY:-${HOME}/.ssh/cubestack_k8s}" ${SSH_OPTS} -o BatchMode=yes -o ConnectTimeout=8 \
        "${_fm_user}@${fm}" "sudo cat /etc/kubernetes/admin.conf" > "${tmp}" 2>/dev/null \
        || { rm -f "${tmp}"; return 1; }
    [ -s "${tmp}" ] || { rm -f "${tmp}"; return 1; }
    # ★ server 改写为证书 SAN 内的 API_DOMAIN(直连 master IP 不在 SAN → TLS 校验失败)
    API_DOMAIN="${API_DOMAIN:-k8s-api.cubestack.io}"
    sed -i -E "s|(server:[[:space:]]*https?://)[^:/]+(:[0-9]+)|\1${API_DOMAIN}\2|" "${tmp}"
    mkdir -p "${HOME}/.kube"
    # ★ `|| true`: kubeconfig 里没有 current-context 时 grep 无匹配, set -e+pipefail 会让这个
    #   赋值带走调用方(下面只在 newctx 非空时才重命名 ctx, 语义上本就允许为空)。
    newctx="$(grep -E '^[[:space:]]*current-context:' "${tmp}" | head -1 | awk '{print $2}' || true)"
    if [ -f "${HOME}/.kube/config" ]; then
        # 合并(新 admin.conf 在前, 同名校则新集群优先); 合并失败则直接覆盖
        KUBECONFIG="${tmp}:${HOME}/.kube/config" kubectl config view --flatten > "${tmp}.merged" 2>/dev/null \
            && mv "${tmp}.merged" "${HOME}/.kube/config" || cp "${tmp}" "${HOME}/.kube/config"
    else
        cp "${tmp}" "${HOME}/.kube/config"
    fi
    [ -n "${newctx}" ] && KUBECONFIG="${HOME}/.kube/config" kubectl config use-context "${newctx}" >/dev/null 2>&1 || true
    # ★ 强制收敛: 合并可能保留旧集群残留(如 lb.k8s.local / 直连 master IP, 不在证书 SAN → TLS 失败)。
    #   只把当前 context 对应 cluster 的 server 改写为 SAN 内 API_DOMAIN(保留证书校验), 不动其它集群。
    #   注意: K/_ctx/_cl 必须 local —— 各 addon 模块(metax_gpu/ceph_*)顶层也有同名
    #   全局 K(远端 kubectl), 若此处用全局并 unset 会把调用方的 K 冲掉 → set -u 报 unbound。
    local K _ctx _cl
    K="KUBECONFIG=${HOME}/.kube/config kubectl"
    _ctx="$(${K} config current-context 2>/dev/null || echo "${newctx}")"
    _cl="$(${K} config view -o jsonpath="{.contexts[?(@.name==\"${_ctx}\")].context.cluster}" 2>/dev/null | head -1 || true)"
    if [ -n "${_cl}" ]; then
        ${K} config set-cluster "${_cl}" --server="https://${API_DOMAIN}:6443" >/dev/null 2>&1 || true
    fi
    chmod 600 "${HOME}/.kube/config"
    rm -f "${tmp}"
    # ★ 宿主机 /etc/hosts 收敛两个受管域名(换环境旧 IP 残留会让 getent 命中旧集群 → 误报失败)。
    #   ensure_hosts_entry 的语义 = 先删该域名**所有**旧行, 再写当前一行(重复行不留存)。
    #   · API_DOMAIN → **api_entry_ip()**(显式 API_ENTRY_IP > kube-vip 已绑 ⇒ VIP > 首个 master)。
    #     ⚠ 不用 API_IP —— 那是"能通 NodePort 的节点 IP"语义(见其定义处注释)。本行原先写的就是
    #     API_IP, 而下面 setup-api-expose.sh 用 api_entry_ip()(双保险的那一半是对的): 两者不一致时
    #     以**后写者**为准, 故宿主机曾长期把 k8s-api.cubestack.io 解析到 192.0.2.28(单点)而不是
    #     已就绪的 VIP 192.0.2.240(2026-09-28 实机)。现两处同源。
    #   · REGISTRY_DOMAIN → REGISTRY_IP(MetalLB VIP; NodePort 模式为派生出的节点 IP)。
    #     补在这里的原因: 本函数是宿主机侧 kubectl/helm 消费者的公共入口(metax_gpu/
    #     multus/rdma/ceph + 接入引导都会走)⇒ 受管域名**每轮安装都收敛一次**, 不必等各自的 addon 模块。
    local _api_entry
    _api_entry="$(api_entry_ip 2>/dev/null)" || _api_entry="${API_IP}"
    ensure_hosts_entry "${_api_entry}" "${API_DOMAIN}"
    [ -n "${REGISTRY_DOMAIN:-}" ] && [ -n "${REGISTRY_IP:-}" ] && \
        ensure_hosts_entry "${REGISTRY_IP}" "${REGISTRY_DOMAIN}"
    # 宿主机 DNAT(6443→first master): 让 API_DOMAIN 从宿主机可达(幂等)
    bash "${SCRIPT_DIR}/tools/lb/setup-api-expose.sh" >/dev/null 2>&1 || \
        sudo bash "${SCRIPT_DIR}/tools/lb/setup-api-expose.sh" >/dev/null 2>&1 || true
    # 校验: 经 API_DOMAIN 访问集群
    if KUBECONFIG="${HOME}/.kube/config" timeout 15 kubectl get nodes --no-headers >/dev/null 2>&1; then
        return 0
    fi
    # ★ 失败时给**可行动**的诊断(2026-09-29 实机, 排查了数小时):
    #   同网段两套集群共用同一个 API VIP(K8S_API_VIP)时, 两边的 kube-vip 都持有该地址 ⇒
    #   到 VIP 的流量**随机落到任一集群的 apiserver** ⇒ kubectl 时好时坏地报
    #   `x509: certificate signed by unknown authority`; 而下面的校验把输出重定向丢了 ⇒
    #   现场只能看到"admin.conf 下载/同步失败", 完全看不出真因。
    #   判据(自包含, 不需要本机有集群 pki): 连取几次 VIP 上的服务端证书指纹 —— 出现**多个不同**指纹
    #   = 该地址被多个 apiserver 共用。
    local _fps="" _i _fp _uniq=0
    if command -v openssl >/dev/null 2>&1; then
        for _i in 1 2 3 4; do
            _fp="$(timeout 8 bash -c "echo | openssl s_client -connect ${API_DOMAIN}:6443 -servername ${API_DOMAIN} 2>/dev/null | openssl x509 -noout -fingerprint -sha256 2>/dev/null" || true)"
            [ -n "${_fp}" ] && _fps="${_fps}${_fp}"$'\n'
            sleep 1
        done
        _uniq="$(printf '%s' "${_fps}" | sed '/^$/d' | sort -u | wc -l | tr -d ' ')"
    fi
    if [ "${_uniq:-0}" -ge 2 ]; then
        err "  ${API_DOMAIN}:6443 的服务端证书指纹在 4 次探测中**不一致**(共 ${_uniq} 种)⇒ 该地址被**多个 apiserver 共用**!"
        err "  最可能: 同网段还有另一套集群, 其 kube-vip 也持有同一个 K8S_API_VIP(或 MetalLB 池重叠)。"
        err "  处置(二选一): ①给两套集群分配不同的 K8S_API_VIP + METALLB_POOL(cluster.conf), 再重跑;"
        err "              ②先拆除另一套集群(注意: 覆盖安装只会清 inventory 内的节点, 另一套的节点不在其中)"
    elif [ "${_uniq:-0}" = "1" ]; then
        err "  ${API_DOMAIN}:6443 证书指纹稳定 ⇒ 非多集群抢 VIP; 请在 master 本机 kubeconfig 上核对集群健康"
    else
        err "  未能从 ${API_DOMAIN}:6443 取到服务端证书(网络/DNS/openssl 缺失?) —— 请手工复核"
    fi
    return 1
}

# 节点类型判断(vm=虚拟机 / bm=裸金属): 仅对含类型信息的行(旧格式 / VM 配置文件)有效
# 用法: node_is_vm <role> <mac> <mem_g> <node_type> → 退出码 0=是虚拟机
node_is_vm() {
    local role="$1" mac="$2" mem="$3" ntype="$4"
    case "${ntype}" in
        vm) return 0 ;;
        bm) return 1 ;;
    esac
    # 未显式指定类型: 回退推断
    [ "${role}" = "master" ] && return 0
    [ -n "${mac}" ] && [ "${mac}" != "-" ] && [ "${mem:-0}" -gt 0 ]
}

# ---------------- VM 创建配置(独立于 cluster.conf, 集中管理虚拟机规格) ----------------
# cluster.conf 的 NODES 不区分 vm/bm(5字段); 需要创建虚拟机的节点统一在
#   deployments/scripts/tools/vm/vm-nodes.conf 中定义(10字段格式, 见该文件头部注释)。
# 创建虚拟机的脚本(tools/vm/*)读取本配置; 创建成功后自动把 5 字段信息注入 cluster.conf。
VM_NODES_CONF="${VM_NODES_CONF:-${SCRIPT_DIR}/tools/vm/vm-nodes.conf}"
# source vm-nodes.conf(虚拟机创建 + 虚拟网络变量 + VM_NODES 10字段数组):
#   · 集中 VM 专属配置(BASE_IMG/VM_DISK_DIR/VM_SSH_USERS/VM_SUBNET/BRIDGE/NET_MODE/NAT_*/PHYS_WORKER_NET),
#     与 cluster.conf 解耦; 所有引用这些变量的脚本(tools/vm/*, tools/net/*, 01_vm_network)统一经 lib-common 拿到。
#   · 无 VM 的纯裸金属集群: 文件不存在则跳过(变量回退到各自默认值)。
vm_conf_load() {
    [ -f "${VM_NODES_CONF}" ] || return 0
    # 容错: 文件不合法不阻断(变量回退默认)
    source "${VM_NODES_CONF}" 2>/dev/null || true
}
vm_conf_entries() {   # 输出 VM_NODES 数组中 10 字段节点行(定义于 vm-nodes.conf)
    local i
    # 直接遍历 VM_NODES 数组(需已 source vm-nodes.conf); 未 source 时回退 sed 解析
    if declare -p VM_NODES >/dev/null 2>&1; then
        for i in "${VM_NODES[@]:-}"; do echo "${i}"; done
        return 0
    fi
    sed -n 's/^[[:space:]]*"\(.*\)"[[:space:]]*$/\1/p' "${VM_NODES_CONF}" 2>/dev/null
}
vm_conf_has_nodes() {   # 是否有 VM 定义(供"含 VM 集群 / 全裸金属"判断)
    [ -n "$(vm_conf_entries)" ]
}
vm_conf_has_node() {    # <hostname> → 退出码 0=该节点在 VM 配置中(是虚拟机)
    local h="$1" line
    for line in $(vm_conf_entries); do
        [ -z "${line}" ] && continue
        node_parse "${line}"
        [ "${NODE_HOSTNAME}" = "${h}" ] && return 0
    done
    return 1
}

# 获取根目录(供其它脚本引用路径)
repo_root() { echo "${REPO_ROOT}"; }

# ---------------- 节点注册到 cluster.conf ----------------
# 将节点信息写入 config/cluster.conf 的 NODES 数组(新5字段格式, 幂等)
# 用法: register_node_to_conf <role> <hostname> <ip> <user> <password>
#   password 为 "-" 表示用默认(SSH_DEFAULT_PASSWORD)
#   (向后兼容: 传 9 参数旧格式时取 role/hostname/ip/user=8/pw=9, 忽略 mac/mem/cpu/disk)
register_node_to_conf() {
    local role="$1" hostname="$2" ip="$3" user pw
    if [ $# -ge 9 ]; then
        user="$8"; pw="$9"     # 旧 9 参数调用(含 mac/mem/cpu/disk)
    else
        user="$4"; pw="$5"
    fi
    local conf_file="${CLUSTER_CONF:-${REPO_ROOT}/config/cluster.conf}"

    [ -f "${conf_file}" ] || { warn "cluster.conf 不存在: ${conf_file}, 跳过注册 ${hostname}"; return 0; }
    [ -w "${conf_file}" ] || { warn "cluster.conf 不可写: ${conf_file}, 跳过注册 ${hostname}"; return 0; }

    # 已存在则跳过(幂等)
    if grep -qF "${hostname}," "${conf_file}" 2>/dev/null; then
        echo -e "\033[33m⚠ ${hostname} 已在 ${conf_file} 中注册,跳过\033[0m"
        return 0
    fi

    local new_entry="\"${role},${hostname},${ip},${user},${pw}\""
    echo -e "\033[36m→ 注册节点到 ${conf_file}: ${new_entry}\033[0m"

    # 在 NODES=( 区块的结尾 ) 前插入新条目(awk 实现, 可靠)
    awk -v entry="  ${new_entry}" '
        /^NODES=\(/ { in_nodes=1 }
        in_nodes && /^\)/ {
            print entry
            in_nodes=0
        }
        { print }
    ' "${conf_file}" > "${conf_file}.tmp" && mv "${conf_file}.tmp" "${conf_file}"

    echo -e "\033[32m✅ ${hostname} 已注册到 cluster.conf\033[0m"
}

# ---------------- 用 VM 集合整体替换 cluster.conf NODES ----------------
# 创建虚拟机会话结束时, 将 vm-nodes.conf 决定的**全部** 5 字段 VM 条目作为
# cluster.conf NODES 的唯一内容(整体替换 NODES 区块, 非追加)。cluster.conf
# 不再区分 vm/bm: 纯虚拟机集群由本函数重建 NODES = 全部 VM; 裸金属集群不跑
# 创建脚本, 由用户在 cluster.conf 手动维护 5 字段节点。
# 用法: replace_nodes_to_conf <conf_file> <entry> [<entry> ...]
#   entry = "role,hostname,ip,ssh_user,ssh_password" (5字段, 密码 "-"=默认)
#   或通过环境变量 REPLACE_NODES_IFS 传入(条目以换行分隔, 便于带空格密码)。
replace_nodes_to_conf() {
    local conf_file="$1"; shift
    [ -f "${conf_file}" ] || { warn "cluster.conf 不存在: ${conf_file}, 跳过覆盖 NODES"; return 0; }
    [ -w "${conf_file}" ] || { warn "cluster.conf 不可写: ${conf_file}, 跳过覆盖 NODES"; return 0; }

    local entries=()
    while [ $# -gt 0 ]; do [ -n "${1}" ] && entries+=("${1}"); shift; done
    if [ -n "${REPLACE_NODES_IFS:-}" ]; then
        while IFS= read -r e; do [ -n "${e}" ] && entries+=("${e}"); done <<<"${REPLACE_NODES_IFS}"
    fi

    # 拼出 NODES 区块新内容(两空格缩进 + 双引号包裹, 换行分隔), 用 awk 整体替换旧条目。
    local _body=""
    local e
    for e in "${entries[@]:-}"; do _body="${_body}  \"${e}\"\n"; done
    awk -v body="$(printf '%b' "${_body}")" '
        /^NODES=\(/ { print; in_nodes=1; next }
        in_nodes && /^\)/ { printf "%s", body; print ")"; in_nodes=0; next }
        in_nodes { next }               # 丢弃旧的 NODES 条目行
        { print }
    ' "${conf_file}" > "${conf_file}.tmp" && mv "${conf_file}.tmp" "${conf_file}"

    ok "已用 ${#entries[@]} 个 VM 节点覆盖 cluster.conf NODES"
}

# ---------------- 离线文件就绪检查(醒目提示, 不阻断) ----------------
# 部署依赖离线 binary 与镜像(deployments/offline-files); 缺失时给出醒目提示与准备指引。
# 用法: check_offline_files   # 在 deploy-cluster.sh / 各模块开头调用
check_offline_files() {
    if [ ! -d "${OFFLINE_FILES_DIR:-}" ] || [ -z "$(ls -A "${OFFLINE_FILES_DIR:-/nonexistent}" 2>/dev/null)" ]; then
        echo ""
        echo -e "\033[41m\033[97m================================================================\033[0m"
        echo -e "\033[41m\033[97m ⚠⚠⚠  离线文件缺失: ${OFFLINE_FILES_DIR:-<未配置>} 为空或不存在  ⚠⚠⚠\033[0m"
        echo -e "\033[41m\033[97m  离线安装需要版本树(binary + 镜像), 请先挂载/拷贝:                  \033[0m"
        echo -e "\033[41m\033[97m   ① 版本树由外部打包流程物化, 挂载其 offline-files/ 到:            \033[0m"
        echo -e "\033[41m\033[97m      ${OFFLINE_FILES_DIR:-deployments/offline-files}/                                    \033[0m"
        echo -e "\033[41m\033[97m   ② 或指定版本树根: --release <版本> / CUBESTACK_RELEASE_ROOT        \033[0m"
        echo -e "\033[41m\033[97m   ③ kubespray 离线资源位于 ${LOCAL_REPO_DIR:-offline-files/kubespray}/    \033[0m"
        echo -e "\033[41m\033[97m      (镜像 images/ + 二进制 + packages/ 系统包)                    \033[0m"
        echo -e "\033[41m\033[97m================================================================\033[0m"
        echo ""
    fi
}

# ---------------- GPU 厂商探测(NVIDIA / 沐曦 / AMD) ----------------
# 用于“纯 CPU 环境”判定(2026-10-22 用户口径): 只有 **NVIDIA、沐曦、AMD 都未检测到**
# 才允许提示“纯 CPU”; 任一厂商有卡都不能称为纯 CPU。
#   NVIDIA: PCI vendor 0x10de(sysfs, 不依赖驱动) → 数量
#   MetaX : mx-smi 'Attached GPUs'(依赖驱动); mx-smi 缺失/执行失败 → unknown
#   AMD   : PCI vendor 0x1002 且 class 0x03xxxx(显示类)/0x12xxxx(处理加速器);
#           /dev/kfd 存在但 PCI 未命中时按 1 计(KFD 是 amdgpu 计算栈的强信号)
# 输出(stdout):
#   默认(兼容旧调用方): "<nvidia_count> <metax_count|unknown>"      ← 2 字段
#   with_amd=1:        "<nvidia_count> <metax_count|unknown> <amd_count|unknown>" ← 3 字段
# 用法: read -r nv mx <<< "$(node_gpu_probe <ip> [user])"                 # 旧契约
#       read -r nv mx amd <<< "$(node_gpu_probe <ip> [user] 1)"           # 含 AMD
# 前置: SSH_KEY 已设置(模块内 init_remote_kubectl 提供);
#       SSH 失败/不可达 → 2 字段 "0 unknown" / 3 字段 "0 unknown unknown"
node_gpu_probe() {
    local _ip="$1" _u="${2:-$(ssh_user_for_ip "$1")}" _with_amd="${3:-0}" _out
    [ "${_with_amd}" = "1" ] || _with_amd=0
    if ! _out="$(ssh -i "${SSH_KEY}" ${SSH_OPTS} -o BatchMode=yes -o ConnectTimeout=8 \
              "${_u}@${_ip}" "WITH_AMD=${_with_amd} bash -s" 2>/dev/null <<'REMOTE'
        nv=$(grep -l 0x10de /sys/bus/pci/devices/*/vendor 2>/dev/null | wc -l | tr -d " ")
        [ -n "${nv}" ] || nv=0
        if command -v mx-smi >/dev/null 2>&1; then
            if mxout=$(sudo mx-smi 2>/dev/null); then
                mx=$(printf "%s\n" "${mxout}" | awk "/Attached GPUs/{print \$NF}" | tr -d " ")
                [ -n "${mx}" ] || mx=0
            else
                mx=unknown
            fi
        else
            mx=unknown
        fi
        amd=0
        for f in /sys/bus/pci/devices/*/vendor; do
            [ "$(cat "$f" 2>/dev/null)" = "0x1002" ] || continue
            c=$(cat "$(dirname "$f")/class" 2>/dev/null)
            case "$c" in 0x03*|0x12*) amd=$((amd+1)) ;; esac
        done
        if [ "$amd" -eq 0 ] && [ -e /dev/kfd ]; then amd=1; fi
        if [ "$WITH_AMD" = "1" ]; then
            echo "${nv} ${mx} ${amd}"
        else
            echo "${nv} ${mx}"
        fi
REMOTE
)"; then
        if [ "${_with_amd}" = "1" ]; then _out="0 unknown unknown"; else _out="0 unknown"; fi
    fi
    if [ "${_with_amd}" = "1" ]; then
        printf '%s\n' "${_out:-0 unknown unknown}"
    else
        printf '%s\n' "${_out:-0 unknown}"
    fi
}

# 是否可判定为纯 CPU: NVIDIA/MetaX/AMD 数量都为 0(unknown 不算纯 CPU)
node_gpu_is_pure_cpu() { [ "${1:-1}" = "0" ] && [ "${2:-unknown}" = "0" ] && [ "${3:-unknown}" = "0" ]; }

# 远程统计 AMD GPU: PCI vendor 0x1002 且 class 0x03xxxx(显示类)/0x12xxxx(处理加速器);
# /dev/kfd 存在但 PCI 未命中时按 1 计(KFD 是 amdgpu 计算栈的强信号)。
# 前置: SSH_KEY 已设置。SSH 失败/不可达 → unknown
node_amd_gpu_pci_count() {
    local _ip="$1" _u="${2:-$(ssh_user_for_ip "$1")}" _n
    _n="$(ssh -i "${SSH_KEY}" -o BatchMode=yes -o StrictHostKeyChecking=no \
              -o UserKnownHostsFile=/dev/null -o ConnectTimeout=8 \
              "${_u}@${_ip}" '
        n=0
        for f in /sys/bus/pci/devices/*/vendor; do
            [ "$(cat "$f" 2>/dev/null)" = "0x1002" ] || continue
            c="$(cat "$(dirname "$f")/class" 2>/dev/null)"
            case "$c" in 0x03*|0x12*) n=$((n+1)) ;; esac
        done
        if [ "$n" -eq 0 ] && [ -e /dev/kfd ]; then n=1; fi
        echo "$n"
    ' 2>/dev/null || true)"
    case "${_n}" in ''|*[!0-9]*) echo unknown ;; *) echo "${_n}" ;; esac
}

# 宿主 AMD 驱动可用判据: /dev/kfd 存在(amdgpu + KFD 已加载)。
# 前置: SSH_KEY 已设置。SSH 失败/不可达 → unknown
node_host_amd_driver_works() {
    local _ip="$1" _u="${2:-$(ssh_user_for_ip "$1")}" _out
    _out="$(ssh -i "${SSH_KEY}" -o BatchMode=yes -o StrictHostKeyChecking=no \
              -o UserKnownHostsFile=/dev/null -o ConnectTimeout=8 \
              "${_u}@${_ip}" '[ -e /dev/kfd ] && echo yes || echo no' 2>/dev/null || echo unknown)"
    printf '%s\n' "${_out:-unknown}"
}

# 远程探测宿主 NVIDIA 驱动是否**可用**(用于决定 operator 是否走 pre-installed):
#   仅以 `nvidia-smi -L` 成功为 yes —— 必须同时具备内核模块 + 宿主用户态(nvidia-smi/库)。
#   ⚠ 不再用 /proc/driver/nvidia/version 兜底: operator 管理的驱动容器被卸载后, 内核模块
#     会保持加载到重启前, /proc 仍可读, 但宿主并没有可用的 pre-installed 驱动。这种假 yes
#     会让安装器跳过预编译内核门禁/驱动镜像准备 → 重装时 driver DS ImagePullBackOff
#     (2026-10-23 CodeRabbit)。
#   ⚠ 旧版托管 shim(/usr/local/bin/nvidia-smi, 带 cubestack-nvidia-smi-shim 标记)位于默认 PATH,
#     驱动根就绪时 `nvidia-smi -L` 会成功 → 被误判为宿主驱动: 节点既跳过预编译门禁/驱动准备,
#     又因 shim 阶段按 GPU_HOST_DRIVER=yes 跳过而永远清理不掉。探测前先移除该托管文件;
#     原生/自定义 nvidia-smi(无标记)保持不动; 移除失败时不能按 yes 判定
#     (2026-12-01 CodeRabbit)。
#   否则 → no; SSH 失败/不可达 → unknown
# 用法: st="$(node_host_nvidia_driver_works <ip> [user])"
# 前置: SSH_KEY 已设置
node_host_nvidia_driver_works() {
    local _ip="$1" _u="${2:-$(ssh_user_for_ip "$1")}" _out
    _out="$(ssh -i "${SSH_KEY}" -o BatchMode=yes ${SSH_OPTS} -o ConnectTimeout=8 \
              "${_u}@${_ip}" '
        _shim=/usr/local/bin/nvidia-smi
        if [ -e "${_shim}" ] && grep -q cubestack-nvidia-smi-shim "${_shim}" 2>/dev/null; then
            _sudo=""
            [ "$(id -u)" -ne 0 ] && _sudo="sudo -n "
            ${_sudo}rm -f "${_shim}" 2>/dev/null || true
        fi
        if [ -e "${_shim}" ] && grep -q cubestack-nvidia-smi-shim "${_shim}" 2>/dev/null; then
            echo no
            exit 0
        fi
        if command -v nvidia-smi >/dev/null 2>&1 && nvidia-smi -L >/dev/null 2>&1; then
            echo yes
        else
            echo no
        fi
    ' 2>/dev/null || echo unknown)"
    printf '%s\n' "${_out:-unknown}"
}

# ---------------- 附加组件通用工具 ----------------

# 返回第一个 master 节点 IP(附加组件执行 kubectl 的入口)
# 用法: FIRST_MASTER="$(first_master_ip)" || { err "未找到 master 节点"; exit 1; }
first_master_ip() {
    local line
    for line in "${NODES[@]:-}"; do
        [ -z "${line}" ] && continue
        node_parse "${line}"
        if [ "${NODE_ROLE}" = "master" ] && [ -n "${NODE_IP}" ]; then
            echo "${NODE_IP}"
            return 0
        fi
    done
    return 1
}

# 按 IP 解析该节点在 NODES 中的登录用户(逐行覆盖优先; "-" 已由 node_parse 归一为全局 SSH_USER)。
# 未命中(非 NODES 节点/池外地址) → 回退全局 SSH_USER。
# ★ node_parse 会写 NODE_* 全局量 —— 查找循环放在**命令替换子shell**内, 不污染调用方 shell。
# 用法: u="$(ssh_user_for_ip 10.0.0.1)"
ssh_user_for_ip() {
    local _ip="$1" _hit
    _hit="$(
        local _l
        for _l in "${NODES[@]:-}"; do
            [ -z "${_l}" ] && continue
            node_parse "${_l}"
            [ "${NODE_IP}" = "${_ip}" ] && { printf '%s' "${NODE_USER}"; break; }
        done
    )"
    printf '%s\n' "${_hit:-${SSH_USER:-ubuntu}}"
}

# 一致性点名: NODES 逐行显式 ssh_user 与全局 SSH_USER 不一致时告警(一处点名, 不刷屏)。
# 语义(2026-10-15): SSH_USER = 全局默认; NODES 第4字段显式值 = **该节点**覆盖。
# 逐行覆盖要真正生效, 要求访问该节点的各通道都按 NODES 解析用户(本仓库即席 SSH 已统一走
# ssh_user_for_ip/init_remote_kubectl); 但混用仍是进阶场景, 不一致时点名提醒而不是静默。
# 恒返回 0(不拦停); 由 deploy-cluster.sh 启动预检调用一次。
warn_ssh_user_mismatch() {
    local _list
    _list="$(
        local _l _out=""
        for _l in "${NODES[@]:-}"; do
            [ -z "${_l}" ] && continue
            node_parse "${_l}"
            [ -n "${NODE_HOSTNAME}" ] || continue
            [ "${NODE_USER}" = "${SSH_USER:-ubuntu}" ] && continue
            _out+="${_out:+, }${NODE_HOSTNAME}(${NODE_USER})"
        done
        printf '%s' "${_out}"
    )"
    [ -n "${_list}" ] || return 0
    warn "SSH 用户不一致: 全局 SSH_USER=${SSH_USER:-ubuntu}, 但 NODES 显式覆盖: ${_list}"
    warn "  逐行覆盖仅对该节点生效(其余节点仍用全局 SSH_USER); 通常建议 NODES 第4字段写 \"-\" 跟随全局"
    return 0
}

# ---------------- 远端 kubectl 统一初始化(幂等) ----------------
# ★ 所有需要 SSH 到 master 执行 kubectl 的模块/脚本**必须**调用本函数获取:
#   FIRST_MASTER / SSH_KEY / SSH() 函数 / K(远端 kubectl 简写)。
#   禁止在模块内重复定义这四个 —— 历史上 metallb/ceph 等模块各自定义, 新模块少复制
#   一行就踩 set -u 的 "K: unbound variable"(05_k8s_registry 曾致部署成功后崩溃)。
# 用法: init_remote_kubectl || exit 1   (失败已 err 说明, 调用方直接退出即可)
# 注意: 本函数依赖 first_master_ip, 调用前须已 load_config(NODES)。
init_remote_kubectl() {
    [ "${_INIT_REMOTE_KUBECTL:-0}" = "1" ] && return 0   # 幂等: 同一进程只初始化一次
    FIRST_MASTER="$(first_master_ip)" || { err "未找到 master 节点(cluster.conf NODES 无 role=master)"; return 1; }
    SSH_KEY="${SSH_KEY_DIR:-${HOME}/.ssh}/${SSH_KEY_NAME:-cubestack_k8s}"
    # 登录用户按**首个 master 在 NODES 里的解析值**(逐行覆盖优先, 见 ssh_user_for_ip);
    # 未命中/未配置 → 全局 SSH_USER(root|ubuntu 单一旋钮)。
    FIRST_MASTER_USER="$(ssh_user_for_ip "${FIRST_MASTER}")"
    SSH() { ssh -i "${SSH_KEY}" ${SSH_OPTS} -o BatchMode=yes -o ConnectTimeout=8 \
               "${FIRST_MASTER_USER}@${FIRST_MASTER}" "$@"; }
    # 字符串式(伪代码/单行命令场景, 如 addon_stub 步骤数组): ssh ... ${FIRST_MASTER_USER}@${FIRST_MASTER}
    SSH_CMD="ssh -i ${SSH_KEY} ${SSH_OPTS} -o BatchMode=yes -o ConnectTimeout=8 ${FIRST_MASTER_USER}@${FIRST_MASTER}"
    K="sudo kubectl --kubeconfig=/etc/kubernetes/admin.conf"
    _INIT_REMOTE_KUBECTL=1
    return 0
}

# 判断组件是否在安装登记(kube-system/cubestack-install-record)中(含 key 别名)。
# 前置: init_remote_kubectl 已执行。
# 返回: 0=已登记含 key; 1=确认无登记/不含 key(新装继续); 2=读取/解析失败
#       (调用方必须中止, 不能当作"未登记"继续, 否则会选错默认命名空间)。
# 用法: component_is_recorded <key> [alias...]
component_is_recorded() {
    local _rec _rc=0
    [ "${_INIT_REMOTE_KUBECTL:-0}" = "1" ] || return 2
    [ "$#" -gt 0 ] || return 2
    _rec="$( (SSH "${K}" -n "${RECORD_CM_NS:-kube-system}" get cm "${RECORD_CM_NAME:-cubestack-install-record}" -o json 2>&1) )" || _rc=$?
    if [ "${_rc}" -ne 0 ]; then
        case "${_rec}" in
            *"(NotFound)"*) return 1 ;;
            *) return 2 ;;
        esac
    fi
    [ -n "${_rec}" ] || return 2
    printf '%s' "${_rec}" | python3 -c '
import json, sys
try:
    cm = json.load(sys.stdin)
    record = (cm.get("data") or {}).get("record.json")
    rec = json.loads(record) if record else {}
    if not isinstance(rec, dict):
        raise ValueError("record is not an object")
except Exception:
    sys.exit(2)
keys = set(sys.argv[1:])
for c in (rec.get("components") or []):
    if isinstance(c, dict) and c.get("key") in keys:
        sys.exit(0)
sys.exit(1)
' "$@" 2>/dev/null
}

# 解析 Helm release 实际所在命名空间(默认命名空间变更后兼容存量安装)。
# 检测顺序:
#   ① Helm release secret: 优先 status=deployed(活 release); 无 deployed 才查全部状态
#      (覆盖仅残留 failed/pending 等非 deployed release 的命名空间);
#   ② 集群级 Helm 资源注记(meta.helm.sh/release-name=<release> → release-namespace)
#      —— 覆盖 release secret 已随命名空间丢失的孤儿资源;
#   ③ 均无命中 → fallback_ns。
# 多命名空间命中时优先 fallback_ns, 其次 preferred_ns 参数顺序, 否则字典序最小。
# 前置: init_remote_kubectl 已执行; stdout 只输出命名空间。
# 用法: resolve_helm_release_namespace <release> <fallback_ns> [preferred_ns...]
resolve_helm_release_namespace() {
    local _rel _fallback _found="" _kind _json _ns=""
    if [ "$#" -lt 2 ]; then
        printf '%s\n' "${1:-}"
        return 0
    fi
    _rel="$1"; _fallback="$2"
    shift 2
    [ -n "${_rel}" ] || { printf '%s\n' "${_fallback}"; return 0; }
    _found="$( (SSH "${K}" get secrets -A -l "owner=helm,name=${_rel},status=deployed" \
        -o custom-columns=NS:.metadata.namespace --no-headers 2>/dev/null) || true )"
    if [ -z "${_found//[[:space:]]/}" ]; then
        _found="$( (SSH "${K}" get secrets -A -l "owner=helm,name=${_rel}" \
            -o custom-columns=NS:.metadata.namespace --no-headers 2>/dev/null) || true )"
    fi
    if [ -z "${_found//[[:space:]]/}" ]; then
        for _kind in clusterrole clusterrolebinding \
                     deviceclasses.resource.k8s.io \
                     nodefeaturerules.nfd.k8s-sigs.io \
                     validatingwebhookconfigurations.admissionregistration.k8s.io \
                     mutatingwebhookconfigurations.admissionregistration.k8s.io; do
            _json="$( (SSH "${K}" get "${_kind}" -o json 2>/dev/null) || true )"
            [ -n "${_json}" ] || continue
            _found="${_found}"$'\n'"$(printf '%s' "${_json}" | _amd_rel="${_rel}" python3 -c '
import json, os, sys
rel = os.environ.get("_amd_rel", "")
try:
    d = json.load(sys.stdin)
except Exception:
    sys.exit(0)
for it in d.get("items", []) or []:
    md = it.get("metadata", {}) or {}
    ann = md.get("annotations") or {}
    if ann.get("meta.helm.sh/release-name") == rel:
        ns = ann.get("meta.helm.sh/release-namespace", "")
        if ns:
            print(ns)
' 2>/dev/null || true)"
        done
    fi
    _ns="$(printf '%s\n' "${_found}" | python3 -c '
import re, sys
NS_RE = re.compile(r"^[a-z0-9]([-a-z0-9]*[a-z0-9])?$")
def valid_ns(value):
    return bool(value) and len(value) <= 63 and NS_RE.fullmatch(value) is not None
fallback = sys.argv[1]
preferred = sys.argv[2:]
found = []
seen = set()
for line in sys.stdin:
    s = line.strip()
    if s and s != "<none>" and valid_ns(s) and s not in seen:
        seen.add(s); found.append(s)
if not found:
    print(fallback); sys.exit(0)
for cand in [fallback] + preferred:
    if valid_ns(cand) and cand in found:
        print(cand); sys.exit(0)
print(sorted(found)[0])
' "${_fallback}" "$@" 2>/dev/null || true)"
    [ -n "${_ns}" ] || _ns="${_fallback}"
    printf '%s\n' "${_ns}"
}

# ---------------- 版本树私有平台模块定位(通用) ----------------
# platform_release_modules_dir [offline-files-root]
# 输出一个可用的版本树 modules 目录(必须存在 deploy.sh):
#   ① 显式 <offline-files-root> 的父目录 modules(检查模式 --release 指定目标树时优先)
#   ② 显式 CUBESTACK_PLATFORM_MODULES_DIR(模块框架发现版本树时导出)
#   ③ 版本树布局 `<offline-files 父目录>/modules`
#   ④ 源码树 ${REPO_ROOT}/deployments/modules(开发布局)
# 纯只读; 找不到返回 1, 由调用方决定阻断或回退通用路径。
platform_release_modules_dir() {
    local _d="" _off="${1:-}"
    if [ -n "${_off}" ]; then
        _d="$(dirname "${_off%/}")/modules"
        if [ -f "${_d}/deploy.sh" ]; then
            (cd "${_d}" && pwd) 2>/dev/null || printf '%s\n' "${_d}"
            return 0
        fi
    fi
    if [ -n "${CUBESTACK_PLATFORM_MODULES_DIR:-}" ] \
       && [ -f "${CUBESTACK_PLATFORM_MODULES_DIR}/deploy.sh" ]; then
        printf '%s\n' "${CUBESTACK_PLATFORM_MODULES_DIR}"
        return 0
    fi
    if [ -n "${OFFLINE_FILES_ROOT:-}" ]; then
        _d="$(dirname "${OFFLINE_FILES_ROOT%/}")/modules"
        if [ -f "${_d}/deploy.sh" ]; then
            (cd "${_d}" && pwd) 2>/dev/null || printf '%s\n' "${_d}"
            return 0
        fi
    fi
    _d="${REPO_ROOT}/deployments/modules"
    [ -f "${_d}/deploy.sh" ] && { printf '%s\n' "${_d}"; return 0; }
    return 1
}

# 调用版本树(release)自包含数据守卫 `deploy.sh --check-platform-data`。
# 返回: 0=无平台数据; 3=仍有平台数据; 其他=不可用/无法判定(调用方回退通用闸)。
# release 工具只通过 env 接收配置; 明确传配置/离线根/SSH 运行时覆盖。
_platform_release_data_check() {  # <modules-dir>
    local _dir="$1" _rc=0
    [ -f "${_dir}/deploy.sh" ] || return 1
    (
        cd "${_dir}" || exit 1
        export CLUSTER_CONF CLUSTER_DEFAULTS_CONF
        export CUBESTACK_OFFLINE_ROOT="${CUBESTACK_OFFLINE_ROOT:-${OFFLINE_FILES_ROOT}}"
        export OFFLINE_FILES_ROOT
        [ -n "${SSH_KEY_DIR:-}" ] && export SSH_KEY_DIR
        [ -n "${SSH_KEY_NAME:-}" ] && export SSH_KEY_NAME
        [ -n "${CUBESTACK_SSH_KEY_DIR:-}" ] && export CUBESTACK_SSH_KEY_DIR
        [ -n "${CUBESTACK_SSH_KEY_NAME:-}" ] && export CUBESTACK_SSH_KEY_NAME
        bash "${_dir}/deploy.sh" --check-platform-data
    ) || _rc=$?
    return "${_rc}"
}

# ---------------- 平台数据闸(--fresh/破坏性覆盖) ----------------
# platform_data_guard <allow_destroy:0|1>
# 返回: 0=可继续; 3=检测到平台数据 PVC/平台 CR, 或集群已存在但无法确认(未做任何修改)
# 说明: 仅在"没有可保护的集群"时返回 0: SSH 不可达, 或远端无 /etc/kubernetes/admin.conf
#   (K8s 尚未部署, 全新容器/首装正常路径)。集群已存在(admin.conf 在)后, PVC/CSC 查询失败、
#   分类器缺失/失败一律 fail-closed 返回 3 —— 绝不能把"查不到"当成"没有数据"。
#   远程查询均带 timeout。
#   · 优先调用版本树自包含守卫 deploy.sh --check-platform-data(release 组件感知):
#     rc3 阻断; rc0 继续; rc2/5 无法判定时回退下方通用闸并告警。
#   · 通用闸判定用 platform-data-pvcs.py --list-data: 只认 label `cubestack.io/data=true`
#     (kube-system/registry-pvc 受保护但**不算**平台数据, 不应单独阻断 --fresh), 外加
#     CubeStackCluster 数量。组件名规则由 release 维护, installer 不再硬编码。
#   · 测试注入(PLATFORM_DATA_PVC_JSON / PLATFORM_CSC_JSON / PLATFORM_DATA_PVCS_PY)
#     仅在 CUBESTACK_PLATFORM_DATA_GUARD_TEST=1 时生效; 生产环境设置这些变量无效。
platform_data_guard() {
    local allow="${1:-0}" json="" csc_json="" protected="" csc_count="" _py _csc_out _csc_rc=0
    local _rel_dir="" _rel_rc=0 _admin_rc=0
    [ "${allow}" = "1" ] && return 0
    # 版本树可用 → 先交给 release 组件感知守卫(增强): rc3 立即阻断;
    # rc0 不能跳过通用闸 —— 通用 label/registry + CSC 计数规则必须始终执行。
    if _rel_dir="$(platform_release_modules_dir)"; then
        _rel_rc=0
        _platform_release_data_check "${_rel_dir}" || _rel_rc=$?
        case "${_rel_rc}" in
            0) : ;;
            3)
                err "检测到平台数据(release 守卫拒绝破坏性操作; 未做任何修改)"
                err "  升级请使用: deploy-cluster.sh --upgrade-operator"
                err "  确认要销毁这些数据请显式加: --destroy-platform-data"
                return 3
                ;;
            *)
                warn "release 平台数据守卫无法判定(rc=${_rel_rc}); 回退通用 PVC/CSC 检查"
                ;;
        esac
    fi
    if [ "${CUBESTACK_PLATFORM_DATA_GUARD_TEST:-0}" = "1" ]; then
        # 测试注入: JSON 内容或 JSON 文件路径都接受(离线测试给的是文件路径)。
        json="${PLATFORM_DATA_PVC_JSON:-}"
        csc_json="${PLATFORM_CSC_JSON:-}"
        if [ -n "${json}" ] && [ -f "${json}" ] && [ -r "${json}" ]; then
            json="$(cat "${json}" 2>/dev/null || true)"
        fi
        if [ -n "${csc_json}" ] && [ -f "${csc_json}" ] && [ -r "${csc_json}" ]; then
            csc_json="$(cat "${csc_json}" 2>/dev/null || true)"
        fi
    fi
    if [ -z "${json}" ]; then
        if ! init_remote_kubectl >/dev/null 2>&1; then
            warn "platform_data_guard: 无法初始化远端 kubectl, 跳过数据 PVC 检测(集群不可达)"
            return 0
        fi
        # 只有 SSH 本身不可达才放行; 可达后任何查询失败都 fail-closed。
        if ! SSH true >/dev/null 2>&1; then
            warn "platform_data_guard: 集群 SSH 不可达, 跳过数据 PVC 检测(新容器/首次覆盖安装场景)"
            return 0
        fi
        # 远端没有 admin.conf = K8s 尚未部署(全新集群/新容器首装): 不存在可查询的集群,
        # --fresh 重建基座是正常路径 → 放行。集群已部署但 API 不通仍走下面 fail-closed。
        # ⚠ 必须区分 test -f 的 1(确认不存在)与 SSH 传输失败/超时(255/124 等):
        #   后者无法确认集群状态, 不能当成"没有数据"放行(CodeRabbit PR#237)。
        SSH "timeout 10 test -f /etc/kubernetes/admin.conf" >/dev/null 2>&1 || _admin_rc=$?
        if [ "${_admin_rc}" -eq 1 ]; then
            warn "platform_data_guard: 远端无 /etc/kubernetes/admin.conf(K8s 尚未部署), 跳过数据 PVC 检测"
            return 0
        fi
        if [ "${_admin_rc}" -ne 0 ]; then
            err "platform_data_guard: SSH 探测 /etc/kubernetes/admin.conf 失败(rc=${_admin_rc}) —— 无法确认集群状态, 拒绝 --fresh(未做任何修改)"
            err "  请排查节点 SSH/负载后重试; 确认要销毁平台数据请显式加: --destroy-platform-data"
            return 3
        fi
        if ! json="$(SSH "timeout 30 ${K} get pvc -A -o json" 2>/dev/null)"; then
            err "platform_data_guard: SSH 可达但查询 PVC 失败 —— 无法确认平台数据, 拒绝 --fresh(未做任何修改)"
            err "  请排查集群 API/SSH 后重试; 确认要销毁平台数据请显式加: --destroy-platform-data"
            return 3
        fi
        if [ -z "${json}" ]; then
            err "platform_data_guard: PVC 查询返回空 —— 无法确认平台数据, 拒绝 --fresh(未做任何修改)"
            err "  请排查集群 API 后重试; 确认要销毁平台数据请显式加: --destroy-platform-data"
            return 3
        fi
        # CSC 查询: CRD 不存在 = 集群内不可能有 CSC(等价 0, 全新 K8s 常见); 其它失败 → 无法确认 → 3。
        _csc_out="$(SSH "timeout 30 ${K} get csc -A -o json" 2>&1)" || _csc_rc=$?
        if [ "${_csc_rc}" -ne 0 ]; then
            case "${_csc_out}" in
                *"doesn't have a resource type"*|*"could not find the requested resource"*) csc_json='{"items":[]}' ;;
                *)
                    err "platform_data_guard: SSH 可达但查询 CubeStackCluster 失败 —— 无法确认平台实例, 拒绝 --fresh(未做任何修改)"
                    err "  请排查集群 API/CRD 后重试; 确认要销毁平台数据请显式加: --destroy-platform-data"
                    return 3
                    ;;
            esac
        else
            csc_json="${_csc_out}"
        fi
    fi
    # 测试只注入 PVC 时缺省视为无 CSC。
    [ -n "${csc_json}" ] || csc_json='{"items":[]}'
    # 分类器缺失/执行失败 → fail-closed(不能把"分类不了"当成"没有数据")。
    _py="${SCRIPT_DIR}/tools/k8s/platform-data-pvcs.py"
    if [ "${CUBESTACK_PLATFORM_DATA_GUARD_TEST:-0}" = "1" ] && [ -n "${PLATFORM_DATA_PVCS_PY:-}" ]; then
        _py="${PLATFORM_DATA_PVCS_PY}"
    fi
    if [ ! -f "${_py}" ]; then
        err "platform_data_guard: 缺少 PVC 分类器 ${_py} —— 无法确认平台数据, 拒绝 --fresh(未做任何修改)"
        err "  这是安装器文件缺失; 修复后重试, 或显式 --destroy-platform-data 承担数据销毁风险"
        return 3
    fi
    if ! protected="$(printf '%s' "${json}" | python3 "${_py}" --list-data 2>/dev/null)"; then
        err "platform_data_guard: PVC 分类器执行失败(${_py}) —— 无法确认平台数据, 拒绝 --fresh(未做任何修改)"
        err "  请检查 PVC JSON/分类器; 确认要销毁平台数据请显式加: --destroy-platform-data"
        return 3
    fi
    if ! csc_count="$(printf '%s' "${csc_json}" | python3 -c 'import json,sys; print(len(json.load(sys.stdin).get("items",[])))' 2>/dev/null)"; then
        err "platform_data_guard: CubeStackCluster JSON 解析失败 —— 无法确认平台实例, 拒绝 --fresh(未做任何修改)"
        err "  确认要销毁平台数据请显式加: --destroy-platform-data"
        return 3
    fi
    case "${csc_count}" in ''|*[!0-9]*) csc_count=0 ;; esac
    [ -n "${protected}" ] || [ "${csc_count}" -gt 0 ] || return 0
    err "检测到平台实例/平台数据, 拒绝执行破坏性覆盖/清理:"
    [ "${csc_count}" -gt 0 ] && err "  CubeStackCluster: ${csc_count} 个"
    [ -n "${protected}" ] && printf '%s\n' "${protected}" | while IFS= read -r _p; do
        [ -z "${_p}" ] && continue
        err "  ${_p}"
    done
    err "  升级请使用: deploy-cluster.sh --upgrade-operator"
    err "  确认要销毁这些数据请显式加: --destroy-platform-data"
    return 3
}

# ---------------- 删除 CRD: 先清残留 CR 的 finalizer, 有界等待, 最后摘 CRD finalizer ----------------
# 背景(2026-10-23 C 集群实机): 平台卸载时组件控制器已先被删, CRD 下仍有 CR
#   (default/devenvironment test 带 ai.cubestack.io/dev-env-finalizer)。`kubectl delete crd`
#   会卡在 apiextensions 的 customresourcecleanup.apiextensions.k8s.io finalizer 上**无限等待**
#   (APIServer 要等该 CRD 下 CR 全部删完; 没有控制器 = 永不满足), 整个 teardown 只能等外层
#   timeout 强杀; 残留的 Terminating CRD 还会挡住重装时 [5/6] 的 CRD apply。
# 做法(幂等, 仅用于卸载/清理语义):
#   ① 摘该 CRD 下所有 CR 的 finalizers(metadata.finalizers=null)
#   ② kubectl delete crd --wait=false
#   ③ 有界轮询(默认 60s, 每 5s): 再摘 CR finalizers + 检查 CRD 是否消失
#   ④ 超时兜底: 摘 CRD 自身 finalizers → 强制删除(残留 CR 会成为孤儿, 但卸载场景宁可清干净)
# ⚠ 循环内调用 SSH 必须接 `< /dev/null`: 否则 ssh 会吞掉 while 的管道输入, 只处理第一条就退出
#   (2026-10-23 _reroll_stuck_pods 同类事故)。
# 用法: delete_crd_with_finalizer_cleanup <crd-name | customresourcedefinition.apiextensions.k8s.io/<crd-name>> [wait-seconds]
# 前置: init_remote_kubectl 已执行(提供 SSH/K)
delete_crd_with_finalizer_cleanup() {
    local crd="${1:-}" wait_s="${2:-60}" i=0
    crd="${crd##*/}"
    [ -n "${crd}" ] || return 0
    case "${wait_s}" in ''|*[!0-9]*) wait_s=60 ;; esac
    # 内部函数: 摘 <crd> 下所有 CR 的 finalizers(命名空间级与集群级都覆盖)
    _crd_clear_cr_finalizers() {
        local items ns name
        items="$( (SSH "${K} get ${crd} -A -o json" 2>/dev/null) || true )"
        [ -n "${items}" ] || return 0
        printf '%s' "${items}" | python3 -c '
import json, sys
try:
    d = json.load(sys.stdin)
except Exception:
    sys.exit(0)
for m in d.get("items", []) or []:
    md = m.get("metadata", {}) or {}
    print("%s\t%s" % (md.get("namespace", ""), md.get("name", "")))
' 2>/dev/null | while IFS=$'\t' read -r ns name; do
            [ -n "${name}" ] || continue
            if [ -n "${ns}" ]; then
                SSH "${K} -n ${ns} patch ${crd} ${name} --type=merge -p '{\"metadata\":{\"finalizers\":null}}'" >/dev/null 2>&1 < /dev/null || true
            else
                SSH "${K} patch ${crd} ${name} --type=merge -p '{\"metadata\":{\"finalizers\":null}}'" >/dev/null 2>&1 < /dev/null || true
            fi
        done
    }
    # ① 先清一轮(尽量在 CRD 进入 Terminating 前摘掉)
    _crd_clear_cr_finalizers
    # ② 非阻塞删除
    SSH "${K} delete crd ${crd} --ignore-not-found --wait=false" >/dev/null 2>&1 < /dev/null || true
    # ③ 有界等待: CRD 消失即返回; 期间反复清 CR finalizer
    while [ "${i}" -lt "${wait_s}" ]; do
        SSH "${K} get crd ${crd}" >/dev/null 2>&1 < /dev/null || return 0
        _crd_clear_cr_finalizers
        if [ $((i + 5)) -lt "${wait_s}" ]; then sleep 5; fi
        i=$((i + 5))
    done
    # ④ 兜底: 摘 CRD 自身 finalizer, 强制删除(避免整个卸载被一个残留对象拖死)
    warn "  CRD ${crd} 在 ${wait_s}s 内未删净(残留 CR finalizer 拖住 customresourcecleanup) → 摘 CRD finalizer 强制清理"
    SSH "${K} patch crd ${crd} --type=merge -p '{\"metadata\":{\"finalizers\":null}}'" >/dev/null 2>&1 < /dev/null || true
    SSH "${K} delete crd ${crd} --ignore-not-found --wait=false" >/dev/null 2>&1 < /dev/null || true
    return 0
}

# ---------------- Envoy Gateway 数据面 Service 类型对齐 ----------------
# 背景(2026-10-22 实机): CubeStackCluster 的 spec.global.serviceExposeMode 只作用于
#   operator 自己渲染的 Service; Envoy Gateway 数据面 Service 由 EnvoyProxy 决定, 默认
#   LoadBalancer。SERVICE_EXPOSE_MODE=nodeport(无 MetalLB)时公网 Service 会停在
#   LoadBalancer / EXTERNAL-IP <pending>, 公网 Gateway 无地址, Web UI 地址发现回退到
#   私有 ClusterIP(并被误标成 MetalLB)。
# 做法(幂等): 创建/更新 EnvoyProxy(mergeType=StrategicMerge, 保留 chart 的镜像覆盖) →
#   patch 公网 Gateway 的 spec.infrastructure.parametersRef → 等 Service 类型切换。
# 前置: 已调用 init_remote_kubectl(提供 SSH/K)。
# 用法: ensure_envoy_gateway_service_type [nodeport|metallb]
# 返回: 0=服务类型已对齐; 1=未确认(调用方决定 warn/fail)
ensure_envoy_gateway_service_type() {
    local _mode="${1:-${SERVICE_EXPOSE_MODE:-metallb}}"
    local _ns="${CUBESTACK_ENVOY_NAMESPACE:-envoy-gateway-system}"
    local _gw="${CUBESTACK_GATEWAY_NAME:-cubestack-gateway}"
    local _proxy="${CUBESTACK_GATEWAY_PROXY_NAME:-cubestack-proxy}"
    local _type _yaml _st="" _i
    case "${_mode,,}" in
        nodeport) _type="NodePort" ;;
        *)        _type="LoadBalancer" ;;
    esac

    # operator 异步创建公网 Gateway(上界 120s)
    for _i in $(seq 1 24); do
        SSH "${K} -n ${_ns} get gateway ${_gw} >/dev/null 2>&1" && break
        sleep 5
    done
    if ! SSH "${K} -n ${_ns} get gateway ${_gw} >/dev/null 2>&1"; then
        warn "  Envoy Gateway: 未找到公网 Gateway ${_ns}/${_gw}(operator 可能尚未就绪)"
        return 1
    fi

    _yaml="$(cat <<EOF
apiVersion: gateway.envoyproxy.io/v1alpha1
kind: EnvoyProxy
metadata:
  name: ${_proxy}
  namespace: ${_ns}
  labels:
    cubestack.io/cluster: ${CLUSTER_NAME:-cubestack}
    cubestack.io/component: envoy-gateway
    cubestack.io/managed-by: cubestack-operator
spec:
  mergeType: StrategicMerge
  provider:
    type: Kubernetes
    kubernetes:
      envoyService:
        type: ${_type}
EOF
)"
    if ! printf '%s\n' "${_yaml}" | SSH "${K} apply -f - >/dev/null 2>&1"; then
        warn "  Envoy Gateway: EnvoyProxy ${_ns}/${_proxy} apply 失败"
        return 1
    fi

    # 用 stdin 传 patch, 避免 JSON 引号在远端 shell 被拆散
    if ! printf '{"spec":{"infrastructure":{"parametersRef":{"group":"gateway.envoyproxy.io","kind":"EnvoyProxy","name":"%s"}}}}' "${_proxy}" \
            | SSH "${K} -n ${_ns} patch gateway "${_gw}" --type=merge --patch-file=/dev/stdin >/dev/null 2>&1"; then
        warn "  Envoy Gateway: 公网 Gateway ${_gw} 挂载 EnvoyProxy 失败"
        return 1
    fi

    # Envoy Gateway 重建数据面 Service 需要一点时间(上界 120s)
    for _i in $(seq 1 24); do
        _st="$( (SSH "${K} -n ${_ns} get svc -l gateway.envoyproxy.io/owning-gateway-name=${_gw} -o jsonpath='{.items[0].spec.type}' 2>/dev/null" || true) )"
        [ "${_st}" = "${_type}" ] && break
        sleep 5
    done
    if [ "${_st}" = "${_type}" ]; then
        ok "  Envoy Gateway 公网 Service 类型: ${_type}"
        return 0
    fi
    warn "  Envoy Gateway 公网 Service 类型仍为 ${_st:-<未就绪>}(期望 ${_type})"
    return 1
}

# ---------------- RWO 单卷 Deployment 的更新策略守护 ----------------
# 背景(2026-10-19 实机): 某个组件把单个 ReadWriteOnce PVC 挂在 Deployment 上,
#   默认 strategy=RollingUpdate + maxSurge>0 会**先**起新 Pod; 新 Pod 调度到另一节点后
#   无法挂载同一 RWO 卷(attachdetach 报 Multi-Attach, 卷仍被旧 Pod 占用), 而 maxUnavailable
#   又阻止旧 Pod 先退出 → Deployment 永久卡住(1 个旧 Pod Running + 1 个新 Pod ContainerCreating)。
#   正确策略是 Recreate: 先停旧 Pod / 释放卷, 再起新 Pod。
# 本函数在部署/单组件更新后扫描由 CubeStack operator 管理的 Deployment, 只把**确实引用
#   RWO PVC** 的那些改成 strategy=Recreate(幂等; 不碰无 PVC / RWX 的组件)。
# 用法: ensure_rwo_deployments_recreate <namespace> [label-selector] [wait-seconds]
#   wait-seconds: operator 异步创建组件时轮询等待的上界(默认 0 = 只看当前状态)。
#   ⚠ 调用前须已 init_remote_kubectl(提供 SSH/K)。
# 返回: 0=已检查/已纠正(或没有需要纠正的对象); 1=发现对象但 patch 失败。
ensure_rwo_deployments_recreate() {
    local ns="$1" selector="${2:-cubestack.io/managed-by=cubestack-operator}" wait_s="${3:-0}"
    case "${wait_s}" in ''|*[!0-9]*) wait_s=0 ;; esac
    local tries=$(( wait_s / 5 )); [ "${tries}" -ge 1 ] || tries=1
    local json="" targets="" i rc=0

    command -v python3 >/dev/null 2>&1 || { warn "  ensure_rwo_deployments_recreate: 缺少 python3, 跳过"; return 0; }

    for i in $(seq 1 "${tries}"); do
        json="$( (SSH "${K} -n ${ns} get deploy,pvc -l ${selector} -o json 2>/dev/null") || true )"
        # 解析 + 只输出 "namespace/name<TAB>claim1,claim2"(python 代码内不用单引号, 便于 -c)
        targets="$(printf '%s' "${json}" | python3 -c '
import json, sys
try:
    data = json.load(sys.stdin)
except Exception:
    sys.exit(0)
pvcs = {}
for item in data.get("items", []):
    if item.get("kind") == "PersistentVolumeClaim":
        pvcs[item["metadata"]["name"]] = item.get("spec", {}).get("accessModes", []) or []
for item in data.get("items", []):
    if item.get("kind") != "Deployment":
        continue
    spec = item.get("spec", {})
    if spec.get("strategy", {}).get("type") == "Recreate":
        continue
    hits = []
    for vol in spec.get("template", {}).get("spec", {}).get("volumes", []) or []:
        claim = (vol.get("persistentVolumeClaim") or {}).get("claimName", "")
        if claim and "ReadWriteOnce" in pvcs.get(claim, []):
            hits.append(claim)
    if hits:
        print(item["metadata"]["namespace"] + "/" + item["metadata"]["name"] + "\t" + ",".join(sorted(set(hits))))
' 2>/dev/null || true)"
        [ -n "${targets}" ] && break
        [ "${i}" -lt "${tries}" ] && sleep 5 || true
    done

    [ -n "${targets}" ] || return 0
    while IFS=$'\t' read -r d claims; do
        [ -n "${d}" ] || continue
        local dns="${d%%/*}" dname="${d#*/}"
        say "  RWO 单卷 Deployment → Recreate: ${d}(claims=${claims})"
        if printf '%s' '{"spec":{"strategy":{"type":"Recreate","rollingUpdate":null}}}' \
                | SSH "${K} -n ${dns} patch deploy ${dname} --type=merge --patch-file=/dev/stdin" >/dev/null 2>&1; then
            ok "    已纠正 ${d}(下次滚动先停旧 Pod, 避免 Multi-Attach)"
        else
            warn "    纠正失败: kubectl -n ${dns} patch deploy ${dname} --type=merge -p <Recreate JSON>"
            rc=1
        fi
    done <<< "${targets}"
    return "${rc}"
}

# ---------------- 停消费者前的副本数登记 / 恢复(2026-10-13, CodeRabbit 评审修订) ----------------
# 背景: 覆盖预检/优雅卸载会 scale 0 Ceph 卷消费者(registry / cubestack-operator, 消灭在飞
#   IO), 02_ceph.sh 7.9 事后恢复; 整轮**异常退出**(失败/Ctrl-C)时由 deploy-cluster.sh 的
#   EXIT 钩子兜底(调用 stop_restore_known_consumers)。旧实现"对象存在即 replicas=1"有两个缺陷:
#   ① 任何一次 ceph 模块成功都会执行(即使本轮从未停机) → 把运维手动调整的副本数静默压回 1;
#   ② 停机前副本数若非 1, 恢复时原值丢失。
# 现行契约: **停机方**在 scale 0 前调 stop_mark_replicas 把原副本数写进注解(仅首次; 重复
#   停机不覆盖, 否则第二次时当前已是 0, 会把恢复目标错记成 0); **恢复方**只恢复带注解的
#   对象到记录值并清除注解; 无注解 = 从未被本工具停机 → 一律不动。
# ⚠ 注解键 cubestack.io/pre-stop-replicas 只在本节两函数中出现(单一事实来源), 禁止别处手写。
# ⚠ kind 必须与真实对象一致: registry 是 kubespray 建的**裸 ReplicaSet**(2026-10-13 实机
#   验证: `kubectl -n kube-system get rs registry` 存在, `deploy registry` 不存在 —— 曾致
#   停机/恢复对 registry 全部静默空转), operator 是 helm 装的 Deployment。
# 用法: stop_mark_replicas <deploy|rs> <ns> <name>
#       stop_restore_replicas <deploy|rs> <ns> <name>
stop_mark_replicas() {   # scale 0 前调用; 已登记则保留原值
    local _kind="$1" _ns="$2" _name="$3" _cur _have
    _cur="$( (SSH "${K} -n ${_ns} get ${_kind} ${_name} -o go-template='{{.spec.replicas}}' 2>/dev/null" || true) )"
    [ -n "${_cur}" ] || return 0     # 对象不存在(scale 会空转)
    _have="$( (SSH "${K} -n ${_ns} get ${_kind} ${_name} -o go-template='{{index .metadata.annotations \"cubestack.io/pre-stop-replicas\"}}' 2>/dev/null" || true) )"
    case "${_have}" in
        ''|*[!0-9]*) ;;              # 未登记(含 kubectl 缺失键输出 <no value>/异常值)
        *)           return 0 ;;     # 已登记 → 保留原值
    esac
    SSH "${K} -n ${_ns} annotate ${_kind} ${_name} cubestack.io/pre-stop-replicas=${_cur} >/dev/null 2>&1" \
        && say "     已登记 ${_ns}/${_name} 原副本数=${_cur}(停机前记录, 恢复用)" || true
    return 0
}

stop_restore_replicas() {   # 只恢复带登记注解的对象, 恢复后清除注解
    local _kind="$1" _ns="$2" _name="$3" _n
    _n="$( (SSH "${K} -n ${_ns} get ${_kind} ${_name} -o go-template='{{index .metadata.annotations \"cubestack.io/pre-stop-replicas\"}}' 2>/dev/null" || true) )"
    case "${_n}" in ''|*[!0-9]*) return 0 ;; esac   # 无注解/对象不存在 → 从未停机, 不动
    if SSH "${K} -n ${_ns} scale ${_kind} ${_name} --replicas=${_n} >/dev/null 2>&1"; then
        SSH "${K} -n ${_ns} annotate ${_kind} ${_name} cubestack.io/pre-stop-replicas- >/dev/null 2>&1 || true"
        say "  已恢复 ${_ns}/${_name} replicas=${_n}(此前被覆盖停机)"
    fi
    return 0
}

# 已知 Ceph 卷消费者(operator deploy + registry rs)的**整组恢复** —— 消费者清单只此一份:
#   02_ceph.sh 7.9(成功路径) 与 deploy-cluster.sh 异常退出 EXIT 钩子(失败/Ctrl-C 兜底)共用。
# 依据标记契约, 无标记对象自动跳过(如成功路径上 7.9 已恢复并清标, 钩子再跑即 no-op)。
stop_restore_known_consumers() {
    stop_restore_replicas deploy "${CUBESTACK_OPERATOR_NAMESPACE:-cubestack-system}" \
                                "${CUBESTACK_OPERATOR_RELEASE:-cubestack-operator}" || true
    stop_restore_replicas rs kube-system registry || true
    return 0
}

# 返回第一个节点 IP(NODES 顺序首位; NodePort 暴露模式的访问入口)
# 用法: NODE_IP="$(first_node_ip)" || { err "未找到节点"; exit 1; }
first_node_ip() {
    local line
    for line in "${NODES[@]:-}"; do
        [ -z "${line}" ] && continue
        node_parse "${line}"
        [ -n "${NODE_IP}" ] && { echo "${NODE_IP}"; return 0; }
    done
    return 1
}

# 伪代码占位执行框架: 用于尚未实现真实逻辑的附加组件模块。
# 用法: addon_stub <模块key> <步骤数组名>
#   步骤数组格式: "步骤描述|要执行的命令(伪代码)" 每行一项
# 行为:
#   · ADDON_STUB_EXEC=1 时: 真实执行伪代码命令(用于实现验证/模拟)
#   · 否则: 仅打印伪代码步骤(占位, 不执行), 返回 0 表示"流程可继续"
#   · DEPLOY_MODE=sim 时额外 sleep 模拟耗时
addon_stub() {
    local key="$1" arr_name="$2"
    local -n _steps="${arr_name}"  # bash 4.3+ nameref
    local _desc _cmd _i=0
    say "▶ [${key}] 伪代码占位实现(尚未接入真实逻辑, ADDON_STUB_EXEC=1 可试执行)..."
    for _line in "${_steps[@]:-}"; do
        [ -z "${_line}" ] && continue
        _i=$((_i + 1))
        _desc="${_line%%|*}"
        _cmd="${_line#*|}"
        say "  ${_i}. ${_desc}"
        say "     \$ ${_cmd}"
        if [ "${ADDON_STUB_EXEC:-0}" = "1" ]; then
            # 试执行模式: 忽略失败继续
            bash -c "${_cmd}" 2>/dev/null || warn "     [占位试执行失败,忽略]"
        elif [ "${DEPLOY_MODE:-auto}" = "sim" ]; then
            sleep 0.5
        fi
    done
    say "◼ [${key}] 占位流程执行完毕(如需真实安装, 请按 TODO 实现模块逻辑)"
    return 0
}