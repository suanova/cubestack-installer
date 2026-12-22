#!/bin/bash
# ============================================================
# test-metax-maca-fallback.sh — push_extra 的本地镜像/tar 选择回归(离线)
#
# 背景(2026-12-15 CodeRabbit):
#   ① 本地 docker 只有无 registry 前缀的 `maca:<tag>` 时, 旧正则要求 "/maca:"
#      → 明明有镜像却走到 tar/在线分支。
#   ② MACA 兜底按文件名含 maca 选 tar, 不核对 tar 内 RepoTag → 旧版 MACA tar
#      会被复制成当前 tag, registry 看似有镜像但内容是旧版本。
#
# 机制: 从模块原样抽取 push_extra, 用 sudo/tar_first_image_tag/_push_skopeo 桩回放。
# 用法: bash deployments/scripts/tools/tests/test-metax-maca-fallback.sh
# ============================================================
set -uo pipefail
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../../.." && pwd)"
MOD="${MODULE_UNDER_TEST:-${REPO_ROOT}/deployments/scripts/modules/03_addon/06_metax_gpu.sh}"
[ -f "${MOD}" ] || { echo "找不到被测模块: ${MOD}"; exit 1; }
TMP="$(mktemp -d)"; trap 'rm -rf "${TMP}"' EXIT
fail=0
chk() { if [ "$2" = "$3" ]; then echo "  ok  $1"; else echo "  FAIL $1: 期望[$2] 实际[$3]"; fail=1; fi; }
chk_contains() { if [[ "$3" == *"$2"* ]]; then echo "  ok  $1"; else echo "  FAIL $1: 未包含 [$2]"; fail=1; fi; }

sed -n '/^push_extra() {/,/^}/p' "${MOD}" > "${TMP}/fn.sh"
[ -s "${TMP}/fn.sh" ] || { echo "FAIL 抽取 push_extra 失败"; exit 1; }

mk_tar() {  # <dir> <文件名> <RepoTag>
    : > "$1/$2"
    printf '%s\n' "$3" > "$1/$2.tag"
}

# <offline_dir> <src>
run_push() {
    local dir="$1" src="$2"
    : > "${TMP}/push.log"
    bash -c '
        source "$1"
        say() { printf "%s\n" "$*"; }
        ok()  { printf "%s\n" "$*"; }
        warn(){ printf "%s\n" "$*"; }
        _reg_has_tag() { return 1; }
        tar_first_image_tag() { command cat "${1}.tag" 2>/dev/null || true; }
        _push_skopeo() {
            printf "%s -> %s\n" "$1" "$2" >> "${PUSH_LOG:?}"
            case "$1" in docker-archive:*) return 0 ;; *) return 1 ;; esac
        }
        sudo() {
            if [ "$1" = docker ] && [ "$2" = images ]; then
                printf "%s\n" "${FAKE_DOCKER_IMAGES:-}"
                return 0
            fi
            if [ "$1" = docker ] && [ "$2" = save ]; then
                : > "${@: -1}"
                return 0
            fi
            return 1
        }
        PUSH_REGISTRY=registry.test
        METAX_OFFLINE_DIR="$2"
        METAX_IMAGE_DIR="${TMP_EMPTY:?}"
        push_extra maca "$3"
    ' _ "${TMP}/fn.sh" "${dir}" "${src}" > "${TMP}/out" 2>&1
}

TAG=3.9.1.2-ubuntu24.04-amd64
SRC="cr.metax-tech.com/public-library/maca:${TAG}"

echo "== ① 本地 docker 无前缀 maca:<tag> 应被选中 =="
mkdir -p "${TMP}/empty"
TMP_EMPTY="${TMP}/empty" PUSH_LOG="${TMP}/push.log" FAKE_DOCKER_IMAGES="maca:${TAG}" \
    run_push "${TMP}/empty" "${SRC}"
grep -q "docker-archive:/tmp/metax-maca-${TAG}.tar -> docker://registry.test/maca:${TAG}" "${TMP}/push.log" \
    || { echo "  FAIL ① 未从本地 docker 推送"; fail=1; }; chk_contains "提示本地 docker" "本地 docker(maca:${TAG})" "$(cat "${TMP}/out")"

