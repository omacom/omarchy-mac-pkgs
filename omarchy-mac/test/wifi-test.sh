#!/bin/bash

set -euo pipefail

source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/base-test.sh"

fix="$ROOT/bin/omarchy-wifi-resume-fix"

test_tmp=$(mktemp -d)
trap 'rm -rf "$test_tmp"' EXIT

stub_bin="$test_tmp/bin"
calls="$test_tmp/calls.log"
clock_file="$test_tmp/clock"
service="$test_tmp/etc/systemd/system/omarchy-wifi-resume-fix.service"
reload_marker="$test_tmp/reloaded"
mkdir -p "$stub_bin"

cat >"$stub_bin/lspci" <<'SH'
#!/bin/bash

# Chatty like real lspci: keep writing well past the pipe buffer after the
# match, so a grep -q consumer would die of SIGPIPE and pipefail would read
# that as "no such hardware" (#6608).
if [[ -n ${WIFI_ID:-} ]]; then
  echo "01:00.0 Network controller [0280]: Broadcom Inc. Wireless [14e4:$WIFI_ID]"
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
now=0
[[ -n ${CLOCK_FILE:-} && -f $CLOCK_FILE ]] && read -r now <"$CLOCK_FILE"
state="${WIFI_STATE:-disconnected}"
if [[ -n ${CONNECT_AT:-} ]] && (( now >= CONNECT_AT )); then
  state="connected"
fi
if [[ -n ${RELOAD_MARKER:-} && -e ${RELOAD_MARKER:-} ]]; then
  state="connected"
fi
if [[ $* == *"DEVICE,TYPE"* ]]; then
  echo "wlan0:wifi"
else
  echo "wlan0:$state"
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

case "${REJECT_FORMAT:-assoc-failed}" in
  iwd) reject="iwd[1234]: event: connect-failed, status: ${STATUS_CODE:-16}" ;;
  iwd-reason) reject="iwd[1234]: event: connect-failed, reason: ${STATUS_CODE:-16}" ;;
  wpa) reject="wlan0: CTRL-EVENT-ASSOC-REJECT bssid=00:00:00:00:00:00 status_code=${STATUS_CODE:-16}" ;;
  *) reject="wlan0: Association failed: status ${STATUS_CODE:-16}" ;;
