#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-only
"""Produce the GA100-only firmware set from the pinned NVIDIA 610.43.03 inputs.

Trimmed from gpu-unlock 3.0.0-beta's firmware/extract_gsp.py (installer
payload) and firmware/extract_boot_assets.py (generated BINDATA arrays). The
AD102, GA102 and TU102 products, gsp_ga10x.bin and the SEC2-specific TU102
loader were dropped; what is left is exactly the five blobs this module
requests, plus the driver license that has to travel with them:

    gsp_tu10x.bin            from the .run payload, byte for byte
    gsp_boot_ga100.bin       GspRmBoot GA100 UCODE_IMAGE
    gsp_boot_desc_ga100.bin  GspRmBoot GA100 UCODE_DESC
    booter_load_ga100.bin    BooterLoadUcode GA100, re-wrapped as a bundle
    falcon_loader.bin        generic Falcon loader (SEC2 BlUcode UCODE_IMAGE)
    NVIDIA-LICENSE           the .run package's license text

Extracted NVIDIA bytes are never modified: every array is checked against the
DATA SIZE the generator recorded, and compressed arrays against their trailing
DEFLATE CRC32/ISIZE. Standard library only, except the `zstd` binary, which is
needed to read the installer payload (Python has no stdlib zstd reader).

Usage:
    python3 firmware/extract.py --inputs CACHE_DIR --output OUT_DIR
"""
from __future__ import annotations

import argparse
import re
import shutil
import struct
import subprocess
import sys
import tarfile
from pathlib import Path
import zlib

VERSION = "610.43.03"
NV_SOURCE = f"NVIDIA-kernel-module-source-{VERSION}.tar.xz"
NV_INSTALLER = f"NVIDIA-Linux-x86_64-{VERSION}-no-compat32.run"

# Files the produced set consists of; extract_assets() writes nothing else.
OUTPUTS = (
    "gsp_tu10x.bin",
    "gsp_boot_ga100.bin",
    "gsp_boot_desc_ga100.bin",
    "booter_load_ga100.bin",
    "falcon_loader.bin",
    "NVIDIA-LICENSE",
)

# Members read out of the installer payload. gsp_ga10x.bin is deliberately not
# among them: GA100 boots its GSP image with the .fwsignature_ga100 signature
# and takes its GSP ELF from gsp_tu10x.bin.
INSTALLER_MEMBERS = (
    "firmware/gsp_tu10x.bin",
    "LICENSE",
)

# Generated sources inside the open kernel-module archive that carry the
# BINDATA arrays. The TU102 SEC2 file is the origin of the *generic* Falcon
# loader, which GA100 uses too, so it stays.
SOURCE_ROOT = "src/nvidia/generated"
SOURCES = (
    "g_bindata_kgspGetBinArchiveBooterLoadUcode_GA100.c",
    "g_bindata_kgspGetBinArchiveGspRmBoot_GA100.c",
    "g_bindata_ksec2GetBinArchiveBlUcode_TU102.c",
)

BUNDLE_MAGIC = 0x314C5442  # "BT L1" bundle header written by build_bundle().
HEADER_BYTES = 1 << 20     # bytes of the makeself header parsed for its offset
MAX_ARRAY_BYTES = 16 * 1024 * 1024
MAX_MEMBER_BYTES = 128 * 1024 * 1024


def _array_bytes(text: str, label: str) -> bytes:
    """Return the bytes of one generated BINDATA_<label>_data[] array.

    Ported unchanged from gpu-unlock: the generator records whether the array
    is stored DEFLATE-compressed and what its uncompressed size is, so the
    result is validated on both counts before it is used.
    """
    marker = f'BINDATA_LABEL_{label}_data[]'
    if text.count(marker) != 1:
        raise ValueError(f"missing or duplicate {label}")
    start = text.index(marker)
    window = text[max(0, start - 400):start]
    compression = re.findall(r"COMPRESSION: (YES|NO)", window)
    sizes = re.findall(r"DATA SIZE \(bytes\): (\d+)", window)
    if not compression or not sizes:
        raise ValueError(f"missing storage declaration for {label}")
    expected = int(sizes[-1])
    compressed = compression[-1] == 'YES'
    if not 0 < expected <= MAX_ARRAY_BYTES:
        raise ValueError(f'{label}: asset exceeds the {MAX_ARRAY_BYTES} byte extraction limit')
    declaration = re.match(re.escape(marker) + r"\s*=\s*\{([^}]*)\};", text[start:], re.S)
    if not declaration:
        raise ValueError(f'{label}: malformed byte-array declaration')
    tokens = declaration[1].strip().rstrip(',').split(',')
    if any(not re.fullmatch(r"\s*0x[0-9a-fA-F]{2}\s*", x) for x in tokens):
        raise ValueError(f'{label}: non-byte token in generated array')
    raw = bytes(int(item, 16) for item in tokens)
    if compressed:
        stored = re.findall(r"COMPRESSED SIZE \(bytes\): (\d+)", window)
        if not stored or len(raw) != int(stored[-1]):
            raise ValueError(f'{label}: compressed storage size mismatch')
        inflater = zlib.decompressobj(-15)
        data = inflater.decompress(raw, expected + 1)
        # NVIDIA BINDATA stores raw DEFLATE followed by the gzip CRC32/ISIZE
        # trailer (the gzip header is omitted). Validate both trailer fields.
        if not inflater.eof or len(inflater.unused_data) != 8 or inflater.unconsumed_tail:
            raise ValueError(f'{label}: truncated, trailing or oversized compressed stream')
        crc, size = struct.unpack('<II', inflater.unused_data)
        if size != expected or crc != zlib.crc32(data):
            raise ValueError(f'{label}: compressed checksum or size mismatch')
    else:
        data = raw
    if len(data) != expected:
        raise ValueError(f"{label}: inflated {len(data)} bytes, header says {expected}")
    return data


