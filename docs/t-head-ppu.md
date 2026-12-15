# T-Head 真武 PPU 部署与运维指南

本文面向在 CubeStack 集群中部署、验证和运维 T-Head 真武 PPU 的管理员。
Asight Compute 与 exporter 共存的详细操作见
[`t-head-ppu-asight-runbook.md`](t-head-ppu-asight-runbook.md)。

## 1. 概述

CubeStack 使用**官方 ACK 镜像**集成真武 PPU：

| 组件 | 作用 | 运行形态 |
|---|---|---|
| `ack-ppu-device-plugin` | 发现 PPU、注册 `alibabacloud.com/ppu` 资源 | DaemonSet(PPU 节点) |
| `gpu-prometheus-exporter-ppu` | 输出 DCGM 指标(dcgm-exporter + HGGC 适配层) | DaemonSet(hostNetwork,端口 9400) |

- 命名空间固定为 `thead-ppu`。
- 节点发现：NFD 的 `feature.node.kubernetes.io/pci-1ded.present=true`，或安装器 fallback
  标签 `thead.com/ppu.present=true`(两者 OR)。
- 资源名：`alibabacloud.com/ppu`(ACK 可能同时上报 `ppu-*` 切片资源)。
- 当前验收范围为**整卡分配**。CubeStack 不引入自研 device plugin、第三方 GPU
  调度栈、逻辑切片或硬件 MIG；M890/M890P 无硬件 MIG。

## 2. 前置条件

1. **KMD**：节点已加载与内核匹配的真武驱动，存在 `/dev/alixpu*`，`ppu-smi -L` 正常。
2. **内核构建环境**(由安装器代装 KMD 时需要)：`linux-headers-$(uname -r)`、`gcc`、
   `make`、`elfutils-libelf-devel`。
3. **SAIL SDK**(可选)：device plugin 运行不依赖；但 exporter 的 DaemonSet 会挂载节点
   `/opt/PPU_SDK`，该目录缺失时 exporter Pod 无法启动。不安装 SDK 时请关闭 exporter
   (`T_HEAD_PPU_EXPORTER_ENABLED=false`)，或先准备 SDK。验证冒烟 Pod 使用的 SDK
   路径是 `/usr/local/PPU_SDK`(与 exporter 的 `/opt/PPU_SDK` 不同)。
4. **节点标签**：NFD 的 PCI 标签，或安装器探测后打上的 `thead.com/ppu.present=true`。
5. **镜像**：device plugin 与 exporter 的离线 tar 已放入离线目录(见第 3 节)，
   或允许节点直拉 ACK registry。
6. **集群**：Kubernetes 已就绪，内置 registry 可用。

## 3. 离线资产

离线目录(以下称 `<T_HEAD_OFFLINE_DIR>`)位于版本树的 `t-head-ppu/` 下，
典型为 `deployments/offline-files/t-head-ppu/`。需要准备：

```text
<T_HEAD_OFFLINE_DIR>/
├── registry-cn-wulanchabu.ack.aliyuncs.com_acs_ppu-device-plugin_<tag>.tar
├── registry-cn-wulanchabu.ack.aliyuncs.com_acs_gpu-prometheus-exporter-ppu_<tag>.tar
├── ppu-driver-<version>-<kernel>.run        # KMD(可选, 由安装器代装时需要)
├── ppu_<hggcrt>_<os>-<version>.run          # SAIL SDK(可选)
└── linux-headers-<kernel>.deb               # KMD 编译所需头文件(可选)
```

在联网机器上导出镜像 tar(文件名需包含镜像 basename 与 tag，供安装器匹配)：

```bash
skopeo copy --override-os linux --override-arch amd64 \
  docker://registry-cn-wulanchabu.ack.aliyuncs.com/acs/ppu-device-plugin:<tag> \
  docker-archive:<T_HEAD_OFFLINE_DIR>/registry-cn-wulanchabu.ack.aliyuncs.com_acs_ppu-device-plugin_<tag>.tar
```

exporter 镜像同理，把路径中的 `ppu-device-plugin` 换成 `gpu-prometheus-exporter-ppu`。
安装器会把 tar 推入集群内置 registry；节点只从内置 registry 拉取镜像。

