#!/bin/bash
# ============================================================
# cubestack-ui-url.sh — 发现 CubeStack Web UI(Envoy Gateway)访问地址
# ------------------------------------------------------------
# 数据来源(只读):
#   · Gateway API: Gateway / HTTPRoute 的 status.addresses / hostnames / listeners
#   · Envoy Gateway 自动创建的 Service(按 gateway.envoyproxy.io/owning-gateway-* 标签)
#   · 节点 InternalIP(NodePort 回退)
#
# 用法:
#   cubestack-ui-url.sh [--kubeconfig <path>] [--wait <sec>] [--json]
#     --wait   URL 未发现时重试的秒数(每 5s 一次; 默认 0=不等待)
#     --json   输出 JSON: {"urls":[...]}
#
# 退出码: 0=找到 URL; 1=未发现(输出排查提示); 2=配置/kubectl 不可用。
# ============================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/../../.." && pwd)"
KUBECTL="${KUBECTL:-kubectl}"
KUBECONFIG_ARG=""
WAIT_SEC=0
JSON_OUT=0
MODE_ARG="${SERVICE_EXPOSE_MODE:-}"

say()  { echo -e "\033[36m→  $*\033[0m"; }
warn() { echo -e "\033[33m⚠  $*\033[0m" >&2; }
err()  { echo -e "\033[31m【错误】$*\033[0m" >&2; }

while [ $# -gt 0 ]; do
    case "$1" in
        --kubeconfig) KUBECONFIG_ARG="${2:?--kubeconfig 需要路径}"; shift 2 ;;
        --wait) WAIT_SEC="${2:?--wait 需要秒数}"; shift 2 ;;
        --mode) MODE_ARG="${2:?--mode 需要 metallb|nodeport}"; shift 2 ;;
        --json) JSON_OUT=1; shift ;;
        -h|--help) sed -n '2,20p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
        *) err "未知参数: $1"; exit 2 ;;
    esac
done

command -v "${KUBECTL}" >/dev/null 2>&1 || { err "未找到 kubectl(KUBECTL=${KUBECTL})"; exit 2; }
if [ -n "${KUBECONFIG_ARG}" ]; then
    export KUBECONFIG="${KUBECONFIG_ARG}"
fi
# 本地无默认 kubeconfig 时, 尝试 kubespray 产出的 admin.conf(部署机常见路径)
if ! "${KUBECTL}" get ns >/dev/null 2>&1; then
    for _c in "${KUBESPRAY_INV_DIR:-${REPO_ROOT}/deployments/kubespray/inventory/cubestack-cluster}/artifacts/admin.conf" \
              "${REPO_ROOT}/deployments/kubespray/inventory/cubestack-cluster/artifacts/admin.conf" \
              "${HOME}/.kube/config"; do
        [ -f "${_c}" ] || continue
        if KUBECONFIG="${_c}" "${KUBECTL}" get ns >/dev/null 2>&1; then
            export KUBECONFIG="${_c}"
            break
        fi
    done
fi
"${KUBECTL}" get ns >/dev/null 2>&1 || { err "无法访问集群(检查 KUBECONFIG / kubectl)"; exit 2; }

TMP="$(mktemp -d)"
trap 'rm -rf "${TMP}"' EXIT
_get() {   # <resource> <outfile>
    if [ "$1" = "namespaces" ]; then
        "${KUBECTL}" get namespaces -o json > "$2" 2>/dev/null || echo '{"items":[]}' > "$2"
        return 0
    fi
    "${KUBECTL}" get "$1" -A -o json > "$2" 2>/dev/null || echo '{"items":[]}' > "$2"
}
_get 'gateways.gateway.networking.k8s.io' "${TMP}/gateways.json"
_get 'httproutes.gateway.networking.k8s.io' "${TMP}/httproutes.json"
_get 'services' "${TMP}/services.json"
_get 'namespaces' "${TMP}/namespaces.json"
"${KUBECTL}" get nodes -o json > "${TMP}/nodes.json" 2>/dev/null || echo '{"items":[]}' > "${TMP}/nodes.json"

