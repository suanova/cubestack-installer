#!/bin/bash
# ============================================================
# test-cert-manager-addon.sh — cert-manager addon(2.2 Gateway TLS 前置)离线回归
#
# 覆盖:
#   ① 基线/默认配置: versions/base.yaml 含 cert-manager v1.15.3 三镜像与版本变量、
#      cluster.defaults.conf 默认 CERT_MANAGER_ENABLED=true + PRELOAD 含 cert-manager、
#      addons.yml 默认启用 + placement、kubespray patch-playbook/role 在位;
#   ② sync-addons-config.sh: 默认开启、placement 跟随 NODE_POOL_*、显式关闭、幂等、
#      无缩进 YAML 序列整块替换后仍为合法 YAML;
#   ③ ensure-cert-manager-addon.sh --check: 三镜像 tar 文件名/RepoTag(上游/mirror 别名)
#      存在性与缺失报错(仅文件名匹配但 RepoTag 不符要拒绝);
#   ④ ensure-cert-manager-addon.sh 正式流程(桩 ssh + 桩 offline 脚本):
#      按 NODES 重新生成并校验 hosts.yml(清除陈旧节点) → 同步配置 → 调用 addon-cert-manager →
#      等待 CRD/三 Deployment 就绪; 以及等待超时 rc=5。
# 隔离: 临时 inventory/离线树/假 ssh/假 cubestack-offline.sh, 不碰真库存/集群。
# 用法: bash deployments/scripts/tools/tests/test-cert-manager-addon.sh
# ============================================================
set -uo pipefail
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../../.." && pwd)"
SYNC_ADDONS="${REPO_ROOT}/deployments/scripts/tools/k8s/sync-addons-config.sh"
ENSURE="${REPO_ROOT}/deployments/scripts/tools/k8s/ensure-cert-manager-addon.sh"
BASE_YAML="${REPO_ROOT}/versions/base.yaml"
DEFAULTS="${REPO_ROOT}/deployments/config/cluster.defaults.conf"
ADDONS_REAL="${REPO_ROOT}/deployments/kubespray/inventory/cubestack-cluster/group_vars/k8s_cluster/addons.yml"
PLAYBOOK="${REPO_ROOT}/deployments/kubespray/kubespray/patch-playbooks/cubestack-cert-manager.yml"
PRELOAD_PLAYBOOK="${REPO_ROOT}/deployments/kubespray/kubespray/patch-playbooks/cubestack-preload.yml"
TMP="$(mktemp -d)"; trap 'rm -rf "${TMP}"' EXIT
fail=0
chk() { if [ "$2" = "$3" ]; then echo "  ok  $1"; else echo "  FAIL $1: 期望[$2] 实际[$3]"; fail=1; fi; }
chk_contains() { if [[ "$3" == *"$2"* ]]; then echo "  ok  $1"; else echo "  FAIL $1: 未包含 [$2](输出: $3)"; fail=1; fi; }
chk_not_contains() { if [[ "$3" != *"$2"* ]]; then echo "  ok  $1"; else echo "  FAIL $1: 不应包含 [$2]"; fail=1; fi; }
cnt() { grep -c "$1" "$2" 2>/dev/null || true; }

echo "== ① 基线/默认配置静态检查 =="
chk_contains "base.yaml CERT_MANAGER_VERSION" "CERT_MANAGER_VERSION: v1.15.3" "$(cat "${BASE_YAML}")"
for c in controller cainjector webhook; do
    chk_contains "base.yaml cert-manager-${c}" "catalog_id: kubernetes/cert-manager-${c}" "$(cat "${BASE_YAML}")"