## 4. 配置项

配置写在 `cluster.conf`(模板 `cluster.conf.example`)。常用项：

| 变量 | 默认 | 说明 |
|---|---|---|
| `T_HEAD_PPU_ENABLED` | `true` | PPU 组件总开关；`false` 时运行时/device plugin 跳过 |
| `T_HEAD_PPU_NODES` | 空 | 显式指定 PPU 节点(hostname/IP，逗号或空格分隔)；空=自动探测 |
| `T_HEAD_PPU_NODE_LABEL` | `thead.com/ppu.present` | device plugin 调度的 fallback 标签 |
| `T_HEAD_PPU_ALLOW_NO_DEVICE` | `false` | `true`=无卡/探测失败时允许空跑(仅流水线/空跑用) |
| `T_HEAD_PPU_INSTALL_KMD` | `false` | 是否从离线目录安装 KMD |
| `T_HEAD_PPU_INSTALL_SDK` | `false` | 是否从离线目录安装 SAIL SDK |
| `T_HEAD_PPU_KMD_RUNFILE` | 空 | 指定 KMD runfile；空=自动匹配 `ppu-driver-*.run` |
| `T_HEAD_PPU_SDK_RUNFILE` | 空 | 指定 SDK runfile；空=自动匹配 `ppu_*.run` |
| `T_HEAD_PPU_OFFLINE_DIR` | 空 | 离线目录；空=按版本树/仓库默认路径解析 |
| `T_HEAD_PPU_ACK_IMAGE` | 官方 ACK 镜像 | device plugin 镜像 ref |
| `T_HEAD_PPU_EXPORTER_ENABLED` | `true` | exporter 子开关；随 device plugin 一起部署，`false` 时仅部署 device plugin 并清理已有 exporter 资源 |
| `T_HEAD_PPU_EXPORTER_IMAGE` | 官方 ACK 镜像 | exporter 镜像 ref |
| `T_HEAD_PPU_EXPORTER_SOURCE` | `offline` | `offline`=用离线 tar 推内置 registry；`upstream`=节点直拉 ACK registry |

> `T_HEAD_PPU_PLUGIN_SOURCE` 仅接受 `ack`；设为 `native` 会立即报错退出。

## 5. 部署

> `--steps <组件>` 是单组件模式：只执行指定组件及其非基座依赖，不连带其他组件或
> 平台组件。`--enable <组件>` 会把开关写入 `cluster.conf` 并执行一次全量部署。

### 5.1 节点运行时准备

```bash
sudo ./deploy-cluster.sh --steps t_head_ppu_runtime
```

默认只做预检，不修改节点驱动/SDK。确认 runfile 与目标内核匹配后，按需打开
`T_HEAD_PPU_INSTALL_KMD=true` / `T_HEAD_PPU_INSTALL_SDK=true` 再执行。模块会：

- 探测 PPU 节点(优先 `T_HEAD_PPU_NODES`，否则自动发现)；
- 检查 KMD/设备节点/SAIL SDK；
- 打 `thead.com/ppu.present=true` 与 `board-type=<型号>` 标签；
- 应用 NFD NodeFeatureRule(存在性标签)；未安装 NFD 时跳过，仅使用 fallback 标签。

### 5.2 部署 device plugin + exporter

```bash
sudo ./deploy-cluster.sh --steps t_head_ppu
```

一个步骤部署同一组件的两个 DaemonSet：

- **device plugin**：推送 ACK 镜像到内置 registry、创建 `t-head-ppu-config`
  ConfigMap、应用 RBAC 与 DaemonSet，等待节点上报 `alibabacloud.com/ppu`；
- **exporter**：推送 exporter 镜像、应用 DaemonSet 与 Service，并校验
  `http://<PPU节点IP>:9400/metrics` 可输出 DCGM 指标。

exporter 默认随 device plugin 一起部署；节点缺少 `/opt/PPU_SDK` 等特殊情况可设
`T_HEAD_PPU_EXPORTER_ENABLED=false`，只部署 device plugin(并清理已存在的 exporter
DS/Service)。旧的 `--steps t_head_ppu_exporter` 保留为别名，等价于 `--steps t_head_ppu`。

