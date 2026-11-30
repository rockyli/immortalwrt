#!/usr/bin/env bash
# Build the first JZ02 boot probe from the 25.12.2 patched kernel, without an eMMC rootfs.
set -euo pipefail
export LC_ALL=C ARCH=arm64 CROSS_COMPILE=aarch64-linux-gnu-
root=$(git rev-parse --show-toplevel)
cd "$root"
generic=$root/target/linux/generic
target=$root/target/linux/msm89xx
probe=$root/ufi/jz02
work=$(mktemp -d "${RUNNER_TEMP:-/tmp}/jz02-kernel.XXXXXXXX")
out=${RUNNER_TEMP:-/tmp}/jz02-output
mkdir "$out"

version=6.12.103
archive=linux-$version.tar.xz
grep -Fx 'LINUX_VERSION-6.12 = .103' "$generic/kernel-6.12"
digest=$(awk -v key="LINUX_KERNEL_HASH-$version" '$1 == key {print $3}' "$generic/kernel-6.12")
[[ $digest =~ ^[0-9a-f]{64}$ ]]
cd "$work"
for mirror in https://cdn.kernel.org/pub/linux/kernel/v6.x https://sources.cdn.openwrt.org; do
    if curl -fsSL --retry 2 "$mirror/$archive" -o "$archive" &&
       echo "$digest  $archive" | sha256sum -c -; then
        break
    fi
done
echo "$digest  $archive" | sha256sum -c -
tar -xf "$archive"
kernel=$work/linux-$version
# Same overlays and patch order as Kernel/Patch/Default in include/quilt.mk.
for overlay in "$generic/files" "$generic/files-6.12" "$target/files" "$target/files-6.12"; do
    if [[ -d $overlay ]]; then cp -a "$overlay/." "$kernel/"; fi
done
for patches in "$generic/backport-6.12" "$generic/pending-6.12" "$generic/hack-6.12" "$target/patches-6.12"; do
    if [[ -f $patches/series ]]; then
        echo "Expected the 25.12.2 lexically ordered patch set: $patches" >&2
        exit 1
    fi
    "$root/scripts/patch-kernel.sh" "$kernel" "$patches"
done
"$root/scripts/kconfig.pl" + + "$generic/config-6.12" "$target/config-6.12" "$probe/diagnostic.config" > "$kernel/.config"
make -C "$kernel" olddefconfig
# The RAM image contains no modules. All paths providing its evidence must be built in.
for symbol in ARM64 BINFMT_ELF DEVTMPFS PROC_FS SYSFS CONFIGFS_FS BLK_DEV_INITRD RD_GZIP \
              SERIAL_MSM_CONSOLE USB_CHIPIDEA_MSM USB_CHIPIDEA_UDC PHY_QCOM_USB_HS \
              EXTCON_USB_GPIO USB_LIBCOMPOSITE USB_CONFIGFS USB_CONFIGFS_ACM USB_F_ACM USB_U_SERIAL; do
    grep -Fx "CONFIG_$symbol=y" "$kernel/.config"
done
grep -Fx '# CONFIG_MMC is not set' "$kernel/.config"
make -C "$kernel" -j"$(nproc)" Image
grep -Fx "$version-jz02-p22" "$kernel/include/config/kernel.release"

aarch64-linux-gnu-cpp -nostdinc -undef -D__DTS__ -x assembler-with-cpp \
    -I "$target/dts" -I "$kernel/include" -I "$kernel/scripts/dtc/include-prefixes" \
    "$probe/diagnostic.dts" -o "$work/diagnostic.dts"
dtc -I dts -O dtb -i "$target/dts" -o "$work/board.dtb" "$work/diagnostic.dts"
emmc=$(fdtget -t s "$work/board.dtb" /aliases mmc0)
[[ $(fdtget -t s "$work/board.dtb" "$emmc" status) == disabled ]]
bash "$probe/make-ramdisk.sh" "$work/ramdisk.cpio.gz"
image=JZ02_V10-25.12.2-p22-diagnostic.img
python3 "$probe/pack-boot.py" --kernel "$kernel/arch/arm64/boot/Image" --dtb "$work/board.dtb" \
    --ramdisk "$work/ramdisk.cpio.gz" --output "$out/$image"
cp "$kernel/.config" "$out/kernel.config"
cp "$probe/README.md" "$out/README.md"
git -C "$root" rev-parse HEAD > "$out/source.sha"
cd "$out"
sha256sum "$image" kernel.config README.md source.sha > SHA256SUMS
sha256sum -c SHA256SUMS
