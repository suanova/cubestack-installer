#!/bin/bash
# ============================================================
# test-amd-driver-policy.sh — AMD 驱动裁决离线回归
# 覆盖 `16_amd_gpu.sh` 的 `case "${DRIVER_MODE}"` 区块:
#   ① auto + 有卡 + 宿主驱动 yes        → inbox
#   ② auto + 有卡 + 宿主驱动 no         → fail-fast(exit 1)
#   ③ auto + 有卡 + 宿主驱动 unknown    → 不中断(inbox + 告警)
#   ④ auto + 无卡                       → inbox
#   ⑤ inbox + 有卡 + 宿主驱动 no        → 不中断(显式覆盖, 仅告警)
#   ⑥ kmm + DRIVER_IMAGE 为空           → exit 1
#   ⑦ kmm + DRIVER_IMAGE 带 tag         → exit 1
#   ⑧ kmm + 合法配置(CRD/skopeo 均可)   → kmm
# 隔离: 抽取模块内 case 块, mock err/warn/ok/say/SSH/skopeo。
# 用法: bash deployments/scripts/tools/tests/test-amd-driver-policy.sh
# ============================================================
set -uo pipefail
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../../.." && pwd)"
MOD="${REPO_ROOT}/deployments/scripts/modules/03_addon/16_amd_gpu.sh"
TMP="$(mktemp -d)"; trap 'rm -rf "${TMP}"' EXIT
fail=0
chk() { if [ "$2" = "$3" ]; then echo "  ok  $1"; else echo "  FAIL $1: 期望[$2] 实际[$3]"; fail=1; fi; }

BLOCK="$(sed -n '/^case "${DRIVER_MODE}" in/,/^esac$/p' "${MOD}")"
[ -n "${BLOCK}" ] || { echo "FAIL 无法抽取驱动裁决块"; exit 1; }

_run() {   # _run <mode> <driver_image> <host_driver|none> <has_gpu 0|1> <skopeo_rc>
    (
        set +u
        DRIVER_MODE="$1"
        DRIVER_IMAGE="$2"
        DRIVER_VERSION="6.2.2"
        _DRIVER_RESOLVED="inbox"; _KMM="false"; _DRIVER_ENABLE="false"
        GPU_NODES=()
        declare -A GPU_HOST_DRIVER=()
        if [ "$4" = "1" ]; then
            GPU_NODES=("n1 10.0.0.1 6.8.0-136-generic 24.04")
            [ "$3" = "none" ] || GPU_HOST_DRIVER["n1"]="$3"
        fi
        err()  { :; }
        warn() { :; }
        ok()   { :; }
        say()  { :; }
        SSH()  { return 0; }
        _skopeo_rc="${5:-0}"
        skopeo() { return "${_skopeo_rc}"; }
        eval "${BLOCK}"
        printf '%s %s %s' "${_DRIVER_RESOLVED}" "${_KMM}" "${_DRIVER_ENABLE}"
    )
}

echo "== ① auto + 有卡 + 宿主驱动 yes =="
chk "inbox/false/false" "inbox false false" "$(_run auto repo/kmod yes 1 0)"

echo "== ② auto + 有卡 + 宿主驱动 no =="
out="$(_run auto repo/kmod no 1 0)"; rc=$?
chk "exit 1" "1" "${rc}"

echo "== ③ auto + 有卡 + 宿主驱动 unknown =="
out="$(_run auto repo/kmod unknown 1 0)"; rc=$?
chk "不中断" "0" "${rc}"
chk "仍是 inbox" "inbox false false" "${out}"

echo "== ④ auto + 无卡 =="
chk "inbox/false/false" "inbox false false" "$(_run auto repo/kmod none 0 0)"

echo "== ⑤ inbox + 有卡 + 宿主驱动 no =="
out="$(_run inbox repo/kmod no 1 0)"; rc=$?
chk "不中断(显式覆盖)" "0" "${rc}"
chk "仍是 inbox" "inbox false false" "${out}"

echo "== ⑥ kmm + DRIVER_IMAGE 为空 =="
out="$(_run kmm "" yes 1 0)"; rc=$?
chk "exit 1" "1" "${rc}"

echo "== ⑦ kmm + DRIVER_IMAGE 带 tag =="
out="$(_run kmm repo/kmod:v1 yes 1 0)"; rc=$?
chk "exit 1" "1" "${rc}"

echo "== ⑧ kmm + 合法配置 =="
chk "kmm/true/true" "kmm true true" "$(_run kmm repo/kmod yes 1 0)"

echo "== ⑨ kmm + 预编译镜像缺失 =="
out="$(_run kmm repo/kmod yes 1 1)"; rc=$?
chk "exit 1" "1" "${rc}"

echo ""
if [ "${fail}" = "0" ]; then
    echo "✅ test-amd-driver-policy: 全部通过"
else
    echo "❌ test-amd-driver-policy: 存在失败项"
fi
exit "${fail}"