done
chk_contains "defaults 默认启用 cert-manager" 'CERT_MANAGER_ENABLED="${CERT_MANAGER_ENABLED:-true}"' "$(cat "${DEFAULTS}")"
chk_contains "PRELOAD 含 cert-manager" " cert-manager}" "$(grep '^PRELOAD_IMAGE_PATTERNS=' "${DEFAULTS}")"
chk_contains "addons.yml 默认 cert_manager_enabled: true" "cert_manager_enabled: true" "$(cat "${ADDONS_REAL}")"
chk_contains "addons.yml 含 tolerations" "cert_manager_tolerations:" "$(cat "${ADDONS_REAL}")"
chk_contains "addons.yml 含 nodeselector" "cert_manager_nodeselector:" "$(cat "${ADDONS_REAL}")"
chk_contains "patch-playbook 引用 cert_manager role" "kubernetes-apps/ingress_controller/cert_manager" "$(cat "${PLAYBOOK}")"
chk_contains "patch-playbook 全节点补镜像别名" "hosts: k8s_cluster" "$(cat "${PLAYBOOK}")"
chk_contains "patch-playbook 按配置 repo 补 tag" "cert_manager_controller_image_repo" "$(cat "${PLAYBOOK}")"
chk_contains "patch-playbook 使用 ctr images tag" "ctr -n k8s.io images tag" "$(cat "${PLAYBOOK}")"
# 全新安装/扩容路径(cluster.yml 挂载的 preload play)也必须补配置仓库名 tag:
# 否则仅带上游 RepoTag 的离线 tar 在新装时不会生成 mirror tag → cert-manager Pods PullBackOff。
chk_contains "preload play 补 cert-manager 镜像别名" "Preload | Align cert-manager image tag" "$(cat "${PRELOAD_PLAYBOOK}")"
chk_contains "preload play 按配置 repo 补 tag" "cert_manager_controller_image_repo" "$(cat "${PRELOAD_PLAYBOOK}")"
chk_contains "preload play 使用 ctr images tag" "ctr -n k8s.io images tag" "$(cat "${PRELOAD_PLAYBOOK}")"
chk_contains "cubestack-offline 内嵌 preload play 含别名任务" "Preload | Align cert-manager image tag" \
    "$(cat "${REPO_ROOT}/deployments/kubespray/cubestack-offline.sh")"
chk_contains "inventory 版本变量含 cert_manager_version" 'cert_manager_version: "1.15.3"' \
    "$(cat "${REPO_ROOT}/deployments/kubespray/inventory/cubestack-cluster/group_vars/all/k8s-versions.yml")"
if python3 "${REPO_ROOT}/deployments/scripts/tools/validate-base-baseline.py" --root "${REPO_ROOT}" >/dev/null 2>&1; then
    echo "  ok  validate-base-baseline 通过"
else
    echo "  FAIL validate-base-baseline 失败"; fail=1
fi

echo "== ② sync-addons-config: 默认 true + placement 跟随 NODE_POOL_* =="
mkdir -p "${TMP}/inv/group_vars/k8s_cluster" "${TMP}/inv/group_vars/all"
cat > "${TMP}/inv/group_vars/k8s_cluster/addons.yml" <<'EOF'
# sample
cert_manager_enabled: false
# Kube VIP
# cert_manager_tolerations:
#   - key: node-role.kubernetes.io/control-plane
#     effect: NoSchedule
EOF
cat > "${TMP}/cluster.conf" <<'EOF'
NODES=("master,m1,10.0.0.1,root,-")
SSH_USER="root"
KUBESPRAY_PROFILE="none"
EOF
run_sync_addons() {
    CLUSTER_CONF="${TMP}/cluster.conf" \
    CLUSTER_DEFAULTS_CONF="${DEFAULTS}" \
    KUBESPRAY_INV_DIR="${TMP}/inv" \
    CUBESTACK_RELEASE_AUTO=false \
    bash "${SYNC_ADDONS}" >/dev/null 2>&1
}
run_sync_addons; chk "默认同步 rc=0" "0" "$?"
addons="${TMP}/inv/group_vars/k8s_cluster/addons.yml"
chk "默认 cert_manager_enabled=true" "1" "$(cnt '^cert_manager_enabled: true$' "${addons}")"
chk "写 control-plane toleration" "1" "$(cnt '^  - key: node-role.kubernetes.io/control-plane$' "${addons}")"
chk "写 master toleration" "1" "$(cnt '^  - key: node-role.kubernetes.io/master$' "${addons}")"
chk "写 unschedulable toleration" "1" "$(cnt '^  - key: node.kubernetes.io/unschedulable$' "${addons}")"
chk "默认写 master nodeselector" "1" "$(cnt '^cert_manager_nodeselector:$' "${addons}")"
chk "nodeselector 值 control-plane" "1" "$(cnt '^  node-role.kubernetes.io/control-plane: ""$' "${addons}")"
md5_1="$(md5sum < "${addons}")"
run_sync_addons
chk "重跑幂等" "${md5_1}" "$(md5sum < "${addons}")"
printf '\nCERT_MANAGER_ENABLED=false\n' >> "${TMP}/cluster.conf"
run_sync_addons
chk "显式 CERT_MANAGER_ENABLED=false" "1" "$(cnt '^cert_manager_enabled: false$' "${addons}")"
sed -i '/^CERT_MANAGER_ENABLED=/d' "${TMP}/cluster.conf"
printf '\nCERT_MANAGER_ENABLED=TRUE\n' >> "${TMP}/cluster.conf"
run_sync_addons
chk "CERT_MANAGER_ENABLED=TRUE 归一为 true 并写入 addons" "1" "$(cnt '^cert_manager_enabled: true$' "${addons}")"
sed -i '/^NODE_POOL_PLATFORM_PLACEMENT=/d' "${TMP}/cluster.conf"
printf '\nNODE_POOL_PLATFORM_PLACEMENT=false\n' >> "${TMP}/cluster.conf"
run_sync_addons
chk "placement=false: tolerations 仍写" "1" "$(cnt 'key: node.kubernetes.io/unschedulable' "${addons}")"
chk "placement=false: 无活跃 nodeselector" "0" "$(cnt '^cert_manager_nodeselector:$' "${addons}")"
# 恢复默认配置供 --check / 正式流程用例使用
cat > "${TMP}/cluster.conf" <<'EOF'
NODES=("master,m1,10.0.0.1,root,-")
SSH_USER="root"
KUBESPRAY_PROFILE="none"
EOF

