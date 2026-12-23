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
#   ⑨ 旧两字段契约兼容
#   ⑩ 宿主驱动选择: PCI 状态未知必须回退容器驱动
#   ⑪ 文件下部合并节: AMD chart 镜像提取/完整性绊线、驱动裁决、卸载归属、
#      Radeon UMC ECC 健康阈值兼容、非 DaemonSet 组件 master placement(原独立 test-amd-*.sh)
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
# bash 内建子串判断(避免 printf|grep -q 在 pipefail 下偶发 SIGPIPE 141)
has_sub() { [[ "$2" == *"$1"* ]] && echo 1 || echo 0; }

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

# ============================================================
# 本套件同时收纳 AMD GPU Operator 的离线回归(原独立 test-amd-*.sh):
#   · chart 镜像提取器(amd-chart-images)与完整性绊线;
#   · 驱动裁决 auto/inbox/kmm;
#   · Radeon UMC ECC 健康阈值兼容;
#   节选执行仍在同一脚本内, 共享 chk/fail 语义。
# ============================================================

_sec_amd_chart_images() (
    set -uo pipefail
    fail=0
    TMP="${TMP}/amd-chart-images"; mkdir -p "${TMP}"
    command -v helm >/dev/null 2>&1 || { echo "  skip AMD chart 镜像提取(helm 不可用)"; exit 0; }
    TOOL="${REPO_ROOT}/deployments/scripts/tools/images/amd-chart-images.sh"
    CHART="${REPO_ROOT}/deployments/cubestack-addon/amd-gpu-operator/gpu-operator-charts-v1.5.1.tgz"
    [ -f "${CHART}" ] || { echo "  FAIL 缺少 vendored chart ${CHART}"; exit 1; }
    has() { case "$2" in *"$1"*) return 0 ;; *) return 1 ;; esac; }
    _PLUGIN_VER="1.31.0.12"  # secret-scan: allow(AMD device plugin version, not a public IPv4)
    SET_BASE=(
      --set remediation.enabled=false
      --set node-feature-discovery.enabled=true
      --set deviceConfig.spec.commonConfig.initContainerImage=docker.io/library/busybox:1.36
      --set deviceConfig.spec.commonConfig.utilsContainer.image=docker.io/rocm/gpu-operator-utils:v1.5.1
      --set "deviceConfig.spec.devicePlugin.devicePluginImage=docker.io/rocm/k8s-device-plugin:${_PLUGIN_VER}"
      --set "deviceConfig.spec.devicePlugin.nodeLabellerImage=docker.io/rocm/k8s-device-plugin:labeller-${_PLUGIN_VER}"
      --set deviceConfig.spec.metricsExporter.image=docker.io/rocm/device-metrics-exporter:v1.5.1
    )
    SET_CORE=( "${SET_BASE[@]}" --set kmm.enabled=false --set kmm.watch=false )
    OUT="$(bash "${TOOL}" "${CHART}" "${SET_CORE[@]}")" || fail=1
    for ref in \
      docker.io/rocm/gpu-operator:v1.5.1 \
      docker.io/rocm/gpu-operator-utils:v1.5.1 \
      "docker.io/rocm/k8s-device-plugin:labeller-${_PLUGIN_VER}" \
      docker.io/rocm/device-metrics-exporter:v1.5.1 \
      docker.io/library/busybox:1.36 \
      registry.k8s.io/nfd/node-feature-discovery:v0.18.3 \
      "docker.io/rocm/k8s-device-plugin:${_PLUGIN_VER}"; do
      has "${ref}" "${OUT}" && echo "  ok  包含 ${ref}" || { echo "  FAIL 缺少 ${ref}"; fail=1; }
    done
    chk "核心镜像数量" "7" "$(printf '%s\n' "${OUT}" | sed '/^$/d' | wc -l | tr -d ' ')"
    for bad in test-runner device-config-manager k8s-gpu-dra-driver kube-rbac-proxy kaniko-project/executor driverImage; do
      has "${bad}" "${OUT}" && { echo "  FAIL 不应包含 ${bad}"; fail=1; } || echo "  ok  已过滤 ${bad}"
    done
    SET_KMM=( "${SET_BASE[@]}" --set kmm.enabled=true --set kmm.watch=true )
    OUT_KMM="$(bash "${TOOL}" "${CHART}" "${SET_KMM[@]}")" || fail=1
    for ref in \
      docker.io/rocm/kernel-module-management-operator:v1.5.1 \
      docker.io/rocm/kernel-module-management-webhook-server:v1.5.1 \
      docker.io/rocm/kernel-module-management-worker:v1.5.1 \
      docker.io/rocm/kernel-module-management-signimage:v1.5.1; do
      has "${ref}" "${OUT_KMM}" && echo "  ok  包含 ${ref}" || { echo "  FAIL 缺少 ${ref}"; fail=1; }
    done
    has kaniko-project/executor "${OUT_KMM}" && { echo "  FAIL 不应包含 kaniko"; fail=1; } || echo "  ok  已过滤 kaniko"
    SET_NO_NFD=( "${SET_BASE[@]}" --set node-feature-discovery.enabled=false --set kmm.enabled=false --set kmm.watch=false )
    OUT_NO_NFD="$(bash "${TOOL}" "${CHART}" "${SET_NO_NFD[@]}")" || fail=1
    has node-feature-discovery "${OUT_NO_NFD}" && { echo "  FAIL 不应包含 NFD"; fail=1; } || echo "  ok  已排除 NFD"
    mkdir -p "${TMP}/bad/templates"
    printf 'apiVersion: v2\nname: bad-chart\nversion: v0.0.0\n' > "${TMP}/bad/Chart.yaml"
    cat > "${TMP}/bad/templates/dep.yaml" <<'EOF'
