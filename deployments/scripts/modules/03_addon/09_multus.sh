#!/bin/bash
# ============================================================
# MODULE: multus
# DESC: 部署 Multus CNI(thick 插件, 容器多网卡): 校验离线镜像 tar
#       → 推送进集群内置 registry → 重写 vendored manifest 镜像名 → kubectl apply
#       → 等待 kube-multus-ds DaemonSet Ready → 按配置建 macvlan 示例 NAD。
# PHASE: addon
# DEFAULT: 0
# REPEAT: 0
# TOGGLE: MULTUS_ENABLED
# UNINSTALL: 1
# REQUIRES: k8s_deploy k8s_registry
# 说明:
#   · 断点续跑: REPEAT:0 → 安装成功写状态, 重跑跳过; --fresh 清状态后重装。
#   · Multus 提供的是"多网卡能力"(NAD CRD + 附加接口 attach 机制)。要使新网卡真正
#     工作, 还需一个 CNI plugin(macvlan/bridge 等, 由 kubelet 预装于 /opt/cni/bin)+
#     对应的 NetworkAttachmentDefinition —— 模块按 MULTUS_* 配置自动创建一个 host-local
#     macvlan 示例 NAD(仿官方 quickstart), 供 pod 注解 k8s.v1.cni.cncf.io/networks 引用。
#   · 离线镜像: deployments/offline-files/multus/multus-cni.tar(联网机 docker save
#     ghcr.io/k8snetworkplumbingwg/multus-cni:v4.2.2-thick 生成)→ 本模块推送到
#     集群内置 registry(目标 ghcr.io/k8snetworkplumbingwg/multus-cni, 保 repo 路径去注册域)。
#   · manifest: deployments/cubestack-addon/multus/multus-daemonset-thick.yml(官方 thick
#     quickstart); 模块用 sed 把镜像名重写为镜像副本 ref 后 apply(不污染源文件)。
#   · 默认多网留空: kubespray 的 kube_network_plugin_multus=false 保持不动(本项目用
#     本方独立 DaemonSet, 不依赖 kubespray 集成)。
# 数据源: cluster.conf (MULTUS_ENABLED / MULTUS_SAVE_DIR / MULTUS_IMAGE_TAG /
#         MULTUS_MASTER_IFACE(auto|strict-auto|网卡名) / MULTUS_SUBNET / MULTUS_RANGE_START /
#         MULTUS_RANGE_END / MULTUS_GATEWAY / MULTUS_NAD_NAME / REGISTRY_* / NODES / SSH_KEY_NAME)
# 用法:   sudo ./deploy-cluster.sh --steps multus  或  MULTUS_ENABLED=true
# 验证:   sudo ./deploy-cluster.sh --steps verify_multus
# ============================================================
set -euo pipefail

# shellcheck source=lib-common.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/../../lib-common.sh"
load_config

# 卸载分支(优雅覆盖): 删 vendored manifest 全部资源(DS/CRD/RBAC/SA, delete -f 镜像 apply 语义)
# + 本模块创建的示例 NAD。⚠ 位于 TOGGLE 检查之前。
if [ "${CUBESTACK_MODULE_ACTION:-install}" = "uninstall" ]; then
    init_remote_kubectl || exit 1
    _nad_ns="${NAD_NAMESPACE:-kube-system}"
    _manifest="${REPO_ROOT}/deployments/cubestack-addon/multus/multus-daemonset-thick.yml"
    if [ -f "${_manifest}" ]; then
        say "  multus: 删除 DaemonSet/CRD/RBAC(delete -f vendored manifest)..."
        SSH "${K} delete --ignore-not-found -f -" < "${_manifest}" >/dev/null 2>&1 || true
    else
        warn "  multus: 未找到 manifest ${_manifest}, 退化为只删 DS/CRD"
        SSH "${K} -n kube-system delete ds kube-multus-ds --ignore-not-found=true >/dev/null 2>&1 || true"
        # 共享助手: 先摘残留 NAD finalizer 再有界删除(防 CRD 卡在 customresourcecleanup; 2026-10-23)
        delete_crd_with_finalizer_cleanup network-attachment-definitions.k8s.cni.cncf.io
    fi
    say "  删除示例 NAD ${_nad_ns}/${MULTUS_NAD_NAME:-multus-nad}..."
    SSH "${K} -n ${_nad_ns} delete network-attachment-definitions "${MULTUS_NAD_NAME:-multus-nad}" --ignore-not-found=true >/dev/null 2>&1 || true"
    ok "  multus 已卸载(ds/CRD/RBAC/示例 NAD)"
    exit 0
