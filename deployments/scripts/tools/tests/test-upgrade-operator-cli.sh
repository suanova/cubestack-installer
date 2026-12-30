#!/bin/bash
# test-upgrade-operator-cli.sh — --upgrade-operator / --check-upgrade 委托契约
#
# 解耦后 installer 不再实现 operator 预检/备份/检查: 只做参数与计划门禁、版本树解析、
# upgrade-contract v2 校验、导出 env, 然后:
#   · --upgrade-operator / --upgrade-dry-run → 版本树 deploy.sh(--upgrade-dry-run 直调;
#     正式升级经 platform_modules 适配层 --upgrade)
#   · --check-upgrade → 版本树 deploy.sh --check-upgrade(透传参数/JSON/退出码)
# 本测试用 fake release deploy.sh 断言参数、env 与退出码, 不依赖真实集群/root。
set -uo pipefail
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../../.." && pwd)"
DEPLOY="${REPO_ROOT}/deployments/scripts/deploy-cluster.sh"
TMP="$(mktemp -d)"; trap 'rm -rf "${TMP}"' EXIT
fail=0
chk() { if [ "$2" = "$3" ]; then echo "  ok  $1"; else echo "  FAIL $1: 期望[$3] 实际[$2]"; fail=1; fi; }
chk_contains() { if [[ "$3" == *"$2"* ]]; then echo "  ok  $1"; else echo "  FAIL $1: 未包含 [$2](输出: $3)"; fail=1; fi; }
chk_not_contains() { if [[ "$3" != *"$2"* ]]; then echo "  ok  $1"; else echo "  FAIL $1: 不应包含 [$2]"; fail=1; fi; }

TREE="${TMP}/tree"
OFFLINE="${TREE}/offline-files"
MODULES="${TREE}/modules"
mkdir -p "${MODULES}" "${OFFLINE}" "${TMP}/bin"
printf 'version=2\n' > "${MODULES}/upgrade-contract"
cat > "${OFFLINE}/release.env" <<'EOF'
RELEASE_VERSION=9.9.9
KUBESPRAY_VERSION=v2.32.0
CUBESTACK_AUTH_REALM=from-release-env
EOF

# fake release deploy.sh: dump 收到的参数/env, 按 FAKE_DEPLOY_RC 退出。
cat > "${MODULES}/deploy.sh" <<'EOS'
#!/bin/bash
# release 加载器会重新 source installer 传入的 CLUSTER_CONF; 测试替身同样重读后再断言。
if [ -n "${CLUSTER_CONF:-}" ] && [ -f "${CLUSTER_CONF}" ]; then
  source "${CLUSTER_CONF}"
fi
{
  printf 'args=%s\n' "$*"
  printf 'BACKUP_DIR=%s\n' "${CUBESTACK_UPGRADE_BACKUP_DIR:-}"
  printf 'TO=%s\n' "${CUBESTACK_UPGRADE_TO_VERSION:-}"
  printf 'ACCEPT_CROSS=%s\n' "${CUBESTACK_UPGRADE_ACCEPT_VERSION_CROSS:-<unset>}"
  printf 'STEPS=%s\n' "${CUBESTACK_PLATFORM_STEPS:-<unset>}"
  printf 'ACTION=%s\n' "${CUBESTACK_MODULE_ACTION:-}"
  printf 'OFFLINE=%s\n' "${CUBESTACK_OFFLINE_ROOT:-}"
  printf 'LOG_FILE=%s\n' "${LOG_FILE:-<unset>}"
  printf 'AUTH_URL=%s\n' "${CUBESTACK_AUTH_EXTERNAL_URL:-}"
  printf 'AUTH_PATH=%s\n' "${CUBESTACK_AUTH_GATEWAY_PATH:-}"
  printf 'AUTH_ISSUER=%s\n' "${CUBESTACK_AUTH_ISSUER:-}"
  printf 'AUTH_REALM=%s\n' "${CUBESTACK_AUTH_REALM:-}"
} > "${FAKE_DEPLOY_DUMP:?FAKE_DEPLOY_DUMP required}"
[ -n "${FAKE_ORDER_LOG:-}" ] && printf 'deploy\n' >> "${FAKE_ORDER_LOG}"
case " $* " in
  *" --check-upgrade-json "*) printf '{"status":"UPGRADE_AVAILABLE","exitCode":10}\n' ;;
