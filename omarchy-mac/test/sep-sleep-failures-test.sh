#!/bin/bash
set -euo pipefail
source "$(dirname "$0")/base-test.sh"
unset PLATFORM
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
"$ROOT/install" "$work/stage"
hook=$work/stage/usr/lib/systemd/system-sleep/omarchy-mac-sep-sleep
[[ -x $hook ]] || fail 'systemd runs only an executable sleep hook'
mkdir "$work/bin"
stub_apple_predicate "$work/bin"
printf '#!/bin/bash\necho "${PLATFORM:-aarch64-apple}"\n' >"$work/bin/omarchy-hw-platform"
chmod +x "$work/bin/omarchy-hw-platform"
export PATH="$work/bin:$PATH"

export OMARCHY_MAC_SEP_ROOT=$work/root
root=$OMARCHY_MAC_SEP_ROOT
mode=$root/sys/power/mem_sleep
fixture() {
  rm -rf "$root"
  mkdir -p "$root/sys/power/suspend_stats" "$root/etc/omarchy-mac"
  echo 's2idle [deep]' >"$mode"
  echo 3 >"$root/sys/power/suspend_stats/fail"
}
# nap N: one sleep in which the kernel counts N failed suspends.
nap() {
  "$hook" pre suspend
  if [[ -e $root/sys/power/suspend_stats/fail ]]; then
    echo $(($(<"$root/sys/power/suspend_stats/fail") + $1)) >"$root/sys/power/suspend_stats/fail"
  fi
  "$hook" post suspend 2>>"$work/log"
}

# No driver, our read-only one, Touch ID's and another tool's all count alike.
for owner in nobody sep-readonly touchid other-loader; do
  fixture
  : >"$work/log"
  case $owner in
    sep-readonly) mkdir -p "$root/run/omarchy-mac"; touch "$root/run/omarchy-mac/sep-readonly" ;;
    touchid) touch "$root/etc/omarchy-mac/touchid-on" ;;
    other-loader) mkdir -p "$root/sys/module/apple_sep" ;;
  esac
  nap 0
  nap 1
  nap 1
  nap 0
  nap 1
  nap 1
  [[ $(<"$mode") == 's2idle [deep]' ]] || fail "$owner: two failures between good sleeps keep deep sleep"
  nap 1
  [[ $(<"$mode") == "s2idle" ]] || fail "$owner: three failed sleeps in a row must select s2idle"
  grep -q 'failed three times in a row' "$work/log" || fail "$owner: the hook must say why deep sleep stopped"
  [[ -e $root/run/omarchy-mac/sep-sleep-gave-up ]] || fail "$owner: a repeat start of the loader must see that deep sleep gave up"
  [[ $(stat -c '%a' "$root/run/omarchy-mac") == "755" ]] || fail "$owner: /run/omarchy-mac stays traversable"
done
pass 'deep sleep stops after three failed sleeps in a row, whoever loaded the enclave, and survives two aborted ones'

# Picking deep sleep again starts from zero, right after the hook gave up or
# after a sleep in s2idle that followed two failures.
echo 's2idle [deep]' >"$mode"
nap 1
nap 1
[[ $(<"$mode") == 's2idle [deep]' ]] || fail 'deep sleep picked again must start a new count'
echo '[s2idle] deep' >"$mode"
nap 1
echo 's2idle [deep]' >"$mode"
nap 1
nap 1
[[ $(<"$mode") == 's2idle [deep]' ]] || fail 'a sleep in s2idle must end the count'
nap 1
[[ $(<"$mode") == "s2idle" ]] || fail 'the new count must still end deep sleep'
pass 'choosing deep sleep again starts a new count'

