#!/bin/bash
# ============================================================
# test-nvidia-host-driver.sh — 宿主 NVIDIA 驱动探测 / 预编译门禁跳过回归
# 背景(2026-10-22 实机): 节点已有可用宿主驱动 580.178.04, operator 会自动打
#   nvidia.com/gpu.deploy.driver=pre-installed 并跳过 595 驱动 DaemonSet;
#   但安装器旧门禁仍按预编译内核白名单拦截(内核 198 无镜像 → 误判必须降内核)。
# 覆盖:
#   ① nvidia-smi -L 成功 → yes
#   ①b 真实探测逻辑: nvidia-smi 失败/缺失 → no(不再用 /proc/driver/nvidia/version 兜底)
#   ①c 旧版托管 shim(/usr/local/bin, 带标记)必须在探测前清理, 移除失败不判 yes
#   ② 无驱动 → no
#   ③ SSH 失败 → unknown(保守, 不当作 yes)
#   ④ 模块: 宿主驱动可用时跳过预编译内核门禁, 只为需要的节点内核准备驱动镜像
# 隔离: 假 ssh(纯离线; FAKE_SSH_EXEC=1 时在本地执行远端脚本以验证真实分支)
# 用法: bash deployments/scripts/tools/tests/test-nvidia-host-driver.sh
# ============================================================
set -uo pipefail
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../../.." && pwd)"
LIB="${REPO_ROOT}/deployments/scripts/lib-common.sh"
MOD="${REPO_ROOT}/deployments/scripts/modules/03_addon/08_nvidia_gpu.sh"
TMP="$(mktemp -d)"; trap 'rm -rf "${TMP}"' EXIT
fail=0
chk() { if [ "$2" = "$3" ]; then echo "  ok  $1"; else echo "  FAIL $1: 期望[$2] 实际[$3]"; fail=1; fi; }
chk_contains() { if grep -qF -- "$2" "$3" 2>/dev/null; then echo "  ok  $1"; else echo "  FAIL $1: [$3] 未包含 [$2]"; fail=1; fi; }
chk_not_contains() { if grep -qF -- "$2" "$3" 2>/dev/null; then echo "  FAIL $1: [$3] 不应包含 [$2]"; fail=1; else echo "  ok  $1"; fi; }

cat > "${TMP}/cluster.conf" <<'EOF'
NODES=("master,m1,10.0.0.1,root,-")
SSH_USER="root"
EOF
mkdir -p "${TMP}/bin"
cat > "${TMP}/bin/ssh" <<'FAKE'
#!/bin/bash
[ "${FAKE_SSH_FAIL:-0}" = "1" ] && exit 255
if [ "${FAKE_SSH_EXEC:-0}" = "1" ]; then
    # 最后一个参数 = 远端脚本; 用受控 PATH 在本地执行, 真实走一遍探测分支
    for _last; do :; done
    PATH="${FAKE_EXEC_PATH:?}" exec /bin/bash -c "${_last}"
fi
if [ -n "${FAKE_SSH_DUMP:-}" ]; then
    # 最后一个参数 = 远端脚本; 落盘供断言探测载荷(不执行)
    for _last; do :; done
    printf '%s\n' "${_last}" > "${FAKE_SSH_DUMP}"
    exit 0
fi
printf '%s\n' "${FAKE_HOST_DRV:-no}"
FAKE
chmod +x "${TMP}/bin/ssh"

_probe() {   # _probe <yes|no> [ssh-fail]
    (
        export PATH="${TMP}/bin:${PATH}"
        export CLUSTER_CONF="${TMP}/cluster.conf"
        export SSH_KEY="${TMP}/fake-key"
        export FAKE_HOST_DRV="$1"
        export FAKE_SSH_FAIL="${2:-0}"
        set +u
        # shellcheck disable=SC1090
        source "${LIB}" >/dev/null 2>&1
        node_host_nvidia_driver_works 10.0.0.1 root
    )
}

_probe_exec() {   # _probe_exec <yes|no|missing>: 本地执行远端脚本, 验证真实探测分支
    local _bin="${TMP}/exec-bin"
    mkdir -p "${_bin}"
    rm -f "${_bin}/nvidia-smi"
    case "$1" in
        yes) printf '#!/bin/bash\nexit 0\n' > "${_bin}/nvidia-smi"; chmod +x "${_bin}/nvidia-smi" ;;
        no)  printf '#!/bin/bash\nexit 1\n' > "${_bin}/nvidia-smi"; chmod +x "${_bin}/nvidia-smi" ;;
        missing) : ;;
    esac
    (
        export PATH="${TMP}/bin:${PATH}"
        export CLUSTER_CONF="${TMP}/cluster.conf"
        export SSH_KEY="${TMP}/fake-key"
        export FAKE_SSH_EXEC=1
        export FAKE_EXEC_PATH="${_bin}"
        set +u
        # shellcheck disable=SC1090
        source "${LIB}" >/dev/null 2>&1
        node_host_nvidia_driver_works 10.0.0.1 root
    )
}