apiVersion: apps/v1
kind: Deployment
metadata:
  name: only-operator
spec:
  selector:
    matchLabels: {app: x}
  template:
    metadata:
      labels: {app: x}
    spec:
      containers:
        - name: x
          image: docker.io/rocm/gpu-operator:v1.5.1
EOF
    ERR="$(bash "${TOOL}" "${TMP}/bad" 2>&1)" && { echo "  FAIL 缺失核心镜像未触发绊线"; fail=1; } || echo "  ok  完整性绊线生效"
    has "镜像提取不完整" "${ERR}" && echo "  ok  绊线报错" || { echo "  FAIL 未触发绊线"; fail=1; }
    SET_CORE_EQ=( "${SET_BASE[@]}" --set=kmm.enabled=false --set=kmm.watch=false --set=node-feature-discovery.enabled=false )
    OUT_EQ="$(bash "${TOOL}" "${CHART}" "${SET_CORE_EQ[@]}")" || fail=1
    has node-feature-discovery "${OUT_EQ}" && { echo "  FAIL 单参数形式未排除 NFD"; fail=1; } || echo "  ok  单参数形式已排除 NFD"
    SET_KMM_EQ=( "${SET_BASE[@]}" --set=kmm.enabled=true --set=kmm.watch=true )
    OUT_KMM_EQ="$(bash "${TOOL}" "${CHART}" "${SET_KMM_EQ[@]}")" || fail=1
    has kernel-module-management-operator "${OUT_KMM_EQ}" && echo "  ok  单参数形式包含 KMM" || { echo "  FAIL 单参数形式缺少 KMM"; fail=1; }
    exit "${fail}"
)

