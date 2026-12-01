# AMD GPU Operator 在线/离线部署设计(2026-12-01)

> 状态: **已批准**(2026-12-01); 实施产物见 `docs/amd-gpu-operator.md`。
> 决策过程: 架构级 brainstorming(版本基线→驱动策略→发布打包→镜像范围), 用户逐项确认。
> 参照实现: `docs/superpowers/specs/2026-10-14-nvidia-gpu-operator-design.md`。

## 决策记录

| 决策点 | 结论 | 依据 |
|---|---|---|
| chart 版本 | **v1.5.1**(最新稳定) | 用户确认; K8s 1.29–1.36 与当前 K8s v1.35.8 匹配; 含 DRA/ANR/KMM watch 开关 |
| 驱动策略 | **自动检测 + 默认 inbox**(`driver.enable=false`, KMM 关闭) | 用户确认; 上游默认; 无需 cert-manager; 缺宿主驱动时 fail-fast 并给出 KMM 退路 |
| 发布打包 | `amd-gpu-operator` 组列入 `base-runtime` **必选** | 用户确认; 与 NVIDIA 同款, 每个离线发布都带 AMD 镜像 |
| 镜像范围 | **核心 + KMM**(约 2GB, 含 rocm-terminal 验证样例) | 用户确认; 不含 DRA/test-runner/DCM/ANR |
| Online 语义 | 按 chart 定义直拉; `AMD_GPU_OPERATOR_ONLINE_IMAGE_BASE` 可切 Harbor mirrors | 与 NVIDIA 模块同口径 |
| NFD 处置 | chart 自带 v0.18.3; `NFD_ENABLED=true` 时自动让位 | 避免叠加两套 NFD |
| 驱动安装(KMM) | opt-in; 仅支持**预编译驱动镜像**, 不支持离线集群内构建 | KMM 构建需 repo.radeon.com 包源; 用户选择核心+KMM |

## 目标

在 CubeStack installer 中新增 AMD GPU Operator 的在线与离线部署能力:

- **离线(默认)**: 版本树 `offline-files/amd-gpu-operator/*.tar` → 推入集群内置 registry
  `mirrors/<上游域>/<路径>` → chart 各镜像引用覆写为内网 registry, 节点零外网访问。
- **在线**: chart 镜像引用指向 Harbor `mirrors/**`(`AMD_GPU_OPERATOR_ONLINE_IMAGE_BASE`),
  集群节点从 Harbor 直拉; 留空前缀时按 chart 默认直连 docker.io(逃生口)。

镜像统一经 `container-image-mirror` 仓库声明并同步到 Harbor, 保证两条链路字节一致。

## 关键机制

1. **镜像集唯一来源** `tools/images/amd-chart-images.sh`
   - `helm template` 渲染产物中提取 `image:` / `*Image:` / `initContainerImage:` /
     `RELATED_IMAGE_*` 等完整 ref;
   - 裸名(`rocm/...`, `busybox:...`)归一化为 `docker.io/...`;
   - 核心组件完整性绊线: 缺 operator/device-plugin/labeller/metrics-exporter/utils/busybox 即硬失败;
   - 按开关过滤: KMM/NFD 关闭时不纳入, DRA/DCM/test-runner/remediation 默认不纳入;
   - 模块安装与 `AMD_LIST_IMAGES` 备料清单共用同一组 `--set` 参数, 推送集与运行引用零漂移。

2. **chart 镜像覆写点**(v1.5.1 实测):
   - `controllerManager.manager.image.repository/tag`(repository 不含 tag)
   - `deviceConfig.spec.commonConfig.initContainerImage`
   - `deviceConfig.spec.commonConfig.utilsContainer.image`
   - `deviceConfig.spec.devicePlugin.devicePluginImage`
   - `deviceConfig.spec.devicePlugin.nodeLabellerImage`
   - `deviceConfig.spec.metricsExporter.image`
   - `node-feature-discovery.image.repository/tag`(仅 chart NFD 启用时)
   - KMM opt-in: `kmm.controller.manager.image.repository/tag`、
     `kmm.webhookServer.image.repository/tag`、`kmm.controller.manager.env.relatedImage{Worker,Sign}`

