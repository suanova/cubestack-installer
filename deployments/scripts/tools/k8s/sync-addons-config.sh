#!/bin/bash
# ============================================================
# sync-addons-config.sh — 从 cluster.conf 组件开关生成 kubespray addons.yml
# 职责: 让 cluster.conf 成为组件启用的唯一数据源:
#   REGISTRY_ENABLED / METALLB_ENABLED / LOCAL_PATH_ENABLED / METRICS_SERVER_ENABLED
#   HELM_ENABLED / INGRESS_NGINX_ENABLED / DASHBOARD_ENABLED / CERT_MANAGER_ENABLED
# 数据源: deployments/config/cluster.conf (变量均带默认值, 缺省不影响)
# 生成: inventory/<cluster>/group_vars/k8s_cluster/addons.yml 中的 *_enabled 行
# 幂等: 每次执行收敛到 cluster.conf 状态; 其余 addons.yml 内容(地址池等)不动
# 用法: ./sync-addons-config.sh
# ============================================================
set -euo pipefail

# shellcheck source=lib-common.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/../../lib-common.sh"
load_config

INV_DIR="${KUBESPRAY_INV_DIR:-${REPO_ROOT}/deployments/kubespray/inventory/cubestack-cluster}"
ADDONS_YML="${INV_DIR}/group_vars/k8s_cluster/addons.yml"
[ -f "${ADDONS_YML}" ] || { warn "未找到 ${ADDONS_YML},跳过 addons 同步"; exit 0; }

# 布尔归一化: 支持 true/false/1/0/yes/no, 缺省按 kubespray 默认
bool() { case "${1:-}" in 1|true|yes|on) echo true;; 0|false|no|off) echo false;; esac; }

# 更新 addons.yml 中 <key> 的值(幂等: 取消注释并覆盖; 不存在则末尾追加)
# 用法: set_key <yaml_key> <yaml_value>
set_key() {
    local key="$1" val="$2" esc
    # 值里可能有 `/`(mirror 镜像名)与 `&`(sed 替换串特殊字符) ⇒ 先转义再放进 `s///`
    esc="${val//\\/\\\\}"
    esc="${esc//&/\\&}"
    esc="${esc//\//\\/}"
    if grep -qE "^[[:space:]]*#?[[:space:]]*${key}:" "${ADDONS_YML}"; then
        sed -i -E "s/^[[:space:]]*#?[[:space:]]*${key}:.*/${key}: ${esc}/" "${ADDONS_YML}"
    else
        echo "${key}: ${val}" >> "${ADDONS_YML}"
    fi
}

# 关闭一个由本脚本管理的键(注释掉, 让 kubespray 回到自己的默认值)。
# ⚠ 不能只"不写": 上一次运行写入的生效值会留在文件里, 切换开关后仍被 kubespray 读到。
unset_key() {
    local key="$1"
    if grep -qE "^[[:space:]]*#?[[:space:]]*${key}:" "${ADDONS_YML}"; then
        sed -i -E "s|^[[:space:]]*#?[[:space:]]*${key}:.*|# ${key}: 已由 sync-addons-config.sh 关闭(HARBOR_MIRROR_ENABLED=false)|" "${ADDONS_YML}"
    fi
}

say "同步 addons.yml 组件开关(数据源: ${CLUSTER_CONF})..."

