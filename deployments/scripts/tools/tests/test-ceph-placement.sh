#!/bin/bash
# ============================================================
# test-ceph-placement.sh — Ceph/Rook/CSI 在 cordon master 上的 placement 回归
#
# 背景(2026-10-27 节点池): master 会保持 Unschedulable=True; Ceph mon/osd/mgr/mds/rgw
#   以及 Rook operator / ceph-csi controller 必须容忍
#   node.kubernetes.io/unschedulable:NoSchedule, 否则重启/漂移会 Pending。
#   nodeplugin 必须仍能在所有节点(含 cordon master)运行。
#
# 覆盖:
#   ① 02_ceph.sh 的 _emit_placement: control-plane + unschedulable + ceph-storage nodeAffinity
#   ② CephFilesystem / CephObjectStore manifest 的 placement 含 unschedulable
#   ③ Rook operator patch 函数: deploy/rook-ceph-operator 加两类 toleration + master nodeSelector
#   ④ CSI Driver patch 函数: controllerPlugin 加两类 toleration + master nodeSelector;
#      nodePlugin 加 Exists toleration(全节点)
#
# 隔离: 从模块原样抽取函数, 用假 SSH 捕获命令; 不连集群。
# 用法: bash deployments/scripts/tools/tests/test-ceph-placement.sh
# ============================================================
set -uo pipefail
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../../.." && pwd)"
CEPH_MOD="${REPO_ROOT}/deployments/scripts/modules/03_addon/02_ceph.sh"
CSI_MOD="${REPO_ROOT}/deployments/scripts/modules/03_addon/03_ceph_csi.sh"
CEPHFS_MANIFEST="${REPO_ROOT}/deployments/cubestack-addon/rook/cephfs/01-cephfilesystem.yaml"
RGW_MANIFEST="${REPO_ROOT}/deployments/cubestack-addon/rook/rgw/01-cephobjectstore-s3-store.yaml"
EXT_CEPHFS_MANIFEST="${REPO_ROOT}/deployments/cubestack-addon/rook/external/03-cephfilesystem-external.yaml"
TMP="$(mktemp -d)"; trap 'rm -rf "${TMP}"' EXIT
fail=0
chk() { if [ "$2" = "$3" ]; then echo "  ok  $1"; else echo "  FAIL $1: 期望[$2] 实际[$3]"; fail=1; fi; }
chk_contains() { if [[ "$3" == *"$2"* ]]; then echo "  ok  $1"; else echo "  FAIL $1: 未包含 [$2]"; fail=1; fi; }

echo "== ① _emit_placement: control-plane + unschedulable + storage affinity =="
sed -n '/^    _emit_placement() {/,/^    }$/p' "${CEPH_MOD}" > "${TMP}/emit.sh"
if [ -s "${TMP}/emit.sh" ]; then
    out="$( ( set -u; LABEL_KEY=ceph-storage; CEPH_NODE_LABEL=ceph-storage=rook-ceph; . "${TMP}/emit.sh"; _emit_placement mon ) 2>&1 )"
    chk_contains "control-plane toleration" "node-role.kubernetes.io/control-plane" "${out}"
    chk_contains "unschedulable toleration" "node.kubernetes.io/unschedulable" "${out}"
    chk_contains "ceph-storage nodeAffinity" "key: ceph-storage" "${out}"
    chk_contains "storage label value" "- rook-ceph" "${out}"
else
    echo "  FAIL 无法抽取 _emit_placement"; fail=1
fi

echo "== ② CephFilesystem / CephObjectStore manifest =="
chk_contains "CephFilesystem unschedulable" "node.kubernetes.io/unschedulable" "$(cat "${CEPHFS_MANIFEST}")"
chk_contains "CephObjectStore unschedulable" "node.kubernetes.io/unschedulable" "$(cat "${RGW_MANIFEST}")"
chk_contains "external CephFilesystem unschedulable" "node.kubernetes.io/unschedulable" "$(cat "${EXT_CEPHFS_MANIFEST}")"

