#!/usr/bin/env bash
# No block devices. Run the target validation and writer against disposable files.
set -euo pipefail
image=$1
pcb=$2
boot=$3
raw=$4
src=target/linux/msm89xx/ufi
case "$pcb" in
    UFI001C_MB_V01) spec=$src/layout-v1; wrong=$src/layout-ufi003c-v1; other=UFI003C_MB_V02 ;;
    UFI003C_MB_V02) spec=$src/layout-ufi003c-v1; wrong=$src/layout-v1; other=UFI001C_MB_V01 ;;
    *) exit 1 ;;
esac
RAMFS_COPY_BIN= RAMFS_COPY_DATA=
. "$src/platform-common.sh"
. "$src/platform-squashfs.sh"
tmp=$(mktemp -d)
trap 'rm -rf -- "$tmp"' EXIT
reject() {
    if "$@"; then echo "Unexpected success: $*" >&2; exit 1; fi
}
while read -r n label start sectors; do
    part=$tmp/sys/mmcblk0p$n
    mkdir -p "$part"
    echo "PARTNAME=$label" > "$part/uevent"
    echo "$start" > "$part/start"
    echo "$sectors" > "$part/size"
done < "$spec"
ufi_match_layout "$tmp/sys" "$spec"
reject ufi_match_layout "$tmp/sys" "$wrong"
echo 0 > "$tmp/sys/mmcblk0p12/start"
reject ufi_match_layout "$tmp/sys" "$spec"

fwtool -i "$tmp/meta" "$image"
jq -e '.supported_devices | index("thwc,ufi001c") != null' "$tmp/meta"
ufi_sq_verify "$image" "$pcb" "$spec"
ufi_ts_version_ok 1.106.4-r2 1.106.4-r2
ufi_ts_version_ok 1.99.8-r2 1.106.4-r2
reject ufi_ts_version_ok 1.110.1-r1 1.106.4-r2
reject ufi_ts_version_ok 1.106.4-r3 1.106.4-r2
reject ufi_ts_version_ok unknown 1.106.4-r2
reject ufi_sq_verify "$image" "$other" "$spec"
reject ufi_sq_verify "$image" "$pcb" "$wrong"
head -c 4096 "$image" > "$tmp/short"
reject ufi_sq_verify "$tmp/short" "$pcb" "$spec"
mkdir "$tmp/archive"
tar -xf "$image" -C "$tmp/archive"
cmp "$boot" "$tmp/archive/boot.img"
offset=$(stat -c %s "$tmp/archive/root.squashfs")
cmp -n "$offset" "$raw" "$tmp/archive/root.squashfs"
test "$(stat -c %s "$raw")" -eq $((offset + 4096))

# Both reset and preservation must write exactly the new firmware prefix.
root=$tmp/root.partition
kernel=$tmp/boot.partition
truncate -s "$((offset + 1048576))" "$root"
echo old > "$kernel"
ufi_sq_write "$image" "$root" "$kernel" ""
cmp "$boot" "$kernel"
cmp -n "$((offset + 4096))" "$raw" "$root"
mkdir -p "$tmp/etc/config"
echo "uci-test-$pcb" > "$tmp/etc/config/network"
echo 'fixture' > "$tmp/etc/shadow"
mkdir -p "$tmp/etc/tailscale"
echo 'synthetic fixture' > "$tmp/etc/tailscale/tailscaled.state"
tar -cf - -C "$tmp" etc/config/network etc/shadow etc/tailscale/tailscaled.state | gzip -n > "$tmp/tailnet"
(cd "$tmp" && ufi_ts_same_file "$tmp/tailnet" etc/tailscale/tailscaled.state)
echo changed >> "$tmp/etc/tailscale/tailscaled.state"
(cd "$tmp" && reject ufi_ts_same_file "$tmp/tailnet" etc/tailscale/tailscaled.state)
tar -cf - -C "$tmp" etc/config/network etc/shadow | gzip -n > "$tmp/backup"
tar -cf - -C "$tmp" etc/shadow | gzip -n > "$tmp/no-network"
reject ufi_sq_write "$image" "$root" "$kernel" "$tmp/no-network"
tar -cf - -C "$tmp" etc/config/network | gzip -n > "$tmp/no-shadow"
reject ufi_sq_write "$image" "$root" "$kernel" "$tmp/no-shadow"
echo corrupt > "$tmp/invalid"
reject ufi_sq_write "$image" "$root" "$kernel" "$tmp/invalid"
cmp -n "$((offset + 4096))" "$raw" "$root"
ufi_sq_write "$image" "$root" "$kernel" "$tmp/backup"
cmp "$boot" "$kernel"
cmp -n "$offset" "$root" "$tmp/archive/root.squashfs"
dd if="$root" bs=65536 skip=$((offset / 65536)) 2>/dev/null |
    { head -c "$(stat -c %s "$tmp/backup")" > "$tmp/recovered"; cat >/dev/null; }
cmp "$tmp/backup" "$tmp/recovered"
tar -xzOf "$tmp/recovered" etc/config/network | cmp - "$tmp/etc/config/network"

# Refresh metadata so these tests reach the payload checks.
bad_package() {
    tar --format=ustar -C "$tmp/archive" -cf "$tmp/bad" CONTROL boot.img root.squashfs
    fwtool -I "$tmp/meta" "$tmp/bad"
    reject ufi_sq_verify "$tmp/bad" "$pcb" "$spec"
}
cp "$tmp/archive/CONTROL" "$tmp/original"
sed -i 's/UFI-SQUASHFS-TS-v1/UFI-SQUASHFS-v1/' "$tmp/archive/CONTROL"
bad_package
sed -i 's/UFI-SQUASHFS-v1/UFI-EXT4-v1/' "$tmp/archive/CONTROL"
bad_package
cp "$tmp/original" "$tmp/archive/CONTROL"
printf x >> "$tmp/archive/boot.img"
bad_package
cp "$boot" "$tmp/archive/boot.img"
printf '\0\0\0\0\0\0\0\0' | dd of="$tmp/archive/root.squashfs" bs=1 seek=40 conv=notrunc
bad_package
# Even a self-consistent digest must not allow a bogus overlay offset.
digest=$(ufi_hash < "$tmp/archive/root.squashfs")
awk -v hash="$digest" '{$6=hash;print}' "$tmp/original" > "$tmp/archive/CONTROL"
bad_package
echo "Passed $pcb SquashFS validation, reset, backup handoff and negative tests."
