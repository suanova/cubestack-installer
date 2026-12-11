#!/bin/bash
# ============================================================
# test-master-placement.sh — 系统组件 master placement 工具回归
#
# 背景(2026-10-27 节点池): master cordon 后, CoreDNS/metrics-server/dns-autoscaler/
#   calico-kube-controllers/registry/MetalLB controller 等 Deployment/ReplicaSet 必须
#   带 node-role.kubernetes.io/control-plane nodeSelector + control-plane/unschedulable
#   tolerations; MetalLB speaker 是 DaemonSet, 只需 toleration(全节点)。
#
# 覆盖:
#   ① 工具存在且声明 apply/check/remove
#   ② 覆盖预期 workload 名称
#   ③ patch 含 master nodeSelector + 两个 toleration key
#   ④ speaker 只加 toleration(不加 master nodeSelector)
#   ⑤ apply 对每个 workload 发出 patch 命令(假 ssh)
#   ⑥ check 精确校验 nodeSelector + 双 toleration(control-plane/unschedulable)
#   ⑦ remove 只处理确实带 master selector 的对象(未应用过时不 patch/不重建 registry Pod);
#      remove patch 失败 → 非 0(不得降级为 warning); 存在性/selector 读取失败同样非 0
#   ⑧ apply/remove 的 registry Pod 删除失败 → 非 0(不得误报"已删除")
#   ⑦b partial remove 重试: 模板已无 selector 时仍补删仍带 master selector 的 registry Pod
#   ⑨ apply/check 存在性查询失败(rc2) → 非 0(不得当"不存在"静默跳过)
#   ⑩ local-path registry 保持 PV 节点(不钉 master, 但仍写 tolerations); 残留 selector/
#      缺 tolerations 的旧 Pod 重建; check 对 local-path 期望 tolerations 且无 master selector
#   ⑪ registry 重建后等待 Ready(排除 terminating Pod; 替换 Pod 才成功); 超时非 0
#   ⑫ 已收敛(现有 Pod 带 master selector)不重复删除/重启
#   ⑬ remove partial-remove 删除残留 Pod 后等待 replacement Ready; 超时非 0
#   ⑭ readiness 查询保留含空格的 SSH_KEY_DIR(SSH -i 路径不被拆分)
#
# 隔离: 假 ssh 记录远端命令; 不连集群。
# 用法: bash deployments/scripts/tools/tests/test-master-placement.sh
# ============================================================
set -uo pipefail
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../../.." && pwd)"
TOOL="${REPO_ROOT}/deployments/scripts/tools/k8s/master-placement.sh"
TMP="$(mktemp -d)"; trap 'rm -rf "${TMP}"' EXIT
fail=0
chk() { if [ "$2" = "$3" ]; then echo "  ok  $1"; else echo "  FAIL $1: 期望[$2] 实际[$3]"; fail=1; fi; }
chk_contains() { if [[ "$3" == *"$2"* ]]; then echo "  ok  $1"; else echo "  FAIL $1: 未包含 [$2]"; fail=1; fi; }
chk_not_contains() { if [[ "$3" != *"$2"* ]]; then echo "  ok  $1"; else echo "  FAIL $1: 不应包含 [$2]"; fail=1; fi; }

[ -f "${TOOL}" ] && echo "  ok  tool exists" || { echo "  FAIL tool missing: ${TOOL}"; fail=1; }

if [ -f "${TOOL}" ]; then
    src="$(cat "${TOOL}")"
    echo "== ① 模式 =="
    chk_contains "apply" "--apply" "${src}"
    chk_contains "check" "--check" "${src}"
    chk_contains "remove" "--remove" "${src}"

    echo "== ② workload 覆盖 =="
    for w in coredns metrics-server dns-autoscaler calico-kube-controllers registry; do
        chk_contains "workload ${w}" "${w}" "${src}"
    done
    chk_contains "metallb controller" "metallb-system" "${src}"
    chk_contains "metallb speaker" "speaker" "${src}"

    echo "== ③ master nodeSelector + tolerations =="
    chk_contains "control-plane selector key" "node-role.kubernetes.io/control-plane" "${src}"
    chk_contains "unschedulable toleration key" "node.kubernetes.io/unschedulable" "${src}"

    echo "== ④ speaker 只加 toleration =="
    # speaker patch 变量不应包含 nodeSelector 的 control-plane 键
    if grep -q '_DS_PATCH=' "${TOOL}"; then
        ds_line="$(grep '_DS_PATCH=' "${TOOL}" | head -1)"
        chk_contains "speaker patch toleration" "node.kubernetes.io/unschedulable" "${ds_line}"
        if [[ "${ds_line}" == *nodeSelector* ]]; then
            echo "  FAIL speaker patch 不应带 nodeSelector"; fail=1
        else
            echo "  ok  speaker patch 无 nodeSelector"
        fi
    else
        echo "  FAIL 缺少 _DS_PATCH"; fail=1
    fi
fi

