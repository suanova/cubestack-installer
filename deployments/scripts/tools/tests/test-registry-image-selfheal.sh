#!/bin/bash
# ============================================================
# test-registry-image-selfheal.sh — ensure-registry-images.sh 回归(2026-12-23 容器 c)
# 背景: registry PVC 迁移/数据丢失后, REPEAT:0 模块推过的镜像不会重推; 新节点 join 后
#   kubelet 拉内置 registry 报 not found → ImagePullBackOff。测试锁定 scale 自带的自愈能力:
#   ① 从 workload 提取指向内置 registry 的镜像(忽略外部仓库; 跳过 OS 不匹配的 workload)
#   ② 缺失判定: tags/list + manifests/<digest>
#   ③ 离线 tar 匹配: metax 去架构后缀 / mirrors/<上游> / 去注册域前缀 / AMD 文件名约定 /
#      digest 引用 / 版本不一致的 tar 绝不冒充
#   ④ 补推(skopeo copy)与 dry-run、registry 不可达跳过、推送失败退出码
#   ⑤ k8s_scale 在 kubespray scale 之前调用该工具
# 用法: bash deployments/scripts/tools/tests/test-registry-image-selfheal.sh
# ============================================================
set -uo pipefail
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../../.." && pwd)"
TOOL="${REPO_ROOT}/deployments/scripts/tools/k8s/ensure-registry-images.sh"
SCALE="${REPO_ROOT}/deployments/scripts/modules/02_k8s/07_k8s_scale.sh"
TMP="$(mktemp -d)"; trap 'rm -rf "${TMP}"' EXIT
SKOPEO_LOG="${TMP}/skopeo.log"; export SKOPEO_LOG

fail=0
chk() { if [ "$2" = "$3" ]; then echo "  ok  $1"; else echo "  FAIL $1: 期望[$2] 实际[$3]"; fail=1; fi; }
chk_contains() { if grep -qF -- "$2" "$3" 2>/dev/null; then echo "  ok  $1"; else echo "  FAIL $1: [$3] 未包含 [$2]"; fail=1; fi; }
chk_not_contains() { if grep -qF -- "$2" "$3" 2>/dev/null; then echo "  FAIL $1: [$3] 不应包含 [$2]"; fail=1; else echo "  ok  $1"; fi; }

OFFROOT="${TMP}/offline"
mkdir -p "${OFFROOT}/metax-gpu" "${OFFROOT}/nvidia-gpu-operator" "${OFFROOT}/multus" \
         "${OFFROOT}/amd-gpu-operator" "${OFFROOT}/cubestack-operator" "${OFFROOT}/t-head-ppu" \
         "${TMP}/bin"

# 造小 docker-archive tar(只需 manifest.json; 工具按 RepoTag/文件名匹配, 不推真实层)
python3 - "${OFFROOT}" <<'PY'
import json, os, sys, tarfile
root = sys.argv[1]

def mk(rel, repo_tags):
    p = os.path.join(root, rel)
    with tarfile.open(p, "w") as t:
        data = json.dumps([{"Config": "c.json", "RepoTags": repo_tags, "Layers": ["l.tar"]}]).encode()
        ti = tarfile.TarInfo("manifest.json"); ti.size = len(data)
        import io
        t.addfile(ti, io.BytesIO(data))

mk("metax-gpu/harbor.isuanova.com_metax_gpu-label_0.15.3-amd64.tar",
   ["harbor.isuanova.com/mirrors/cr.metax-tech.com/cloud/gpu-label:0.15.3-amd64"])
mk("metax-gpu/harbor.isuanova.com_metax_gpu-device_0.15.3-amd64.tar",
   ["harbor.isuanova.com/mirrors/cr.metax-tech.com/cloud/gpu-device:0.15.3-amd64"])
mk("metax-gpu/harbor.isuanova.com_metax_operator-controller_0.15.3-amd64.tar",
   ["harbor.isuanova.com/mirrors/cr.metax-tech.com/cloud/operator-controller:0.15.3-amd64"])