_sec_amd_driver_policy() (
    set -uo pipefail
    fail=0
    TMP="${TMP}/amd-driver-policy"; mkdir -p "${TMP}"
    MOD="${REPO_ROOT}/deployments/scripts/modules/03_addon/16_amd_gpu.sh"
    BLOCK="$(sed -n '/^case "${DRIVER_MODE}" in/,/^esac$/p' "${MOD}")"
    [ -n "${BLOCK}" ] || { echo "  FAIL 无法抽取驱动裁决块"; exit 1; }
    _run() {
        (
            set +u
            DRIVER_MODE="$1"; DRIVER_IMAGE="$2"; DRIVER_VERSION="6.2.2"
            _DRIVER_RESOLVED="inbox"; _KMM="false"; _DRIVER_ENABLE="false"; _DRIVER_TLS_INSECURE="false"
            GPU_NODES=(); declare -A GPU_HOST_DRIVER=()
            if [ "$4" = "1" ]; then
                GPU_NODES=("n1 10.0.0.1 6.8.0-136-generic 24.04")
                [ "$3" = "none" ] || GPU_HOST_DRIVER["n1"]="$3"
            fi
            err() { :; }; warn() { :; }; ok() { :; }; say() { :; }
            SSH() { return 0; }
            _skopeo_rc="${5:-0}"; skopeo() { return "${_skopeo_rc}"; }
            eval "${BLOCK}"
            printf '%s %s %s' "${_DRIVER_RESOLVED}" "${_KMM}" "${_DRIVER_ENABLE}"
        )
    }
    chk "auto + 有卡 + 宿主驱动 yes → inbox" "inbox false false" "$(_run auto repo/kmod yes 1 0)"
    _run auto repo/kmod no 1 0 >/dev/null 2>&1; chk_rc "auto + 缺宿主驱动 → exit 1" "1" "$?"
    chk "auto + 探测 unknown → inbox" "inbox false false" "$(_run auto repo/kmod unknown 1 0)"
    chk "auto + 无卡 → inbox" "inbox false false" "$(_run auto repo/kmod none 0 0)"
    chk "inbox 显式覆盖 → inbox" "inbox false false" "$(_run inbox repo/kmod no 1 0)"
    _run kmm "" yes 1 0 >/dev/null 2>&1; chk_rc "kmm 缺 DRIVER_IMAGE → exit 1" "1" "$?"
    _run kmm repo/kmod:v1 yes 1 0 >/dev/null 2>&1; chk_rc "kmm DRIVER_IMAGE 带 tag → exit 1" "1" "$?"
    chk_rc "kmm + 合法配置 → 0" "0" "$(_run kmm repo/kmod yes 1 0 >/dev/null 2>&1; echo $?)"
    _run kmm repo/kmod yes 1 1 >/dev/null 2>&1; chk_rc "kmm 预编译镜像缺失 → exit 1" "1" "$?"
    # 卸载归属: 资源存在 ≠ 所有权(CodeRabbit 2026-12-21 Major)
    MODTXT="$(cat "${MOD}")"
    chk "资源存在旧判据(_have=1)已移除" "0" "$(printf '%s\n' "${MODTXT}" | grep -c '_have=1' || true)"
    for _need in 'cubestack-install-record' '"amd_gpu", "amd_gpu_operator"' '不作为所有权证据'; do
        case "${MODTXT}" in *"${_need}"*) echo "  ok  ${_need}" ;; *) echo "  FAIL 缺少 ${_need}"; fail=1 ;; esac
    done
    _rec_line="$(printf '%s\n' "${MODTXT}" | grep -nF 'cubestack-install-record' | head -1 | cut -d: -f1)"
    _del_line="$(printf '%s\n' "${MODTXT}" | grep -nF 'delete ns ${_ns}' | head -1 | cut -d: -f1)"
    chk "归属校验在删除命名空间之前" "1" \
        "$([ -n "${_rec_line}" ] && [ -n "${_del_line}" ] && [ "${_rec_line}" -lt "${_del_line}" ] && echo 1 || echo 0)"
    # 前缀纠偏必须用对账后的复核快照(CodeRabbit 2026-12-21 Major)
    chk "前缀纠偏引用对账后复核快照" "1" "$(has_sub '_dc_fresh_json' "${MODTXT}")"
    chk "复核读取失败跳过(不回退旧快照)" "1" "$(has_sub '不使用对账前快照' "${MODTXT}")"
    _fresh_line="$(printf '%s\n' "${MODTXT}" | grep -nF '_dc_fresh_json="$( (SSH' | head -1 | cut -d: -f1)"
    _prefix_line="$(printf '%s\n' "${MODTXT}" | grep -nF 'if [ -n "${_MIRROR}" ] && [ -n "${_dc_fresh_json}" ]' | head -1 | cut -d: -f1)"
    chk "复核读取在前缀纠偏之前" "1" \
        "$([ -n "${_fresh_line}" ] && [ -n "${_prefix_line}" ] && [ "${_fresh_line}" -lt "${_prefix_line}" ] && echo 1 || echo 0)"
    exit "${fail}"
)

_sec_amd_uninstall_cleanup() (
    set -uo pipefail
    fail=0
    TMP="${TMP}/amd-uninstall-cleanup"; mkdir -p "${TMP}"
    MOD="${REPO_ROOT}/deployments/scripts/modules/03_addon/16_amd_gpu.sh"
    awk '/^_amd_cleanup_helm_cluster_resources\(\)/,/^}/' "${MOD}" > "${TMP}/fn.sh"
    [ -s "${TMP}/fn.sh" ] || { echo "  FAIL 无法抽取 _amd_cleanup_helm_cluster_resources"; exit 1; }
    cat > "${TMP}/fixture-cr.json" <<'JSON'
{"items":[
 {"metadata":{"name":"amd-match","annotations":{"meta.helm.sh/release-name":"amd-gpu-operator","meta.helm.sh/release-namespace":"kube-amd-gpu"}}},
 {"metadata":{"name":"other-ns","annotations":{"meta.helm.sh/release-name":"amd-gpu-operator","meta.helm.sh/release-namespace":"other-ns"}}},
 {"metadata":{"name":"other-rel","annotations":{"meta.helm.sh/release-name":"other-release","meta.helm.sh/release-namespace":"kube-amd-gpu"}}},
 {"metadata":{"name":"no-annotations"}}
]}
JSON
    cat > "${TMP}/fixture-nfr.json" <<'JSON'
{"items":[
 {"metadata":{"name":"amd-gpu-label-nfd-rule","annotations":{"meta.helm.sh/release-name":"amd-gpu-operator","meta.helm.sh/release-namespace":"kube-amd-gpu"}}},
 {"metadata":{"name":"other-nfr","annotations":{}}}
]}
JSON
    cat > "${TMP}/fixture-dc.json" <<'JSON'
{"items":[
 {"metadata":{"name":"gpu.amd.com","annotations":{"meta.helm.sh/release-name":"amd-gpu-operator","meta.helm.sh/release-namespace":"kube-amd-gpu"}}}
]}
JSON
    : > "${TMP}/deleted.log"
    SSH() {
        case "$*" in
            *"get clusterrole -o json"*) cat "${TMP}/fixture-cr.json" ;;
            *"get nodefeaturerules.nfd.k8s-sigs.io -o json"*) cat "${TMP}/fixture-nfr.json" ;;
            *"get deviceclasses.resource.k8s.io -o json"*) cat "${TMP}/fixture-dc.json" ;;
            *" delete "*) printf '%s\n' "$*" >> "${TMP}/deleted.log" ;;
            *) return 1 ;;
        esac
    }
    say() { :; }
    K="sudo kubectl"
    source "${TMP}/fn.sh"
    set -e
    _amd_cleanup_helm_cluster_resources "kube-amd-gpu" "amd-gpu-operator"
    chk "清理仅删本 release 的 ClusterRole" "1" "$(grep -cF 'delete clusterrole amd-match' "${TMP}/deleted.log" || true)"
    chk "不误删其它 namespace 的 ClusterRole" "0" "$(grep -cF 'other-ns' "${TMP}/deleted.log" || true)"
    chk "不误删其它 release 的 ClusterRole" "0" "$(grep -cF 'other-rel' "${TMP}/deleted.log" || true)"
    chk "不误删无 Helm 注记的 ClusterRole" "0" "$(grep -cF 'no-annotations' "${TMP}/deleted.log" || true)"
    chk "清理本 release 的 NodeFeatureRule" "1" "$(grep -cF 'delete nodefeaturerules.nfd.k8s-sigs.io amd-gpu-label-nfd-rule' "${TMP}/deleted.log" || true)"
    chk "不误删无 Helm 注记的 NodeFeatureRule" "0" "$(grep -cF 'other-nfr' "${TMP}/deleted.log" || true)"
    chk "清理本 release 的 DeviceClass" "1" "$(grep -cF 'delete deviceclasses.resource.k8s.io gpu.amd.com' "${TMP}/deleted.log" || true)"
    # 顺序围栏: finalizer 预清 → helm uninstall → 集群级遗留清理 → 删命名空间
    MODTXT="$(cat "${MOD}")"
    _dc_line="$(printf '%s\n' "${MODTXT}" | grep -nF 'patch deviceconfig default --type=merge' | head -1 | cut -d: -f1)"
    _helm_line="$(printf '%s\n' "${MODTXT}" | grep -nF 'helm uninstall "${_rel}" -n "${_ns}"' | head -1 | cut -d: -f1)"
    _clean_line="$(printf '%s\n' "${MODTXT}" | grep -nF '_amd_cleanup_helm_cluster_resources "${_ns}" "${_rel}"' | head -1 | cut -d: -f1)"
    _ns_line="$(printf '%s\n' "${MODTXT}" | grep -nF 'delete ns ${_ns}' | head -1 | cut -d: -f1)"
    chk "DeviceConfig finalizer 预清在 helm uninstall 之前" "1" \
        "$([ -n "${_dc_line}" ] && [ -n "${_helm_line}" ] && [ "${_dc_line}" -lt "${_helm_line}" ] && echo 1 || echo 0)"
    chk "集群级遗留清理在 helm uninstall 之后" "1" \
        "$([ -n "${_helm_line}" ] && [ -n "${_clean_line}" ] && [ "${_helm_line}" -lt "${_clean_line}" ] && echo 1 || echo 0)"
    chk "集群级遗留清理在删除命名空间之前" "1" \
        "$([ -n "${_clean_line}" ] && [ -n "${_ns_line}" ] && [ "${_clean_line}" -lt "${_ns_line}" ] && echo 1 || echo 0)"
    for _need in 'meta.helm.sh/release-name' 'meta.helm.sh/release-namespace'; do
        case "${MODTXT}" in *"${_need}"*) echo "  ok  ${_need}" ;; *) echo "  FAIL 缺少 ${_need}"; fail=1 ;; esac
    done
    exit "${fail}"
)

