> 事实来源：源码 + 一轮真机实测（2026-12-03，见下方"实测记录"）。未验证项已注明。

# VALIDATION — 分阶段验收清单

从零到"这台机器上的解锁可以信"的顺序流程。**每个阶段都有"通过判据"**，不满足就停在原地，
不要跳步。每一项同时给出**失败时看哪里**。

约定：

- 所有 dmesg 串都取自源码里真实存在的字符串；`<bdf>` 形如 `0000:3b:00.0`。
- 本清单**不含任何性能/功耗/带宽目标值**。
- 首次真机运行前务必读 [RISKS.md](RISKS.md)，尤其 R1、R5、R8。
- 每次只改一个变量（一个模块参数、一个固件版本、一个驱动版本）。

---

## 实测记录（2026-12-03）

**环境**：转成 A100 80GB PCIe 的 CMP 170HX ×2（`10de:20b5`），Debian 13，
内核 6.12.118+deb13-amd64，驱动 615.71.09（open kernel module），IOMMU 在 BIOS 关闭。

| 项 | 结果 | 证据 |
|---|---|---|
| 开机事务 | 通过 | `a100_unlock: unlocked`（两张卡） |
| FP64 | 写入到位（驱动侧未验证） | `feat.ss0=0x88888888`、`ss1=0x8`、`readout_1=0`；未记录驱动侧算力观测 |
| ECC 写入 | 通过（硬件层） | `ecc_ctrl=0x20000061`（bit0 MASTER_EN + bit6 SIDEBAND_EN），`hbm_ecc=1`，scrub 80 GiB |
| ECC 可见性 | **不可能** | InfoROM 无 EEN；`GPU_QUERY_ECC_STATUS` 对 GA100 是 STUB。保护照常工作 |
| HBM 温度（空闲） | 53–58 °C | 仅作热风险参考（不构成 ECC 错误观测），社区边界 90/93 °C |
| P2P | 写入到位（双向通路未验证） | 事务 `matched=1`、host 回读 `0x821030 == 0`；未跑多卡 P2P 通路测试 |
| 显存超频 | 通过 | NDIV 56→64，`pll_coeff=0x00014001`，`mclk_mhz=1728` |
| 空闲降频 | 通过（但无收益） | 30 s 后 `pll_coeff=0x00011401`（NDIV 20, 540 MHz） |
| `nvidia-smi` 反映真实频率 | **否** | 全程报 1512 MHz（R10a） |
| 长时间高负载稳定性 | **未验证** | — |

**结论**：四项里证据最硬的是**显存超频**（寄存器回读 + sysfs 一致）；FP64 与 P2P 只证明
**配置写进去了并回读匹配**，驱动侧/通路侧尚未观测；ECC 证明**配置写入成功且 scrub 跑完**，
但**没有可观测性**，纠错是否真的在发生无法验证。显存频率必须用 sysfs/寄存器判定，
不能用 `nvidia-smi`。这四条要分开看，不要合并成一句"全部验证通过"。

### 两个实测踩到的坑

1. **模块被装成 `.ko.xz`，内核拒绝加载**（R16a）。现象是 `dmesg` 里一条 `a100_unlock`
   都没有、`lsmod` 也没有，但机器看起来完全正常。手动 `insmod *.ko.xz` 报
   `Invalid parameters`，解压成 `.ko` 后正常。
2. **`0x900168` 等 PLM 地址在本卡读回全 F**（R7）。按"读不到=没权限"处理会让整个
   时钟层永久失败；实际同一张卡的 PLL/refresh/几何/ECC 寄存器都可读。

---

## 0. 前置体检（5 分钟，别跳过）

- [ ] `lspci -nd ::0302` 显示 `10de:20b5`
- [ ] 该卡的 DMA 直通，两种状态任一即可：
      (a) `cat /proc/cmdline` 含 `iommu=pt`；或
      (b) 该卡不在任何 IOMMU 组里——`ls /sys/bus/pci/devices/<bdf>/iommu` 不存在、
      `ls -d /sys/kernel/iommu_groups/*` 为空、`dmesg` 无 `DMAR`/`IVRS`。
      BIOS 里关掉 IOMMU 时 (b) 成立，命令行**不需要** `iommu=pt`（实测这台就是这样）。
      判据是"DMA 直通"，不是"命令行里必须有那个参数"（R5）
