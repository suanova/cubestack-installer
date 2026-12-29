#!/bin/bash
# ============================================================
# test-cubestack-ui-url.sh — CubeStack Web UI 地址发现离线回归
# 覆盖:
#   ① HTTPRoute hostname + Gateway status address + LoadBalancer Service
#   ② 无 hostname + NodePort Service(节点 IP + nodePort)
#   ③ 无 HTTPRoute 时回退到 cubestack Gateway 基础地址
#   ⑦ LoadBalancer 已分配 nodePort 但 ingress 未就绪 → 回退 NodePort(2026-10-23)
#   ⑧ Service 不可见时私有 Gateway 地址不得当 MetalLB(2026-10-23)
# 隔离: 假 kubectl(纯 JSON 夹具, 无需集群)
# 用法: bash deployments/scripts/tools/tests/test-cubestack-ui-url.sh
# ============================================================
set -uo pipefail
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../../.." && pwd)"
TOOL="${REPO_ROOT}/deployments/scripts/tools/k8s/cubestack-ui-url.sh"
TMP="$(mktemp -d)"; trap 'rm -rf "${TMP}"' EXIT
fail=0
chk() { if [ "$2" = "$3" ]; then echo "  ok  $1"; else echo "  FAIL $1: 期望[$2] 实际[$3]"; fail=1; fi; }
chk_contains() { if [[ "$3" == *"$2"* ]]; then echo "  ok  $1"; else echo "  FAIL $1: 未包含 [$2]"; fail=1; fi; }
chk_not_contains() { if [[ "$3" == *"$2"* ]]; then echo "  FAIL $1: 不应包含 [$2]"; fail=1; else echo "  ok  $1"; fi; }

mkdir -p "${TMP}/bin"
cat > "${TMP}/bin/kubectl" <<'FAKE'
#!/bin/bash
set -uo pipefail
case "$*" in
    *"get namespaces"*)                       cat "${FAKE_NS:-/dev/null}" ;;
    *"get ns"*)                               exit 0 ;;
    *"gateways.gateway.networking.k8s.io"*)   cat "${FAKE_GW:?}" ;;
    *"httproutes.gateway.networking.k8s.io"*) cat "${FAKE_RT:?}" ;;
    *"get services"*)                         cat "${FAKE_SVC:?}" ;;
    *"get nodes"*)                            cat "${FAKE_NODES:?}" ;;
    *)                                        exit 0 ;;
esac
FAKE
chmod +x "${TMP}/bin/kubectl"

