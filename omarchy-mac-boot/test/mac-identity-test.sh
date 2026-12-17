#!/bin/bash
# shellcheck disable=SC1090 # it sources the command under test

set -euo pipefail

source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/base-test.sh"

identity="$ROOT/bin/omarchy-mac-identity"
test_tmp=$(mktemp -d)
trap 'rm -rf "$test_tmp"' EXIT

shared_root=4f4d5801-524f-4f54-8000-000000000001
shared_boot=4f4d5801-424f-4f54-8000-000000000001
esp_part=11111111-2222-4333-8444-555555555555
boot_part=22222222-3333-4444-8555-666666666666
root_part=33333333-4444-4555-8666-777777777777
own_boot=aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee
own_root=bbbbbbbb-cccc-4ddd-8eee-ffffffffffff
own_esp=1A2B-3C4D
other_root=cccccccc-dddd-4eee-8fff-000000000000

# No test reads the host: every probe has a fixture.
export OMARCHY_IDENTITY_CMDLINE=/dev/null
stub_bin="$test_tmp/bin"
mkdir -p "$stub_bin"
for name in findmnt blkid mount umount; do
  printf '#!/bin/bash\necho "%s $*" >>"%s/calls"\nexit 1\n' "$name" "$test_tmp" >"$stub_bin/$name"
done
chmod +x "$stub_bin"/*
export PATH="$stub_bin:$PATH"

write_record() {
  printf 'format=1\nesp_partuuid=%s\nesp_uuid=%s\nboot_partuuid=%s\nboot_uuid=%s\nroot_partuuid=%s\nroot_uuid=%s\n' \
    "$esp_part" "$own_esp" "$boot_part" "$own_boot" "$root_part" "${2:-$own_root}" >"$1"
}

shared_fstab() {
  cat >"$1" <<CONF
# Static information about the filesystems.
UUID=$shared_root / btrfs rw,noatime,compress=zstd:1,subvol=/@ 0 0
UUID=$shared_root /home btrfs rw,noatime,subvol=/@home 0 0
UUID=$shared_boot /boot ext4 rw,noatime 0 2
UUID=4F4D-5801 /boot/efi vfat rw,fmask=0077,dmask=0077 0 2
tmpfs /tmp tmpfs defaults 0 0
CONF
}

# ── records ──────────────────────────────────────────────────────────────
record="$test_tmp/identity.conf"
write_record "$record"
"$identity" boot-uuid "$test_tmp/none" >"$test_tmp/out" && [[ $(<"$test_tmp/out") == "$shared_boot" ]] ||
  fail "an ESP without a record names the shared Boot UUID"
mkdir -p "$test_tmp/esp/omarchy"
cp "$record" "$test_tmp/esp/omarchy/identity.conf"
"$identity" boot-uuid "$test_tmp/esp" >"$test_tmp/out" && [[ $(<"$test_tmp/out") == "$own_boot" ]] ||
  fail "an ESP with a record names its Boot UUID"
pass "the Boot UUID comes from the ESP's record"

bad() {
  cp "$record" "$test_tmp/bad"
  printf '%s\n' "$1" >>"$test_tmp/bad"
  sed -i.bak "$2" "$test_tmp/bad"
  if (source "$identity"; identity_read "$test_tmp/bad") 2>/dev/null; then fail "a record with $3 is refused"; fi
}
bad 'root_uuid=x' '/^$/d' "a repeated key"
bad '' "s/^root_uuid=.*/root_uuid=$shared_root/" "the shared root UUID"
bad '' "s/^esp_uuid=.*/esp_uuid=4F4D-5801/" "the shared ESP serial"
bad '' 's/^format=1/format=2/' "an unknown format"
bad 'colour=blue' '/^$/d' "an unknown key"
bad '' '/^boot_uuid=/d' "a missing key"
ln -s "$record" "$test_tmp/link"
if (source "$identity"; identity_read "$test_tmp/link") 2>/dev/null; then fail "a linked record is refused"; fi
pass "only a well-formed record of this install's own identities is read"

# ── fstab ────────────────────────────────────────────────────────────────
fstab="$test_tmp/fstab"
shared_fstab "$fstab"
(source "$identity"; identity_read "$record" && identity_rewrite_fstab "$fstab") >"$test_tmp/out" ||
  fail "the fstab rewrite succeeds"
