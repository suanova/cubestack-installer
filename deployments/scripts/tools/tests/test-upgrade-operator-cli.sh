#!/bin/bash
# test-upgrade-operator-cli.sh — --upgrade-operator 参数/计划门禁
set -uo pipefail
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../../.." && pwd)"
DEPLOY="${REPO_ROOT}/deployments/scripts/deploy-cluster.sh"
TMP="$(mktemp -d)"; trap 'rm -rf "${TMP}"' EXIT
fail=0
chk() { if [ "$2" = "$3" ]; then echo "  ok  $1"; else echo "  FAIL $1: 期望[$3] 实际[$2]"; fail=1; fi; }
chk_contains() { if [[ "$3" == *"$2"* ]]; then echo "  ok  $1"; else echo "  FAIL $1: 未包含 [$2]"; fail=1; fi; }
chk_not_contains() { if [[ "$3" != *"$2"* ]]; then echo "  ok  $1"; else echo "  FAIL $1: 不应包含 [$2]"; fail=1; fi; }

mkdir -p "${TMP}/platform/config" "${TMP}/offline"
cat > "${TMP}/platform/deploy.sh" <<'EOF'
#!/bin/bash
exit 0
EOF
chmod +x "${TMP}/platform/deploy.sh"
cat > "${TMP}/offline/release.env" <<'EOF'
RELEASE_VERSION=9.9.9
KUBESPRAY_VERSION=v2.32.0
EOF
cat > "${TMP}/cluster.conf" <<'EOF'
NODES=()
SSH_USER="root"
EOF

run() {
    CLUSTER_CONF="${TMP}/cluster.conf" \
    CLUSTER_DEFAULTS_CONF="${REPO_ROOT}/deployments/config/cluster.defaults.conf" \
    CUBESTACK_PLATFORM_MODULES_DIR="${TMP}/platform" \
    OFFLINE_FILES_ROOT="${TMP}/offline" CUBESTACK_OFFLINE_ROOT="${TMP}/offline" \
    CUBESTACK_OPERATOR_ENABLED=true \
    bash "${DEPLOY}" "$@"
}

echo "== ① --upgrade-operator --list: 计划只有 platform_modules =="
out="$(run --upgrade-operator --list 2>&1)"; rc=$?
chk "rc=0" "0" "${rc}"
chk_contains "计划含 platform_modules" "platform_modules" "${out}"
chk_not_contains "计划不含 k8s_deploy" "k8s_deploy" "${out}"
chk_not_contains "计划不含 ceph" " ceph " "${out}"
chk_not_contains "list 不含 Ceph 提示" "Ceph(ceph/ceph_csi)将启用" "${out}"
chk_not_contains "list 不含未部署组件" "本次未部署的组件" "${out}"

echo "== ② 与 --fresh / --with-k8s / --with-scale 互斥 =="
out="$(run --upgrade-operator --fresh --list 2>&1)"; rc=$?
chk "--fresh rc=1" "1" "${rc}"
chk_contains "--fresh 报错" "互斥" "${out}"
out="$(run --upgrade-operator --with-k8s --list 2>&1)"; rc=$?
chk "--with-k8s rc=1" "1" "${rc}"
out="$(run --upgrade-operator --with-scale --list 2>&1)"; rc=$?
chk "--with-scale rc=1" "1" "${rc}"

echo "== ③ --steps 只允许 platform_modules =="
out="$(run --upgrade-operator --steps k8s_deploy --list 2>&1)"; rc=$?
chk "非法 --steps rc=1" "1" "${rc}"
chk_contains "非法 --steps 报错" "只允许 --steps platform_modules" "${out}"
out="$(run --upgrade-operator --steps platform_modules --list 2>&1)"; rc=$?
chk "合法 --steps rc=0" "0" "${rc}"

echo "== ④ 缺少版本树 platform installer 时 rc=2 =="
out="$(CUBESTACK_PLATFORM_MODULES_DIR="${TMP}/missing" \
    CLUSTER_CONF="${TMP}/cluster.conf" \
    OFFLINE_FILES_ROOT="${TMP}/offline" CUBESTACK_OFFLINE_ROOT="${TMP}/offline" \
    bash "${DEPLOY}" --upgrade-operator --list 2>&1)"; rc=$?
