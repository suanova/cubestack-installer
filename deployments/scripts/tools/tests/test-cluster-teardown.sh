#!/bin/bash
# 桩式测试: 优雅覆盖链路 —— ① 登记合并(纯函数) ② 登记写回(假 SSH) ③ 引擎拆序/降级/离线 dry-run(Task 9 扩展)
#   ④ 引擎 --uninstall 离线 dry-run ⑤ 消费者停机↔恢复契约(注解标记驱动, 2026-10-13 CodeRabbit 修订)
#   ⑦ deploy-cluster 异常退出兜底接线(静态围栏; 2026-10-13 CodeRabbit 修订)
# 隔离手段(与 test-sync-api-entry.sh 同风格):
#   ① CLUSTER_CONF 指向临时配置(load_config 只读它, 不碰真 cluster.conf)
#   ② init_remote_kubectl 之后用假 SSH 覆盖(记录调用; get cm → $FAKE_CM; apply -f - → 存 $FAKE_APPLY)
#   ③ 引擎用 CUBESTACK_TEARDOWN_TEST_INVENTORY 夹具 JSON 走离线路径(不连任何集群)
#   ⑤ 假 deploy/rs 状态机(FAKE_DEPLOY_REPLICAS=对象存在+副本数; FAKE_DEPLOY_ANNO=登记注解)
set -uo pipefail
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../../.." && pwd)"
ENGINE="${REPO_ROOT}/deployments/scripts/tools/k8s/cluster-teardown.sh"
TMP="$(mktemp -d)"; trap 'rm -rf "${TMP}"' EXIT
fail=0
chk() { if [ "$2" = "$3" ]; then echo "  ok  $1"; else echo "  FAIL $1: 期望[$2] 实际[$3]"; fail=1; fi; }
jget() { python3 -c "import json,sys;d=json.loads(sys.argv[1]);print($2)" "$1"; }

# 桩配置(最小 NODES; 其余 load_config 走默认)
cat > "${TMP}/cluster.conf" <<'EOF'
NODES=("master,m1,10.0.0.1,ubuntu,p" "master,m2,10.0.0.2,ubuntu,p" "worker,w1,10.0.0.11,ubuntu,w")
EOF

# libfn: source lib-common + load_config + init_remote_kubectl(先), 再覆盖假 SSH(后, 防被 init 覆盖);
#         stdin 原样透传给 eval 的表达式(可写 `printf ... | _record_merge_json key`)
libfn() {  # libfn <表达式>
    (
        export CLUSTER_CONF="${TMP}/cluster.conf"
        set +u
        source "${REPO_ROOT}/deployments/scripts/lib-common.sh" >/dev/null 2>&1
        load_config >/dev/null 2>&1
        init_remote_kubectl >/dev/null 2>&1 || true
        SSH() {
            printf '%s\n' "$*" >> "${FAKE_LOG:-/dev/null}" 2>/dev/null || true
            case "$*" in
                *"get cm"*) [ -n "${FAKE_CM:-}" ] && [ -f "${FAKE_CM}" ] && cat "${FAKE_CM}"; return 0 ;;
                *"apply -f -"*) [ -n "${FAKE_APPLY:-}" ] && cat > "${FAKE_APPLY}"; return 0 ;;
                # ⑤ 用: 假 deploy/rs 状态机 —— 副本数文件=对象存在; 注解文件=已登记标记
                *"get deploy "*|*"get rs "*)
                    if [ ! -f "${FAKE_DEPLOY_REPLICAS:-/nonexistent}" ]; then
                        return 1     # 模拟 NotFound(helper 侧已 2>/dev/null 吞错)
                    fi
                    case "$*" in
                        *".spec.replicas"*) cat "${FAKE_DEPLOY_REPLICAS}" ;;
                        *"index .metadata.annotations"*)
                            if [ -f "${FAKE_DEPLOY_ANNO:-/nonexistent}" ]; then cat "${FAKE_DEPLOY_ANNO}"; else echo "<no value>"; fi ;;
                    esac
                    return 0 ;;
                *"annotate "*"pre-stop-replicas-"*) rm -f "${FAKE_DEPLOY_ANNO:-/nonexistent}"; return 0 ;;
                *"annotate "*)
                    printf '%s' "$(printf '%s\n' "$*" | sed -E 's/.*pre-stop-replicas=([0-9]+).*/\1/')" > "${FAKE_DEPLOY_ANNO:-/dev/null}"
                    return 0 ;;
            esac
            return 0
        }
        eval "$1"
    )
}

