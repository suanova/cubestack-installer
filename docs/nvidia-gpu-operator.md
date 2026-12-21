# NVIDIA GPU Operator 部署指南(在线 / 离线)

> 模块: `modules/03_addon/08_nvidia_gpu.sh` + `28_verify_nvidia_gpu.sh`(2026-10-14 新增)
> 版本基线: GPU Operator **v26.7.2**(chart vendored:`deployments/cubestack-addon/nvidia-gpu-operator/`)、
> 驱动分支 **595**、默认内核 **6.8.0-151-generic**(Ubuntu 24.04); 22.04 的 `5.15.0-186-generic` 保留为独立材料。
> 支持面: 默认 **Ubuntu 24.04 x86_64 + 6.8.0-151-generic**(预编译驱动; 逐节点按 VERSION_ID 推导 OS 后缀;
> 其它内核×OS 只要材料/镜像源存在也可显式启用, 但不在默认支持列表)。

---

## 1. 它是什么

英伟达官方 GPU Operator,统一管理全部 GPU 组件(一个 ClusterPolicy CR 描述,operator 在运行期投递):

| 组件 | 作用 | 本仓默认 |
|---|---|---|
| driver(预编译容器) | NVIDIA 内核驱动(镜像内已带内核模块,**运行期零下载**) | ✅ |
| container-toolkit | 容器运行时 GPU 注入(CDI 默认开) | ✅ |
| device-plugin (+GFD) | `nvidia.com/gpu` 扩展资源注册(v26 起 GFD 并入该镜像) | ✅ |
| dcgm-exporter | GPU 指标导出(Prometheus 格式) | ✅ |
| mig-manager | MIG 几何管理(仅 MIG 能力卡上运行) | ✅ |
| vfio-manager / driver-manager | 驱动根文件系统与设备准备 | ✅ |
| NFD | 节点特征发现(预编译驱动**按内核选镜像**依赖它的标签) | ✅(集群已有 NFD 时让位; 否则用自带 v0.19.0, 离线 tar 必须随包) |
| vGPU / DRA / sandbox / GDS | 未纳入离线支持(默认关) | ❌ |

与其他 GPU 模块的关系:**沐曦(06)与英伟达(08)相互独立**,同集群可各自开关,互不影响。

## 2. 前置条件

- 集群由本仓库部署完成(k8s_deploy + k8s_registry 可达); 节点 **Ubuntu 22.04 / 24.04 x86_64**;
- GPU 节点内核×OS 必须有**实际可获取**的预编译驱动(离线=tar 在 offline-dir; 在线=Harbor/上游有镜像;
  版本树 pin 的 `NVIDIA_GPU_DRIVER_PRECOMPILED_KERNELS` 只是声明, 落后时告警不误杀);
- 离线部署需先备料镜像(见 §3.1/§5.1; 可用 `nvidia-fetch-driver.sh` 按内核自动下载); 在线部署节点需可达
  Harbor mirrors 或 nvcr.io。

## 3. 离线安装(默认, full air-gap)

```bash
# ① 第三方镜像由 container-image-mirror 同步到 Harbor:
#    images/gpu.yaml 声明 nvcr.io/** 与 registry.k8s.io/nfd/**(NFD)。
# ② 离线 tar 由版本树提供(约 3.4GB, 驱动占大头; 含内核覆盖预检):
ls <root>/<version>/offline-files/nvidia-gpu-operator/*.tar
#    驱动 tar 缺失时按节点内核自动下载(联网备料机; 下载后重签版本树):
deployments/scripts/tools/images/nvidia-fetch-driver.sh \
  --from-nodes deployments/config/cluster.conf --seal

# ③ 默认随全量部署安装(NVIDIA_GPU_OPERATOR_ENABLED=true; 显式 false 才跳过)
sudo ./deploy-cluster.sh --steps nvidia_gpu     # 单跑 NVIDIA operator
sudo ./deploy-cluster.sh --skip nvidia_gpu      # 本次全量排除(或 cluster.conf 写 false)

# ④ 端到端验证
sudo ./deploy-cluster.sh --steps verify_nvidia_gpu
```

