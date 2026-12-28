#!/bin/bash
# test-sriov-passthrough-config.sh — SR-IOV 可选直通开关/静态资产/默认 no-op 回归(纯离线)
set -uo pipefail
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../../.." && pwd)"
DEPLOY="${REPO_ROOT}/deployments/scripts/deploy-cluster.sh"
MOD="${REPO_ROOT}/deployments/scripts/modules/03_addon/55_sriov_passthrough.sh"
VMOD="${REPO_ROOT}/deployments/scripts/modules/03_addon/56_verify_sriov_passthrough.sh"
METAX="${REPO_ROOT}/deployments/scripts/modules/03_addon/06_metax_gpu.sh"
CHART_DIR="${REPO_ROOT}/deployments/cubestack-addon/sriov"
CHART_TGZ="${CHART_DIR}/sriov-network-operator-chart-1.7.0.tgz"
BASE="${REPO_ROOT}/versions/base.yaml"
GROUPFILE="${REPO_ROOT}/versions/groups.yaml"
DEFAULTS="${REPO_ROOT}/deployments/config/cluster.defaults.conf"
EXAMPLE="${REPO_ROOT}/deployments/config/cluster.conf.example"
TMP="$(mktemp -d)"; trap 'rm -rf "${TMP}"' EXIT
CHART="${TMP}/sriov-network-operator-chart"
[ -f "${CHART_TGZ}" ] && tar -xzf "${CHART_TGZ}" -C "${TMP}" 2>/dev/null || true
fail=0
chk() { if [ "$2" = "$3" ]; then echo "  ok  $1"; else echo "  FAIL $1: 期望[$3] 实际[$2]"; fail=1; fi; }
chk_contains() { if [[ "$3" == *"$2"* ]]; then echo "  ok  $1"; else echo "  FAIL $1: 未包含 [$2]"; fail=1; fi; }
chk_absent() { if [[ "$3" != *"$2"* ]]; then echo "  ok  $1"; else echo "  FAIL $1: 不应包含 [$2]"; fail=1; fi; }
plan_has() { printf '%s\n' "$2" | sed -n 's/^.*本次执行模块: //p' | tr ' ' '\n' | grep -qx "$1"; }

mk_conf() {  # <path> [extra]
    local f="$1"; shift
    cat > "${f}" <<'EOF'
NODES=("master,m1,192.0.2.1,root,-" "worker,w1,192.0.2.2,root,-")
SSH_DEFAULT_PASSWORD="dummy"
CEPH_MODE=none
VM_SUPPORT_ENABLED=true
VM_HOSTS="w1"
METAX_GPU_ENABLED=true
NVIDIA_GPU_OPERATOR_ENABLED=false
T_HEAD_PPU_ENABLED=false
MULTUS_ENABLED=true
NETSHOOT_ENABLED=false
EOF
    [ "$#" -gt 0 ] && printf '%s\n' "$@" >> "${f}"
    return 0
}
plan() { local c="$1"; shift; CLUSTER_CONF="${c}" LOG_VERBOSE=0 bash "${DEPLOY}" "$@" 2>&1; }

echo "== ① 默认 no-op(开关关闭) =="
CONF_OFF="${TMP}/off.conf"; mk_conf "${CONF_OFF}"
out="$(plan "${CONF_OFF}" --list)"
for m in sriov_passthrough verify_sriov_passthrough; do
    if plan_has "$m" "$out"; then echo "  FAIL 默认计划不应含 $m"; fail=1; else echo "  ok  默认计划不含 $m"; fi
done
chk_contains "默认不进入执行计划" "SRIOV_PASSTHROUGH_ENABLED" "$(plan "${CONF_OFF}" --list-steps --verbose)"

