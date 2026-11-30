#!/usr/bin/env python3
"""Pack a JZ02_V10 diagnostic p22 candidate. Stock aboot's ARM64 handoff is unverified."""

import argparse
import gzip
import hashlib
from pathlib import Path
import stat
import struct
import tempfile
import zlib


PAGE = 2048
P22_SIZE = 16 * 1024 * 1024
# The stock addresses are for a 32-bit zImage. Keep the ARM64 Image, initrd
# and FDT disjoint below the first fixed reserved range in the JZ02 DTS.
KERNEL_BASE = 0x80200000  # 2 MiB aligned, leaving the first 2 MiB clear.
RAMDISK_ADDR, TAGS_ADDR, RESERVED_START = 0x84000000, 0x85000000, 0x86000000
SECOND_ADDR = 0x80F00000  # Unused legacy field, second_size is always zero.
BOOT = struct.Struct("<8s10I16s512s32s")
CMDLINE = b"earlycon console=tty0 console=ttyMSM0,115200 rdinit=/init"
DT_ENTRY = struct.Struct("<6I")
# Stock QCDT v2 matches SoC, platform, subtype and SoC revision. The
# diagnostic image supplies the mainline JZ02 DTB for each original match.
MATCHES = [(soc, 8, subtype, 0) for soc in (206, 248, 249, 250) for subtype in (0, 256)]


def align(size, boundary):
    return (size + boundary - 1) // boundary * boundary


def padded(data):
    return data.ljust(align(len(data), PAGE), b"\0")


def require(condition, message):
    if not condition:
        raise ValueError(message)


def kernel_address(kernel):
    require(len(kernel) >= 64 and kernel[56:60] == b"ARM\x64", "expected a raw ARM64 Linux Image")
    text_offset, image_size, flags = struct.unpack_from("<3Q", kernel, 8)
    require(image_size >= 64 and not (flags & 1), "expected a sized little-endian ARM64 Image")
    addr = KERNEL_BASE + text_offset
    require(addr % 4 == 0, "unaligned kernel entry address")
    require(addr + max(image_size, len(kernel)) <= RAMDISK_ADDR,
            "ARM64 kernel area overlaps the diagnostic ramdisk")
    return addr


def verify_dtb(dtb):
    magic, size, nodes, strings, _, _, _, _, strings_size, nodes_size = struct.unpack_from(">10I", dtb)
    require(magic == 0xD00DFEED and size == len(dtb), "invalid DTB magic or total size")
    end = nodes + nodes_size
    require(end <= size and strings + strings_size <= size, "DTB blocks exceed total size")
    require(dtb[nodes:nodes + 8] == b"\0\0\0\1\0\0\0\0", "expected DTB root node")
    pos = nodes + 8
    while pos + 4 <= end:
        token, = struct.unpack_from(">I", dtb, pos)
        pos += 4
        if token == 4:  # FDT_NOP
            continue
        if token != 3:  # End of root properties.
            break
        length, name = struct.unpack_from(">II", dtb, pos)
        pos += 8
        require(pos + length <= end and name < strings_size, "invalid DTB root property")
        if dtb.startswith(b"compatible\0", strings + name, strings + strings_size):
            compatibles = dtb[pos:pos + length].split(b"\0")
            require(b"thwc,jz02v10" in compatibles, "DTB is not for thwc,jz02v10")
            return
        pos = align(pos + length, 4)
    raise ValueError("DTB root compatible is missing")


def verify_ramdisk(data):
    archive = gzip.decompress(data)
    pos = 0
    executable_init = False
    while pos + 110 <= len(archive):
        require(archive[pos:pos + 6] == b"070701", "expected gzip-compressed newc ramdisk")
        fields = [int(archive[i:i + 8], 16) for i in range(pos + 6, pos + 110, 8)]
        mode, length, namesize = fields[1], fields[6], fields[11]
        name_end = pos + 110 + namesize
        data_start = align(name_end, 4)
        require(namesize > 0 and data_start + length <= len(archive), "truncated newc member")
        require(archive[name_end - 1] == 0, "invalid newc name")
        name = archive[pos + 110:name_end - 1]
        if name in (b"init", b"./init", b"/init"):
            executable_init = stat.S_ISREG(mode) and bool(mode & 0o111) and length > 0
        if name == b"TRAILER!!!":
            require(executable_init, "ramdisk requires a regular executable /init")
            return
        pos = align(data_start + length, 4)
    raise ValueError("missing newc trailer")


def qcdt(dtb):
    padded_dtb = padded(dtb)
    table = bytearray(struct.pack("<4sII", b"QCDT", 2, len(MATCHES)))
    for match in MATCHES:
        table.extend(DT_ENTRY.pack(*match, PAGE, len(padded_dtb)))
    return padded(table) + padded_dtb


