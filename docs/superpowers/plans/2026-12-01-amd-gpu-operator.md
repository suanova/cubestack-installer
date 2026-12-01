# AMD GPU Operator 在线/离线部署实施计划

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** 在 CubeStack installer 中新增 `amd_gpu` 部署模块与 `verify_amd_gpu` 验证模块，镜像经 container-image-mirror/Harbor，支持 v1.5.1 AMD GPU Operator 的在线与离线部署。

**Architecture:** 与 NVIDIA 模块同构：chart 渲染提取镜像集 → 离线 tar 推入集群内置 registry 的 `mirrors/**`，或在线直接用 Harbor `mirrors/**` 前缀；chart 恒用 vendored 副本；默认 inbox 驱动（KMM 关闭），KMM 为显式 opt-in。

**Tech Stack:** Bash、Helm 3、skopeo、Python 3（标准库）、kubectl、container-image-mirror（YAML + index.json）。

**Spec:** `docs/superpowers/specs/2026-12-01-amd-gpu-operator-design.md`

## Global Constraints

- chart 版本固定 `v1.5.1`；device plugin `1.31.0.12`；NFD `v0.18.3`；busybox `1.36`；rocm-terminal `6.4`。 <!-- secret-scan: allow(AMD device plugin version, not a public IPv4) -->
- 所有镜像必须带明确 tag，禁止 `latest`。
- 模块必须 `init_remote_kubectl || exit 1`，禁止手抄 K/SSH 初始化块。
- 模块必须 `# UNINSTALL: 1` 且卸载分支位于 TOGGLE 检查之前。
- 安装成功收尾必须 `record_installed_component "amd_gpu"`。
- chart 必须 vendored 在 `deployments/cubestack-addon/amd-gpu-operator/`，安装恒用本地副本。
- 镜像来源唯一：`container-image-mirror` 清单 + `versions/base.yaml`，不得新增 installer 侧镜像清单。
- 离线 tar 不入库；`deployments/offline-files/amd-gpu-operator/README.md` 入库保留目录。
- 默认不启用 KMM / cert-manager；不启用 remediation/DRA/DCM/test-runner。
- 提交信息结尾加 `Co-Authored-By: Claude Code <noreply@anthropic.com>`。

---

### Task 1: mirror 仓库 AMD 镜像清单

**Files:**
- Create: `~/container-image-mirror/images/amd-gpu.yaml`
- Modify: `~/container-image-mirror/images/kubernetes.yaml`
- Modify: `~/container-image-mirror/index.json`（`make index` 生成）

**Interfaces:**
- Produces: catalog ids `amd-gpu/gpu-operator`, `amd-gpu/gpu-operator-utils`, `amd-gpu/k8s-device-plugin`（两个 tag）、`amd-gpu/device-metrics-exporter`、`amd-gpu/rocm-terminal`、`amd-gpu/kernel-module-management-{operator,webhook-server,worker,signimage}`；`kubernetes/busybox` 新增 `1.36`；`kubernetes/node-feature-discovery` 新增 `v0.18.3`。

- [ ] **Step 1: 写 `images/amd-gpu.yaml`**

```yaml
apiVersion: mirror.suanova.io/v1alpha1
kind: ImageMirrorList
metadata:
  name: amd-gpu
  description: AMD GPU Operator (ROCm) controller, device plugin, metrics exporter and KMM images.

spec:
  defaults:
    platforms:
      - linux/amd64

  images:
    - name: gpu-operator
      source: docker.io/rocm/gpu-operator
      target: harbor.isuanova.com/mirrors/docker.io/rocm/gpu-operator
      versions:
        - tag: "v1.5.1"
          digest: sha256:572243df68701bd9f239820966ac333b75bf02182cb930ab7ef4bcc9232948e8

    - name: gpu-operator-utils
      source: docker.io/rocm/gpu-operator-utils
      target: harbor.isuanova.com/mirrors/docker.io/rocm/gpu-operator-utils
      versions:
        - tag: "v1.5.1"
          digest: sha256:7412c4492be5bc5ed0d9925813a1f244377155a52f72376e1aeab9c4dc0380e0

    - name: k8s-device-plugin
      source: docker.io/rocm/k8s-device-plugin
      target: harbor.isuanova.com/mirrors/docker.io/rocm/k8s-device-plugin
      versions:
        - tag: "1.31.0.12"  # secret-scan: allow(AMD device plugin version, not a public IPv4)
          digest: sha256:6437c74f6566e5d11c20c42369fca7194315943aea91f7bd6c98de1b19caf117
        - tag: "labeller-1.31.0.12"
          digest: sha256:c7a7a8634b0a29f230e923858c4bd8c670446d6ae3f1f4f60a96fcd26632c6c3

    - name: device-metrics-exporter
      source: docker.io/rocm/device-metrics-exporter
      target: harbor.isuanova.com/mirrors/docker.io/rocm/device-metrics-exporter
      versions:
        - tag: "v1.5.1"
          digest: sha256:cbef5772c435d648ebd6de705517c4978efdb4b5650952c6797cc2bf15af747a

    - name: rocm-terminal
      source: docker.io/rocm/rocm-terminal
      target: harbor.isuanova.com/mirrors/docker.io/rocm/rocm-terminal
      versions:
        - tag: "6.4"
          digest: sha256:72b323c5d56c511ea75f7353d0fee04e637390dd4874d414020284627a658014

    - name: kernel-module-management-operator
      source: docker.io/rocm/kernel-module-management-operator
      target: harbor.isuanova.com/mirrors/docker.io/rocm/kernel-module-management-operator
      versions:
        - tag: "v1.5.1"
          digest: sha256:8164cf7b453eb809063c0819cca2077042eb9a7a2e5a50fb4337ef29beff2a4a

    - name: kernel-module-management-webhook-server
      source: docker.io/rocm/kernel-module-management-webhook-server
      target: harbor.isuanova.com/mirrors/docker.io/rocm/kernel-module-management-webhook-server
      versions:
        - tag: "v1.5.1"
          digest: sha256:e68b6908d6d12cd306a29f17429c94b68fd419f59849297921bd3aa00469df82

    - name: kernel-module-management-worker
      source: docker.io/rocm/kernel-module-management-worker
      target: harbor.isuanova.com/mirrors/docker.io/rocm/kernel-module-management-worker
      versions:
        - tag: "v1.5.1"
          digest: sha256:25a0a0768f9e7dd9dafb064a3e4e398e8ef4c5fdbdd2d74a7522d498aa35f6d6

    - name: kernel-module-management-signimage
      source: docker.io/rocm/kernel-module-management-signimage
      target: harbor.isuanova.com/mirrors/docker.io/rocm/kernel-module-management-signimage
      versions:
        - tag: "v1.5.1"
          digest: sha256:a6b5a8bd5d15854c6bc0b14f99be76b746492a62bc56a5fbed017c0fac71d669
```

- [ ] **Step 2: 在 `images/kubernetes.yaml` 的 busybox 与 NFD 版本列表追加 tag**

busybox 追加：

```yaml
        - tag: "1.36"
          digest: sha256:73aaf090f3d85aa34ee199857f03fa3a95c8ede2ffd4cc2cdb5b94e566b11662
```

NFD 追加：

```yaml
        - tag: "v0.18.3"
          digest: sha256:f9ef2ebee55141a1758d3c0a87bb701f5db2adf6856f7218b11bc2bac7b63862
```

- [ ] **Step 3: 重新生成 index 并校验**

