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
	[ "$#" = 8 ] && [ "$1" = UFI-SQUASHFS-TS-v1 ] && [ "$2" = "$pcb" ] &&
		printf '%s\n' "$8" | grep -Eq '^[0-9]+\.[0-9]+\.[0-9]+-r[0-9]+$' &&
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

# The only remote transport on a deployed stick can be this node itself.
# Never send keys, status JSON or profile contents to the console.
ufi_ts_version_ok() {
	awk -v installed="$1" -v nextver="$2" 'BEGIN {
		if (installed !~ /^[0-9]+\.[0-9]+\.[0-9]+-r[0-9]+$/ ||
		    nextver !~ /^[0-9]+\.[0-9]+\.[0-9]+-r[0-9]+$/) exit 1
		gsub(/-r/, ".", installed); gsub(/-r/, ".", nextver)
		split(installed, a, /[.]/); split(nextver, b, /[.]/)
		for (i=1; i<=4; i++) if (a[i]+0 != b[i]+0) exit (b[i]+0 < a[i]+0)
	}'
}

ufi_ts_dns_ok() {
	local s server servers
	[ "$(uci -q get dhcp.@dnsmasq[0].port)" != 0 ] || return 1
	servers=$(uci -q get dhcp.@dnsmasq[0].server) || servers=''
	for s in $servers; do
		server=${s##*/}
		case "$server" in
			127.*|::1|::1#*|localhost*|0.0.0.0*|100.100.100.100*) return 1 ;;
		esac
	done
	case "$(uci -q get dhcp.@dnsmasq[0].noresolv)" in
		1|true|yes|on)
			# Without peer DNS a non-domain-specific resolver is mandatory.
			for s in $servers; do case "$s" in [0-9]*.*.*.*) return 0 ;; esac; done
			return 1 ;;
	esac
	case "$(uci -q get dhcp.@dnsmasq[0].resolvfile)" in
		''|/tmp/resolv.conf.d/resolv.conf.auto) return 0 ;;
		*) return 1 ;;
	esac
}

ufi_ts_check_live() (
	local state=/etc/tailscale/tailscaled.state status backend node service current candidate pid
	[ "$(uci -q get tailscale.settings.state_file)" = "$state" ] &&
		[ ! -L /etc/tailscale ] && [ ! -L "$state" ] || {
		echo 'UFI: require the standard persistent Tailscale state path.' >&2
		return 1
	}
	status=$(tailscale status --json 2>/dev/null) || return 1
	backend=$(printf '%s' "$status" | jsonfilter -e '@.BackendState') || return 1
	node=$(printf '%s' "$status" | jsonfilter -e '@.Self.ID') || node=''
	# Fresh, never-enrolled boards may still be upgraded locally.
	if [ "$backend" = NeedsLogin ] && [ -z "$node" ] &&
	   [ ! -e /etc/init.d/psg-tailnet-ssh ] && [ ! -e /etc/psg-tailnet-dropbear-source ] &&
	   ! uci -q get firewall.tailscale_zone >/dev/null; then
		return 0
	fi
	[ "$backend" = Running ] && [ -n "$node" ] && [ -s "$state" ] && [ -f "$state" ] &&
		[ "$(printf '%s' "$status" | jsonfilter -e '@.Self.Online')" = true ] || {
		echo 'UFI: Tailscale is not online with a persistent identity.' >&2
		return 1
	}
	pid=$(pidof tailscaled) || return 1
	case "$pid" in ''|*[!0-9]*) return 1 ;; esac
	tr '\000' '\n' < "/proc/$pid/cmdline" | awk -v file="$state" '
		$0=="--state" {getline; if ($0==file) ok=1}
		$0=="--state=" file {ok=1}
		END {exit !ok}' || return 1
	current=$(awk '/^P:/ {p=$0} p=="P:tailscale" && /^V:/ {print substr($0,3)}' /lib/apk/db/installed)
	candidate=$(ufi_get "$1" CONTROL | awk '{print $8}')
	ufi_ts_version_ok "$current" "$candidate" || {
		echo 'UFI: missing Tailscale package or incompatible downgrade.' >&2
		return 1
	}
	for service in tailscale dropbear firewall dnsmasq uhttpd network; do
		"/etc/init.d/$service" enabled >/dev/null 2>&1 || {
			echo "UFI: $service must be enabled on boot." >&2
			return 1
		}
	done
	for service in tailscale dropbear firewall network dhcp uhttpd; do
		[ -z "$(uci -q changes "$service")" ] || {
			echo "UFI: pending changes in $service." >&2
			return 1
		}
	done
	ufi_ts_dns_ok || {
		echo 'UFI: ensure DNS works without local proxies before upgrading.' >&2
		return 1
	}
	# This profile uses PSG-managed system SSH, with no SSH or HTTPS on WAN.
	[ "$(uci -q get firewall.tailscale_zone.device)" = tailscale0 ] &&
		[ "$(uci -q get firewall.tailscale_zone.input)" = REJECT ] &&
		[ "$(uci -q get firewall.tailscale_ssh.src)" = tailscale ] &&
		[ "$(uci -q get firewall.tailscale_ssh.dest_port)" = 22 ] &&
		[ "$(uci -q get firewall.tailscale_ssh.target)" = ACCEPT ] &&
		[ "$(uci -q get firewall.tailscale_luci.src)" = tailscale ] &&
		[ "$(uci -q get firewall.tailscale_luci.dest_port)" = 443 ] &&
		[ "$(uci -q get firewall.tailscale_luci.target)" = ACCEPT ] &&
		/etc/init.d/psg-tailnet-ssh enabled &&
		/usr/libexec/psg-tailnet-dropbear ready || {
		echo 'UFI: verify PSG Tailnet firewall and persistent SSH listener first.' >&2
		return 1
	}
)

