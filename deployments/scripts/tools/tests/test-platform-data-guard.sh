#!/bin/bash
# test-platform-data-guard.sh — --fresh 数据闸(离线; 含 fail-closed 加固后的用例)
set -uo pipefail
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../../.." && pwd)"
LIB="${REPO_ROOT}/deployments/scripts/lib-common.sh"
TMP="$(mktemp -d)"; trap 'rm -rf "${TMP}"' EXIT
fail=0
chk() { if [ "$2" = "$3" ]; then echo "  ok  $1"; else echo "  FAIL $1: 期望[$2] 实际[$3]"; fail=1; fi; }
chk_contains() { if [[ "$3" == *"$2"* ]]; then echo "  ok  $1"; else echo "  FAIL $1: 未包含 [$2](输出: $3)"; fail=1; fi; }

cat > "${TMP}/pvc.json" <<'JSON'
{"items":[
 {"metadata":{"namespace":"cubestack-system","name":"cuberouter-postgres-1","labels":{}}},
 {"metadata":{"namespace":"kube-system","name":"registry-pvc","labels":{}}}
]}
JSON
cat > "${TMP}/empty.json" <<'JSON'
{"items":[]}
JSON
cat > "${TMP}/registry.json" <<'JSON'
{"items":[{"metadata":{"namespace":"kube-system","name":"registry-pvc","labels":{"cubestack.io/data":"true"}}}]}
JSON
cat > "${TMP}/csc.json" <<'JSON'
{"items":[{"metadata":{"namespace":"cubestack-system","name":"cluster-1"}}]}
JSON
printf 'import sys\nsys.exit(1)\n' > "${TMP}/bad-classifier.py"

# run <pvc: JSON 内容或文件路径> <csc: JSON 内容或文件路径|""> <allow>
# 测试注入必须在 CUBESTACK_PLATFORM_DATA_GUARD_TEST=1 下才生效。
run() {
    bash -c '
      source "$1" >/dev/null 2>&1
      CUBESTACK_PLATFORM_DATA_GUARD_TEST=1 \
      PLATFORM_DATA_PVC_JSON="$2" \
      PLATFORM_CSC_JSON="$3" \
      platform_data_guard "$4"
    ' _ "${LIB}" "$1" "$2" "$3" 2>&1
}

# stub_run <shell 片段>: source lib-common 后执行片段(用于替换 init_remote_kubectl/SSH)
stub_run() {
    bash -c 'source "$1" >/dev/null 2>&1; shift; eval "$*"' _ "${LIB}" "$@" 2>&1
}

echo "== ① 检测到数据 PVC + 未确认 → 拒绝 =="
out="$(run "${TMP}/pvc.json" "" 0)"; rc=$?
chk "rc=3" "3" "${rc}"
chk_contains "提示升级入口" "--upgrade-operator" "${out}"
chk_contains "提示显式销毁" "--destroy-platform-data" "${out}"
chk_contains "列出数据 PVC" "cuberouter-postgres-1" "${out}"

echo "== ② 显式确认 → 放行 =="
run "${TMP}/pvc.json" "" 1 >/dev/null 2>&1; chk "rc=0" "0" "$?"

echo "== ③ 无数据 PVC → 放行 =="
run "${TMP}/empty.json" "" 0 >/dev/null 2>&1; chk "rc=0" "0" "$?"

echo "== ④ 内联 JSON 内容注入也可用 =="
run '{"items":[{"metadata":{"namespace":"x","name":"cuberouter-redis-0","labels":{}}}]}' "" 0 >/dev/null 2>&1
chk "内联 JSON rc=3" "3" "$?"

echo "== ⑤ registry-pvc(即使带数据标签)不得单独阻断 =="
run "${TMP}/registry.json" "" 0 >/dev/null 2>&1; chk "registry-only rc=0" "0" "$?"

