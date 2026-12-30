#!/bin/bash
# ============================================================
# test-auth-config.sh — Operator-managed auth installer input preflight
#
# Covers:
#   ① local Python validator: URL/realm/proxy address normalization and rejection
#   ② shell auth_validate_config: flag gating, operator/cert-manager requirements,
#      legacy KEYCLOAK_ENABLED conflict, derived gateway path + issuer exports
#
# 用法: bash deployments/scripts/tools/tests/test-auth-config.sh
# ============================================================
set -uo pipefail
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../../.." && pwd)"
HELPER="${REPO_ROOT}/deployments/scripts/tools/k8s/validate-auth-config.py"
TMP="$(mktemp -d)"; trap 'rm -rf "${TMP}"' EXIT
fail=0
chk() { if [ "$2" = "$3" ]; then echo "  ok  $1"; else echo "  FAIL $1: 期望[$3] 实际[$2]"; fail=1; fi; }
chk_contains() { if [[ "$3" == *"$2"* ]]; then echo "  ok  $1"; else echo "  FAIL $1: 未包含 [$2] 输出[$3]"; fail=1; fi; }

run_helper() {  # run_helper <args...>
    python3 "${HELPER}" "$@" 2>&1
}

run_shell() {  # run_shell <env assignment...>
    local out rc
    out="$(env -i PATH="${PATH}" HOME="${HOME}" "$@" bash -c '
        set -uo pipefail
        source "$1/deployments/scripts/lib-common.sh"
        auth_validate_config
        rc=$?
        if [ "${CUBESTACK_AUTH_ENABLED:-false}" = "true" ] && [ "${rc}" = "0" ]; then
            printf "AUTH_URL=%s\n" "${CUBESTACK_AUTH_EXTERNAL_URL:-}"
            printf "AUTH_PATH=%s\n" "${CUBESTACK_AUTH_GATEWAY_PATH:-}"
            printf "AUTH_ISSUER=%s\n" "${CUBESTACK_AUTH_ISSUER:-}"
            printf "AUTH_REALM=%s\n" "${CUBESTACK_AUTH_REALM:-}"
        fi
        exit "${rc}"
    ' _ "${REPO_ROOT}" 2>&1)"
    rc=$?
    printf '%s\n' "${out}"
    return "${rc}"
}

echo "== ① validator: valid inputs =="
out="$(run_helper --url https://auth.example.test/auth --realm cubestack \
    --proxy-trusted-addresses '10.0.0.0/8, fd00::/8, 10.0.0.10')"; rc=$?
chk "valid IPv4/IPv6 list rc" "0" "${rc}"
chk_contains "canonical URL" "https://auth.example.test/auth" "${out}"
chk_contains "gateway path derived" "/auth" "${out}"
chk_contains "issuer derived" "https://auth.example.test/auth/realms/cubestack" "${out}"

out="$(run_helper --url 'https://auth.example.test:8443/auth/' --realm 'example-realm_1' \
    --proxy-trusted-addresses '10.0.0.1')"; rc=$?
chk "trailing slash + port accepted" "0" "${rc}"
chk_contains "trailing slash canonicalized" $'https://auth.example.test:8443/auth\t/auth' "${out}"

out="$(run_helper --url https://Auth.Example.test/auth --realm cubestack \
    --proxy-trusted-addresses 10.0.0.0/8)"; rc=$?
chk "uppercase host accepted" "0" "${rc}"
chk_contains "uppercase host canonicalized" "https://auth.example.test/auth" "${out}"

out="$(run_helper --url 'https://[2001:db8::1]:8443/auth' --realm cubestack \
    --proxy-trusted-addresses 10.0.0.0/8)"; rc=$?
chk "IPv6 URL with port accepted" "0" "${rc}"
chk_contains "IPv6 URL canonicalized" "https://[2001:db8::1]:8443/auth" "${out}"

