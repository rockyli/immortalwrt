#!/usr/bin/env bash
# Validate the final system image and its PSG dependencies on a disposable, unpacked image copy.
set -euo pipefail
dest=$1
board=$2
filesystem=${3:-ext4}
work=$(mktemp -d)
root=$work/root
mkdir "$root"
cleanup() {
    if mountpoint -q "$root"; then sudo umount "$root" || return 1; fi
    sudo rm -rf -- "$work"
}
trap cleanup EXIT
case "$board" in
    UFI001C_MB_V01) profile=ufi001c ;;
    UFI003C_MB_V02) profile=ufi003 ;;
    *) exit 1 ;;
esac
shopt -s nullglob
images=("$dest"/*-openstick-"$profile"-"$filesystem"-system.img)
manifests=("$dest"/*-openstick-"$profile".manifest)
[[ ${#images[@]} == 1 && ${#manifests[@]} == 1 ]]
simg2img "${images[0]}" "$work/system.raw"
case "$filesystem" in
    ext4) sudo mount -o loop,nodev,nosuid "$work/system.raw" "$root" ;;
    squashfs)
        sudo unsquashfs -no-progress -d "$root" "$work/system.raw"
        for tool in /sbin/firstboot /sbin/factoryreset /sbin/mount_root /usr/sbin/mkfs.f2fs; do
            test -x "$root$tool"
        done
        test ! -e "$root/etc/uci-defaults/00_rootfs_resizer"
        if grep -q '^rootfs-resizer ' "${manifests[0]}"; then exit 1; fi
        cmp "$root/etc/uci-defaults/openstick_tweak" feeds/openstick/utils/openstick-tweaks/files/openstick_tweak
        cmp "$root/lib/upgrade/keep.d/ufi-management" target/linux/msm89xx/ufi/keep-management
        grep -Fq 'platform_check_backup "${CONF_TAR}" "$IMAGE" || exit 1' "$root/sbin/sysupgrade"
        cat target/linux/msm89xx/ufi/platform-{common,squashfs}.sh | cmp - "$root/lib/upgrade/platform.sh"
        for file in sbin/sysupgrade lib/upgrade/stage2 lib/upgrade/do_stage2; do
            test -x "$root/$file"
            cmp "package/base-files/files/$file" "$root/$file"
        done
        grep -Fq 'PROG=/usr/sbin/rmtfs' "$root/etc/init.d/rmtfs"
        grep -Fq 'procd_set_param command $PROG -P -r -s' "$root/etc/init.d/rmtfs"
        for cmd in ip setsid pidof readlink cut tr grep mv sleep; do
            find "$root/bin" "$root/sbin" "$root/usr/bin" "$root/usr/sbin" -name "$cmd" -print -quit | grep -q .
        done
        bash ufi/check-rmtfs-handoff.sh "$root/lib/upgrade/platform.sh"
        ;;
    *) echo "Unsupported filesystem: $filesystem" >&2; exit 1 ;;
esac
[[ $(cat "$root/usr/share/ufi/pcb") == "$board" ]]

check_regmon() {
    local pkg=modemmanager version file
    version=$(manifest_version "$pkg")
    [[ $version == 1.24.0-r10 ]] || { echo "$board: unexpected $pkg $version" >&2; return 1; }
    check_installed "$pkg" "$version" ""
    for file in lib/netifd/proto/modemmanager.sh usr/share/ModemManager/modemmanager.common; do
        [[ -f $root/$file && ! -L $root/$file ]] || { echo "$board: invalid $file ($1)" >&2; return 1; }
        cmp "feeds/openstick/net/$pkg/files/$file" "$root/$file" || return 1
    done
    test -x "$root/lib/netifd/proto/modemmanager.sh"
    echo "$board $filesystem: $pkg $version matches tested registration and attach helpers ($1)"
}

check_at1() {
    local pkg=qmi-modem-410-init version files script init
    files="feeds/openstick/utils/$pkg/files"
    script="$root/usr/bin/$pkg"
    init="$root/etc/init.d/$pkg"
    version=$(manifest_version "$pkg")
    [[ $version == 1.1-r6 ]] || { echo "$board: unexpected $pkg $version" >&2; return 1; }
    check_installed "$pkg" "$version" ""
    [[ -f $script && -x $script && ! -L $script && -f $init && -x $init && ! -L $init ]] || {
        echo "$board: missing or invalid $pkg executable or init script ($1)" >&2
        return 1
    }
    [[ $(readlink "$root/etc/rc.d/S95$pkg") == "../init.d/$pkg" ]] || {
        echo "$board: missing or invalid startup link for $pkg ($1)" >&2
        return 1
    }
    cmp "$files/$pkg.init" "$init" || return 1
    cmp "$files/$pkg.sh" "$script" || return 1
    if grep -Eiq 'wwan0at1|AT[+]CPMS' "$script"; then
        echo "$board: unexpected AT1 or SMS storage access in $pkg" >&2
        return 1
    fi
    echo "$board $filesystem: $pkg $version leaves AT1 and SMS storage alone ($1)"
}

manifest_version() {
    awk -v pkg="$1" -v board="$board" '
        $1 == pkg && $2 == "-" && NF == 3 { version=$3; count++ }
        END {
            if (count != 1) {
                printf "%s: expected one manifest entry for %s, found %d\n", board, pkg, count > "/dev/stderr"
                exit 1
            }
            print version
        }
    ' "${manifests[0]}"
}
kernel=$(manifest_version kernel)
[[ $kernel == 6.12.122~* ]] || { echo "$board: unexpected kernel $kernel" >&2; exit 1; }
modules=(kmod-tun kmod-inet-diag kmod-nft-tproxy kmod-netlink-diag)
db="$root/lib/apk/db/installed"
check_installed() {
    awk -v pkg="$1" -v ver="$2" -v dep="$3" '
        BEGIN { RS=""; FS="\n" }
        {
            name=version=deps=""
            for(i=1;i<=NF;i++) {
                if ($i ~ /^P:/) name=substr($i,3)
                if ($i ~ /^V:/) version=substr($i,3)
                if ($i ~ /^D:/) deps=" " substr($i,3) " "
            }
            if (name==pkg && version==ver && (dep=="" || index(deps," " dep " "))) found++
        }
        END {exit found!=1}
    ' "$db" || { echo "$board: image database mismatch for $1 $2 $3" >&2; return 1; }
}
radio_packages=("qcom-msm8916-modem-openstick-$profile-firmware"
                "qcom-msm8916-openstick-$profile-wcnss-firmware"
                "qcom-msm8916-wcnss-openstick-$profile-nv")
for pkg in "${radio_packages[@]}"; do
    version=$(manifest_version "$pkg")
    check_installed "$pkg" "$version" ""
done
foreign=$(awk -v profile="$profile" '
    {p=$1; sub(/^P:/,"",p)}
    p ~ /^qcom-msm8916-(modem-openstick-|openstick-|wcnss-openstick-)/ &&
        !index(p, "-openstick-" profile "-") {print p}
' "${manifests[0]}" "$db" | sort -u)
[[ -z "$foreign" ]] || { echo "$board: unexpected radio firmware: $foreign" >&2; exit 1; }
check_installed kernel "$kernel" ""
echo "$board installed kernel: $kernel"
for pkg in "${modules[@]}"; do
    version=$(manifest_version "$pkg")
    check_installed "$pkg" "$version" "kernel=$kernel"
    echo "$pkg $version requires kernel=$kernel (manifest and image DB verified)"
done

apk_name=luci-app-openclash-0.48.002.apk
curl --fail --location --retry 3 -o "$work/$apk_name" \
    "https://github.com/vernesong/OpenClash/releases/download/v0.48.002/$apk_name"
(cd "$work" && echo "f7ebbd43f9be15c5e6df26e5d0c03d50d0bb8f7fa4cc0d2c2bf048b08c0b155b  $apk_name" | sha256sum -c -)
sudo cp "$work/$apk_name" /usr/bin/qemu-aarch64-static "$root/tmp/"
sudo cp --remove-destination -L /etc/resolv.conf "$root/etc/resolv.conf"
apk=$(sudo find "$root" -type f -name apk -print -quit)
test -n "$apk"
guest() { sudo chroot "$root" /tmp/qemu-aarch64-static "$@"; }
guest_apk() { guest "${apk#"$root"}" "$@"; }

if [[ "$filesystem" == squashfs ]]; then
    # Exercise this image's own tools, without passing a block device to the guest.
    packages=("$dest"/*-openstick-"$profile"-squashfs-sysupgrade.tar)
    [[ ${#packages[@]} == 1 ]]
    sudo cp "${packages[0]}" "$root/tmp/upgrade.tar"
    for script in /lib/upgrade/platform.sh /lib/upgrade/stage2 /lib/upgrade/do_stage2 /sbin/sysupgrade; do
        guest /bin/busybox ash -n "$script"
    done
    guest /usr/bin/fwtool -q -i /tmp/upgrade.meta /tmp/upgrade.tar
    [[ $(guest /bin/busybox tar -tf /tmp/upgrade.tar) == $'CONTROL\nboot.img\nroot.squashfs' ]]
    [[ $(guest /bin/busybox tar -tvf /tmp/upgrade.tar | grep -c '^-') == 3 ]]
    guest /bin/busybox tar -xOf /tmp/upgrade.tar root.squashfs |
        cmp -n "$(($(stat -c %s "$work/system.raw") - 4096))" - "$work/system.raw"
    for tool in head sha256sum hexdump fwtool gzip tar dd; do
        sudo find "$root/bin" "$root/sbin" "$root/usr/bin" "$root/usr/sbin" -name "$tool" -print |
            grep -q "/$tool$"
    done
    sudo rm "$root/tmp/upgrade.tar" "$root/tmp/upgrade.meta"
    echo "$board: target BusyBox and fwtool validated the SquashFS package"
fi

# Derive the ABI-suffixed package names from this image so the gate also
# catches missing or multiple ABI generations when updating the pinned feeds.
mapfile -t runtime_libs < <(awk '$1 ~ /^libucode[0-9]+$/ {print $1}' "${manifests[0]}")
[[ ${#runtime_libs[@]} == 1 ]]
runtime=(ucode "${runtime_libs[0]}" ucode-mod-lua luci-base luci-lua-runtime luci-compat)

# Check the security baseline against both the manifest and the installed DB.
# The online feed may still have older builds of these packages.
check_security() {
    local pkg version
    local -A expected=(
        [uhttpd]=2026.11.05~93b05e0b-r3
        [dnsmasq-full]=2.93-r6
        [procd]=2026.03.13~58eb263d-r2
        [dropbear]=2026.95-r2
        [odhcpd-ipv6only]=2026.12.14~f2d9ebda-r1
        [wpad-basic-wolfssl]=2025.08.26~ca266cc2-r11
        [libustream-openssl20201210]=2026.03.01~99f1c0db-r2
    )
    for pkg in "${!expected[@]}"; do
        version=$(manifest_version "$pkg")
        [[ $version == "${expected[$pkg]}" ]] || {
            echo "$board: expected $pkg ${expected[$pkg]}, found $version" >&2
            return 1
        }
        check_installed "$pkg" "$version" ""
        echo "$board: verified $pkg $version"
    done
}

check_luci() {
    local pkg version
    [[ $(awk '/^P:libucode[0-9]+$/ {print substr($0,3)}' "$db") == "${runtime_libs[0]}" ]]
    for pkg in "${runtime[@]}" openssl-util uhttpd; do
        version=$(manifest_version "$pkg")
        check_installed "$pkg" "$version" ""
    done
    [[ $(guest /usr/bin/ucode -e 'print(type(require("lua")), "\n")') == object ]]
    echo "$board: image package versions match and the Lua bridge loads"
}

# SquashFS needs the Tailnet client before the first package download.
# The upgrade root was compared byte-for-byte with this same factory root.
check_tailnet() {
    local phase=$1 pkg version cli state
    version=$(awk -v RS='' -v FS='\n' '
        /(^|\n)P:tailscale(\n|$)/ {
            for (i=1; i<=NF; i++) if ($i ~ /^V:/) print substr($i,3)
        }
    ' "$db")
    if [[ $phase == factory ]]; then
        [[ $version == 1.106.4-r2 ]] || { echo "$board: expected tailscale 1.106.4-r2, found $version" >&2; exit 1; }
        for pkg in tailscale ip-full ss ca-bundle; do
            check_installed "$pkg" "$(manifest_version "$pkg")" ""
        done
        state=$(sudo find "$root" -xdev \( -name tailscaled.state -o -name 'tailscaled.state.*' \
            -o -path "$root/etc/tailscale/*" ! -type d \) -print -quit)
        if [[ -n "$state" ]] || sudo grep -Eq '^[[:space:]]*option[[:space:]].*tskey-' "$root/etc/config/tailscale"; then
            echo "$board: unexpected Tailnet identity or state in image" >&2
            exit 1
        fi
    fi

    [[ -s "$root/etc/config/tailscale" && -x "$root/etc/init.d/tailscale" ]]
    [[ $(readlink "$root/etc/rc.d/S80tailscale") == ../init.d/tailscale ]]
    [[ -x "$root/usr/sbin/tailscaled" && -L "$root/usr/sbin/tailscale" ]]
    [[ $(readlink "$root/sbin/ip") == */libexec/ip-full ]]
    grep -Fq '/etc/tailscale/tailscaled.state' "$root/etc/config/tailscale"
    guest /sbin/ip -V
    guest /usr/sbin/ss -V
    grep -qx -- '-----BEGIN CERTIFICATE-----' "$root/etc/ssl/certs/ca-certificates.crt"
    cli=$(guest /usr/sbin/tailscale version | sed -nE '1s/^v?([0-9]+(\.[0-9]+)+).*/\1/p')
    [[ -n "$cli" && "$cli" == "${version%-r*}" ]] || {
        echo "$board $phase: Tailscale CLI $cli does not match APK $version" >&2
        exit 1
    }
    echo "$board $phase: Tailscale $version, startup link, CA bundle, ip-full and ss verified"
}

