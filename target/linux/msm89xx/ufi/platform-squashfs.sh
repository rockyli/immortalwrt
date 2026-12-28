# SPDX-License-Identifier: GPL-2.0-only
# The installed platform.sh starts with platform-common.sh. Both UFI profiles
# share a DT compatible, but the last GPT entry and radio firmware differ.

ufi_sq_verify() (
	set -o pipefail
	set -f
	local image="$1" pcb="$2" layout="$3" control size members bytes boot root
	size=$(wc -c < "$image") || return 1
	[ "$size" -le 134217728 ] && fwtool -q -i /dev/null "$image" || return 1
	members=$(tar -tf "$image") || return 1
	[ "$members" = "$(printf '%s\n' CONTROL boot.img root.squashfs)" ] || return 1
	[ "$(tar -tvf "$image" | grep -c '^-')" = 3 ] || return 1
	bytes=$(ufi_get "$image" CONTROL | wc -c) || return 1
	[ "$bytes" -le 512 ] || return 1
	control=$(ufi_get "$image" CONTROL) || return 1
	set -- $control
	[ "$#" = 7 ] && [ "$1" = UFI-SQUASHFS-v1 ] && [ "$2" = "$pcb" ] &&
		[ "$7" = "$(ufi_hash < "$layout")" ] || return 1
	for bytes in "$3" "$5"; do
		case "$bytes" in ''|0*|*[!0-9]*) return 1 ;; esac
		[ "$bytes" -le 125829120 ] || return 1
	done
	boot="$3"
	root="$5"
	[ "$boot" -ge 2048 ] && [ "$boot" -le 67108864 ] &&
		[ "$root" -ge 65536 ] && [ $((root % 65536)) -eq 0 ] || return 1

	# Drain each pipe even when only the header is needed (ash pipefail).
	[ "$(ufi_get "$image" boot.img | { head -c 8; cat >/dev/null; })" = 'ANDROID!' ] &&
		[ "$(ufi_get "$image" boot.img | wc -c)" -eq "$boot" ] &&
		[ "$(ufi_get "$image" boot.img | ufi_hash)" = "$4" ] &&
		[ "$(ufi_get "$image" root.squashfs | wc -c)" -eq "$root" ] &&
		[ "$(ufi_get "$image" root.squashfs | ufi_hash)" = "$6" ] || return 1

	# fstools reads the little-endian u64 at offset 40, not the tar length.
	# Check magic, XZ and exact padding before trusting the new overlay offset.
	local words
	words=$(ufi_get "$image" root.squashfs | {
		hexdump -v -n 48 -e '1/4 "%u\n"' || exit 1
		cat >/dev/null
	}) || return 1
	set -- $words
	[ "$#" = 12 ] && [ "$1" = 1936814952 ] && [ $(($6 & 65535)) = 4 ] &&
		[ "${12}" = 0 ] && [ "${11}" -ge 96 ] &&
		[ $(( (${11} + 65535) / 65536 * 65536 )) -eq "$root" ]
)

ufi_sq_backup_ok() (
	set -o pipefail
	local backup="$1" raw
	[ -s "$backup" ] && [ "$(wc -c < "$backup")" -le 16777216 ] || return 1
	# block_file_identify() in fstools only accepts gzip without extra flags.
	[ "$(hexdump -v -n 4 -e '1/1 "%02x"' "$backup")" = 1f8b0800 ] || return 1
	raw=$(gzip -dc "$backup" | wc -c) || return 1
	[ "$raw" -gt 0 ] && [ "$raw" -le 33554432 ] || return 1
	# Missing network settings would also suppress OpenStick initialization.
	tar -tzf "$backup" | awk '
		{ sub(/^(\.\/|\/)/,"") }
		$0=="etc/config/network" {net=1}
		$0=="etc/shadow" {auth=1}
		END {exit !(net && auth)}'
)

ufi_sq_live() {
	local overlay entry
	grep -Eq '(^| )rootfstype=squashfs( |$)' /proc/cmdline &&
	awk '$2=="/rom" && $3=="squashfs" {r=1}
	     $2=="/overlay" && $3=="f2fs" && $1 ~ /^\/dev\/loop[0-9]+$/ {d=1}
	     $2=="/" && $3=="overlay" {o=1}
	     END {exit !(r && d && o)}' /proc/mounts || return 1
	overlay=$(awk '$2=="/overlay" {print $1}' /proc/mounts) || return 1
	[ -d /sys/block ] || return 1
	for entry in /sys/block/loop*/loop/backing_file; do
		[ ! -f "$entry" ] || [ "$entry" = "/sys/block/${overlay##*/}/loop/backing_file" ] || {
			echo 'UFI: unmount other loop devices before upgrading.' >&2
			return 1
		}
	done
	return 0
}