echo "== ⑤ apply 假 ssh 执行 =="
mkdir -p "${TMP}/bin" "${TMP}/keys" "${TMP}/offline"
: > "${TMP}/keys/fake_key"; : > "${TMP}/defaults.conf"; : > "${TMP}/ssh.log"
cat > "${TMP}/bin/ssh" <<'FAKE'
#!/bin/bash
seen=0; cmd=""
for a in "$@"; do
    if [ "${seen}" = "0" ]; then case "$a" in *@*) seen=1 ;; esac; else cmd="${cmd}${cmd:+ }${a}"; fi
done
printf '%s\n' "${cmd}" >> "${FAKE_SSH_LOG:?}"
case "${cmd}" in
    *"get pods -l k8s-app=registry -o json"*) echo '{"items":[]}' ;;
    *"delete pod"*) [ "${FAKE_DELETE_FAIL:-0}" = "1" ] && exit 1 ;;
    *" get "*) [ "${FAKE_GET_FAIL:-0}" = "1" ] && { echo "Error from server: connection refused" >&2; exit 1; } ;;
esac
exit 0
FAKE
chmod +x "${TMP}/bin/ssh"
cat > "${TMP}/cluster.conf" <<'EOF'
NODES=(
  "master,m1,10.0.0.1,root,-"
)
SSH_USER="root"
KUBESPRAY_PROFILE="none"
EOF
if [ -f "${TOOL}" ]; then
    (
        export PATH="${TMP}/bin:${PATH}"
        export CLUSTER_CONF="${TMP}/cluster.conf" CLUSTER_DEFAULTS_CONF="${TMP}/defaults.conf"
        export OFFLINE_FILES_ROOT="${TMP}/offline" CUBESTACK_RELEASE_AUTO=false
        export SSH_KEY_DIR="${TMP}/keys" SSH_KEY_NAME="fake_key"
        export FAKE_SSH_LOG="${TMP}/ssh.log"
        export REGISTRY_STORAGE_CLASS=ceph-rbd-durable
        export REGISTRY_PLACEMENT_READY_TIMEOUT=0
        bash "${TOOL}" --apply
    ) >/dev/null 2>&1
    log="$(cat "${TMP}/ssh.log")"
    for w in coredns metrics-server dns-autoscaler calico-kube-controllers; do
        chk_contains "apply patch ${w}" "patch deploy ${w}" "${log}" || true
    done
    chk_contains "apply patch registry" "patch rs registry" "${log}"
    chk_contains "registry pod recreate" "delete pod -l k8s-app=registry" "${log}"
    chk_contains "apply patch metallb controller" "patch deploy controller" "${log}"
    chk_contains "apply patch metallb speaker" "patch ds speaker" "${log}"
    chk_contains "apply toleration" "node.kubernetes.io/unschedulable" "${log}"
else
    echo "  FAIL 无法执行 apply(tool missing)"; fail=1
fi

echo "== ⑥ check 精确校验 nodeSelector(不得被 toleration 假阳性) =="
# 2026-10-27 容器 c 实测: 只有 tolerations、没有 nodeSelector 时旧 --check 仍报 OK。
mkdir -p "${TMP}/bin-check"
cat > "${TMP}/bin-check/ssh" <<'FAKE'
#!/bin/bash
cmd="$*"
case "${cmd}" in
    *" -o json"*)
        [ "${FAKE_GET_FAIL:-0}" = "1" ] && { echo "Error from server: connection refused" >&2; exit 1; }
        cat "${FAKE_DEPLOY_JSON:?}" ;;
    *" get "*) [ "${FAKE_GET_FAIL:-0}" = "1" ] && { echo "Error from server: connection refused" >&2; exit 1; } ;;
esac
exit 0
FAKE
chmod +x "${TMP}/bin-check/ssh"
run_check() {   # <deploy json>
    (
        export PATH="${TMP}/bin-check:${PATH}"
        export CLUSTER_CONF="${TMP}/cluster.conf" CLUSTER_DEFAULTS_CONF="${TMP}/defaults.conf"
        export OFFLINE_FILES_ROOT="${TMP}/offline" CUBESTACK_RELEASE_AUTO=false
        export SSH_KEY_DIR="${TMP}/keys" SSH_KEY_NAME="fake_key"
        export FAKE_DEPLOY_JSON="$1"
        export REGISTRY_STORAGE_CLASS=ceph-rbd-durable
        bash "${TOOL}" --check
    )
}
cat > "${TMP}/dep-no-sel.json" <<'EOF'
{"spec":{"template":{"spec":{"tolerations":[{"key":"node-role.kubernetes.io/control-plane","operator":"Exists","effect":"NoSchedule"},{"key":"node.kubernetes.io/unschedulable","operator":"Exists","effect":"NoSchedule"}]}}}}
EOF
cat > "${TMP}/dep-ok.json" <<'EOF'
{"spec":{"template":{"spec":{"nodeSelector":{"node-role.kubernetes.io/control-plane":""},"tolerations":[{"key":"node-role.kubernetes.io/control-plane","operator":"Exists","effect":"NoSchedule"},{"key":"node.kubernetes.io/unschedulable","operator":"Exists","effect":"NoSchedule"}]}}}}
EOF
# 缺 control-plane toleration(只有 unschedulable): master 的 control-plane taint 仍会挡住 Pod
cat > "${TMP}/dep-miss-cp.json" <<'EOF'
{"spec":{"template":{"spec":{"nodeSelector":{"node-role.kubernetes.io/control-plane":""},"tolerations":[{"key":"node.kubernetes.io/unschedulable","operator":"Exists","effect":"NoSchedule"}]}}}}
EOF
out="$(run_check "${TMP}/dep-no-sel.json" 2>&1)"; rc=$?
chk "⑥ 仅 toleration 无 nodeSelector → check 失败" "1" "${rc}"
chk_contains "⑥ 报 placement 不完整" "placement 不完整" "${out}"
out="$(run_check "${TMP}/dep-ok.json" 2>&1)"; rc=$?
chk "⑥ selector+双 toleration → check 通过" "0" "${rc}"
out="$(run_check "${TMP}/dep-miss-cp.json" 2>&1)"; rc=$?
chk "⑥ 缺 control-plane toleration → check 失败" "1" "${rc}"

