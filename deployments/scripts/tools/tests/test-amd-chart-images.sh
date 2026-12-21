#!/bin/bash
# ============================================================
# test-amd-chart-images.sh — AMD chart 镜像提取器离线回归
# 覆盖:
#   ① 默认(inbox、chart NFD、KMM 关闭)输出核心 7 个镜像;
#   ② 不纳入 test-runner/device-config-manager/dra/kube-rbac-proxy/kaniko/driver 占位;
#   ③ KMM 开启时纳入 4 个 KMM 镜像;
#   ④ NFD 关闭时不纳入 NFD, 其余核心仍通过;
#   ⑤ 缺失核心镜像的 chart 触发完整性绊线(exit 1)。
# 依赖: helm + python3; 使用仓库内 vendored chart(也验证真实 chart 形态)。
# 用法: bash deployments/scripts/tools/tests/test-amd-chart-images.sh
# ============================================================
set -uo pipefail
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../../.." && pwd)"
TOOL="${REPO_ROOT}/deployments/scripts/tools/images/amd-chart-images.sh"
CHART="${REPO_ROOT}/deployments/cubestack-addon/amd-gpu-operator/gpu-operator-charts-v1.5.1.tgz"
TMP="$(mktemp -d)"; trap 'rm -rf "${TMP}"' EXIT
fail=0
chk() { if [ "$2" = "$3" ]; then echo "  ok  $1"; else echo "  FAIL $1: 期望[$2] 实际[$3]"; fail=1; fi; }
has() { case "$2" in *"$1"*) return 0 ;; *) return 1 ;; esac; }

command -v helm >/dev/null 2>&1 || { echo "FAIL: 需要 helm"; exit 1; }
[ -f "${CHART}" ] || { echo "FAIL: 缺少 vendored chart ${CHART}"; exit 1; }

SET_BASE=(
  --set remediation.enabled=false
  --set node-feature-discovery.enabled=true
  --set deviceConfig.spec.commonConfig.initContainerImage=docker.io/library/busybox:1.36
  --set deviceConfig.spec.commonConfig.utilsContainer.image=docker.io/rocm/gpu-operator-utils:v1.5.1
  --set deviceConfig.spec.devicePlugin.devicePluginImage=docker.io/rocm/k8s-device-plugin:1.31.0.12  # secret-scan: allow(AMD device plugin version, not a public IPv4)
  --set deviceConfig.spec.devicePlugin.nodeLabellerImage=docker.io/rocm/k8s-device-plugin:labeller-1.31.0.12
  --set deviceConfig.spec.metricsExporter.image=docker.io/rocm/device-metrics-exporter:v1.5.1
)
SET_CORE=( "${SET_BASE[@]}" --set kmm.enabled=false --set kmm.watch=false )

echo "== ① 默认核心镜像集 =="
OUT="$(bash "${TOOL}" "${CHART}" "${SET_CORE[@]}")"; rc=$?
chk "提取退出码" "0" "${rc}"
for ref in \
  docker.io/rocm/gpu-operator:v1.5.1 \
  docker.io/rocm/gpu-operator-utils:v1.5.1 \
  docker.io/rocm/k8s-device-plugin:labeller-1.31.0.12 \
  docker.io/rocm/device-metrics-exporter:v1.5.1 \
  docker.io/library/busybox:1.36 \
  registry.k8s.io/nfd/node-feature-discovery:v0.18.3 \
  docker.io/rocm/k8s-device-plugin:1.31.0.12; do  # secret-scan: allow(AMD device plugin version, not a public IPv4)
  if has "${ref}" "${OUT}"; then echo "  ok  包含 ${ref}"; else echo "  FAIL 缺少 ${ref}"; fail=1; fi
done
chk "核心镜像数量" "7" "$(printf '%s\n' "${OUT}" | sed '/^$/d' | wc -l | tr -d ' ')"

echo "== ② 不支持组件不得出现 =="
for bad in test-runner device-config-manager k8s-gpu-dra-driver kube-rbac-proxy kaniko-project/executor driverImage; do
  if has "${bad}" "${OUT}"; then echo "  FAIL 不应包含 ${bad}"; fail=1; else echo "  ok  已过滤 ${bad}"; fi
done

