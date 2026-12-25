# offline-files/sriov

SR-IOV Network Operator v1.7.0 镜像 tar 目录。文件由版本树/离线同步机按
`versions/base.yaml` 的 `sriov` 组物化后放入（tar 不入 git）。模块
`32_sriov_passthrough.sh` 从这里逐个 `skopeo copy` 到集群内置 registry 的
`sriov/` 命名空间；缺失任何所需 tar 会 fail-fast 并点名文件。

镜像清单（tar 名见 `versions/base.yaml`）：

| 组件 | tag |
| --- | --- |
| sriov-network-operator | v1.7.0 |
| sriov-network-operator-config-daemon | v1.7.0 |
| sriov-network-operator-webhook | v1.7.0 |
| sriov-cni | v2.10.0 |
| ib-sriov-cni | v1.3.0 |
| ovs-cni-plugin | v0.40.0 |
| rdma-cni | v1.6.0 |
| sriov-network-device-plugin | v3.11.0 |
| network-resources-injector | v1.10.0 |
| sriov-network-metrics-exporter | v1.2.0 |
| kube-rbac-proxy | v0.23.0 |