echo "== ⑥ 仅有 CubeStackCluster → 拒绝 =="
out="$(run "${TMP}/empty.json" "${TMP}/csc.json" 0)"; rc=$?
chk "CSC-only rc=3" "3" "${rc}"
chk_contains "提示 CSC 数量" "CubeStackCluster: 1" "${out}"

echo "== ⑦ 分类器缺失 → fail-closed =="
out="$(CUBESTACK_PLATFORM_DATA_GUARD_TEST=1 PLATFORM_DATA_PVC_JSON="${TMP}/pvc.json" PLATFORM_DATA_PVCS_PY="${TMP}/nonexistent.py" \
    bash -c 'source "$1" >/dev/null 2>&1; platform_data_guard 0' _ "${LIB}" 2>&1)"; rc=$?
chk "分类器缺失 rc=3" "3" "${rc}"
chk_contains "提示分类器缺失" "缺少 PVC 分类器" "${out}"

echo "== ⑧ 分类器执行失败 → fail-closed =="
out="$(CUBESTACK_PLATFORM_DATA_GUARD_TEST=1 PLATFORM_DATA_PVC_JSON="${TMP}/pvc.json" PLATFORM_DATA_PVCS_PY="${TMP}/bad-classifier.py" \
    bash -c 'source "$1" >/dev/null 2>&1; platform_data_guard 0' _ "${LIB}" 2>&1)"; rc=$?
chk "分类器失败 rc=3" "3" "${rc}"
chk_contains "提示分类器失败" "分类器执行失败" "${out}"

echo "== ⑨ 未开测试开关 → 注入变量无效(不能绕过数据闸) =="
out="$(PLATFORM_DATA_PVC_JSON="${TMP}/pvc.json" stub_run 'init_remote_kubectl() { return 1; }; platform_data_guard 0' 2>&1)"; rc=$?
chk "无测试开关 + 集群不可达 rc=0(未使用注入)" "0" "${rc}"
chk_contains "提示集群不可达" "无法初始化远端 kubectl" "${out}"

echo "== ⑩ SSH 本身不可达 → 放行(全新容器) =="
out="$(stub_run 'init_remote_kubectl() { return 0; }; SSH() { return 1; }; K=kubectl; platform_data_guard 0' 2>&1)"; rc=$?
chk "SSH 不可达 rc=0" "0" "${rc}"
chk_contains "提示 SSH 不可达" "SSH 不可达" "${out}"

echo "== ⑩b SSH 可达但远端无 admin.conf(K8s 尚未部署) → 放行 =="
out="$(stub_run 'init_remote_kubectl() { return 0; }; SSH() { case "$*" in *"test -f /etc/kubernetes/admin.conf"*) return 1;; *) return 0;; esac; }; K=kubectl; platform_data_guard 0' 2>&1)"; rc=$?
chk "无 admin.conf rc=0" "0" "${rc}"
chk_contains "提示 K8s 尚未部署" "尚未部署" "${out}"

echo "== ⑪ SSH 可达但 PVC 查询失败 → fail-closed =="
out="$(stub_run 'init_remote_kubectl() { return 0; }; SSH() { case "$*" in *"get pvc"*) return 1;; *) return 0;; esac; }; K=kubectl; platform_data_guard 0' 2>&1)"; rc=$?
chk "PVC 查询失败 rc=3" "3" "${rc}"
chk_contains "提示 PVC 查询失败" "查询 PVC 失败" "${out}"

echo "== ⑫ SSH 可达但 PVC 查询为空 → fail-closed =="
out="$(stub_run 'init_remote_kubectl() { return 0; }; SSH() { case "$*" in *"get pvc"*) return 0;; *) return 0;; esac; }; K=kubectl; platform_data_guard 0' 2>&1)"; rc=$?
chk "PVC 查询为空 rc=3" "3" "${rc}"
chk_contains "提示 PVC 返回空" "返回空" "${out}"

