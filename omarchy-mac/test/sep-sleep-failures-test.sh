#!/bin/bash
set -euo pipefail
source "$(dirname "$0")/base-test.sh"
unset PLATFORM SYSTEMD_SLEEP_ACTION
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
  mkdir -p "$root/sys/power/suspend_stats" "$root/etc/omarchy-mac" "$root/proc/sys/kernel/random"
  echo first >"$root/proc/sys/kernel/random/boot_id"
  echo 7.3.0-23-1-ARCH >"$root/proc/sys/kernel/osrelease"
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
for setting in deep 'deep s2idle' 'shallow deep' '"deep"' "'deep' s2idle"; do
  fixture
  : >"$work/log"
  sleep_conf 10-owner "MemorySleepMode=$setting"
  nap 1
  nap 1
  nap 1
  nap 1
  [[ $(<"$mode") == 's2idle [deep]' ]] || fail "$setting: the owner's MemorySleepMode must be kept"
  [[ $(grep -c 'Keeping it, as MemorySleepMode=deep' "$work/log") == 1 ]] || fail "$setting: say once that the setting was kept"
  ! grep -q 'Using suspend-to-idle' "$work/log" || fail "$setting: must not claim a change that would not last"
done
for setting in comment s2idle overridden other-section reset-to-s2idle replace-with-s2idle quoted-words unfinished; do
  fixture
  case $setting in
    comment) sleep_conf 10-owner '#MemorySleepMode=deep' ;;
    s2idle) sleep_conf 10-owner 'MemorySleepMode=s2idle' ;;
    overridden) sleep_conf 10-owner 'MemorySleepMode=deep'; sleep_conf 20-owner 'MemorySleepMode=' ;;
    other-section) mkdir -p "$root/etc/systemd/sleep.conf.d"; printf '[Other]\nMemorySleepMode=deep\n' >"$root/etc/systemd/sleep.conf.d/10-owner.conf" ;;
    reset-to-s2idle) sleep_conf 10-owner 'MemorySleepMode=deep'; sleep_conf 20-owner $'MemorySleepMode=\nMemorySleepMode=s2idle' ;;
    replace-with-s2idle) sleep_conf 10-owner 'MemorySleepMode=deep'; sleep_conf 20-owner 'MemorySleepMode=s2idle' ;;
    quoted-words) sleep_conf 10-owner 'MemorySleepMode="shallow deep s2idle" s2idle' ;;
    unfinished) sleep_conf 10-owner 'MemorySleepMode=s2idle'; sleep_conf 20-owner 'MemorySleepMode=deep "s2idle' ;;
  esac
  nap 1
  nap 1
  nap 1
  [[ $(<"$mode") == "s2idle" ]] || fail "$setting: only MemorySleepMode=deep in [Sleep] keeps deep sleep"
done
# A later MemorySleepMode=deep replaces an earlier MemorySleepMode=s2idle.
fixture
: >"$work/log"
sleep_conf 10-owner 'MemorySleepMode=s2idle'
sleep_conf 20-owner 'MemorySleepMode=deep'
nap 1
nap 1
nap 1
[[ $(<"$mode") == 's2idle [deep]' ]] || fail 'later MemorySleepMode=deep must replace earlier s2idle' "$(<"$mode")"
# A comment starting with "# /" must not end [Sleep].
fixture
: >"$work/log"
mkdir -p "$root/etc/systemd/sleep.conf.d"
printf '[Sleep]\n# /sys/power/mem_sleep mode\nMemorySleepMode=deep\n' >"$root/etc/systemd/sleep.conf.d/10-owner.conf"
nap 1
nap 1
nap 1
[[ $(<"$mode") == 's2idle [deep]' ]] || fail 'comment starting with # / must not end [Sleep]' "$(<"$mode")"
# A misplaced [Other] section must not suppress did_not_wake either.
fixture
mkdir -p "$root/etc/systemd/sleep.conf.d" "$root/var/lib/omarchy-mac"
printf '[Other]\nMemorySleepMode=deep\n' >"$root/etc/systemd/sleep.conf.d/10-owner.conf"
echo 'earlier 7.3.0-23-1-ARCH' >"$root/var/lib/omarchy-mac/deep-sleep-started"
"$hook" pre suspend 2>/dev/null
[[ $(<"$mode") == "s2idle" ]] || fail '[Other] MemorySleepMode=deep must not suppress did_not_wake' "$(<"$mode")"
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
  [[ $(grep -c 'Deep sleep is turned off (/etc/omarchy-mac/no-deep-sleep)' "$work/log") == 4 && $(ls "$root/run/omarchy-mac") == "sep-held-deep" ]] ||
    fail 'each light sleep must say why, be noted for status, and none counts as failed' "$(cat "$work/log")"