Run:
```bash
cd ~/container-image-mirror
make index
make validate
jq -r '.images[] | select(.id|startswith("amd-gpu/")) | .id' index.json
```
Expected: `make validate` 通过；输出 9 个 `amd-gpu/*` id；kubernetes 两个条目包含新 tag。

- [ ] **Step 4: 本地预览同步计划**

Run: `make dry-run ARGS="--category amd-gpu" 2>&1 | tail -40`
Expected: 列出 9 个镜像与目标 tag，无 `latest`，无 digest drift。

- [ ] **Step 5: 提交到 mirror 仓库分支（不直接推 main）**

```bash
cd ~/container-image-mirror
git checkout -b feat/amd-gpu-operator
git add images/amd-gpu.yaml images/kubernetes.yaml index.json
git commit -m "feat(gpu): mirror AMD GPU Operator v1.5.1 images

Co-Authored-By: Claude Code <noreply@anthropic.com>"
```

---

### Task 2: installer 版本清单与生成文件

**Files:**
- Modify: `versions/base.yaml`
- Modify: `versions/groups.yaml`
- Modify: `versions/README.md`
- Modify: `deployments/config/cluster.defaults.conf`（generated block，由工具生成）
- Modify: `deployments/config/profiles/v2.32.0.profile`（generated）
- Modify: `deployments/kubespray/inventory/cubestack-cluster/group_vars/all/k8s-versions.yml`（generated）

**Interfaces:**
- Produces: env vars 供模块与 `install-online.sh` 使用：`AMD_GPU_OPERATOR_VERSION=v1.5.1`、`AMD_GPU_DEVICE_PLUGIN_VERSION=1.31.0.12`、`AMD_GPU_NFD_VERSION=v0.18.3`、`AMD_GPU_BUSYBOX_TAG=1.36`、`AMD_GPU_ROCM_TERMINAL_TAG=6.4`。 <!-- secret-scan: allow(AMD device plugin version, not a public IPv4) -->
- Produces: image keys `amd-gpu-operator:<source>`，dest `offline-files/amd-gpu-operator`，tar 命名 `<host>_<path>_<tag>.tar`。

- [ ] **Step 1: 在 `versions/base.yaml` 的 `env` 中加入版本变量**

```yaml
  AMD_GPU_OPERATOR_VERSION: v1.5.1
  AMD_GPU_DEVICE_PLUGIN_VERSION: 1.31.0.12  # secret-scan: allow(AMD device plugin version, not a public IPv4)
  AMD_GPU_NFD_VERSION: v0.18.3
  AMD_GPU_BUSYBOX_TAG: '1.36'
  AMD_GPU_ROCM_TERMINAL_TAG: '6.4'
```

- [ ] **Step 2: 在 `versions/groups.yaml` 的 groups 中加入**

```yaml
  amd-gpu-operator:
    description: AMD GPU Operator images
    consumer: amd_gpu
    kind: image
```

- [ ] **Step 3: 在 `versions/base.yaml` 的 images 列表末尾加入 11 个条目**

```yaml
# AMD GPU Operator (ROCm) images. v1.5.1 chart; device plugin 1.31.0.12;  # secret-scan: allow(AMD device plugin version, not a public IPv4)
# NFD v0.18.3 is required by the chart's bundled NFD subchart.
- key: amd-gpu-operator:docker.io/rocm/gpu-operator
  catalog_id: amd-gpu/gpu-operator
  version: ${AMD_GPU_OPERATOR_VERSION}
  dest: offline-files/amd-gpu-operator
  tar: docker.io_rocm_gpu-operator_${AMD_GPU_OPERATOR_VERSION}.tar
- key: amd-gpu-operator:docker.io/rocm/gpu-operator-utils
  catalog_id: amd-gpu/gpu-operator-utils
  version: ${AMD_GPU_OPERATOR_VERSION}
  dest: offline-files/amd-gpu-operator
  tar: docker.io_rocm_gpu-operator-utils_${AMD_GPU_OPERATOR_VERSION}.tar
- key: amd-gpu-operator:docker.io/rocm/k8s-device-plugin
  catalog_id: amd-gpu/k8s-device-plugin
  version: ${AMD_GPU_DEVICE_PLUGIN_VERSION}
  dest: offline-files/amd-gpu-operator
  tar: docker.io_rocm_k8s-device-plugin_${AMD_GPU_DEVICE_PLUGIN_VERSION}.tar
- key: amd-gpu-operator:docker.io/rocm/k8s-device-plugin-labeller
  catalog_id: amd-gpu/k8s-device-plugin
  version: labeller-${AMD_GPU_DEVICE_PLUGIN_VERSION}
  dest: offline-files/amd-gpu-operator
  tar: docker.io_rocm_k8s-device-plugin_labeller-${AMD_GPU_DEVICE_PLUGIN_VERSION}.tar
- key: amd-gpu-operator:docker.io/rocm/device-metrics-exporter
  catalog_id: amd-gpu/device-metrics-exporter
  version: ${AMD_GPU_OPERATOR_VERSION}
  dest: offline-files/amd-gpu-operator
  tar: docker.io_rocm_device-metrics-exporter_${AMD_GPU_OPERATOR_VERSION}.tar
- key: amd-gpu-operator:docker.io/rocm/rocm-terminal
  catalog_id: amd-gpu/rocm-terminal
  version: ${AMD_GPU_ROCM_TERMINAL_TAG}
  dest: offline-files/amd-gpu-operator
  tar: docker.io_rocm_rocm-terminal_${AMD_GPU_ROCM_TERMINAL_TAG}.tar
- key: amd-gpu-operator:docker.io/library/busybox
  catalog_id: kubernetes/busybox
  version: ${AMD_GPU_BUSYBOX_TAG}
  dest: offline-files/amd-gpu-operator
  tar: docker.io_library_busybox_${AMD_GPU_BUSYBOX_TAG}.tar
- key: amd-gpu-operator:registry.k8s.io/nfd/node-feature-discovery
  catalog_id: kubernetes/node-feature-discovery
  version: ${AMD_GPU_NFD_VERSION}
  dest: offline-files/amd-gpu-operator
  tar: registry.k8s.io_nfd_node-feature-discovery_${AMD_GPU_NFD_VERSION}.tar
- key: amd-gpu-operator:docker.io/rocm/kernel-module-management-operator
  catalog_id: amd-gpu/kernel-module-management-operator
  version: ${AMD_GPU_OPERATOR_VERSION}
  dest: offline-files/amd-gpu-operator
  tar: docker.io_rocm_kernel-module-management-operator_${AMD_GPU_OPERATOR_VERSION}.tar
- key: amd-gpu-operator:docker.io/rocm/kernel-module-management-webhook-server
  catalog_id: amd-gpu/kernel-module-management-webhook-server
  version: ${AMD_GPU_OPERATOR_VERSION}
  dest: offline-files/amd-gpu-operator
  tar: docker.io_rocm_kernel-module-management-webhook-server_${AMD_GPU_OPERATOR_VERSION}.tar
- key: amd-gpu-operator:docker.io/rocm/kernel-module-management-worker
  catalog_id: amd-gpu/kernel-module-management-worker
  version: ${AMD_GPU_OPERATOR_VERSION}
  dest: offline-files/amd-gpu-operator
  tar: docker.io_rocm_kernel-module-management-worker_${AMD_GPU_OPERATOR_VERSION}.tar
- key: amd-gpu-operator:docker.io/rocm/kernel-module-management-signimage
  catalog_id: amd-gpu/kernel-module-management-signimage
  version: ${AMD_GPU_OPERATOR_VERSION}
  dest: offline-files/amd-gpu-operator
  tar: docker.io_rocm_kernel-module-management-signimage_${AMD_GPU_OPERATOR_VERSION}.tar
```

