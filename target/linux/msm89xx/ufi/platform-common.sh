# SPDX-License-Identifier: GPL-2.0-only
REQUIRE_IMAGE_METADATA=1
RAMFS_COPY_BIN="$RAMFS_COPY_BIN sha256sum head"
RAMFS_COPY_DATA="$RAMFS_COPY_DATA /usr/share/ufi/pcb /usr/share/ufi/layout-v1"

ufi_match_layout() {
	local sys="$1" spec="$2" n label start sectors part
	while read -r n label start sectors; do
		part="$sys/mmcblk0p$n"
		grep -qx "PARTNAME=$label" "$part/uevent" &&
			[ "$(cat "$part/start")" = "$start" ] &&
			[ "$(cat "$part/size")" = "$sectors" ] || {
			echo "Unexpected eMMC partition p$n ($label)" >&2
			return 1
		}
	done < "$spec"
	set -- "$sys"/mmcblk0p*
	[ "$#" -eq 14 ]
}

ufi_identify() {
	case "$(cat /usr/share/ufi/pcb)" in UFI001C_MB_V01|UFI003C_MB_V02) ;; *) return 1 ;; esac
		[ "$(cat /tmp/sysinfo/board_name)" = thwc,ufi001c ] &&
		grep -Eq '(^| )root=/dev/mmcblk0p14( |$)' /proc/cmdline &&
		[ -b /dev/mmcblk0p12 ] && [ -b /dev/mmcblk0p14 ] &&
		ufi_match_layout /sys/class/block /usr/share/ufi/layout-v1
}

ufi_get() { tar -xOf "$1" "$2"; }
ufi_hash() { sha256sum | cut -d' ' -f1; }