_nodes='{"items":[{"status":{"addresses":[{"type":"InternalIP","address":"10.0.0.10"}]}}]}'
_gw_addr='{"items":[{"metadata":{"name":"cubestack-gateway","namespace":"cubestack-system"},"spec":{"listeners":[{"name":"http","protocol":"HTTP","port":80}]},"status":{"addresses":[{"type":"IPAddress","value":"10.0.0.100"}]}}]}'
_gw_none='{"items":[{"metadata":{"name":"cubestack-gateway","namespace":"cubestack-system"},"spec":{"listeners":[{"name":"http","protocol":"HTTP","port":80}]},"status":{"addresses":[]}}]}'
_svc_lb='{"items":[{"metadata":{"name":"envoy-cubestack-gateway-abc","namespace":"cubestack-system","labels":{"gateway.envoyproxy.io/owning-gateway-name":"cubestack-gateway","gateway.envoyproxy.io/owning-gateway-namespace":"cubestack-system"}},"spec":{"type":"LoadBalancer","ports":[{"port":80,"nodePort":30080}]},"status":{"loadBalancer":{"ingress":[{"ip":"10.0.0.100"}]}}}]}'
_svc_np='{"items":[{"metadata":{"name":"envoy-cubestack-gateway-abc","namespace":"cubestack-system","labels":{"gateway.envoyproxy.io/owning-gateway-name":"cubestack-gateway","gateway.envoyproxy.io/owning-gateway-namespace":"cubestack-system"}},"spec":{"type":"NodePort","ports":[{"port":80,"nodePort":30080}]},"status":{"loadBalancer":{}}}]}'
# LoadBalancer 已分配 nodePort 但 MetalLB 尚未填入 ingress(Service Pending)—— 应回退 NodePort
_svc_lb_pending='{"items":[{"metadata":{"name":"envoy-cubestack-gateway-abc","namespace":"cubestack-system","labels":{"gateway.envoyproxy.io/owning-gateway-name":"cubestack-gateway","gateway.envoyproxy.io/owning-gateway-namespace":"cubestack-system"}},"spec":{"type":"LoadBalancer","ports":[{"port":80,"nodePort":30080}]},"status":{"loadBalancer":{}}}]}'
_rt_host='{"items":[{"metadata":{"name":"cubestack-ui","namespace":"cubestack-system"},"spec":{"hostnames":["ui.example.com"],"parentRefs":[{"name":"cubestack-gateway","namespace":"cubestack-system"}],"rules":[{"matches":[{"path":{"type":"PathPrefix","value":"/"}}],"backendRefs":[{"name":"cubestack-ui","port":80}]}]}}]}'
_rt_multi='{"items":[{"metadata":{"name":"cubestack-ui","namespace":"cubestack-system"},"spec":{"parentRefs":[{"name":"cubestack-gateway","namespace":"cubestack-system"}],"rules":[{"matches":[{"path":{"type":"PathPrefix","value":"/"}}],"backendRefs":[{"name":"cubestack-ui","port":80}]},{"matches":[{"path":{"type":"PathPrefix","value":"/cubestack"}}],"backendRefs":[{"name":"cubestack-ui","port":80}]},{"matches":[{"path":{"type":"PathPrefix","value":"/cubestack/api/cubepilot/"}}],"backendRefs":[{"name":"cubepilot-api","port":80}]}]}}]}'
_rt_nohost='{"items":[{"metadata":{"name":"cubestack-ui","namespace":"cubestack-system"},"spec":{"parentRefs":[{"name":"cubestack-gateway","namespace":"cubestack-system"}],"rules":[{"matches":[{"path":{"type":"PathPrefix","value":"/"}}],"backendRefs":[{"name":"cubestack-ui","port":80}]}]}}]}'
_rt_none='{"items":[]}'
# 2026-10-22 实机: 公网网关(无 MetalLB → NodePort) + 私有网关(ClusterIP)。
# 旧逻辑把私有网关的 ClusterIP status address 也当成 "lb", 于是输出
# "CubeStack Web UI (MetalLB): http://10.233.54.28/" —— 实际只能从集群内访问。
_gw_pair='{"items":[
 {"metadata":{"name":"cubestack-gateway","namespace":"envoy-gateway-system"},"spec":{"listeners":[{"name":"http","protocol":"HTTP","port":80}]},"status":{"addresses":[]}},
 {"metadata":{"name":"cubestack-gateway-private","namespace":"envoy-gateway-system"},"spec":{"listeners":[{"name":"http","protocol":"HTTP","port":80}]},"status":{"addresses":[{"type":"IPAddress","value":"10.233.54.28"}]}}
]}'
_svc_pair='{"items":[
 {"metadata":{"name":"envoy-cubestack-gateway-abc","namespace":"envoy-gateway-system","labels":{"gateway.envoyproxy.io/owning-gateway-name":"cubestack-gateway","gateway.envoyproxy.io/owning-gateway-namespace":"envoy-gateway-system"}},"spec":{"type":"NodePort","ports":[{"port":80,"nodePort":30080}]},"status":{"loadBalancer":{}}},
 {"metadata":{"name":"envoy-cubestack-gateway-private-xyz","namespace":"envoy-gateway-system","labels":{"gateway.envoyproxy.io/owning-gateway-name":"cubestack-gateway-private","gateway.envoyproxy.io/owning-gateway-namespace":"envoy-gateway-system"}},"spec":{"type":"ClusterIP","ports":[{"port":80}]},"status":{"loadBalancer":{}}}
]}'
_rt_pair='{"items":[{"metadata":{"name":"cubestack-ui","namespace":"cubestack-system"},"spec":{"parentRefs":[{"name":"cubestack-gateway","namespace":"envoy-gateway-system"},{"name":"cubestack-gateway-private","namespace":"envoy-gateway-system"}],"rules":[{"matches":[{"path":{"type":"PathPrefix","value":"/"}}],"backendRefs":[{"name":"cubestack-ui","port":80}]}]}}]}'