echo "== ⑦ remove: 只处理确实带 master selector 的对象(registry 不白重启) =="
mkdir -p "${TMP}/bin-remove" "${TMP}/json-none" "${TMP}/json-sel"
cat > "${TMP}/bin-remove/ssh" <<'FAKE'
#!/bin/bash
cmd="$*"
printf '%s\n' "${cmd}" >> "${FAKE_SSH_LOG:?}"
case "${cmd}" in
    *" patch "*)
        [ "${FAKE_PATCH_FAIL:-0}" = "1" ] && exit 1
        # patch 成功后模拟模板已更新: 重跑 remove 时 registry 模板应显示"无 selector"
        case "${cmd}" in
            *"patch rs registry"*) printf '%s\n' '{"spec":{"template":{"spec":{}}}}' > "${FAKE_JSON_DIR}/registry.json" ;;
        esac
        ;;
    *" delete pod"*)
        [ "${FAKE_DELETE_FAIL:-0}" = "1" ] && exit 1
        : > "${FAKE_JSON_DIR}/deleted" ;;
    *" get pods "*)
        # Pod 级 fixture(partial remove 重试): 缺省=无 Pod
        # 删除后若提供 FAKE_PODS_AFTER_DELETE, 模拟 replacement Pod。
        if [ -f "${FAKE_JSON_DIR}/deleted" ] && [ -n "${FAKE_PODS_AFTER_DELETE:-}" ]; then
            cat "${FAKE_PODS_AFTER_DELETE}"
        elif [ -f "${FAKE_JSON_DIR}/pods.json" ]; then
            cat "${FAKE_JSON_DIR}/pods.json"
        else
            echo '{"items":[]}'
        fi
        [ "${FAKE_JSON_TRANSPORT_FAIL:-0}" = "1" ] && exit 1
        ;;
    *" -o json"*)
        if [ "${FAKE_JSON_BAD:-0}" = "1" ]; then echo "not-json"; exit 0; fi
        name="$(printf '%s\n' "${cmd}" | awk '{for(i=1;i<=NF;i++) if($i=="get"){print $(i+2); exit}}')"
        f="${FAKE_JSON_DIR}/${name}.json"
        # 成功路径必须依赖显式 fixture: 缺失时按读取失败处理(fail-closed), 不再隐式
        # 返回"无 selector", 否则测试无法区分"确实没有 selector"与"读不到对象"。
        if [ -f "$f" ]; then cat "$f"; else echo "missing fixture: $f" >&2; exit 1; fi
        [ "${FAKE_JSON_TRANSPORT_FAIL:-0}" = "1" ] && exit 1
        ;;
    *" get "*) [ "${FAKE_GET_FAIL:-0}" = "1" ] && { echo "Error from server: connection refused" >&2; exit 1; } ;;
esac
exit 0
FAKE
chmod +x "${TMP}/bin-remove/ssh"
cat > "${TMP}/json-sel/coredns.json" <<'EOF'
{"spec":{"template":{"spec":{"nodeSelector":{"node-role.kubernetes.io/control-plane":""}}}}}
EOF
cat > "${TMP}/json-sel/registry.json" <<'EOF'
{"spec":{"template":{"spec":{}}}}
EOF
# 每个 workload 都有显式 fixture(不再依赖隐式缺省):
#   json-none = 6 个 workload 全为"无 selector"; json-sel 其余 4 个同样无 selector。
for _w in coredns metrics-server dns-autoscaler calico-kube-controllers registry controller; do
    printf '%s\n' '{"spec":{"template":{"spec":{}}}}' > "${TMP}/json-none/${_w}.json"
done
for _w in metrics-server dns-autoscaler calico-kube-controllers controller; do
    printf '%s\n' '{"spec":{"template":{"spec":{}}}}' > "${TMP}/json-sel/${_w}.json"