# ---- 布尔型组件开关 ----
# 集群内 registry 默认不部署(REGISTRY_ENABLED 默认 0/false); 集群外仓库用 Harbor
set_key registry_enabled            "$(bool "${REGISTRY_ENABLED:-false}")"
# 服务暴露方式: nodeport 模式(测试环境)自动关闭 MetalLB —— 对外访问全部走 NodePort, 不依赖 L2 VIP。
# (生产 metallb 模式才按 METALLB_ENABLED 开关)
_metallb="${METALLB_ENABLED:-true}"
[ "${SERVICE_EXPOSE_MODE:-metallb}" = "nodeport" ] && _metallb=false
set_key metallb_enabled             "$(bool "${_metallb}")"
set_key metallb_speaker_enabled     "$(bool "${_metallb}")"
set_key local_volume_provisioner_enabled "$(bool "${LOCAL_VOLUME_PROVISIONER_ENABLED:-false}")"
set_key node_feature_discovery_enabled   "$(bool "${NFD_ENABLED:-false}")"
set_key node_feature_discovery_namespace "${NFD_NAMESPACE:-nfd-operator}"
set_key local_path_provisioner_enabled "$(bool "${LOCAL_PATH_ENABLED:-false}")"
set_key metrics_server_enabled      "$(bool "${METRICS_SERVER_ENABLED:-true}")"
set_key helm_enabled                "$(bool "${HELM_ENABLED:-true}")"
set_key ingress_nginx_enabled       "$(bool "${INGRESS_NGINX_ENABLED:-false}")"
set_key dashboard_enabled           "$(bool "${DASHBOARD_ENABLED:-false}")"
set_key cert_manager_enabled        "$(bool "${CERT_MANAGER_ENABLED:-true}")"
set_key gateway_api_enabled         "$(bool "${GATEWAY_API_ENABLED:-false}")"

# ingress-nginx Service 类型: 跟随全局暴露方式(metallb→LoadBalancer, nodeport→NodePort + 30080/30081)
if [ "${SERVICE_EXPOSE_MODE:-metallb}" = "nodeport" ]; then
    set_key ingress_nginx_service_type "NodePort"
    set_key ingress_nginx_service_nodeport_http "30080"
    set_key ingress_nginx_service_nodeport_https "30081"
else
    set_key ingress_nginx_service_type "LoadBalancer"
fi

# ---- 字符串型组件配置(有则覆盖) ----
if [ -n "${REGISTRY_SERVICE_TYPE:-}" ]; then
    # kubespray registry 角色校验 registry_service_type ∈ {ClusterIP, LoadBalancer, NodePort},
    # 必须大写; 但 cluster.conf 用小写(loadbalancer/nodeport)—— 这里归一化, 否则 registry addon 部署失败
    _rtype="${REGISTRY_SERVICE_TYPE}"
    case "${_rtype,,}" in
        loadbalancer) _rtype="LoadBalancer" ;;
        nodeport)     _rtype="NodePort" ;;
        clusterip)    _rtype="ClusterIP" ;;
    esac
    set_key registry_service_type "${_rtype}"
fi
if [ -n "${REGISTRY_STORAGE_CLASS:-}" ]; then
    set_key registry_storage_class "\"${REGISTRY_STORAGE_CLASS}\""
fi
# registry PVC 容量: kubespray 缺省仅 10Gi, 放不下 dev_lab(≈21G)等大镜像 ⇒ 盘满后 push 全 500
# (2026-10-13 实机事故)。存量集群的扩容由 05_k8s_registry.sh 幂等执行 —— 这里只决定**新建** PVC
# 的声明大小(同一数据源 REGISTRY_DISK_SIZE, 两处默认值必须一致)。
set_key registry_disk_size "\"${REGISTRY_DISK_SIZE:-200Gi}\""

# ---- local-path helper 镜像(原生 kubespray 变量) ----
# helper busybox 不在 kubespray 的 download 列表里, 上游默认是 busybox:latest; 镜像以
# mirror 名/版本钉提供时显式指定 repo+tag, 保证 Pod 命中本地镜像(不会因为 latest 去联网)。
# 其余 addon 镜像由 kubespray 的镜像仓库前缀统一覆盖(见 sync-kubespray-config.sh)。
_mirror="$(harbor_mirror_base)"
if [ -n "${_mirror}" ]; then
    set_key local_path_provisioner_helper_image_repo "\"${_mirror}/docker.io/library/busybox\""
    if [ -n "${BUSYBOX_TAG:-}" ]; then
        set_key local_path_provisioner_helper_image_tag "\"${BUSYBOX_TAG}\""
    fi
    ok "local-path helper 镜像源 → ${_mirror}/docker.io/library/busybox:${BUSYBOX_TAG:-?}"