ufi_ts_same_file() (
	set -o pipefail
	local saved
	[ -f "$2" ] && [ ! -L "$2" ] || return 1
	saved=$(tar -xzOf "$1" "${2#/}" 2>/dev/null | ufi_hash) || return 1
	[ "$saved" = "$(ufi_hash < "$2")" ]
)

platform_check_backup() (
	# Called before handoff to procd, while SSH and the old system still work.
	local archive="$1" image="$2" path n=0 link
	ufi_ts_check_live "$image" || return 1
	if [ ! -e /etc/init.d/psg-tailnet-ssh ]; then
		[ "${SAVE_CONFIG:-1}" = 0 ] || ufi_sq_backup_ok "$archive"
		return $?
	fi
	[ "${SAVE_CONFIG:-1}" = 1 ] && [ -z "${CONF_IMAGE:-}" ] &&
		[ "${SAVE_OVERLAY:-0}" = 0 ] && ufi_sq_backup_ok "$archive" || {
		echo 'UFI: keep standard settings; no reset, overlay copy or external archive.' >&2
		return 1
	}
	for path in /etc/tailscale/tailscaled.state /etc/config/tailscale /etc/config/network \
		/etc/config/system /etc/config/wireless \
		/etc/config/dhcp /etc/config/firewall /etc/config/dropbear /etc/config/uhttpd \
		/etc/uhttpd.key /etc/uhttpd.crt /etc/shadow /etc/psg-tailnet-dropbear-source \
		/etc/init.d/psg-tailnet-ssh /usr/libexec/psg-tailnet-dropbear; do
		ufi_ts_same_file "$archive" "$path" || {
			echo "UFI: backup missing or changed $path." >&2
			return 1
		}
	done
	for path in /etc/dropbear/dropbear_*_host_key; do
		[ -s "$path" ] || continue
		ufi_ts_same_file "$archive" "$path" || return 1
		n=$((n+1))
	done
	[ "$n" -gt 0 ] || return 1
	if [ -s /etc/dropbear/authorized_keys ]; then
		ufi_ts_same_file "$archive" /etc/dropbear/authorized_keys || return 1
	fi
	for link in S98psg-tailnet-ssh K11psg-tailnet-ssh; do
		[ "$(readlink "/etc/rc.d/$link")" = ../init.d/psg-tailnet-ssh ] &&
			tar -tzf "$archive" | grep -Fx "etc/rc.d/$link" >/dev/null || return 1
	done
	echo 'UFI: Tailnet node state, management keys and PSG SSH service verified.' >&2
)