部署链(模块内部): 渲染提取镜像集(与安装同参)→ tar 推入集群内置 registry 的
`mirrors/nvcr.io/**` → 各组件 repository 覆盖为集群 registry(节点不访问外网)→ helm 安装
→ 活体 CR 自检/纠偏 → GPU 探测与 `nvidia.com/gpu` 可调度性检查。

> **离线不回退上游**: `ONLINE_DEPLOY_NVIDIA_GPU_OPERATOR=false` 时镜像只从离线 tar / 本地 docker
> 推入；缺任一组件 tar 会**硬失败**，不会访问 nvcr.io / registry.k8s.io。
> operator 自带的 NFD v0.19.0 tar(`registry.k8s.io_nfd_node-feature-discovery_v0.19.0.tar`)
> 必须随 `nvidia-gpu-operator/` 分发；若集群已启用 kubespray NFD(`NFD_ENABLED=true`)，
> operator NFD 自动关闭，该 tar 可不使用。

## 4. 在线安装

```bash
# cluster.conf: ONLINE_DEPLOY_NVIDIA_GPU_OPERATOR=true
#   默认从 Harbor 镜像拉取(不推集群 registry):
#     NVIDIA_GPU_OPERATOR_ONLINE_IMAGE_BASE 默认 "${HARBOR_MIRROR_REGISTRY}/${HARBOR_MIRROR_PROJECT}"
#     (= harbor.isuanova.com/mirrors; container-image-mirror 同步的 mirrors/**, 含 22.04/24.04 驱动与 NFD)
#   节点可直连上游、想绕过 Harbor 时:
#     NVIDIA_GPU_OPERATOR_ONLINE_IMAGE_BASE="upstream"   # 按 chart 定义直拉 nvcr.io/registry.k8s.io
sudo ./deploy-cluster.sh --steps nvidia_gpu
```

在线安装不推集群 registry; 各组件的 repository 覆盖为 Harbor 前缀(与离线同布局
`mirrors/<上游域名>/<路径>`), 包括预编译驱动 `driver:<分支>-<内核>-<OS>`
(如 `595-6.8.0-151-generic-ubuntu24.04`)与 operator 自带 NFD `v0.19.0`。
两者均已由 container-image-mirror 同步到 Harbor(tag 固定), 部署机/节点只需可达 Harbor。

chart 刷新: `NVIDIA_GPU_OPERATOR_CHART_SYNC=auto`(默认)仅在在线部署
(`ONLINE_DEPLOY_NVIDIA_GPU_OPERATOR=true`)时探测 nvcr.io 并比对 digest 刷新 vendored 副本;
离线部署固定纯本地, 不访问公网。升级手册见 chart 目录 `CUBESTACK.md`。

## 5. 驱动策略(核心)

**预编译驱动容器**(`usePrecompiled=true`, 分支 595): 驱动镜像 = `driver:595-<内核>-<OS>`(默认
`595-6.8.0-151-generic-ubuntu24.04`; 22.04 的 `595-5.15.0-186-generic-ubuntu22.04` 为独立材料), 内核模块已随镜像发布 →
**驱动容器运行期不下载任何 OS 包、不需要本地包源** —— air-gap 官方推荐路径。

> **宿主驱动优先(2026-10-22)**: 有卡节点若已装**可用宿主驱动**(`nvidia-smi -L` 成功), operator 会打
> `nvidia.com/gpu.deploy.driver=pre-installed` 并跳过 driver DaemonSet。安装器据此**跳过预编译内核门禁**,
> 也不再准备该内核的驱动镜像。只有**没有可用宿主驱动**的节点才需要预编译驱动容器, 才检查内核覆盖。

三条纪律:

