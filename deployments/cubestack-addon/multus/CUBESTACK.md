# Multus CNI — CubeStack 离线 vendoring 适配说明

本目录存放 **Multus CNI(thick 插件)离线安装 manifest**, 供 `modules/03_addon/09_multus.sh` 离线部署(容器多网卡)使用。
离线镜像在 `deployments/offline-files/multus/multus-cni.tar`(gitignore, 不随仓库)。

## 目录内容

```
deployments/cubestack-addon/multus/
├── CUBESTACK.md                      # 本文件(项目适配说明)
└── multus-daemonset-thick.yml        # 官方 thick quickstart(单文件 bundle)
                                      #   · NAD CRD(network-attachment-definitions.k8s.cni.cncf.io)
                                      #   · ClusterRole/Binding + ServiceAccount(multus, kube-system)
                                      #   · ConfigMap multus-daemon-config
                                      #   · DaemonSet kube-multus-ds(main: multus-daemon +
                                      #       init: install-multus 装 /opt/cni/bin)
```

镜像 ref: `ghcr.io/k8snetworkplumbingwg/multus-cni:v4.2.2-thick`(DaemonSet 主容器 + initContainer 同镜像;
amd64)。tag = `cluster.conf` 的 `MULTUS_IMAGE_TAG`(默认 `v4.2.2-thick`), 三者须一致。

## 与上游的偏离(改动前先看这里)

| 项 | 上游 quickstart | 本项目 | 原因 |
|---|---|---|---|
| 主容器 `resources` | `requests=limits= cpu 100m / memory 50Mi` | `requests: cpu 100m / memory 128Mi`<br>`limits: cpu 500m / memory 512Mi` | **2026-09-24 实机 OOMKilled → CrashLoopBackOff**(6 次重启/28min, 该节点 CNI 长时间不可用)。实测**空闲仅 8Mi**, 但整轮部署一次拉起大量 pod 时会出现内存尖峰 → 直接撞 50Mi 硬上限; 另外 100m 的 CPU 上限在 CNI ADD 突发时会被限流、拖慢 pod 创建。⚠ **重新从上游 vendoring 本文件时, 必须把这两处改回来** |
| 镜像 tag | 官方 thick quickstart 默认 `snapshot-thick` | `v4.2.2-thick` | `snapshot-thick` 是**浮动 tag**(内容随上游快照变化), 与仓库"防漂移"原则冲突 —— CI 同步/离线备料/集群实际拉取三处的 digest 会随时间漂开。上游 release workflow 在发行时推 `:<版本>-thick`(已核), 故钉到 `v4.2.2-thick`: 版本号与 kubespray v2.32 的 `multus_version: 4.2.2` **同源**, 只差变体(thick) |
| 为何不用 kubespray 的 multus role(`kube_network_plugin_multus`) | 该 role 装 `v4.2.2`(**thin** 模式, 不带 `-thick`)、只下发 CRD/SA/RBAC/DaemonSet(**不建任何 NAD 实例**)、`kube:` 模块直接 apply(**不等 CRD Established**), 主容器 `requests=limits= cpu 100m / memory 90Mi` **硬顶**(v2.32 树实测仍是) | 自持 thick DaemonSet(`multus-daemonset-thick.yml`): thick 自带 multus-daemon/install_multus; 模块建示例 macvlan NAD; apply 后 `wait_crd_established` 等 CRD(2026-09-15 线上 CRD 竞态事故的修复); 资源 128Mi/512Mi 留余量 |

> ⚠ multus 在本仓库是**每节点 CNI 主路径**: 它一 OOM, 该节点上**所有新建 pod 都拿不到网络**(直到 pod 被拉起来又 OOM), 比"放宽资源"的代价大得多 —— 所以这里宁可给足余量。
>
> 排查建议: 若放宽到 512Mi 后仍 OOM, 先检查内存峰值是否仍触及限制; 若未触及, 再检查 NAD 配置及进程是否反复重建或泄漏:
> `kubectl -n kube-system top pod -l app=multus --containers`(看增长曲线)+
> `kubectl -n kube-system logs ds/kube-multus-ds`。

## 离线镜像

```bash
# 联网机(docker 或 skopeo):
docker pull ghcr.io/k8snetworkplumbingwg/multus-cni:v4.2.2-thick
docker save ghcr.io/k8snetworkplumbingwg/multus-cni:v4.2.2-thick -o multus-cni.tar
# 放到部署机: deployments/offline-files/multus/multus-cni.tar
```

16_multus 模块把 tar 推送进集群内置 registry(目标 `<reg>/k8snetworkplumbingwg/multus-cni:<MULTUS_IMAGE_TAG>`),
再 sed 重写 manifest 镜像名后 `kubectl apply`。tar 缺失时模块报错并给出指引(不静默跳过)。

## 项目集成

- 部署入口: `modules/03_addon/09_multus.sh`(`MULTUS_ENABLED=true`, 或 `--steps multus`)
- 端到端验证: `--steps verify_multus`(见 `modules/03_addon/29_verify_multus.sh`)
- 使用文档: 官方 Quickstart(本仓库 kubespray 自带 `deployments/kubespray/kubespray/docs/CNI/multus.md`)

## 示例网络(模块自动创建)

Multus 只提供"多网卡 attach 能力"; 附加网卡需 CNI plugin(macvlan/bridge 等) + 一个
NetworkAttachmentDefinition。**`macvlan/vlan/bridge` 等参考插件由 kubelet 预装在各节点
`/opt/cni/bin`**, 本模块**不另推插件镜像**(方案 A: 零额外镜像, 直接复用节点内置插件)。
16_multus 按 cluster.conf 的 `MULTUS_*` 自动创建一个 host-local macvlan 示例 NAD
(默认 `kube-system/multus-nad`, master=探测统一网卡或省略(每节点自选), `192.168.99.0/24`), 给 pod 挂网卡:

```bash
kubectl get -n kube-system network-attachment-definitions.k8s.cni.cncf.io multus-nad

# pod 注解选用(默认建在 kube-system, default 下 pod 需带命名空间前缀):
kubectl run samplepod --image=busybox --restart=Never \
  --annotations=k8s.v1.cni.cncf.io/networks=kube-system/multus-nad \
  --command -- sh -c 'trap : TERM INT; sleep infinity & wait'
kubectl exec samplepod -- ip a        # 应多出 net1 接口
```

> ⚠ `MULTUS_MASTER_IFACE`(默认 auto): 显式名字(如 eth0)会逐节点校验存在性后写进 NAD;
> auto 探测各节点**一致**→写进 NAD master, 探测**不一致**(异构网卡名集群, 如 master=eth0 /
> worker=enp1s0)→降级为 **master 省略**的 NAD(macvlan 插件在 pod 创建时按各节点自己的
> 默认路由网卡建 master, 单 NAD 仍全节点可用); strict-auto=不一致即中止(旧行为)。
> subnet 范围须不与集群网段冲突。macvlan 直连宿主机网卡, 默认与宿主同网段时才可达网关
> (否则按需调整 IPAM)。

## 卸载

```bash
kubectl -n kube-system delete ds kube-multus-ds
kubectl delete crd network-attachment-definitions.k8s.cni.cncf.io
```

## 与 kubespray 自带 Multus 的关系

kubespray 自带 multus 集成(`kube_network_plugin_multus`, 默认 `false`)。本项目用独立 DaemonSet
(thick 插件, 自带 multus-daemon/install_multus), 不依赖 kubespray 集成; 两开关互不影响。