mk("nvidia-gpu-operator/nvcr.io_nvidia_gpu-operator_v26.7.2.tar",
   ["harbor.isuanova.com/mirrors/nvcr.io/nvidia/gpu-operator:v26.7.2"])
mk("multus/ghcr.io_k8snetworkplumbingwg_multus-cni_v4.2.2-thick.tar",
   ["harbor.isuanova.com/mirrors/ghcr.io/k8snetworkplumbingwg/multus-cni:v4.2.2-thick"])
# AMD 离线 tar: RepoTags 为空, 只能按文件名 <域>_<路径>_<tag>.tar 匹配
mk("amd-gpu-operator/docker.io_rocm_gpu-operator_v1.5.1.tar", [])
# 版本不一致: 离线树是 sha-0c458e0, workload 要 sha-d7dab66 → 绝不能冒充推送
mk("cubestack-operator/cubestack-operator.tar",
   ["harbor.isuanova.com/suanova-private/cubestack-operator:sha-0c458e0"])
# digest 引用来源(t-head exporter)
mk("t-head-ppu/registry-cn-wulanchabu.ack.aliyuncs.com_acs_gpu-prometheus-exporter-ppu_ppu-v4.5.3-1.12.16-4.8.2.1-2-0a7d2d1c-aliyun.tar",
   ["harbor.isuanova.com/mirrors/registry-cn-wulanchabu.ack.aliyuncs.com/acs/gpu-prometheus-exporter-ppu:ppu-v4.5.3-1.12.16-4.8.2.1-2-0a7d2d1c-aliyun"])
PY

cat > "${TMP}/nodes.json" <<'JSON'
{"items":[{"metadata":{"name":"n1","labels":{"kubernetes.io/os":"linux","kubernetes.io/arch":"amd64"}}}]}
JSON

cat > "${TMP}/workloads.json" <<'JSON'
{"items":[
 {"kind":"DaemonSet","metadata":{"namespace":"metax-operator","name":"metax-gpu-label"},
  "spec":{"template":{"spec":{"containers":[{"image":"registry.cubestack.io:5000/metax/gpu-label:0.15.3"}]}}}},
 {"kind":"DaemonSet","metadata":{"namespace":"metax-operator","name":"metax-gpu-device"},
  "spec":{"template":{"spec":{"nodeSelector":{"metax-tech.com/gpu.installed":"true"},
   "containers":[{"image":"registry.cubestack.io:5000/metax/gpu-device:0.15.3"}]}}}},
 {"kind":"Deployment","metadata":{"namespace":"gpu-operator","name":"gpu-operator"},
  "spec":{"template":{"spec":{"containers":[{"image":"registry.cubestack.io:5000/mirrors/nvcr.io/nvidia/gpu-operator:v26.7.2"}]}}}},
 {"kind":"DaemonSet","metadata":{"namespace":"kube-system","name":"kube-multus-ds"},
  "spec":{"template":{"spec":{"initContainers":[{"image":"registry.cubestack.io:5000/k8snetworkplumbingwg/multus-cni:v4.2.2-thick"}]}}}},
 {"kind":"Deployment","metadata":{"namespace":"amd-operator","name":"amd-gpu-operator"},
  "spec":{"template":{"spec":{"containers":[{"image":"registry.cubestack.io:5000/mirrors/docker.io/rocm/gpu-operator:v1.5.1"}]}}}},
 {"kind":"DaemonSet","metadata":{"namespace":"monitoring","name":"windows-exporter"},
  "spec":{"template":{"spec":{"nodeSelector":{"kubernetes.io/os":"windows"},
   "containers":[{"image":"registry.cubestack.io:5000/mirrors/ghcr.io/prometheus-community/windows-exporter:0.31.9"}]}}}},
 {"kind":"Deployment","metadata":{"namespace":"cuberouter","name":"cuberouter"},
  "spec":{"template":{"spec":{"containers":[{"image":"registry.cubestack.io:5000/suanova-private/cubestack-operator:sha-d7dab66"}]}}}},
 {"kind":"Deployment","metadata":{"namespace":"monitoring","name":"existing"},
  "spec":{"template":{"spec":{"containers":[{"image":"registry.cubestack.io:5000/mirrors/docker.io/library/busybox:1.38.0"}]}}}},
 {"kind":"Deployment","metadata":{"namespace":"monitoring","name":"existing2"},
  "spec":{"template":{"spec":{"containers":[{"image":"registry.cubestack.io:5000/metax/operator-controller:0.15.3"}]}}}},
 {"kind":"DaemonSet","metadata":{"namespace":"thead-ppu","name":"ppu-exporter"},
  "spec":{"template":{"spec":{"containers":[{"image":"registry.cubestack.io:5000/acs/gpu-prometheus-exporter-ppu@sha256:b04e2535e5f334bc8a262f8a9223d5cf82b340c6d7d36bbbd89091542938c191"}]}}}},
 {"kind":"Deployment","metadata":{"namespace":"other","name":"external"},
  "spec":{"template":{"spec":{"containers":[{"image":"harbor.isuanova.com/suanova/foo:1.0"}]}}}}
]}
JSON

