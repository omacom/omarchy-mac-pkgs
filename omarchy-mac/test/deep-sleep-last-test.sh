#!/bin/bash
set -euo pipefail
source "$(dirname "$0")/base-test.sh"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
"$ROOT/install" "$work/stage"
tool=$work/stage/usr/bin/omarchy-mac-deep-sleep
mkdir "$work/bin"
stub_apple_predicate "$work/bin"
cat >"$work/bin/omarchy-hw-platform" <<'STUB'
#!/bin/bash
echo "${PLATFORM:-aarch64-apple}"
STUB
cat >"$work/bin/journalctl" <<'STUB'
#!/bin/bash
[[ $* == "--system -b -k -q --no-pager --no-hostname -o short-iso" ]] || exit 2
cat "${0%/*}/../journal"
exit "${journal_status:-0}"
STUB
printf '#!/bin/bash\ntouch "%s/changed"\nexit 1\n' "$work" >"$work/bin/sudo"
chmod +x "$work/bin/"*
export PATH="$work/bin:$PATH" OMARCHY_MAC_SEP_HELPER="$work/bin/sudo" OMARCHY_MAC_SEP_ROOT="$work/root"
unset PLATFORM journal_status

first=2026-12-01T23:45:00+00:00
last=2026-12-02T06:35:00+00:00
deep="$first kernel: PM: suspend entry (deep)"
light="$first kernel: PM: suspend entry (s2idle)"
end="$last kernel: PM: suspend exit"
apple="$last kernel: apple-sleep 300700000.sleep-controller:"
resume="$apple back from sleep, boot object resumes"
veto="$first kernel: PM: deep sleep vetoed by the platform, suspending to idle"
retry="$last kernel: PM: dark wake: suspending again (deep)"
other="$last kernel: t6041-sleep 300700000.sleep-controller:"
fallback="$last kernel: PM: deep sleep refused (-16), falling back to s2idle"
refused="$apple refused: SEP has no prepared irreversible sleep request"
early="$last kernel: PM: Some devices failed to suspend, or early wake event detected"
before_sleep="$apple refused before SEP SLEEP was sent"

expect() {
  local expected=$1 result
  shift
  printf '%s\n' "$@" >"$work/journal"
  result=$("$tool" last) || fail 'last should read the kernel journal' "$result"
  [[ $result == *"$expected"* ]] || fail "expected $expected" "$result"
}

expect "The Mac woke from deep sleep. The resume count rose from 9 to 10." "$light" "$end" "$deep" "$resume 9 -> 10" "$end"
[[ $("$tool" last) == *"$first to $last"* ]] || fail 'show the timestamps of the matching entry and exit'
expect 'rose from 18446744073709551614 to 18446744073709551615' "$deep" "$resume 18446744073709551614 -> 18446744073709551615" "$end"
expect 'sleep controller recorded a wake source' "$deep" "$other wake source: SMC.CPUWakeupAP (101)" "$end"
expect 'sleep controller recorded a wake source' "$deep" "$other wake source: 49" "$end"
pass 'last pairs the most recent suspend with its resume evidence and timestamps'

for counts in '3 -> 3' '12 -> 2' 'unknown -> 3' '3 -> 04' '00 -> 1' '1 -> 18446744073709551616'; do
  expect 'Deep sleep is unconfirmed' "$deep" "$resume 1 -> 2" "$resume $counts" "$end"
done
for source in 'unknown' '-1' '2 invalid' 'SMC.CPUWakeupAP' 'SMC.CPUWakeupAP (01)' '4294967296'; do
  expect 'Deep sleep is unconfirmed' "$deep" "$other wake source: $source" "$end"
done
for line in "$apple wake source: SMC" "$apple deep sleep is the default: boot object resumes 1"; do
  expect 'Deep sleep is unconfirmed' "$deep" "$resume 1 -> 2" "$end" "$deep" "$line" "$end"
done
expect 'Secure Enclave was not ready' "$deep" "$before_sleep" "$end"
expect 'Secure Enclave was not ready' "$deep" "$refused" "$end"
expect 'Secure Enclave was not ready' "$deep" "$other refused: no SEP has a sleep request ready" "$end"
pass 'last never confirms deep sleep from a stale count, a refused request or a previous attempt'

