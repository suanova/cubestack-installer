#!/bin/bash
# ============================================================
# test-offline-only-guard.sh — 完全离线部署回归(零集群/零网络)
# 覆盖:
#   ① cubestack-offline.sh write_offline_vars: install/scale 共用、无条件覆盖过期文件,
#      download_cache_dir/local_release_dir 指向 LOCAL_REPO_DIR,
#      download_keep_remote_cache 必写;
#   ② 仓库不再跟踪/携带写死路径的 inventory offline.yml, .dockerignore/.gitignore 已排除;
#   ③ AMD/NVIDIA chart sync auto: 离线部署(ONLINE_DEPLOY=false)固定 offline 且不探测公网,
#      在线部署(true)才探测;
#   ④ MetaX driver-image 在线回退仅在 CUBESTACK_ONLINE=1 时发生(离线不回退公网)。
# 用法: bash deployments/scripts/tools/tests/test-offline-only-guard.sh
# ============================================================
set -uo pipefail
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../../.." && pwd)"
OFFLINE="${REPO_ROOT}/deployments/kubespray/cubestack-offline.sh"
AMD="${REPO_ROOT}/deployments/scripts/modules/03_addon/16_amd_gpu.sh"
NVIDIA="${REPO_ROOT}/deployments/scripts/modules/03_addon/08_nvidia_gpu.sh"
METAX="${REPO_ROOT}/deployments/scripts/modules/03_addon/06_metax_gpu.sh"
TMP="$(mktemp -d)"; trap 'rm -rf "${TMP}"' EXIT
fail=0
chk() { if [ "$2" = "$3" ]; then echo "  ok  $1"; else echo "  FAIL $1: 期望[$2] 实际[$3]"; fail=1; fi; }

echo "== ① write_offline_vars 生成内容 =="
awk '/^write_offline_vars\(\)/,/^}/' "${OFFLINE}" > "${TMP}/fn.sh"
chk "函数可提取" "1" "$([ -s "${TMP}/fn.sh" ] && echo 1 || echo 0)"
# shellcheck disable=SC1090
source "${TMP}/fn.sh"
LOCAL_REPO_DIR="/opt/cubestack-installer/deployments/offline-files/kubespray/v2.32.0"
CONTAINER_RUNTIME="containerd"
REMOTE_USER="ubuntu"
INVENTORY_DIR="${TMP}/inv"
write_offline_vars
OUT="${INVENTORY_DIR}/group_vars/all/offline.yml"
chk "offline.yml 已生成" "1" "$([ -s "${OUT}" ] && echo 1 || echo 0)"
chk "download_cache_dir=LOCAL_REPO_DIR" "1" "$(grep -qF "download_cache_dir: \"${LOCAL_REPO_DIR}\"" "${OUT}" && echo 1 || echo 0)"
chk "local_release_dir=LOCAL_REPO_DIR" "1" "$(grep -qF "local_release_dir: \"${LOCAL_REPO_DIR}\"" "${OUT}" && echo 1 || echo 0)"
chk "download_keep_remote_cache: true" "1" "$(grep -q '^download_keep_remote_cache: true$' "${OUT}" && echo 1 || echo 0)"
chk "ansible_user 兜底" "1" "$(grep -q '^ansible_user: "ubuntu"$' "${OUT}" && echo 1 || echo 0)"
# 过期文件必须被无条件覆盖(旧缺陷只写"不存在时")
printf 'stale: true\ndownload_cache_dir: "/home/old/path"\n' > "${OUT}"
write_offline_vars "${OUT}"
chk "无条件覆盖过期 offline.yml" "0" "$(grep -c 'stale\|/home/old/path' "${OUT}" || true)"
chk "install+scale 都调用 write_offline_vars" "2" "$(grep -c 'write_offline_vars "\${OFFLINE_VARS}"' "${OFFLINE}")"
chk "scale 无 if [ ! -f OFFLINE_VARS ] 旧守卫" "0" "$(grep -c 'if \[ ! -f "\${OFFLINE_VARS}" \]' "${OFFLINE}")"