done
run_remove() {   # <json dir> → 输出; ssh 日志在 $TMP/ssh-remove.log
    : > "${TMP}/ssh-remove.log"
    rm -f "$1/deleted"
    (
        export PATH="${TMP}/bin-remove:${PATH}"
        export CLUSTER_CONF="${TMP}/cluster.conf" CLUSTER_DEFAULTS_CONF="${TMP}/defaults.conf"
        export OFFLINE_FILES_ROOT="${TMP}/offline" CUBESTACK_RELEASE_AUTO=false
        export SSH_KEY_DIR="${TMP}/keys" SSH_KEY_NAME="fake_key"
        export FAKE_SSH_LOG="${TMP}/ssh-remove.log"
        export FAKE_JSON_DIR="$1"
        export FAKE_PODS_AFTER_DELETE="${FAKE_PODS_AFTER_DELETE:-}"
        export REGISTRY_PLACEMENT_READY_TIMEOUT="${REMOVE_WAIT_TIMEOUT:-0}"
        bash "${TOOL}" --remove
    ) 2>&1
}
out="$(run_remove "${TMP}/json-sel")"; rc=$?
chk "⑦ remove 退出码" "0" "${rc}"
chk_contains "⑦ 带 selector 的 coredns 被移除" "patch deploy coredns" "$(cat "${TMP}/ssh-remove.log")"
chk_not_contains "⑦ 无 selector 的 registry 不 patch" "patch rs registry" "$(cat "${TMP}/ssh-remove.log")"
chk_not_contains "⑦ 无 selector 时不重建 registry Pod" "delete pod" "$(cat "${TMP}/ssh-remove.log")"
out="$(run_remove "${TMP}/json-none")"; rc=$?
chk "⑦ 全无 selector 退出码" "0" "${rc}"
chk_not_contains "⑦ 全无 selector 时不发 patch" "patch " "$(cat "${TMP}/ssh-remove.log")"
cat > "${TMP}/json-sel/registry.json" <<'EOF'
{"spec":{"template":{"spec":{"nodeSelector":{"node-role.kubernetes.io/control-plane":""}}}}}
EOF
out="$(run_remove "${TMP}/json-sel")"; rc=$?
chk "⑦ registry 带 selector 退出码" "0" "${rc}"
chk_contains "⑦ registry 带 selector 时移除" "patch rs registry" "$(cat "${TMP}/ssh-remove.log")"
chk_contains "⑦ registry 带 selector 时重建 Pod" "delete pod -l k8s-app=registry" "$(cat "${TMP}/ssh-remove.log")"
export FAKE_PATCH_FAIL=1
out="$(run_remove "${TMP}/json-sel")"; rc=$?
unset FAKE_PATCH_FAIL
chk "⑦ remove patch 失败退出码非 0" "1" "${rc}"
chk_contains "⑦ 报 remove patch 失败" "remove patch 失败" "${out}"
# 上一步(及此前的成功 remove)已让假 patch 把模板 selector 清掉, 重新写回以覆盖删除失败路径
cat > "${TMP}/json-sel/registry.json" <<'EOF'
{"spec":{"template":{"spec":{"nodeSelector":{"node-role.kubernetes.io/control-plane":""}}}}}
EOF
export FAKE_DELETE_FAIL=1
out="$(run_remove "${TMP}/json-sel")"; rc=$?
unset FAKE_DELETE_FAIL
chk "⑦ remove 删 Pod 失败退出码非 0" "1" "${rc}"
chk_contains "⑦ remove 报删除旧 Pod 失败" "删除旧 Pod 失败" "${out}"

# ⑦b partial remove(模板已无 selector、旧 Pod 仍在)重跑: 必须补删仍带 selector 的残留 Pod
cat > "${TMP}/json-sel/pods.json" <<'EOF'
{"items":[{"metadata":{"name":"registry-stale"},"spec":{"nodeSelector":{"node-role.kubernetes.io/control-plane":""}}}]}
EOF
out="$(run_remove "${TMP}/json-sel")"; rc=$?
chk "⑦b partial remove 重试退出码 0" "0" "${rc}"
chk_contains "⑦b 重试补删残留 Pod" "delete pod registry-stale" "$(cat "${TMP}/ssh-remove.log")"
chk_not_contains "⑦b 重试不再 patch registry" "patch rs registry" "$(cat "${TMP}/ssh-remove.log")"
# 从未应用过 placement 的健康 Pod(无 master selector)不得被删除
cat > "${TMP}/json-sel/pods.json" <<'EOF'
{"items":[{"metadata":{"name":"registry-ok"},"spec":{}}]}
EOF
out="$(run_remove "${TMP}/json-sel")"; rc=$?
chk "⑦b 健康 Pod 退出码 0" "0" "${rc}"
chk_not_contains "⑦b 健康 Pod 不删除" "delete pod registry-ok" "$(cat "${TMP}/ssh-remove.log")"
export FAKE_GET_FAIL=1
out="$(run_remove "${TMP}/json-sel")"; rc=$?
unset FAKE_GET_FAIL
chk "⑦ 存在性查询失败退出码非 0" "1" "${rc}"
chk_contains "⑦ 报 remove 查询失败" "remove 查询失败" "${out}"
export FAKE_JSON_TRANSPORT_FAIL=1
out="$(run_remove "${TMP}/json-sel")"; rc=$?
unset FAKE_JSON_TRANSPORT_FAIL
chk "⑦ selector 读取传输失败退出码非 0" "1" "${rc}"
chk_contains "⑦ 传输失败报读取失败" "读取 PodTemplate 失败" "${out}"
export FAKE_JSON_BAD=1
out="$(run_remove "${TMP}/json-sel")"; rc=$?
unset FAKE_JSON_BAD
chk "⑦ selector JSON 非法退出码非 0" "1" "${rc}"
chk_contains "⑦ JSON 非法报读取失败" "读取 PodTemplate 失败" "${out}"