- [ ] Secure Boot 关闭：`mokutil --sb-state`（或已按你的环境签名）
- [ ] 记下目标机当前的 nvidia 驱动版本：`cat /proc/driver/nvidia/version`
      → **这不是"必须等于 610.43.03"**。610.43.03 只是本模块固件包的来源版本；
        目标机装哪个驱动由你决定，但**兼容性只验证过实测记录里的 615.71.09 那一组**，
        其它版本按未验证组合对待，把实际版本写进实验记录，出问题时它是第一个怀疑对象
- [ ] 固件四件齐全：`ls -l /usr/lib/firmware/a100-unlock/610.43.03/`
      → `gsp_tu10x.bin`、`gsp_boot_ga100.bin`、`gsp_boot_desc_ga100.bin`、`booter_load_ga100.bin`
      （`falcon_loader.bin` 存在但模块不用）
- [ ] modprobe drop-in 生效：`cat /etc/modprobe.d/a100-unlock.conf`
      → 有 `softdep nvidia pre: a100_unlock`；`options a100_unlock targets=…` 出厂是**注释掉的**，
        需要你按自己的 BDF 取消注释（或写内核命令行），否则模块保持 inert
- [ ] 模块在 initramfs 内：`lsinitrd | grep a100_unlock`（dracut）或
      `grep -r a100_unlock /var/tmp/initramfs*`／对应发行版手段
- [ ] **安装的是未压缩的 `.ko`**（不是 `.ko.xz`）：
      `ls /lib/modules/$(uname -r)/updates/dkms/a100_unlock.*`
      → 只有 `a100_unlock.ko`。压缩版在部分内核上会以 `Invalid parameters` 被静默拒绝，
        模块从未加载而机器看起来正常（R16a）

**通过判据**：以上全部成立。
**失败时看哪里**：`targets` 为空 → 模块什么都不做（R15）；ID 不对 → VBIOS/熔丝前提不成立（R15）；
固件缺失 → 重跑 `sudo ./packaging/install.sh`（R6）；initramfs 里没有 → 检查
`packaging/boot/` 下对应发行版的 drop-in 是否安装并**重建过 initramfs**（R16）。

---

## 1. 编译与加载

### 1a. 编译验证（开发机，无需显卡）

- [ ] `./scripts/build-in-docker.sh` 成功，产出 `build/kmod/a100_unlock.ko`
- [ ] `modinfo build/kmod/a100_unlock.ko` 列出 7 个参数
      （`targets`、`fma`、`sm_reconfig`、`ecc`、`p2p`、`a100_mclk_ndiv`、`a100_hbm_idle_ms`、`a100_hbm_idle_ndiv`）
      且 `firmware=` 含上述 4 个 blob

**通过判据**：产物存在、无编译警告级别的异常、参数与固件清单齐全。
**失败时看哪里**：`make check-kbuild` / `make check-dkms-version` 的报错；dkms 构建日志
`/var/lib/dkms/a100-unlock/*/build/make.log`。

### 1b. 真机安装

- [ ] `sudo ./packaging/install.sh --dry-run` 输出的六步动作符合预期
- [ ] `sudo ./packaging/install.sh` 成功
- [ ] **装完立刻确认文件真的在**：
      `ls -l /lib/modules/$(uname -r)/updates/dkms/ | grep a100_unlock`
      → 必须看到 `a100_unlock.ko`（不是 `.ko.xz`）。`dkms status` 说 installed
      **不算证据**：记录可以和文件系统脱节，之后每一步都不会报错（R16b）
- [ ] `lsinitramfs /boot/initrd.img-$(uname -r) | grep a100_unlock`
      → 必须能看到 `.../updates/dkms/a100_unlock.ko`（R16a）
- [ ] 重启后 `lsmod | grep a100_unlock` 有输出，且**时间戳早于 nvidia**（softdep 生效）

**通过判据**：模块在 initramfs 阶段就已加载；`dmesg` 出现 `a100_unlock: unlocked`。
**失败时看哪里**（按优先级）：