### 5.3 启用并部署

```bash
sudo ./deploy-cluster.sh --enable t_head_ppu
```

将 `T_HEAD_PPU_ENABLED=true` 写入 `cluster.conf` 并立即部署(全量计划；
exporter 默认随 device plugin 部署)。

### 5.4 卸载

#### 仅移除 PPU 组件

只移除 PPU 组件时，手工删除以下资源(不影响集群其他组件)：

```bash
kubectl -n thead-ppu delete ds ppu-device-plugin ppu-exporter --ignore-not-found
kubectl -n thead-ppu delete svc ppu-exporter --ignore-not-found
kubectl -n thead-ppu delete sa ppu-device-plugin --ignore-not-found
kubectl delete clusterrole ppu-device-plugin --ignore-not-found
kubectl delete clusterrolebinding ppu-device-plugin --ignore-not-found
kubectl -n thead-ppu delete cm t-head-ppu-config --ignore-not-found
# 可选：确认命名空间无其他资源后再删除
# kubectl delete ns thead-ppu
```

KMD、SAIL SDK 和节点标签保留。

#### 全集群销毁(非 PPU 专用)

> ⚠ `cluster-teardown.sh --uninstall --yes` 是**全集群组件**反序卸载，不是 PPU 专用。
> 它会按安装登记卸载其他组件；内部 Ceph 场景可能删除 CephCluster 及其 Bound PVC 数据。
> 仅用于计划整体销毁集群。执行前必须先 `cluster-teardown.sh --list` 核对完整计划：

```bash
sudo ./tools/k8s/cluster-teardown.sh --list
sudo ./tools/k8s/cluster-teardown.sh --uninstall --yes   # 仅在确认完整计划后执行
```

## 6. 验证

```bash
sudo ./deploy-cluster.sh --steps verify_t_head_ppu
```

检查项：

1. device plugin DaemonSet 至少有一个 Pod `1/1 Running`(验证脚本只要求至少一个，
   不逐一检查多节点上的全部 Pod)；
2. 节点 allocatable 出现 `alibabacloud.com/ppu*`；
3. 冒烟 Pod 申请一个 PPU 资源，`/dev/alixpu*` 已注入；
4. 节点存在 `/usr/local/PPU_SDK` 时，冒烟 Pod 额外执行 `ppu-smi -L`；若 SDK 仅在
   `/opt/PPU_SDK`，该子检查跳过(不影响 `/dev/alixpu*` 注入断言)。

验证边界：不验证训练/推理吞吐、ICN 拓扑或切片隔离；这些需要业务镜像单独验收。

常用检查命令：

```bash
kubectl -n thead-ppu get ds,pods -o wide
kubectl describe node <PPU节点> | grep 'alibabacloud.com/ppu'
curl -s http://<PPU节点IP>:9400/metrics | grep -c '^DCGM_FI_DEV'
```

## 7. 监控指标与 Asight Compute

PPU 的硬件 performance counter 是**独占资源**。exporter 订阅 `DCGM_FI_PROF_*`
(profiling/DCP，Field ID > 1000)会长期占用该计数器，此时 Asight Compute(`acu`)
采集会失败并报：

```text
[Asight]: Abort current profiling: Device is not ready for profiling.
```

**推荐做法**：保持 exporter 正常输出 PROF 指标；需要运行 Asight 时，按卡临时暂停
GPM(`ppu-smi gpm -s DISABLED -i <id>`)，采集完立即恢复(`-s ENABLED`)。
暂停期间该卡的 PROF 指标(含 HBM 带宽 `DCGM_FI_PROF_DRAM_ACTIVE`)缺失，
`DCGM_FI_DEV_*`(显存/温度/功耗等)不受影响。

注意事项：

- 本版本**不提供“默认关闭 PROF、保留 DEV”的部署开关**：PROF 默认开启以保留 HBM 带宽
  指标，与 Asight 的冲突用“按需暂停 GPM”解决；如不需要 exporter，可设
  `T_HEAD_PPU_EXPORTER_ENABLED=false` 关闭整个 exporter；