_ns_none='{"items":[]}'
_run() {   # <gw> <rt> <svc> <mode> [ns] -> json
    printf '%s' "$1" > "${TMP}/gw.json"
    printf '%s' "$2" > "${TMP}/rt.json"
    printf '%s' "$3" > "${TMP}/svc.json"
    printf '%s' "${5:-${_ns_none}}" > "${TMP}/ns.json"
    printf '%s' "$_nodes" > "${TMP}/nodes.json"
    SERVICE_EXPOSE_MODE="$4" KUBECTL="${TMP}/bin/kubectl" \
        FAKE_GW="${TMP}/gw.json" FAKE_RT="${TMP}/rt.json" \
        FAKE_SVC="${TMP}/svc.json" FAKE_NODES="${TMP}/nodes.json" \
        FAKE_NS="${TMP}/ns.json" \
        bash "${TOOL}" --json
}
_urls() { python3 -c 'import json,sys; print(json.dumps(json.load(sys.stdin).get("urls"), ensure_ascii=False))'; }
_entries() { python3 -c 'import json,sys; print(json.dumps(json.load(sys.stdin).get("entries"), ensure_ascii=False))'; }
_run_human() {   # <gw> <rt> <svc> <mode> [ns] -> human output
    printf '%s' "$1" > "${TMP}/gw.json"
    printf '%s' "$2" > "${TMP}/rt.json"
    printf '%s' "$3" > "${TMP}/svc.json"
    printf '%s' "${5:-${_ns_none}}" > "${TMP}/ns.json"
    printf '%s' "$_nodes" > "${TMP}/nodes.json"
    SERVICE_EXPOSE_MODE="$4" KUBECTL="${TMP}/bin/kubectl" \
        FAKE_GW="${TMP}/gw.json" FAKE_RT="${TMP}/rt.json" \
        FAKE_SVC="${TMP}/svc.json" FAKE_NODES="${TMP}/nodes.json" \
        FAKE_NS="${TMP}/ns.json" \
        bash "${TOOL}"
}

echo "== ① metallb: Gateway VIP + hostname =="
chk "metallb URL" '["http://10.0.0.100/"]' "$(_run "$_gw_addr" "$_rt_host" "$_svc_lb" metallb | _urls)"
chk "hostname 保留在 entries" '["ui.example.com"]' "$(_run "$_gw_addr" "$_rt_host" "$_svc_lb" metallb | python3 -c 'import json,sys; print(json.dumps(json.load(sys.stdin)["entries"][0]["hostnames"]))')"

echo "== ② nodeport: 节点 IP + nodePort =="
chk "nodeport URL" '["http://10.0.0.10:30080/"]' "$(_run "$_gw_none" "$_rt_nohost" "$_svc_np" nodeport | _urls)"

echo "== ③ no HTTPRoute -> Gateway base =="
chk "Gateway base URL" '["http://10.0.0.100/"]' "$(_run "$_gw_addr" "$_rt_none" "$_svc_lb" metallb | _urls)"

echo "== ④ human 输出带模式标签 =="
chk "json mode=nodeport" "nodeport" "$(_run "$_gw_none" "$_rt_host" "$_svc_np" nodeport | python3 -c 'import json,sys; print(json.load(sys.stdin)["mode"])')"
chk_contains "MetalLB 标签" "CubeStack Web UI (MetalLB): http://10.0.0.100/" "$(_run_human "$_gw_addr" "$_rt_host" "$_svc_lb" metallb)"
chk_contains "NodePort 标签" "CubeStack Web UI (NodePort): http://10.0.0.10:30080/" "$(_run_human "$_gw_none" "$_rt_host" "$_svc_np" nodeport)"

echo "== ⑤ 过滤 API 路径(只保留 / 与 /cubestack) =="
chk "API 路径不打印" '["http://10.0.0.100/", "http://10.0.0.100/cubestack"]' "$(_run "$_gw_addr" "$_rt_multi" "$_svc_lb" metallb | _urls)"

