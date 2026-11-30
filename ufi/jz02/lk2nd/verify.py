#!/usr/bin/env python3
"""Verify the JZ02_V10 p22 lk2nd probe as packaged, including both control DTBs."""

import argparse
import struct
import subprocess
import tempfile
from pathlib import Path


PAGE = 2048
P22_SIZE = 16 * 1024 * 1024
LK2ND_SLOT_SIZE = 512 * 1024
MODELS = {0: "JZ02_V10 MTP-000", 0x100: "JZ02_V10 MTP-100"}


def require(condition, reason):
    if not condition:
        raise ValueError(reason)


def property_value(path, fmt, node, prop):
    return subprocess.check_output(["fdtget", "-t", fmt, str(path), node, prop], text=True).strip()


def verify_dtb(path, blob, subtype):
    magic, length = struct.unpack_from(">II", blob)
    require(magic == 0xD00DFEED and 40 <= length <= len(blob), "invalid FDT header")
    path.write_bytes(blob[:length])
    for prop, value in (("qcom,msm-id", [206, 0]), ("qcom,board-id", [8, subtype])):
        cells = property_value(path, "x", "/", prop).split()
        require([int(cell, 16) for cell in cells] == value, f"wrong DT root {prop}")
    for prop, value in (("model", MODELS[subtype]), ("compatible", "thwc,jz02v10"),
                        ("lk2nd,dtb-files", "msm8916-thwc-jz02v10")):
        require(property_value(path, "s", "/lk2nd", prop) == value, f"wrong /lk2nd/{prop}")
    children = subprocess.check_output(["fdtget", "-l", str(path), "/lk2nd"], text=True)
    require(not children.strip(), "unexpected /lk2nd children in dedicated probe")


def verify(image):
    size_on_disk = image.stat().st_size
    require(PAGE <= size_on_disk <= P22_SIZE, "image outside p22 size limit")
    require(size_on_disk <= LK2ND_SLOT_SIZE, "image exceeds the lk2nd 512 KiB prefix")
    data = image.read_bytes()
    magic, kernel_size, _, ramdisk_size, _, second_size, _, _, page, dt_size, _ = (
        struct.unpack_from("<8s10I", data))
    require(magic == b"ANDROID!" and page == PAGE, "expected legacy 2048-byte Android header")
    require(kernel_size >= 0x28 and data[PAGE + 0x24:PAGE + 0x28] == b"\x18\x28\x6f\x01",
            "missing ARM32 zImage header marker")

    dt_start = PAGE
    for size in (kernel_size, ramdisk_size, second_size):
        dt_start += (size + PAGE - 1) // PAGE * PAGE
    require(60 <= dt_size <= len(data) - dt_start, "QCDT exceeds Android image")
    table = data[dt_start:dt_start + dt_size]
    require(struct.unpack_from("<4sII", table) == (b"QCDT", 2, 2),
            "expected a QCDT v2 table with exactly two entries")

    seen = set()
    ranges = []
    with tempfile.TemporaryDirectory() as work:
        for index in range(2):
            soc, board, subtype, revision, offset, length = struct.unpack_from(
                "<6I", table, 12 + index * 24)
            require((soc, board, revision) == (206, 8, 0) and subtype in MODELS,
                    f"unexpected QCDT entry {(soc, board, subtype, revision)}")
            require(subtype not in seen, f"duplicate subtype {subtype:#x}")
            seen.add(subtype)
            require(offset >= 60 and length >= 40 and offset + length <= dt_size,
                    f"DTB outside QCDT for subtype {subtype:#x}")
            ranges.append((offset, offset + length))
            verify_dtb(Path(work) / "control.dtb", table[offset:offset + length], subtype)
    first, second = sorted(ranges)
    require(first[1] <= second[0], "overlapping control DTBs")
    print(f"PASS: {image.name}, {len(data)} bytes; ARM32; QCDT v2; {', '.join(MODELS.values())}")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("image", type=Path)
    args = parser.parse_args()
    try:
        verify(args.image)
    except (OSError, struct.error, subprocess.CalledProcessError, ValueError) as error:
        parser.exit(1, f"image verification failed: {error}\n")