[[ $(<"$test_tmp/out") == rewritten ]] || fail "the rewrite reports it rewrote fstab"
cat >"$test_tmp/want" <<CONF
# Static information about the filesystems.
UUID=$own_root / btrfs rw,noatime,compress=zstd:1,subvol=/@ 0 0
UUID=$own_root /home btrfs rw,noatime,subvol=/@home 0 0
UUID=$own_boot /boot ext4 rw,noatime 0 2
UUID=$own_esp /boot/efi vfat rw,fmask=0077,dmask=0077 0 2
tmpfs /tmp tmpfs defaults 0 0
CONF
cmp -s "$fstab" "$test_tmp/want" || fail "fstab names this install's file systems" "$(diff "$test_tmp/want" "$fstab")"
(source "$identity"; identity_read "$record" && identity_rewrite_fstab "$fstab") >"$test_tmp/out"
[[ $(<"$test_tmp/out") == unchanged ]] && cmp -s "$fstab" "$test_tmp/want" || fail "a second rewrite changes nothing"
pass "fstab's /, subvolume, /boot and /boot/efi rows name this install's file systems"

# A snapshot boot's neutralised / row: the subvolume rows still move.
printf '#UUID=%s / btrfs subvol=/@ 0 0\nUUID=%s /home btrfs subvol=/@home 0 0\n' "$shared_root" "$shared_root" >"$fstab"
(source "$identity"; identity_read "$record" && identity_rewrite_fstab "$fstab") >/dev/null
[[ $(<"$fstab") == "#UUID=$shared_root / btrfs subvol=/@ 0 0"$'\n'"UUID=$own_root /home btrfs subvol=/@home 0 0" ]] ||
  fail "a snapshot boot's fstab keeps its comment and moves the shared subvolume rows" "$(cat "$fstab")"
pass "a snapshot boot's fstab is bound too"

# The snapshot overlay's own neutralised form, too.
printf '# omarchy-mac-snapshot-overlay: UUID=%s / btrfs subvol=/@ 0 0\nUUID=%s /home btrfs subvol=/@home 0 0\n' "$shared_root" "$shared_root" >"$fstab"
(source "$identity"; identity_read "$record" && identity_rewrite_fstab "$fstab") >/dev/null
grep -Fxq "UUID=$own_root /home btrfs subvol=/@home 0 0" "$fstab" ||
  fail "the overlay's neutralised / row still names the root's subvolume rows" "$(cat "$fstab")"
pass "the snapshot overlay's neutralised / row is read"

# A row the owner added for another install's root (the shared UUID, once this
# install's fstab is bound) is not this install's and stays.
cp "$test_tmp/want" "$fstab"
printf 'UUID=%s /mnt/old btrfs ro,subvol=/@ 0 0\nUUID=%s /mnt/old-boot ext4 ro 0 0\n' "$shared_root" "$shared_boot" >>"$fstab"
cp "$fstab" "$test_tmp/user-fstab"
(source "$identity"; identity_read "$record" && identity_rewrite_fstab "$fstab") >"$test_tmp/out"
[[ $(<"$test_tmp/out") == unchanged ]] && cmp -s "$fstab" "$test_tmp/user-fstab" ||
  fail "a user row mounting the older install's root is never retargeted" "$(diff "$test_tmp/user-fstab" "$fstab")"
pass "only this install's own rows are rewritten, never a row the owner added for another file system"

# Compare first: a bound fstab on a read-only root is never written.
ro_dir="$test_tmp/ro"
mkdir -p "$ro_dir"
cp "$test_tmp/want" "$ro_dir/fstab"
chmod a-w "$ro_dir"
(source "$identity"; identity_read "$record" && identity_rewrite_fstab "$ro_dir/fstab") >"$test_tmp/out" 2>"$test_tmp/err" ||
  fail "an fstab that already names this install needs no write" "$(cat "$test_tmp/err")"
[[ $(<"$test_tmp/out") == unchanged && -z $(find "$ro_dir" -name 'fstab.*') ]] || fail "nothing is staged beside a bound fstab"
chmod u+w "$ro_dir"

# ── initramfs ────────────────────────────────────────────────────────────
sysroot="$test_tmp/sysroot"
chosen="$test_tmp/chosen"
dt="$chosen/aurora,efi-system-partition"
mkdir -p "$chosen"
initrd() {
  OMARCHY_IDENTITY_SYSROOT="$sysroot" OMARCHY_IDENTITY_ESP="$test_tmp/esp" \
    OMARCHY_DEVICE_TREE_CHOSEN="$chosen" OMARCHY_IDENTITY_ROOT_UUID="$1" "$identity" initrd 2>"$test_tmp/err"
}
reset_sysroot() {
  rm -rf "$sysroot"
  mkdir -p "$sysroot/etc"
  shared_fstab "$sysroot/etc/fstab"
  cp "$sysroot/etc/fstab" "$test_tmp/fstab.before"
}

