# VM 支持前置(CNAO + nmstate + NNCP)运维手册

> 本文对应 installer 的 `VM_SUPPORT_ENABLED` 功能：CNAO linuxBridge、kubernetes-nmstate、VM 宿主 label 和 NNCP。
>
> OS 包(NetworkManager/KVM 模块)由 OS 团队/单独手动包负责；SR-IOV/GPU 直通是单独 PR。详细设计见 `docs/vm-support-prerequisites-plan.md`，KubeVirt 原理见 `docs/kubevirt-architecture-and-deployment.md`。

## 1. 前提

- K8s 节点已由 OS 团队准备好：`/dev/kvm`、KVM 模块、NetworkManager active、netplan renderer=NetworkManager。
- installer 已部署基座和 Multus(默认 `MULTUS_ENABLED=true`)。
- 选中节点只支持：单默认路由、普通以太网口、静态 IPv4；bond/VLAN/DHCP 需用 `VM_HOST_NET_OVERRIDES` 或失败。
- 默认拒绝 control-plane；确需选 master 时显式 `VM_HOST_ALLOW_CONTROL_PLANE=true`。

## 2. 配置

在 `cluster.conf` 中：

```bash
VM_SUPPORT_ENABLED=true
VM_HOSTS="worker01,worker02"       # hostname 或 IP
VM_HOST_BRIDGE="br0"
# 默认 offline; 在线安装显式设 online
# VM_SUPPORT_DEPLOY_MODE="online"
# VM_SUPPORT_ONLINE_IMAGE_BASE="harbor.example.com/mirrors"  # 或 upstream 直连上游
# VM_HOST_DNS=""                   # 空=不改 DNS
# VM_HOST_NET_MODE="auto"          # auto | explicit
# VM_HOST_NET_OVERRIDES="worker01=ens3,<ip>/<prefix>,<gateway>"
```

`CNAO_ENABLED` / `NMSTATE_ENABLED` 默认跟随总开关；`CNAO_VERSION` / `NMSTATE_VERSION` 由 `versions/base.yaml` 生成，默认 v0.103.0 / v0.87.0。

## 3. 安装

```bash
# 只读预检(OS 包不在这里安装)
bash deployments/scripts/tools/node/vm-host-preflight.sh --check

# 全量启用并部署: CNAO + nmstate + label + NNCP
sudo ./deploy-cluster.sh --enable vm_support --yes

# 或只重跑某一步
sudo ./deploy-cluster.sh --steps cnao
sudo ./deploy-cluster.sh --steps nmstate
sudo ./deploy-cluster.sh --steps vm_support
```

安装顺序：Multus → CNAO(linuxBridge) → nmstate operator → label → handler → NNCP。

离线安装时，镜像 tar 分别位于版本树的 `offline-files/cnao/` 与 `offline-files/nmstate/`。

## 4. 验证

```bash
sudo ./deploy-cluster.sh --steps verify_vm_support
```

检查项：

- CNAO `NetworkAddonsConfig/cluster` Available；节点有 `/opt/cni/bin/cnv-bridge`。
- nmstate operator/handler Running；每节点 NNCP `Available=True`。
- 节点 label 与 `VM_HOSTS` 一致。
- 节点无 libvirt/qemu；KVM/NetworkManager 就绪。
- 共享 `cnv-bridge` NAD 可创建；dummy+linux-bridge 测试 NNCP 可用并清理。
- 若 KubeVirt 已安装，`devices.kubevirt.io/kvm` 等资源可分配。

## 5. 回滚

```bash
# 只生成 NNCP 不应用(评审)
VM_HOST_NETWORK_APPLY=false bash deployments/scripts/tools/k8s/vm-host-nncp.sh --generate

# 显式回滚某节点网络(第二次断网操作, 必须确认)
bash deployments/scripts/tools/k8s/vm-host-nncp.sh --rollback --nodes <node> --yes

# 清理失效 NNCP(NoMatchingNode, 仅 installer 管理的对象)
bash deployments/scripts/tools/k8s/vm-host-nncp.sh --cleanup-stale --yes
```

删除 NNCP 不会自动恢复网络；回滚依赖节点侧 `/var/lib/cubestack/vm-host-backup` 备份。

## 6. 注意

- CNAO 与 Multus 只能有一个 owner；本实现使用模型 B(复用 `09_multus.sh`)。
- per-VM `cnv-bridge` NAD/IPAM 由平台控制器(如 `cubestack-ipam`)创建，installer 不覆盖。
- 应用 NNCP 是节点主网络迁移：会短暂断网，必须维护窗口 + 一次一台 + 看门狗。
- GPU/SR-IOV VM 一般不可热迁移；本功能不安装对应 Operator。
