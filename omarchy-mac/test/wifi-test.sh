#!/bin/bash

set -euo pipefail

source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/base-test.sh"

fix="$ROOT/bin/omarchy-wifi-resume-fix"

test_tmp=$(mktemp -d)
trap 'rm -rf "$test_tmp"' EXIT

stub_bin="$test_tmp/bin"
calls="$test_tmp/calls.log"
service="$test_tmp/etc/systemd/system/omarchy-wifi-resume-fix.service"
reload_marker="$test_tmp/reloaded"
poll_marker="$test_tmp/polled"
sys="$test_tmp/sys"
pci_device="$sys/bus/pci/devices/0000:01:00.0"
usb_device="$sys/bus/usb/devices/1-1"
mkdir -p "$stub_bin" "$pci_device/ieee80211/phy0" "$usb_device/ieee80211/phy1"
ln -s "$usb_device" "$usb_device/ieee80211/phy1/device"
ln -s "$pci_device" "$pci_device/ieee80211/phy0/device"

cat >"$stub_bin/lspci" <<'SH'
#!/bin/bash

# Chatty like real lspci: keep writing well past the pipe buffer after the
# match, so a grep -q consumer would die of SIGPIPE and pipefail would read
# that as "no such hardware" (#6608).
if [[ -n ${WIFI_ID:-} ]]; then
  echo "0000:01:00.0 Network controller [0280]: Broadcom Inc. Wireless [14e4:$WIFI_ID]"
fi
for _ in {1..4096}; do
  echo '02:00.0 Host bridge [0600]: Filler Device [ffff:0000]'
done
SH

# The recovery is for Apple Silicon, so every case has to say which
# platform it runs on rather than inherit the machine running the suite.
cat >"$stub_bin/omarchy-hw-platform" <<'SH'
#!/bin/bash
[[ ${PLATFORM:-x86} != "error" ]] || { echo "Error: contradictory platform identity" >&2; exit 1; }
echo "${PLATFORM:-x86}"
SH
stub_apple_predicate "$stub_bin"

cat >"$stub_bin/systemctl" <<'SH'
#!/bin/bash

printf 'systemctl' >>"$TEST_LOG"
printf '\t%s' "$@" >>"$TEST_LOG"
printf '\n' >>"$TEST_LOG"
if [[ ${1:-} == "is-enabled" ]]; then
  (( ${SERVICE_ENABLED:-0} == 1 ))
fi
SH

cat >"$stub_bin/sudo" <<'SH'
#!/bin/bash

printf 'sudo' >>"$TEST_LOG"
printf '\t%s' "$@" >>"$TEST_LOG"
printf '\n' >>"$TEST_LOG"
"$@"
SH

cat >"$stub_bin/nmcli" <<'SH'
#!/bin/bash

if [[ $* == "radio wifi" ]]; then
  echo "${RADIO_STATE:-enabled}"
  exit 0
fi
state="${WIFI_STATE:-disconnected}"
iface="${WIFI_IFACE:-wlan0}"
usb_state=${USB_WIFI_STATE:-}
if [[ -n ${RELOAD_MARKER:-} && -e ${RELOAD_MARKER:-} ]]; then
  state="${WIFI_STATE_AFTER_RELOAD:-connected}"
  iface="${WIFI_IFACE_AFTER_RELOAD:-$iface}"
  usb_state="${USB_WIFI_STATE_AFTER_RELOAD:-$usb_state}"
fi
device_row() {
  case "$fields" in
    *DEVICE,TYPE,STATE) printf '%s:wifi:%s\n' "$1" "$2" ;;
    *DEVICE,TYPE) printf '%s:wifi\n' "$1" ;;
    *DEVICE,STATE) printf '%s:%s\n' "$1" "$2" ;;
    *) exit 1 ;;
  esac
}
fields=$*
fields=${fields% device status}
if [[ -n $usb_state ]]; then
  device_row wlxusb "$usb_state"
fi
if [[ ${WIFI_MISSING:-0} == 1 && ! -e $RELOAD_MARKER ]]; then
  exit 0
fi
if [[ ${WIFI_LATE:-0} == 0 || -e $POLL_MARKER ]]; then
  device_row "$iface" "$state"
fi
SH

cat >"$stub_bin/journalctl" <<'SH'
#!/bin/bash

# Models systemd's journalctl, including the trap that an empty window still
# prints "-- No entries --" to stdout unless -q is passed - a bare emptiness
# check on captured output is dead code against the real tool.
quiet=0
for arg in "$@"; do
  [[ $arg == "-q" ]] && quiet=1
