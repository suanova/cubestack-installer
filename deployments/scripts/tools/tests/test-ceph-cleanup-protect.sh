#!/bin/bash
# test-ceph-cleanup-protect.sh — ceph-cleanup 数据 PVC 保护(离线)
#   覆盖: 纯函数判定 / 分类器缺失或失败 fail-closed / 生产 SCRIPT_DIR 回退 /
#         _assert_platform_data_safe 的 SSH 可达性语义(不可达=fail-closed) / CLI 派发(--check-platform-data 等)
set -uo pipefail
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../../.." && pwd)"
TOOL="${REPO_ROOT}/deployments/scripts/tools/k8s/ceph-cleanup.sh"
K8S_DIR="${REPO_ROOT}/deployments/scripts/tools/k8s"
PROD_SCRIPTS_DIR="${REPO_ROOT}/deployments/scripts"
# 被测纯函数用 SCRIPT_DIR 定位 platform-data-pvcs.py
export SCRIPT_DIR="${K8S_DIR}"
TMP="$(mktemp -d)"; trap 'rm -rf "${TMP}"' EXIT
fail=0
chk() { if [ "$2" = "$3" ]; then echo "  ok  $1"; else echo "  FAIL $1: 期望[$2] 实际[$3]"; fail=1; fi; }
chk_contains() { if [[ "$3" == *"$2"* ]]; then echo "  ok  $1"; else echo "  FAIL $1: 未包含 [$2]"; fail=1; fi; }
chk_absent() { if [[ "$3" != *"$2"* ]]; then echo "  ok  $1"; else echo "  FAIL $1: 不应包含 [$2](输出: $3)"; fail=1; fi; }

sed -n '/^_platform_data_guard_from_json() {/,/^}/p' "${TOOL}" > "${TMP}/fn1.sh"
sed -n '/^_assert_platform_data_safe() {/,/^}/p' "${TOOL}" > "${TMP}/fn2.sh"
cat > "${TMP}/stub.sh" <<'EOS'
err() { echo "ERR $*" >&2; }
warn() { echo "WARN $*" >&2; }
say() { :; }
EOS
cat > "${TMP}/stub2.sh" <<'EOS'
err() { echo "ERR $*" >&2; }
warn() { echo "WARN $*" >&2; }
say() { :; }
K=kubectl
SSH() { return "${FAKE_SSH_RC:-0}"; }
# 产线 lib-common 提供的版本树守卫定位/调用; 本测试不启用 release 路径。
platform_release_modules_dir() { return 1; }
_platform_release_data_check() { return 1; }
SSH_N() {
    case "${FAKE_PVC_MODE:-cat}" in
        fail)  return 1 ;;
        empty) return 0 ;;
        *)     cat "${FAKE_PVC_JSON:?}" ;;
    esac
}
EOS
run_fn() { bash -c 'source "$1"; source "$2"; shift 2; _platform_data_guard_from_json "$@"' _ "${TMP}/stub.sh" "${TMP}/fn1.sh" "$@"; }
# run_fn_dir <SCRIPT_DIR> <json> <allow>
run_fn_dir() {
    SCRIPT_DIR="$1" bash -c 'source "$1"; source "$2"; shift 2; _platform_data_guard_from_json "$@"' \
        _ "${TMP}/stub.sh" "${TMP}/fn1.sh" "$2" "$3"
}
# run_assert <json> <allow> <ssh_rc> <pvc_mode>
run_assert() {
    DELETE_PLATFORM_DATA="$2" FAKE_SSH_RC="$3" FAKE_PVC_MODE="$4" FAKE_PVC_JSON="$1" SCRIPT_DIR="${PROD_SCRIPTS_DIR}" \
        bash -c 'source "$1"; source "$2"; source "$3"; _assert_platform_data_safe' \
        _ "${TMP}/stub2.sh" "${TMP}/fn1.sh" "${TMP}/fn2.sh"
}

cat > "${TMP}/pvc.json" <<'JSON'
{"items":[{"metadata":{"namespace":"cubestack-system","name":"app-data-1","labels":{"cubestack.io/data":"true"}}}]}
JSON
cat > "${TMP}/registry.json" <<'JSON'
{"items":[{"metadata":{"namespace":"kube-system","name":"registry-pvc","labels":{"cubestack.io/data":"true"}}}]}
JSON
cat > "${TMP}/empty.json" <<'JSON'
{"items":[]}
JSON
mkdir -p "${TMP}/nopy" "${TMP}/badpy"
printf 'import sys\nsys.exit(1)\n' > "${TMP}/badpy/platform-data-pvcs.py"

