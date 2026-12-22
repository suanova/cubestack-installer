#!/bin/bash
# ============================================================
# test-ceph-fallback.sh — Ceph 安装条件探测 + 默认回退 local-path
#
# 覆盖:
#   ① external: external-ceph.env 完整 → 具备; 缺失 → 不满足
#   ② internal: 1 节点 + 显式 CEPH_DATA_DISKS → 具备(single)
#   ③ internal: 2 节点 auto 拓扑 → 不满足
#   ④ ceph_apply_fallback_decision: 条件不足 → 10 + CEPH_MODE=none + local-path
#   ⑤ fallback=false: 条件不足 → 1 且不改配置
#   ⑥ CEPH_MODE=none: 直接 0, 不探测
#   ⑦ 回退标志跨子模块传播
#   ⑧ mon 放置预检
#   ⑨ 单节点显式磁盘数 vs 有效副本数
#   ⑩ 多节点容量按有效故障域计量
#   ⑪ CEPH_NODES 重复主机去重
#   ⑫ 显式指定盘在用/混合/缺失 → 不具备(触发回退 local-path)
#   ⑬ 自动检测无可用盘(全为 inuse) → 不具备(日志列出当前磁盘/占用)
#   ⑭ 分类器: 排除盘 excluded / 挂载盘 inuse / 旧 Ceph 盘 ceph(允许覆盖安装)
#   ⑮ local-path 回退根盘容量检查(>=LOCAL_PATH_MIN_ROOT_DISK_GB; 不足红色警告但不阻断)
#   ⑯ 共享预检根盘可用率阈值(与 02_ceph.sh 同口径: 有效 mon_data_avail_warn + 5%; 显式覆盖;
#      百分比不足在清理/回退判定前拦截; 保留 GiB 要求)
#
# 用法: bash deployments/scripts/tools/tests/test-ceph-fallback.sh
# ============================================================
set -uo pipefail
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../../.." && pwd)"
TMP="$(mktemp -d)"; trap 'rm -rf "${TMP}"' EXIT
fail=0
chk() { if [ "$2" = "$3" ]; then echo "  ok  $1"; else echo "  FAIL $1: 期望[$3] 实际[$2]"; fail=1; fi; }
chk_contains() { if [[ "$3" == *"$2"* ]]; then echo "  ok  $1"; else echo "  FAIL $1: 未包含 [$2](输出: $3)"; fail=1; fi; }

# 磁盘分类探测桩: --probe 时 ceph_installable_check 调 ceph-detect-disks.sh -m --classify,
# 测试里用 timeout() 桩返回 TSV(<host>\t<dev>\t<类>\t<证据>), 不连 SSH。
_CLS_FREE_N1='timeout() { case "$*" in *ceph-detect-disks.sh*) printf "n1\t/dev/vdb\tfree\tok\nn1\t/dev/vdc\tfree\tok\nn1\t/dev/vdd\tfree\tok\n" ;; *) command timeout "$@" ;; esac; }'
_CLS_INUSE_N1='timeout() { case "$*" in *ceph-detect-disks.sh*) printf "n1\t/dev/vdb\tinuse\tvdb: 已挂载 /data（ext4）\n" ;; *) command timeout "$@" ;; esac; }'
_CLS_MIXED_N1='timeout() { case "$*" in *ceph-detect-disks.sh*) printf "n1\t/dev/vdb\tmixed\tceph + 已挂载 /data\n" ;; *) command timeout "$@" ;; esac; }'
_CLS_MISS_N1='timeout() { case "$*" in *ceph-detect-disks.sh*) printf "n1\t/dev/vdc\tfree\tok\n" ;; *) command timeout "$@" ;; esac; }'
_CLS_CEPH_N1='timeout() { case "$*" in *ceph-detect-disks.sh*) printf "n1\t/dev/vdb\tceph\tvdb: 文件系统 ceph_bluestore\n" ;; *) command timeout "$@" ;; esac; }'
_NODE1_STUB='ceph_preflight_node_ssh() { case "$2" in *df*) echo "102400 102400" ;; *) return 0 ;; esac; }; NODES=("master,n1,10.0.0.1,root,pw");'

