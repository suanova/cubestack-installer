# SR-IOV 可选直通 + MetaX GPU vfio-passthrough

> 对应 installer 的 `SRIOV_PASSTHROUGH_ENABLED`（默认 `false`）。这是一个**单一 install-time opt-in**：
> 不开时 installer 不安装 SR-IOV Network Operator、不创建 `SriovNetworkNodePolicy`、不改 MetaX /
> KubeVirt 配置；打开后把 MetaX GPU 以 `metax-tech.com/vfio-gpu` 暴露给 KubeVirt VMI。
>
> 节点侧 IOMMU/ACS、`vfio-pci` 内核模块与 guest 内驱动**不在本功能范围**（属于节点 OS 配置）。

## 1. 产物与顺序

模块 `55_sriov_passthrough.sh`（排在 `54_platform_modules.sh` 之后，`--steps sriov_passthrough`）按顺序执行：

1. 从 `offline-files/sriov/` 把 SR-IOV v1.7.0 镜像 tar 推到集群内置 registry 的 `sriov/` 命名空间；
2. `helm upgrade --install sriov-network-operator`（**恒用仓库内 vendored 原版 chart tgz**：
   `deployments/cubestack-addon/sriov/sriov-network-operator-chart-1.7.0.tgz`；脚本临时解压
   `crds/` 预应用并生成临时 `values.yaml`，仓库不保留解压后的 YAML；`configDaemonNodeSelector`
   设为 `kubernetes.io/os=linux`，因为 kubespray 节点没有 `node-role.kubernetes.io/worker` label）；
3. 按直通节点逐台创建 `SriovNetworkNodePolicy`（`deviceType: vfio-pci`、`linkType: eth`、
   `isRdma: false`、`nicSelector.pfNames`/`nicSelector.rootDevices`、`numVfs`），等 `SriovNetworkNodeState.syncStatus=Succeeded`；
4. 等节点 `allocatable[<resourcePrefix>/<resourceName>] > 0`（默认 `metax-tech.com/vfio-gpu`）；
5. patch MetaX `ClusterOperator`：`spec.vendor.virtDriver=vfio-pci` +
   `spec.driver.cmInit.vfio.vfio`（生成 `metax-vfio-config` ConfigMap）；
6. patch KubeVirt `permittedHostDevices.pciHostDevices`：资源
   `<resourcePrefix>/<resourceName>`、`externalResourceProvider: true`、厂商选择器 `9999:<device>`
   （平台模块存在时先等待 KubeVirt CR 出现，最长 `KUBEVIRT_CR_WAIT_TIMEOUT` 秒）。

调度位置：默认 `SRIOV_MASTER_PLACEMENT=true`，非 DaemonSet 的 SR-IOV operator Pod
（`sriov-network-operator` Deployment）通过 helm values 强制调度到 master（`node-role.kubernetes.io/control-plane`
nodeSelector + required 亲和 + master/control-plane/`node.kubernetes.io/unschedulable` toleration，
与 `master-placement.sh` 口径一致）；config-daemon / device-plugin / metrics-exporter 等
DaemonSet 不受约束。chart 默认 `admissionControllers.enabled=false`，不生成 webhook/injector
组件；Helm pre-delete hook Job 为 chart 内硬编码 preferred 亲和（仅卸载时短暂运行）。
显式 `SRIOV_MASTER_PLACEMENT=false` 可恢复 chart 默认调度。

verify 模块 `56_verify_sriov_passthrough.sh`（`--steps verify_sriov_passthrough`）以同一总开关为门禁，
断言 operator/config-daemon、非 DaemonSet Pod 位于 master（受 `SRIOV_MASTER_PLACEMENT` 门控）、
policy 字段、NodeState、allocatable、MetaX CR/ConfigMap 与 KubeVirt CR；
IOMMU/`vfio-pci` 只做告警。

## 2. 前置

- `VM_SUPPORT_ENABLED=true`：VM 宿主 label、CNAO linuxBridge、nmstate/NNCP 已就绪
  （见 `docs/vm-support.md`）。
- `METAX_GPU_ENABLED=true`：MetaX GPU Operator 已安装（`metax-tech.com/gpu`）。
- 节点 OS（由 OS 团队/手动包负责）：BIOS/内核开启 IOMMU、`vfio-pci` 可用、GPU 的 PF 未被
  宿主驱动/其他插件独占；无 libvirt/qemu 包。
- KubeVirt（由 `cubestack-operator` 安装）由平台模块异步创建；本模块排在
  `54_platform_modules` 之后，平台模块存在时会等待 KubeVirt CR 出现（默认 120s，
  `KUBEVIRT_CR_WAIT_TIMEOUT` 可调）。仍未出现时跳过 KubeVirt patch 并告警。
  模块声明 `REPEAT: 1`（幂等可重复执行）：KubeVirt 安装后**重跑** `--steps sriov_passthrough`
  （或再次全量部署）即可补齐 `permittedHostDevices`；重试无需 `--fresh`
  （`--fresh` 会清空全部断点状态并触发覆盖安装/平台数据保护门禁，影响范围远大于本补丁）。