echo "== ① 纯函数: 检测到数据 PVC =="
chk_contains "检测到数据 PVC 提示" "app-data-1" "$(run_fn "${TMP}/pvc.json" 0 2>&1)"
run_fn "${TMP}/pvc.json" 0 >/dev/null 2>&1; chk "未确认 rc=3" "3" "$?"
run_fn "${TMP}/pvc.json" 1 >/dev/null 2>&1; chk "已确认 rc=0" "0" "$?"

echo "== ② registry-pvc(即使带数据标签)不阻断 =="
run_fn "${TMP}/registry.json" 0 >/dev/null 2>&1; chk "registry-only rc=0" "0" "$?"
run_fn "${TMP}/empty.json" 0 >/dev/null 2>&1; chk "空列表 rc=0" "0" "$?"

echo "== ③ 分类器缺失/失败 → fail-closed =="
out="$(run_fn_dir "${TMP}/nopy" "${TMP}/pvc.json" 0 2>&1)"; rc=$?
chk "分类器缺失 rc=3" "3" "${rc}"
chk_contains "提示分类器缺失" "缺少 PVC 分类器" "${out}"
out="$(run_fn_dir "${TMP}/badpy" "${TMP}/pvc.json" 0 2>&1)"; rc=$?
chk "分类器失败 rc=3" "3" "${rc}"
chk_contains "提示分类器失败" "分类器执行失败" "${out}"

echo "== ④ 生产 SCRIPT_DIR(deployments/scripts)回退可用 =="
run_fn_dir "${PROD_SCRIPTS_DIR}" "${TMP}/pvc.json" 0 >/dev/null 2>&1
chk "生产路径 rc=3" "3" "$?"

echo "== ⑤ _assert_platform_data_safe(生产路径 + 假 SSH) =="
run_assert "${TMP}/pvc.json" 0 0 cat >/dev/null 2>&1; chk "数据 PVC rc=3" "3" "$?"
run_assert "${TMP}/pvc.json" 1 0 cat >/dev/null 2>&1; chk "DELETE=1 旁路 rc=0" "0" "$?"
out="$(run_assert "${TMP}/pvc.json" 0 1 cat 2>&1)"; rc=$?
chk "SSH 不可达 rc=3(fail-closed)" "3" "${rc}"
chk_contains "提示无法确认平台数据" "无法确认平台数据" "${out}"
out="$(run_assert "${TMP}/pvc.json" 0 0 fail 2>&1)"; rc=$?
chk "PVC 查询失败 rc=3" "3" "${rc}"
chk_contains "提示查询失败" "查询 PVC 失败" "${out}"
out="$(run_assert "${TMP}/pvc.json" 0 0 empty 2>&1)"; rc=$?
chk "PVC 查询为空 rc=3" "3" "${rc}"
chk_contains "提示返回空" "返回空" "${out}"
run_assert "${TMP}/registry.json" 0 0 cat >/dev/null 2>&1; chk "registry-only rc=0" "0" "$?"

echo "== ⑥ CLI 派发(假 ssh) =="
mkdir -p "${TMP}/bin"
cat > "${TMP}/bin/ssh" <<'EOS'
#!/bin/bash
# 近似 ssh 远端 shell: 远端命令文本里的 2>&1 >/dev/null || true 由本桩模拟。
cmd="$*"
echo "$cmd" >> "${FAKE_LOG:-/dev/null}"
case "$cmd" in
  *"get pvc -A -o json"*) cat "${FAKE_PVC_JSON:?}"; exit 0 ;;
  *"get cephcluster"*"--ignore-not-found -o name 2>&1 >/dev/null || true")
      echo 'error: the server could not find the requested resource'; exit 0 ;;
  *"get cephcluster"*)
      echo 'error: the server could not find the requested resource' >&2; exit 1 ;;
  *) exit 0 ;;
esac
EOS
chmod +x "${TMP}/bin/ssh"
printf 'NODES=("master,m1,10.255.255.1,ubuntu,p")\n' > "${TMP}/cluster.conf"
cli() {  # <pvc-json> [args...]
    : > "${TMP}/ssh.log"
    PATH="${TMP}/bin:${PATH}" CLUSTER_CONF="${TMP}/cluster.conf" FAKE_PVC_JSON="$1" FAKE_LOG="${TMP}/ssh.log" \
        bash "${TOOL}" "${@:2}" >/dev/null 2>&1
    echo $?
}