done
pass 'the off switch holds before every sleep, over MemorySleepMode=deep too'

# A Mac that restarts in a deep sleep never runs the post hook. It must not do
# that at every lid close, whoever loaded the enclave and whatever its model.
started=$root/var/lib/omarchy-mac/deep-sleep-started
# restart BOOT: /run is empty and the kernel's own mode is back.
restart() {
  rm -rf "$root/run"
  echo "$1" >"$root/proc/sys/kernel/random/boot_id"
  echo 's2idle [deep]' >"$mode"
  echo 0 >"$root/sys/power/suspend_stats/fail"
}

# SuspendState=freeze uses /sys/power/state directly. A selected [deep]
# mode still matters for hybrid sleep and for any fallback list with mem.
fixture
mkdir -p "$root/etc/systemd/sleep.conf.d"
conf=$root/etc/systemd/sleep.conf
dropin=$root/etc/systemd/sleep.conf.d/80-owner.conf
printf '[Sleep]\nSuspendState=freeze\n' >"$conf"
"$hook" pre suspend
[[ ! -e $started ]] || fail 'a freeze must not leave a deep sleep restart note'
restart second
rm "$conf"
nap 0
[[ $(<"$mode") == "s2idle [deep]" ]] || fail 'power loss in freeze must not disable deep sleep'

printf '[Sleep]\nSuspendState=mem\n' >"$conf"
printf '[Sleep]\nSuspendState=freeze\n' >"$dropin"
"$hook" pre suspend
[[ -e $started ]] || fail 'SuspendState entries accumulate across files'
"$hook" post suspend
printf '[Sleep]\nSuspendState=\nSuspendState="fr"eeze\n' >"$dropin"
for _ in {1..3}; do nap 1; done
[[ $(<"$mode") == "s2idle [deep]" && ! -e $root/run/omarchy-mac/sep-sleep-failures ]] ||
  fail 'a reset followed by failed freezes breaks the deep sleep failure streak'
"$hook" pre hybrid-sleep
[[ -e $started ]] || fail 'hybrid sleep can still enter deep sleep with SuspendState=freeze'
"$hook" post hybrid-sleep
printf '[Sleep]\nSuspendState=freeze mem\n' >"$conf"
rm "$dropin"
"$hook" pre suspend
[[ -e $started ]] || fail 'a fallback to mem still needs a deep sleep restart note'
pass 'a freeze does not count as deep sleep, but hybrid sleep and mem fallbacks still do'

for owner in nobody sep-readonly touchid other-loader; do
  fixture
  : >"$work/log"
  case $owner in
    sep-readonly) touch "$root/etc/omarchy-mac/sep-deep-sleep" ;;
    touchid) touch "$root/etc/omarchy-mac/touchid-on" ;;
    other-loader) mkdir -p "$root/sys/module/apple_sep" ;;
  esac
  for failures in 0 1; do
    nap "$failures"
    [[ ! -e $started ]] || fail "$owner: a Mac that came back leaves no note (failures: $failures)"
  done
  restart second
  nap 0
  [[ $(<"$mode") == 's2idle [deep]' ]] || fail "$owner: an ordinary restart keeps deep sleep"
  "$hook" pre suspend
  [[ $(<"$started") == "second 7.3.0-23-1-ARCH" ]] || fail "$owner: the note must be there before the kernel sleeps"
  for boot in third fourth; do
    restart "$boot"
    for i in 1 2; do
      nap 0 2>/dev/null
      [[ $(<"$mode") == "s2idle" && -e $started && -e $root/run/omarchy-mac/sep-held-deep ]] || fail "$owner: sleep $i after a deep sleep that ended in a restart must be light ($boot)"
    done
  done
  restart fifth
  "$hook" pre suspend 2>>"$work/log"
  grep -q 'did not wake from its last deep sleep.*omarchy-mac-deep-sleep on' "$work/log" || fail "$owner: the journal must say why, and what to run"
  # The command removes the note; another kernel gets a try, and one note of its own.
  restart sixth
  if [[ $owner == "nobody" ]]; then rm "$started"; else echo 7.3.0-24-1-ARCH >"$root/proc/sys/kernel/osrelease"; fi
  "$hook" pre suspend
  [[ $(<"$mode") == 's2idle [deep]' && $(<"$started") == "sixth 7.3.0-2"* ]] || fail "$owner: deep sleep must be tried again"
  restart seventh
  nap 0 2>/dev/null
  [[ $(<"$mode") == "s2idle" ]] || fail "$owner: a second restart must count again"