| dmesg 关键字 | 含义 |
|---------------|------|
| `a100_unlock: firmware load failed` | 固件缺失/版本不符（R6） |
| `a100_unlock: no targeted card present` | `targets` 为空（R15） |
| `a100_unlock: no supported card at` | device ID 不在 `cards[]`（R15） |
| `a100_unlock: already bound, left alone` | 加载顺序错了，nvidia 抢先（R16） |
| `a100_unlock: unlock failed` | 进入下面的阶段定位 |
| `a100_unlock: failure … error=… target=… value=… last_mmio=…` | 具体哪条寄存器写失败 |
| `a100_unlock: stage=handoff ret=` | 交还阶段的结果码，配合 `retained=` 一起看 |

---

## 2. 事务阶段推进（把 `unlock failed` 定位到某一步）

- [ ] 依次看到：`stage=claim` → `stage=layout` → `stage=dma` → `stage=gfw` → `stage=preos`
      → `stage=publish` → 逐条 `pass=…/…` → `stage=handover` → `stage=handoff` →
      `stage=resume-entry` → `a100_unlock: unlocked`
- [ ] `stage=fwsec` 在 GA100 上**早退**属正常
- [ ] 成功路径**不出现** `stage=flr`（FLR 只属于失败路径）

**通过判据**：走到 `unlocked` 且没有 `stage=flr`。
**失败时看哪里**：看最后一个 `stage=`：
`stage=dma`/`stage=preos` 失败 → 首先怀疑 `iommu=pt` 没生效（R5）；
`stage=gfw` 看 `wpr2=%#x:%#x`；`stage=preos` 看 `progress=`/`window=`；
`stage=handover` 看 `wpr2=`、`cmd=`、`devsta=`、`gsp_cpuctl=`、`chip=`；
出现 `firmware did not stop` 或 `handover refused` → 视为硬失败，**冷关机**后再试（R8/R9/R13）；
`resources retained=… quiesced=0` → 固件未静默，不要 rmmod（R9）。

---

## 3. FP64（`fma=1`，selector）

- [ ] 事务包含 selector 两条写（`0x82381c` / `0x823820`），无对应 `host write … wrote=… expected=… observed=…` 失配
- [ ] 驱动侧独立确认 FP64 不再降级（用你自己的基准/查询工具，不看本模块日志）

**通过判据**：**以驱动侧观测为准**——本模块只保证"写进去了并回读一致"，
不保证"驱动一定按它跑"。两条证据都成立才算通过。
**失败时看哪里**：`a100_unlock: privileged write target=0x82381c … matched=0` → selector 未生效，
检查 `fma` 参数与 privileged 表是否被 `0x823b00`/`0x8200fc`/`0x8200d8` 相关失败连带；
写全部命中但驱动侧仍是降级态 → 大概率是 GSP/RM 自己覆盖，参照 R3 的处理思路（本模块不重放）。

## 4. ECC（`ecc=2`，实测转换卡上必须用 2）

- [ ] `ecc=1` 启动：转换卡会得到 `ECC requested=disabled source=EEN absent` +
      `ECC skipped`，即板卡自述不要 ECC（InfoROM 无 EEN 对象）
- [ ] `ecc=2` 启动：依次出现
      `ECC silicon prerequisite met: subrevision=2 min=1` →
      `ECC forced although the board does not ask for it` → `hbm_ecc=1`
- [ ] scrub 完整走完（`stage=scrub bytes=0x1400000000 first=0x0 last=0x13fffff`，
      无 `timeout` / `coverage mismatch` / `register inaccessible`）
- [ ] 寄存器确认：`probe` 里 `top.ecc_ctrl = 0x20000061`（bit0 MASTER_EN、bit6 SIDEBAND_EN 都为 1）
- [ ] **不要用 `nvidia-smi` 判断 ECC**：它一定报 `N/A`，SRAM 计数器也是 `N/A`（R2）。
      这是 InfoROM 决定的，与 ECC 是否在跑无关（验证于 615.71.09，别的版本没测过）
