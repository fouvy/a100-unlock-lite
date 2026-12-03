# License and attribution index

`make install-licenses` copies this file plus the three license texts below to
`/usr/share/licenses/a100-unlock/`, so the machine that runs the module also
carries the paperwork. `make install-firmware` adds `NOTICE.md` (the NVIDIA
firmware provenance notice) and `NVIDIA-LICENSE` (the driver license, verbatim
from the `.run` payload) to the same directory -- those two are produced by the
packaging step and are therefore not kept in `licenses/`.

## 1. The three license texts

| File | Covers | Why it is here |
|---|---|---|
| `GPL-2.0.txt` | **this repository's own code**: the `a100_unlock` kernel module, the `Makefile`, `packaging/*.sh`, the boot drop-ins and the `firmware/*.py` scripts. Every file carries `SPDX-License-Identifier: GPL-2.0-only`. | The module links against GPL-only kernel symbols (`request_firmware()`, PCI, `module_param()`, ...), so the whole work is GPL-2.0-only and the full text has to travel with it. |
| `NVIDIA-MIT.txt` | NVIDIA's **source** publications in [open-gpu-kernel-modules](https://github.com/NVIDIA/open-gpu-kernel-modules): the Falcon / Booter / GSP metadata and register definitions we read as the authority on field layouts, and the `src/nvidia/generated/g_bindata_*.c` files as source text. | Referenced, not linked or vendored: we took the metadata layout and the register naming from those public headers. **This MIT text does not license the firmware binaries** -- see `firmware/NOTICE.md`, which is the whole point of shipping both. |
| `CMP40HX-MIT.txt` | the MIT license of the **CMP40HX-Unlock** UEFI application (pre-OS/EFI unlock of the CMP 40HX, TU106), whose `unlock40x_v70.c` sequence was consulted for the pre-boot side of this work. | Retaining an upstream MIT notice is a condition of that license. Upstream ships the text with an unnamed holder (`Copyright (c) 2026`) and we preserved it verbatim rather than inventing one; the same file appears unchanged in the other derivative projects of that lineage. |

Nothing in the NVIDIA firmware set is covered by the MIT texts in this
directory. The GSP, GSP-boot, Booter and Falcon images are NVIDIA binary
firmware under the NVIDIA Driver License Agreement, they are downloaded from
NVIDIA by the user, they are not committed here, and we make no redistribution
claim for them. Read [`../firmware/NOTICE.md`](../firmware/NOTICE.md) before
copying a firmware directory anywhere.

## 2. Derivation chain

The technical content of this repository is a recombination of published work.
Each line says what we took and where the authority for it lives.

| Upstream | Identity | What this project took from it |
|---|---|---|
| **gpu-unlock 3.0.0-beta** | [Zagitta/gpu-unlock](https://github.com/Zagitta/gpu-unlock), Zagitta / ExplorerXie, GPL-2.0-only | Direct parent project. The overall shape of the module (pre-driver timing, one-image out-of-tree module, `targets=` opt-in, Booter launch, PLM open/close invariants, no-FLR-on-success), plus the `firmware/fetch_artifacts.py` / `firmware/extract.py` tooling this directory's packaging is trimmed from (see the header of each script). |
| **cmpunlocker** | [amoghmunikote/cmpunlocker](https://github.com/amoghmunikote/cmpunlocker) at commit `2d10f891a58824f0591c3332c4eccf37ff36b086`, by Amogh Munikote | The GA100/CMP 170HX register-level unlock content this project ports to a driver-patch-free module: the V67/PLM technique, the SS0/SS1 speed selectors, the ECC/POISON write list, the memory-geometry and BAR1 behaviour. Cross-checked against `cmpunlocker-a100-minimal/common/constants.yaml` in this workspace, and the reference commit is read, not vendored -- cmpunlocker ships as driver patches, which this project deliberately does not use. |
| **Petri Krohn's Booter gadget chain** | talk `FACEB13D` -- "exploit: Liberating the A100 beast inside Nvidia's CMP 170HX e-waste", MRMCD 2026, 2026-09-13 ([pretalx](https://talks.mrmcd.net/2026/talk/ZDRJLV), [media.ccc.de](https://media.ccc.de/v/2026-757-faceb13d-exploit-liberating-the-a100-beast-inside-nvidia-s-cmp-170hx-e-waste)) | The method: the SEC2 Booter's signature-length overflow lets a ROP chain of `iowr` gadgets be assembled out of the decrypted `booter_load` ucode, which is how the module reaches PLM3 to write the protected registers at all. `kernel/a100_unlock/falcon.c` and the payload/recipe tables implement that method. |
| **NVIDIA open-gpu-kernel-modules** | [NVIDIA/open-gpu-kernel-modules](https://github.com/NVIDIA/open-gpu-kernel-modules), MIT (`NVIDIA-MIT.txt`) | The Falcon / Booter / GSP-RM metadata and descriptor layouts, the bundle field meanings, and the register naming used throughout `kernel/a100_unlock/registers.h`, and the generated BINDATA arrays `firmware/extract.py` decodes. Source-level reference only; the firmware images are separately licensed (§1). |
| **CMP40HX-Unlock** | TU106 CMP 40HX UEFI unlocker, MIT (`CMP40HX-MIT.txt`), v3.0.0 lineage | The EFI/pre-OS side of the story, consulted as a reference for what a pre-boot unlock does and in what order -- the reason this project can do the same work from a kernel module before `nvidia` binds instead of from an ESP application. |

Two clarifications that are easy to get wrong from the table above:

* **License inheritance.** gpu-unlock and cmpunlocker are GPL-2.0 works; this
  repository is GPL-2.0-only as well, so the derivations are compatible. The
  two MIT items are references, and their notices are retained because the MIT
  texts require retention, not because this module is MIT.
* **What is *not* derived from them.** The five firmware blobs are NVIDIA
  bytes; no upstream project in this table owns or licenses them. The
  performance claims this repository makes are limited to what
  `docs/VALIDATION.md` can check on the local card, per the boundary stated in
  `README.md` §8.

## 3. Not a legal opinion

This directory states what the code came from and which notices we were asked
to keep. It does not license anything beyond those texts, it does not speak for
the upstream projects, and it does not resolve a licensing question the NVIDIA
firmware terms have not already resolved. If a distribution wants to package
this module, the packaging step is the point where the NVIDIA firmware has to be
handled separately -- which is exactly why it is a separate
`make install-firmware` target with its own notice.