rc="$(cli "${TMP}/pvc.json" --check-platform-data)"
chk "--check-platform-data 数据 PVC rc=3" "3" "${rc}"
grep -q "get pvc -A -o json" "${TMP}/ssh.log" && _seen=1 || _seen=0
chk "--check-platform-data 执行了 PVC 查询" "1" "${_seen}"
_destructive="$(grep -cE 'delete|scale|patch|wipe' "${TMP}/ssh.log" || true)"
chk "--check-platform-data 无删除/缩放/打补丁/擦盘动作" "0" "${_destructive:-0}"

: > "${TMP}/ssh.log"
PATH="${TMP}/bin:${PATH}" CLUSTER_CONF="${TMP}/cluster.conf" FAKE_PVC_JSON="${TMP}/pvc.json" FAKE_LOG="${TMP}/ssh.log" \
    CEPH_CLEANUP_DELETE_PLATFORM_DATA=1 bash "${TOOL}" --check-platform-data >/dev/null 2>&1
chk "--check-platform-data 环境变量旁路 rc=0" "0" "$?"
chk "旁路时不查询(直接放行)" "0" "$(wc -l < "${TMP}/ssh.log" | tr -d ' ')"
chk "--check-platform-data registry-only rc=0" "0" "$(cli "${TMP}/registry.json" --check-platform-data)"

rc="$(cli "${TMP}/pvc.json" --delete-cluster)"
chk "--delete-cluster 数据 PVC rc=3" "3" "${rc}"
chk_absent "--delete-cluster 拒绝时无删除动作" "delete" "$(cat "${TMP}/ssh.log")"
chk "--all 数据 PVC rc=3" "3" "$(cli "${TMP}/pvc.json" --all)"
chk_absent "--all 拒绝时无删除动作" "delete" "$(cat "${TMP}/ssh.log")"
chk "--delete-cluster registry-only rc=0(放行)" "0" "$(cli "${TMP}/registry.json" --delete-cluster)"
chk_contains "放行后继续查询 CephCluster" "get cephcluster" "$(cat "${TMP}/ssh.log")"
chk "--stop-consumers --keep-pvcs rc=0(旁路 guard)" "0" "$(cli "${TMP}/pvc.json" --stop-consumers --keep-pvcs)"
chk "--stop-consumers(默认)数据 PVC rc=3" "3" "$(cli "${TMP}/pvc.json" --stop-consumers)"

echo "== ⑦ 版本树数据守卫优先(release --check-platform-data) =="
mkdir -p "${TMP}/release-modules"
cat > "${TMP}/release-modules/deploy.sh" <<'EOS'
#!/bin/bash
[ "$1" = "--check-platform-data" ] || exit 9
exit "${FAKE_RELEASE_GUARD_RC:-0}"
EOS
chmod +x "${TMP}/release-modules/deploy.sh"
cli_release() {  # <release_rc> <pvc-json> [args...]
    local _rr="$1" _pj="$2"; shift 2
    PATH="${TMP}/bin:${PATH}" CLUSTER_CONF="${TMP}/cluster.conf" FAKE_PVC_JSON="${_pj}" \
        CUBESTACK_PLATFORM_MODULES_DIR="${TMP}/release-modules" FAKE_RELEASE_GUARD_RC="${_rr}" \
        bash "${TOOL}" "$@" >/dev/null 2>&1
    echo $?
}
chk "release rc3 → 阻断(即使通用闸无数据)" "3" \
    "$(cli_release 3 "${TMP}/empty.json" --check-platform-data)"
chk "release rc0 + 通用闸有数据 → 仍阻断(通用规则必须执行)" "3" \
    "$(cli_release 0 "${TMP}/pvc.json" --check-platform-data)"
chk "release rc0 + 通用闸无数据 → 放行" "0" \
    "$(cli_release 0 "${TMP}/empty.json" --check-platform-data)"
chk "release rc2 → 回退通用闸(有数据仍阻断)" "3" \
    "$(cli_release 2 "${TMP}/pvc.json" --check-platform-data)"
chk "release rc5 → 回退通用闸(无数据放行)" "0" \
    "$(cli_release 5 "${TMP}/empty.json" --check-platform-data)"

exit "${fail}"