run() {  # run <shell-code>
    ( set +u
      source "${REPO_ROOT}/deployments/scripts/lib-common.sh" >/dev/null 2>&1
      eval "$1" )
}

echo "== ① external env =="
cat > "${TMP}/external-ceph.env" <<'EOF'
ROOK_EXTERNAL_FSID=abc
ROOK_EXTERNAL_CEPH_MON_DATA=a=192.0.2.1:6789
ROOK_EXTERNAL_USERNAME=client.admin
ROOK_EXTERNAL_USER_SECRET=xyz
EOF
chk "env 完整" "$(run "CEPH_MODE=external CEPH_EXTERNAL_ENV_FILE='${TMP}/external-ceph.env' ceph_installable_check >/dev/null 2>&1; echo \$?")" "0"
chk "env 缺失" "$(run "CEPH_MODE=external CEPH_EXTERNAL_ENV_FILE='${TMP}/missing.env' CEPH_MONITORS= ceph_installable_check >/dev/null 2>&1; echo \$?")" "1"
chk "手填完整" "$(run "CEPH_MODE=external CEPH_EXTERNAL_ENV_FILE='${TMP}/missing.env' CEPH_MONITORS='192.0.2.1:6789' CEPH_USER=admin CEPH_KEYRING=k ceph_installable_check >/dev/null 2>&1; echo \$?")" "0"
chk "CephFS 关闭时残留 FS 名不要求凭据" "$(run "CEPH_MODE=external CEPH_EXTERNAL_ENV_FILE='${TMP}/missing.env' CEPH_MONITORS='192.0.2.1:6789' CEPH_USER=admin CEPH_KEYRING=k CEPHFS_ENABLED=false CEPHFS_FS=retained-fs ceph_installable_check >/dev/null 2>&1; echo \$?")" "0"
chk "CephFS 启用且缺凭据 → 不满足" "$(run "CEPH_MODE=external CEPH_EXTERNAL_ENV_FILE='${TMP}/missing.env' CEPH_MONITORS='192.0.2.1:6789' CEPH_USER=admin CEPH_KEYRING=k CEPHFS_ENABLED=true CEPHFS_FS=fs1 ceph_installable_check >/dev/null 2>&1; echo \$?")" "1"

echo "== ② internal 单节点显式磁盘 =="
chk "1 节点具备" "$(run "${_CLS_FREE_N1}; ${_NODE1_STUB} CEPH_MODE=internal CEPH_TOPOLOGY=auto CEPH_MIN_NODES=3 CEPH_DATA_DISKS='n1:/dev/vdb'; ceph_installable_check --probe >/dev/null 2>&1; echo \$?")" "0"
chk "单节点 1 盘(未显式副本)具备" "$(run "${_CLS_FREE_N1}; ${_NODE1_STUB} CEPH_MODE=internal CEPH_TOPOLOGY=single CEPH_DATA_DISKS='n1:/dev/vdb'; ceph_installable_check --probe >/dev/null 2>&1; echo \$?")" "0"
chk "单节点 3 盘(未显式副本)具备" "$(run "${_CLS_FREE_N1}; ${_NODE1_STUB} CEPH_MODE=internal CEPH_TOPOLOGY=single CEPH_DATA_DISKS='n1:/dev/vdb,/dev/vdc,/dev/vdd'; ceph_installable_check --probe >/dev/null 2>&1; echo \$?")" "0"

echo "== ③ internal 2 节点 auto → 不满足 =="
chk "2 节点不满足" "$(run "NODES=('master,n1,10.0.0.1,root,pw' 'master,n2,10.0.0.2,root,pw'); CEPH_MODE=internal CEPH_TOPOLOGY=auto CEPH_MIN_NODES=3 CEPH_DATA_DISKS='n1:/dev/vdb;n2:/dev/vdb'; ceph_installable_check >/dev/null 2>&1; echo \$?")" "1"

echo "== ④ 回退 =="
out="$(run '
    ceph_installable_check() { echo "未检测到空闲裸盘"; return 1; }
    CEPH_MODE=internal CEPH_FALLBACK_TO_LOCALPATH=true
    ceph_apply_fallback_decision >/dev/null 2>&1
    printf "%s|%s|%s|%s\n" "$?" "${CEPH_MODE}" "${REGISTRY_STORAGE_CLASS}" "${LOCAL_PATH_ENABLED}"')"