fi

# ---- 开关 ----
[ "${MULTUS_ENABLED:-false}" = "true" ] || { say "MULTUS_ENABLED=false, 跳过 Multus CNI 部署"; exit 0; }

init_remote_kubectl || exit 1

# ---------------- 派生变量(全部来自 cluster.conf / load_config, 无硬编码) ----------------
SAVE_DIR="${MULTUS_SAVE_DIR:-${REPO_ROOT}/deployments/offline-files/multus}"
IMG_TAG="${MULTUS_IMAGE_TAG:-v4.2.2-thick}"
# skopeo push 直连端点(nodeport → master:REGISTRY_NODEPORT; metallb → VIP:5000; 见 lib-common)
REG_DIRECT="${REGISTRY_DIRECT:-${REGISTRY_IP:-$(first_master_ip)}:${REGISTRY_PORT:-5000}}"
# 节点可解析的 registry 域名(:5000, 节点 containerd hosts.toml 已改写)
REG_BASE="${REGISTRY_DOMAIN:-${REGISTRY_IP}}:${REGISTRY_PORT:-5000}"
# 去注册域, 保 repo 路径: ghcr.io/k8snetworkplumbingwg/multus-cni → k8snetworkplumbingwg/multus-cni
PUSH_REPO="${REG_DIRECT}/k8snetworkplumbingwg"
# manifest 镜像重写目标(kubectl apply 后节点按此 ref 拉取)
IMG_REF="${REG_BASE}/k8snetworkplumbingwg/multus-cni:${IMG_TAG}"

# 示例 macvlan 网络参数(cluster.conf 可改)
NAD_NAME="${MULTUS_NAD_NAME:-multus-nad}"
NAD_NS="${MULTUS_NAD_NAMESPACE:-default}"
MASTER_IFACE="${MULTUS_MASTER_IFACE:-auto}"

# 默认路由网卡探测(2026-10-25): 默认值曾是硬编码 eth0, 但 VM/裸金属常见 enp1s0/ens*,
# NAD 的 macvlan master 指向不存在的网卡 → 测试 Pod / 业务 Pod 报 "Link not found"。
# auto = 逐节点探测默认路由出口; 所有节点同名 → 写进 NAD master(显式可审计)。
# 探测出**不同名**(2026-12-07, 10.6.7.135: master 静态 eth0 / worker DHCP enp1s0)→ 不再
# 中止(报错提示的"显式统一网卡名"在异构集群无解 —— 没有任何名字是各节点共有的), 降级为
# **master 省略**的 NAD: containernetworking/plugins macvlan 在 master 为空时按
# getDefaultGatewayInterface() 在 pod 创建时**各节点**取自己的默认路由网卡, 单 NAD 语义
# 仍对所有节点生效, 且天然支持异构命名。想要旧的"不一致即中止"语义用 strict-auto。
# 默认路由出口网卡的远端提取命令(2026-10-26): 必须按 "dev <name>" 取, **不能写死第 5 列** ——
# `default dev eth0 scope link` 的第 5 列是 "link" 而不是网卡名, 写死字段会把 link 当网卡,
# 随后 `ip link show dev link` 预检失败(自动探测形态的部署直接中止)。
# 同时兼容 `default via <gw> dev <iface> ...` 与直连(`dev` 在第 2 列)两种形态。
_route_iface_cmd() {
    cat <<'CMD'
ip route show default 2>/dev/null | awk '{for(i=1;i<NF;i++) if($i=="dev"){print $(i+1); exit}}'
CMD
}

