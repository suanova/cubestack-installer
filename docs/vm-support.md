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
- **NetworkManager 必须真正接管目标网卡**：Ubuntu stock `network-manager` 的
  `/usr/lib/NetworkManager/conf.d/10-globally-managed-devices.conf` 会把全部设备设为
  `unmanaged`；需用 `/etc/NetworkManager/conf.d/` 覆盖为只排除 K8s 接口
  (`cali*`/`tunl*`/`kube-ipvs0`/`nodelocaldns` 等)并把 netplan renderer 切到
  `NetworkManager`，否则 NNCP 会报 `device is strictly unmanaged`。

## 7. NNCP / 接口 / NAD 命名规范

- **NNCP 名**：`${VM_HOST_BRIDGE}-<sanitized-node>`，例如 `br0-10-66-3-43`、
  `br0-clq-cubestack-node-3`。节点名中的 `.`/`_`/其他非 `[a-z0-9-]` 字符统一转为
  `-`，保证是 K8s DNS-1123 subdomain(小写字母/数字/`-`/`.`，首尾字母数字，<=253)。
  `vm-host-nncp.sh`、verify、rollback、cleanup 统一通过 `vm_host_nncp_name()` 生成。
- **Linux 接口名**：受 `IFNAMSIZ` 限制最长 **15 字符**，只允许字母/数字/`.`/`_`/`-`。
  - bridge 默认 `br0`；uplink 为默认路由网卡(如 `enp1s0` 或显式覆盖值)；
  - 过长/非法接口名在预检与生成阶段即拒绝；
  - verify 临时测试接口使用 `nmverify-d0` / `nmverify-br0`(<=15)，避免
    `nmstate-verify-dummy0` 这类超长名被 NetworkManager 拒绝。
- **NAD 名**：`cnv-bridge`(DNS-1123 label，<=63)；CNI config 内 `name` 同名、
  `type: cnv-bridge`、`bridge` 必须与 NNCP 的 bridge 同名(默认 `br0`)；
  `metadata.annotations` 必须包含
  `k8s.v1.cni.cncf.io/resourceName: bridge.network.kubevirt.io/br0`。

## 8. 宿主与 VM 同网段配置(underlay bridge)

NNCP 负责把宿主机的原 IP/默认路由迁到 `br0`，uplink 只做二层 slave；KubeVirt VM
通过 Multus + `cnv-bridge` NAD 接入同一 `br0`，因此 VM 与宿主机/物理网关处于同一
L2 网段。以节点 `10.66.3.161/24`、网关 `10.66.3.254`、uplink `enp1s0` 为例，NNCP
核心内容与 `vm-host-nncp.sh` 生成物一致：

```yaml
apiVersion: nmstate.io/v1
kind: NodeNetworkConfigurationPolicy
metadata:
  name: br0-clq-cubestack-node-3
spec:
  maxUnavailable: 1
  nodeSelector:
    kubernetes.io/hostname: clq-cubestack-node-3
  desiredState:
    dns-resolver:                  # 仅 VM_HOST_DNS 非空时生成
      config:
        search: []
        server: [223.5.5.5, 114.114.114.114]
    interfaces:
    - name: br0
      type: linux-bridge
      state: up
      copy-mac-from: enp1s0
      ipv4:
        enabled: true
        dhcp: false
        auto-dns: false
        address: [{ip: 10.66.3.161, prefix-length: 24}]
      ipv6: {enabled: false}
      bridge:
        options: {stp: {enabled: false}}
        port: [{name: enp1s0}]
    - name: enp1s0
      type: ethernet
      state: up
      ipv4: {enabled: false, auto-dns: false}
      ipv6: {enabled: false}
    routes:
      config:
      - {destination: 0.0.0.0/0, next-hop-address: 10.66.3.254, next-hop-interface: br0}
```

同网段规划要点：

- 宿主机 IP 原样迁到 `br0`(同 IP/前缀/网关)，uplink 去掉 IPv4；`copy-mac-from`
  保持原 MAC，SSH/Node 引用 IP 不变。
- VM 使用与该 `br0` 相同的网段、前缀、网关、DNS；IP 必须从同网段空闲池分配，避开
  节点 IP、网关、MetalLB 池/registry VIP、其他 DHCP 地址，避免与宿主机/K8s 冲突。
- 同网段是二层直连，**不需要**给宿主机增加额外回程路由或 SNAT；VM 默认网关就是物理
  网关(如 `10.66.3.254`)，宿主机与 VM、VM 与外部都通过 `br0` 的 L2 转发。
- 若 VM 走平台 per-VM NAD，使用静态 IPAM(或 guest 内 cloud-init 静态配置)；共享
  `cnv-bridge` NAD 无 IPAM 仅用于 verify/兜底：

```json
{
  "cniVersion": "0.3.1",
  "name": "vm-underlay",
  "type": "cnv-bridge",
  "bridge": "br0",
  "macspoofchk": true,
  "vlan": 0,
  "ipam": {
    "type": "static",
    "addresses": [{"address": "10.66.3.201/24", "gateway": "10.66.3.254"}],
    "routes": [{"dst": "0.0.0.0/0"}]
  },
  "dns": {"nameservers": ["223.5.5.5", "114.114.114.114"]}
}
```

- NAD 必须带 `k8s.v1.cni.cncf.io/resourceName: bridge.network.kubevirt.io/br0`；
  MAC 需唯一(`macspoofchk` 开启时由 guest/平台分配)；VLAN 非 0 时 NNCP bridge 与
  NAD 需使用同一 VLAN 配置。
- 若宿主与 VM 不同网段，则不能仅靠当前模板(copy host IP 到 br0)：需要额外的
  子接口/VLAN、路由转发/代理 ARP 或 NAT；当前工具只覆盖同网段主网络迁移。

## 9. 上游 KubeVirt VM 网络请求所需配置

上游 KubeVirt 使用 `bridge: {}` 绑定时，virt-launcher Pod 会请求节点资源
`bridge.network.kubevirt.io/br0`(由 CNAO `bridge-marker` 在 `br0` 存在后广告)，
以及 KubeVirt device plugin 的 `devices.kubevirt.io/kvm|tun|vhost-net`、VM spec 里的
CPU/内存 requests。网络侧需要同时满足：

1. NNCP 在 VM 宿主创建名为 `br0` 的 Linux bridge(名字与 NAD/注解一致，<=15 字符)；
2. 共享或 per-VM NAD 带 `k8s.v1.cni.cncf.io/resourceName: bridge.network.kubevirt.io/br0`
   (KubeVirt 的 network-resources-injector 会据此把该资源 request 注入 virt-launcher Pod)；
3. VM 调度到已运行 NNCP 并带 `cubestack.io/vm-host=true` 的节点。

VM 网络片段示例：

```yaml
apiVersion: kubevirt.io/v1
kind: VirtualMachine
metadata:
  name: vm-app-1
spec:
  runStrategy: Always
  template:
    spec:
      nodeSelector:
        cubestack.io/vm-host: "true"
      domain:
        devices:
          autoattachPodInterface: false
          interfaces:
          - name: underlay
            bridge: {}
        resources:
          requests:
            memory: 4Gi
      networks:
      - name: underlay
        multus:
          networkName: default/cnv-bridge   # 或平台 per-VM NAD
```

`verify_vm_support` 会检查每台 VM 宿主 NNCP `Available=True`、节点广告
`bridge.network.kubevirt.io/<bridge>` 及 NAD 资源注解；KubeVirt 已安装时还会检查
`devices.kubevirt.io/kvm` 资源。