echo "== ② validator: rejects unsafe/incomplete auth inputs =="
for pair in \
    "http URL|--url http://auth.example.test/auth --realm cubestack --proxy-trusted-addresses 10.0.0.0/8" \
    "internal Service URL|--url https://keycloak.cubestack-auth.svc.cluster.local/auth --realm cubestack --proxy-trusted-addresses 10.0.0.0/8" \
    "cluster-local URL|--url https://auth.cluster.local/auth --realm cubestack --proxy-trusted-addresses 10.0.0.0/8" \
    "percent-encoded path|--url https://auth.example.test/%61uth --realm cubestack --proxy-trusted-addresses 10.0.0.0/8" \
    "missing gateway path|--url https://auth.example.test --realm cubestack --proxy-trusted-addresses 10.0.0.0/8" \
    "root gateway path|--url https://auth.example.test/ --realm cubestack --proxy-trusted-addresses 10.0.0.0/8" \
    "double trailing slash|--url https://auth.example.test/auth// --realm cubestack --proxy-trusted-addresses 10.0.0.0/8" \
    "triple slash|--url https://auth.example.test/// --realm cubestack --proxy-trusted-addresses 10.0.0.0/8" \
    "query|--url 'https://auth.example.test/auth?x=1' --realm cubestack --proxy-trusted-addresses 10.0.0.0/8" \
    "bad realm|--url https://auth.example.test/auth --realm 'bad/realm' --proxy-trusted-addresses 10.0.0.0/8" \
    "empty proxy list|--url https://auth.example.test/auth --realm cubestack --proxy-trusted-addresses ''" \
    "hostname proxy|--url https://auth.example.test/auth --realm cubestack --proxy-trusted-addresses gateway.example.test" \
    "port proxy|--url https://auth.example.test/auth --realm cubestack --proxy-trusted-addresses 10.0.0.1:5000" \
    "zero port|--url https://auth.example.test:0/auth --realm cubestack --proxy-trusted-addresses 10.0.0.0/8" \
    "empty port|--url https://auth.example.test:/auth --realm cubestack --proxy-trusted-addresses 10.0.0.0/8" \
    "IPv6 authority trailing garbage|--url 'https://[2001:db8::1]extra/auth' --realm cubestack --proxy-trusted-addresses 10.0.0.0/8" \
    "netmask proxy|--url https://auth.example.test/auth --realm cubestack --proxy-trusted-addresses 10.0.0.0/255.255.255.0" \
    "IPv6 zone proxy|--url https://auth.example.test/auth --realm cubestack --proxy-trusted-addresses fe80::1%eth0" \
    "all IPv4|--url https://auth.example.test/auth --realm cubestack --proxy-trusted-addresses 0.0.0.0/0" \
    "non-canonical IPv4 prefix|--url https://auth.example.test/auth --realm cubestack --proxy-trusted-addresses 0.0.0.1/1" \
    "all IPv6|--url https://auth.example.test/auth --realm cubestack --proxy-trusted-addresses ::/0" \
    "non-canonical IPv6 prefix|--url https://auth.example.test/auth --realm cubestack --proxy-trusted-addresses ::1/1" \
    "aggregate IPv4 example|--url https://auth.example.test/auth --realm cubestack --proxy-trusted-addresses '0.0.0.0/1,128.0.0.0/1'"; do # secret-scan: allow
    desc="${pair%%|*}"; args="${pair#*|}"
    eval "set -- ${args}"
    out="$(run_helper "$@")"; rc=$?
    chk "${desc} rejected" "1" "${rc}"
done

echo "== ③ shell wrapper: disabled = no-op =="
out="$(run_shell CUBESTACK_AUTH_ENABLED=false)"; rc=$?
chk "disabled auth ignored" "0" "${rc}"

echo "== ④ shell wrapper: enabled, valid inputs, derived exports =="
out="$(run_shell \
    CUBESTACK_AUTH_ENABLED=true \
    CUBESTACK_OPERATOR_ENABLED=true \
    CERT_MANAGER_ENABLED=true \
    CUBESTACK_AUTH_EXTERNAL_URL=https://auth.example.test/auth \
    CUBESTACK_AUTH_REALM=cubestack \
    CUBESTACK_AUTH_PROXY_TRUSTED_ADDRESSES=10.0.0.0/8)"; rc=$?
