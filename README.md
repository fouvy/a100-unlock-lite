# a100-unlock-lite

给**已刷成 A100 的 CMP 170HX（GA100）**用的 Linux 内核模块。它不改 NVIDIA 驱动，
而是在驱动接管显卡之前先做一次寄存器配置，把这张卡当 A100 用时缺的几项能力打开：

| 能力 | 开关 |
|---|---|
| FP64 / SM 满速 | `fma` |
| PCIe P2P | `p2p` |
| 显存 ECC | `ecc` |
| 显存频率可调 | `a100_mclk_ndiv` + sysfs |
| HBM 空闲降频 | `a100_hbm_idle_ms` / `a100_hbm_idle_ndiv`（默认关） |

FP64、P2P、ECC 在开机时那一次事务里写完；显存频率和空闲降频在驱动绑定之后由同一个模块托管。

## 先说清楚现状

**显存超频在真机上验证过**（寄存器回读与 sysfs 读数一致）。FP64、P2P、ECC 的配置也已写入
成功并有寄存器回读，但**驱动侧行为没有观测证据**——三者不要混为一谈。空闲降频默认关闭。

实测记录（转成 A100 80GB PCIe 的 CMP 170HX，Debian 13 / 6.12.118 / 驱动 615.71.09）：

- 开机事务成功，`unlocked`；ECC、P2P、FP64 的配置写入到位且回读匹配（驱动侧未验证，见验收清单的实测记录）。
- 显存从 1512 MHz 超到 **1728 MHz**（NDIV 64），PLL 系数 `0x00014001` 已回读确认。
- `nvidia-smi` **不会**显示这个频率：A100 的显存频率字段是 RM 的固定报告值（恒为 1512），
  真实时钟只看 `/sys/kernel/a100_unlock/<bdf>/mclk_mhz` 或寄存器。
- 空闲降频实测有效（30 秒无活动降到 NDIV 20），但 A100 的 HBM 不会随之降压，
  **省不到电**，所以默认关掉，只作为可选功能保留。

### ECC：开着但看不见，别因此关掉

`ecc=2` 在转换卡上能真正打开 HBM ECC（`hbm_ecc=1`，scrub 跑完 80 GiB），
但 `nvidia-smi` 永远报 `N/A`——包括 SRAM 计数器。原因是这张卡的 InfoROM 里没有
A100 的 EEN 对象，驱动的 `GPU_QUERY_ECC_STATUS` 对 GA100 直接返回 `NOT_SUPPORTED`。
社区文档对此的结论是 *"Protection runs with or without it; the graft only restores
visibility"*：换 A100 InfoROM 只换来可见性，不改变保护。

**所以超频时应保持 `ecc=2`。** 社区文档说得很直接：ECC 能捕获 93 °C 以上出现的静默
边缘单元 DED，这种错误**不产生 Xid**；90 °C 以下杂散位噪声由 ECC 纠正，93 °C 以上开始
出现真实错误，**且与设定的频率无关**。

据此可得一条**本项目自己的推论**（文档没有给出这个方法论）：既然错误由温度主导而不是
频率，而 ECC 计数器在这张卡上又看不到，那温度就是唯一还能观测的相关变量。所以建议定期看

```sh
nvidia-smi --query-gpu=index,temperature.memory --format=csv
```

并把 90 °C 当警戒、93 °C 以上停止超频负载。注意 90/93 这两个数字是社区在某张转换卡上
测得的，没有公开测量条件，不要当成你这张卡的硬阈值。

**但温度低不等于数据是对的。** 它只说明还没到容易出错的温度，不会告诉你已经发生的
单比特/双比特错误——要确认结果正确，只能在自己的计算里加校验（双跑比对、和参考实现对拍）。

风险面仍然存在：

- 不要在这台机器上跑你不能丢的数据。**卡本身断电就能回到未解锁状态**（本模块不写
  VBIOS、不写熔丝、不改显存几何），但显存时钟和 ECC 出问题时，跑在上面的任务和
  文件系统可能先坏，这部分断电救不回来。
- 你需要能物理断电。卡若被停在异常状态，`reboot` 不够，得真正断电。
- 最坏情况不是"功能没开"，而是显存控制器被停住、只能断电恢复。

按 [`docs/VALIDATION.md`](docs/VALIDATION.md) 分阶段推进，任何一步不通过就停在那里。
动手前读 [`docs/RISKS.md`](docs/RISKS.md)。

## 你的卡得是什么样

1. **已经是 A100**：熔丝改过，刷了正品 A100 VBIOS（92.00.A0.00.03），
   `lspci -nd ::0302` 报 `10de:20b5`。转换前的 CMP 170HX ID 不在支持列表里，
   模块会直接说 `no supported card`。
2. **Secure Boot 关掉**（或你自己给模块签名）。
3. **该卡的 DMA 对设备直通。** 常见做法是命令行加 `iommu=pt`；如果 BIOS 里已经关掉
   IOMMU、卡不在任何 IOMMU 组里，那就不需要这个参数（实测这台就是这样）。判据是
   "DMA 直通"，不是"命令行里有没有那四个字"——核对方法见
   [`docs/RISKS.md`](docs/RISKS.md) 的 R5。