echo "== ② 只有旧 MACA tar: 必须跳过, 不能复制成当前 tag =="
mkdir -p "${TMP}/stale"
mk_tar "${TMP}/stale" harbor.isuanova.com_metax_maca_3.8.1.2-ubuntu22.04-amd64.tar \
    "harbor.isuanova.com/metax/maca:3.8.1.2-ubuntu22.04-amd64"
TMP_EMPTY="${TMP}/empty" PUSH_LOG="${TMP}/push.log" FAKE_DOCKER_IMAGES="" \
    run_push "${TMP}/stale" "${SRC}"
! grep -q 'docker-archive:' "${TMP}/push.log" || { echo "  FAIL ② 旧 tar 被推送"; fail=1; }
chk_contains "跳过旧 tar" "跳过不匹配的 tar" "$(cat "${TMP}/out")"

echo "== ③ 旧+新 tar 并存: 选新 tar =="
mkdir -p "${TMP}/mixed"
mk_tar "${TMP}/mixed" harbor.isuanova.com_metax_maca_3.8.1.2-ubuntu22.04-amd64.tar \
    "harbor.isuanova.com/metax/maca:3.8.1.2-ubuntu22.04-amd64"
mk_tar "${TMP}/mixed" harbor.isuanova.com_metax_maca_${TAG}.tar \
    "harbor.isuanova.com/mirrors/cr.metax-tech.com/public-library/maca:${TAG}"
TMP_EMPTY="${TMP}/empty" PUSH_LOG="${TMP}/push.log" FAKE_DOCKER_IMAGES="" \
    run_push "${TMP}/mixed" "${SRC}"
grep -q "docker-archive:${TMP}/mixed/harbor.isuanova.com_metax_maca_${TAG}.tar -> docker://registry.test/maca:${TAG}" "${TMP}/push.log" \
    || { echo "  FAIL ③ 未选中当前 tar"; fail=1; }
chk "只推送当前 tar" "1" "$(wc -l < "${TMP}/push.log")"

echo "== ④ 无匹配来源(在线安装 CUBESTACK_ONLINE=1): 不推送 docker-archive, 保留调用方在线回退语义 =="
TMP_EMPTY="${TMP}/empty" PUSH_LOG="${TMP}/push.log" FAKE_DOCKER_IMAGES="" CUBESTACK_ONLINE=1 \
    run_push "${TMP}/stale" "cr.metax-tech.com/public-library/maca:9.9.9"
! grep -q 'docker-archive:' "${TMP}/push.log" || { echo "  FAIL ④ 不匹配来源仍推送了 archive"; fail=1; }
chk_contains "尝试在线" "尝试在线拉取推送" "$(cat "${TMP}/out")"

echo "== ⑤ 离线部署(未设 CUBESTACK_ONLINE=1): 不回退公网拉取 =="
TMP_EMPTY="${TMP}/empty" PUSH_LOG="${TMP}/push.log" FAKE_DOCKER_IMAGES="" CUBESTACK_ONLINE=0 \
    run_push "${TMP}/stale" "cr.metax-tech.com/public-library/maca:9.9.9"
! grep -q 'docker-archive:' "${TMP}/push.log" || { echo "  FAIL ⑤ 不匹配来源仍推送了 archive"; fail=1; }
chk_contains "离线不回退提示" "离线部署不回退公网拉取" "$(cat "${TMP}/out")"
! grep -q "尝试在线拉取推送" "${TMP}/out" || { echo "  FAIL ⑤ 离线模式仍尝试在线拉取"; fail=1; }

# ============================================================
# 本套件同时收纳离线部署回归(原独立 test-offline-only-guard.sh /
# test-helm-chart-ensure-sha256.sh): write_offline_vars 无条件刷新、
# inventory offline.yml 保留为安装树默认模板但运行时必须刷新、GPU chart sync 离线不探测、
# MetaX 离线不回退公网、helm_chart_ensure sha256 边车模式。
# ============================================================

