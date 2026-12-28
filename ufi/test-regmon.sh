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
mmcli() {
	local t state=enabled reg=idle pin=sim-pin2 n=0 err=MobileEquipment.NetworkTimeout
	t=$(cat clock)
	case "$*" in
		'--modem=qcom-soc --timeout 120 --simple-connect=apn=example,ip-type=ipv4v6')
			printf ' %s' "$t" >> dials
			case "$scenario:$t" in
				quick:37|retry:103|late:1044) return 0 ;;
				bad-apn:*) err=MobileEquipment.MissingOrUnknownApn ;;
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
			printf 'modem.generic.state : %s\nmodem.3gpp.registration-state : %s\n' "$state" "$reg"
			echo 'modem.generic.sim : /org/freedesktop/ModemManager1/SIM/0'
			printf 'modem.generic.unlock-required : %s\nmodem.generic.bearers.length : %s\n' "$pin" "$n" ;;
		*) unexpected mmcli ;;
	esac
}
check() {
	local scenario="$1" rc=0
	echo 37 > clock
	: > cancelled
	: > dials
	: > bad
	ufi_f_connect qcom-soc 'apn=example,ip-type=ipv4v6' no > log 2>&1 || rc=$?
	if [ "$rc" != "$2" ] || [ "$(cat dials)" != " $3" ] || [ -s bad ] || grep -q 'apn=example' log; then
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
)
