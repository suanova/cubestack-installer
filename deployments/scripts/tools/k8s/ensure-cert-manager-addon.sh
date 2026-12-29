#!/bin/bash
# ============================================================
# ensure-cert-manager-addon.sh — cert-manager kubespray addon 前置/安装(2.1 → 2.2 升级)
# ------------------------------------------------------------
# 2.2 起 Gateway HTTPS/TLS 依赖 cert-manager(由 kubespray addon 安装, 默认开启)。
# 全新安装由 k8s_deploy 的 cluster.yml 一并安装; 升级 --upgrade-operator 不重跑基座,
# 因此升级前由本工具确保:
#   1. 离线树含 cert-manager v{controller,cainjector,webhook} 三个镜像 tar(按 RepoTag 校验);
#   2. kubespray inventory 的 addons.yml 打开 cert_manager_enabled 并写入 placement;
#   3. 按当前 NODES 生成并校验 hosts.yml(升级路径不跑 k8s_inventory), cert-manager 镜像
#      预加载到节点并由 addon playbook 按配置仓库名创建别名, 再以 kubespray cert_manager role 应用清单;
#   4. 等待 CRD(issuers/certificates.cert-manager.io)与三个 Deployment 就绪,
#      之后才允许 release 的 operator 升级 / Gateway TLS bootstrap。
#
# 用法:
#   ensure-cert-manager-addon.sh --check   # 只读预检(升级 dry-run / k8s_deploy 预检用)
#   ensure-cert-manager-addon.sh           # 同步配置 → 预加载 → 应用 addon → 等就绪
# 环境变量:
#   CERT_MANAGER_ENABLED (默认 true; false 跳过)
#   CERT_MANAGER_VERSION (默认取 cluster.defaults.conf 生成值 v1.15.3)
#   CUBESTACK_CERT_MANAGER_WAIT_SECONDS (默认 300)
#   CUBESTACK_CERT_MANAGER_OFFLINE_SCRIPT (测试/覆盖 cubestack-offline.sh 路径)
# 退出码: 0=就绪/跳过; 2=前置条件缺失(离线镜像/kubespray 树/inventory); 5=安装或等待就绪失败
# 数据源: cluster.conf / versions/base.yaml 生成的默认值 / kubespray inventory
# ============================================================
set -euo pipefail

# shellcheck source=lib-common.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/../../lib-common.sh"
load_config

CHECK_ONLY=0
case "${1:-}" in
    --check) CHECK_ONLY=1 ;;
    ''|--help|-h)
        if [ "${1:-}" = "--help" ] || [ "${1:-}" = "-h" ]; then
            sed -n '2,23p' "$0" | sed 's/^# \{0,1\}//'
            exit 0
        fi
        ;;
    *) err "未知参数: $1(可用 --check)"; exit 2 ;;
esac

if ! bool_is_true "${CERT_MANAGER_ENABLED:-true}"; then
    say "CERT_MANAGER_ENABLED=false → 跳过 cert-manager addon 准备"
    exit 0
fi

# ---- 版本 / kubespray 树校验 ----
CM_VERSION="${CERT_MANAGER_VERSION:-v1.15.3}"
case "${CM_VERSION}" in
    v*) CM_TAG="${CM_VERSION}" ;;
    *)  CM_TAG="v${CM_VERSION}" ;;
esac
CM_VERSION_BARE="${CM_VERSION#v}"

_cm_role="${KUBESPRAY_DIR}/roles/kubernetes-apps/ingress_controller/cert_manager/tasks/main.yml"
if [ ! -f "${_cm_role}" ]; then
    err "kubespray 树缺少 cert-manager addon role: ${_cm_role}"
    err "  请确认当前 kubespray 树(v2.32.0)完整, 或更新 installer/CLI 镜像"
    exit 2