echo "== ⑧ apply: registry Pod 删除失败 → 非 0(不得误报已删除) =="
out="$(
    (
        export PATH="${TMP}/bin:${PATH}"
        export CLUSTER_CONF="${TMP}/cluster.conf" CLUSTER_DEFAULTS_CONF="${TMP}/defaults.conf"
        export OFFLINE_FILES_ROOT="${TMP}/offline" CUBESTACK_RELEASE_AUTO=false
        export SSH_KEY_DIR="${TMP}/keys" SSH_KEY_NAME="fake_key"
        export FAKE_SSH_LOG="${TMP}/ssh.log"
        export REGISTRY_STORAGE_CLASS=ceph-rbd-durable
        export REGISTRY_PLACEMENT_READY_TIMEOUT=0
        export FAKE_DELETE_FAIL=1
        bash "${TOOL}" --apply
    ) 2>&1
)"; rc=$?
chk "⑧ delete Pod 失败退出码非 0" "1" "${rc}"
chk_contains "⑧ 报删除旧 Pod 失败" "删除旧 Pod 失败" "${out}"
chk_not_contains "⑧ 不误报已删除" "已删除旧 Pod" "${out}"

echo "== ⑨ apply/check: 存在性查询失败 → 非 0(rc2 不当'不存在'跳过) =="
out="$(
    (
        export PATH="${TMP}/bin:${PATH}"
        export CLUSTER_CONF="${TMP}/cluster.conf" CLUSTER_DEFAULTS_CONF="${TMP}/defaults.conf"
        export OFFLINE_FILES_ROOT="${TMP}/offline" CUBESTACK_RELEASE_AUTO=false
        export SSH_KEY_DIR="${TMP}/keys" SSH_KEY_NAME="fake_key"
        export FAKE_SSH_LOG="${TMP}/ssh.log"
        export REGISTRY_STORAGE_CLASS=ceph-rbd-durable
        export REGISTRY_PLACEMENT_READY_TIMEOUT=0
        export FAKE_GET_FAIL=1
        bash "${TOOL}" --apply
    ) 2>&1
)"; rc=$?
chk "⑨ apply 查询失败退出码非 0" "1" "${rc}"
chk_contains "⑨ apply 报存在性查询失败" "存在性查询失败" "${out}"
export FAKE_GET_FAIL=1
out="$(run_check "${TMP}/dep-ok.json" 2>&1)"; rc=$?
unset FAKE_GET_FAIL
chk "⑨ check 查询失败退出码非 0" "1" "${rc}"
chk_contains "⑨ check 报存在性查询失败" "存在性查询失败" "${out}"

echo "== ⑩ local-path registry: 保持 PV 节点 / 残留 selector 回滚 =="
mkdir -p "${TMP}/bin-local"
cat > "${TMP}/bin-local/ssh" <<'FAKE'
#!/bin/bash
seen=0; cmd=""
for a in "$@"; do
    if [ "${seen}" = "0" ]; then case "$a" in *@*) seen=1 ;; esac; else cmd="${cmd}${cmd:+ }${a}"; fi
done
printf '%s\n' "${cmd}" >> "${FAKE_SSH_LOG:?}"
case "${cmd}" in
    *"get pvc registry-pvc -o jsonpath="*) printf '%s' "${FAKE_PVC_SC:-local-path}" ;;
    *"get rs registry -o json"*) cat "${FAKE_RS_JSON:?}" ;;
    *"get pods -l k8s-app=registry -o json"*)
        if [ -n "${FAKE_PODS_JSON:-}" ]; then
            if [ -f "${FAKE_PODS_JSON}" ]; then cat "${FAKE_PODS_JSON}"; else printf '%s' "${FAKE_PODS_JSON}"; fi
        else echo '{"items":[]}'; fi ;;
    *" -o json"*) echo '{"spec":{"template":{"spec":{"nodeSelector":{"node-role.kubernetes.io/control-plane":""},"tolerations":[{"key":"node-role.kubernetes.io/control-plane","operator":"Exists","effect":"NoSchedule"},{"key":"node.kubernetes.io/unschedulable","operator":"Exists","effect":"NoSchedule"}]}}}}' ;;
    *"delete pod"*) : ;;
    *" get "*) : ;;