1. **驱动可获取性预检(仅无宿主驱动的节点)**: 这些节点的内核×OS 必须有**实际可获取**的预编译驱动
   (离线=offline-dir 内匹配的 driver tar; 在线=Harbor mirrors/上游镜像源可探测到该 tag)。
   备料侧: 外部打包流程在物化版本树前做存在性预检;
   部署侧: 模块对**需要容器驱动**的有卡节点 `uname -r` + VERSION_ID 做门禁(fail-fast + 补拉指令)。
   `NVIDIA_GPU_DRIVER_PRECOMPILED_KERNELS` 是版本树/配置的**声明口径**: 命中但材料缺失失败;
   未命中但材料存在只告警并继续(版本树 pin 落后于节点内核时不误杀, 2026-12-01 实机 6.8.0-151)。
   ⚠ 版本树 `release.env` 的内核 pin 在 load_config 中**晚于 cluster.conf** source, 会覆盖同名变量;
   改 cluster.conf 不生效时应直接补材料/更新版本树 pin。
   速查: `skopeo list-tags docker://nvcr.io/nvidia/driver | grep '"595-'`。
2. **内核升级 = 一次变更**: 升级节点内核前, 先确认新内核×OS 有对应预编译镜像 → 补拉 tar → 更新
   `NVIDIA_GPU_DRIVER_PRECOMPILED_KERNELS` → 重跑模块。**不允许**"先升内核、再碰运气"。
3. **边界(如实标注)**: GPU Operator v26.7.x 支持 **Ubuntu 22.04/24.04**; 不支持 vGPU/GDS;
   同一集群可混合 22.04/24.04(模块逐节点推导 OS 后缀), 但每个节点的内核×OS 必须有对应镜像。

> **实测(2026-10-22)**: Ubuntu 22.04 的 `5.15.0-198-generic` 在 NGC `595` 分支**尚无**预编译镜像
> (`skopeo list-tags docker://nvcr.io/nvidia/driver | grep '"595-'` 最新覆盖到 `5.15.0-187-generic`)。
> 但本次节点已有**可用宿主驱动 `580.178.04`**, operator 走 `pre-installed`, 因此 198 的覆盖缺失不影响它
> (安装器现在也会跳过该节点的预编译门禁)。若节点**没有**宿主驱动且内核 198, 则只有两条路:
> ① 节点安装并启动到已覆盖内核(如 `5.15.0-186-generic`, 与金标镜像/离线驱动 tar 一致);
> ② 按下方"退路"自制带包驱动镜像。
> **不要**把 `5.15.0-198-generic` 直接写进白名单 —— 镜像不存在, operator 会 `ImagePullBackOff`。

### 5.1 Ubuntu 24.04 镜像(2026-11-30 实测)

NGC `nvcr.io/nvidia/driver` 已发布 ubuntu24.04 预编译驱动(分支 595, 6.8.0-generic)。本基线
**只支持 24.04 节点 kernel `6.8.0-151-generic`**:

| 镜像 | 说明 |
|---|---|
| `nvcr.io/nvidia/driver:595-6.8.0-151-generic-ubuntu24.04` | 当前唯一默认支持的 24.04 内核 |

> 其他 NGC tag(如 136/137/147/149)仍可用 `nvidia-fetch-driver.sh` 显式备料, 并在 cluster.conf
> 覆盖 `NVIDIA_GPU_DRIVER_PRECOMPILED_KERNELS`, 但**不在本基线默认支持面内**。

版本基线(`versions/base.yaml`)的 24.04 槽位机制仍可扩展(`_2404` / `_2404_2`...), 本基线只钉一个:

```yaml
env:
  NVIDIA_GPU_DRIVER_PRECOMPILED_KERNEL: 5.15.0-186-generic      # ubuntu22.04(独立材料)
  NVIDIA_GPU_DRIVER_PRECOMPILED_KERNEL_2404: 6.8.0-151-generic   # ubuntu24.04(默认支持)
```