done

if [[ $* == *"--show-cursor"* ]]; then
  if (( ${CURSOR_FAILS:-0} == 1 )); then
    exit 1
  fi
  echo '-- cursor: s=stub;i=deadbeef'
  exit 0
fi

[[ $* == *"-o cat"* ]] || exit 1
reject="${LOG_IFACE:-wlan0}: Association failed: status ${STATUS_CODE:-16}"
kscan="ieee80211 ${LOG_PHY:-phy0}: brcmf_cfg80211_scan: scan error (${SCAN_ERR:--52})"
uscan="${LOG_IFACE:-wlan0}: CTRL-EVENT-SCAN-FAILED ret=${SCAN_ERR:--52}"
lines=()
append_post_resume() {
  local j
  for ((j = 0; j < ${REJECT_LINES:-0}; j++)); do
    lines+=("$reject")
  done
  for ((j = 0; j < ${KERNEL_SCAN_LINES:-0}; j++)); do
    lines+=("$kscan")
  done
  for ((j = 0; j < ${SUPPLICANT_SCAN_LINES:-0}; j++)); do
    lines+=("$uscan")
  done
}
if [[ $* == *"--after-cursor"* ]]; then
  # Only what the Wi-Fi stack and kernel logged after resume sits behind the cursor.
  append_post_resume
elif [[ $* == *"--since"* ]]; then
  # A --since window trusts the wall clock: empty when the clock stepped
  # backwards across resume (SINCE_EMPTY), the post-resume entries otherwise.
  if (( ${SINCE_EMPTY:-0} == 0 )); then
    append_post_resume
  fi
else
  # An unwindowed read sweeps in pre-suspend history too: stale rejects from
  # the last genuine wedge that must never confirm a fresh one.
  append_post_resume
  for ((j = 0; j < ${STALE_REJECTS:-0}; j++)); do
    lines+=('wlan0: Association failed: status 16')
  done
fi