_probe_dump() {   # 落盘真实发给远端的探测脚本(不执行)
    (
        export PATH="${TMP}/bin:${PATH}"
        export CLUSTER_CONF="${TMP}/cluster.conf"
        export SSH_KEY="${TMP}/fake-key"
        export FAKE_SSH_DUMP="${TMP}/remote-probe.sh"
        rm -f "${FAKE_SSH_DUMP}"
        set +u
        # shellcheck disable=SC1090
        source "${LIB}" >/dev/null 2>&1
        node_host_nvidia_driver_works 10.0.0.1 root >/dev/null
    )
    cat "${TMP}/remote-probe.sh"
}

echo "== ① 宿主驱动可用 → yes =="
chk "探测结果" "yes" "$(_probe yes)"

echo "== ①b 真实探测逻辑(本地执行远端脚本; 不再用 /proc 兜底) =="
# 卸载 operator 后内核模块会保持加载到重启, /proc/driver/nvidia/version 仍可读;
# 若拿它当 yes, 会跳过预编译驱动准备 → 重装时 driver DS ImagePullBackOff(2026-10-23 CodeRabbit)。
chk "nvidia-smi 成功 → yes" "yes" "$(_probe_exec yes)"
chk "nvidia-smi 失败 → no" "no" "$(_probe_exec no)"
chk "无 nvidia-smi → no(不因 /proc 存在而误报)" "no" "$(_probe_exec missing)"
chk "探测函数不再引用 /proc 兜底" "0" \
    "$(awk '/^node_host_nvidia_driver_works\(\) \{/{f=1} f{print} f&&/^\}$/{exit}' "${LIB}" \
        | grep -cF 'proc/driver/nvidia/version' || true)"

echo "== ①c 探测前清理旧版托管 shim(2026-12-01 CodeRabbit) =="
# 旧版 shim 在 /usr/local/bin(默认 PATH), 驱动根就绪时 nvidia-smi -L 会成功 →
# 被误判为宿主驱动: 节点跳过预编译门禁/驱动准备, 且 shim 阶段因 GPU_HOST_DRIVER=yes 直接跳过,
# 托管 shim 永远清理不掉。要求: 探测前移除带标记的托管文件, 原生/自定义文件不动。
_probe_dump > "${TMP}/remote-probe.sh"
chk_contains "探测载荷含托管 shim 标记检查" 'cubestack-nvidia-smi-shim' "${TMP}/remote-probe.sh"
chk_contains "探测载荷定位默认 PATH 的旧版 shim" '_shim=/usr/local/bin/nvidia-smi' "${TMP}/remote-probe.sh"
chk "托管 shim 移除后有二次复查(失败不判 yes)" "2" \
    "$(grep -cF 'cubestack-nvidia-smi-shim' "${TMP}/remote-probe.sh")"
_marker_line="$(grep -n 'cubestack-nvidia-smi-shim' "${TMP}/remote-probe.sh" | head -1 | cut -d: -f1)"
_rm_line="$(grep -n 'rm -f' "${TMP}/remote-probe.sh" | head -1 | cut -d: -f1)"
_probe_line="$(grep -n 'nvidia-smi -L' "${TMP}/remote-probe.sh" | head -1 | cut -d: -f1)"
chk "仅带托管标记才移除(标记检查先于 rm)" "yes" \
    "$([ -n "${_marker_line}" ] && [ -n "${_rm_line}" ] && [ "${_marker_line}" -lt "${_rm_line}" ] && echo yes || echo no)"
chk "清理先于宿主驱动探测" "yes" \
    "$([ -n "${_rm_line}" ] && [ -n "${_probe_line}" ] && [ "${_rm_line}" -lt "${_probe_line}" ] && echo yes || echo no)"
unset _marker_line _rm_line _probe_line

echo "== ② 无宿主驱动 → no =="
chk "探测结果" "no" "$(_probe no)"

echo "== ③ SSH 失败 → unknown(不当作可用) =="
chk "探测结果" "unknown" "$(_probe yes 1)"

echo "== ④ 模块门禁逻辑 =="
chk_contains "lib-common 探测函数" 'node_host_nvidia_driver_works()' "${LIB}"
chk_contains "模块调用宿主驱动探测" 'node_host_nvidia_driver_works "${NODE_IP}"' "${MOD}"
chk_contains "宿主驱动可用时跳过预编译门禁" 'pre-installed) → 跳过预编译内核门禁' "${MOD}"
chk_contains "只为需要的内核准备驱动镜像" 'KERNELS_NEEDED' "${MOD}"
chk_contains "所有节点都有宿主驱动时不再准备驱动镜像" '无需预编译驱动镜像/内核门禁' "${MOD}"

echo ""
if [ "${fail}" = "0" ]; then
    echo "✅ test-nvidia-host-driver: 全部通过"
else
    echo "❌ test-nvidia-host-driver: 存在失败项"
fi
exit "${fail}"