echo "== ② 打开开关后的调度 =="
CONF_ON="${TMP}/on.conf"; mk_conf "${CONF_ON}" "SRIOV_PASSTHROUGH_ENABLED=true" "SRIOV_PF_NAMES=\"eth0\""
out="$(plan "${CONF_ON}" --list)"
if plan_has sriov_passthrough "$out"; then echo "  ok  计划含 sriov_passthrough"; else echo "  FAIL 计划缺 sriov_passthrough"; fail=1; fi
_plan_seq="$(printf '%s\n' "${out}" | sed -n 's/^.*本次执行模块: //p' | tr ' ' '\n')"
_pm_line="$(printf '%s\n' "${_plan_seq}" | grep -nx 'platform_modules' | head -1 | cut -d: -f1)"
_sv_line="$(printf '%s\n' "${_plan_seq}" | grep -nx 'sriov_passthrough' | head -1 | cut -d: -f1)"
chk "sriov 排在 platform_modules 之后" "yes" \
    "$([ -n "${_pm_line}" ] && [ -n "${_sv_line}" ] && [ "${_pm_line}" -lt "${_sv_line}" ] && echo yes || echo no)"
chk_contains "verbose 显示开关" "SRIOV_PASSTHROUGH_ENABLED=true" "$(plan "${CONF_ON}" --list-steps --verbose)"

echo "== ③ 模块元数据 / 开关门禁 / 卸载分支顺序 =="
for k in "MODULE: sriov_passthrough" "PHASE: addon" "DEFAULT: 0" "REPEAT: 1" \
         "TOGGLE: SRIOV_PASSTHROUGH_ENABLED" "UNINSTALL: 1" \
         "REQUIRES: metax_gpu vm_support k8s_deploy k8s_registry"; do
    chk_contains "模块头 ${k}" "${k}" "$(cat "${MOD}" 2>/dev/null)"
done
chk_contains "KubeVirt 缺失给出可重试指引" "重跑 --steps sriov_passthrough 即可补齐" "$(cat "${MOD}")"
chk_contains "重试指引不依赖 --fresh" "重试无需 --fresh" "$(cat "${MOD}")"
chk_contains "文档重试指引与模块一致" '重跑** `--steps sriov_passthrough`' "$(cat "${REPO_ROOT}/docs/sriov-metax-passthrough.md")"
chk_contains "文档单组件卸载走模块卸载分支" "CUBESTACK_MODULE_ACTION=uninstall bash deployments/scripts/modules/03_addon/55_sriov_passthrough.sh" "$(cat "${REPO_ROOT}/docs/sriov-metax-passthrough.md")"
chk_contains "文档说明关开关/--steps 不会卸载" "都不会清理" "$(cat "${REPO_ROOT}/docs/sriov-metax-passthrough.md")"
chk_contains "文档指向 cluster-teardown 正确路径" "deployments/scripts/tools/k8s/cluster-teardown.sh --uninstall" "$(cat "${REPO_ROOT}/docs/sriov-metax-passthrough.md")"
chk_contains "verify 模块头" "MODULE: verify_sriov_passthrough" "$(cat "${VMOD}" 2>/dev/null)"
chk_contains "verify 以总开关为门禁" 'SRIOV_PASSTHROUGH_ENABLED:-false}" in' "$(cat "${VMOD}" 2>/dev/null)"
uninstall_line="$(grep -n 'CUBESTACK_MODULE_ACTION.*uninstall' "${MOD}" | head -1 | cut -d: -f1)"
toggle_line="$(grep -n 'SRIOV_PASSTHROUGH_ENABLED:-false}' "${MOD}" | head -1 | cut -d: -f1)"
chk "卸载分支位于开关判断之前" "$([ "${uninstall_line:-0}" -lt "${toggle_line:-999999}" ] && echo yes || echo no)" "yes"