# ---- stub curl: 模拟 registry /v2 API ----
# 已存在: mirrors/docker.io/library/busybox:1.38.0
# 缺失: 其余(含所有 metax/gpu-operator 等, 与容器 c 事故现场一致)
# digest: 仅当 skopeo 已推 gpu-prometheus-exporter-ppu 后才返回 200(验证补推后 digest 校验)
cat > "${TMP}/bin/curl" <<'STUB'
#!/bin/bash
want_code=0
for a in "$@"; do [ "$a" = "-w" ] && want_code=1; done
url="${@: -1}"
if [ "${STUB_REGISTRY_DOWN:-0}" = "1" ]; then exit 7; fi
case "${url}" in
  */v2/) exit 0 ;;
  */tags/list)
    repo="${url#*/v2/}"; repo="${repo%/tags/list}"
    if [ "${repo}" = "mirrors/docker.io/library/busybox" ]; then
      printf '{"name":"%s","tags":["1.38.0"]}' "${repo}"; exit 0
    fi
    exit 22 ;;
  */manifests/*)
    digest="${url##*/manifests/}"
    if [ "${digest}" = "sha256:b04e2535e5f334bc8a262f8a9223d5cf82b340c6d7d36bbbd89091542938c191" ] \
       && grep -q "gpu-prometheus-exporter-ppu:ppu-v4.5.3" "${SKOPEO_LOG:-/dev/null}" 2>/dev/null; then
      [ "${want_code}" = "1" ] && printf '200' || printf '{}'
      exit 0
    fi
    [ "${want_code}" = "1" ] && printf '404' || printf '{"errors":[]}'
    exit 0 ;;
esac
exit 0
STUB
chmod +x "${TMP}/bin/curl"

# ---- stub skopeo: 记录推送参数 ----
cat > "${TMP}/bin/skopeo" <<'STUB'
#!/bin/bash
if [ "${STUB_SKOPEO_FAIL:-0}" = "1" ]; then exit 1; fi
echo "$*" >> "${SKOPEO_LOG}"
STUB
chmod +x "${TMP}/bin/skopeo"

: > "${TMP}/cluster.conf"

run_tool() {
    env -i PATH="${TMP}/bin:/usr/local/bin:/usr/bin:/bin" \
        HOME="${HOME}" \
        CLUSTER_CONF="${TMP}/cluster.conf" \
        OFFLINE_FILES_ROOT="${OFFROOT}" \
        REGISTRY_DOMAIN="registry.cubestack.io" \
        REGISTRY_PORT="5000" \
        REGISTRY_IP="127.0.0.1" \
        REGISTRY_DIRECT="127.0.0.1:5999" \
        REGISTRY_SERVICE_TYPE="nodeport" \
        SKOPEO_LOG="${SKOPEO_LOG:-${TMP}/skopeo.log}" \
        ${STUB_ENV:-} \
        bash "${TOOL}" "$@"
}

