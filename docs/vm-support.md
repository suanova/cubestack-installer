# VM 支持前置(CNAO + nmstate + NNCP)运维手册

> 本文对应 installer 的 `VM_SUPPORT_ENABLED` 功能：CNAO linuxBridge、kubernetes-nmstate、VM 宿主 label 和 NNCP。
>
> OS 包(NetworkManager/KVM 模块)由 OS 团队/单独手动包负责；GPU 直通是可选的独立功能(`SRIOV_PASSTHROUGH_ENABLED`，见 `docs/sriov-metax-passthrough.md`)。详细设计见 `docs/vm-support-prerequisites-plan.md`，KubeVirt 原理见 `docs/kubevirt-architecture-and-deployment.md`。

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
# VM_HOST_DNS=""                   # 空=不改 DNS(预检会检查迁移是否会丢 DNS)
# VM_HOST_DNS_CHECK_NAME=""        # DNS 解析校验目标(默认 Harbor 域名; - = 跳过解析校验)
# VM_HOST_NET_MODE="auto"          # auto | explicit
# VM_HOST_NET_OVERRIDES="worker01=ens3,<ip>/<prefix>,<gateway>"
```

`CNAO_ENABLED` / `NMSTATE_ENABLED` 是子开关：留空（或未设置）时跟随总开关 `VM_SUPPORT_ENABLED`，
显式 `true`/`false` 时独立生效。三个模块各自只认自己的开关（`18_cnao.sh` → `CNAO_ENABLED`、
`19_nmstate.sh` → `NMSTATE_ENABLED`、`20_vm_support.sh` → `VM_SUPPORT_ENABLED`），因此：

- `VM_SUPPORT_ENABLED=true`（子开关留空）→ 部署 CNAO + nmstate + vm_support；
- `VM_SUPPORT_ENABLED=true CNAO_ENABLED=false` → 跳过 CNAO（需外部已提供，否则 `vm_support` 预检失败）；
- `--enable vm_support` 持久化 `VM_SUPPORT_ENABLED=true`，默认连带 CNAO + nmstate；
- `--enable cnao` / `--enable nmstate` 只持久化对应子开关、只部署该组件，不会连带其余两个；
- `verify_vm_support` 只在 `VM_SUPPORT_ENABLED=true` 时执行完整校验（单独组件启用不含 label/NNCP）。

`CNAO_VERSION` / `NMSTATE_VERSION` 由 `versions/base.yaml` 生成，默认 v0.103.0 / v0.87.0。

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

安装顺序：Multus → CNAO(linuxBridge) → nmstate operator → vm-host label → handler → NNCP → cni-static 就绪 label。

离线安装时，镜像 tar 分别位于版本树的 `offline-files/cnao/` 与 `offline-files/nmstate/`。

## 4. 验证

```bash
sudo ./deploy-cluster.sh --steps verify_vm_support
```

检查项：

- CNAO `NetworkAddonsConfig/cluster` Available；节点有 `/opt/cni/bin/cnv-bridge`。
- nmstate operator/handler Running；每节点 NNCP `Available=True`。
- 节点标签与 `VM_HOSTS` 一致：选中节点均带 `cubestack.io/vm-host=true` 与
  `cubestack.io/cni-static=true`，且不存在 `VM_HOSTS` 之外带这两种标签的节点。
- 节点无 libvirt/qemu；KVM/NetworkManager 就绪。
- 共享 `cnv-bridge` NAD 可创建；dummy+linux-bridge 测试 NNCP 可用并清理。
- 节点 `/opt/cni/bin/cnv-bridge` 与 `/opt/cni/bin/static` 均存在，且带
  `cubestack.io/cni-static=true` 就绪标签（`vm_support` 仅在 NNCP Available 后自动打）。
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

自动回滚语义：`NNCP apply` 失败（含 SSH 瞬断但 API 已接受对象）、NNCP 未 `Available` 或健康检查/DNS
校验失败时，工具会删除 NNCP 并立即执行节点侧回滚；只有 **NNCP 确认删除且节点回滚成功** 后才解除
看门狗定时器（残留 NNCP 会在 API 恢复后重新迁移网络）。删除或回滚未确认时保留看门狗、清除
`rollback-applied`，若看门狗仍在倒计时则超时后可再执行一次回滚；**看门狗是一次性定时器，可能
已触发/过期且不会自动续期**，此时恢复为手工操作：先清理残留 NNCP（`kubectl delete nncp <name>`），
再执行 `vm-host-nncp.sh --rollback --nodes <node> --yes`。手动 `--rollback` 同样
要求 NNCP 删除确认，删除失败时不执行节点恢复。回滚脚本会清掉备份后新增的 `/etc/netplan` 与 NM
连接文件再拷回备份；`rollback-applied` 标记在 `netplan generate` 与 `netplan apply` 都成功后写入，
迟到的定时器据此跳过、不会重复覆盖现场。

## 6. 注意

- 调度约定：CNAO/nmstate 的非 DaemonSet 组件默认钉到 master（`node-role.kubernetes.io/control-plane` nodeSelector + tolerations）—— 包括 CNAO operator Deployment / `placementConfiguration.infra`、nmstate operator Deployment 以及 NMState CR 的 `infraNodeSelector`/`infraTolerations`（webhook/metrics/console-plugin）；`bridge-marker`、`cni-default-plugins` 与 `nmstate-handler` 等 DaemonSet 保持节点级调度（handler 仍只落带 `cubestack.io/vm-host=true` 的 VM 宿主）。
- CNAO 与 Multus 只能有一个 owner；本实现使用模型 B(复用 `09_multus.sh`)。
- per-VM `cnv-bridge` NAD/IPAM 由平台控制器(如 `cubestack-ipam`)创建，installer 不覆盖。
- 应用 NNCP 是节点主网络迁移：会短暂断网，必须维护窗口 + 一次一台 + 看门狗。
- GPU VM 一般不可热迁移；本功能本身不安装直通 Operator(可选 MetaX vendor stack 直通见 `docs/sriov-metax-passthrough.md`)。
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
- underlay NAD 的 `ipam.type: static` 由节点本地 `/opt/cni/bin/static` 执行（只回写 NAD
  中写死的地址/网关，不分配/不记账/不检冲突）。该二进制由 CNAO `cni-default-plugins`
  带入，但 installer 不再隐含假设：`vm-host-preflight` 与 `verify_vm_support` 都会检查
  `test -x /opt/cni/bin/static`，缺失即失败（否则 virt-launcher 会卡在 CNI-ADD）。
  预检通过且该节点 NNCP `Available` 后 `vm_support` 才会打 `cubestack.io/cni-static=true`
  就绪标签（可用 `VM_HOST_CNI_STATIC_LABEL_KEY/VALUE` 覆盖），供 operator 判断
  `UnderlayUnavailable` 并门控 underlay VM 调度；未就绪/失败节点的标签会被回退。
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
3. VM 调度到已运行 NNCP 并带 `cubestack.io/vm-host=true` 的节点（underlay VM 还要求
   `cubestack.io/cni-static=true` 就绪标签，见 §11 节点标签契约）。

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

## 10. OS 团队预安装与 NetworkManager 配置要求

installer **假设 NetworkManager 已由 OS 团队安装并配置好**，不再安装 OS 包；预检只读且
fail-closed，以下任一项不满足都会在 `vm_support` 预检阶段失败（不会进入打 label/NNCP）。

### 10.1 基础前提

- OS：Ubuntu 22.04 / 24.04 amd64；节点无 `libvirt*`/`qemu-kvm`/`virtinst`（`virt-launcher`
  Pod 自带 qemu/libvirt）。
- KVM：`/dev/kvm` 存在、CPU 支持 `vmx/svm`；节点本身是 VM 时需宿主开启 nested
  (`/sys/module/kvm_intel/parameters/nested=Y`)。
- 账号：`NODES` 中的 SSH 用户（默认 `ubuntu`）可免密登录且具备 `sudo -n`（安装器配置
  备份/看门狗/回滚及 `nmcli` 检查需要）。
- 软件：`network-manager` 包已安装，`NetworkManager.service` 为 `enabled` + `active`，
  `nmcli` 可用（安装后不要保持 disabled/masked）。
- CNI 插件：CNAO `cni-default-plugins` 必须在节点安装 `/opt/cni/bin/cnv-bridge` 与
  `/opt/cni/bin/static`；后者用于 underlay NAD 的 `ipam.type: static`，缺失时预检直接失败。

### 10.2 NetworkManager 必须接管物理网卡

Ubuntu stock `/usr/lib/NetworkManager/conf.d/10-globally-managed-devices.conf` 默认
`unmanaged-devices=*,except:type:wifi,except:type:gsm,except:type:cdma`，会把物理网卡也
标记为 unmanaged。OS 团队需在 `/etc/NetworkManager/conf.d/` 用**同名文件覆盖**
（只排除 K8s 虚拟接口，物理 uplink/网桥必须由 NM 管理）：

```bash
install -d -m 0755 /etc/NetworkManager/conf.d
cat > /etc/NetworkManager/conf.d/10-globally-managed-devices.conf <<'EOF'
[keyfile]
unmanaged-devices=interface-name:cali*;interface-name:tunl*;interface-name:vxlan.calico;interface-name:vxlan-v6.calico;interface-name:kube-ipvs0;interface-name:nodelocaldns
EOF
```

（`calico.conf` / `k8s.conf` 可保留同样排除项；不要包含物理网卡名。）

### 10.3 netplan 配置

目标 uplink 的 netplan 必须 `renderer: NetworkManager`，并保持单默认路由、普通以太网口、
唯一静态 IPv4（`auto` 模式要求；DHCP/bond/VLAN/多路由需改用
`VM_HOST_NET_MODE=explicit` + `VM_HOST_NET_OVERRIDES`）：

```yaml
# /etc/netplan/50-cloud-init.yaml（示例）
network:
  version: 2
  renderer: NetworkManager
  ethernets:
    enp1s0:
      dhcp4: false
      addresses: ["10.66.3.161/24"]
      routes:
        - to: default
          via: 10.66.3.254
      nameservers:
        addresses: [223.5.5.5, 114.114.114.114]