# ============================================================
echo "== ① 登记合并(纯函数 _record_merge_json) =="
J1="$(libfn 'printf "%s" "{\"schema\":1,\"components\":[]}" | _record_merge_json metallb')"
chk "① 新组件 seq=1" "1" "$(jget "${J1}" 'd["components"][0]["seq"]')"
chk "① key 正确" "metallb" "$(jget "${J1}" 'd["components"][0]["key"]')"
chk "① status=done" "done" "$(jget "${J1}" 'd["components"][0]["status"]')"

J2="$(printf '%s' "${J1}" | libfn '_record_merge_json ceph')"
chk "① 第二组件 seq=2" "2" "$(jget "${J2}" 'next(c["seq"] for c in d["components"] if c["key"]=="ceph")')"

J3="$(printf '%s' "${J2}" | libfn '_record_merge_json metallb')"
chk "① 重跑不改变首装序(metallb 仍 1)" "1" "$(jget "${J3}" 'next(c["seq"] for c in d["components"] if c["key"]=="metallb")')"
chk "① 重跑不追加重复条目" "2" "$(jget "${J3}" 'len(d["components"])')"

J4="$(printf '%s' 'not-json-at-all' | libfn '_record_merge_json netshoot')"
chk "① 坏 JSON 容错(重建空登记)" "1" "$(jget "${J4}" 'd["components"][0]["seq"]')"
chk "① 坏 JSON 容错 key" "netshoot" "$(jget "${J4}" 'd["components"][0]["key"]')"

echo "== ② 登记写回(record_installed_component + 假 SSH) =="
FAKE_APPLY="${TMP}/apply1.json" libfn 'record_installed_component github_registry' >/dev/null
chk "② apply 收到 ConfigMap" "ConfigMap" "$(jget "$(cat "${TMP}/apply1.json")" 'd["kind"]')"
chk "② CM 名" "cubestack-install-record" "$(jget "$(cat "${TMP}/apply1.json")" 'd["metadata"]["name"]')"
chk "② CM ns" "kube-system" "$(jget "$(cat "${TMP}/apply1.json")" 'd["metadata"]["namespace"]')"
chk "② record.json 内含组件" "github_registry" \
    "$(jget "$(cat "${TMP}/apply1.json")" 'json.loads(d["data"]["record.json"])["components"][0]["key"]')"
# installing 状态: 新安装可在首次变更前写意图(中断后卸载凭该登记识别归属)
FAKE_APPLY="${TMP}/apply-intent.json" libfn 'record_installed_component sriov_passthrough installing' >/dev/null
chk "② installing 状态写入" "installing" \
    "$(jget "$(cat "${TMP}/apply-intent.json")" 'json.loads(d["data"]["record.json"])["components"][0]["status"]')"
FAKE_CM="${TMP}/apply-intent.json" FAKE_APPLY="${TMP}/apply-intent2.json" \
    libfn 'record_installed_component sriov_passthrough' >/dev/null
chk "② 完成时更新为 done 且归并同一条目" "done:1" \
    "$(jget "$(cat "${TMP}/apply-intent2.json")" 'json.loads(d["data"]["record.json"])["components"][0]["status"]'):$(jget "$(cat "${TMP}/apply-intent2.json")" 'len(json.loads(d["data"]["record.json"])["components"])')"

# 已有 CM(含旧登记) → 合并保留旧 seq
cat > "${TMP}/cm.json" <<EOF
{"apiVersion":"v1","kind":"ConfigMap","metadata":{"name":"cubestack-install-record","namespace":"kube-system"},
 "data":{"record.json":"{\"schema\":1,\"components\":[{\"key\":\"metallb\",\"seq\":1,\"status\":\"done\"}]}"}}
EOF
FAKE_CM="${TMP}/cm.json" FAKE_APPLY="${TMP}/apply2.json" libfn 'record_installed_component ceph' >/dev/null
chk "② 合并后 metallb seq 保持" "1" \
    "$(jget "$(cat "${TMP}/apply2.json")" 'next(c["seq"] for c in json.loads(d["data"]["record.json"])["components"] if c["key"]=="metallb")')"
chk "② 合并后 ceph seq=2" "2" \
    "$(jget "$(cat "${TMP}/apply2.json")" 'next(c["seq"] for c in json.loads(d["data"]["record.json"])["components"] if c["key"]=="ceph")')"

echo "== ③ 引擎拆序(夹具登记; 离线) =="
INV="${TMP}/inv.json"
cat > "${INV}" <<'EOF'
{"schema":1,"components":[
 {"key":"metallb","seq":1,"status":"done"},
 {"key":"k8s_registry","seq":2,"status":"done"},
 {"key":"ceph","seq":3,"status":"done"},
 {"key":"multus","seq":5,"status":"done"},
 {"key":"nvidia_gpu_operator","seq":9,"status":"done"}
]}
EOF
ORDER="$(CLUSTER_CONF="${TMP}/cluster.conf" CUBESTACK_TEARDOWN_TEST_INVENTORY="${INV}" bash "${ENGINE}" --list --raw 2>/dev/null)"
chk "③ ceph 压轴(最后一行)" "ceph" "$(printf '%s\n' "${ORDER}" | tail -1 | cut -f1)"
chk "③ 登记 seq 降序生效(旧名 nvidia_gpu_operator→nvidia_gpu, 在 ceph 前)" "nvidia_gpu" "$(printf '%s\n' "${ORDER}" | sed -n '1p' | cut -f1)"
chk "③ 旧名登记归一后来源=record" "record" "$(printf '%s\n' "${ORDER}" | awk -F'\t' '$1=="nvidia_gpu"{print $2}')"
chk "③ 登记 seq 降序判别(multus seq5 先于 registry seq2)" "1" "$(printf '%s\n' "${ORDER}" | awk -F'\t' '
  { n++; if ($1=="multus") a=n; if ($1=="k8s_registry") b=n }
  END { print (a>0 && b>0 && a<b) ? 1 : 0 }')"
chk "③ metallb 无 UNINSTALL → 不进拆序" "0" "$(printf '%s\n' "${ORDER}" | cut -f1 | grep -cx 'metallb')"
chk "③ ceph_csi 有 UNINSTALL → 进拆序" "1" "$(printf '%s\n' "${ORDER}" | cut -f1 | grep -cx 'ceph_csi')"
chk "③ 探测降级组(netshoot)在登记组之后" "1" "$(printf '%s\n' "${ORDER}" | awk -F'\t' '
  { n++; if ($1=="nvidia_gpu") a=n; if ($1=="netshoot") b=n }
  END { print (a>0 && b>0 && b>a) ? 1 : 0 }')"
chk "③ netshoot 来源=probe" "probe" "$(printf '%s\n' "${ORDER}" | awk -F'\t' '$1=="netshoot"{print $2}')"

echo "== ④ 引擎离线 dry-run(--uninstall + 夹具 → 只打印不执行) =="
OUT4="$(CLUSTER_CONF="${TMP}/cluster.conf" CUBESTACK_TEARDOWN_TEST_INVENTORY="${INV}" bash "${ENGINE}" --uninstall 2>&1)"
RC4=$?
chk "④ 退出码 0" "0" "${RC4}"
chk "④ 提示测试钩子" "1" "$(printf '%s' "${OUT4}" | grep -c '测试钩子生效' || true)"
chk "④ 未实际执行组件(无 ▶ 卸载 行)" "0" "$(printf '%s' "${OUT4}" | grep -c '▶ 卸载' || true)"

echo "== ⑤ 消费者停机↔恢复契约(注解标记驱动; 2026-10-13 CodeRabbit 修订) =="
# 契约: 停机方 scale 0 前 stop_mark_replicas 登记原副本数(仅首次); 恢复方 stop_restore_replicas
# 只恢复带注解对象到记录值并清注解; 无注解 = 从未停机 → 不动(旧实现无条件 replicas=1)。
SRC="${REPO_ROOT}/deployments/scripts"
DREP="${TMP}/deploy_replicas"; DANNO="${TMP}/deploy_anno"; DLOG="${TMP}/deploy.log"
# ⑤a 停机登记: 原副本数=3 → 注解=3(非硬编码 1)
printf '3' > "${DREP}"; rm -f "${DANNO}"; : > "${DLOG}"
FAKE_DEPLOY_REPLICAS="${DREP}" FAKE_DEPLOY_ANNO="${DANNO}" FAKE_LOG="${DLOG}" \
    libfn 'stop_mark_replicas deploy cubestack-system cubestack-operator' >/dev/null
chk "⑤a 停机前登记原副本数 3(非硬编码 1)" "3" "$(cat "${DANNO}" 2>/dev/null)"
# ⑤b 重复停机(此刻副本已被 scale 0): 不得把恢复目标覆盖成 0
printf '0' > "${DREP}"
FAKE_DEPLOY_REPLICAS="${DREP}" FAKE_DEPLOY_ANNO="${DANNO}" FAKE_LOG="${DLOG}" \
    libfn 'stop_mark_replicas deploy cubestack-system cubestack-operator' >/dev/null
chk "⑤b 重复停机不覆盖登记值" "3" "$(cat "${DANNO}" 2>/dev/null)"
# ⑤c 恢复: 按登记值恢复 + ⑤d 清除注解(供下一轮重新登记)
: > "${DLOG}"
FAKE_DEPLOY_REPLICAS="${DREP}" FAKE_DEPLOY_ANNO="${DANNO}" FAKE_LOG="${DLOG}" \
    libfn 'stop_restore_replicas deploy cubestack-system cubestack-operator' >/dev/null
chk "⑤c 恢复按登记值 scale --replicas=3" "1" "$(grep -c 'scale deploy cubestack-operator --replicas=3' "${DLOG}")"
chk "⑤d 恢复后清除注解" "0" "$( [ -f "${DANNO}" ] && echo 1 || echo 0 )"
# ⑤e 无注解(本轮从未停机) → 一律不动(CodeRabbit 主诉场景; 旧实现会压回 1)
printf '1' > "${DREP}"; rm -f "${DANNO}"; : > "${DLOG}"
FAKE_DEPLOY_REPLICAS="${DREP}" FAKE_DEPLOY_ANNO="${DANNO}" FAKE_LOG="${DLOG}" \
    libfn 'stop_restore_replicas deploy cubestack-system cubestack-operator' >/dev/null
chk "⑤e 无标记不动(无任何 scale 调用)" "0" "$(grep -c 'scale ' "${DLOG}")"
# ⑤f 对象不存在(NotFound) → 登记/恢复均静默跳过(rs 与 deploy 同路径)
rm -f "${DREP}"; : > "${DLOG}"
FAKE_DEPLOY_REPLICAS="${DREP}" FAKE_DEPLOY_ANNO="${DANNO}" FAKE_LOG="${DLOG}" \
    libfn 'stop_mark_replicas rs kube-system registry; stop_restore_replicas rs kube-system registry' >/dev/null
chk "⑤f 对象不存在 → 无注解/无 scale" "0" "$(grep -cE 'annotate |scale ' "${DLOG}")"
# ⑤g~⑤k 静态围栏(防回退): 停机点先登记; registry 全链走 rs; 7.9 无硬编码 replicas=1
chk "⑤g 02_ceph.sh 7.9 已无硬编码 --replicas=1" "0" "$(grep -c -- '--replicas=1' "${SRC}/modules/03_addon/02_ceph.sh")"
chk "⑤h ceph-cleanup: operator 登记先于 scale 0" "1" "$(awk '
  /stop_mark_replicas deploy/ { a=NR } /scale deploy .* --replicas=0/ { b=NR }
  END { print (a>0 && b>0 && a<b) ? 1 : 0 }' "${SRC}/tools/k8s/ceph-cleanup.sh")"
chk "⑤i ceph-cleanup: registry 走 rs 且登记先于 scale 0" "1" "$(awk '
  /stop_mark_replicas rs kube-system registry/ { a=NR } /scale rs registry --replicas=0/ { b=NR }
  END { print (a>0 && b>0 && a<b) ? 1 : 0 }' "${SRC}/tools/k8s/ceph-cleanup.sh")"
chk "⑤j 05_k8s_registry: registry 走 rs 且登记先于 scale 0" "1" "$(awk '
  /stop_mark_replicas rs kube-system registry/ { a=NR } /scale rs registry --replicas=0/ { b=NR }
  END { print (a>0 && b>0 && a<b) ? 1 : 0 }' "${SRC}/modules/03_addon/05_k8s_registry.sh")"
# ⑤j2~⑤j4 2026-10-23 CodeRabbit: 就绪探测/节点 mirror 必须用配置的 registry 端点,
#   不能固定 FIRST_MASTER/API_IP(显式 REGISTRY_IP 指向其他节点时会探错/拉错地址)。
chk "⑤j2 registry 就绪探测用 REGISTRY_DIRECT" "1" \
    "$(grep -cF '_base="http://${REGISTRY_DIRECT' "${SRC}/modules/03_addon/05_k8s_registry.sh")"
chk "⑤j3 扩容新节点 mirror 用 REGISTRY_IP(回退 API_IP)" "1" \
    "$(grep -cF '_np_mirror="http://${REGISTRY_IP:-${API_IP}}' "${SRC}/modules/02_k8s/07_k8s_scale.sh")"
chk "⑤j4 节点 mirror 生成用 REGISTRY_IP(回退 FIRST_MASTER)" "1" \
    "$(grep -cF '_NP_MIRROR="http://${REGISTRY_IP:-${FIRST_MASTER}}' "${SRC}/tools/lb/deploy-registry.sh")"
chk "⑤k 三处代码行不再操作不存在的 deploy registry" "0" \
    "$(cat "${SRC}/tools/k8s/ceph-cleanup.sh" "${SRC}/modules/03_addon/05_k8s_registry.sh" "${SRC}/modules/03_addon/02_ceph.sh" \
       | awk '!/^[[:space:]]*#/ && /deploy registry/' | wc -l)"
chk "⑤l 扫荡保留已 scale 0 的裸 RS(replicas==0 跳过 delrs)" "1" \
    "$(grep -cF 'elif ((_rsob.get("spec") or {}).get("replicas", 1) == 0):' "${SRC}/tools/k8s/ceph-cleanup.sh")"
chk "⑤m Ceph 清理依赖 CR 清单完整(SubVolumeGroup/ObjectStoreUser/FS/ObjectStore/...)" "1" \
    "$(grep -cF '_DEP_CRS="cephfilesystemsubvolumegroup cephobjectstoreuser cephfilesystem cephobjectstore cephblockpool cephnfs cephrbdmirror"' "${SRC}/tools/k8s/ceph-cleanup.sh")"
chk "⑤m2 两处删除循环都从统一清单派生" "2" \
    "$(grep -cF 'for _cr in ${_DEP_CRS}' "${SRC}/tools/k8s/ceph-cleanup.sh")"
chk "⑤n FS/ObjectStore 删除先于 CephCluster 删除" "1" \
    "$(awk '/_DEP_CRS="cephfilesystemsubvolumegroup/{a=NR} /delete cephcluster rook-ceph --wait=false/{b=NR} END{print (a>0&&b>0&&a<b)?1:0}' "${SRC}/tools/k8s/ceph-cleanup.sh")"
chk "⑤o 破坏性删除也清受保护 registry PVC" "1" \
    "$(grep -cF 'delete pvc registry-pvc' "${SRC}/tools/k8s/ceph-cleanup.sh")"
chk "⑤o ceph 卸载单独放宽超时(CEPH_TEARDOWN_TIMEOUT)" "2" \
    "$(grep -c 'CEPH_TEARDOWN_TIMEOUT' "${ENGINE}")"
chk "⑤p ceph-cleanup 等待 CephCluster 删除 900s" "1" \
    "$(grep -c 'seq 1 180' "${SRC}/tools/k8s/ceph-cleanup.sh")"
chk "⑤q CephCluster finalizer 死锁兜底(清 finalizer/删旧守护)" "1" \
    "$(grep -c '强制删除 CephCluster' "${SRC}/tools/k8s/ceph-cleanup.sh")"
# ⑤r-⑤x 2026-10-19 实机根因: PVC 删除循环里的 SSH 吞掉管道剩余行, 只删第一个 PVC →
#   storage-perses-0 残留 Bound+PV, Rook 永远 waiting for csi volume attachments。
chk "⑤r PVC 动作先收集再读 here-string(不再 pipe|while)" "1" \
    "$(grep -cF '_pvc_actions="$(SSH' "${SRC}/tools/k8s/ceph-cleanup.sh")"
chk "⑤s PVC 删除走 SSH_N(本地 stdin=/dev/null, 不吞循环行)" "1" \
    "$(grep -cF 'SSH_N "${K} -n ${_pvc%/*} delete pvc ${_pvc#*/} --wait=false' "${SRC}/tools/k8s/ceph-cleanup.sh")"
chk "⑤t while-read 循环内远端调用一律 SSH_N(不读取循环 stdin)" "0" \
    "$(awk '!/^[[:space:]]*#/ && /while[[:space:]].*read/ {loop=1; next} loop && /^[[:space:]]*done/ {loop=0} loop && !/^[[:space:]]*#/ && /(^|[^_A-Za-z0-9])SSH / && !/patch-file=\/dev\/stdin/ {print NR": "$0}' "${SRC}/tools/k8s/ceph-cleanup.sh" | wc -l)"
chk "⑤t2 本地 stdin 重定向只出现在 SSH_N 包装器(引号内 </dev/null 无效)" "1" \
    "$(awk '!/^[[:space:]]*#/ && /<\/dev\/null/ {n++} END{print n+0}' "${SRC}/tools/k8s/ceph-cleanup.sh")"
chk "⑤u 删 PVC 后等待 ceph PVC/PV 消失" "1" \
    "$(grep -cF 'wait_ceph_volumes_gone 120 0' "${SRC}/tools/k8s/ceph-cleanup.sh")"
chk "⑤v 删 registry PVC 后等待全部 ceph 卷消失" "1" \
    "$(grep -cF 'wait_ceph_volumes_gone 120 1' "${SRC}/tools/k8s/ceph-cleanup.sh")"
chk "⑤w 等待卷清理先于删 rbd nodeplugin" "1" \
    "$(awk '/wait_ceph_volumes_gone 120 0/{a=NR} /delete ds rook-ceph.rbd.csi.ceph.com-nodeplugin/{b=NR} END{print (a>0&&b>0&&a<b)?1:0}' "${SRC}/tools/k8s/ceph-cleanup.sh")"
chk "⑤x 超时兜底清 ceph PV finalizer 后强删" "1" \
    "$(grep -cF 'patch pv ${_pv}' "${SRC}/tools/k8s/ceph-cleanup.sh")"
# 2026-11-22 实机: PVC 只 delete --wait=false 不够 —— pvc-protection finalizer 不会自愈,
#   PVC 永远 Terminating → VolumeAttachment 不消失 → 拒绝删 nodeplugin → 内核 rbd 残留,
#   下次 kubespray 的 Ansible LVM facts(vgs) 扫到旧 rbd 永久 D 态。强制清理必须摘 PVC finalizer。
chk "⑤x2 超时兜底清 ceph PVC finalizer 后强删" "1" \
    "$(grep -cF 'patch pvc ${_p#*/}' "${SRC}/tools/k8s/ceph-cleanup.sh")"
# 2026-10-19 实机: Ceph 0 OSD/不可达时依赖 CR 的 finalizer 卡死, Rook 拒绝删 CephCluster。
chk "⑤y 依赖 CR 未终结时清 finalizer 强删" "1" \
    "$(grep -cF '依赖 CR 未在 120s 内终结' "${SRC}/tools/k8s/ceph-cleanup.sh")"
chk "⑤z 强删依赖 CR 先于删 CephCluster" "1" \
    "$(awk '/依赖 CR 未在 120s 内终结/{a=NR} /delete cephcluster rook-ceph --wait=false/{b=NR} END { print (a>0 && b>0 && a<b) ? 1 : 0 }' "${SRC}/tools/k8s/ceph-cleanup.sh")"
# 2026-10-27 #73: 强删只处理第一条(</dev/null 写在引号内=远端重定向), 且删完不做后置校验 →
#   残留依赖让 Rook 拒绝删 CephCluster, 空等 900s。修复: SSH_N + 残留重试 3 轮 + 未收敛中止。
chk "⑤z2 强删依赖 CR 后置校验: 残留→重试→中止(不进入 900s 等待)" "1" \
    "$(grep -cF '依赖 CR 强删 3 轮后仍有残留' "${SRC}/tools/k8s/ceph-cleanup.sh")"
chk "⑤z3 后置校验先于删 CephCluster" "1" \
    "$(awk '/依赖 CR 强删 3 轮后仍有残留/{a=NR} /delete cephcluster rook-ceph --wait=false/{b=NR} END{print (a>0&&b>0&&a<b)?1:0}' "${SRC}/tools/k8s/ceph-cleanup.sh")"
chk "⑤z4 强删依赖 CR 有界重试(3 轮)" "1" \
    "$(grep -cF '第 ${_dep_try}/3 轮' "${SRC}/tools/k8s/ceph-cleanup.sh")"
# ⑤aa 行为回归(2026-10-27 #73): 从真实文件提取强删 while-read 循环, 桩 SSH 模拟"默认读取并
#   转发本地 stdin" —— 旧写法(</dev/null 在引号内)只执行第一条; SSH_N 修复后两条都要执行。
DEPLOOP="${TMP}/dep_loop.sh"; DEPLOG="${TMP}/dep_loop.log"
awk '/while IFS= read -r _obj; do/ {f=1} f {print} f && /done <<< "\$\{_objs\}"/ {exit}' \
    "${SRC}/tools/k8s/ceph-cleanup.sh" > "${DEPLOOP}"
cat > "${TMP}/dep_harness.sh" <<'EOF'
#!/bin/bash
set -euo pipefail
K="kubectl"
CEPH_NAMESPACE="rook-ceph"
_dep_try=1
say() { :; }
SSH() {   # 真实 ssh 默认读并转发本地 stdin; 非 tty 时模拟吞掉 here-string
    if [ ! -t 0 ]; then cat >/dev/null; fi
    printf '%s\n' "$*" >> "${DEPLOG}"
}
SSH_N() { SSH "$@" </dev/null; }   # 被测文件中的包装器(本地 stdin=/dev/null)
_objs=$'cephfilesystem.ceph.rook.io/cubestack-ext-fs\ncephfilesystem.ceph.rook.io/durable'
source "${DEPLOOP}"
EOF
: > "${DEPLOG}"
DEPLOG="${DEPLOG}" DEPLOOP="${DEPLOOP}" bash "${TMP}/dep_harness.sh"
chk "⑤aa 强删循环执行全部对象(不止第一条)" "2" \
    "$(grep -c 'delete cephfilesystem' "${DEPLOG}" || true)"
chk "⑤aa 两个对象都发出删除(cubestack-ext-fs/durable)" "1" \
    "$(grep -qF 'cubestack-ext-fs' "${DEPLOG}" && grep -qF 'durable' "${DEPLOG}" && echo 1 || echo 0)"
# ⑤ab 行为回归(2026-11-22): 强清 PVC 循环必须对**每个**残留 PVC 都执行 delete + finalizer patch,
#   不能被管道/SSH 吞掉 here-string 剩余行(否则只处理第一条, PVC 仍 Terminating)。
PVCLOOP="${TMP}/pvc_loop.sh"; PVCLOG="${TMP}/pvc_loop.log"
awk '/while IFS= read -r _p; do/ {f=1} f {print} f && /done <<< "\$\{_left_pvc\}"/ {exit}' \
    "${SRC}/tools/k8s/ceph-cleanup.sh" > "${PVCLOOP}"
cat > "${TMP}/pvc_harness.sh" <<'EOF'
#!/bin/bash
set -euo pipefail
K="kubectl"
SSH() {   # 真实 ssh 会读并转发本地 stdin; 非 tty 时模拟吞掉 here-string
    if [ ! -t 0 ]; then cat >/dev/null; fi
    printf '%s\n' "$*" >> "${PVCLOG}"
}
SSH_N() { SSH "$@" </dev/null; }
_left_pvc=$'ns-a/pvc-one\nns-b/pvc-two\nns-c/pvc-three'
source "${PVCLOOP}"
EOF
: > "${PVCLOG}"
PVCLOG="${PVCLOG}" PVCLOOP="${PVCLOOP}" bash "${TMP}/pvc_harness.sh"
chk "⑤ab 强清 PVC 循环: 3 个 PVC 都 delete" "3" "$(grep -c 'delete pvc' "${PVCLOG}" || true)"
chk "⑤ab 强清 PVC 循环: 3 个 PVC 都清 finalizer" "3" "$(grep -c 'patch pvc' "${PVCLOG}" || true)"
chk "⑤ab 强清 PVC 循环: 最后一个 PVC 未被吞" "1" \
    "$(grep -qF 'pvc-three' "${PVCLOG}" && echo 1 || echo 0)"
# ⑤m/⑤n 扫荡 python 行为夹具(从 ceph-cleanup.sh 提取首个 heredoc, 喂合成清单):
#   裸 RS replicas=0(刚优雅停机, pod 尚在终结)→ 无动作; replicas=1 → delrs 原语义保留
SWEEPPY="${TMP}/sweep.py"
awk 'f && /^PYEOF/ {exit} /<<.PYEOF./ {f=1; next} f {print}' "${SRC}/tools/k8s/ceph-cleanup.sh" > "${SWEEPPY}"
cat > "${TMP}/f_pvc.json" <<'EOF'
{"items":[{"metadata":{"namespace":"kube-system","name":"registry-pvc"},"spec":{"storageClassName":"ceph-block"},"status":{"phase":"Bound"}}]}
EOF
cat > "${TMP}/f_pods.json" <<'EOF'
{"items":[{"metadata":{"namespace":"kube-system","name":"registry-abc",
  "ownerReferences":[{"kind":"ReplicaSet","name":"registry"}]},
  "status":{"phase":"Running"},
  "spec":{"volumes":[{"persistentVolumeClaim":{"claimName":"registry-pvc"}}]}}]}
EOF
printf '%s' '{"items":[{"metadata":{"namespace":"kube-system","name":"registry"},"spec":{"replicas":0}}]}' > "${TMP}/f_rs0.json"
printf '%s' '{"items":[{"metadata":{"namespace":"kube-system","name":"registry"},"spec":{"replicas":1}}]}' > "${TMP}/f_rs1.json"
printf '%s' '{"items":[]}' > "${TMP}/f_sts.json"
A5_0="$(python3 "${SWEEPPY}" "${TMP}/f_pvc.json" "${TMP}/f_pods.json" "${TMP}/f_rs0.json" "${TMP}/f_sts.json" 2>/dev/null)"
A5_1="$(python3 "${SWEEPPY}" "${TMP}/f_pvc.json" "${TMP}/f_pods.json" "${TMP}/f_rs1.json" "${TMP}/f_sts.json" 2>/dev/null)"
chk "⑤m 扫荡: 已停机裸 RS → 保留不动" "" "${A5_0}"
chk "⑤n 扫荡: 运行中裸 RS → delrs(原语义不变)" "$(printf 'delrs\tkube-system\tregistry\t')" "${A5_1}"
# ⑤o 消费者清单单一来源: stop_restore_known_consumers(7.9 与 deploy-cluster 失败兜底共用)整组恢复
printf '1' > "${DREP}"; printf '3' > "${DANNO}"; : > "${DLOG}"
FAKE_DEPLOY_REPLICAS="${DREP}" FAKE_DEPLOY_ANNO="${DANNO}" FAKE_LOG="${DLOG}" \
    libfn 'stop_restore_known_consumers' >/dev/null
chk "⑤o 整组恢复: operator 按标记恢复(=3)" "1" "$(grep -c 'scale deploy cubestack-operator --replicas=3' "${DLOG}")"
chk "⑤o 整组恢复: registry 无标记自动跳过" "0" "$(grep -c 'scale rs registry' "${DLOG}")"

echo "== ⑦ deploy-cluster 异常退出兜底(2026-10-13 CodeRabbit; 消费者不停在 0) =="
# 失败/中断路径: EXIT 钩子(仅非 0 退出 + 计划含 ceph/k8s_deploy)按停机标记契约整组恢复;
# 成功路径不改行为(7.9 已恢复清标 → 钩子 no-op)。
DC="${REPO_ROOT}/deployments/scripts/deploy-cluster.sh"
MODCEPH="${REPO_ROOT}/deployments/scripts/modules/03_addon/02_ceph.sh"
chk "⑦a EXIT 钩子已接线(定义+trap 共 2 处)" "2" "$(grep -c '_restore_marked_consumers_on_fail' "${DC}")"
chk "⑦b 计划门: 仅 ceph/k8s_deploy 计划挂钩子" "5" "$(grep -cE '_has_ceph_step|_has_k8s_step' "${DC}")"
chk "⑦c 仅非 0 退出执行(成功路径零改动)" "1" "$(grep -cF '[ "${_rc}" = "0" ] && return 0' "${DC}")"
chk "⑦d 挂点晚于只读退出(--list/--list-steps 不挂钩)" "1" "$(awk '
  /LIST_STEPS}/ { a=NR } /trap .*_restore_marked_consumers_on_fail/ { b=NR }
  END { print (a>0 && b>0 && a<b) ? 1 : 0 }' "${DC}")"
chk "⑦e 成功路径 7.9 与兜底共用同一函数(注释+调用)" "2" "$(grep -c 'stop_restore_known_consumers' "${MODCEPH}")"
chk "⑦f lib-common 提供共享恢复函数" "1" "$(grep -c '^stop_restore_known_consumers() {' "${REPO_ROOT}/deployments/scripts/lib-common.sh")"
chk "⑦g INT/TERM 转发接线(EXIT trap 在 Ctrl-C/kill 下可靠)" "2" "$(grep -cE "trap 'exit 1(30|43)' (INT|TERM)" "${DC}")"

echo "== ⑧ ceph-rbd-cleanup 洁净度报告: 查询失败≠清零(2026-10-13 CodeRabbit) =="
# 裸 ssh shim(脚本节点操作用裸 ssh)三态: .1 有映射但**收尾查询失败**; .2 全程不可达;
# .11 正常无映射。断言: 失败节点报"状态未知"、不出现"全部清零"/误导性"内核态清零"、
# .2 不被误报"无 rbd 映射"、未知节点计入总账清单。
RBDTOOL="${REPO_ROOT}/deployments/scripts/tools/k8s/ceph-rbd-cleanup.sh"
R8="${TMP}/shim_rbd"; mkdir -p "${R8}"
cat > "${R8}/ssh" <<'EOF'
#!/bin/bash
_args="$*"
# ⚠ 最长前缀优先: *@10.0.0.1* 会前缀撞上 @10.0.0.11(夹具经典坑, 实测踩过), .11 必须最先判
case "${_args}" in
    *@10.0.0.11*) _ip=10.0.0.11 ;;
    *@10.0.0.2*)  _ip=10.0.0.2 ;;
    *@10.0.0.1*)  _ip=10.0.0.1 ;;
    *)            _ip="" ;;
