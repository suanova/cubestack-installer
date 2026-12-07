#!/bin/bash
# ============================================================
# TOOL: nvidia-fetch-driver
# DESC: 按**节点内核版本**下载 NVIDIA 预编译驱动 tar 到离线目录(备料/离线安装前置)
# ------------------------------------------------------------
# 为什么需要: 预编译驱动 tag 形如 driver:<分支>-<内核>-<OS>, 与节点 `uname -r` 强绑定。
#   版本树 pin(release.env)常落后于实际内核; 手工拼 tag 易错(6.8.0-136 vs 6.8.0-151)。
#   本工具直接读节点内核×OS(或 --kernel 指定), 从 Harbor mirrors / nvcr.io 拉对应 tar。
#
# 用法:
#   nvidia-fetch-driver.sh                          # 本机内核(容器=宿主内核) + 本机 OS
#   nvidia-fetch-driver.sh --kernel 6.8.0-151-generic --os ubuntu24.04
#   nvidia-fetch-driver.sh --from-nodes deployments/config/cluster.conf   # 逐节点探测内核×OS
#   nvidia-fetch-driver.sh --from-nodes ... --offline-dir <目录> --seal    # 下载后重签版本树
#
# 选项:
#   --kernel K        内核版本(可重复; 缺省=uname -r; 与 --from-nodes 合并)
#   --os OS           ubuntu22.04|ubuntu24.04(缺省=本机 /etc/os-release)
#   --from-nodes F    从 cluster.conf 的 NODES 探测: 只取**有 NVIDIA PCI 设备**的节点(默认)
#   --all-kernels     配合 --from-nodes: 所有节点(不按 GPU 过滤)
#   --branch N        驱动分支号(缺省 NVIDIA_GPU_DRIVER_BRANCH 或 cluster.defaults 的 595)
#   --source S        harbor|nvcr|auto(缺省 auto: Harbor mirrors 可达且镜像存在→Harbor, 否则上游)
#   --offline-dir D   下载目录(缺省 deployments/offline-files/nvidia-gpu-operator)
#   --seal            有下载时重签版本树(verify-offline-files.sh --seal --force --update-success)
#   --force           目标 tar 已存在也重新下载
#   --dry-run         只打印计划(不改文件)
#
# 约定:
#   · tar 名 nvcr.io_nvidia_driver_<分支>-<内核>-<OS>.tar —— 与 08_nvidia_gpu.sh 的
#     find_offline_tar(*driver*<分支>-<内核>-<OS>*.tar) 匹配;
#   · skopeo copy --override-arch amd64 --override-os linux 产出单架构 docker-archive
#     (RepoTags 为空是 skopeo 常态, 模块按文件名+内容 tag 匹配, 不依赖 RepoTags);
#   · Harbor 源: ${HARBOR_MIRROR_REGISTRY}/${HARBOR_MIRROR_PROJECT}(同一 machine 的 mirrors 工程);
#   · 需联网(备料机); 真正的 air-gap 部署前在联网机执行本工具, 再拷 tar + 重签。
# ============================================================
set -euo pipefail

# shellcheck source=lib-common.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/../../lib-common.sh"

usage() { sed -n '2,45p' "$0" | sed 's/^# \{0,1\}//'; }

_the_os_suffix() {  # /etc/os-release VERSION_ID → 预编译驱动 OS 后缀
    case "$1" in
        22.04) printf 'ubuntu22.04' ;;
        24.04) printf 'ubuntu24.04' ;;
        *) return 1 ;;
    esac
}

BRANCH="${NVIDIA_GPU_DRIVER_BRANCH:-595}"
SOURCE="auto"
OFFLINE_DIR="${REPO_ROOT}/deployments/offline-files/nvidia-gpu-operator"
DO_SEAL=0
FORCE=0
DRY_RUN=0
FROM_NODES=""
ALL_KERNELS=0
declare -a KERNELS=()
declare -a OSES=()
declare -a PAIRS=()

