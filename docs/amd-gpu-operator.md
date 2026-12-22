# AMD GPU Operator 部署指南(在线 / 离线)

> 模块: `modules/03_addon/16_amd_gpu.sh` + `31_verify_amd_gpu.sh`(2026-12-01 新增)
> 版本基线: GPU Operator **v1.5.1**(chart vendored:`deployments/cubestack-addon/amd-gpu-operator/`)、
> device plugin **1.31.0.12**、chart 自带 NFD **v0.18.3**、验证样例 `rocm/rocm-terminal:6.4`。 <!-- secret-scan: allow(AMD device plugin version, not a public IPv4) -->
> 支持面: **Ubuntu 22.04 / 24.04 x86_64**、Kubernetes 1.29+。

---

## 1. 它是什么

AMD 官方 GPU Operator(ROCm),统一管理 Instinct / Radeon GPU 组件(一个 `DeviceConfig` CR 描述,
operator 在运行期投递):

| 组件 | 作用 | 本仓默认 |
|---|---|---|
| gpu-operator controller | 主控,负责 DeviceConfig 协调 | ✅ |
| device plugin | `amd.com/gpu` 扩展资源注册 | ✅ |
| node labeller | GPU 型号/显存/驱动版本节点标签 | ✅ |
| device metrics exporter | GPU 指标导出(Prometheus 格式) | ✅ |
| NFD | 节点特征发现(amd-gpu 标签依赖) | ✅(集群已有 NFD 时让位) |
| KMM | out-of-tree 驱动加载(容器驱动) | ⚠ opt-in(`AMD_GPU_DRIVER_DEPLOY=kmm`) |
| DRA / test-runner / DCM / ANR | 未纳入本版离线支持(默认关) | ❌ |

### 1.1 调度位置(默认)

默认开启 `AMD_GPU_OPERATOR_MASTER_PLACEMENT=true`: **除 DaemonSet 外的所有已部署组件**
(gpu-operator controller、KMM controller/webhook、内嵌 NFD master/gc 及 Helm hook Job)
通过 `deployments/cubestack-addon/amd-gpu-operator/values-master-placement.yaml`
强制调度到 master(`node-role.kubernetes.io/control-plane` required 亲和 + control-plane/master/
`node.kubernetes.io/unschedulable` toleration, 与 `master-placement.sh` 口径一致)。
DaemonSet 组件(device plugin / node labeller / metrics exporter / NFD worker / KMM worker)
不受约束, 仍按节点能力与 DeviceConfig 部署。remediation controller 恒关闭
(`remediation.enabled=false`)且 chart 未暴露其 tolerations values, 不纳入该 values。
部署/升级时模块通过 helm `-f` 应用该约束; 存量安装按既有 `REPEAT:0` 重跑方式(清断点状态或
重装流程)执行后由 helm upgrade 滚动生效。显式设 `AMD_GPU_OPERATOR_MASTER_PLACEMENT=false`
可恢复 chart 默认调度(非 master 强制)。`verify_amd_gpu` 按同一开关校验非 DaemonSet Pod 的
实际落点; 开关值空白/大小写不敏感, 兼容 `1/yes/on` 与 `0/no/off`。

## 2. 前置条件

- 集群由本仓库部署完成(`k8s_deploy` + `k8s_registry` 可达);
- 节点 **Ubuntu 22.04/24.04 x86_64**;
- 离线部署需先备料镜像(见 §3.1); 在线部署需节点可达 Harbor 或 docker.io;
- 使用 KMM 时额外要求:`CERT_MANAGER_ENABLED=true`(kubespray cert-manager addon)且
  预编译驱动镜像已导入 `AMD_GPU_DRIVER_IMAGE`。

## 3. 离线安装(默认, full air-gap)

