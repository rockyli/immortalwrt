#!/usr/bin/env bash
# Run the actual SquashFS hooks against fake procfs, remoteproc and a manual clock.
set -eu
export LC_ALL=C
src=${1:-target/linux/msm89xx/ufi/platform-squashfs.sh}
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT

# Load only the handoff helpers. Schedule the detached timer synchronously so
# each test controls when it fires. No PID, signal or ubus reaches the host.
sed -n '/^ufi_mss_state()/,/^platform_pre_upgrade()/ {
    /^platform_pre_upgrade()/d
    s|/sys/class/remoteproc/|./remote/|g
    s|/sys/class/net/wwan0|./wwan0|g
    s|/sys/class/watchdog/watchdog0|./watchdog|g
    s|/sys/bus/platform/drivers/bam-dmux|"$PWD/bam-dmux"|g
    s|/proc/|./proc/|g
    s|/tmp/ufi-rmtfs-handoff|./ticket|g
    s|/tmp/root|./ram|g
    s|< "/\$file"|< "./live/$file"|g
    s|kill -|signal -|g
    /setsid /s/ &$//
    p
}' "$src" > "$work/hooks"
cd "$work"
mkdir bin
for tool in cat chmod cp cut grep ln mkdir mv readlink rm rmdir sha256sum tr; do
    ln -s "$(command -v "$tool")" "bin/$tool"
done
PATH=$work/bin
enable -n kill
for tool in kill setsid ubus pidof ip sleep; do
    if command -v "$tool" >/dev/null; then
        echo "Host command available in test environment: $tool" >&2
        exit 1
    fi
done
. ./hooks

