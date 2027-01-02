#!/bin/bash
set -euo pipefail
source "$(dirname "$0")/base-test.sh"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

# Touch ID activates only on the first open of /dev/sep-bio, so a udev rule
# starts a unit that opens it once as soon as the kernel publishes it.
"$ROOT/install" "$work/root"
rule=$work/root/usr/lib/udev/rules.d/94-omarchy-mac-touchid.rules
unit=$work/root/usr/lib/systemd/system/omarchy-mac-touchid-activate.service
script=$work/root/usr/lib/omarchy-mac/touchid-activate
[[ -f $rule && -f $unit && -x $script ]] || fail 'the Touch ID rule, unit and script are staged'
grep -Fxq 'ACTION=="add", SUBSYSTEM=="misc", KERNEL=="sep-bio", TAG+="systemd", ENV{SYSTEMD_WANTS}+="omarchy-mac-touchid-activate.service"' "$rule" ||
  fail 'the rule starts the unit when the Secure Enclave publishes sep-bio, and only then'
[[ $(grep -v '^#' "$rule") != *RUN* ]] || fail 'the rule runs nothing itself'
grep -Fxq 'ExecStart=/usr/lib/omarchy-mac/touchid-activate' "$unit" && grep -Fxq 'Type=oneshot' "$unit" &&
  grep -Fxq 'ConditionPathExists=/dev/sep-bio' "$unit" && grep -Fxq 'TimeoutStartSec=60s' "$unit" ||
  fail 'the unit runs the script once, only where the node exists, and within a bounded time'
grep -Fxq 'ConditionPathExists=/var/lib/aurora-sep-keybag.bin' "$unit" ||
  fail 'the unit opens /dev/sep-bio only once the kernel has made the keybag'
grep -Fxq 'ConditionPathExists=/etc/omarchy-mac/touchid-on' "$unit" ||
  fail "the unit opens /dev/sep-bio only once the owner has agreed, whatever loaded the driver"
grep -Fxq 'Before=fprintd.service' "$unit" || fail 'fprintd starts after the unit, not alongside it'
grep -Fxq 'After=omarchy-mac-touchid-wait.service' "$unit" ||
  fail 'the unit runs after the wait, so a fprintd start that pulls it in finds the node'
! grep -q '^StandardInput=' "$unit" || fail 'the platform check does not open /dev/sep-bio as well'
! grep -q '^\[Install\]' "$unit" || fail 'the unit needs no enabling: the rule pulls it in'
pass 'the Touch ID rule, unit and script are staged, and the rule alone starts the unit'