echo "== ① dry-run: 列出缺失与可补推来源, 不实际推送 =="
: > "${SKOPEO_LOG}"
run_tool --dry-run --workloads-json "${TMP}/workloads.json" --nodes-json "${TMP}/nodes.json" > "${TMP}/dry.out" 2>&1; RC_DRY=$?
chk "dry-run 退出码 0" "0" "${RC_DRY}"
chk "dry-run 不调用 skopeo" "0" "$(wc -l < "${SKOPEO_LOG}" | tr -d ' ')"
chk_contains "dry-run 列出 metax/gpu-label 补推" "将补推 metax/gpu-label:0.15.3" "${TMP}/dry.out"
chk_contains "dry-run 列出 metax/gpu-device(nodeSelector 不跳过)" "将补推 metax/gpu-device:0.15.3" "${TMP}/dry.out"
chk_contains "dry-run 列出 metax/operator-controller 补推" "将补推 metax/operator-controller:0.15.3" "${TMP}/dry.out"
chk_contains "dry-run 列出 nvidia mirrors 补推" "将补推 mirrors/nvcr.io/nvidia/gpu-operator:v26.7.2" "${TMP}/dry.out"
chk_contains "dry-run 列出 multus 补推" "将补推 k8snetworkplumbingwg/multus-cni:v4.2.2-thick" "${TMP}/dry.out"
chk_contains "dry-run 列出 AMD 文件名匹配补推" "将补推 mirrors/docker.io/rocm/gpu-operator:v1.5.1" "${TMP}/dry.out"
chk_contains "dry-run 列出 digest 引用补推(t-head exporter)" "将补推 acs/gpu-prometheus-exporter-ppu:ppu-v4.5.3" "${TMP}/dry.out"
chk_not_contains "windows-exporter(OS 不匹配)被跳过" "windows-exporter" "${TMP}/dry.out"
chk_not_contains "已存在镜像(busybox)不补推" "busybox:1.38.0" "${TMP}/dry.out"
chk_not_contains "外部仓库镜像(harbor)不处理" "harbor.isuanova.com/suanova/foo" "${TMP}/dry.out"
chk_contains "版本不一致的 tar 不冒充(告警无匹配)" "缺失且无匹配离线 tar: suanova-private/cubestack-operator:sha-d7dab66" "${TMP}/dry.out"
chk_not_contains "版本不一致的 cubestack-operator 不在补推计划" "将补推 suanova-private/cubestack-operator" "${TMP}/dry.out"
chk_contains "dry-run 汇总缺失数(8)" "缺失 8 个" "${TMP}/dry.out"