P=98765432 B=12345 Q=98765433
mss=remote/remoteproc2
fail() { echo "FAIL $case_name: $* (events: $(cat events))" >&2; exit 1; }
event() { printf ' %s' "$1" >> events; }
expect() { [[ $(cat events) == " $1" ]] || fail "expected $1"; }
reject() { if "$@" >log 2>&1; then fail "unexpected success: $1"; fi; }
stat_line() {
    { printf '%s (rmtfs) %s' "$P" "$1"; printf ' 0%.0s' {4..21}; echo " ${2:-$B}"; } > "proc/$P/stat"
}
pending_signals() {
    printf 'SigPnd:\t%016x\nShdPnd:\t%016x\n' "$1" "$2" > "proc/$P/status"
}
fixture() {
    case_name=$1
    resumed=0 ticks=0
    mkdir "$work/$1"
    cd -P "$work/$1"
    : > events
    mkdir -p "proc/$P" "proc/$$" proc/1 remote/remoteproc0 "$mss" watchdog
    echo procd > proc/1/comm
    echo 'QCOM PM8916 PON WDT' > watchdog/identity
    echo active > watchdog/state
    echo 30 > watchdog/timeout
    pending_signals 0 0
    echo "$$ (stage2) S 1" > "proc/$$/stat"
    echo a204000.remoteproc > remote/remoteproc0/name
    echo 4080000.remoteproc > "$mss/name"
    echo running > "$mss/state"
    echo "$P" > pids
    ln -s /usr/sbin/rmtfs "proc/$P/exe"
    printf '%s\0' /usr/sbin/rmtfs -P -r -s > "proc/$P/cmdline"
    stat_line S
    mkdir -p bam-dmux wwan0/device/power
    ln -s "$PWD/bam-dmux" wwan0/device/driver
    echo 0x91 > wwan0/flags
    echo active > wwan0/device/power/runtime_status
}
pidof() {
    case $1 in
        rmtfs) [[ -s pids ]] && cat pids ;;
        qmi-proxy) [[ -s proxy ]] && cat proxy ;;
        netifd) [[ "$case_name" == netifd-live ]] && echo 4321 ;;
        *) return 1 ;;
    esac
}
ip() {
    event link-down
    [[ $* == 'link set dev wwan0 down' && $(cat "$mss/state") == running ]] || return 1
    [[ $case_name != ip-error ]] || return 1
    if [[ $case_name != link-up ]]; then echo 0x90 > wwan0/flags; fi
    if [[ $case_name != active ]]; then echo suspended > wwan0/device/power/runtime_status; fi
    return 0
}
setsid() {
    [[ $3 == *ufi_rmtfs_timer* && $5 == "$P" && $6 == "$B" ]] || return 1
    [[ $case_name != no-timer ]] || return 1
    event ready
    : > ticket/ready
}
mv() {
    # Force a timeout between stage2's file checks and the actual rename.
    # Both contenders must use a real rename of the very same source file.
    if [[ $case_name == timer-at-rename && $2 == ./ticket/claimed ]]; then
        event race
        ufi_rmtfs_timer "$P" "$B"
    fi
    command mv "$@"
}
sleep() {
    event "$1"
    # Claiming a ticket must not start the simulated modem shutdown clock.
    if [[ $1 == 1 && $resumed == 1 ]]; then
        ticks=$((ticks + 1))
        case "$case_name:$ticks" in
            slow:6|flap:3|flap:5) echo offline > "$mss/state" ;;
            flap:4) echo running > "$mss/state" ;;
        esac
    fi
    if [[ $1 == 4 ]]; then
        case $case_name in
            timer-during-sleep)
                [[ -f ticket/claimed && ! -e ticket/armed ]] || fail "late claim"
                ufi_rmtfs_timer "$P" "$B"
                [[ -f ticket/claimed && $resumed == 0 ]] || fail "timer stole ticket" ;;
            changed-during-sleep) stat_line T 99999 ;;
            early-offline) echo offline > "$mss/state" ;;
        esac
    fi
}
signal() {
    event "$1"
    if [[ $1 == -TERM ]]; then
        [[ $2 == "$Q" && $(cat "$mss/state") == running && $(cat wwan0/flags) == 0x90 ]] || return 1
        [[ $case_name == proxy-stuck ]] && return 0
        mv "proc/$Q" proxy-gone
        : > proxy
        if [[ $case_name == proxy-replaced ]]; then echo 98765434 > proxy; fi
        return 0
    fi
    [[ $2 == "$P" ]] || return 1
    case $1 in
        -STOP) if [[ $case_name != not-stopped ]]; then stat_line T; fi ;;
        -CONT)
            stat_line S
            if [[ -e ticket/claimed ]]; then
                resumed=1
                case "$case_name" in
                    still-running|slow|flap) ;;
                    *) echo offline > "$mss/state" ;;
                esac
                if [[ $case_name != pid-present ]]; then mv "proc/$P" gone; fi
                : > pids
                if [[ $case_name == replacement ]]; then echo 98765433 > pids; fi
            fi ;;
        *) return 1 ;;
    esac
}
ubus() {
    case "$*" in
        '-t 3 call system watchdog')
            event probe
            [[ $(cat proc/1/comm) == procd ]] || return 1
            case $case_name in
                disconnected-unresponsive) return 1 ;;
                disconnected-busy)
                    if [[ ! -f retried ]]; then : > retried; return 1; fi ;;
                disconnected-late-exec)
                    echo upgraded > proc/1/comm
                    echo 30 > watchdog/timeout
                    return 1 ;;
            esac ;;
        '-t 3 call system watchdog {"timeout":60}')
            event wd60
            [[ -f ticket/ready && -f ticket/watchdog && $(cat proc/1/comm) == procd ]] || return 1
            [[ $case_name != watchdog-refused ]] || return 1
            if [[ $case_name != watchdog-unchanged ]]; then echo 60 > watchdog/timeout; fi ;;
        '-t 3 call system watchdog {"timeout":30}')
            event wd30
            [[ $(cat proc/1/comm) == procd && $(cat watchdog/timeout) == 60 ]] || return 1
            echo 30 > watchdog/timeout ;;
        '-t 40 call system sysupgrade request')
            event ubus
            [[ $(cat watchdog/timeout) == 60 && $case_name != disconnected-* ]] || return 1
            # procd queues TERM before exec. upgraded then configures its own timeout.
            pending_signals 0 0x4000
            echo upgraded > proc/1/comm
            if [[ $case_name != upgraded-not-reset ]]; then echo 30 > watchdog/timeout; fi ;;
        *) event unexpected-ubus; return 1 ;;
    esac
}