## 3. 配置

`cluster.conf`：

```bash
VM_SUPPORT_ENABLED=true
VM_HOSTS="worker01,worker02"
METAX_GPU_ENABLED=true

SRIOV_PASSTHROUGH_ENABLED=true

# 直通节点（空=复用 VM_HOSTS；hostname 或 IP）
# SRIOV_POLICY_NODES="worker01"

# PF 选择：至少一项
#   · 网卡 PF 用 Linux 网口名（支持 eth0#0-7 写法）
SRIOV_PF_NAMES="eth0"
#   · GPU/加速卡无 netdev 时用 PCI BDF
# SRIOV_ROOT_DEVICES="0000:3b:00.0"
# SRIOV_NUM_VFS=8

# 资源名（默认 metax-tech.com/vfio-gpu）
# SRIOV_RESOURCE_PREFIX="metax-tech.com"
# SRIOV_RESOURCE_NAME="vfio-gpu"

# 单节点/不允许 drain 时
# SRIOV_DISABLE_DRAIN=true

# 非 DaemonSet operator Pod 默认钉 master；false=按 chart 默认
# SRIOV_MASTER_PLACEMENT=true

# MetaX vfio 配置（空 vfio 节点=SRIOV_POLICY_NODES；gpus 为空=由 MetaX 默认处理）
# METAX_VFIO_NODES="worker01"
# METAX_VFIO_GPUS=""

# KubeVirt permittedHostDevices：selectors 空=在直通节点用 lspci 自动采集 9999:<device>
#   （任一节点采集失败会中止并提示显式设置，不会写入 partial selector）
# KUBEVIRT_PCI_VENDOR_SELECTOR="9999:xxxx"
# KUBEVIRT_PERMITTED_HOST_DEVICES_ENABLED=true
# KUBEVIRT_CR_WAIT_TIMEOUT=120
```

其余默认值（命名空间、release 名、linkType、configurationMode、超时等）见
`cluster.defaults.conf` §4.5c。

执行：

```bash
sudo ./deploy-cluster.sh --steps sriov_passthrough
sudo ./deploy-cluster.sh --steps verify_sriov_passthrough
```

`--enable sriov_passthrough` 会把开关持久化为 `SRIOV_PASSTHROUGH_ENABLED=true` 并立即部署。

## 4. 离线镜像

镜像由 `container-image-mirror` 同步到 Harbor `mirrors/`（PR：
`feat/sriov-network-operator`，合并后 Actions 自动同步；同步完成前离线物化会因 Harbor
缺 tag 失败，属预期）。清单如下：

| 镜像 | tag |
| --- | --- |
| `ghcr.io/k8snetworkplumbingwg/sriov-network-operator` | v1.7.0 |
| `.../sriov-network-operator-config-daemon` | v1.7.0 |
| `.../sriov-network-operator-webhook` | v1.7.0 |
| `.../sriov-cni` | v2.10.0 |
| `.../ib-sriov-cni` | v1.3.0 |
| `.../ovs-cni-plugin` | v0.40.0 |
| `.../rdma-cni` | v1.6.0 |
| `.../sriov-network-device-plugin` | v3.11.0 |
| `.../network-resources-injector` | v1.10.0 |
| `.../sriov-network-metrics-exporter` | v1.2.0 |
| `quay.io/brancz/kube-rbac-proxy` | v0.23.0 |

`versions/base.yaml` 的 `sriov` 组：`virtualization/*` 按 `catalog_id` 钉版本；
`kube-rbac-proxy` 因当前 mirror pin 的 index 缺 v0.23.0 digest，按 Harbor mirror
`source_ref` + `sha256` digest 直钉（与 t-head exporter 同口径）。release 物化后 tar 落在版本树
`offline-files/sriov/`，模块逐镜像 `skopeo copy` 到内置 registry。任何缺失会 fail-fast 并点名 tar。

## 5. 验证（含 VMI 冒烟）

`verify_sriov_passthrough` 覆盖到"operator/非 DaemonSet Pod 调度位置 + 资源可分配 + MetaX/KubeVirt 配置正确"。完整的 VMI 设备
分配验证（需要可启动镜像）手工执行：

```yaml
apiVersion: kubevirt.io/v1
kind: VirtualMachineInstance
metadata:
  name: vfio-gpu-smoke
spec:
  domain:
    devices:
      hostDevices:
      - deviceName: metax-tech.com/vfio-gpu
        name: gpu1
      disks:
      - name: containerdisk
        disk: {bus: virtio}
  volumes:
  - name: containerdisk
    containerDisk:
      image: <可启动的容器盘镜像>
```

```bash
kubectl apply -f vfio-gpu-smoke.yaml
kubectl get vmi vfio-gpu-smoke -w   # 期望 Running / virt-launcher 拿到 VF
```