esac
exit 0
FAKE
chmod +x "${TMP}/bin-local/ssh"
cat > "${TMP}/rs-nosel.json" <<'EOF'
{"spec":{"template":{"spec":{"tolerations":[{"key":"node-role.kubernetes.io/control-plane","operator":"Exists","effect":"NoSchedule"},{"key":"node.kubernetes.io/unschedulable","operator":"Exists","effect":"NoSchedule"}]}}}}
EOF
cat > "${TMP}/rs-sel.json" <<'EOF'
{"spec":{"template":{"spec":{"nodeSelector":{"node-role.kubernetes.io/control-plane":""},"tolerations":[{"key":"node-role.kubernetes.io/control-plane","operator":"Exists","effect":"NoSchedule"},{"key":"node.kubernetes.io/unschedulable","operator":"Exists","effect":"NoSchedule"}]}}}}
EOF
run_local() {   # <rs-json> <apply|check> [pods-json]
    local rs="$1" act="$2" pj="${3:-}"
    (
        export PATH="${TMP}/bin-local:${PATH}"
        export CLUSTER_CONF="${TMP}/cluster.conf" CLUSTER_DEFAULTS_CONF="${TMP}/defaults.conf"
        export OFFLINE_FILES_ROOT="${TMP}/offline" CUBESTACK_RELEASE_AUTO=false
        export SSH_KEY_DIR="${TMP}/keys" SSH_KEY_NAME="fake_key"
        export FAKE_SSH_LOG="${TMP}/ssh-local.log"
        export FAKE_RS_JSON="${rs}"
        export FAKE_PODS_JSON="${pj}"
        export FAKE_PVC_SC=local-path
        # CEPH_MODE=none → lib-common 的 registry 后端推导为 local-path(非 Ceph 集群)。
        export CEPH_MODE=none
        export REGISTRY_STORAGE_CLASS="${LOCAL_SC-local-path}"
        export REGISTRY_PLACEMENT_READY_TIMEOUT=0
        bash "${TOOL}" "--${act}"
    )
}
: > "${TMP}/ssh-local.log"
out="$(run_local "${TMP}/rs-nosel.json" apply 2>&1)"; rc=$?
chk "⑩ local-path 无 selector apply 退出码 0" "0" "${rc}"
chk_contains "⑩ 写入 tolerations" "patch rs registry" "$(cat "${TMP}/ssh-local.log")"
chk_not_contains "⑩ 不删除 registry Pod" "delete pod -l k8s-app=registry" "$(cat "${TMP}/ssh-local.log")"
chk_contains "⑩ 提示 tolerations 已就位" "tolerations 已就位" "${out}"
: > "${TMP}/ssh-local.log"
out="$(run_local "${TMP}/rs-sel.json" apply 2>&1)"; rc=$?
chk "⑩ local-path 残留 selector apply 退出码 0" "0" "${rc}"
chk_contains "⑩ 移除残留 selector" "patch rs registry" "$(cat "${TMP}/ssh-local.log")"
chk_contains "⑩ 重建回 PV 节点" "delete pod -l k8s-app=registry" "$(cat "${TMP}/ssh-local.log")"
out="$(run_local "${TMP}/rs-nosel.json" check 2>&1)"; rc=$?
chk "⑩ local-path check 无 selector 退出码 0" "0" "${rc}"
chk_contains "⑩ check 提示保持 PV 节点" "local-path registry 保持 PV 节点" "${out}"
out="$(run_local "${TMP}/rs-sel.json" check 2>&1)"; rc=$?
chk "⑩ local-path check 残留 selector 退出码 1" "1" "${rc}"
chk_contains "⑩ check 报不应带 master selector" "local-path registry 不应带 master nodeSelector" "${out}"
# 未显式配置 REGISTRY_STORAGE_CLASS 时由 CEPH_MODE 推导 local-path
: > "${TMP}/ssh-local.log"
out="$(LOCAL_SC= run_local "${TMP}/rs-nosel.json" apply 2>&1)"; rc=$?
chk "⑩ 非 Ceph 推导 local-path apply 退出码 0" "0" "${rc}"
chk_contains "⑩ 推导路径写入 tolerations" "patch rs registry" "$(cat "${TMP}/ssh-local.log")"
chk_not_contains "⑩ 推导路径不删除 registry Pod" "delete pod -l k8s-app=registry" "$(cat "${TMP}/ssh-local.log")"
# 旧 Pod 缺必需 tolerations → 必须重建(cordon 前收敛)
cat > "${TMP}/pods-no-tol.json" <<'EOF'
{"items":[{"metadata":{"name":"registry-old"},"spec":{"tolerations":[]}}]}
EOF
: > "${TMP}/ssh-local.log"
out="$(run_local "${TMP}/rs-nosel.json" apply "${TMP}/pods-no-tol.json" 2>&1)"; rc=$?
chk "⑩ 缺 tolerations 旧 Pod apply 退出码 0" "0" "${rc}"
chk_contains "⑩ 重建缺 tolerations 旧 Pod" "delete pod -l k8s-app=registry" "$(cat "${TMP}/ssh-local.log")"
# 模板已无 selector, 但旧 Pod 仍带 selector(partial-progress) → 仍要删除重建
cat > "${TMP}/pods-sel.json" <<'EOF'
{"items":[{"metadata":{"name":"registry-stale"},"spec":{"nodeSelector":{"node-role.kubernetes.io/control-plane":""},"tolerations":[{"key":"node-role.kubernetes.io/control-plane","operator":"Exists","effect":"NoSchedule"},{"key":"node.kubernetes.io/unschedulable","operator":"Exists","effect":"NoSchedule"}]}}]}
EOF
: > "${TMP}/ssh-local.log"
out="$(run_local "${TMP}/rs-nosel.json" apply "${TMP}/pods-sel.json" 2>&1)"; rc=$?
chk "⑩ 残留 selector Pod apply 退出码 0" "0" "${rc}"
chk_contains "⑩ 删除残留 selector 旧 Pod" "delete pod -l k8s-app=registry" "$(cat "${TMP}/ssh-local.log")"

