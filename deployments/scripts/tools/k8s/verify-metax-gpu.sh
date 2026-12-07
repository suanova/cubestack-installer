#!/bin/bash
# ============================================================
# verify-metax-gpu.sh — 验证集群节点是否识别沐曦 GPU(metax-tech.com/gpu)
# 检查每个节点: metax-tech.com/gpu capacity/allocatable、GPU 相关 label、是否可调度(污点/uncordon)
# 输出: 节点清单表格 + 汇总(识别 GPU 的节点数/总 GPU 数) + 异常提示
# 用法: sudo ./verify-metax-gpu.sh
# ============================================================
set -euo pipefail

# shellcheck source=lib-common.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/../../lib-common.sh"
load_config

FIRST_MASTER="$(first_master_ip)" || { err "未找到 master 节点"; exit 1; }
SSH_KEY="${SSH_KEY_DIR:-${HOME}/.ssh}/${SSH_KEY_NAME:-cubestack_k8s}"
SSH() { ssh -i "${SSH_KEY}" -o LogLevel=ERROR -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ConnectTimeout=8 \
           "$(ssh_user_for_ip "${FIRST_MASTER}")@${FIRST_MASTER}" "$@"; }
K="sudo kubectl --kubeconfig=/etc/kubernetes/admin.conf"

say "验证集群节点 GPU 识别情况(metax-tech.com/gpu, 入口=${FIRST_MASTER})..."

# 注: `cmd | python3 << heredoc` 会把 heredoc 当 stdin 覆盖管道 → 用临时文件传 JSON
NODES_JSON="$(SSH "${K} get nodes -o json 2>/dev/null" || true)"
[ -n "${NODES_JSON}" ] || { err "无法获取节点列表(集群不可达?)"; exit 1; }
_TMP="$(mktemp)"; echo "${NODES_JSON}" > "${_TMP}"

OUT="$(python3 - "${_TMP}" << 'PY'
import json, sys
d = json.load(open(sys.argv[1]))

def gpu_of(n, field):
    return (n.get("status", {}).get(field, {}) or {}).get("metax-tech.com/gpu")

rows = []
gpu_nodes = []     # 有 gpu allocatable 的节点
total = 0
anomaly = []       # gpu.installed=true 但 allocatable 为空
for n in d["items"]:
    meta = n["metadata"]
    name = meta["name"]
    labels = meta.get("labels", {})
    spec = n.get("spec", {})
    roles = [k.rsplit("/", 1)[-1] for k in labels if k.startswith("node-role.kubernetes.io/")]
    role = ",".join(roles) if roles else "worker"
    taints = [f"{t.get('key','')}:{t.get('effect','')}" for t in spec.get("taints", [])]
    unsched = spec.get("unschedulable", False)
    no_schedule = any(":NoSchedule" in t for t in taints)   # 有 NoSchedule 污点 → 普通 pod 不可调度
    cap = gpu_of(n, "capacity")
    alloc = gpu_of(n, "allocatable")
    if alloc:
        gpu_nodes.append(name); total += int(alloc)
    installed = labels.get("metax-tech.com/gpu.installed", "-")
    if installed == "true" and not alloc:
        anomaly.append(name)
    prod = labels.get("metax-tech.com/gpu.product", "-")
    mem = labels.get("metax-tech.com/gpu.memory", "-")
    ready = "/".join([
        labels.get("metax-tech.com/driver.ready", "-"),
        labels.get("metax-tech.com/maca.ready", "-"),
        labels.get("metax-tech.com/runtime.ready", "-"),
    ])
    sched = "否" if (unsched or no_schedule) else "是"
    rows.append((name, role, cap or "-", alloc or "-", prod, mem, installed, ready, sched, ";".join(taints) or "-"))

print("节点 GPU 识别清单:")
print(f"{'NODE':<16}{'ROLE':<14}{'CAP':<8}{'ALLOC':<8}{'PRODUCT':<12}{'MEM':<8}{'INSTALLED':<10}{'DRV/MACA/RUN':<16}{'SCHED':<6}{'TAINTS'}")
for r in rows:
    print(f"{r[0]:<16}{r[1]:<14}{r[2]:<8}{r[3]:<8}{r[4]:<12}{r[5]:<8}{r[6]:<10}{r[7]:<16}{r[8]:<6}{r[9]}")
