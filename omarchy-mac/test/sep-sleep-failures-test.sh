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

# A card in the built-in slot: deep sleep can cut its power with writes pending.
card() {
  mkdir -p "$root/sys/block/mmcblk0/holders" "$root/sys/block/mmcblk0/mmcblk0p1/holders" "$root/proc/self"
  echo 179:0 >"$root/sys/block/mmcblk0/dev"
  echo 179:1 >"$root/sys/block/mmcblk0/mmcblk0p1/dev"
  printf 'Filename\tType\tSize\tUsed\tPriority\n/dev/zram0 partition 16196080 0 100\n' >"$root/proc/swaps"
  echo '26 1 0:24 /@ / rw - btrfs /dev/mapper/root rw' >"$root/proc/self/mountinfo"
}
show_mode() {
  # Emulate how sysfs shows a mode after a write.
  case $(<"$mode") in
    deep) echo 's2idle [deep]' >"$mode" ;;
    s2idle) echo '[s2idle] deep' >"$mode" ;;
  esac
}
for use in mount whole-disk fuse luks lvm swap btrfs btrfs-second loop; do
  fixture
  : >"$work/log"
  card
  part=$root/sys/block/mmcblk0/mmcblk0p1
  case $use in
    mount) echo '41 57 179:1 / /run/media/me/CARD rw,relatime shared:228 - vfat /dev/mmcblk0p1 rw' >>"$root/proc/self/mountinfo" ;;
    whole-disk) echo '41 57 179:0 / /mnt rw - exfat /dev/mmcblk0 rw' >>"$root/proc/self/mountinfo" ;;
    fuse) echo '142 35 0:68 / /run/media/me/CARD rw,nosuid shared:3 - fuseblk /dev/mmcblk0p1 rw,user_id=0' >>"$root/proc/self/mountinfo" ;;
    loop) mkdir -p "$root/sys/block/loop0/loop" "$root/sys/block/loop1/loop"; echo /home/me/image >"$root/sys/block/loop0/loop/backing_file"; echo /dev/mmcblk0p1 >"$root/sys/block/loop1/loop/backing_file" ;;
    luks) touch "$part/holders/dm-1" ;;
    lvm) touch "$root/sys/block/mmcblk0/holders/dm-2" ;;
    swap) echo '/dev/mmcblk0p1 partition 1024 0 -2' >>"$root/proc/swaps" ;;
    btrfs) echo '41 57 0:61 / /mnt rw - btrfs /dev/mmcblk0p1 rw' >>"$root/proc/self/mountinfo" ;;
    btrfs-second) mkdir -p "$root/sys/fs/btrfs/4f4d/devices/mmcblk0p1"; echo '41 57 0:61 / /mnt rw - btrfs /dev/sda1 rw' >>"$root/proc/self/mountinfo" ;;
  esac
  # Two failed deep sleeps, then one with the card in use that fails as well.
  mv "$root/sys/block" "$root/sys/no-block"
  nap 1
  nap 1
  mv "$root/sys/no-block" "$root/sys/block"
  "$hook" pre suspend 2>>"$work/log"
  show_mode
  [[ $(<"$mode") == '[s2idle] deep' ]] || fail "a card in use ($use) must mean light sleep"
  grep -q 'An SD card is in use.*for this sleep' "$work/log" || fail "the journal must say why the sleep is light ($use)"
  echo 6 >"$root/sys/power/suspend_stats/fail"
  "$hook" post suspend 2>>"$work/log"
  show_mode
  [[ $(<"$mode") == 's2idle [deep]' && ! -e $root/run/omarchy-mac/sep-sleep-spares-sd-card ]] || fail "deep sleep must be back after that sleep ($use)"
  [[ ! -e $root/run/omarchy-mac/sep-sleep-gave-up ]] || fail "a sleep that spared a card must not count as failed ($use)"
  # Without the card: deep, and the two failures before it still count.
  rm -r "$root/sys/block"
  "$hook" pre suspend 2>>"$work/log"
  [[ $(<"$mode") == 's2idle [deep]' ]] || fail "the next sleep without the card must be deep ($use)"
  echo 7 >"$root/sys/power/suspend_stats/fail"
  "$hook" post suspend 2>>"$work/log"
  [[ $(<"$mode") == "s2idle" ]] || fail "a third failed deep sleep must still end deep sleep ($use)"
done
for idle in no-card not-mounted other-mount light; do
  fixture
  : >"$work/log"
  [[ $idle == "no-card" ]] || card
  case $idle in
    # 1179:1, 179:11 and mmcblk0p12 are other devices.
    other-mount)
      printf '41 57 1179:1 / /a rw - ext4 /dev/sda1 rw\n42 57 179:11 / /b rw - ext4 /dev/sdb1 rw\n' >>"$root/proc/self/mountinfo"
      echo '43 57 0:70 / /c rw - fuseblk /dev/mmcblk0p12 rw' >>"$root/proc/self/mountinfo"
      mkdir -p "$root/sys/block/loop0/loop"
      echo /dev/mmcblk0p12 >"$root/sys/block/loop0/loop/backing_file"
      ;;
    light) echo '41 57 179:1 / /mnt rw - vfat /dev/mmcblk0p1 rw' >>"$root/proc/self/mountinfo"; echo '[s2idle] deep' >"$mode" ;;
  esac
  original=$(<"$mode")
  nap 0
  [[ $(<"$mode") == "$original" && ! -s $work/log ]] || fail "sleep must not change without a card in use ($idle)" "$(<"$mode") $(cat "$work/log")"
done
# Cut short before its post, and turned off during the sleep.
for scenario in no-post turned-off; do
  fixture
  card
  touch "$root/sys/block/mmcblk0/holders/dm-1"
  "$hook" pre suspend 2>/dev/null
  show_mode
  rm "$root/sys/block/mmcblk0/holders/dm-1"
  if [[ $scenario == "no-post" ]]; then
    "$hook" pre suspend 2>/dev/null
    expected=deep
  else
    touch "$root/etc/omarchy-mac/no-deep-sleep"
    "$hook" post suspend 2>/dev/null
    expected='[s2idle] deep'
  fi
  [[ $(<"$mode") == "$expected" ]] || fail "after a sleep that spared a card ($scenario) the mode must be $expected" "$(<"$mode")"
done
pass 'an SD card in use gets one light sleep, said in the journal and not counted, and the next sleep is deep again'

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