handoff='ready 1 wd60 -STOP 1 ubus'
fixture normal
platform_ubus_upgrade request
platform_stage2_pre_stop
expect "$handoff 4 link-down 1 -CONT 1 1 1 1"
[[ $(cat ticket/claimed) == "$P $B" && ! -e ticket/armed ]] || fail "ticket ownership"
reject platform_stage2_pre_stop
ufi_rmtfs_timer "$P" "$B"
expect "$handoff 4 link-down 1 -CONT 1 1 1 1 45"

for scenario in duplicate-mss missing multiple wrong-exe wrong-args stopped no-timer wrong-init inactive unexpected-timeout foreign-watchdog; do
    fixture "$scenario"
    case $scenario in
        duplicate-mss) echo 4080000.remoteproc > remote/remoteproc0/name ;;
        missing) : > pids ;;
        multiple) echo "$P 98765433" > pids ;;
        wrong-exe) ln -sf /bin/other "proc/$P/exe" ;;
        wrong-args) printf '%s\0' /usr/sbin/rmtfs -P -s > "proc/$P/cmdline" ;;
        stopped) stat_line T ;;
        wrong-init) echo upgraded > proc/1/comm ;;
        inactive) echo inactive > watchdog/state ;;
        unexpected-timeout) echo 60 > watchdog/timeout ;;
        foreign-watchdog) echo unknown > watchdog/identity ;;
    esac
    reject platform_ubus_upgrade request
    if grep -Eq 'STOP|CONT|ubus|wd60' events; then fail "unsafe handoff"; fi
done

for scenario in watchdog-refused watchdog-unchanged; do
    fixture "$scenario"
    reject platform_ubus_upgrade request
    expect 'ready 1 wd60'
    ufi_rmtfs_timer "$P" "$B"
    expect 'ready 1 wd60 45 probe'
    [[ $(cat watchdog/timeout) == 30 && ! -e ticket ]] || fail "watchdog setup cleanup"
done

for scenario in upgraded-not-reset upgraded-inactive upgraded-foreign; do
    fixture "$scenario"
    platform_ubus_upgrade request
    if [[ $scenario == upgraded-inactive ]]; then echo inactive > watchdog/state; fi
    if [[ $scenario == upgraded-foreign ]]; then echo unknown > watchdog/identity; fi
    reject platform_stage2_pre_stop
    [[ -f ticket/armed && ! -e ticket/claimed ]] || fail "accepted unsafe watchdog"
    ufi_rmtfs_timer "$P" "$B"
    expect "$handoff 45"
done

for scenario in foreign-driver netifd-live active link-up ip-error; do
    fixture "$scenario"
    if [[ $scenario == foreign-driver ]]; then rm wwan0/device/driver; ln -s "$PWD" wwan0/device/driver; fi
    platform_ubus_upgrade request
    reject platform_stage2_pre_stop
    case $scenario in
        foreign-driver|netifd-live) expect "$handoff 4" ;;
        ip-error) expect "$handoff 4 link-down" ;;
        link-up) expect "$handoff 4 link-down 1" ;;
        active) expect "$handoff 4 link-down 1 1 1 1 1 1" ;;
    esac
done

for scenario in proxy-ok proxy-foreign proxy-multiple proxy-parent proxy-stuck proxy-replaced; do
    fixture "$scenario"
    mkdir "proc/$Q"
    echo "$Q" > proxy
    parent=1
    if [[ $scenario == proxy-parent ]]; then parent=222; fi
    { printf '%s (qmi-proxy) S %s' "$Q" "$parent"; printf ' 0%.0s' {5..21}; echo ' 2468'; } > "proc/$Q/stat"
    ln -s /usr/libexec/qmi-proxy "proc/$Q/exe"
    case $scenario in
        proxy-foreign) ln -sf /bin/other "proc/$Q/exe" ;;
        proxy-multiple) echo "$Q 98765434" > proxy ;;
    esac
    platform_ubus_upgrade request
    if [[ $scenario == proxy-ok ]]; then
        platform_stage2_pre_stop
        expect "$handoff 4 link-down 1 -TERM 1 -CONT 1 1 1 1"
    else
        reject platform_stage2_pre_stop
        case $scenario in
            proxy-stuck) expect "$handoff 4 link-down 1 -TERM 1 1 1 1" ;;
            proxy-replaced) expect "$handoff 4 link-down 1 -TERM 1" ;;
            *) expect "$handoff 4 link-down 1" ;;
        esac
    fi