- [ ] 记录空闲 HBM 温度：`nvidia-smi --query-gpu=temperature.memory`

**通过判据**：`hbm_ecc=1` + `sideband=1` + scrub 无异常 + `ecc_ctrl` 的 bit0/bit6 为 1。
ECC 的**可见性**不可得，这是 InfoROM 决定的，不是故障（R2）。

**为什么超频时必须留着 ECC（社区文档的结论）**：ECC 会捕获 93 °C 以上出现的静默边缘
单元 DED，且**不产生 Xid**；90 °C 以下杂散位噪声由 ECC 纠正，93 °C 以上出现真实错误，
与设定的频率无关。

**温度只能当热风险预防，不能当错误观测**：文档只给上述事实和 "keep the HBM cool"，
没给监控方法，也没公开那两个数字的测量条件。"看 `temperature.memory`、90 °C 警戒、
93 °C 以上停负载"是**本项目的推论**，用来避免把卡推到容易出错的温度；它**不能**告诉你
已经发生的单比特/双比特错误，也**不能**替代你对自己计算结果做的校验。边界值别当硬阈值。

**失败时看哪里**：
`ECC refused (...): the silicon/InfoROM prerequisite failed and ecc=2 cannot override it`
→ 硅片 subrevision < 1 或 InfoROM 读不出来，`ecc=2` 也救不了（R2）；
`a100_unlock: cannot read ECC request from InfoROM: %d` / `inforom read failed: error=… magic=… size=…`
→ InfoROM 读取本身失败；
`ecc stage=%s … valid=%u readout=%#x control=%#x hbm=%#x ltc=%u dram=%u sideband=%u hbm_ecc=%u`
→ 这条就是 ECC 判定现场：`readout` 对应 `0x823814`（bit15 LTC / bit16 DRAM），
`hbm_ecc` 对应 `0x9a1004` bit9，`sideband` 对应 `0x9a0470` bit6。

## 5. P2P（`p2p=1`）

- [ ] `dmesg | grep 'PCIe P2P mailbox permissions and read override enabled'` 命中
- [ ] 双向 P2P 通路在你自己的测试下工作（多卡机器上跑你惯用的 P2P 验证）

**通过判据**：**必须**看到那句成功日志——它是 host 侧回读 `0x821030 == 0` 的硬校验结果。
**失败时看哪里**：`a100_unlock: P2P secure-option read override failed` → 8 条写里有一条没落地，
或 trap 30 武装后仍读到非 0；此时模块已写 `0x122678 = 0` 拆 trap 并让整笔事务 `-EIO`（R14）。
用 `p2p=0` 先验通其它功能，再单独开 `p2p=1` 复现；对照 FEATURES §2 的顺序表逐条查
`host write … target=0x1224xx` 的失配行。

## 6. 内存时钟（`a100_mclk_ndiv`）

- [ ] `/sys/kernel/a100_unlock/` 与每卡子目录存在：
      `<pci_name>/{mclk_ndiv,mclk_mhz,status,probe}`
- [ ] 默认（`a100_mclk_ndiv=0`）下 `mclk_mhz` 就能读到启动频率且 `mclk_valid=1`
      → 实测 1512 MHz / NDIV 56。这一项曾经恒为 0，因为 profile capture 在
        per-instance PLM 读回全 F 时就退出了（R7）
- [ ] `echo 64 > …/mclk_ndiv` → `dmesg` 出现
      `HBM NDIV now 64 (1728MHz) coeff=0x00014001`，`mclk_mhz` 变 1728
- [ ] `echo 0 > …/mclk_ndiv` → `dmesg` 出现 `HBM clock restored to the boot-time profile`，
      `mclk_mhz` 回到 1512
- [ ] `echo 100 > …/mclk_ndiv` → 被拒，并有
      `a100_unlock: ignoring a100_mclk_ndiv=…, valid values are 30..80 or 0`
- [ ] 上调方向出现 `OVERCLOCK: HBM NDIV 56 -> 64 (1512MHz -> 1728MHz, stock 1512MHz)`
- [ ] `…/probe` 里的 `inst0.pll_coeff` 与 `mclk_mhz` 一致（寄存器级交叉验证）
- [ ] **`nvidia-smi` 不会跟着变**（始终 1512 MHz）——这是预期，不是失败（R10a）

