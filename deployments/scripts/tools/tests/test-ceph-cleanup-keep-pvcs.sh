#!/bin/bash
# ============================================================
# test-ceph-cleanup-keep-pvcs.sh — --keep-pvcs 必须真正保住 PVC(2026-12-12 实机事故)
# 背景:
#   容器 a 破坏性演练执行 `ceph-cleanup.sh --stop-consumers --keep-pvcs`,结果 Redis
#   (cephfs-ephemeral, Delete) 子卷被 purge、PG PVC 被删。根因: KEEP_PVCS 只跳过脚本
#   自己的 `kubectl delete pvc`,但 sweep 仍删除持有 Ceph 卷的 CR(CNPG Cluster /
#   RedisReplication / Prometheus / Perses),各 operator 在 CR 删除时级联删除 PVC。
# 覆盖:
#   ① 静态围栏: keep 模式有 PVC 保护函数/孤儿化/STS Retain,且 sweep 在 keep 下不输出 delcr;
#   ② 行为: sweep Python 在 keep=1 时输出 scale(StatefulSet)/pausecr,不输出 delcr;
#      keep=0 时仍输出 delcr(保持原销毁语义);
#   ③ 行为: _protect_ceph_pvcs_for_keep 对 Bound ceph PVC 发 ownerReferences:null +
#      keep-pvcs 注解,对拥有该 PVC 的 STS 发 persistentVolumeClaimRetentionPolicy=Retain。
# 用法: bash deployments/scripts/tools/tests/test-ceph-cleanup-keep-pvcs.sh
# ============================================================
set -uo pipefail
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../../.." && pwd)"
CLEANUP="${MODULE_UNDER_TEST:-${REPO_ROOT}/deployments/scripts/tools/k8s/ceph-cleanup.sh}"
TMP="$(mktemp -d)"; trap 'rm -rf "${TMP}"' EXIT
fail=0
chk_contains() { if grep -qF -- "$2" "$3" 2>/dev/null; then echo "  ok  $1"; else echo "  FAIL $1: [$3] 未包含 [$2]"; fail=1; fi; }
chk_not_contains() { if grep -qF -- "$2" "$3" 2>/dev/null; then echo "  FAIL $1: [$3] 不应包含 [$2]"; fail=1; else echo "  ok  $1"; fi; }
chk() { if [ "$2" = "$3" ]; then echo "  ok  $1"; else echo "  FAIL $1: 期望[$2] 实际[$3]"; fail=1; fi; }

echo "== ① 静态围栏 =="
chk_contains "keep-pvcs PVC 保护函数" "_protect_ceph_pvcs_for_keep" "${CLEANUP}"
chk_contains "keep 模式在 sweep 前调用保护" 'if [ "${KEEP_PVCS:-0}" = "1" ]; then' "${CLEANUP}"
chk_contains "PVC 孤儿化(去 ownerReferences)" '"ownerReferences": None' "${CLEANUP}"
chk_contains "PVC 保护注解" "cubestack.io/keep-pvcs-protected" "${CLEANUP}"
chk_contains "记录原始 ownerReferences" "cubestack.io/original-owner-refs" "${CLEANUP}"
chk_contains "恢复命令 --restore-pvc-owners" "restore-pvc-owners" "${CLEANUP}"
chk_contains "恢复函数实现" "restore_pvc_owners()" "${CLEANUP}"
chk_contains "恢复用当前 CR uid 重写" 'r["uid"] = uid' "${CLEANUP}"
chk_contains "STS 回收策略 Retain" '\"persistentVolumeClaimRetentionPolicy\":{\"whenDeleted\":\"Retain\",\"whenScaled\":\"Retain\"}' "${CLEANUP}"
chk_contains "sweep 读取 KEEP_PVCS" 'sys.argv[5] == "1"' "${CLEANUP}"
chk_contains "其它 CR keep 下 pausecr" 'print("pausecr' "${CLEANUP}"
chk_contains "CNPG 暂停注解" "cnpg.io/reconciliationLoopDisabled=true" "${CLEANUP}"
chk_contains "pausecr 处理分支" 'pausecr)' "${CLEANUP}"
chk_contains "循环读取 4 个动作参数" 'read -r _act _a1 _a2 _a3 _a4' "${CLEANUP}"

# 抽取 sweep Python(从 `_acts="$(python3 -` 到其后第一个 PYEOF)
_s=$(grep -n '_acts="\$(python3 - ' "${CLEANUP}" | head -1 | cut -d: -f1)
_e=$(awk -v s="${_s:-0}" 'NR>s && /^PYEOF$/{print NR; exit}' "${CLEANUP}")
chk "sweep 块可定位" "1" "$([ -n "${_s:-}" ] && [ -n "${_e:-}" ] && echo 1 || echo 0)"
sed -n "$((_s + 1)),$((_e - 1))p" "${CLEANUP}" > "${TMP}/sweep.py"