chk "valid auth config" "0" "${rc}"
chk_contains "derived URL export" "AUTH_URL=https://auth.example.test/auth" "${out}"
chk_contains "derived path export" "AUTH_PATH=/auth" "${out}"
chk_contains "derived issuer export" "AUTH_ISSUER=https://auth.example.test/auth/realms/cubestack" "${out}"

out="$(run_shell \
    CUBESTACK_AUTH_ENABLED=true \
    CUBESTACK_OPERATOR_ENABLED=true \
    CERT_MANAGER_ENABLED=true \
    CUBESTACK_AUTH_EXTERNAL_URL=https://auth.example.test/auth \
    CUBESTACK_AUTH_PROXY_TRUSTED_ADDRESSES=10.0.0.0/8)"; rc=$?
chk "realm omitted uses default" "0" "${rc}"
chk_contains "default realm is cubestack" "AUTH_REALM=cubestack" "${out}"
chk_contains "default realm issuer" "AUTH_ISSUER=https://auth.example.test/auth/realms/cubestack" "${out}"

echo "== ⑤ shell wrapper: dependency and conflict guards =="
out="$(run_shell \
    CUBESTACK_AUTH_ENABLED=true \
    CUBESTACK_OPERATOR_ENABLED=false \
    CERT_MANAGER_ENABLED=true \
    CUBESTACK_AUTH_EXTERNAL_URL=https://auth.example.test/auth \
    CUBESTACK_AUTH_REALM=cubestack \
    CUBESTACK_AUTH_PROXY_TRUSTED_ADDRESSES=10.0.0.0/8)"; rc=$?
chk "operator disabled rejected" "1" "${rc}"

out="$(run_shell \
    CUBESTACK_AUTH_ENABLED=true \
    CUBESTACK_OPERATOR_ENABLED=true \
    CERT_MANAGER_ENABLED=false \
    CUBESTACK_AUTH_EXTERNAL_URL=https://auth.example.test/auth \
    CUBESTACK_AUTH_REALM=cubestack \
    CUBESTACK_AUTH_PROXY_TRUSTED_ADDRESSES=10.0.0.0/8)"; rc=$?
chk "cert-manager disabled rejected" "1" "${rc}"

out="$(run_shell \
    CUBESTACK_AUTH_ENABLED=true \
    CUBESTACK_OPERATOR_ENABLED=true \
    CERT_MANAGER_ENABLED=true \
    KEYCLOAK_ENABLED=true \
    CUBESTACK_AUTH_EXTERNAL_URL=https://auth.example.test/auth \
    CUBESTACK_AUTH_REALM=cubestack \
    CUBESTACK_AUTH_PROXY_TRUSTED_ADDRESSES=10.0.0.0/8)"; rc=$?
chk "legacy KEYCLOAK_ENABLED conflict rejected" "1" "${rc}"

out="$(run_shell \
    CUBESTACK_AUTH_ENABLED=true \
    CUBESTACK_OPERATOR_ENABLED=true \
    CERT_MANAGER_ENABLED=true \
    KEYCLOAK_ENABLED=TRUE \
    CUBESTACK_AUTH_EXTERNAL_URL=https://auth.example.test/auth \
    CUBESTACK_AUTH_REALM=cubestack \
    CUBESTACK_AUTH_PROXY_TRUSTED_ADDRESSES=10.0.0.0/8)"; rc=$?
chk "legacy KEYCLOAK_ENABLED=TRUE conflict rejected" "1" "${rc}"

out="$(run_shell CUBESTACK_AUTH_ENABLED=sometimes)"; rc=$?
chk "invalid auth switch rejected" "1" "${rc}"

echo "== ⑥ legacy Keycloak stub only rejects when both paths are enabled =="
stub="${REPO_ROOT}/deployments/scripts/modules/03_addon/11_keycloak.sh"
if grep -q 'CUBESTACK_AUTH_ENABLED' "${stub}" && grep -q '互斥' "${stub}"; then
    echo "  ok  stub carries the operator-managed auth conflict guard"
else
    echo "  FAIL  stub is missing the operator-managed auth conflict guard"; fail=1
fi

cat > "${TMP}/stub.conf" <<'EOF'
NODES=("master,m1,10.0.0.1,ubuntu,p")
EOF
out="$(env -i PATH="${PATH}" HOME="${HOME}" \
    CLUSTER_CONF="${TMP}/stub.conf" \
    CUBESTACK_AUTH_ENABLED=true KEYCLOAK_ENABLED=true \
    bash "${stub}" 2>&1)"; rc=$?
