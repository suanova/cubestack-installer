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

echo "---------------------------------------------"
if [ "${fail}" = "0" ]; then echo "✅ test-metax-maca-fallback: 全部通过"; else echo "❌ test-metax-maca-fallback: 有失败"; fi
exit "${fail}"