4. 目标机有当前内核的 build tree 和 `dkms`。

## 安装

在目标机上，从仓库根目录：

```sh
./packaging/install.sh --dry-run    # 先看它打算做什么，不写系统
sudo ./packaging/install.sh         # 编译 + dkms + 固件 + initramfs
```

脚本不碰 bootloader、不加载也不卸载驱动，所以只有你自己重启才会打扰到卡。

然后手工在 bootloader 加参数，并**冷启动**（断电，不是 `reboot`）。全部打开的样子：

```text
a100_unlock.targets=0000:31:00.0 a100_unlock.fma=1 a100_unlock.p2p=1 \
a100_unlock.ecc=1 a100_unlock.a100_mclk_ndiv=0
```

`0000:31:00.0` 换成 `lspci -D` 里你那张卡的实际地址。写成一行即可（上面折行只是为了好读），
放进 `GRUB_CMDLINE_LINUX` 时不要带反斜杠：

```sh
# /etc/default/grub
GRUB_CMDLINE_LINUX="a100_unlock.targets=0000:31:00.0 a100_unlock.fma=1 a100_unlock.p2p=1 a100_unlock.ecc=1 a100_unlock.a100_mclk_ndiv=0"

sudo update-grub      # Debian/Ubuntu；Fedora/RHEL 用 grub2-mkconfig
```

做对比实验时只改其中几项，例如"只开 FP64"：

```text
a100_unlock.targets=0000:31:00.0 a100_unlock.fma=1 a100_unlock.p2p=0 a100_unlock.ecc=0
```

不想动 bootloader，也可以全写在 modprobe 配置里（`a100_mclk_*` 与 idle 项同样可以写在这里）：

```sh
# /etc/modprobe.d/a100-unlock.conf
options a100_unlock targets=0000:31:00.0 fma=1 p2p=1 ecc=1 a100_mclk_ndiv=0
```

**两条路径选一条用，不要同时设**：两处都写时哪一处生效取决于内核解析顺序，一旦搞错，
对比实验的两组数据就不是你以为的那样了。

改完之后的动作不一样：

- 只改内核命令行 → `update-grub` 后冷启动即可；
- 改 `modprobe.d` → 要重建 initramfs（`install.sh` 的第 5 步，或手动
  `update-initramfs -u -k all` / `dracut -f`），再冷启动，因为 initramfs 里也有这份配置的副本。

**装完默认什么都不做。** 出厂 `/etc/modprobe.d/a100-unlock.conf` 里的 `options` 行是注释掉的，
`targets` 为空时模块在读 PCI 之前就返回，不请求固件、不碰寄存器。要让功能生效，
取消那一行的注释，或者把参数写进内核命令行。

用完整 PCI 地址只命中一个槽位；写 `vendor:device`（`10de:20b5`）会命中所有该 ID 的卡，
命中多张时模块会警告。没有 `all` 关键字，写了会被拒绝。

重启后确认：

```sh
lsmod | grep a100_unlock
dmesg | grep a100_unlock        # 期望看到 "unlocked"
```

## 六个开关

四个在事务里生效，**改了必须重新冷启动**；两个在运行期生效，改了立刻见效。

| 参数 | 默认 | 生效时机 |
|---|---|---|
| `fma=0/1` | 1 | 冷启动 |
| `ecc=0/1/2` | 1 | 冷启动 |
| `p2p=0/1` | 1 | 冷启动 |
| `sm_reconfig=0/1` | 1 | 冷启动 |
| `a100_mclk_ndiv=0..80` | 0（不动频率） | 运行期 |
| `a100_hbm_idle_ms` / `a100_hbm_idle_ndiv` | 0（关）/ 20 | 运行期 |

`ecc`：`0` 不写 ECC 表；`1` 板卡说需要才写；`2` 强制，但**只能覆盖"板卡自己说不要"**，
硅片前置条件不满足时照样拒绝。

`sm_reconfig`：cmpunlocker 的 SM-RECONFIG 覆盖（每 GPC 一个 TPC 使能寄存器，共 8 个）。
它跟 `fma` **不是同一个开关**：`fma` 管 FP64 和满速，是解锁的一部分；`sm_reconfig` 只是
让卡收尾状态和那个补丁一致，本项目**没有它的任何效果证据**，写失败也不算事务失败。

冷启动那四个参数在运行期改 `/sys/module/a100_unlock/parameters/` 不会生效——
事务每次开机只跑一次，改了也没有人再读它。

## 看效果

先把卡的目录名找出来（就是 `lspci -D` 的地址）：

```sh
ls /sys/kernel/a100_unlock/            # 例如 0000:31:00.0
```

读状态和改频率（`<bdf>` 换成上面那个目录名）：