# Every condition must hold: with no keybag the unit is skipped, so nothing
# opens the node and latches a failed activation for the boot, and without the
# owner's agreement nothing opens it at all.
if command -v systemd-analyze >/dev/null && systemd-analyze condition --help >/dev/null 2>&1; then
  conditions=$(grep '^ConditionPathExists=' "$unit")
  node=$work/condition/sep-bio
  keybag=$work/condition/aurora-sep-keybag.bin
  agreed=$work/condition/touchid-on
  mkdir -p "$work/condition"
  check() {
    local list=${conditions//\/dev\/sep-bio/$node}
    list=${list//\/var\/lib\/aurora-sep-keybag.bin/$keybag}
    list=${list//\/etc\/omarchy-mac\/touchid-on/$agreed}
    mapfile -t list <<<"$list"
    systemd-analyze condition "${list[@]}" >/dev/null 2>&1
  }
  touch "$node" "$agreed"
  ! check || fail 'a Mac with the node but no keybag skips the unit'
  touch "$keybag"
  check || fail 'an agreed Mac with the node and the keybag runs the unit'
  rm "$agreed"
  ! check || fail 'a Mac whose owner has not agreed skips the unit'
  touch "$agreed"
  rm "$node"
  ! check || fail 'a Mac with a keybag but no node skips the unit'
  pass 'the unit runs only where the owner agreed and both the node and the keybag exist'
fi

# The script, run against a fixture node and sysfs, records "ready" only when
# all four attributes say Touch ID can enrol and match, and the reason otherwise.
fixture=$work/fixture
diag=$fixture/apple_sep/396400000.sep/diag
status=$fixture/run/omarchy-mac/touchid
mkdir -p "$fixture/bin" "$diag" "$fixture/tree" "$fixture/module"
printf 'apple,j414s\0apple,t6020\0apple,arm-platform\0' >"$fixture/tree/compatible"
printf '#!/bin/sh\necho >>"%s"\nexit 0\n' "$fixture/sleeps" >"$fixture/bin/sleep"
printf '#!/bin/sh\nexit 0\n' >"$fixture/bin/omarchy-hw-apple-silicon"
chmod +x "$fixture/bin/sleep" "$fixture/bin/omarchy-hw-apple-silicon"
attributes() {
  printf '%s\n' "$1" >"$diag/touchid"
  printf '%s\n' "$2" >"$diag/sensor_attach"
  printf '%s\n' "$3" >"$diag/restore"
  printf '%s\n' "$4" >"$diag/matching"
}
run_script() {
  : >"$fixture/sleeps"
  echo '10.00 3.00' >"$fixture/uptime"
  if [[ ${STEP:-} == "no-uptime" ]]; then rm "$fixture/uptime"; fi
  (umask 077 && PATH="$fixture/bin:$PATH" \
    OMARCHY_MAC_TOUCHID_TREE=${OMARCHY_MAC_TOUCHID_TREE:-$fixture/tree} \
    OMARCHY_MAC_TOUCHID_MODULE=${OMARCHY_MAC_TOUCHID_MODULE:-$fixture/module} \
    OMARCHY_MAC_TOUCHID_UPTIME=$fixture/uptime OMARCHY_MAC_TOUCHID_NODE=$fixture/sep-bio OMARCHY_MAC_TOUCHID_DRIVER=$fixture/apple_sep \
    OMARCHY_MAC_TOUCHID_STATUS=$status "$ROOT/lib/touchid-activate" 2>"$fixture/journal")
}
activate() {
  rm -rf "${status%/*}"
  run_script
}
touch "$fixture/sep-bio"
attributes ready attached restored usable
activate || fail 'Touch ID that is ready, attached, restored and usable succeeds'
[[ $(<"$status") == "ready" ]] || fail 'the status reads ready' "$(<"$status")"
[[ $(stat -c %a "$status") == 644 && $(stat -c %a "${status%/*}") == 755 ]] ||
  fail 'the session user can read the status, whatever the umask' "$(stat -c %a "${status%/*}" "$status")"
[[ ! -e $status.new ]] || fail 'the status is replaced in one step'
attributes ready attached empty unverified
activate && [[ $(<"$status") == "ready" ]] || fail 'nothing enrolled yet, behind a guard that has refused nothing, is ready'
rm "$fixture/sep-bio"
attributes ready attached restored usable
activate && [[ $(<"$status") == "ready" ]] || fail 'a node busy with fprintd, on a Touch ID that is ready, is ready'
touch "$fixture/sep-bio"
pass 'the status reads ready only when touchid, sensor_attach, restore and matching all allow enrol and match'

declare -A expected=(
  ["failed unknown unknown unknown"]=failed
  ["ready not-ready unknown unknown"]=not-ready
  ["ready attached unproven usable"]=unproven
  ["ready attached restored blocked"]=blocked
)
for case in "${!expected[@]}"; do
  read -r -a values <<<"$case"
  attributes "${values[@]}"
  ! activate || fail 'a Touch ID that cannot enrol and match fails' "$case"
  [[ $(<"$status") == "${expected[$case]}" ]] || fail 'the status names why' "$case: $(<"$status")"
  [[ $(<"$fixture/journal") == "Touch ID is not ready to enrol and match: "* ]] || fail 'the journal says why' "$case"
  [[ $(wc -l <"$fixture/sleeps") == 0 ]] || fail 'a final answer does not wait' "$case"
done
attributes ready retrying unknown usable
! activate || fail 'an attach still retrying when the wait ends fails'
[[ $(<"$status") == "not-ready" && $(wc -l <"$fixture/sleeps") == 90 ]] ||
  fail 'the script waits 45 s for the later attach round, then records not-ready' "$(<"$status")"
grep -q 'sensor_attach retrying' "$fixture/journal" || fail 'a timeout says what each attribute read'
attributes ready attached restored usable
rm "$diag/matching"
! activate && [[ $(<"$status") == "not-ready" && $(wc -l <"$fixture/sleeps") == 0 ]] ||
  fail 'a kernel without the matching attribute is never ready, and says so at once'
pass 'a Touch ID that cannot enrol and match records why, and only an unsettled attach waits'

# The attributes are read again on every round: the later attach round settles it.
printf '#!/bin/sh\necho >>"%s"\n[ "$(wc -l <"%s")" -lt 3 ] || printf "attached\\n" >"%s"\nexit 0\n' \
  "$fixture/sleeps" "$fixture/sleeps" "$diag/sensor_attach" >"$fixture/bin/sleep"
attributes ready retrying restored usable
activate && [[ $(<"$status") == "ready" && $(wc -l <"$fixture/sleeps") == 3 ]] ||
  fail 'an attach that settles during the wait records ready as soon as it does' "$(wc -l <"$fixture/sleeps")"
printf '#!/bin/sh\necho >>"%s"\nexit 0\n' "$fixture/sleeps" >"$fixture/bin/sleep"
pass 'the wait follows the attach as it settles'

# A sleep in the script's own shell can step its wall clock or its uptime.
sleep() {
  echo >>"$SLEEPS"
  if [[ $STEP == "clock" ]]; then
    ((SECONDS += 57))
    if (( $(wc -l <"$SLEEPS") == 3 )); then echo attached >"$SENSOR_ATTACH"; fi
  else
    echo '55.00 4.00' >"$UPTIME"
  fi
}
export -f sleep
export SLEEPS=$fixture/sleeps SENSOR_ATTACH=$diag/sensor_attach UPTIME=$fixture/uptime
attributes ready retrying restored usable
STEP=clock activate && [[ $(<"$status") == "ready" && $(wc -l <"$fixture/sleeps") == 3 ]] ||
  fail 'a clock correction during the wait does not end it' "$(<"$status") after $(wc -l <"$fixture/sleeps")"
attributes ready retrying restored usable
! STEP=uptime activate && [[ $(<"$status") == "not-ready" && $(wc -l <"$fixture/sleeps") == 1 ]] ||
  fail 'the wait ends 45 s of uptime after the start' "$(<"$status") after $(wc -l <"$fixture/sleeps")"
unset -f sleep
attributes ready retrying restored usable
! STEP=no-uptime activate && [[ $(<"$status") == "not-ready" && $(wc -l <"$fixture/sleeps") == 90 && $(wc -l <"$fixture/journal") == 1 ]] ||
  fail 'without an uptime the attempts still end the wait, and the journal only says why' "$(<"$fixture/journal")"
unset SLEEPS SENSOR_ATTACH UPTIME
pass 'the wait follows uptime, not the wall clock'

# fprintd pulls the activation into each of its starts: once this node has a
# result those starts go straight on; a new node, an update or
# enable-fingerprint runs it again.
needed() {
  PATH="$fixture/bin:$PATH" OMARCHY_MAC_TOUCHID_NODE=$fixture/sep-bio OMARCHY_MAC_TOUCHID_STATUS=$status \
    "$ROOT/lib/touchid-activate" --needed
}
grep -Fxq 'ExecCondition=/usr/lib/omarchy-mac/touchid-activate --needed' "$unit" ||
  fail 'the unit asks whether this node still needs the activation'
rm -rf "${status%/*}"
needed || fail 'a boot without a result runs the activation'
attributes ready attached restored usable
activate
! needed || fail 'a later fprintd start skips the activation once the node is ready'
attributes ready attached restored blocked
! activate
! needed || fail 'a later fprintd start skips it after a final failure too, instead of waiting again'
mv "$fixture/sep-bio" "$fixture/sep-bio.old"
touch "$fixture/sep-bio"
needed || fail 'a node the driver made again runs the activation again'
rm -f "$fixture/sep-bio.old"
grep -q 'rm -f /run/omarchy-mac/touchid-activated; systemctl --quiet start omarchy-mac-touchid-activate.service;' \
  "$ROOT/share/libalpm/hooks/90-omarchy-mac-touchid.hook" || fail 'an update runs the activation again'
grep -q 'rm -f "${status_file%/\*}/touchid-activated"' "$ROOT/lib/touchid-enable" ||
  fail 'enable-fingerprint runs the activation again'
pass 'fprintd starts skip the activation once this node has a result; a new node, an update or enable-fingerprint runs it again'

# An update runs the unit again: a later bring-up that fell short does not undo
# this boot's "ready", but a final failure does.
attributes ready attached restored usable
activate
attributes not-ready attached restored usable
run_script && [[ $(<"$status") == "ready" && $(wc -l <"$fixture/sleeps") == 0 ]] ||
  fail "a re-run keeps this boot's ready through a bring-up that fell short"
attributes ready retrying restored usable
! run_script && [[ $(<"$status") == "not-ready" ]] ||
  fail 'a driver loaded again this boot earns ready afresh, from its own attach'
attributes ready attached restored usable
activate
attributes ready attached restored blocked
! run_script && [[ $(<"$status") == "blocked" ]] || fail 'a re-run records a final failure over ready'
pass "a re-run keeps this boot's ready unless Touch ID can no longer match"

# The update that installs the rule finds /dev/sep-bio already there, so a
# pacman hook starts the unit itself rather than waiting for a reboot.
hook=$work/root/usr/share/libalpm/hooks/90-omarchy-mac-touchid.hook
[[ -f $hook ]] || fail 'the Touch ID pacman hook is staged'
grep -Fxq 'Target = usr/lib/udev/rules.d/94-omarchy-mac-touchid.rules' "$hook" &&
  grep -Fxq 'Operation = Install' "$hook" && grep -Fxq 'Operation = Upgrade' "$hook" &&
  grep -Fxq 'When = PostTransaction' "$hook" && grep -Fxq 'Description = Checking Touch ID...' "$hook" &&
  grep -Fxq "Exec = /usr/bin/sh -c 'systemd-detect-virt --quiet --chroot || ! systemd-notify --booted || { systemctl --quiet start omarchy-mac-touchid-status.service; rm -f /run/omarchy-mac/touchid-activated; systemctl --quiet start omarchy-mac-touchid-activate.service; true; }'" "$hook" ||
  fail 'the hook records the status, then activates, after the transaction that installs or updates the rule, and never fails it'
# Run as pacman runs it, booted: the status first, the activation even when the
# status fails, and the transaction never fails.
hook_command=$(sed -n "s|^Exec = /usr/bin/sh -c '\(.*\)'$|\1|p" "$hook")
# Its rm works on the fixture: run as root, it would delete this machine's own record.
hook_command=${hook_command//\/run\/omarchy-mac\//$fixture/hookrun/}
[[ $hook_command == *"rm -f $fixture/hookrun/touchid-activated;"* && $hook_command != *" /run/"* ]] ||
  fail 'the hook runs against the fixture, never the real /run' "$hook_command"
mkdir -p "$fixture/hookbin" "$fixture/hookrun"
touch "$fixture/hookrun/touchid-activated"
printf '#!/bin/sh\nexit 1\n' >"$fixture/hookbin/systemd-detect-virt"
printf '#!/bin/sh\nexit 0\n' >"$fixture/hookbin/systemd-notify"
printf '#!/bin/sh\necho "$@" >>"%s"\nexit 1\n' "$fixture/hookcalls" >"$fixture/hookbin/systemctl"
chmod +x "$fixture/hookbin/"*
: >"$fixture/hookcalls"
PATH="$fixture/hookbin:$PATH" sh -c "$hook_command" &&
  [[ $(<"$fixture/hookcalls") == $'--quiet start omarchy-mac-touchid-status.service\n--quiet start omarchy-mac-touchid-activate.service' ]] ||
  fail 'the hook starts the status, then the activation, and never fails' "$(<"$fixture/hookcalls")"
[[ ! -e $fixture/hookrun/touchid-activated ]] || fail "the hook clears the last activation's record, so the unit runs again"
target=$(sed -n 's/^Target = //p' "$hook")
[[ -f $work/root/$target ]] || fail "the hook's target is the staged rule" "$target"
pass 'an install or update activates Touch ID in the same session'

if command -v udevadm >/dev/null && udevadm verify --help >/dev/null 2>&1; then
  udevadm verify --no-style "$rule" >/dev/null || fail 'udevadm accepts the rule'
  pass 'udevadm accepts the Touch ID rule'
fi

# fprintd resolves libfprint-git's allowance for /dev/sep-bio when it starts, so
# the drop-in orders it after a unit that waits for the node, and adds no allowance.
dropin=$work/root/usr/lib/systemd/system/fprintd.service.d/50-omarchy-mac-touchid.conf
wait_unit=$work/root/usr/lib/systemd/system/omarchy-mac-touchid-wait.service
[[ -f $dropin && -f $wait_unit ]] || fail 'the fprintd drop-in and the wait unit are staged'
grep -Fxq 'Wants=omarchy-mac-touchid-wait.service' "$dropin" &&
  grep -Fxq 'After=omarchy-mac-touchid-load.service omarchy-mac-touchid-wait.service omarchy-mac-touchid-activate.service' "$dropin" ||
  fail 'fprintd starts after the wait and the activation'
grep -Fxq 'Wants=omarchy-mac-touchid-activate.service' "$dropin" ||
  fail 'fprintd pulls the activation into its own start, so the order holds whichever is queued first'
! grep -qE '^(DeviceAllow|DevicePolicy|ExecStartPre)=' "$dropin" ||
  fail "the drop-in leaves fprintd's devices to libfprint-git, which owns the allowance"
grep -Fxq 'After=omarchy-mac-touchid-load.service omarchy-mac-sep-readonly.service' "$wait_unit" ||
  fail "the wait follows the boot-time load, so it never looks before the driver has a device"
grep -Fxq 'Type=oneshot' "$wait_unit" && grep -Fxq 'TimeoutStartSec=20s' "$wait_unit" &&
  ! grep -q '^RemainAfterExit=' "$wait_unit" && ! grep -q '^\[Install\]' "$wait_unit" ||
  fail 'the wait runs again before each fprintd start, bounded, and needs no enabling'
condition=$(sed -n "s|^ExecCondition=/usr/bin/sh -c '\(.*\)'$|\1|p" "$wait_unit")
[[ -n $condition ]] || fail 'the wait checks for a read-only driver'
condition=${condition//\/sys\/module\/apple_sep\/parameters\/keystore_only/$fixture/keystore_only}
condition=${condition//\/etc\/omarchy-mac\/touchid-on/$fixture/touchid-on}
condition=${condition//\/sys\/bus\/platform\/drivers\/apple_sep/$fixture/wait_sep}
rm -f "$fixture/touchid-on"
rm -rf "$fixture/wait_sep"
sh -c "$condition" || fail 'the wait still runs on a kernel without the parameter'
for mode in 1 2; do
  echo "$mode" >"$fixture/keystore_only"
  if sh -c "$condition"; then fail "a keystore-only driver ($mode) never delays a USB reader"; fi
done
mkdir -p "$fixture/wait_sep/396400000.sep/diag"
echo disabled >"$fixture/wait_sep/396400000.sep/diag/xart"
touch "$fixture/touchid-on"
if sh -c "$condition"; then fail 'a read-only driver still skips the wait before a reboot enables Touch ID'; fi
echo enabled >"$fixture/wait_sep/396400000.sep/diag/xart"
sh -c "$condition" || fail 'a completed full attach from keystore-only still runs the Touch ID wait'
rm -f "$fixture/touchid-on"
rm -rf "$fixture/wait_sep"
echo 0 >"$fixture/keystore_only"
sh -c "$condition" || fail 'the wait still runs for a full Touch ID attach'
wait_command=$(sed -n "s|^ExecStart=/usr/bin/sh -c '\(.*\)'$|\1|p" "$wait_unit")
wait_command=${wait_command//\/dev\/sep-bio/$fixture/sep-bio}
wait_command=${wait_command//\/sys\/bus\/platform\/drivers\/apple_sep/$fixture/wait_sep}
waits() {
  : >"$fixture/sleeps"
  PATH="$fixture/bin:$PATH" sh -c "$wait_command"
  wc -l <"$fixture/sleeps"
}
mkdir -p "$fixture/wait_sep"
rm -f "$fixture/sep-bio"
[[ $(waits) == 0 ]] || fail 'without a Secure Enclave device, fprintd starts at once, so a USB reader is not held up'
mkdir -p "$fixture/wait_sep/396400000.sep"
touch "$fixture/sep-bio"
[[ $(waits) == 0 ]] || fail 'with the node already there, fprintd starts at once'
rm "$fixture/sep-bio"
[[ $(waits) == 150 ]] || fail 'with a device but no node, fprintd waits at most 15 s, then starts anyway'
mkdir -p "$fixture/wait_sep/396400000.sep/of_node"
[[ $(waits) == 150 ]] || fail 'a device tree that does not rule out a sensor keeps the wait'
touch "$fixture/wait_sep/396400000.sep/of_node/apple,no-biometric-sensor"
[[ $(waits) == 0 ]] || fail 'on a Mac without a Touch ID sensor, fprintd starts at once'
rm -rf "$fixture/wait_sep/396400000.sep/of_node"
pass 'fprintd waits for Touch ID only where the Secure Enclave driver has a device and the device tree does not rule out a sensor'

# J293 guarded activation checks: refuse before opening /dev/sep-bio unless
# live apple_sep runs with xart_guard=1 and xart_guard_pins=1, refuse unreadable
# board identity, and refuse fresh-boot legacy matching.
j293_tree=$fixture/j293-tree
j293_mod=$fixture/j293-mod
mkdir -p "$j293_tree" "$j293_mod/parameters"
printf 'apple,j293\0apple,t8103\0apple,arm-platform\0' >"$j293_tree/compatible"
attributes ready attached empty unverified
echo 1 >"$diag/xart_guard"
echo 1 >"$diag/xart_guard_pins"
echo 0 >"$j293_mod/parameters/xart_guard"
echo 1 >"$j293_mod/parameters/xart_guard_pins"
! OMARCHY_MAC_TOUCHID_TREE=$j293_tree OMARCHY_MAC_TOUCHID_MODULE=$j293_mod activate &&
  [[ $(<"$status") == "blocked" ]] ||
  fail 'J293 refuses activation when xart_guard != 1'
echo 1 >"$j293_mod/parameters/xart_guard"
echo 0 >"$j293_mod/parameters/xart_guard_pins"
! OMARCHY_MAC_TOUCHID_TREE=$j293_tree OMARCHY_MAC_TOUCHID_MODULE=$j293_mod activate &&
  [[ $(<"$status") == "blocked" ]] ||
  fail 'J293 refuses activation when xart_guard_pins != 1'
echo 1 >"$j293_mod/parameters/xart_guard_pins"
attributes ready attached empty legacy
! OMARCHY_MAC_TOUCHID_TREE=$j293_tree OMARCHY_MAC_TOUCHID_MODULE=$j293_mod activate &&
  [[ $(<"$status") == "not-ready" ]] ||
  fail 'legacy matching is refused as not-ready'
attributes ready attached empty unverified
OMARCHY_MAC_TOUCHID_TREE=$j293_tree OMARCHY_MAC_TOUCHID_MODULE=$j293_mod activate &&
  [[ $(<"$status") == "ready" ]] ||
  fail 'J293 activates cleanly with xart_guard=1 and xart_guard_pins=1'
# Unreadable board identity fails closed instead of skipping the J293 guard check.
! OMARCHY_MAC_TOUCHID_TREE=$fixture/missing-tree OMARCHY_MAC_TOUCHID_MODULE=$j293_mod activate &&
  [[ $(<"$status") == "blocked" ]] ||
  fail 'unreadable board identity refuses activation as blocked'
# A ready record from earlier this boot stands if an update re-runs activation
# and encounters matching=legacy.
echo ready >"$status"
attributes ready attached empty legacy
run_script && [[ $(<"$status") == "ready" ]] ||
  fail 'previous ready status stands when matching reports legacy'
pass 'J293 activation enforces live xart_guard=1 and xart_guard_pins=1, blocks unreadable boards, and rejects fresh-boot legacy matching'

# Verified inside the staged root, whose stub commands stand in for the
# runtime's platform check, so the result never depends on the host.
if command -v systemd-analyze >/dev/null; then
  stub_systemd_boot_targets "$work/root"
  mkdir -p "$work/root/usr/bin"
  for command in omarchy-hw-apple-silicon sh; do
    printf '#!/bin/sh\nexit 0\n' >"$work/root/usr/bin/$command"
    chmod +x "$work/root/usr/bin/$command"
  done
  for name in omarchy-mac-touchid-activate omarchy-mac-touchid-wait; do
    systemd-analyze --root="$work/root" verify --man=no "/usr/lib/systemd/system/$name.service" 2>"$work/verify" ||
      fail "systemd accepts $name" "$(cat "$work/verify")"
  done
  # Arch's fprintd.service lines that matter here: no DevicePolicy, four allowances.
  printf '#!/bin/sh\nexit 0\n' >"$work/root/usr/lib/fprintd"
  chmod +x "$work/root/usr/lib/fprintd"
  printf '[Unit]\nDescription=Fingerprint Authentication Daemon\n\n[Service]\nExecStart=/usr/lib/fprintd\nDeviceAllow=char-usb_device rw\nDeviceAllow=char-spi rw\nDeviceAllow=char-hidraw rw\nDeviceAllow=/dev/cros_fp rw\n' \
    >"$work/root/usr/lib/systemd/system/fprintd.service"
  systemd-analyze --root="$work/root" verify --man=no /usr/lib/systemd/system/fprintd.service 2>"$work/verify-fprintd" ||
    fail 'systemd accepts fprintd with the drop-in' "$(cat "$work/verify-fprintd")"
  pass 'systemd accepts the Touch ID units and fprintd with the drop-in'
fi
