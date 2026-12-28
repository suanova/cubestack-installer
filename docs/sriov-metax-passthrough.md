# GPU 直通(MetaX vendor stack + KubeVirt 白名单)

> 对应 installer 的 `SRIOV_PASSTHROUGH_ENABLED`（默认 `false`；开关名沿用 Story #236，
> 现状为 MetaX vendor stack GPU 直通）。本功能**不包含 SR-IOV Network Operator**、不创建
> `SriovNetworkNodePolicy`、不处理网卡/RoCE VF：按 2026-12-28 架构决策，GPU 直通优先由
> 厂商 GPU 栈负责，MetaX GPU Operator 自身负责把整卡绑定 `vfio-pci` 并暴露
> `metax-tech.com/vfio-gpu`；SR-IOV Network Operator 仅保留为“厂商 GPU 栈不支持直通的
> GPU fallback”，如需引入应单独 PR 且仅限 GPU 资源（无 RoCE/网络 VF 场景）。
>
> 节点侧 IOMMU/ACS、`vfio-pci` 内核模块与 guest 内驱动**不在本功能范围**（属于节点 OS 配置）。

## 1. 产物与顺序

1. **MetaX vendor stack（`06_metax_gpu.sh`，唯一 writer）**：
   当 `SRIOV_PASSTHROUGH_ENABLED=true` 时，本模块把 MetaX `ClusterOperator` 配成 vfio 直通：
   - `spec.vendor.vendorID=0x9999`、`domain=metax-tech.com`、`charDev=mxcd`、`driver=metax`、
     `virtDriver=vfio-pci`（缺 vendor 字段会让 labelgen 把 `gpu.installed` 置 false，
     MetaX 全部 DaemonSet 缩到 0，`metax-tech.com/gpu` 与 `metax-tech.com/vfio-gpu` 都不出现）；
   - `driver.vfioConfig`：逐目标节点写 `nodeName` 与 `gpus`（`METAX_VFIO_GPUS` 默认 `all`，
     也可写显式编号 `0,1,2`；空值/非法格式 fail-fast；目标节点先解析为 K8s node name 并校验
     存在、含 MetaX PCI 设备 vendor `0x9999`）。
   关闭开关时只清空 chart 自带的 `vfioConfig` 样例，保持默认安装不变。

2. **KubeVirt 白名单（`55_sriov_passthrough.sh`，排在 `54_platform_modules.sh` 之后）**：
   - 等待平台 operator 创建 KubeVirt CR（`KUBEVIRT_CR_WAIT_TIMEOUT`，默认 120s；仍缺失则跳过
     且不写安装登记，KubeVirt 就绪后重跑即可）；
   - 等待 MetaX vendor stack 就绪：`ClusterOperator` 的 vendor 字段/`vfioConfig` 与配置一致，
     且**每个目标节点** `metax-tech.com/vfio-gpu` allocatable > 0（`METAX_VFIO_READY_TIMEOUT`，
     默认 300s；未就绪不写 KubeVirt 配置）；
   - 在修改 KubeVirt 前先写入并读回校验 `sriov_passthrough` 的 `installing` 安装登记（中断后
     可由支持的单组件卸载清理）；随后 patch KubeVirt
     `spec.configuration.permittedHostDevices.pciHostDevices`：
     - 资源名 = `${SRIOV_RESOURCE_PREFIX}/${SRIOV_RESOURCE_NAME}`（默认 `metax-tech.com/vfio-gpu`）；
     - selector 必须显式配置 `KUBEVIRT_PCI_VENDOR_SELECTOR`（逗号分隔 `VVVV:DDDD`；MetaX
       MXC500 为 `9999:4001`，其他型号/厂商按 `lspci -nn` 填写；**不做 9999:* 自动扫描**）；
     - `KUBEVIRT_HOST_DEVICE_EXTERNAL_PROVIDER`（默认 `true`）控制条目是否带
       `externalResourceProvider: true`（MetaX vendor 设备插件为外部 provider；`false` 用于
       KubeVirt 内置 host-device 插件的厂商）；
     - 保留其他 `resourceName` 的条目，仅替换本资源名的条目。

   verify 模块 `56_verify_sriov_passthrough.sh`（`--steps verify_sriov_passthrough`）以同一总开关
   为门禁，断言 MetaX CR vendor 字段/`vfioConfig`、目标节点 `metax-tech.com/vfio-gpu` 可分配且
   由 MetaX `gpu-device` 设备插件（DaemonSet/目标节点 Ready Pod）注册、KubeVirt 白名单与显式配置
   完全一致；IOMMU/`vfio-pci` 只告警。

