#!/bin/bash
# test-extra-modules-dirs.sh — CUBESTACK_EXTRA_MODULES_DIRS regression
# Default behavior must stay unchanged; extra roots merge into a temporary
# modules dir; duplicate files/keys must fail.
# Usage: bash deployments/scripts/tools/tests/test-extra-modules-dirs.sh
set -uo pipefail
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../../.." && pwd)"
LIB_COMMON="${REPO_ROOT}/deployments/scripts/lib-common.sh"
LIB_MODULE="${REPO_ROOT}/deployments/scripts/lib-module.sh"
TMP="$(mktemp -d)"
_cleanup_merged() {
    find "${REPO_ROOT}/deployments/scripts" -maxdepth 1 -type d \
        -name '.modules-merged.*' -exec rm -rf {} + 2>/dev/null || true
}
trap '_cleanup_merged; rm -rf "${TMP}"' EXIT
_cleanup_merged
fail=0
chk() { if [ "$2" = "$3" ]; then echo "  ok  $1"; else echo "  FAIL $1: expected[$2] actual[$3]"; fail=1; fi; }
chk_not() { if [ "$2" != "$3" ]; then echo "  ok  $1"; else echo "  FAIL $1: unexpected[$3]"; fail=1; fi; }
chk_contains() { if grep -qF -- "$2" "$3" 2>/dev/null; then echo "  ok  $1"; else echo "  FAIL $1: [$3] missing [$2]"; fail=1; fi; }

mkdir -p "${TMP}/extra/03_addon"
cat > "${TMP}/extra/03_addon/99_test_extra.sh" <<'EOF'
#!/bin/bash
# MODULE: test_extra
# DESC: extra module test
# PHASE: addon
# DEFAULT: 0
# REPEAT: 0
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/../../lib-common.sh"
echo "extra_module_lib_common_ok"
EOF

# Default: no merge, no extra key.
out="$(bash -c 'source "$1" >/dev/null 2>&1; source "$2"; discover_modules; module_index test_extra' _ "${LIB_COMMON}" "${LIB_MODULE}")"
chk "default keeps extra module absent" "-1" "${out}"

# Extra root (modules/ with 03_addon/): merged and discoverable.
out="$(bash -c 'CUBESTACK_EXTRA_MODULES_DIRS="$1"; source "$2" >/dev/null 2>&1; source "$3"; discover_modules; module_index test_extra' _ "${TMP}/extra" "${LIB_COMMON}" "${LIB_MODULE}")"
chk_not "extra root discovers module" "-1" "${out}"
merged="$(bash -c 'CUBESTACK_EXTRA_MODULES_DIRS="$1"; source "$2" >/dev/null 2>&1; source "$3"; echo "${MODULES_DIR}"' _ "${TMP}/extra" "${LIB_COMMON}" "${LIB_MODULE}")"
chk_not "extra root changes MODULES_DIR" "${REPO_ROOT}/deployments/scripts/modules" "${merged}"
if [ -L "${merged}/03_addon/99_test_extra.sh" ]; then echo "  ok  extra module is symlinked"; else echo "  FAIL extra module symlink missing"; fail=1; fi
if bash "${merged}/03_addon/99_test_extra.sh" 2>/dev/null | grep -qF "extra_module_lib_common_ok"; then
    echo "  ok  merged module resolves lib-common"
else
    echo "  FAIL merged module cannot resolve lib-common"; fail=1
fi

# Child process (e.g. cluster-teardown.sh) reuses the exported merged root.
out="$(bash -c 'CUBESTACK_MODULES_MERGED="$1"; source "$2" >/dev/null 2>&1; source "$3"; discover_modules; module_index test_extra' _ "${merged}" "${LIB_COMMON}" "${LIB_MODULE}")"
chk_not "child reuses merged root" "-1" "${out}"

# Extra phase dir directly: also accepted.
out="$(bash -c 'CUBESTACK_EXTRA_MODULES_DIRS="$1"; source "$2" >/dev/null 2>&1; source "$3"; discover_modules; module_index test_extra' _ "${TMP}/extra/03_addon" "${LIB_COMMON}" "${LIB_MODULE}")"
chk_not "extra phase dir discovers module" "-1" "${out}"