chk "回退 → 10 + none/local-path/true" "${out}" "10|none|local-path|true"

echo "== ⑤ fallback=false 硬失败 =="
out="$(run '
    ceph_installable_check() { echo "未检测到空闲裸盘"; return 1; }
    CEPH_MODE=internal CEPH_FALLBACK_TO_LOCALPATH=false
    ceph_apply_fallback_decision >/dev/null 2>&1
    printf "%s|%s\n" "$?" "${CEPH_MODE}"')"
chk "硬失败 → 1 且 mode 不变" "${out}" "1|internal"

echo "== ⑥ CEPH_MODE=none 不探测 =="
out="$(run '
    ceph_installable_check() { echo "SHOULD-NOT-RUN"; return 1; }
    CEPH_MODE=none CEPH_FALLBACK_TO_LOCALPATH=true
    ceph_apply_fallback_decision >/dev/null 2>&1
    printf "%s|%s\n" "$?" "${CEPH_MODE}"')"
chk "none → 0" "${out}" "0|none"

echo "== ⑦ 回退标志跨子模块传播(字面量配置也强制 none/local-path) =="
cat > "${TMP}/literal.conf" <<'EOF'
NODES=()
CEPH_MODE="internal"
LOCAL_PATH_ENABLED="false"
REGISTRY_STORAGE_CLASS="ceph-block"
EOF
out="$( ( set +u
    CLUSTER_CONF="${TMP}/literal.conf"
    CLUSTER_DEFAULTS_CONF="${REPO_ROOT}/deployments/config/cluster.defaults.conf"
    export CUBESTACK_CEPH_FALLBACK=1
    source "${REPO_ROOT}/deployments/scripts/lib-common.sh" >/dev/null 2>&1
    load_config >/dev/null 2>&1
    printf "%s|%s|%s\n" "${CEPH_MODE}" "${REGISTRY_STORAGE_CLASS}" "${LOCAL_PATH_ENABLED}" ) )"
chk "fallback 强制 none/local-path/true" "${out}" "none|local-path|true"

echo "== ⑧ mon 放置预检(与 02_ceph 入口同口径) =="
chk "3 节点 mon=4 拒绝" "$(run "NODES=('master,n1,10.0.0.1,root,pw' 'master,n2,10.0.0.2,root,pw' 'master,n3,10.0.0.3,root,pw'); CEPH_MODE=internal CEPH_MON_COUNT=4 CEPH_DATA_DISKS='n1:/dev/vdb;n2:/dev/vdb;n3:/dev/vdb'; ceph_installable_check >/dev/null 2>&1; echo \$?")" "1"
chk "3 节点 mon=3 通过" "$(run "NODES=('master,n1,10.0.0.1,root,pw' 'master,n2,10.0.0.2,root,pw' 'master,n3,10.0.0.3,root,pw'); CEPH_MODE=internal CEPH_MON_COUNT=3 CEPH_DATA_DISKS='n1:/dev/vdb;n2:/dev/vdb;n3:/dev/vdb'; ceph_installable_check >/dev/null 2>&1; echo \$?")" "0"

echo "== ⑨ 单节点显式磁盘数 vs 有效副本数 =="
chk "单节点显式 1 盘 size=2 拒绝" "$(run "${_CLS_FREE_N1}; ${_NODE1_STUB} CEPH_MODE=internal CEPH_POOL_REPLICAS=2 CEPH_EXPLICIT_REPLICAS=1 CEPH_DATA_DISKS='n1:/dev/vdb'; ceph_installable_check --probe >/dev/null 2>&1; echo \$?")" "1"
chk "单节点显式 2 盘 size=2 通过" "$(run "${_CLS_FREE_N1}; ${_NODE1_STUB} CEPH_MODE=internal CEPH_POOL_REPLICAS=2 CEPH_EXPLICIT_REPLICAS=1 CEPH_DATA_DISKS='n1:/dev/vdb,/dev/vdc'; ceph_installable_check --probe >/dev/null 2>&1; echo \$?")" "0"