_sec_offline_only_guard() (
    set -uo pipefail
    fail=0
    TMP="${TMP}/offline-only"; mkdir -p "${TMP}"
    OFFLINE="${REPO_ROOT}/deployments/kubespray/cubestack-offline.sh"
    AMD="${REPO_ROOT}/deployments/scripts/modules/03_addon/16_amd_gpu.sh"
    NVIDIA="${REPO_ROOT}/deployments/scripts/modules/03_addon/08_nvidia_gpu.sh"
    METAX="${REPO_ROOT}/deployments/scripts/modules/03_addon/06_metax_gpu.sh"
    awk '/^write_offline_vars\(\)/,/^}/' "${OFFLINE}" > "${TMP}/fn.sh"
    chk "write_offline_vars 可提取" "1" "$([ -s "${TMP}/fn.sh" ] && echo 1 || echo 0)"
    source "${TMP}/fn.sh"
    LOCAL_REPO_DIR="/opt/cubestack-installer/deployments/offline-files/kubespray/v2.32.0"
    CONTAINER_RUNTIME="containerd"; REMOTE_USER="ubuntu"; INVENTORY_DIR="${TMP}/inv"
    write_offline_vars
    OUT="${INVENTORY_DIR}/group_vars/all/offline.yml"
    chk "offline.yml 已生成" "1" "$([ -s "${OUT}" ] && echo 1 || echo 0)"
    chk "download_cache_dir=LOCAL_REPO_DIR" "1" "$(grep -qF "download_cache_dir: \"${LOCAL_REPO_DIR}\"" "${OUT}" && echo 1 || echo 0)"
    chk "local_release_dir=LOCAL_REPO_DIR" "1" "$(grep -qF "local_release_dir: \"${LOCAL_REPO_DIR}\"" "${OUT}" && echo 1 || echo 0)"
    chk "download_keep_remote_cache: true" "1" "$(grep -q '^download_keep_remote_cache: true$' "${OUT}" && echo 1 || echo 0)"
    chk "ansible_user 兜底" "1" "$(grep -q '^ansible_user: "ubuntu"$' "${OUT}" && echo 1 || echo 0)"
    printf 'stale: true\ndownload_cache_dir: "/home/old/path"\n' > "${OUT}"
    write_offline_vars "${OUT}"
    chk "无条件覆盖过期 offline.yml" "0" "$(grep -c 'stale\|/home/old/path' "${OUT}" || true)"
    chk "scale 无 if [ ! -f OFFLINE_VARS ] 旧守卫" "0" "$(grep -c 'if \[ ! -f "\${OFFLINE_VARS}" \]' "${OFFLINE}")"
    OFFLINE_YML="${REPO_ROOT}/deployments/kubespray/inventory/cubestack-cluster/group_vars/all/offline.yml"
    chk "inventory offline.yml 保留在安装树" "1" "$([ -f "${OFFLINE_YML}" ] && echo 1 || echo 0)"
    chk "download/install/scale 都会覆盖刷新安装树 offline.yml" "3" \
        "$(grep -c 'write_offline_vars "\${OFFLINE_VARS}"' "${OFFLINE}")"
    if [ -f "${REPO_ROOT}/.dockerignore" ] && [ -f "${REPO_ROOT}/.gitignore" ]; then
        chk ".dockerignore 不排除 offline.yml" "0" \
            "$(grep -cE '^[[:space:]]*deployments/kubespray/inventory/\*/group_vars/all/offline\.yml[[:space:]]*$' "${REPO_ROOT}/.dockerignore" || true)"
        chk ".gitignore 不忽略 offline.yml" "0" \
            "$(grep -cE '^[[:space:]]*deployments/kubespray/inventory/\*/group_vars/all/offline\.yml[[:space:]]*$' "${REPO_ROOT}/.gitignore" || true)"
    else
        echo "  ok  镜像运行态(无 .dockerignore/.gitignore) → 跳过忽略规则检查"
    fi
    _run_sync() {
        local mod="$1" var="$2" onl="$3" mode="$4" prc="$5" errf="$6" block
        block="$(sed -n "/^case \"\${${var}}\" in/,/^esac$/p" "${mod}")"
        (
            set +e
            SYNC_MODE="${mode}"; ONLINE_DEPLOY="${onl}"; _MODE=""
            _rocm_reachable() { echo called >> "${errf}"; [ "${prc}" = "0" ]; }
            _nvcr_reachable() { echo called >> "${errf}"; [ "${prc}" = "0" ]; }
            eval "${block}"
            printf '%s' "${_MODE}"
        )
    }
    : > "${TMP}/amd-off.err"
    chk "AMD auto + 离线 → offline(不探测)" "offline" "$(_run_sync "${AMD}" SYNC_MODE false auto 0 "${TMP}/amd-off.err")"
    chk "AMD 离线未调用 _rocm_reachable" "0" "$(grep -c called "${TMP}/amd-off.err" || true)"
    : > "${TMP}/amd-on.err"
    chk "AMD auto + 在线 + 可达 → online" "online" "$(_run_sync "${AMD}" SYNC_MODE true auto 0 "${TMP}/amd-on.err")"
    : > "${TMP}/nv-off.err"
    chk "NVIDIA auto + 离线 → offline(不探测)" "offline" "$(_run_sync "${NVIDIA}" SYNC_MODE false auto 0 "${TMP}/nv-off.err")"
    chk "NVIDIA 离线未调用 _nvcr_reachable" "0" "$(grep -c called "${TMP}/nv-off.err" || true)"
    : > "${TMP}/nv-on.err"
    chk "NVIDIA auto + 在线 + 可达 → online" "online" "$(_run_sync "${NVIDIA}" SYNC_MODE true auto 0 "${TMP}/nv-on.err")"
    chk "AMD 显式 offline + 在线模式仍 offline" "offline" "$(_run_sync "${AMD}" SYNC_MODE true offline 0 "${TMP}/amd-x.err")"
    awk '/^push_extra\(\) \{/,/^}/' "${METAX}" > "${TMP}/push_extra.sh"
    chk "MetaX push_extra 可提取" "1" "$([ -s "${TMP}/push_extra.sh" ] && echo 1 || echo 0)"
    _metax_run() {
        (
            set +u
            PUSH_LOG="$2"
            METAX_OFFLINE_DIR="${TMP}/empty-off"; METAX_IMAGE_DIR="${TMP}/empty-img"
            mkdir -p "${METAX_OFFLINE_DIR}" "${METAX_IMAGE_DIR}"
            _reg_has_tag() { return 1; }
            sudo() { return 1; }
            find_offline_tar() { return 1; }
            say() { :; }; ok() { :; }; warn() { :; }
            _push_skopeo() { printf 'PUSH %s -> %s\n' "$1" "$2" >> "${PUSH_LOG}"; return 1; }
            source "${TMP}/push_extra.sh"
            CUBESTACK_ONLINE="$1" push_extra driver-image "cr.metax-tech.com/public-cloud-release/driver-image:test" >/dev/null 2>&1
        )
    }
    : > "${TMP}/metax-off.log"; _metax_run 0 "${TMP}/metax-off.log"
    chk "离线模式不尝试 docker:// 公网拉取" "0" "$(grep -c 'PUSH docker://cr.metax-tech.com' "${TMP}/metax-off.log" || true)"
    : > "${TMP}/metax-on.log"; _metax_run 1 "${TMP}/metax-on.log"
    chk "在线模式保留公网回退" "1" "$(grep -c 'PUSH docker://cr.metax-tech.com' "${TMP}/metax-on.log" || true)"
    exit "${fail}"
)

