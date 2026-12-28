#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-2.0-only
# Inputs are the same mkbootimg output and raw rootfs used for the Fastboot pair.
set -euo pipefail
boot=$1
root=$2
out=$3
layouts="$(dirname "$0")/../target/linux/msm89xx/ufi"
case "$4" in
    openstick-ufi001c) pcb=UFI001C_MB_V01; layout=$layouts/layout-v1 ;;
    openstick-ufi003)  pcb=UFI003C_MB_V02; layout=$layouts/layout-ufi003c-v1 ;;
    *) echo "Unknown UFI profile: $4" >&2; exit 1 ;;
esac
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
reader=$(command -v unsquashfs || command -v unsquashfs4)
"$reader" -cat "$root" usr/share/ufi/pcb > "$tmp/pcb"
printf '%s\n' "$pcb" | cmp - "$tmp/pcb"
"$reader" -cat "$root" usr/share/ufi/layout-v1 | cmp - "$layout"
ts_version=$("$reader" -cat "$root" lib/apk/db/installed |
    awk '/^P:/ {p=$0} p=="P:tailscale" && /^V:/ {print substr($0,3)}')
[[ $ts_version =~ ^[0-9]+\.[0-9]+\.[0-9]+-r[0-9]+$ ]]
"$reader" -cat "$root" etc/init.d/tailscale | grep -F -- '/etc/tailscale/tailscaled.state' >/dev/null

# fstools derives rootfs_data from bytes_used. Keep its first sector out of
# this payload so the upgrade handler can place a backup or a reset marker.
python3 - "$boot" "$root" "$layout" "$tmp/root.squashfs" <<'PY'
import os
import struct
import sys

boot, root, layout, output = sys.argv[1:]
with open(layout) as table:
    partitions = {(p[0], p[1]): int(p[3]) * 512 for p in map(str.split, table)}
with open(boot, 'rb') as f:
    header = f.read(2048)
    if (len(header) != 2048 or header[:8] != b'ANDROID!' or
            b'root=/dev/mmcblk0p14 rootfstype=squashfs ro rootwait' not in header or
            os.fstat(f.fileno()).st_size > partitions['12', 'boot']):
        sys.exit('Invalid SquashFS boot image for p12')
with open(root, 'rb') as f:
    header = f.read(96)
    if len(header) != 96 or header[:4] != b'hsqs' or struct.unpack_from('<H', header, 20)[0] != 4:
        sys.exit('Expected a raw XZ SquashFS image')
    used, = struct.unpack_from('<Q', header, 40)
    padded = (used + 65535) & ~65535
    if (not 96 <= used <= os.fstat(f.fileno()).st_size <= padded or
            padded > 120 * 1024**2 or partitions['14', 'rootfs'] - padded <= 100 * 1024**2):
        sys.exit('Invalid SquashFS size or insufficient room for F2FS on p14')
    f.seek(used)
    if any(f.read()):
        sys.exit('Unexpected nonzero data following SquashFS')
    f.seek(0)
    with open(output, 'wb') as dst:
        dst.write(f.read(used))
        dst.truncate(padded)
PY

cp "$boot" "$tmp/boot.img"
hash() { sha256sum "$1" | cut -d' ' -f1; }
printf 'UFI-SQUASHFS-TS-v1 %s %s %s %s %s %s %s\n' \
    "$pcb" "$(stat -c %s "$tmp/boot.img")" "$(hash "$tmp/boot.img")" \
    "$(stat -c %s "$tmp/root.squashfs")" "$(hash "$tmp/root.squashfs")" \
    "$(hash "$layout")" "$ts_version" > "$tmp/CONTROL"
tar --format=ustar --owner=0 --group=0 --numeric-owner --mtime="@${SOURCE_DATE_EPOCH:-0}" \
    -C "$tmp" -cf "$tmp/upgrade.tar" CONTROL boot.img root.squashfs
# Leave room for the fwtool metadata and signature within the 128 MiB limit.
test "$(stat -c %s "$tmp/upgrade.tar")" -le $((128 * 1024 * 1024 - 65536))
mv "$tmp/upgrade.tar" "$out"