reset_sysroot
printf '%s\0' "$esp_part" >"$dt"
initrd "$own_root" || fail "the initramfs binds this install" "$(cat "$test_tmp/err")"
grep -q "^UUID=$own_boot /boot " "$sysroot/etc/fstab" && grep -q "^UUID=$own_root / " "$sysroot/etc/fstab" ||
  fail "the root's fstab names this install's file systems" "$(cat "$sysroot/etc/fstab")"
cmp -s "$record" "$sysroot/var/lib/omarchy/identity.conf" || fail "the record is kept on the root"
initrd "$own_root" || fail "a second boot binds again"
pass "the initramfs points fstab at the booted install's file systems"

reset_sysroot
if initrd "$other_root"; then fail "another install's root is refused"; fi
cmp -s "$sysroot/etc/fstab" "$test_tmp/fstab.before" || fail "a refused boot leaves fstab alone"
[[ ! -e $sysroot/var/lib/omarchy/identity.conf ]] || fail "a refused boot records nothing"
grep -q "refusing to boot another install's root" "$test_tmp/err" || fail "the refusal says why" "$(cat "$test_tmp/err")"
pass "the initramfs refuses an ESP that belongs to another root"

reset_sysroot
printf '%s\0' 99999999-2222-4333-8444-555555555555 >"$dt"
if initrd "$own_root"; then fail "a record of another ESP is refused"; fi
cmp -s "$sysroot/etc/fstab" "$test_tmp/fstab.before" || fail "a record of another ESP leaves fstab alone"
printf '%s\0' "$esp_part" >"$dt"
pass "the initramfs refuses a record that names another ESP"

reset_sysroot
mv "$test_tmp/esp/omarchy/identity.conf" "$test_tmp/held"
initrd "$other_root" || fail "an install with the shared identities boots as before"
cmp -s "$sysroot/etc/fstab" "$test_tmp/fstab.before" || fail "an install with the shared identities keeps its fstab"
mv "$test_tmp/held" "$test_tmp/esp/omarchy/identity.conf"
pass "an install with the shared identities boots as before"

# The older loaders' name still binds; with neither name, only the shared
# identities boot (nothing could check an install's own).
reset_sysroot
rm "$dt"
printf '%s\0' "$esp_part" >"$chosen/asahi,efi-system-partition"
initrd "$own_root" || fail "asahi,efi-system-partition still names the booted ESP" "$(cat "$test_tmp/err")"
grep -q "^UUID=$own_root / " "$sysroot/etc/fstab" || fail "the asahi name binds fstab" "$(cat "$sysroot/etc/fstab")"
rm "$chosen/asahi,efi-system-partition"
reset_sysroot
initrd "$shared_root" || fail "no device tree node leaves an install with the shared identities alone" "$(cat "$test_tmp/err")"
cmp -s "$sysroot/etc/fstab" "$test_tmp/fstab.before" || fail "no device tree node keeps the shared fstab"
if initrd "$own_root"; then fail "no device tree node stops an install whose root is its own"; fi
grep -q "names no ESP, and this install has its own identities" "$test_tmp/err" || fail "the refusal says why" "$(cat "$test_tmp/err")"
mkdir -p "$sysroot/var/lib/omarchy"
cp "$record" "$sysroot/var/lib/omarchy/identity.conf"
if initrd "$shared_root"; then fail "no device tree node stops an install that keeps its record"; fi
cmp -s "$sysroot/etc/fstab" "$test_tmp/fstab.before" || fail "a refusal leaves fstab alone"
printf '%s\0' "$esp_part" >"$dt"
pass "either device tree name binds, and without one only the shared identities boot"

# A root that keeps its own record, booted from an ESP without one: only the
# ESP that record names (it lost its copy) boots on.
reset_sysroot
mkdir -p "$sysroot/var/lib/omarchy"
cp "$record" "$sysroot/var/lib/omarchy/identity.conf"
mv "$test_tmp/esp/omarchy/identity.conf" "$test_tmp/held"
printf '%s\0' "$esp_part" >"$dt"
initrd "$own_root" || fail "this install's own ESP without its record boots" "$(cat "$test_tmp/err")"
cmp -s "$sysroot/etc/fstab" "$test_tmp/fstab.before" || fail "an ESP without a record leaves fstab alone"
printf '%s\0' 99999999-2222-4333-8444-555555555555 >"$dt"
if initrd "$own_root"; then fail "a root with its own record refuses another ESP without a record"; fi
grep -q "refusing to boot from another install's ESP" "$test_tmp/err" || fail "the refusal says why" "$(cat "$test_tmp/err")"
printf 'format=1\n' >"$sysroot/var/lib/omarchy/identity.conf"
if initrd "$own_root"; then fail "an unusable root record is refused"; fi
printf '%s\0' "$esp_part" >"$dt"
mv "$test_tmp/held" "$test_tmp/esp/omarchy/identity.conf"
pass "a root with its own record boots only from the ESP that record names"

