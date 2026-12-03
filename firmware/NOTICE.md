# Firmware provenance and licensing notice

This file is installed to `/usr/share/licenses/a100-unlock/NOTICE.md` by
`make install-firmware`. It describes **where the five firmware blobs under
`/usr/lib/firmware/a100-unlock/610.43.03/` come from and what we do and do not
claim about them**. Read it before redistributing anything this project
produced.

## 1. What this project does with NVIDIA firmware

This project is a **local packager, nothing more**. `firmware/fetch_artifacts.py`
downloads two files from NVIDIA's own download server on *your* machine, and
`firmware/extract.py` reads five firmware images out of them and writes them
into a local output directory, from where `make install-firmware` copies them
to `/usr/lib/firmware/a100-unlock/610.43.03/`.

We do **not** claim any right to redistribute those images, we do not host a
copy of them, and we do not grant you one. No blob is committed to this
repository: `.gitignore` excludes `build/`, and the extraction is always
re-run from NVIDIA's download server. Your use of the extracted images is
governed by the NVIDIA driver license agreement, a verbatim copy of which the
extraction produces as `NVIDIA-LICENSE` and which `make install-firmware`
installs next to the blobs as
`/usr/share/licenses/a100-unlock/NVIDIA-LICENSE`. Keep that file together with
the blobs if you copy them anywhere.

### The MIT license of open-gpu-kernel-modules does **not** cover these blobs