done
# A note that can't be written stops neither the light sleep nor what follows.
for why in off did-not-wake; do
  fixture
  if [[ $why == "off" ]]; then touch "$root/etc/omarchy-mac/no-deep-sleep"; else mkdir -p "${started%/*}"; echo "earlier 7.3.0-23-1-ARCH" >"$started"; fi
  mkdir "$root/run"
  touch "$root/run/omarchy-mac"
  "$hook" pre suspend 2>"$work/log" || fail "a missing note must not fail the hook ($why)" "$(cat "$work/log")"
  [[ $(<"$mode") == "s2idle" && $(wc -l <"$work/log") == 1 ]] || fail "a missing note must not change the sleep ($why)" "$(<"$mode") $(cat "$work/log")"
done
# A rebuild is the same kernel, but not in Aurora's own numbering.
for releases in '7.3.0-23-1-ARCH 7.3.0-23-2-ARCH light' '7.3.0-23-2-ARCH 7.3.0-23-1.1-ARCH light' '7.3.0-23-1-ARCH 7.3.0-24-1-ARCH deep' \
  '7.3.0-23-1-ARCH 7.4.0-23-1-ARCH deep' '7.3.0-2-3-ARCH 7.3.0-23-3-ARCH deep' '7.3.0-1-92-ARCH 7.3.0-1-93-ARCH deep' \
  '7.3.0-1-92-ARCH 7.3.0-1-92-ARCH light' '7.3.0-23-1-ARCH 7.3.0-23-1-own deep' 'own-1 own-2 deep'; do
  read -r before now expected <<<"$releases"
  fixture
  echo "$before" >"$root/proc/sys/kernel/osrelease"
  "$hook" pre suspend
  restart second
  echo "$now" >"$root/proc/sys/kernel/osrelease"
  "$hook" pre suspend 2>/dev/null
  if [[ $expected == "light" ]]; then expected=s2idle; else expected='s2idle [deep]'; fi
  [[ $(<"$mode") == "$expected" ]] || fail "a restart in deep sleep on $before, now on $now, must mean $expected" "$(<"$mode")"
done
# Its name has to reach the disk as well, with the file already complete.
printf '#!/bin/bash\nfor path; do echo "$path: $(ls "$path" | tr "\\n" " ")" >>"%s/synced"; done\nexec /usr/bin/sync "$@"\n' "$work" >"$work/bin/sync"
chmod +x "$work/bin/sync"
fixture
: >"$work/synced"
"$hook" pre suspend
[[ $(<"$work/synced") == "$root/var/lib: omarchy-mac "*"$started.new: $started.new "*"${started%/*}: deep-sleep-started " ]] ||
  fail 'a new note must be synced with its directory, before the kernel sleeps' "$(cat "$work/synced")"