_sec_amd_namespace_resolution() (
    set -uo pipefail
    fail=0
    TMP="${TMP}/amd-ns-resolution"; mkdir -p "${TMP}"
    LIB="${REPO_ROOT}/deployments/scripts/lib-common.sh"
    MOD="${REPO_ROOT}/deployments/scripts/modules/03_addon/16_amd_gpu.sh"
    VERIFY="${REPO_ROOT}/deployments/scripts/modules/03_addon/31_verify_amd_gpu.sh"
    awk '/^component_is_recorded\(\)/,/^}/' "${LIB}" > "${TMP}/fn-recorded.sh"
    awk '/^resolve_helm_release_namespace\(\)/,/^}/' "${LIB}" > "${TMP}/fn-resolve.sh"
    chk "component_is_recorded 可提取" "1" "$([ -s "${TMP}/fn-recorded.sh" ] && echo 1 || echo 0)"
    chk "resolve_helm_release_namespace 可提取" "1" "$([ -s "${TMP}/fn-resolve.sh" ] && echo 1 || echo 0)"
    _run_recorded() {
        local cm="$1"; shift
        (
            set +u
            SSH() { printf '%s' "${cm}"; }
            K="kubectl"; _INIT_REMOTE_KUBECTL=1
            RECORD_CM_NS="kube-system"; RECORD_CM_NAME="cubestack-install-record"
            source "${TMP}/fn-recorded.sh"
            component_is_recorded "$@"
        )
    }
    _run_recorded_cmd() { # <output> <rc> <key...>
        local out="$1" rc="$2"; shift 2
        (
            set +u
            SSH() { printf '%s' "${out}"; return "${rc}"; }
            K="kubectl"; _INIT_REMOTE_KUBECTL=1
            RECORD_CM_NS="kube-system"; RECORD_CM_NAME="cubestack-install-record"
            source "${TMP}/fn-recorded.sh"
            component_is_recorded "$@"
        )
    }
    _CM_AMD='{"data":{"record.json":"{\"components\":[{\"key\":\"amd_gpu\",\"seq\":1}]}"}}'
    _CM_ALIAS='{"data":{"record.json":"{\"components\":[{\"key\":\"amd_gpu_operator\",\"seq\":1}]}"}}'
    _run_recorded "${_CM_AMD}" amd_gpu; chk_rc "登记含 amd_gpu → 已记录" "0" "$?"
    _run_recorded "${_CM_AMD}" amd_gpu amd_gpu_operator; chk_rc "新 key 登记可被 key+别名匹配" "0" "$?"
    _run_recorded "${_CM_ALIAS}" amd_gpu amd_gpu_operator; chk_rc "旧别名登记可被 key+别名匹配" "0" "$?"
    _run_recorded "${_CM_AMD}" other_component; chk_rc "登记不含其它组件" "1" "$?"
    _run_recorded '{}' amd_gpu; chk_rc "无登记 ConfigMap → 未记录" "1" "$?"
    _run_recorded_cmd '' 255 amd_gpu; chk_rc "读取登记失败(SSH) → 返回 2" "2" "$?"
    _run_recorded_cmd 'Error from server (NotFound): configmaps "cubestack-install-record" not found' 1 amd_gpu; chk_rc "确认无登记 ConfigMap → 返回 1" "1" "$?"
    _run_recorded_cmd 'Error from server (Forbidden): configmaps is forbidden' 1 amd_gpu; chk_rc "读取登记被拒 → 返回 2" "2" "$?"
    _run_recorded_cmd 'sudo: kubectl: command not found' 1 amd_gpu; chk_rc "kubectl 不可用 → 返回 2" "2" "$?"
    _run_recorded 'not-json' amd_gpu; chk_rc "登记 JSON 损坏 → 返回 2" "2" "$?"

    _run_resolve() { # <deployed_cols> <all_cols> <clusterrole_json> <fallback> [preferred...]
        local sec_dep="$1" sec_all="$2" cr="$3"; shift 3
        (
            set +u
            SSH() {
                case "$*" in
                    *"owner=helm,name=amd-gpu-operator,status=deployed"*) printf '%s' "${sec_dep}" ;;
                    *"get secrets -A -l owner=helm,name=amd-gpu-operator"*) printf '%s' "${sec_all}" ;;
                    *"get clusterrole -o json"*) printf '%s' "${cr}" ;;
                    *) : ;;
                esac
            }
            K="kubectl"; _INIT_REMOTE_KUBECTL=1
            source "${TMP}/fn-resolve.sh"
            resolve_helm_release_namespace amd-gpu-operator "$@"
        )
    }
    _CR_OLD='{"items":[{"metadata":{"name":"amd-gpu-operator-x","annotations":{"meta.helm.sh/release-name":"amd-gpu-operator","meta.helm.sh/release-namespace":"kube-amd-gpu"}}}]}'
    _CR_OTHER='{"items":[{"metadata":{"name":"other","annotations":{"meta.helm.sh/release-name":"other-rel","meta.helm.sh/release-namespace":"other-ns"}}}]}'
    _CR_EVIL='{"items":[{"metadata":{"name":"evil","annotations":{"meta.helm.sh/release-name":"amd-gpu-operator","meta.helm.sh/release-namespace":"a;id;#"}}},{"metadata":{"name":"legacy","annotations":{"meta.helm.sh/release-name":"amd-gpu-operator","meta.helm.sh/release-namespace":"legacy-amd"}}}]}'
    _CR_ONLY_EVIL='{"items":[{"metadata":{"name":"evil","annotations":{"meta.helm.sh/release-name":"amd-gpu-operator","meta.helm.sh/release-namespace":"a;id;#"}}}]}'
    chk "存量旧命名空间 release → 解析为 kube-amd-gpu" "kube-amd-gpu" \
        "$(_run_resolve "$(printf 'kube-amd-gpu\n')" "" "" "amd-operator" "kube-amd-gpu")"
    chk "新命名空间 release 优先 fallback" "amd-operator" \
        "$(_run_resolve "$(printf 'amd-operator\nkube-amd-gpu\n')" "" "" "amd-operator" "kube-amd-gpu")"
    chk "deployed secret 优先于 fallback 的 stale 记录" "kube-amd-gpu" \
        "$(_run_resolve "$(printf 'kube-amd-gpu\n')" "$(printf 'amd-operator\nkube-amd-gpu\n')" "" "amd-operator" "kube-amd-gpu")"
    chk "无 deployed 才回退全部状态 secret" "kube-amd-gpu" \
        "$(_run_resolve "" "$(printf 'kube-amd-gpu\n')" "" "amd-operator" "kube-amd-gpu")"
    chk "secret 丢失 → 按 Helm 注记解析旧命名空间" "kube-amd-gpu" \
        "$(_run_resolve "" "" "${_CR_OLD}" "amd-operator" "kube-amd-gpu")"
    chk "恶意注记命名空间被过滤, 选合法候选" "legacy-amd" \
        "$(_run_resolve "" "" "${_CR_EVIL}" "amd-operator" "kube-amd-gpu")"
    chk "仅有恶意注记 → 回退 fallback" "amd-operator" \
        "$(_run_resolve "" "" "${_CR_ONLY_EVIL}" "amd-operator" "kube-amd-gpu")"
    chk "无关 release 注记不误判" "amd-operator" \
        "$(_run_resolve "" "" "${_CR_OTHER}" "amd-operator" "kube-amd-gpu")"
    chk "全无命中 → fallback 配置值" "amd-operator" \
        "$(_run_resolve "" "" "" "amd-operator" "kube-amd-gpu")"

    MODTXT="$(cat "${MOD}")"
    VERTXT="$(cat "${VERIFY}")"
    chk "安装分支解析存量 release 命名空间" "1" \
        "$(has_sub 'resolve_helm_release_namespace "${RELEASE}" "${_cfg_ns}" "kube-amd-gpu"' "${MODTXT}")"
    chk "卸载分支解析存量 release 命名空间" "1" \
        "$(has_sub 'resolve_helm_release_namespace "${_rel}" "${_cfg_ns}" "kube-amd-gpu"' "${MODTXT}")"
    chk "verify 解析存量 release 命名空间" "1" \
        "$(has_sub 'resolve_helm_release_namespace' "${VERTXT}")"
    chk "安装分支以登记作为存量探测门槛" "1" \
        "$(has_sub 'component_is_recorded amd_gpu amd_gpu_operator || _amd_rec_rc=$?' "${MODTXT}")"
    chk "卸载分支以登记作为删除门槛" "1" \
        "$(printf '%s\n' "${MODTXT}" | grep -ciF 'cubestack-install-record' | awk '{print ($1>=1)?1:0}')"
    chk "verify 同样以登记作为存量探测门槛" "1" \
        "$(has_sub 'component_is_recorded amd_gpu amd_gpu_operator || _amd_rec_rc=$?' "${VERTXT}")"
    chk "安装分支对登记读取失败有中止分支" "1" \
        "$(has_sub 'err "  读取安装登记(cubestack-install-record)失败' "${MODTXT}")"
    chk "verify 对登记读取失败有中止分支" "1" \
        "$(has_sub 'err "  读取安装登记(cubestack-install-record)失败' "${VERTXT}")"
    _own_line="$(printf '%s\n' "${MODTXT}" | grep -nF 'if [ "${_owned}" != "1" ]; then' | head -1 | cut -d: -f1)"
    _res_line="$(printf '%s\n' "${MODTXT}" | grep -nF 'resolve_helm_release_namespace "${_rel}" "${_cfg_ns}"' | head -1 | cut -d: -f1)"
    _helm_line="$(printf '%s\n' "${MODTXT}" | grep -nF 'helm uninstall "${_rel}" -n "${_ns}"' | head -1 | cut -d: -f1)"
    chk "卸载命名空间解析发生在归属校验之后、helm uninstall 之前" "1" \
        "$([ -n "${_own_line}" ] && [ -n "${_res_line}" ] && [ -n "${_helm_line}" ] && [ "${_own_line}" -lt "${_res_line}" ] && [ "${_res_line}" -lt "${_helm_line}" ] && echo 1 || echo 0)"
    exit "${fail}"
)