echo "== ④ 关键实现契约 =="
chk_contains "operator 用 vendored chart" "sriov-network-operator-chart" "$(cat "${MOD}")"
chk_contains "helm 由本地 chart tgz 安装" 'helm upgrade --install "${REL}" "${CHART_TGZ}"' "$(cat "${MOD}")"
chk_contains "helm 用临时 values.yaml" '-f "${VALUES_FILE}"' "$(cat "${MOD}")"
chk_contains "临时解压 chart" 'tar -xzf "${CHART_TGZ}" -C "${_WORK}"' "$(cat "${MOD}")"
chk_contains "CRD 预应用(SSA)" 'apply --server-side --force-conflicts -f -' "$(cat "${MOD}")"
chk_contains "resourcePrefix 下发" 'resourcePrefix: "${RES_PREFIX}"' "$(cat "${MOD}")"
chk_contains "SriovOperatorConfig 部署" '  deploy: true' "$(cat "${MOD}")"
chk_contains "config-daemon 节点选择器" 'configDaemonNodeSelector:' "$(cat "${MOD}")"
chk_contains "config-daemon 选全 Linux 节点" 'kubernetes.io/os: "linux"' "$(cat "${MOD}")"
chk_contains "policy deviceType vfio-pci" '"deviceType": devtype' "$(cat "${MOD}")"
chk_contains "policy isRdma" '"isRdma": isrdma == "true"' "$(cat "${MOD}")"
chk_contains "policy pfNames/rootDevices" 'pfNames' "$(cat "${MOD}")"
chk_contains "policy nicSelector 嵌套" 'spec["nicSelector"] = nic' "$(cat "${MOD}")"
chk_absent "policy spec 不含 resourcePrefix" '"resourcePrefix": prefix' "$(cat "${MOD}")"
chk_contains "verify 读 nicSelector" 's.get("nicSelector")' "$(cat "${VMOD}")"
chk_contains "等 NodeState Succeeded" 'sriovnetworknodestate' "$(cat "${MOD}")"
chk_contains "MetaX virtDriver" '"virtDriver": driver' "$(cat "${MOD}")"
chk_contains "MetaX vfio cmInit" '"vfio": {"vfio": text}' "$(cat "${MOD}")"
chk_contains "KubeVirt permittedHostDevices" 'permittedHostDevices' "$(cat "${MOD}")"
chk_contains "selector 自动采集失败 fail-fast" '_selector_detect_err()' "$(cat "${MOD}")"
chk_contains "selector 采集保留 lspci 失败状态" 'out=\$(sudo lspci -Dn 2>/dev/null) || exit 1' "$(cat "${MOD}")"
chk_absent "selector 采集不静默跳过失败" '|| continue' "$(sed -n '/_selectors_csv=/,/paste -sd, -/p' "${MOD}")"
chk_contains "externalResourceProvider" 'externalResourceProvider' "$(cat "${MOD}")"
chk_contains "MetaX patch 走 stdin" '--patch-file=/dev/stdin' "$(cat "${MOD}")"
chk_absent "MetaX patch 不内联含空格 JSON" '-p "${_vfio_patch}"' "$(cat "${MOD}")"
chk_absent "KubeVirt patch 不内联含空格 JSON" '-p "${_kv_patch}"' "$(cat "${MOD}")"
chk_contains "MetaX 模块清空默认 vfio 样例" 'vfioConfig: []' "$(cat "${METAX}")"
chk_contains "MetaX sriov values 用临时文件" 'mktemp "${TMPDIR:-/tmp}/metax-sriov-values.XXXXXX"' "$(cat "${METAX}")"
chk_absent "MetaX sriov values 不写离线树" '_METAX_SRIOV_VALUES="${WORK_DIR}' "$(cat "${METAX}")"
chk_contains "MetaX sriov values 用后清理" 'rm -f "${_METAX_SRIOV_VALUES}"' "$(cat "${METAX}")"
chk_contains "MetaX 模块按开关写 virtDriver" 'vendor.virtDriver=${_METAX_VIRT_DRIVER}' "$(cat "${METAX}")"

