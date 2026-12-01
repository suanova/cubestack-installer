# offline-files/amd-gpu-operator/

AMD GPU Operator 离线镜像 tar 的挂载点(版本树提供, **tar 不入库**)。

- 来源: 版本树 `<root>/<version>/offline-files/amd-gpu-operator/*.tar`,
  由 `versions/base.yaml` 的 `amd-gpu-operator` 组经
  `container-image-mirror`(Harbor `mirrors/docker.io/rocm/**`)物化。
- 命名: `<上游域>_<路径>_<tag>.tar`,例如
  `docker.io_rocm_gpu-operator_v1.5.1.tar`、
  `docker.io_rocm_k8s-device-plugin_labeller-1.31.0.12.tar`。
- 消费: `deployments/scripts/modules/03_addon/16_amd_gpu.sh` 用
  `find_offline_tar` 按内容匹配并推入集群内置 registry 的 `mirrors/**`。
- 验证样例 `docker.io_rocm_rocm-terminal_6.4.tar` 缺失只告警,
  `verify_amd_gpu` 会跳过端到端样例; 组件镜像缺失则安装硬失败。
- KMM(opt-in)的预编译驱动镜像**不在本目录**: 由用户按
  `docs/amd-gpu-operator.md` 构建/导入到 `AMD_GPU_DRIVER_IMAGE`。