rm "$work/bin/sync"
# An owner's stricter umask doesn't hide the note from the status or the notice.
fixture
(umask 0077 && "$hook" pre suspend)
modes=$(stat -c %a "${started%/*}" "$started" | xargs)
[[ $modes == "755 644" ]] || fail 'the note must be readable without root' "$modes"
# A disk that fills up leaves no half-written note, and says so.
fixture
mkdir -p "${started%/*}"
ln -s /dev/full "$started.new"
"$hook" pre suspend 2>"$work/log" || fail 'a full disk must not stop a sleep'
[[ ! -e $started ]] && grep -q 'Cannot note this deep sleep' "$work/log" || fail 'a full disk must leave no note, and say so' "$(cat "$work/log")"
# What keeps no note, or isn't stopped by one.
for scenario in light owner-deep damaged no-boot unwritable; do
  fixture
  : >"$work/log"
  mkdir -p "${started%/*}"
  expected='s2idle [deep]' note=yes
  case $scenario in
    light) echo '[s2idle] deep' >"$mode"; expected='[s2idle] deep' note=no ;;
    owner-deep) sleep_conf 10-owner 'MemorySleepMode=deep'; echo 'zeroth 7.3.0-23-1-ARCH' >"$started" ;;
    damaged) : >"$started" ;;
    no-boot) rm "$root/proc/sys/kernel/random/boot_id"; note=no ;;
    unwritable) rmdir "${started%/*}"; touch "${started%/*}"; note=no ;;
  esac
  "$hook" pre suspend 2>>"$work/log" || fail "the hook must not stop a sleep ($scenario)"
  [[ $(<"$mode") == "$expected" ]] || fail "$scenario must end in $expected" "$(<"$mode")"
  if [[ $note == "yes" ]]; then
    [[ $(<"$started") == "first "* ]] || fail "$scenario must note this sleep"
  else
    [[ ! -e $started ]] || fail "$scenario must leave no note"
  fi
  "$hook" post suspend 2>>"$work/log" || fail "the hook must survive the wake ($scenario)"
  [[ ! -e $started ]] || fail "$scenario must leave no note after the wake"
  [[ $scenario != "unwritable" ]] || grep -q 'Cannot note this deep sleep' "$work/log" || fail 'say when a restart would go unnoticed'
done
# systemd names the sleep, and in suspend-then-hibernate also the half it is at.
for sleep in 'hibernate hibernate' 'hibernate ' 'suspend-then-hibernate hibernate'; do
  read -r kind action <<<"$sleep"
  for use in deep off card; do
    fixture
    case $use in
      off) touch "$root/etc/omarchy-mac/no-deep-sleep" ;;
      card)
        mkdir -p "$root/sys/block/mmcblk0/holders"
        echo 179:0 >"$root/sys/block/mmcblk0/dev"
        touch "$root/sys/block/mmcblk0/holders/dm-1"
        ;;
    esac
    for when in pre post; do
      SYSTEMD_SLEEP_ACTION=$action "$hook" "$when" "$kind" 2>"$work/log"
      [[ $(<"$mode") == 's2idle [deep]' && ! -s $work/log && ! -e $started && ! -e $root/run ]] || fail "hibernation must change and note nothing ($sleep, $use, $when)" "$(cat "$work/log")"
    done
  done
done
for sleep in 'suspend suspend' 'suspend ' 'hybrid-sleep hybrid-sleep' 'suspend-then-hibernate suspend' 'suspend-then-hibernate suspend-after-failed-hibernate'; do
  read -r kind action <<<"$sleep"
  fixture
  SYSTEMD_SLEEP_ACTION=$action "$hook" pre "$kind"
  [[ -e $started ]] || fail "a sleep that suspends must be noted ($sleep)"
  # The hibernating half leaves a note of an earlier restart alone.
  restart second
  SYSTEMD_SLEEP_ACTION=hibernate "$hook" pre suspend-then-hibernate
  SYSTEMD_SLEEP_ACTION=hibernate "$hook" post suspend-then-hibernate
  SYSTEMD_SLEEP_ACTION=$action "$hook" pre "$kind" 2>/dev/null
  [[ $(<"$mode") == "s2idle" && $(<"$started") == "first "* ]] || fail "a restart in that sleep must count ($sleep)"