echo "== ④b master placement(非 DaemonSet operator Pod 默认钉 master) =="
chk_contains "defaults 默认开启 master placement" 'SRIOV_MASTER_PLACEMENT="${SRIOV_MASTER_PLACEMENT:-true}"' "$(cat "${DEFAULTS}")"
chk_contains "模块读取 SRIOV_MASTER_PLACEMENT" 'MASTER_PLACEMENT="${SRIOV_MASTER_PLACEMENT:-true}"' "$(cat "${MOD}")"
chk_contains "模块校验 placement 值(bool_normalize)" 'bool_normalize "${MASTER_PLACEMENT}"' "$(cat "${MOD}")"
chk_contains "values 下发 control-plane nodeSelector" 'node-role.kubernetes.io/control-plane: ""' "$(cat "${MOD}")"
chk_contains "values 下发 required 亲和" 'requiredDuringSchedulingIgnoredDuringExecution:' "$(cat "${MOD}")"
chk_contains "values toleration 覆盖 unschedulable" 'node.kubernetes.io/unschedulable' "$(cat "${MOD}")"
chk_contains "verify 校验非 DaemonSet Pod 位置" '_sriov_non_ds_off_master' "$(cat "${VMOD}")"
chk_contains "verify 按开关校验" 'bool_normalize "${SRIOV_MASTER_PLACEMENT:-true}"' "$(cat "${VMOD}")"
chk_contains "verify 非法开关值中止" 'SRIOV_MASTER_PLACEMENT 值非法' "$(cat "${VMOD}")"
chk_contains "文档说明 master placement 与开关" 'SRIOV_MASTER_PLACEMENT=true' "$(cat "${REPO_ROOT}/docs/sriov-metax-passthrough.md")"
awk '/^_sriov_master_nodes\(\)/,/^}/' "${VMOD}" > "${TMP}/fn-sriov-masters.sh"
awk '/^_sriov_non_ds_off_master\(\)/,/^}/' "${VMOD}" > "${TMP}/fn-sriov-off.sh"
chk "verify 可提取 _sriov_master_nodes" "1" "$([ -s "${TMP}/fn-sriov-masters.sh" ] && echo 1 || echo 0)"
chk "verify 可提取 _sriov_non_ds_off_master" "1" "$([ -s "${TMP}/fn-sriov-off.sh" ] && echo 1 || echo 0)"
if [ -s "${TMP}/fn-sriov-masters.sh" ] && [ -s "${TMP}/fn-sriov-off.sh" ]; then
    # shellcheck disable=SC1090
    source "${TMP}/fn-sriov-masters.sh"
    # shellcheck disable=SC1090
    source "${TMP}/fn-sriov-off.sh"
    _NODES='{"items":[
      {"metadata":{"name":"m1","labels":{"node-role.kubernetes.io/control-plane":""}}},
      {"metadata":{"name":"m2","labels":{"node-role.kubernetes.io/master":""}}},
      {"metadata":{"name":"w1","labels":{"kubernetes.io/hostname":"w1"}}}
    ]}'
    chk "master 节点列表(control-plane/master, 排除 worker)" "m1 m2" \
        "$(printf '%s' "${_NODES}" | _sriov_master_nodes)"
    printf 'not-json' | _sriov_master_nodes >/dev/null 2>&1
    chk "非法节点 JSON → 非 0" "2" "$?"
    _PODS='{"items":[
      {"metadata":{"name":"op","ownerReferences":[{"kind":"ReplicaSet"}]},"spec":{"nodeName":"m1"},"status":{"phase":"Running"}},
      {"metadata":{"name":"drift","ownerReferences":[{"kind":"ReplicaSet"}]},"spec":{"nodeName":"w1"},"status":{"phase":"Running"}},
      {"metadata":{"name":"ds-w","ownerReferences":[{"kind":"DaemonSet"}]},"spec":{"nodeName":"w1"},"status":{"phase":"Running"}},
      {"metadata":{"name":"job-done","ownerReferences":[{"kind":"Job"}]},"spec":{"nodeName":"w1"},"status":{"phase":"Succeeded"}},
      {"metadata":{"name":"job-pending","ownerReferences":[{"kind":"Job"}]},"spec":{},"status":{"phase":"Pending"}},
      {"metadata":{"name":"terminating","ownerReferences":[{"kind":"ReplicaSet"}],"deletionTimestamp":"2026-01-01T00:00:00Z"},"spec":{"nodeName":"w1"},"status":{"phase":"Running"}}
    ]}'
    chk "仅标记非 DaemonSet 活跃 Pod 偏离 master" $'drift@w1\njob-pending@<unscheduled>' \
        "$(printf '%s' "${_PODS}" | _sriov_non_ds_off_master "m1 m2")"
    printf 'not-json' | _sriov_non_ds_off_master "m1" >/dev/null 2>&1
    chk "非法 Pod JSON → 非 0" "2" "$?"
