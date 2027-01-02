#!/bin/bash
# Turning Touch ID on clears any staged firmware-upgrade check on the EFI
# partition, wherever it is mounted, and stops if it isn't mounted.
set -euo pipefail
source "$(dirname "$0")/base-test.sh"

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

"$ROOT/install" "$work/root"
enable_bin=$work/root/usr/lib/omarchy-mac/touchid-enable

fixture=$work/fixture
mkdir -p "$fixture/bin" "$fixture/dt/chosen" "$fixture/etc" "$fixture/esp/omarchy/upgrade-272" \
  "$fixture/fw/apple" "$fixture/run" "$fixture/modprobe.d" "$fixture/helpers"
printf '#!/bin/sh\nexit 0\n' >"$fixture/bin/omarchy-hw-apple-silicon"
printf '#!/bin/sh\nif [ "$1" = sensor ]; then echo "%s/dt/soc/fingerprint@0"; else echo available; fi\n' "$fixture" >"$fixture/helpers/touchid-eligibility"
printf '#!/bin/sh\ntouch "%s/sleep-checked"\nif [ -e "%s/stage-in-sleep" ]; then\n  printf '\''{"schema":1,"touchIDOff":true}\n'\'' >"%s/esp/omarchy/upgrade-272-ready.json"\nfi\n' "$fixture" "$fixture" "$fixture" >"$fixture/helpers/sep-readonly"
printf '#!/bin/sh\nexit 0\n' >"$fixture/helpers/touchid-options"
printf '#!/bin/sh\nexit 0\n' >"$fixture/helpers/touchid-pam"
cat >"$fixture/bin/modprobe" <<STUB
#!/bin/sh
echo modprobe "\$@" >>"$fixture/calls"
touch "$fixture/sep-bio" "$fixture/keybag"
STUB
cat >"$fixture/bin/systemctl" <<STUB
#!/bin/sh
[ "\$1" = start ] && printf 'ready\n' >"$fixture/run/touchid"
exit 0
STUB
chmod +x "$fixture/bin/"* "$fixture/helpers/"*

printf 'apple,j613\0apple,t8122\0' >"$fixture/dt/compatible"
printf '11111111-1111-4111-8111-111111111111\0' >"$fixture/dt/chosen/apfs-preboot-uuid"
printf 'cal' >"$fixture/fw/apple/mesa_calibration.bin"

# A minimal PATH whose findmnt lists only the fixture's mounts, so tests never
# read real ones. An "after" line shows up only once its path has been used.
base_bin=$fixture/base-bin
mkdir -p "$base_bin"
for cmd in bash sh cat chmod flock grep mkdir mktemp mv readlink rm sleep touch tr; do
  target=$(command -v "$cmd")
  ln -s "$target" "$base_bin/$cmd"
done

