#!/bin/bash
# ============================================================
# TOOL: ensure-registry-images
# DESC: 校验集群 workload 引用的内置 registry 镜像是否存在; 缺失则从离线 tar 补推(扩容/迁移自愈)
# 用法: ensure-registry-images.sh [--dry-run] [--workloads-json <file>] [--nodes-json <file>]
# 背景(2026-12-23 容器 c 实机):
#   registry 的 PVC 做过 StorageClass 迁移(删旧 PVC 重建)或数据丢失后, 迁移前由
#   REPEAT:0 模块推入的镜像(metax_gpu 的 metax/* 等)不会自动重推 —— 存量 Pod 靠节点
#   containerd 缓存还能跑, 但新节点 join 后 kubelet 拉内置 registry 直接 not found
#   → ImagePullBackOff。扩容前调用本工具扫描集群 workload(Deployment/DaemonSet/
#   StatefulSet/CronJob/Job)引用的内置 registry 镜像, 缺失就从离线 tar 补推, 避免扩容
#   后再排障。
# 行为:
#   · 仅检查镜像域匹配内置 registry(REGISTRY_DOMAIN:REGISTRY_PORT / REGISTRY_IP /
#     REGISTRY_DIRECT)的 ref; 指向其他仓库(harbor.isuanova.com 等)的不归本工具管;
#   · 跳过 nodeSelector 明确要求集群内不存在的 OS/架构(如 windows-exporter DS)的 workload;
#   · 检查走 registry /v2/ API(tag: tags/list; digest: manifests/<digest>); 仅确认缺失
#     (404 / tags 列表无此 tag)才补推; 401/403/5xx/传输/响应解析异常 = 无法确认 →
#     只告警不补推(避免瞬时读失败误把健康 tag 当缺失覆盖);
#   · 缺失镜像在 OFFLINE_FILES_ROOT 离线树中按 RepoTag/文件名约定匹配源 tar
#     (metax/sriov 模块命名空间按末段镜像名 / mirrors/<上游> / 去注册域前缀 / AMD 文件名约定),
#     匹配到则 skopeo copy docker-archive → docker://${REGISTRY_DIRECT}/<repo>:<tag>; digest 引用推
#     隔离恢复 tag(cubestack-recovery-<algo>-<hex>)后再校验 digest, 绝不占用/覆盖 workload tag;
#   · 推前复查(避免扫描后发布者补回); 无离线 tar 只告警(不伪造版本); 推送失败/无法确认返回 1。
# 退出码: 0=无缺失或全部补齐(含无离线 tar 的告警项/registry 不可达跳过); 1=取数/校验/推送失败
# 数据源: cluster.conf (REGISTRY_* / OFFLINE_FILES_ROOT / NODES / SSH_KEY_NAME)
# ============================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=../../lib-common.sh
source "${SCRIPT_DIR}/../../lib-common.sh"
load_config

DRY_RUN=0
WORKLOADS_JSON=""
NODES_JSON=""

_usage() {
    sed -n '2,27p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        --dry-run) DRY_RUN=1; shift ;;
        --workloads-json) WORKLOADS_JSON="${2:-}"; shift 2 ;;
        --nodes-json) NODES_JSON="${2:-}"; shift 2 ;;
        -h|--help) _usage; exit 0 ;;
        *) err "未知参数: $1(用法见 --help)"; exit 1 ;;
    esac
done

if [ -n "${WORKLOADS_JSON}" ] && [ ! -f "${WORKLOADS_JSON}" ]; then
    err "--workloads-json 文件不存在: ${WORKLOADS_JSON}"; exit 1
fi
if [ -n "${NODES_JSON}" ] && [ ! -f "${NODES_JSON}" ]; then
    err "--nodes-json 文件不存在: ${NODES_JSON}"; exit 1
fi

REGISTRY_DOMAIN="${REGISTRY_DOMAIN:-registry.cubestack.io}"
REGISTRY_PORT="${REGISTRY_PORT:-5000}"
REGISTRY_BASE="${REGISTRY_BASE:-${REGISTRY_DOMAIN}:${REGISTRY_PORT}}"
# 兼容旧代码/单元测试直接注入 REGISTRY_DIRECT; 正常由 load_config 派生。
REGISTRY_DIRECT="${REGISTRY_DIRECT:-${REGISTRY_IP:-$(first_master_ip)}:${REGISTRY_NODEPORT:-31148}}"