echo "== ② 仓库不携带/不入镜像过期 offline.yml =="
chk "inventory offline.yml 未被 git 跟踪" "1" "$(git -C "${REPO_ROOT}" ls-files --error-unmatch deployments/kubespray/inventory/cubestack-cluster/group_vars/all/offline.yml >/dev/null 2>&1; echo $?)"
chk ".dockerignore 排除 offline.yml" "1" "$(grep -q 'group_vars/all/offline.yml' "${REPO_ROOT}/.dockerignore" && echo 1 || echo 0)"
chk ".gitignore 忽略 offline.yml" "1" "$(grep -q 'group_vars/all/offline.yml' "${REPO_ROOT}/.gitignore" && echo 1 || echo 0)"

echo "== ③ GPU chart sync auto 离线不探测公网 =="
_run_sync() { # <module> <case_var> <probe_fn> <online_deploy> <sync_mode> <probe_rc> <err_file>
    local mod="$1" var="$2" probe="$3" onl="$4" mode="$5" prc="$6" errf="$7" block
    block="$(sed -n "/^case \"\${${var}}\" in/,/^esac$/p" "${mod}")"
    (
        set +e
        SYNC_MODE="${mode}"; ONLINE_DEPLOY="${onl}"; _MODE=""
        err() { echo "$*" >> "${errf}"; }
        _rocm_reachable() { echo called >> "${errf}"; [ "${prc}" = "0" ]; }
        _nvcr_reachable() { echo called >> "${errf}"; [ "${prc}" = "0" ]; }
        eval "${block}"
        printf '%s' "${_MODE}"
    )
}
: > "${TMP}/amd-off.err"
chk "AMD auto + 离线 → offline(不探测)" "offline" "$(_run_sync "${AMD}" SYNC_MODE _rocm_reachable false auto 0 "${TMP}/amd-off.err")"
chk "AMD 离线未调用 _rocm_reachable" "0" "$(grep -c called "${TMP}/amd-off.err" || true)"
: > "${TMP}/amd-on.err"
chk "AMD auto + 在线 + 可达 → online" "online" "$(_run_sync "${AMD}" SYNC_MODE _rocm_reachable true auto 0 "${TMP}/amd-on.err")"
: > "${TMP}/nv-off.err"
chk "NVIDIA auto + 离线 → offline(不探测)" "offline" "$(_run_sync "${NVIDIA}" SYNC_MODE _nvcr_reachable false auto 0 "${TMP}/nv-off.err")"
chk "NVIDIA 离线未调用 _nvcr_reachable" "0" "$(grep -c called "${TMP}/nv-off.err" || true)"
: > "${TMP}/nv-on.err"
chk "NVIDIA auto + 在线 + 可达 → online" "online" "$(_run_sync "${NVIDIA}" SYNC_MODE _nvcr_reachable true auto 0 "${TMP}/nv-on.err")"
chk "AMD 显式 offline + 在线模式仍 offline" "offline" "$(_run_sync "${AMD}" SYNC_MODE _rocm_reachable true offline 0 "${TMP}/amd-x.err")"

echo "== ④ MetaX driver-image 离线不回退公网 =="
awk '/^push_extra\(\) \{/,/^}/' "${METAX}" > "${TMP}/push_extra.sh"
chk "push_extra 可提取" "1" "$([ -s "${TMP}/push_extra.sh" ] && echo 1 || echo 0)"
_metax_run() { # <online_mode> <logfile>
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
        # shellcheck disable=SC1090
        source "${TMP}/push_extra.sh"
        CUBESTACK_ONLINE="$1" push_extra driver-image "cr.metax-tech.com/public-cloud-release/driver-image:test" >/dev/null 2>&1
    )
}
: > "${TMP}/metax-off.log"
_metax_run 0 "${TMP}/metax-off.log"
chk "离线模式不尝试 docker:// 公网拉取" "0" "$(grep -c 'PUSH docker://cr.metax-tech.com' "${TMP}/metax-off.log" || true)"
: > "${TMP}/metax-on.log"
_metax_run 1 "${TMP}/metax-on.log"
chk "在线模式保留公网回退" "1" "$(grep -c 'PUSH docker://cr.metax-tech.com' "${TMP}/metax-on.log" || true)"

echo ""
if [ "${fail}" = "0" ]; then echo "✅ test-offline-only-guard: 全部通过"; else echo "❌ test-offline-only-guard: 有失败"; fi
exit "${fail}"