```

切换后执行 `netplan generate && netplan apply`。OS 团队**不要预创建 `br0`**：br0 由
installer 的 NNCP 创建（`copy-mac-from <uplink>`、IP/默认路由迁到 br0、uplink 关闭 IPv4）；
若节点已完成迁移（存在 `${VM_HOST_BRIDGE}` 且为单 port + 唯一静态 IPv4），installer 会
识别并幂等重放 NNCP。

### 10.4 DNS 与 `[global-dns]` 注意

- `VM_HOST_DNS` 为空（默认）时 installer 不改节点 DNS。预检会采集**当前默认路由接口**的
  DNS 来源（NM 连接 `ipv4.dns/ipv6.dns`、`/etc/resolv.conf`、NM global-dns、systemd-resolved）：
  - 若 DNS 已是全局（NM `[global-dns-domain-*] servers=`、systemd-resolved 全局 DNS、或
    NM `dns=none` + 静态 resolv.conf），迁移到 `br0` 不影响解析；
  - 若 DNS 只在原 uplink 的 NM 连接/受 NM 管理的 resolv.conf 上（非全局），预检会 **fail**
    （要求设置 `VM_HOST_DNS` 或改为全局 DNS）；直接运行 NNCP 工具时降为告警，并在 apply 后
    校验 `br0`/全局 DNS，失败则走看门狗回滚。需要确定性时设置 `VM_HOST_DNS`。
- 若配置 `VM_HOST_DNS` 让 NNCP 写 `dns-resolver`，前提是节点
  `/etc/NetworkManager/conf.d/` 中**没有** `[global-dns]`/`[global-dns-domain-*]` 配置（包括
  kubespray 在 NM active 时写入的 `dns.conf`）；否则 NetworkManager 会报
  `Global DNS configuration already set via configuration file`。
  - 检测到 global-dns 配置时，installer 不会静默跳过：若已有**真正的全局 DNS**
    （`servers=`/systemd-resolved 全局 DNS），跳过 NNCP 并告警；若只有接口 DNS，则沿用该连接
    DNS 并在 apply 后校验 `br0`；两者都没有时**预检/生成直接失败**，需先由 OS 团队配置全局 DNS。
  - 注意 kubespray 的 `dns.conf` 通常只有 `[global-dns] searches/options`，没有 `servers=`；
    这种“段存在但无全局服务器”的情况不能当作 DNS 已配置。
- 节点已完成迁移（默认路由已经在 `${VM_HOST_BRIDGE}`）时，NNCP 重放不会重写 `dns-resolver`；
  因此 installer 会要求 `br0` 连接或系统全局 DNS 确实存在，否则拒绝重放并提示由 OS 团队配置，
  避免“设置了 `VM_HOST_DNS` 但重放被跳过、节点仍无 DNS”。
- apply 后与 `verify_vm_support` 都会做**真实解析校验**：目标由 `VM_HOST_DNS_CHECK_NAME` 指定
  （默认 `${HARBOR_MIRROR_REGISTRY}`，即 Harbor 域名；设为 `-` 跳过解析、只检查 DNS 配置）。
  - `vm-host-preflight` 也会用同一目标做只读解析校验，失败直接阻断（不会进入 label/NNCP）。
  - 若 `VM_HOST_DNS` 非空且 NNCP 写入了 `dns-resolver`，会优先直接向这些 DNS server 查询
    （`dig`/`nslookup`）；否则用节点系统 resolver（`getent ahostsv4`）。
  - 解析失败时 `health_check` 失败 → 立即节点侧回滚并解除看门狗；`verify_vm_support` 直接失败。
  - 离线/air-gapped 环境请把 `VM_HOST_DNS_CHECK_NAME` 设为**内部可解析域名**（如内部 Harbor
    或 NTP FQDN），不要依赖公网域名；确实不需要解析校验时显式设为 `-`。

### 10.5 OS 团队验收命令

```bash
systemctl is-active NetworkManager                              # active
nmcli -t -f DEVICE,STATE device status | grep '^enp1s0:connected'   # 非 unmanaged/disconnected
ip -4 -o addr show dev enp1s0                                   # 唯一静态 IPv4
ip route show default                                           # 单默认路由
ls /dev/kvm                                                     # 存在
test ! -e /usr/sbin/libvirtd && ! command -v virsh && ! command -v qemu-kvm
test -x /opt/cni/bin/cnv-bridge && test -x /opt/cni/bin/static   # CNAO cni-default-plugins
```

满足以上条件后 installer 侧重复执行 `deploy-cluster.sh --steps vm_support --yes` 是幂等的
（label 覆盖、handler 等待、NNCP apply/replay、看门狗取消均可重复执行）。

## 11. 节点标签契约(installer ↔ operator)

installer 通过两个节点标签向 operator/VMEnvironment 控制器暴露 VM 宿主与 underlay 就绪状态；
默认键值即跨仓契约（可用 `cluster.defaults.conf` 的 `VM_HOST_*_LABEL_KEY/VALUE` 覆盖，
消费方必须读取同一配置值，默认勿改）：

| 标签 | 默认值 | 写入时机 | 语义 / 消费方 |
|---|---|---|---|
| `cubestack.io/vm-host` | `true` | `vm_support` 在 `nmstate-handler` 等待前打上（`NMState/nmstate` 的 `nodeSelector` 依赖它） | 选中的 VM 宿主；VM/VMPool `nodeSelector` 使用 |
| `cubestack.io/cni-static` | `true` | `vm_support` 在每台节点 NNCP `Available` 且健康检查通过后才打上 | underlay static IPAM 就绪能力（`/opt/cni/bin/static` 可由 installer 探测但控制器不能读节点文件系统）；控制器据此判断 `UnderlayUnavailable`，并应同时要求 `vm-host` 与 `cni-static` 才调度 underlay VM |

生命周期与失败语义：

- 预检前不改任何标签；预检失败不会留下标签。
- `handler` 等待或 NNCP apply/健康检查失败时，`vm_support` 的 EXIT 钩子会移除
  NNCP 未 `Available` 节点的两个标签（已就绪节点保留）；`cni-static` 不会出现在没有 `br0` 的节点上。
- 卸载（`UNINSTALL: 1`）按**两个标签的并集**清理节点，部分失败残留的单一标签也会被移除；
  `br0`/NetworkManager 回滚仍用 `vm-host-nncp.sh --rollback` 显式执行。
- `verify_vm_support` 校验两个标签的集合与 `VM_HOSTS` **完全一致**（无缺失/无多余）。
