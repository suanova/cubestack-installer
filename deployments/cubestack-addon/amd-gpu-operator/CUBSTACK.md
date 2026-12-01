# AMD GPU Operator chart(离线副本)

- **文件**: `gpu-operator-charts-v1.5.1.tgz` + `.digest` 边车
- **上游**: `https://rocm.github.io/gpu-operator`(Helm 仓库名 `rocm`,chart `gpu-operator-charts`)
- **用途**: `16_amd_gpu.sh` 部署**恒用**本副本;在线模式仅用它比对刷新
  (见 `helm_chart_ensure` 的 `sha256` 模式)。
- **边车口径**: 普通 HTTP Helm 仓库的 `helm pull` **不输出** OCI `Digest:` 行,
  因此边车记录 tgz 文件的 sha256(`sha256:<hex>`),不是 OCI manifest digest。
- **镜像集**: 由 `deployments/scripts/tools/images/amd-chart-images.sh` 从渲染产物提取
  (唯一来源); 离线 tar 由版本树的 `offline-files/amd-gpu-operator/` 提供。

## 升级到新版本(示例: v1.5.2)

```bash
cd deployments/cubestack-addon/amd-gpu-operator
# ① 拉新版本(联网机)
helm pull rocm/gpu-operator-charts --version v1.5.2 -d /tmp
# ② 复制并更新 sha256 边车(普通 Helm 仓库不能自己编 OCI digest)
cp /tmp/gpu-operator-charts-v1.5.2.tgz .
printf 'sha256:%s' "$(sha256sum gpu-operator-charts-v1.5.2.tgz | awk '{print $1}')" \
    > gpu-operator-charts-v1.5.2.tgz.digest
# ③ 更新 versions/base.yaml 的 AMD_GPU_OPERATOR_VERSION; 在 container-image-mirror
#    更新对应镜像 tag/digest; ④ 提交 tgz + .digest 边车(不提交 = 下次部署又回到旧版)。
```

## 已知形态(供提取器维护参考)

- operator / NFD / KMM 的 PodSpec 镜像是**完整 ref**;
- DeviceConfig CR 里的 `devicePluginImage`、`nodeLabellerImage`、
  `initContainerImage`、`utilsContainer.image`、`metricsExporter.image` 等是
  **独立字段**,不是 `image:` 标准键;
- KMM 的 worker/sign/build 镜像以 `RELATED_IMAGE_*` 环境变量出现;
- `testRunner`/`configManager`/`draDriver` 镜像即使组件关闭也存在于 CR 默认值中,
  提取器按支持边界过滤(见 `tools/images/amd-chart-images.sh` 头部注释);
- chart v1.5.1 依赖 NFD subchart v0.18.3 与 KMM subchart v1.0.0;
  `kmm.enabled=false + kmm.watch=false` 是上游支持的纯 inbox 驱动模式。