echo "== ②-b 无缩进 YAML 序列: 整块删除后仍为合法 YAML =="
cat > "${addons}" <<'EOF'
# sample
cert_manager_enabled: false
# Kube VIP
cert_manager_tolerations:
- key: node-role.kubernetes.io/master
  operator: Exists
  effect: NoSchedule
cert_manager_nodeselector:
- node-role.kubernetes.io/master: ""
EOF
run_sync_addons; chk "无缩进序列同步 rc=0" "0" "$?"
chk "无残留顶层裸序列项" "0" "$(cnt '^- ' "${addons}")"
if python3 - "${addons}" <<'PY'
import sys, yaml
data = yaml.safe_load(open(sys.argv[1], encoding="utf-8"))
tol = data.get("cert_manager_tolerations")
assert isinstance(tol, list) and len(tol) == 3, tol
assert {t.get("key") for t in tol} == {
    "node-role.kubernetes.io/control-plane",
    "node-role.kubernetes.io/master",
    "node.kubernetes.io/unschedulable",
}, tol
ns = data.get("cert_manager_nodeselector")
assert ns == {"node-role.kubernetes.io/control-plane": ""}, ns
PY
then echo "  ok  无缩进 YAML 替换后解析通过(3 tolerations + nodeselector)"; else echo "  FAIL 无缩进 YAML 替换后解析失败"; fail=1; fi

echo "== ③ --check: 离线三镜像 RepoTag 校验/命名兼容/缺失报错/显式关闭 =="
mkdir -p "${TMP}/offline/kubespray/v2.32.0/images" "${TMP}/bin" "${TMP}/keys"
: > "${TMP}/keys/fake_key"
imgdir="${TMP}/offline/kubespray/v2.32.0/images"
make_cm_tar() {   # <tar路径> <RepoTag...>
    python3 - "$@" <<'PY'
import io, json, sys, tarfile
path, tags = sys.argv[1], sys.argv[2:]
data = json.dumps([{"Config": "config.json", "RepoTags": tags, "Layers": []}]).encode()
with tarfile.open(path, "w") as tar:
    info = tarfile.TarInfo("manifest.json")
    info.size = len(data)
    tar.addfile(info, io.BytesIO(data))
PY
}
for c in controller cainjector webhook; do
    # 文件名是 mirror 形态, 归档内 RepoTag 是上游名(在线物化/部分离线打包形态):
    # 安装时 playbook 会转出 mirror 别名, 预检应接受。
    make_cm_tar "${imgdir}/harbor.isuanova.com_mirrors_quay.io_jetstack_cert-manager-${c}_v1.15.3.tar" \
        "quay.io/jetstack/cert-manager-${c}:v1.15.3"