每个槽位对应 images 里一条独立条目(同 catalog_id `gpu/nvidia-driver`, 不同 key/tar)。生成默认值时
**只把 24.04 槽位(`_2404` 与 `_2404_*`)汇总**为 `NVIDIA_GPU_DRIVER_PRECOMPILED_KERNELS`
(当前默认 = `6.8.0-151-generic`)。`NVIDIA_GPU_DRIVER_PRECOMPILED_KERNEL`(22.04)仍是独立钉子和
离线条目(版本树仍分发 22.04 驱动 tar), 但不在默认支持列表; 需要额外内核时在 cluster.conf 显式
覆盖 `NVIDIA_GPU_DRIVER_PRECOMPILED_KERNELS` 即可。YAML 不能重复同名 key, 需要多槽位时用
`_2404_2` 这类后缀区分。

NGC 还覆盖 `595-6.8.0-{124,134,136,137,147,149,151}-generic-ubuntu24.04`(截至 2026-11-30)。
备料(联网机, 推荐按节点内核自动下载):

```bash
# 直接探测 cluster.conf 的 GPU 节点内核×OS, 下载匹配 tar 并重签版本树:
deployments/scripts/tools/images/nvidia-fetch-driver.sh \
  --from-nodes deployments/config/cluster.conf --seal
# 或指定内核(单节点/离线备料):
deployments/scripts/tools/images/nvidia-fetch-driver.sh \
  --kernel 6.8.0-151-generic --os ubuntu24.04 \
  --offline-dir deployments/offline-files/nvidia-gpu-operator --seal
```

手工等价命令:

```bash
skopeo copy --override-arch amd64 --override-os linux \
  docker://nvcr.io/nvidia/driver:595-6.8.0-151-generic-ubuntu24.04 \
  docker-archive:deployments/offline-files/nvidia-gpu-operator/nvcr.io_nvidia_driver_595-6.8.0-151-generic-ubuntu24.04.tar
```

cluster.conf(24.04 节点; 也可直接沿用生成的默认列表):

```bash
NVIDIA_GPU_DRIVER_PRECOMPILED_KERNELS="6.8.0-151-generic"
# 仅备料清单(NVIDIA_LIST_IMAGES=true)用; 部署时按节点 VERSION_ID 自动推导
NVIDIA_GPU_DRIVER_OS="ubuntu24.04"
```