echo "== ⑥ 公网 NodePort + 私有 ClusterIP: 不得把私有 ClusterIP 当 MetalLB =="
chk "只输出公网 NodePort URL" '["http://10.0.0.10:30080/"]' "$(_run "$_gw_pair" "$_rt_pair" "$_svc_pair" nodeport | _urls)"
_ui_url_out="$(_run_human "$_gw_pair" "$_rt_pair" "$_svc_pair" nodeport)"
chk_contains "NodePort 标签" "CubeStack Web UI (NodePort): http://10.0.0.10:30080/" "${_ui_url_out}"
chk_not_contains "不输出私有 ClusterIP" "10.233.54.28" "${_ui_url_out}"
chk_not_contains "不误标 MetalLB" "MetalLB" "${_ui_url_out}"

echo "== ⑦ LoadBalancer 已分配 nodePort 但无 ingress → 回退 NodePort =="
# 2026-10-23 CodeRabbit: Pending 的 LB Service 有 nodePort 却没有 ingress; 旧逻辑
# 只对 type==NodePort 收集 nodePort → pick_endpoints 拿不到任何端点、报"未发现"。
chk "metallb 模式回退 NodePort" '["http://10.0.0.10:30080/"]' \
    "$(_run "$_gw_none" "$_rt_nohost" "$_svc_lb_pending" metallb | _urls)"
chk "auto 模式回退 NodePort" '["http://10.0.0.10:30080/"]' \
    "$(_run "$_gw_none" "$_rt_nohost" "$_svc_lb_pending" "" | _urls)"
chk_contains "human 标签 NodePort" "CubeStack Web UI (NodePort): http://10.0.0.10:30080/" \
    "$(_run_human "$_gw_none" "$_rt_nohost" "$_svc_lb_pending" metallb)"

echo "== ⑧ Service 不可见时: 私有 Gateway 的 ClusterIP 不得当 MetalLB =="
# 2026-10-23 CodeRabbit: Service 查询失败/暂缺时 svc_type 为空; 旧逻辑把 Gateway
# status 地址一律当 lb → 私有网关的 ClusterIP(10.233.54.28)会被当成 MetalLB URL。
_svc_none='{"items":[]}'
chk "非私有 Gateway 仍保留状态地址回退" '["http://10.0.0.100/"]' \
    "$(_run "$_gw_addr" "$_rt_nohost" "$_svc_none" metallb | _urls)"
chk "私有 Gateway 的 ClusterIP 不输出" '[]' \
    "$(_run "$_gw_pair" "$_rt_pair" "$_svc_none" metallb | _urls)"