esac
case "${_args}" in
    *"test -f /etc/kubernetes/admin.conf"*) exit 0 ;;
esac
[ "${_ip}" = "10.0.0.2" ] && [ "${SHIM_REACHABLE2:-0}" != "1" ] && exit 255   # .2 默认模拟不可达
case "${_args}" in
    *"holders"*) exit 1 ;;                     # _rbd_device_busy: 确认设备空闲
    *"for d in /sys/bus/rbd/devices"*)         # list_maps: .1 有一个可清映射
        [ "${_ip}" = "10.0.0.1" ] && printf '0 testimg rbd\n'
        exit 0 ;;
    *"wc -l"*)                                 # 收尾查询: .1 由 SHIM_LEFT1 控制(fail=SSH失败)
        if [ "${_ip}" = "10.0.0.1" ]; then
            case "${SHIM_LEFT1:-fail}" in
                fail) exit 255 ;;
                *) printf '%s\n' "${SHIM_LEFT1}"; exit 0 ;;
            esac
        fi
        printf '0\n'; exit 0 ;;
    *"mount | grep"*) printf 'no\n'; exit 0 ;;
esac
exit 0
EOF
chmod +x "${R8}/ssh"
_run_rbd() {   # <SHIM_LEFT1> → stdout
    SHIM_LEFT1="$1" CLUSTER_CONF="${TMP}/cluster.conf" KUBECONFIG="/nonexistent/nope" \
        PATH="${R8}:${PATH}" bash "${RBDTOOL}" 2>&1
}
OUT8="$(_run_rbd fail)"
chk "⑧a 有未知节点时不再宣称'全部清零'" "0" "$(printf '%s' "${OUT8}" | grep -c '全部节点内核 rbd 侧已清零' || true)"
chk "⑧b 收尾查询失败(.1)+全程不可达(.2)各报'状态未知'" "2" "$(printf '%s' "${OUT8}" | grep -c '状态未知' || true)"
chk "⑧c .2 不被误报'无 rbd 映射'" "0" "$(printf '%s' "${OUT8}" | grep -c '10.0.0.2: 无 rbd 映射' || true)"
chk "⑧d 真无映射节点(.11)正常报'无 rbd 映射'" "1" "$(printf '%s' "${OUT8}" | grep -c '10.0.0.11: 无 rbd 映射' || true)"
chk "⑧e 未知节点不触发模块卸载(无误导性'内核态清零')" "0" "$(printf '%s' "${OUT8}" | grep -c 'rbd/libceph 模块已卸载' || true)"
chk "⑧f 总账明示未知数量与节点清单" "1" "$(printf '%s' "${OUT8}" | grep -c '另有 2 个节点内核 rbd 状态' || true)"
chk "⑧f 清单含 .1 与 .2" "1" "$(printf '%s' "${OUT8}" | grep -c '10.0.0.1 10.0.0.2' || true)"
OUT8B="$(_run_rbd 2)"
chk "⑧g 真实残留=2 走'仍有 N 个'分支(不误给硬复位外的结论)" "1" "$(printf '%s' "${OUT8B}" | grep -cF '仍有 2 个内核 rbd 映射**' || true)"
chk "⑧g 非零残留节点不做模块卸载" "0" "$(printf '%s' "${OUT8B}" | grep -c 'rbd/libceph 模块已卸载' || true)"
# 2026-11-22: kubespray 前守卫 —— reset 后旧 API 不可用, 必须能跳过 PV 查询只清空闲映射;
#   仍有残留/未知时 --fail-if-left 非零退出, 避免 Ansible hardware facts 的 vgs 永久 D 态。
_run_rbd_skip() {   # <left> [reachable2] → stdout; 退出码即工具退出码
    SHIM_LEFT1="$1" SHIM_REACHABLE2="${2:-0}" CLUSTER_CONF="${TMP}/cluster.conf" KUBECONFIG="/nonexistent/nope" \
        PATH="${R8}:${PATH}" bash "${RBDTOOL}" --skip-keep-query --fail-if-left 2>&1
}
OUT8C="$(_run_rbd_skip 1)"; rc8c=$?
chk "⑧h --skip-keep-query 不依赖 PV 查询" "0" "$(printf '%s' "${OUT8C}" | grep -c '无法读取当前 PV/PVC' || true)"
chk "⑧h --fail-if-left 有残留→非零" "1" "${rc8c}"
chk "⑧h 有残留→提示 kubespray 守卫" "1" "$(printf '%s' "${OUT8C}" | grep -c '不能进入 kubespray' || true)"
OUT8D="$(_run_rbd_skip 0 1)"; rc8d=$?
chk "⑧h --fail-if-left 清零后成功" "0" "${rc8d}"
OFFLINE_SH="${REPO_ROOT}/deployments/kubespray/cubestack-offline.sh"
chk "⑧i cubestack-offline install 调用 rbd 守卫" "1" \
    "$(grep -cF -- '--skip-keep-query --fail-if-left' "${OFFLINE_SH}")"
