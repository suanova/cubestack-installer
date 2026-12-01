#!/bin/bash
# ============================================================
# test-gpu-vendor-probe.sh — GPU 厂商探测 / "纯 CPU"判定离线回归
# 背景(2026-10-22 用户口径): 只有 NVIDIA、沐曦、AMD GPU **都未检测到** 才允许提示
#   "纯 CPU 环境"; 任一厂商有卡都不能称为纯 CPU。
# 覆盖:
#   ① NVIDIA only(2 0 0)      → 非纯 CPU
#   ② 沐曦 only(0 2 0)        → 非纯 CPU
#   ③ AMD only(0 0 2)         → 非纯 CPU
#   ④ 两厂商都有(2 2 0)       → 非纯 CPU
#   ⑤ 三厂商都无(0 0 0)       → 纯 CPU
#   ⑥ mx-smi 不可用(0 unknown 0) → 不判定为纯 CPU
#   ⑦ AMD 探测未知(0 0 unknown)  → 不判定为纯 CPU
#   ⑧ SSH 失败                 → "0 unknown unknown", 不判定为纯 CPU
# 隔离: 假 ssh(纯离线, 不连集群)
# 用法: bash deployments/scripts/tools/tests/test-gpu-vendor-probe.sh
# ============================================================
set -uo pipefail
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../../.." && pwd)"
LIB="${REPO_ROOT}/deployments/scripts/lib-common.sh"
TMP="$(mktemp -d)"; trap 'rm -rf "${TMP}"' EXIT
fail=0
chk() { if [ "$2" = "$3" ]; then echo "  ok  $1"; else echo "  FAIL $1: 期望[$2] 实际[$3]"; fail=1; fi; }
chk_rc() { if [ "$2" = "$3" ]; then echo "  ok  $1"; else echo "  FAIL $1: 期望退出码[$2] 实际[$3]"; fail=1; fi; }

cat > "${TMP}/cluster.conf" <<'EOF'
NODES=("master,m1,10.0.0.1,root,-")
SSH_USER="root"
EOF
mkdir -p "${TMP}/bin"
cat > "${TMP}/bin/ssh" <<'FAKE'
#!/bin/bash
[ "${FAKE_SSH_FAIL:-0}" = "1" ] && exit 255
# node_gpu_probe 通过 "WITH_AMD=1 bash -s" 请求第三字段;
# 未请求时模拟旧契约(只输出前两字段)。
case "$*" in
    *WITH_AMD=1*)
        printf '%s\n' "${FAKE_GPU_PROBE:-0 unknown unknown}" ;;
    *)
        printf '%s\n' "${FAKE_GPU_PROBE:-0 unknown}" | awk '{print $1, $2}' ;;
esac
FAKE
chmod +x "${TMP}/bin/ssh"

_probe() {   # _probe <gpu-probe fixture> [ssh-fail] → 三字段(含 AMD)
    (
        export PATH="${TMP}/bin:${PATH}"
        export CLUSTER_CONF="${TMP}/cluster.conf"
        export SSH_KEY="${TMP}/fake-key"
        export FAKE_GPU_PROBE="$1"
        export FAKE_SSH_FAIL="${2:-0}"
        set +u
        # shellcheck disable=SC1090
        source "${LIB}" >/dev/null 2>&1
        node_gpu_probe 10.0.0.1 root 1
    )
}
_probe_legacy() {   # _probe_legacy <fixture> [ssh-fail] → 旧两字段契约
    (
        export PATH="${TMP}/bin:${PATH}"
        export CLUSTER_CONF="${TMP}/cluster.conf"
        export SSH_KEY="${TMP}/fake-key"
        export FAKE_GPU_PROBE="$1"
        export FAKE_SSH_FAIL="${2:-0}"
        set +u
        # shellcheck disable=SC1090
        source "${LIB}" >/dev/null 2>&1
        node_gpu_probe 10.0.0.1 root
    )
}
_pure() {    # _pure <nv> <mx> <amd> → 0=纯 CPU / 1=非纯 CPU
    (
        set +u
        # shellcheck disable=SC1090
        source "${LIB}" >/dev/null 2>&1
        node_gpu_is_pure_cpu "$1" "$2" "$3"
    )
}