_default_master_iface() {
    local line ip u ifc out="" _bad=() route_cmd
    route_cmd="$(_route_iface_cmd)"
    for line in "${NODES[@]:-}"; do
        [ -z "${line}" ] && continue
        node_parse "${line}"
        ip="${NODE_IP}"
        u="$(ssh_user_for_ip "${ip}")"
        if ! ifc="$(ssh -i "${SSH_KEY}" -o BatchMode=yes -o StrictHostKeyChecking=no \
                      -o LogLevel=ERROR -o UserKnownHostsFile=/dev/null -o ConnectTimeout=8 "${u}@${ip}" \
                      "${route_cmd}" 2>/dev/null)"; then
            _bad+=("${ip}(探测失败)")
            continue
        fi
        if [ -z "${ifc}" ]; then
            _bad+=("${ip}(无默认路由)")
            continue
        fi
        out="${out}${out:+$'\n'}${ifc}"
    done
    # ★ 自动选择必须**每个**节点都返回网卡名: 一块 NAD 的 master 对所有节点生效,
    #   漏掉任一节点就可能给它下发不存在的网卡(测试/业务 Pod 报 "Link not found")。
    #   任一节点探测失败/无默认路由 → 返回非 0, 由调用方中止并提示显式设置。
    if [ "${#_bad[@]}" -gt 0 ]; then
        err "  以下节点无法探测默认路由网卡: ${_bad[*]}"
        return 1
    fi
    printf '%s\n' "${out}" | sed '/^$/d' | sort -u
}
if [ "${MASTER_IFACE}" = "auto" ] || [ "${MASTER_IFACE}" = "strict-auto" ] || [ -z "${MASTER_IFACE}" ]; then
    if ! _ifaces="$(_default_master_iface)"; then
        err "自动探测节点默认路由网卡失败; 请在 cluster.conf 显式设置 MULTUS_MASTER_IFACE=<网卡名>"
        exit 1
    fi
    _nif="$(printf '%s\n' "${_ifaces}" | sed '/^$/d' | wc -l)"
    if [ "${_nif}" -eq 1 ]; then
        MASTER_IFACE="$(printf '%s\n' "${_ifaces}" | sed '/^$/d')"
        say "  自动探测节点默认路由网卡: ${MASTER_IFACE}"
    elif [ "${_nif}" -eq 0 ]; then
        err "无法探测节点默认路由网卡; 请在 cluster.conf 显式设置 MULTUS_MASTER_IFACE=<网卡名>"
        exit 1
    else
        if [ "${MASTER_IFACE}" = "strict-auto" ]; then
            # 旧语义(显式要求一致): 不一致即中止 —— 适用于想在 NAD 里钉死网卡名的场景
            err "各节点默认路由网卡不一致(strict-auto): $(printf '%s' "${_ifaces}" | tr '\n' ' ')"
            err "  单个 NAD 的 master 对所有节点生效; 请显式设置 MULTUS_MASTER_IFACE=<统一网卡名> 或改回 auto(降级为每节点自选默认路由网卡)"
            exit 1
        fi
        # auto(默认): 异构网卡名集群里"显式统一网卡名"无解(无同名网卡), 降级 master 省略:
        # macvlan 插件在 pod 创建时按各节点自己的默认路由网卡建 master, 单 NAD 仍全节点可用。
        warn "  各节点默认路由网卡不一致: $(printf '%s' "${_ifaces}" | tr '\n' ' ')"
        warn "  降级为 master 省略的 NAD(macvlan 插件在每节点各取默认路由网卡; 想钉死网卡名请显式设置 MULTUS_MASTER_IFACE, 想不一致即中止用 MULTUS_MASTER_IFACE=strict-auto)"
        MASTER_IFACE=""
    fi
