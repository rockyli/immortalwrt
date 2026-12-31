#!/bin/sh
# Exercise the patched netifd helpers offline. Arguments: modemmanager.sh modemmanager.common
set -eu
export LC_ALL=C
[ "$#" = 2 ] && [ -r "$1" ] && [ -r "$2" ] || exit 2
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
# Load only function definitions. Never source the netifd initialization code.
sed -n '/^ufi_f_[a-z_]*() {$/,/^}$/p' "$1" > "$tmp/helpers"
sed -n '/^modemmanager_get_field() {$/,/^}$/p' "$2" >> "$tmp/helpers"
sed 's|/proc/uptime|./clock|g' "$tmp/helpers" > "$tmp/test.sh"
for tool in cat cut grep head sed; do
	ln -s "$(command -v "$tool")" "$tmp/$tool"
done

# Keep time and dial history in files across command substitutions.
unexpected() { echo "$*" >> bad; return 1; }
sleep() {
	local next=$(( $(cat clock) + $1 ))
	[ "$1" -gt 0 ] && [ "$next" -lt 1200 ] || { unexpected sleep; return 1; }
	echo "$next" > clock
}
ubus() {
	[ "$*" = '-t 4 call network.interface.modem status' ] || { unexpected ubus; return 1; }
	if [ "$scenario" = stopped ] && [ "$(cat clock)" -ge 174 ] || [ -s cancelled ]; then
		printf 'false\nfalse\ntrue\nfalse\n'
	else
		printf 'false\ntrue\ntrue\ntrue\n'
	fi
}
jsonfilter() {
	[ "$*" = '-e @.up -e @.pending -e @.available -e @.autostart' ] || { unexpected jsonfilter; return 1; }
	cat
}
uci() {
	case "$*" in
		'-q get network.modem.device') echo qcom-soc ;;
		'-q get network.modem.proto') echo modemmanager ;;
		'-q get network.modem.auto') echo 1 ;;
		'-q get network.modem.autoconnect')
			if [ "$scenario" = disabled ] && [ "$(cat clock)" -ge 174 ]; then echo 0; else echo 1; fi ;;
		*) unexpected uci ;;
	esac
}
# Only the current mmcli error may classify an attach failure. Even a
# matching daemon warning can be stale, filtered out, or rotated away.
logread() { echo logread >> bad; cat daemon.log; }
daemon_log() {
	[ "$scenario" != D-log-DEBUG ] || echo '[42]: <dbg> [modem0] registering'
	case "$scenario" in D-log-DEBUG|D-log-INFO) echo '[42]: <inf> [modem0] enabling' ;; esac
	case "$scenario" in
		D-log-empty) return 0 ;;
		D-log-ERR) echo '[42]: <err> unrelated error'; return 0 ;;
		D-log-WARN) ;;
		*) echo '[42]: <msg> [modem0] simple connect started...'
		   echo '[42]: <msg> [modem0] simple connect state (7/10): wait to get packet service state attached' ;;
	esac
	echo "[42]: <wrn> [modem0] packet service attach in 3GPP network failed: Couldn't set packet service state: QMI protocol error (3): 'Internal'"
	[ "$scenario" != D-stale ] || echo 'netifd: modem (99): UFI-F: attempt=1/4 simple-connect start'
}
base=/org/freedesktop/ModemManager1
attach_failure() {
	local code=Core.Failed detail="Couldn't set packet service state: QMI protocol error (3): 'Internal'"
	case "$scenario" in
		D-stale) detail='unrelated failure private-marker' ;;
		D-unrelated) detail="Couldn't start network: QMI protocol error (3): 'Internal'" ;;
		D-wrong-code) code=Core.Cancelled ;;
		D-other) detail="Couldn't set packet service state: QMI protocol error (14): 'CallFailed'" ;;
		D-multiline) echo private-marker >&2 ;;
	esac
	echo "$((t + 10))" > clock
	echo "error: couldn't connect the modem: 'GDBus.Error:org.freedesktop.ModemManager1.Error.$code: QMI protocol error: $detail'" >&2
}
mmcli() {
	local t state=enabled reg=idle pin=sim-pin2 n=0 err=MobileEquipment.NetworkTimeout
	local obj=0 sim=0 ps=detached
	t=$(cat clock)
	case "$*" in
		'--modem=qcom-soc --timeout 120 --simple-connect=apn=example,ip-type=ipv4v6')
			printf ' %s' "$t" >> dials
			case "$scenario:$t" in
				quick:37|retry:103|late:1044) return 0 ;;
				bad-apn:*) err=MobileEquipment.MissingOrUnknownApn ;;
				D-mixed:37|D-mixed:103) ;; # Registration timeouts consume the first two slots.
				D-limit:*|D-mixed:*|D-two:53|D-*:37) attach_failure; return 1 ;;
				D-*:*) return 0 ;;
			esac
			echo "$((t + 61))" > clock
			echo "GDBus.Error:org.freedesktop.ModemManager1.Error.$err: test failure" >&2
			return 1 ;;
		'--modem=qcom-soc --timeout 4 --output-keyvalue')
			if [ "$t" -ge 174 ]; then
				state=registered; reg=home
				case "$scenario" in
					late) [ "$t" -ge 1044 ] || { state=searching; reg=searching; } ;;
					race) echo yes > cancelled ;;
					bearer) n=1 ;;
					locked) pin=sim-pin ;;
					roaming) reg=roaming ;;
				esac
			fi
			case "$scenario" in D-*)
				state=registered; reg=home; ps=attached
				case "$scenario:$t" in
					D-mixed:98|D-mixed:164) state=enabled; reg=idle; ps=detached ;;
					D-log-*:50) reg=emergency-only; ps=detached ;;
					D-flap:53|D-stuck:*) ps=detached ;;
					D-late:107) sleep 1 ;; # Query completes outside the 60 s window.
					D-late:104) ;;
					D-late:*) ps=detached ;;
					D-allow:*|D-deny:*) reg=roaming ;;
					D-stop:53) echo yes > cancelled ;;
					D-bearer:*) n=1 ;;
					D-existing:*) echo "modem.generic.bearers.value[1] : $base/Bearer/0" ;;
					D-connected:*) state=connected ;;
					D-modem:*) obj=1 ;;
					D-sim:*) sim=1 ;;
					D-lock:*) pin=sim-pin ;;
					D-rejected:*) reg=denied ;;
					D-read:*) return 1 ;;
				esac ;;
			esac
			printf 'modem.generic.state : %s\nmodem.3gpp.registration-state : %s\n' "$state" "$reg"
			echo "modem.dbus-path : $base/Modem/$obj"
			echo "modem.generic.sim : $base/SIM/$sim"
			echo "modem.3gpp.packet-service-state : $ps"
			echo "modem.generic.unlock-required : $pin"
			case "$scenario" in
				D-log-*|D-existing) ;; # mmcli can omit the length when the list is empty.
				*) echo "modem.generic.bearers.length : $n" ;;
			esac ;;
		*) unexpected mmcli ;;
	esac
}
check() {
	local scenario="$1" rc=0
	echo 37 > clock
	: > cancelled
	: > dials
	: > bad
	daemon_log > daemon.log
	ufi_f_connect qcom-soc 'apn=example,ip-type=ipv4v6' "${4:-no}" "$base/Modem/0" \
		"modem.generic.sim : $base/SIM/0" > log 2>&1 || rc=$?
	if [ "$rc" != "$2" ] || [ "$(cat dials)" != " $3" ] || [ -s bad ] ||
		grep -Eq 'apn=example|private-marker|GDBus.Error' log ||
		{ [ -n "${5:-}" ] && [ "$(cat clock)" != "$5" ]; }; then
		cat log bad >&2
		echo "FAIL $scenario: rc=$rc dials=$(cat dials) expected rc=$2 dials=$3" >&2
		exit 1
	fi
	echo "PASS $scenario: rc=$rc dials=$3"
}
(
	cd "$tmp"
	PATH=$PWD
	. ./test.sh
	check quick 0 '37'
	check retry 0 '37 103'
	# Two 61s timeouts, a 5s gap, then 880s of passive monitoring before home.
	check late 0 '37 103 1044'
	check exhausted 1 '37 103 174 295'
	check bad-apn 1 '37'
	for case_name in stopped disabled race bearer locked roaming; do
		check "$case_name" 1 '37 103'
	done
	# B2: fail at 47, still emergency-only at 50, attached at 53 and 56.
	for level in DEBUG INFO MSG WARN ERR empty; do
		check "D-log-$level" 0 '37 56'
		grep -Fq 'D matched=attach-internal retry=1/2' log
	done
	check D-flap 0 '37 59'
	check D-two 0 '37 53 69'
	check D-limit 1 '37 53 69'
	check D-mixed 1 '37 103 174 190'
	check D-stuck 1 '37' no 107
	check D-late 1 '37' no 108
	check D-allow 0 '37 53' yes
	for failure in stale unrelated wrong-code other multiline; do
		check "D-$failure" 1 '37' no 47
	done
	for guard in stop bearer existing connected modem sim lock rejected deny read; do
		check "D-$guard" 1 '37'
	done
)
