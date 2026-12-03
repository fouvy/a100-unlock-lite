# a100-unlock-lite

给**已经刷成 A100 的 CMP 170HX**（GA100，`10de:20b5`）用的 Linux 内核模块。
它不改 NVIDIA 驱动，而是在驱动接管显卡之前做一次寄存器事务，把转换时留下的几项能力打开：

| 能力 | 开关 |
|---|---|
| FP64 / SM 满速 | `fma` |
| 额外 4 个 SM 单元 | `sm_reconfig` |
| PCIe P2P | `p2p` |
| 显存 ECC | `ecc` |
| 显存频率可调 | `a100_mclk_ndiv` + sysfs |
| HBM 空闲降频 | `a100_hbm_idle_ms` / `a100_hbm_idle_ndiv`（默认关） |

FP64、P2P、ECC 在开机时那一次事务里写完；显存频率和空闲降频在驱动绑定之后由同一个模块托管。

English: [`README.md`](README.md).

## 目前真实验证到什么程度

实测环境：转成 A100 80GB PCIe 的 CMP 170HX，Debian 13，内核 6.12.118，驱动 615.71.09。

- 开机事务成功并打出 `unlocked`；FP64、P2P、ECC 的配置写入到位且回读匹配。
- 显存从 1512 MHz 超到 **1728 MHz**（NDIV 64），PLL 系数 `0x00014001` 已回读确认。
- `sm_reconfig` 打开时，CUDA 报 **122 个 SM**。这个数高于 A100 80GB PCIe 规格表上的 108、
  低于完整 GA100 的 128：转换卡的熔丝自己定了一个下限，这个开关在它之上再补最后 4 个。
- **FP64、P2P、ECC 的驱动侧行为没有观测证据。** 配置成功、回读匹配，和"应用程序里能用"
  是两件事，依赖它们之前先看 [`docs/VALIDATION.md`](docs/VALIDATION.md)。

两个容易误判的地方：

- `nvidia-smi` **不会**显示超频后的显存频率。A100 的显存频率字段是 RM 的固定报告值（恒为
  1512）。真实时钟看 `/sys/kernel/a100_unlock/<bdf>/mclk_mhz`。
- `nvidia-smi` 里 ECC 永远报 `N/A`。ECC 是真的开着（`hbm_ecc=1`，80 GiB scrub 跑完），
  但这张卡的 InfoROM 里没有 A100 的 EEN 对象，驱动的 ECC 查询对 GA100 直接返回
  `NOT_SUPPORTED`。**仍然保持 `ecc=2`**：保护是否生效和计数器是否可见无关。

## 你的卡得是什么样

1. **已经是 A100**：熔丝改过、刷了正品 A100 VBIOS（92.00.A0.00.03），
   `lspci -nd ::0302` 报 `10de:20b5`。还报 CMP 170HX 的卡不支持，模块会说
   `no supported card`。
2. **Secure Boot 关掉**，或你自己给模块签名。
3. **该卡的 DMA 对设备直通。** 常见做法是命令行加 `iommu=pt`；如果 BIOS 里已经关掉
   IOMMU、卡不在任何 IOMMU 组里，就不需要它。判据是"DMA 直通"，不是"命令行里有没有那四个
   字"，见 [`docs/RISKS.md`](docs/RISKS.md) R5。
4. 目标机有当前内核的 build tree 和 `dkms`。

## 安装

在目标机上，从仓库根目录：

```sh
./packaging/install.sh --dry-run    # 先看它打算做什么，不写系统
sudo ./packaging/install.sh         # 编译 + dkms + 固件 + initramfs + CLI
```

安装脚本从不碰 bootloader，也不加载/卸载驱动，所以在你自己重启之前，卡不会被打扰。

## 打开功能

```sh
sudo a100-config set --preset unlocked --targets detect   # 记录要开什么
sudo a100-config apply                                    # 先看 diff，再答 y
# 完整断电重启（不是 reboot），然后：
sudo a100-config verify
```

