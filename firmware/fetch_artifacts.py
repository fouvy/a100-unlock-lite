#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-only
"""Fetch the NVIDIA inputs for the GA100 assets without executing or installing them.

Trimmed from gpu-unlock 3.0.0-beta's firmware/fetch_artifacts.py. Both inputs
are still needed: the .run installer carries gsp_tu10x.bin, and the open
kernel-module source archive carries the generated BINDATA arrays that
extract.py decodes into the Booter and GSP boot blobs.

Nothing here runs the installer or touches the system; the files land in a
cache directory and are reused if already present. Standard library only.

Usage:
    python3 firmware/fetch_artifacts.py CACHE_DIR [--offline]
"""
from __future__ import annotations

import argparse
import os
from pathlib import Path
import tempfile
import urllib.request

# Pinned driver version. extract.py refuses an installer whose embedded
# version_string disagrees with it, so these two files cannot drift apart.
VERSION = "610.43.03"

INPUTS = (
    {
        # Open kernel-module source: src/nvidia/generated/g_bindata_*.c.
        "filename": f"NVIDIA-kernel-module-source-{VERSION}.tar.xz",
        "url": "https://download.nvidia.com/XFree86/NVIDIA-kernel-module-source/"
               f"NVIDIA-kernel-module-source-{VERSION}.tar.xz",
    },
    {
        # Binary package: firmware/gsp_tu10x.bin and the driver license.
        "filename": f"NVIDIA-Linux-x86_64-{VERSION}-no-compat32.run",
        "url": "https://download.nvidia.com/XFree86/Linux-x86_64/"
               f"{VERSION}/NVIDIA-Linux-x86_64-{VERSION}-no-compat32.run",
    },
)

LIMIT_BYTES = 1024 * 1024 * 1024


def fetch(entry: dict, output: Path, offline: bool = False) -> Path:
    """Download one entry into output, reusing a cached copy, atomically."""
    output.mkdir(parents=True, exist_ok=True)
    destination = output / entry["filename"]
    if destination.exists():
        return destination
    if offline:
        raise FileNotFoundError(f"missing cached artifact: {destination}")
    temporary = None
    try:
        request = urllib.request.Request(
            entry["url"], headers={"User-Agent": f"a100-unlock-artifacts/{VERSION}"})
        with urllib.request.urlopen(request, timeout=60) as response:
            # A redirect to plain HTTP would let a man-in-the-middle replace
            # the driver package; the pinned URLs are HTTPS end to end.
            if not response.url.startswith("https://"):
                raise ValueError("refusing non-HTTPS redirect")
            with tempfile.NamedTemporaryFile(dir=output, prefix=".download-", delete=False) as stream:
                temporary = Path(stream.name)
                total = 0
                while block := response.read(1024 * 1024):
                    total += len(block)
                    if total > LIMIT_BYTES:
                        raise ValueError(f"artifact exceeds {LIMIT_BYTES} byte download limit")
                    stream.write(block)
                stream.flush()
                os.fsync(stream.fileno())
        temporary.chmod(0o644)
        temporary.replace(destination)
        return destination
    finally:
        if temporary is not None:
            temporary.unlink(missing_ok=True)


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("output", type=Path,
                        help="cache directory (for example build/artifacts)")
    parser.add_argument("--offline", action="store_true",
                        help="use cached inputs without network")
    args = parser.parse_args()
    try:
        for entry in INPUTS:
            print(fetch(entry, args.output, args.offline))
    except (OSError, ValueError) as error:
        parser.exit(1, f"fetch failed: {error}\n")


if __name__ == "__main__":
    main()