chk "⑧i 守卫在 kubespray 安装之前" "1" \
    "$(awk '/--skip-keep-query --fail-if-left/{a=NR} /^cmd_install\(\)/{b=NR} /run_ansible_playbook "\$\{INSTALL_LOG\}" cluster.yml/{c=NR} END{print (a>b && b>0 && c>a)?1:0}' "${OFFLINE_SH}")"

echo "== ⑨ 静态围栏: run_component 不得在同一 local 语句内引用 rel =="
RC_DECL="$(grep -A8 '^run_component()' "${ENGINE}" 2>/dev/null || true)"
chk "⑨a key/rel 单独一条 local" "1" \
    "$(printf '%s\n' "${RC_DECL}" | grep -cF 'local key="$1" rel="$2"')"
chk "⑨b mod 使用独立 local(不引用同语句未赋值的 rel)" "1" \
    "$(printf '%s\n' "${RC_DECL}" | grep -cF 'local mod="${MODULES_DIR}/${rel}"')"
chk "⑨c 不存在旧写法 local key=... rel=... mod=...\${rel}" "0" \
    "$(printf '%s\n' "${RC_DECL}" | grep -cE 'local[[:space:]]+key="\$1"[[:space:]]+rel="\$2"[[:space:]]+mod=')"

echo "== ⑩ 静态围栏: run_component 不得吞掉 while 的 here-string =="
chk "⑩a run_component 调用带 </dev/null" "1" \
    "$(grep -cF 'run_component "${_key}" "${_rel}" </dev/null' "${ENGINE}")"