echo "== ⑪ registry Ready 等待: 替换 Pod / 超时 / terminating 排除 =="
mkdir -p "${TMP}/bin-wait"
cat > "${TMP}/bin-wait/ssh" <<'FAKE'
#!/bin/bash
prev=""
for a in "$@"; do
    if [ "${prev}" = "-i" ] && [ -n "${FAKE_EXPECT_KEY:-}" ] && [ "${a}" != "${FAKE_EXPECT_KEY}" ]; then
        echo "BAD_KEY_ARG:$a" >&2
        exit 1
    fi
    prev="$a"
done
seen=0; cmd=""
for a in "$@"; do
    if [ "${seen}" = "0" ]; then case "$a" in *@*) seen=1 ;; esac; else cmd="${cmd}${cmd:+ }${a}"; fi
done
printf '%s\n' "${cmd}" >> "${FAKE_SSH_LOG:?}"
case "${cmd}" in
    *"delete pod"*) : > "${FAKE_STATE}/deleted" ;;
    *"get pods -l k8s-app=registry -o json"*)
        if [ -f "${FAKE_STATE}/deleted" ]; then cat "${FAKE_NEW_PODS:?}"; else cat "${FAKE_OLD_PODS:?}"; fi ;;
    *" get "*) : ;;
esac
exit 0
FAKE
chmod +x "${TMP}/bin-wait/ssh"
cat > "${TMP}/pods-old.json" <<'EOF'
{"items":[{"metadata":{"name":"registry-old"},"spec":{}}]}
EOF
cat > "${TMP}/pods-new.json" <<'EOF'
{"items":[{"metadata":{"name":"registry-new"},"spec":{"nodeSelector":{"node-role.kubernetes.io/control-plane":""}},"status":{"phase":"Running","conditions":[{"type":"Ready","status":"True"}]}}]}
EOF
cat > "${TMP}/pods-none.json" <<'EOF'
{"items":[]}
EOF
cat > "${TMP}/pods-terminating.json" <<'EOF'
{"items":[{"metadata":{"name":"registry-old","deletionTimestamp":"2026-12-11T00:00:00Z"},"status":{"phase":"Running","conditions":[{"type":"Ready","status":"True"}]}}]}
EOF
run_wait() {   # <old-pods-json> <new-pods-json> <timeout>
    local old="$1" new="$2" to="$3"
    local key_dir="${WAIT_KEY_DIR:-${TMP}/keys}"
    (
        export PATH="${TMP}/bin-wait:${PATH}"
        export CLUSTER_CONF="${TMP}/cluster.conf" CLUSTER_DEFAULTS_CONF="${TMP}/defaults.conf"
        export OFFLINE_FILES_ROOT="${TMP}/offline" CUBESTACK_RELEASE_AUTO=false
        export SSH_KEY_DIR="${key_dir}" SSH_KEY_NAME="fake_key"
        export FAKE_EXPECT_KEY="${key_dir}/fake_key"
        export FAKE_SSH_LOG="${TMP}/ssh-wait.log"
        export FAKE_OLD_PODS="${old}" FAKE_NEW_PODS="${new}"
        export FAKE_STATE="$(mktemp -d "${TMP}/wait-state.XXXXXX")"
        export REGISTRY_STORAGE_CLASS=ceph-rbd-durable
        export REGISTRY_PLACEMENT_READY_TIMEOUT="${to}"
        bash "${TOOL}" --apply
    )
}
: > "${TMP}/ssh-wait.log"
out="$(run_wait "${TMP}/pods-old.json" "${TMP}/pods-new.json" 5 2>&1)"; rc=$?
chk "⑪ 替换 Pod Ready 等待退出码 0" "0" "${rc}"
chk_contains "⑪ 删除旧 Pod" "delete pod -l k8s-app=registry" "$(cat "${TMP}/ssh-wait.log")"
out="$(run_wait "${TMP}/pods-none.json" "${TMP}/pods-none.json" 1 2>&1)"; rc=$?
chk "⑪ Ready 超时退出码非 0" "1" "${rc}"
chk_contains "⑪ 报未 Ready" "未在 1s 内 Ready" "${out}"
out="$(run_wait "${TMP}/pods-terminating.json" "${TMP}/pods-terminating.json" 1 2>&1)"; rc=$?
chk "⑪ terminating Pod 不算 Ready(超时)" "1" "${rc}"
chk_contains "⑪ terminating 超时报未 Ready" "未在 1s 内 Ready" "${out}"