3. **推送布局** = `mirrors/<上游全限定 ref>`(与 Harbor mirrors 同名规则);
   幂等 = 版本化 tag 的 registry 存在性检查。

4. **活体 DeviceConfig 自检/纠偏**: 在线↔离线切换后校验活体 CR 中 `repository/image`
   前缀, 漂移即 merge patch 纠回(同 NVIDIA ClusterPolicy 自检)。

5. **驱动策略** `AMD_GPU_DRIVER_DEPLOY=auto|inbox|kmm`:
   - 卡探测: PCI vendor `0x1002` 且 class `0x03xxxx`, 或 `/dev/kfd`;
   - 宿主驱动判据: `/dev/kfd` 存在;
   - `auto`: 全部有卡节点宿主驱动可用 → inbox; 否则 fail-fast 并给出两条路;
   - `kmm`: 要求 cert-manager CRD 已存在, 校验每节点预编译镜像 tag
     `ubuntu-<os>-<kernel>-<driverVersion>` 是否存在, 缺失即提示导入。

6. **验证边界**: 无 AMD 卡时组件级通过(`DeviceConfig` 允许 `NoMatchingNodes`),
   醒目提示"未验真卡"; 有卡时要求 NFD 标签、`amd.com/gpu` allocatable 与
   `rocm/rocm-terminal` 样例容器输出 `ROCm available: True`。

## 镜像集

| 组件 | 镜像:tag | 用途 |
|---|---|---|
| controller | `docker.io/rocm/gpu-operator:v1.5.1` | operator 主控 |
| utils | `docker.io/rocm/gpu-operator-utils:v1.5.1` | 设备清理/工具容器 |
| device plugin | `docker.io/rocm/k8s-device-plugin:1.31.0.12` | `amd.com/gpu` 注册 <!-- secret-scan: allow(AMD device plugin version, not a public IPv4) -->
| node labeller | `docker.io/rocm/k8s-device-plugin:labeller-1.31.0.12` | 节点标签 |
| metrics exporter | `docker.io/rocm/device-metrics-exporter:v1.5.1` | GPU 指标 |
| 验证样例 | `docker.io/rocm/rocm-terminal:6.4` | rocminfo/amd-smi 端到端样例 |
| init container | `docker.io/library/busybox:1.36` | GPU 探测 init |
| NFD | `registry.k8s.io/nfd/node-feature-discovery:v0.18.3` | chart 自带时 |
| KMM(opt-in) | `rocm/kernel-module-management-{operator,webhook-server,worker,signimage}:v1.5.1` | 容器驱动加载 |

明确不纳入: DRA(上游仅 `latest`, 不可钉)、test-runner(5GB)、DCM、ANR/remediation、
KMM kaniko 构建镜像(离线仅支持预编译驱动镜像)。

## 文件改动

### installer 仓库

| 文件 | 内容 |
|---|---|
| `deployments/scripts/modules/03_addon/16_amd_gpu.sh` | 新模块 `amd_gpu`; TOGGLE/ALIAS/UNINSTALL; 安装/卸载/备料清单 |
| `deployments/scripts/modules/03_addon/31_verify_amd_gpu.sh` | `verify_amd_gpu` 端到端验证 |
| `deployments/scripts/tools/images/amd-chart-images.sh` | chart 渲染提取器 |
| `deployments/cubestack-addon/amd-gpu-operator/` | vendored chart tgz + sha256 边车 + CUBSTACK.md |
| `versions/base.yaml` / `groups.yaml` / `README.md` | `amd-gpu-operator` 组 + 版本 env + 镜像条目 |
| `deployments/config/cluster.conf.example` / `cluster.defaults.conf` | 开关与参数 |
| `deployments/scripts/lib-common.sh` | `AMD_GPU_OPERATOR_OFFLINE_DIR`; `node_gpu_probe` 增加 AMD 计数 |
| `deployments/scripts/install-online.sh` | `--with-amd` |
| `docs/amd-gpu-operator.md` | 运维文档 |
| `docs/base-baseline.md` / `docs/cluster-architecture.md` | 组与组件表更新 |
| tests | `test-amd-chart-images.sh`(新); `test-gpu-vendor-probe.sh` 更新 |