- [ ] **Step 4: 更新 `versions/README.md` 的 group 表**

在 `metax-gpu-operator` 行后加：

```markdown
| `amd-gpu-operator` | AMD GPU Operator 镜像 | image |
```

- [ ] **Step 5: 运行版本生成与校验**

Run:
```bash
make sync-versions
make check-versions
python3 deployments/scripts/tools/validate-base-baseline.py
```
Expected: 三条命令均 exit 0；`cluster.defaults.conf` 生成块出现 `AMD_GPU_*` 变量。

- [ ] **Step 6: 用本地 index 解析镜像计划**

Run:
```bash
cd ~/container-image-mirror && make index >/dev/null
cd /home/ubuntu/cubestack-installer
python3 deployments/scripts/tools/online/lib-base-catalog.py \
  --baseline versions/base.yaml --index ~/container-image-mirror/index.json \
  | jq -r '.images[] | select(.key|startswith("amd-gpu-operator:")) | .ref'
```
Expected: 12 行 `harbor.isuanova.com/mirrors/...@sha256:...`，无报错。

- [ ] **Step 7: 提交**

```bash
git add versions/base.yaml versions/groups.yaml versions/README.md \
  deployments/config/cluster.defaults.conf deployments/config/profiles/v2.32.0.profile \
  deployments/kubespray/inventory/cubestack-cluster/group_vars/all/k8s-versions.yml
git commit -m "feat(versions): add AMD GPU Operator image group

Co-Authored-By: Claude Code <noreply@anthropic.com>"
```

---

### Task 3: vendored AMD chart

**Files:**
- Create: `deployments/cubestack-addon/amd-gpu-operator/gpu-operator-charts-v1.5.1.tgz`
- Create: `deployments/cubestack-addon/amd-gpu-operator/gpu-operator-charts-v1.5.1.tgz.digest`
- Create: `deployments/cubestack-addon/amd-gpu-operator/CUBSTACK.md`

**Interfaces:**
- Produces: `CHART_TGZ` path and `sha256:` sidecar consumed by `helm_chart_ensure`.

- [ ] **Step 1: 拉取并复制 chart**

```bash
mkdir -p /home/ubuntu/cubestack-installer/deployments/cubestack-addon/amd-gpu-operator
cd /tmp && rm -rf amd-chart-pull && mkdir amd-chart-pull
helm pull rocm/gpu-operator-charts --version v1.5.1 --destination /tmp/amd-chart-pull
cp /tmp/amd-chart-pull/gpu-operator-charts-v1.5.1.tgz \
  /home/ubuntu/cubestack-installer/deployments/cubestack-addon/amd-gpu-operator/
```

- [ ] **Step 2: 写 sha256 边车**

```bash
cd /home/ubuntu/cubestack-installer/deployments/cubestack-addon/amd-gpu-operator
printf 'sha256:%s' "$(sha256sum gpu-operator-charts-v1.5.1.tgz | awk '{print $1}')" \
  > gpu-operator-charts-v1.5.1.tgz.digest
cat gpu-operator-charts-v1.5.1.tgz.digest
```
Expected: `sha256:<64 hex>`。

- [ ] **Step 3: 写 `CUBSTACK.md`**

内容说明：上游 `https://rocm.github.io/gpu-operator`、chart 名 `gpu-operator-charts`、版本 v1.5.1、普通 HTTP repo 的 digest 边车为 tgz sha256（不是 OCI manifest digest）、升级时手工 `helm pull` 并更新边车、镜像集由 `tools/images/amd-chart-images.sh` 提取。

- [ ] **Step 4: 提交**

```bash
git add deployments/cubestack-addon/amd-gpu-operator
git commit -m "feat(addon): vendor AMD GPU Operator v1.5.1 chart

Co-Authored-By: Claude Code <noreply@anthropic.com>"
```

---

### Task 4: chart 镜像提取器与单测

**Files:**
- Create: `deployments/scripts/tools/images/amd-chart-images.sh`
- Create: `deployments/scripts/tools/tests/test-amd-chart-images.sh`

**Interfaces:**
- Produces: `bash amd-chart-images.sh <chart.tgz|dir> [helm --set ...]` → stdout 每行一个上游全限定 ref，按字典序；stderr 可有人类可读提示；exit 1 表示渲染失败或完整性绊线触发。
- Consumes: `helm`、`python3`（标准库）。

- [ ] **Step 1: 写失败测试 `test-amd-chart-images.sh`**

测试用一个最小 chart 夹具（自包含 tgz），渲染出：
- Deployment `image: docker.io/rocm/gpu-operator:v1.5.1`
- DaemonSet `image: registry.k8s.io/nfd/node-feature-discovery:v0.18.3`
- DeviceConfig CR 包含 `initContainerImage: busybox:1.36`、`devicePluginImage: rocm/k8s-device-plugin:1.31.0.12`、`nodeLabellerImage: rocm/k8s-device-plugin:labeller-1.31.0.12`、`image: docker.io/rocm/device-metrics-exporter:v1.5.1`、`image: docker.io/rocm/test-runner:v1.5.1`（应被过滤） <!-- secret-scan: allow(AMD device plugin version, not a public IPv4) -->
- KMM Deployment `image: docker.io/rocm/kernel-module-management-operator:v1.5.1` 与 `RELATED_IMAGE_WORKER` value；当 `--set kmm.enabled=false` 时不出现（夹具用 `{{ if .Values.kmm.enabled }}` 包裹）

断言：
1. 输出包含 `docker.io/rocm/gpu-operator:v1.5.1`、`docker.io/rocm/gpu-operator-utils:v1.5.1`、`docker.io/rocm/k8s-device-plugin:1.31.0.12`、`docker.io/rocm/k8s-device-plugin:labeller-1.31.0.12`、`docker.io/rocm/device-metrics-exporter:v1.5.1`、`docker.io/library/busybox:1.36`、`registry.k8s.io/nfd/node-feature-discovery:v0.18.3`。 <!-- secret-scan: allow(AMD device plugin version, not a public IPv4) -->
2. 输出**不包含** `test-runner`、`device-config-manager`、`k8s-gpu-dra-driver`、`kube-rbac-proxy`、`driverImage`。
3. `--set kmm.enabled=true` 时输出包含 4 个 `kernel-module-management-*`；默认（false）时不含。
4. `--set node-feature-discovery.enabled=false` 时输出不含 NFD，但仍通过（NFD 非核心绊线）。
5. 把 chart 夹具删掉一个核心 image 后，工具 exit 1 且 stderr 含 `【错误】镜像提取不完整`。

- [ ] **Step 2: 运行测试确认失败**

Run: `bash deployments/scripts/tools/tests/test-amd-chart-images.sh`
Expected: FAIL（工具不存在）。

- [ ] **Step 3: 实现 `amd-chart-images.sh`**