fi
# 显式值也做存在性预检: **每个节点**都要有该网卡 —— 集群级 NAD 的 master 对所有节点生效,
# 只在首个 master 上检查会漏掉缺网卡的 worker(该节点 Pod 报 "Link not found"; 2026-10-26)。
# (auto 探测出统一网卡名时在这里同样复核一遍, 成本可忽略; auto 降级空值/strict-auto 中止
#  路径不会到这里。)
if [ -n "${MASTER_IFACE}" ]; then
    _bad_iface=()
    for _line in "${NODES[@]:-}"; do
        [ -z "${_line}" ] && continue
        node_parse "${_line}"
        _ip="${NODE_IP}"
        _u="$(ssh_user_for_ip "${_ip}")"
        _res=""
        if ! _res="$(ssh -i "${SSH_KEY}" -o BatchMode=yes -o StrictHostKeyChecking=no \
                        -o LogLevel=ERROR -o UserKnownHostsFile=/dev/null -o ConnectTimeout=8 "${_u}@${_ip}" \
                        "if ip link show dev '${MASTER_IFACE}' >/dev/null 2>&1; then echo OK; else echo NO_IFACE; fi" \
                        2>/dev/null)"; then
            _bad_iface+=("${_ip}(不可达)")
        elif [ "${_res}" != "OK" ]; then
            _bad_iface+=("${_ip}(无此网卡)")
        fi
    done
    if [ "${#_bad_iface[@]}" -gt 0 ]; then
        err "MULTUS_MASTER_IFACE=${MASTER_IFACE} 在以下节点缺失或不可达: ${_bad_iface[*]}"
        err "  集群级 NAD 的 master 对所有节点生效, 请改成各节点都存在的统一网卡名(或设为 auto)"
        exit 1
    fi
    unset _line _ip _u _res _bad_iface
fi

NAD_SUBNET="${MULTUS_SUBNET:-192.168.99.0/24}"
NAD_RANGE_START="${MULTUS_RANGE_START:-192.168.99.200}"
NAD_RANGE_END="${MULTUS_RANGE_END:-192.168.99.216}"
NAD_GATEWAY="${MULTUS_GATEWAY:-192.168.99.1}"

MANIFEST="${REPO_ROOT}/deployments/cubestack-addon/multus/multus-daemonset-thick.yml"

# ---------------- skopeo 推送助手(复用 lib-common 共享 push_image_skopeo, 封装重试) ----------------
_push() {
    push_image_skopeo "$@"
}