echo "== ③ Rook operator placement patch =="
if grep -q '^_patch_rook_operator_placement()' "${CEPH_MOD}"; then
    sed -n '/^_patch_rook_operator_placement() {/,/^}/p' "${CEPH_MOD}" > "${TMP}/rook_op.sh"
    : > "${TMP}/ssh-rook.log"
    ( set -u
        CEPH_NAMESPACE=rook-ceph K="kubectl --kubeconfig=/etc/kubernetes/admin.conf"
        FAKE_SSH_LOG="${TMP}/ssh-rook.log"
        warn() { echo "WARN $*"; }
        ok() { echo "OK $*"; }
        say() { echo "$*"; }
        SSH() { printf '%s\n' "$*" >> "${FAKE_SSH_LOG}"; return 0; }
        . "${TMP}/rook_op.sh"
        _patch_rook_operator_placement
    ) >/dev/null 2>&1
    log="$(cat "${TMP}/ssh-rook.log")"
    chk_contains "patch deploy rook-ceph-operator" "patch deploy rook-ceph-operator" "${log}"
    chk_contains "operator control-plane toleration" "node-role.kubernetes.io/control-plane" "${log}"
    chk_contains "operator unschedulable toleration" "node.kubernetes.io/unschedulable" "${log}"
    chk_contains "operator master nodeSelector" 'nodeSelector' "${log}"
else
    echo "  FAIL 缺少 _patch_rook_operator_placement"; fail=1
fi

echo "== ④ CSI Driver placement patch =="
if grep -q '^_patch_csi_driver_placement()' "${CSI_MOD}"; then
    sed -n '/^_patch_csi_driver_placement() {/,/^}/p' "${CSI_MOD}" > "${TMP}/csi_drv.sh"
    : > "${TMP}/ssh-csi.log"
    ( set -u
        CEPH_NAMESPACE=rook-ceph K="kubectl --kubeconfig=/etc/kubernetes/admin.conf"
        FAKE_SSH_LOG="${TMP}/ssh-csi.log"
        warn() { echo "WARN $*"; }
        ok() { echo "OK $*"; }
        say() { echo "$*"; }
        SSH() { printf '%s\n' "$*" >> "${FAKE_SSH_LOG}"; return 0; }
        . "${TMP}/csi_drv.sh"
        _patch_csi_driver_placement
    ) >/dev/null 2>&1
    log="$(cat "${TMP}/ssh-csi.log")"
    chk_contains "ceph-csi-controller-manager patch" "ceph-csi-controller-manager" "${log}"
    chk_contains "patch rbd driver" "rook-ceph.rbd.csi.ceph.com" "${log}"
    chk_contains "patch cephfs driver" "rook-ceph.cephfs.csi.ceph.com" "${log}"
    chk_contains "controllerPlugin" "controllerPlugin" "${log}"
    chk_contains "controller nodeAffinity" "nodeAffinity" "${log}"
    chk_contains "nodePlugin" "nodePlugin" "${log}"
    chk_contains "controller control-plane toleration" "node-role.kubernetes.io/control-plane" "${log}"
    chk_contains "controller unschedulable toleration" "node.kubernetes.io/unschedulable" "${log}"
    chk_contains "nodeplugin Exists toleration" '"operator":"Exists"' "${log}"
else
    echo "  FAIL 缺少 _patch_csi_driver_placement"; fail=1
fi

echo "== ⑤ 存量 daemon Deployment 补丁(mon/mgr/osd + mds/rgw) =="
if grep -q '^_patch_ceph_daemon_placement()' "${CEPH_MOD}"; then
    chk_contains "补 mon/mgr/osd" "rook-ceph-(mon|mgr|osd)" "$(cat "${CEPH_MOD}")"
    chk_contains "daemon unschedulable" "node.kubernetes.io/unschedulable" "$(sed -n '/^_patch_ceph_daemon_placement() {/,/^}/p' "${CEPH_MOD}")"
else
    echo "  FAIL 缺少 _patch_ceph_daemon_placement"; fail=1
fi
if grep -q '^_patch_cephfs_rgw_placement()' "${CSI_MOD}"; then
    chk_contains "补 mds/rgw" "rook-ceph-(mds|rgw)" "$(cat "${CSI_MOD}")"
    chk_contains "mds/rgw unschedulable" "node.kubernetes.io/unschedulable" "$(sed -n '/^_patch_cephfs_rgw_placement() {/,/^}/p' "${CSI_MOD}")"
else
    echo "  FAIL 缺少 _patch_cephfs_rgw_placement"; fail=1
fi