else
    unset_key local_path_provisioner_helper_image_repo
    unset_key local_path_provisioner_helper_image_tag
    say "镜像命名=$(cubestack_image_naming) → local-path helper 保持上游默认"
fi
unset _mirror

# ---- cert-manager 调度适配 ----
# 跟随平台 placement 配置(NODE_POOL_ENABLED + NODE_POOL_PLATFORM_PLACEMENT, 默认 true):
#   · tolerations 恒写: control-plane/master NoSchedule + unschedulable NoSchedule,
#     兼容单节点 / 仅 control-plane(带污点) / GPU taint worker(不抢 GPU 节点)集群;
#   · nodeSelector 在平台 placement 开启时钉 control-plane; 关闭时不写(让 kubespray 默认调度)。
# 独立标记块幂等替换: 每次先移除旧块与同名活跃键, 再按当前配置追加(置于文件末尾保证幂等)。
_update_cert_manager_placement() {
    local placement="$1"
    python3 - "${ADDONS_YML}" "${placement}" <<'PY'
import re
import sys

path, placement = sys.argv[1], sys.argv[2] == "true"
lines = open(path, encoding="utf-8").read().splitlines()
BEGIN = "# >>> cubestack: cert-manager placement (managed by sync-addons-config.sh) >>>"
END = "# <<< cubestack: cert-manager placement <<<"
out, i = [], 0
while i < len(lines):
    if lines[i].strip() == BEGIN:
        i += 1
        while i < len(lines) and lines[i].strip() != END:
            i += 1
        i += 1
        continue
    if re.match(r"^(cert_manager_tolerations|cert_manager_nodeselector):", lines[i]):
        i += 1
        # 删除整个块值: 除缩进行外还要吃掉合法的无缩进序列项(`- key: ...` 顶格),
        # 以及块内空行/顶层注释(仅当后面紧跟值行时归属本块)。否则会残留裸 `- key`
        # 序列项 → 非法 YAML, inventory 加载失败。
        while i < len(lines):
            cur = lines[i]
            if cur.startswith((" ", "\t")) or re.match(r"^-(?:\s|$)", cur):
                i += 1
                continue
            if cur.strip() == "" or cur.startswith("#"):
                j = i + 1
                while j < len(lines) and (lines[j].strip() == "" or lines[j].startswith("#")):
                    j += 1
                if j < len(lines) and (lines[j].startswith((" ", "\t"))
                                       or re.match(r"^-(?:\s|$)", lines[j])):
                    i = j
                    continue
            break
        continue
    out.append(lines[i]); i += 1
while out and out[-1].strip() == "":
    out.pop()
block = [
    "",
    BEGIN,
    "cert_manager_tolerations:",
    "  - key: node-role.kubernetes.io/control-plane",
    "    operator: Exists",
    "    effect: NoSchedule",
    "  - key: node-role.kubernetes.io/master",
    "    operator: Exists",
    "    effect: NoSchedule",
    "  - key: node.kubernetes.io/unschedulable",
    "    operator: Exists",
    "    effect: NoSchedule",
]
if placement:
    block += [
        "cert_manager_nodeselector:",
        '  node-role.kubernetes.io/control-plane: ""',
    ]
block.append(END)
out.extend(block)
open(path, "w", encoding="utf-8").write("\n".join(out) + "\n")
PY
}
_cm_placement=false
if bool_is_true "${NODE_POOL_ENABLED:-true}" \
   && bool_is_true "${NODE_POOL_PLATFORM_PLACEMENT:-true}"; then
    _cm_placement=true
fi
_update_cert_manager_placement "${_cm_placement}"
say "cert-manager 调度适配: tolerations=control-plane/master/unschedulable, master_nodeselector=${_cm_placement}"
unset _cm_placement

ok "addons.yml 组件开关已同步: $(grep -cE '^[a-z_]+_enabled: (true|false)$' "${ADDONS_YML}") 项"