_sec_amd_ecc_health() (
    set -uo pipefail
    fail=0
    TMP="${TMP}/amd-ecc"; mkdir -p "${TMP}"
    MOD="${REPO_ROOT}/deployments/scripts/modules/03_addon/16_amd_gpu.sh"
    VERIFY="${REPO_ROOT}/deployments/scripts/modules/03_addon/31_verify_amd_gpu.sh"
    has() { grep -qF -- "$1" "$2" && echo 1 || echo 0; }
    awk '/^_node_amd_gpu_is_radeon\(\)/,/^}/' "${MOD}" > "${TMP}/fn.sh"
    chk "Radeon 探测函数可提取" "1" "$([ -s "${TMP}/fn.sh" ] && echo 1 || echo 0)"
    ssh_user_for_ip() { echo ubuntu; }
    SSH_KEY=/dev/null; SSH_OPTS=""
    source "${TMP}/fn.sh"
    chk "Radeon W7900D → 命中" "0" "$(ssh() { printf '%s\n' '03:00.0 VGA compatible controller [0300]: Advanced Micro Devices, Inc. [AMD/ATI] Navi 31 [Radeon Pro W7900D] [1002:744b]'; }; _node_amd_gpu_is_radeon 10.0.0.1 >/dev/null 2>&1; echo $?)"
    chk "Instinct MI300X → 不命中" "1" "$(ssh() { printf '%s\n' '03:00.0 Processing accelerators [1200]: Advanced Micro Devices, Inc. [AMD/ATI] Instinct MI300X [1002:74a1]'; }; _node_amd_gpu_is_radeon 10.0.0.1 >/dev/null 2>&1; echo $?)"
    chk "探测为空 → 不命中" "1" "$(ssh() { :; }; _node_amd_gpu_is_radeon 10.0.0.1 >/dev/null 2>&1; echo $?)"
    chk "模块引用 GPU_ECC_UNCORRECT_UMC" "1" "$(has 'GPU_ECC_UNCORRECT_UMC' "${MOD}")"
    chk "模块使用 amd-exporter-health-config" "1" "$(has 'amd-exporter-health-config' "${MOD}")"
    chk "helm 写入 metricsExporter.config.name" "1" "$(has 'deviceConfig.spec.metricsExporter.config.name=' "${MOD}")"
    chk "存量 DeviceConfig patch 引用" "1" "$(has 'patch deviceconfig default' "${MOD}")"
    chk "仅 Radeon 节点启用兼容" "1" "$(has '_UMC_HEALTH_WORKAROUND' "${MOD}")"
    chk "ConfigMap 含 config.json 键" "1" "$(has 'config.json: |' "${MOD}")"
    chk "阈值 4294967295" "1" "$(has '4294967295' "${MOD}")"
    chk "verify 提示 metricsexporter 点号前缀" "1" "$(has 'metricsexporter.amd.com.gpu.' "${VERIFY}")"
    chk "verify 提示 amd-exporter-health-config" "1" "$(has 'amd-exporter-health-config' "${VERIFY}")"
    exit "${fail}"
)

