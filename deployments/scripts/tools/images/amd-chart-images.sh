#!/bin/bash
# ============================================================
# TOOL: amd-chart-images
# DESC: 从 AMD GPU Operator chart 渲染产物提取**完整镜像集**(推送/备料清单的唯一来源)。
# 用法: amd-chart-images.sh <chart.tgz|chart目录> [helm --set 参数...]
#   · 输出: 每行一个"上游全限定 ref"(去重排序); 供模块推送(离线)与备料清单使用。
#   · 口径:
#       ① PodSpec `image:` 完整 ref 直接取(operator/NFD/KMM/remediation 等);
#       ② DeviceConfig CR 的非标准键 `devicePluginImage` / `nodeLabellerImage` /
#          `initContainerImage` / `testerImage` 等(键名以 Image 结尾)取完整 ref;
#       ③ KMM 的 `RELATED_IMAGE_*` 环境变量取 value;
#       ④ 裸名归一化: `rocm/foo` -> `docker.io/rocm/foo`; `busybox:tag` -> `docker.io/library/busybox:tag`;
#       ⑤ 按**支持边界**过滤: testRunner / configManager / draDriver / kube-rbac-proxy /
#          kaniko(离线 KMM 不支持集群内构建)不纳入; 驱动仓库占位 `myUserName/driverImage` 丢弃。
#   · 完整性绊线: 核心组件(operator/utils/device-plugin/labeller/metrics-exporter/busybox)
#     提取缺失时**硬报错**(chart 升级后形态漂移会被立刻发现, 而非静默少推镜像)。
#     启用 KMM/NFD 时, 对应组件镜像缺失同样硬报错(由 --set 参数判定是否启用)。
# 依赖: helm + python3(标准库)。
# ============================================================
set -euo pipefail

CHART="${1:?用法: amd-chart-images.sh <chart.tgz|chart目录> [--set k=v ...]}"
shift || true

command -v helm >/dev/null 2>&1 || { echo "【错误】未找到 helm" >&2; exit 1; }

# 从调用方 --set 参数判定组件开关; 支持 "--set k=v" 与 "--set=k=v" 两种写法。
_require_kmm=0
_require_nfd=1
for _a in "$@"; do
    # 兼容 "--set k=v"(拆成两个参数)与 "--set=k=v"(单参数)两种写法
    case "${_a#--set=}" in
        kmm.enabled=true|kmm.enabled=1|kmm.enabled=yes) _require_kmm=1 ;;
        node-feature-discovery.enabled=false|node-feature-discovery.enabled=0) _require_nfd=0 ;;
    esac
done
unset _a

_workdir="$(mktemp -d -t amd-chart-images.XXXXXX)"
trap 'rm -rf "${_workdir}"' EXIT

cat > "${_workdir}/extract.py" <<'PY'
import re
import sys

require_kmm = sys.argv[1] == "1"
require_nfd = sys.argv[2] == "1"

KNOWN = ("docker.io", "quay.io", "ghcr.io", "registry.k8s.io", "gcr.io", "nvcr.io")

IMG = re.compile(r'^\s*(?:-\s*)?image:\s*"?([^"\s]+)"?\s*$')
IMG_KEY = re.compile(r'^\s*[A-Za-z_][\w.-]*Image:\s*"?([^"\s]+)"?\s*$')
RELATED = re.compile(r'-\s*name:\s*RELATED_IMAGE_\w+\s*\n\s*value:\s*"?([^"\s]+)"?', re.M)

# 明确不支持的组件/构建镜像(离线边界): 即使出现在 CR 默认值或 RELATED_IMAGE 中也不纳入。
DROP_BASENAMES = {
    "test-runner",
    "device-config-manager",
    "k8s-gpu-dra-driver",
    "kube-rbac-proxy",
    "driverImage",
}
DROP_REPOS = {"gcr.io/kaniko-project/executor"}


def normalize(value: str) -> str:
    value = value.strip().strip('"').strip("'")
    if not value:
        return ""
    for host in KNOWN:
        if value.startswith(host + "/"):
            return value
    if "/" not in value:
        return "docker.io/library/" + value
    return "docker.io/" + value


def repo_and_tag(ref: str):
    # tag = 最后一段里冒号后的内容; 无冒号 = 无 tag(仓库占位, 丢弃)
    last = ref.rsplit("/", 1)[-1]
    if ":" not in last:
        return None, None
    repo, tag = ref.rsplit(":", 1)
    if not tag or "/" in tag:
        return None, None
    return repo, tag


def keep(ref: str) -> bool:
    repo, _tag = repo_and_tag(ref)
    if repo is None:
        return False
    if repo in DROP_REPOS:
        return False
    if repo.rsplit("/", 1)[-1] in DROP_BASENAMES:
        return False
    return True


def main() -> int:
    text = sys.stdin.read()
    raw = []
    for line in text.splitlines():
        m = IMG.match(line) or IMG_KEY.match(line)
        if m:
            raw.append(m.group(1))
    raw.extend(RELATED.findall(text))

    refs = set()
    for item in raw:
        ref = normalize(item)
        if ref and keep(ref):
            refs.add(ref)
    refs = sorted(refs)

    missing = []

    def need(substr: str, label: str):
        if not any(substr in r for r in refs):
            missing.append(label)

    need("docker.io/rocm/gpu-operator:", "docker.io/rocm/gpu-operator")
    need("docker.io/rocm/gpu-operator-utils:", "docker.io/rocm/gpu-operator-utils")
    need("docker.io/rocm/device-metrics-exporter:", "docker.io/rocm/device-metrics-exporter")
    need("docker.io/library/busybox:", "docker.io/library/busybox")
    if not any("docker.io/rocm/k8s-device-plugin:" in r and ":labeller-" not in r for r in refs):
        missing.append("docker.io/rocm/k8s-device-plugin")
    if not any("docker.io/rocm/k8s-device-plugin:labeller-" in r for r in refs):
        missing.append("docker.io/rocm/k8s-device-plugin:labeller")
    if require_nfd and not any("registry.k8s.io/nfd/node-feature-discovery:" in r for r in refs):
        missing.append("registry.k8s.io/nfd/node-feature-discovery")
    if require_kmm:
        for name in (
            "kernel-module-management-operator",
            "kernel-module-management-webhook-server",
            "kernel-module-management-worker",
            "kernel-module-management-signimage",
        ):
            need("docker.io/rocm/%s:" % name, "docker.io/rocm/%s" % name)

    if missing:
        print("【错误】镜像提取不完整, 缺: " + " ".join(missing), file=sys.stderr)
        print("        → AMD chart 升级后形态可能已变; 请核对本工具的提取逻辑(见文件头口径注释)", file=sys.stderr)
        print("        已提取:", file=sys.stderr)
        for r in refs:
            print("          " + r, file=sys.stderr)
        return 1

    for r in refs:
        print(r)
    return 0


sys.exit(main())
PY

if ! helm template amd-gpu-operator "${CHART}" -n amd-operator "$@" \
        | python3 "${_workdir}/extract.py" "${_require_kmm}" "${_require_nfd}"; then
    echo "【错误】chart 渲染或镜像提取失败: ${CHART}" >&2
    exit 1
fi