esac
exit "${FAKE_DEPLOY_RC:-0}"
EOS
chmod +x "${MODULES}/deploy.sh"

cat > "${TMP}/cluster.conf" <<'EOF'
NODES=()
SSH_USER="root"
EOF
cat > "${TMP}/cluster-auth-literal.conf" <<'EOF'
NODES=()
SSH_USER="root"
CUBESTACK_AUTH_EXTERNAL_URL="https://auth.example.test/auth"
CUBESTACK_AUTH_REALM="literal-config-realm"
EOF

# fake id: need_root 看到 uid=0; 其他查询仍走真实 id。
REAL_ID="$(command -v id)"
cat > "${TMP}/bin/id" <<EOS
#!/bin/bash
if [ "\${1:-}" = "-u" ]; then echo 0; else exec "${REAL_ID}" "\$@"; fi
EOS
chmod +x "${TMP}/bin/id"
# fake kubectl: ensure_cluster_access 认为本地 kubeconfig 可用(测试不碰集群)。
cat > "${TMP}/bin/kubectl" <<'EOS'
#!/bin/bash
[ "${1:-}" = "get" ] && [ "${2:-}" = "nodes" ] && exit 0
exit 1
EOS
chmod +x "${TMP}/bin/kubectl"

dumpval() { sed -nE "s/^$1=//p" "${TMP}/dump.txt" 2>/dev/null | head -1; }

run_env() {  # 额外 env 由调用方通过环境传入; 这里只统一公共配置
    CLUSTER_CONF="${TEST_CLUSTER_CONF:-${TMP}/cluster.conf}" \
    CLUSTER_DEFAULTS_CONF="${REPO_ROOT}/deployments/config/cluster.defaults.conf" \
    CUBESTACK_PLATFORM_MODULES_DIR="${TEST_PLATFORM_MODULES_DIR:-${MODULES}}" \
    OFFLINE_FILES_ROOT="${OFFLINE}" CUBESTACK_OFFLINE_ROOT="${OFFLINE}" \
    KUBESPRAY_INV_DIR="${TMP}/inv" \
    CERT_MANAGER_ENABLED="${CERT_MANAGER_ENABLED:-false}" \
    FAKE_DEPLOY_DUMP="${TMP}/dump.txt" \
    bash "${DEPLOY}" "$@"
}
run() { run_env "$@"; }
# 需要过 need_root 的路径(dry-run / 正式升级): PATH 注入 fake id + kubectl。
run_priv() { PATH="${TMP}/bin:${PATH}" run_env "$@"; }

echo "== ① --upgrade-operator --list: 计划只有 platform_modules, 契约 v2 通过 =="
out="$(run --upgrade-operator --list 2>&1)"; rc=$?
chk "rc=0" "0" "${rc}"
chk_contains "计划含 platform_modules" "platform_modules" "${out}"
chk_not_contains "计划不含 k8s_deploy" "k8s_deploy" "${out}"
chk_not_contains "计划不含 ceph" " ceph " "${out}"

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

echo "== ④ 缺少版本树 modules/deploy.sh 时 rc=2 =="
out="$(CUBESTACK_PLATFORM_MODULES_DIR="${TMP}/missing" \
    OFFLINE_FILES_ROOT="${TMP}/no-tree/offline-files" CUBESTACK_OFFLINE_ROOT="${TMP}/no-tree/offline-files" \
    CLUSTER_CONF="${TMP}/cluster.conf" bash "${DEPLOY}" --upgrade-operator --list 2>&1)"; rc=$?