fake=$fixture/fake-root
mount_id=$(awk '$1 == "mnt_id:" { print $2 }' /proc/self/fdinfo/0 <"$fixture")
cat >"$base_bin/findmnt" <<STUB
#!/bin/bash
[[ "\$*" == "-n -r -t vfat -o TARGET,FSROOT,VFS-OPTIONS,ID,PARTUUID" ]] || exit 2
while read -r when target root uuid mode id; do
  [[ \$when == now || ( \$when == after && -e $fixture/used\${target//\//_} ) ]] && echo "\$target \$root \${mode:-rw} \${id:-$mount_id} \$uuid"
done <"$fixture/mounts"
if [[ -e $fixture/unmount-on-clear-findmnt && -e $fixture/sleep-checked ]]; then
  rm -f "$fixture/unmount-on-clear-findmnt"
  mv "$fake/boot/efi" "$fake/boot/efi.unmounted"
  mkdir -p "$fake/boot/efi"
  : >"$fixture/mounts"
fi
STUB
cat >"$base_bin/stat" <<STUB
#!/bin/bash
for arg in "\$@"; do
  case \$arg in
    "$fake"/*/omarchy) at=\${arg#"$fake"}; at=\${at%/omarchy}; : >"$fixture/used\${at//\//_}" ;;
  esac
done
exec $(command -v stat) "\$@"
STUB
cat >"$base_bin/sync" <<STUB
#!/bin/bash
if [[ \$1 == -f ]]; then
  echo "sync -f \$(readlink -f "\$2") agreed=\$([[ -e $fixture/etc/touchid-on ]] && echo yes || echo no)" >>"$fixture/syncs"
else
  echo "sync \$(readlink -f "\$1") agreed=\$([[ -e $fixture/etc/touchid-on ]] && echo yes || echo no)" >>"$fixture/syncs"
fi
if [[ -e $fixture/swap-in-sync ]]; then
  rm -f "$fixture/swap-in-sync"
  mv "$fixture/esp" "$fixture/esp.swapped"
  mkdir -p "$fixture/esp/omarchy"
fi
[[ \$1 != -f || ! -e "$fixture/sync-fails" ]] || exit 1
[[ \$1 == -f || ! -e "$fixture/sync-flush-fails" ]]
STUB
cat >"$fixture/bin/rm" <<STUB
#!/bin/bash
if [[ -e "$fixture/swap-at-rm" && \$* == *upgrade-272-ready.json* ]]; then
  mv "$fixture/esp/omarchy" "$fixture/esp/original"
  mkdir "$fixture/esp/omarchy"
  touch "$fixture/esp/omarchy/upgrade-272-ready.json"
fi
exec "$base_bin/rm" "\$@"
STUB
chmod +x "$fixture/bin/rm" "$base_bin/findmnt" "$base_bin/stat" "$base_bin/sync"

reset_state() {
  rm -f "$fixture"/used_* "$fixture/syncs" "$fixture/sleep-checked" \
    "$fixture/stage-in-sleep" "$fixture/unmount-on-clear-findmnt" "$fixture/swap-in-sync" \
    "$fixture/sync-fails" "$fixture/sync-flush-fails"
  rm -f "$fixture/etc/touchid-on" "$fixture/sep-bio" "$fixture/keybag" "$fixture/calls" \
    "$fixture/run/touchid" "$fixture/run/touchid-loaded" "$fixture/run/touchid-activated"
}

run_enable() (
  export OMARCHY_MAC_TOUCHID_ESP=$fixture/esp
  if (( $# )); then
    printf '%s\n' "$@" >"$fixture/mounts"
    unset OMARCHY_MAC_TOUCHID_ESP
  fi
  PATH="$fixture/bin:$base_bin" \
    OMARCHY_MAC_TOUCHID_TREE="$fixture/dt" \
    OMARCHY_MAC_TOUCHID_FIRMWARE="$fixture/fw" \
    OMARCHY_MAC_TOUCHID_AGREED="$fixture/etc/touchid-on" \
    OMARCHY_MAC_TOUCHID_OPTIONS="$fixture/modprobe.d/omarchy-mac-touchid.conf" \
    OMARCHY_MAC_TOUCHID_MODULE="$fixture/no-module" \
    OMARCHY_MAC_TOUCHID_STATUS="$fixture/run/touchid" \
    OMARCHY_MAC_TOUCHID_HELPERS="$fixture/helpers" \
    OMARCHY_MAC_TOUCHID_NODE="$fixture/sep-bio" \
    OMARCHY_MAC_TOUCHID_KEYBAG="$fixture/keybag" \
    OMARCHY_MAC_TOUCHID_ESP_ROOT="$fake" \
    "$enable_bin"
)

# 1. Existing file and temp leftovers are removed via OMARCHY_MAC_TOUCHID_ESP;
# sibling files and T6034 boot.bin stay.
printf '{"schema":1,"touchIDOff":true}\n' >"$fixture/esp/omarchy/upgrade-272-ready.json"
printf 'tmp\n' >"$fixture/esp/omarchy/.upgrade-272-ready.json.tmp.123"
printf 'keep=1\n' >"$fixture/esp/omarchy/install.conf"
printf 't6034-stage2\n' >"$fixture/esp/omarchy/upgrade-272/boot.bin"
out=$(run_enable 2>&1) || fail 'touchid-enable should succeed and remove staged file' "$out"
[[ ! -e $fixture/esp/omarchy/upgrade-272-ready.json && ! -e $fixture/esp/omarchy/.upgrade-272-ready.json.tmp.123 ]] ||
  fail 'turning Touch ID on must remove upgrade-272-ready.json and temp leftovers'
[[ -f $fixture/esp/omarchy/install.conf && -f $fixture/esp/omarchy/upgrade-272/boot.bin ]] ||
  fail 'turning Touch ID on must keep sibling files and T6034 boot.bin intact'
pass 'turning Touch ID on removes upgrade-272-ready.json while keeping sibling files and T6034 boot.bin'

# 2. If upgrade-272-ready.json cannot be removed, fail before modprobe.
reset_state
mkdir -p "$fixture/esp/omarchy/upgrade-272-ready.json/blocker"
if out=$(run_enable 2>&1); then
  fail 'touchid-enable must refuse if upgrade-272-ready.json cannot be removed' "$out"
fi
grep -Fq 'could not be removed' <<<"$out" || fail 'wrong error on unremovable file' "$out"
[[ ! -e $fixture/calls && ! -e $fixture/etc/touchid-on ]] ||
  fail 'must not write touchid-on or call modprobe when staged file remains'
rm -rf "$fixture/esp/omarchy/upgrade-272-ready.json"
pass 'unremovable staged file stops touchid-enable before recording touchid-on or loading apple-sep'

# 2b. Unremovable .tmp leftover alone must also fail before agreement or modprobe.
reset_state
mkdir -p "$fixture/esp/omarchy/upgrade-272-ready.json.tmp/blocker"
if out=$(run_enable 2>&1); then
  fail 'touchid-enable must refuse if a .tmp leftover cannot be removed' "$out"
fi
grep -Fq 'could not be removed' <<<"$out" || fail 'wrong error on unremovable .tmp leftover' "$out"
[[ ! -e $fixture/calls && ! -e $fixture/etc/touchid-on && ! -e $fixture/run/touchid-efi-pending ]] ||
  fail 'unremovable .tmp leftover must leave touchid-on, modprobe and pending marker absent' "$out"
rm -rf "$fixture/esp/omarchy/upgrade-272-ready.json.tmp"
pass 'unremovable .tmp leftover alone stops touchid-enable before agreement or modprobe'

# Unlink can succeed even if the EFI partition cannot save the change.
reset_state
touch "$fixture/esp/omarchy/upgrade-272-ready.json" "$fixture/sync-fails"
if out=$(run_enable 2>&1); then
  fail 'touchid-enable must stop when syncing the removal fails' "$out"
fi
[[ ! -e $fixture/etc/touchid-on && ! -e $fixture/calls && $out == *"could not be synced"* && $out == *"restart"* ]] ||
  fail 'a failed sync must stop setup before agreement or modprobe' "$out"
[[ ! -e $fixture/esp/omarchy/upgrade-272-ready.json ]] || fail 'the retry must start after unlink'
for state in failing recovered; do
  rm -f "$fixture/sleep-checked"
  if [[ $state == "recovered" ]]; then
    rm "$fixture/sync-fails"
  fi
  if out=$(run_enable 2>&1); then
    fail "a retry with sync $state must wait for a restart" "$out"
  fi
  [[ ! -e $fixture/etc/touchid-on && ! -e $fixture/calls && ! -e $fixture/sleep-checked && $out == *"restart"* ]] ||
    fail "a retry with sync $state must leave Touch ID off, skip sleep checks and explain how to recover" "$out"
done
rm "$fixture/run/touchid-efi-pending"
pass 'a failed sync blocks retries until the Mac restarts'

# If only the second (device-flush) sync fails, pending must stay and block retries too.
reset_state
touch "$fixture/esp/omarchy/upgrade-272-ready.json" "$fixture/sync-flush-fails"
if out=$(run_enable 2>&1); then
  fail 'touchid-enable must stop when the device-flush sync fails' "$out"
fi
[[ ! -e $fixture/etc/touchid-on && ! -e $fixture/calls && -e $fixture/run/touchid-efi-pending &&
  $out == *"could not be synced"* && $out == *"restart"* ]] ||
  fail 'a failed device-flush sync must keep pending and stop setup before agreement or modprobe' "$out"
grep -Fxq "sync -f $fixture/esp agreed=no" "$fixture/syncs" &&
  grep -Fxq "sync $fixture/esp agreed=no" "$fixture/syncs" ||
  fail 'both sync -f and plain sync must run before agreement' "$(cat "$fixture/syncs" 2>/dev/null)"
[[ ! -e $fixture/esp/omarchy/upgrade-272-ready.json ]] || fail 'the retry must start after unlink'
for state in failing recovered; do
  rm -f "$fixture/sleep-checked"
  if [[ $state == "recovered" ]]; then
    rm "$fixture/sync-flush-fails"
  fi
  if out=$(run_enable 2>&1); then
    fail "a retry after device-flush failure ($state) must wait for a restart" "$out"
  fi
  [[ ! -e $fixture/etc/touchid-on && ! -e $fixture/calls && ! -e $fixture/sleep-checked && $out == *"restart"* ]] ||
    fail "a retry after device-flush failure ($state) must leave Touch ID off and skip sleep checks" "$out"
done
rm "$fixture/run/touchid-efi-pending"
pass 'a failed device-flush sync blocks retries until the Mac restarts'

# A broken symlink at the pending marker must also block setup and not be followed.
reset_state
ln -s "$fixture/missing-pending-target" "$fixture/run/touchid-efi-pending"
if out=$(run_enable 2>&1); then
  fail 'a broken symlink at touchid-efi-pending must refuse setup' "$out"
fi
[[ ! -e $fixture/etc/touchid-on && ! -e $fixture/calls && ! -e $fixture/sleep-checked &&
  ! -e $fixture/missing-pending-target && $out == *"restart"* ]] ||
  fail 'a broken symlink marker must refuse before any changes without creating its target' "$out"
rm -f "$fixture/run/touchid-efi-pending"
pass 'a broken symlink at the pending marker refuses setup'

# Clearing happens right before agreement, after sep-readonly --touchid-sleep.
reset_state
touch "$fixture/stage-in-sleep"
out=$(run_enable 2>&1) || fail 'touchid-enable should clear a file staged during sep-readonly' "$out"
[[ ! -e $fixture/esp/omarchy/upgrade-272-ready.json && -f $fixture/etc/touchid-on && -e $fixture/sleep-checked ]] ||
  fail 'a file staged during sep-readonly must be cleared before agreement is recorded' "$out"
pass 'EFI clear runs after sep-readonly right before recording agreement'

# 3. No staged file present works normally, even if preparation left temporary files.
reset_state
touch "$fixture/esp/omarchy/upgrade-272-ready.json.tmp" "$fixture/esp/omarchy/.upgrade-272-ready.json.tmp.456"
out=$(run_enable 2>&1) || fail 'touchid-enable should work when no staged file exists' "$out"
[[ -f $fixture/etc/touchid-on && -s $fixture/calls ]] || fail 'setup skipped consent or modprobe without a staged file'
[[ ! -e $fixture/esp/omarchy/upgrade-272-ready.json.tmp && ! -e $fixture/esp/omarchy/.upgrade-272-ready.json.tmp.456 ]] ||
  fail 'temporary files must be cleared even without the ready file'
grep -Fxq "sync -f $fixture/esp agreed=no" "$fixture/syncs" &&
  grep -Fxq "sync $fixture/esp agreed=no" "$fixture/syncs" || fail 'flush even without a visible file'
pass 'touchid-enable succeeds cleanly when no staged file exists'

reset_state
touch "$fixture/swap-at-rm" "$fixture/esp/omarchy/upgrade-272-ready.json"
if out=$(run_enable 2>&1); then
  fail 'a directory swap during removal must stop setup' "$out"
fi
[[ ! -e $fixture/etc/touchid-on && ! -e $fixture/calls && -e $fixture/run/touchid-efi-pending ]] ||
  fail 'a directory swap must block consent and retries' "$out"
rm "$fixture/run/touchid-efi-pending"
[[ ! -e $fixture/esp/original/upgrade-272-ready.json && -e $fixture/esp/omarchy/upgrade-272-ready.json ]] ||
  fail 'the removal must not follow a replacement directory'
rm -rf "$fixture/esp/omarchy" "$fixture/swap-at-rm"
mv "$fixture/esp/original" "$fixture/esp/omarchy"
pass 'a replacement directory cannot redirect removal'

# The Mac's own EFI partition is cleared wherever it is mounted.
esp_uuid=aaaaaaaa-1111-4111-8111-aaaaaaaaaaaa
other_uuid=bbbbbbbb-2222-4222-8222-bbbbbbbbbbbb
esp_node=$fixture/dt/chosen/asahi,efi-system-partition
stage() {
  mkdir -p "$fake$1/omarchy/upgrade-272"
  printf '{"schema":1,"touchIDOff":true}\n' >"$fake$1/omarchy/upgrade-272-ready.json"
  printf 'keep=1\n' >"$fake$1/omarchy/install.conf"
  printf 't6034-stage2\n' >"$fake$1/omarchy/upgrade-272/boot.bin"
}
staged() { [[ -e $fake$1/omarchy/upgrade-272-ready.json ]]; }
expect_cleared() {
  local at=$1
  shift
  reset_state
  stage "$at"
  out=$(run_enable "$@" 2>&1) || fail "touchid-enable must work with the EFI partition at $at" "$out"
  ! staged "$at" || fail "touchid-enable must clear the staged file at $at" "$out"
  [[ -f $fake$at/omarchy/install.conf && -f $fake$at/omarchy/upgrade-272/boot.bin ]] ||
    fail "the other files at $at must stay"
  [[ -e $fixture/etc/touchid-on ]] || fail "Touch ID must be on with the EFI partition at $at" "$out"
  grep -Fxq "sync -f $fake$at agreed=no" "$fixture/syncs" &&
    grep -Fxq "sync $fake$at agreed=no" "$fixture/syncs" ||
    fail "the removal at $at must be flushed before the choice is saved" "$(cat "$fixture/syncs" 2>/dev/null)"
}

# 4. Found by the device tree's name, in any case, at any mount point.
printf '%s\0' "$esp_uuid" >"$esp_node"
for at in /boot/efi /boot /efi /mnt/esp; do
  expect_cleared "$at" "now $at / ${esp_uuid^^}"
done
expect_cleared '/mnt/my esp' "now /mnt/my\\x20esp / $esp_uuid"
pass 'the staged file is cleared and flushed wherever the EFI partition is mounted'

expect_cleared /boot "now /mnt/check / $esp_uuid ro" "now /boot / $esp_uuid rw,relatime"
expect_cleared /boot "now /boot / $esp_uuid rw" "now /mnt/check / $esp_uuid ro"
pass 'a read-only bind mount does not hide the writable EFI mount'

# 5. Another FAT partition is neither cleared nor taken for the Mac's own.
stage /boot/efi
expect_cleared /boot "now /boot/efi / $other_uuid" "now /boot / $esp_uuid"
staged /boot/efi || fail "another partition's file must stay"
pass "only the Mac's own EFI partition is cleared"

# 6. An automounted partition is used before the mounts are read.
for at in /boot/efi /boot /efi; do
  expect_cleared "$at" "after $at / $esp_uuid"
done
pass 'an EFI partition that mounts on first use is not refused'

# 7. Not mounted: stop before saving the choice or loading the driver.
for mounts in '' "now /boot/efi / $other_uuid" "now /boot/efi /sub $esp_uuid"; do
  reset_state
  if out=$(run_enable "$mounts" 2>&1); then
    fail "touchid-enable must refuse when the EFI partition isn't mounted ($mounts)" "$out"
  fi
  grep -Fq 'not mounted; mount it' <<<"$out" || fail 'the error must say to mount the EFI partition' "$out"
  [[ ! -e $fixture/sleep-checked ]] || fail 'check the mount before changing sleep mode'
  [[ ! -e $fixture/etc/touchid-on && ! -e $fixture/calls ]] ||
    fail 'an unmounted EFI partition must not save the choice or load the driver'
done
pass 'an unmounted EFI partition stops touchid-enable before it saves or loads anything'

reset_state
stage /boot/efi
if out=$(run_enable "now /boot/efi / $esp_uuid rw $((mount_id + 1))" 2>&1); then
  fail 'a hidden EFI mount must not count as accessible' "$out"
fi
staged /boot/efi && [[ ! -e $fixture/etc/touchid-on && ! -e $fixture/calls && ! -e $fixture/sleep-checked ]] ||
  fail 'a different mount at the EFI path must be left alone before setup' "$out"
pass 'another mount covering the EFI partition stops setup'

# Unmount between findmnt and rm/sync, or swap during sync, must refuse.
reset_state
printf '%s\0' "$esp_uuid" >"$esp_node"
stage /boot/efi
touch "$fixture/unmount-on-clear-findmnt"
if out=$(run_enable "now /boot/efi / $esp_uuid" 2>&1); then
  fail 'an unmount between findmnt and clear must refuse setup' "$out"
fi
[[ ! -e $fixture/etc/touchid-on && ! -e $fixture/calls &&
  -f $fake/boot/efi.unmounted/omarchy/upgrade-272-ready.json ]] ||
  fail 'an unmount before clear must leave Touch ID off and not succeed against the empty mountpoint' "$out"
rm -rf "$fake/boot/efi"
mv "$fake/boot/efi.unmounted" "$fake/boot/efi"

reset_state
touch "$fixture/esp/omarchy/upgrade-272-ready.json" "$fixture/swap-in-sync"
if out=$(run_enable 2>&1); then
  fail 'swapping the EFI directory during sync must refuse setup' "$out"
fi
[[ ! -e $fixture/etc/touchid-on && ! -e $fixture/calls && -e $fixture/run/touchid-efi-pending &&
  $out == *"restart"* ]] ||
  fail 'a mount swap during sync must leave Touch ID off and keep the pending marker' "$out"
rm -f "$fixture/run/touchid-efi-pending"
rm -rf "$fixture/esp"
mv "$fixture/esp.swapped" "$fixture/esp"
pass 'unmounting or swapping the EFI mount before or during sync stops setup'

reset_state
: >"$esp_node"
stage /boot
if out=$(run_enable "now /boot / $other_uuid" 2>&1); then
  fail 'an empty EFI partition ID must not select a fallback mount' "$out"
fi
staged /boot && [[ ! -e $fixture/sleep-checked && $out == *"ID could not be read"* ]] ||
  fail 'an empty ID must leave the other partition and sleep mode alone' "$out"
pass 'an empty EFI partition ID stops setup'

reset_state
rm -f "$esp_node"
ln -s "$fixture/missing-dt-target" "$esp_node"
stage /boot
if out=$(run_enable "now /boot / $other_uuid" 2>&1); then
  fail 'a broken symlink at the EFI partition ID node must not select a fallback mount' "$out"
fi
staged /boot && [[ ! -e $fixture/sleep-checked && ! -e $fixture/etc/touchid-on &&
  $out == *"ID could not be read"* ]] ||
  fail 'a broken-symlink ID must leave the other partition and sleep mode alone' "$out"
pass 'a broken symlink at the EFI partition ID stops setup'

# 8. Without the device tree's name, every usual mount point is cleared.
rm -f "$esp_node"
stage /boot
stage /efi
expect_cleared /boot/efi "now /boot/efi / $other_uuid" "now /boot / $esp_uuid" "now /efi / $other_uuid"
! staged /boot && ! staged /efi || fail 'without a name, /boot and /efi must be cleared too'
pass 'without a named EFI partition, the usual mount points are all cleared'