**通过判据（关键）**：断言对象是 **`mclk_mhz`、`status` 和 `probe` 里的 `pll_coeff`**，
**不是** `mclk_ndiv`（读回的是目标值，R10），**也不是 `nvidia-smi`**（RM 的显存频率是固定
报告值，R10a）。`mclk_mhz` 应等于 `27 MHz × NDIV / MDIV / PLDIV`；实测本卡 MDIV=PLDIV=1。
**失败时看哪里**：
`mclk_ndiv` 变了而 `mclk_mhz` 不动 → 先看 `status` 是否 `mclk_blocked`，再看 `probe` 里
`inst0.pll_coeff` 有没有跟着变（没变 = COEFF 写被丢弃 → R7 的门没开）；
`runtime layer did not attach` / `runtime layer unavailable (%d), clock and idle knobs disabled`
→ 运行期层没起来，检查 `runtime layer ready` 是否出现过；
长时间不过门 → 六道门之一（nvidia 未绑定 / 非 D0 / MEMORY 位丢失 / `0x118234` 低字节≠`0xff` /
`0x111240 & 7` 不在 `{3,5}` / 非 runtime-active）。
不要在 30..80 内盲扫到边界（R12，无 VCO 校验）。

## 7. HBM idle governor（`a100_hbm_idle_ms` / `a100_hbm_idle_ndiv`，默认关）

- [ ] 默认 `a100_hbm_idle_ms=0`：governor 不运行，`status` 里 `idle=0`，频率不下降
- [ ] 显式开启：`echo 30000 > /sys/module/a100_unlock/parameters/a100_hbm_idle_ms`
      → 空闲 30 s 后 `mclk_mhz` 降到 NDIV 20（540 MHz），`probe` 里 `pll_coeff=0x00011401`，
        `refresh` 间隔从 `0x30` 变成 `0x180`
- [ ] 产生 HBM 流量后，`mclk_mhz` 在轮询（20 ms）内回到 busy 频率
- [ ] `echo 0` → 下一轮慢轮询内（≤1 s，且要求设备可访问）恢复 busy 并停止采样；
      注意这不是同步动作，写参数本身不触发一次转换

**通过判据**：功能上双向可见；但**默认不开**。A100 的 HBM 不会随频率降压，降频省不到电，
只多出两次停/启帧缓冲（见 `main.c` 里 `a100_hbm_idle_ms` 的说明）。
**失败时看哪里**：`dmesg | grep 'activity counter coverage missing'` ——
命中就说明 PMU 计数器覆盖凑不齐（必需 `{0x00380081, 0x00700000, 0x00000007}`），
governor **永久判 busy**、idle 永不生效（R11）。这时保持默认关闭即可，
不要靠调小 `idle_ms` 去逼它，也不要去改 `0x10b*` 计数器。
若日志全无，先确认运行期层 attach（§6）与 `a100_hbm_idle_ms` 当前值。

## 8. 稳定性（长时间与压力）

- [ ] 24 小时负载下 `dmesg` 无新增 `a100_unlock:` 错误行（尤其 `failure`、`unlock failed`、
      `scrub … timeout`、`mclk_blocked`）
- [ ] 运行期层没有反复重启：`runtime layer ready` 只出现一次，`runtime layer stopped` 不应出现
- [ ] ECC 错误计数（驱动侧口径）保持在你可接受的水位（判据由你的用例定义，本文不给数字）

**通过判据**：无新增错误行、运行期层稳定、无 ECC 错误增长。
**失败时看哪里**：
`a100_unlock: runtime layer stopped` → 设备被解绑或掉出 D0，查 PCIe/供电与 `pcieport` AER；
`optional privileged write … readable=0` 属正常噪声，可忽略；
任何 `ecc stage=…` 复现 → 回 §4；
`host write … wrote=… expected=… observed=…` → 该位被别人改回，找并发写者。

## 9. S3 / 挂起恢复