fi
_cm_tree_ver="$(sed -nE 's/^cert_manager_version:[[:space:]]*"?([^"[:space:]#]+)"?.*/\1/p' \
    "${KUBESPRAY_DIR}/roles/kubespray_defaults/defaults/main/download.yml" 2>/dev/null | head -1 || true)"
if [ -n "${_cm_tree_ver}" ] && [ "${_cm_tree_ver#v}" != "${CM_VERSION_BARE}" ]; then
    err "cert-manager 版本不一致: CERT_MANAGER_VERSION=${CM_VERSION} vs kubespray cert_manager_version=${_cm_tree_ver}"
    err "  请同步 versions/base.yaml 的 CERT_MANAGER_VERSION 与 vendored kubespray 树"
    exit 2
fi

# ---- 离线镜像三件套校验(离线树/升级 preflight) ----
# 不能只看文件名: 归档 RepoTag 可能是上游名(在线物化/部分离线打包)或 mirror 名(离线树),
# 需要确认 RepoTag 是本组件可用的 tag(目标仓库名, 或将被 addon playbook 转成目标 tag 的
# 上游/mirror 别名来源)。仅文件名匹配的坏归档会在 containerd 导入后无法生成 Pod 所需 tag。
_images_dir="${LOCAL_REPO_DIR:-${OFFLINE_FILES_DIR:-${OFFLINE_FILES_ROOT}/kubespray/${KUBESPRAY_VERSION}}}/images"
_mirror_base="$(harbor_mirror_base)"
_mirror_ref_base=""
if bool_is_true "${HARBOR_MIRROR_ENABLED:-true}"; then
    _mreg="${HARBOR_MIRROR_REGISTRY:-harbor.isuanova.com}"
    _mproj="${HARBOR_MIRROR_PROJECT:-mirrors}"
    [ -n "${_mreg}" ] && [ -n "${_mproj}" ] && _mirror_ref_base="${_mreg}/${_mproj}"
fi
_cm_tar_repo_tags() {   # <tar> → 每行一个 RepoTag(缺 manifest/坏归档输出空)
    python3 - "$1" <<'PY'
import json, sys, tarfile
try:
    with tarfile.open(sys.argv[1], "r:*") as t:
        data = json.load(t.extractfile("manifest.json")) or []
except Exception:
    sys.exit(0)
seen = set()
for item in data:
    for tag in (item.get("RepoTags") or []):
        if tag and ":" in tag and "@sha256" not in tag and tag not in seen:
            seen.add(tag)
            print(tag)
PY
}
_cm_missing=()
_cm_found=()
for _c in controller cainjector webhook; do
    _up_ref="quay.io/jetstack/cert-manager-${_c}:${CM_TAG}"
    _mirror_ref=""
    [ -n "${_mirror_ref_base}" ] && _mirror_ref="${_mirror_ref_base}/quay.io/jetstack/cert-manager-${_c}:${CM_TAG}"
    # addon 渲染的镜像仓库(cert_manager_*_image_repo)由 quay_image_repo 派生:
    # mirror 命名 → mirror 名; 上游命名 → 上游名。
    # 接受上游/mirror 任一 RepoTag(两者会转成配置仓库名别名): 升级路径由 addon playbook
    # 首 play 补 tag, 全新安装/扩容由 cluster.yml/scale.yml 挂载的 cubestack-preload play 补。
    _want_ref="${_up_ref}"
    [ -n "${_mirror_base}" ] && _want_ref="${_mirror_ref}"
    _accept_refs=("${_want_ref}" "${_up_ref}")
    [ -n "${_mirror_ref}" ] && _accept_refs+=("${_mirror_ref}")
    _found=""
    for _f in "${_images_dir}"/*cert-manager-"${_c}"*.tar; do
        [ -f "${_f}" ] || continue
        _tags="$(_cm_tar_repo_tags "${_f}")"
        _ok=0
        for _ref in "${_accept_refs[@]}"; do
            case $'\n'"${_tags}"$'\n' in
                *$'\n'"${_ref}"$'\n'*) _ok=1; break ;;
            esac
        done
        if [ "${_ok}" = "1" ]; then
            _found="${_f}"
            break
        fi
    done
    if [ -n "${_found}" ]; then
        _cm_found+=("$(basename "${_found}")")
    else
        _cm_missing+=("cert-manager-${_c}:${CM_TAG}")
    fi
done
if [ "${#_cm_missing[@]}" -gt 0 ]; then
    err "离线树缺少可用 cert-manager 镜像 tar(${_images_dir}): ${_cm_missing[*]}"
    err "  → 需含 RepoTag 为 ${_mirror_ref_base:+${_mirror_ref_base}/}quay.io/jetstack/cert-manager-*:${CM_TAG}(或上游/mirror 可转别名来源)"
    err "  → 2.2 版本树需含 cert-manager v1.15.3 三镜像(versions/base.yaml 已登记)"
    err "  → 请重新物化/同步版本树, 或在 cluster.conf 显式 CERT_MANAGER_ENABLED=false 关闭"
    exit 2
fi
if [ "${CHECK_ONLY}" = "1" ]; then
    ok "cert-manager 离线镜像就绪(${#_cm_found[@]} 个): ${_cm_found[*]}"
    exit 0
fi

# ---- 同步 kubespray inventory 配置 ----
_inv="${KUBESPRAY_INV_DIR}"
_addons="${_inv}/group_vars/k8s_cluster/addons.yml"
_all_yml="${_inv}/group_vars/all/all.yml"
if [ ! -f "${_addons}" ] || [ ! -f "${_all_yml}" ]; then
    err "kubespray inventory 不完整: ${_inv}(缺 addons.yml 或 group_vars/all/all.yml)"
    exit 2
fi
say "同步 addons.yml(cert-manager 开关与 placement)..."
bash "${SCRIPT_DIR}/tools/k8s/sync-addons-config.sh"
python3 "${SCRIPT_DIR}/tools/k8s/sync-versions.py" \
    --root "${REPO_ROOT}" --write-inventory "${_inv}/group_vars/all/k8s-versions.yml" \
    || { err "写入 kubespray 版本变量失败: ${_inv}/group_vars/all/k8s-versions.yml"; exit 2; }
update_kubespray_image_repos_yml "${_all_yml}" \
    || { err "更新 ${_all_yml} 镜像仓库前缀失败"; exit 2; }
ok "kubespray inventory 已同步(cert-manager 开关/placement/版本/镜像源)"

# ---- 集群就绪检查/安装 ----
init_remote_kubectl || { err "无法初始化远端 kubectl(检查 cluster.conf NODES / SSH)"; exit 5; }

_cm_crds_ready() {
    SSH "${K}" get crd issuers.cert-manager.io >/dev/null 2>&1 || return 1
    SSH "${K}" get crd certificates.cert-manager.io >/dev/null 2>&1 || return 1
    return 0
}
_cm_deployments_ready() {
    local _json
    _json="$(SSH "${K}" -n cert-manager get deploy cert-manager cert-manager-cainjector cert-manager-webhook -o json 2>/dev/null)" || return 1
    printf '%s' "${_json}" | python3 -c '
import json, sys
try:
    items = json.load(sys.stdin).get("items") or []
except Exception:
    sys.exit(1)
want = {"cert-manager", "cert-manager-cainjector", "cert-manager-webhook"}
seen = set()
for d in items:
    md = d.get("metadata") or {}
    name = md.get("name")
    if name not in want:
        continue
    spec = d.get("spec") or {}
    st = d.get("status") or {}
    replicas = spec.get("replicas")
    replicas = 1 if replicas is None else int(replicas)
    ready = int(st.get("readyReplicas") or 0)
    if replicas < 1 or ready < replicas:
        sys.exit(1)
    seen.add(name)
sys.exit(0 if seen == want else 1)
'
}
_cm_ready() { _cm_crds_ready && _cm_deployments_ready; }

if _cm_ready; then
    ok "cert-manager addon 已就绪(CRD + 三个 Deployment), 跳过安装"
    exit 0
fi

_offline_script="${CUBESTACK_CERT_MANAGER_OFFLINE_SCRIPT:-${REPO_ROOT}/deployments/kubespray/cubestack-offline.sh}"
[ -f "${_offline_script}" ] || { err "未找到 cubestack-offline.sh: ${_offline_script}"; exit 2; }

# 升级 --upgrade-operator 不执行 k8s_inventory / 06_k8s_deploy.sh, 新 CLI 容器里默认没有
# hosts.yml(或旧文件可能指向过期节点); preload_images/run_ansible_playbook 都要求它存在。
# 每次按当前 cluster.conf 的 NODES 重新生成并校验, 防止缺失或误用陈旧 inventory。
say "生成/刷新 kubespray inventory(依据当前 ${CLUSTER_CONF} 的 NODES)..."
INV_ROLES= INV_EXCLUDE= bash "${SCRIPT_DIR}/tools/k8s/gen-inventory.sh" \
    || { err "生成 kubespray inventory 失败(hosts.yml)"; exit 2; }
_hosts_yml="${_inv}/hosts.yml"
if [ ! -s "${_hosts_yml}" ]; then
    err "kubespray inventory 缺少 hosts.yml: ${_hosts_yml}(gen-inventory.sh 未产出)"
    exit 2
fi
for _line in "${NODES[@]:-}"; do
    [ -n "${_line}" ] || continue
    node_parse "${_line}"
    if ! grep -qF "    ${NODE_HOSTNAME}:" "${_hosts_yml}"; then
        err "hosts.yml 缺少当前配置节点 ${NODE_HOSTNAME}(NODES 与 inventory 不一致: ${_hosts_yml})"
        exit 2
    fi
done
ok "kubespray inventory 已生成并校验: ${_hosts_yml}"

say "预加载 cert-manager 镜像并应用 kubespray cert-manager addon..."
env \
    "CUBESTACK_KUBESPRAY_DIR=${KUBESPRAY_DIR}" \
    "CUBESTACK_INVENTORY_DIR=${KUBESPRAY_INV_DIR}" \
    "CUBESTACK_BASE_DIR=${KUBESPRAY_BASE_DIR:-${REPO_ROOT}/deployments/kubespray}" \
    "OFFLINE_FILES_DIR=${OFFLINE_FILES_DIR}" \
    "CUBESTACK_LOCAL_REPO_DIR=${LOCAL_REPO_DIR}" \
    "CUBESTACK_REMOTE_USER=${SSH_USER:-ubuntu}" \
    "CUBESTACK_PRELOAD_IMAGE_PATTERNS=cert-manager" \
    "CUBESTACK_CERT_MANAGER_MIRROR_BASE=${_mirror_ref_base}" \
    "CUBESTACK_ASSUME_YES=1" \
    bash "${_offline_script}" addon-cert-manager \
    || { err "cert-manager addon 应用失败(cubestack-offline.sh addon-cert-manager)"; exit 5; }

_wait="${CUBESTACK_CERT_MANAGER_WAIT_SECONDS:-300}"
case "${_wait}" in ''|*[!0-9]*) _wait=300 ;; esac
_tries=$(( _wait / 5 )); [ "${_tries}" -ge 1 ] || _tries=1
_i=0
while [ "${_i}" -lt "${_tries}" ]; do
    if _cm_ready; then
        ok "cert-manager addon 就绪(CRD + cert-manager/cainjector/webhook Deployment)"
        exit 0
    fi
    _i=$(( _i + 1 ))
    [ "${_i}" -lt "${_tries}" ] && sleep 5
done

err "cert-manager 未在 ${_wait}s 内就绪; 拒绝继续 operator 升级(避免 TLS 持续 Degraded)"
err "  诊断: kubectl -n cert-manager get pods,deploy -o wide"
( SSH "${K}" -n cert-manager get pods,deploy -o wide 2>/dev/null || true ) | sed 's/^/    /' >&2 || true
exit 5