# 自包含平台安装器(扁平布局 + 顶层 deploy.sh; 2026-11-26 refactor): 不合并、不报错,
# 记录 CUBESTACK_PLATFORM_MODULES_DIR 供 54_platform_modules 适配模块调用; 内置模块照常发现。
mkdir -p "${TMP}/platform"
printf '#!/bin/bash\nexit 0\n' > "${TMP}/platform/deploy.sh"
chmod +x "${TMP}/platform/deploy.sh"
plat="$(bash -c 'CUBESTACK_EXTRA_MODULES_DIRS="$1"; source "$2" >/dev/null 2>&1; source "$3"; discover_modules; printf "%s\t%s\t%s" "${CUBESTACK_PLATFORM_MODULES_DIR:-}" "$(module_index k8s_deploy)" "$( [ -f "${MODULES_DIR}/deploy.sh" ] && echo yes || echo no )"' _ "${TMP}/platform" "${LIB_COMMON}" "${LIB_MODULE}")"
IFS=$'\t' read -r _pdir _pidx _pdeploy <<<"${plat}"
chk "platform dir recorded" "${TMP}/platform" "${_pdir}"
chk_not "platform dir keeps built-in modules discoverable" "-1" "${_pidx}"
chk "platform deploy.sh not merged into module root" "no" "${_pdeploy}"
# 混合: 阶段布局 extra + 自包含平台目录 —— 前者合并, 后者只记录。
plat2="$(bash -c 'CUBESTACK_EXTRA_MODULES_DIRS="$1:$2"; source "$3" >/dev/null 2>&1; source "$4"; discover_modules; printf "%s\t%s\t%s" "$(module_index test_extra)" "${CUBESTACK_PLATFORM_MODULES_DIR:-}" "$( [ -f "${MODULES_DIR}/deploy.sh" ] && echo yes || echo no )"' _ "${TMP}/extra" "${TMP}/platform" "${LIB_COMMON}" "${LIB_MODULE}")"
IFS=$'\t' read -r _midx _mpdir _mdeploy <<<"${plat2}"
chk_not "mixed extra roots keep phase module" "-1" "${_midx}"
chk "mixed extra roots record platform dir" "${TMP}/platform" "${_mpdir}"
chk "mixed extra roots do not merge deploy.sh" "no" "${_mdeploy}"
# 第二个自包含平台根必须显式失败: 只记录单个 CUBESTACK_PLATFORM_MODULES_DIR, 后一个会静默
# 覆盖前一个, 适配模块于是永远不调用第一个安装器, 而部署仍报成功。
mkdir -p "${TMP}/platform2"
printf '#!/bin/bash\nexit 0\n' > "${TMP}/platform2/deploy.sh"
chmod +x "${TMP}/platform2/deploy.sh"
if bash -c 'CUBESTACK_EXTRA_MODULES_DIRS="$1:$2"; source "$3" >/dev/null 2>&1; source "$4"' _ "${TMP}/platform" "${TMP}/platform2" "${LIB_COMMON}" "${LIB_MODULE}" >"${TMP}/twoplat.log" 2>&1; then
    echo "  FAIL second standalone platform root should fail"; fail=1
else
    echo "  ok  second standalone platform root rejected"
    chk_contains "second platform root message" "multiple standalone platform modules dirs" "${TMP}/twoplat.log"
fi

# 重复合并(load_config 之后路径才确定, 同一进程会合并两次): 幂等, 不自我嵌套。
first="$(bash -c 'CUBESTACK_EXTRA_MODULES_DIRS="$1"; source "$2" >/dev/null 2>&1; source "$3"; discover_modules; a=$(module_index test_extra); cs_merge_modules_dirs; discover_modules; b=$(module_index test_extra); printf "%s %s %s" "${a}" "${b}" "${#MODULE_KEY[@]}"' _ "${TMP}/extra" "${LIB_COMMON}" "${LIB_MODULE}")"
chk "重复合并后模块仍在且总数不变" "${first%% *} ${first%% *} ${first##* }" "${first}"
merged2="$(bash -c 'CUBESTACK_EXTRA_MODULES_DIRS="$1"; source "$2" >/dev/null 2>&1; source "$3"; cs_merge_modules_dirs; cs_merge_modules_dirs; echo "${MODULES_DIR}"' _ "${TMP}/extra" "${LIB_COMMON}" "${LIB_MODULE}")"
if [ -L "${merged2}/03_addon/99_test_extra.sh" ]; then
    echo "  ok  二次合并的软链仍指向源文件"
else
    echo "  FAIL 二次合并后软链丢失"; fail=1
fi
case "$(readlink -f "${merged2}/03_addon/99_test_extra.sh")" in
    "${TMP}/extra/"*) echo "  ok  二次合并没有自我嵌套" ;;
    *) echo "  FAIL 二次合并指向了错误位置: $(readlink -f "${merged2}/03_addon/99_test_extra.sh")"; fail=1 ;;
esac

# Duplicate file name must fail during merge.
mkdir -p "${TMP}/dupfile/03_addon"
cat > "${TMP}/dupfile/03_addon/02_ceph.sh" <<'EOF'
#!/bin/bash
# MODULE: dup_file
# DESC: duplicate file
# PHASE: addon
EOF
if bash -c 'CUBESTACK_EXTRA_MODULES_DIRS="$1"; source "$2" >/dev/null 2>&1; source "$3"' _ "${TMP}/dupfile" "${LIB_COMMON}" "${LIB_MODULE}" >"${TMP}/dupfile.log" 2>&1; then
    echo "  FAIL duplicate file should fail"; fail=1
else
    echo "  ok  duplicate file rejected"
    chk_contains "duplicate file message" "duplicate module file" "${TMP}/dupfile.log"
fi

# Duplicate module key must fail in discover_modules.
mkdir -p "${TMP}/dupkey/03_addon"
cat > "${TMP}/dupkey/03_addon/98_dupkey.sh" <<'EOF'
#!/bin/bash
# MODULE: ceph
# DESC: duplicate key
# PHASE: addon
EOF
if bash -c 'CUBESTACK_EXTRA_MODULES_DIRS="$1"; source "$2" >/dev/null 2>&1; source "$3"; discover_modules' _ "${TMP}/dupkey" "${LIB_COMMON}" "${LIB_MODULE}" >"${TMP}/dupkey.log" 2>&1; then
    echo "  FAIL duplicate key should fail"; fail=1
else
    echo "  ok  duplicate key rejected"
    chk_contains "duplicate key message" "duplicate module key" "${TMP}/dupkey.log"
fi

exit "${fail}"