done
cat > "${TMP}/inv/group_vars/all/all.yml" <<'EOF'
loadbalancer_apiserver_localhost: true
EOF
ensure_env() {
    CLUSTER_CONF="${TMP}/cluster.conf" \
    CLUSTER_DEFAULTS_CONF="${DEFAULTS}" \
    OFFLINE_FILES_ROOT="${TMP}/offline" \
    KUBESPRAY_INV_DIR="${TMP}/inv" \
    CUBESTACK_RELEASE_AUTO=false \
    KUBESPRAY_PROFILE=none \
    SSH_USER=root \
    SSH_KEY_DIR="${TMP}/keys" SSH_KEY_NAME=fake_key \
    FAKE_CM_READY_FILE="${TMP}/ready" \
    PATH="${TMP}/bin:${PATH}" \
    bash "${ENSURE}" "$@"
}
out="$(ensure_env --check 2>&1)"; rc=$?
chk "--check 通过" "0" "${rc}"
chk_contains "--check 输出镜像数" "cert-manager 离线镜像就绪" "${out}"
rm -f "${imgdir}/harbor.isuanova.com_mirrors_quay.io_jetstack_cert-manager-webhook_v1.15.3.tar"
out="$(ensure_env --check 2>&1)"; rc=$?
chk "--check 缺镜像 rc=2" "2" "${rc}"
chk_contains "--check 点名缺失镜像" "cert-manager-webhook:v1.15.3" "${out}"
# 上游文件名 + mirror RepoTag 也兼容(安装时可反向补上游 tag)
make_cm_tar "${imgdir}/quay.io_jetstack_cert-manager-webhook_v1.15.3.tar" \
    "harbor.isuanova.com/mirrors/quay.io/jetstack/cert-manager-webhook:v1.15.3"
out="$(ensure_env --check 2>&1)"; rc=$?
chk "--check 接受上游名 tar" "0" "${rc}"
# 仅文件名匹配但归档 RepoTag 不符 → 必须拒绝(否则 ctr import 后 Pod 无可用 tag)
rm -f "${imgdir}/quay.io_jetstack_cert-manager-webhook_v1.15.3.tar"
make_cm_tar "${imgdir}/harbor.isuanova.com_mirrors_quay.io_jetstack_cert-manager-webhook_v1.15.3.tar" \
    "quay.io/jetstack/cert-manager-webhook:v1.15.4"
out="$(ensure_env --check 2>&1)"; rc=$?
chk "--check RepoTag 不符 rc=2" "2" "${rc}"
chk_contains "--check 点名缺失 RepoTag 镜像" "cert-manager-webhook:v1.15.3" "${out}"
out="$(CERT_MANAGER_ENABLED=false ensure_env --check 2>&1)"; rc=$?
chk "CERT_MANAGER_ENABLED=false 跳过" "0" "${rc}"
chk_contains "跳过提示" "跳过 cert-manager addon" "${out}"
# 恢复有效镜像供正式流程使用
make_cm_tar "${imgdir}/harbor.isuanova.com_mirrors_quay.io_jetstack_cert-manager-webhook_v1.15.3.tar" \
    "quay.io/jetstack/cert-manager-webhook:v1.15.3"

echo "== ④ 正式流程: 配置同步 → 预加载/apply → 等待就绪 =="
cat > "${TMP}/bin/ssh" <<'FAKE'
#!/bin/bash
cmd="$*"
case "${cmd}" in
    *"get crd "*)
        [ -f "${FAKE_CM_READY_FILE:?}" ] || exit 1
        exit 0 ;;
    *"get deploy "*"-o json"*)
        [ -f "${FAKE_CM_READY_FILE:?}" ] || exit 1
        printf '%s' '{"items":[
          {"metadata":{"name":"cert-manager"},"spec":{"replicas":1},"status":{"readyReplicas":1}},
          {"metadata":{"name":"cert-manager-cainjector"},"spec":{"replicas":1},"status":{"readyReplicas":1}},
          {"metadata":{"name":"cert-manager-webhook"},"spec":{"replicas":1},"status":{"readyReplicas":1}}
        ]}'
        exit 0 ;;
    *) exit 0 ;;