echo "== ⑫ apply: 已收敛(现有 Pod 带 master selector)不重复删除 =="
mkdir -p "${TMP}/bin-converged"
cat > "${TMP}/bin-converged/ssh" <<'FAKE'
#!/bin/bash
seen=0; cmd=""
for a in "$@"; do
    if [ "${seen}" = "0" ]; then case "$a" in *@*) seen=1 ;; esac; else cmd="${cmd}${cmd:+ }${a}"; fi
done
printf '%s\n' "${cmd}" >> "${FAKE_SSH_LOG:?}"
case "${cmd}" in
    *"get pods -l k8s-app=registry -o json"*) echo '{"items":[{"metadata":{"name":"registry-ok"},"spec":{"nodeSelector":{"node-role.kubernetes.io/control-plane":""}}}]}' ;;
    *"delete pod"*) : ;;
    *" get "*) : ;;
esac
exit 0
FAKE
chmod +x "${TMP}/bin-converged/ssh"
: > "${TMP}/ssh-converged.log"
out="$(
    (
        export PATH="${TMP}/bin-converged:${PATH}"
        export CLUSTER_CONF="${TMP}/cluster.conf" CLUSTER_DEFAULTS_CONF="${TMP}/defaults.conf"
        export OFFLINE_FILES_ROOT="${TMP}/offline" CUBESTACK_RELEASE_AUTO=false
        export SSH_KEY_DIR="${TMP}/keys" SSH_KEY_NAME="fake_key"
        export FAKE_SSH_LOG="${TMP}/ssh-converged.log"
        export REGISTRY_STORAGE_CLASS=ceph-rbd-durable
        export REGISTRY_PLACEMENT_READY_TIMEOUT=0
        bash "${TOOL}" --apply
    ) 2>&1
)"; rc=$?
chk "⑫ 已收敛 apply 退出码 0" "0" "${rc}"
chk_contains "⑫ 提示已收敛" "已带 master selector(已收敛), 跳过删除" "${out}"
chk_not_contains "⑫ 不删除已收敛 Pod" "delete pod -l k8s-app=registry" "$(cat "${TMP}/ssh-converged.log")"

echo "== ⑬ remove partial-remove: 删除残留 Pod 后等待 replacement Ready =="
mkdir -p "${TMP}/json-remove-wait"
for _w in coredns metrics-server dns-autoscaler calico-kube-controllers controller; do
    printf '%s\n' '{"spec":{"template":{"spec":{}}}}' > "${TMP}/json-remove-wait/${_w}.json"
done
printf '%s\n' '{"spec":{"template":{"spec":{}}}}' > "${TMP}/json-remove-wait/registry.json"
cat > "${TMP}/json-remove-wait/pods.json" <<'EOF'
{"items":[{"metadata":{"name":"registry-stale"},"spec":{"nodeSelector":{"node-role.kubernetes.io/control-plane":""}}}]}
EOF
cat > "${TMP}/json-remove-wait/pods-after.json" <<'EOF'
{"items":[{"metadata":{"name":"registry-new"},"status":{"phase":"Running","conditions":[{"type":"Ready","status":"True"}]}}]}
EOF
printf '%s\n' '{"items":[]}' > "${TMP}/json-remove-wait/pods-none-after.json"
out="$(REMOVE_WAIT_TIMEOUT=5 FAKE_PODS_AFTER_DELETE="${TMP}/json-remove-wait/pods-after.json" run_remove "${TMP}/json-remove-wait" 2>&1)"; rc=$?
chk "⑬ partial-remove 删除后等待 Ready 成功" "0" "${rc}"
chk_contains "⑬ 删除残留 Pod" "delete pod registry-stale" "$(cat "${TMP}/ssh-remove.log")"
out="$(REMOVE_WAIT_TIMEOUT=1 FAKE_PODS_AFTER_DELETE="${TMP}/json-remove-wait/pods-none-after.json" run_remove "${TMP}/json-remove-wait" 2>&1)"; rc=$?
chk "⑬ partial-remove Ready 超时非 0" "1" "${rc}"
chk_contains "⑬ 报未 Ready" "未在 1s 内 Ready" "${out}"

echo "== ⑭ readiness 查询保留含空格的 SSH_KEY_DIR =="
mkdir -p "${TMP}/keys with space"; : > "${TMP}/keys with space/fake_key"
out="$(WAIT_KEY_DIR="${TMP}/keys with space" run_wait "${TMP}/pods-old.json" "${TMP}/pods-new.json" 5 2>&1)"; rc=$?
chk "⑭ 含空格 key 路径 readiness 成功" "0" "${rc}"
chk_not_contains "⑭ 无 BAD_KEY_ARG" "BAD_KEY_ARG" "${out}"

echo ""
if [ "${fail}" = "0" ]; then
    echo "✅ test-master-placement: 全部通过"
else
    echo "❌ test-master-placement: 存在失败项"
fi
exit "${fail}"
