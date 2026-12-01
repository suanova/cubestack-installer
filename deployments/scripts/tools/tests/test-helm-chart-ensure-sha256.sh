#!/bin/bash
# ============================================================
# test-helm-chart-ensure-sha256.sh — helm_chart_ensure sha256 边车模式回归
# 背景: AMD chart 是普通 HTTP Helm 仓库, `helm pull` 不输出 OCI `Digest:` 行;
#   边车只能按 tgz 文件 sha256 钉。本测试用假 helm 验证:
#   ① 远端 sha256 == 边车 → 保留本地 vendored 副本(不覆盖);
#   ② 远端 sha256 != 边车 → 覆盖本地副本并更新边车;
#   ③ mode=offline → 完全不调用 helm, 本地副本必须存在;
#   ④ digest_mode=helm(默认)仍按 Digest: 行比对, 行为不回归。
# 隔离: 假 helm(不联网/不拉真实 chart)。
# 用法: bash deployments/scripts/tools/tests/test-helm-chart-ensure-sha256.sh
# ============================================================
set -uo pipefail
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../../.." && pwd)"
LIB="${REPO_ROOT}/deployments/scripts/lib-common.sh"
TMP="$(mktemp -d)"; trap 'rm -rf "${TMP}"' EXIT
fail=0
chk() { if [ "$2" = "$3" ]; then echo "  ok  $1"; else echo "  FAIL $1: 期望[$2] 实际[$3]"; fail=1; fi; }

cat > "${TMP}/cluster.conf" <<'EOF'
NODES=("master,m1,10.0.0.1,root,-")
SSH_USER="root"
EOF
mkdir -p "${TMP}/bin"
cat > "${TMP}/bin/helm" <<'FAKE'
#!/bin/bash
dest=""
while [ $# -gt 0 ]; do
    case "$1" in
        --destination) dest="$2"; shift 2 ;;
        *) shift ;;
    esac
done
[ -n "${dest}" ] || exit 1
cp "${FAKE_CHART_SRC}" "${dest}/fake-chart.tgz" || exit 1
printf 'called\n' >> "${FAKE_HELM_MARK}"
[ -n "${FAKE_HELM_DIGEST:-}" ] && echo "Digest: ${FAKE_HELM_DIGEST}"
exit 0
FAKE
chmod +x "${TMP}/bin/helm"
export PATH="${TMP}/bin:${PATH}"

printf 'NEW-CHART\n' > "${TMP}/new.tgz"
printf 'OLD-CHART\n' > "${TMP}/old.tgz"
NEW_SHA="$(sha256sum "${TMP}/new.tgz" | awk '{print $1}')"
OLD_SHA="$(sha256sum "${TMP}/old.tgz" | awk '{print $1}')"

_ensure() {   # _ensure <tgz> <mode> <digest_mode> [extra env via caller]
    (
        export CLUSTER_CONF="${TMP}/cluster.conf"
        export SSH_KEY="${TMP}/fake-key"
        export FAKE_CHART_SRC="${TMP}/new.tgz"
        export FAKE_HELM_MARK="${TMP}/helm-called"
        set +u
        # shellcheck disable=SC1090
        source "${LIB}" >/dev/null 2>&1
        helm_chart_ensure test "${1}" v0.0.0 "${2}" fake-chart "https://example.invalid" "${3:-helm}"
    )
}

echo "== ① 远端 sha256 == 边车: 保留本地副本 =="
mkdir -p "${TMP}/case1"
printf 'LOCAL-SENTINEL\n' > "${TMP}/case1/fake-chart.tgz"
printf 'sha256:%s' "${NEW_SHA}" > "${TMP}/case1/fake-chart.tgz.digest"
rm -f "${TMP}/helm-called"
if _ensure "${TMP}/case1/fake-chart.tgz" online sha256; then rc=0; else rc=$?; fi
chk "退出码" "0" "${rc}"
chk "本地副本未被覆盖" "LOCAL-SENTINEL" "$(cat "${TMP}/case1/fake-chart.tgz")"
chk "边车保持不变" "sha256:${NEW_SHA}" "$(cat "${TMP}/case1/fake-chart.tgz.digest")"

echo "== ② 远端 sha256 != 边车: 覆盖并更新边车 =="
mkdir -p "${TMP}/case2"
printf 'LOCAL-SENTINEL\n' > "${TMP}/case2/fake-chart.tgz"
printf 'sha256:%s' "${OLD_SHA}" > "${TMP}/case2/fake-chart.tgz.digest"
rm -f "${TMP}/helm-called"
if _ensure "${TMP}/case2/fake-chart.tgz" online sha256; then rc=0; else rc=$?; fi
chk "退出码" "0" "${rc}"
chk "本地副本已覆盖" "NEW-CHART" "$(cat "${TMP}/case2/fake-chart.tgz")"
chk "边车已更新" "sha256:${NEW_SHA}" "$(cat "${TMP}/case2/fake-chart.tgz.digest")"

echo "== ③ offline: 不调用 helm =="
mkdir -p "${TMP}/case3"
printf 'LOCAL\n' > "${TMP}/case3/fake-chart.tgz"
rm -f "${TMP}/helm-called"
if _ensure "${TMP}/case3/fake-chart.tgz" offline sha256; then rc=0; else rc=$?; fi
chk "退出码" "0" "${rc}"
if [ -f "${TMP}/helm-called" ]; then echo "  FAIL offline 不应调用 helm"; fail=1; else echo "  ok  未调用 helm"; fi

echo "== ④ digest_mode=helm 兼容 =="
mkdir -p "${TMP}/case4"
printf 'LOCAL-SENTINEL\n' > "${TMP}/case4/fake-chart.tgz"
printf 'sha256:deadbeef' > "${TMP}/case4/fake-chart.tgz.digest"
rm -f "${TMP}/helm-called"
if ( export FAKE_HELM_DIGEST='sha256:deadbeef'; _ensure "${TMP}/case4/fake-chart.tgz" online helm ); then rc=0; else rc=$?; fi
chk "退出码" "0" "${rc}"
chk "本地副本未被覆盖" "LOCAL-SENTINEL" "$(cat "${TMP}/case4/fake-chart.tgz")"

echo ""
if [ "${fail}" = "0" ]; then
    echo "✅ test-helm-chart-ensure-sha256: 全部通过"
else
    echo "❌ test-helm-chart-ensure-sha256: 存在失败项"
fi
exit "${fail}"