while [ $# -gt 0 ]; do
    case "$1" in
        --kernel) KERNELS+=("${2:?--kernel needs a value}"); shift 2 ;;
        --os) OSES+=("${2:?--os needs a value}"); shift 2 ;;
        --from-nodes) FROM_NODES="${2:?--from-nodes needs a value}"; shift 2 ;;
        --all-kernels) ALL_KERNELS=1; shift ;;
        --branch) BRANCH="${2:?--branch needs a value}"; shift 2 ;;
        --source) SOURCE="${2:?--source needs a value}"; shift 2 ;;
        --offline-dir) OFFLINE_DIR="${2:?--offline-dir needs a value}"; shift 2 ;;
        --seal) DO_SEAL=1; shift ;;
        --force) FORCE=1; shift ;;
        --dry-run) DRY_RUN=1; shift ;;
        -h|--help) usage; exit 0 ;;
        *) err "未知参数: $1(见 --help)"; exit 2 ;;
    esac
done

case "${SOURCE}" in harbor|nvcr|auto) : ;; *) err "--source 仅支持 harbor|nvcr|auto"; exit 2 ;; esac
case "${BRANCH}" in ''|*[!0-9]*) err "--branch 必须是数字分支号(如 595)"; exit 2 ;; esac
command -v skopeo >/dev/null 2>&1 || { err "缺少命令: skopeo"; exit 2; }

# 缺省分支跟随 cluster.defaults(可在主 conf 覆盖 env)
if [ "${BRANCH}" = "595" ]; then
    _def_br="$(sed -n 's/^NVIDIA_GPU_DRIVER_BRANCH="${NVIDIA_GPU_DRIVER_BRANCH:-\([^}]*\)}".*/\1/p' \
        "${REPO_ROOT}/deployments/config/cluster.defaults.conf" 2>/dev/null | head -1)"
    [ -n "${_def_br}" ] && BRANCH="${_def_br}"
    unset _def_br
fi

_add_pair() {  # <kernel> <os-suffix>
    local key="$1|$2"
    [ -n "${_PAIR_SEEN[$key]:-}" ] && return 0
    _PAIR_SEEN[$key]=1
    PAIRS+=("${key}")
}
declare -A _PAIR_SEEN=()

# ---- 1) 显式 --kernel / --os(缺省: 本机内核 + 本机 OS) ----
if [ "${#KERNELS[@]}" -eq 0 ] && [ -z "${FROM_NODES}" ]; then
    KERNELS=("$(uname -r)")
fi
if [ "${#OSES[@]}" -eq 0 ] && [ -z "${FROM_NODES}" ]; then
    _osid="$(. /etc/os-release 2>/dev/null && printf '%s' "${VERSION_ID:-}")"
    _os="$(_the_os_suffix "${_osid}" 2>/dev/null || true)"
    if [ -n "${_os}" ]; then
        OSES=("${_os}")
    else
        err "无法从 /etc/os-release 推导 OS 后缀(支持 22.04/24.04); 请用 --os 指定"; exit 2
    fi
fi
if [ "${#KERNELS[@]}" -gt 0 ]; then
    if [ "${#OSES[@]}" -eq 0 ]; then
        warn "显式 --kernel 未配 --os, 已忽略(使用 --from-nodes 探测的节点 OS)"
    else
        for _k in "${KERNELS[@]}"; do
            _k="$(printf '%s' "${_k}" | tr -d '[:space:]')"
            [ -n "${_k}" ] || continue
            for _o in "${OSES[@]}"; do
                _o="$(printf '%s' "${_o}" | tr -d '[:space:]')"
                case "${_o}" in ubuntu22.04|ubuntu24.04) _add_pair "${_k}" "${_o}" ;; *) err "不支持的 OS 后缀: ${_o}(仅 ubuntu22.04/24.04)"; exit 2 ;; esac
            done
        done
    fi
fi