def build_bundle(source_text: str, signature_size: int = 384) -> bytes:
    """Wrap the production BooterLoad records in the header the loader expects.

    Ported unchanged from gpu-unlock's extract_boot_assets.build_bundle. Every
    range the header advertises is re-checked against the image before it is
    emitted, so a source whose tables moved cannot produce a bundle that the
    Falcon would read out of bounds.
    """
    image = _array_bytes(source_text, "IMAGE_PROD")
    header = _array_bytes(source_text, "HEADER_PROD")
    signatures = _array_bytes(source_text, "SIG_PROD")
    patch_loc = _array_bytes(source_text, "PATCH_LOC")
    patch_meta = _array_bytes(source_text, "PATCH_META")
    num_sigs = _array_bytes(source_text, "NUM_SIGS")
    if len(header) != 36 or len(patch_loc) != 4 or len(patch_meta) != 12 or len(num_sigs) != 4:
        raise ValueError("unexpected BooterLoad record size")
    fields = struct.unpack("<9I", header)
    loc = struct.unpack("<I", patch_loc)[0]
    _fuse, engine, ucode = struct.unpack("<3I", patch_meta)
    count = struct.unpack("<I", num_sigs)[0]
    if not count or len(signatures) != count * signature_size or fields[4] != 1 or not ucode:
        raise ValueError('unsupported production Booter signature/application table')
    if loc < fields[2] or loc + signature_size > fields[2] + fields[3] or fields[2] + fields[3] > len(image):
        raise ValueError('signature patch is outside DMEM image')
    for offset, size in ((fields[0], fields[1]), (fields[2], fields[3]), (fields[5], fields[6])):
        if offset + size > len(image) or offset % 256 or size % 256:
            raise ValueError('invalid Falcon transfer range')
    hdr = struct.pack(
        "<14I",
        fields[0], fields[1], fields[2], fields[3], fields[4], fields[5], fields[6],
        fields[7], fields[8], loc, ucode, engine, count, len(signatures),
    )
    prefix = struct.pack("<II", BUNDLE_MAGIC, 1) + hdr + struct.pack("<II", len(image), len(signatures))
    return prefix + image + signatures


def read_source_archive(archive_path: Path) -> dict[str, str]:
    """Pull just the SOURCES members out of the open-kernel-module tar.xz."""
    wanted = {f"{SOURCE_ROOT}/{name}" for name in SOURCES}
    texts: dict[str, str] = {}
    found: set[str] = set()
    with tarfile.open(archive_path, mode="r:xz") as archive:
        for member in archive:
            # The archive prefixes every path with the package directory, so
            # match on the tail we actually care about. `found` records that
            # tail, not member.name: the completeness check below has to
            # compare like with like.
            match = next((w for w in wanted if member.name.endswith(w)), None)
            if match is None:
                continue
            if member.name in texts:
                raise ValueError(f"duplicate source member: {member.name}")
            if not member.isfile() or member.size > MAX_MEMBER_BYTES:
                raise ValueError(f"not a regular file in source archive: {member.name}")
            stream = archive.extractfile(member)
            if stream is None:
                raise ValueError(f"could not read source member: {member.name}")
            texts[member.name] = stream.read().decode('ascii')
            found.add(match)
    missing = sorted(wanted - found)
    if missing:
        raise ValueError(f"missing source member: {', '.join(missing)}")
    return {Path(name).name: text for name, text in texts.items()}


def payload_offset(installer: Path) -> int:
    """Offset of the makeself payload after its shell header."""
    with installer.open("rb") as stream:
        header = stream.read(HEADER_BYTES)
    version = re.search(rb"^version_string=([0-9.]+)$", header, re.M)
    skip = re.search(rb"^skip=(\d+)$", header, re.M)
    if not version or not skip:
        raise ValueError("not an NVIDIA makeself installer")
    if version[1].decode() != VERSION:
        raise ValueError(f"installer version is {version[1].decode()}, expected {VERSION}")
    # The installer extracts with `tail -n +$skip`, so the payload starts
    # after skip - 1 header lines.
    offset = 0
    for _ in range(int(skip[1]) - 1):
        newline = header.find(b"\n", offset)
        if newline < 0:
            raise ValueError("installer header is shorter than its skip count")
        offset = newline + 1
    return offset