实现要点：
- `helm template amd-gpu-operator "$CHART" -n kube-amd-gpu "$@"` 渲染。
- Python 解析 stdin：
  - 正则收集 `image:\s*"?([^"\s]+)"?`、`\b\w*Image:\s*"?([^"\s]+)"?`（键名以 `Image` 结尾）。
  - 收集 `name: RELATED_IMAGE_\w+` 后随的 `value: "?([^"\s]+)"?`。
  - 归一化：已知 registry 前缀保留；无 `/` → `docker.io/library/<ref>`；其余 → `docker.io/<ref>`。
  - 丢弃无 tag 的 ref（最后一段无 `:`）、`myUserName/driverImage`、basename ∈ `{test-runner, device-config-manager, k8s-gpu-dra-driver, kube-rbac-proxy}`。
  - 去重排序。
- bash 侧从 `"$@"` 解析 `kmm.enabled=true`、`node-feature-discovery.enabled=false`，传给 Python 的 `--require-kmm/--require-nfd`。
- 完整性绊线：必须存在 `docker.io/rocm/gpu-operator:`、`docker.io/rocm/gpu-operator-utils:`、`docker.io/rocm/k8s-device-plugin:`（至少一个）、`docker.io/rocm/device-metrics-exporter:`、`docker.io/library/busybox:`；`--require-kmm` 时再加 4 个 KMM；`--require-nfd` 时 NFD。
- 缺失时 stderr 打印 `【错误】镜像提取不完整, 缺: ...` 与已提取列表，exit 1。
- 文件头写明唯一来源、禁用组件边界、用法。

- [ ] **Step 4: 用真实 chart 验证**

Run:
```bash
bash deployments/scripts/tools/images/amd-chart-images.sh \
  deployments/cubestack-addon/amd-gpu-operator/gpu-operator-charts-v1.5.1.tgz \
  --set kmm.enabled=false --set kmm.watch=false \
  --set remediation.enabled=false \
  --set node-feature-discovery.enabled=true \
  --set deviceConfig.spec.commonConfig.initContainerImage=docker.io/library/busybox:1.36 \
  --set deviceConfig.spec.commonConfig.utilsContainer.image=docker.io/rocm/gpu-operator-utils:v1.5.1 \
  --set deviceConfig.spec.devicePlugin.nodeLabellerImage=docker.io/rocm/k8s-device-plugin:labeller-1.31.0.12 \
  --set deviceConfig.spec.metricsExporter.image=docker.io/rocm/device-metrics-exporter:v1.5.1 \
  --set deviceConfig.spec.devicePlugin.devicePluginImage=docker.io/rocm/k8s-device-plugin:1.31.0.12  # secret-scan: allow(AMD device plugin version, not a public IPv4)
```
Expected: 7 个 ref（operator、utils、device plugin、labeller、metrics exporter、busybox、NFD）。

- [ ] **Step 5: 运行单测确认通过**

Run: `bash deployments/scripts/tools/tests/test-amd-chart-images.sh`
Expected: 全部 ok，exit 0。

- [ ] **Step 6: 提交**

```bash
git add deployments/scripts/tools/images/amd-chart-images.sh \
  deployments/scripts/tools/tests/test-amd-chart-images.sh
git commit -m "feat(gpu): add AMD chart image extractor

Co-Authored-By: Claude Code <noreply@anthropic.com>"
```

---

### Task 5: lib-common 探测与 chart sha256 支持

**Files:**
- Modify: `deployments/scripts/lib-common.sh`
- Modify: `deployments/scripts/tools/tests/test-gpu-vendor-probe.sh`
- Create: `deployments/scripts/tools/tests/test-helm-chart-ensure-sha256.sh`

**Interfaces:**
- Produces:
  - `node_amd_gpu_pci_count <ip> [user]` → `N|unknown`（vendor 0x1002 且 class 0x03xxxx；`/dev/kfd` 存在但计数为 0 时返回 1）
  - `node_host_amd_driver_works <ip> [user]` → `yes|no|unknown`（`/dev/kfd` 存在为 yes）
  - `node_gpu_probe` stdout 改为 `"<nvidia> <metax|unknown> <amd|unknown>"`
  - `node_gpu_is_pure_cpu <nv> <mx> [amd]`
  - `helm_chart_ensure` 第 7 个参数 `digest_mode`（`helm` 默认 / `sha256`）
  - release 模式派生 `AMD_GPU_OPERATOR_OFFLINE_DIR="${OFFLINE_FILES_ROOT}/amd-gpu-operator"` 并 export。

- [ ] **Step 1: 更新 `test-gpu-vendor-probe.sh` 夹具为三字段并加 AMD 用例**

把 fake ssh 输出 fixture 从 `"2 0"` 等改为 `"2 0 0"`；新增：
- `0 0 2` → 非纯 CPU（AMD only）
- `0 0 0` → 纯 CPU
- `0 unknown unknown` → 非纯 CPU
- SSH 失败 → `0 unknown unknown`
`_pure` 改为传三参；所有旧断言补第三参 0。

- [ ] **Step 2: 运行更新后的测试确认失败**

Run: `bash deployments/scripts/tools/tests/test-gpu-vendor-probe.sh`
Expected: FAIL（当前 `node_gpu_probe` 只输出两字段，`node_gpu_is_pure_cpu` 忽略第三参）。

- [ ] **Step 3: 实现 lib-common 探测函数**

```bash
# 远程统计 AMD GPU: PCI vendor 0x1002 且 class 0x0300xx/0x0380xx;
# /dev/kfd 存在但 PCI 未命中时按 1 计(KFD 是 amdgpu 计算栈的强信号)。
node_amd_gpu_pci_count() {
    local _ip="$1" _u="${2:-$(ssh_user_for_ip "$1")}" _n
    _n="$(ssh -i "${SSH_KEY}" -o BatchMode=yes -o StrictHostKeyChecking=no \
              -o UserKnownHostsFile=/dev/null -o ConnectTimeout=8 \
              "${_u}@${_ip}" '
        n=0
        for f in /sys/bus/pci/devices/*/vendor; do
            [ "$(cat "$f" 2>/dev/null)" = "0x1002" ] || continue
            c="$(cat "$(dirname "$f")/class" 2>/dev/null)"
            case "$c" in 0x0300*|0x0380*) n=$((n+1)) ;; esac
        done
        if [ "$n" -eq 0 ] && [ -e /dev/kfd ]; then n=1; fi
        echo "$n"
    ' 2>/dev/null || true)"
    case "${_n}" in ''|*[!0-9]*) echo unknown ;; *) echo "${_n}" ;; esac
}

# 宿主 AMD 驱动可用判据: /dev/kfd 存在(amdgpu + KFD 已加载)。
node_host_amd_driver_works() {
    local _ip="$1" _u="${2:-$(ssh_user_for_ip "$1")}" _out
    _out="$(ssh -i "${SSH_KEY}" -o BatchMode=yes -o StrictHostKeyChecking=no \
              -o UserKnownHostsFile=/dev/null -o ConnectTimeout=8 \
              "${_u}@${_ip}" '[ -e /dev/kfd ] && echo yes || echo no' 2>/dev/null || echo unknown)"
    printf '%s\n' "${_out:-unknown}"
}
```

更新 `node_gpu_probe`：远程脚本追加 amd 计数（复用同一段逻辑），输出 `"${nv} ${mx} ${amd}"`；SSH 失败输出 `"0 unknown unknown"`。
更新 `node_gpu_is_pure_cpu() { [ "${1:-1}" = "0" ] && [ "${2:-unknown}" = "0" ] && [ "${3:-unknown}" = "0" ]; }`。

- [ ] **Step 4: 更新 NVIDIA/MetaX 模块的纯 CPU 判定**