excluded=(luci-app-tailscale-community luci-app-tailscale luci-app-openclash mihomo)
if [[ "$filesystem" == squashfs ]]; then
    check_tailnet factory
else
    excluded+=(tailscale)
fi
for pkg in "${excluded[@]}"; do
    if awk -v p="$pkg" '$1 == p {found=1} END {exit !found}' "${manifests[0]}" ||
       grep -Fxq "P:$pkg" "$db"; then
        echo "$board: factory image contains deployment-managed package $pkg" >&2
        exit 1
    fi
done
core=$(sudo find "$root" -xdev \( -type f -o -type l \) \( -name clash_meta -o -name mihomo \) -print -quit)
[[ -z "$core" ]] || { echo "$board: factory image contains ${core#"$root"}" >&2; exit 1; }

check_security
check_luci
check_at1 factory
check_regmon factory
[[ -s "$root/lib/libustream-ssl.so" && -x "$root/usr/bin/openssl" ]]
for file in /etc/uhttpd.key /etc/uhttpd.crt; do
    [[ ! -e "$root$file" && ! -L "$root$file" ]]
done
# Apply the board default to the disposable root via its own UCI binary.
uci() { guest /sbin/uci "$@"; }
( . "$root/etc/uci-defaults/99-ufi-https" )
listeners=$(uci get uhttpd.main.listen_https)
for addr in '0.0.0.0:443' '[::]:443'; do
    [[ " $listeners " == *" $addr "* ]]
