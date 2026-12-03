> Source of truth: the code in `packaging/a100-config` and
> `packaging/lib/a100-common.sh`, plus the 20 cases in
> `packaging/tests/test-a100-config.sh` (all run inside an `A100_ROOT` fake root,
> with `update-grub` and `lspci` stubbed out). The CLI has since been deployed
> and exercised on the reference machine (Debian 13 + GRUB + driver 615.71.09):
> `set`, `apply`, `verify`, `status` and `doctor` all ran for real, and the
> read-only sysfs permissions were confirmed after a cold boot. What to run
> after installing, and what to expect, is in
> [VALIDATION.md §11](VALIDATION.md).

# CONFIG — the host-side configuration CLI `a100-config`

**In one sentence**: it does one job — writes what you want into
`/etc/default/a100-unlock`, turns that into `a100_unlock.*` kernel command line
parameters in `/etc/default/grub`, and then checks whether that actually
happened.

**What it does not do** (those belong to [`packaging/install.sh`](../packaging/install.sh)
or to something else):

| Not its job | Who owns it |
|---|---|
| Downloading, unpacking, verifying or placing firmware | `install.sh` step 3 (`firmware/*.py`) |
| Compiling the module and installing it under dkms | `install.sh` steps 1 and 2, plus dkms |
| Which NVIDIA driver version is installed | You (this module neither reads nor checks it, see RISKS R6) |
| Loading, unloading or binding the driver | None of it: no `modprobe`, no `rmmod`, no rebind |
| `/etc/modprobe.d/a100-unlock.conf` | **Untouched.** That is the other parameter channel; this tool only reports in `status`/`verify` that it is still alive |

It lives at `/usr/sbin/a100-config` with a shared library at
`/usr/share/a100-unlock/lib/a100-common.sh`. Both are installed by
`make install-config`, wired in as step 5 of `install.sh`, and removed as step 4
of `remove.sh`. It needs bash 4.4+. `set`, `unset` and `apply` need root;
`status`, `verify` and `doctor` are read-only and do not — but the CLI lives in
`/usr/sbin`, which is not on a normal user's `PATH`, so in practice call it as
`sudo a100-config ...` or `/usr/sbin/a100-config ...`.

---

## 1. Commands

| Command | In one sentence | Real example |
|---|---|---|
| `status` | One row per switch, four data columns: what the config says, what this boot got, what the module reads back, and whether they agree | `sudo a100-config status` |
| `set` | Change switches: cold-boot keys go to the config file only, runtime keys also land in sysfs immediately | `sudo a100-config set --preset unlocked --targets detect` |
| `unset` | Put a key back to "follow the module default" (= delete it from the config file) | `sudo a100-config unset A100_UNLOCK_ECC` |
| `apply` | Push the config into the bootloader: back up → atomic write → `update-grub` → readback check | `sudo a100-config apply --dry-run` |
| `verify` | Boot self-check: did this boot actually do what was asked | `sudo a100-config verify` |
| `doctor` | Environment check: is this machine wired up the way this tool expects | `sudo a100-config doctor` |
| `help` / `version` | Usage / version (`--version` also prints the library path) | `a100-config version` |

### `set` options

| Option | Values | Lands in |
|---|---|---|
| `--fma` | `on` / `off` / `default` | `A100_UNLOCK_FMA` |
| `--sm-reconfig` | `on` / `off` / `default` | `A100_UNLOCK_SM_RECONFIG` |
| `--p2p` | `on` / `off` / `default` | `A100_UNLOCK_P2P` |
| `--ecc` | `off` / `auto` / `force` / `default` | `A100_UNLOCK_ECC` |
| `--target <BDF\|vendor:device>` | full address `0000:41:00.0` or `10de:20b5`; **repeatable, each one replaces the whole list** | `A100_UNLOCK_TARGETS` |
| `--targets detect` | scans `10de:20b5` with `lspci -Dn` and writes the full BDF list | same |
| `--targets clear` | deletes the key (the module stays inert even when loaded) | same |
| `--mclk <MHz>` | integer MHz, `27 × NDIV`, NDIV in 30..80 (≈ 810..2160) | `A100_UNLOCK_MCLK_MHZ` |
| `--hbm-idle <ms>` | milliseconds, 0 = governor off | `A100_UNLOCK_HBM_IDLE_MS` |
| `--hbm-idle-ndiv <n>` | NDIV, 1..80 | `A100_UNLOCK_HBM_IDLE_NDIV` |
| `--preset unlocked` | `fma=on sm_reconfig=on p2p=on ecc=force` | those four keys |
| `--once` | with the three runtime keys: write sysfs only, persist nothing | no file |
| `--dry-run` | print what it would do, write neither the file nor sysfs | — |

