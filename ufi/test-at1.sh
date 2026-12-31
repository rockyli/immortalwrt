#!/bin/sh
# Run the pinned init script against disposable paths, never a real modem.
set -eu
export LC_ALL=C
sh -n "$1"
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
mkdir "$tmp/bin"
for tool in cat date grep rm; do
	ln -s "$(command -v "$tool")" "$tmp/bin/$tool"
done

# Both boards use the ufi-001c device tree. Model QMI with a character
# device and simulate the AT port disappearing after the QMI-ready check.
cat > "$tmp/run" <<'EOF'
sleep() {
	echo "$1" >> waits
	if [ "$scenario" = reset ] && [ -L wwan0at1 ]; then
		rm wwan0at1 || exit 2
	fi
}
timeout() { echo "$*" >> calls; }
mmcli() { exit 2; }
qmicli() { exit 2; }
EOF
sed -e 's|^MODEL_FILE=.*|MODEL_FILE=./model|' \
	-e 's|^LOG_FILE=.*|LOG_FILE=./init.log|' \
	-e 's|/dev/wwan|./wwan|g' "$1" >> "$tmp/run"
shell=$(command -v sh)
for scenario in absent reset ready no-qmi; do
	mkdir "$tmp/$scenario"
	(
		cd "$tmp/$scenario"
		echo 'ufi-001c 4G Modem Stick' > model
		[ "$scenario" = no-qmi ] || ln -s /dev/null wwan0qmi0
		case "$scenario" in
			reset|ready) ln -s /dev/null wwan0at1 ;;
		esac
		rc=0
		PATH="$tmp/bin" scenario="$scenario" "$shell" ../run || rc=$?
		if [ "$scenario" = ready ]; then
			[ -c wwan0at1 ]
		elif [ -e wwan0at1 ] || [ -L wwan0at1 ]; then
			echo "$scenario: init created or left an unexpected AT1 path" >&2
			exit 1
		fi
		if [ "$scenario" = no-qmi ]; then
			[ "$rc" = 1 ] && [ ! -e calls ] || exit 1
			[ "$(grep -cx 5 waits)" = 10 ]
			grep -q 'QMI device not found after maximum retries' init.log
		else
			[ "$rc" = 0 ]
			[ "$(cat waits)" = "$(printf '1\n1\n1\n')" ]
			[ "$(cat calls)" = '0.6 mmcli --inhibit-device=qcom-soc' ]
			grep -q 'QMI modem initialization completed' init.log
		fi
	)
	echo "QMI init passed: $scenario"
done
