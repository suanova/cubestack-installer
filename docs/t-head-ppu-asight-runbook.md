# T-Head PPU：Asight Compute 与 DCGM Exporter 共存运维手册

> **适用**：需要在 exporter 持续输出监控指标的同时，偶尔运行 Asight Compute(`acu`)
> 的 T-Head 真武 PPU 集群。
> **前提**：KMD ≥ 1.4.0；exporter 正常输出 `DCGM_FI_PROF_*` 指标。
> **不适用**：不需要 PROF 指标的环境；或 KMD < 1.4.0(不支持 `ppu-smi gpm` 开关)。

## 1. 背景

PPU 的硬件 performance counter 是**独占资源**。DCGM Exporter 订阅
`DCGM_FI_PROF_*`(profiling/DCP，Field ID > 1000)后会长期占用它；此时 Asight
Compute 采集会失败：

```text
[Asight]: Abort current profiling: Device is not ready for profiling.
```

在 8×ZW-M890P 环境实测：

| exporter 状态 | GPM stream | `acu` 结果 |
|---|---|---|
| 开 `DCGM_FI_PROF_*` | 全部 Enabled | 失败：`Device is not ready for profiling` |
| 关 PROF 指标(DEV 指标保留) | sample 自动 Disabled | 成功(13 个 pass，报告完整) |
| 开 PROF 指标 | 目标卡 `ppu-smi gpm -s DISABLED` | 成功；该卡 PROF 指标消失 |

因此采用**按需暂停**：平时保持 exporter 的 PROF 指标；运行 Asight 前对目标卡
暂停 GPM，采集完立即恢复。暂停期间目标卡的 PROF 指标(含 HBM 带宽
`DCGM_FI_PROF_DRAM_ACTIVE`)缺失，`DCGM_FI_DEV_*`(显存/温度/功耗/利用率等)
不受影响，推理监控不断档。

暂停期间缺失的主要 PROF 指标：`DRAM_ACTIVE`(HBM 带宽)、`SM_ACTIVE` /
`SM_OCCUPANCY`、`PIPE_TENSOR_ACTIVE` / `PIPE_FP16/FP32/FP64_ACTIVE`、
`GR_ENGINE_ACTIVE`、`PCIE_TX/RX_BYTES`、`NVLINK_TX/RX_BYTES`。

## 2. 操作前检查

### 2.1 确认 KMD ≥ 1.4.0

以 `ppu-smi gpm -g` / `-s` 能正常执行作为开关可用判据。KMD < 1.4.0 不支持该
子命令，本手册不适用。

### 2.2 确认 exporter 的 PROF 指标已输出

在 PPU 节点上(exporter 使用 hostNetwork，端口 9400)：

```bash
curl -s http://<PPU节点IP>:9400/metrics | grep -c '^DCGM_FI_PROF'
```

- 基线 = **每卡 8 条 × 卡数**(8 卡环境为 64 条)。
- 若结果为 0：exporter 未输出 PROF 指标(检查 Pod 日志/启动参数/CSV)。本手册要求
  PROF 已开启；本版本不提供默认关闭 PROF 的开关，PROF 与 Asight 的冲突用本手册的
  按需暂停方式解决。

### 2.3 查看 GPM 当前状态

```bash
ppu-smi gpm -g                  # 全部 Enabled = 未暂停
ppu-smi gpm --get-sample-state  # 查看是否被占用
```

`ppu-smi` 的位置：

- 宿主机：`command -v ppu-smi`，或 `/usr/local/PPU_SDK/bin/ppu-smi`；
- exporter 容器内(已挂载 `/opt/PPU_SDK` 与 `/dev`)：

```bash
# 多节点集群必须按目标节点选择 Pod，不能直接取 items[0]
NODE=<PPU节点名>
POD=$(kubectl -n thead-ppu get pods -l app.kubernetes.io/name=ppu-exporter \
  --field-selector spec.nodeName="${NODE}" -o jsonpath='{.items[0].metadata.name}')
kubectl -n thead-ppu exec "${POD}" -c ppu-exporter -- \
  bash -c '. /opt/PPU_SDK/envsetup.sh >/dev/null; ppu-smi gpm -g'
```

> 宿主机执行前同样加载 SDK 环境：
> `source /opt/PPU_SDK/envsetup.sh 2>/dev/null || source /usr/local/PPU_SDK/envsetup.sh`

## 3. 暂停目标卡(运行 Asight 前)

优先只暂停目标卡，指标缺失范围最小；`-i` 支持 index / PCI / UUID：

```bash
ppu-smi gpm -s DISABLED -i <index|pci|uuid>
```

整机运行 Asight 时省略 `-i`：

```bash
ppu-smi gpm -s DISABLED
```

确认状态：

```bash
ppu-smi gpm -g
# 期望：目标卡 Disabled，其余卡保持 Enabled
```

确认指标变化(基线记为 `BASE`，每暂停一卡减少 8 条)：