# 镜像域白名单: 节点侧镜像名用 REGISTRY_BASE(域名:端口), 也允许 IP:端口 / 直连端点 /
# 无端口域名(历史写法) —— 只按 host 精确匹配, 不会误伤 harbor 等其他仓库。
_REG_HOSTS="${REGISTRY_BASE},${REGISTRY_DOMAIN},${REGISTRY_DIRECT}"
if [ -n "${REGISTRY_IP:-}" ]; then
    _REG_HOSTS="${_REG_HOSTS},${REGISTRY_IP}:${REGISTRY_PORT}"
fi

ARCH="$(uname -m)"
case "${ARCH}" in
    x86_64|amd64) ARCH=amd64 ;;
    aarch64|arm64) ARCH=arm64 ;;
    *) ARCH=amd64 ;;
esac

# registry 不可达: 可能未启用 registry(REGISTRY_ENABLED=false)或数据面异常 —— 只告警跳过,
# 不让扩容因为没有内置 registry 而失败。
if ! curl -sf -m 8 "http://${REGISTRY_DIRECT}/v2/" >/dev/null 2>&1; then
    warn "registry ${REGISTRY_DIRECT}/v2/ 不可达, 跳过镜像自检(不阻断)"
    exit 0
fi

_TMPD="$(mktemp -d)"
trap 'rm -rf "${_TMPD}"' EXIT

# ---------------- 1. 取集群 workload + 节点列表 ----------------
if [ -n "${WORKLOADS_JSON}" ]; then
    cp -f "${WORKLOADS_JSON}" "${_TMPD}/workloads.json"
else
    init_remote_kubectl || { err "无法初始化远端 kubectl(检查 NODES master / SSH 密钥)"; exit 1; }
    if ! SSH "${K}" get deployments,daemonsets,statefulsets,cronjobs,jobs -A -o json \
            > "${_TMPD}/workloads.json" 2>"${_TMPD}/kubectl.err"; then
        err "获取集群 workload 列表失败: $(tail -1 "${_TMPD}/kubectl.err" 2>/dev/null || true)"
        exit 1
    fi
fi

if [ -n "${NODES_JSON}" ]; then
    cp -f "${NODES_JSON}" "${_TMPD}/nodes.json"
elif [ -z "${WORKLOADS_JSON}" ]; then
    # 节点列表用于识别"nodeSelector 指向集群内不存在的 OS/架构"的 workload(如 windows-exporter);
    # 取不到不影响主流程(仅不做该过滤)。
    SSH "${K}" get nodes -o json > "${_TMPD}/nodes.json" 2>/dev/null || rm -f "${_TMPD}/nodes.json"
fi

# ---------------- 2. 提取指向内置 registry 的镜像 ref ----------------
python3 - "${_TMPD}/workloads.json" "${_TMPD}/nodes.json" "${_REG_HOSTS}" > "${_TMPD}/refs.tsv" <<'PY'
import json, os, sys

workloads_path, nodes_path, hosts_csv = sys.argv[1], sys.argv[2], sys.argv[3]
hosts = {h.strip() for h in hosts_csv.split(",") if h.strip()}

try:
    with open(workloads_path) as f:
        data = json.load(f)
except Exception as exc:
    sys.stderr.write("workloads JSON 解析失败: %s\n" % exc)
    sys.exit(2)

node_os, node_arch = set(), set()
if nodes_path and os.path.isfile(nodes_path):
    try:
        with open(nodes_path) as f:
            nd = json.load(f)
        for n in nd.get("items", []):
            labels = (n.get("metadata") or {}).get("labels") or {}
            for k in ("kubernetes.io/os", "beta.kubernetes.io/os"):
                if labels.get(k):
                    node_os.add(labels[k])
            for k in ("kubernetes.io/arch", "beta.kubernetes.io/arch"):
                if labels.get(k):
                    node_arch.add(labels[k])
    except Exception:
        node_os, node_arch = set(), set()