platform_check_image() {
	ufi_identify && ufi_sq_live || {
		echo 'UFI: expected this PCB, factory p12/p14 layout and SquashFS/F2FS.' >&2
		return 74
	}
	ufi_sq_verify "$1" "$(cat /usr/share/ufi/pcb)" /usr/share/ufi/layout-v1 || {
		echo 'UFI: invalid SquashFS upgrade package, board, layout or checksum.' >&2
		return 74
	}
	awk '/^MemAvailable:/ {ok=($2 >= 49152)} END {exit !ok}' /proc/meminfo &&
		[ "$(wc -l < /proc/swaps)" -eq 1 ] || {
		echo 'UFI: stop swap and leave 48 MiB of available RAM after uploading.' >&2
		return 74
	}
}

ufi_sq_idle() {
	local part dev entry holders
	[ -d /sys/block ] &&
		awk '$2=="/rom" || $2=="/overlay" {busy=1} END {exit busy}' /proc/mounts || return 1
	for part in mmcblk0p12 mmcblk0p14; do
		dev=$(cat "/sys/class/block/$part/dev") || return 1
		awk -v dev="$dev" '$3==dev {busy=1} END {exit busy}' /proc/self/mountinfo || return 1
		holders=$(ls -A "/sys/class/block/$part/holders") || return 1
		[ -z "$holders" ] || return 1
	done
	for entry in /sys/block/loop*/loop/backing_file; do
		# The overlay loop auto-clears on unmount. Refuse other live loops
		# as well, since backing devices can have multiple names.
		[ ! -f "$entry" ] || return 1
	done
}

# Device paths come only from platform_do_upgrade. CI exercises this same
# streaming writer on regular files with the real image and a sample backup.
ufi_sq_write() (
	set -o pipefail
	local image="$1" rootdev="$2" bootdev="$3" backup="$4" control tail_len tail_sha
	control=$(ufi_get "$image" CONTROL) || return 1
	set -f
	set -- $control
	[ "$#" = 7 ] || return 1
	if [ -n "$backup" ]; then
		ufi_sq_backup_ok "$backup" || { echo 'UFI: invalid config backup' >&2; return 1; }
	else
		# Same reset marker as Fastboot, including zero at the next sector.
		backup=/tmp/ufi-reset-marker.$$
		trap 'rm -f "$backup"' EXIT
		dd if=/dev/zero of="$backup" bs=4096 count=1 || return 1
		printf '\336\255\300\336' | dd of="$backup" conv=notrunc || return 1
	fi
	tail_len=$(wc -c < "$backup") || return 1
	tail_sha=$(ufi_hash < "$backup") || return 1

	echo 'UFI: writing and checking SquashFS'
	ufi_get "$image" root.squashfs | dd of="$rootdev" bs=65536 conv=notrunc,fsync || return 1
	[ "$(head -c "$5" "$rootdev" | ufi_hash)" = "$6" ] || return 1
	echo 'UFI: initializing the new overlay'
	dd if="$backup" of="$rootdev" bs=65536 seek=$(($5 / 65536)) conv=notrunc,fsync || return 1
	[ "$(dd if="$rootdev" bs=65536 skip=$(($5 / 65536)) count=$(((tail_len + 65535) / 65536)) |
		{ head -c "$tail_len"; cat >/dev/null; } | ufi_hash)" = "$tail_sha" ] || return 1

	echo 'UFI: writing and checking boot'
	ufi_get "$image" boot.img | dd of="$bootdev" bs=65536 conv=notrunc,fsync || return 1
	[ "$(head -c "$3" "$bootdev" | ufi_hash)" = "$4" ] && sync
)

platform_do_upgrade() {
	local n=0
	# Run only after procd has moved /tmp and unmounted the old root.
	ufi_identify && awk '$2=="/" && $3=="tmpfs" {ok=1} END {exit !ok}' /proc/mounts &&
		[ "$(wc -l < /proc/swaps)" -eq 1 ] &&
		ufi_sq_verify "$1" "$(cat /usr/share/ufi/pcb)" /usr/share/ufi/layout-v1 || exit 1
	while ! ufi_sq_idle; do
		[ "$n" -lt 10 ] || { echo 'UFI: partitions still in use' >&2; exit 1; }
		n=$((n + 1))
		sleep 1
	done
	ufi_sq_write "$1" /dev/mmcblk0p14 /dev/mmcblk0p12 "$UPGRADE_BACKUP" || exit 1
}