> guest 内 MetaX 驱动不在本功能范围。

## 6. 与非 VM GPU 负载 / RDMA 插件的边界

- 资源 `metax-tech.com/vfio-gpu` 的 VF 是**独占**直通；同一 PF 上仍有 `metax-tech.com/gpu`
  设备插件时，可分配量取决于 MetaX 驱动/VF 切分。verify 会在 `metax-tech.com/gpu=0` 时告警，
  升级/回归前请按现场确认。
- `10_rdma_shared_dev_plugin.sh` 是 **PF 共享**；需要 SR-IOV 独占 VF 的网卡场景应改用本模块的
  SR-IOV device plugin，而不是 RDMA shared plugin。二者不要对同一 PF 同时切 VF。
- 直通 VF 的 VM 一般**不可热迁移**。

## 7. 卸载 / 回滚

单组件卸载需显式调用模块的卸载分支；仅修改 `SRIOV_PASSTHROUGH_ENABLED` 或运行
`--steps sriov_passthrough` 都不会清理（开关只影响全量部署是否调度本模块，显式 `--steps`
还会把该开关导出为 `true` 并走安装/幂等收敛）：

```bash
sudo CUBESTACK_MODULE_ACTION=uninstall bash deployments/scripts/modules/03_addon/55_sriov_passthrough.sh
```

> ⚠ **卸载范围与保护要求**：本模块卸载会删除全部 7 个 SR-IOV CRD（`*.sriovnetwork.openshift.io`）
> 及其下**所有命名空间**的全部自定义资源（集群级删除，不止本模块创建的 policy）。执行前会检查：
> 安装登记 `kube-system/cubestack-install-record` 必须包含 `sriov_passthrough`（否则跳过并保留资源）；
> 且除本模块拥有的 `SriovNetworkNodePolicy`（命名空间 `SRIOV_NAMESPACE`，名称前缀
> `SRIOV_POLICY_NAME`）、`SriovOperatorConfig(<SRIOV_NAMESPACE>/default)` 和 operator 生成的
> `SriovNetworkNodeState(<SRIOV_NAMESPACE>)` 外，不得存在其他 SR-IOV 自定义资源
> （包括 `SriovNetwork` / `SriovIBNetwork` / `OVSNetwork` / `SriovNetworkPoolConfig`，以及
> 其他命名空间/前缀的 policy 或 operator config）。存在非本模块资源时卸载会在做任何修改前中止并列出清单；
> 请先备份/删除/迁移这些资源，或保留外部 SR-IOV operator 管理，再重试。

同时把 `cluster.conf` 中 `SRIOV_PASSTHROUGH_ENABLED` 改为 `false`，避免后续全量部署重新安装。
全集群覆盖安装/拆除时，`deployments/scripts/tools/k8s/cluster-teardown.sh --uninstall`
也会按安装登记反序调用同一卸载分支。

卸载分支（`CUBESTACK_MODULE_ACTION=uninstall`，优雅覆盖反序调用）会：

1. 删除本模块创建的 `SriovNetworkNodePolicy`；
2. 把 MetaX `ClusterOperator` 的 `virtDriver`/vfio 配置清空；
3. 从 KubeVirt `permittedHostDevices` 移除本资源条目；
4. `helm uninstall` 并清理全部 SR-IOV CRD（带 finalizer 清理；集群级删除，影响所有命名空间下该 kind 的全部资源）。

节点上的 VF 配置由 config-daemon 删除 policy 时恢复；**不会**回滚节点 IOMMU/vfio-pci 的
OS 配置（不在范围）。

## 8. 排查

| 症状 | 检查 |
| --- | --- |
| policy 一直不同步 | `kubectl -n sriov-network-operator get sriovnetworknodepolicy, sriovnetworknodestate -o yaml`；`kubectl -n sriov-network-operator logs ds/sriov-network-config-daemon` |
| `allocatable` 无资源 | `kubectl -n sriov-network-operator get ds,pods`；确认 `nicSelector.pfNames`/`rootDevices` 与 `numVfs`；确认 device plugin Ready |
| VMI 调度失败 | KubeVirt CR `permittedHostDevices` 与 `HostDevices` feature gate；`virt-launcher` 日志 |
| MetaX 配置未生效 | `kubectl -n metax-operator get cm metax-vfio-config -o yaml`；ClusterOperator `virtDriver=vfio-pci` |
| operator Pod 落到 worker / verify 报非 DaemonSet Pod 未位于 master | `kubectl -n sriov-network-operator get pods -o wide`；确认 `SRIOV_MASTER_PLACEMENT` 未被设为 false；重跑 `--steps sriov_passthrough` 应用 values；检查 master 带 `node-role.kubernetes.io/control-plane` 标签且污点在 toleration 覆盖范围内 |
| 镜像拉取失败 | registry `sriov/` 命名空间是否有全部 11 个 tag；`offline-files/sriov` tar 是否齐全 |