chk "缺 platform installer rc=2" "2" "${rc}"
chk_contains "缺 deploy.sh 提示" "modules/deploy.sh 不存在" "${out}"

echo "== ⑤ upgrade-contract 必须 version=2(缺失/旧版本 rc=2) =="
mv "${MODULES}/upgrade-contract" "${TMP}/upgrade-contract.bak"
out="$(run --upgrade-operator --list 2>&1)"; rc=$?
chk "契约缺失 rc=2" "2" "${rc}"
chk_contains "契约缺失提示" "upgrade 契约 v2" "${out}"
printf 'version=1\n' > "${MODULES}/upgrade-contract"
out="$(run --upgrade-operator --list 2>&1)"; rc=$?
chk "契约旧版本 rc=2" "2" "${rc}"
chk_contains "旧契约提示 version=2" "version=2" "${out}"
printf 'version=2\n' > "${MODULES}/upgrade-contract"

echo "== ⑥ --upgrade-dry-run 直调 release deploy.sh --upgrade-dry-run =="
: > "${TMP}/dump.txt"
out="$(FAKE_DEPLOY_RC=0 run_priv --upgrade-operator --upgrade-dry-run --no-verify-offline 2>&1)"; rc=$?
chk "dry-run rc=0" "0" "${rc}"
chk_contains "dry-run 参数" "--upgrade-dry-run" "$(dumpval args)"
chk_not_contains "dry-run 不传 --steps" "--steps" "$(dumpval args)"
chk "dry-run 备份目录已设置" "1" "$([ -n "$(dumpval BACKUP_DIR)" ] && echo 1 || echo 0)"
chk "dry-run TO 来自 release.env" "9.9.9" "$(dumpval TO)"
chk "dry-run action=upgrade" "upgrade" "$(dumpval ACTION)"
chk "dry-run 不把 installer LOG_FILE 传给 release" "<unset>" "$(dumpval LOG_FILE)"
chk_contains "dry-run 成功提示" "未做任何修改" "${out}"

echo "== ⑥-b dry-run 共用认证预检: 目标 release 必须声明 auth-contract =="
: > "${TMP}/dump.txt"
out="$(CUBESTACK_AUTH_ENABLED=true CERT_MANAGER_ENABLED=true \
    CUBESTACK_AUTH_EXTERNAL_URL=https://auth.example.test/auth \
    CUBESTACK_AUTH_REALM=cubestack \
    CUBESTACK_AUTH_PROXY_TRUSTED_ADDRESSES=10.0.0.0/8 \
    FAKE_DEPLOY_RC=0 run_priv --upgrade-operator --upgrade-dry-run --no-verify-offline 2>&1)"; rc=$?
chk "缺 auth-contract 时 dry-run rc=1" "1" "${rc}"
chk_contains "缺 auth-contract 有提示" "auth-contract" "${out}"
chk "缺 auth-contract 时不调用 release" "0" "$(wc -l < "${TMP}/dump.txt" | tr -d ' ')"

printf 'version=1\n' > "${MODULES}/auth-contract"
: > "${TMP}/dump.txt"
out="$(CUBESTACK_AUTH_ENABLED=true CERT_MANAGER_ENABLED=true \
    CUBESTACK_AUTH_EXTERNAL_URL=http://auth.example.test/auth \
    CUBESTACK_AUTH_REALM=cubestack \
    CUBESTACK_AUTH_PROXY_TRUSTED_ADDRESSES=10.0.0.0/8 \
    FAKE_DEPLOY_RC=0 run_priv --upgrade-operator --upgrade-dry-run --no-verify-offline 2>&1)"; rc=$?
chk "dry-run 非法 auth URL rc=1" "1" "${rc}"
chk_contains "dry-run 报 auth URL 错误" "https://" "${out}"
chk "dry-run 非法 auth 时不调用 release" "0" "$(wc -l < "${TMP}/dump.txt" | tr -d ' ')"

