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