esac
FAKE
chmod +x "${TMP}/bin/ssh"
cat > "${TMP}/fake-offline.sh" <<'FAKE'
#!/bin/bash
{
    printf 'args=%s\n' "$*"
    printf 'PRELOAD=%s\n' "${CUBESTACK_PRELOAD_IMAGE_PATTERNS:-}"
    printf 'OFFLINE_FILES_DIR=%s\n' "${OFFLINE_FILES_DIR:-}"
    printf 'MIRROR_BASE=%s\n' "${CUBESTACK_CERT_MANAGER_MIRROR_BASE:-}"
} > "${FAKE_OFFLINE_DUMP:?}"
if [ "${FAKE_OFFLINE_MAKE_READY:-1}" = "1" ]; then : > "${FAKE_CM_READY_FILE:?}"; fi
exit "${FAKE_OFFLINE_RC:-0}"
FAKE
chmod +x "${TMP}/fake-offline.sh"
rm -f "${TMP}/ready"
# 预置陈旧 hosts.yml: ensure 必须按当前 NODES 重新生成, 不得沿用旧节点
printf 'kube_control_plane:\n  hosts:\n    stale-node:\n' > "${TMP}/inv/hosts.yml"
# 重置 addons.yml 为初始状态(保留 sync-kubespray-config 需要的 kube-vip 锚点)
printf 'cert_manager_enabled: false\n# Kube VIP\n' > "${addons}"
dump="${TMP}/offline-dump.txt"
out="$(CUBESTACK_CERT_MANAGER_OFFLINE_SCRIPT="${TMP}/fake-offline.sh" \
    FAKE_OFFLINE_DUMP="${dump}" FAKE_OFFLINE_MAKE_READY=1 \
    ensure_env 2>&1)"; rc=$?
chk "正式流程 rc=0" "0" "${rc}"
chk "调用 addon-cert-manager" "args=addon-cert-manager" "$(sed -n '1p' "${dump}" 2>/dev/null)"
chk "透传预加载模式 cert-manager" "PRELOAD=cert-manager" "$(sed -n '2p' "${dump}" 2>/dev/null)"
chk "透传 MIRROR_BASE 给 addon 流程" "MIRROR_BASE=harbor.isuanova.com/mirrors" "$(sed -n '4p' "${dump}" 2>/dev/null)"
chk_contains "hosts.yml 重新生成且含测试节点 m1" "    m1:" "$(cat "${TMP}/inv/hosts.yml" 2>/dev/null)"
chk_contains "hosts.yml 含节点地址" "ansible_host: 10.0.0.1" "$(cat "${TMP}/inv/hosts.yml" 2>/dev/null)"
chk_not_contains "hosts.yml 清除陈旧节点" "stale-node" "$(cat "${TMP}/inv/hosts.yml" 2>/dev/null)"
chk_contains "同步后 cert_manager_enabled=true" "cert_manager_enabled: true" "$(cat "${addons}")"
chk_contains "同步后含 placement 块" ">>> cubestack: cert-manager placement" "$(cat "${addons}")"
chk_contains "all.yml 写入 mirror 前缀" 'quay_image_repo: "harbor.isuanova.com/mirrors/quay.io"' "$(cat "${TMP}/inv/group_vars/all/all.yml")"
chk_contains "k8s-versions 写入 cert_manager_version" 'cert_manager_version: "1.15.3"' "$(cat "${TMP}/inv/group_vars/all/k8s-versions.yml")"
chk_contains "就绪提示" "cert-manager addon 就绪" "${out}"

echo "== ⑤ 等待就绪超时 rc=5 =="
rm -f "${TMP}/ready"
out="$(CUBESTACK_CERT_MANAGER_WAIT_SECONDS=1 CUBESTACK_CERT_MANAGER_OFFLINE_SCRIPT="${TMP}/fake-offline.sh" \
    FAKE_OFFLINE_DUMP="${TMP}/offline-dump2.txt" FAKE_OFFLINE_MAKE_READY=0 \
    ensure_env 2>&1)"; rc=$?
chk "超时 rc=5" "5" "${rc}"
chk_contains "超时提示" "未在 1s 内就绪" "${out}"

echo "== ⑥ 已就绪时跳过安装 =="
: > "${TMP}/ready"
rm -f "${TMP}/offline-dump3.txt"
out="$(CUBESTACK_CERT_MANAGER_OFFLINE_SCRIPT="${TMP}/fake-offline.sh" \
    FAKE_OFFLINE_DUMP="${TMP}/offline-dump3.txt" \
    ensure_env 2>&1)"; rc=$?
chk "已就绪 rc=0" "0" "${rc}"
chk "已就绪不调用 offline 脚本" "0" "$([ -f "${TMP}/offline-dump3.txt" ] && echo 1 || echo 0)"
chk_contains "已就绪提示" "已就绪" "${out}"

echo "---------------------------------------------"
[ "${fail}" = "0" ] && { echo "✅ cert-manager addon 回归通过"; exit 0; } || { echo "❌ cert-manager addon 回归失败"; exit 1; }