echo "== ⑩ 多节点容量按有效故障域计量 =="
# 3 块盘分布在 2 台主机: osd 域满足 3 副本, host 域不满足(n3 只有 inuse 盘)
_fd_stub='ceph_preflight_node_ssh() { case "$2" in *df*) echo "102400 102400" ;; *) return 0 ;; esac; }; timeout() { case "$*" in *ceph-detect-disks.sh*--node\ n1*) printf "n1\t/dev/vdb\tfree\tok\nn1\t/dev/vdc\tfree\tok\n" ;; *ceph-detect-disks.sh*--node\ n2*) printf "n2\t/dev/vdb\tfree\tok\n" ;; *ceph-detect-disks.sh*--node\ n3*) printf "n3\t/dev/vdb\tinuse\t已挂载 /data（ext4）\n" ;; *) return 0 ;; esac; }; NODES=("master,n1,10.0.0.1,root,pw" "master,n2,10.0.0.2,root,pw" "master,n3,10.0.0.3,root,pw"); CEPH_MODE=internal CEPH_TOPOLOGY=auto CEPH_POOL_REPLICAS=3 '
chk "osd 故障域 3 OSD/2 主机通过" "$(run "${_fd_stub}CEPH_POOL_FAILURE_DOMAIN=osd; ceph_installable_check --probe >/dev/null 2>&1; echo \$?")" "0"
chk "host 故障域 2 主机拒绝" "$(run "${_fd_stub}CEPH_POOL_FAILURE_DOMAIN=host; ceph_installable_check --probe >/dev/null 2>&1; echo \$?")" "1"

echo "== ⑪ CEPH_NODES 重复主机去重(3 份同一主机不等于 3 台) =="
chk "重复 3 次 → 1 台" "$(run 'CEPH_NODES=n1,n1,n1; ceph_storage_hosts | wc -l')" "1"
chk "3 个不同 → 3 台" "$(run 'CEPH_NODES=n1,n2,n3; ceph_storage_hosts | wc -l')" "3"

echo "== ⑫ 显式指定盘在用/混合/缺失 → 不具备(触发回退) =="
out="$(run "${_CLS_INUSE_N1}; ${_NODE1_STUB} CEPH_MODE=internal CEPH_TOPOLOGY=auto CEPH_DATA_DISKS='n1:/dev/vdb'; ceph_installable_check --probe" 2>&1)"; rc=$?
chk "显式盘挂载在用 → rc=1" "${rc}" "1"
chk_contains "指出显式盘在用" "显式盘在用" "${out}"
out="$(run "${_CLS_MIXED_N1}; ${_NODE1_STUB} CEPH_MODE=internal CEPH_TOPOLOGY=auto CEPH_DATA_DISKS='n1:/dev/vdb'; ceph_installable_check --probe" 2>&1)"; rc=$?
chk "显式盘混合 → rc=1" "${rc}" "1"
chk_contains "指出显式盘在用/不可用" "显式盘在用/不可用" "${out}"
out="$(run "${_CLS_MISS_N1}; ${_NODE1_STUB} CEPH_MODE=internal CEPH_TOPOLOGY=auto CEPH_DATA_DISKS='n1:/dev/vdb'; ceph_installable_check --probe" 2>&1)"; rc=$?
chk "显式盘不存在 → rc=1" "${rc}" "1"
chk_contains "指出显式盘不存在" "显式盘不存在" "${out}"
chk "显式盘在用 → 回退 decision rc=10(变 none/local-path)" "$(run "${_CLS_INUSE_N1}; ${_NODE1_STUB} CEPH_MODE=internal CEPH_FALLBACK_TO_LOCALPATH=true CEPH_DATA_DISKS='n1:/dev/vdb'; ceph_apply_fallback_decision >/dev/null 2>&1; printf '%s|%s|%s|%s\n' \"\$?\" \"\$CEPH_MODE\" \"\$REGISTRY_STORAGE_CLASS\" \"\$LOCAL_PATH_ENABLED\"")" "10|none|local-path|true"