echo "== ⑨ TLS LoadBalancer 重定向: http listener Same + redirect route → 只输出 https:// =="
_gw_tls_redir='{"items":[{"metadata":{"name":"cubestack-gateway","namespace":"envoy-gateway-system"},"spec":{"listeners":[
 {"name":"http","protocol":"HTTP","port":80,"allowedRoutes":{"namespaces":{"from":"Same"}}},
 {"name":"https","protocol":"HTTPS","port":443,"allowedRoutes":{"namespaces":{"from":"All"}}}
]},"status":{"addresses":[]}}]}'
_gw_tls_direct='{"items":[{"metadata":{"name":"cubestack-gateway","namespace":"envoy-gateway-system"},"spec":{"listeners":[
 {"name":"http","protocol":"HTTP","port":80,"allowedRoutes":{"namespaces":{"from":"All"}}},
 {"name":"https","protocol":"HTTPS","port":443,"allowedRoutes":{"namespaces":{"from":"All"}}}
]},"status":{"addresses":[]}}]}'
_gw_tls_only='{"items":[{"metadata":{"name":"cubestack-gateway","namespace":"envoy-gateway-system"},"spec":{"listeners":[
 {"name":"https","protocol":"HTTPS","port":443,"allowedRoutes":{"namespaces":{"from":"All"}}}
]},"status":{"addresses":[]}}]}'
_svc_lb_tls='{"items":[{"metadata":{"name":"envoy-cubestack-gateway-abc","namespace":"envoy-gateway-system","labels":{"gateway.envoyproxy.io/owning-gateway-name":"cubestack-gateway","gateway.envoyproxy.io/owning-gateway-namespace":"envoy-gateway-system"}},"spec":{"type":"LoadBalancer","ports":[{"name":"http","port":80,"nodePort":30080},{"name":"https","port":443,"nodePort":30443}]},"status":{"loadBalancer":{"ingress":[{"ip":"10.0.0.100"}]}}}]}'
_svc_np_tls='{"items":[{"metadata":{"name":"envoy-cubestack-gateway-abc","namespace":"envoy-gateway-system","labels":{"gateway.envoyproxy.io/owning-gateway-name":"cubestack-gateway","gateway.envoyproxy.io/owning-gateway-namespace":"envoy-gateway-system"}},"spec":{"type":"NodePort","ports":[{"name":"http","port":80,"nodePort":30080},{"name":"https","port":443,"nodePort":30443}]},"status":{"loadBalancer":{}}}]}'
_svc_np_tls_min='{"items":[{"metadata":{"name":"envoy-cubestack-gateway-abc","namespace":"envoy-gateway-system","labels":{"gateway.envoyproxy.io/owning-gateway-name":"cubestack-gateway","gateway.envoyproxy.io/owning-gateway-namespace":"envoy-gateway-system"}},"spec":{"type":"NodePort","ports":[{"name":"http","port":80,"nodePort":30080}]},"status":{"loadBalancer":{}}}]}'
_rt_tls='{"items":[{"metadata":{"name":"cubestack-ui","namespace":"cubestack-system"},"spec":{"parentRefs":[{"name":"cubestack-gateway","namespace":"envoy-gateway-system"}],"rules":[{"matches":[{"path":{"type":"PathPrefix","value":"/"}}],"backendRefs":[{"name":"cubestack-ui","port":80}]}]}}]}'
_rt_tls_same_ns='{"items":[{"metadata":{"name":"cubestack-ui","namespace":"envoy-gateway-system"},"spec":{"parentRefs":[{"name":"cubestack-gateway","namespace":"envoy-gateway-system"}],"rules":[{"matches":[{"path":{"type":"PathPrefix","value":"/"}}],"backendRefs":[{"name":"cubestack-ui","port":80}]}]}}]}'
_rt_tls_sec_http='{"items":[{"metadata":{"name":"cubestack-ui","namespace":"cubestack-system"},"spec":{"parentRefs":[{"name":"cubestack-gateway","namespace":"envoy-gateway-system","sectionName":"http"}],"rules":[{"matches":[{"path":{"type":"PathPrefix","value":"/"}}],"backendRefs":[{"name":"cubestack-ui","port":80}]}]}}]}'
_rt_tls_sec_https='{"items":[{"metadata":{"name":"cubestack-ui","namespace":"cubestack-system"},"spec":{"parentRefs":[{"name":"cubestack-gateway","namespace":"envoy-gateway-system","sectionName":"https"}],"rules":[{"matches":[{"path":{"type":"PathPrefix","value":"/"}}],"backendRefs":[{"name":"cubestack-ui","port":80}]}]}}]}'
_rt_tls_redirect='{"metadata":{"name":"cubestack-gateway-http-redirect","namespace":"envoy-gateway-system"},"spec":{"parentRefs":[{"name":"cubestack-gateway","namespace":"envoy-gateway-system","sectionName":"http"}],"rules":[{"filters":[{"type":"RequestRedirect","requestRedirect":{"scheme":"https","port":30443,"statusCode":302}}],"matches":[{"path":{"type":"PathPrefix","value":"/"}}]}]}}'
_rt_tls_both='{"items":[{"metadata":{"name":"cubestack-ui","namespace":"cubestack-system"},"spec":{"parentRefs":[{"name":"cubestack-gateway","namespace":"envoy-gateway-system"}],"rules":[{"matches":[{"path":{"type":"PathPrefix","value":"/"}}],"backendRefs":[{"name":"cubestack-ui","port":80}]}]}},'"${_rt_tls_redirect}"']}'
_rt_tls_same_ns_both='{"items":[{"metadata":{"name":"cubestack-ui","namespace":"envoy-gateway-system"},"spec":{"parentRefs":[{"name":"cubestack-gateway","namespace":"envoy-gateway-system"}],"rules":[{"matches":[{"path":{"type":"PathPrefix","value":"/"}}],"backendRefs":[{"name":"cubestack-ui","port":80}]}]}},'"${_rt_tls_redirect}"']}'
chk "LB 重定向(跨 ns 路由)只输出 https" '["https://10.0.0.100/"]' \
    "$(_run "$_gw_tls_redir" "$_rt_tls_both" "$_svc_lb_tls" metallb | _urls)"