print()
print(f"GPU 识别节点数: {len(gpu_nodes)}  总 GPU(allocatable): {total}")
if anomaly:
    print(f"⚠ 异常: 节点 {anomaly} 已打 gpu.installed=true 但 allocatable 为空(设备插件未注册, 检查 metax-gpu-device pod)")
if not gpu_nodes:
    print("⚠ 未检测到任何节点识别沐曦 GPU(检查 gpu-label/gpu-device DaemonSet 与 metax 硬件)")
PY
)"
rm -f "${_TMP}"
echo "${OUT}"

# ---------------- 权限探针: 非 root 真实打开设备(2026-10-13 "family N" 加固) ----------------
# 只信它: mx-smi exit 0 / device_count() 返回请求值在"设备无权限"时**全部正常**(mx-smi 只读
# sysfs 不开 /dev 节点; device_count 报的是 vendor 配置的可见集, 不是成功的 open) —— 唯一能把
# "资源分配到了但打不开"区分出来的断言 = 非 root 真实 open 设备(torch.cuda.is_available()
# 即基于真实 open)。探针 = runAsUser/runAsGroup:1000 + metax-tech.com/gpu:1, 镜像用 dev_lab
# 的 maca-pytorch(集群 registry, 离线可用; 含 torch+MACA)。
if echo "${OUT}" | grep -q "GPU 识别节点数: 0 "; then
    say "权限探针: 跳过(集群无沐曦 GPU 节点)"
else
    _PROBE_IMG="${METAX_PERM_PROBE_IMAGE:-${REGISTRY_DOMAIN:-registry.cubestack.io}:${REGISTRY_PORT:-5000}/suanova/maca-pytorch:${DEV_LAB_MACA_TAG:-${DEV_LAB_IMAGE_TAG:-latest}}}"

    # 探针镜像必须已在集群 registry(节点不从 Harbor 拉; dev_lab 未推送时 Pod 会 Pending,
    # 那是 ImagePull 问题, 不能误报成"设备无权限")。
    _probe_path="${_PROBE_IMG#*/}"
    _reg_direct="${REGISTRY_DIRECT:-${REGISTRY_IP:-$(first_master_ip)}:${REGISTRY_PORT:-5000}}"
    _probe_ok=0
    if command -v skopeo >/dev/null 2>&1; then
        skopeo inspect --tls-verify=false --no-creds "docker://${_reg_direct}/${_probe_path}" >/dev/null 2>&1 && _probe_ok=1
    else
        _probe_ok=1   # 无 skopeo 时交给 Pod 自己暴露真实原因
    fi
    if [ "${_probe_ok}" != "1" ]; then
        if [ "${METAX_REQUIRE_PERM_PROBE:-false}" = "true" ]; then
            err "  权限探针镜像不在集群 registry: ${_PROBE_IMG}"
            err "    → 先 --steps dev_lab 推送 dev-lab 镜像, 或 METAX_PERM_PROBE_IMAGE 指定可用镜像"
            exit 1
        fi
        warn "  权限探针镜像不在集群 registry: ${_PROBE_IMG}"
        warn "  → 跳过非 root 权限探针(节点 GPU 识别已通过; 先 --steps dev_lab 推送镜像,"
        warn "    或 METAX_PERM_PROBE_IMAGE 指定可达镜像; 强制要求设 METAX_REQUIRE_PERM_PROBE=true)"
        exit 0
    fi
    say "权限探针: runAsUser=1000 真实打开 /dev/mxcd + torch.cuda.is_available()(镜像 ${_PROBE_IMG})..."
    # 首次拉 dev-lab maca-pytorch(约 9.3GB)可能 >3min; 默认给 600s, 避免把"还在拉镜像"误判为失败
    _probe_timeout="${METAX_PERM_PROBE_TIMEOUT_SECONDS:-600}"
    case "${_probe_timeout}" in ''|*[!0-9]*|0) _probe_timeout=600 ;; esac
    _probe_tries=$(( _probe_timeout / 5 )); [ "${_probe_tries}" -ge 1 ] || _probe_tries=1
    say "  探针等待上限: ${_probe_timeout}s(镜像首次拉取可能较慢)"
    SSH "${K} -n default delete pod metax-devperm-probe --ignore-not-found >/dev/null 2>&1" || true
    if SSH "${K} -n default apply -f - >/dev/null 2>&1" <<EOF
apiVersion: v1
kind: Pod
metadata:
  name: metax-devperm-probe