```bash
BASE=$(curl -s http://<PPU节点IP>:9400/metrics | grep -c '^DCGM_FI_PROF' || true)
echo "BASE=${BASE}"             # 8 卡环境通常为 64；第 5 节恢复检查沿用此值
# 暂停 1 卡：BASE-8(如 56)；整机暂停：0(需先确认端点可访问)

curl -s http://<PPU节点IP>:9400/metrics | grep -c '^DCGM_FI_DEV'
# 期望：DEV 指标保持正常(8 卡环境基线约 241 条)
```

## 4. 运行 Asight

```bash
acu --devices <id> -o /tmp/report --replay-mode application -c 1 <程序>
```

成功判据：

- 输出包含 `Profiling "<kernel>" ... pass N`；
- 报告文件完整(实测最小程序约 900KB 以上)。

失败判据：

- `Device is not ready for profiling`：目标卡未暂停，或其他进程占用 GPM；
- `No kernels were profiled`：编译架构不匹配，与 GPM 无关。

## 5. 恢复(采集完立即执行)

```bash
# 与暂停参数一一对应
ppu-smi gpm -s ENABLED -i <index|pci|uuid>
# 整机恢复则省略 -i

ppu-smi gpm -g
# 期望：全部 Enabled
```

等待 exporter PROF 指标回归(实测单卡约 105 秒、整机约 45 秒，可能随环境变化；
沿用第 3 节记录的 `BASE`，不要重新写死 64；若换了 shell，先重新采集 `BASE`)：

```bash
for i in $(seq 1 30); do
  n=$(curl -s http://<PPU节点IP>:9400/metrics | grep -c '^DCGM_FI_PROF')
  echo "$(date +%T) PROF=${n}/${BASE}"
  [ "${n}" -ge "${BASE}" ] && break
  sleep 5
done
```

若超过 2 分钟仍未恢复：

1. 确认 `ppu-smi gpm -g` 已全部 Enabled；
2. 检查 exporter Pod 存活、`/opt/PPU_SDK` 挂载与 Pod 日志；
3. 必要时滚动重启 exporter 以重新订阅：
   `kubectl -n thead-ppu rollout restart ds/ppu-exporter`
   (该兜底是否必然加速恢复未单独验证，建议先在测试环境确认)。

## 6. 验收清单

| 阶段 | 检查 | 期望 |
|---|---|---|
| 操作前 | `ppu-smi gpm -g` | 全部 Enabled |
| 操作前 | PROF 条数 | 基线 `BASE`(如 64) |
| 暂停后 | `ppu-smi gpm -g` | 目标卡 Disabled |
| 暂停后 | PROF 条数 | `BASE - 8 × 暂停卡数`(如 56/64) |
| 暂停后 | DEV 条数 | 保持正常(8 卡环境约 241 条) |
| Asight | `acu ...` | `Profiling ... pass N`，报告完整 |
| 恢复后 | `ppu-smi gpm -g` | 全部 Enabled |
| 恢复后 | PROF 条数 | 回到 `BASE`(允许约 2 分钟) |

## 7. 故障处理

| 现象 | 排查/处置 |
|---|---|
| `acu` 仍报 `Device is not ready for profiling` | ① 确认所有目标卡均已 Disabled(整机跑 Asight 要整机暂停)；② `ppu-smi gpm --get-sample-state` 查其他 GPM 消费者；③ 确认 KMD ≥ 1.4.0 |
| 恢复后 PROF 指标持续缺失 | ① 确认 `gpm -g` 已 Enabled；② 查 exporter Pod 是否存活/是否在暂停期间重启；③ 按第 5 节兜底滚动重启(未验证项，先测试) |
| KMD < 1.4.0，`gpm -s` 不支持 | 无法使用本手册；需要升级 KMD，或接受 exporter 不输出 PROF 指标 |
| exporter Pod 在暂停期间重启 | 暂停是驱动级状态，不会随 Pod 重启自动恢复；跑完 Asight 后仍须手动 `-s ENABLED` 并验证 |
| `grep -c` 结果为 0，但只暂停了一张卡 | 0 不能单独证明整机暂停：也可能是 exporter 不可达或 PROF 未输出。先确认端点可访问且 `ppu-smi gpm -g` 状态；单卡暂停是 `BASE - 8`(如 56/64) |

## 8. 边界与风险

- **已验证范围**：8×ZW-M890P 环境实测(2026-12-10)。其他卡型/KMD 版本需按同样
  方法重新验证。
- **人工步骤**：本流程没有自动化钩子，必须保证“先暂停、采集完恢复”；否则要么
  Asight 失败，要么长期缺失 PROF 指标。
- **暂停期间无 HBM 带宽指标**：`DCGM_FI_PROF_DRAM_ACTIVE` 等 PROF 指标缺失是
  硬件计数器被让渡的必然结果，无法用 `FB_USED`/`MEM_COPY_UTIL` 推算。
- **不要使用 `dcgmi profile --pause`**：exporter 使用内嵌 DCGM server，管理端口
  未监听，`dcgmi` 连不上；有效开关只有驱动层 `ppu-smi gpm`。
- **恢复需要时间**：驱动层恢复后 exporter 重新订阅需要时间，验收时不要立即判定
  失败。