def skip_by_node_selector(ns):
    # 只过滤"OS/架构 在整个集群都不存在"的硬性排除(nodeSelector 精确匹配)。
    # 其余 nodeSelector(如 metax-tech.com/gpu.installed)可能随新节点/打标变为可调度,
    # 不能据此跳过 —— 否则 GPU operator 镜像恰好会被漏检。
    if not isinstance(ns, dict) or not ns:
        return False
    for k in ("kubernetes.io/os", "beta.kubernetes.io/os"):
        if k in ns and node_os and ns[k] not in node_os:
            return True
    for k in ("kubernetes.io/arch", "beta.kubernetes.io/arch"):
        if k in ns and node_arch and ns[k] not in node_arch:
            return True
    return False


def parse_ref(ref):
    if "@" in ref:
        name, digest = ref.split("@", 1)
        if "/" not in name:
            return None
        host, _, repo = name.partition("/")
        # 兼容 name:tag@sha256:D 写法: 去掉 name 末尾的 :tag 后再取 repo
        slash = repo.rfind("/")
        colon = repo.rfind(":")
        if colon > slash:
            repo = repo[:colon]
        if not host or not repo or not digest:
            return None
        return host, repo, "digest", digest
    if "/" not in ref:
        return None
    host, _, rest = ref.partition("/")
    slash = rest.rfind("/")
    colon = rest.rfind(":")
    if colon > slash:
        repo, tag = rest[:colon], rest[colon + 1:]
    else:
        repo, tag = rest, "latest"
    return host, repo, "tag", tag


seen = {}
for obj in data.get("items", []):
    kind = obj.get("kind", "Workload")
    meta = obj.get("metadata") or {}
    spec = obj.get("spec") or {}
    tmpl = spec.get("template")
    if not isinstance(tmpl, dict):
        jt = spec.get("jobTemplate") or {}
        tmpl = (jt.get("spec") or {}).get("template")
    if not isinstance(tmpl, dict):
        continue
    ps = tmpl.get("spec") or {}
    if skip_by_node_selector(ps.get("nodeSelector")):
        continue
    for c in (ps.get("initContainers") or []) + (ps.get("containers") or []) + (ps.get("ephemeralContainers") or []):
        img = (c.get("image") or "").strip()
        parsed = parse_ref(img)
        if not parsed:
            continue
        host, repo, kind_ref, val = parsed
        if host not in hosts:
            continue
        key = (repo, kind_ref, val)
        if key not in seen:
            seen[key] = "%s/%s/%s" % (kind, meta.get("namespace", ""), meta.get("name", ""))

for (repo, kind_ref, val), who in sorted(seen.items()):
    print("%s\t%s\t%s\t%s" % (repo, kind_ref, val, who))
PY

# ---------------- 3. 逐个检查 registry 是否存在 ----------------
# 返回: 0=存在; 1=确认缺失(404 / tags 列表无此 tag); 2=无法确认(认证/服务端/传输/响应解析异常)
_registry_has() {   # <repo> <tag|digest> <val>
    local repo="$1" kind="$2" val="$3"
    local code rc=0 body="${_TMPD}/registry-check.body"
    if [ "${kind}" = "tag" ]; then
        code="$(curl -s -m 10 -o "${body}" -w '%{http_code}' \
            "http://${REGISTRY_DIRECT}/v2/${repo}/tags/list" 2>/dev/null)" || rc=$?
        if [ "${rc}" -ne 0 ] || [ -z "${code}" ] || [ "${code}" = "000" ]; then
            return 2
        fi
        case "${code}" in
            404) return 1 ;;
            200)
                local st=0
                python3 - "${body}" "${val}" <<'PY' || st=$?
import json, sys
try:
    with open(sys.argv[1]) as f:
        data = json.load(f)
except Exception:
    sys.exit(2)
tags = data.get("tags")
if tags is None:
    tags = []
if not isinstance(tags, list):
    sys.exit(2)