spec:
  restartPolicy: Never
  containers:
    - name: probe
      image: ${_PROBE_IMG}
      securityContext:
        runAsUser: 1000
        runAsGroup: 1000
      resources:
        limits:
          metax-tech.com/gpu: 1
      command: ["python3", "-c", "import os,sys; fd=os.open('/dev/mxcd', os.O_RDWR); print('open(/dev/mxcd) OK fd', fd); os.close(fd); import torch; ok=torch.cuda.is_available(); print('torch.cuda.is_available():', ok); sys.exit(0 if ok else 1)"]
EOF
    then
        _state=""
        _reason=""
        for _i in $(seq 1 ${_probe_tries}); do
            _state="$( (SSH "${K} -n default get pod metax-devperm-probe -o jsonpath='{.status.phase}' 2>/dev/null" || true) )"
            case "${_state}" in Succeeded|Failed) break ;; esac
            # 镜像拉取失败(Pending)不会自行恢复: 立即结束等待, 避免白等满超时;
            # 是否放行由下方 ImagePullBackOff 分支按 METAX_REQUIRE_PERM_PROBE 决定。
            _reason="$( (SSH "${K}" -n default get pod metax-devperm-probe -o jsonpath='{.status.containerStatuses[0].state.waiting.reason}' 2>/dev/null) || true )"
            case "${_reason}" in ImagePullBackOff|ErrImagePull|InvalidImageName) break ;; esac
            sleep 5
        done
        _reason="$( (SSH "${K}" -n default get pod metax-devperm-probe -o jsonpath='{.status.containerStatuses[0].state.waiting.reason}' 2>/dev/null) || true )"
        _logs="$( (SSH "${K}" -n default logs metax-devperm-probe 2>/dev/null) || true )"
        [ -n "${_logs}" ] && printf '%s\n' "${_logs}" | sed 's/^/    /'
        if [ "${_state}" = "Succeeded" ]; then
            SSH "${K}" -n default delete pod metax-devperm-probe --ignore-not-found >/dev/null 2>&1 || true
            ok "  权限探针通过: 非 root 可真实打开 GPU 设备"
        else
            ( SSH "${K}" -n default describe pod metax-devperm-probe 2>/dev/null || true ) | tail -25 | sed 's/^/    /'
            SSH "${K}" -n default delete pod metax-devperm-probe --ignore-not-found >/dev/null 2>&1 || true
            case "${_reason}" in
                ImagePullBackOff|ErrImagePull|InvalidImageName)
                    # 探针是可选的: 默认镜像不可达/自定义镜像拉取失败时只告警跳过,
                    # 不能把"镜像不可用"误报成 GPU 权限失败; 显式要求时仍硬失败。
                    if [ "${METAX_REQUIRE_PERM_PROBE:-false}" != "true" ]; then
                        warn "  权限探针镜像不可用(${_reason}): ${_PROBE_IMG} → 跳过非 root 权限探针(节点 GPU 识别已通过)"
                        exit 0
                    fi
                    err "  权限探针镜像拉取失败(${_reason}): ${_PROBE_IMG}"
                    err "    → 先 --steps dev_lab 推送 dev-lab 镜像, 或 METAX_PERM_PROBE_IMAGE 指定可达镜像"
                    ;;
                "")
                    if printf '%s' "${_logs}" | grep -qiE 'PermissionError|EACCES|Permission denied'; then
                        err "  权限探针失败(${_state:-未结束}): 非 root 打不开 GPU 设备(资源分配了却无权限)!"
                        err "    → 检查节点 /etc/containerd/config.toml 的 device_ownership_from_security_context=true;"
                        err "      修复: bash deployments/scripts/tools/node/ensure-containerd-device-ownership.sh(改后需重建工作负载)"
                    elif [ "${_state}" = "Failed" ]; then
                        err "  权限探针失败(容器退出非 0): 见上方日志"
                    else
                        err "  权限探针未就绪(${_state:-超时}): 检查上方 Pod Events(调度/镜像/资源)"
                    fi
                    ;;
                *)
                    err "  权限探针失败(${_state}, reason=${_reason}): 见上方 Events/日志"
                    ;;
            esac
            exit 1
        fi
    else
        warn "  权限探针 pod 创建失败(检查镜像可达: ${_PROBE_IMG} —— dev_lab 是否已推入集群 registry? 可用 METAX_PERM_PROBE_IMAGE 覆盖)"
    fi
fi