`08_nvidia_gpu.sh`：`read -r _nv2 _mx _amd <<< ...`；新增 `HAS_AMD_GPU="0"; AMD_UNKNOWN="0"`；`_amd` 为数字且 >0 → `HAS_AMD_GPU=1`；为 `unknown` → `AMD_UNKNOWN=1`；收尾分支增加 AMD 情况，不再把 AMD 节点称为纯 CPU。
`06_metax_gpu.sh`：同样读取第三字段并调整收尾提示。

- [ ] **Step 5: 写 `test-helm-chart-ensure-sha256.sh`**

测试用 fake `helm`（拷贝 fixture tgz 到 `--destination` 目录，不输出 Digest）验证：
1. 边车 sha256 与拉取文件一致 → 本地 tgz 不被覆盖（用哨兵内容/ mtime 检查）。
2. 边车不同 → 本地 tgz 被覆盖，边车更新为拉取文件 sha256。
3. `mode=offline` → 不调用 helm（fake helm 写标记文件，断言不存在）。
4. `digest_mode=helm` 且 fake helm 输出 `Digest: sha256:...` → 行为与旧逻辑一致。

- [ ] **Step 6: 实现 `helm_chart_ensure` sha256 模式**

修改函数签名：
```bash
helm_chart_ensure() {
    local comp="$1" tgz="$2" version="$3" mode="$4" ref="$5" repo="${6:-}" digest_mode="${7:-helm}"
```
在线分支中：
```bash
case "${digest_mode}" in
    helm) rdig="$(printf '%s\n' "${out}" | sed -n 's/^Digest:[[:space:]]*//p' | head -1)" ;;
    sha256)
        if [ -n "${pulled}" ] && command -v sha256sum >/dev/null 2>&1; then
            rdig="sha256:$(sha256sum "${pulled}" | awk '{print $1}')"
        else
            rdig=""
        fi
        ;;
    *) err "helm_chart_ensure: digest_mode 仅支持 helm|sha256(当前=${digest_mode})"; return 1 ;;
esac
```
读取本地边车后归一化：
```bash
[ -f "${dgfile}" ] && ldig="$(cat "${dgfile}" 2>/dev/null || true)"
case "${ldig}" in
    ''|sha256:*) : ;;
    *) ldig="sha256:${ldig}" ;;
esac
```
其余比较/覆盖/告警逻辑不变。

- [ ] **Step 7: release 模式派生 AMD 离线目录**

在 `lib-common.sh` release 分支：
```bash
AMD_GPU_OPERATOR_OFFLINE_DIR="${OFFLINE_FILES_ROOT}/amd-gpu-operator"
```
并加入 export 列表。

- [ ] **Step 8: 运行测试**

Run:
```bash
bash deployments/scripts/tools/tests/test-gpu-vendor-probe.sh
bash deployments/scripts/tools/tests/test-helm-chart-ensure-sha256.sh
bash deployments/scripts/tools/tests/test-nvidia-host-driver.sh
bash deployments/scripts/tools/tests/test-metax-probe.sh
```
Expected: 全部通过。

- [ ] **Step 9: 提交**

```bash
git add deployments/scripts/lib-common.sh \
  deployments/scripts/modules/03_addon/08_nvidia_gpu.sh \
  deployments/scripts/modules/03_addon/06_metax_gpu.sh \
  deployments/scripts/tools/tests/test-gpu-vendor-probe.sh \
  deployments/scripts/tools/tests/test-helm-chart-ensure-sha256.sh
git commit -m "feat(gpu): detect AMD GPUs and support sha256 chart sidecars

Co-Authored-By: Claude Code <noreply@anthropic.com>"
```

---

### Task 6: 核心模块 `16_amd_gpu.sh`

**Files:**
- Create: `deployments/scripts/modules/03_addon/16_amd_gpu.sh`
- Create: `deployments/offline-files/amd-gpu-operator/README.md`
- Modify: `.gitignore`（放行 `offline-files/*/README.md`）

**Interfaces:**
- Consumes: `node_amd_gpu_pci_count`、`node_host_amd_driver_works`、`helm_chart_ensure`（sha256 模式）、`amd-chart-images.sh`、`push_image_skopeo`、`reg_has_tag`、`find_offline_tar`、`record_installed_component`、`delete_crd_with_finalizer_cleanup`。
- Produces: Helm release 默认 `amd-gpu-operator`（ns `kube-amd-gpu`）；环境变量/命名空间/CR 名供 verify 模块使用。

- [ ] **Step 1: 写模块头与卸载分支**

元数据：
```bash
# MODULE: amd_gpu
# DESC: 部署 AMD GPU Operator(ROCm 官方)—— 离线=镜像集推入集群内置 registry + vendored chart 安装;在线=按 chart 定义(或 Harbor 镜像前缀)直接拉取。默认宿主 inbox 驱动。
# PHASE: addon
# DEFAULT: 0
# REPEAT: 0
# TOGGLE: AMD_GPU_OPERATOR_ENABLED
# ALIAS: amd_gpu_operator
# UNINSTALL: 1
# REQUIRES: k8s_deploy k8s_registry
```
卸载分支（在 TOGGLE 之前）：
- `init_remote_kubectl || exit 1`
- 存在性检查：ns / deploy / CRD
- `helm uninstall "${RELEASE}" -n "${NS}" --wait --timeout 180s`（失败告警继续）
- 删除 DeviceConfig CR（`--wait=false` + 摘 finalizer）
- `delete_crd_with_finalizer_cleanup` 依次处理：`deviceconfigs.amd.com`、`remediationworkflowstatuses.amd.com`、`modules.kmm.sigs.x-k8s.io`、`nodemodulesconfigs.kmm.sigs.x-k8s.io`
- 仅当 `NFD_ENABLED != true` 时删除 NFD CRD：`nodefeaturegroups.nfd.k8s-sigs.io`、`nodefeaturerules.nfd.k8s-sigs.io`、`nodefeatures.nfd.k8s-sigs.io`
- patch ns finalizers + 强删 ns
- `ok` 提示 + 节点侧残留说明（amdgpu 模块、/etc/modprobe.d 黑名单、containerd 配置）

- [ ] **Step 2: 写 LIST_IMAGES 模式**

`AMD_LIST_IMAGES=true` 时（开关检查之前）：
- 校验 chart 存在
- 调 `amd-chart-images.sh` 打印镜像集（带 pinned `--set`）
- 打印验证样例 `docker.io/rocm/rocm-terminal:${AMD_GPU_ROCM_TERMINAL_TAG}`
- KMM 模式额外打印预编译驱动 tag 期望：`ubuntu-<os>-<kernel>-<driverVersion>`
- 退出 0，不部署。

- [ ] **Step 3: 写前置检查与模式派生**

- TOGGLE 检查。
- `init_remote_kubectl`、helm、`skopeo_require amd_gpu`。
- registry 可达性检查（直接复用 NVIDIA 的 VIP→NodePort 降级逻辑）。
- chart sync 模式：`auto` 探测 `https://rocm.github.io/gpu-operator/index.yaml`（curl 6s），可达 online 否则 offline。
- `_MIRROR`：在线用 `AMD_GPU_OPERATOR_ONLINE_IMAGE_BASE`；离线用 `${REG_BASE}/mirrors`。

- [ ] **Step 4: 卡探测与驱动裁决**