> 该模块**不**安装 SR-IOV Network Operator、不使用 sriov chart/离线镜像、不删除任何 SR-IOV CRD
> 或外部 SR-IOV 资源；卸载只撤销本模块写入的 KubeVirt `permittedHostDevices` 条目。

## 2. 前置

- `VM_SUPPORT_ENABLED=true`：VM 宿主 label、CNAO linuxBridge、nmstate/NNCP 已就绪
  （见 `docs/vm-support.md`）。
- `METAX_GPU_ENABLED=true`：MetaX GPU Operator 已安装（`metax-tech.com/gpu`）。
- 显式提供 `KUBEVIRT_PCI_VENDOR_SELECTOR`（启用 KubeVirt 白名单时必填；MetaX MXC500 为
  `9999:4001`，node43 也观察到其他型号 `9999:4000`/`9999:4018`——请按实际卡型号填写）。
- 节点 OS（由 OS 团队/手动包负责）：BIOS/内核开启 IOMMU、`vfio-pci` 可用、GPU 的 PF 未被
  宿主驱动/其他插件独占；无 libvirt/qemu 包。Hygon CPU 上若内核参数缺少 `intel_iommu=on`
  可能触发上游 config-daemon 检查/重启（属节点 OS 前置，installer 不自动改 grub）。
- KubeVirt（由 `cubestack-operator` 安装）：本模块排在平台层之后，会等待 KubeVirt CR；
  仍未出现时跳过并告警，KubeVirt 就绪后**重跑** `--steps sriov_passthrough` 补齐
  （`REPEAT: 1` 幂等；无需 `--fresh`）。

## 3. 配置

`cluster.conf`：

```bash
VM_SUPPORT_ENABLED=true
VM_HOSTS="worker01,worker02"
METAX_GPU_ENABLED=true

SRIOV_PASSTHROUGH_ENABLED=true

# 目标节点（空=复用 VM_HOSTS；hostname 或 IP，解析为 K8s node name 写 driver.vfioConfig）
# METAX_VFIO_NODES="worker01,worker02"
# 兼容旧名: SRIOV_POLICY_NODES="worker01,worker02"

# 每节点 gpus: all(默认) 或逗号分隔编号(如 0,1,2)；空/非法会 fail-fast
# METAX_VFIO_GPUS=all

# 资源名（默认 metax-tech.com/vfio-gpu，需与 MetaX vendor stack 一致）
# SRIOV_RESOURCE_PREFIX="metax-tech.com"
# SRIOV_RESOURCE_NAME="vfio-gpu"

# KubeVirt permittedHostDevices: selector 必须显式配置（不做 lspci 自动扫描）
# MetaX MXC500: 9999:4001；多型号可逗号分隔
KUBEVIRT_PCI_VENDOR_SELECTOR="9999:4001"
# KUBEVIRT_PERMITTED_HOST_DEVICES_ENABLED=true
# 外部设备插件(vendor stack)为 true；KubeVirt 内置 host-device 插件设 false
# KUBEVIRT_HOST_DEVICE_EXTERNAL_PROVIDER=true
# KUBEVIRT_CR_WAIT_TIMEOUT=120
# METAX_VFIO_READY_TIMEOUT=300

# 其余 MetaX 参数（驱动策略/namespace/chart 等）见 docs/metax-gpu-operator.md
```