chk "LB 重定向(同 ns 路由也不挂 http 重定向 listener)" '["https://10.0.0.100/"]' \
    "$(_run "$_gw_tls_redir" "$_rt_tls_same_ns_both" "$_svc_lb_tls" metallb | _urls)"
chk "http listener Same + https(即使同 ns 且无 redirect route)只输出 https" '["https://10.0.0.100/"]' \
    "$(_run "$_gw_tls_redir" "$_rt_tls_same_ns" "$_svc_lb_tls" metallb | _urls)"
chk_contains "human 标签仍为 MetalLB" "CubeStack Web UI (MetalLB): https://10.0.0.100/" \
    "$(_run_human "$_gw_tls_redir" "$_rt_tls_both" "$_svc_lb_tls" metallb)"

echo "== ⑩ LB 直连 HTTPS(无重定向/仅 https listener; redirect off 时 http 仍可用) =="
chk "仅 https listener → https://VIP" '["https://10.0.0.100/"]' \
    "$(_run "$_gw_tls_only" "$_rt_tls" "$_svc_lb_tls" metallb | _urls)"
chk "redirect off(http All + https All)输出 http + https" '["http://10.0.0.100/", "https://10.0.0.100/"]' \
    "$(_run "$_gw_tls_direct" "$_rt_tls" "$_svc_lb_tls" metallb | _urls)"

echo "== ⑪ NodePort HTTPS(显式 redirectPort; 不再硬编码 listeners[0] 输出 http) =="
chk "NodePort TLS 重定向 → https + https nodePort" '["https://10.0.0.10:30443/"]' \
    "$(_run "$_gw_tls_redir" "$_rt_tls_both" "$_svc_np_tls" nodeport | _urls)"
# 显式 redirectPort 回退: Service 未列出 https nodePort 时用 redirect HTTPRoute 的 port
chk "显式 redirectPort 回退 HTTPS NodePort" '["https://10.0.0.10:30443/"]' \
    "$(_run "$_gw_tls_redir" "$_rt_tls_both" "$_svc_np_tls_min" nodeport | _urls)"
chk_contains "human NodePort https" "CubeStack Web UI (NodePort): https://10.0.0.10:30443/" \
    "$(_run_human "$_gw_tls_redir" "$_rt_tls_both" "$_svc_np_tls" nodeport)"

echo "== ⑫ 路由 parentRefs[].sectionName 绑定 =="
chk "sectionName=https(redirect off)只输出 https" '["https://10.0.0.100/"]' \
    "$(_run "$_gw_tls_direct" "$_rt_tls_sec_https" "$_svc_lb_tls" metallb | _urls)"
chk "sectionName=http(redirect off)只输出 http" '["http://10.0.0.100/"]' \
    "$(_run "$_gw_tls_direct" "$_rt_tls_sec_http" "$_svc_lb_tls" metallb | _urls)"
chk "NodePort sectionName=http 只输出 http nodePort" '["http://10.0.0.10:30080/"]' \
    "$(_run "$_gw_tls_direct" "$_rt_tls_sec_http" "$_svc_np_tls" nodeport | _urls)"