sys.exit(0 if sys.argv[2] in tags else 1)
PY
                case "${st}" in
                    0) return 0 ;;
                    1) return 1 ;;
                    *) return 2 ;;
                esac
                ;;
            *) return 2 ;;
        esac
    else
        code="$(curl -s -m 10 -o /dev/null -w '%{http_code}' \
            -H 'Accept: application/vnd.docker.distribution.manifest.v2+json, application/vnd.oci.image.manifest.v1+json, application/vnd.docker.distribution.manifest.list.v2+json, application/vnd.oci.image.index.v1+json' \
            "http://${REGISTRY_DIRECT}/v2/${repo}/manifests/${val}" 2>/dev/null)" || rc=$?
        if [ "${rc}" -ne 0 ] || [ -z "${code}" ] || [ "${code}" = "000" ]; then
            return 2
        fi
        case "${code}" in
            200) return 0 ;;
            404) return 1 ;;
            *) return 2 ;;
        esac
    fi
}

_check_failed=0
_total=0
: > "${_TMPD}/missing.tsv"
while IFS=$'\t' read -r repo kind val who; do
    [ -n "${repo}" ] || continue
    _total=$((_total + 1))
    _check_rc=0
    _registry_has "${repo}" "${kind}" "${val}" || _check_rc=$?
    case "${_check_rc}" in
        0) ;;
        1) printf '%s\t%s\t%s\t%s\n' "${repo}" "${kind}" "${val}" "${who}" >> "${_TMPD}/missing.tsv" ;;
        *)
            if [ "${kind}" = "digest" ]; then
                warn "  无法确认 ${repo}@${val} 是否存在(registry 请求失败/响应异常; ${who}), 跳过补推"
            else
                warn "  无法确认 ${repo}:${val} 是否存在(registry 请求失败/响应异常; ${who}), 跳过补推"
            fi
            _check_failed=$((_check_failed + 1)) ;;
    esac
done < "${_TMPD}/refs.tsv"

_missing="$(wc -l < "${_TMPD}/missing.tsv" | tr -d ' ')"
if [ "${_missing}" -eq 0 ]; then
    if [ "${_check_failed}" -eq 0 ]; then
        ok "registry 镜像自检通过: 检查 ${_total} 个内置 registry 镜像, 全部存在"
        exit 0
    fi
    warn "registry 镜像自检: 检查 ${_total} 个, 其中 ${_check_failed} 个无法确认(registry 请求失败/响应异常; 未补推), 不代表镜像缺失"
    exit 1
fi

if [ "${_check_failed}" -gt 0 ]; then
    say "发现 ${_missing} 个缺失镜像(共检查 ${_total} 个; 另有 ${_check_failed} 个无法确认), 尝试从离线 tar 补推 ..."
else
    say "发现 ${_missing} 个缺失镜像(共检查 ${_total} 个), 尝试从离线 tar 补推 ..."
fi

# ---------------- 4. 匹配离线 tar ----------------
# 离线根目录: release/开发同口径(OFFLINE_FILES_ROOT; LOCAL_REPO_DIR 通常在其内)。
_OFFLINE_ROOTS=()
[ -n "${OFFLINE_FILES_ROOT:-}" ] && [ -d "${OFFLINE_FILES_ROOT}" ] && _OFFLINE_ROOTS+=("${OFFLINE_FILES_ROOT}")
if [ -n "${LOCAL_REPO_DIR:-}" ] && [ -d "${LOCAL_REPO_DIR}/images" ]; then
    case ":${_OFFLINE_ROOTS[*]:-}:" in
        *"${LOCAL_REPO_DIR}/images"*) : ;;
        *) _OFFLINE_ROOTS+=("${LOCAL_REPO_DIR}/images") ;;
    esac
fi
if [ "${#_OFFLINE_ROOTS[@]}" -eq 0 ]; then
    warn "未找到离线文件根目录(OFFLINE_FILES_ROOT=${OFFLINE_FILES_ROOT:-<空>}), 无法补推"
    : > "${_TMPD}/resolved.tsv"
    cp "${_TMPD}/missing.tsv" "${_TMPD}/unmatched.tsv"