chk "stub rejects both paths at runtime" "1" "${rc}"
chk_contains "stub reports operator-managed auth conflict" "互斥" "${out}"

out="$(env -i PATH="${PATH}" HOME="${HOME}" \
    CLUSTER_CONF="${TMP}/stub.conf" \
    CUBESTACK_AUTH_ENABLED=TRUE KEYCLOAK_ENABLED=true \
    bash "${stub}" 2>&1)"; rc=$?
chk "stub rejects CUBESTACK_AUTH_ENABLED=TRUE" "1" "${rc}"
chk_contains "uppercase auth conflict reads as mutual exclusion" "互斥" "${out}"

out="$(env -i PATH="${PATH}" HOME="${HOME}" \
    CLUSTER_CONF="${TMP}/stub.conf" \
    CUBESTACK_AUTH_ENABLED=true KEYCLOAK_ENABLED=TRUE \
    bash "${stub}" 2>&1)"; rc=$?
chk "stub recognizes KEYCLOAK_ENABLED=TRUE" "1" "${rc}"

echo "== ⑦ deploy-cluster 在 plan 后、root/卸载前执行认证预检 =="
# 用带 auth-contract v1 的临时平台目录 + 空可信代理：应先在计划阶段失败，
# 不能进入 need_root / SSH / 优雅卸载。这里不传 --fresh，避免测试碰状态文件。
mkdir -p "${TMP}/platform-contract" "${TMP}/offline"
printf '#!/bin/bash\nexit 0\n' > "${TMP}/platform-contract/deploy.sh"
chmod +x "${TMP}/platform-contract/deploy.sh"
printf 'version=1\n' > "${TMP}/platform-contract/auth-contract"
cat > "${TMP}/plan.conf" <<'EOF'
NODES=("master,m1,10.0.0.1,ubuntu,p")
SSH_USER="ubuntu"
EOF
out="$(env -i PATH="${PATH}" HOME="${HOME}" \
    CLUSTER_CONF="${TMP}/plan.conf" \
    CLUSTER_DEFAULTS_CONF="${REPO_ROOT}/deployments/config/cluster.defaults.conf" \
    CUBESTACK_PLATFORM_MODULES_DIR="${TMP}/platform-contract" \
    OFFLINE_FILES_ROOT="${TMP}/offline" CUBESTACK_OFFLINE_ROOT="${TMP}/offline" \
    CUBESTACK_RELEASE_AUTO=false \
    CERT_MANAGER_ENABLED=true \
    CUBESTACK_AUTH_ENABLED=true \
    CUBESTACK_AUTH_EXTERNAL_URL=https://auth.example.test/auth \
    CUBESTACK_AUTH_REALM=cubestack \
    CUBESTACK_AUTH_PROXY_TRUSTED_ADDRESSES= \
    bash "${REPO_ROOT}/deployments/scripts/deploy-cluster.sh" \
        --steps platform_modules --no-verify-offline 2>&1)"; rc=$?
chk "plan auth preflight rejects empty proxy" "1" "${rc}"
chk_contains "plan auth preflight fails before root/teardown" \
    "CUBESTACK_AUTH_PROXY_TRUSTED_ADDRESSES 不能为空" "${out}"

echo "== ⑧ platform_auth_validate 解析并导出 release 同级 modules =="
tree="${TMP}/auth-tree"
mkdir -p "${tree}/modules" "${tree}/offline-files"
printf '#!/bin/bash\nexit 0\n' > "${tree}/modules/deploy.sh"
printf 'version=1\n' > "${tree}/modules/auth-contract"
out="$(env -i PATH="${PATH}" HOME="${HOME}" \
    OFFLINE_FILES_ROOT="${tree}/offline-files" CUBESTACK_OFFLINE_ROOT="${tree}/offline-files" \
    CUBESTACK_RELEASE_AUTO=false CERT_MANAGER_ENABLED=true \
    CUBESTACK_AUTH_ENABLED=true \
    CUBESTACK_AUTH_EXTERNAL_URL=https://auth.example.test/auth \
    CUBESTACK_AUTH_REALM=cubestack \
    CUBESTACK_AUTH_PROXY_TRUSTED_ADDRESSES=10.0.0.0/8 \
    bash -c 'source "$1/deployments/scripts/lib-common.sh"; platform_auth_validate || exit $?; printf "%s" "${CUBESTACK_PLATFORM_MODULES_DIR:-}"' \
    _ "${REPO_ROOT}" 2>&1)"; rc=$?