echo "== ⑦ dry-run 退出码透传(2/3/4/5) =="
for _rc in 2 3 4 5; do
    FAKE_DEPLOY_RC="${_rc}" run_priv --upgrade-operator --upgrade-dry-run --no-verify-offline >/dev/null 2>&1
    chk "dry-run rc=${_rc} 原样透传" "${_rc}" "$?"
done

echo "== ⑧ 正式升级经 platform_modules 适配层只传 --upgrade =="
: > "${TMP}/dump.txt"
out="$(CUBESTACK_OPERATOR_ENABLED=false FAKE_DEPLOY_RC=0 \
    run_priv --upgrade-operator --yes --no-verify-offline 2>&1)"; rc=$?
chk "upgrade rc=0" "0" "${rc}"
chk_contains "upgrade 参数只有 --upgrade" "--upgrade" "$(dumpval args)"
chk_not_contains "upgrade 不传 --steps(默认 plan 由 release 决定)" "--steps" "$(dumpval args)"
chk "upgrade action=upgrade" "upgrade" "$(dumpval ACTION)"
chk "upgrade TO 传递" "9.9.9" "$(dumpval TO)"

echo "== ⑨ CUBESTACK_PLATFORM_STEPS 显式有值才透传 --steps =="
: > "${TMP}/dump.txt"
CUBESTACK_PLATFORM_STEPS=upgrade_preflight FAKE_DEPLOY_RC=0 \
    run_priv --upgrade-operator --yes --no-verify-offline >/dev/null 2>&1; rc=$?
chk "upgrade + steps rc=0" "0" "${rc}"
chk_contains "显式 steps 透传" "--upgrade --steps upgrade_preflight" "$(dumpval args)"

echo "== ⑨b --accept-version-cross 透传 env =="
: > "${TMP}/dump.txt"
CUBESTACK_OPERATOR_ENABLED=false FAKE_DEPLOY_RC=0 \
    run_priv --upgrade-operator --yes --accept-version-cross --no-verify-offline >/dev/null 2>&1; rc=$?
chk "accept-version-cross rc=0" "0" "${rc}"
chk "accept-version-cross env" "true" "$(dumpval ACCEPT_CROSS)"

echo "== ⑩ --check-upgrade 委托 release(参数/JSON/退出码) =="
: > "${TMP}/dump.txt"
out_file="${TMP}/check.json"
out="$(FAKE_DEPLOY_RC=10 run --check-upgrade --check-upgrade-json --check-upgrade-output "${out_file}" 2>"${TMP}/err10")"; rc=$?
chk "check rc=10 透传" "10" "${rc}"
chk_contains "check 参数" "--check-upgrade" "$(dumpval args)"
chk_contains "check offline-root" "--offline-root ${OFFLINE}" "$(dumpval args)"
chk_contains "check namespace" "--namespace cubestack-system" "$(dumpval args)"
chk_contains "check json" "--check-upgrade-json" "$(dumpval args)"
chk_contains "check output" "--check-upgrade-output ${out_file}" "$(dumpval args)"
chk_contains "release stdout 透传" "UPGRADE_AVAILABLE" "${out}"
chk_not_contains "检查模式不传 upgrade dry-run" "--upgrade-dry-run" "$(dumpval args)"

echo "== ⑪ --check-upgrade --to-release / 退出码 2/3/5 =="
: > "${TMP}/dump.txt"
FAKE_DEPLOY_RC=2 run --check-upgrade --to-release 9.9.9 >/dev/null 2>&1; rc=$?
chk "check rc=2 透传" "2" "${rc}"
chk_contains "check --to-release 透传" "--to-release 9.9.9" "$(dumpval args)"
for _rc in 3 5; do
    FAKE_DEPLOY_RC="${_rc}" run --check-upgrade >/dev/null 2>&1
    chk "check rc=${_rc} 原样透传" "${_rc}" "$?"
done