echo "== ⑬ Selector allowedRoutes 按 namespace labels 求值 =="
_gw_selector='{"items":[{"metadata":{"name":"cubestack-gateway","namespace":"envoy-gateway-system"},"spec":{"listeners":[
 {"name":"http","protocol":"HTTP","port":80,"allowedRoutes":{"namespaces":{"from":"Selector","selector":{"matchLabels":{"team":"ui"}}}}}
]},"status":{"addresses":[]}}]}'
_gw_selector_expr='{"items":[{"metadata":{"name":"cubestack-gateway","namespace":"envoy-gateway-system"},"spec":{"listeners":[
 {"name":"http","protocol":"HTTP","port":80,"allowedRoutes":{"namespaces":{"from":"Selector","selector":{"matchExpressions":[{"key":"team","operator":"In","values":["ui","portal"]}]}}}}
]},"status":{"addresses":[]}}]}'
_rt_ui_console='{"items":[{"metadata":{"name":"cubestack-ui","namespace":"ui-ns"},"spec":{"hostnames":["ui.example.com"],"parentRefs":[{"name":"cubestack-gateway","namespace":"envoy-gateway-system"}],"rules":[{"matches":[{"path":{"type":"PathPrefix","value":"/console"}}],"backendRefs":[{"name":"cubestack-ui","port":80}]}]}}]}'
_ns_ui_match='{"items":[{"metadata":{"name":"ui-ns","labels":{"team":"ui"}}},{"metadata":{"name":"envoy-gateway-system","labels":{}}}]}'
_ns_ui_other='{"items":[{"metadata":{"name":"ui-ns","labels":{"team":"other"}}},{"metadata":{"name":"envoy-gateway-system","labels":{}}}]}'
chk "Selector matchLabels 命中 → 跨 ns UI 路由保留 /console" '["http://10.0.0.100/console"]' \
    "$(_run "$_gw_selector" "$_rt_ui_console" "$_svc_lb_tls" metallb "$_ns_ui_match" | _urls)"
chk "Selector 命中保留 hostname hint" '["ui.example.com"]' \
    "$(_run "$_gw_selector" "$_rt_ui_console" "$_svc_lb_tls" metallb "$_ns_ui_match" | python3 -c 'import json,sys; print(json.dumps(json.load(sys.stdin)["entries"][0]["hostnames"]))')"
chk "Selector matchLabels 未命中 → 不输出 /console(回退 Gateway base)" '["http://10.0.0.100/"]' \
    "$(_run "$_gw_selector" "$_rt_ui_console" "$_svc_lb_tls" metallb "$_ns_ui_other" | _urls)"
chk "Selector matchExpressions In 命中" '["http://10.0.0.100/console"]' \
    "$(_run "$_gw_selector_expr" "$_rt_ui_console" "$_svc_lb_tls" metallb "$_ns_ui_match" | _urls)"

echo "== ⑭ Gateway 查询失败/缺失时保留 NodePort 回退 =="
# _get 查询失败时 gateways 为空; 合成 listener 为 http/80, 与 Service port=8080/name=web
# 不匹配; 仍应按 Service nodePort 直出(旧行为), 不能丢地址。
_gw_missing='{"items":[]}'
_rt_console_cs='{"items":[{"metadata":{"name":"cubestack-ui","namespace":"cubestack-system"},"spec":{"parentRefs":[{"name":"cubestack-gateway","namespace":"cubestack-system"}],"rules":[{"matches":[{"path":{"type":"PathPrefix","value":"/console"}}],"backendRefs":[{"name":"cubestack-ui","port":80}]}]}}]}'
_svc_np_web='{"items":[{"metadata":{"name":"web","namespace":"cubestack-system","labels":{"gateway.envoyproxy.io/owning-gateway-name":"cubestack-gateway","gateway.envoyproxy.io/owning-gateway-namespace":"cubestack-system"}},"spec":{"type":"NodePort","ports":[{"name":"web","port":8080,"nodePort":30080}]},"status":{"loadBalancer":{}}}]}'
chk "Gateway 缺失时按 Service nodePort 输出 /console" '["http://10.0.0.10:30080/console"]' \
    "$(_run "$_gw_missing" "$_rt_console_cs" "$_svc_np_web" nodeport | _urls)"