- 遍历 `NODES`：`node_amd_gpu_pci_count` + `node_host_amd_driver_works` + `uname -r` + `VERSION_ID`。
- 组装 `GPU_NODES`（hostname/ip/kernel/os）与 `GPU_HOST_DRIVER`。
- 裁决：
  - `auto`：有卡且全部宿主驱动可用 → inbox；有卡但任一缺失 → `err` 两条路（装宿主驱动 / `AMD_GPU_DRIVER_DEPLOY=kmm`）并 exit 1；无卡 → inbox。
  - `inbox`：有卡但缺驱动 → `warn`（显式覆盖），继续。
  - `kmm`：`AMD_GPU_DRIVER_IMAGE` 必填；检查 cert-manager CRD `certificates.cert-manager.io` 与 `issuers.cert-manager.io`；逐节点计算预编译 tag `ubuntu-<os>-<kernel>-<DRIVER_VERSION>`，用 `reg_has_tag`/skopeo 检查 `AMD_GPU_DRIVER_IMAGE` 下是否存在，缺失 fail-fast 并给出导入命令；缺 cert-manager 时提示 `CERT_MANAGER_ENABLED=true`。
  - 其他值 → err。

- [ ] **Step 5: chart 就绪**

```bash
helm_chart_ensure "${RELEASE}" "${CHART_TGZ}" "${CHART_VER}" "${_MODE}" \
    "${CHART_REF}" "${CHART_REPO}" sha256 || exit 1
```

- [ ] **Step 6: 构造镜像集**

- 固定 `--set` 版本参数（pinned tags + 组件开关）：
  - `controllerManager.manager.image.tag=${CHART_VER}`
  - `deviceConfig.spec.commonConfig.utilsContainer.image=docker.io/rocm/gpu-operator-utils:${CHART_VER}`
  - `deviceConfig.spec.devicePlugin.devicePluginImage=docker.io/rocm/k8s-device-plugin:${PLUGIN_VER}`
  - `deviceConfig.spec.devicePlugin.nodeLabellerImage=docker.io/rocm/k8s-device-plugin:labeller-${PLUGIN_VER}`
  - `deviceConfig.spec.metricsExporter.image=docker.io/rocm/device-metrics-exporter:${CHART_VER}`
  - `deviceConfig.spec.commonConfig.initContainerImage=docker.io/library/busybox:${BUSYBOX_TAG}`
  - `node-feature-discovery.image.tag=${NFD_TAG}`
  - `kmm.enabled=true|false` + `kmm.watch=true|false`
  - `node-feature-discovery.enabled=false` if `NFD_ENABLED=true`
  - `remediation.enabled=false`
  - `deviceConfig.spec.driver.enable=false|true`、`driver.version`、`driver.image`（kmm）
- 调提取器；追加 `VERIFY_SAMPLE=docker.io/rocm/rocm-terminal:${ROCM_TERM_TAG}`。
- 构建安装用镜像覆写 `--set`（同一 `_MIRROR` 前缀）：
  - controller repository/tag、utils、devicePlugin、nodeLabeller、metricsExporter、initContainerImage
  - NFD repository/tag（chart NFD 启用时）
  - KMM repository/tag + `RELATED_IMAGE_WORKER/SIGN`（kmm 时）
  - `controllerManager.manager.imagePullPolicy=IfNotPresent`

- [ ] **Step 7: 离线推送 / 在线跳过**

- 离线：逐镜像按 `tar → 本地 docker → 上游直拉（chart-online 时）` 推送；目标 `docker://${REG_DIRECT}/mirrors/<上游 ref>`；`reg_has_tag` 幂等；验证样例缺失仅 warn，其余缺失 exit 1。
- 在线：跳过推送，打印镜像前缀。

- [ ] **Step 8: CRD 预应用 + helm 安装**

- 解包 chart，`crds/*.yaml` 逐个 `kubectl apply --server-side --force-conflicts -f -`。
- `create ns` + `label pod-security.kubernetes.io/enforce=privileged`。
- `helm upgrade --install ... --wait --timeout 300s`，失败 warn 继续。

- [ ] **Step 9: 就绪等待 + CR 自检 + 汇总**

- operator Deployment rollout（release 名或 `-controller-manager`）。
- chart NFD 时等待 NFD DS Ready（≤180s）。
- DeviceConfig `default`：等待 `Ready=True` 或 `reason=NoMatchingNodes`（≤300s）；有卡节点等待 NFD 标签 `feature.node.kubernetes.io/amd-gpu=true`。
- 活体 CR 镜像前缀自检/纠偏（Python 遍历 spec，键 `repository` 或以 `Image` 结尾，值含已知上游前缀则改写为 `_MIRROR`）。
- 有卡节点等待 `amd.com/gpu` allocatable（≤300s，仅告警）。
- 汇总 namespace/模式/驱动/验证命令/卸载说明。
- `record_installed_component "amd_gpu"`。

- [ ] **Step 10: 写离线 README 并放行 gitignore**

`deployments/offline-files/amd-gpu-operator/README.md` 说明版本树提供 tar、镜像集来源、tar 命名规则、不入库。
`.gitignore` 追加：
```
!deployments/offline-files/*/README.md
```

- [ ] **Step 11: 语法与模块静态校验**

Run:
```bash
bash -n deployments/scripts/modules/03_addon/16_amd_gpu.sh
bash deployments/scripts/tools/check-modules.sh
```
Expected: 语法通过；check-modules 全 19 项通过（chart vendored 项会命中）。

- [ ] **Step 12: 提交**

```bash
git add deployments/scripts/modules/03_addon/16_amd_gpu.sh \
  deployments/offline-files/amd-gpu-operator/README.md .gitignore
git commit -m "feat(gpu): add AMD GPU Operator deployment module

Co-Authored-By: Claude Code <noreply@anthropic.com>"
```

---

### Task 7: 验证模块 `31_verify_amd_gpu.sh`

**Files:**
- Create: `deployments/scripts/modules/03_addon/31_verify_amd_gpu.sh`

**Interfaces:**
- Consumes: `node_amd_gpu_pci_count`、`node_host_amd_driver_works`、`REG_BASE`、`ONLINE_DEPLOY_AMD_GPU_OPERATOR`、`AMD_GPU_OPERATOR_ONLINE_IMAGE_BASE`、`AMD_GPU_ROCM_TERMINAL_TAG`。
- Produces: exit 0（组件级/端到端通过）或 exit 1（有卡但失败）。

- [ ] **Step 1: 写模块头与跳过逻辑**

```bash
# MODULE: verify_amd_gpu
# DESC: 端到端验证 AMD GPU Operator: 组件就绪 + DeviceConfig Ready + GPU 资源可调度 + 真卡 rocm-terminal 样例; 无卡走组件级边界。
# PHASE: addon
# DEFAULT: 0
# REPEAT: 1
# REQUIRES: amd_gpu k8s_registry
```
ns 不存在 → `say` 跳过 exit 0。

- [ ] **Step 2: 组件检查**

- 全部 Pod Running/Completed。
- DeviceConfig `default` 条件：
  - `Ready=True` → ok。
  - `Ready=False, reason=NoMatchingNodes` → 记录 expected-no-match。
  - `Error=True` → err + FAIL。
- 无卡时若 FAIL=1 → exit 1；否则组件级通过 + 醒目"未验真卡"边界提示 exit 0。

- [ ] **Step 3: 有卡端到端**