echo "== ② 实跑: 按匹配结果 skopeo 补推 =="
: > "${SKOPEO_LOG}"
run_tool --workloads-json "${TMP}/workloads.json" --nodes-json "${TMP}/nodes.json" > "${TMP}/run.out" 2>&1; RC_RUN=$?
chk "实跑退出码 0(无推送失败)" "0" "${RC_RUN}"
chk_exact_push() { if grep -qE -- "$2( |$)" "${SKOPEO_LOG}" 2>/dev/null; then echo "  ok  $1"; else echo "  FAIL $1: skopeo 日志无精确目标 [$2]"; fail=1; fi; }
chk_exact_push "推送 metax/gpu-label:0.15.3(去架构后缀)" "docker://127\.0\.0\.1:5999/metax/gpu-label:0\.15\.3"
chk_exact_push "推送 metax/gpu-device:0.15.3(去架构后缀)" "docker://127\.0\.0\.1:5999/metax/gpu-device:0\.15\.3"
chk_exact_push "推送 metax/operator-controller:0.15.3(去架构后缀)" "docker://127\.0\.0\.1:5999/metax/operator-controller:0\.15\.3"
chk_not_contains "不推送带 -amd64 后缀的 metax 目标 tag" "metax/gpu-label:0.15.3-amd64" "${SKOPEO_LOG}"
chk_contains "推送 nvidia mirrors" "docker://127.0.0.1:5999/mirrors/nvcr.io/nvidia/gpu-operator:v26.7.2" "${SKOPEO_LOG}"
chk_contains "推送 multus" "docker://127.0.0.1:5999/k8snetworkplumbingwg/multus-cni:v4.2.2-thick" "${SKOPEO_LOG}"
chk_contains "推送 AMD(mirrors/上游)" "docker://127.0.0.1:5999/mirrors/docker.io/rocm/gpu-operator:v1.5.1" "${SKOPEO_LOG}"
chk_contains "推送 t-head exporter tag(用于解析 digest)" "docker://127.0.0.1:5999/acs/gpu-prometheus-exporter-ppu:ppu-v4.5.3" "${SKOPEO_LOG}"
chk_not_contains "未推送版本不一致的 cubestack-operator" "suanova-private/cubestack-operator" "${SKOPEO_LOG}"
chk_not_contains "未推送 windows-exporter" "windows-exporter" "${SKOPEO_LOG}"
chk_not_contains "未推送已存在的 busybox" "busybox" "${SKOPEO_LOG}"
chk_contains "汇总: 补推 7 个" "补推 7 个" "${TMP}/run.out"
chk_contains "汇总: 无离线 tar 1 个" "无离线 tar 1 个" "${TMP}/run.out"
chk_contains "digest 引用补推后校验通过" "已补推 acs/gpu-prometheus-exporter-ppu" "${TMP}/run.out"

echo "== ③ registry 不可达: 告警跳过(不阻断) =="
: > "${SKOPEO_LOG}"
STUB_ENV="STUB_REGISTRY_DOWN=1" run_tool --workloads-json "${TMP}/workloads.json" --nodes-json "${TMP}/nodes.json" > "${TMP}/down.out" 2>&1; RC_DOWN=$?
chk "不可达退出码 0" "0" "${RC_DOWN}"
chk_contains "告警跳过" "不可达, 跳过镜像自检" "${TMP}/down.out"
chk "不可达不推镜像" "0" "$(wc -l < "${SKOPEO_LOG}" | tr -d ' ')"

echo "== ④ 推送失败: 返回 1 且汇总失败数 =="
STUB_ENV="STUB_SKOPEO_FAIL=1" run_tool --workloads-json "${TMP}/workloads.json" --nodes-json "${TMP}/nodes.json" > "${TMP}/fail.out" 2>&1; RC_FAIL=$?
chk "推送失败退出码 1" "1" "${RC_FAIL}"
chk_contains "汇总含失败数(7)" "失败 7 个" "${TMP}/fail.out"

echo "== ⑤ k8s_scale 在 kubespray 扩容前调用自愈工具 =="
_ensure_line="$(grep -n 'ensure-registry-images\.sh' "${SCALE}" | head -1 | cut -d: -f1)"
_scale_line="$(grep -n 'OFFLINE_SCRIPT}" scale' "${SCALE}" | head -1 | cut -d: -f1)"
chk "调用在 scale 之前" "1" \
    "$([ -n "${_ensure_line}" ] && [ -n "${_scale_line}" ] && [ "${_ensure_line}" -lt "${_scale_line}" ] && echo 1 || echo 0)"
chk_contains "调用失败不阻断扩容(|| warn)" "|| warn" "${SCALE}"

[ "${fail}" = "0" ] && echo "✅ test-registry-image-selfheal: 全部通过" || { echo "❌ 有失败项"; exit 1; }
