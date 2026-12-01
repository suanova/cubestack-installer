# versions/base.yaml 维护说明

`versions/base.yaml` 是公共 base 的唯一源清单：它描述“要哪些版本、从哪个
mirror/catalog 取、放到安装树的哪里”，不定义产品版本，也不定义发布包。

## 文件结构

```text
schema        # 固定为 1
kubespray     # kubespray 源码来源
mirror        # 第三方镜像 catalog 的 pin
env           # 版本变量，供模板展开和 installer 运行时使用
materials     # 厂商物料（MetaX），开源只给门户地址
os            # OS 前置体检清单，只体检不打包
images        # 镜像清单
files         # k8s 二进制等文件
```

## key 与 group

每个 image/material/file 都有稳定的 `key`：

```text
<group>:<source>
```

例如：

```yaml
- key: netshoot:netshoot-rdma
  source_ref: harbor.isuanova.com/suanova/netshoot-rdma
  version: sha-<commit>
  digest: sha256:...
```

- `group` 是 key 冒号前的部分，表示逻辑分组/消费组；
- `source` 是冒号后的部分，通常是 image repository 或文件 key；
- tag 不放在 key 里，放在 `version`；digest 单独放；
- 升级 tag/digest 时 key 不变。

公共 group 白名单在 `versions/groups.yaml` 定义：

| group | 含义 | 类型 |
|---|---|---|
| `k8s-base` | Kubernetes 基础镜像 | image |
| `ceph` | Ceph/Rook/CSI | image |
| `multus` | Multus CNI | image |
| `rdma` | RDMA plugin | image |
| `nginx` | API LB nginx | image |
| `netshoot` | netshoot-rdma | image |
| `nvidia-gpu-operator` | NVIDIA GPU Operator | image |
| `amd-gpu-operator` | AMD GPU Operator 镜像 | image |
| `metax-gpu-operator` | MetaX GPU Operator 镜像 | image |
| `t-head-ppu` | T-Head PPU device-plugin/exporter 镜像 | image |
| `k8s` | kubespray 树/k8s 二进制 | file |
| `metax` | MetaX 厂商物料 | material |

新增 group 必须同时改 `versions/groups.yaml` 和本 README；release 侧还要在
`config/groups.yaml`（私有/overlay）或 `config/packages.yaml`（包映射）里归类。

## images

第三方镜像用 `catalog_id`：

```yaml
- key: k8s-base:registry.k8s.io/pause
  catalog_id: kubernetes/pause
  version: ${PAUSE_VERSION}
  dest: offline-files/kubespray/${KUBESPRAY_VERSION}/images
  tar: registry.k8s.io_pause_${PAUSE_VERSION}.tar
```

- digest 不写在这里，由 `mirror.commit + index.json + catalog_id + version` 解析；
- `tar` 是安装树里的文件名（2.1 目标态逐步改为中性/digest 名）。

自研镜像用 `source_ref + digest`：

```yaml
- key: netshoot:netshoot-rdma
  source_ref: harbor.isuanova.com/suanova/netshoot-rdma
  version: sha-<commit>
  digest: sha256:...
  dest: offline-files/netshoot
  optional: true
  tar: netshoot-rdma.tar
```

`catalog_id` 和 `source_ref` 必须二选一；`source_ref` 必须带 sha256 digest。

MetaX GPU operator 镜像使用 `catalog_id: metax/metax-<name>`；mirror 的
`images/metax.yaml` 已钉 amd64 digest，`catalog_id + version` 从 `index.json`
解析。升级 `METAX_VERSION` 时同步更新 mirror 的 manifest/index；pin 由
`mirror-updated` 推进。MACA 镜像(`metax-maca`)也使用 `catalog_id`，tag 由
`METAX_MACA_TAG` 选择（每个 tag 的 digest 由 mirror index 固定）。

T-Head PPU 镜像使用 `catalog_id: thead/<name>`(`images/thead.yaml` 钉 amd64
digest, metax 同模式)。device plugin 与 exporter 均使用官方 ACK 镜像; exporter
DaemonSet 启动时复制 vendor 3.0.41 库并把 SONAME 等长改成 .4(给 dcgm-exporter
的 `ldconfig -p` 检查提供 cache 锚点),实际加载的仍是 3.0.41(HGGC 适配层只兼容
3.x),不维护自建镜像/overlay。`dest` 均为
`offline-files/t-head-ppu`, `tar` 名 = 源 ref(/,: → _), 供 `find_offline_tar`
匹配。**非 optional**: `T_HEAD_PPU_ENABLED`/`T_HEAD_PPU_EXPORTER_ENABLED`
默认 true, 物化随 base 走(与 nvidia 同口径, 无需 --include-group)。

## 升级版本

1. 改 `env` 里的版本变量；
2. 确认 mirror 的 `catalog_id` 有该 tag，且已同步并补齐 digest；
3. 运行校验：

```bash
python3 deployments/scripts/tools/validate-base-baseline.py
python3 deployments/scripts/tools/online/lib-base-catalog.py --index <index.json>
```

4. 提交 PR，人工 review。

`mirror-updated` 会在被 `base.yaml` 引用的 catalog id 新增可用 tag（有
sha256 digest 且支持 linux/amd64）时自动 bump `mirror.commit`；它不会修改
`env`，版本选择仍由人决定。新 tag 需要先等 mirror 同步并补齐 digest；如果
pin PR 还没合并，先等它合并再提交只改 `env` 的 PR，避免 pinned index 里
还没有该 tag 导致校验失败。

## optional

`optional: true` 表示默认不物化，例如 netshoot 和 MetaX GPU operator 镜像。
商业 release 可以按 package/profile 选择是否带上；开源在线安装只有显式开关才物化。

MetaX 的核心组件镜像(以及可选 driver-image / mx-exporter)属于 `metax-gpu-operator` 组：
`install-online.sh --with-metax` 会通过 `--include-group metax-gpu-operator` 物化它们；
`--include-optional` 包含所有 optional 镜像。MACA 镜像(`metax-maca`, 默认部署)也在该组。
对照: `t-head-ppu` 组非 optional —— 开关默认开, 基础物化即包含; 商业 release
不需要 --include-group。

## materials 与 os

- `materials` 是 MetaX 等厂商物料；开源在线只给 vendor portal，商业 overlay
  用同一个 key 提供可下载 source；
- `os` 只做安装前体检，不下载、不安装、不打包。

## 2.1 目标规则

- 不使用 `latest` / channel；
- 自研镜像 tar 名去 tag，用 digest/中性名；
- netshoot 改为 `sha-<commit>` + 中性 `netshoot-rdma.tar`；

## 常见错误

- key 不是 `<group>:<source>`；
- group 不在 `versions/groups.yaml`；
- `catalog_id` 和 `source_ref` 同时写或都不写；
- `source_ref` 没有 digest；
- tar 名带产品版本或组件 tag；
- 在 `base.yaml` 里写产品版本/发布 tag；
- 私有镜像或 release 专属 tag override 写进公共 base。