echo "== ⑩+ 静态围栏: 组件 rc 3(平台数据保护)必须中止覆盖, 不得 warn-and-continue =="
chk "⑩b run_component rc 3 返回致命" "1" \
    "$(awk '/^run_component\(\)/,/^}/' "${ENGINE}" | grep -cF 'return 3')"
chk "⑩c 组件循环遇 rc 3 直接 exit 3" "1" \
    "$(grep -cF '优雅卸载被平台数据保护中止' "${ENGINE}")"

echo "== ⑩d --confirm: 只确认不卸载(供 Ceph 销毁前先取 teardown 确认; PR#237) =="
chk "⑩d1 --confirm 参数已接线" "1" \
    "$(grep -cF 'CONFIRM_ONLY=1; shift' "${ENGINE}")"
_ln_co="$(grep -nF -- '--confirm: 已确认, 未执行任何卸载' "${ENGINE}" | head -1 | cut -d: -f1)"
_ln_init="$(grep -nF 'init_remote_kubectl || { err "集群不可达' "${ENGINE}" | head -1 | cut -d: -f1)"
chk "⑩d2 --confirm 在真正执行卸载之前退出" "1" \
    "$([ -n "${_ln_co}" ] && [ -n "${_ln_init}" ] && [ "${_ln_co}" -lt "${_ln_init}" ] && echo 1 || echo 0)"