chk "preflight resolves release sibling modules" "0" "${rc}"
chk "preflight exports resolved modules directory" "${tree}/modules" "${out}"

out="$(cd "${tree}" && env -i PATH="${PATH}" HOME="${HOME}" \
    CUBESTACK_PLATFORM_MODULES_DIR=./modules \
    CERT_MANAGER_ENABLED=true CUBESTACK_AUTH_ENABLED=true \
    CUBESTACK_AUTH_EXTERNAL_URL=https://auth.example.test/auth \
    CUBESTACK_AUTH_REALM=cubestack \
    CUBESTACK_AUTH_PROXY_TRUSTED_ADDRESSES=10.0.0.0/8 \
    bash -c 'source "$1/deployments/scripts/lib-common.sh"; platform_auth_validate || exit $?; printf "%s" "${CUBESTACK_PLATFORM_MODULES_DIR:-}"' \
    _ "${REPO_ROOT}" 2>&1)"; rc=$?
chk "relative modules path preflight rc" "0" "${rc}"
chk "relative modules path preflight exported absolute" "${tree}/modules" "${out}"

echo "== ⑨ 平台配置重载保留已选 release 运行参数并重归一 cert-manager =="
old_root="${TMP}/release-old"; new_root="${TMP}/release-new"
mkdir -p "${old_root}/1.9.9/offline-files" "${new_root}/2.9.9/offline-files" \
         "${new_root}/2.9.9/modules"
cat > "${old_root}/1.9.9/offline-files/release.env" <<'EOF'
RELEASE_VERSION=1.9.9
KUBESPRAY_VERSION=v2.32.0
CUBESTACK_AUTH_REALM=old-realm
EOF
cat > "${new_root}/2.9.9/offline-files/release.env" <<'EOF'
RELEASE_VERSION=2.9.9
KUBESPRAY_VERSION=v2.32.0
CUBESTACK_AUTH_REALM=new-realm
EOF
cat > "${TMP}/release-literal.conf" <<EOF
NODES=("master,m1,10.0.0.1,ubuntu,p")
SSH_USER="ubuntu"
OFFLINE_FILES_ROOT="${old_root}/1.9.9/offline-files"
CUBESTACK_AUTH_REALM="old-config-realm"
CERT_MANAGER_ENABLED=TRUE
EOF
out="$(env -i PATH="${PATH}" HOME="${HOME}" \
    CLUSTER_CONF="${TMP}/release-literal.conf" \
    CLUSTER_DEFAULTS_CONF="${REPO_ROOT}/deployments/config/cluster.defaults.conf" \
    CUBESTACK_RELEASE=2.9.9 CUBESTACK_RELEASE_ROOT="${new_root}" \
    CUBESTACK_RELEASE_AUTO=false \
    CUBESTACK_PLATFORM_MODULES_DIR="${new_root}/2.9.9/modules" \
    bash -c 'source "$1/deployments/scripts/lib-common.sh"; load_config; platform_layer_load_config; printf "ROOT=%s\nREF=%s\nRELEASE=%s\nREALM=%s\nMODULES=%s\nCM=%s\n" "${OFFLINE_FILES_ROOT:-}" "${CUBESTACK_RELEASE:-}" "${RELEASE_VERSION:-}" "${CUBESTACK_AUTH_REALM:-}" "${CUBESTACK_PLATFORM_MODULES_DIR:-}" "${CERT_MANAGER_ENABLED:-}"' \
    _ "${REPO_ROOT}" 2>&1)"; rc=$?