fi
_VBLOCK="$(sed -n '/^VALUES_FILE=/,/^helm upgrade --install/{/^helm upgrade --install/d;p;}' "${MOD}")"
chk "模块 values 生成块可提取" "1" "$([ -n "${_VBLOCK}" ] && echo 1 || echo 0)"
_gen_values() {  # <outdir> <true|false>
    (
        set +u
        _WORK="$1"; mkdir -p "${_WORK}"
        _MASTER_PLACEMENT_MODE="$2"
        REL="sriov-network-operator"; RES_PREFIX="metax-tech.com"
        _DISABLE_DRAIN="false"; _CONFIG_MODE="daemon"
        IMAGE_BASE="registry.example/sriov"
        SRIOV_VERSION="v1.7.0"; SRIOV_CNI_VERSION="v2.10.0"
        SRIOV_IB_CNI_VERSION="v1.3.0"; SRIOV_OVS_CNI_VERSION="v0.40.0"
        SRIOV_RDMA_CNI_VERSION="v1.6.0"; SRIOV_DEVICE_PLUGIN_VERSION="v3.11.0"
        SRIOV_NRI_VERSION="v1.10.0"; SRIOV_METRICS_EXPORTER_VERSION="v1.2.0"
        SRIOV_KUBE_RBAC_PROXY_VERSION="v0.23.0"
        warn() { :; }
        eval "${_VBLOCK}"
    )
}
if command -v helm >/dev/null 2>&1 && python3 -c 'import yaml' >/dev/null 2>&1; then
    _gen_values "${TMP}/pv-true" true
    _gen_values "${TMP}/pv-false" false
    if helm template sriov-network-operator "${CHART_TGZ}" -n sriov-network-operator \
            -f "${TMP}/pv-true/values.yaml" > "${TMP}/render-true.yaml" 2>"${TMP}/helm.err" \
       && helm template sriov-network-operator "${CHART_TGZ}" -n sriov-network-operator \
            -f "${TMP}/pv-false/values.yaml" > "${TMP}/render-false.yaml" 2>>"${TMP}/helm.err"; then
        python3 - "${TMP}/render-true.yaml" "${TMP}/render-false.yaml" <<'PY' || fail=1
import sys
import yaml

CP = "node-role.kubernetes.io/control-plane"
UNC = "node.kubernetes.io/unschedulable"


def load(path):
    docs = [d for d in yaml.safe_load_all(open(path, encoding="utf-8")) if isinstance(d, dict)]
    deploy = next(d for d in docs if d.get("kind") == "Deployment"
                  and (d.get("metadata") or {}).get("name") == "sriov-network-operator")
    soc = next(d for d in docs if d.get("kind") == "SriovOperatorConfig")
    return deploy, soc


def podspec(d):
    return ((d.get("spec") or {}).get("template") or {}).get("spec") or {}


def has_required_master_affinity(d):
    na = (podspec(d).get("affinity") or {}).get("nodeAffinity") or {}
    req = na.get("requiredDuringSchedulingIgnoredDuringExecution") or {}
    for term in req.get("nodeSelectorTerms") or []:
        for expr in term.get("matchExpressions") or []:
            if expr.get("key") == CP and expr.get("operator") == "Exists":
                return True
    return False


def has_toleration(d, key):
    return any(t.get("key") == key and t.get("effect") == "NoSchedule"
               for t in podspec(d).get("tolerations") or [])


fail = False


def chk(cond, msg):
    global fail
    print(("  ok  " if cond else "  FAIL ") + msg)
    if not cond:
        fail = True


deploy_t, soc_t = load(sys.argv[1])
ps_t = podspec(deploy_t)
chk((ps_t.get("nodeSelector") or {}).get(CP) == "", "Deployment 带 control-plane nodeSelector")
chk(has_required_master_affinity(deploy_t), "Deployment 带 required master 亲和")
chk(has_toleration(deploy_t, CP) and has_toleration(deploy_t, UNC),
    "Deployment toleration 覆盖 control-plane/unschedulable")
chk((soc_t.get("spec") or {}).get("configDaemonNodeSelector") == {"kubernetes.io/os": "linux"},
    "DaemonSet configDaemonNodeSelector 保持 os=linux(不受 master placement 约束)")