_sec_amd_master_placement() (
    set -uo pipefail
    fail=0
    chk() { if [ "$2" = "$3" ]; then echo "  ok  $1"; else echo "  FAIL $1: 期望[$2] 实际[$3]"; fail=1; fi; }
    chk_rc() { if [ "$2" = "$3" ]; then echo "  ok  $1"; else echo "  FAIL $1: 期望退出码[$2] 实际[$3]"; fail=1; fi; }
    has() { case "$2" in *"$1"*) echo 1 ;; *) echo 0 ;; esac; }
    TMP="${TMP}/amd-master-placement"; mkdir -p "${TMP}"
    MOD="${REPO_ROOT}/deployments/scripts/modules/03_addon/16_amd_gpu.sh"
    VERIFY="${REPO_ROOT}/deployments/scripts/modules/03_addon/31_verify_amd_gpu.sh"
    DEFAULTS="${REPO_ROOT}/deployments/config/cluster.defaults.conf"
    VALUES="${REPO_ROOT}/deployments/cubestack-addon/amd-gpu-operator/values-master-placement.yaml"
    CHART="${REPO_ROOT}/deployments/cubestack-addon/amd-gpu-operator/gpu-operator-charts-v1.5.1.tgz"
    [ -f "${VALUES}" ] || { echo "  FAIL 缺少 ${VALUES}"; fail=1; }
    MODTXT="$(cat "${MOD}")"
    chk "模块引用 values-master-placement.yaml" "1" "$(has 'values-master-placement.yaml' "${MODTXT}")"
    chk "模块读取 AMD_GPU_OPERATOR_MASTER_PLACEMENT" "1" "$(has 'AMD_GPU_OPERATOR_MASTER_PLACEMENT' "${MODTXT}")"
    chk "模块恒关闭 remediation(chart 无 toleration values, 不纳入 placement)" "1" \
        "$(has '--set "remediation.enabled=false"' "${MODTXT}")"
    chk "defaults 默认开启 master placement" "1" \
        "$(grep -cE '^AMD_GPU_OPERATOR_MASTER_PLACEMENT=.*:-true' "${DEFAULTS}" | awk '{print ($1==1)?1:0}')"
    chk "helm 安装/升级均传 placement 参数" "2" \
        "$(grep -cF '"${_PLACEMENT_ARGS[@]}"' "${MOD}" || true)"
    awk '/^bool_normalize\(\)/,/^}/' "${REPO_ROOT}/deployments/scripts/lib-common.sh" \
        > "${TMP}/fn-bool-normalize.sh"
    chk "bool_normalize 可提取" "1" "$([ -s "${TMP}/fn-bool-normalize.sh" ] && echo 1 || echo 0)"
    # shellcheck disable=SC1090
    source "${TMP}/fn-bool-normalize.sh"
    chk "bool_normalize true" "true" "$(bool_normalize true)"
    chk "bool_normalize TRUE+空白" "true" "$(bool_normalize ' TRUE ')"
    chk "bool_normalize yes → true" "true" "$(bool_normalize yes)"
    chk "bool_normalize false" "false" "$(bool_normalize false)"
    chk "bool_normalize 0 → false" "false" "$(bool_normalize 0)"
    bool_normalize maybe >/dev/null 2>&1
    chk_rc "bool_normalize 非法值 → 非 0" "1" "$?"
    _PBLOCK="$(sed -n '/^if ! _MASTER_PLACEMENT_MODE=/,/^esac$/p' "${MOD}")"
    [ -n "${_PBLOCK}" ] || { echo "  FAIL 无法抽取 placement 开关块"; fail=1; }
    : > "${TMP}/placement-values.yaml"
    _placement_run() {   # <value> [values_path] → 输出 args 数组; 返回块退出码
        (
            set +u
            MASTER_PLACEMENT="$1"
            PLACEMENT_VALUES="${2:-${TMP}/placement-values.yaml}"
            _PLACEMENT_ARGS=()
            err() { :; }; warn() { :; }
            eval "${_PBLOCK}"
            printf '%s' "${_PLACEMENT_ARGS[*]}"
        )
    }
    chk "placement 默认 true → 传 -f values" "-f ${TMP}/placement-values.yaml" \
        "$(_placement_run true)"
    chk "placement 大写/空白兼容( TRUE )" "-f ${TMP}/placement-values.yaml" \
        "$(_placement_run ' TRUE ')"
    chk "placement yes 别名 → 传 -f" "-f ${TMP}/placement-values.yaml" \
        "$(_placement_run yes)"
    chk "placement false → 不传 -f" "" "$(_placement_run false)"
    _placement_run true "${TMP}/missing.yaml" >/dev/null 2>&1
    chk_rc "placement true 但 values 缺失 → 失败" "1" "$?"
    _placement_run maybe >/dev/null 2>&1
    chk_rc "placement 非法值 → 失败" "1" "$?"

    if command -v helm >/dev/null 2>&1 && [ -f "${VALUES}" ] && [ -f "${CHART}" ] \
       && python3 -c 'import yaml' >/dev/null 2>&1; then
        RENDER="${TMP}/render.yaml"
        if ! helm template amd-gpu-operator "${CHART}" \
                -f "${VALUES}" \
                --set remediation.enabled=false \
                --set kmm.enabled=true --set kmm.watch=true \
                --set node-feature-discovery.enabled=true \
                --set deviceConfig.spec.driver.enable=false > "${RENDER}" 2>"${TMP}/helm.err"; then
            echo "  FAIL helm template 渲染失败: $(head -2 "${TMP}/helm.err" | tr '\n' ' ')"
            fail=1
        else
            python3 - "${RENDER}" <<'PY' || fail=1