echo "== ⑫ --check-upgrade 缺少目标版本树 deploy.sh → rc=2 =="
out="$(CUBESTACK_PLATFORM_MODULES_DIR="${TMP}/missing" \
    OFFLINE_FILES_ROOT="${TMP}/no-tree/offline-files" CUBESTACK_OFFLINE_ROOT="${TMP}/no-tree/offline-files" \
    CLUSTER_CONF="${TMP}/cluster.conf" bash "${DEPLOY}" --check-upgrade 2>&1)"; rc=$?
chk "check 缺 deploy.sh rc=2" "2" "${rc}"
chk_contains "check 缺树提示" "deploy.sh 不存在" "${out}"

echo "== ⑬ --check-upgrade 门禁(互斥/只读) =="
out="$(run --check-upgrade --fresh 2>&1)"; rc=$?
chk "--check-upgrade --fresh rc=1" "1" "${rc}"
chk_contains "--fresh 互斥提示" "互斥" "${out}"
out="$(run --check-upgrade --list 2>&1)"; rc=$?
chk "--check-upgrade --list rc=1" "1" "${rc}"
chk_contains "--list 拒绝提示" "不接受 --list" "${out}"
out="$(run --check-upgrade --steps verify 2>&1)"; rc=$?
chk "--check-upgrade --steps rc=1" "1" "${rc}"
out="$(run --check-upgrade --from-release 2.0.0 2>&1)"; rc=$?
chk "--from-release 已移除(未知参数) rc=1" "1" "${rc}"
chk_contains "--from-release 未知参数提示" "未知参数" "${out}"
out="$(run --check-upgrade --accept-version-cross 2>&1)"; rc=$?
chk "--check-upgrade --accept-version-cross rc=1" "1" "${rc}"
chk_contains "检查模式不接受版本跨度确认" "不接受 --accept-version-cross" "${out}"
out="$(run --check-upgrade --destroy-platform-data 2>&1)"; rc=$?
chk "--check-upgrade --destroy-platform-data rc=1" "1" "${rc}"

echo "== ⑭ installer 不再引用已迁移的预检/备份/检查工具 =="
chk "无 operator-upgrade-preflight" "0" "$(grep -c 'operator-upgrade-preflight' "${DEPLOY}" || true)"
chk "无 platform-backup.sh" "0" "$(grep -c 'platform-backup\.sh' "${DEPLOY}" || true)"
chk "无 operator-upgrade-check" "0" "$(grep -c 'operator-upgrade-check' "${DEPLOY}" || true)"
chk "预检/备份工具已从仓库删除" "0" \
    "$(ls "${REPO_ROOT}/deployments/scripts/tools/k8s/operator-upgrade-preflight.sh" \
         "${REPO_ROOT}/deployments/scripts/tools/k8s/platform-backup.sh" \
         "${REPO_ROOT}/deployments/scripts/tools/k8s/operator-upgrade-check.sh" 2>/dev/null | wc -l | tr -d ' ')"

echo "== ⑮ --check-upgrade --release: 显式目标树优先于 CUBESTACK_PLATFORM_MODULES_DIR =="
mkdir -p "${TMP}/rel/v1/modules" "${TMP}/rel/v1/offline-files" "${TMP}/other"
printf 'version=2\n' > "${TMP}/rel/v1/modules/upgrade-contract"
printf '#!/bin/bash\necho TARGET-TREE\n' > "${TMP}/rel/v1/modules/deploy.sh"
printf '#!/bin/bash\necho OTHER-TREE\n' > "${TMP}/other/deploy.sh"
out="$(CLUSTER_CONF="${TMP}/cluster.conf" \
    CLUSTER_DEFAULTS_CONF="${REPO_ROOT}/deployments/config/cluster.defaults.conf" \
    CUBESTACK_PLATFORM_MODULES_DIR="${TMP}/other" CUBESTACK_RELEASE_ROOT="${TMP}/rel" \
    OFFLINE_FILES_ROOT="${TMP}/none" CUBESTACK_OFFLINE_ROOT="${TMP}/none" \
    bash "${DEPLOY}" --check-upgrade --release v1 2>&1)"; rc=$?