echo "== ② sweep 行为: keep=1 不删 CR, keep=0 保持销毁 =="
cat > "${TMP}/pvc.json" <<'EOF'
{"items":[
 {"metadata":{"namespace":"cuberouter","name":"cuberouter-postgres-1"},"spec":{"storageClassName":"ceph-rbd-durable"},"status":{"phase":"Bound"}},
 {"metadata":{"namespace":"cuberouter","name":"cuberouter-redis-cuberouter-redis-0"},"spec":{"storageClassName":"cephfs-ephemeral"},"status":{"phase":"Bound"}},
 {"metadata":{"namespace":"ns","name":"others"},"spec":{"storageClassName":"local-path"},"status":{"phase":"Bound"}}
]}
EOF
cat > "${TMP}/pods.json" <<'EOF'
{"items":[
 {"metadata":{"namespace":"cuberouter","name":"cuberouter-postgres-1","ownerReferences":[{"kind":"Cluster","name":"cuberouter-postgres"}]},"spec":{"volumes":[{"persistentVolumeClaim":{"claimName":"cuberouter-postgres-1"}}]},"status":{"phase":"Running"}},
 {"metadata":{"namespace":"cuberouter","name":"cuberouter-redis-0","ownerReferences":[{"kind":"StatefulSet","name":"cuberouter-redis"}]},"spec":{"volumes":[{"persistentVolumeClaim":{"claimName":"cuberouter-redis-cuberouter-redis-0"}}]},"status":{"phase":"Running"}}
]}
EOF
printf '{"items":[]}\n' > "${TMP}/rs.json"
cat > "${TMP}/sts.json" <<'EOF'
{"items":[
 {"metadata":{"namespace":"cuberouter","name":"cuberouter-redis","ownerReferences":[{"kind":"RedisReplication","name":"cuberouter-redis"}]},"spec":{"replicas":3}}
]}
EOF
python3 "${TMP}/sweep.py" "${TMP}/pvc.json" "${TMP}/pods.json" "${TMP}/rs.json" "${TMP}/sts.json" 1 > "${TMP}/keep.acts" 2>&1
python3 "${TMP}/sweep.py" "${TMP}/pvc.json" "${TMP}/pods.json" "${TMP}/rs.json" "${TMP}/sts.json" 0 > "${TMP}/nok.acts" 2>&1
chk_contains "keep: STS 改 scale" "$(printf 'scale\tcuberouter\tStatefulSet\tcuberouter-redis')" "${TMP}/keep.acts"
chk_contains "keep: CNPG 改 pausecr" "$(printf 'pausecr\tcuberouter\tcluster\tcuberouter-postgres\tcuberouter-postgres-1')" "${TMP}/keep.acts"
chk_not_contains "keep: 不 delcr" 'delcr' "${TMP}/keep.acts"
chk_contains "non-keep: 仍 delcr redisreplication" "$(printf 'delcr\tcuberouter\tredisreplication\tcuberouter-redis')" "${TMP}/nok.acts"
chk_contains "non-keep: 仍 delcr cluster" "$(printf 'delcr\tcuberouter\tcluster\tcuberouter-postgres')" "${TMP}/nok.acts"

echo "== ③ _protect_ceph_pvcs_for_keep 行为 =="
awk '/^_protect_ceph_pvcs_for_keep\(\) \{/{f=1} f{print} f&&/^\}$/{exit}' "${CLEANUP}" > "${TMP}/protect.sh"
chk "protect 函数已抽取" "1" "$([ -s "${TMP}/protect.sh" ] && echo 1 || echo 0)"
cat > "${TMP}/pvc2.json" <<'EOF'
{"items":[
 {"metadata":{"namespace":"cuberouter","name":"cuberouter-postgres-1"},"spec":{"storageClassName":"ceph-rbd-durable"},"status":{"phase":"Bound"}},
 {"metadata":{"namespace":"cuberouter","name":"cuberouter-redis-cuberouter-redis-0"},"spec":{"storageClassName":"cephfs-ephemeral"},"status":{"phase":"Bound"}},
 {"metadata":{"namespace":"cuberouter","name":"pending-ceph"},"spec":{"storageClassName":"ceph-rbd-durable"},"status":{"phase":"Pending"}}
]}
EOF
cat > "${TMP}/sts2.json" <<'EOF'
{"items":[
 {"metadata":{"namespace":"cuberouter","name":"cuberouter-redis"},"spec":{"replicas":3,"volumeClaimTemplates":[{"metadata":{"name":"cuberouter-redis"}}]}},
 {"metadata":{"namespace":"cuberouter","name":"unrelated"},"spec":{"replicas":3,"volumeClaimTemplates":[{"metadata":{"name":"foo"}}]}}
]}
EOF
: > "${TMP}/protect.log"
(
    set +u
    K="kubectl"
    say() { :; }
    warn() { :; }
    err() { :; }
    ok()  { :; }
    SSH_N() {
        case "$*" in
            *"get pvc -A -o json"*) cat "${TMP}/pvc2.json" ;;
            *"get sts -A -o json"*) cat "${TMP}/sts2.json" ;;
            *" patch "*) printf '%s\n' "$*" >> "${TMP}/protect.log" ;;
        esac
        return 0
    }
    eval "$(cat "${TMP}/protect.sh")"
    _protect_ceph_pvcs_for_keep
)
chk_contains "Bound PG PVC 孤儿化" "patch pvc cuberouter-postgres-1 --type=merge -p '{\"metadata\":{\"ownerReferences\":null" "${TMP}/protect.log"
chk_contains "Bound PG PVC 记录原 owner" "cubestack.io/original-owner-refs" "${TMP}/protect.log"
chk_contains "Bound PG PVC 保护注解" "cubestack.io/keep-pvcs-protected" "${TMP}/protect.log"
chk_contains "Bound Redis PVC 被保护" "patch pvc cuberouter-redis-cuberouter-redis-0" "${TMP}/protect.log"
chk_not_contains "Pending PVC 不处理" "pending-ceph" "${TMP}/protect.log"
chk_contains "拥有 PVC 的 STS 置 Retain" 'patch sts cuberouter-redis --type=merge -p '\''{"spec":{"persistentVolumeClaimRetentionPolicy":{"whenDeleted":"Retain","whenScaled":"Retain"}}}'\''' "${TMP}/protect.log"
chk_not_contains "无关 STS 不处理" "patch sts unrelated" "${TMP}/protect.log"