echo "== ⑮ 跨 ns redirect 显式 sectionName 仍须通过 attachment 校验 =="
_rt_ui_same_sec_http_obj='{"metadata":{"name":"cubestack-ui","namespace":"envoy-gateway-system"},"spec":{"hostnames":["ui.example.com"],"parentRefs":[{"name":"cubestack-gateway","namespace":"envoy-gateway-system","sectionName":"http"}],"rules":[{"matches":[{"path":{"type":"PathPrefix","value":"/console"}}],"backendRefs":[{"name":"cubestack-ui","port":80}]}]}}'
_rt_ui_same_sec_http='{"items":['"${_rt_ui_same_sec_http_obj}"']}'
_rt_redir_cross_ns='{"metadata":{"name":"cubestack-gateway-http-redirect","namespace":"other-ns"},"spec":{"parentRefs":[{"name":"cubestack-gateway","namespace":"envoy-gateway-system","sectionName":"http"}],"rules":[{"filters":[{"type":"RequestRedirect","requestRedirect":{"scheme":"https","port":30443,"statusCode":302}}],"matches":[{"path":{"type":"PathPrefix","value":"/"}}]}]}}'
_rt_same_sec_cross_redir='{"items":['"${_rt_ui_same_sec_http_obj}"','"${_rt_redir_cross_ns}"']}'
chk "跨 ns redirect 不应把 Same listener 标成 redirect-only" '["http://10.0.0.100/console"]' \
    "$(_run "$_gw_tls_redir" "$_rt_same_sec_cross_redir" "$_svc_lb_tls" metallb | _urls)"

echo "== ⑯ redirect 仅覆盖其它路径时不抑制 UI listener =="
_rt_ui_cs_console='{"metadata":{"name":"cubestack-ui","namespace":"cubestack-system"},"spec":{"hostnames":["ui.example.com"],"parentRefs":[{"name":"cubestack-gateway","namespace":"envoy-gateway-system"}],"rules":[{"matches":[{"path":{"type":"PathPrefix","value":"/console"}}],"backendRefs":[{"name":"cubestack-ui","port":80}]}]}}'
_rt_redir_old='{"metadata":{"name":"cubestack-gateway-http-redirect","namespace":"envoy-gateway-system"},"spec":{"parentRefs":[{"name":"cubestack-gateway","namespace":"envoy-gateway-system","sectionName":"http"}],"rules":[{"filters":[{"type":"RequestRedirect","requestRedirect":{"scheme":"https","port":30443,"statusCode":302}}],"matches":[{"path":{"type":"PathPrefix","value":"/old"}}]}]}}'
_rt_redir_old_combo='{"items":['"${_rt_ui_cs_console}"','"${_rt_redir_old}"']}'
chk "redirect /old 不影响 /console: http + https 都保留" '["http://10.0.0.100/console", "https://10.0.0.100/console"]' \
    "$(_run "$_gw_tls_direct" "$_rt_redir_old_combo" "$_svc_lb_tls" metallb | _urls)"
_rt_redir_root_combo='{"items":['"${_rt_ui_cs_console}"','"${_rt_tls_redirect}"']}'
chk "redirect / 覆盖 /console: 仍只输出 https" '["https://10.0.0.100/console"]' \
    "$(_run "$_gw_tls_direct" "$_rt_redir_root_combo" "$_svc_lb_tls" metallb | _urls)"

echo "== ⑰ 显式 sectionName=http 的同 ns UI 路由(无 redirect)保留 http =="
chk "同 ns 显式绑定 http 输出 /console 而非回退 base" '["http://10.0.0.100/console"]' \
    "$(_run "$_gw_tls_redir" "$_rt_ui_same_sec_http" "$_svc_lb_tls" metallb | _urls)"
chk "显式 http 保留 hostname hint" '["ui.example.com"]' \
    "$(_run "$_gw_tls_redir" "$_rt_ui_same_sec_http" "$_svc_lb_tls" metallb | python3 -c 'import json,sys; print(json.dumps(json.load(sys.stdin)["entries"][0]["hostnames"]))')"

echo "---------------------------------------------"
[ "${fail}" = "0" ] && { echo "✅ cubestack UI URL 发现回归通过"; exit 0; } || { echo "❌ cubestack UI URL 发现回归失败"; exit 1; }