_sec_helm_chart_sha256() (
    set -uo pipefail
    fail=0
    TMP="${TMP}/helm-sha"; mkdir -p "${TMP}"
    LIB="${REPO_ROOT}/deployments/scripts/lib-common.sh"
    printf 'NODES=("master,m1,10.0.0.1,root,-")\nSSH_USER="root"\n' > "${TMP}/cluster.conf"
    mkdir -p "${TMP}/bin"
    cat > "${TMP}/bin/helm" <<'FAKE'
#!/bin/bash
dest=""
while [ $# -gt 0 ]; do
    case "$1" in --destination) dest="$2"; shift 2 ;; *) shift ;; esac
done
[ -n "${dest}" ] || exit 1
cp "${FAKE_CHART_SRC}" "${dest}/fake-chart.tgz" || exit 1
printf 'called\n' >> "${FAKE_HELM_MARK}"
[ -n "${FAKE_HELM_DIGEST:-}" ] && echo "Digest: ${FAKE_HELM_DIGEST}"
exit 0
FAKE
    chmod +x "${TMP}/bin/helm"; export PATH="${TMP}/bin:${PATH}"
    printf 'NEW-CHART\n' > "${TMP}/new.tgz"; printf 'OLD-CHART\n' > "${TMP}/old.tgz"
    NEW_SHA="$(sha256sum "${TMP}/new.tgz" | awk '{print $1}')"
    OLD_SHA="$(sha256sum "${TMP}/old.tgz" | awk '{print $1}')"
    _ensure() {
        (
            export CLUSTER_CONF="${TMP}/cluster.conf" SSH_KEY="${TMP}/fake-key"
            export FAKE_CHART_SRC="${TMP}/new.tgz" FAKE_HELM_MARK="${TMP}/helm-called"
            set +u
            source "${LIB}" >/dev/null 2>&1
            helm_chart_ensure test "${1}" v0.0.0 "${2}" fake-chart "https://example.invalid" "${3:-helm}"
        )
    }
    mkdir -p "${TMP}/case1"; printf 'LOCAL-SENTINEL\n' > "${TMP}/case1/fake-chart.tgz"
    printf 'sha256:%s' "${NEW_SHA}" > "${TMP}/case1/fake-chart.tgz.digest"; rm -f "${TMP}/helm-called"
    _ensure "${TMP}/case1/fake-chart.tgz" online sha256 >/dev/null 2>&1
    chk "远端 sha256 == 边车 → rc=0" "0" "$?"
    chk "本地副本未被覆盖" "LOCAL-SENTINEL" "$(cat "${TMP}/case1/fake-chart.tgz")"
    mkdir -p "${TMP}/case2"; printf 'LOCAL-SENTINEL\n' > "${TMP}/case2/fake-chart.tgz"
    printf 'sha256:%s' "${OLD_SHA}" > "${TMP}/case2/fake-chart.tgz.digest"; rm -f "${TMP}/helm-called"
    _ensure "${TMP}/case2/fake-chart.tgz" online sha256 >/dev/null 2>&1
    chk "远端 sha256 != 边车 → rc=0" "0" "$?"
    chk "本地副本已覆盖" "NEW-CHART" "$(cat "${TMP}/case2/fake-chart.tgz")"
    chk "边车已更新" "sha256:${NEW_SHA}" "$(cat "${TMP}/case2/fake-chart.tgz.digest")"
    mkdir -p "${TMP}/case3"; printf 'LOCAL\n' > "${TMP}/case3/fake-chart.tgz"; rm -f "${TMP}/helm-called"
    _ensure "${TMP}/case3/fake-chart.tgz" offline sha256 >/dev/null 2>&1
    chk "offline → rc=0" "0" "$?"
    chk "offline 不调用 helm" "0" "$([ -f "${TMP}/helm-called" ] && echo 1 || echo 0)"
    mkdir -p "${TMP}/case4"; printf 'LOCAL-SENTINEL\n' > "${TMP}/case4/fake-chart.tgz"
    printf 'sha256:deadbeef' > "${TMP}/case4/fake-chart.tgz.digest"; rm -f "${TMP}/helm-called"
    ( export FAKE_HELM_DIGEST='sha256:deadbeef'; _ensure "${TMP}/case4/fake-chart.tgz" online helm ) >/dev/null 2>&1
    chk "digest_mode=helm → rc=0" "0" "$?"
    chk "digest_mode=helm 本地副本未被覆盖" "LOCAL-SENTINEL" "$(cat "${TMP}/case4/fake-chart.tgz")"
    exit "${fail}"
)

echo "===== 完全离线部署守卫(offline.yml / GPU chart sync / MetaX 回退) ====="
_sec_offline_only_guard || fail=1
echo "===== helm_chart_ensure sha256 边车模式 ====="
_sec_helm_chart_sha256 || fail=1

echo "---------------------------------------------"
if [ "${fail}" = "0" ]; then echo "✅ test-metax-maca-fallback: 全部通过"; else echo "❌ test-metax-maca-fallback: 有失败"; fi
exit "${fail}"