echo "== ① NVIDIA only: 非纯 CPU =="
chk "探测输出" "2 0 0" "$(_probe '2 0 0')"
_pure 2 0 0; chk_rc "纯 CPU 判定" "1" "$?"

echo "== ② 沐曦 only: 非纯 CPU =="
chk "探测输出" "0 2 0" "$(_probe '0 2 0')"
_pure 0 2 0; chk_rc "纯 CPU 判定" "1" "$?"

echo "== ③ AMD only: 非纯 CPU =="
chk "探测输出" "0 0 2" "$(_probe '0 0 2')"
_pure 0 0 2; chk_rc "纯 CPU 判定" "1" "$?"

echo "== ④ 两厂商都有: 非纯 CPU =="
chk "探测输出" "2 2 0" "$(_probe '2 2 0')"
_pure 2 2 0; chk_rc "纯 CPU 判定" "1" "$?"

echo "== ⑤ 三厂商都无: 纯 CPU =="
chk "探测输出" "0 0 0" "$(_probe '0 0 0')"
_pure 0 0 0; chk_rc "纯 CPU 判定" "0" "$?"

echo "== ⑥ mx-smi 不可用: 不判定纯 CPU =="
chk "探测输出" "0 unknown 0" "$(_probe '0 unknown 0')"
_pure 0 unknown 0; chk_rc "纯 CPU 判定" "1" "$?"

echo "== ⑦ AMD 探测未知: 不判定纯 CPU =="
chk "探测输出" "0 0 unknown" "$(_probe '0 0 unknown')"
_pure 0 0 unknown; chk_rc "纯 CPU 判定" "1" "$?"

echo "== ⑧ SSH 失败: 不判定纯 CPU =="
chk "探测输出" "0 unknown unknown" "$(_probe '0 0 0' 1)"
_pure 0 unknown unknown; chk_rc "纯 CPU 判定" "1" "$?"

echo "== ⑨ 旧两字段契约兼容 =="
chk "默认输出仅两字段" "2 0" "$(_probe_legacy '2 0 0')"
chk "SSH 失败默认两字段" "0 unknown" "$(_probe_legacy '0 0 0' 1)"

echo "== ⑦ 宿主驱动选择: PCI 状态未知必须回退容器驱动 =="
MOD="${REPO_ROOT}/deployments/scripts/modules/03_addon/06_metax_gpu.sh"
_DRV_BLOCK="$(sed -n '/_DRIVER_DEPLOY="\${METAX_DRIVER_DEPLOY:-auto}"/,/^esac$/p' "${MOD}")"
[ -n "${_DRV_BLOCK}" ] || { echo "  FAIL 无法抽取驱动选择块"; fail=1; }
_drv() {  # <has_gpu_node> <pci_no_driver> <pci_unknown>
    (
        set +u
        HAS_GPU_NODE="$1" METAX_PCI_NO_DRIVER="$2" METAX_PCI_UNKNOWN="$3"
        err() { :; }; ok() { :; }; say() { :; }; warn() { :; }
        eval "${_DRV_BLOCK}"
        printf '%s' "${_DRIVER_DEPLOY}"
    )
}
chk "全部已知且 mx-smi 可用 → host 驱动" "false" "$(_drv 1 0 0)"
chk "有 PCI 节点缺宿主驱动 → 容器驱动" "true" "$(_drv 1 1 0)"
chk "任一节点 PCI 探测未知 → 容器驱动兜底" "true" "$(_drv 1 0 1)"
chk "无 GPU 节点 → 容器驱动(原行为)" "true" "$(_drv 0 0 0)"

echo ""
if [ "${fail}" = "0" ]; then
    echo "✅ test-gpu-vendor-probe: 全部通过"
else
    echo "❌ test-gpu-vendor-probe: 存在失败项"
fi
exit "${fail}"