echo "== ⑬ 自动检测无可用磁盘(全 inuse) → 不具备; 日志列出磁盘/占用 =="
out="$(run "${_CLS_INUSE_N1}; ${_NODE1_STUB} CEPH_MODE=internal CEPH_TOPOLOGY=auto CEPH_DATA_DISKS=''; ceph_installable_check --probe" 2>&1)"; rc=$?
chk "全 inuse → rc=1" "${rc}" "1"
chk_contains "提示未检测到可用裸盘" "未检测到空闲/旧 Ceph 裸盘" "${out}"
chk_contains "日志列出当前磁盘分类" "当前磁盘分类" "${out}"
chk_contains "日志列在用盘" "/dev/vdb[inuse" "${out}"
chk_contains "日志含占用证据(挂载点)" "已挂载 /data" "${out}"
chk "显式旧 Ceph 盘允许覆盖安装" "$(run "${_CLS_CEPH_N1}; ${_NODE1_STUB} CEPH_MODE=internal CEPH_TOPOLOGY=single CEPH_DATA_DISKS='n1:/dev/vdb'; ceph_installable_check --probe >/dev/null 2>&1; echo \$?")" "0"
chk "显式旧 Ceph 盘 → 不回退(维持 internal 覆盖安装)" "$(run "${_CLS_CEPH_N1}; ${_NODE1_STUB} CEPH_MODE=internal CEPH_TOPOLOGY=single CEPH_DATA_DISKS='n1:/dev/vdb'; ceph_apply_fallback_decision >/dev/null 2>&1; printf '%s|%s' \"\$?\" \"\$CEPH_MODE\"")" "0|internal"

echo "== ⑭ 分类器: 排除盘也输出(excluded), 挂载盘 inuse, 旧 Ceph 盘 ceph =="
_cls_json='{"blockdevices":[{"name":"vda","type":"disk"},{"name":"vdb","type":"disk"},{"name":"vdc","type":"disk","children":[{"name":"vdc1","type":"part","fstype":"ext4","mountpoint":"/data"}]},{"name":"vdd","type":"disk","fstype":"ceph_bluestore"}]}'
out="$(printf '%s' "${_cls_json}" | python3 "${REPO_ROOT}/deployments/scripts/tools/k8s/ceph-disk-classify.py" '^(sda|sr0|vda)$')"
chk_contains "排除盘 vda 输出 excluded" $'/dev/vda\texcluded\t' "${out}"
chk_contains "空闲盘 vdb 输出 free" $'/dev/vdb\tfree\t' "${out}"
chk_contains "挂载盘 vdc 判 inuse" $'/dev/vdc\tinuse\t' "${out}"
chk_contains "旧 Ceph 盘 vdd 判 ceph" $'/dev/vdd\tceph\t' "${out}"

echo "== ⑮ local-path 回退根盘容量检查(>=LOCAL_PATH_MIN_ROOT_DISK_GB; 不足红色警告) =="
out="$(run 'ceph_preflight_node_ssh() { case "$2" in *df*) echo "104857600 52428800" ;; *) return 0 ;; esac; }; NODES=("master,n1,10.0.0.1,root,pw"); LOCAL_PATH_MIN_ROOT_DISK_GB=200; localpath_check_root_disk' 2>&1)"; rc=$?
chk "根盘 100GiB < 200GiB → rc=1" "${rc}" "1"
chk_contains "根盘不足使用红底警告" $'\033[41m\033[97m' "${out}"
chk_contains "提示不满足条件" "不满足" "${out}"
chk_contains "提示磁盘不足风险" "磁盘不足" "${out}"
out="$(run 'ceph_preflight_node_ssh() { case "$2" in *df*) echo "262144000 104857600" ;; *) return 0 ;; esac; }; NODES=("master,n1,10.0.0.1,root,pw"); LOCAL_PATH_MIN_ROOT_DISK_GB=200; localpath_check_root_disk' 2>&1)"; rc=$?
chk "根盘 250GiB >= 200GiB → rc=0" "${rc}" "0"
out="$(run '
    ceph_installable_check() { echo "显式盘在用/不可用@n1:/dev/vdb(inuse)"; return 1; }
    ceph_preflight_node_ssh() { case "$2" in *df*) echo "104857600 52428800" ;; *) return 0 ;; esac; }
    NODES=("master,n1,10.0.0.1,root,pw"); LOCAL_PATH_MIN_ROOT_DISK_GB=200
    CEPH_MODE=internal CEPH_FALLBACK_TO_LOCALPATH=true
    ceph_apply_fallback_decision; echo "RC=$?"' 2>&1)"