- `ppu-smi gpm` 要求 KMD ≥ 1.4.0；
- 暂停是驱动级状态，不会随 exporter Pod 重启自动恢复，必须人工恢复并验收；
- 暂停期间缺失的 HBM 带宽指标无法用 `FB_USED`/`MEM_COPY_UTIL` 推算；
- `dcgmi profile --pause` 不适用于本 exporter(内嵌 DCGM server，管理端口未监听)。

完整操作步骤、指标基线、验收清单与故障处理见
[Asight Compute 与 DCGM Exporter 共存运维手册](t-head-ppu-asight-runbook.md)。

## 8. 故障排查

| 症状 | 可能原因 | 处理 |
|---|---|---|
| device plugin Pod 未 Ready，日志报 `failed to initialize NVML: Driver Not Loaded` | KMD 未加载或与镜像内 `libuki` ABI 不匹配 | 检查 `/dev/alixpu*`、`ppu-smi -L`；安装与内核匹配的 KMD 后重跑 `--steps t_head_ppu` |
| 节点无 `alibabacloud.com/ppu` allocatable | device plugin 未调度/启动失败；KMD 或设备节点异常 | 查 `kubectl -n thead-ppu logs ds/ppu-device-plugin`；检查节点标签与 KMD |
| exporter Pod 未 Ready | 镜像推送失败、`/opt/PPU_SDK` 缺失、libdcgm .4 兼容锚点失败 | 查 Pod 日志与内置 registry；确认节点已安装 SAIL SDK |
| exporter 指标少于预期 | exporter 未正常采集或证书/网络问题 | `curl <节点>:9400/metrics`；查 Pod 日志；重跑 `--steps t_head_ppu`(exporter 随 device plugin 一起部署) |
| Asight 报 `Device is not ready for profiling` | exporter 正在占用 GPM | 按 [Runbook](t-head-ppu-asight-runbook.md) 暂停目标卡后重试 |
| Asight 报 `No kernels were profiled` | 编译架构不匹配(与 GPM 无关) | 用与目标卡匹配的架构重新编译测试程序 |
| 显式指定 `T_HEAD_PPU_NODES` 但探测不到 PPU | 节点无卡、KMD 未装或节点名/IP 写错 | 核对硬件与 KMD；修正节点列表；确认无卡可设 `T_HEAD_PPU_ALLOW_NO_DEVICE=true` |
| 设置 `T_HEAD_PPU_PLUGIN_SOURCE=native` 报错 | 自研插件已移出 CubeStack | 仅使用 `ack`；如需自研插件请在其独立仓库测试 |

更多部署问题见 [`troubleshooting.md`](troubleshooting.md)。

## 9. 已知限制

- **仅官方 ACK 镜像**：自研 device plugin 与第三方 GPU 调度栈不在本方案内。
- **仅整卡验收**：ACK 上报的 `ppu-*` 切片资源未在 CubeStack 验收；M890/M890P 无硬件 MIG。
- **Asight 共存需人工让渡 GPM**：没有自动化钩子；忘记恢复会导致 PROF 指标长期缺失。
- **PROF 指标有窗口缺失**：暂停期间该卡 HBM 带宽等 PROF 指标不可用。
- **供应商支持边界**：KMD、SAIL SDK、ACK 镜像的许可与生产支持需向厂商确认。

## 10. 参考

- [ACK PPU Device Plugin](https://help.aliyun.com/zh/ack/product-overview/ack-ppu-device-plugin)
- [ACK PPU Exporter](https://help.aliyun.com/zh/ack/product-overview/ack-ppu-exporter)
- [T-Head PPU-SMI 使用指南](https://developer.t-head.cn/docs_center/doc_detail/index.html?projectId=39&chapterId=1067)
- [T-Head 容器隔离指南](https://developer.t-head.cn/docs_center/doc_detail/index.html?projectId=33&chapterId=687)
- [T-Head 部署方式](https://developer.t-head.cn/docs_center/doc_guide/index.html?projectId=40&chapterId=750)
- [t-head/ppu-scheduler-action](https://github.com/t-head/ppu-scheduler-action)

相关文档：

- [Asight Compute 与 DCGM Exporter 共存运维手册](t-head-ppu-asight-runbook.md)
- [CubeStack 部署 Troubleshooting](troubleshooting.md)