# With -s, rmtfs stops the modem when it handles TERM. Defer that TERM until
# netifd and the other network services have had time to release the modem.
# Only handle the read-only service shipped by these two SquashFS profiles.
ufi_mss_state() (
	local path match=
	for path in /sys/class/remoteproc/remoteproc*; do
		[ "$(cat "$path/name" 2>/dev/null)" = 4080000.remoteproc ] || continue
		[ -z "$match" ] || return 1
		match="$path"
	done
	[ -n "$match" ] && cat "$match/state"
)

ufi_rmtfs_same() {
	case "$1" in ''|*[!0-9]*) return 1 ;; esac
	case "$2" in ''|*[!0-9]*) return 1 ;; esac
	[ "$1" -gt 1 ] &&
		[ "$(readlink "/proc/$1/exe")" = /usr/sbin/rmtfs ] &&
		[ "$(cut -d' ' -f22 "/proc/$1/stat")" = "$2" ]
}

ufi_rmtfs_stopped() {
	ufi_rmtfs_same "$1" "$2" && [ "$(cut -d' ' -f3 "/proc/$1/stat")" = T ]
}

# procd synchronously revalidates the image and waits for services to stop.
# Keep the watchdog active, allowing for both operations on a slow CPU.
# upgraded inherits the watchdog fd and resets the timeout to 30 before
# starting stage2. Verify the driver's value even on a successful ubus call.
ufi_watchdog_at() {
	[ "$(cat /sys/class/watchdog/watchdog0/identity)" = 'QCOM PM8916 PON WDT' ] &&
		[ "$(cat /sys/class/watchdog/watchdog0/state)" = active ] &&
		[ "$(cat /sys/class/watchdog/watchdog0/timeout)" = "$1" ]
}

ufi_rmtfs_can_resume() {
	# SIGTERM (bit 14) pending on either queue means teardown has started.
	ufi_rmtfs_stopped "$1" "$2" &&
		[ "$(grep -Ec '^(SigPnd|ShdPnd):[[:space:]]+[[:xdigit:]]*[012389aAbB][[:xdigit:]]{3}$' "/proc/$1/status")" = 2 ]
}

# The SSH/ubus caller can disappear on a successful handoff. Only the detached
# timer or stage2 may claim the ticket. Never release on a broken connection.
ufi_rmtfs_timer() {
	local dir=/tmp/ufi-rmtfs-handoff n=0
	: > "$dir/ready" || return 1
	sleep 45
	if mv "$dir/armed" "$dir/expired" 2>/dev/null; then
		# A blocked validator or service_stop_all() may still own PID 1.
		# Never undo its work while it cannot answer a read-only request.
		while [ "$(cat /proc/1/comm)" = procd ]; do
			ubus -t 3 call system watchdog >/dev/null && break
			n=$((n + 1))
			[ "$n" -lt 5 ] || return 1
			sleep 1
		done
		if [ "$(cat /proc/1/comm)" = procd ]; then
			if ufi_rmtfs_can_resume "$1" "$2"; then
				kill -CONT "$1" || echo 'UFI: rmtfs resume failed.' >&2
			fi
			if [ -f "$dir/watchdog" ] && ufi_watchdog_at 60; then
				ubus -t 3 call system watchdog '{"timeout":30}' >/dev/null &&
					ufi_watchdog_at 30 || return 1
			fi
		fi
		rm -f "$dir/expired" "$dir/ready" "$dir/watchdog"
		rmdir "$dir"
	fi
}