done
cat "$root/etc/apk/repositories.d/distfeeds.list"
guest_apk --version
guest_apk update
for pkg in tree nano; do guest_apk add --simulate "$pkg"; done

# PSG OpenClash, Tailscale, LuCI and operations dependencies. Pin the installed kernel ABI.
deps=(bash dnsmasq-full curl ca-bundle ip-full ruby ruby-yaml unzip luci-compat luci luci-base ss
      tailscale luci-app-tailscale-community)
transaction=(--allow-untrusted "/tmp/$apk_name" "kernel=$kernel" "${modules[@]}" "${deps[@]}")
guest_apk add --simulate "${transaction[@]}"
# Exercise actual installed libraries after dependency resolution. Device service
# setup, authentication and firewall behavior are verified on the boards.
# The runner builds the full host apk alongside the minimal target apk.
# Suppress package scripts on the runner while applying the same request.
sudo "$PWD/staging_dir/host/bin/apk" --root "$root" --arch aarch64_generic add \
    --no-scripts --no-commit-hooks --allow-untrusted "$work/$apk_name" \
    "kernel=$kernel" "${modules[@]}" "${deps[@]}"
check_security
check_luci
check_at1 after-psg
check_regmon after-psg
if [[ "$filesystem" == squashfs ]]; then check_tailnet after-psg; fi
[[ -s "$root/usr/lib/lua/luci/controller/openclash.lua" ]]
[[ -s "$root/usr/share/rpcd/acl.d/luci-app-openclash.json" ]]
for pkg in tailscale luci-app-tailscale-community luci-app-openclash; do
    guest_apk info -e "$pkg"
done
ts_cli=$(sudo find "$root/usr" \( -type f -o -type l \) -name tailscale -print -quit)
[[ -n "$ts_cli" ]]
guest "${ts_cli#"$root"}" version
menu="$root/usr/share/luci/menu.d/luci-app-tailscale-community.json"
jq -er 'keys[] | select(endswith("/tailscale"))' "$menu"
echo "$board: PSG applications installed in the test copy and the Lua bridge still loads"