done
pass 'only a sleep that suspends is noted, never hibernation'
pass 'after a deep sleep that ended in a restart, sleep stays light until the owner or a new kernel changes that'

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
# A cut-short spared sleep must not override did_not_wake on the next pre or post.
for when in pre post; do
  fixture
  sleep_conf 10-owner 'MemorySleepMode=deep'
  mkdir -p "${started%/*}"
  echo 'earlier 7.3.0-23-1-ARCH' >"$started"
  card
  touch "$root/sys/block/mmcblk0/holders/dm-1"
  "$hook" pre suspend 2>/dev/null
  show_mode
  rm "$root/sys/block/mmcblk0/holders/dm-1" "$root/etc/systemd/sleep.conf.d/10-owner.conf"
  "$hook" "$when" suspend 2>"$work/log"
  [[ $(<"$mode") == '[s2idle] deep' && $(<"$started") == 'earlier 7.3.0-23-1-ARCH' && ! -e $root/run/omarchy-mac/sep-sleep-spares-sd-card && -e $root/run/omarchy-mac/sep-held-deep ]] ||
    fail "spared restore ($when) must not override did_not_wake or overwrite deep-sleep-started" "$(<"$mode") $(<"$started")"
  [[ $when != "pre" ]] || grep -q 'did not wake from its last deep sleep' "$work/log" ||
    fail 'spared restore (pre) under did_not_wake must say why sleep stays light' "$(cat "$work/log")"
done
# A stale spared marker must not override explicit MemorySleepMode=s2idle on pre or post.
for when in pre post; do
  fixture
  card
  touch "$root/sys/block/mmcblk0/holders/dm-1"
  "$hook" pre suspend 2>/dev/null
  show_mode
  rm "$root/sys/block/mmcblk0/holders/dm-1"
  sleep_conf 10-owner 'MemorySleepMode=s2idle'
  "$hook" "$when" suspend 2>"$work/log"
  [[ $(<"$mode") == '[s2idle] deep' && ! -e $root/run/omarchy-mac/sep-sleep-spares-sd-card ]] ||
    fail "spared restore ($when) must honor MemorySleepMode=s2idle" "$(<"$mode")"
done
# A stale spared marker must not restore deep over a failed probe, gave-up marker,
# or a lower-priority MemorySleepMode=s2idle behind a dangling /etc symlink.
for marker in sep-readonly-probing sep-sleep-gave-up; do
  for when in pre post; do
    fixture
    card
    touch "$root/sys/block/mmcblk0/holders/dm-1"
    "$hook" pre suspend 2>/dev/null
    show_mode
    rm "$root/sys/block/mmcblk0/holders/dm-1"
    : >"$root/run/omarchy-mac/$marker"
    "$hook" "$when" suspend 2>"$work/log"
    [[ $(<"$mode") == '[s2idle] deep' && ! -e $root/run/omarchy-mac/sep-sleep-spares-sd-card ]] ||
      fail "spared restore ($when) must not override $marker" "$(<"$mode")"
  done
done
fixture
card
touch "$root/sys/block/mmcblk0/holders/dm-1"
"$hook" pre suspend 2>/dev/null
show_mode
rm "$root/sys/block/mmcblk0/holders/dm-1"
mkdir -p "$root/usr/lib/systemd/sleep.conf.d" "$root/etc/systemd/sleep.conf.d"
printf '[Sleep]\nMemorySleepMode=s2idle\n' >"$root/usr/lib/systemd/sleep.conf.d/10-x.conf"
ln -s /etc/gone "$root/etc/systemd/sleep.conf.d/10-x.conf"
"$hook" pre suspend 2>"$work/log"
[[ $(<"$mode") == '[s2idle] deep' && ! -e $root/run/omarchy-mac/sep-sleep-spares-sd-card ]] ||
  fail 'spared restore must not let a dangling /etc drop-in mask lower MemorySleepMode=s2idle' "$(<"$mode")"
if (( EUID != 0 )); then
  for when in pre post; do
    fixture
    echo '[s2idle] deep' >"$mode"
    mkdir -p "$root/run/omarchy-mac"
    touch "$root/run/omarchy-mac/sep-sleep-spares-sd-card"
    chmod a-w "$mode"
    if "$hook" "$when" suspend 2>"$work/log"; then
      fail "spared restore ($when) must report a failed mode write"
    fi
  done