deploy_f, soc_f = load(sys.argv[2])
chk(not ((podspec(deploy_f).get("nodeSelector") or {}).get(CP)),
    "SRIOV_MASTER_PLACEMENT=false 时不强制 master nodeSelector")
chk(not has_required_master_affinity(deploy_f),
    "SRIOV_MASTER_PLACEMENT=false 时不强制 required master 亲和")
sys.exit(1 if fail else 0)
PY
    else
        echo "  FAIL helm template 渲染失败: $(head -2 "${TMP}/helm.err" | tr '\n' ' ')"
        fail=1
    fi
else
    echo "  skip helm 渲染校验(helm / PyYAML 不可用)"
fi

echo "== ④c 卸载保护(归属校验 + 非本模块 SR-IOV 资源中止) =="
chk_contains "卸载前校验安装登记" 'component_is_recorded sriov_passthrough' "$(cat "${MOD}")"
chk_contains "卸载前扫描非本模块资源" '_sriov_foreign_resources' "$(cat "${MOD}")"
chk_contains "非本模块资源中止说明" '检测到非本模块管理的 SR-IOV 资源' "$(cat "${MOD}")"
chk_contains "文档说明卸载范围与保护要求" '卸载范围与保护要求' "$(cat "${REPO_ROOT}/docs/sriov-metax-passthrough.md")"
chk_contains "文档说明集群级 CRD 删除范围" '集群级删除，不止本模块创建的 policy' "$(cat "${REPO_ROOT}/docs/sriov-metax-passthrough.md")"
_rec_line="$(grep -nF 'component_is_recorded sriov_passthrough' "${MOD}" | head -1 | cut -d: -f1)"
_for_line="$(grep -nF '_foreign="$(_sriov_foreign_resources' "${MOD}" | head -1 | cut -d: -f1)"
_delpol_line="$(grep -nF 'delete "${_p}"' "${MOD}" | head -1 | cut -d: -f1)"
_crd_line="$(grep -nF 'delete_crd_with_finalizer_cleanup' "${MOD}" | head -1 | cut -d: -f1)"
chk "卸载检查顺序: 登记 → 扫描 → 删 policy → 删 CRD" "yes" \
    "$([ -n "${_rec_line}" ] && [ -n "${_for_line}" ] && [ -n "${_delpol_line}" ] && [ -n "${_crd_line}" ] \
        && [ "${_rec_line}" -lt "${_for_line}" ] && [ "${_for_line}" -lt "${_delpol_line}" ] && [ "${_delpol_line}" -lt "${_crd_line}" ] \
        && echo yes || echo no)"
awk '/^_sriov_foreign_resources\(\)/,/^}[[:space:]]*$/' "${MOD}" > "${TMP}/fn-sriov-foreign.sh"
chk "可提取 _sriov_foreign_resources" "1" "$([ -s "${TMP}/fn-sriov-foreign.sh" ] && echo 1 || echo 0)"
if [ -s "${TMP}/fn-sriov-foreign.sh" ]; then
    _foreign_case() {  # <mode> → stdout: rc + foreign lines
        (
            set +u
            K="kubectl"
            SH_MODE="$1"
            err() { printf 'ERR:%s\n' "$*" >&2; }
            SSH() {
                local cmd="$1"
                case "${SH_MODE}" in
                    missing) printf 'error: the server doesn'"'"'t have a resource type "sriovnetworknodepolicies"\n' >&2; return 1 ;;
                    fail_one)
                        case "${cmd}" in
                            *"get sriovnetwork "*) printf 'Unable to connect to the server: dial tcp\n' >&2; return 1 ;;
                        esac ;;
                esac
                case "${cmd}" in
                    *"get sriovnetworknodepolicy "*)
                        printf '%s' '{"items":[
                          {"metadata":{"name":"metax-vfio-passthrough-node1","namespace":"sriov-network-operator"}},
                          {"metadata":{"name":"other-policy","namespace":"sriov-network-operator"}},
                          {"metadata":{"name":"metax-vfio-passthrough-x","namespace":"other-ns"}}
                        ]}' ;;
                    *"get sriovnetwork "*)
                        printf '%s' '{"items":[{"metadata":{"name":"vm-net","namespace":"default"}}]}' ;;
                    *"get sriovoperatorconfig "*)
                        printf '%s' '{"items":[
                          {"metadata":{"name":"default","namespace":"sriov-network-operator"}},
                          {"metadata":{"name":"other","namespace":"sriov-network-operator"}}
                        ]}' ;;
                    *"get sriovnetworknodestate "*)
                        printf '%s' '{"items":[
                          {"metadata":{"name":"node1","namespace":"sriov-network-operator"}},
                          {"metadata":{"name":"foreign","namespace":"other-ns"}}
                        ]}' ;;
                    *) printf '%s' '{"items":[]}' ;;
                esac
            }
            source "${TMP}/fn-sriov-foreign.sh"
            _foreign_out="$(_sriov_foreign_resources "sriov-network-operator" "metax-vfio-passthrough")"
            _foreign_rc=$?
            printf 'rc=%s\n%s\n' "${_foreign_rc}" "${_foreign_out}"
        ) 2>/dev/null
    }
    _fout_raw="$(_foreign_case normal)"
    chk "正常扫描 rc=0" "${_fout_raw%%$'\n'*}" "rc=0"
    _fout="${_fout_raw#*$'\n'}"
    chk_contains "仅列出非本模块资源(policy 前缀/命名空间)" "SriovNetworkNodePolicy sriov-network-operator/other-policy" "${_fout}"
    chk_contains "其他命名空间前缀 policy 也算非本模块" "SriovNetworkNodePolicy other-ns/metax-vfio-passthrough-x" "${_fout}"
    chk_contains "SriovNetwork 任意存在即非本模块" "SriovNetwork default/vm-net" "${_fout}"
    chk_contains "非 default operatorconfig 非本模块" "SriovOperatorConfig sriov-network-operator/other" "${_fout}"
    chk_contains "其他命名空间 NodeState 非本模块" "SriovNetworkNodeState other-ns/foreign" "${_fout}"
    chk_absent "本模块 policy 不列出" "metax-vfio-passthrough-node1" "${_fout}"
    chk_absent "本命名空间 NodeState 不列出" "sriov-network-operator/node1" "${_fout}"
    chk "CRD 未安装视为无资源(rc=0,无输出)" "$(_foreign_case missing)" "rc=0"
    _ffail="$(_foreign_case fail_one)"
    chk "查询失败 fail-closed(rc=1)" "${_ffail%%$'\n'*}" "rc=1"