- [ ] `systemctl suspend` → 唤醒
- [ ] 唤醒后 `dmesg | tail` 检查运行期层状态
- [ ] 唤醒后重读 `mclk_mhz` / `status`，确认 NDIV 覆盖是否仍生效

**通过判据（现实）**：唤醒后系统正常可用即算通过第一步；
"NDIV 覆盖仍生效"**不作为**通过条件——这条路径本身未证实（R4）。
**失败时看哪里**：`a100_unlock: runtime layer stopped`、或 gate 长期不过
（`0x118234` 低字节 ≠ `0xff`、`0x111240 & 7 ∉ {3,5}`）→ 说明 S3 后拿不到重新解锁窗口。
处理：`remove` + `rescan` 重绑，或重启；生产上把 S3 当不支持（R4）。
注意：**S3 之后不会重放 SEC2 事务**。唤醒时 `PM_POST_SUSPEND` 只把该卡标成
`resume_lost=1` 并打一条一次性告警，不写任何寄存器；要重新应用只能冷启动
（或由你在外部明确 rebind）。

## 10. 回滚

- [ ] `sudo ./packaging/remove.sh` 成功
- [ ] `/etc/modprobe.d/a100-unlock.conf` 已消失；重建 initramfs 后 `lsinitrd | grep a100_unlock` 为空
- [ ] 重启后 `lsmod | grep a100_unlock` 为空，nvidia 正常加载、机器正常可用
- [ ] 回到"未解锁"状态后，工作负载仍能正常跑（说明系统不依赖解锁）

**通过判据**：模块不再加载、initramfs 干净、机器完全正常。
**失败时看哪里**：
`rmmod` 报 in use 且 `resources retained=… quiesced=0` → 上次事务留下未静默的固件，
**不要**强删，直接冷关机后再执行回滚（R9/R8）；
initramfs 里仍有模块 → 对应发行版的 drop-in 未被 remove.sh 清掉，或忘了重建 initramfs（R16）；
本模块不改 VBIOS、不改熔丝、不改 bootloader，所以**断电就是最终退路**：寄存器状态随
掉电清掉，卡回到未解锁状态，不需要刷回任何东西。

---

## 附：dmesg 关键字速查（全部为源码中真实存在的串）

| 串 | 出现处 / 含义 |
|----|----------------|
| `a100_unlock: unlocked` | 事务成功收尾 |
| `a100_unlock: unlock failed` | 事务失败收尾 |
| `a100_unlock: firmware load failed` | 固件缺失/版本不符（R6） |
| `a100_unlock: PCIe P2P mailbox permissions and read override enabled` | P2P host 回读校验通过 |
| `a100_unlock: P2P secure-option read override failed` | `0x821030` 回读非 0 → 拆 trap → 整笔 `-EIO`（R14） |
| `a100_unlock: ECC skipped` | 板卡未要求 ECC（R2） |
| `a100_unlock: HBM NDIV now` | NDIV 已下发 |
| `a100_unlock: HBM clock restored to the boot-time profile` | `mclk_ndiv=0`，恢复启动 profile |
| `a100_unlock: OVERCLOCK:` | 目标 NDIV 高于 boot-time NDIV |
| `a100_unlock: activity counter coverage missing` | PMU 覆盖不足 → idle 永不生效（R11） |
| `a100_unlock: handover refused` | 交接被拒（R13，冷启动后再试） |
| `a100_unlock: firmware did not stop` | 固件未静默 → 保留 DMA + 模块钉住（R9） |
| `a100_unlock: stage=handoff ret=` | 交还阶段结果码，配合 `retained=` / `cleanup=` |
| `a100_unlock: already bound, left alone` | nvidia 抢先绑定（R16） |
| `a100_unlock: no targeted card present` | `targets` 为空 |
| `a100_unlock: no supported card at` | device ID 不在 `cards[]`（R15） |
| `a100_unlock: runtime layer ready (…)` | 运行期层 attach |
| `a100_unlock: runtime layer did not attach` / `runtime layer unavailable` | mclk / idle 旋钮禁用（§6） |
| `a100_unlock: resources retained=` | 资源保留决策（R9） |
| `a100_unlock: failure … error=… last_mmio=` | 精确到单条寄存器写（R13） |