The three BINDATA arrays that make up most of the set live inside
[src/nvidia/generated/](https://github.com/NVIDIA/open-gpu-kernel-modules) in
the open-gpu-kernel-modules tree, which NVIDIA publishes under the MIT license
(`licenses/NVIDIA-MIT.txt` in this repository, and
`LICENSE` in that tree). That grant covers the **source code** NVIDIA released
there -- the C files, headers, and the generated `.c` arrays as *source text*.
It does not extend to the firmware images the binary driver ships:

* the GSP, GSP-boot and Booter images are the same signed (and in places
  encrypted) microcode that ships inside the proprietary `.run` package, and
  NVIDIA ships them under the **NVIDIA Driver License Agreement**, not under
  MIT;
* NVIDIA has consistently treated these microcode images as separately
  licensed firmware -- the open-gpu-kernel-modules `LICENSE` file itself points
  the firmware at the driver license agreement rather than at MIT;
* the MIT text we ship in `licenses/NVIDIA-MIT.txt` is included because we
  read and referenced those public headers for the Falcon/Booter metadata
  layouts (see `licenses/README.md`), not because it licenses the binaries.

So: **the MIT grant is why we may read the layout definitions, and it is not a
redistribution licence for the bytes.** If you cannot accept the NVIDIA driver
license, delete `/usr/lib/firmware/a100-unlock/` and
`/usr/share/licenses/a100-unlock/NVIDIA-LICENSE`; the module then fails its
`request_firmware()` calls at boot and never touches the card, which is a
safe, fully reversible outcome.

## 2. The five blobs

`kernel/a100_unlock/recipes.h` is the authority on the names: the four
`GU_FW_*` paths are what the module passes to `request_firmware()`, and the
directory prefix must equal `FWDIR` in the top-level `Makefile`.
`falcon_loader.bin` is currently staged but not requested (the GA100 recipe has
no stock GSP-FRTS to launch; see the comment above the `MODULE_FIRMWARE()`
block in `kernel/a100_unlock/firmware.c`); it is packaged so the SEC2/Falcon
launcher path can use it without a repackaging round.

Both inputs are pinned to driver version **610.43.03**, and `extract.py`
refuses an installer whose embedded `version_string` disagrees.

| Blob | Source | Bytes | SHA-256 |
|---|---|---|---|
| `gsp_tu10x.bin` | installer payload member `firmware/gsp_tu10x.bin` | 29352832 | `73065619db9ec921d19fc4e519dd04d91a9199b525eaca9b257b89fb8c5ec52c` |
| `gsp_boot_ga100.bin` | generated `g_bindata_kgspGetBinArchiveGspRmBoot_GA100.c`, `UCODE_IMAGE` | 4096 | `b80c6623f09df2f155ab335095575c637aef5e66cba6542e047422a6bab094e4` |
| `gsp_boot_desc_ga100.bin` | generated `g_bindata_kgspGetBinArchiveGspRmBoot_GA100.c`, `UCODE_DESC` | 76 | `9e7cca2cfdc5ce601b0adba39967850046108df6c2d23fff95578ca3f0ccbe01` |
| `booter_load_ga100.bin` | generated `g_bindata_kgspGetBinArchiveBooterLoadUcode_GA100.c`, `IMAGE_PROD` + `SIG_PROD` re-wrapped by `build_bundle()` | 60616 | `b6e70d37fdbd23f3dee008165d9b3510e8faeb32a60a1689fb098e18d0c721bf` |
| `falcon_loader.bin` | generated `g_bindata_ksec2GetBinArchiveBlUcode_TU102.c`, `UCODE_IMAGE` (the generic Falcon loader, shared with GA100) | 768 | `f21f1cfbb8fffa8067685314367fc4c50f3f84dd99eda7c19db4292d9269b9d9` |

Target path of every row: `/usr/lib/firmware/a100-unlock/610.43.03/`.

Notes on the table:

* **Four of the five blobs are byte-for-byte NVIDIA bytes.** `gsp_tu10x.bin` is
  copied verbatim out of the installer payload; the three generated-array blobs
  are the decoded bytes of the array as the NVIDIA generator recorded them.
* **`booter_load_ga100.bin` is the one blob we re-frame, never re-author.** Its
  firmware and signature bytes are NVIDIA's `IMAGE_PROD` and `SIG_PROD` arrays
  unchanged; the 164-byte container in front of them is assembled locally by
  `build_bundle()` out of fields NVIDIA's own `HEADER_PROD`, `PATCH_LOC`,
  `PATCH_META` and `NUM_SIGS` records already state (transfer ranges, patch
  location, ucode id, engine id, signature count), because the module's Falcon
  launcher expects the BTL1 bundle layout. Every range the header advertises is
  re-checked against the image before the bundle is emitted, so a source whose
  tables moved makes the extraction fail rather than produce a bundle the
  Falcon would read out of bounds.
* `gsp_tu10x.bin` keeps its TU10x name on purpose: GA100 boots its GSP image
  from the TU10x file with the `.fwsignature_ga100` signature, and
  `gsp_ga10x.bin` is deliberately not part of this set.

## 3. Where the bytes come from, exactly

| Input | URL | Size | Used for |
|---|---|---|---|
| `NVIDIA-Linux-x86_64-610.43.03-no-compat32.run` | `https://download.nvidia.com/XFree86/Linux-x86_64/610.43.03/` | ~344 MB | `gsp_tu10x.bin`, `NVIDIA-LICENSE` (makeself payload, zstd-compressed tar) |
| `NVIDIA-kernel-module-source-610.43.03.tar.xz` | `https://download.nvidia.com/XFree86/NVIDIA-kernel-module-source/` | ~26 MB | the three `src/nvidia/generated/g_bindata_*.c` arrays |

The installer is never executed and never installed; it is read as a data file.
`extract.py` needs the `zstd` binary and is otherwise standard-library Python.

Integrity of the extraction is enforced in code, not by this table: every array
is checked against the `DATA SIZE (bytes)` the generator recorded, compressed
arrays additionally against the DEFLATE CRC32/ISIZE trailer, and the Booter
bundle against the range checks described above. The SHA-256 column is what a
correct run produced for 610.43.03 on the date this file was written
(`make firmware` then `sha256sum build/firmware/*` reproduces it); it is a
convenience cross-check, not the gate.

Two independent corroborations of that table, both performed when this file was
written: `gsp_tu10x.bin` was re-read straight out of the installer with
`tail | zstd -dc | tar -xOf -` -- no Python in the path -- and hashed to the
same `73065619db…`; and `falcon_loader.bin` matches, at 768 bytes and
`f21f1cfbb8fffa80…`, the `ksec2GetBinArchiveBlUcode_TU102` blob another project
published independently (`bl_gsp_tu102.bin` in xrip/cmp50hx-unlock's blob
table), which is what an unchanged decode of the same NVIDIA array should look
like across two different extractors.

## 4. Derivation of the extraction code

The two scripts are trimmed ports of gpu-unlock 3.0.0-beta's firmware tooling
(`firmware/extract_gsp.py` and `firmware/extract_boot_assets.py`, Zagitta /
ExplorerXie, GPL-2.0-only), reduced to the GA100 slice this module needs: the
AD102, GA102 and TU102 products, `gsp_ga10x.bin` and the SEC2-specific TU102
loader were dropped. The scripts themselves carry `SPDX-License-Identifier:
GPL-2.0-only` like the rest of this tree; that says nothing about the NVIDIA
bytes they read.

## 5. If you want to verify instead of trusting this file

```sh
make inputs                                             # downloads to $(CACHE)/inputs
make firmware                                           # extracts to $(ASSETS)
sha256sum build/firmware/*                              # compare against §2
# independent read of gsp_tu10x.bin, bypassing our Python entirely:
SKIP=$(grep -a '^skip=' build/artifacts/NVIDIA-Linux-x86_64-610.43.03-no-compat32.run | head -1 | cut -d= -f2)
tail -n +"$SKIP" build/artifacts/NVIDIA-Linux-x86_64-610.43.03-no-compat32.run \
        | zstd -dc | tar -xOf - ./firmware/gsp_tu10x.bin | sha256sum
```