platform_ubus_upgrade() (
	local dir=/tmp/ufi-rmtfs-handoff pid born
	[ -n "$1" ] && [ "$(ufi_mss_state)" = running ] || return 1
	[ "$(cat /proc/1/comm)" = procd ] && ufi_watchdog_at 30 || return 1
	pid=$(pidof rmtfs) || return 1
	case "$pid" in ''|*[!0-9]*) return 1 ;; esac
	born=$(cut -d' ' -f22 "/proc/$pid/stat") || return 1
	ufi_rmtfs_same "$pid" "$born" &&
		[ "$(tr '\000' ' ' < "/proc/$pid/cmdline")" = '/usr/sbin/rmtfs -P -r -s ' ] &&
		grep -Eq '^[0-9]+ \(rmtfs\) [RS] ' "/proc/$pid/stat" || {
		echo 'UFI: unexpected rmtfs service, refusing handoff.' >&2
		return 1
	}
	umask 077
	mkdir "$dir" || return 1
	printf '%s %s\n' "$pid" "$born" > "$dir/armed" || return 1
	setsid /bin/sh -c '. /lib/upgrade/platform.sh; ufi_rmtfs_timer "$@"' guard "$pid" "$born" </dev/null >/dev/null 2>&1 &
	sleep 1
	[ -f "$dir/ready" ] && [ -f "$dir/armed" ] || return 1
	: > "$dir/watchdog" || return 1
	ubus -t 3 call system watchdog '{"timeout":60}' >/dev/null &&
		ufi_watchdog_at 60 && [ -f "$dir/armed" ] &&
		ufi_rmtfs_same "$pid" "$born" && kill -STOP "$pid" || return 1
	sleep 1
	if ! ufi_rmtfs_stopped "$pid" "$born"; then
		ufi_rmtfs_same "$pid" "$born" && kill -CONT "$pid"
		return 1
	fi
	ubus -t 40 call system sysupgrade "$1"
)

# Stop the BAM data path while its peer can still process CLOSE.
# Only touch this platform's primary channel, after procd has handed off.
ufi_bam_quiesce() (
	local dev=/sys/class/net/wwan0 flags state n=0
	[ "$(readlink -f "$dev/device/driver")" = /sys/bus/platform/drivers/bam-dmux ] || return 1
	[ -z "$(pidof netifd ModemManager)" ] || return 1
	read -r flags < "$dev/flags" || return 1
	if [ $((flags & 1)) -ne 0 ]; then
		ip link set dev wwan0 down || return 1
	fi
	while [ "$n" -lt 6 ]; do
		sleep 1
		n=$((n + 1))
		read -r flags < "$dev/flags" && [ $((flags & 1)) -eq 0 ] || return 1
		read -r state < "$dev/device/power/runtime_status" || return 1
		[ "$state" = suspended ] && return 0
	done
	return 1
)

# Drop the userspace QMI client while the remote endpoint is still alive.
# Only the unowned proxy from this image is eligible. Never signal a
# replacement or continue when a client refuses to release the control port.
ufi_qmi_quiesce() (
	local pid born n=0
	pid=$(pidof qmi-proxy) || return 0
	case "$pid" in ''|*[!0-9]*) return 1 ;; esac
	[ "$pid" -gt 1 ] || return 1
	born=$(cut -d' ' -f22 "/proc/$pid/stat") || return 1
	case "$born" in ''|*[!0-9]*) return 1 ;; esac
	[ "$(readlink "/proc/$pid/exe")" = /usr/libexec/qmi-proxy ] &&
		[ "$(cut -d' ' -f4 "/proc/$pid/stat")" = 1 ] &&
		[ "$(cut -d' ' -f22 "/proc/$pid/stat")" = "$born" ] || return 1
	kill -TERM "$pid" || return 1
	while [ "$n" -lt 4 ]; do
		sleep 1
		n=$((n + 1))
		[ -d "/proc/$pid" ] && continue
		[ -z "$(pidof qmi-proxy)" ] && return 0
		return 1
	done
	return 1
)