DEPLOY_ENGINE="${REPO_ROOT}/deployments/scripts/deploy-cluster.sh"
_ln_pre="$(grep -nF 'cluster-teardown.sh" --uninstall --confirm' "${DEPLOY_ENGINE}" | head -1 | cut -d: -f1)"
_ln_clean="$(grep -nF 'ceph-cleanup.sh" --delete-cluster' "${DEPLOY_ENGINE}" | head -1 | cut -d: -f1)"
chk "⑩d3 Ceph 清理前先取优雅卸载确认" "1" \
    "$([ -n "${_ln_pre}" ] && [ -n "${_ln_clean}" ] && [ "${_ln_pre}" -lt "${_ln_clean}" ] && echo 1 || echo 0)"
chk "⑩d4 预确认成功后正式卸载免二次询问" "1" \
    "$(grep -cF '_TE_PRECONFIRMED' "${DEPLOY_ENGINE}" | awk '{print ($1>=2)?1:0}')"

echo "== ⑪ 外部 Ceph: 覆盖前先卸节点 /var/lib/kubelet Ceph/RBD 挂载 =="
chk "⑪a unmount_node_ceph_mounts 已定义" "1" \
    "$(grep -cF 'unmount_node_ceph_mounts()' "${ENGINE}")"
chk "⑪b external 模式仍触发挂载清理" "1" \
    "$(grep -cF '[ "${CEPH_MODE:-internal}" = "external" ] && _need_detach=1' "${ENGINE}")"