# A damaged record must not stop the hook for the rest of the boot.
for damage in '' '3' '3 x' 'x 2' $'3 2\n4 2'; do
  for when in pre post; do
    fixture
    mkdir -p "$root/run/omarchy-mac"
    [[ $when == "pre" ]] || "$hook" pre suspend
    printf '%s' "$damage" >"$root/run/omarchy-mac/sep-sleep-failures"
    "$hook" "$when" suspend || fail "the hook must survive a damaged record ($when, '$damage')"
    [[ $(<"$root/run/omarchy-mac/sep-sleep-failures") == "3 0" ]] || fail "a damaged record must start the count again ($when, '$damage')"
    nap 1
    nap 1
    nap 1
    [[ $(<"$mode") == "s2idle" ]] || fail "the count must work again after a damaged record ($when, '$damage')"
  done
done
pass 'a damaged failure record starts the count again'

# An owner's MemorySleepMode=deep wins, and the log must not claim otherwise.
sleep_conf() {
  mkdir -p "$root/etc/systemd/sleep.conf.d"
  printf '[Sleep]\n%s\n' "$2" >"$root/etc/systemd/sleep.conf.d/$1.conf"
}
for setting in deep deep-first; do
  fixture
  : >"$work/log"
  sleep_conf 10-owner "MemorySleepMode=$([[ $setting == "deep" ]] && echo deep || echo 'deep s2idle')"
  nap 1
  nap 1
  nap 1
  nap 1
  [[ $(<"$mode") == 's2idle [deep]' ]] || fail "$setting: the owner's MemorySleepMode must be kept"
  [[ $(grep -c 'Keeping it, as MemorySleepMode=deep' "$work/log") == 1 ]] || fail "$setting: say once that the setting was kept"
  ! grep -q 'Using suspend-to-idle' "$work/log" || fail "$setting: must not claim a change that would not last"
done
for setting in comment s2idle overridden; do
  fixture
  case $setting in
    comment) sleep_conf 10-owner '#MemorySleepMode=deep' ;;
    s2idle) sleep_conf 10-owner 'MemorySleepMode=s2idle' ;;
    overridden) sleep_conf 10-owner 'MemorySleepMode=deep'; sleep_conf 20-owner 'MemorySleepMode=' ;;
  esac
  nap 1
  nap 1
  nap 1
  [[ $(<"$mode") == "s2idle" ]] || fail "$setting: only MemorySleepMode=deep keeps deep sleep"
done
pass "an owner's MemorySleepMode=deep is kept, and the log says so once"

# The owner's off switch holds before every sleep, even over MemorySleepMode=deep,
# which systemd writes again each time just before the hook.
for stats in yes no; do
  fixture
  : >"$work/log"
  sleep_conf 10-owner 'MemorySleepMode=deep'
  touch "$root/etc/omarchy-mac/no-deep-sleep"
  if [[ $stats == "no" ]]; then rm "$root/sys/power/suspend_stats/fail"; fi
  for i in 1 2 3 4; do
    echo 's2idle [deep]' >"$mode"
    "$hook" pre suspend 2>>"$work/log"
    [[ $(<"$mode") == "s2idle" ]] || fail "sleep $i must be light with deep sleep turned off"
    "$hook" post suspend 2>>"$work/log"
    [[ $(<"$mode") == "s2idle" ]] || fail "deep sleep must not come back after sleep $i"
  done
  [[ $(grep -c 'Deep sleep is turned off (/etc/omarchy-mac/no-deep-sleep)' "$work/log") == 4 && ! -e $root/run ]] ||
    fail 'each light sleep must say why, and none counts as failed' "$(cat "$work/log")"
done
pass 'the off switch holds before every sleep, over MemorySleepMode=deep too'

for untouched in s2idle no-stats platform; do
  fixture
  case $untouched in
    s2idle) echo '[s2idle] deep' >"$mode" ;;
    no-stats) rm "$root/sys/power/suspend_stats/fail" ;;
    platform) export PLATFORM=x86 ;;
  esac
  original=$(<"$mode")
  nap 1
  nap 1
  nap 1
  [[ $(<"$mode") == "$original" && ! -e $root/run ]] || fail "$untouched must be left alone"
  unset PLATFORM
done
pass 'the hook leaves s2idle, kernels without counters and other platforms alone'