chk "release runtime reload rc" "0" "${rc}"
chk_contains "OFFLINE_FILES_ROOT 保留目标树" "ROOT=${new_root}/2.9.9/offline-files" "${out}"
chk_contains "CUBESTACK_RELEASE 保留目标版本" "REF=2.9.9" "${out}"
chk_contains "RELEASE_VERSION 保留目标树" "RELEASE=2.9.9" "${out}"
chk_contains "realm 来自目标 release.env" "REALM=new-realm" "${out}"
chk_contains "modules 目录保留" "MODULES=${new_root}/2.9.9/modules" "${out}"
chk_contains "cluster.conf 大写 cert-manager 重新归一" "CM=true" "${out}"

echo "== ⑩ 主流程认证预检隔离: 不覆盖已归一/用于计划的 CEPH_MODE =="
cat > "${TMP}/ceph-literal.conf" <<'EOF'
NODES=("master,m1,10.0.0.1,ubuntu,p")
CEPH_MODE=EXTERNAL
EOF
out="$(env -i PATH="${PATH}" HOME="${HOME}" \
    CLUSTER_CONF="${TMP}/ceph-literal.conf" \
    CUBESTACK_AUTH_ENABLED=false CEPH_MODE=external \
    bash -c 'source "$1/deployments/scripts/lib-common.sh"; platform_auth_preflight; printf "CEPH=%s\n" "${CEPH_MODE:-}"' \
    _ "${REPO_ROOT}" 2>&1)"; rc=$?
chk "auth preflight with CEPH_MODE=EXTERNAL rc" "0" "${rc}"
chk_contains "auth preflight leaves CEPH_MODE normalized" "CEPH=external" "${out}"

echo "== ⑪ 隔离预检传播配置加载错误 =="
cat > "${TMP}/fail-cluster.conf" <<'EOF'
NODES=("master,m1,10.0.0.1,ubuntu,p")
false
EOF
out="$(env -i PATH="${PATH}" HOME="${HOME}" \
    CLUSTER_CONF="${TMP}/fail-cluster.conf" \
    CUBESTACK_PLATFORM_MODULES_DIR="${TMP}/platform-contract" \
    CERT_MANAGER_ENABLED=true CUBESTACK_AUTH_ENABLED=true \
    CUBESTACK_AUTH_EXTERNAL_URL=https://auth.example.test/auth \
    CUBESTACK_AUTH_REALM=cubestack \
    CUBESTACK_AUTH_PROXY_TRUSTED_ADDRESSES=10.0.0.0/8 \
    bash -c 'source "$1/deployments/scripts/lib-common.sh"; platform_auth_preflight' \
    _ "${REPO_ROOT}" 2>&1)"; rc=$?
chk "cluster.conf source failure aborts auth preflight" "1" "${rc}"

mkdir -p "${TMP}/fail-release/offline-files"
printf 'false\n' > "${TMP}/fail-release/offline-files/release.env"
cat > "${TMP}/ok-cluster.conf" <<'EOF'
NODES=("master,m1,10.0.0.1,ubuntu,p")
EOF
out="$(env -i PATH="${PATH}" HOME="${HOME}" \
    CLUSTER_CONF="${TMP}/ok-cluster.conf" \
    OFFLINE_FILES_ROOT="${TMP}/fail-release/offline-files" \
    CUBESTACK_OFFLINE_ROOT="${TMP}/fail-release/offline-files" \
    CUBESTACK_PLATFORM_MODULES_DIR="${TMP}/platform-contract" \
    CERT_MANAGER_ENABLED=true CUBESTACK_AUTH_ENABLED=true \
    CUBESTACK_AUTH_EXTERNAL_URL=https://auth.example.test/auth \
    CUBESTACK_AUTH_REALM=cubestack \
    CUBESTACK_AUTH_PROXY_TRUSTED_ADDRESSES=10.0.0.0/8 \
    bash -c 'source "$1/deployments/scripts/lib-common.sh"; platform_auth_preflight' \
    _ "${REPO_ROOT}" 2>&1)"; rc=$?
chk "release.env source failure aborts auth preflight" "1" "${rc}"

if [ "${fail}" = "0" ]; then
    echo "ALL AUTH CONFIG TESTS PASSED"
else
    echo "SOME AUTH CONFIG TESTS FAILED"
    exit 1
fi