else
    python3 - "${_TMPD}/missing.tsv" "${_TMPD}/resolved.tsv" "${_TMPD}/unmatched.tsv" \
        "${ARCH}" "${_OFFLINE_ROOTS[@]}" <<'PY'
import json, os, sys, tarfile

missing_path, resolved_path, unmatched_path, arch = sys.argv[1], sys.argv[2], sys.argv[3], sys.argv[4]
roots = sys.argv[5:]


def read_tar_repo_tags(path):
    if path.endswith((".tar.gz", ".tgz")):
        # shortcut: .tar.gz 不做内容识别(与 find_offline_tar 同口径); 需补推压缩 tar 时改文件名扫描
        return []
    try:
        with tarfile.open(path, "r") as t:
            m = t.extractfile("manifest.json")
            if m is None:
                return []
            entries = json.load(m) or []
    except Exception:
        return []
    out = []
    for e in entries:
        for tag in (e.get("RepoTags") or []):
            if tag and ":" in tag and "@sha256" not in tag:
                repo, tg = tag.rsplit(":", 1)
                out.append((repo, tg))
    return out


def strip_host(p):
    segs = p.split("/", 1)
    if len(segs) == 2 and ("." in segs[0] or ":" in segs[0] or segs[0] == "localhost"):
        return segs[1]
    return p


def repo_variants(src_repo):
    out = {src_repo}
    nohost = strip_host(src_repo)
    out.add(nohost)
    if nohost.startswith("mirrors/"):
        up = nohost[len("mirrors/"):]
        out.add(up)
        out.add(strip_host(up))
    return out


def predicted_name_stems(repo_path, tag):
    stems = set()

    def add(path, tg):
        stems.add((path + ":" + tg).replace("/", "_").replace(":", "_"))

    add(repo_path, tag)
    if repo_path.startswith("mirrors/"):
        add(repo_path[len("mirrors/"):], tag)
    if repo_path.startswith("metax/"):
        comp = repo_path.split("/", 1)[1]
        add(comp, tag)
        add(comp, tag + "-" + arch)
        add(repo_path, tag + "-" + arch)
    return stems


def filename_match(base, repo_path, tag):
    stem = base
    for suf in (".tar.gz", ".tgz", ".tar"):
        if stem.endswith(suf):
            stem = stem[:-len(suf)]
            break
    for tok in predicted_name_stems(repo_path, tag):
        if stem == tok or stem.endswith("_" + tok):
            return True
    return False


# 扫描离线树建索引(只读 manifest.json, 不展开大层)
tars = []
seen_paths = set()
for root in roots:
    for dp, _dn, fn in os.walk(root):
        for f in fn:
            if not f.endswith((".tar", ".tar.gz", ".tgz")):
                continue
            p = os.path.join(dp, f)
            if p in seen_paths:
                continue
            seen_paths.add(p)
            tars.append({"path": p, "base": f, "tags": read_tar_repo_tags(p)})
tars.sort(key=lambda x: x["path"])


def digest_recovery_tag(digest):
    # 隔离恢复 tag: 不占用/覆盖 workload 引用的任何 tag; 用于让匹配的 manifest 按 digest 可达
    safe = "".join(ch if (ch.isalnum() or ch in "._-") else "-" for ch in digest)
    return ("cubestack-recovery-" + safe)[:128].rstrip(".")