# ---- 2) --from-nodes: 逐节点探测内核×OS(默认只取有 NVIDIA PCI 的节点) ----
if [ -n "${FROM_NODES}" ]; then
    [ -f "${FROM_NODES}" ] || { err "--from-nodes 文件不存在: ${FROM_NODES}"; exit 2; }
    CLUSTER_CONF="${FROM_NODES}" load_config >/dev/null 2>&1 || true
    if ! declare -p NODES >/dev/null 2>&1; then
        err "cluster.conf 未解析出 NODES: ${FROM_NODES}"; exit 2
    fi
    if [ "${#NODES[@]}" -eq 0 ]; then
        err "cluster.conf 的 NODES 为空: ${FROM_NODES}"; exit 2
    fi
    _ssh_key="${SSH_KEY_DIR:-${HOME}/.ssh}/${SSH_KEY_NAME:-cubestack_k8s}"
    _probed=0
    for _line in "${NODES[@]:-}"; do
        [ -z "${_line}" ] && continue
        node_parse "${_line}"
        [ -n "${NODE_IP:-}" ] || continue
        _info="$(ssh -i "${_ssh_key}" -o BatchMode=yes -o StrictHostKeyChecking=no \
                 -o LogLevel=ERROR -o UserKnownHostsFile=/dev/null -o ConnectTimeout=8 \
                 "${NODE_USER}@${NODE_IP}" \
                 'ng=$(grep -l 0x10de /sys/bus/pci/devices/*/vendor 2>/dev/null | wc -l); . /etc/os-release 2>/dev/null; printf "%s %s %s" "$ng" "$(uname -r)" "$VERSION_ID"' 2>/dev/null || true)"
        if [ -z "${_info}" ]; then
            warn "  节点 ${NODE_HOSTNAME:-${NODE_IP}} SSH 探测失败, 跳过"
            continue
        fi
        read -r _ngpu _kern _osid <<<"${_info}"
        _os="$(_the_os_suffix "${_osid}" 2>/dev/null || true)"
        if [ -z "${_os}" ]; then
            warn "  节点 ${NODE_HOSTNAME:-${NODE_IP}} OS=${_osid} 不支持(22.04/24.04), 跳过"
            continue
        fi
        if [ "${ALL_KERNELS}" != "1" ] && [ "${_ngpu:-0}" -eq 0 ] 2>/dev/null; then
            say "  节点 ${NODE_HOSTNAME:-${NODE_IP}} 无 NVIDIA PCI 设备, 跳过(可用 --all-kernels 强制)"
            continue
        fi
        _add_pair "${_kern}" "${_os}"
        _probed=$((_probed + 1))
    done
    if [ "${_probed}" -eq 0 ] && [ "${#PAIRS[@]}" -eq 0 ]; then
        warn "没有探测到需要驱动的节点"; exit 0
    fi
fi

[ "${#PAIRS[@]}" -gt 0 ] || { err "没有可处理的内核×OS 组合"; exit 2; }

# ---- 3) 下载 ----
mkdir -p "${OFFLINE_DIR}" 2>/dev/null || true
[ -d "${OFFLINE_DIR}" ] || { err "离线目录不存在且无法创建: ${OFFLINE_DIR}"; exit 2; }

_harbor_reg="${HARBOR_MIRROR_REGISTRY:-harbor.isuanova.com}"
_harbor_proj="${HARBOR_MIRROR_PROJECT:-mirrors}"

_image_exists() {  # <ref>; 上游偶发 TLS/握手抖动 → 重试 2 次
    local i
    for i in 1 2; do
        timeout 25 skopeo inspect --raw "docker://$1" >/dev/null 2>&1 && return 0
        sleep 2
    done
    return 1
}
_tar_ok() { [ -s "$1" ] && tar -tf "$1" 2>/dev/null | grep -qx 'manifest.json'; }