```bash
# ① 第三方镜像由 container-image-mirror 同步到 Harbor:
#    images/amd-gpu.yaml 声明 docker.io/rocm/** 与 KMM 镜像;
#    images/kubernetes.yaml 追加 busybox:1.36 / NFD v0.18.3。
# ② 离线 tar 由版本树提供(约 4GB; rocm-terminal 验证样例占 ~2.9GB):
ls <root>/<version>/offline-files/amd-gpu-operator/*.tar

# ③ 离线环境: 开启开关并部署
sudo ./deploy-cluster.sh --enable amd_gpu    # 启用并立即部署(同时写 cluster.conf)
sudo ./deploy-cluster.sh --steps amd_gpu     # 或立即单跑

# ④ 端到端验证(无卡集群会明确提示"未验真卡")
sudo ./deploy-cluster.sh --steps verify_amd_gpu
```

部署链(模块内部): 渲染提取镜像集(与安装同参)→ tar 推入集群内置 registry 的
`mirrors/docker.io/**` → 各组件 image/repository 覆写为集群 registry(节点不访问外网)
→ helm 安装 → 活体 DeviceConfig 自检/纠偏 → AMD 卡探测与 `amd.com/gpu` 可调度性检查。

### 3.1 离线镜像 tar 约定

`deployments/offline-files/amd-gpu-operator/` 是 AMD 镜像 tar 的挂载点(**tar 不入库**)。

- 来源: 版本树 `<root>/<version>/offline-files/amd-gpu-operator/*.tar`,由
  `versions/base.yaml` 的 `amd-gpu-operator` 组经 `container-image-mirror`
  (Harbor `mirrors/docker.io/rocm/**`)物化;
- 命名: `<上游域>_<路径>_<tag>.tar`,例如
  `docker.io_rocm_gpu-operator_v1.5.1.tar`、
  `docker.io_rocm_k8s-device-plugin_labeller-1.31.0.12.tar`;
- 消费: `16_amd_gpu.sh` 用 `find_offline_tar` 按内容匹配并推入集群内置 registry;
- 验证样例 `docker.io_rocm_rocm-terminal_6.4.tar` 缺失只告警,
  `verify_amd_gpu` 会跳过端到端样例; 组件镜像缺失则安装硬失败;
- KMM(opt-in)的预编译驱动镜像**不在本目录**: 由用户按 §5 构建/导入到
  `AMD_GPU_DRIVER_IMAGE`。

## 4. 在线安装

```bash
# cluster.conf:
#   ONLINE_DEPLOY_AMD_GPU_OPERATOR=true
#   AMD_GPU_OPERATOR_ONLINE_IMAGE_BASE="harbor.isuanova.com/mirrors"
# 所有组件镜像覆写为 Harbor mirrors 前缀(集群节点只访问 Harbor);
# 留空前缀则按 chart 定义直连 docker.io(仅作可达外网时的逃生口)。
sudo ./deploy-cluster.sh --steps amd_gpu
```

> 在线物化/安装:`amd-gpu-operator` 镜像组非 optional,`install-online.sh` 物化时默认包含;
> 启用模块默认开启(显式关闭用 `AMD_GPU_OPERATOR_ENABLED=false`; 或集群就绪后 `--enable amd_gpu`),
> 无需额外的厂商专用开关。

chart 刷新: `AMD_GPU_OPERATOR_CHART_SYNC=auto`(默认)仅在在线部署
(`ONLINE_DEPLOY_AMD_GPU_OPERATOR=true`)时探测 `rocm.github.io` 并按 tgz 的 sha256 边车比对刷新;
离线部署固定纯本地, 不访问公网。升级/离线副本细节见 §10。

## 5. 驱动策略(核心)

`AMD_GPU_DRIVER_DEPLOY` 三档:

| 值 | 行为 |
|---|---|
| `auto`(默认) | 所有有卡节点 `/dev/kfd` 可用 → `driver.enable=false`, `kmm.enabled=false`(inbox); 任一有卡节点缺宿主驱动 → **fail-fast**, 提示装宿主驱动或显式 kmm |
| `inbox` | 强制 `driver.enable=false` + KMM 关闭; 缺宿主驱动仅告警(用户自行补) |
| `kmm` | 启用 KMM; 要求 cert-manager CRD + `AMD_GPU_DRIVER_IMAGE`; `driver.enable=true` |

**inbox(默认)**: 节点已安装 amdgpu 驱动(内核模块 + `/dev/kfd`), operator 只部署
device plugin/labeller/metrics exporter, 不触碰驱动。ROCm 官方推荐的生产形态之一是
OS 镜像预装 `amdgpu-dkms`; 本仓测试环境无 AMD 卡, 该路径的驱动部分未实测。