echo "== ⑥ CSI provisioner(ctrlplugin)副本按 master 数自动计算(2026-12-07 实机 135) =="
# 背景: rook CSI provisioner 默认 2 副本, 而 controllerPlugin placement 钉 control-plane +
# required anti-affinity —— "1 master + N worker" 集群里 2 副本数学上不可调度 ⇒ 永久
# 1/2 Pending(rook issue #9552 同类)。权威修复: csi.ceph.io Driver CR
# spec.controllerPlugin.replicas(实测 135: patch 后 ctrlplugin 1/1, Pending 清零);
# Driver CR 不可用时退回 operator env ROOK_CSI_PROVISIONER_REPLICAS。
# 已显式配置 replicas 时**不覆盖**(显式优先)。
if grep -q '^_patch_rook_csi_provisioner_replicas()' "${CEPH_MOD}"; then
    sed -n '/^_patch_rook_csi_provisioner_replicas() {/,/^}/p' "${CEPH_MOD}" > "${TMP}/csi_rep.sh"
    run_csi_rep() {  # <stdin: NODES + 可选 SSH 覆盖> → stdout ok/say; ssh 日志 TMP/ssh-rep.log
        : > "${TMP}/ssh-rep.log"
        ( set -u
            CEPH_NAMESPACE=rook-ceph K="kubectl --kubeconfig=/etc/kubernetes/admin.conf"
            FAKE_SSH_LOG="${TMP}/ssh-rep.log"
            warn() { echo "WARN $*"; }
            ok() { echo "OK $*"; }
            say() { echo "SAY $*"; }
            node_parse() { IFS=, read -r NODE_ROLE NODE_HOSTNAME NODE_IP _rest <<<"$1"; }
            SSH() { printf '%s\n' "$*" >> "${FAKE_SSH_LOG}"; return 0; }
            eval "$(cat)"    # 注入调用方 NODES / SSH 覆盖
            . "${TMP}/csi_rep.sh"
            _patch_rook_csi_provisioner_replicas
        ) 2>/dev/null
    }
    # ① 1 master + 1 worker → Driver CR replicas=1 + deploy scale=1
    #    桩: get driver(无 replicas)→ 空; get deploy(replicas)→ 2(旧值, 触发 scale)
    out="$(run_csi_rep <<'IN'
export NODES=("master,m1,10.0.0.1,u,-" "worker,w1,10.0.0.2,u,-")
SSH() {
    case "$*" in
        *get\ deploy*jsonpath*) echo "2" ;;
        *) return 0 ;; esac
}
IN
)"
    log="$(cat "${TMP}/ssh-rep.log")"
    chk_contains "① patch Driver CR cephfs(ok 消息)" "Driver rook-ceph.cephfs.csi.ceph.com controllerPlugin.replicas" "${out}"
    chk_contains "① patch Driver CR rbd(ok 消息)" "Driver rook-ceph.rbd.csi.ceph.com controllerPlugin.replicas" "${out}"
    chk_contains "① replicas=1(单 master)" "replicas → 1" "${out}"
    chk_contains "① deploy scale 兜底" "scale → 1" "${out}"
    # ② 3 master → replicas=2(封顶)
    out="$(run_csi_rep <<'IN'
export NODES=("master,m1,10.0.0.1,u,-" "master,m2,10.0.0.2,u,-" "master,m3,10.0.0.3,u,-")
IN
)"
    chk_contains "② 3 master: replicas=2(封顶)" "replicas → 2" "${out}"
    # ③ 已显式配置(replicas=2 ≠ 目标 1)→ say 不覆盖, 且不 patch/scale
    out="$(run_csi_rep <<'IN'
export NODES=("master,m1,10.0.0.1,u,-" "worker,w1,10.0.0.2,u,-")
SSH() {
    case "$*" in
        *get\ driver*jsonpath*) echo "2" ;;
        *get\ deploy*jsonpath*) echo "2" ;;
        *) return 0 ;; esac
}
IN
)"
    chk "③ 显式配置: 不 patch Driver" "0" "$(printf '%s' "${out}" | command grep -c 'controllerPlugin.replicas →' || true)"
    chk "③ 显式配置: 不 scale deploy" "0" "$(printf '%s' "${out}" | command grep -c 'scale →' || true)"
    chk "③ 提示已显式配置" "2" "$(printf '%s' "${out}" | command grep -c '已显式配置')"
    # ④ env 兜底路径存在(Driver CR patch 失败时用 ROOK_CSI_PROVISIONER_REPLICAS)
    chk_contains "④ env 兜底路径存在" 'ROOK_CSI_PROVISIONER_REPLICAS' "$(awk '/^_patch_rook_csi_provisioner_replicas\(\) \{/,/^\}$/' "${CEPH_MOD}")"
else
    echo "  FAIL 缺少 _patch_rook_csi_provisioner_replicas"; fail=1
fi

echo ""
if [ "${fail}" = "0" ]; then
    echo "✅ test-ceph-placement: 全部通过"
else
    echo "❌ test-ceph-placement: 存在失败项"
fi
exit "${fail}"