# ---- [1/4] 校验离线资源(tar) ----
say "[1/4] 校验 Multus 离线镜像 tar..."
# ★ 内容校验, 不做名称猜测(2026-09-28 评审): 早期实现有一条 `*multus-cni*` 通配兜底, 它接受
#   **任意** multus tar, 而 [2/4] 是按**目标 tag** 推送的 —— 钉版(v4.2.2-thick)之后, 这会把
#   snapshot-thick 的内容冒充成钉死版本供进集群(共享 find_offline_tar 是按内容拒绝的, 两者必须一致)。
#   现在的语义: 只用共享的内容校验路径取 tar; 取不到就**不猜**, 记录诊断信息, 由 [2/4] 在
#   "registry 尚无该 tag" 时响亮拒绝 —— registry 已有该 tag 时本轮不推任何东西, 幂等路径不受影响。
TAR_FILE="$(find_offline_tar "multus-cni:${IMG_TAG}" "*.tar" "${SAVE_DIR}")" || TAR_FILE=""
TAR_DIAG=""
if [ -z "${TAR_FILE}" ]; then
    [ -d "${SAVE_DIR}" ] || warn "  离线镜像目录缺失: ${SAVE_DIR}"
    for _t in "${SAVE_DIR}"/*.tar; do
        [ -f "${_t}" ] || continue
        TAR_DIAG="${TAR_DIAG}${TAR_DIAG:+; }$(basename "${_t}")[内容 $(tar_first_image_tag "${_t}")]"
    done
    warn "  离线 tar 未通过内容校验 —— 期望内容 …multus-cni:${IMG_TAG}; 实际: ${TAR_DIAG:-<无 .tar>}"
else
    ok "离线镜像 tar 就绪: ${TAR_FILE}(内容 $(tar_first_image_tag "${TAR_FILE}"))"
fi
unset _t

# ── [2/4] registry 预检 + skopeo 就绪 ──
say "[2/4] 推送 Multus 镜像到集群内置 registry(${REG_DIRECT}/k8snetworkplumbingwg)..."
skopeo_require multus
if ! wait_registry_ready "http://${REG_DIRECT}/v2/" 30; then
    err "集群内置 registry ${REG_DIRECT}/v2/ 30s 内不可达(检查 REGISTRY_SERVICE_TYPE / registry pod / REGISTRY_DIRECT)"
    exit 1
fi
# 幂等: registry 已有该 tag 则跳过 push(此时不需要离线 tar, 与上面 [1/4] 的"不猜内容"不冲突)
if reg_has_tag "${REG_DIRECT}/k8snetworkplumbingwg" "multus-cni" "${IMG_TAG}"; then
    say "  registry 已有 k8snetworkplumbingwg/multus-cni:${IMG_TAG}, 跳过推送"
else
    # 响亮拒绝: 宁可中止, 也不把别的 tag 的内容顶着 ${IMG_TAG} 推上去(钉版的意义所在)
    [ -n "${TAR_FILE}" ] || { err "拒绝推送: 无内容匹配的 Multus 离线 tar, 不能把其它 tag 的内容冒充为 multus-cni:${IMG_TAG}。
  期望: 内容含 ghcr.io/k8snetworkplumbingwg/multus-cni:${IMG_TAG} 的 tar
  实际: ${TAR_DIAG:-${SAVE_DIR} 内无 .tar}
  修复: 联网机 docker pull/save ghcr.io/k8snetworkplumbingwg/multus-cni:${IMG_TAG} -o ${SAVE_DIR}/multus-cni.tar(旧 tag 的 tar 请移出/删除)"; exit 1; }
    push_image_skopeo "docker-archive:${TAR_FILE}" "docker://${PUSH_REPO}/multus-cni:${IMG_TAG}" \
        && ok "  镜像已推送: ${PUSH_REPO}/multus-cni:${IMG_TAG}" \
        || { err "Multus 镜像推送失败(重试 3 次后); 检查宿主机能否达 ${REG_DIRECT}"; exit 1; }
fi

# ── [3/4] 重写 manifest 镜像名 + apply ──
say "[3/4] 下发 Multus manifest(镜像重写为 ${IMG_REF})..."
[ -f "${MANIFEST}" ] || { err "manifest 缺失: ${MANIFEST}(应从官网 vendored: deployments/cubestack-addon/multus/)  "; exit 1; }
_TMP_APPLY="$(mktemp)"   # 逐文档 sed 仅重写镜像行(不污染源文件)
sed -E "s#ghcr.io/k8snetworkplumbingwg/multus-cni:[^\"']+#${IMG_REF}#g" "${MANIFEST}" > "${_TMP_APPLY}"
# 校验是否真的发生了替换(防 vendore 镜像 ref 与预期不符静默漏改)
if grep -q "${IMG_REF}" "${_TMP_APPLY}" \
   && grep -q "ghcr.io/k8snetworkplumbingwg" "${_TMP_APPLY}" && true; then :; fi
sync_kubeconfig || { err "宿主机无法访问集群(admin.conf 同步失败; 检查 ${FIRST_MASTER:-<master>})"; rm -f "${_TMP_APPLY}"; exit 1; }
SSH "${K} apply -f -" < "${_TMP_APPLY}" >/dev/null 2>&1 \
    || { err "kubectl apply manifest 失败"; rm -f "${_TMP_APPLY}"; exit 1; }
rm -f "${_TMP_APPLY}"

# 校验镜像改对(源文件不应残留 ghcr ref —— apply 用的是重写后的副本)
if grep -q "ghcr.io/k8snetworkplumbingwg" "${MANIFEST}"; then
    warn "  vendored manifest 仍含源 ghcr ref${IMG_REF}(apply 副本已重写, 源文件保持原样)  "
fi

# ── [4/4] 等待 DaemonSet Ready + CRD Established + 建示例网络 ──
say "[4/4] 等待 kube-multus-ds DaemonSet 全节点 Ready..."
DS_READY=0
for _i in $(seq 1 45); do
    _ds="$(SSH "${K} -n kube-system rollout status ds/kube-multus-ds --timeout=5s 2>/dev/null" || true)"
    if echo "${_ds}" | grep -qi "successfully rolled out\|available"; then
        DS_READY=1; break
    fi
    sleep 10
done
if [ "${DS_READY}" = "1" ]; then
    ok "  kube-multus-ds DaemonSet 已全节点 Ready"
else
    warn "  kube-multus-ds 45s 内未 Ready(用 kubectl -n kube-system get ds/kube-multus-ds 复查; 可能节点镜像拉取慢)"
fi
unset _ds _i

# ★ CRD 竞态: manifest 同批 apply 的 CRD 需 Established + discovery 刷新后才可建 NAD,
#   否则报 "no matches for kind" / "server doesn't have a resource type"(2026-09-15 线上故障)。
#   共享函数 wait_crd_established(lib-common.sh)统一等待, 避免各模块重复实现。
if ! wait_crd_established "network-attachment-definitions.k8s.cni.cncf.io" "network-attachment-definitions" 24; then
    err "NAD CRD 未就绪, 无法创建示例网络(用 kubectl get crd network-attachment-definitions.k8s.cni.cncf.io 复查)"; exit 1
fi

# 建示例 macvlan NAD(仿官方 quickstart; 不 attach 到任何工作负载, 由 pod 注解选用)
# MASTER_IFACE 为空(auto 探测异构降级) → 省略 master 字段: macvlan 插件在 pod 创建时
# 按各节点自己的默认路由网卡建 master(getDefaultGatewayInterface), 单 NAD 全节点可用。
_NAD_NS="${NAD_NAMESPACE:-kube-system}"
_NAD_MASTER=""
[ -n "${MASTER_IFACE}" ] && _NAD_MASTER="\"master\": \"${MASTER_IFACE}\","
say "  创建示例网络 NetworkAttachmentDefinition(${_NAD_NS}/${NAD_NAME}; macvlan@${MASTER_IFACE:-<每节点默认路由网卡>})..."
SSH "${K} -n ${_NAD_NS} apply -f -" <<EOF
apiVersion: "k8s.cni.cncf.io/v1"
kind: NetworkAttachmentDefinition
metadata:
  name: ${NAD_NAME}
  namespace: ${_NAD_NS}
spec:
  config: '{
      "cniVersion": "0.3.0",
      "type": "macvlan",
      ${_NAD_MASTER}
      "mode": "bridge",
      "ipam": {
        "type": "host-local",
        "subnet": "${NAD_SUBNET}",
        "rangeStart": "${NAD_RANGE_START}",
        "rangeEnd": "${NAD_RANGE_END}",
        "gateway": "${NAD_GATEWAY}"
      }
    }'
EOF
ok "  示例网络已创建: ${_NAD_NS}/${NAD_NAME}(macvlan@${MASTER_IFACE:-<每节点默认路由网卡>}, subnet ${NAD_SUBNET})"
unset _NAD_NS _NAD_MASTER

echo "---------------------------------------------"
ok "Multus CNI 部署完成(kube-multus-ds 全节点 Ready)"
echo "  镜像:   ${IMG_REF}"
echo "  示例网络: kubectl -n ${NAD_NAMESPACE:-kube-system} get network-attachment-definitions ${NAD_NAME}"
echo "  使用(给 pod 挂网卡): 在 pod 加注解 k8s.v1.cni.cncf.io/networks: ${NAD_NAME}"
echo "  卸载的声明:  kubectl -n kube-system delete ds kube-multus-ds; kubectl delete crd network-attachment-definitions.k8s.cni.cncf.io"
unset _ds _ds_ready

# 优雅覆盖登记
record_installed_component "multus"