chk "缺 platform installer rc=2" "2" "${rc}"
chk_contains "缺 platform installer 提示" "需要版本树私有安装器" "${out}"

echo "== ⑤ 退出码透传挂点 =="
grep -q 'return "${rc}"' "${REPO_ROOT}/deployments/scripts/lib-module.sh" \
    && echo "  ok  lib-module run_module 透传 rc" \
    || { echo "  FAIL lib-module 未透传模块 rc"; fail=1; }
grep -q 'exit "${FAILED_RC}"' "${REPO_ROOT}/deployments/scripts/deploy-cluster.sh" \
    && echo "  ok  deploy-cluster 透传 FAILED_RC" \
    || { echo "  FAIL deploy-cluster 未透传 FAILED_RC"; fail=1; }
out="$(grep -q '2|3|4|5) exit "${FAILED_RC}"' "${REPO_ROOT}/deployments/scripts/deploy-cluster.sh" \
    && echo yes || echo no)"; chk "FAILED_RC 仅透传 2-5" "yes" "${out}"

echo "== ⑥ 计划含 Ceph 才进入部署前确认(升级模式跳过) =="
grep -qF '[ "${CEPH_MODE:-internal}" != "none" ] && [ "${_ceph_plan_relevant}" = "1" ]' "${DEPLOY}" \
    && echo "  ok  Ceph 确认块按计划相关性守卫" \
    || { echo "  FAIL Ceph 确认块未按计划相关性守卫"; fail=1; }
out="$(CEPH_MODE=external run --upgrade-operator --list 2>&1)"; rc=$?
chk "CEPH_MODE=external 升级 --list rc=0" "0" "${rc}"
chk_not_contains "无外部 Ceph 确认横幅" "接入外部已有 Ceph 集群" "${out}"
chk_not_contains "无 Ceph 继续确认" "继续部署?" "${out}"

echo "== ⑦ 升级预检/备份在集群接入引导之后 =="
_pf_line="$(grep -n 'operator-upgrade-preflight.sh' "${DEPLOY}" | head -1 | cut -d: -f1)"
_ea_line="$(grep -n 'ensure_cluster_access || exit 1' "${DEPLOY}" | head -1 | cut -d: -f1)"
if [ -n "${_pf_line}" ] && [ -n "${_ea_line}" ] && [ "${_pf_line}" -gt "${_ea_line}" ]; then
    echo "  ok  预检块位于 ensure_cluster_access 之后"
else
    echo "  FAIL 预检块应在 ensure_cluster_access 之后(pf=${_pf_line:-?} ea=${_ea_line:-?})"; fail=1
fi

echo "== ⑧ --check-upgrade 只读检查门禁(与部署/计划选择互斥) =="
out="$(run --check-upgrade --fresh 2>&1)"; rc=$?
chk "--check-upgrade --fresh rc=1" "1" "${rc}"
chk_contains "--fresh 互斥提示" "互斥" "${out}"
out="$(run --check-upgrade --list 2>&1)"; rc=$?
chk "--check-upgrade --list rc=1" "1" "${rc}"
chk_contains "--list 拒绝提示" "不接受 --list" "${out}"
out="$(run --check-upgrade --list-steps 2>&1)"; rc=$?
chk "--check-upgrade --list-steps rc=1" "1" "${rc}"
out="$(run --check-upgrade --steps verify 2>&1)"; rc=$?
chk "--check-upgrade --steps rc=1" "1" "${rc}"
chk_contains "--steps 拒绝提示" "不接受 --steps" "${out}"
out="$(run --check-upgrade --enable metax_gpu 2>&1)"; rc=$?
chk "--check-upgrade --enable rc=1" "1" "${rc}"
out="$(run --check-upgrade --from-release 2.0.0 2>&1)"; rc=$?
chk "--check-upgrade --from-release rc=1" "1" "${rc}"
chk_contains "--from-release 拒绝提示" "不接受 --from-release" "${out}"
out="$(run --check-upgrade --destroy-platform-data 2>&1)"; rc=$?
chk "--check-upgrade --destroy-platform-data rc=1" "1" "${rc}"

exit "${fail}"
