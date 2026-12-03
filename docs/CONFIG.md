> 事实来源：`packaging/a100-config` 与 `packaging/lib/a100-common.sh` 的源码，加上
> `packaging/tests/test-a100-config.sh` 的 19 个 case（全在 `A100_ROOT` 假根目录里跑，
> `update-grub`/`lspci` 都是桩）。**这一版 CLI 还没有在目标机上跑过**：目标机上验证过的
> 是 Debian 13 + GRUB + 驱动 615.71.09 那一组，而且是上一版安装流程。装机后该跑什么、
> 期望看到什么，见 [VALIDATION.md](VALIDATION.md#11-配置-cli-的验证)。

# CONFIG — 宿主侧配置 CLI `a100-config`

**一句话**：它只管一件事——把"你想要什么"写进
`/etc/default/a100-unlock`，再把它变成 `/etc/default/grub` 里的
`a100_unlock.*` 内核命令行参数，然后核对这件事是否真的发生了。

**它不管**（这些是 [`packaging/install.sh`](../packaging/install.sh) 或别的东西的职责）：

| 不管的事 | 谁负责 |
|---|---|
| 固件的下载、解包、校验、放置 | `install.sh` 第 3 步（`firmware/*.py`） |
| 内核模块的编译与 dkms 安装 | `install.sh` 第 1、2 步 + dkms |
| NVIDIA 驱动装哪个版本 | 你自己（本模块不读也不校验它，见 RISKS R6） |
| 加载 / 卸载 / 绑定驱动 | 都不做：它不 `modprobe`、不 `rmmod`、不 rebind |
| `/etc/modprobe.d/a100-unlock.conf` | **不碰**。那是另一条下发通道，本工具只在 `status`/`verify` 里报告它还活着 |

它是 `/usr/sbin/a100-config`，配套共享库 `/usr/share/a100-unlock/lib/a100-common.sh`，
两者由 `make install-config` 落地、由 `install.sh` 第 5 步安装、由 `remove.sh` 第 4 步删除。
需要 bash 4.4+；`set` / `unset` / `apply` 需要 root，`status` / `verify` / `doctor` 只读、
不需要 root。

---

## 1. 命令

| 命令 | 一句话 | 真实示例 |
|------|--------|----------|
| `status` | 四列并排：配置文件里写的、本次启动带的、硬件侧读回的、三者是否一致 | `sudo a100-config status` |
| `set` | 改开关：冷启动键只写配置文件，运行期键同时立刻写 sysfs | `sudo a100-config set --preset unlocked --targets detect` |
| `unset` | 让某个键回到"跟随模块默认"（= 从配置文件里删掉它） | `sudo a100-config unset A100_UNLOCK_ECC` |
| `apply` | 把配置文件推入引导器：备份 → 原子写 → `update-grub` → 回读校验 | `sudo a100-config apply --dry-run` |
| `verify` | 开机自检：这次开机到底发生了没有 | `sudo a100-config verify` |
| `doctor` | 环境诊断：这台机器是不是按本工具预期的样子接好的 | `sudo a100-config doctor` |
| `help` / `version` | 用法 / 版本（`--version` 连库路径一起报） | `a100-config version` |

### `set` 的选项

| 选项 | 取值 | 落到哪个键 |
|---|---|---|
| `--fma` | `on` / `off` / `default` | `A100_UNLOCK_FMA` |
| `--sm-reconfig` | `on` / `off` / `default` | `A100_UNLOCK_SM_RECONFIG` |
| `--p2p` | `on` / `off` / `default` | `A100_UNLOCK_P2P` |
| `--ecc` | `off` / `auto` / `force` / `default` | `A100_UNLOCK_ECC` |
| `--target <BDF\|vendor:device>` | 完整地址 `0000:41:00.0` 或 `10de:20b5`；**可重复，每次替换整个清单** | `A100_UNLOCK_TARGETS` |
| `--targets detect` | 用 `lspci -Dn` 扫 `10de:20b5`，写入完整 BDF 清单 | 同上 |
| `--targets clear` | 删掉键（模块加载了也不点名任何卡，inert） | 同上 |
| `--mclk <MHz>` | MHz 整数，`27 × NDIV`，NDIV ∈ 30..80（≈ 810..2160） | `A100_UNLOCK_MCLK_MHZ` |
| `--hbm-idle <ms>` | 毫秒，0 = 关掉 governor | `A100_UNLOCK_HBM_IDLE_MS` |
| `--hbm-idle-ndiv <n>` | NDIV，1..80 | `A100_UNLOCK_HBM_IDLE_NDIV` |
| `--preset unlocked` | `fma=on sm_reconfig=on p2p=on ecc=force` | 那四个键 |
| `--once` | 配合上面三个运行期键：只写 sysfs，不落盘 | 不写文件 |
| `--dry-run` | 打印会做什么，既不写文件也不写 sysfs | — |

几条真实行为，值得先知道：

- **`--preset unlocked` 故意不含显存频率和空闲降频**。这两个是实验档位
  （见 [FEATURES.md §5](FEATURES.md#5-运行期hbm-内存时钟与-idle-governor) 与
  [RISKS.md R12](RISKS.md#r12--无-vco-校验ndiv-只有-3080-钳位)），必须显式写
  `--mclk` / `--hbm-idle` 才会被打开。
- **`--once` 只能和运行期三个键一起用**：跟冷启动键同时出现会被拒
  （`--once applies to the runtime knobs only`），因为它压根不写配置文件。
- **值 `default` = 删键**，语义是"回到模块自己的默认"；`--mclk default` 还会顺手把
  sysfs 里的运行期值写回模块默认（`0` = 跟着启动 profile 走）。
- **`unset` 只动配置文件**，不回退已经写进 sysfs 的运行期值——要复位它用
  `set --mclk default`，不是 `unset`。
- 一次 `set` 里同一个键给两次值、或 `--target` 与 `--targets` 混用，都在写任何东西之前报错。

### `--targets detect` 为什么只给完整 BDF

它跑 `lspci -Dn`，只匹配 device id `10de:20b5`，输出**排序去重后的完整地址**：

```text
    检测到 2 张 10de:20b5：0000:41:00.0,0000:81:00.0
```

不用 `10de:20b5` 这种 device id 通配，是因为通配的含义是"所有这张 ID 的卡都解锁"：
今天插两张、明天插第三张，第三张会被**静默**一起解锁。完整地址是"一个槽位"的写法。
`--target` 仍然接受 `vendor:device`（模块的 parser 两种都吃），只是别指望 `detect` 替你选它。
两种兜底情况都是**硬失败**，不会写一个空清单进去：

- 扫到 0 张 → `no 10de:20b5 card found with 'lspci -Dn'; refusing to write an empty target list`
- 没有 `lspci` → `'lspci -Dn' is unavailable here, so nothing could be detected`

### `status` 的列与状态

`配置值` 来自 `/etc/default/a100-unlock`，`本次启动` 来自 `/proc/cmdline`，
`硬件/读回` 来自模块自己的 sysfs 属性与 `dmesg`，`状态` 是三者比对出来的结论。
**读不到的字段一律打 `—`，绝不编一个数**：SM-RECONFIG 那行永远是 `—`，因为
没有任何寄存器回读路径（见 [FEATURES.md §4](FEATURES.md#4-privileged-plm-表与交接无条件)）。

| 状态列 | 含义 | 下一步 |
|---|---|---|
| `✓ 默认` | 配置里没有这个键，本次启动也没带 | 无需动作 |
| `✓` | 配置与本次启动一致 | 无需动作 |
| `⚠ 配置已改，未 apply` | 文件改了，引导器还不知道 | `a100-config apply` |
| `⚠ 已 apply，待重启` | 引导器已经带上了，本次启动还没带 | 完整断电重启 |
| `⚠ 本次启动带参数，配置里没有` | 有人手工往引导器里塞过，或配置文件被删过 | 想留就 `set` 回来，想删就 `apply` |
| `⚠ 运行期值(x)与配置(y)不一致` | 运行期键被 `--once` 或手工 sysfs 改过 | 再 `set` 一次，或接受当前值 |
| `⚠ 模块未加载，待下次启动` | 运行期键无处可写 | 先解决模块没加载这件事（RISKS R16） |

---

## 2. 配置文件

唯一事实来源是 `/etc/default/a100-unlock`，shell 赋值格式，键前缀 `A100_UNLOCK_`。
首次由 `set` 创建，头部注释是本工具写的：

```sh
# a100-unlock host configuration, managed by a100-config.
# An absent key follows the module default; 'a100-config unset <KEY>'
# puts a key back to that state. These values reach the module through
# the kernel command line: 'a100-config apply' writes /etc/default/grub.
A100_UNLOCK_TARGETS=0000:41:00.0,0000:81:00.0
A100_UNLOCK_FMA=on
A100_UNLOCK_SM_RECONFIG=on
A100_UNLOCK_P2P=on
A100_UNLOCK_ECC=force
A100_UNLOCK_MCLK_MHZ=1728
```

写文件走临时文件 + `mv` 原子替换，权限 `0644`，保留原有属主。

**缺键 = 跟随模块默认**：文件里不出现的键**不产生任何 token**，模块用
自己 `module_param` 里的默认值。本工具从不把默认值回填进文件——所以"文件里没有这行"和
"文件里写了模块默认值"效果相同，但只有前者是干净的表达。想回到这个状态用
`unset` 或 `--<选项> default`，不要手工写一个自认为默认的数。

**手工编辑的边界**：你可以直接编辑这个文件，但它会被严格校验——未知键、非 `KEY=value`
的行、越界的值，任何读它的命令（`status`/`apply`/`verify`）都会**直接报错退出**，
带行号和可接受值提示。这不是不方便，这是它的目的：**一个拼错的键永远进不到引导器**。
带引号的值（`A100_UNLOCK_FMA="on"`）会被容忍并去掉引号；同一个键写两次会警告并取最后一次。

### 键 ↔ 内核命令行映射

| 配置键 | 允许值 | 生成的 token | 模块参数 |
|---|---|---|---|
| `A100_UNLOCK_TARGETS` | 逗号分隔的 PCI 地址或 `vendor:device` | `a100_unlock.targets=0000:41:00.0,0000:81:00.0` | `targets` |
| `A100_UNLOCK_FMA` | `on` / `off` | `a100_unlock.fma=1` / `=0` | `fma` |
| `A100_UNLOCK_SM_RECONFIG` | `on` / `off` | `a100_unlock.sm_reconfig=1` / `=0` | `sm_reconfig` |
| `A100_UNLOCK_P2P` | `on` / `off` | `a100_unlock.p2p=1` / `=0` | `p2p` |
| `A100_UNLOCK_ECC` | `off` / `auto` / `force` | `a100_unlock.ecc=0` / `=1` / `=2` | `ecc` |
| `A100_UNLOCK_MCLK_MHZ` | MHz 整数（NDIV 30..80） | `a100_unlock.a100_mclk_ndiv=64` | `a100_mclk_ndiv` |
| `A100_UNLOCK_HBM_IDLE_MS` | 毫秒，0..86400000 | `a100_unlock.a100_hbm_idle_ms=30000` | `a100_hbm_idle_ms` |
| `A100_UNLOCK_HBM_IDLE_NDIV` | NDIV，1..80 | `a100_unlock.a100_hbm_idle_ndiv=20` | `a100_hbm_idle_ndiv` |

注意 `MCLK_MHZ` 这一行的两侧单位不同：**文件里是 MHz，命令行里是 NDIV**（模块参数本身就是
NDIV）。换算按 `MHz = 27 × NDIV / MDIV / PLDIV`，MDIV=PLDIV=1。`--mclk 1728` → NDIV 64；
`--mclk 1700` 会被接受但警告"NDIV 只有 27 MHz 一档，实际编程 1701 MHz（NDIV 63）"。

---

## 3. 生效语义：三层，别混

这是这张表最容易踩空的地方——`set` 成功退出**不代表**任何东西已经生效。

| 层 | 谁改它 | 改完的实际状态 | 何时生效 |
|---|---|---|---|
| ① 配置文件<br>`/etc/default/a100-unlock` | `set` / `unset` | 只是"你的意图" | **不生效**，谁也没读它 |
| ② 引导器<br>`/etc/default/grub` + `update-grub` | `apply` | 参数进了生成的引导配置 | **要重启**才进内核命令行 |
| ③ 内核命令行<br>`/proc/cmdline` | 内核在启动时读② | 模块 init 时读一次 | 冷启动开关**到此为止**，改不了 |

- **冷启动的四个键**（`fma`、`sm_reconfig`、`ecc`、`p2p`，加上本来就是只读的
  `targets`）走 ①→②→③，最后必须一次**完整断电**重启。为什么不能只是 `reboot`：
  PLM 覆盖只在卡还处于 nvidia 冷启动前的状态时才被接受（[RISKS.md R10](RISKS.md)、
  R8 同理）。
- **运行期的三个键**（`a100_mclk_ndiv`、`a100_hbm_idle_ms`、`a100_hbm_idle_ndiv`）是例外：
  `set` 会**立刻**写 `/sys/module/a100_unlock/parameters/` 并落盘，不需要 apply 也不需要
  重启；加 `--once` 则只写 sysfs、不落盘，重启后回到配置文件的状态。
  模块没加载时 sysfs 文件不存在：持久化改动只是警告（下次启动生效），
  `--once` 直接报错（没有东西可写）。
- `apply` **不会**推送运行期值之外的东西：它把配置文件里的全部键变成 token 写进
  引导器（包括运行期三个，作为开机初值），但**它不写 sysfs**。运行期生效永远是 `set` 的事。

---

## 4. `apply`：它敢做什么，不敢做什么

### 后端支持范围（先说结论：只有一种）

`apply` 只在同时满足这三条时才动手：**有 `/etc/default/grub`** + **有 `update-grub`** +
**没有 `grub2-mkconfig`、也没有 systemd-boot 条目**。前两条缺一条、或者后两条出现任何一条，
它就拒绝执行并退出非零，列出它探测到了什么，然后打印手工做法（与 `install.sh` 第 7 步
的指引是同一段文字）。

| 环境 | `apply` 的行为 |
|---|---|
| Debian / Ubuntu 的 GRUB（`/etc/default/grub` + `update-grub`） | 干活 |
| Fedora / RHEL（装了 `grub2-mkconfig`） | **拒绝**（探测到就拒绝，即使 `update-grub` 也在） |
| systemd-boot（`/boot/loader/entries/*.conf` 存在） | **拒绝** |
| 没有 `/etc/default/grub` 或没有 `update-grub` | **拒绝** |

拒绝不是失败，是它的设计意图：**猜引导器是让机器变砖的方式**。配置文件照样可以先写好，
它拒绝时会提示"等引导器就位后再跑 apply"。`doctor` 会把这件事在装机阶段就告诉你。

### 安全机制（按发生顺序）

1. **先读再写**：`cfg_load` 校验配置文件，任何非法值都在这一步终止，一个字节都不写。
2. **给 diff**：打印 `GRUB_CMDLINE_LINUX` 的 before/after，以及新增与被剔除的
   `a100_unlock.*` token。
3. **要批准**：把 before/after、备份路径、将要执行的命令再念一遍，然后问
   `写错会导致下次无法启动。确认执行？[y/N]`。`--yes` 跳过提问；
   **stdin 不是终端又没有 `--yes` 时它拒绝执行**（`not a terminal; pass --yes`）而不是挂住。
   `--dry-run` 停在第 2 步之后，既不写也不问。
4. **写前备份**：`/var/backups/a100-unlock/grub.<UTC 时间戳>`，时间戳命名 + 撞名加后缀，
   **永不覆盖旧备份**。备份失败就不改文件（拒绝在无备份的前提下动引导器）。
5. **原子写**：临时文件 + `chmod` 原权限 + `chown` 原属主 + `mv -f`。半写的
   `/etc/default/grub` 就是一台开不了机的机器。
6. **跑 `update-grub`**：失败 → 恢复备份并再生成一次，退出非零。
7. **回读校验（反变砖检查）**：核对的对象是**生成物** `/boot/grub/grub.cfg`，
   不是它自己刚写的那个文件——因为真正决定能否启动的是生成物。凡是配置要求的
   `a100_unlock.*` 参数缺失或值不对，就恢复备份、再跑一次 `update-grub`，然后非零退出。
   生成物里出现**不属于本工具**的 `a100_unlock.*` token（例如来自
   `/etc/grub.d/40_custom`）只警告、不回滚——别人的东西，不该跟它反复争抢。
8. **和本次启动对比**：报告这些参数在当前 `/proc/cmdline` 里看到没有，没看到就提醒
   需要重启，并让你跑 `verify`。

备份目录不会被自动清理，它只是留给你。**这份备份不是回滚工具**：本 CLI 没有
`rollback` 子命令，恢复它得你自己 `cp` 回去再 `update-grub`。

### 它写 `/etc/default/grub` 的规则

- 只写一个变量：`GRUB_CMDLINE_LINUX`。这是唯一的下发通道。
- 所有权标记是**前缀**：凡是以 `a100_unlock.` 开头的 token 都是它的，其余 token
  原样保留、顺序不变。没有 BEGIN/END 注释块，也没有自己的段落。
- 如果这些 token 出现在 `GRUB_CMDLINE_LINUX_DEFAULT` 里，`apply` 会**删掉它们**
  （并在 diff 里点名）并提示——`status` 也会在下表之前先警告这件事。
- 配置文件里已经不要求的 `a100_unlock.*` token，`apply` 会剔除（这就是 `unset` 之后
  `apply` 的效果）。
- 配置文件为空 → 结果就是"清除所有本工具的参数"，模块回到全默认 + inert。
- 如果 `GRUB_CMDLINE_LINUX` 那一行是本工具不敢自动改的写法（复杂的 shell 引号/续行），
  它**拒绝改写**并让你手工删，而不是猜。

---

## 5. 常见误用与后果

| 这么干了 | 实际后果 | 正确做法 |
|---|---|---|
| 改完 `/etc/default/a100-unlock`（或手工编辑它）就重启 | **什么都不变**：配置文件没有任何人读，它只是 `apply` 的输入 | `set` 之后 `apply`，再冷启动 |
| `apply` 之后只 `reboot` | 引导配置带上了参数，但 PLM 覆盖可能不被接受，看起来"设了没用" | 冷启动开关用**完整断电**重启（R10/R8） |
| 手工往 `/etc/default/grub` 里写 `a100_unlock.*` | 下一次 `apply` 把它们**全部剔除**——前缀是本工具的所有权标记，这是设计不是 bug（[RISKS.md R18](RISKS.md)） | 用 `set` 表达意图，或 `unset` 让它消失 |
| `echo 1 > /sys/module/a100_unlock/parameters/fma` | `Permission denied`：冷启动那四个参数在 sysfs 上是**只读 0444**（`targets` 一直是） | `a100-config set --fma on` + `apply` + 冷启动 |
| 用 `a100-config` 改显存频率，然后期待重启后还在 | 在的——但前提是**没用 `--once`**。`--once` 就是"只活这一次" | 长期值用 `set --mclk <MHz>`，临时试验才用 `--once` |
| 想让某个运行期键回到默认，于是 `unset` | 配置文件里删了，sysfs 里的当前值**不动** | `set --mclk default`（会同时写回 sysfs） |
| 同时用 `/etc/modprobe.d/a100-unlock.conf` 的 `options` 行和本工具 | 两条独立通道，参数**叠加**，最终值取决于内核解析顺序。`status`/`verify`/`doctor` 会警告，但不会替你删 | 只选一条；用本工具就把那行注释回去 |
| 非交互脚本里 `a100-config apply` 不加 `--yes` | 拒绝执行（不是挂住），退出非零 | 先 `--dry-run` 看清 diff，再加 `--yes` |

---

## 6. 卸载时怎么清干净

`sudo ./packaging/remove.sh` 自己负责这件事，不需要你先跑 `a100-config`：

1. **第 3 步**：从 `/etc/default/grub` 的两个受管变量里剥离所有 `a100_unlock.*`
   token，并重新生成引导配置——走的是和 `apply` 同一套库函数、同一套
   备份 + 回读校验 + 失败回滚。剥离后若发现生成物里还剩 `a100_unlock.*`，会恢复备份并报错。
2. **第 4 步**：删 `/usr/sbin/a100-config`、`/usr/share/a100-unlock/lib/a100-common.sh`
   和 `/etc/default/a100-unlock`。`--keep-config` 保留配置文件（打算重装、或想留下
   "当时到底开了什么"的记录）。

两个降级情形值得知道：

- 剥离也只支持"有 `/etc/default/grub` 且有 `update-grub`"这一种后端；后端不认识时它
  **只警告不中断卸载**，并告诉你要手工删哪些 token、手工重跑哪个命令。
- 共享库缺失（比如你先手工删过 `/usr/share/a100-unlock/`）时同样降级为警告，卸载继续；
  此时 token 一定还在 `/etc/default/grub` 里，按提示手工清理。

`iommu=pt` 不会被删——它从来不是本项目的参数。

---

## 7. 这一版的验证状态

- **CLI 本身：只跑过假根目录里的打包测试**（`bash packaging/tests/test-a100-config.sh`，
  19 个 case；`update-grub` 与 `lspci` 是桩，`A100_ROOT` 指着一棵 `mktemp -d` 出来的树）。
  覆盖到的关键行为：preset 只写四个冷启动键、`--dry-run` 什么都不写、`apply` 保留用户
  自己的参数、幂等、剔除配置文件不再要求的 token、无后端/多后端时拒绝、非 tty 且无 `--yes`
  时拒绝、非法值写盘前被拒、`detect` 只写完整 BDF、`status` 报"待重启"、运行期键立刻落
  sysfs 并遵守 `--once`、回读不符时恢复备份、外来 token 只警告、`verify`/`doctor`
  给结论而不是命令转储。
- **没有覆盖**：真实的 `update-grub`、真实 GRUB 生成物、真实 sysfs 权限、真实 `lspci`、
  交互式确认提问本身（stdin 用文件喂，永远不像 tty）。
- **只在 Debian 13 + GRUB + 0402 驱动 615.71.09 这一组上验证过整套流程**，
  而且是加装 CLI 之前的那一版安装流程。别的发行版、别的引导器、别的驱动版本
  都按未验证对待——这也是 `apply` 只认一种后端的原因。

想在没有 root、也没有显卡的机器上看它到底会做什么：

```sh
A100_ROOT=/tmp/fakeroot packaging/a100-config apply --dry-run   # 全部路径都落在假根目录里
```

`A100_ROOT` 是本工具所有路径的公共前缀，专门为此而设计；带不带它，`apply` 的后端探测
规则一样生效（假根目录里通常没有 `update-grub`，于是拒绝）。

---

相关文档：[README.md](../README.md)（怎么装）·
[VALIDATION.md](VALIDATION.md#11-配置-cli-的验证)（装机后跑什么、判据）·
[RISKS.md R17–R20](RISKS.md)（自动改引导器、引导器所有权、sysfs 只读、配置漂移）·
[FEATURES.md](FEATURES.md)（这些参数各自写了什么寄存器）