### container-image-mirror 仓库

| 文件 | 内容 |
|---|---|
| `images/amd-gpu.yaml`(新) | 9 个 AMD 镜像, 全部钉 digest |
| `images/kubernetes.yaml` | 追加 `busybox:1.36`、`node-feature-discovery:v0.18.3` |
| `index.json` | `make index` 重新生成 |

### cubestack-release 仓库

| 文件 | 内容 |
|---|---|
| `config/groups.yaml` | public 列表加 `amd-gpu-operator` |
| `config/packages.yaml` | `base-runtime` 加 `base_image/amd-gpu-operator` |

## cluster.conf 变量

| 变量 | 默认 | 说明 |
|---|---|---|
| `AMD_GPU_OPERATOR_ENABLED` | false | 总开关(`--enable amd_gpu`) |
| `ONLINE_DEPLOY_AMD_GPU_OPERATOR` | false | false=离线(tar→内网 registry) / true=在线 |
| `AMD_GPU_OPERATOR_VERSION` | v1.5.1 | chart 与组件版本 |
| `AMD_GPU_DEVICE_PLUGIN_VERSION` | 1.31.0.12 | device plugin tag(labeller 前缀 `labeller-`) <!-- secret-scan: allow(AMD device plugin version, not a public IPv4) -->
| `AMD_GPU_NFD_VERSION` | v0.18.3 | chart 自带 NFD tag |
| `AMD_GPU_BUSYBOX_TAG` | 1.36 | init container |
| `AMD_GPU_ROCM_TERMINAL_TAG` | 6.4 | 验证样例 |
| `AMD_GPU_OPERATOR_NAMESPACE` | kube-amd-gpu | 命名空间 |
| `AMD_GPU_OPERATOR_RELEASE` | amd-gpu-operator | Helm release |
| `AMD_GPU_OPERATOR_CHART_SYNC` | auto | auto/online/offline |
| `AMD_GPU_OPERATOR_ONLINE_IMAGE_BASE` | 空 | 在线镜像前缀(如 Harbor mirrors) |
| `AMD_GPU_DRIVER_DEPLOY` | auto | auto/inbox/kmm |
| `AMD_GPU_DRIVER_VERSION` | 30.20.1 | KMM 驱动版本(chart 默认) |
| `AMD_GPU_DRIVER_IMAGE` | 空 | KMM 驱动镜像仓库(必填 when kmm) |

## 验证计划

1. 静态: `bash -n`、`check-modules.sh` 全 19 项、`make check-versions`。
2. mirror 仓库: `make validate && make index`, `index.json` 与清单一致。
3. Harbor: 本地经 DaoCloud 代理同步核心镜像并逐 tag 比对 digest;
   正式链路由 mirror CI 从上游同步。
4. 离线部署(容器 b, 单节点无卡): `--enable amd_gpu`, 期望 operator/NFD/metrics
   Pod Running、DeviceConfig `NoMatchingNodes`、`verify_amd_gpu` 组件级通过。
5. 在线部署(容器 b): `ONLINE_DEPLOY_AMD_GPU_OPERATOR=true` +
   `AMD_GPU_OPERATOR_ONLINE_IMAGE_BASE=harbor.isuanova.com/mirrors`, 复验。
6. 真卡端到端: 留待 AMD 硬件环境; verify 无卡时明确"未验真卡"。

## 风险与边界(如实标注)

- 本仓测试集群无 AMD GPU → 驱动加载/设备注入/真实算力**未验证**。
- 本机 `registry-1.docker.io` 不可达; Harbor 初始同步经 DaoCloud 代理完成,
  digest 必须与上游镜像清单一致, 否则等 mirror CI 同步。
- chart 为普通 HTTP helm repo, `helm pull` 无 OCI Digest 输出; `.digest` 边车用
  tgz 的 sha256, 在线刷新按 sha256 比对。
- 离线 KMM 仅支持预编译驱动镜像; 集群内构建需外网包源, 明确不支持。
- DRA/remediation/DCM/test-runner 默认关闭且未纳入离线镜像集; 启用需自行补镜像与配置。
