#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-2.0-only
set -euo pipefail

if [[ $# -ne 1 ]]; then
    echo "Usage: $0 OUTPUT.cpio.gz" >&2
    exit 2
fi

export LC_ALL=C
umask 022
source_dir=$(cd -- "$(dirname -- "$0")" && pwd)
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT
root="$work/root"
mkdir -p "$root/dev" "$root/sys"
"${CC:-aarch64-linux-gnu-gcc}" -std=c11 -Os -static -s -Wall -Wextra -Werror \
    -Wl,--build-id=none -o "$root/init" "$source_dir/init.c"

readelf -h "$root/init" > "$work/elf-header"
readelf -lW "$root/init" > "$work/program-headers"
if ! grep -Eq 'Machine: +AArch64$' "$work/elf-header" || grep -qw INTERP "$work/program-headers"; then
    echo "Expected a static AArch64 /init" >&2
    exit 1
fi

(
    cd "$root"
    touch -d @0 dev sys init
    printf '%s\n' dev sys init | cpio --quiet --reproducible --owner=0:0 -o -H newc
) | gzip -n -9 > "$work/initramfs.cpio.gz"
mv -- "$work/initramfs.cpio.gz" "$1"