def find_match(repo_path, kind_ref, val):
    # 返回 (tar_path, push_tag) 或 None。
    # 优先级(同分取路径字典序最小, 结果确定):
    #   3 = RepoTag 精确路径匹配(含 mirrors/ 剥离、去注册域变体) 且 tag 一致
    #       (metax/ 另接受 tar tag = <tag>-<arch> 的架构后缀形态)
    #   2 = digest 引用: RepoTag 路径匹配 + 取 tar 自带 tag
    #   1 = 无 RepoTags 的 tar(如 AMD 离线 tar): 按文件名约定匹配(tag 精确, 不猜版本)
    best = None
    for t in tars:
        for src_repo, src_tag in t["tags"]:
            score = 0
            if repo_path in repo_variants(src_repo):
                if kind_ref == "digest":
                    score = 2
                elif src_tag == val:
                    score = 3
            if repo_path.startswith("metax/"):
                comp = repo_path.split("/", 1)[1]
                if src_repo.rsplit("/", 1)[-1] == comp:
                    if kind_ref == "digest":
                        score = max(score, 2)
                    elif src_tag == val or src_tag == val + "-" + arch:
                        score = max(score, 3)
            # sriov 模块把 chart 镜像统一推到内置 registry 的 sriov/ 命名空间,
            # 离线 tar 的 RepoTag 则是上游 mirrors 路径(如 ghcr.io/k8snetworkplumbingwg/
            # sriov-network-operator、quay.io/brancz/kube-rbac-proxy) —— 按末段镜像名匹配。
            if repo_path.startswith("sriov/"):
                comp = repo_path.split("/", 1)[1]
                if src_repo.rsplit("/", 1)[-1] == comp:
                    if kind_ref == "digest":
                        score = max(score, 2)
                    elif src_tag == val:
                        score = max(score, 3)
            if score:
                cand = (score, t["path"], src_tag)
                if best is None or cand[0] > best[0] or (cand[0] == best[0] and cand[1] < best[1]):
                    best = cand
        # RepoTags 为空的 tar 只能靠文件名(规范: <域>_<路径>_<tag>.tar; AMD 模块同口径)
        if not t["tags"] and kind_ref == "tag" and filename_match(t["base"], repo_path, val):
            cand = (1, t["path"], val)
            if best is None or cand[0] > best[0] or (cand[0] == best[0] and cand[1] < best[1]):
                best = cand
    if best is None:
        return None
    # tag 引用: 目标 tag 恒为 workload 引用的期望 tag(如 metax 0.15.3-amd64 tar → 目标 :0.15.3);
    # digest 引用: 目标为隔离恢复 tag(绝不占用/覆盖 workload tag), 推后按 digest 校验。
    push_tag = val if kind_ref == "tag" else digest_recovery_tag(val)
    return best[1], push_tag


resolved, unmatched = [], []
with open(missing_path) as fh:
    for line in fh:
        line = line.rstrip("\n")
        if not line:
            continue
        repo, kind_ref, val, who = line.split("\t", 3) if line.count("\t") >= 3 else (line.split("\t") + ["", ""])[:4]
        m = find_match(repo, kind_ref, val)
        if m is None:
            unmatched.append(line)
        else:
            tar_path, push_tag = m
            resolved.append("%s\t%s\t%s\t%s\t%s" % (repo, kind_ref, val, tar_path, push_tag))

with open(resolved_path, "w") as fh:
    for line in resolved:
        fh.write(line + "\n")
with open(unmatched_path, "w") as fh:
    for line in unmatched:
        fh.write(line + "\n")
PY
fi

# ---------------- 5. 推送缺失镜像 ----------------
_pushed=0
_failed=0
_planned=0
_present_now=0

if [ -s "${_TMPD}/unmatched.tsv" ]; then
    while IFS=$'\t' read -r repo kind val who; do
        [ -n "${repo}" ] || continue
        if [ "${kind}" = "digest" ]; then
            warn "  缺失且无匹配离线 tar: ${repo}@${val} (${who})"
        else
            warn "  缺失且无匹配离线 tar: ${repo}:${val} (${who})"
        fi
    done < "${_TMPD}/unmatched.tsv"
fi