done
echo 'PASS: QMI client shutdown, unexpected binary/parent, duplicate, timeout and replacement'

fixture already-down
echo 0x90 > wwan0/flags
echo suspended > wwan0/device/power/runtime_status
platform_ubus_upgrade request
platform_stage2_pre_stop
expect "$handoff 4 1 -CONT 1 1 1 1"

fixture not-stopped
reject platform_ubus_upgrade request
expect "ready 1 wd60 -STOP 1 -CONT"
ufi_rmtfs_timer "$P" "$B"
expect "ready 1 wd60 -STOP 1 -CONT 45 probe wd30"

# Simulate the caller losing ubus before procd execs upgraded. The guard may
# resume only the same stopped process with neither pending TERM bit set.
for condition in clean other-signals thread-term shared-term mixed-term missing-field reused changed-timeout unowned busy late-exec; do
    fixture "disconnected-$condition"
    reject platform_ubus_upgrade request
    expect "$handoff"
    [[ $(cat proc/1/comm) == procd && $(cat watchdog/timeout) == 60 ]] || fail "early change"
    case $condition in
        other-signals) pending_signals 0x8000 0x2001 ;;
        thread-term) pending_signals 0x4000 0 ;;
        shared-term) pending_signals 0 0x4000 ;;
        mixed-term) pending_signals 0 0xc001 ;;
        missing-field) printf 'SigPnd:\t0000000000000000\n' > "proc/$P/status" ;;
        reused) stat_line T 99999 ;;
        changed-timeout) echo 90 > watchdog/timeout ;;
        unowned) rm ticket/watchdog ;;
    esac
    ufi_rmtfs_timer "$P" "$B"
    reject platform_stage2_pre_stop
    case $condition in
        clean|other-signals) expect "$handoff 45 probe -CONT wd30" ;;
        changed-timeout|unowned) expect "$handoff 45 probe -CONT" ;;
        busy) expect "$handoff 45 probe 1 probe -CONT wd30" ;;
        late-exec) expect "$handoff 45 probe 1" ;;
        *) expect "$handoff 45 probe wd30" ;;
    esac
    [[ ! -e ticket ]] || fail "timeout cleanup"
    case $condition in
        changed-timeout) expected=90 ;;
        unowned) expected=60 ;;
        *) expected=30 ;;
    esac
    [[ $(cat watchdog/timeout) == "$expected" ]] || fail "watchdog timeout"
done
fixture disconnected-unresponsive
reject platform_ubus_upgrade request
reject ufi_rmtfs_timer "$P" "$B"
expect "$handoff 45 probe 1 probe 1 probe 1 probe 1 probe"
[[ $(cat watchdog/timeout) == 60 && ! -e ticket/armed ]] || fail "unsafe recovery"
echo 'PASS: watchdog ownership, driver readback, PID 1 handoff, both pending TERM masks and timeout cleanup'

fixture timer-at-rename
platform_ubus_upgrade request
reject platform_stage2_pre_stop
expect "$handoff race 45"
[[ ! -e ticket ]] || fail "timer won but ticket still present"

fixture timer-during-sleep
platform_ubus_upgrade request
platform_stage2_pre_stop
expect "$handoff 4 45 link-down 1 -CONT 1 1 1 1"