echo "== ③ KMM 开启 =="
SET_KMM=( "${SET_BASE[@]}" --set kmm.enabled=true --set kmm.watch=true )
OUT_KMM="$(bash "${TOOL}" "${CHART}" "${SET_KMM[@]}")"; rc=$?
chk "KMM 提取退出码" "0" "${rc}"
for ref in \
  docker.io/rocm/kernel-module-management-operator:v1.5.1 \
  docker.io/rocm/kernel-module-management-webhook-server:v1.5.1 \
  docker.io/rocm/kernel-module-management-worker:v1.5.1 \
  docker.io/rocm/kernel-module-management-signimage:v1.5.1; do
  if has "${ref}" "${OUT_KMM}"; then echo "  ok  包含 ${ref}"; else echo "  FAIL 缺少 ${ref}"; fail=1; fi
done
if has "kaniko-project/executor" "${OUT_KMM}"; then echo "  FAIL 不应包含 kaniko"; fail=1; else echo "  ok  已过滤 kaniko"; fi

echo "== ④ NFD 关闭 =="
SET_NO_NFD=( "${SET_BASE[@]}" --set node-feature-discovery.enabled=false --set kmm.enabled=false --set kmm.watch=false )
OUT_NO_NFD="$(bash "${TOOL}" "${CHART}" "${SET_NO_NFD[@]}")"; rc=$?
chk "NFD 关闭提取退出码" "0" "${rc}"
if has "node-feature-discovery" "${OUT_NO_NFD}"; then echo "  FAIL 不应包含 NFD"; fail=1; else echo "  ok  已排除 NFD"; fi

echo "== ⑤ 完整性绊线 =="
mkdir -p "${TMP}/bad/templates"
cat > "${TMP}/bad/Chart.yaml" <<'EOF'
apiVersion: v2
name: bad-chart
version: v0.0.0
EOF
cat > "${TMP}/bad/templates/dep.yaml" <<'EOF'
apiVersion: apps/v1
kind: Deployment
metadata:
  name: only-operator
spec:
  selector:
    matchLabels:
      app: x
  template:
    metadata:
      labels:
        app: x
    spec:
      containers:
        - name: x
          image: docker.io/rocm/gpu-operator:v1.5.1
EOF
ERR="$(bash "${TOOL}" "${TMP}/bad" 2>&1)"; rc=$?
chk "缺失核心镜像退出码" "1" "${rc}"
if has "镜像提取不完整" "${ERR}"; then echo "  ok  绊线报错"; else echo "  FAIL 未触发绊线: ${ERR}"; fail=1; fi

echo "== ⑥ --set=k=v 单参数写法与 --set k=v 等价 =="
# CodeRabbit 2026-12-21 Minor: 参数判定原只匹配分离写法; --set=node-feature-discovery.enabled=false
# 时仍要求 NFD 镜像 → 完整性绊线误报。两种写法必须同时正确。
SET_NO_NFD_EQ=( "${SET_BASE[@]}" --set=node-feature-discovery.enabled=false --set=kmm.enabled=false --set=kmm.watch=false )
OUT_NO_NFD_EQ="$(bash "${TOOL}" "${CHART}" "${SET_NO_NFD_EQ[@]}")"; rc=$?
chk "单参数形式 NFD 关闭退出码" "0" "${rc}"
if has "node-feature-discovery" "${OUT_NO_NFD_EQ}"; then echo "  FAIL 单参数形式未排除 NFD"; fail=1; else echo "  ok  单参数形式已排除 NFD"; fi
SET_KMM_EQ=( "${SET_BASE[@]}" --set=kmm.enabled=true --set=kmm.watch=true )
OUT_KMM_EQ="$(bash "${TOOL}" "${CHART}" "${SET_KMM_EQ[@]}")"; rc=$?
chk "单参数形式 KMM 开启退出码" "0" "${rc}"
if has "kernel-module-management-operator" "${OUT_KMM_EQ}"; then echo "  ok  单参数形式包含 KMM"; else echo "  FAIL 单参数形式缺少 KMM"; fail=1; fi

echo ""
if [ "${fail}" = "0" ]; then
    echo "✅ test-amd-chart-images: 全部通过"
else
    echo "❌ test-amd-chart-images: 存在失败项"
fi
exit "${fail}"
