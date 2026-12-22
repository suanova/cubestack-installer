#!/bin/bash
# test-vm-nmstate.sh — nmstate PR: merged manifest + pin + module contract + opt-in
set -uo pipefail
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../../.." && pwd)"
TMP="$(mktemp -d)"; trap 'rm -rf "${TMP}"' EXIT
fail=0
chk_contains() { if [[ "$3" == *"$2"* ]]; then echo "  ok  $1"; else echo "  FAIL $1: 未包含 [$2]"; fail=1; fi; }
plan_has() { printf '%s\n' "$2" | sed -n 's/^.*本次执行模块: //p' | tr ' ' '\n' | grep -qx "$1"; }

MAN="${REPO_ROOT}/deployments/cubestack-addon/nmstate/nmstate.yaml"
MOD="${REPO_ROOT}/deployments/scripts/modules/03_addon/19_nmstate.sh"
[ -f "${MAN}" ] && echo "  ok  merged nmstate.yaml" || { echo "  FAIL missing ${MAN}"; fail=1; }
chk_contains "namespace" "kind: Namespace" "$(cat "${MAN}")"
chk_contains "NMState CRD" "nmstates.nmstate.io" "$(cat "${MAN}")"
chk_contains "operator image" "kubernetes-nmstate-operator:v0.87.0" "$(cat "${MAN}")"
chk_contains "handler image" "kubernetes-nmstate-handler:v0.87.0" "$(cat "${MAN}")"
chk_contains "TOGGLE 只认子开关" "TOGGLE: NMSTATE_ENABLED" "$(cat "${MOD}")"
chk_contains "模块守卫只认子开关" 'NMSTATE_ENABLED:-false}" = "true" ] ||' "$(cat "${MOD}")"
chk_contains "merged manifest used" "nmstate.yaml" "$(cat "${MOD}")"
chk_contains "base NMSTATE version" "NMSTATE_VERSION: v0.87.0" "$(cat "${REPO_ROOT}/versions/base.yaml")"
chk_contains "base operator pin" "kubernetes-nmstate-operator" "$(cat "${REPO_ROOT}/versions/base.yaml")"
chk_contains "base handler pin" "kubernetes-nmstate-handler" "$(cat "${REPO_ROOT}/versions/base.yaml")"
chk_contains "module offline dir nmstate" "offline-files/nmstate" "$(cat "${MOD}")"
chk_contains "base nmstate offline dir" "dest: offline-files/nmstate" "$(cat "${REPO_ROOT}/versions/base.yaml")"
chk_contains "group" "vm-host-net:" "$(cat "${REPO_ROOT}/versions/groups.yaml")"

# nmstate operator Deployment(非 DaemonSet)默认钉到 master; NMState CR 的
# infraNodeSelector/infraTolerations 让 webhook/metrics/console-plugin Deployment 同样落
# master, 同时 handler DaemonSet 的 nodeSelector 仍指向 VM 宿主标签。
if python3 - "${MAN}" <<'PY'
import sys, yaml
docs = [d for d in yaml.safe_load_all(open(sys.argv[1])) if isinstance(d, dict)]
deps = [d for d in docs
        if d.get("kind") == "Deployment"
        and d.get("metadata", {}).get("name") == "nmstate-operator"]
assert len(deps) == 1, f"expected 1 nmstate operator Deployment, got {len(deps)}"
ps = deps[0]["spec"]["template"]["spec"]
assert ps.get("nodeSelector") == {"node-role.kubernetes.io/control-plane": ""}, (
    f"unexpected nodeSelector: {ps.get('nodeSelector')}")
tols = ps.get("tolerations") or []
for key in ("node-role.kubernetes.io/control-plane",
            "node-role.kubernetes.io/master",
            "node.kubernetes.io/unschedulable"):
    assert any(t.get("key") == key and t.get("operator") == "Exists"
               and t.get("effect") == "NoSchedule" for t in tols), f"missing toleration {key}"
PY
then echo "  ok  nmstate operator Deployment 默认 master placement"; else echo "  FAIL nmstate operator Deployment 未按 master placement"; fail=1; fi
chk_contains "NMState CR infraNodeSelector" "infraNodeSelector:" "$(cat "${MOD}")"
chk_contains "NMState CR infra control-plane selector" 'node-role.kubernetes.io/control-plane: ""' "$(cat "${MOD}")"
chk_contains "NMState CR infraTolerations" "infraTolerations:" "$(cat "${MOD}")"
chk_contains "NMState CR infra unschedulable toleration" "node.kubernetes.io/unschedulable" "$(cat "${MOD}")"
chk_contains "NMState CR handler nodeSelector kept" 'VM_HOST_LABEL_KEY:-cubestack.io/vm-host' "$(cat "${MOD}")"

CONF="${TMP}/cluster.conf"
cat > "${CONF}" <<'EOF'
NODES=("master,m1,192.0.2.1,root,-")
SSH_DEFAULT_PASSWORD=dummy
CEPH_MODE=none
METAX_GPU_ENABLED=false
NVIDIA_GPU_OPERATOR_ENABLED=false
T_HEAD_PPU_ENABLED=false
MULTUS_ENABLED=true
NETSHOOT_ENABLED=false
EOF
run() { CLUSTER_CONF="${CONF}" LOG_VERBOSE=0 bash "${REPO_ROOT}/deployments/scripts/deploy-cluster.sh" "$@" 2>&1; }
out="$(run --list)"
if plan_has nmstate "$out"; then echo "  FAIL 默认计划不应含 nmstate"; fail=1; else echo "  ok  默认关闭"; fi
cat >> "${CONF}" <<'EOF'
VM_SUPPORT_ENABLED=true
EOF
out="$(run --list)"
if plan_has nmstate "$out"; then echo "  ok  opt-in 后进入计划"; else echo "  FAIL opt-in 后缺 nmstate"; fail=1; fi

exit "${fail}"