fi
for marker in etc/omarchy-mac/no-deep-sleep run/omarchy-mac/sep-readonly-probing run/omarchy-mac/sep-sleep-gave-up; do
  fixture
  rm "$mode"
  mkfifo "$mode"
  mkdir -p "$root/run/omarchy-mac"
  touch "$root/run/omarchy-mac/sep-sleep-spares-sd-card"
  "$hook" post suspend 2>/dev/null &
  hook_pid=$!
  for ((i = 0; i < 100; i++)); do
    [[ $(cat "/proc/$hook_pid/wchan" 2>/dev/null || true) == "wait_for_partner" ]] && break
    sleep 0.02
  done
  [[ $(cat "/proc/$hook_pid/wchan" 2>/dev/null || true) == "wait_for_partner" ]] || {
    kill "$hook_pid" 2>/dev/null || true
    wait "$hook_pid" 2>/dev/null || true
    fail 'hook did not reach deep restore write'
  }
  touch "$root/$marker"
  exec 3<>"$mode"
  IFS= read -r -t 2 first <&3 || first=""
  IFS= read -r -t 2 second <&3 || second=""
  exec 3<&-
  wait "$hook_pid"
  [[ $first == "deep" && $second == "s2idle" ]] ||
    fail "$marker racing with spared deep restore must re-select s2idle" "$first/$second"
  if [[ $marker == "etc/omarchy-mac/no-deep-sleep" ]]; then
    [[ -e $root/run/omarchy-mac/sep-held-deep ]] || fail 'off must keep the hold for a retry'
  fi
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

# A missing, unreadable or half-upgraded sleep-config must still honor the off
# switch, failed wakes and light sleep, never leaving deep selected.
for broken in missing unreadable syntax incomplete; do
  broken_cfg=$work/broken-sleep-config-$broken
  rm -f "$broken_cfg"
  case $broken in
    missing) ;;
    unreadable) printf '#!/bin/bash\n' >"$broken_cfg"; chmod 000 "$broken_cfg" ;;
    syntax) printf 'systemd_mode() {\n' >"$broken_cfg" ;;
    incomplete) printf '#!/bin/bash\n# truncated before functions\n' >"$broken_cfg" ;;
  esac
  # Off switch must win and exit 0 without loading sleep-config.
  fixture
  touch "$root/etc/omarchy-mac/no-deep-sleep"
  OMARCHY_MAC_SLEEP_CONFIG=$broken_cfg "$hook" pre suspend 2>"$work/log" ||
    fail "hook with $broken sleep-config and off switch must exit 0" "$(cat "$work/log")"
  [[ $(<"$mode") == "s2idle" && -e $root/run/omarchy-mac/sep-held-deep ]] ||
    fail "hook with $broken sleep-config and off switch must select s2idle" "$(<"$mode")"
  # Failed wake must fall back to s2idle, never deep.
  fixture
  mkdir -p "$root/var/lib/omarchy-mac"
  echo 'earlier 7.3.0-23-1-ARCH' >"$root/var/lib/omarchy-mac/deep-sleep-started"
  OMARCHY_MAC_SLEEP_CONFIG=$broken_cfg "$hook" pre suspend 2>"$work/log" || true
  [[ $(<"$mode") == "s2idle" && -e $root/run/omarchy-mac/sep-held-deep ]] ||
    fail "hook with $broken sleep-config and failed wake must select s2idle" "$(<"$mode")"
  # Unreadable sleep-config without off or failed wake must still hold s2idle,
  # and must not restore deep from a spared SD-card sleep.
  fixture
  OMARCHY_MAC_SLEEP_CONFIG=$broken_cfg "$hook" pre suspend 2>"$work/log" || true
  [[ $(<"$mode") == "s2idle" && -e $root/run/omarchy-mac/sep-held-deep ]] ||
    fail "hook with $broken sleep-config must hold s2idle" "$(<"$mode")"
  fixture
  echo '[s2idle] deep' >"$mode"
  mkdir -p "$root/run/omarchy-mac"
  : >"$root/run/omarchy-mac/sep-sleep-spares-sd-card"
  OMARCHY_MAC_SLEEP_CONFIG=$broken_cfg "$hook" post suspend 2>"$work/log" || true
  [[ $(<"$mode") == '[s2idle] deep' && ! -e $root/run/omarchy-mac/sep-sleep-spares-sd-card ]] ||
    fail "hook with $broken sleep-config must not restore deep from spared" "$(<"$mode")"
  [[ $broken != "unreadable" ]] || chmod 644 "$broken_cfg"
done
pass 'missing, unreadable or half-upgraded sleep-config still honors off, failed wake and s2idle in the sleep hook'