**退路(内核不在覆盖表/需定制时)**: 自制"带包驱动镜像" —— 在联网机把该内核的
`linux-headers/-image/-modules` deb 闭包烤入官方 driver 镜像(同名 tag, 容器内配 file:// 本地源),
对本模块完全透明(仍走 tar→registry→覆盖 repository)。规程与脚本未随本版落地(按需实现)。

## 6. cluster.conf 变量表

| 变量 | 默认 | 说明 |
|---|---|---|
| `NVIDIA_GPU_OPERATOR_ENABLED` | true | 总开关(默认启用; 显式 false 关闭; `--steps nvidia_gpu` 单跑 / `--skip nvidia_gpu` 本次排除; 离线树需含 `nvidia-gpu-operator` 物料) |
| `ONLINE_DEPLOY_NVIDIA_GPU_OPERATOR` | false | 在线/离线部署模式(2026-10-16 起在 cluster.conf 主文件"附加组件开关"区) |
| `NVIDIA_GPU_OPERATOR_VERSION` | v26.7.2 | chart 版本(★ 升级只改这里) |
| `NVIDIA_GPU_DRIVER_BRANCH` | 595 | 驱动**分支号**(预编译模式) |
| `NVIDIA_GPU_DRIVER_PRECOMPILED_KERNELS` | 6.8.0-151-generic | 内核声明(逗号分隔; 默认只汇总 24.04 槽位); 门禁以实际 tar/镜像源为准(命中但缺失=失败, 未命中但存在=告警继续; 其它内核需显式覆盖) |
| `NVIDIA_GPU_DRIVER_PRECOMPILED_KERNEL` | (白名单首项) | 镜像清单登记用单内核 |
| `NVIDIA_GPU_OPERATOR_NAMESPACE` | gpu-operator | 命名空间 |
| `NVIDIA_GPU_OPERATOR_CHART_SYNC` | auto | chart 刷新 auto/online/offline |
| `NVIDIA_GPU_OPERATOR_ONLINE_IMAGE_BASE` | `${HARBOR_MIRROR_REGISTRY}/${HARBOR_MIRROR_PROJECT}` | 仅在线: 镜像前缀(默认 Harbor mirrors); `upstream` = 按 chart 上游直拉 |
| `NVIDIA_HOST_SMI_SHIM_ENABLED` | true | 安装后在**容器化驱动**的 GPU 节点写 `/usr/local/nvidia/bin/nvidia-smi` shim + `/etc/profile.d` 注入登录 shell PATH(默认 PATH 不含, 避免 operator 的 driver-manager 把节点误判为 pre-installed); 有原生 nvidia-smi 的节点自动跳过、不覆盖; 旧版写在 `/usr/local/bin` 的带标记 shim 会在宿主驱动探测前自动清理(避免被误判为 pre-installed) |

## 7. 验证与边界

`--steps verify_nvidia_gpu` 四步: ①全部 Pod Running/Completed ②ClusterPolicy ready
③PCI 探测有卡判据(0x10de, sysfs, 不依赖 nvidia-smi) ④**有卡**: allocatable + `cuda-vectoradd`
跑通(`Test PASSED`); **无 NVIDIA 卡**: 组件级通过 + 醒目"未验真卡"边界提示。

> **“纯 CPU”判定(2026-10-22)**: 无 NVIDIA 卡时还会探测沐曦(`mx-smi`); 只要检测到沐曦 GPU 就不称纯 CPU;
> `mx-smi` 不可用时同样**不判定**纯 CPU(NVIDIA PCI 0x10de 与沐曦都明确为 0 才算纯 CPU)。

⚠ 本仓库测试集群无 NVIDIA 硬件 → 端到端验证须在真卡环境执行; 真卡首验清单:
`kubectl -n gpu-operator get pods` 全绿 → `nvidia-smi` 在 driver pod 内可用 →
`nvidia.com/gpu` 可调度 → cuda-vectoradd PASSED。

## 8. 卸载与残留

`cluster-teardown` 反序优雅卸载,或手工卸载分支(模块内): helm uninstall → 5 个 CRD →
命名空间清理。**节点侧残留**(不在模块清理范围, 按需人工处理): 已加载的内核模块(重启清除)、
`/run/nvidia` 驱动根、containerd 的 `99-nvidia.toml` 注入配置(重装会被 operator 重管)。

## 9. 故障排查

| 症状 | 首查 | 常见根因 |
|---|---|---|
| Pod ImagePullBackOff(离线) | 镜像是否推入 registry:`curl <registry>/v2/.../tags/list` | 离线 tar 缺料(看模块推送日志"未就绪") |
| driver DS 不落地 | `kubectl get nodes -L feature.node.kubernetes.io/pci-10de.present` | NFD 未就绪(标签未生成) |
| driver pod CrashLoop | `kubectl -n gpu-operator logs ds/nvidia-driver-daemonset` | 内核不在预编译覆盖(镜像拉不到) / tech-preview 特性异常 |
| allocatable 为空 | 设备插件 pod 日志 / validator job | 驱动未加载、CDI 注入失败 |
| ClusterPolicy not ready | `kubectl describe clusterpolicy` 的 conditions | 组件缺失/镜像前缀漂移(模块自检会纠偏) |
| 升级 chart 后推送集异常 | `bash tools/images/nvidia-chart-images.sh <tgz>` | 提取绊线报错 = chart 形态漂移, 核对提取逻辑 |

## 10. 升级流程(运维)

1. `CUBSTACK.md` 拉新 chart + 更新 digest 边车 + 改 `NVIDIA_GPU_OPERATOR_VERSION`;
2. 在 container-image-mirror 更新对应 nvcr 镜像 tag/digest; 重新物化版本树;
3. `--steps nvidia_gpu` 重跑(REPEAT:0 → 先 `--fresh` 或删 `nvidia_gpu` 状态);
4. `--steps verify_nvidia_gpu` 复核。
