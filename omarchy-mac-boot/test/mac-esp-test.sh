#!/bin/bash

set -euo pipefail

source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/base-test.sh"

# omarchy-mac-esp: the device tree's ESP where it is mounted whole, /boot/efi
# first; without the device tree's name, the FAT filesystem there.
test_tmp=$(mktemp -d)
trap 'rm -rf "$test_tmp"' EXIT
stub_bin=$test_tmp/bin
esp_node=$test_tmp/esp-partuuid
mounts=$test_tmp/mounts
mkdir -p "$stub_bin" "$test_tmp/boot/efi"
# Root ignores the environment override. Stage its device tree node too.
sed -e "s|/boot|$test_tmp/boot|g" -e "s|/proc/device-tree/chosen/asahi,efi-system-partition|$esp_node|" "$ROOT/bin/omarchy-mac-esp" >"$stub_bin/omarchy-mac-esp"

cat >"$stub_bin/findmnt" <<'SH'
#!/bin/bash
if [[ $* == "-no TARGET $TEST_ROOT/boot" ]]; then
  echo "$TEST_ROOT/boot"
  exit 0
fi
[[ "${*:1:5}" == "-n -r -o FSTYPE,FSROOT,PARTUUID --mountpoint" ]] || exit 1
# An ID selects the visible mount, the last row for this path in the fixture.
if [[ ${7:-} == "--id" ]]; then
  [[ $8 == "$(awk '/^mnt_id:/ { print $2 }' /proc/self/fdinfo/0 <"$6")" ]] || exit 1
fi
awk -v target="${6#"$TEST_ROOT"}" -v id="${8:-}" '
  $1 == target { row = $2 " " $3 " " $4; if (!id) print row }
  END { if (!row) exit 1; if (id) print row }
' "$TEST_MOUNTS"
SH
printf '#!/bin/bash\nexit 0\n' >"$stub_bin/omarchy-mac-limine-active"
chmod +x "$stub_bin"/*
export OMARCHY_ESP_PARTUUID_FILE="$esp_node" TEST_ROOT="$test_tmp" TEST_MOUNTS="$mounts" PATH="$stub_bin:$PATH"

find_esp() {
  omarchy-mac-esp "$@" 2>"$test_tmp/err" | sed "s|^$test_tmp||"
}

loader=$test_tmp/boot/EFI/BOOT/BOOTAA64.EFI
mkdir -p "${loader%/*}"
printf 'Limine\n' >"$test_tmp/limine"

deploy() {
  OMARCHY_ESP="" OMARCHY_LIMINE_EFI="$test_tmp/limine" "$ROOT/bin/omarchy-mac-limine-deploy" 2>"$test_tmp/err"
}

printf '5F2B0C3E-0002\0' >"$esp_node"
printf '/boot/efi vfat / 5f2b0c3e-0002\n/boot btrfs /@/boot x\n' >"$mounts"
[[ $(find_esp) == /boot/efi ]] || fail "the device tree's ESP at /boot/efi is found"
if (( EUID != 0 )); then
  chmod 000 "$test_tmp/boot/efi"
  [[ $(find_esp) == /boot/efi ]] || fail "an unprivileged lookup finds the root-only EFI mount"
  ! find_esp --limine >/dev/null || fail "a loader update requires access to the visible mount"
  chmod 700 "$test_tmp/boot/efi"
fi
printf '/boot vfat / 5f2b0c3e-0002\n' >"$mounts"
[[ $(find_esp) == /boot ]] || fail "the device tree's ESP at /boot is found (an older install)"
deploy && cmp -s "$loader" "$test_tmp/limine" || fail "Limine updates the identified ESP at /boot"
printf 'other loader\n' >"$loader"
printf '/boot/efi vfat / 11111111-0001\n/boot vfat / 5f2b0c3e-0002\n' >"$mounts"
[[ $(find_esp) == /boot ]] || fail "another FAT filesystem at /boot/efi is not the system ESP"
# Model an overmounted EFI directory with a path on another mount.
mv "$test_tmp/boot/EFI" "$test_tmp/saved"
ln -s /proc "$test_tmp/boot/EFI"
! find_esp --limine >/dev/null || fail "Limine refuses a loader directory outside the system ESP"
unlink "$test_tmp/boot/EFI"
mv "$test_tmp/saved" "$test_tmp/boot/EFI"
printf '/boot/efi vfat /EFI 5f2b0c3e-0002\n' >"$mounts"
! find_esp >/dev/null || fail "a bind of part of the ESP is not the ESP"
grep -Fq 'PARTUUID=5f2b0c3e-0002' "$test_tmp/err" || fail "the missing ESP is named"
printf '/boot/efi autofs / \n/boot/efi vfat / 5f2b0c3e-0002\n' >"$mounts"
[[ $(find_esp) == /boot/efi ]] || fail "an ESP mounted over its automount point is found"
[[ $(find_esp --limine) == /boot/efi ]] || fail "Limine finds the visible ESP over autofs"
printf '/boot vfat / 5f2b0c3e-0002\n/boot vfat / 11111111-0001\n' >"$mounts"
! deploy || fail "Limine refuses an ESP hidden under another filesystem"
[[ $(cat "$loader") == "other loader" ]] || fail "the covering filesystem is unchanged"
rm -f "$esp_node"
printf '/boot vfat / 11111111-0001\n' >"$mounts"
[[ $(find_esp) == /boot ]] || fail "without a device tree name the FAT filesystem at /boot is the ESP"
! deploy || fail "Limine does not guess that a FAT /boot is the system ESP"
[[ $(cat "$loader") == "other loader" ]] || fail "the unidentified loader is unchanged"
printf '/boot/efi vfat / 11111111-0001\n' >"$mounts"
[[ $(find_esp --limine) == /boot/efi ]] || fail "the dedicated EFI mount still works without a device tree name"
rmdir "$test_tmp/boot/efi"
ln -s . "$test_tmp/boot/efi"
! find_esp --limine >/dev/null || fail "a link to /boot does not count as a dedicated EFI mount"
printf '/boot ext4 / 11111111-0001\n' >"$mounts"
! find_esp >/dev/null || fail "an ext4 /boot is not an ESP"
pass "omarchy-mac-esp finds the system ESP at /boot/efi or /boot"