echo "== ⑬ SSH 可达但 CSC 查询失败(非 CRD 缺失) → fail-closed =="
out="$(stub_run 'init_remote_kubectl() { return 0; }; SSH() { case "$*" in *"get pvc"*) printf "%s" "{\"items\":[]}";; *"get csc"*) echo "error: Forbidden" >&2; return 1;; *) return 0;; esac; }; K=kubectl; platform_data_guard 0' 2>&1)"; rc=$?
chk "CSC 查询失败 rc=3" "3" "${rc}"
chk_contains "提示 CSC 查询失败" "查询 CubeStackCluster 失败" "${out}"

echo "== ⑭ CSC CRD 不存在 = 无 CSC(不误拦全新 K8s) =="
out="$(stub_run 'init_remote_kubectl() { return 0; }; SSH() { case "$*" in *"get pvc"*) printf "%s" "{\"items\":[]}";; *"get csc"*) echo "error: the server could not find the requested resource" >&2; return 1;; *) return 0;; esac; }; K=kubectl; platform_data_guard 0' 2>&1)"; rc=$?
chk "CSC CRD 缺失 rc=0" "0" "${rc}"

echo "== ⑮ 接线围栏(deploy-cluster / 02_ceph) =="
DEPLOY="${REPO_ROOT}/deployments/scripts/deploy-cluster.sh"
CEPH_MOD="${REPO_ROOT}/deployments/scripts/modules/03_addon/02_ceph.sh"
CEPH_TOOL="${REPO_ROOT}/deployments/scripts/tools/k8s/ceph-cleanup.sh"
_guard_line="$(grep -n 'platform_data_guard "${DESTROY_PLATFORM_DATA}"' "${DEPLOY}" | head -1 | cut -d: -f1)"
_ssh_line="$(grep -n 'ensure_node_ssh_access || exit 1' "${DEPLOY}" | head -1 | cut -d: -f1)"
chk "guard 在 ensure_node_ssh_access 之后(凭证就绪)" "1" \
    "$([ -n "${_guard_line}" ] && [ -n "${_ssh_line}" ] && [ "${_guard_line}" -gt "${_ssh_line}" ] && echo 1 || echo 0)"
chk "deploy-cluster 导出 CEPH_CLEANUP_DELETE_PLATFORM_DATA" "1" \
    "$(grep -cF 'export CEPH_CLEANUP_DELETE_PLATFORM_DATA=1' "${DEPLOY}")"
chk "deploy-cluster 对 ceph-cleanup rc 3 致命" "1" \
    "$(grep -cF '平台数据保护拒绝销毁 Ceph' "${DEPLOY}")"
chk "02_ceph 对 ceph-cleanup rc 3 致命(卸载+预清理)" "1" \
    "$([ "$(grep -cF '平台数据保护拒绝' "${CEPH_MOD}")" -ge 2 ] && echo 1 || echo 0)"
_cpd_line="$(grep -nF 'ceph-cleanup.sh" --check-platform-data' "${CEPH_MOD}" | head -1 | cut -d: -f1)"
_wipe_line="$(grep -nF '_cleanup_args=(--wipe-node' "${CEPH_MOD}" | head -1 | cut -d: -f1)"
chk "02_ceph 在 7a 擦盘前执行 --check-platform-data" "1" \
    "$([ -n "${_cpd_line}" ] && [ -n "${_wipe_line}" ] && [ "${_cpd_line}" -lt "${_wipe_line}" ] && echo 1 || echo 0)"
chk "ceph-cleanup usage 声明 --check-platform-data" "1" \
    "$([ "$(grep -cF -- '--check-platform-data' "${CEPH_TOOL}")" -ge 1 ] && echo 1 || echo 0)"
chk "ceph-cleanup 守卫查询带 timeout 30" "1" \
    "$(grep -cF 'timeout 30 ${K} get pvc' "${CEPH_TOOL}")"

exit "${fail}"
