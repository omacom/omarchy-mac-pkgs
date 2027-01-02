#!/bin/bash
# Turning Touch ID on clears any staged firmware-upgrade check on the EFI
# partition (at /boot/efi or /boot), and stops if the partition is unmounted.
set -euo pipefail
source "$(dirname "$0")/base-test.sh"

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

"$ROOT/install" "$work/root"
enable_bin=$work/root/usr/lib/omarchy-mac/touchid-enable

fixture=$work/fixture
mkdir -p "$fixture/bin" "$fixture/dt/chosen" "$fixture/etc" "$fixture/esp/omarchy/upgrade-272" \
  "$fixture/fw/apple" "$fixture/run" "$fixture/modprobe.d" "$fixture/helpers" \
  "$fixture/fake-root/boot/efi/omarchy" "$fixture/fake-root/boot/omarchy/upgrade-272"
printf '#!/bin/sh\nexit 0\n' >"$fixture/bin/omarchy-hw-apple-silicon"
printf '#!/bin/sh\nif [ "$1" = sensor ]; then echo "%s/dt/soc/fingerprint@0"; else echo available; fi\n' "$fixture" >"$fixture/helpers/touchid-eligibility"
printf '#!/bin/sh\nexit 0\n' >"$fixture/helpers/sep-readonly"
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

# Minimal PATH without host omarchy-mac-esp so tests never read real mounts.
no_esp_bin=$fixture/no-esp-bin
mkdir -p "$no_esp_bin"
for cmd in bash sh cat chmod env flock grep mkdir mktemp mv rm sleep stat sync touch tr; do
  target=$(command -v "$cmd")
  ln -s "$target" "$no_esp_bin/$cmd"
done

reset_state() {
  rm -f "$fixture/etc/touchid-on" "$fixture/sep-bio" "$fixture/keybag" "$fixture/calls" \
    "$fixture/run/touchid" "$fixture/run/touchid-loaded" "$fixture/run/touchid-activated"
}

run_enable() {
  PATH="$fixture/bin:$no_esp_bin" \
    OMARCHY_MAC_TOUCHID_TREE="$fixture/dt" \
    OMARCHY_MAC_TOUCHID_FIRMWARE="$fixture/fw" \
    OMARCHY_MAC_TOUCHID_AGREED="$fixture/etc/touchid-on" \
    OMARCHY_MAC_TOUCHID_OPTIONS="$fixture/modprobe.d/omarchy-mac-touchid.conf" \
    OMARCHY_MAC_TOUCHID_MODULE="$fixture/no-module" \
    OMARCHY_MAC_TOUCHID_STATUS="$fixture/run/touchid" \
    OMARCHY_MAC_TOUCHID_HELPERS="$fixture/helpers" \
    OMARCHY_MAC_TOUCHID_NODE="$fixture/sep-bio" \
    OMARCHY_MAC_TOUCHID_KEYBAG="$fixture/keybag" \
    OMARCHY_MAC_TOUCHID_ESP="$fixture/esp" \
    "$enable_bin"
}

run_enable_auto_esp() {
  local extra_path=$1
  env -u OMARCHY_MAC_TOUCHID_ESP \
    PATH="$extra_path:$fixture/bin:$no_esp_bin" \
    OMARCHY_MAC_TOUCHID_TREE="$fixture/dt" \
    OMARCHY_MAC_TOUCHID_FIRMWARE="$fixture/fw" \
    OMARCHY_MAC_TOUCHID_AGREED="$fixture/etc/touchid-on" \
    OMARCHY_MAC_TOUCHID_OPTIONS="$fixture/modprobe.d/omarchy-mac-touchid.conf" \
    OMARCHY_MAC_TOUCHID_MODULE="$fixture/no-module" \
    OMARCHY_MAC_TOUCHID_STATUS="$fixture/run/touchid" \
    OMARCHY_MAC_TOUCHID_HELPERS="$fixture/helpers" \
    OMARCHY_MAC_TOUCHID_NODE="$fixture/sep-bio" \
    OMARCHY_MAC_TOUCHID_KEYBAG="$fixture/keybag" \
    OMARCHY_MAC_TOUCHID_ESP_ROOT="$fixture/fake-root" \
    "$enable_bin"
}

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

# 3. No staged file present works normally.
reset_state
out=$(run_enable 2>&1) || fail 'touchid-enable should work when no staged file exists' "$out"
pass 'touchid-enable succeeds cleanly when no staged file exists'