- 用 `node_amd_gpu_pci_count` 收集 `GPU_HOSTS`。
- 等待至少一个有卡节点出现 `feature.node.kubernetes.io/amd-gpu=true` 标签（≤180s）。
- 等待 `amd.com/gpu` allocatable（≤300s）；为空 → err FAIL。
- 检查验证样例在目标 registry 是否可用（离线 `reg_has_tag`；在线 skopeo inspect）；缺失 → warn 跳过样例（仍算通过 allocatable 检查）。
- 创建样例 Pod：
  - `rocm/rocm-terminal:<tag>`，`amd.com/gpu: 1`，`securityContext.runAsUser: 0`
  - command: `rocminfo | grep -m1 -E 'Name|gfx'; amd-smi list >/dev/null 2>&1 || true; echo 'ROCm available: True'; echo DONE`
  - 等待 Succeeded（≤15min）
  - 日志含 `ROCm available: True` 与 `DONE` → ok；否则 err + 日志尾部 + describe events。
- 清理 Pod（trap EXIT）。

- [ ] **Step 4: 语法与静态校验**

Run:
```bash
bash -n deployments/scripts/modules/03_addon/31_verify_amd_gpu.sh
bash deployments/scripts/tools/check-modules.sh
```
Expected: 通过；`--list-steps` 出现 `verify_amd_gpu`，`--steps verify` 自动包含。

- [ ] **Step 5: 提交**

```bash
git add deployments/scripts/modules/03_addon/31_verify_amd_gpu.sh
git commit -m "feat(gpu): add AMD GPU Operator verify module

Co-Authored-By: Claude Code <noreply@anthropic.com>"
```

---

### Task 8: 配置、install-online、文档

**Files:**
- Modify: `deployments/config/cluster.conf.example`
- Modify: `deployments/config/cluster.defaults.conf`
- Modify: `deployments/scripts/install-online.sh`
- Modify: `deployments/scripts/tools/tests/test-install-online.sh`（如断言 help）
- Create: `docs/amd-gpu-operator.md`
- Modify: `docs/base-baseline.md`
- Modify: `docs/cluster-architecture.md`

**Interfaces:**
- Produces: `--with-amd` 选项：物化 `amd-gpu-operator` 组并导出 `AMD_GPU_OPERATOR_ENABLED=true`。

- [ ] **Step 1: 在主配置模板加开关**

`cluster.conf.example` GPU 区加：
```bash
AMD_GPU_OPERATOR_ENABLED="${AMD_GPU_OPERATOR_ENABLED:-false}"  # AMD GPU Operator(默认关; --enable amd_gpu; 见 4.7c)
```

- [ ] **Step 2: 在 `cluster.defaults.conf` 加 §4.7c**

```bash
# ---------------- 4.7c AMD GPU Operator(详见 docs/amd-gpu-operator.md) ----------------
# 驱动策略: auto=所有有卡节点 /dev/kfd 可用→inbox(KMM 关闭); 缺宿主驱动→fail-fast
#           inbox=强制不装驱动; kmm=启用 KMM(需 CERT_MANAGER_ENABLED=true, 且使用预编译驱动镜像)
AMD_GPU_OPERATOR_NAMESPACE="${AMD_GPU_OPERATOR_NAMESPACE:-kube-amd-gpu}"
AMD_GPU_OPERATOR_RELEASE="${AMD_GPU_OPERATOR_RELEASE:-amd-gpu-operator}"
AMD_GPU_OPERATOR_CHART_SYNC="${AMD_GPU_OPERATOR_CHART_SYNC:-auto}"  # auto(探测 rocm.github.io)|online|offline
AMD_GPU_OPERATOR_ONLINE_IMAGE_BASE="${AMD_GPU_OPERATOR_ONLINE_IMAGE_BASE:-}"  # 仅在线: 留空=按 chart(docker.io); 只可达 Harbor 时填 "<Harbor>/mirrors"
ONLINE_DEPLOY_AMD_GPU_OPERATOR="${ONLINE_DEPLOY_AMD_GPU_OPERATOR:-false}"  # false=离线(tar→内置 registry) | true=在线
AMD_GPU_DRIVER_DEPLOY="${AMD_GPU_DRIVER_DEPLOY:-auto}"  # auto|inbox|kmm
AMD_GPU_DRIVER_IMAGE="${AMD_GPU_DRIVER_IMAGE:-}"        # kmm 必填: 预编译/构建驱动镜像仓库(不含 tag)
```

- [ ] **Step 3: `install-online.sh` 加 `--with-amd`**

- 变量 `WITH_AMD=0`。
- 参数解析：`--with-amd) WITH_AMD=1; INCLUDE_GROUPS+=("amd-gpu-operator"); shift ;;`
- usage 增加说明。
- 末尾：`[ "${WITH_AMD}" = "1" ] && export AMD_GPU_OPERATOR_ENABLED=true`
- 如果 `--with-amd` 时希望在线直拉 Harbor，可让用户自行设 `ONLINE_DEPLOY_AMD_GPU_OPERATOR=true`，不加默认。

- [ ] **Step 4: 更新 `test-install-online.sh`**

若测试断言 usage 文本或 group 列表，加入 `--with-amd` 与 `amd-gpu-operator`；运行测试确认通过。

- [ ] **Step 5: 写 `docs/amd-gpu-operator.md`**

结构参照 `docs/nvidia-gpu-operator.md`：
1. 它是什么/组件表
2. 前置条件（K8s 1.29+、Harbor/内网 registry、Ubuntu/amd64）
3. 离线安装步骤（mirror → Harbor → 版本树 tar → `--enable amd_gpu` → verify）
4. 在线安装（`ONLINE_DEPLOY_AMD_GPU_OPERATOR=true` + Harbor 前缀）
5. 驱动策略（auto/inbox/kmm；KMM 需 cert-manager；预编译驱动 tag 格式）
6. cluster.conf 变量表
7. 验证与边界（无卡组件级；有卡样例）
8. 卸载与残留（amdgpu 模块、modprobe 黑名单、containerd）
9. 故障排查表
10. 升级流程（chart/digest/镜像/`--fresh`/verify）

- [ ] **Step 6: 更新 `docs/base-baseline.md` 与 `docs/cluster-architecture.md`**

- base-baseline：说明 `amd-gpu-operator` 组、`--with-amd`、rocm-terminal 验证样例。
- cluster-architecture：GPU 组件表加 AMD 行，指向 `docs/amd-gpu-operator.md`。

- [ ] **Step 7: 全量静态校验**

Run:
```bash
bash deployments/scripts/tools/check-modules.sh
python3 deployments/scripts/tools/validate-base-baseline.py
bash deployments/scripts/tools/tests/test-install-online.sh
bash deployments/scripts/tools/tests/test-gpu-vendor-probe.sh
```
Expected: 全部通过。

- [ ] **Step 8: 提交**

```bash
git add deployments/config/cluster.conf.example deployments/config/cluster.defaults.conf \
  deployments/scripts/install-online.sh deployments/scripts/tools/tests/test-install-online.sh \
  docs/amd-gpu-operator.md docs/base-baseline.md docs/cluster-architecture.md
git commit -m "feat(gpu): document and wire AMD GPU Operator install options

Co-Authored-By: Claude Code <noreply@anthropic.com>"
```

---

### Task 9: release 仓库组/包映射

**Files:**
- Modify: `~/cubestack-release/config/groups.yaml`
- Modify: `~/cubestack-release/config/packages.yaml`

- [ ] **Step 1: groups.yaml public 列表加 `amd-gpu-operator`**