platform_stage2_pre_stop() (
	local dir=/tmp/ufi-rmtfs-handoff pid born
	# Only stage2 under upgraded may take ownership. The validation in
	# procd and teardown of network services can overlap the fallback
	# timer. Win the rename before waiting, or abort without writing.
	[ "$(cat /proc/1/comm)" = upgraded ] &&
		[ "$(cut -d' ' -f4 /proc/$$/stat)" = 1 ] &&
		ufi_watchdog_at 30 &&
		[ -f "$dir/armed" ] && [ ! -L "$dir/armed" ] &&
		[ ! -e "$dir/claimed" ] && [ ! -L "$dir/claimed" ] &&
		[ ! -e "$dir/expired" ] && [ ! -L "$dir/expired" ] &&
		mv "$dir/armed" "$dir/claimed" || return 1
	read -r pid born < "$dir/claimed" || return 1
	ufi_rmtfs_stopped "$pid" "$born" || return 1
	sleep 4
	[ "$(ufi_mss_state)" = running ] && ufi_rmtfs_stopped "$pid" "$born" || return 1
	ufi_bam_quiesce || {
		echo 'UFI: failed to quiesce BAM data channel. Aborting before write.' >&2
		return 1
	}
	ufi_qmi_quiesce || {
		echo 'UFI: QMI control process did not exit. Aborting before write.' >&2
		return 1
	}
	[ "$(ufi_mss_state)" = running ] &&
		ufi_rmtfs_stopped "$pid" "$born" &&
		kill -CONT "$pid" || return 1
	# qcom_q6v5_request_stop() can wait five seconds for an ACK. Never
	# continue on a single offline sample or with a replacement service.
	local n=0 quiet=0 state live
	while [ "$n" -lt 15 ]; do
		sleep 1
		n=$((n + 1))
		state=$(ufi_mss_state) || return 1
		live=$(pidof rmtfs) || live=
		[ -z "$live" ] || [ "$live" = "$pid" ] || return 1
		if [ "$state" = offline ] && [ -z "$live" ] && [ ! -d "/proc/$pid" ]; then
			quiet=$((quiet + 1))
			[ "$quiet" -ge 2 ] && [ "$n" -ge 4 ] && return 0
		else
			quiet=0
		fi
	done
	echo 'UFI: modem did not shut down cleanly. Aborting before write.' >&2
	return 1
)

# Abort if the in-memory copy is missing, stale or cannot start.
# The generic upgrade fallback is not valid for the UFI p12/p14 layout.
platform_check_ramfs() (
	local root="$1" file sum
	[ "$root" = /tmp/root ] && [ "$2" = /lib/upgrade/do_stage2 ] || return 1
	[ -x "$root/lib/upgrade/do_stage2" ] && [ -x "$root/bin/busybox" ] || return 1
	for file in lib/upgrade/do_stage2 lib/upgrade/platform.sh lib/upgrade/common.sh \
		lib/functions.sh usr/share/ufi/pcb usr/share/ufi/layout-v1; do
		[ -s "$root/$file" ] && [ ! -L "$root/$file" ] || return 1
		sum=$(sha256sum < "/$file") || return 1
		[ "$sum" = "$(sha256sum < "$root/$file")" ] || return 1
	done
)

platform_pre_upgrade() {
	# stage2 still sees the previous root. Guard a missing handoff even if a
	# caller skipped /sbin/sysupgrade and invoked system.sysupgrade directly.
	[ -e /etc/init.d/psg-tailnet-ssh ] || return 0
	[ -n "$UPGRADE_BACKUP" ] && ufi_sq_backup_ok "$UPGRADE_BACKUP" &&
		tar -tzf "$UPGRADE_BACKUP" | grep -Fx etc/tailscale/tailscaled.state >/dev/null || exit 1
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
	ufi_ts_check_live "$1" || return 74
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
	[ "$#" = 8 ] && [ "$1" = UFI-SQUASHFS-TS-v1 ] || return 1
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