三层各管一件事：`set` 只写配置文件，`apply` 只写引导器，冷启动才真正生效。命令退出 0
不等于卡变了。

`--preset unlocked` = `fma=on sm_reconfig=on p2p=on ecc=2`。显存频率和空闲降频**不在**
preset 里，要显式点名。

`apply` 只写它敢写、也退得回来的那一种后端——`/etc/default/grub` + `update-grub`：写前
备份、写后从生成物回读校验、不一致自动恢复。systemd-boot 或 `grub2-mkconfig` 的机器它一律
拒绝，并打印手工做法。完整命令参考见 [`docs/CONFIG.md`](docs/CONFIG.md)。

### `set` 的选项

| 选项 | 取值 | 设的是什么 |
|---|---|---|
| `--preset unlocked` | — | 一次设齐四个冷启动开关：`fma=on sm_reconfig=on p2p=on ecc=force` |
| `--targets detect` | — | 用 `lspci -Dn` 扫 `10de:20b5`，写入完整 BDF |
| `--targets clear` | — | 不点名任何卡；模块即使加载也保持 inert |
| `--target <bdf\|vendor:device>` | 可重复 | 点名一张卡；每出现一次就替换整个清单 |
| `--fma` | `on` `off` `default` | FP64 与 SM 满速 |
| `--sm-reconfig` | `on` `off` `default` | 额外 4 个 SM 单元 |
| `--p2p` | `on` `off` `default` | PCIe P2P |
| `--ecc` | `off` `auto` `force` `default` | HBM ECC。`auto` = `ecc=1`（板卡说需要才写），`force` = `ecc=2`——转换卡要的是这个 |
| `--mclk <MHz>` | `default` | 显存频率；MHz 会换算成 NDIV（`27 × NDIV`） |
| `--hbm-idle <ms>` | `default` | 空闲多久后降频，`0` = 关 |
| `--hbm-idle-ndiv <n>` | `default` | 空闲时用的 NDIV |
| `--once` | — | 与三个运行期选项同用：只写 sysfs，不落盘 |
| `--dry-run` | — | 只打印会做什么，不写文件也不写 sysfs |

值写 `default` 等于删掉那个键，也就是"跟随模块默认"。其余命令：`status`（配置 /
本次启动 / 硬件回读并排）、`unset <KEY>...`、`verify`（开机自检）、`doctor`（装机诊断）、
`help`、`version`。

三种最常见的用法：

```sh
# 两张卡全解锁，不超频
sudo a100-config set --preset unlocked --targets detect
sudo a100-config apply          # 然后断电重启，再 verify

# 只这一次试试 1728 MHz，不落盘
sudo a100-config set --mclk 1728 --once
cat /sys/kernel/a100_unlock/0000:41:00.0/mclk_mhz

# 停用解锁，但什么都不卸载
sudo a100-config set --targets clear && sudo a100-config apply
```

**装完默认什么都不做**：`targets` 为空时模块在读 PCI 之前就返回，不请求固件、不碰寄存器。
要让功能生效，得点名你的卡。

## 风险，三句话

- 不要在这台机器上跑你输不起的任务。**断电就能让卡回到未解锁状态**（本模块不写 VBIOS、
  不写熔丝、不改显存几何），但显存时钟或 ECC 出问题时，跑在上面的任务和文件系统可能先坏，
  那部分断电救不回来。
- 你得能物理断电。卡若被停在异常状态，`reboot` 不够。
- 最坏情况不是"功能没开"，而是显存控制器被停住、只能断电恢复。

动手前读 [`docs/RISKS.md`](docs/RISKS.md)，并按
[`docs/VALIDATION.md`](docs/VALIDATION.md) 分阶段推进，任何一步不通过就停在那里。

## 卸载

```sh
sudo ./packaging/remove.sh
```

移除 dkms 模块、固件、modprobe 与 initramfs drop-in、CLI 及其配置，并把引导器里所有
`a100_unlock.*` 剥离后重新生成。`--keep-config` 保留配置文件。**卸载后要冷启动**，
让寄存器状态随断电清掉。