def read_members(archive: tarfile.TarFile, names: tuple[str, ...]) -> dict[str, bytes]:
    wanted = set(names)
    result: dict[str, bytes] = {}
    for member in archive:
        if member.name not in wanted:
            continue
        if member.name in result:
            raise ValueError(f"duplicate installer member: {member.name}")
        if not member.isfile() or member.size > MAX_MEMBER_BYTES:
            raise ValueError(f"not a regular file in installer: {member.name}")
        stream = archive.extractfile(member)
        if stream is None:
            raise ValueError(f"could not read installer member: {member.name}")
        result[member.name] = stream.read()
    missing = sorted(wanted - result.keys())
    if missing:
        raise ValueError(f"missing installer member: {', '.join(missing)}")
    return result


def extract_installer(installer: Path, names: tuple[str, ...]) -> dict[str, bytes]:
    """Read the zstd-compressed tar payload of the installer, streaming."""
    if shutil.which("zstd") is None:
        raise RuntimeError("the 'zstd' binary is required to read the installer payload")
    offset = payload_offset(installer)
    with installer.open("rb") as stream:
        stream.seek(offset)
        process = subprocess.Popen(["zstd", "-dc"], stdin=stream, stdout=subprocess.PIPE)
        try:
            with tarfile.open(fileobj=process.stdout, mode="r|") as archive:
                result = read_members(archive, names)
            if process.wait() != 0:
                raise ValueError("zstd could not read the installer payload")
            return result
        finally:
            if process.stdout:
                process.stdout.close()
            if process.poll() is None:
                process.kill()
                process.wait()


def read_boot_assets(texts: dict[str, str]) -> dict[str, bytes]:
    """The GA100 slice of gpu-unlock's extract_assets()."""
    blobs: dict[str, bytes] = {}

    ga100_boot = texts['g_bindata_kgspGetBinArchiveGspRmBoot_GA100.c']
    # GA100's GspRmBoot arrays are the non-_PROD variants and gpu-unlock
    # uploads them without re-interpreting the descriptor, so no descriptor
    # layout is asserted here: asserting an unverified geometry would only
    # turn a working extraction into a spurious failure. _array_bytes already
    # pins each array to the size the generator recorded.
    blobs['gsp_boot_ga100.bin'] = _array_bytes(ga100_boot, 'UCODE_IMAGE')
    blobs['gsp_boot_desc_ga100.bin'] = _array_bytes(ga100_boot, 'UCODE_DESC')

    blobs['booter_load_ga100.bin'] = build_bundle(
        texts['g_bindata_kgspGetBinArchiveBooterLoadUcode_GA100.c'])

    loader = texts['g_bindata_ksec2GetBinArchiveBlUcode_TU102.c']
    # The generic loader is only safe to reuse across families while its
    # descriptor stays the one this extraction was audited against.
    if not re.search(r'UCODE_DESC_data\s*=\s*\{\s*0xfd,\s*0,\s*\{\s*0x0,\s*0x200,\s*0x200,\s*0x100\s*}', loader):
        raise ValueError('unsupported generic loader descriptor')
    falcon_loader = _array_bytes(loader, 'UCODE_IMAGE')
    if len(falcon_loader) != 768:
        raise ValueError(f'unexpected generic Falcon loader size: {len(falcon_loader)}')
    blobs['falcon_loader.bin'] = falcon_loader
    return blobs


def extract(inputs: Path, output: Path) -> list[str]:
    installer = inputs / NV_INSTALLER
    source = inputs / NV_SOURCE
    for path in (installer, source):
        if not path.exists():
            raise FileNotFoundError(f"missing input {path}; run firmware/fetch_artifacts.py first")

    blobs = read_boot_assets(read_source_archive(source))

    members = extract_installer(installer, INSTALLER_MEMBERS)
    blobs['gsp_tu10x.bin'] = members['firmware/gsp_tu10x.bin']
    blobs['NVIDIA-LICENSE'] = members['LICENSE']

    produced = set(blobs)
    if produced != set(OUTPUTS):
        raise RuntimeError(f"produced {sorted(produced)}, expected {sorted(OUTPUTS)}")

    output.mkdir(parents=True, exist_ok=True)
    for name in OUTPUTS:
        (output / name).write_bytes(blobs[name])
    return list(OUTPUTS)


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__,
                                    formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--inputs", type=Path, default=Path("build/artifacts"),
                        help="cache directory holding the two NVIDIA inputs "
                             "(default: %(default)s)")
    parser.add_argument("--output", type=Path, required=True,
                        help="directory for the extracted firmware")
    args = parser.parse_args()
    try:
        for name in extract(args.inputs, args.output):
            print(name)
    except (OSError, ValueError, RuntimeError, tarfile.TarError, zlib.error) as error:
        parser.exit(1, f"extraction failed: {error}\n")
    return 0


if __name__ == "__main__":
    sys.exit(main())