failed_retry='The Mac could not return to deep sleep.'
unknown_retry='The journal does not confirm a return to deep sleep.'
returned='The Mac returned to deep sleep. The resume count rose from 2 to 3.'
expect $'rose from 1 to 2.\n'"$unknown_retry" "$deep" "$resume 1 -> 2" "$retry" "$end"
expect "$unknown_retry" "$deep" "$resume 1 -> 2" "$retry" "$early extra" "$end"
expect $'rose from 4 to 5.\n'"$failed_retry" "$deep" "$resume 4 -> 5" "$retry" "$early" "$end"
expect "$failed_retry The Secure Enclave was not ready." "$deep" "$resume 1 -> 2" "$retry" "$before_sleep" "$end"
expect $'recorded a wake source.\n'"$unknown_retry" "$deep" "$other wake source: 49" "$retry" "$end"
expect $'rose from 1 to 2.\n'"$returned" "$deep" "$resume 1 -> 2" "$retry" "$resume 2 -> 3" "$end"
expect "$returned" "$deep" "$resume 1 -> 2" "$retry" "$early" "$resume 2 -> 3" "$end"
expect $'rose from 2 to 3.\n'"$failed_retry" "$deep" "$resume 1 -> 2" "$retry" "$resume 2 -> 3" "$retry" "$early" "$end"
for failure in "$early" "$refused"; do
  expect "$unknown_retry" "$deep" "$resume 1 -> 2" "$retry" "$failure" "$retry" "$end"
  expect "$returned" "$deep" "$resume 1 -> 2" "$retry" "$failure" "$retry" "$resume 2 -> 3" "$end"
  expect "$unknown_retry" "$deep" "$failure" "$end" "$deep" "$resume 1 -> 2" "$retry" "$end"
done
expect $'rose from 1 to 2.\nDeep sleep was refused. The kernel tried light sleep' "$deep" "$resume 1 -> 2" "$retry" "$fallback" "$end"
expect 'Deep sleep is unconfirmed' "$deep" "$resume 1 -> 2" "$refused" "$retry" "$end"
expect 'Deep sleep is unconfirmed' "$deep" "$resume 1 -> 2" "$retry" "$end" "$deep" "$end"
expect 'incomplete' "$deep" "$resume 1 -> 2" "$retry"
pass 'last keeps confirmed deep sleep across successful, failed and unconfirmed retries'

expect 'tried light sleep (s2idle) instead' "$veto" "$light" "$end"
expect 'tried light sleep (s2idle) instead' "$other deep sleep vetoed: apple_sep PM is not registered" "$light" "$end"
expect 'tried light sleep (s2idle) instead' "$deep" "$fallback" "$end"
expect 'requested light sleep (s2idle)' "$veto" "$light" "$end" "$light" "$end"
expect 'requested light sleep (s2idle)' "$deep" "$resume 5 -> 6" "$retry" "$end" "$light" "$end"
pass 'last distinguishes both kernel fallbacks and a separate light sleep attempt'

expect 'No suspend attempt' ""
expect 'incomplete' "$end"
expect 'incomplete' "$deep" "$resume 1 -> 2"
for line in "$deep" "$end" "$veto" "$retry" "$early" "$refused" "$fallback" "$resume 2 -> 3" "$other wake source: 49"; do
  expect 'incomplete' "$deep" "$resume 1 -> 2" "$end" "$line"
  expect 'rose from 3 to 4' "$line" "$deep" "$resume 3 -> 4" "$end"
done
printf '%s\n' "$deep" "$resume 1 -> 2" "$end" >"$work/journal"
if journal_status=1 "$tool" last >"$work/out" 2>"$work/err"; then fail 'a journal read error must fail'; fi
[[ ! -s $work/out ]] || fail 'discard partial output if journalctl fails'
grep -q 'kernel journal' "$work/err" || fail 'explain a journal read error'
if PLATFORM=x86 "$tool" last >"$work/out" 2>&1; then fail 'last must refuse non-Macs'; fi
if "$tool" last now >"$work/out" 2>&1; then fail 'last accepts no arguments'; fi
[[ ! -e $work/changed && ! -e $OMARCHY_MAC_SEP_ROOT ]] || fail 'last needs neither sudo nor the settings helper'
pass 'last handles incomplete or unavailable journals without changing sleep settings'