import sys
import yaml

with open(sys.argv[1], encoding="utf-8") as fh:
    docs = [d for d in yaml.safe_load_all(fh) if isinstance(d, dict)]
workloads = {}
for d in docs:
    kind = d.get("kind")
    if kind in ("Deployment", "DaemonSet", "Job", "StatefulSet"):
        workloads[(kind, (d.get("metadata") or {}).get("name", ""))] = d
fail = False
CP = "node-role.kubernetes.io/control-plane"
UNC = "node.kubernetes.io/unschedulable"


def ok(msg):
    print("  ok  " + msg)


def bad(msg):
    global fail
    fail = True
    print("  FAIL " + msg)


def podspec(d):
    return ((d.get("spec") or {}).get("template") or {}).get("spec") or {}


def has_master_selector(d):
    return (podspec(d).get("nodeSelector") or {}).get(CP) == ""


def has_required_master_affinity(d):
    na = (podspec(d).get("affinity") or {}).get("nodeAffinity") or {}
    req = na.get("requiredDuringSchedulingIgnoredDuringExecution") or {}
    for term in req.get("nodeSelectorTerms") or []:
        for expr in term.get("matchExpressions") or []:
            if expr.get("key") == CP and expr.get("operator") == "Exists":
                return True
    return False


def has_toleration(d, key):
    return any(
        t.get("key") == key and t.get("effect") == "NoSchedule"
        for t in podspec(d).get("tolerations") or []
    )


non_ds = {k: v for k, v in workloads.items() if k[0] != "DaemonSet"}
if not non_ds:
    bad("未渲染任何非 DaemonSet 工作负载")
for (kind, name), d in sorted(non_ds.items()):
    if has_required_master_affinity(d):
        ok(f"{kind}/{name} required master affinity")
    else:
        bad(f"{kind}/{name} 缺 required master affinity")

# Deployment 与 NFD prune Job 要求 master nodeSelector + control-plane/unschedulable toleration;
# AMD Helm hook Job 只消费 controllerManager.manager.tolerations + affinity(chart 不渲染 nodeSelector)。
for (kind, name), d in sorted(non_ds.items()):
    if kind == "Job" and name != "amd-gpu-operator-node-feature-discovery-prune":
        if has_toleration(d, CP) and has_toleration(d, UNC):
            ok(f"Hook Job/{name} master tolerations")
        else:
            bad(f"Hook Job/{name} 缺 control-plane/unschedulable toleration")
        continue
    if has_master_selector(d):
        ok(f"{kind}/{name} master nodeSelector")
    else:
        bad(f"{kind}/{name} 缺 master nodeSelector")
    if has_toleration(d, CP) and has_toleration(d, UNC):
        ok(f"{kind}/{name} master tolerations")
    else:
        bad(f"{kind}/{name} 缺 control-plane/unschedulable toleration")