**KMM(opt-in)**: KMM 按节点 OS/内核/驱动版本选择镜像 tag
`ubuntu-<OS 版本>-<内核>-<驱动版本>`, 例如 `ubuntu-24.04-6.8.0-136-generic-6.2.2`。
模块在安装前**逐节点检查该 tag 是否存在于 `AMD_GPU_DRIVER_IMAGE`**, 缺失即 fail-fast:
离线环境**不支持集群内构建**(需要 repo.radeon.com 包源)。预编译镜像准备流程见
[AMD 官方文档](https://instinct.docs.amd.com/projects/gpu-operator/en/latest/drivers/precompiled-driver.html)。

> `AMD_GPU_DRIVER_VERSION` 必须与预编译镜像 tag 中的**驱动版本**一致(如 `6.2.2`),
> 不一定等于 chart 默认的 `30.20.1`(ROCm release 编号)。设置错误会在安装前被 tag 门禁拦下。

> **黑名单**: 使用 out-of-tree 驱动时, 需按 AMD 文档把 inbox `amdgpu` 加入
> `/etc/modprobe.d/blacklist-amdgpu.conf` 并重建 initramfs/重启; 本模块不自动修改节点。

## 6. cluster.conf 变量表

| 变量 | 默认 | 说明 |
|---|---|---|
| `AMD_GPU_OPERATOR_ENABLED` | true | 总开关(默认启用; 显式 false 关闭; `--enable amd_gpu` / `--steps amd_gpu`) |
| `ONLINE_DEPLOY_AMD_GPU_OPERATOR` | false | false=离线(tar→内网 registry) / true=在线 |
| `AMD_GPU_OPERATOR_VERSION` | v1.5.1 | chart 与组件版本(★ 升级只改 `versions/base.yaml`) |
| `AMD_GPU_DEVICE_PLUGIN_VERSION` | 1.31.0.12 | device plugin tag(labeller = `labeller-<ver>`) <!-- secret-scan: allow(AMD device plugin version, not a public IPv4) -->
| `AMD_GPU_NFD_VERSION` | v0.18.3 | chart 自带 NFD tag |
| `AMD_GPU_BUSYBOX_TAG` | 1.36 | init container |
| `AMD_GPU_ROCM_TERMINAL_TAG` | 6.4 | 验证样例 |
| `AMD_GPU_OPERATOR_NAMESPACE` | amd-operator | 命名空间 |
| `AMD_GPU_OPERATOR_RELEASE` | amd-gpu-operator | Helm release |
| `AMD_GPU_OPERATOR_CHART_SYNC` | auto | chart 刷新 auto/online/offline |
| `AMD_GPU_OPERATOR_ONLINE_IMAGE_BASE` | 空 | 仅在线: 镜像前缀(如 Harbor mirrors) |
| `AMD_GPU_DRIVER_DEPLOY` | auto | auto/inbox/kmm |
| `AMD_GPU_DRIVER_VERSION` | 30.20.1 | KMM 驱动版本(chart 默认; 仅 kmm 用) |
| `AMD_GPU_DRIVER_IMAGE` | 空 | KMM 驱动镜像仓库(不含 tag; kmm 必填) |
| `AMD_GPU_OPERATOR_MASTER_PLACEMENT` | true | 非 DaemonSet 组件默认钉 master(required 亲和 + toleration; 兼容 1/yes/on, 忽略空白/大小写); false=按 chart 默认 |
| `NFD_ENABLED` | true | true=使用集群级 NFD, operator 内嵌 NFD 关闭 |

> **存量命名空间兼容(2026-12-22)**: 默认命名空间由 `kube-amd-gpu` 改为 `amd-operator` 后,
> 安装/卸载/验证在 `cubestack-install-record` 含 `amd_gpu` 登记时, 会通过 Helm release secret
> 或集群级 Helm 注记解析已有 release 的实际命名空间(如 `kube-amd-gpu`)并沿用, 只对未登记的
> 全新安装使用配置默认值 `amd-operator`。如需把旧安装迁移到新命名空间, 先卸载旧安装
> (`--steps amd_gpu` 的 uninstall) 再重新部署。

## 7. 验证与边界

`--steps verify_amd_gpu` 四步: ①全部 Pod Running/Completed, 并校验非 DaemonSet Pod 均在 master
(受 `AMD_GPU_OPERATOR_MASTER_PLACEMENT` 门控) ②DeviceConfig Ready
(无卡时 `NoMatchingNodes` 视为预期) ③AMD PCI 探测(0x1002 + display class, 或 `/dev/kfd`)
④**有卡**: NFD `amd-gpu` 标签 + `amd.com/gpu` allocatable + `rocm-terminal` 样例输出
`ROCm available: True`; **无 AMD 卡**: 组件级通过 + 醒目"未验真卡"边界提示。

> **纯 CPU 判定(2026-12-01)**: GPU 探测已扩展为 NVIDIA/MetaX/AMD 三厂商;
> 任一厂商有卡或探测未知都不称"纯 CPU"。

⚠ 本仓库测试集群无 AMD 硬件 → 驱动加载、`/dev/kfd` 注入、真实算力未验证。
真卡首验清单:

```bash
kubectl -n amd-operator get pods,ds            # 全绿
kubectl get nodes -l feature.node.kubernetes.io/amd-gpu=true
kubectl get nodes -o json | grep -A2 'amd.com/gpu'
sudo ./deploy-cluster.sh --steps verify_amd_gpu
```

## 8. 卸载与残留

`cluster-teardown` 反序优雅卸载,或 `helm uninstall amd-gpu-operator -n amd-operator`。
模块卸载顺序: 先摘 DeviceConfig finalizer 并删除该 CR(避免 `helm uninstall --wait` 卡在
finalizer 上超时)→ `helm uninstall`(尽力)→ 按 Helm 注记(`meta.helm.sh/release-name` +
`meta.helm.sh/release-namespace`)清理遗留的集群级资源(ClusterRole/Binding、DeviceClass、
AMD NodeFeatureRule、webhook)→ `deviceconfigs.amd.com` / `remediationworkflowstatuses.amd.com` /
KMM CRD → chart 自带 NFD 的 CRD(集群级 NFD 时保留)→ 命名空间。

> **跨命名空间重装**: 若旧 `helm uninstall --wait` 曾超时且命名空间已被删除, release secret
> 会随命名空间消失, 但 chart 的集群级资源仍带旧 `release-namespace` 注记, 新命名空间
> `helm install` 会报 `invalid ownership metadata`。新版卸载分支已按上述注记幂等清理;
> 手工卸载残留时可查 `kubectl get clusterrole,clusterrolebinding,deviceclasses.resource.k8s.io,nodefeaturerules.nfd.k8s-sigs.io -o json`
> 中 `meta.helm.sh/release-name=amd-gpu-operator` 的对象。

> **归属保护**: 卸载分支只处理本安装器登记过的安装(`kube-system/cubestack-install-record`
> 含 `amd_gpu`)。命名空间或 CRD 存在本身不算所有权证据 —— 手工安装的同名 chart / 其它
> KMM 使用者不会被误删; 这类残留请按官方方式手工清理。

**节点侧残留**(不在模块清理范围): 已加载的 `amdgpu` 内核模块(重启清除)、
`/etc/modprobe.d/blacklist-amdgpu.conf`、KMM 构建/推送的驱动镜像、containerd 配置。

## 9. 故障排查

| 症状 | 首查 | 常见根因 |
|---|---|---|
| Pod ImagePullBackOff(离线) | 镜像是否推入 registry:`curl <registry>/v2/.../tags/list` | 离线 tar 缺料(看模块推送日志"未就绪") |
| DeviceConfig `NoMatchingNodes` | `kubectl get nodes -l feature.node.kubernetes.io/amd-gpu=true` | NFD 未就绪/NodeFeatureRule 缺失 |
| device plugin pod CrashLoop | `kubectl -n amd-operator logs ds/<device-plugin>` | `/dev/kfd` 不存在(宿主驱动未装) |
| `amd.com/gpu` allocatable 为空 | 设备插件日志 / DeviceConfig 条件 / `kubectl get node <node> -o json \| grep metricsexporter` | 驱动未加载、kubelet device-plugins 路径不一致; 或 Radeon 卡在 GECC 未启用时 exporter 报 `GPU_ECC_UNCORRECT_UMC` 假计数 → 节点 labels `metricsexporter.amd.com.gpu.*.state=unhealthy`(模块检测到 Radeon 会自动下发 `amd-exporter-health-config` 放宽 UMC 阈值并写入 DeviceConfig) |
| KMM Module 不 Ready | `kubectl get modules -A`; 驱动构建 pod 日志 | 预编译镜像 tag 不存在 / cert-manager 未就绪 |
| 只有部分节点有 GPU | `kubectl get nodes -o wide`; 节点 `uname -r` | 内核/OS 与预编译驱动 tag 不匹配 |
| 非 DaemonSet Pod 落到 worker / verify 报未位于 master | `kubectl -n amd-operator get pods -o wide`; `kubectl get nodes --show-labels \| grep control-plane` | 未重跑 `--steps amd_gpu` 应用 placement values / master 缺 `control-plane` 标签 / 显式关了 `AMD_GPU_OPERATOR_MASTER_PLACEMENT` |
| chart 升级后推送集异常 | `bash tools/images/amd-chart-images.sh <tgz>` | 提取绊线报错 = chart 形态漂移, 核对提取逻辑 |

## 10. chart 离线副本与升级流程(运维)

**vendored 副本**: `deployments/cubestack-addon/amd-gpu-operator/gpu-operator-charts-v1.5.1.tgz`
+ `.digest` 边车; 同目录 `values-master-placement.yaml` 为非 DaemonSet 组件 master placement
覆写(升级 chart 时需确认 `controllerManager`/`kmm`/`node-feature-discovery` 字段仍兼容);
模块部署**恒用**这份本地副本,在线模式只用于比对刷新。
上游为普通 HTTP Helm 仓库 `https://rocm.github.io/gpu-operator`(仓库名 `rocm`,
chart `gpu-operator-charts`),`helm pull` **不输出** OCI `Digest:` 行,因此边车记录
tgz 文件的 sha256(`sha256:<hex>`),不是 OCI manifest digest。

已知 chart 形态(提取器维护参考): operator/NFD/KMM 的 PodSpec 镜像是完整 ref;
DeviceConfig CR 的 `devicePluginImage`/`nodeLabellerImage`/`initContainerImage`/
`utilsContainer.image`/`metricsExporter.image` 是独立字段; KMM 的 worker/sign/build
镜像以 `RELATED_IMAGE_*` 环境变量出现; `testRunner`/`configManager`/`draDriver`
镜像即使组件关闭也存在于 CR 默认值,提取器按支持边界过滤(见
`tools/images/amd-chart-images.sh` 头部)。chart v1.5.1 依赖 NFD subchart v0.18.3
与 KMM subchart v1.0.0;`kmm.enabled=false + kmm.watch=false` 是上游支持的纯 inbox
驱动模式。

升级步骤:

```bash
# ① 联网机拉新 chart(示例 v1.5.2)
helm pull rocm/gpu-operator-charts --version v1.5.2 -d /tmp
cd deployments/cubestack-addon/amd-gpu-operator
cp /tmp/gpu-operator-charts-v1.5.2.tgz .
# ② 更新 sha256 边车(普通 Helm 仓库不能自己编 OCI digest)
printf 'sha256:%s' "$(sha256sum gpu-operator-charts-v1.5.2.tgz | awk '{print $1}')" \
    > gpu-operator-charts-v1.5.2.tgz.digest
# ③ 更新 versions/base.yaml 的 AMD_GPU_OPERATOR_VERSION → make sync-versions;
#    在 container-image-mirror 更新对应镜像 tag/digest 并重新物化版本树;
# ④ 提交 tgz + .digest 边车(不提交 = 下次部署又回到旧版)
sudo ./deploy-cluster.sh --steps amd_gpu     # REPEAT:0 → 先 --fresh 或删 amd_gpu 状态
sudo ./deploy-cluster.sh --steps verify_amd_gpu
```