chk "⑪b2 外部接入对象存活时也触发清理(CEPH_MODE=none 回退场景)" "1" \
    "$(grep -cF 'get cephcluster rook-ceph-external -o name' "${ENGINE}")"
_n_call="$(grep -cF 'unmount_node_ceph_mounts' "${ENGINE}" || true)"
chk "⑪c 函数+调用已接线" "1" "$([ "${_n_call:-0}" -ge 2 ] && echo 1 || echo 0)"
_n_kubelib="$(grep -cF 'findmnt -Rrn -o TARGET,SOURCE,FSTYPE /var/lib/kubelet' "${ENGINE}" || true)"
chk "⑪d 只处理 /var/lib/kubelet 下的 CSI 挂载" "1" "$([ "${_n_kubelib:-0}" -ge 1 ] && echo 1 || echo 0)"
# CodeRabbit: all_node_ips 输出单行空格分隔(带尾随空格), mapfile 只会得到 1 个元素。
_n_ips="$(libfn 'read -r -a a <<< "$(all_node_ips)"; echo "${#a[@]}"')"
chk "⑪e all_node_ips 空格分隔被拆成 3 个" "3" "${_n_ips}"
chk "⑪f 使用 read -a 拆分(不是 mapfile 单行)" "1" \
    "$(grep -cF 'read -r -a _ips <<< "$(all_node_ips' "${ENGINE}")"
# CodeRabbit: SSH 登录用户常为 ubuntu, umount 需 root; 必须走 sudo(且 -n 防密码提示挂起)
chk "⑪g 远程 umount 经 sudo -n 提权" "1" \
    "$(grep -cF 'timeout 10 sudo -n umount -l' "${ENGINE}")"
# CodeRabbit: SSH 失败/超时输出为空, 不能误报“无残留”; rc 必须单独判定
chk "⑪h SSH 失败明确告警(不判无残留)" "1" \
    "$(grep -cF '无法确认 Ceph/RBD 挂载状态' "${ENGINE}")"
_n_unknown="$(grep -cF '_scan_unknown' "${ENGINE}" || true)"
chk "⑪i 扫描 rc 单独判定" "1" "$([ "${_n_unknown:-0}" -ge 1 ] && echo 1 || echo 0)"
chk "⑪j 未确认/残留时函数返回非 0" "1" \
    "$(grep -cF '[ "${_scan_unknown}" -eq 0 ] && [ "${_leftover}" -eq 0 ]' "${ENGINE}")"
# CodeRabbit: ceph_csi uninstall 会删外部接入声明 → 挂载清理必须在组件循环之前
_ln_um="$(grep -nF 'unmount_node_ceph_mounts' "${ENGINE}" | grep -v '()' | head -1 | cut -d: -f1)"
_ln_loop="$(grep -nF "while IFS=\$'\\t' read -r _key _src _rel" "${ENGINE}" | head -1 | cut -d: -f1)"
chk "⑪k 挂载清理在组件卸载循环之前" "1" \
    "$([ -n "${_ln_um}" ] && [ -n "${_ln_loop}" ] && [ "${_ln_um}" -lt "${_ln_loop}" ] && echo 1 || echo 0)"

echo "== ⑫ ceph_csi: external 模式只删接入声明, 不碰外部 Ceph 数据 =="
CSI="${REPO_ROOT}/deployments/scripts/modules/03_addon/03_ceph_csi.sh"
chk "⑫a UNINSTALL 声明" "1" "$(grep -cF '# UNINSTALL: 1' "${CSI}")"
# 2026-11-20: external 分支改为**活态判定**(存在 external CephCluster)或 CEPH_MODE=external;
# 不再依赖旧变量 CEPH_ENABLED/CEPH_CSI_ENABLED。
_n_ext="$(grep -cF '_cc_ext_live' "${CSI}" || true)"
chk "⑫b external 活态分支" "1" "$([ "${_n_ext:-0}" -ge 1 ] && echo 1 || echo 0)"
chk "⑫c 删除外部接入声明(CephCluster rook-ceph-external)" "1" \
    "$(grep -cF 'delete cephcluster rook-ceph-external' "${CSI}")"
chk "⑫d 删除本模块 StorageClass" "1" "$(grep -cF 'delete storageclass' "${CSI}")"
chk "⑫e 不调用 ceph-cleanup(外部 Ceph 数据非本安装器资产)" "0" \
    "$(grep -cF 'ceph-cleanup.sh' "${CSI}" || true)"

echo "== ⑬ 回退 local-path 安全序(2026-11-20) =="
DEPLOY="${REPO_ROOT}/deployments/scripts/deploy-cluster.sh"
TEARDOWN="${REPO_ROOT}/deployments/scripts/tools/k8s/cluster-teardown.sh"
_fb_line="$(grep -nF 'ceph_apply_fallback_decision' "${DEPLOY}" | head -1 | cut -d: -f1)"
_te_line="$(grep -nF 'cluster-teardown.sh" --uninstall' "${DEPLOY}" | head -1 | cut -d: -f1)"
chk "⑬a 回退在优雅覆盖/teardown 之前" "1" \
    "$([ -n "${_fb_line}" ] && [ -n "${_te_line}" ] && [ "${_fb_line}" -lt "${_te_line}" ] && echo 1 || echo 0)"
chk "⑬b 回退后过滤 ceph 模块" "1" \
    "$(grep -cF 'ceph|ceph_csi|cephfs_mount) continue' "${DEPLOY}" | awk '{print ($1>=1)?1:0}')"
chk "⑬c teardown 在 CEPH_MODE=none 时过滤 ceph" "1" \
    "$(grep -cF 'CEPH_MODE:-internal}" = "none"' "${TEARDOWN}" | awk '{print ($1>=1)?1:0}')"

echo "== ⑭ lib-module 挂点 B: 优雅卸载 rc 3 必须致命(不得 warn-and-continue) =="
LIB_MODULE="${REPO_ROOT}/deployments/scripts/lib-module.sh"
HB="${TMP}/hookb"
mkdir -p "${HB}/tools/k8s" "${HB}/modules"
cat > "${HB}/tools/k8s/cluster-teardown.sh" <<'EOS'
#!/bin/bash
# 夹具: 模拟 cluster-teardown 的平台数据保护(rc 3)或其他失败。
exit "${STUB_TEARDOWN_RC:-0}"
EOS
cat > "${HB}/modules/10_fake.sh" <<'EOS'
#!/bin/bash
exit 0
EOS
sed -n '/^teardown_before_overwrite() {/,/^}/p' "${LIB_MODULE}" > "${HB}/teardown.sh"
sed -n '/^run_module() {/,/^}/p' "${LIB_MODULE}" > "${HB}/run_module.sh"
cat > "${HB}/stub.sh" <<'EOS'
err() { echo "ERR $*" >&2; }
warn() { echo "WARN $*" >&2; }
say() { :; }
ok() { :; }
module_get_state() { echo ""; }
cluster_exists() { return 0; }
module_index() { echo 0; }
save_state() { :; }
base_redeploy_needs_fresh() { return 1; }
notify_base_redeploy() { return 0; }
MODULE_REPEAT=(0); MODULE_SCRIPT=(10_fake.sh); MODULE_DESC=("fake")
MODULES_DIR="${HB_MODULES_DIR}"
EOS
run_hookb() {  # run_hookb <teardown-rc> <teardown_before_overwrite|run_module>
    env STUB_TEARDOWN_RC="$1" HB_MODULES_DIR="${HB}/modules" \
        CUBESTACK_TEARDOWN_DONE=0 FRESH=1 \
        bash -c 'source "$1"; source "$2"; source "$3"; SCRIPT_DIR="$4"; RUN_STEPS=(k8s_deploy); "$5" k8s_deploy' \
        _ "${HB}/stub.sh" "${HB}/teardown.sh" "${HB}/run_module.sh" "${HB}" "$2" 2>&1
}
hb_out=""; hb_rc=0
hb_run() { hb_out="$(run_hookb "$@")"; hb_rc=$?; }
hb_run 3 teardown_before_overwrite
chk "⑭a 挂点 B: teardown rc 3 返回 3(不再吞掉)" "3" "${hb_rc}"
chk "⑭b 打印平台数据保护/中止覆盖信息" "1" \
    "$(printf '%s' "${hb_out}" | grep -c '平台数据保护.*中止覆盖')"
hb_run 5 teardown_before_overwrite
chk "⑭c 其他非 0 仅告警并继续(rc=0)" "0" "${hb_rc}"
chk "⑭d 其他非 0 有告警" "1" \
    "$(printf '%s' "${hb_out}" | grep -c '优雅卸载未完成')"
hb_run 3 run_module
chk "⑭e run_module 原样传播挂点 B rc 3" "3" "${hb_rc}"
chk "⑭f run_module 中止部署提示" "1" \
    "$(printf '%s' "${hb_out}" | grep -c '优雅覆盖被拒绝/失败')"

[ "${fail}" = "0" ] && { echo "全部通过"; exit 0; } || { echo "有失败项"; exit 1; }