fi

echo "== ⑤ chart / 镜像 pin / groups / 离线目录 =="
[ -f "${CHART}/Chart.yaml" ] && echo "  ok  chart tgz vendored($(basename "${CHART_TGZ}"))" || { echo "  FAIL chart tgz 缺失/无法解压"; fail=1; }
_yaml_n="$(find "${CHART_DIR}" -type f \( -name '*.yaml' -o -name '*.yml' \) | wc -l)"
chk "chart 目录不保留解压 YAML" "${_yaml_n}" "0"
_tgz_sha="$(sha256sum "${CHART_TGZ}" 2>/dev/null | awk '{print $1}')"
chk "chart tgz 文件 sha256(层 digest)" "${_tgz_sha}" "7e5e841809226a80766677e0d297bad2f216992f7f2d1d1a9855bb5a398de529"
chk "chart tgz.digest 边车(OCI manifest digest)" "$(cat "${CHART_TGZ}.digest" 2>/dev/null)" \
    "sha256:728f9f4d7d142f52325cd716040275cc883f3b9f8dbcecfb4c7e19f4e907b1ff"
chk_contains "chart version 1.7.0" "version: 1.7.0" "$(cat "${CHART}/Chart.yaml" 2>/dev/null)"
chk_contains "chart appVersion v1.7.0" "appVersion: v1.7.0" "$(cat "${CHART}/Chart.yaml" 2>/dev/null)"
for tag in "sriov-network-operator:v1.7.0" "sriov-cni:v2.10.0" \
           "sriov-network-device-plugin:v3.11.0" "network-resources-injector:v1.10.0" \
           "kube-rbac-proxy:v0.23.0"; do
    chk_contains "chart 镜像 pin ${tag}" "${tag}" "$(cat "${CHART}/values.yaml" 2>/dev/null)"