```sh
cat /sys/kernel/a100_unlock/status                     # 所有卡的一行汇总
cat /sys/kernel/a100_unlock/<bdf>/status               # 单卡状态
cat /sys/kernel/a100_unlock/<bdf>/mclk_mhz             # 实测显存频率

echo 64 | sudo tee /sys/kernel/a100_unlock/<bdf>/mclk_ndiv   # 目标 NDIV=64
echo 0  | sudo tee /sys/kernel/a100_unlock/<bdf>/mclk_ndiv   # 回到启动时的频率
```

改显存频率有两条路，效果一样，区别在作用范围：

| 怎么改 | 路径 | 范围 |
|---|---|---|
| 按卡改（推荐） | `/sys/kernel/a100_unlock/<bdf>/mclk_ndiv` | 只影响这张卡 |
| 全局参数 | `/sys/module/a100_unlock/parameters/a100_mclk_ndiv` | 所有被解锁的卡 |

合法值 `30..80`，`0` 表示"跟着启动时的频率走"。多卡机器用按卡那条，否则一张卡的目标会
被写进全局参数、连带影响其它卡。写入成功后轮询会在一两个周期内（约 20 ms 级）把它落到硬件；
写入失败会返回错误码并在 dmesg 留一行原因。

空闲降频同理，两条都能改：

```sh
echo 60000 | sudo tee /sys/module/a100_unlock/parameters/a100_hbm_idle_ms   # 空闲 60 s 后降频
echo 0     | sudo tee /sys/module/a100_unlock/parameters/a100_hbm_idle_ms   # 关掉空闲降频
```

两个坑：

- `mclk_ndiv` 读回来是**你设的目标值**，不是硬件实际频率，别拿它当验证依据。
- `mclk_mhz` 读到 `0` 表示"这一刻没有新鲜读数"，不是"频率掉到 0"。
  `status` 里的 `mclk_valid=0` 是同一个信号。

## 怎么知道真的生效了

只信驱动侧和硬件读数，不要用模块自己的日志当结论：

| 功能 | 看点 |
|---|---|
| FP64 | DGEMM 或你自己的 FP64 基准，对比开/关两次的吞吐 |
| P2P | `nvidia-smi topo -m` 是否出现 P2P 通路，或多卡带宽 |
| ECC | `nvidia-smi -q \| grep -i ecc` 应为 Enabled |
| 频率 | `mclk_mhz` 是否跟着目标变 |
| 空闲降频 | 空闲后 `mclk_mhz` 下降，有负载后回到工作频率 |

细节判据和每步的失败定位见 [`docs/VALIDATION.md`](docs/VALIDATION.md)。

## 诊断工具：看 BAR0 到底哪些窗口能读

A100 VBIOS 上有几个寄存器窗口读回来全是 `0xffffffff`（权限门 PLM），而紧挨着的 PLL、
refresh、几何寄存器都正常——凭猜测写调频代码会在这里栽跟头。`tools/ga100_probe` 是一个
只读的独立模块，把一张地址表逐个读出来打印，不写任何寄存器、随时可卸载：

```sh
cd tools/ga100_probe && make && sudo insmod ga100_probe.ko
cat /sys/kernel/ga100_probe/dump
sudo rmmod ga100_probe
```

它和解锁模块完全独立，所以**模块没加载时也能用**（这正是它的价值：先用它确认地址可访问性，
再去改功能代码）。

## 卸载

```sh
sudo ./packaging/remove.sh
```

移除 dkms 模块、固件、modprobe 与 initramfs drop-in。**回滚后要冷启动**，让寄存器状态
随断电清掉。VBIOS 从头到尾没有被改过，所以不需要刷回任何东西——断电之后这张卡就回到
未解锁状态。

想临时停用而不卸载：把 `targets=` 置空并冷启动。

## 它不做什么

- 不改显存容量/几何/时序，不改速率 bin。
- 不动 PCIe 链路，不做 relink，不 resize BAR1。
- 不写任何熔丝，只读。
- 不加载、不卸载、不 patch NVIDIA 驱动，也不替换用户态组件。
- 不改 bootloader。

## 更多

- [`docs/FEATURES.md`](docs/FEATURES.md)：每项功能写了哪些寄存器、为什么
- [`docs/ARCHITECTURE.md`](docs/ARCHITECTURE.md)：两层结构、事务阶段、运行期门控
- [`docs/RISKS.md`](docs/RISKS.md)：风险登记册，动手前必读
- [`docs/BUILD-ON-TARGET.md`](docs/BUILD-ON-TARGET.md)：编译、固件提取、目标机部署细节
- [`firmware/NOTICE.md`](firmware/NOTICE.md)：固件的来源与许可

开发机是 macOS，没有内核树时用容器编译验证：

```sh
./scripts/build-in-docker.sh
```

## 许可

本仓库源码 GPL-2.0-only。派生自 gpu-unlock 3.0.0-beta，并携带 cmpunlocker 的 PLM 表
和 Petri Krohn 的 Booter gadget 链。NVIDIA 固件二进制不属于本仓库，由
`packaging/install.sh` 从 NVIDIA 发行包提取，遵循 NVIDIA 自己的许可。
详见 [`licenses/`](licenses/) 与 [`firmware/NOTICE.md`](firmware/NOTICE.md)。
