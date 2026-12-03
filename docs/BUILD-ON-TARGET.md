# Building and installing a100-unlock on the target machine

The development host for this project is macOS, which has no kernel build tree.
Two paths exist: build in a disposable Linux container (no root needed on the
host), or build directly on the Linux machine that owns the GPU.

## 1. Container build (no target machine needed)

`scripts/build-in-docker.sh` runs the compile inside `ubuntu:24.04` and writes
the artifacts to `build/kmod/`:

```sh
scripts/build-in-docker.sh              # build kernel/a100_unlock
scripts/build-in-docker.sh self-test    # build a generated hello module
scripts/build-in-docker.sh clean        # drop build/kmod
```

It mounts the repository read-only, so it never leaves `.o`, `.mod.c` or `.ko`
files next to the module sources. apt is cached in named docker volumes
(`a100-unlock-apt-cache`, `a100-unlock-apt-lists`), so repeat runs are quick;
`docker volume rm a100-unlock-apt-cache a100-unlock-apt-lists` resets it.

`build/kmod/` holds nothing but the output of the most recent run: the script
**empties it before every build**, the closing `modinfo` names exactly this
build's `a100_unlock.ko`, and a missing or unreadable artifact is a hard error
(`exit 3` when the expected `.ko` is not there, `exit 4` when `modinfo` fails on
it). A leftover module from a previous build can therefore neither be mistaken
for this run's result nor be shown by `modinfo` as if it were.

Defaults are `UBUNTU=24.04`, `PLATFORM=linux/amd64` (the architecture this
module is meant to run on), overridable in the environment:

```sh
UBUNTU=22.04 scripts/build-in-docker.sh         # jammy toolchain
PLATFORM=linux/arm64 scripts/build-in-docker.sh # native arm64, no emulation
CPUS=4 scripts/build-in-docker.sh                # cap the emulated build
```

Inside the container it installs `build-essential linux-headers-generic bc bison
flex libelf-dev libssl-dev kmod xz-utils perl ca-certificates file dwarves`,
picks the newest buildable `/usr/src/linux-headers-*-generic`, and runs the
equivalent of:

```sh
make -C /usr/src/linux-headers-<version>-generic M=<module dir> modules
```

On failure the complete compiler output is replayed at the end and kept in
`build/logs/build-in-docker.log`.

The container needs a working docker CLI and a running daemon. On macOS start
one of the runtimes first: `open -a OrbStack`, `colima start`, or
`podman machine start` (podman needs `DOCKER_HOST` pointing at its socket).

## 2. One command on the Linux machine

From a checkout of this repository, as an unprivileged user, once the kernel
headers and build tools for the running kernel are installed:

```sh
sudo make module                          # build against the running kernel
```

To build against specific headers instead:

```sh
make module KDIR=/usr/src/linux-headers-$(uname -r)
```

`make clean` removes the artifacts; it falls back to deleting them by hand when
no kernel build tree is present, so it also runs cleanly on macOS.

The headers package you need, per distribution family:

| Family                | Package to install first                       |
| --------------------- | ---------------------------------------------- |
| Debian / Ubuntu       | `linux-headers-$(uname -r) build-essential bc bison flex libelf-dev libssl-dev dkms` |
| Fedora / RHEL         | `kernel-devel kernel-headers gcc make bc bison flex elfutils-libelf-devel openssl-devel dkms` |
| Arch                  | `linux-headers base-devel dkms`                |

If the running kernel is not a distribution kernel, `KDIR` has to point at the
tree it was built from; a module built against different headers will refuse to
load (`vermagic` mismatch).

## 3. Full install

`packaging/install.sh` does the whole job and `packaging/remove.sh` undoes it:

```sh
sudo ./packaging/install.sh          # build + dkms + firmware + boot drop-ins
sudo ./packaging/install.sh --offline /path/to/cache   # no network
sudo ./packaging/remove.sh           # complete rollback
```

See the header comment of each script for the options. `install.sh` installs
the module through dkms (`/usr/src/a100-unlock-<VERSION>`), which is what makes
the module rebuild itself on every kernel update; `make install-dkms` alone
only stages those files.

Once it has installed, the kernel command-line parameters are pushed out with
the host-side CLI it also installs, `/usr/sbin/a100-config` (step 5 of
`install.sh`): `set` records what you want in `/etc/default/a100-unlock`,
`apply` turns that into `a100_unlock.*` tokens in `/etc/default/grub` and
regenerates the boot configuration, `status` and `verify` tell you whether it
actually took effect. Commands, keys and the safety model are in
[CONFIG.md](CONFIG.md); what to check after installing, including the fact that
this CLI has not yet been run on the target machine, is in
[VALIDATION.md §11](VALIDATION.md#11-配置-cli-的验证).

## 4. Firmware

Five GA100-only blobs come from the pinned NVIDIA 610.43.03 release, never from
this repository. `firmware/fetch_artifacts.py` downloads the two NVIDIA inputs
(~26 MB source archive, ~344 MB installer) into a cache and
`firmware/extract.py` decodes the blobs into an output directory:

```sh
python3 firmware/fetch_artifacts.py build/artifacts
python3 firmware/extract.py --inputs build/artifacts --output build/firmware
```

`extract.py` needs the `zstd` binary to read the installer payload; everything
else is the Python standard library. It refuses an installer whose embedded
version string is not 610.43.03 and validates every array against the size the
NVIDIA generator recorded, so a silently changed input fails instead of
producing a bad blob.

They install under `/usr/lib/firmware/a100-unlock/610.43.03/`. **That directory
name is an interface**: it must equal the path prefix the module passes to
`request_firmware()`, which is what `MODULE_FIRMWARE()` in
`kernel/a100_unlock/firmware.c` declares and what the initramfs hooks copy. If
the prefix in `kernel/a100_unlock/recipes.h` changes, change `FWDIR` in the
top-level `Makefile` in the same commit, or the module will boot with
`-ENOENT` from the firmware loader and no amount of packaging will explain it.

## 5. Verifying a build

```sh
modinfo build/kmod/a100_unlock.ko     # license, firmwares:, vermagic, depends
make check-kbuild                     # Kbuild object list vs the .c files
make check-dkms-version               # dkms.conf vs VERSION
```

`modinfo`'s `firmware:` line is the authority on which blobs the packaging has
to deliver. If it lists a name that `firmware/extract.py` does not produce, or
under a directory that `install-firmware` does not populate, the two are out of
sync.

The module is inert without a target list, whether it comes from the kernel
command line or from the (commented-out) `options` line in
`/etc/modprobe.d/a100-unlock.conf`, so a module that loads and does nothing is
the expected state on a machine without a converted card.

## 6. Known state of the tree

`make check-kbuild` currently reports that `Kbuild`'s object list matches every
`.c` in `kernel/a100_unlock/` (top level) and `kernel/a100_unlock/runtime/`.
`install-dkms` stages both directories, which is what dkms needs: `Kbuild`
links `runtime/*.o` by path, so a flattened package would fail to build.

One thing here is measured and one is not:

* the module has run on hardware (2026-12-03, one converted A100 80GB PCIe,
  Debian 13 / 6.12.118 / driver 615.71.09). What that run covered, and what it
  did not, is recorded in [VALIDATION.md](VALIDATION.md#实测记录2026-12-03);
* the target machine's NVIDIA driver version is not read or checked by this
  module. The firmware source is pinned to 610.43.03; compatibility between that
  firmware and whatever driver is installed has no evidence beyond the single
  version pair above.