- [ ] **Step 2: packages.yaml `base-runtime.include` 加**

```yaml
      - source: base_image
        group: amd-gpu-operator
```

- [ ] **Step 3: 校验 YAML**

Run:
```bash
cd ~/cubestack-release
python3 -c 'import yaml; yaml.safe_load(open("config/groups.yaml")); yaml.safe_load(open("config/packages.yaml")); print("ok")'
```
Expected: ok。

- [ ] **Step 4: 提交到 release 仓库分支**

```bash
git checkout -b feat/amd-gpu-operator
git add config/groups.yaml config/packages.yaml
git commit -m "feat(gpu): include AMD GPU Operator images in base-runtime

Co-Authored-By: Claude Code <noreply@anthropic.com>"
```

---

### Task 10: Harbor 同步与容器 b 实机验证

**Files:** 无代码改动；产出验证记录。

- [ ] **Step 1: 读取 Harbor 凭据（不打印）**

从 `/data/cluster-b/cluster.conf` 解析 `HARBOR_MIRROR_USER/PASSWORD` 到当前 shell 变量。

- [ ] **Step 2: 本地经代理同步 11 个镜像到 Harbor**

对每个 `docker.m.daocloud.io/<ref>` 或 `k8s.m.daocloud.io/<nfd>`：
```bash
skopeo copy --all --dest-tls-verify=true \
  --src-tls-verify=true \
  --dest-creds "${HARBOR_MIRROR_USER}:${HARBOR_MIRROR_PASSWORD}" \
  "docker://<proxy-ref>" \
  "docker://harbor.isuanova.com/mirrors/<upstream-ref>"
```
Expected: 每个 copy 成功。

- [ ] **Step 3: 逐 tag 比对 digest**

用 Harbor API（匿名可读）或 `skopeo inspect` 读取目标 digest，与 Task 1 清单中的 digest 逐项比较；不一致立即停止，改用 mirror CI 同步。
Expected: 全部一致（`rocm-terminal`/rocm 镜像为单 manifest digest；NFD 为 index digest）。

- [ ] **Step 4: 物化离线 tar**

用本地 index（Task 1 生成的 `~/container-image-mirror/index.json`）：
```bash
bash deployments/scripts/tools/online/materialize-base-images.sh \
  --index ~/container-image-mirror/index.json \
  --offline-root /data/offline-files \
  --force
```
Expected: `offline-files/amd-gpu-operator/*.tar` 12 个；`skopeo inspect docker-archive:<tar>` 可读。

- [ ] **Step 5: 同步代码到容器 b**

```bash
sudo docker cp deployments/scripts/modules/. cubestack-install-b:/opt/cubestack-installer/deployments/scripts/modules/
sudo docker cp deployments/scripts/lib-common.sh cubestack-install-b:/opt/cubestack-installer/deployments/scripts/lib-common.sh
sudo docker cp deployments/scripts/lib-module.sh cubestack-install-b:/opt/cubestack-installer/deployments/scripts/lib-module.sh
sudo docker cp deployments/scripts/deploy-cluster.sh cubestack-install-b:/opt/cubestack-installer/deployments/scripts/deploy-cluster.sh
sudo docker cp deployments/scripts/tools/. cubestack-install-b:/opt/cubestack-installer/deployments/scripts/tools/
sudo docker cp deployments/cubestack-addon/amd-gpu-operator cubestack-install-b:/opt/cubestack-installer/deployments/cubestack-addon/
sudo docker exec cubestack-install-b bash -lc 'bash /opt/cubestack-installer/deployments/scripts/tools/check-modules.sh --quiet'
```
Expected: check-modules 通过。

- [ ] **Step 6: 离线部署**

```bash
sudo docker exec cubestack-install-b bash -lc \
  'cd /opt/cubestack-installer && sudo ./deployments/scripts/deploy-cluster.sh --enable amd_gpu --yes'
```
Expected:
- 镜像推送成功（new/skip 计数）
- helm 安装成功
- operator/NFD/metrics exporter/labeller Pod Running
- DeviceConfig `NoMatchingNodes`（无卡）
- RC=0

- [ ] **Step 7: 离线验证**

```bash
sudo docker exec cubestack-install-b bash -lc \
  'cd /opt/cubestack-installer && sudo ./deployments/scripts/deploy-cluster.sh --steps verify_amd_gpu'
```
Expected: exit 0；输出"组件级通过 + 未验真卡"边界提示。

- [ ] **Step 8: 在线模式复验**

在容器内集群配置临时设：
```
ONLINE_DEPLOY_AMD_GPU_OPERATOR=true
AMD_GPU_OPERATOR_ONLINE_IMAGE_BASE=harbor.isuanova.com/mirrors
```
清状态后重跑 `--steps amd_gpu`（必要时先卸载/`--fresh`），确认 Pod 镜像来自 Harbor，再跑 verify。
Expected: RC=0，verify 组件级通过。

- [ ] **Step 9: 卸载回归**

```bash
sudo docker exec cubestack-install-b bash -lc \
  'cd /opt/cubestack-installer && sudo ./deployments/scripts/deploy-cluster.sh --steps amd_gpu --uninstall'  # 或 cluster-teardown 精确路径
```
Expected: 命名空间/CRD 清理干净，无 finalizer 卡死。

- [ ] **Step 10: 记录结果并提交验证文档**

把离线/在线/卸载结果写入 `docs/amd-gpu-operator.md` 的"实测"小节（无卡边界如实标注）。

---

### Task 11: 最终检查与提交

- [ ] **Step 1: 运行完整静态检查**

```bash
bash deployments/scripts/tools/check-modules.sh
python3 deployments/scripts/tools/validate-base-baseline.py
make check-versions
bash deployments/scripts/tools/tests/test-amd-chart-images.sh
bash deployments/scripts/tools/tests/test-gpu-vendor-probe.sh
bash deployments/scripts/tools/tests/test-helm-chart-ensure-sha256.sh
bash deployments/scripts/tools/tests/test-install-online.sh
```
Expected: 全绿。

- [ ] **Step 2: 检查模块调度**

```bash
sudo ./deployments/scripts/deploy-cluster.sh --list-steps | grep -E 'amd_gpu|verify_amd_gpu'
```
Expected: 两个模块出现；`--steps amd_gpu` 闭包只含 `k8s_deploy`/`k8s_registry` 与基座，不带出 metax/nvidia。

- [ ] **Step 3: 检查 git 状态**

```bash
git status --short
git diff --stat
```
Expected: 无意外文件；`cluster.conf` / tar / 容器配置未入库。

- [ ] **Step 4: 最终提交（如还有未提交项）并汇总**

```bash
git add -A
git commit -m "feat(gpu): complete AMD GPU Operator online/offline support

Co-Authored-By: Claude Code <noreply@anthropic.com>"
```

---

## Self-Review

- 规格覆盖：chart/镜像/驱动/在线离线/验证/文档/发布映射均有任务；KMM opt-in 有明确前置与预编译 tag 检查。
- 无占位符：所有新增文件路径、变量名、镜像 tag/digest、命令均已给出。
- 类型一致性：`node_amd_gpu_pci_count`/`node_host_amd_driver_works`/`helm_chart_ensure` 第 7 参在后续任务中按同名同义使用；模块变量名与 verify 模块共享 `AMD_GPU_*` 命名。
- 边界：无 AMD 硬件、docker.io 不可达、NFD 新 tag、chart HTTP digest 均在设计/计划中如实标注。
