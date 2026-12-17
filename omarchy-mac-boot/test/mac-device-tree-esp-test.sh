#!/bin/bash

set -euo pipefail

source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/base-test.sh"

# omarchy-mac-device-tree-esp: aura's aurora,efi-system-partition, else the
# asahi, name its alias keeps until 2027-02-28.
helper="$ROOT/bin/omarchy-mac-device-tree-esp"
test_tmp=$(mktemp -d)
trap 'rm -rf "$test_tmp"' EXIT
chosen=$test_tmp/chosen
mkdir -p "$chosen"
aurora=$chosen/aurora,efi-system-partition
asahi=$chosen/asahi,efi-system-partition
esp=5e1f0c2a-0d6b-4c3e-9a7f-1b2c3d4e5f60
other=11111111-2222-4333-8444-555555555555

[[ $(head -n 1 "$helper") == '#!/bin/sh' && -x $helper ]] || fail "the helper is an executable POSIX sh script, for the initramfs"
printf '%s\0' "$esp" >"$aurora"
[[ $("$helper" "$chosen") == "$esp" ]] || fail "aurora,efi-system-partition names the ESP"
printf '%s\0' "$other" >"$asahi"
[[ $("$helper" "$chosen") == "$esp" ]] || fail "aura's name wins over the asahi alias"
rm "$aurora"
[[ $("$helper" "$chosen") == "$other" ]] || fail "asahi,efi-system-partition alone names the ESP"
printf '%s\0' "${esp^^}" >"$asahi"
[[ $("$helper" "$chosen") == "$esp" ]] || fail "the PARTUUID is printed in lower case"
[[ $(OMARCHY_DEVICE_TREE_CHOSEN="$chosen" "$helper") == "$esp" ]] || fail "OMARCHY_DEVICE_TREE_CHOSEN names the chosen node"
printf 'not-a-uuid\0' >"$aurora"
if "$helper" "$chosen" >/dev/null; then fail "a malformed aurora name is not passed over for the alias"; fi
rm "$aurora" "$asahi"
if "$helper" "$chosen" >/dev/null; then fail "without either name nothing is named"; fi
pass "omarchy-mac-device-tree-esp reads aurora, else asahi, efi-system-partition"

# Every reader of the booted ESP goes through the helper, which the initramfs carries.
files=$ROOT/files
! grep -rn 'chosen/asahi,efi-system-partition\|chosen/aurora,efi-system-partition' "$ROOT/bin" "$ROOT/lib" \
  "$files/usr/lib/omarchy" --exclude=omarchy-vendorfw.service >/dev/null ||
  fail "no reader names a device tree node itself" "$(grep -rn 'chosen/a[a-z]*,efi-system-partition' "$ROOT/bin" "$ROOT/lib" "$files/usr/lib/omarchy")"
for file in "$files/usr/lib/initcpio/install/omarchy-mac-encrypt" "$files/etc/initcpio/install/omarchy-vendorfw"; do
  grep -Fxq '    add_file /usr/bin/omarchy-mac-device-tree-esp' "$file" || fail "${file##*/} puts the helper in the initramfs"
done
for file in omarchy-vendorfw.sh omarchy-vendorfw-initrd.sh; do
  grep -Fq 'esp=$(omarchy-mac-device-tree-esp 2>/dev/null)' "$files/usr/lib/omarchy/initcpio/$file" ||
    fail "$file reads the ESP through the helper"
done
unit=$files/usr/lib/omarchy/initcpio/omarchy-vendorfw.service
grep -Fxq 'ConditionPathExists=|/proc/device-tree/chosen/aurora,efi-system-partition' "$unit" &&
  grep -Fxq 'ConditionPathExists=|/proc/device-tree/chosen/asahi,efi-system-partition' "$unit" ||
  fail "the late vendorfw unit runs under either name"
! grep -q '^ConditionPathExists' "$files/usr/lib/omarchy/initcpio/omarchy-mac-identity.service" ||
  fail "the identity unit runs without a device tree name, to refuse an install it cannot check"
pass "the ESP readers use the helper, and the initramfs carries it"