A few real behaviours worth knowing up front:

- **`--preset unlocked` deliberately leaves out the memory clock and the idle
  governor.** Those are experimental (see [FEATURES.md §5](FEATURES.md)
  and [RISKS.md R12](RISKS.md)),
  so you have to ask for them with `--mclk` / `--hbm-idle`.
- **`--once` only combines with the three runtime keys.** Next to a cold-boot key
  it is rejected (`--once applies to the runtime knobs only`), because it does
  not write the config file at all.
- **The value `default` means "delete the key"**, i.e. "back to the module's own
  default". `--mclk default` additionally writes the runtime value in sysfs back
  to the module default (`0` = follow the boot-time profile).
- **`unset` only touches the config file.** It does not roll back a runtime value
  already written to sysfs — use `set --mclk default` for that, not `unset`.
- Giving the same key two values in one `set`, or mixing `--target` with
  `--targets`, fails before anything is written.

### Why `--targets detect` emits full BDFs

It runs `lspci -Dn`, matches device id `10de:20b5` only, and prints **sorted,
de-duplicated full addresses**:

```text
detected 2 card(s) with 10de:20b5: 0000:41:00.0,0000:81:00.0
```

The device-id wildcard is not used because a wildcard means "unlock every card
with this id": two cards today, a third tomorrow, and the third one gets
**silently** unlocked too. A full address means one slot. `--target` still
accepts `vendor:device` (the module's parser takes both); just do not expect
`detect` to choose it for you. Both degenerate cases are **hard failures** and
never write an empty list:

- zero cards found → `no 10de:20b5 card found with 'lspci -Dn'; refusing to write an empty target list`
- no `lspci` at all → `'lspci -Dn' is unavailable here, so nothing could be detected`

### `status`: columns and states

`CONFIG` comes from `/etc/default/a100-unlock`, `THIS BOOT` from
`/proc/cmdline`, `READBACK` from the module's own sysfs attributes and `dmesg`,
and `MATCH` is the verdict. **Anything unreadable prints a dash; a number is
never invented.** The SM-RECONFIG row is always `—` because there is no
readback path for it at all (see [FEATURES.md §4](FEATURES.md)).

| MATCH | Meaning | Next step |
|---|---|---|
| `✓ default` | not in the config, not in this boot | nothing |
| `✓` | config and this boot agree | nothing |
| `⚠ config changed, not applied` | file changed, bootloader does not know yet | `a100-config apply` |
| `⚠ applied, needs a reboot` | bootloader has it, this boot does not | full power cycle |
| `⚠ in this boot, not in config` | someone hand-edited the bootloader, or the config was deleted | `set` it back, or `apply` to remove it |
| `⚠ runtime value (x) differs from config (y)` | a runtime key was changed with `--once` or by hand in sysfs | `set` it again, or accept the current value |
| `⚠ module not loaded, next boot` | nowhere to write the runtime keys | fix the "module not loaded" problem first (RISKS R16) |

---

## 2. The config file

The single source of truth is `/etc/default/a100-unlock`: shell assignments, keys
prefixed `A100_UNLOCK_`. `set` creates it on first use; the header comment is
written by this tool:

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

Writes go through a temp file plus an atomic `mv`, mode `0644`, keeping the
existing owner.

**An absent key follows the module default.** A key that does not appear in the
file produces **no token at all**, and the module uses its own `module_param`
default. This tool never writes defaults back into the file — so "the line is
absent" and "the line holds the module default" behave the same, but only the
first is a clean expression of intent. To get back to that state use `unset` or
`--<option> default`; do not hand-write a number you believe is the default.

**The boundary of hand-editing.** You may edit the file directly, but it is
validated strictly: unknown keys, lines that are not `KEY=value`, and
out-of-range values make every command that reads it (`status` / `apply` /
`verify`) **exit with an error**, naming the line and the accepted values. That
is not an inconvenience, it is the point: **a misspelled key can never reach the
bootloader.** Quoted values (`A100_UNLOCK_FMA="on"`) are tolerated and unquoted;
a key written twice warns and takes the last one.

### Key ↔ kernel command line mapping

| Config key | Accepted | Token produced | Module parameter |
|---|---|---|---|
| `A100_UNLOCK_TARGETS` | comma-separated PCI addresses or `vendor:device` | `a100_unlock.targets=0000:41:00.0,0000:81:00.0` | `targets` |
| `A100_UNLOCK_FMA` | `on` / `off` | `a100_unlock.fma=1` / `=0` | `fma` |
| `A100_UNLOCK_SM_RECONFIG` | `on` / `off` | `a100_unlock.sm_reconfig=1` / `=0` | `sm_reconfig` |
| `A100_UNLOCK_P2P` | `on` / `off` | `a100_unlock.p2p=1` / `=0` | `p2p` |
| `A100_UNLOCK_ECC` | `off` / `auto` / `force` | `a100_unlock.ecc=0` / `=1` / `=2` | `ecc` |
| `A100_UNLOCK_MCLK_MHZ` | integer MHz (NDIV 30..80) | `a100_unlock.a100_mclk_ndiv=64` | `a100_mclk_ndiv` |
| `A100_UNLOCK_HBM_IDLE_MS` | milliseconds, 0..86400000 | `a100_unlock.a100_hbm_idle_ms=30000` | `a100_hbm_idle_ms` |
| `A100_UNLOCK_HBM_IDLE_NDIV` | NDIV, 1..80 | `a100_unlock.a100_hbm_idle_ndiv=20` | `a100_hbm_idle_ndiv` |

Note the two sides of `MCLK_MHZ` use different units: **the file holds MHz, the
command line holds NDIV** (the module parameter is NDIV). The conversion is
`MHz = 27 × NDIV / MDIV / PLDIV`, with MDIV = PLDIV = 1. `--mclk 1728` → NDIV
64; `--mclk 1700` is accepted with a warning that NDIV moves in 27 MHz steps and
1701 MHz (NDIV 63) is what actually gets programmed.

---

## 3. Three layers of "in effect" — do not mix them

This is where people most often fall through: **`set` exiting successfully does
not mean anything took effect.**

| Layer | Changed by | State after | When it takes effect |
|---|---|---|---|
| ① config file<br>`/etc/default/a100-unlock` | `set` / `unset` | only "your intent" | **no effect**; nothing has read it |
| ② bootloader<br>`/etc/default/grub` + `update-grub` | `apply` | parameters are in the generated boot config | **needs a reboot** to reach the kernel command line |
| ③ kernel command line<br>`/proc/cmdline` | the kernel reads ② at boot | read once at module init | cold-boot switches **stop here** and cannot be changed |

- **The four cold-boot keys** (`fma`, `sm_reconfig`, `ecc`, `p2p`, plus
  `targets` which was always read-only) go ①→②→③ and finally need a **full power
  cycle**. Why not just `reboot`: the PLM overrides are only accepted while the
  card is still in its pre-nvidia cold-boot state ([RISKS.md R10](RISKS.md), and
  R8 for the same reason).
- **The three runtime keys** (`a100_mclk_ndiv`, `a100_hbm_idle_ms`,
  `a100_hbm_idle_ndiv`) are the exception: `set` writes
  `/sys/module/a100_unlock/parameters/` **immediately** and persists them; no
  `apply`, no reboot. With `--once` it writes sysfs only and persists nothing, so
  a reboot returns to what the config file says. When the module is not loaded
  those sysfs files do not exist: a persistent change only warns (it will apply
  next boot), while `--once` fails outright (there is nothing to write).
- `apply` **does not** push anything beyond the config: it turns every key into a
  token in the bootloader (including the three runtime ones, as boot-time initial
  values), but **it never writes sysfs**. Making a runtime value live is always
  `set`'s job.

---

## 4. `apply`: what it dares to do, and what it refuses

### Backend support (the short version: exactly one)

`apply` only acts when all three hold: **`/etc/default/grub` exists** +
**`update-grub` exists** + **no `grub2-mkconfig` and no systemd-boot entries**.
If either of the first two is missing, or either of the last two appears, it
refuses with a non-zero exit, lists what it probed, and prints the hand-edit
route (the same text as step 7 of `install.sh`).

| Environment | `apply` behaviour |
|---|---|
| Debian / Ubuntu GRUB (`/etc/default/grub` + `update-grub`) | works |
| Fedora / RHEL (`grub2-mkconfig` installed) | **refuses** (probed, it refuses even when `update-grub` exists too) |
| systemd-boot (`/boot/loader/entries/*.conf` present) | **refuses** |
| no `/etc/default/grub`, or no `update-grub` | **refuses** |

A refusal is not a failure, it is the design: **guessing at a bootloader is how
machines get bricked.** The config file can still be written first; when it
refuses it points out that `apply` can be run once the bootloader is in place.
`doctor` surfaces this during installation, before anything is written.

### Safety mechanisms, in order

1. **Read before write**: `cfg_load` validates the config; any illegal value ends
   it here, with not a single byte written.
2. **Show a diff**: prints `GRUB_CMDLINE_LINUX` before and after, plus the
   `a100_unlock.*` tokens added and removed.
3. **Ask for approval**: repeats before/after, the backup path and the command it
   will run, then asks `A wrong entry here can leave the machine unbootable.
   Proceed? [y/N]`. `--yes` skips the question; **with stdin not a terminal and no
   `--yes` it refuses** (`not a terminal; pass --yes`) instead of hanging.
   `--dry-run` stops after step 2: nothing written, nothing asked.
4. **Back up before writing**: `/var/backups/a100-unlock/grub.<UTC timestamp>`,
   timestamped, with a suffix on collision, **never overwriting an older
   backup**. If the backup fails the file is not changed (it refuses to touch a
   bootloader without a backup).
5. **Atomic write**: temp file + `chmod` to the original mode + `chown` to the
   original owner + `mv -f`. A half-written `/etc/default/grub` is a machine that
   will not boot.
6. **Run `update-grub`**: on failure, restore the backup and regenerate once
   more, then exit non-zero.
7. **Readback check (the anti-brick step)**: the thing verified is the
   **generated** `/boot/grub/grub.cfg`, not the file it just wrote — the
   generated config is what decides whether the machine boots. If any
   `a100_unlock.*` parameter the config asks for is missing or has the wrong
   value, it restores the backup, runs `update-grub` again, and exits non-zero.
   An `a100_unlock.*` token in the generated file that **this tool does not own**
   (for example from `/etc/grub.d/40_custom`) only warns and does not trigger a
   rollback — someone else's business is not worth fighting over repeatedly.
8. **Compare with this boot**: reports whether these parameters are visible in
   the current `/proc/cmdline`; if not, it says a reboot is needed and points at
   `verify`.

The backup directory is never cleaned automatically; it is left for you. **That
backup is not a rollback tool**: there is no `rollback` subcommand, so restoring
it means copying it back yourself and running `update-grub`.

### Rules it follows when writing `/etc/default/grub`

- It writes one variable: `GRUB_CMDLINE_LINUX`. That is the only channel.
- The ownership mark is a **prefix**: any token starting with `a100_unlock.` is
  its own; every other token is preserved byte for byte, in order. There is no
  BEGIN/END comment block and no section of its own.
- If such tokens appear in `GRUB_CMDLINE_LINUX_DEFAULT`, `apply` **removes them**
  (and names them in the diff) with a note — and `status` warns about it before
  the table too.
- `a100_unlock.*` tokens the config no longer asks for are removed by `apply`
  (that is what `apply` after `unset` does).
- An empty config → the result is "remove every parameter this tool owns", and
  the module falls back to all defaults and stays inert.
- If the `GRUB_CMDLINE_LINUX` line is written in a way this tool will not edit
  automatically (complex shell quoting or continuations), it **refuses to
  rewrite** and asks you to delete the tokens by hand rather than guess.

---

## 5. Common mistakes and what they cost

| You did this | What actually happens | Do this instead |
|---|---|---|
| Edited `/etc/default/a100-unlock` (or set it) and rebooted | **nothing changes**: nothing reads the config file, it is only input to `apply` | `set`, then `apply`, then cold boot |
| `apply`, then only `reboot` | the boot config carries the parameters, but the PLM overrides may not be accepted, so it looks like "setting it did nothing" | power-cycle for cold-boot switches (R10/R8) |
| Hand-wrote `a100_unlock.*` into `/etc/default/grub` | the next `apply` removes **all** of them — the prefix is this tool's ownership mark, that is design not a bug ([RISKS.md R18](RISKS.md)) | express intent with `set`, or make it disappear with `unset` |
| `echo 1 > /sys/module/a100_unlock/parameters/fma` | `Permission denied`: the four cold-boot parameters are **read-only `0444`** in sysfs (`targets` always was) | `a100-config set --fma on` + `apply` + cold boot |
| Changed the memory clock with `a100-config`, then expected it to survive a reboot | it does — provided you did **not** use `--once`, which means "this boot only" | `set --mclk <MHz>` for a lasting value, `--once` for an experiment |
| Wanted a runtime key back at its default, so you ran `unset` | the key is gone from the config file, but the current sysfs value **does not move** | `set --mclk default` (which writes sysfs too) |
| Used the `options` line in `/etc/modprobe.d/a100-unlock.conf` *and* this tool | two independent channels whose parameters **stack**; the final value depends on kernel parse order. `status`/`verify`/`doctor` warn but will not delete it for you | pick one channel; comment that line out if you use this tool |
| Ran `a100-config apply` in a non-interactive script without `--yes` | it refuses (it does not hang) with a non-zero exit | `--dry-run` first to read the diff, then pass `--yes` deliberately |

---

## 6. How a removal cleans up

`sudo ./packaging/remove.sh` handles this itself; you do not run `a100-config`
first:

1. **Step 3**: strips every `a100_unlock.*` token from both managed variables in
   `/etc/default/grub` and regenerates the boot config — through the same library
   functions as `apply`, with the same backup + readback + rollback-on-failure.
   If `a100_unlock.*` still appears in the generated file after stripping, it
   restores the backup and reports an error.
2. **Step 4**: deletes `/usr/sbin/a100-config`,
   `/usr/share/a100-unlock/lib/a100-common.sh` and `/etc/default/a100-unlock`.
   `--keep-config` keeps the config file (for a reinstall, or to keep a record of
   what was enabled at the time).

Two degraded cases are worth knowing:

- Stripping also supports only the "`/etc/default/grub` plus `update-grub`"
  backend. With an unrecognised backend it **warns instead of aborting the
  removal**, and tells you which tokens to delete and which command to re-run by
  hand.
- A missing shared library (say you deleted `/usr/share/a100-unlock/` yourself)
  degrades the same way: a warning, and the removal continues. The tokens are
  then certainly still in `/etc/default/grub`; clean them up as instructed.

`iommu=pt` is never removed — it was never this project's parameter.

---

## 7. Verification status of this version

- **Packaging tests**: `bash packaging/tests/test-a100-config.sh`, 20 cases
  inside a fake root (`update-grub` and `lspci` stubbed, `A100_ROOT` pointing at
  a `mktemp -d` tree). Covered: the preset writes only the four cold-boot keys;
  `--dry-run` writes nothing; `apply` preserves the user's own parameters; it is
  idempotent; tokens the config no longer asks for are removed; a missing or
  ambiguous backend is refused; a non-tty without `--yes` is refused; illegal
  values are rejected before any write; `detect` writes full BDFs only; `status`
  reports "needs a reboot"; runtime keys land in sysfs immediately and honour
  `--once`; a readback mismatch restores the backup; a foreign token only warns;
  `verify` and `doctor` give a verdict rather than a command dump.
- **Not covered by those tests**: a real `update-grub`, a real generated GRUB
  config, real sysfs permissions, a real `lspci`, and the interactive
  confirmation itself (stdin is fed from a file, so it never looks like a tty).
- **Deployed and exercised on the reference machine** (Debian 13, GRUB, driver
  615.71.09): install, `doctor`, `set --preset unlocked --targets detect`
  (two cards detected), `apply --dry-run`, the non-tty refusal, `apply --yes`,
  a cold boot, and then `verify` + `status` all green — `/proc/cmdline` carried
  all five parameters, the five cold-boot parameters were `-r--r--r--`, the
  transaction logged `pass=66/66`, and both cards logged `unlocked` before nvidia
  loaded. Other distributions, other bootloaders and other driver versions are
  still unverified — which is exactly why `apply` supports one backend.

To see what it would do on a machine with no root and no GPU:

```sh
A100_ROOT=/tmp/fakeroot packaging/a100-config apply --dry-run   # every path lands inside the fake root
```

`A100_ROOT` is a common prefix for every path this tool uses, designed for
exactly this. With or without it, `apply`'s backend probing applies the same
rules (a fake root usually has no `update-grub`, so it refuses).

---

Related: [README.md](../README.md) (how to install) ·
[VALIDATION.md §11](VALIDATION.md) (what to run
after installing, and the criteria) · [RISKS.md R17–R20](RISKS.md) (automatic
bootloader writes, bootloader ownership, read-only sysfs, config drift) ·
[FEATURES.md](FEATURES.md) (which registers each parameter writes)