chk "显式目标树 rc=0" "0" "${rc}"
chk_contains "显式目标树被执行" "TARGET-TREE" "${out}"
chk_not_contains "不回退到 CUBESTACK_PLATFORM_MODULES_DIR" "OTHER-TREE" "${out}"

echo "== ⑯ --check-upgrade: cluster.conf 的旧 release 不得在 load_config 中阻断(PR#237) =="
cat > "${TMP}/cluster-old.conf" <<'EOF'
NODES=()
CUBESTACK_RELEASE=old-removed
EOF
# (a) CLI --release 优先: cluster.conf 指向已删除的旧树也不影响本次目标树执行。
out="$(CLUSTER_CONF="${TMP}/cluster-old.conf" \
    CLUSTER_DEFAULTS_CONF="${REPO_ROOT}/deployments/config/cluster.defaults.conf" \
    CUBESTACK_PLATFORM_MODULES_DIR="${TMP}/other" CUBESTACK_RELEASE_ROOT="${TMP}/rel" \
    OFFLINE_FILES_ROOT="${TMP}/none" CUBESTACK_OFFLINE_ROOT="${TMP}/none" \
    bash "${DEPLOY}" --check-upgrade --release v1 2>&1)"; rc=$?
chk "旧 release + --release 目标树 rc=0" "0" "${rc}"
chk_contains "执行 CLI 目标树" "TARGET-TREE" "${out}"
chk_not_contains "不回退到 CUBESTACK_PLATFORM_MODULES_DIR" "OTHER-TREE" "${out}"
# (b) 无 --release: 使用 cluster.conf 的 release; 树缺失 → 检查契约 rc=2(而非 load_config exit 1)。
out="$(CLUSTER_CONF="${TMP}/cluster-old.conf" \
    CLUSTER_DEFAULTS_CONF="${REPO_ROOT}/deployments/config/cluster.defaults.conf" \
    CUBESTACK_PLATFORM_MODULES_DIR= CUBESTACK_RELEASE_ROOT="${TMP}/absent-root" \
    bash "${DEPLOY}" --check-upgrade --check-upgrade-json 2>&1)"; rc=$?
chk "配置 release 树缺失 rc=2(检查契约)" "2" "${rc}"
chk_contains "提示 deploy.sh 不存在" "deploy.sh 不存在" "${out}"
chk_not_contains "不得出现 load_config 的 release 校验退出" "未找到发布版本" "${out}"

echo "== ⑰ 2.2 升级前置: dry-run 只读校验 cert-manager 离线三镜像 =="
imgdir="${OFFLINE}/kubespray/v2.32.0/images"; mkdir -p "${imgdir}"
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
    make_cm_tar "${imgdir}/harbor.isuanova.com_mirrors_quay.io_jetstack_cert-manager-${c}_v1.15.3.tar" \
        "quay.io/jetstack/cert-manager-${c}:v1.15.3"
done
: > "${TMP}/dump.txt"
out="$(CERT_MANAGER_ENABLED=true FAKE_DEPLOY_RC=0 run_priv --upgrade-operator --upgrade-dry-run --no-verify-offline 2>&1)"; rc=$?
chk "dry-run + 三镜像在位 rc=0" "0" "${rc}"
chk_contains "dry-run 仍委托 release" "--upgrade-dry-run" "$(dumpval args)"
: > "${TMP}/dump.txt"
out="$(TEST_CLUSTER_CONF="${TMP}/cluster-auth-literal.conf" CUBESTACK_RELEASE_AUTO=false \
    CUBESTACK_AUTH_ENABLED=true CERT_MANAGER_ENABLED=true \
    CUBESTACK_AUTH_EXTERNAL_URL=https://auth.example.test/auth \
    CUBESTACK_AUTH_REALM=from-env-realm \
    CUBESTACK_AUTH_PROXY_TRUSTED_ADDRESSES=10.0.0.0/8 \
    FAKE_DEPLOY_RC=0 run_priv --upgrade-operator --upgrade-dry-run --no-verify-offline 2>&1)"; rc=$?