echo "== ④ fail-closed: PVC 查询失败必须拒绝继续 =="
(
    set +u
    K="kubectl"
    say() { :; }
    warn() { :; }
    err() { :; }
    ok()  { :; }
    SSH_N() { case "$*" in *"get pvc -A -o json"*) return 1 ;; *) return 0 ;; esac; }
    eval "$(cat "${TMP}/protect.sh")"
    _protect_ceph_pvcs_for_keep
    echo "rc=$?"
) > "${TMP}/failclosed.out" 2>&1
chk_contains "PVC 查询失败 → 返回非零(不进入 sweep)" "rc=1" "${TMP}/failclosed.out"

echo "== ⑤ restore_pvc_owners: 按注解还原 ownerReferences(用当前 CR uid 重写) =="
awk '/^restore_pvc_owners\(\) \{/{f=1} f{print} f&&/^\}$/{exit}' "${CLEANUP}" > "${TMP}/restore.sh"
chk "restore 函数已抽取" "1" "$([ -s "${TMP}/restore.sh" ] && echo 1 || echo 0)"
# fake kubectl: 返回当前 Cluster uid(供 PYEOF3 子进程调用)
mkdir -p "${TMP}/bin"
cat > "${TMP}/bin/kubectl" <<'FAKE'
#!/bin/bash
printf 'NEW-UID-1234'
FAKE
chmod +x "${TMP}/bin/kubectl"
cat > "${TMP}/pvc3.json" <<'EOF'
{"items":[
 {"metadata":{"namespace":"cuberouter","name":"cuberouter-postgres-1",
   "annotations":{"cubestack.io/keep-pvcs-protected":"2026-12-13T00:00:00Z",
                  "cubestack.io/original-owner-refs":"[{\"apiVersion\":\"postgresql.cnpg.io/v1\",\"kind\":\"Cluster\",\"name\":\"cuberouter-postgres\",\"uid\":\"OLD-UID\",\"controller\":true}]"}}},
 {"metadata":{"namespace":"cuberouter","name":"plain-pvc"}}
]}
EOF
: > "${TMP}/restore.log"
(
    set +u
    K="kubectl"
    say() { :; }
    warn() { :; }
    err() { :; }
    ok() { :; }
    SSH_N() {
        case "$*" in
            *"get pvc -A -o json"*) cat "${TMP}/pvc3.json" ;;
            # uid 查询: 实际传参形如 `kubectl -n cuberouter get cluster cuberouter-postgres -o jsonpath=...`
            # (jsonpath 在引号外) —— 只对 get 返回 uid, patch/annotate 记录到日志。
            *" get "*) printf 'NEW-UID-1234' ;;
            *) printf '%s\n' "$*" >> "${TMP}/restore.log" ;;
        esac
        return 0
    }
    eval "$(cat "${TMP}/restore.sh")"
    PATH="${TMP}/bin:${PATH}"
    export PATH
    restore_pvc_owners
    echo "rc=$?"
) > "${TMP}/restore.out" 2>&1
chk_contains "restore 返回 0" "rc=0" "${TMP}/restore.out"
chk_contains "还原 ownerReferences 且 uid 重写为当前 CR" 'patch pvc cuberouter-postgres-1 --type=merge -p '"'"'{"metadata":{"ownerReferences":[{"apiVersion":"postgresql.cnpg.io/v1","kind":"Cluster","name":"cuberouter-postgres","uid":"NEW-UID-1234","controller":true}]}}'"'"'' "${TMP}/restore.log"
chk_contains "清除 keep-pvcs 注解" "annotate pvc cuberouter-postgres-1 cubestack.io/keep-pvcs-protected- cubestack.io/original-owner-refs-" "${TMP}/restore.log"
chk_not_contains "无注解 PVC 不处理" "plain-pvc" "${TMP}/restore.log"

echo ""
if [ "${fail}" = "0" ]; then
    echo "✅ test-ceph-cleanup-keep-pvcs: 全部通过"
else
    echo "❌ test-ceph-cleanup-keep-pvcs: 存在失败项"
fi
exit "${fail}"
