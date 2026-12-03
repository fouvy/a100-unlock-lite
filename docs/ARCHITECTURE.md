> 事实来源：源码 + 一轮真机实测（2026-12-03，转成 A100 80GB PCIe 的 CMP 170HX，
> Debian 13 / 6.12.118 / 驱动 615.71.09）。实测记录见
> [VALIDATION.md](VALIDATION.md#实测记录2026-12-03)；本文件里标"未验证"的项才是未测的。

# ARCHITECTURE — 两层结构与执行模型

`a100_unlock` 是**一个模块、两层世界**：

1. **解锁层**（`main.c` / `unlock.c` / `recipes.c` / `payload.c` / `ecc.c` / `inforom.c` /
   `layout.c` / `memory.c` / `firmware.c` / `falcon.c` / `gfw_eval.c`）：在 initramfs 里、
   nvidia 绑定**之前**运行，每张卡做**一次 SEC2 Booter 事务**，然后离场。
2. **运行期层**（`runtime/gate.c` / `mclk.c` / `hbm.c`，接口在 `runtime/api.h`，常量在
   `runtime/internal.h`）：nvidia 绑定**之后**才出现，托管 sysfs 的两个旋钮
   （内存时钟 NDIV、HBM idle governor），与 out-of-tree 驱动共存。

两层的分界是**交接（handover）+ 交还（handoff）**：解锁层把卡恢复成它接手时的样子，
运行期层只通过极少数几个"交接时刻特意留开"的 PLM 触碰 BAR0。

---

## 1. 解锁层：事务阶段（真实集合与顺序）

一次事务的阶段集合与顺序如下（`gfw` 在 `preos` **之前**）：

```text
claim → layout → dma → gfw → preos → fwsec(GA100 早退) → publish
       → privileged → p2p-host-check → restore-signature → handover
       → [flr  仅失败路径]
       → handoff            （成功后不再有 resume 重放）
```

| 阶段 | 做什么 | 失败后果 |
|------|--------|----------|
| `claim` | 认领设备：保存 `pci_cmd`/BAR/PM/PciDevSta 快照，启用 mem/BME | 直接放弃该卡 |
| `layout` | 计算 FB/VGA/FRTS/WPR/boot/GSP/heap 内存布局 | 放弃该卡 |
| `dma` | 分配并填充 DMA：booter 镜像、payload、meta、signature、stock 副本 | 放弃该卡 |
| `gfw` | 检查/建立 GFW 状态与 WPR2 | 走失败路径 |
| `preos` | 请求并等待 PreOS halt，取得 window | 走失败路径 |
| `fwsec` | FWSEC 校验。**GA100 在此早退**（`fwsec_version = 2`，`frts = false`） | — |
| `publish` | 发布 meta/signature/radix 到设备 | 走失败路径 |
| `privileged` | 按批次执行展平后的全部配置写（见 FEATURES §6） | 走失败路径 |
| `p2p-host-check` | host 侧回读 `0x821030` 必须为 `0`，否则拆 trap 并 `-EIO` | 整笔失败 → FLR |
| `restore-signature` | 恢复被 patch 过的签名区，使固件镜像回到可信状态 | 走失败路径 |
| `handover` | 执行 `ga100_handover[]`：复位 WPR/MMU-lock 范围、收回临时 host 写权限 | 走失败路径 |
| `flr` | **只在失败路径执行**：Function Level Reset 回到干净硬件状态 | 报错并保留资源 |
| `handoff` | 把卡交还给 PCI 核心：恢复 `pci_cmd`/BAR/配置空间，丢弃 devres 所有权 | 报错 |
| `resume-entry` | 旧的重放入口，**现在没有调用方**：S3 唤醒不重放事务，只标 `resume_lost` | — |

带 `stage=` 的真实 dmesg 关键字（可直接 grep）：
`stage=claim`、`stage=layout`、`stage=dma`、`stage=gfw`、`stage=preos`、`stage=fwsec`、
`stage=publish`、`stage=handover`、`stage=flr`、`stage=handoff`、`stage=resume-entry`、
`stage=memory`、`stage=scrub`；`privileged` / `p2p-host-check` / `restore-signature` 的失败
通过逐条写日志（`host write %s[%zu] target=%#x …`、`failure %s:%u …`）呈现。
成功收尾是 `a100_unlock: unlocked`，失败收尾是 `a100_unlock: unlock failed`。

**日志不是全部事实**：`p2p-host-check` 和 `restore-signature` 没有独立的 `stage=` 前缀，
它们是 `unlock.c` 内的显式步骤；上表按控制流列出，而不是按日志字符串列出。

## 2. 状态机（每卡）

模块内部用 `struct gu_device` 的状态编号推进，dmesg 里以 `state=%u` 数值出现（源码没有导出
符号化名称，故此处按语义描述，不编造标识符）：

```text
        ┌────────────────────────────── 目标不匹配 / 已被 nvidia 绑定 ──→ [跳过]
认领 ───┤
        └─ claim ─→ armed ─→ 逐批 payload 执行 ─→ handover ─→ handed-off ─→ 交还完成
                          │                                   (成功：不做 FLR)
                          └── 任一步失败 ─→ flr ─→ failed ─→ retained
                                                        │
                                        固件未静默时：保留 DMA + __module_get
```

要点：

- **成功路径不做 FLR**。这是 handover 模型：卡被**原样交还**，配置空间与 BAR 都按 `claim`
  时的快照恢复；FLR 会无谓地把卡重置并让 nvidia 看到一次意外的热插拔。
- **只有失败才 FLR**：把半途而废的 PLM/WPR/trap 状态用硬件重置抹掉，让下一次尝试或
  nvidia 驱动从干净状态开始。
- 日志 `a100_unlock: resources retained=… pages=…/%d dma_saved=%#llx/%#llx dma_now=%#x/%#x
  firmware_started=%u master=%u quiesced=%u` 就是这条决策的现场记录。

## 3. 关键不变量

| # | 不变量 | 由谁保证 | 破坏后果 |
|---|--------|----------|----------|
| 1 | **5 + 1 槽**：每次 Booter launch 只有 5 个配置写槽，第 6 槽归执行器 | `gu_recipe_prepare()` + 执行器 | ECC 前 5 条被拆到两次 launch → Booter WPR 校验失败 |
| 2 | **ECC 块独占新 launch**：prefix 向上取整到 5 的倍数 | `gu_recipe_prepare()` | 部分生效的 feature override 让 launch 失败 |
| 3 | **WPR2 必须被恢复** | 每批最后一槽由执行器写 WPR2 | 卡停留在 WPR 打开状态，nvidia 或 GSP 会拒绝启动 |
| 4 | **签名回滚**：patch 过的签名区在 `restore-signature` 阶段还原 | `restore-signature` 阶段 | 镜像带着被修改的签名继续被使用，ACR / 启动校验异常 |
| 5 | **成功不 FLR，失败才 FLR** | `unlock.c` 控制流 | 成功也 FLR → 交还给 nvidia 的是刚重置过的卡 |
| +1 | **retained / DMA 保留**：固件未静默（`firmware did not stop`）时**不释放** DMA 内存并 `__module_get` 钉住模块 | `handoff` 前的 `check_devres_empty()` | 提前释放 → 仍在跑的 SEC2/GSP 读写已归还页，随机内存损坏 |

另外两条属于 host 侧安全：

- `handover` **不锁** `0x9a0168` 与 `0x9a3c7c`（运行期层的唯一合法入口）；
- P2P trap 校验失败时**先写 `0x122678 = 0` 拆 trap**再返回错误，绝不留下半开的拦截。

## 4. 运行期层：六道门与所有权

`runtime/gate.c` 在持 device lock 的前提下按顺序检查六道门，全部通过才允许触碰 BAR0
（源码注释里就是这个顺序）：

1. `nvidia` 已绑定该设备（否则我们不该出现）——**只在持 device lock 时判定**，
   无锁的 `dev->driver` 读被有意去掉（那是指针竞态 + 释放后读 `->name`）；
2. `pdev->current_state == PCI_D0`；
3. 设备 runtime-active：用 `pm_runtime_get_if_in_use()` 一次原子地完成
   "status 为 active 且 usage_count > 0" 判定并取引用——**绝不从 resume 回调里写寄存器**；
4. PCI command 的 MEMORY 空间位已置起；
5. `0x118234` `GFW_BOOT` 低字节为 `0xff`（已 boot）**且** `0x111240` GSP RISC-V
   `status & 7 ∈ {3, 5}`（就绪）；
6. 调用者持有 PCI device lock（workqueue 上下文用 trylock）。

BAR0 必须至少映射 `A100_BAR0_MIN_LEN = 0x9a4000`，因为要覆盖 FBPA 实例
（`0x95fc98` 一类）与 FBPA 侧 ECC/HBM 状态块（`0x9a1004`）。`A100_FBPA_MAX = 24` 个实例，
基址 `0x900000`、stride `0x4000`，实例存在与否看 `+0x204` 可读且非 0。
判"读失败"的统一规则是值为 `~0u`、`0xbadf0000` 段或 `0xbad00000` 段。

- **FB stop 所有权**：改 PLL 前 request（`0x10a7e0`）并等 ACK（`0x10a7c4`），完成后 release
  （`0x10a7e4`），超时上限 `A100_FB_WAIT_TRIES`，写完额外 drain `A100_WRITE_DRAIN`。
- **计数器寄生**：不申请 PMU 计数器，只复用 RM 已配置的槽位；必需事件覆盖
  `{0x00380081, 0x00700000, 0x00000007}` 三个 bank 全部盖住才承认"看到空闲"，
  否则永久判 busy（见 FEATURES §5）。
- `-EACCES`（PLM 实际未开）→ 该卡标 `mclk_blocked`，运行期不再重试，需 rebind 或重启。
- PCI bus notifier 用来感知绑定/解绑与 D3→D0 变化，从而重新评估门；轮询周期 20 ms，
  governor 关闭时 1 s。
- **只读诊断是唯一例外**：`probe` 属性也读 BAR0，但它不写任何寄存器，所以走的是更弱的
  条件（只在 D0 时读），不过六道门。它必须在 `card->lock` 下读并与拆除互斥，否则读会落到
  已解除映射的窗口；读失败统一按 `~0u` / `0xbadf0000` / `0xbad00000` 三种模式标注。

## 5. 多卡与固件 interning

- **卡表**：`static const struct gu_card cards[]`，目前只有一条目——
  A100 80GB PCIe（`.device = 0x20b5`, `.chip = 0x170`, `.family = &ga100_a100`）。
  CMP 170HX 的 ID **有意不存在**：那些 ID 只在 gpu-unlock 的卡专用内存几何表下有意义，
  而本模块从不写几何表。已刷 A100 VBIOS 的 170HX 会以 `10de:20b5` 枚举，落在这唯一条目上。
- **recipe 只读共享**：`gu_family` / 各寄存器表都是 `const`，同型号多卡共用同一份表；
  `struct a100_card` 里的 family 指针指向它，模块参数（`fma`/`sm_reconfig`/`ecc`/`p2p`）在每次事务前
  **收窄**出副本，不去改表本身。
- **固件 interning**：模块级 `struct a100_unlock_shared shared` 持有共享固件资源，
  四个 `MODULE_FIRMWARE`（`gsp_tu10x.bin`、`gsp_boot_ga100.bin`、
  `gsp_boot_desc_ga100.bin`、`booter_load_ga100.bin`，位于
  `/usr/lib/firmware/a100-unlock/610.43.03/`）在 8 卡机器上只加载一次。
  `falcon_loader.bin` 随包发布但模块不使用，因此没有对应的 `MODULE_FIRMWARE` 记录。
- **枚举与匹配**：`targets` 为空 → 打印 `no targeted card present` 并什么都不做；
  有目标但表里没有 → `no supported card at …`；已被 nvidia 绑定 →
  `already bound, left alone`（不会去抢正在被驱动的卡）。
  每卡一个 `struct a100_card` 挂在 `cards` 链表上，事务按卡串行推进。
- **`gu_card_find(device)`** 线性查 device ID，是唯一的匹配入口。

## 6. 与打包层的关系

模块自己不知道打包细节；边界由外部提供：

- `softdep nvidia pre: a100_unlock`（`/etc/modprobe.d/a100-unlock.conf`）保证解锁层先跑；
- initramfs drop-in 保证模块在 root 切换前就在（dracut `force_drivers` /
  initramfs-tools init-top 脚本 / mkinitcpio 插到 `MODULES` 里 nvidia 之前）；
- 固件目录名固定为 `.../610.43.03/`：它指的是**固件取自哪个 NVIDIA 发行包**，
  与目标机安装的 nvidia 驱动版本无关；两者能否搭配只验证过 615.71.09 那一组，其它组合没有证据；
- `check-kbuild` / `check-dkms-version` 在构建前挡住不合适的内核头文件与过旧 dkms。