chk "dry-run auth + contract + 三镜像在位 rc=0" "0" "${rc}"
chk_contains "dry-run auth 仍委托 release" "--upgrade-dry-run" "$(dumpval args)"
chk "dry-run 下游 URL 与正式升级同源" "https://auth.example.test/auth" "$(dumpval AUTH_URL)"
chk "dry-run 下游 path 与正式升级同源" "/auth" "$(dumpval AUTH_PATH)"
chk "dry-run 下游 realm 来自 release.env" "from-release-env" "$(dumpval AUTH_REALM)"
chk "dry-run 下游 issuer 来自 release.env" "https://auth.example.test/auth/realms/from-release-env" "$(dumpval AUTH_ISSUER)"

rel_modules="$(python3 -c 'import os,sys; print(os.path.relpath(sys.argv[1], sys.argv[2]))' "${MODULES}" "$PWD")"
: > "${TMP}/dump.txt"
out="$(TEST_PLATFORM_MODULES_DIR="${rel_modules}" \
    TEST_CLUSTER_CONF="${TMP}/cluster-auth-literal.conf" \
    CUBESTACK_RELEASE_AUTO=false CUBESTACK_AUTH_ENABLED=true CERT_MANAGER_ENABLED=true \
    CUBESTACK_AUTH_EXTERNAL_URL=https://auth.example.test/auth \
    CUBESTACK_AUTH_REALM=from-env-realm \
    CUBESTACK_AUTH_PROXY_TRUSTED_ADDRESSES=10.0.0.0/8 \
    FAKE_DEPLOY_RC=0 run_priv --upgrade-operator --upgrade-dry-run --no-verify-offline 2>&1)"; rc=$?
chk "dry-run relative modules path rc=0" "0" "${rc}"
chk_contains "dry-run relative modules path delegates release" "--upgrade-dry-run" "$(dumpval args)"
chk "dry-run relative modules path downstream realm" "from-release-env" "$(dumpval AUTH_REALM)"
rm -f "${imgdir}/harbor.isuanova.com_mirrors_quay.io_jetstack_cert-manager-webhook_v1.15.3.tar"
# 大写 CERT_MANAGER_ENABLED 必须被 load_config 归一后触发同一 dry-run 预检
out="$(CERT_MANAGER_ENABLED=TRUE FAKE_DEPLOY_RC=0 run_priv --upgrade-operator --upgrade-dry-run --no-verify-offline 2>&1)"; rc=$?
chk "dry-run 缺镜像 rc=2 (CERT_MANAGER_ENABLED=TRUE)" "2" "${rc}"
chk_contains "dry-run 报 cert-manager 缺失" "cert-manager" "${out}"
cat > "${TMP}/cluster-cm-upper.conf" <<'EOF'
NODES=()
SSH_USER="root"
CERT_MANAGER_ENABLED=TRUE
EOF
out="$(TEST_CLUSTER_CONF="${TMP}/cluster-cm-upper.conf" FAKE_DEPLOY_RC=0 \
    run_priv --upgrade-operator --upgrade-dry-run --no-verify-offline 2>&1)"; rc=$?
chk "dry-run cluster.conf 字面量 TRUE rc=2" "2" "${rc}"
chk_contains "dry-run cluster.conf 字面量 TRUE 仍做 cert-manager 预检" "cert-manager" "${out}"
make_cm_tar "${imgdir}/harbor.isuanova.com_mirrors_quay.io_jetstack_cert-manager-webhook_v1.15.3.tar" \
    "quay.io/jetstack/cert-manager-webhook:v1.15.3"