布尔子开关 `KUBEVIRT_PERMITTED_HOST_DEVICES_ENABLED` /
`KUBEVIRT_HOST_DEVICE_EXTERNAL_PROVIDER` 与总开关一致，支持 `true|false/1|0/yes|no/on|off`
（大小写不敏感）。

## 4. 使用

`deploy-cluster.sh` 自动按模块顺序执行（MetaX GPU → 平台层 → KubeVirt 白名单）：

```bash
sudo ./deploy-cluster.sh --list    # 查看计划（含 sriov_passthrough 位于 platform_modules 之后）
sudo ./deploy-cluster.sh --steps sriov_passthrough
sudo ./deploy-cluster.sh --steps verify_sriov_passthrough
```

`--enable sriov_passthrough` 会把开关持久化为 `SRIOV_PASSTHROUGH_ENABLED=true` 并立即部署。
若要启用/调整 vfio 目标节点或 `gpus`，需要让 `06_metax_gpu.sh` 重新渲染 MetaX
`ClusterOperator`（该模块 `REPEAT:0`，首次安装时生效；存量集群变更需按 MetaX 模块的断点状态
规则重跑/清状态后重部署），再重跑 `--steps sriov_passthrough` 更新 KubeVirt 白名单。

## 4.1 四厂商扩展说明

KubeVirt 白名单配置本身不绑定 MetaX：`KUBEVIRT_PCI_VENDOR_SELECTOR` 显式接受任意
`VVVV:DDDD`，`KUBEVIRT_HOST_DEVICE_EXTERNAL_PROVIDER` 区分 vendor 外部设备插件与 KubeVirt
内置 host-device 插件，因此 NVIDIA（`10de:*`）、MetaX（`9999:*`）、T-Head、AMD（`1002:*`）
等均可通过显式配置接入。本 PR 只落地 MetaX vendor stack 的直通配置与验证；NVIDIA vfio
接线、T-Head/AMD 的 vendor stack 或 GPU-only SR-IOV fallback 及硬件验证按 VMEnvironment
设计支持矩阵分别在后续 PR/issue 推进（cubestack #705 / #706），未验证组合不在本模块默认启用。

## 5. 验证（含 VMI 冒烟）

`verify_sriov_passthrough` 覆盖：

- MetaX `ClusterOperator` vendor 字段(`0x9999`/`metax-tech.com`/`mxcd`/`metax`/`vfio-pci`)与
  `driver.cmInit.vfio.vfio` 含目标节点及非空 `gpus`（与配置的 `METAX_VFIO_GPUS` 一致）；
- MetaX `gpu-device` 设备插件归属：`ClusterOperator spec.devicePlugin.deploy=true`、对应
  DaemonSet 存在且镜像属 MetaX stack、每个目标节点有该 DaemonSet 的 Ready Pod；
- 目标节点 `metax-tech.com/vfio-gpu` allocatable > 0；
- KubeVirt `permittedHostDevices` 含且仅含配置的 selector 集合，`externalResourceProvider`
  与配置一致；featureGates 含 `HostDevices`（缺省仅告警，由 cubestack-operator chart 默认开启）；
- MetaX `metax-vfio-config` ConfigMap 情况（存在性/空内容告警）；
- 节点 IOMMU / `vfio-pci` 只告警。