done
chk "groups 新增 sriov" "$(awk '/^  sriov:$/{n++} END{print n+0}' "${GROUPFILE}")" "1"
chk_contains "base 有 sriov 镜像" "sriov:ghcr.io/k8snetworkplumbingwg/sriov-network-operator" "$(cat "${BASE}")"
chk_contains "base 用 catalog_id" "catalog_id: virtualization/sriov-network-operator" "$(cat "${BASE}")"
chk_contains "base offline 目录" "dest: offline-files/sriov" "$(cat "${BASE}")"
chk_contains "kube-rbac-proxy 直钉 Harbor mirror" "source_ref: harbor.isuanova.com/mirrors/quay.io/brancz/kube-rbac-proxy" "$(cat "${BASE}")"
chk_contains "kube-rbac-proxy 直钉 digest" "digest: sha256:a6075902738eaf1780390561ea998a53a056ef1d2b312bcbf0e2e81fec084b3c" "$(cat "${BASE}")"
chk_contains "dockerignore 排除 offline-files/sriov" $'\ndeployments/offline-files/sriov\n' "$(cat "${REPO_ROOT}/.dockerignore")"
[ -f "${REPO_ROOT}/deployments/offline-files/sriov/README.md" ] \
    && echo "  ok  offline-files/sriov README" || { echo "  FAIL offline-files/sriov README 缺失"; fail=1; }
chk_contains "lib-common release 重定向" 'SRIOV_OFFLINE_DIR="${OFFLINE_FILES_ROOT}/sriov"' "$(cat "${REPO_ROOT}/deployments/scripts/lib-common.sh")"
chk_contains "模块等待 KubeVirt CR" "KUBEVIRT_CR_WAIT_TIMEOUT" "$(cat "${MOD}")"

echo "== ⑥ 配置声明(唯一处 / 默认关) =="
chk_contains "example 声明总开关" 'SRIOV_PASSTHROUGH_ENABLED="${SRIOV_PASSTHROUGH_ENABLED:-false}"' "$(cat "${EXAMPLE}")"
chk_absent "defaults 不重复总开关" 'SRIOV_PASSTHROUGH_ENABLED=' "$(cat "${DEFAULTS}")"
for v in SRIOV_NAMESPACE SRIOV_RESOURCE_PREFIX SRIOV_RESOURCE_NAME SRIOV_PF_NAMES \
         SRIOV_ROOT_DEVICES SRIOV_POLICY_NODES SRIOV_NUM_VFS METAX_VIRT_DRIVER \
         METAX_VFIO_NODES KUBEVIRT_PERMITTED_HOST_DEVICES_ENABLED KUBEVIRT_PCI_VENDOR_SELECTOR \
         KUBEVIRT_CR_WAIT_TIMEOUT SRIOV_MASTER_PLACEMENT; do
    chk_contains "defaults 声明 ${v}" "${v}=" "$(cat "${DEFAULTS}")"
done
_dups="$(grep -oE '^[A-Za-z_][A-Za-z0-9_]*=' "${DEFAULTS}" | sort | uniq -d)"
chk "defaults 单文件无重复赋值" "${_dups:-none}" "none"
_dups2="$(grep -oE '^[A-Za-z_][A-Za-z0-9_]*=' "${EXAMPLE}" | sort | uniq -d)"
chk "example 单文件无重复赋值" "${_dups2:-none}" "none"

echo "== ⑦ 版本基线自检 =="
if python3 "${REPO_ROOT}/deployments/scripts/tools/validate-base-baseline.py" >/dev/null 2>&1; then
    echo "  ok  validate-base-baseline"
else
    echo "  FAIL validate-base-baseline"; fail=1
fi
if python3 "${REPO_ROOT}/deployments/scripts/tools/k8s/sync-versions.py" --root "${REPO_ROOT}" --check >/dev/null 2>&1; then
    echo "  ok  sync-versions --check"
else
    echo "  FAIL sync-versions --check(defaults 生成块未同步)"; fail=1
fi

exit "${fail}"