echo "== ⑱ 2.2 正式升级: cert-manager addon 先于 release operator 升级 =="
mkdir -p "${TMP}/inv/group_vars/k8s_cluster" "${TMP}/inv/group_vars/all"
# Kube VIP 锚点: ensure-cert-manager-addon 会跑 gen-inventory → sync-kubespray-config
printf 'cert_manager_enabled: false\n# Kube VIP\n' > "${TMP}/inv/group_vars/k8s_cluster/addons.yml"
printf 'loadbalancer_apiserver_localhost: true\n' > "${TMP}/inv/group_vars/all/all.yml"
cat > "${TMP}/cluster.conf" <<'EOF'
NODES=("master,m1,10.0.0.1,root,-")
SSH_USER="root"
KUBESPRAY_PROFILE="none"
EOF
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
[ -n "${FAKE_ORDER_LOG:-}" ] && printf 'cert-manager-addon\n' >> "${FAKE_ORDER_LOG}"
: > "${FAKE_CM_READY_FILE:?}"
exit 0
FAKE
chmod +x "${TMP}/fake-offline.sh"
# 配置字面量(非环境变量)也必须触发 cert-manager; 认证关闭时也不能被重载绕过。
cat > "${TMP}/cluster-formal-upper.conf" <<'EOF'
NODES=("master,m1,10.0.0.1,root,-")
SSH_USER="root"
KUBESPRAY_PROFILE="none"
CERT_MANAGER_ENABLED=TRUE
EOF
: > "${TMP}/dump.txt"; : > "${TMP}/order.log"; rm -f "${TMP}/cm.ready"
out="$(TEST_CLUSTER_CONF="${TMP}/cluster-formal-upper.conf" FAKE_DEPLOY_RC=0 \
    CUBESTACK_CERT_MANAGER_OFFLINE_SCRIPT="${TMP}/fake-offline.sh" \
    FAKE_CM_READY_FILE="${TMP}/cm.ready" FAKE_ORDER_LOG="${TMP}/order.log" \
    run_priv --upgrade-operator --yes --no-verify-offline 2>&1)"; rc=$?
chk "正式升级 cluster.conf 字面量 TRUE rc=0" "0" "${rc}"
chk "正式升级 cluster.conf 字面量 TRUE 仍做 cert-manager 前置" "cert-manager-addon deploy" \
    "$(tr '\n' ' ' < "${TMP}/order.log" | sed 's/ $//')"

: > "${TMP}/dump.txt"; : > "${TMP}/order.log"; rm -f "${TMP}/cm.ready"
out="$(CERT_MANAGER_ENABLED=true CUBESTACK_AUTH_ENABLED=true \
    CUBESTACK_AUTH_EXTERNAL_URL=https://auth.example.test/auth \
    CUBESTACK_AUTH_REALM=from-env-realm \
    CUBESTACK_AUTH_PROXY_TRUSTED_ADDRESSES=10.0.0.0/8 \
    FAKE_DEPLOY_RC=0 \
    CUBESTACK_CERT_MANAGER_OFFLINE_SCRIPT="${TMP}/fake-offline.sh" \
    FAKE_CM_READY_FILE="${TMP}/cm.ready" FAKE_ORDER_LOG="${TMP}/order.log" \
    run_priv --upgrade-operator --yes --no-verify-offline 2>&1)"; rc=$?
chk "正式升级 rc=0" "0" "${rc}"
chk_contains "release 升级已执行" "--upgrade" "$(dumpval args)"
chk "cert-manager addon 先于 release operator 升级" "cert-manager-addon deploy" "$(tr '\n' ' ' < "${TMP}/order.log" | sed 's/ $//')"
chk_contains "addons.yml 已启用 cert-manager" "cert_manager_enabled: true" "$(cat "${TMP}/inv/group_vars/k8s_cluster/addons.yml")"
chk "正式升级下游 URL" "https://auth.example.test/auth" "$(dumpval AUTH_URL)"
chk "正式升级下游 path" "/auth" "$(dumpval AUTH_PATH)"
chk "正式升级下游 realm 来自 release.env" "from-release-env" "$(dumpval AUTH_REALM)"
chk "正式升级下游 issuer 来自 release.env" "https://auth.example.test/auth/realms/from-release-env" "$(dumpval AUTH_ISSUER)"

exit "${fail}"