完整 VMI 设备分配验证（需要可启动镜像）手工执行：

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
kubectl get vmi vfio-gpu-smoke -w   # 期望 Running / virt-launcher 拿到直通设备
```

> guest 内 MetaX 驱动不在本功能范围。

## 6. 边界

- 本模块只做 MetaX vendor stack 直通 + KubeVirt 白名单；**不**安装 SR-IOV Network Operator、
  不创建 `SriovNetworkNodePolicy`、不处理 NIC/RoCE VF（无功能需要 RoCE VF；如未来引入 GPU
  fallback 需单独 PR 且仅限 GPU 资源）。
- `metax-tech.com/vfio-gpu` 是整卡/独占直通资源；直通期间 MetaX 设备插件可能暂停
  `metax-tech.com/gpu`（取决于 MetaX operator 行为），同一节点不要同时混跑容器 GPU 与 VM 直通。
- 直通设备/VM 一般**不可热迁移**；NVIDIA/T-Head/AMD 的直通接线与验证状态见 VMEnvironment
  设计支持矩阵（不在本模块范围）。

## 7. 卸载 / 回滚

单组件卸载需显式调用模块的卸载分支；仅修改 `SRIOV_PASSTHROUGH_ENABLED` 或运行
`--steps sriov_passthrough` 都不会清理（开关只影响全量部署是否调度本模块，显式 `--steps`
还会把该开关导出为 `true` 并走安装/幂等收敛）：

```bash
sudo CUBESTACK_MODULE_ACTION=uninstall bash deployments/scripts/modules/03_addon/55_sriov_passthrough.sh
```

> **卸载范围与所有权**：本模块只移除 KubeVirt `permittedHostDevices` 中
> `resourceName = ${SRIOV_RESOURCE_PREFIX}/${SRIOV_RESOURCE_NAME}` 的条目；**不会**修改
> MetaX `ClusterOperator`（MetaX 配置由 `metax_gpu` 模块唯一管理/卸载），也**不会**删除任何
> SR-IOV CRD/外部资源。卸载前必须存在本安装器的安装登记
> `kube-system/cubestack-install-record` 中的 `sriov_passthrough`（否则跳过并保留）；登记读取
> 失败直接中止且不做修改。
>
> **中断/旧版本残留恢复**：若首次安装在写入安装登记前被中断，或从旧版本（曾创建 SR-IOV
> CRD/policy/MetaX patch 的版本）升级而来、登记缺失，自动卸载会跳过。请手工核对：
> 1) `kubectl -n <kubevirt ns> get kubevirt kubevirt -o yaml`，移除 `permittedHostDevices`
>    中 `resourceName=metax-tech.com/vfio-gpu` 的条目（或确认无残留）；
> 2) `kubectl -n <metax ns> get clusteroperator cluster-operator -o yaml`，确认 vendor/vfio
>    配置是否为预期值（恢复默认由 `metax_gpu` 模块重新部署/清状态后重装负责）；
> 3) 如仍有旧版 SR-IOV operator/CRD 残留，按 SR-IOV operator 自身文档清理（本模块不触碰）。

同时把 `cluster.conf` 中 `SRIOV_PASSTHROUGH_ENABLED` 改为 `false`，避免后续全量部署重新写入。

## 8. 故障排查

| 现象 | 排查 |
|---|---|
| MetaX 全部 DS 缩到 0 / 无 `metax-tech.com/gpu` | `kubectl -n metax-operator get clusteroperator cluster-operator -o yaml` 看 vendor 字段是否为 `0x9999/metax-tech.com/mxcd/metax` 且 `virtDriver=vfio-pci` |
| 无 `metax-tech.com/vfio-gpu` allocatable | 检查 `spec.driver.cmInit.vfio.vfio` 是否含目标节点且 `gpus` 非空；`kubectl get nodes -o json` 看 allocatable；检查节点 IOMMU/vfio-pci |
| `55` 报无法解析目标节点 | 检查 `METAX_VFIO_NODES`/`SRIOV_POLICY_NODES`/`VM_HOSTS` 是 K8s node name 或能反查 IP；`kubectl get nodes -o wide` |
| KubeVirt 白名单未写入 | 检查 `KUBEVIRT_PCI_VENDOR_SELECTOR` 显式值；确认 KubeVirt CR 已存在；重跑 `--steps sriov_passthrough` |
| VMI 调度失败 | 核对 KubeVirt CR `permittedHostDevices` 与 `HostDevices` feature gate；`virt-launcher` 日志 |