# The ESP cannot be mounted: an older install boots on, one with its own
# identities (its root is not the shared one, or it keeps a record) stops.
mkdir -p "$test_tmp/fast"
printf '#!/bin/bash\nexit 0\n' >"$test_tmp/fast/sleep"
chmod +x "$test_tmp/fast/sleep"
esp_mount() {
  PATH="$test_tmp/fast:$PATH" OMARCHY_IDENTITY_SYSROOT="$sysroot" OMARCHY_DEVICE_TREE_CHOSEN="$chosen" \
    OMARCHY_IDENTITY_ROOT_UUID="$1" "$identity" initrd 2>"$test_tmp/err"
}
printf '%s\0' "$esp_part" >"$dt"
reset_sysroot
esp_mount "$shared_root" || fail "an older install boots on when its ESP cannot be mounted" "$(cat "$test_tmp/err")"
grep -q "shared identities, fstab stays" "$test_tmp/err" || fail "the warning says why" "$(cat "$test_tmp/err")"
cmp -s "$sysroot/etc/fstab" "$test_tmp/fstab.before" || fail "an older install keeps its fstab"
if esp_mount "$own_root"; then fail "an install with its own root stops when its ESP cannot be mounted"; fi
grep -q "has its own identities" "$test_tmp/err" || fail "the refusal says why" "$(cat "$test_tmp/err")"
mkdir -p "$sysroot/var/lib/omarchy"
cp "$record" "$sysroot/var/lib/omarchy/identity.conf"
if esp_mount "$shared_root"; then fail "an install that keeps its record stops when its ESP cannot be mounted"; fi
rm -f "$test_tmp/calls"
pass "an ESP that cannot be mounted stops only an install that has its own identities"

# The record's root UUID, for the kernel command line.
"$identity" root-uuid "$test_tmp/esp" >"$test_tmp/out" && [[ $(<"$test_tmp/out") == "$own_root" ]] ||
  fail "root-uuid names the record's root"
"$identity" root-uuid "$test_tmp/shared-none" >"$test_tmp/out" && [[ ! -s $test_tmp/out ]] ||
  fail "root-uuid names nothing for an ESP without a record"
mkdir -p "$test_tmp/bad-esp/omarchy"
printf 'format=1\n' >"$test_tmp/bad-esp/omarchy/identity.conf"
if "$identity" root-uuid "$test_tmp/bad-esp" >/dev/null 2>&1; then fail "root-uuid fails on an unusable record"; fi
pass "root-uuid names the root the ESP's record names"

# ── installed checks ─────────────────────────────────────────────────────
check() {
  OMARCHY_IDENTITY_ROOT_RECORD="$test_tmp/root-record" OMARCHY_IDENTITY_ROOT_UUID="$1" \
    OMARCHY_IDENTITY_BOOT_UUID="$2" "$identity" check "$3" "$test_tmp/boot" 2>"$test_tmp/err"
}
check "$own_root" "$own_boot" "$test_tmp/esp" || fail "this install's ESP and Boot pass" "$(cat "$test_tmp/err")"
check "$own_root" "" "$test_tmp/esp" || fail "an unmounted Boot is not held against the ESP"
if check "$other_root" "$shared_boot" "$test_tmp/esp"; then fail "another install's ESP is refused"; fi
if check "$own_root" "$shared_boot" "$test_tmp/esp"; then fail "another install's Boot is refused"; fi
mkdir -p "$test_tmp/shared-esp"
check "$shared_root" "$shared_boot" "$test_tmp/shared-esp" || fail "an install with the shared identities passes"
cp "$record" "$test_tmp/root-record"
if check "$own_root" "$own_boot" "$test_tmp/shared-esp"; then
  fail "an install with its own identities refuses an ESP without a record"
fi
grep -q "another install's ESP" "$test_tmp/err" || fail "the refusal says why" "$(cat "$test_tmp/err")"
pass "the installed system refuses another install's ESP and Boot"

[[ ! -e $test_tmp/calls ]] || fail "no test reaches the host's mounts" "$(cat "$test_tmp/calls")"
pass "the tests stay off the host"