_down=0; _skip=0; _fail=0
say "驱动分支=${BRANCH}  源=${SOURCE}  目录=${OFFLINE_DIR}  组合=${#PAIRS[@]}"
for _pair in "${PAIRS[@]}"; do
    _k="${_pair%%|*}"; _o="${_pair#*|}"
    _ref="nvcr.io/nvidia/driver:${BRANCH}-${_k}-${_o}"
    _tar="${OFFLINE_DIR}/nvcr.io_nvidia_driver_${BRANCH}-${_k}-${_o}.tar"
    say "  ${_ref}"
    if [ "${FORCE}" != "1" ] && _tar_ok "${_tar}"; then
        ok "    已存在且为合法 docker-archive: $(basename "${_tar}")"
        _skip=$((_skip + 1))
        continue
    fi
    _src=""
    case "${SOURCE}" in
        nvcr) _src="${_ref}" ;;
        harbor)
            _src="${_harbor_reg}/${_harbor_proj}/${_ref}"
            _image_exists "${_src}" || { err "    Harbor 没有该 tag: ${_src}(先同步 container-image-mirror)"; _fail=$((_fail + 1)); continue; }
            ;;
        auto)
            _h="${_harbor_reg}/${_harbor_proj}/${_ref}"
            if _image_exists "${_h}"; then
                _src="${_h}"
                say "    源: Harbor ${_src}"
            elif _image_exists "${_ref}"; then
                _src="${_ref}"
                say "    源: 上游 ${_src}"
            else
                err "    Harbor 与上游均无该 tag(${_h} / ${_ref})"
                _fail=$((_fail + 1)); continue
            fi
            ;;
    esac
    if [ "${DRY_RUN}" = "1" ]; then
        say "    [dry-run] skopeo copy docker://${_src} docker-archive:${_tar}"
        continue
    fi
    say "    下载 ← ${_src}"
    # ⚠ 先写临时文件, 校验通过后再原子替换目标: 直接 rm 目标再下载时, --force 下
    #   一旦 copy 失败(网络/磁盘/中断)会丢失已有的可用归档。临时名带 .part.<pid>,
    #   校验器 TEMP_RE 会拒绝残留的 .part. 文件(异常退出后按提示清理)。
    _tmp="${_tar}.part.$$"
    rm -f "${_tmp}"
    if skopeo copy --retry-times 3 --override-arch amd64 --override-os linux \
        "docker://${_src}" "docker-archive:${_tmp}" >/dev/null 2>&1 && _tar_ok "${_tmp}"; then
        mv -f "${_tmp}" "${_tar}"
        ok "    完成: $(basename "${_tar}") ($(du -h "${_tar}" | cut -f1))"
        _down=$((_down + 1))
    else
        err "    下载失败: ${_ref}(已有归档保留不变)"
        rm -f "${_tmp}"
        _fail=$((_fail + 1))
    fi
done

say "结果: 下载 ${_down} / 跳过 ${_skip} / 失败 ${_fail}"
if [ "${_fail}" -gt 0 ]; then
    err "存在失败的驱动镜像; 修好网络/镜像源后重跑本工具"
    exit 1
fi

# ---- 4) 可选: 重签版本树(新增 tar 必须登记, 否则离线完整性门禁报 extra_file) ----
# ⚠ --seal 是显式的重签请求: 即使本次所有 tar 都已存在(_down=0)也必须跑校验器 ——
#   上一次 seal 失败/手工放了文件时, 树仍可能未登记; 按"无新增就跳过"会让恢复永远失败。
#   dry-run 保持只读, 不写任何东西。
if [ "${DO_SEAL}" = "1" ] && [ "${DRY_RUN}" != "1" ]; then
    _root="$(dirname "${OFFLINE_DIR}")"
    _verifier="${REPO_ROOT}/deployments/scripts/tools/offline/verify-offline-files.sh"
    [ -f "${_verifier}" ] || { err "找不到校验器: ${_verifier}"; exit 1; }
    # ⚠ 不能直接 `_release="$(sed ... release.env | head -1)"`: 文件缺失时 sed 非零,
    #   pipefail + set -e 会在赋值处直接终止(sh -e 下无提示), 让下面的无 --release
    #   分支永远不可达。先判存在, 再读; 读失败也按空值处理。
    _release=""
    if [ -f "${_root}/release.env" ]; then
        _release="$(sed -n 's/^RELEASE_VERSION=//p' "${_root}/release.env" 2>/dev/null | head -1)" || true
    fi
    say "重签版本树 ${_root}(release=${_release:-未知}; 本次新下载 ${_down} 个) ..."
    if [ -n "${_release}" ]; then
        bash "${_verifier}" --root "${_root}" --seal --force --update-success \
            --release "${_release}" --jobs "${OFFLINE_VERIFY_JOBS:-4}"
    else
        bash "${_verifier}" --root "${_root}" --seal --force --update-success \
            --jobs "${OFFLINE_VERIFY_JOBS:-4}"
    fi || { err "重签失败"; exit 1; }
    ok "版本树已重签(_SUCCESS/SHA256SUMS 已更新)"
fi