esac
kscan="ieee80211 phy0: brcmf_cfg80211_scan: scan error (${SCAN_ERR:--52})"
uscan="wlan0: CTRL-EVENT-SCAN-FAILED ret=${SCAN_ERR:--52}"
lines=()
append_post_resume() {
  local j now=0 ts
  local -a reject_times=()
  [[ -n ${CLOCK_FILE:-} && -f $CLOCK_FILE ]] && read -r now <"$CLOCK_FILE"
  if [[ -n ${REJECT_TIMES:-} ]]; then
    read -ra reject_times <<<"$REJECT_TIMES"
    for ts in "${reject_times[@]}"; do
      if (( now >= ts )); then
        lines+=("$reject")
      fi
    done
  else
    for ((j = 0; j < ${REJECT_LINES:-0}; j++)); do
      lines+=("$reject")
    done
  fi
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

# The command waits out real seconds between polls; advance a virtual clock
# without blocking so timed reconnect and reject sequences are deterministic.
cat >"$stub_bin/sleep" <<'SH'
#!/bin/bash

if [[ -n ${CLOCK_FILE:-} ]]; then
  now=0
  [[ -f $CLOCK_FILE ]] && read -r now <"$CLOCK_FILE"
  echo $((now + ${1:-1})) >"$CLOCK_FILE"
fi
exit 0
SH

chmod +x "$stub_bin"/*

# Redirect the fixed installed gate into this isolated source tree.
sed "s|/usr/lib/omarchy-mac/wifi-supported|$ROOT/lib/wifi-supported|" "$fix" >"$test_tmp/fix"
chmod +x "$test_tmp/fix"
fix="$test_tmp/fix"
export PLATFORM=aarch64-apple WIFI_ID=4433

# The recovery command itself: wedge detection and the decision to reload.
run_fix() {
  : >"$calls"
  echo 0 >"$clock_file"
  rm -f "$reload_marker"

  RADIO_STATE="${RADIO_STATE:-enabled}" WIFI_STATE="${WIFI_STATE:-disconnected}" \
    CONNECT_AT="${CONNECT_AT:-}" REJECT_TIMES="${REJECT_TIMES:-}" \
    REJECT_LINES="${REJECT_LINES:-0}" KERNEL_SCAN_LINES="${KERNEL_SCAN_LINES:-0}" \
    SUPPLICANT_SCAN_LINES="${SUPPLICANT_SCAN_LINES:-0}" SCAN_ERR="${SCAN_ERR:--52}" \
    SINCE_EMPTY="${SINCE_EMPTY:-0}" \
    CURSOR_FAILS="${CURSOR_FAILS:-0}" STALE_REJECTS="${STALE_REJECTS:-0}" \
    STATUS_CODE="${STATUS_CODE:-16}" REJECT_FORMAT="${REJECT_FORMAT:-assoc-failed}" \
    UNLOAD_FAILS="${UNLOAD_FAILS:-0}" LOAD_FAILS="${LOAD_FAILS:-0}" \
    RELOAD_MARKER="${RELOAD_MARKER-$reload_marker}" CLOCK_FILE="$clock_file" \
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

# Waking out of range of any known network leaves the interface disconnected
# with no wedge signature; the driver must be left alone instead of reloaded.
out=$(run_fix) || fail "waking without a known network exits cleanly" "$out"
grep -q 'no wedge detected after 12s' <<<"$out" ||
  fail "no-network wake reports standing down" "$out"
[[ $(<"$clock_file") == "12" ]] ||
  fail "observation window sleeps exactly 12s" "$(cat "$clock_file")"
[[ ! -s $calls ]] ||
  fail "waking without a known network leaves the driver untouched" "$(cat "$calls")"
pass "waking out of range of known networks leaves the driver alone"

# Two status-16 association rejects confirm the wedge after the 12s reconnect
# window expires without connecting, then reload the driver.
out=$(REJECT_LINES=2 run_fix) || fail "a confirmed wedge recovers" "$out"
grep -q 'wedged firmware confirmed after 12s' <<<"$out" ||
  fail "two rejects confirm the wedge after waiting out the 12s reconnect window" "$out"
grep -Fq $'modprobe\t-r\tbrcmfmac_wcc\tbrcmfmac' "$calls" ||
  fail "a confirmed wedge unloads the driver stack" "$(cat "$calls")"
grep -Fxq $'modprobe\tbrcmfmac' "$calls" ||
  fail "a confirmed wedge reloads the driver" "$(cat "$calls")"
grep -q 'reconnected' <<<"$out" ||
  fail "the reload is followed by a reconnect" "$out"
pass "two association rejects confirm the wedge after 12s and reload the driver"

# iwd 3.12 logs "event: connect-failed, status: 16" when a join is rejected with
# status 16. Two failures during an ordinary join (#80) must not interrupt a
# reconnect that succeeds within the 12s window, while staying disconnected for
# the full 12s confirms a wedge. A single failure, status 160/161, or reason 16
# must never reload.
out=$(WIFI_STATE=connecting REJECT_FORMAT=iwd REJECT_TIMES="1 10" CONNECT_AT=11 run_fix) ||
  fail "connecting at 11s after two iwd status 16 failures exits cleanly" "$out"
grep -q 'wifi back after 11s on wlan0 - no reload needed' <<<"$out" ||
  fail "connecting on the next poll after two iwd rejects reports reconnect" "$out"
! grep -q 'wedged firmware confirmed' <<<"$out" ||
  fail "connecting at 11s must not confirm a wedge" "$out"
[[ $(<"$clock_file") == "11" ]] ||
  fail "reconnect at 11s stops waiting immediately" "$(cat "$clock_file")"
[[ ! -s $calls ]] ||
  fail "connecting at 11s after two iwd rejects leaves the driver untouched" "$(cat "$calls")"
pass "two iwd status 16 failures followed by reconnect at 11s leave the driver alone"

out=$(WIFI_STATE=connecting REJECT_FORMAT=iwd REJECT_TIMES="1 10" CONNECT_AT=12 run_fix) ||
  fail "connecting at 12s after two iwd status 16 failures exits cleanly" "$out"
grep -q 'wifi back after 12s on wlan0 - no reload needed' <<<"$out" ||
  fail "connecting at the 12s boundary reports reconnect without reload" "$out"
! grep -q 'wedged firmware confirmed' <<<"$out" ||
  fail "connecting at 12s must not confirm a wedge" "$out"
[[ $(<"$clock_file") == "12" ]] ||
  fail "reconnect at 12s finishes without an extra sleep" "$(cat "$clock_file")"
[[ ! -s $calls ]] ||
  fail "connecting at 12s after two iwd rejects leaves the driver untouched" "$(cat "$calls")"
pass "two iwd status 16 failures followed by reconnect at 12s leave the driver alone"

out=$(WIFI_STATE=connecting REJECT_FORMAT=iwd REJECT_TIMES="1 10" run_fix) ||
  fail "repeated iwd status 16 without reconnect confirms a wedge" "$out"
grep -q 'wedged firmware confirmed after 12s' <<<"$out" ||
  fail "two iwd status 16 rejects confirm the wedge after the full 12s window" "$out"
grep -Fq $'modprobe\t-r\tbrcmfmac_wcc\tbrcmfmac' "$calls" ||
  fail "confirmed iwd wedge unloads the driver stack" "$(cat "$calls")"
grep -Fxq $'modprobe\tbrcmfmac' "$calls" ||
  fail "confirmed iwd wedge reloads the driver" "$(cat "$calls")"
grep -q 'reconnected' <<<"$out" ||
  fail "confirmed iwd wedge reconnects after reload" "$out"
pass "two iwd connect-failed status 16 lines confirm the wedge after 12s and reload"

out=$(REJECT_FORMAT=iwd REJECT_LINES=1 run_fix) || fail "a single iwd status 16 stands down cleanly" "$out"
! grep -q 'wedged firmware confirmed' <<<"$out" ||
  fail "one iwd status 16 does not confirm a wedge" "$out"
grep -q 'no wedge detected after 12s' <<<"$out" ||
  fail "one iwd status 16 waits out the observation window and stands down" "$out"
[[ ! -s $calls ]] ||
  fail "one iwd status 16 leaves the driver untouched" "$(cat "$calls")"
pass "a single iwd connect-failed status 16 stands down without reloading"

for code in 160 161; do
  out=$(REJECT_FORMAT=iwd REJECT_LINES=2 STATUS_CODE=$code run_fix) ||
    fail "iwd status $code stands down cleanly" "$out"
  ! grep -q 'wedged firmware confirmed' <<<"$out" ||
    fail "iwd status: $code must not match status: 16" "$out"
  [[ ! -s $calls ]] ||
    fail "iwd status: $code leaves the driver untouched" "$(cat "$calls")"
done
out=$(REJECT_FORMAT=iwd-reason REJECT_LINES=2 STATUS_CODE=16 run_fix) ||
  fail "iwd reason 16 stands down cleanly" "$out"
[[ ! -s $calls ]] ||
  fail "iwd connect-failed reason: 16 must not match status: 16" "$(cat "$calls")"
pass "iwd status 160/161 and reason 16 do not confirm a wedge"

out=$(REJECT_FORMAT=wpa REJECT_LINES=2 run_fix) || fail "wpa_supplicant ASSOC-REJECT still recovers" "$out"
grep -q 'wedged firmware confirmed after 12s' <<<"$out" ||
  fail "two wpa_supplicant ASSOC-REJECT lines still confirm a wedge after 12s" "$out"
grep -Fxq $'modprobe\tbrcmfmac' "$calls" ||
  fail "wpa_supplicant ASSOC-REJECT reloads the driver" "$(cat "$calls")"
pass "wpa_supplicant ASSOC-REJECT status_code=16 still confirms the wedge"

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
grep -q 'wedged firmware confirmed after 12s' <<<"$out" ||
  fail "the cursor is immune to the clock stepping backwards" "$out"
pass "wedge detection survives the clock stepping backwards across resume"

# Without a cursor the --since window still catches the signature.
out=$(CURSOR_FAILS=1 REJECT_LINES=2 run_fix) ||
  fail "the --since fallback still recovers" "$out"
grep -q 'wedged firmware confirmed after 12s' <<<"$out" ||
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