# Leading zeros in a saved failure record must be parsed as base 10, not octal.
fixture
mkdir -p "$root/run/omarchy-mac"
echo '08 02' >"$root/run/omarchy-mac/sep-sleep-failures"
echo '09' >"$root/sys/power/suspend_stats/fail"
"$hook" post suspend 2>"$work/log" || fail 'leading-zero failure counts must not trigger octal parse error' "$(cat "$work/log")"
[[ $(<"$mode") == "s2idle" && -e $root/run/omarchy-mac/sep-sleep-gave-up ]] ||
  fail 'leading-zero 3rd failure must select s2idle and record gave-up' "$(<"$mode")"
pass 'leading-zero failure counts use base-10 arithmetic'

# Helper to configure kernel identity (pkgbase or /proc/version fallback) for
# deep-sleep-started enclave checks.
set_kernel() {
  local kr=$1 pkg=${2:-} ver=${3:-}
  echo "$kr" >"$root/proc/sys/kernel/osrelease"
  rm -rf "$root/usr/lib/modules" "$root/proc/version"
  if [[ -n $pkg ]]; then
    mkdir -p "$root/usr/lib/modules/$kr"
    echo "$pkg" >"$root/usr/lib/modules/$kr/pkgbase"
  fi
  if [[ -n $ver ]]; then
    echo "$ver" >"$root/proc/version"
  fi
}

# On linux-aurora 7.3.0-22+, every Apple Silicon SoC vetoes deep sleep to s2idle
# before freeze when apple_sep is not bound and attached, so pre-sleep skips
# deep-sleep-started (including when real sysfs bind/unbind/uevent/module entries
# exist in the driver folder without any *.sep device).
for kr_case in \
  '7.3.0-22-1-ARCH|linux-aurora|' \
  '7.3.0-23-1-ARCH|linux-aurora|' \
  '7.4.0-2-1-ARCH|linux-aurora|' \
  '7.3.0-23-1-ARCH||Linux version 7.3.0-23-1-ARCH (linux-aurora@archlinux)'; do
  IFS='|' read -r kr pkg ver <<<"$kr_case"
  for state in unbound module-only driver-sysfs-only attach-failed; do
    fixture
    set_kernel "$kr" "$pkg" "$ver"
    case $state in
      unbound) ;;
      module-only) mkdir -p "$root/sys/module/apple_sep" ;;
      driver-sysfs-only)
        mkdir -p "$root/sys/bus/platform/drivers/apple_sep"
        touch "$root/sys/bus/platform/drivers/apple_sep"/{bind,unbind,uevent}
        mkdir -p "$root/sys/bus/platform/drivers/apple_sep/module"
        ;;
      attach-failed)
        mkdir -p "$root/sys/bus/platform/drivers/apple_sep/396400000.sep/diag" "$root/sys/bus/platform/drivers/apple_sep/module"
        touch "$root/sys/bus/platform/drivers/apple_sep"/{bind,unbind,uevent}
        echo failed >"$root/sys/bus/platform/drivers/apple_sep/396400000.sep/diag/attach"
        ;;
    esac
    "$hook" pre suspend 2>"$work/log" || fail "pre suspend ($kr $state) must exit 0" "$(cat "$work/log")"
    [[ ! -e $started ]] || fail "pre suspend on $kr without bound enclave ($state) must not write deep-sleep-started" "$(cat "$started" 2>/dev/null || true)"
    restart second
    "$hook" pre suspend 2>"$work/log" || fail "next boot after light sleep power loss ($kr $state) must exit 0" "$(cat "$work/log")"
    [[ $(<"$mode") == 's2idle [deep]' && ! -e $started ]] ||
      fail "next boot after light sleep power loss ($kr $state) must not force s2idle" "$(<"$mode")"
  done