chk_contains "回退根盘不足仍返回 10(警告不阻断)" "RC=10" "${out}"
chk_contains "回退输出含红底警告" $'\033[41m\033[97m' "${out}"

echo "== ⑯ 共享预检根盘可用率阈值(清理/回退判定之前拦截) =="
# 500GiB 根盘 / 160GiB 可用 = 32.0%; 单节点默认阈值 25%(mon_data_avail_warn 20 + 5), 多节点默认 35%(30 + 5)
_pct_df_stub() {  # <total_mb> <avail_mb> → single-node ceph_preflight_node_ssh 桩
    printf 'ceph_preflight_node_ssh() { case "$2" in *df*) echo "%s %s" ;; *) return 0 ;; esac; }' "$1" "$2"
}
_PCT_SINGLE='NODES=("master,n1,10.0.0.1,root,pw"); CEPH_MODE=internal CEPH_TOPOLOGY=single CEPH_DATA_DISKS="n1:/dev/vdb"; '
out="$(run "${_CLS_FREE_N1}; $(_pct_df_stub 512000 163840); ${_PCT_SINGLE} ceph_installable_check --probe" 2>&1)"; rc=$?
chk "单节点 32% >= 25% → rc=0" "${rc}" "0"
out="$(run "${_CLS_FREE_N1}; $(_pct_df_stub 512000 128000); ${_PCT_SINGLE} ceph_installable_check --probe" 2>&1)"; rc=$?
chk "单节点 25.0% 边界(等于阈值) → rc=0" "${rc}" "0"
out="$(run "${_CLS_FREE_N1}; $(_pct_df_stub 512000 122880); ${_PCT_SINGLE} ceph_installable_check --probe" 2>&1)"; rc=$?
chk "单节点 24% < 25% → rc=1" "${rc}" "1"
chk_contains "指出根盘可用率不足及阈值/覆盖变量" "根盘可用率24.0%<25%(mon_data_avail_warn=20%+5%; CEPH_NODE_MIN_FREE_PCT 可覆盖)" "${out}"
# 显式 CEPH_MON_DATA_AVAIL_WARN 参与阈值: 15+5=20 → 24% 通过; 25+5=30 → 24% 拒绝
out="$(run "${_CLS_FREE_N1}; $(_pct_df_stub 512000 122880); ${_PCT_SINGLE} CEPH_MON_DATA_AVAIL_WARN=15 ceph_installable_check --probe" 2>&1)"; rc=$?
chk "显式 CEPH_MON_DATA_AVAIL_WARN=15(阈值 20) → 24% 通过" "${rc}" "0"
out="$(run "${_CLS_FREE_N1}; $(_pct_df_stub 512000 122880); ${_PCT_SINGLE} CEPH_MON_DATA_AVAIL_WARN=25 ceph_installable_check --probe" 2>&1)"; rc=$?
chk "显式 CEPH_MON_DATA_AVAIL_WARN=25(阈值 30) → 24% 拒绝" "${rc}" "1"
# 显式 CEPH_NODE_MIN_FREE_PCT 覆盖: 32% 下阈值 33 拒绝 / 阈值 30 通过
out="$(run "${_CLS_FREE_N1}; $(_pct_df_stub 512000 163840); ${_PCT_SINGLE} CEPH_NODE_MIN_FREE_PCT=33 ceph_installable_check --probe" 2>&1)"; rc=$?
chk "显式 CEPH_NODE_MIN_FREE_PCT=33 → 32% 拒绝" "${rc}" "1"
out="$(run "${_CLS_FREE_N1}; $(_pct_df_stub 512000 163840); ${_PCT_SINGLE} CEPH_NODE_MIN_FREE_PCT=30 ceph_installable_check --probe" 2>&1)"; rc=$?
chk "显式 CEPH_NODE_MIN_FREE_PCT=30 → 32% 通过" "${rc}" "0"
# 多节点默认阈值 35%(mon_data_avail_warn=30+5): 32% 拒绝; 显式 warn=25(阈值 30)时通过
_multi_pct_stub='timeout() { case "$*" in *ceph-detect-disks.sh*--node\ n1*) printf "n1\t/dev/vdb\tfree\tok\nn1\t/dev/vdc\tfree\tok\n" ;; *ceph-detect-disks.sh*--node\ n2*) printf "n2\t/dev/vdb\tfree\tok\n" ;; *ceph-detect-disks.sh*--node\ n3*) printf "n3\t/dev/vdb\tinuse\t已挂载 /data（ext4）\n" ;; *) return 0 ;; esac; }; ceph_preflight_node_ssh() { case "$2" in *df*) echo "512000 163840" ;; *) return 0 ;; esac; }; NODES=("master,n1,10.0.0.1,root,pw" "master,n2,10.0.0.2,root,pw" "master,n3,10.0.0.3,root,pw"); CEPH_MODE=internal CEPH_TOPOLOGY=auto CEPH_POOL_REPLICAS=3 CEPH_POOL_FAILURE_DOMAIN=osd '
out="$(run "${_multi_pct_stub}; ceph_installable_check --probe" 2>&1)"; rc=$?
chk "多节点默认 35% → 32% 拒绝" "${rc}" "1"
chk_contains "多节点提示默认阈值 35%" "根盘可用率32.0%<35%" "${out}"
out="$(run "${_multi_pct_stub}; CEPH_MON_DATA_AVAIL_WARN=25 ceph_installable_check --probe" 2>&1)"; rc=$?
chk "多节点显式 warn=25(阈值 30) → 32% 通过" "${rc}" "0"
# 百分比不足时 fallback decision 在清理前回退(10 + none/local-path), 不会进入删除旧集群路径
out="$(run "${_CLS_FREE_N1}; $(_pct_df_stub 512000 122880); ${_PCT_SINGLE} CEPH_FALLBACK_TO_LOCALPATH=true ceph_apply_fallback_decision >/dev/null 2>&1; printf '%s|%s|%s|%s\n' \"\$?\" \"\$CEPH_MODE\" \"\$REGISTRY_STORAGE_CLASS\" \"\$LOCAL_PATH_ENABLED\"")"
chk "百分比不足 → 回退 decision 10 + none/local-path/true" "${out}" "10|none|local-path|true"
# 保留既有 GiB 要求: 50GiB 根盘 / 15GiB 可用(30% 通过百分比)但 < CEPH_NODE_MIN_FREE_GB=20 → 拒绝
out="$(run "${_CLS_FREE_N1}; $(_pct_df_stub 51200 15360); ${_PCT_SINGLE} ceph_installable_check --probe" 2>&1)"; rc=$?
chk "GiB 要求保留: 15GiB < 20GiB → rc=1" "${rc}" "1"
chk_contains "保留 GiB 不足提示" "根盘可用<20GiB" "${out}"
# 非法显式阈值 → 不具备(返回 1), 不进入部署
out="$(run "${_CLS_FREE_N1}; $(_pct_df_stub 512000 163840); ${_PCT_SINGLE} CEPH_NODE_MIN_FREE_PCT=0 ceph_installable_check --probe" 2>&1)"; rc=$?
chk "非法 CEPH_NODE_MIN_FREE_PCT=0 → rc=1" "${rc}" "1"
chk_contains "非法阈值提示变量名" "CEPH_NODE_MIN_FREE_PCT 非法" "${out}"
out="$(run "${_CLS_FREE_N1}; $(_pct_df_stub 512000 163840); ${_PCT_SINGLE} CEPH_MON_DATA_AVAIL_WARN=abc ceph_installable_check --probe" 2>&1)"; rc=$?
chk "非法 CEPH_MON_DATA_AVAIL_WARN=abc → rc=1" "${rc}" "1"
chk_contains "非法 mon 阈值提示变量名" "CEPH_MON_DATA_AVAIL_WARN 非法" "${out}"

exit "${fail}"