if (( ${#lines[@]} == 0 )); then
  (( quiet == 0 )) && echo '-- No entries --'
  exit 0
fi
printf '%s\n' "${lines[@]}"
SH

cat >"$stub_bin/modprobe" <<'SH'
#!/bin/bash

printf 'modprobe' >>"$TEST_LOG"
printf '\t%s' "$@" >>"$TEST_LOG"
printf '\n' >>"$TEST_LOG"
if [[ $1 == "-r" ]]; then
  exit "${UNLOAD_FAILS:-0}"
fi
# nmcli reports connected once the marker exists, modelling NetworkManager
# reassociating after the driver comes back.
[[ -n ${RELOAD_MARKER:-} ]] && touch "$RELOAD_MARKER"
exit "${LOAD_FAILS:-0}"
SH

# The command waits out real seconds between polls; the logic under test does
# not depend on the waiting.
cat >"$stub_bin/sleep" <<'SH'
#!/bin/bash

touch "$POLL_MARKER"
SH

chmod +x "$stub_bin"/*

# Redirect the fixed installed gate into this isolated source tree.
sed "s|/usr/lib/omarchy-mac/wifi-supported|$ROOT/lib/wifi-supported|; s|^sys=/sys$|sys=$sys|" "$fix" >"$test_tmp/fix"
chmod +x "$test_tmp/fix"
fix="$test_tmp/fix"
export PLATFORM=aarch64-apple WIFI_ID=4433

# The recovery command itself: wedge detection and the decision to reload.
run_fix() {
  : >"$calls"
  rm -f "$reload_marker" "$poll_marker"

  local iface
  for iface in "${WIFI_IFACE:-wlan0}" "${WIFI_IFACE_AFTER_RELOAD:-wlan0}"; do
    mkdir -p "$sys/class/net/$iface"
    ln -sfn "$pci_device/ieee80211/phy0" "$sys/class/net/$iface/phy80211"
  done
  mkdir -p "$sys/class/net/wlxusb"
  ln -sfn "$usb_device/ieee80211/phy1" "$sys/class/net/wlxusb/phy80211"

  RADIO_STATE="${RADIO_STATE:-enabled}" WIFI_STATE="${WIFI_STATE:-disconnected}" \
    REJECT_LINES="${REJECT_LINES:-0}" KERNEL_SCAN_LINES="${KERNEL_SCAN_LINES:-0}" \
    SUPPLICANT_SCAN_LINES="${SUPPLICANT_SCAN_LINES:-0}" SCAN_ERR="${SCAN_ERR:--52}" \
    SINCE_EMPTY="${SINCE_EMPTY:-0}" \
    CURSOR_FAILS="${CURSOR_FAILS:-0}" STALE_REJECTS="${STALE_REJECTS:-0}" \
    STATUS_CODE="${STATUS_CODE:-16}" \
    UNLOAD_FAILS="${UNLOAD_FAILS:-0}" LOAD_FAILS="${LOAD_FAILS:-0}" \
    RELOAD_MARKER="${RELOAD_MARKER-$reload_marker}" POLL_MARKER="$poll_marker" \
    PATH="$stub_bin:$PATH" TEST_LOG="$calls" \
    "$fix"
}

# Respecting rfkill and the user: a deliberately disabled radio is not a wedge.
out=$(RADIO_STATE=disabled run_fix) || fail "a disabled radio exits cleanly" "$out"
grep -q 'radio is disabled' <<<"$out" ||
  fail "a disabled radio is reported, not fought" "$out"
[[ ! -s $calls ]] ||
  fail "a disabled radio leaves the driver untouched" "$(cat "$calls")"
pass "a disabled radio exits without touching the driver"

out=$(WIFI_STATE=connected run_fix) || fail "a healthy resume exits cleanly" "$out"
grep -q 'no reload needed' <<<"$out" ||
  fail "a healthy resume needs no reload" "$out"
[[ ! -s $calls ]] ||
  fail "a healthy resume leaves the driver untouched" "$(cat "$calls")"
pass "wifi that comes back on its own is left alone"

# An active USB adapter sorts ahead of the disconnected Broadcom device.
out=$(WIFI_ID=4425 WIFI_IFACE=wld0 WIFI_IFACE_AFTER_RELOAD=wld1 USB_WIFI_STATE=connected KERNEL_SCAN_LINES=2 run_fix) ||
  fail "an M1 built-in Wi-Fi wedge recovers even when USB Wi-Fi is connected" "$out"
grep -Fxq $'modprobe\tbrcmfmac' "$calls" ||
  fail "a connected USB adapter does not hide a wedged built-in radio" "$out"
grep -q 'reconnected .* on wld1' <<<"$out" ||
  fail "recovery reports the built-in interface" "$out"
pass "a connected USB adapter does not hide a wedged BCM4378"

out=$(USB_WIFI_STATE=connected LOG_IFACE=wlxusb LOG_PHY=phy1 REJECT_LINES=2 SUPPLICANT_SCAN_LINES=2 KERNEL_SCAN_LINES=2 run_fix) ||
  fail "USB errors leave the built-in radio alone" "$out"
[[ ! -s $calls ]] || fail "only the USB adapter reported errors" "$(cat "$calls")"
pass "errors from another interface and phy do not trigger a reload"

# The built-in device can be added after the first status query with a name
# other than wlan0. Its connection takes priority over a recent scan error.
out=$(WIFI_ID=4425 WIFI_IFACE=wld0 WIFI_LATE=1 WIFI_STATE=connected KERNEL_SCAN_LINES=2 run_fix) ||
  fail "a renamed Wi-Fi interface that appears on resume exits cleanly" "$out"
grep -q 'on wld0 - no reload needed' <<<"$out" || fail "the late interface is found" "$out"
[[ ! -s $calls ]] || fail "a connected late interface leaves the driver alone" "$(cat "$calls")"
pass "the built-in interface can appear under a new name after the first poll"

out=$(WIFI_MISSING=1 USB_WIFI_STATE=connected KERNEL_SCAN_LINES=2 run_fix) ||
  fail "the missing radio recovers after a reload" "$out"
grep -q 'reconnected .* on wlan0' <<<"$out" || fail "scan errors survive a missing interface" "$out"
pass "repeated scan failures recover a radio missing until reload"

out=$(WIFI_MISSING=1 USB_WIFI_STATE=connected LOG_IFACE=wlxusb LOG_PHY=phy1 REJECT_LINES=2 KERNEL_SCAN_LINES=2 run_fix) ||
  fail "a missing interface does not make USB errors count" "$out"
[[ ! -s $calls ]] || fail "a missing interface alone never justifies a reload" "$(cat "$calls")"
pass "USB errors cannot trigger a reload while the built-in radio is missing"

# A USB adapter can connect while the built-in Wi-Fi is still disconnected.
out=$(WIFI_ID=4425 KERNEL_SCAN_LINES=2 WIFI_STATE_AFTER_RELOAD=disconnected USB_WIFI_STATE_AFTER_RELOAD=connected run_fix) &&
  fail "an unrelated USB connection does not count as successful recovery" "$out"
grep -q 'still not connected 30s after reload (iface=wlan0 state=disconnected)' <<<"$out" ||
  fail "a failed recovery reports the built-in device state" "$out"
pass "successful recovery requires the built-in Wi-Fi to reconnect"

# Waking out of range of any known network leaves the interface disconnected
# with no wedge signature; the driver must be left alone instead of reloaded.
out=$(run_fix) || fail "waking without a known network exits cleanly" "$out"
grep -q 'no wedge detected after 12s' <<<"$out" ||
  fail "no-network wake reports standing down" "$out"
[[ ! -s $calls ]] ||
  fail "waking without a known network leaves the driver untouched" "$(cat "$calls")"
pass "waking out of range of known networks leaves the driver alone"

# Two ASSOC-REJECT status_code=16 events confirm the wedge and reload immediately.
out=$(REJECT_LINES=2 run_fix) || fail "a confirmed wedge recovers" "$out"
grep -q 'wedged firmware confirmed after 0s' <<<"$out" ||
  fail "two rejects confirm the wedge immediately" "$out"
grep -Fq $'modprobe\t-r\tbrcmfmac_wcc\tbrcmfmac' "$calls" ||
  fail "a confirmed wedge unloads the driver stack" "$(cat "$calls")"
grep -Fxq $'modprobe\tbrcmfmac' "$calls" ||
  fail "a confirmed wedge reloads the driver" "$(cat "$calls")"
grep -q 'reconnected' <<<"$out" ||
  fail "the reload is followed by a reconnect" "$out"
pass "two association rejects confirm the wedge and reload the driver"

# Repeated -52 (EBADE) scan failures from either brcmfmac or wpa_supplicant
# also confirm a wedge even before association is attempted.
out=$(KERNEL_SCAN_LINES=2 run_fix) || fail "repeated kernel -52 scan errors recover" "$out"
grep -q 'wedged firmware confirmed after 0s' <<<"$out" ||
  fail "two kernel -52 scan errors confirm a wedge" "$out"
grep -Fxq $'modprobe\tbrcmfmac' "$calls" ||
  fail "repeated kernel -52 scan errors reload the driver" "$(cat "$calls")"
pass "two kernel -52 scan errors confirm the wedge and reload the driver"

out=$(SUPPLICANT_SCAN_LINES=2 run_fix) || fail "repeated supplicant -52 scan errors recover" "$out"
grep -q 'wedged firmware confirmed after 0s' <<<"$out" ||
  fail "two supplicant -52 scan errors confirm a wedge" "$out"
grep -Fxq $'modprobe\tbrcmfmac' "$calls" ||
  fail "repeated supplicant -52 scan errors reload the driver" "$(cat "$calls")"
pass "two supplicant -52 scan errors confirm the wedge and reload the driver"

# A single scan error (even logged by both kernel and supplicant), an unrelated
# scan errno, or one scan error plus one reject do not confirm a wedge.
out=$(KERNEL_SCAN_LINES=1 SUPPLICANT_SCAN_LINES=1 REJECT_LINES=1 run_fix) ||
  fail "single transient errors stand down cleanly" "$out"
! grep -q 'wedged firmware confirmed' <<<"$out" ||
  fail "single errors across layers must not combine into a wedge" "$out"
[[ ! -s $calls ]] ||
  fail "single transient errors leave the driver untouched" "$(cat "$calls")"
pass "single transient scan/assoc errors never reload the driver"

out=$(KERNEL_SCAN_LINES=2 SUPPLICANT_SCAN_LINES=2 SCAN_ERR=-520 run_fix) ||
  fail "unrelated scan error codes stand down cleanly" "$out"
[[ ! -s $calls ]] ||
  fail "ret=-520 / scan error (-520) must not reload the driver" "$(cat "$calls")"
pass "unrelated scan error codes do not confirm a wedge"

# One reject is not a signature - a healthy association can be refused once -
# so the command stands down instead of reloading.
out=$(REJECT_LINES=1 run_fix) || fail "a single reject stands down cleanly" "$out"
! grep -q 'wedged firmware confirmed' <<<"$out" ||
  fail "one reject does not confirm a wedge" "$out"
grep -q 'no wedge detected after 12s' <<<"$out" ||
  fail "one reject waits out the observation window and stands down" "$out"
[[ ! -s $calls ]] ||
  fail "one reject leaves the driver untouched" "$(cat "$calls")"
pass "a single reject stands down without reloading the driver"

# A status code that merely starts with 16 is a different rejection, not the
# wedge signature.
out=$(REJECT_LINES=2 STATUS_CODE=160 run_fix) ||
  fail "an unrelated status code stands down cleanly" "$out"
! grep -q 'wedged firmware confirmed' <<<"$out" ||
  fail "status_code=160 does not count as status_code=16" "$out"
[[ ! -s $calls ]] ||
  fail "status_code=160 leaves the driver untouched" "$(cat "$calls")"
pass "an unrelated status code does not confirm a wedge"

# The cursor pins the journal position, so the clock stepping backwards across
# resume (an RTC quirk on some Apple Silicon kernels) cannot hide the
# signature the way it empties a --since window.
out=$(REJECT_LINES=2 SINCE_EMPTY=1 run_fix) ||
  fail "wedge detection survives a clock step" "$out"
grep -q 'wedged firmware confirmed after 0s' <<<"$out" ||
  fail "the cursor is immune to the clock stepping backwards" "$out"
pass "wedge detection survives the clock stepping backwards across resume"

# Without a cursor the --since window still catches the signature.
out=$(CURSOR_FAILS=1 REJECT_LINES=2 run_fix) ||
  fail "the --since fallback still recovers" "$out"
grep -q 'wedged firmware confirmed after 0s' <<<"$out" ||
  fail "a failed cursor capture falls back to the --since window" "$out"
pass "a failed cursor capture falls back to the --since window"

# With no cursor and an empty window, stale rejects from the last genuine
# wedge sit in the unwindowed journal; counting them would reload the driver
# on a healthy resume. Standing down is the correct answer.
out=$(CURSOR_FAILS=1 SINCE_EMPTY=1 STALE_REJECTS=2 run_fix) ||
  fail "an empty window stands down cleanly" "$out"
! grep -q 'wedged firmware confirmed' <<<"$out" ||
  fail "stale pre-suspend rejects do not confirm a fresh wedge" "$out"
grep -q 'no wedge detected after 12s' <<<"$out" ||
  fail "an empty window stands down without reloading" "$out"
[[ ! -s $calls ]] ||
  fail "stale pre-suspend rejects leave the driver untouched" "$(cat "$calls")"
pass "stale journal history never fakes a wedge"

# A driver that will not unload needs a reboot, not a retry loop.
out=$(REJECT_LINES=2 UNLOAD_FAILS=1 run_fix) &&
  fail "a failed unload is reported as a failure" "$out"
grep -q 'failed to unload' <<<"$out" ||
  fail "a failed unload says a reboot is needed" "$out"
pass "a driver that will not unload fails loudly"

# A reload that never reconnects exits nonzero so the journal shows the
# failure instead of a silent success.
out=$(REJECT_LINES=2 RELOAD_MARKER="" run_fix) &&
  fail "a reload that never reconnects is reported as a failure" "$out"
grep -q 'still not connected 30s after reload' <<<"$out" ||
  fail "a reload that never reconnects says so" "$out"
pass "a reload that never reconnects fails loudly"

out=$(REJECT_LINES=2 LOAD_FAILS=1 run_fix) && fail "failed driver reload must fail" "$out"
grep -q 'failed to reload' <<<"$out" || fail "failed reload is diagnosed" "$out"
for spec in 'x86 4433' 'aarch64 4434' 'qualcomm 4425' 'error 4434' 'aarch64-apple 4488' 'aarch64-apple 0000'; do
  read -r PLATFORM WIFI_ID <<<"$spec"
  REJECT_LINES=2 run_fix >/dev/null 2>&1
  [[ ! -s $calls ]] || fail "unsupported hardware must not reload" "$spec"
done
pass "failed reload and excluded chipsets are safe"

# BCM4378, BCM4387 and BCM4388 all wedge across s2idle, so each one recovers.
for WIFI_ID in 4425 4433 4434; do
  PLATFORM=aarch64-apple
  out=$(REJECT_LINES=2 run_fix) || fail "a wedged $WIFI_ID recovers" "$out"
  grep -Fxq $'modprobe\tbrcmfmac' "$calls" || fail "a wedged $WIFI_ID reloads the driver" "$(cat "$calls")"
done
pass "BCM4378, BCM4387 and BCM4388 recover on Apple Silicon"