for scenario in wrong-pid1 wrong-parent; do
    fixture "$scenario"
    platform_ubus_upgrade request
    case $scenario in
        wrong-pid1) echo procd > proc/1/comm ;;
        wrong-parent) echo "$$ (stage2) S 123" > "proc/$$/stat" ;;
    esac
    reject platform_stage2_pre_stop
    [[ -f ticket/armed && ! -e ticket/claimed ]] || fail "caller stole ticket"
    ufi_rmtfs_timer "$P" "$B"
    if [[ $scenario == wrong-pid1 ]]; then expect "$handoff 45 probe"; else expect "$handoff 45"; fi
done

for scenario in duplicate-claim expired stale-claim-link stale-expired-link armed-link; do
    fixture "$scenario"
    platform_ubus_upgrade request
    case $scenario in
        duplicate-claim) echo existing > ticket/claimed ;;
        expired) echo existing > ticket/expired ;;
        stale-claim-link) ln -s missing ticket/claimed ;;
        stale-expired-link) ln -s missing ticket/expired ;;
        armed-link) mv ticket/armed ticket/original; ln -s original ticket/armed ;;
    esac
    reject platform_stage2_pre_stop
    [[ -f ticket/armed ]] || fail "consumed invalid ticket"
    expect "$handoff"
done

for scenario in reused-pid timer-reused-pid changed-during-sleep early-offline; do
    fixture "$scenario"
    platform_ubus_upgrade request
    case $scenario in
        reused-pid|timer-reused-pid) stat_line T 99999 ;;
    esac
    if [[ $scenario == timer-reused-pid ]]; then ufi_rmtfs_timer "$P" "$B"; fi
    reject platform_stage2_pre_stop
    case $scenario in
        reused-pid) expect "$handoff" ;;
        timer-reused-pid) expect "$handoff 45" ;;
        *) expect "$handoff 4" ;;
    esac
done
echo 'PASS: stage2 ownership, timeout before rename and during sleep, stale tickets and PID reuse'

for scenario in still-running pid-present; do
    fixture "$scenario"
    platform_ubus_upgrade request
    reject platform_stage2_pre_stop
    expect "$handoff 4 link-down 1 -CONT 1 1 1 1 1 1 1 1 1 1 1 1 1 1 1"
done
fixture replacement
platform_ubus_upgrade request
reject platform_stage2_pre_stop
expect "$handoff 4 link-down 1 -CONT 1"
fixture slow
platform_ubus_upgrade request
platform_stage2_pre_stop
expect "$handoff 4 link-down 1 -CONT 1 1 1 1 1 1 1"
fixture flap
platform_ubus_upgrade request
platform_stage2_pre_stop
expect "$handoff 4 link-down 1 -CONT 1 1 1 1 1 1"
echo 'PASS: UFI BAM teardown, rmtfs handoff order, identity checks, deadline and abort paths'

fixture ramfs
mkdir -p live/lib/upgrade live/usr/share/ufi live/bin
for f in lib/upgrade/do_stage2 lib/upgrade/platform.sh lib/upgrade/common.sh \
         lib/functions.sh usr/share/ufi/pcb usr/share/ufi/layout-v1 bin/busybox; do
    echo "$f" > "live/$f"
done
writer=/lib/upgrade/do_stage2
chmod +x "live$writer" live/bin/busybox
cp -R live ram
platform_check_ramfs ./ram "$writer"
reject platform_check_ramfs ./live "$writer"
reject platform_check_ramfs ./ram /bin/true
chmod -x "ram$writer"
reject platform_check_ramfs ./ram "$writer"
chmod +x "ram$writer"
for f in lib/upgrade/do_stage2 lib/upgrade/platform.sh lib/upgrade/common.sh \
         lib/functions.sh usr/share/ufi/pcb usr/share/ufi/layout-v1; do
    rm "ram/$f"
    reject platform_check_ramfs ./ram "$writer"
    ln -s "$PWD/live/$f" "ram/$f"
    reject platform_check_ramfs ./ram "$writer"
    rm "ram/$f"
    cp -p "live/$f" "ram/$f"
    echo altered >> "ram/$f"
    reject platform_check_ramfs ./ram "$writer"
    cp -p "live/$f" "ram/$f"
done
platform_check_ramfs ./ram "$writer"
echo 'PASS: UFI ramfs command, permissions, missing, linked and altered files'