# 4. EFI partition mounted at /boot (found by omarchy-mac-esp): file at /boot is removed.
reset_state
esp_boot_bin=$fixture/esp-boot-bin
mkdir -p "$esp_boot_bin"
printf '#!/bin/sh\necho /boot\n' >"$esp_boot_bin/omarchy-mac-esp"
chmod +x "$esp_boot_bin/omarchy-mac-esp"
printf '{"schema":1,"touchIDOff":true}\n' >"$fixture/fake-root/boot/omarchy/upgrade-272-ready.json"
printf 'keep=1\n' >"$fixture/fake-root/boot/omarchy/install.conf"
printf 't6034-stage2\n' >"$fixture/fake-root/boot/omarchy/upgrade-272/boot.bin"
out=$(run_enable_auto_esp "$esp_boot_bin" 2>&1) || fail 'touchid-enable should remove file on /boot ESP' "$out"
[[ ! -e $fixture/fake-root/boot/omarchy/upgrade-272-ready.json ]] ||
  fail 'touchid-enable must remove upgrade-272-ready.json when omarchy-mac-esp reports /boot'
[[ -f $fixture/fake-root/boot/omarchy/install.conf && -f $fixture/fake-root/boot/omarchy/upgrade-272/boot.bin ]] ||
  fail 'sibling files and T6034 boot.bin on /boot must stay intact'
pass 'file at /boot is removed when omarchy-mac-esp reports /boot'

# 5. An automounted EFI partition shows up only after its path is used. Each
# stub reports it only then; before that, nothing or a FAT /boot is mounted.
esp_auto_bin=$fixture/esp-auto-bin
mkdir -p "$esp_auto_bin"
cat >"$esp_auto_bin/stat" <<STUB
#!/bin/bash
for arg in "\$@"; do
  case \$arg in
    "$fixture/fake-root/boot/efi/"*) : >"$fixture/used-efi" ;;
    "$fixture/fake-root/boot/"*) : >"$fixture/used-boot" ;;
  esac
done
exec "$no_esp_bin/stat" "\$@"
STUB
chmod +x "$esp_auto_bin/stat"
check_automount() {
  local mount=$1 used=$2 before=$3 file=$fixture/fake-root$1/omarchy/upgrade-272-ready.json
  reset_state
  rm -f "$fixture/used-efi" "$fixture/used-boot"
  printf '#!/bin/sh\nif [ -e "%s" ]; then echo %s; else %s; fi\n' "$fixture/$used" "$mount" "$before" >"$esp_auto_bin/omarchy-mac-esp"
  chmod +x "$esp_auto_bin/omarchy-mac-esp"
  printf '{"schema":1,"touchIDOff":true}\n' >"$file"
  out=$(run_enable_auto_esp "$esp_auto_bin" 2>&1) || fail "touchid-enable must not refuse an automounted $mount" "$out"
  [[ ! -e $file && -e $fixture/etc/touchid-on ]] || fail "touchid-enable must clear the staged file on an automounted $mount" "$out"
}
check_automount /boot/efi used-efi 'exit 1'
check_automount /boot used-boot 'exit 1'
check_automount /boot/efi used-efi 'echo /boot'
pass 'an EFI partition that mounts on first use is used before it is looked up, at /boot/efi and /boot'

# 6. EFI partition not mounted: omarchy-mac-esp exits 1 -> stop before agreement or modprobe.
reset_state
esp_unmounted_bin=$fixture/esp-unmounted-bin
mkdir -p "$esp_unmounted_bin"
printf '#!/bin/sh\nexit 1\n' >"$esp_unmounted_bin/omarchy-mac-esp"
chmod +x "$esp_unmounted_bin/omarchy-mac-esp"
if out=$(run_enable_auto_esp "$esp_unmounted_bin" 2>&1); then
  fail 'touchid-enable must refuse when omarchy-mac-esp says EFI partition is not mounted' "$out"
fi
grep -Fq 'not mounted' <<<"$out" && grep -Fq 'mount it' <<<"$out" ||
  fail 'unmounted EFI partition error should tell the owner to mount it and try again' "$out"
[[ ! -e $fixture/etc/touchid-on && ! -e $fixture/calls ]] ||
  fail 'unmounted EFI partition must not write touchid-on or call modprobe'
pass 'unmounted EFI partition stops touchid-enable before writing touchid-on or loading apple-sep'

# 7. omarchy-mac-esp not installed: checks both /boot/efi and /boot.
reset_state
esp_missing_bin=$fixture/esp-missing-bin
mkdir -p "$esp_missing_bin"
printf '{"schema":1,"touchIDOff":true}\n' >"$fixture/fake-root/boot/efi/omarchy/upgrade-272-ready.json"
printf '{"schema":1,"touchIDOff":true}\n' >"$fixture/fake-root/boot/omarchy/upgrade-272-ready.json"
out=$(run_enable_auto_esp "$esp_missing_bin" 2>&1) || fail 'touchid-enable should work when omarchy-mac-esp is not installed' "$out"
[[ ! -e $fixture/fake-root/boot/efi/omarchy/upgrade-272-ready.json && ! -e $fixture/fake-root/boot/omarchy/upgrade-272-ready.json ]] ||
  fail 'when omarchy-mac-esp is missing, touchid-enable must clear staged files in both /boot/efi and /boot'
pass 'missing omarchy-mac-esp falls back to checking both /boot/efi and /boot'