# DaemonSet(如 NFD worker)必须保持非 master 约束(仍按节点能力/DeviceConfig 调度)
ds = {k: v for k, v in workloads.items() if k[0] == "DaemonSet"}
if not ds:
    bad("未渲染 DaemonSet(NFD worker 等)")
for (kind, name), d in sorted(ds.items()):
    if has_master_selector(d) or has_required_master_affinity(d):
        bad(f"DaemonSet/{name} 不应被约束到 master")
    else:
        ok(f"DaemonSet/{name} 保持非 master 约束")
sys.exit(1 if fail else 0)
PY
        fi
    else
        echo "  skip helm 渲染校验(helm / PyYAML / chart 不可用)"
    fi

    # verify 端核对函数: master 节点识别 + 非 DaemonSet Pod 落点排查
    awk '/^_amd_master_nodes\(\)/,/^}/' "${VERIFY}" > "${TMP}/fn-masters.sh"
    awk '/^_amd_non_ds_off_master\(\)/,/^}/' "${VERIFY}" > "${TMP}/fn-off.sh"
    chk "verify 可提取 _amd_master_nodes" "1" "$([ -s "${TMP}/fn-masters.sh" ] && echo 1 || echo 0)"
    chk "verify 可提取 _amd_non_ds_off_master" "1" "$([ -s "${TMP}/fn-off.sh" ] && echo 1 || echo 0)"
    VERIFY_TXT="$(cat "${VERIFY}")"
    chk "verify 按开关校验 master placement" "1" "$(has 'AMD_GPU_OPERATOR_MASTER_PLACEMENT' "${VERIFY_TXT}")"
    chk "verify 复用 bool_normalize 口径" "1" \
        "$(has 'bool_normalize "${AMD_GPU_OPERATOR_MASTER_PLACEMENT:-true}"' "${VERIFY_TXT}")"
    chk "模块复用 bool_normalize 口径" "1" \
        "$(has 'bool_normalize "${MASTER_PLACEMENT}"' "${MODTXT}")"
    chk "verify 非法开关值中止(不静默跳过)" "1" \
        "$(has 'AMD_GPU_OPERATOR_MASTER_PLACEMENT 值非法' "${VERIFY_TXT}")"
    if [ -s "${TMP}/fn-masters.sh" ] && [ -s "${TMP}/fn-off.sh" ]; then
        # shellcheck disable=SC1090
        source "${TMP}/fn-masters.sh"
        # shellcheck disable=SC1090
        source "${TMP}/fn-off.sh"
        _NODES='{"items":[
          {"metadata":{"name":"m1","labels":{"node-role.kubernetes.io/control-plane":""}}},
          {"metadata":{"name":"m2","labels":{"node-role.kubernetes.io/master":""}}},
          {"metadata":{"name":"w1","labels":{"kubernetes.io/hostname":"w1"}}}
        ]}'
        chk "master 节点列表(control-plane/master, 排除 worker)" "m1 m2" \
            "$(printf '%s' "${_NODES}" | _amd_master_nodes)"
        printf 'not-json' | _amd_master_nodes >/dev/null 2>&1
        chk_rc "非法节点 JSON → 非 0" "2" "$?"
        _PODS='{"items":[
          {"metadata":{"name":"op","ownerReferences":[{"kind":"ReplicaSet"}]},"spec":{"nodeName":"m1"},"status":{"phase":"Running"}},
          {"metadata":{"name":"drift","ownerReferences":[{"kind":"ReplicaSet"}]},"spec":{"nodeName":"w1"},"status":{"phase":"Running"}},
          {"metadata":{"name":"ds-w","ownerReferences":[{"kind":"DaemonSet"}]},"spec":{"nodeName":"w1"},"status":{"phase":"Running"}},
          {"metadata":{"name":"job-done","ownerReferences":[{"kind":"Job"}]},"spec":{"nodeName":"w1"},"status":{"phase":"Succeeded"}},
          {"metadata":{"name":"job-pending","ownerReferences":[{"kind":"Job"}]},"spec":{},"status":{"phase":"Pending"}},
          {"metadata":{"name":"terminating","ownerReferences":[{"kind":"ReplicaSet"}],"deletionTimestamp":"2026-01-01T00:00:00Z"},"spec":{"nodeName":"w1"},"status":{"phase":"Running"}}
        ]}'
        chk "仅标记非 DaemonSet 活跃 Pod 偏离 master" $'drift@w1\njob-pending@<unscheduled>' \
            "$(printf '%s' "${_PODS}" | _amd_non_ds_off_master "m1 m2")"
        printf 'not-json' | _amd_non_ds_off_master "m1" >/dev/null 2>&1
        chk_rc "非法 Pod JSON → 非 0" "2" "$?"
    fi
    exit "${fail}"
)

echo "===== AMD chart 镜像提取(含完整性绊线) ====="
_sec_amd_chart_images || fail=1
echo "===== AMD 驱动裁决 + 卸载归属 ====="
_sec_amd_driver_policy || fail=1
echo "===== AMD 卸载清理集群级 Helm 遗留 ====="
_sec_amd_uninstall_cleanup || fail=1
echo "===== AMD 存量命名空间解析 ====="
_sec_amd_namespace_resolution || fail=1
echo "===== Radeon UMC ECC 健康阈值兼容 ====="
_sec_amd_ecc_health || fail=1
echo "===== AMD 非 DaemonSet 组件 master placement ====="
_sec_amd_master_placement || fail=1

echo ""
if [ "${fail}" = "0" ]; then
    echo "✅ test-gpu-vendor-probe: 全部通过"
else
    echo "❌ test-gpu-vendor-probe: 存在失败项"
fi
exit "${fail}"