_discover() {
    python3 - "${TMP}/gateways.json" "${TMP}/httproutes.json" "${TMP}/services.json" "${TMP}/nodes.json" "${TMP}/namespaces.json" "${JSON_OUT}" "${MODE_ARG}" <<'PY'
import json, re, sys

def load(p):
    try:
        with open(p) as f:
            return json.load(f)
    except Exception:
        return {"items": []}

gw_doc, rt_doc, svc_doc, node_doc, ns_doc = (load(sys.argv[i]) for i in range(1, 6))
json_out = sys.argv[6] == "1"
mode_arg = (sys.argv[7] if len(sys.argv) > 7 else "").strip().lower()
gateways = gw_doc.get("items", []) or []
routes = rt_doc.get("items", []) or []
services = svc_doc.get("items", []) or []
nodes = node_doc.get("items", []) or []
namespaces = ns_doc.get("items", []) or []

ns_labels = {}
for n in namespaces:
    md = n.get("metadata", {}) or {}
    name = md.get("name")
    if name:
        ns_labels[name] = md.get("labels", {}) or {}

node_ips = []
for n in nodes:
    for a in (n.get("status", {}) or {}).get("addresses", []) or []:
        if a.get("address") and a.get("type") in ("InternalIP", "ExternalIP"):
            node_ips.append(a["address"])
if not node_ips:
    for n in nodes:
        for a in (n.get("status", {}) or {}).get("addresses", []) or []:
            if a.get("address"):
                node_ips.append(a["address"])
node_ip = node_ips[0] if node_ips else ""

gw_by_key = {}
for g in gateways:
    md = g.get("metadata", {}) or {}
    gw_by_key[(md.get("namespace", "default"), md.get("name", ""))] = g

def owning_service(ns, name):
    for s in services:
        md = s.get("metadata", {}) or {}
        labels = md.get("labels", {}) or {}
        if labels.get("gateway.envoyproxy.io/owning-gateway-name") != name:
            continue
        lns = labels.get("gateway.envoyproxy.io/owning-gateway-namespace")
        if lns and lns != ns:
            continue
        if not lns and md.get("namespace") != ns:
            continue
        return s
    # 兜底: 同 namespace 且 Service 名包含 Gateway 名
    for s in services:
        md = s.get("metadata", {}) or {}
        if md.get("namespace") == ns and name and name in (md.get("name") or ""):
            return s
    return None

def listener_info(listener):
    proto = (listener.get("protocol") or "HTTP").upper()
    port = listener.get("port") or (443 if proto in ("HTTPS", "TLS") else 80)
    scheme = "https" if proto in ("HTTPS", "TLS") else "http"
    return scheme, int(port)

def gateway_listeners(g):
    listeners = (g.get("spec", {}) or {}).get("listeners", []) if g else []
    if not listeners:
        listeners = [{"name": "http", "protocol": "HTTP", "port": 80}]
    return listeners

def listener_name(listener, idx=0):
    name = listener.get("name")
    if name:
        return name
    proto = (listener.get("protocol") or "HTTP").lower()
    port = listener.get("port") or (443 if proto in ("https", "tls") else 80)
    return f"{proto}-{port}"

def label_selector_matches(selector, labels):
    if not selector:
        return True
    for _k, _v in (selector.get("matchLabels") or {}).items():
        if labels.get(_k) != _v:
            return False
    for expr in selector.get("matchExpressions") or []:
        key = expr.get("key")
        op = expr.get("operator")
        vals = expr.get("values") or []
        if op == "In":
            if key is None or labels.get(key) not in vals:
                return False
        elif op == "NotIn":
            if key is not None and key in labels and labels.get(key) in vals:
                return False
        elif op == "Exists":
            if key not in labels:
                return False
        elif op == "DoesNotExist":
            if key in labels:
                return False
        else:
            return False
    return True

def listener_allows_route(listener, route_ns, gw_ns):
    # Gateway API allowedRoutes.namespaces.from:
    #   Same → 仅同 namespace; Selector → 按 namespace labels 求值(需 namespaces 查询结果);
    #   缺省/All 放行(兼容旧 Gateway 夹具/未显式声明)。
    cfg = (listener.get("allowedRoutes") or {}).get("namespaces") or {}
    allowed = cfg.get("from")
    if allowed == "Same":
        return route_ns == gw_ns
    if allowed == "Selector":
        # 无 namespace 标签(查询失败/旧夹具) → 保守退回同 namespace
        if not ns_labels:
            return route_ns == gw_ns
        if route_ns not in ns_labels:
            return False
        return label_selector_matches(cfg.get("selector") or {}, ns_labels.get(route_ns) or {})
    return True

def gateway_endpoints(ns, name, listeners=None, redirect_port=None):
    g = gw_by_key.get((ns, name))
    gw_known = bool(g and ((g.get("spec", {}) or {}).get("listeners") or []))
    all_listeners = gateway_listeners(g)
    if listeners is None:
        listeners = all_listeners
    svc = owning_service(ns, name)
    svc_type = ""
    svc_ports = []
    service_lbs = []
    if svc:
        st = svc.get("spec", {}) or {}
        svc_type = (st.get("type") or "ClusterIP")
        svc_ports = st.get("ports", []) or []
        for i in (svc.get("status", {}) or {}).get("loadBalancer", {}).get("ingress", []) or []:
            v = i.get("ip") or i.get("hostname")
            if v:
                service_lbs.append(v)
    # Gateway status address: only externally meaningful for a LoadBalancer Service.
    # When Service ownership is unavailable (svc_type == "", e.g. the Service query
    # failed or the owning Service is temporarily absent), accept it only for
    # non-private gateways: the paired private gateway's status address is a ClusterIP
    # and must never be advertised as MetalLB (2026-10-23 CodeRabbit). NodePort is
    # served through node IP + spec.ports[].nodePort below.
    _private_gw = "private" in (name or "").lower()
    lb_addrs = list(service_lbs)
    if g and (svc_type == "LoadBalancer" or (svc_type == "" and not _private_gw)):
        for a in (g.get("status", {}) or {}).get("addresses", []) or []:
            if a.get("value") and a["value"] not in lb_addrs:
                lb_addrs.append(a["value"])
    out = []
    for v in lb_addrs:
        for l in listeners:
            scheme, port = listener_info(l)
            out.append({"kind": "lb", "host": v, "port": port, "scheme": scheme})
    # NodePort 回退: 显式 NodePort; 或 LoadBalancer 尚未分配 ingress(如 MetalLB 未就绪 /
    # Service 仍在 Pending)但已分配 nodePort —— 供 pick_endpoints 从 metallb 回退到 NodePort
    # (2026-10-23 CodeRabbit: 旧逻辑只认 type==NodePort, Pending LB 会得不到任何端点)。
    # 按 Service port → nodePort 对应到 Gateway listener(port / name) 决定 scheme:
    # HTTPS listener 输出 https://(修复旧版 NodePort 硬编码 listeners[0] 一律 http://)。
    want_nodeport = bool(node_ip and (svc_type == "NodePort"
                                      or (svc_type == "LoadBalancer" and not service_lbs)))
    if want_nodeport:
        if not gw_known:
            # Gateway 对象缺失/无 listener 声明(查询失败或尚未创建): 没有真实 listener
            # 可与 Service port/name 对应, 保留按 Service nodePort 直出的回退(不再因
            # 合成 listener 的 http/80 与 Service port/name 不一致而丢失 NodePort URL)。
            fallback_scheme = listener_info(listeners[0])[0] if listeners else "http"
            for p in svc_ports:
                np = p.get("nodePort")
                if np:
                    out.append({"kind": "nodeport", "host": node_ip, "port": int(np), "scheme": fallback_scheme})
        else:
            for li, l in enumerate(listeners):
                scheme, lport = listener_info(l)
                lname = listener_name(l, li)
                matched = []
                for p in svc_ports:
                    np = p.get("nodePort")
                    if not np:
                        continue
                    pport = p.get("port")
                    pname = p.get("name")
                    if (pport is not None and str(pport) == str(lport)) \
                            or (lname and pname and str(pname) == lname):
                        matched.append(int(np))
                # NodePort TLS 且 Service 未显式列出 https nodePort 时, 使用显式的
                # TLS redirectPort(operator 文档要求 NodePort 模式填 HTTPS NodePort)。
                if not matched and scheme == "https" and redirect_port:
                    matched.append(int(redirect_port))
                for np in matched:
                    out.append({"kind": "nodeport", "host": node_ip, "port": np, "scheme": scheme})
    # 去重
    seen, uniq = set(), []
    for e in out:
        k = (e["scheme"], e["host"], e["port"])
        if k not in seen:
            seen.add(k); uniq.append(e)
    return uniq, g

def backend_names(route):
    names = []
    for rule in (route.get("spec", {}) or {}).get("rules", []) or []:
        for br in rule.get("backendRefs", []) or []:
            n = br.get("name") or ""
            if n:
                names.append(n)
    return names

def is_ui(route):
    names = [n.lower() for n in backend_names(route)]
    for n in names:
        if n in ("cubestack-ui", "cubestack-portal"):
            return True
        if "cubestack" in n and ("ui" in n or "portal" in n):
            return True
    ns = ((route.get("metadata", {}) or {}).get("namespace") or "").lower()
    return "cubestack" in ns and any(("ui" in n or "portal" in n) for n in names)

def route_paths(route):
    paths = []
    for rule in (route.get("spec", {}) or {}).get("rules", []) or []:
        for m in rule.get("matches", []) or []:
            p = ((m.get("path", {}) or {}).get("value") or "").strip()
            if p:
                paths.append(p)
    return paths or ["/"]

def is_api_path(p):
    # UI 地址只保留页面路径; API/后端代理路径(如 /cubestack/api/cubepilot/)会 404, 不打印
    q = (p or "").lower()
    return ("/api/" in q) or q.rstrip("/").endswith("/api") or ("cubepilot" in q)

def ui_paths(route):
    return [p for p in route_paths(route) if not is_api_path(p)]

ui_routes = [r for r in routes if is_ui(r)]
if not ui_routes:
    # 兜底: 任一路由的 backend 含 ui/portal/web
    ui_routes = [r for r in routes if any(("ui" in n.lower() or "portal" in n.lower() or "web" in n.lower()) for n in backend_names(r))]

def redirect_rule_paths(rule):
    matches = rule.get("matches") or []
    if not matches:
        return [("PathPrefix", "/")]
    paths = []
    for m in matches:
        p = m.get("path") or {}
        val = (p.get("value") or "").strip()
        if val:
            paths.append((p.get("type") or "PathPrefix", val))
        else:
            paths.append(("PathPrefix", "/"))
    return paths

def hostnames_overlap(redir_hosts, ui_hosts):
    if not redir_hosts:
        return True
    if not ui_hosts:
        return False
    def match(pattern, host):
        pattern, host = pattern.lower(), host.lower()
        if pattern.startswith("*."):
            return host.endswith(pattern[1:]) and len(host) > len(pattern) - 1
        return pattern == host
    return any(match(r, u) for r in redir_hosts for u in ui_hosts)

def path_matches(mtype, value, path):
    p = path or "/"
    v = value or "/"
    mt = mtype or "PathPrefix"
    if mt == "PathExact":
        return p == v
    if mt == "RegularExpression":
        try:
            return re.search(v, p) is not None
        except re.error:
            return False
    if v == "/":
        return True
    if p == v:
        return True
    if v.endswith("/"):
        return p.startswith(v)
    return p.startswith(v + "/")

def listener_redirected(ent, name, path, ui_hosts):
    for scope in ent.get("scopes", []):
        if name not in scope.get("listeners", set()):
            continue
        if not hostnames_overlap(scope.get("hostnames") or [], ui_hosts):
            continue
        if any(path_matches(mt, v, path) for mt, v in scope.get("paths") or []):
            return True
    return False

def build_redirect_info():
    # 收集 HTTP→HTTPS redirect HTTPRoute: 记录挂载到的 listener、重定向 match 范围
    # (路径/hostname)及显式 redirectPort(供 NodePort HTTPS 地址回退)。只有实际被
    # Gateway 接收(attachment 校验通过)且覆盖 UI 路径时才排除该 listener。
    info = {}
    for r in routes:
        if is_ui(r):
            continue
        spec = r.get("spec", {}) or {}
        rns = ((r.get("metadata", {}) or {}).get("namespace") or "default")
        redir_paths = []
        redir_port = None
        for rule in spec.get("rules", []) or []:
            has_redir = False
            for flt in rule.get("filters", []) or []:
                if (flt.get("type") or "") == "RequestRedirect":
                    rr = flt.get("requestRedirect") or {}
                    if (rr.get("scheme") or "").lower() == "https":
                        has_redir = True
                        p = rr.get("port")
                        if isinstance(p, int) and p > 0 and redir_port is None:
                            redir_port = p
            if has_redir:
                redir_paths.extend(redirect_rule_paths(rule))
        if not redir_paths:
            continue
        hostnames = [h for h in (spec.get("hostnames") or []) if h]
        for pref in spec.get("parentRefs") or []:
            pns = pref.get("namespace") or rns
            pname = pref.get("name")
            if not pname:
                continue
            gw = gw_by_key.get((pns, pname))
            if not gw:
                continue
            listeners = gateway_listeners(gw)
            sec = pref.get("sectionName")
            attached = []
            for li, l in enumerate(listeners):
                name = listener_name(l, li)
                if sec and name != sec:
                    continue
                # 显式 sectionName 也要做 attachment 校验: 跨 namespace 的路由即便点名
                # listener 也不会被 Gateway 接收, 不能据此把 listener 标成 redirect-only。
                if not listener_allows_route(l, rns, pns):
                    continue
                attached.append(name)
            if not attached:
                continue
            ent = info.setdefault((pns, pname), {"port": None, "scopes": []})
            if redir_port and not ent["port"]:
                ent["port"] = redir_port
            ent["scopes"].append({
                "listeners": set(attached),
                "paths": list(redir_paths),
                "hostnames": hostnames,
            })
    return info

redirect_info = build_redirect_info()

def candidate_listeners_for_route(g, rns, pref):
    gw_md = (g.get("metadata", {}) or {}) if g else {}
    gw_ns = gw_md.get("namespace") or pref.get("namespace") or rns
    listeners = gateway_listeners(g)
    has_tls = any(listener_info(l)[0] == "https" for l in listeners)
    sec = pref.get("sectionName")
    out = []
    for li, l in enumerate(listeners):
        name = listener_name(l, li)
        if sec and name != sec:
            continue
        if not listener_allows_route(l, rns, gw_ns):
            continue
        # TLS 开启时 operator 把 http listener 收紧为 allowedRoutes Same(只挂同
        # namespace 的 redirect 路由); 未显式指定 sectionName 时即使路由恰在同
        # namespace 也不把 http 当 UI 入口; 显式 sectionName 绑定则尊重路由选择。
        allowed_from = (((l.get("allowedRoutes") or {}).get("namespaces") or {}).get("from"))
        if not sec and has_tls and (l.get("protocol") or "HTTP").upper() == "HTTP" and allowed_from == "Same":
            continue
        out.append((name, l))
    return out

def pick_endpoints(endpoints):
    lb = [e for e in endpoints if e["kind"] == "lb"]
    np = [e for e in endpoints if e["kind"] == "nodeport"]
    if mode_arg == "nodeport":
        return (np, "nodeport") if np else (lb, "metallb")
    if mode_arg in ("metallb", "loadbalancer"):
        return (lb, "metallb") if lb else (np, "nodeport")
    if lb:
        return lb, "metallb"
    if np:
        return np, "nodeport"
    return [], "unknown"

def label_for(kind):
    return "MetalLB" if kind == "metallb" else ("NodePort" if kind == "nodeport" else "Envoy Gateway")

entries = []
def add_entry(label, url, hosts):
    entries.append({"label": label, "url": url, "hostnames": hosts})

def emit_urls(eps, kind, paths, hostnames):
    for ep in eps:
        for path in paths:
            if not path.startswith("/"):
                path = "/" + path
            port = "" if ep["port"] in (80, 443) else f":{ep['port']}"
            add_entry(label_for(kind), f"{ep['scheme']}://{ep['host']}{port}{path}", hostnames)

def emit_for_parent(r, rns, pref, hostnames):
    pns = pref.get("namespace") or rns
    pname = pref.get("name")
    if not pname:
        return
    paths = ui_paths(r)
    if not paths:
        return
    g = gw_by_key.get((pns, pname))
    redirect_port = redirect_info.get((pns, pname), {}).get("port")
    if not g:
        endpoints, _ = gateway_endpoints(pns, pname, None, redirect_port=redirect_port)
        eps, kind = pick_endpoints(endpoints)
        emit_urls(eps, kind, paths, hostnames)
        return
    candidates = candidate_listeners_for_route(g, rns, pref)
    if not candidates:
        return
    gw_md = (g.get("metadata", {}) or {})
    gw_ns = gw_md.get("namespace") or pns
    gw_name = gw_md.get("name") or pname
    ent = redirect_info.get((gw_ns, gw_name), {})
    for path in paths:
        listeners = [l for name, l in candidates
                     if not listener_redirected(ent, name, path, hostnames)]
        if not listeners:
            continue
        endpoints, _ = gateway_endpoints(pns, pname, listeners, redirect_port=redirect_port)
        eps, kind = pick_endpoints(endpoints)
        emit_urls(eps, kind, [path], hostnames)

for r in ui_routes:
    md = r.get("metadata", {}) or {}
    rns = md.get("namespace", "default")
    spec = r.get("spec", {}) or {}
    hostnames = [h for h in (spec.get("hostnames") or []) if h and not h.startswith("*.")]
    parents = spec.get("parentRefs") or []
    if not parents:
        cand = [g for g in gateways if (g.get("metadata", {}) or {}).get("namespace") == rns]
        if not cand:
            cand = [g for g in gateways if "cubestack" in ((g.get("metadata", {}) or {}).get("name", "") + (g.get("metadata", {}) or {}).get("namespace", "")).lower()]
        if not cand and gateways:
            cand = [gateways[0]]
        parents = [{"name": (g.get("metadata", {}) or {}).get("name"), "namespace": (g.get("metadata", {}) or {}).get("namespace", rns)} for g in cand]
    for pref in parents:
        emit_for_parent(r, rns, pref, hostnames)

# 未匹配到 UI 路由: 回退到 cubestack Gateway 的基础地址
if not entries:
    cand = [g for g in gateways if "cubestack" in ((g.get("metadata", {}) or {}).get("name", "") + (g.get("metadata", {}) or {}).get("namespace", "")).lower()]
    if not cand and gateways:
        cand = gateways[:1]
    for g in cand:
        md = g.get("metadata", {}) or {}
        gns = md.get("namespace", "default")
        gname = md.get("name", "")
        all_listeners = gateway_listeners(g)
        redir = redirect_info.get((gns, gname), {})
        listeners = [l for li, l in enumerate(all_listeners)
                     if not listener_redirected(redir, listener_name(l, li), "/", [])]
        if not listeners:
            listeners = all_listeners
        endpoints, _ = gateway_endpoints(gns, gname, listeners,
                                         redirect_port=redir.get("port"))
        eps, kind = pick_endpoints(endpoints)
        for ep in eps:
            port = "" if ep["port"] in (80, 443) else f":{ep['port']}"
            add_entry(label_for(kind), f"{ep['scheme']}://{ep['host']}{port}/", [])

# 去重
seen, uniq = set(), []
for e in entries:
    k = (e["label"], e["url"])
    if k in seen:
        continue
    seen.add(k); uniq.append(e)

if json_out:
    if uniq:
        mode = "metallb" if uniq[0]["label"] == "MetalLB" else ("nodeport" if uniq[0]["label"] == "NodePort" else "unknown")
    else:
        mode = mode_arg if mode_arg in ("metallb", "nodeport") else "unknown"
    print(json.dumps({"mode": mode, "urls": [e["url"] for e in uniq], "entries": uniq}, ensure_ascii=False))
elif uniq:
    for e in uniq:
        note = ""
        if e["hostnames"]:
            h = e["hostnames"][0]
            if e["label"] == "NodePort":
                note = f"  (HTTPRoute host: {h}; 需 curl -H 'Host: {h}' 或把该域名解析到节点)"
            else:
                note = f"  (HTTPRoute host: {h}; 配置 DNS/hosts 指向该地址后可直接用域名访问)"
        print(f"CubeStack Web UI ({e['label']}): {e['url']}{note}")
else:
    print("CubeStack Web UI: 未发现(Envoy Gateway/HTTPRoute 可能尚未就绪)", file=sys.stderr)
    print("  排查: kubectl get gateway,httproute -A", file=sys.stderr)
    sys.exit(1)
PY
}

_end=$((SECONDS + WAIT_SEC))
while :; do
    if _out="$(_discover 2>/dev/null)"; then
        echo "${_out}"
        exit 0
    fi
    [ "${SECONDS}" -ge "${_end}" ] && break
    sleep 5
done
# 最后一次把诊断信息输出(便于部署日志直接看到)
if [ "${JSON_OUT}" = "1" ]; then
    echo '{"mode":"unknown","urls":[],"entries":[]}'
else
    echo "CubeStack Web UI: 尚未发现(Envoy Gateway/HTTPRoute 可能尚未就绪; 稍后重跑: bash ${BASH_SOURCE[0]})"
fi
exit 1