if [ -s "${_TMPD}/resolved.tsv" ]; then
    [ "${DRY_RUN}" = "1" ] || command -v skopeo >/dev/null 2>&1 \
        || { err "缺少 skopeo, 无法补推缺失镜像"; exit 1; }
    while IFS=$'\t' read -r repo kind val tar_ref push_tag; do
        [ -n "${repo}" ] || continue
        if [ "${DRY_RUN}" = "1" ]; then
            if [ "${kind}" = "digest" ]; then
                say "  [dry-run] 将补推 ${repo}@${val} (隔离恢复 tag ${push_tag}) ← $(basename "${tar_ref}")"
            else
                say "  [dry-run] 将补推 ${repo}:${push_tag} ← $(basename "${tar_ref}")"
            fi
            _planned=$((_planned + 1))
            continue
        fi
        if [ "${kind}" = "digest" ]; then
            _ref_display="${repo}@${val}"
        else
            _ref_display="${repo}:${val}"
        fi
        # 推前复查: 扫描到推送之间 tag 可能已被其他发布者补回(或读取瞬时异常) ——
        # 仅在"确认缺失"(rc=1) 时推送; 已存在/无法确认均不覆盖已有绑定。
        _pre_rc=0
        _registry_has "${repo}" "${kind}" "${val}" || _pre_rc=$?
        if [ "${_pre_rc}" -eq 0 ]; then
            ok "  补推前复查: ${_ref_display} 已存在, 跳过补推"
            _present_now=$((_present_now + 1))
            continue
        elif [ "${_pre_rc}" -ne 1 ]; then
            warn "  补推前复查无法确认 ${_ref_display}(registry 请求失败/响应异常), 跳过补推"
            _check_failed=$((_check_failed + 1))
            continue
        fi
        if [ "${kind}" = "digest" ]; then
            say "  补推 ${repo}@${val} (隔离恢复 tag ${push_tag}) ← $(basename "${tar_ref}")"
        else
            say "  补推 ${repo}:${push_tag} ← $(basename "${tar_ref}")"
        fi
        if push_image_skopeo "docker-archive:${tar_ref}" "docker://${REGISTRY_DIRECT}/${repo}:${push_tag}"; then
            if [ "${kind}" = "digest" ]; then
                _post_rc=0
                _registry_has "${repo}" digest "${val}" || _post_rc=$?
                if [ "${_post_rc}" -eq 0 ]; then
                    _pushed=$((_pushed + 1))
                    ok "  已补推 ${repo}@${val} (隔离恢复 tag ${push_tag})"
                elif [ "${_post_rc}" -eq 1 ]; then
                    warn "  已推送隔离恢复 tag ${repo}:${push_tag}, 但 digest ${val} 仍不可解析(离线 tar 内容与期望 digest 不符; 未改动任何 workload tag)"
                    _failed=$((_failed + 1))
                else
                    warn "  已推送隔离恢复 tag ${repo}:${push_tag}, 但无法确认 digest ${val}(registry 请求失败/响应异常)"
                    _check_failed=$((_check_failed + 1))
                fi
            else
                _pushed=$((_pushed + 1))
                ok "  已补推 ${repo}:${push_tag}"
            fi
        else
            if [ "${kind}" = "digest" ]; then
                warn "  推送失败: ${repo}@${val} (隔离恢复 tag ${push_tag}) ← ${tar_ref}"
            else
                warn "  推送失败: ${repo}:${push_tag} ← ${tar_ref}"
            fi
            _failed=$((_failed + 1))
        fi
    done < "${_TMPD}/resolved.tsv"
fi

_unmatched="$(wc -l < "${_TMPD}/unmatched.tsv" | tr -d ' ')"
_already=$((_total - _missing - _check_failed))

if [ "${DRY_RUN}" = "1" ]; then
    _dry_summary="registry 镜像自检(dry-run): 检查 ${_total} 个, 已有 ${_already} 个, 缺失 ${_missing} 个(可补推 ${_planned} 个, 无离线 tar ${_unmatched} 个)"
    [ "${_check_failed}" -gt 0 ] && _dry_summary+=", 无法确认 ${_check_failed} 个"
    ok "${_dry_summary}"
    [ "${_check_failed}" -eq 0 ] || exit 1
    exit 0
fi

_summary="registry 镜像自检完成: 检查 ${_total} 个, 已有 ${_already} 个, 补推 ${_pushed} 个, 无离线 tar ${_unmatched} 个, 失败 ${_failed} 个"
[ "${_check_failed}" -gt 0 ] && _summary+=", 无法确认 ${_check_failed} 个"
[ "${_present_now}" -gt 0 ] && _summary+=", 复查已存在 ${_present_now} 个"
ok "${_summary}"
if [ "${_failed}" -eq 0 ] && [ "${_check_failed}" -eq 0 ]; then
    exit 0
fi
exit 1