只想临时停用：`sudo a100-config set --targets clear`，再 `apply`，再冷启动。

## 它不做什么

不改显存容量/几何/时序；不动 PCIe 链路、不做 relink、不 resize BAR1；不写任何熔丝；
不加载、不卸载、不 patch NVIDIA 驱动，也不替换用户态组件。唯一会发生的引导器写入，是你
自己运行 `a100-config apply` 的那一次。

## 它在整条链上的位置

把一张 170HX 解锁掉，比这个模块要做的事长得多：dump 卡、按卡推导计划、打开熔丝门、
用易失方式验证，然后才决定要不要真的烧。**本模块走的是不烧那一支**——每次开机重放一次
易失覆盖，也就是社区指南里明确写出的那个"可逆的停手点"。

下面这些都不是使用本模块的前提，也与本项目没有隶属关系。

| 项目 | 是什么 |
|---|---|
| [Allspark：CMP 170HX → A100 解锁指南](https://cmp.wiki/wiki/Allspark:_CMP_170HX_to_A100_unlock_guide)（cmp.wiki） | 整条链的社区总纲——熔丝 dump、按卡计划、开门、易失验证、烧写、刷 A100 VBIOS。本模块开机时实现的那套寄存器级主张，论证都在这里。 |
| [nvflashk-linux](https://github.com/y0usaf/nvflashk-linux) | 可审计的补丁器，让你自备的 Linux 版 NVFlash 接受不匹配的 VBIOS——先有这一步，170HX 才会报成 A100。 |
| [cmp170hx-ffcalc](https://github.com/sayhellotojungle/cmp170hx-ffcalc) | 计算并交叉核验一张卡的 FF 解锁数据，评估它的熔丝还能换来多少（显存 / SM / PCIe）。它**烧熔丝**，不可逆，本项目有意不碰。 |
| [esp32-ga100vfi](https://github.com/sayhellotojungle/esp32-ga100vfi) | 用 ESP32-S3 电压毛刺去开那道门，专门对付别的办法打不开的卡。同一个目的地，硬件路线，一样要烧熔丝。 |
| [gpu-unlock](https://github.com/Zagitta/gpu-unlock) | Zagitta 的 GeForce 20/30/40 张量吞吐解锁模块。本仓库派生自它的 3.0.0-beta，共用 V67/PLM 加驱动加载前时序这套方法。 |

## 更多

- [`AGENTS.md`](AGENTS.md) — 写给 AI agent 的部署指南：检查项、决策点、故障排查
- [`docs/CONFIG.md`](docs/CONFIG.md) — `a100-config` 的每个命令、配置格式、apply 的安全机制
- [`docs/FEATURES.md`](docs/FEATURES.md) — 每项功能写了哪些寄存器、为什么
- [`docs/ARCHITECTURE.md`](docs/ARCHITECTURE.md) — 两层结构、事务阶段、运行期门控
- [`docs/RISKS.md`](docs/RISKS.md) — 风险登记册，动手前必读
- [`docs/BUILD-ON-TARGET.md`](docs/BUILD-ON-TARGET.md) — 编译、固件提取、目标机部署细节
- [`firmware/NOTICE.md`](firmware/NOTICE.md) — 固件来源与许可

开发机是 macOS。没有内核树时用容器做编译验证：

```sh
./scripts/build-in-docker.sh              # 清空 build/kmod/，产物缺失就硬报错
bash packaging/tests/test-a100-config.sh  # 跑在假根目录里，绝不碰真实 /etc
```

## 许可

GPL-2.0-only。派生自 gpu-unlock 3.0.0-beta，并携带 cmpunlocker 的 PLM 表和 Petri Krohn
的 Booter gadget 链。NVIDIA 固件二进制不属于本仓库，由 `packaging/install.sh` 从 NVIDIA
发行包提取，遵循 NVIDIA 自己的许可。详见 [`licenses/`](licenses/) 与
[`firmware/NOTICE.md`](firmware/NOTICE.md)。
