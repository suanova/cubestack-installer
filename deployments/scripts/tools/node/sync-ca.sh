#!/bin/bash
# ============================================================
# 同步集群 CA 证书到所有节点并重启 kubelet
# 修复物理 worker 旧集群残留 CA 导致 kubelet TLS 验证失败
#   (worker kubelet 报 "certificate signed by unknown authority")
# 用法: ./sync-ca.sh [--only <hostname>]
# 数据源: 第一个 master 节点的 /etc/kubernetes/ssl/ca.crt
# ============================================================
set -euo pipefail

# shellcheck source=lib-common.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/../../lib-common.sh"
load_config

ONLY=""
[ "${1:-}" = "--only" ] && ONLY="${2:-}"

SSH_KEY_DIR="${SSH_KEY_DIR:-${REAL_HOME}/.ssh}"
SSH_KEY_NAME="${SSH_KEY_NAME:-cubestack_k8s}"
SSH_KEY="${SSH_KEY_DIR}/${SSH_KEY_NAME}"
SSH_OPTS="-i ${SSH_KEY} -o LogLevel=ERROR -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null"

# 确定第一个 master(取配置第一个 master)
FIRST_MASTER=""
FIRST_MASTER_IP=""
FIRST_MASTER_USER=""
for line in "${NODES[@]:-}"; do
    [ -z "${line}" ] && continue
    node_parse "${line}"
    if [ "${NODE_ROLE}" = "master" ] && [ -z "${FIRST_MASTER}" ]; then
        FIRST_MASTER="${NODE_HOSTNAME}"
        FIRST_MASTER_IP="${NODE_IP}"
        FIRST_MASTER_USER="${NODE_USER}"
        break
    fi
done
[ -n "${FIRST_MASTER}" ] || { err "cluster.conf 中无 master 节点"; exit 1; }

say "从 ${FIRST_MASTER}(${FIRST_MASTER_IP}) 获取集群 CA ..."
CA_FILE="/tmp/cubestack-ca.crt"
ssh ${SSH_OPTS} "${FIRST_MASTER_USER:-${SSH_USER:-ubuntu}}@${FIRST_MASTER_IP}" "sudo cat /etc/kubernetes/ssl/ca.crt" > "${CA_FILE}" 2>/dev/null
[ -s "${CA_FILE}" ] || { err "获取 CA 失败"; exit 1; }
ok "CA 已获取 ($(wc -c < "${CA_FILE}") 字节)"

# 远端修复脚本(复制到节点后 root 执行)
REMOTE_SCRIPT="$(dirname "${BASH_SOURCE[0]}")/sync-ca-remote.sh"
[ -f "${REMOTE_SCRIPT}" ] || { err "缺少远端脚本: ${REMOTE_SCRIPT}"; exit 1; }

# 分发到所有节点(主要修复物理 worker 旧残留)
COUNT=0
for line in "${NODES[@]:-}"; do
    [ -z "${line}" ] && continue
    node_parse "${line}"
    [ -z "${ONLY}" ] || [ "${NODE_HOSTNAME}" = "${ONLY}" ] || continue

    COUNT=$((COUNT + 1))
    say "── [${NODE_HOSTNAME}](${NODE_IP}) 同步 CA + 更新 kubelet.conf + 重启 kubelet ..."
    # 1. scp CA 和远端脚本(先清陈旧目标: 他人遗留的固定 /tmp 文件会让 scp 被 fs.protected_regular 拒)
    ssh ${SSH_OPTS} -o BatchMode=yes "${NODE_USER}@${NODE_IP}" "sudo rm -f /tmp/cubestack-ca.crt /tmp/sync-ca-remote.sh" >/dev/null 2>&1 || true
    scp ${SSH_OPTS} -o BatchMode=yes "${CA_FILE}" "${NODE_USER}@${NODE_IP}:/tmp/cubestack-ca.crt" >/dev/null 2>&1 || { warn "  scp CA 失败,跳过"; continue; }
    scp ${SSH_OPTS} -o BatchMode=yes "${REMOTE_SCRIPT}" "${NODE_USER}@${NODE_IP}:/tmp/sync-ca-remote.sh" >/dev/null 2>&1 || { warn "  scp 脚本失败,跳过"; continue; }
    # 2. root 执行远端修复脚本(执行完即删脚本与 CA 临时件 —— 节点 /tmp 不留固定名残留, 2026-10-16)
    if ssh ${SSH_OPTS} -o BatchMode=yes "${NODE_USER}@${NODE_IP}" "sudo bash /tmp/sync-ca-remote.sh; rm -f /tmp/sync-ca-remote.sh /tmp/cubestack-ca.crt" >/dev/null 2>&1; then
        ok "  ${NODE_HOSTNAME} CA + kubelet.conf 已同步, kubelet 已重启"
    else
        warn "  ${NODE_HOSTNAME} 同步失败"
    fi
done

rm -f "${CA_FILE}"
[ "${COUNT}" -gt 0 ] || { warn "未处理任何节点"; exit 1; }
ok "CA 同步完成: ${COUNT} 台节点"