done
# When apple_sep is bound and attached (or has no diag/attach, or diag/sleep=failed),
# pre-sleep always records deep-sleep-started on linux-aurora 7.3.0-22+.
for state in bound-no-diag bound-attached bound-sleep-failed; do
  fixture
  set_kernel 7.3.0-22-1-ARCH linux-aurora ''
  mkdir -p "$root/sys/bus/platform/drivers/apple_sep/396400000.sep" "$root/sys/bus/platform/drivers/apple_sep/module"
  touch "$root/sys/bus/platform/drivers/apple_sep"/{bind,unbind,uevent}
  case $state in
    bound-attached)
      mkdir -p "$root/sys/bus/platform/drivers/apple_sep/396400000.sep/diag"
      echo attached >"$root/sys/bus/platform/drivers/apple_sep/396400000.sep/diag/attach"
      ;;
    bound-sleep-failed)
      mkdir -p "$root/sys/bus/platform/drivers/apple_sep/396400000.sep/diag"
      echo attached >"$root/sys/bus/platform/drivers/apple_sep/396400000.sep/diag/attach"
      echo failed >"$root/sys/bus/platform/drivers/apple_sep/396400000.sep/diag/sleep"
      ;;
  esac
  "$hook" pre suspend 2>"$work/log" || fail "pre suspend with bound enclave ($state) must exit 0" "$(cat "$work/log")"
  [[ $(<"$started") == "first 7.3.0-22-1-ARCH" ]] || fail "pre suspend with bound enclave ($state) must write deep-sleep-started" "$(cat "$started" 2>/dev/null || true)"
  restart second
  "$hook" pre suspend 2>"$work/log" || fail "next boot after deep sleep restart ($state) must exit 0" "$(cat "$work/log")"
  [[ $(<"$mode") == "s2idle" ]] || fail "next boot after deep sleep restart ($state) must hold s2idle" "$(<"$mode")"
done
# Pre-veto (< 7.3.0-22) and unidentifiable/other kernels may enter deep sleep
# unbound and reset (such as T6000 or T6040 before 7.3.0-22), so pre-sleep must
# still record deep-sleep-started whenever unbound or attach-failed.
for kr_case in \
  '7.3.0-21-1-ARCH|linux-aurora|' \
  '7.3.0-1-92-ARCH|linux-aurora|' \
  '7.3.0-23-1-ARCH|linux-other|' \
  '7.3.0-23-1-ARCH||Linux version 7.3.0-23-1-ARCH (custom@host)' \
  '7.3.0-custom|linux-aurora|'; do
  IFS='|' read -r kr pkg ver <<<"$kr_case"
  for state in unbound driver-sysfs-only attach-failed; do
    fixture
    set_kernel "$kr" "$pkg" "$ver"
    case $state in
      unbound) ;;
      driver-sysfs-only)
        mkdir -p "$root/sys/bus/platform/drivers/apple_sep/module"
        touch "$root/sys/bus/platform/drivers/apple_sep"/{bind,unbind,uevent}
        ;;
      attach-failed)
        mkdir -p "$root/sys/bus/platform/drivers/apple_sep/396400000.sep/diag"
        echo failed >"$root/sys/bus/platform/drivers/apple_sep/396400000.sep/diag/attach"
        ;;
    esac
    "$hook" pre suspend 2>"$work/log" || fail "pre suspend on pre-veto/unknown kernel ($kr $state) must exit 0" "$(cat "$work/log")"
    [[ $(<"$started") == "first $kr" ]] ||
      fail "pre-veto/unknown kernel ($kr $state) must still record deep-sleep-started" "$(cat "$started" 2>/dev/null || true)"
    restart second
    "$hook" pre suspend 2>"$work/log" || fail "next boot on pre-veto/unknown kernel ($kr $state) must exit 0" "$(cat "$work/log")"
    [[ $(<"$mode") == "s2idle" ]] ||
      fail "next boot after crash on pre-veto/unknown kernel ($kr $state) must hold s2idle" "$(<"$mode")"
  done
done
# Off switch still wins with a bound enclave on linux-aurora 7.3.0-22+.
fixture
set_kernel 7.3.0-23-1-ARCH linux-aurora ''
mkdir -p "$root/sys/bus/platform/drivers/apple_sep/396400000.sep/diag"
echo attached >"$root/sys/bus/platform/drivers/apple_sep/396400000.sep/diag/attach"
touch "$root/etc/omarchy-mac/no-deep-sleep"
"$hook" pre suspend 2>"$work/log" || fail 'off switch with bound enclave must exit 0' "$(cat "$work/log")"
[[ $(<"$mode") == "s2idle" && ! -e $started ]] || fail 'off switch with bound enclave must hold s2idle without noting deep sleep' "$(<"$mode")"
pass 'pre-sleep skips deep-sleep-started only on linux-aurora 7.3.0-22+ without a bound attached enclave, failing safe on older or unknown kernels'
