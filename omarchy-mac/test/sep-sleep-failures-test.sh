#!/bin/bash
set -euo pipefail
source "$(dirname "$0")/base-test.sh"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
"$ROOT/install" "$work/stage"
hook=$work/stage/usr/lib/systemd/system-sleep/omarchy-mac-sep-sleep
[[ -x $hook ]] || fail 'systemd runs only an executable sleep hook'

export OMARCHY_MAC_SEP_ROOT=$work/root
root=$OMARCHY_MAC_SEP_ROOT
mode=$root/sys/power/mem_sleep
fixture() {
  rm -rf "$root"
  mkdir -p "$root/sys/power/suspend_stats" "$root/run/omarchy-mac" "$root/etc/omarchy-mac"
  echo 's2idle [deep]' >"$mode"
  echo 3 >"$root/sys/power/suspend_stats/fail"
  touch "$root/run/omarchy-mac/sep-readonly"
}
# nap N: one sleep in which the kernel counts N failed suspends.
nap() {
  "$hook" pre suspend
  echo $(($(<"$root/sys/power/suspend_stats/fail") + $1)) >"$root/sys/power/suspend_stats/fail"
  "$hook" post suspend 2>>"$work/log"
}

fixture
nap 0
nap 1
nap 0
nap 1
[[ $(<"$mode") == 's2idle [deep]' ]] || fail 'earlier failures, or single ones between good sleeps, keep deep sleep'
nap 1
[[ $(<"$mode") == "s2idle" ]] || fail 'two failed sleeps in a row must select s2idle'
grep -q 'failed twice in a row' "$work/log" || fail 'the hook must say why deep sleep stopped'
pass 'deep sleep stops after two failed sleeps in a row and survives a single aborted one'

for owner in touchid other-loader s2idle no-stats; do
  fixture
  case $owner in
    touchid) touch "$root/etc/omarchy-mac/touchid-on" ;;
    other-loader) rm "$root/run/omarchy-mac/sep-readonly" ;;
    s2idle) echo '[s2idle] deep' >"$mode" ;;
    no-stats) mv "$root/sys/power/suspend_stats" "$root/gone" ;;
  esac
  original=$(<"$mode")
  for _ in 1 2 3; do
    "$hook" pre suspend
    if [[ $owner != "no-stats" ]]; then echo $((RANDOM + 10)) >"$root/sys/power/suspend_stats/fail"; fi
    "$hook" post suspend
  done
  [[ $(<"$mode") == "$original" && ! -e $root/run/omarchy-mac/sep-sleep-failures ]] || fail "$owner must be left alone"
done
pass 'the hook leaves Touch ID, other loaders, s2idle and kernels without counters alone'