def android_id(*components):
    checksum = hashlib.sha1()
    for data in components:
        checksum.update(data)
        checksum.update(struct.pack("<I", len(data)))
    return checksum.digest().ljust(32, b"\0")


def verify_packed(image, kernel, ramdisk, dtb):
    magic, klen, ka, rlen, ra, slen, sa, tags, page, dlen, unused, name, cmd, digest = BOOT.unpack_from(image)
    require((magic, ka, ra, sa, tags, page) ==
            (b"ANDROID!", kernel_address(kernel), RAMDISK_ADDR, SECOND_ADDR, TAGS_ADDR, PAGE), "invalid boot header")
    require(slen == unused == 0 and not any(name) and cmd.rstrip(b"\0") == CMDLINE, "invalid boot parameters")
    require(not any(image[BOOT.size:PAGE]), "unexpected data in boot header padding")
    components = []
    pos = PAGE
    for size in (klen, rlen, slen, dlen):
        end = pos + size
        next_page = align(end, PAGE)
        require(next_page <= len(image) and not any(image[end:next_page]), "invalid boot component bounds")
        components.append(image[pos:end])
        pos = next_page
    require(pos == len(image) <= P22_SIZE, "invalid p22 image length")
    require(components[:3] == [kernel, ramdisk, b""], "kernel or ramdisk readback mismatch")
    require(android_id(*components) == digest, "Android image ID mismatch")
    table = components[3]
    require(struct.unpack_from("<4sII", table) == (b"QCDT", 2, len(MATCHES)), "invalid QCDT header")
    for i, match in enumerate(MATCHES):
        *ids, offset, length = DT_ENTRY.unpack_from(table, 12 + i * DT_ENTRY.size)
        require(tuple(ids) == match and offset == PAGE and offset + length == len(table), "invalid QCDT entry")
    require(table[PAGE:] == padded(dtb), "mainline DTB readback mismatch")
    require(not any(table[12 + len(MATCHES) * DT_ENTRY.size:PAGE]), "unexpected QCDT table padding")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--kernel", required=True, type=Path, help="raw ARM64 Linux Image")
    parser.add_argument("--dtb", required=True, type=Path, help="compiled mainline JZ02 DTB")
    parser.add_argument("--ramdisk", required=True, type=Path, help="gzip newc diagnostic initramfs")
    parser.add_argument("--output", required=True, type=Path, help="output Android boot image")
    args = parser.parse_args()
    try:
        inputs = [args.kernel, args.dtb, args.ramdisk]
        require(all(p.resolve() != args.output.resolve() for p in inputs), "output would replace an input")
        kernel, dtb, ramdisk = (p.read_bytes() for p in inputs)
        kaddr = kernel_address(kernel)
        verify_dtb(dtb)
        verify_ramdisk(ramdisk)
        table = qcdt(dtb)
        require(RAMDISK_ADDR + len(ramdisk) <= TAGS_ADDR, "ramdisk overlaps the diagnostic FDT")
        require(len(dtb) <= 2 * 1024 * 1024 and TAGS_ADDR + len(table) <= RESERVED_START,
                "DTB exceeds the diagnostic boot memory window")
        header = BOOT.pack(b"ANDROID!", len(kernel), kaddr, len(ramdisk), RAMDISK_ADDR,
                           0, SECOND_ADDR, TAGS_ADDR, PAGE, len(table), 0, b"", CMDLINE,
                           android_id(kernel, ramdisk, b"", table))
        image = padded(header) + padded(kernel) + padded(ramdisk) + table
        require(len(image) <= P22_SIZE, f"image exceeds the 16 MiB p22 capacity: {len(image)} bytes")
        with tempfile.TemporaryDirectory(dir=args.output.parent) as temp:
            staged = Path(temp) / "boot.img"
            staged.write_bytes(image)
            verify_packed(staged.read_bytes(), kernel, ramdisk, dtb)
            staged.replace(args.output)
        print(f"{args.output}: {len(image)} bytes, SHA-256 {hashlib.sha256(image).hexdigest()}")
        print(f"Diagnostic load addresses: kernel {kaddr:#x}, initrd {RAMDISK_ADDR:#x}, FDT {TAGS_ADDR:#x}")
        print("Packed diagnostic candidate. Stock JZ02 bootloader ARM64 handoff remains unverified.")
    except (OSError, ValueError, EOFError, struct.error, zlib.error) as error:
        parser.exit(1, f"pack-boot: {error}\n")


if __name__ == "__main__":
    main()
