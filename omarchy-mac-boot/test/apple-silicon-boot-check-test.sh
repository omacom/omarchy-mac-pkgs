#!/bin/bash

set -euo pipefail

source "$(dirname "$0")/base-test.sh"

require_command gzip
require_command realpath
require_command locale
require_command dtc
require_command python3

check="$ROOT/bin/omarchy-apple-silicon-boot-check"
grep -Fq '# omarchy:hidden=true' "$check" || fail "the boot check is hidden from command listings"
! grep -Eq '^[[:space:]]*(sudo[[:space:]]+)?(update-m1n1|/usr/bin/update-m1n1|"?\$script"?)([[:space:];]|$)' "$check" "$ROOT/lib/aurora-stage2.sh" ||
  fail "the boot check never runs update-m1n1"
! grep -Eq 'reboot-blocked' "$check" || fail "the boot check does not write the reboot-block marker"
# Aurora's Stage 2 is asked of bootchain.py's plan, never of apply, commit or guard.
! grep -Eq '\.(apply|commit|guard|stage_trial|cleanup_remove)\(' "$ROOT/lib/aurora-stage2.py" ||
  fail "the boot check only asks Aurora's bootchain.py for its plan"
pass "the boot check is hidden, never runs update-m1n1 or applies Aurora's Stage 2, and does not write the reboot-block marker"

test_tmp=$(mktemp -d)
trap 'rm -rf "$test_tmp"' EXIT

stub_bin="$test_tmp/bin"
root="$test_tmp/root"
calls="$test_tmp/calls"
mounts="$test_tmp/mounts"
esp="$root/boot/efi"
esp_device="$test_tmp/esp-device"
existing="$test_tmp/existing-esp"
partuuid=5f2b0c3e-0002
mkdir -p "$stub_bin"

cat >"$stub_bin/sudo" <<'SH'
#!/bin/bash
printf 'sudo:%s\n' "$*" >>"$TEST_CALLS"
exec "$@"
SH
cat >"$stub_bin/pacman" <<'SH'
#!/bin/bash
case "$*" in
  -Qq) cat "$TEST_FILES/installed" ;;
  "-Qlq "*) [[ -f $TEST_FILES/$2 ]] && cat "$TEST_FILES/$2" ;;
  "-Qkk "*)
    # pacman prints warnings on stderr and the summary on stdout.
    [[ ${LC_ALL:-} == C ]] || { echo "pacman -Qkk without LC_ALL=C" >&2; exit 3; }
    # A fresh image has no sync databases, and pacman says so for each repo.
    if [[ -n ${TEST_QKK_NODB:-} ]]; then
      for repo in core extra alarm; do
        printf "warning: database file for '%s' does not exist (use '-Sy' to download)\n" "$repo" >&2
      done
    fi
    case ${TEST_QKK_FAIL:-} in
      "$2")
        printf 'warning: %s: /usr/lib/modules/6.17.0-aurora1-ARCH/vmlinuz (Size mismatch)\n' "$2" >&2
        printf '%s: 2 total files, 1 altered files\n' "$2"
        exit 1
        ;;
      "$2:modules-size")
        printf 'warning: %s: /usr/lib/modules/6.17.0-aurora1-ARCH/modules.dep (Size mismatch)\n' "$2" >&2
        printf '%s: 2 total files, 1 altered files\n' "$2"
        exit 1
        ;;
      "$2:depmod-size")
        printf 'warning: %s: /usr/lib/modules/6.17.0-aurora1-ARCH/modules.dep (Modification time mismatch)\nwarning: %s: /usr/lib/modules/6.17.0-aurora1-ARCH/modules.dep (Size mismatch)\nwarning: %s: /usr/lib/modules/6.17.0-aurora1-ARCH/modules.dep (SHA256 checksum mismatch)\nwarning: %s: /usr/lib/modules/6.17.0-aurora1-ARCH/modules.alias (Modification time mismatch)\nwarning: %s: /usr/lib/modules/6.17.0-aurora1-ARCH/modules.alias (Size mismatch)\nwarning: %s: /usr/lib/modules/6.17.0-aurora1-ARCH/modules.alias (SHA256 checksum mismatch)\n' "$2" "$2" "$2" "$2" "$2" "$2" >&2
        printf '%s: 2353 total files, 2 altered files\n' "$2"
        exit 1
        ;;
      "$2:builtin-size")
        printf 'warning: %s: /usr/lib/modules/6.17.0-aurora1-ARCH/modules.builtin (Size mismatch)\n' "$2" >&2
        printf '%s: 2 total files, 1 altered files\n' "$2"
        exit 1
        ;;
      "$2:missing")
        printf 'warning: %s: /usr/lib/modules/6.17.0-aurora1-ARCH/modules.dep (No such file or directory)\n' "$2" >&2
        printf '%s: 2 total files, 1 altered files\n' "$2"
        exit 1
        ;;
      "$2:silent") exit 1 ;;
    esac
    if [[ ${TEST_QKK_DEPMOD:-} == "$2" ]]; then
      printf 'warning: %s: /usr/lib/modules/6.17.0-aurora1-ARCH/modules.dep (Modification time mismatch)\nwarning: %s: /usr/lib/modules/6.17.0-aurora1-ARCH/modules.alias.bin (Modification time mismatch)\n' "$2" "$2" >&2
      printf '%s: 2353 total files, 2 altered files\n' "$2"
      exit 1
    fi
    printf '%s: 2 total files, 0 altered files\n' "$2"
    ;;
  "-Qoq "*)
    owner=$(awk -v path="$2" '$1 == path { print $2 }' "$TEST_FILES/owners" 2>/dev/null)
    [[ -n $owner ]] || exit 1
    echo "$owner"
    ;;
  "-Q "*)
    [[ -f $TEST_FILES/version-$2 ]] || exit 1
    echo "$2 $(cat "$TEST_FILES/version-$2")"
    ;;
  *) exit 1 ;;
esac
SH
cat >"$stub_bin/lsinitcpio" <<'SH'
#!/bin/bash
list=$TEST_INITRAMFS_LIST
analyze=${TEST_INITRAMFS_ANALYZE:-$TEST_INITRAMFS_LIST.analyze}
if [[ $1 == "-x" ]]; then
  image=${*: -1}
  [[ -f $image ]] || exit 1
  [[ -z ${TEST_INITRD_TREE:-} ]] || cp -a "$TEST_INITRD_TREE/." .
  exit 0
fi
if [[ -f ${2:-} ]] && grep -q '^initrd of ' "$2"; then
  list=${TEST_UKI_INITRAMFS_LIST:-$list}
  analyze=${TEST_UKI_INITRAMFS_ANALYZE:-$analyze}
fi
if [[ $1 == "-a" && -f $2 ]]; then
  cat "$analyze"
  [[ ${TEST_LSINITCPIO_ANALYZE_FAIL:-0} != 1 ]] || exit 1
  exit 0
fi
[[ $1 == "-l" && -f $2 ]] || exit 1
cat "$list"
SH
# mount copies what it would mount and remembers whether that mount is
# read-only. A read-only mount of a device that is already mounted is refused,
# as the kernel refuses it; a bind can be made to come up writable.
cat >"$stub_bin/mount" <<'SH'
#!/bin/bash
printf 'mount %s\n' "$*" >>"$TEST_CALLS"
# What util-linux prints on stdout after a mount when the boot clock is stale.
fstab_hint() {
  echo "mount: (hint) your fstab has been modified, but systemd still uses"
  echo "       the old version; use 'systemctl daemon-reload' to reload."
}
options="" bind=0 positional=()
while (($#)); do
  case "$1" in
    -o) options=$2; shift 2 ;;
    --bind) bind=1; shift ;;
    *) positional+=("$1"); shift ;;
  esac
done
target=${positional[-1]}
if [[ ,$options, == *,remount,* ]]; then
  [[ ${TEST_REMOUNT_FAILS:-0} != 1 ]] || exit 32
  sed -i "\|^$target |d" "$TEST_MOUNTS"
  echo "$target ro" >>"$TEST_MOUNTS"
  fstab_hint
  exit 0
fi
state=rw
[[ ,$options, != *,ro,* ]] || state=ro
if (( bind )); then
  source=${positional[0]}
  [[ ${TEST_BIND_COMES_UP_RW:-0} != 1 ]] || state=rw
else
  [[ ${positional[0]} == "PARTUUID=$TEST_PARTUUID" && -d $TEST_ESP_DEVICE ]] || exit 32
  if [[ -n ${TEST_EXISTING_MOUNT:-} || ${TEST_RO_REFUSED:-0} == 1 ]]; then
    echo "mount: $target: ${positional[0]} already mounted" >&2
    exit 32
  fi
  source=$TEST_ESP_DEVICE
fi
if (( bind )) && [[ ${TEST_MOUNT_HARDLINK:-0} == 1 ]]; then
  cp -al "$source/." "$target/"
else
  cp -a "$source/." "$target/"
fi
echo "$target $state" >>"$TEST_MOUNTS"
fstab_hint
SH
cat >"$stub_bin/umount" <<'SH'
#!/bin/bash
printf 'umount %s\n' "$*" >>"$TEST_CALLS"
find "$1" -mindepth 1 -delete
sed -i "\|^$1 |d" "$TEST_MOUNTS"
SH
cat >"$stub_bin/findmnt" <<'SH'
#!/bin/bash
case "$*" in
  "-n -o VFS-OPTIONS --mountpoint "*)
    state=$(awk -v target="${@: -1}" '$1 == target { print $2 }' "$TEST_MOUNTS")
    [[ -n $state ]] || exit 1
    echo "$state,relatime"
    ;;
  "-n -r -o TARGET,FSROOT --source PARTUUID=$TEST_PARTUUID")
    [[ -n ${TEST_EXISTING_MOUNT:-} ]] || exit 1
    echo "$TEST_EXISTING_MOUNT /"
    ;;
  *) exit 1 ;;
esac
SH
cat >"$stub_bin/lsblk" <<'SH'
#!/bin/bash
case "$*" in
  "-nsrpo NAME,FSTYPE "*) [[ -z ${TEST_LSBLK_CHAIN:-} ]] || printf '%b' "$TEST_LSBLK_CHAIN" ;;
  "-ndo UUID "*) [[ -z ${TEST_LUKS_UUID:-} ]] || echo "$TEST_LUKS_UUID" ;;
esac
exit 0
SH
cat >"$stub_bin/blkid" <<'SH'
#!/bin/bash
[[ $* == "-o value -s UUID ${OMARCHY_BOOT_CHECK_ROOT:-}/dev/mapper/root" ]] && echo r
SH
# The dtc tools on the fixture's device trees (magic, size, then a text body):
# fdtoverlay appends "overlay NAME" to the body, dtc prints or accepts it, and
# no fixture overlay names skip-if-compatible.
cat >"$stub_bin/fdtoverlay" <<'SH'
#!/bin/bash
[[ $1 == -i && $3 == -o ]] || exit 1
body="$(tail -c +9 "$2")"$'\n'"overlay ${5##*/}"$'\n'
size=$(( 8 + ${#body} ))
{
  printf '\xd0\x0d\xfe\xed'
  printf "$(printf '\\x%02x' $(( size >> 24 & 255 )) $(( size >> 16 & 255 )) $(( size >> 8 & 255 )) $(( size & 255 )))"
  printf '%s' "$body"
} >"$4"
SH
# Aurora's bootchain.py validates a device tree on stdin (-o /dev/null and no
# file) and reads its board from the body's "compatible=" line.
cat >"$stub_bin/dtc" <<'SH'
#!/bin/bash
[[ $1 != --version ]] || { echo "Version: DTC v1.8.1"; exit 0; }
file=${!#}
[[ $file != /dev/null || ${*: -2:1} != -o ]] || file=/dev/stdin
[[ $(od -An -tx1 -N4 "$file" | tr -d ' \n') == d00dfeed ]] || exit 1
[[ " $* " != *" -O dts "* ]] || tail -c +9 "$file"
SH
cat >"$stub_bin/fdtget" <<'SH'
#!/bin/bash
[[ $* == "-t s "*" / compatible" && -f $3 ]] || exit 1
tail -c +9 "$3" | sed -n 's/^compatible=//p' | grep .
SH
chmod +x "$stub_bin"/*

# update-m1n1 as asahi-scripts 20260127.1 ships it, with the DTBS default ALARM adds.
write_update_m1n1() {
  mkdir -p "$root/usr/bin"
  cat >"$root/usr/bin/update-m1n1" <<'SH'
#!/bin/sh
# SPDX-License-Identifier: MIT

set -e

[ -e /etc/default/update-m1n1 ] && . /etc/default/update-m1n1

[ -n "$M1N1_UPDATE_DISABLED" ] && exit 0

. /usr/share/asahi-scripts/functions.sh

: ${SOURCE:="/usr/lib/asahi-boot/"}
: ${M1N1:="$SOURCE/m1n1.bin"}
: ${U_BOOT:="$SOURCE/u-boot-nodtb.bin"}
: ${TARGET:="$1"}
: ${DTBS:=$(/bin/ls -d /lib/modules/*-ARCH | sort -rV | head -1)/dtbs/*.dtb}
: ${CONFIG:=/etc/m1n1.conf}

if [ -z "$DTBS" ]; then
    exit 1
fi

m1n1config=/run/m1n1.conf
>"$m1n1config"

if [ -e "$CONFIG" ]; then
    while read line; do
        case "$line" in
            "") ;;
            \#*) ;;
            chosen.*=*|display=*|mitigations=*)
                echo "$line" >> "$m1n1config"
                ;;
        esac
    done <$CONFIG
fi

cat "$M1N1" $DTBS >"${TARGET}.new"
gzip -c "$U_BOOT" >>"${TARGET}.new"
cat "$m1n1config" >>"${TARGET}.new"
SH
}

# Newer asahi-scripts expand a DTBS that is a directory.
add_directory_expansion() {
  sed -i '/^if \[ -z "\$DTBS" \]; then$/i if [ -d "$DTBS" ]; then\n    DTBS="${DTBS}/apple/t6*.dtb ${DTBS}/apple/t81*.dtb"\nfi\n' "$root/usr/bin/update-m1n1"
}

# A device tree as update-m1n1 and the boot check see one: the flattened device
# tree magic and big-endian total size, then a body naming it.
write_dtb() {
  local body size
  body="device tree ${1##*/}"$'\n'
  size=$(( 8 + ${#body} ))
  mkdir -p "$(dirname "$root$1")"
  {
    printf '\xd0\x0d\xfe\xed'
    printf "$(printf '\\x%02x' $(( size >> 24 & 255 )) $(( size >> 16 & 255 )) $(( size >> 8 & 255 )) $(( size & 255 )))"
    printf '%s' "$body"
  } >"$root$1"
}

# boot.bin as update-m1n1 would have written it from the given device trees.
write_boot_bin() {
  local dtb paths=()
  for dtb; do
    paths+=("$root$dtb")
  done
  mkdir -p "$esp/m1n1"
  {
    cat "$root/usr/lib/asahi-boot/m1n1.bin" "${paths[@]}"
    gzip -c "$root/usr/lib/asahi-boot/u-boot-nodtb.bin"
    printf 'chosen.asahi,efi-system-partition=1234\ndisplay=2560x1600\nmitigations=off\n'
  } >"$esp/m1n1/boot.bin"
}

# A Mac booting $1 with its m1n1; $2 onwards are its device tree names.
system() {
  local kernel=$1 bootloader=m1n1-aurora
  shift
  [[ $kernel == linux-aurora ]] && kver=6.17.0-aurora1-ARCH || { kver=6.14.8-asahi1-1-ARCH bootloader=m1n1; }
  modules="$root/usr/lib/modules/$kver"
  dtbs=()
  for name in "${@:-t6000-j314s.dtb t6020-j414s.dtb t8103-j274.dtb}"; do
    for dtb in $name; do
      dtbs+=("/usr/lib/modules/$kver/dtbs/$dtb")
    done
  done
  rm -rf "$root" "$esp_device" "$existing" "$test_tmp/files"
  mkdir -p "$modules/dtbs" "$root/boot/grub" "$root/usr/lib/asahi-boot" "$root/etc/default" "$root/run" "$esp/m1n1" "$test_tmp/files"
  : >"$mounts"
  ln -s usr/lib "$root/lib"
  printf '%s kernel %s\n' "$kernel" "$kver" >"$modules/vmlinuz"
  cp "$modules/vmlinuz" "$root/boot/vmlinuz-$kernel"
  printf 'initramfs\n' >"$root/boot/initramfs-$kernel.img"
  printf 'linux /vmlinuz-%s root=UUID=x\ninitrd /initramfs-%s.img\n' "$kernel" "$kernel" >"$root/boot/grub/grub.cfg"
  for dtb in "${dtbs[@]}"; do
    write_dtb "$dtb"
  done
  printf 'm1n1 stage 2 from %s\n' "$bootloader" >"$root/usr/lib/asahi-boot/m1n1.bin"
  printf 'u-boot\n' >"$root/usr/lib/asahi-boot/u-boot-nodtb.bin"
  printf '# options\nchosen.asahi,efi-system-partition=1234\ndisplay=2560x1600\n   mitigations=off\nunknown=1\n\n' >"$root/etc/m1n1.conf"
  write_update_m1n1
  printf '%s\n' "$kernel" "$kernel-headers" "$bootloader" uboot-asahi >"$test_tmp/files/installed"
  {
    printf '/usr/\n/usr/lib/\n/usr/lib/modules/\n/usr/lib/modules/%s/\n/usr/lib/modules/%s/vmlinuz\n' "$kver" "$kver"
    printf '/usr/lib/modules/%s/dtbs/\n' "$kver"
    printf '%s\n' "${dtbs[@]}"
  } >"$test_tmp/files/$kernel"
  printf '/usr/lib/asahi-boot/\n/usr/lib/asahi-boot/m1n1.bin\n' >"$test_tmp/files/$bootloader"
  printf 'usr/lib/modules/%s/kernel/drivers/gpu/drm/apple/appledrm.ko.zst\nusr/bin/init\n' "$kver" >"$test_tmp/initramfs"
  write_boot_bin "${dtbs[@]}"
  pkgver=6.14.8-1
  archive_sha=$(printf '%064d' 1)
  if [[ $kernel == linux-aurora ]]; then
    pkgver=6.17.0.aurora1-1
    mkdir -p "$root/var/lib/omarchy"
    {
      printf 'format=1\nchannel=aurora\nrelease_tag=aurora-packages-1c5e34c99dc2510bf06c673165a79aa92c8f1f4c\n'
      printf 'package=1|linux-aurora|%s|aarch64|linux-aurora.pkg.tar.zst|%s|linux-aurora.pkg.tar.zst.sig|%064d\n' \
        "$pkgver" "$archive_sha" 2
    } >"$root/var/lib/omarchy/aurora-target.descriptor"
    printf 'format=1\nlane=rc\n' >"$root/var/lib/omarchy/apple-silicon-aurora-lane"
    printf 'format=1\nchannel=rc\nkernel=linux-aurora\n' >"$root/var/lib/omarchy/apple-silicon-channel"
  fi
  printf '%s\n' "$pkgver" >"$test_tmp/files/version-$kernel"
}

run_check() {
  : >"$calls"
  set +e
  env -u LC_ALL -u LC_COLLATE LANG="${TEST_LANG:-C}" \
    TEST_CALLS="$calls" \
    TEST_FILES="$test_tmp/files" \
    TEST_INITRAMFS_LIST="$test_tmp/initramfs" \
    TEST_MOUNTS="$mounts" \
    TEST_PARTUUID=$partuuid \
    TEST_ESP_DEVICE="$esp_device" \
    TEST_QKK_FAIL="${TEST_QKK_FAIL:-}" \
    TEST_QKK_DEPMOD="${TEST_QKK_DEPMOD:-}" \
    TEST_QKK_NODB="${TEST_QKK_NODB:-}" \
    TEST_LSINITCPIO_ANALYZE_FAIL="${TEST_LSINITCPIO_ANALYZE_FAIL:-}" \
    TEST_MOUNT_HARDLINK="${TEST_MOUNT_HARDLINK:-}" \
    TEST_INITRD_TREE="${TEST_INITRD_TREE:-}" \
    OMARCHY_BOOT_CHECK_ROOT="$root" \
    OMARCHY_BOOT_CHECK_UNAME="${TEST_UNAME:-$kver}" \
    OMARCHY_APPLE_SILICON_CHANNEL_ROOT="$root" \
    OMARCHY_APPLE_SILICON_CHANNEL_TESTING=1 \
    PATH="$stub_bin:$ROOT/bin:${TEST_PATH:-$PATH}" \
    bash "$check" "$@" >"$test_tmp/out" 2>"$test_tmp/err"
  status=$?
  set -e
}

# Every mount is read-only from the start, or a bind remounted read-only before
# anything reads it, and nothing is left mounted.
mounts_were_read_only() {
  ! grep '^mount ' "$calls" | grep -Ev -- ' -o (ro|remount,bind,ro) ' | grep -q . ||
    fail "$1 never mounts the ESP writable" "$(grep '^mount ' "$calls")"
  [[ ! -s $mounts && -z $(ls -A "$root/run") ]] || fail "$1 leaves nothing mounted" "$(cat "$mounts"; ls -A "$root/run")"
}

fstab_hint_hidden() {
  ! grep -Fq 'daemon-reload' "$test_tmp/out" "$test_tmp/err" ||
    fail "$1 keeps mount's fstab hint out of its output" "$(cat "$test_tmp/out" "$test_tmp/err")"
}

expect_pass() {
  (( status == 0 )) || fail "$1 passes" "status $status: $(cat "$test_tmp/err")"
  mounts_were_read_only "$1"
  fstab_hint_hidden "$1"
}

expect_fail() {
  local description=$1 message=$2
  (( status == 1 )) || fail "$description fails the check" "status $status: $(cat "$test_tmp/err")"
  grep -Fq "$message" "$test_tmp/err" || fail "$description is explained" "$(cat "$test_tmp/err")"
  mounts_were_read_only "$description"
  fstab_hint_hidden "$description"
}

# Both kernel and bootloader pairs, named or detected.
system linux-aurora
run_check
expect_pass "linux-aurora with m1n1-aurora, detected"
grep -Fq "running linux-aurora $kver; installed boot files match" "$test_tmp/out" ||
  fail "a passing check reports the installed kernel identity" "$(cat "$test_tmp/out")"
grep -Eq "^mount --bind -o ro $esp $root/run/omarchy-esp\.[A-Za-z0-9]{6}\$" "$calls" ||
  fail "without an ESP in the device tree, /boot/efi is bound read-only at a private mountpoint" "$(cat "$calls")"
[[ ! -e $root/run/m1n1.conf ]] || fail "/run/m1n1.conf is not rewritten"
run_check linux-aurora
expect_pass "linux-aurora, named"
sed -i 's/^m1n1-aurora$/aura/' "$test_tmp/files/installed"
mv "$test_tmp/files/m1n1-aurora" "$test_tmp/files/aura"
run_check
expect_pass "linux-aurora with aura, detected"
run_check linux-aurora
expect_pass "linux-aurora with aura, named"

# An encrypted root during the first-boot window: the systemd initramfs
# carries sd-encrypt as the cryptsetup generator and binary, never as a
# runtime hook, and lsinitcpio -a names no hook for it.
system linux-aurora
mkdir -p "$root/etc" "$root/var/lib/omarchy/mac-first-boot" "$root/boot/omarchy"
printf '/dev/mapper/root / btrfs subvol=@ 0 0\n' >"$root/etc/fstab"
printf 'root UUID=0422663f-9969-4953-900f-b342703b7e84 none luks\n' >"$root/etc/crypttab"
printf 'linux /vmlinuz-linux-aurora root=/dev/mapper/root rd.luks.name=0422663f-9969-4953-900f-b342703b7e84=root rd.luks.key=0422663f-9969-4953-900f-b342703b7e84=/omarchy/luks-key:UUID=b\ninitrd /initramfs-linux-aurora.img\n' >"$root/boot/grub/grub.cfg"
: >"$root/var/lib/omarchy/mac-first-boot/pending"
printf 'usr/lib/modules/%s/kernel/drivers/gpu/drm/apple/appledrm.ko.zst\nusr/bin/init\nusr/bin/systemd-cryptsetup\nusr/lib/systemd/system-generators/systemd-cryptsetup-generator\n' "$kver" >"$test_tmp/initramfs"
printf '==> Image: initramfs\n==> Early hook run order:\n  asahi\n==> Late hook run order:\n  asahi\n' >"$test_tmp/initramfs.analyze"
run_check linux-aurora
expect_pass "an encrypted root whose systemd initramfs carries the cryptsetup generator"
printf 'usr/lib/modules/%s/kernel/drivers/gpu/drm/apple/appledrm.ko.zst\nusr/bin/init\n' "$kver" >"$test_tmp/initramfs"
run_check linux-aurora
expect_fail "an encrypted root whose initramfs lacks sd-encrypt" "/boot/initramfs-linux-aurora.img does not contain sd-encrypt"
# A Mac installed before Omarchy's images: the busybox init unlocks the root
# through the encrypt hook and cryptdevice=, with no crypttab and none of
# Omarchy's sd-encrypt provisioning. The busybox init keeps only the last
# rootflags=, so a second one is a boot that loses subvol=@.
system linux-asahi
printf '/dev/mapper/root / btrfs subvol=@ 0 0\n' >"$root/etc/fstab"
printf 'linux /vmlinuz-linux-asahi root=UUID=x rw rootflags=subvol=@ cryptdevice=UUID=0422663f-9969-4953-900f-b342703b7e84:root:allow-discards quiet\ninitrd /initramfs-linux-asahi.img\n' >"$root/boot/grub/grub.cfg"
printf 'usr/lib/modules/%s/kernel/drivers/gpu/drm/apple/appledrm.ko.zst\nusr/bin/init\ninit_functions\nhooks/encrypt\n' "$kver" >"$test_tmp/initramfs"
printf '==> Image: initramfs\n==> Hook run order:\n  base\n  udev\n  encrypt\n' >"$test_tmp/initramfs.analyze"
export TEST_LSBLK_CHAIN="/dev/mapper/root btrfs\n/dev/nvme0n1p5 crypto_LUKS\n/dev/nvme0n1 \n"
export TEST_LUKS_UUID=0422663f-9969-4953-900f-b342703b7e84
run_check
expect_pass "a busybox encrypt root unlocked by cryptdevice="
run_check --boot-chain
expect_pass "a busybox encrypt root unlocked by cryptdevice=, checked for the next boot"
sed -i 's/ quiet$/ rootflags=x-systemd.device-timeout=0 quiet/' "$root/boot/grub/grub.cfg"
run_check
expect_fail "a busybox encrypt root with a second rootflags=" "more than one rootflags="
run_check --boot-chain
expect_fail "a busybox encrypt root with a second rootflags=, checked for the next boot" "more than one rootflags="
sed -i 's/ cryptdevice=[^ ]*//; s/ rootflags=x-systemd.device-timeout=0//' "$root/boot/grub/grub.cfg"
run_check
expect_fail "a busybox encrypt root without cryptdevice=" "does not set cryptdevice="
sed -i 's| rw | rw cryptdevice=UUID=11111111-2222-3333-4444-555555555555:root |' "$root/boot/grub/grub.cfg"
run_check
expect_fail "a busybox encrypt root whose cryptdevice= names another partition" "does not name the LUKS partition"
printf 'linux /vmlinuz-linux-asahi root=UUID=x rw rootflags=subvol=@\nlinux /vmlinuz-linux-asahi root=UUID=x rw rootflags=subvol=@ cryptdevice=UUID=0422663f-9969-4953-900f-b342703b7e84:root single\ninitrd /initramfs-linux-asahi.img\n' >"$root/boot/grub/grub.cfg"
run_check
expect_fail "a busybox encrypt entry without cryptdevice= beside one with it" "does not set cryptdevice="
printf '#linux /vmlinuz-linux-asahi root=UUID=x rw rootflags=subvol=@\n#initrd /initramfs-linux-asahi.img\n' >"$root/boot/grub/grub.cfg"
run_check
expect_fail "a busybox encrypt root with only commented kernel lines" "has no linux entry for vmlinuz-linux-asahi"
# grub-mkconfig's sections: only 10_linux's entries boot this root; os-prober
# lists other installs, whose command lines are theirs.
grub_sections() {
  printf '### BEGIN /etc/grub.d/10_linux ###\nmenuentry Omarchy {\n  linux /vmlinuz-linux-asahi root=UUID=x rw rootflags=subvol=@ %s quiet\n  initrd /initramfs-linux-asahi.img\n}\n### END /etc/grub.d/10_linux ###\n' "$1"
  printf '### BEGIN /etc/grub.d/30_os-prober ###\nmenuentry Other {\n  linux /vmlinuz-linux-asahi root=UUID=y rw rootflags=subvol=@ rootflags=subvol=@home\n}\n### END /etc/grub.d/30_os-prober ###\n'
}
grub_sections cryptdevice=UUID=0422663f-9969-4953-900f-b342703b7e84:root >"$root/boot/grub/grub.cfg"
run_check --boot-chain
expect_pass "a busybox encrypt root beside another install os-prober found"
grub_sections "" >"$root/boot/grub/grub.cfg"
run_check --boot-chain
expect_fail "a busybox encrypt root whose own section lacks cryptdevice=" "does not set cryptdevice="
# An image with the encrypt hook and a systemd init runs systemd: the
# sd-encrypt and crypttab checks still apply.
printf 'linux /vmlinuz-linux-asahi root=UUID=x rw rootflags=subvol=@ cryptdevice=UUID=0422663f-9969-4953-900f-b342703b7e84:root quiet\ninitrd /initramfs-linux-asahi.img\n' >"$root/boot/grub/grub.cfg"
printf 'usr/lib/modules/%s/kernel/drivers/gpu/drm/apple/appledrm.ko.zst\nusr/bin/init\ninit_functions\nhooks/encrypt\nusr/lib/systemd/systemd\n' "$kver" >"$test_tmp/initramfs"
run_check
expect_fail "a systemd image carrying the encrypt hook" "encrypted root has no crypttab"
printf 'usr/lib/modules/%s/kernel/drivers/gpu/drm/apple/appledrm.ko.zst\nusr/bin/init\n' "$kver" >"$test_tmp/initramfs"
printf '==> Image: initramfs\n==> Hook run order:\n  base\n  udev\n' >"$test_tmp/initramfs.analyze"
run_check
expect_fail "an encrypted root with neither crypttab nor the encrypt hook" "encrypted root has no crypttab"
unset TEST_LSBLK_CHAIN TEST_LUKS_UUID
printf '==> Image: initramfs\n==> Early hook run order:\n  asahi\n==> Late hook run order:\n  asahi\n' >"$test_tmp/initramfs.analyze"
pass "a busybox encrypt root is checked for cryptdevice= and one rootflags= on every one of its own entries, and only a busybox image counts"
system linux-asahi
run_check
expect_pass "linux-asahi with m1n1, detected"
run_check linux-asahi
expect_pass "linux-asahi, named"
printf 'the previous kernel\n' >"$root/boot/vmlinuz-linux-asahi"
run_check
expect_fail "a stale linux-asahi kernel" "/boot/vmlinuz-linux-asahi is not the 6.14.8-asahi1-1-ARCH kernel linux-asahi installed"
pass "linux-aurora with either m1n1-aurora or aura and linux-asahi with m1n1 are checked, named or detected"

system linux-aurora
run_check linux-asahi
expect_fail "a kernel that is not installed" "linux-asahi boots with m1n1, but linux-asahi is not installed"
run_check linux-zen
expect_fail "a kernel outside the allowlist" "linux-zen is not a kernel this check knows"
printf 'linux-asahi\n' >>"$test_tmp/files/installed"
run_check
expect_fail "both kernels installed" "cannot tell which kernel boots: linux-aurora linux-asahi installed"
run_check linux-aurora
expect_fail "both kernels, one named" "linux-aurora boots with m1n1-aurora, but linux-asahi is installed too"
printf 'uboot-asahi\n' >"$test_tmp/files/installed"
run_check
expect_fail "no known kernel installed" "cannot tell which kernel boots: neither linux-aurora nor linux-asahi installed"
printf 'linux-aurora\nm1n1\n' >"$test_tmp/files/installed"
run_check
expect_fail "linux-aurora with the Asahi m1n1" "linux-aurora boots with m1n1-aurora or aura, but neither is installed"
system linux-aurora
printf 'aura\n' >>"$test_tmp/files/installed"
cp "$test_tmp/files/m1n1-aurora" "$test_tmp/files/aura"
run_check
expect_fail "linux-aurora with both bootloader providers" "more than one bootloader provider installed: m1n1-aurora aura"
pass "a missing, unknown, ambiguous or mismatched kernel and bootloader pair fails"

# The ESP is only ever read through a read-only mount.
system linux-aurora
mkdir -p "$root/proc/device-tree/chosen" "$esp_device"
printf '%s\0' "$partuuid" >"$root/proc/device-tree/chosen/asahi,efi-system-partition"
cp -a "$esp/." "$esp_device/"
rm -rf "$esp/m1n1"
run_check
expect_pass "an ESP named in the device tree and not mounted"
grep -Eq "^mount -o ro PARTUUID=$partuuid $root/run/omarchy-esp\.[A-Za-z0-9]{6}\$" "$calls" ||
  fail "an unmounted ESP is mounted read-only by its PARTUUID" "$(cat "$calls")"
TEST_RO_REFUSED=1 run_check
expect_fail "an ESP the kernel will not mount read-only" "cannot mount the system ESP (PARTUUID=$partuuid) read-only"
(( $(grep -c '^mount ' "$calls") == 1 )) || fail "a refused read-only mount is not retried writable" "$(cat "$calls")"
grep -Fq "PARTUUID=$partuuid already mounted" "$test_tmp/err" || fail "mount's own error still reaches stderr" "$(cat "$test_tmp/err")"
cp -a "$esp_device" "$existing"
TEST_EXISTING_MOUNT="$existing" run_check
expect_pass "an ESP that is already mounted"
grep -Eq "^mount --bind -o ro $existing $root/run/omarchy-esp\." "$calls" && ! grep -q "PARTUUID=$partuuid $root" "$calls" ||
  fail "an ESP already mounted is bound read-only from its mount, not mounted again" "$(cat "$calls")"
TEST_EXISTING_MOUNT="$existing" TEST_BIND_COMES_UP_RW=1 run_check
expect_pass "a bind that comes up writable"
grep -q '^mount -o remount,bind,ro ' "$calls" || fail "a writable bind is made read-only before anything reads it" "$(cat "$calls")"
TEST_EXISTING_MOUNT="$existing" TEST_BIND_COMES_UP_RW=1 TEST_REMOUNT_FAILS=1 run_check
expect_fail "a bind that cannot be made read-only" "cannot bind the system ESP (PARTUUID=$partuuid) read-only from $existing"
grep -q "^umount $root/run/omarchy-esp\." "$calls" || fail "a bind that stays writable is unmounted unread" "$(cat "$calls")"
TEST_EXISTING_MOUNT="$test_tmp/gone" run_check
expect_fail "an ESP mount that cannot be read" "is mounted at $test_tmp/gone, which cannot be read"
: >"$root/boot/efi/.builder"
mkdir -p "$esp/m1n1"
cp "$esp_device/m1n1/boot.bin" "$esp/m1n1/"
run_check
expect_pass "a builder image"
grep -Eq "^mount --bind -o ro $esp " "$calls" || fail "a builder image reads /boot/efi like mount_sys_esp" "$(cat "$calls")"
pass "the ESP is mounted read-only, or its existing mount bound read-only, never mounted writable, and mount's fstab hint is not shown"

# What a failed hook after the transaction leaves behind.
system linux-aurora
printf 'the previous kernel\n' >"$root/boot/vmlinuz-linux-aurora"
run_check
expect_fail "a /boot kernel mkinitcpio did not replace" "/boot/vmlinuz-linux-aurora is not the $kver kernel"
system linux-aurora
printf 'usr/lib/modules/6.16.0-aurora9-ARCH/kernel/x.ko\n' >"$test_tmp/initramfs"
run_check
expect_fail "an initramfs built for the previous kernel" "/boot/initramfs-linux-aurora.img does not hold the $kver modules"
system linux-aurora
printf 'linux /vmlinuz-linux-aurora\n' >"$root/boot/grub/grub.cfg"
run_check
expect_fail "a GRUB entry without the initramfs" "grub.cfg does not boot vmlinuz-linux-aurora with initramfs-linux-aurora.img"
system linux-aurora
write_boot_bin "${dtbs[@]:0:2}"
run_check
expect_fail "an m1n1 image update-m1n1 did not rebuild" "m1n1/boot.bin on the system ESP (/boot/efi) is not m1n1, linux-aurora $kver's device trees"
system linux-aurora
rm "$esp/m1n1/boot.bin"
run_check
expect_fail "an ESP without m1n1" "has no m1n1/boot.bin"
system linux-aurora
printf 'M1N1_UPDATE_DISABLED=1\n' >"$root/etc/default/update-m1n1"
run_check
expect_fail "m1n1 updates disabled" "M1N1_UPDATE_DISABLED is set"
system linux-aurora
printf 'stray\n' >"$modules/dtbs/zz-stray.dtb"
run_check
expect_fail "a device tree the kernel does not own" "device tree /lib/modules/$kver/dtbs/zz-stray.dtb is not owned by linux-aurora"
pass "a stale kernel, initramfs, GRUB entry or m1n1 image, disabled m1n1 updates and a stray device tree all fail"

# A package-owned overlay: update-m1n1 applies it to the kernel's device trees
# (dtb-overlays.sh), and the rebuild applies it the same way.
system linux-aurora
cp "$ROOT/files/etc/default/update-m1n1" "$root/etc/default/update-m1n1"
mkdir -p "$root/usr/lib/omarchy-mac-boot/dtb-overlays/t8103"
printf 'overlay\n' >"$root/usr/lib/omarchy-mac-boot/dtb-overlays/t8103/omarchy-ane.dtbo"
printf '/usr/lib/omarchy-mac-boot/dtb-overlays/t8103/omarchy-ane.dtbo omarchy-ane\n' >"$test_tmp/files/owners"
run_check --boot-chain
expect_fail "an overlay update-m1n1 has not applied yet" "m1n1/boot.bin on the system ESP (/boot/efi) is not m1n1"
overlaid="$test_tmp/t8103-j274.dtb"
body="device tree t8103-j274.dtb"$'\n'"overlay omarchy-ane.dtbo"$'\n'
size=$(( 8 + ${#body} ))
{
  printf '\xd0\x0d\xfe\xed'
  printf "$(printf '\\x%02x' $(( size >> 24 & 255 )) $(( size >> 16 & 255 )) $(( size >> 8 & 255 )) $(( size & 255 )))"
  printf '%s' "$body"
} >"$overlaid"
{
  cat "$root/usr/lib/asahi-boot/m1n1.bin" "$root${dtbs[0]}" "$root${dtbs[1]}" "$overlaid"
  gzip -c "$root/usr/lib/asahi-boot/u-boot-nodtb.bin"
  printf 'chosen.asahi,efi-system-partition=1234\ndisplay=2560x1600\nmitigations=off\n'
} >"$esp/m1n1/boot.bin"
run_check --boot-chain
expect_pass "an m1n1 image update-m1n1 built with the overlaid device tree"
run_check
expect_pass "an m1n1 image with the overlaid device tree, in the full check"
[[ -z $(ls -A "$root/run") ]] || fail "the rebuild writes the overlaid device tree only to its own work directory"
# A DTBS the administrator added to the packaged configuration: update-m1n1
# leaves the overlays out, and so does the rebuild.
cp "$ROOT/files/etc/default/update-m1n1" "$root/etc/default/update-m1n1"
printf 'DTBS="%s"\n' "${dtbs[*]}" >>"$root/etc/default/update-m1n1"
write_boot_bin "${dtbs[@]}"
run_check --boot-chain
expect_pass "an administrator's DTBS, which update-m1n1 builds without the overlays"
grep -Fq "DTBS is set in /etc/default/update-m1n1" "$test_tmp/err" ||
  fail "the check says an administrator's DTBS leaves the overlays out" "$(cat "$test_tmp/err")"
# An edited configuration kept over the packaged one's .pacnew, and no
# configuration at all: update-m1n1 never applies the overlays, nor does the rebuild.
printf 'export LC_ALL=C\n# dtb_overlays_update_m1n1\n' >"$root/etc/default/update-m1n1"
for config in edited missing; do
  [[ $config == "edited" ]] || rm "$root/etc/default/update-m1n1"
  run_check --boot-chain
  expect_pass "an m1n1 image built without the overlays, with the configuration $config"
  grep -Fq "does not apply the device tree overlays" "$test_tmp/err" ||
    fail "the check says the $config configuration leaves the overlays out" "$(cat "$test_tmp/err")"
done
cp "$ROOT/files/etc/default/update-m1n1" "$root/etc/default/update-m1n1"
run_check --boot-chain
expect_fail "an m1n1 image built without the overlays the packaged configuration applies" "m1n1/boot.bin on the system ESP (/boot/efi) is not m1n1"
rm "$root/etc/default/update-m1n1"
: >"$test_tmp/files/owners"
run_check --boot-chain
expect_fail "an overlay no package owns" "device tree overlay /usr/lib/omarchy-mac-boot/dtb-overlays/t8103/omarchy-ane.dtbo is not owned by a package"
pass "package-owned device tree overlays are rebuilt into m1n1 stage 2 where the configuration applies them, and an unowned one fails"

# The Mac's own device tree: /etc/default/update-m1n1 gives stock update-m1n1
# only the tree with the running Mac's first compatible. The boot check passes
# that image as well as a pre-upgrade full-DTB image of the same installed
# kernel, fails a stale image, honors OMARCHY_DTB_MACHINE=0 from the caller,
# and skips unrelated overlay warnings while restoring default for matched ones.
system linux-aurora
cp "$ROOT/files/etc/default/update-m1n1" "$root/etc/default/update-m1n1"
mkdir -p "$root/proc/device-tree"
printf 'apple,j274\0apple,t8103\0apple,arm-platform\0' >"$root/proc/device-tree/compatible"
printf '/dts-v1/;\n/ { compatible = "apple,j274", "apple,t8103", "apple,arm-platform"; };\n' |
  dtc -q -I dts -O dtb -o "$root${dtbs[2]}" - || fail "dtc builds the Mac's device tree"
# A pre-upgrade full-DTB image of the same installed kernel still passes.
write_boot_bin "${dtbs[@]}"
run_check --boot-chain
expect_pass "a pre-upgrade full-DTB image of the same installed kernel"
# A stale image (wrong bytes) still fails even with the fallback enabled.
printf 'stale-image' >"$root/boot/efi/m1n1/boot.bin"
run_check --boot-chain
expect_fail "a stale m1n1 image beside the machine-dtb configuration" "m1n1/boot.bin on the system ESP (/boot/efi) is not m1n1"
# A single-DTB image built by stock update-m1n1 passes.
write_boot_bin "${dtbs[2]}"
run_check --boot-chain
expect_pass "an m1n1 image update-m1n1 built with the Mac's own device tree"
# OMARCHY_DTB_MACHINE=0 in the caller environment forces the full-DTB check.
OMARCHY_DTB_MACHINE=0 run_check --boot-chain
expect_fail "single-DTB image refused when caller sets OMARCHY_DTB_MACHINE=0" "m1n1/boot.bin on the system ESP (/boot/efi) is not m1n1"
write_boot_bin "${dtbs[@]}"
OMARCHY_DTB_MACHINE=0 run_check --boot-chain
expect_pass "full-DTB image passes when caller sets OMARCHY_DTB_MACHINE=0"
write_boot_bin "${dtbs[2]}"
mkdir -p "$root/usr/lib/omarchy-mac-boot/dtb-overlays/t6000"
printf 'overlay\n' >"$root/usr/lib/omarchy-mac-boot/dtb-overlays/t6000/omarchy-ane.dtbo"
printf '/usr/lib/omarchy-mac-boot/dtb-overlays/t6000/omarchy-ane.dtbo omarchy-ane\n' >"$test_tmp/files/owners"
run_check --boot-chain
expect_pass "the Mac's own device tree beside an overlay for another one"
! grep -Fq "leaves the device tree overlays out" "$test_tmp/err" ||
  fail "an overlay for another device tree draws no warning" "$(cat "$test_tmp/err")"
mkdir -p "$root/usr/lib/omarchy-mac-boot/dtb-overlays/t8103"
printf 'overlay\n' >"$root/usr/lib/omarchy-mac-boot/dtb-overlays/t8103/omarchy-ane.dtbo"
printf '/usr/lib/omarchy-mac-boot/dtb-overlays/t8103/omarchy-ane.dtbo omarchy-ane\n' >>"$test_tmp/files/owners"
run_check --boot-chain
expect_fail "an overlay for the Mac's own device tree, which brings back the default" "m1n1/boot.bin on the system ESP (/boot/efi) is not m1n1"
pass "the Mac's own device tree is rebuilt as update-m1n1 builds it, preserves package-only upgrades, honors OMARCHY_DTB_MACHINE=0, and restores default for matched overlays"

# A T8132 can reject a full image even when it fits in the CTXR slot.
machine_system() {
  local board=$1 soc=$2
  system linux-aurora t6000-j314s.dtb "$soc-$board.dtb"
  cp "$ROOT/files/etc/default/update-m1n1" "$root/etc/default/update-m1n1"
  mkdir -p "$root/proc/device-tree"
  printf 'apple,%s\0apple,%s\0apple,arm-platform\0' "$board" "$soc" >"$root/proc/device-tree/compatible"
  printf '/dts-v1/;\n/ { compatible = "apple,%s", "apple,%s"; };\n' "$board" "$soc" |
    dtc -q -I dts -O dtb -o "$root${dtbs[1]}" -
}
machine_system j604 t8132
write_boot_bin "${dtbs[@]}"
run_check --boot-chain
expect_fail "a full image on T8132" "run sudo update-m1n1"
cp "$esp/m1n1/boot.bin" "$esp/m1n1/boot-ctxr.bin"
write_boot_bin "${dtbs[1]}"
run_check --boot-chain
expect_fail "a full confined image on T8132" "run sudo /usr/share/libalpm/scripts/omarchy-mac-boot-ctxr"
cp "$esp/m1n1/boot.bin" "$esp/m1n1/boot-ctxr.bin"
run_check --boot-chain
expect_pass "both T8132 images with just the selected tree"
pass "a T8132 with a unique match needs both images rebuilt with its own tree"

# update-m1n1's defaults: := fills unset and empty settings alike.
for config in '' 'DTBS=\nSOURCE=""\n' 'CONFIG=\nM1N1=\nU_BOOT=\n' 'M1N1_UPDATE_DISABLED=\n'; do
  system linux-aurora
  [[ -z $config ]] || printf "$config" >"$root/etc/default/update-m1n1"
  run_check
  expect_pass "update-m1n1 configuration '$config'"
done
system linux-aurora
mkdir -p "$root/usr/lib/modules/6.9.0-asahi-ARCH/dtbs"
printf 'old\n' >"$root/usr/lib/modules/6.9.0-asahi-ARCH/dtbs/t8103-j274.dtb"
run_check
expect_pass "the newest -ARCH kernel is linux-aurora's"
mkdir -p "$root/usr/lib/modules/6.18.0-asahi-ARCH/dtbs"
printf 'newer\n' >"$root/usr/lib/modules/6.18.0-asahi-ARCH/dtbs/t8103-j274.dtb"
run_check
expect_fail "a newer kernel's device trees picked by the default" "is not one of linux-aurora $kver's"
system linux-aurora
printf 'DTBS="%s %s"\n' "${dtbs[2]}" "${dtbs[0]}" >"$root/etc/default/update-m1n1"
write_boot_bin "${dtbs[2]}" "${dtbs[0]}"
run_check
expect_pass "an explicit DTBS list, in its own order"
printf 'DTBS="/usr/lib/modules/%s/dtbs/*.dtb"\nTARGET=/boot/efi/m1n1/boot.bin\n' "$kver" >"$root/etc/default/update-m1n1"
write_boot_bin "${dtbs[@]}"
run_check
expect_pass "a DTBS glob, with a TARGET that is not read"
! compgen -G "$esp/m1n1/boot.bin.*" >/dev/null || fail "a configured TARGET is never written"
printf 'M1N1=/opt/m1n1.bin\n' >"$root/etc/default/update-m1n1"
mkdir -p "$root/opt"
printf 'custom m1n1\n' >"$root/opt/m1n1.bin"
{
  cat "$root/opt/m1n1.bin" "${dtbs[@]/#/$root}"
  gzip -c "$root/usr/lib/asahi-boot/u-boot-nodtb.bin"
  printf 'chosen.asahi,efi-system-partition=1234\ndisplay=2560x1600\nmitigations=off\n'
} >"$esp/m1n1/boot.bin"
run_check
expect_fail "a configured m1n1 no package owns" "M1N1 /opt/m1n1.bin is not owned by m1n1-aurora"
printf '/opt/m1n1.bin\n' >>"$test_tmp/files/m1n1-aurora"
run_check
expect_pass "a configured m1n1 its bootloader package owns"
pass "update-m1n1 defaults apply to unset and empty settings, and DTBS, M1N1 and the -ARCH default are honoured"

# A DTBS that is a directory: expanded only the way newer asahi-scripts do it.
system linux-aurora "apple/t6000-j314s.dtb apple/t8103-j274.dtb apple/t7000-other.dtb"
printf 'DTBS=/usr/lib/modules/%s/dtbs\n' "$kver" >"$root/etc/default/update-m1n1"
run_check
expect_fail "a directory this update-m1n1 does not expand" "DTBS names the directory /usr/lib/modules/$kver/dtbs, which this update-m1n1 does not expand"
add_directory_expansion
grep -Fq 'DTBS="${DTBS}/apple/t6*.dtb ${DTBS}/apple/t81*.dtb"' "$root/usr/bin/update-m1n1" || fail "the fixture expands directories"
write_boot_bin "${dtbs[0]}" "${dtbs[1]}"
run_check
expect_pass "a directory expanded to its t6 and t81 device trees"
write_boot_bin "${dtbs[@]}"
run_check
expect_fail "an image with a device tree the expansion leaves out" "is not m1n1"
sed -i 's|/apple/t81\*.dtb"|/apple/*.dtb"|' "$root/usr/bin/update-m1n1"
run_check
expect_fail "a directory expansion this check does not know" "expands a DTBS directory in a way this check does not recognise"
pass "a DTBS directory is expanded exactly as newer asahi-scripts do, and refused by an update-m1n1 that does not"

# update-m1n1 concatenates device trees in the collation it ran under: C once
# the shipped /etc/default/update-m1n1 pins it, the caller's before that. The
# check accepts exactly the expected device trees in any order, and no others.
utf8_locale=$(locale -a | grep -ixE 'en_US\.utf-?8' | head -1 || true)
if [[ -z $utf8_locale ]]; then
  mkdir -p "$test_tmp/locales"
  localedef -i en_US -f UTF-8 "$test_tmp/locales/en_US.UTF-8" 2>/dev/null ||
    fail "an en_US.UTF-8 locale is available or can be compiled for the collation fixture"
  export LOCPATH="$test_tmp/locales"
  utf8_locale=en_US.UTF-8
fi
names=(t6000-j314s.dtb t8103-j293.dtb t8103_j274.dtb)
mapfile -t c_order < <(printf '%s\n' "${names[@]}" | LC_ALL=C sort)
mapfile -t utf8_order < <(printf '%s\n' "${names[@]}" | LC_ALL=$utf8_locale sort)
[[ ${c_order[*]} != "${utf8_order[*]}" ]] || fail "the fixture's device trees sort differently in C and $utf8_locale" "${c_order[*]}"
system linux-aurora "${names[*]}"
cp "$ROOT/files/etc/default/update-m1n1" "$root/etc/default/update-m1n1"
c_dtbs=("${c_order[@]/#//usr/lib/modules/$kver/dtbs/}")
utf8_dtbs=("${utf8_order[@]/#//usr/lib/modules/$kver/dtbs/}")
write_boot_bin "${c_dtbs[@]}"
TEST_LANG=$utf8_locale run_check
expect_pass "an image in C order under the shipped defaults, checked from a $utf8_locale session"
write_boot_bin "${utf8_dtbs[@]}"
TEST_LANG=C run_check
expect_pass "an image written in $utf8_locale order, checked from a C session"
TEST_LANG=$utf8_locale run_check
expect_pass "an image written in $utf8_locale order, checked from that session"
write_boot_bin "${c_dtbs[2]}" "${c_dtbs[0]}" "${c_dtbs[1]}"
run_check
expect_pass "the expected device trees in an order no collation gives"
write_boot_bin "${c_dtbs[0]}" "${c_dtbs[0]}" "${c_dtbs[1]}" "${c_dtbs[2]}"
run_check
expect_fail "a device tree carried twice" "is not m1n1"
write_boot_bin "${utf8_dtbs[@]:0:2}"
run_check
expect_fail "a device tree missing from a reordered image" "is not m1n1"
write_dtb /opt/t9999-foreign.dtb
write_boot_bin "${utf8_dtbs[@]}" /opt/t9999-foreign.dtb
run_check
expect_fail "a device tree the kernel does not ship" "is not m1n1"
write_boot_bin "${utf8_dtbs[@]}"
printf 'stale\n' >>"$esp/m1n1/boot.bin"
run_check
expect_fail "reordered device trees with a different tail" "is not m1n1"
pass "the device trees are compared as a set, with a real $utf8_locale locale, and nothing else may differ"

healthy_update_m1n1() {
  system linux-aurora
}
healthy_update_m1n1
sed -i '/DTBS:=/d' "$root/usr/bin/update-m1n1"
run_check
expect_fail "stock update-m1n1 without DTBS configured" "DTBS is unset or empty"
healthy_update_m1n1
sed -i 's|^: ${SOURCE:=.*|: ${SOURCE:=$(asahi-boot-dir)}|' "$root/usr/bin/update-m1n1"
run_check
expect_fail "a default this check cannot read" "has a SOURCE default this check does not recognise"
healthy_update_m1n1
sed -i '/^: ${CONFIG:=/d' "$root/usr/bin/update-m1n1"
run_check
expect_fail "a missing default" "has no CONFIG default this check recognises"
healthy_update_m1n1
sed -i 's|^gzip -c "$U_BOOT"|xz -c "$U_BOOT"|' "$root/usr/bin/update-m1n1"
run_check
expect_fail "an update-m1n1 that builds its image differently" "does not build m1n1/boot.bin the way this check rebuilds it"
pass "an update-m1n1 whose defaults or assembly are not recognised fails closed"

# Running-kernel identity is bound to installed packages, independently of
# Marcelo's channel descriptors and mutable switch journals.
system linux-aurora
TEST_UNAME=6.16.0-old-ARCH run_check
expect_fail "a running kernel that is not installed" "running kernel is 6.16.0-old-ARCH, not the installed linux-aurora $kver"
TEST_UNAME=6.16.0-old-ARCH OMARCHY_BOOT_CHECK_ALLOW_PENDING_REBOOT=1 run_check
expect_pass "an explicitly requested pending-reboot check"
rm -f "$root/var/lib/omarchy/aurora-target.descriptor"
run_check
expect_pass "boot verification needs no upstream release descriptor"
pass "boot verification is independent of upstream channels"

system linux-aurora
TEST_QKK_FAIL=linux-aurora run_check
expect_fail "altered linux-aurora files" "linux-aurora files do not match the package mtree"
unset TEST_QKK_FAIL
system linux-aurora
TEST_QKK_FAIL=m1n1-aurora run_check
expect_fail "altered m1n1-aurora files" "m1n1-aurora files do not match the package mtree"
unset TEST_QKK_FAIL
# depmod rewrites the modules.* files the kernel package ships on every install.
TEST_QKK_DEPMOD=linux-aurora run_check
expect_pass "depmod-rewritten modules.* files with only their modification time changed"
unset TEST_QKK_DEPMOD
TEST_QKK_FAIL=linux-aurora:modules-size run_check
expect_fail "a modules.* file of another size" "linux-aurora files do not match the package mtree"
TEST_QKK_FAIL=linux-aurora:missing run_check
expect_fail "a missing modules.* file" "linux-aurora files do not match the package mtree"
TEST_QKK_FAIL=linux-aurora:silent run_check
expect_fail "a pacman -Qkk that fails without a word" "pacman -Qkk linux-aurora failed"
# A DKMS module leaves depmod's maps rewritten: the mtree's size and checksum
# no longer match, and only depmod itself may vouch for them.
mkdir -p "$modules/kernel/drivers/net/xone"
printf 'fake module\n' >"$modules/kernel/drivers/net/xone/xone_dongle.ko"
TEST_QKK_FAIL=linux-aurora:depmod-size run_check
expect_fail "depmod maps that have not been regenerated after a DKMS module" "linux-aurora files do not match the package mtree"
depmod -b "$root" -o "$test_tmp/depmod" "$kver" 2>/dev/null
cp -a "$test_tmp/depmod/lib/modules/$kver/." "$modules/"
TEST_QKK_FAIL=linux-aurora:depmod-size run_check
expect_pass "depmod maps regenerated after a DKMS module"
printf 'corrupt\n' >>"$modules/modules.dep"
TEST_QKK_FAIL=linux-aurora:depmod-size run_check
expect_fail "a corrupted modules.dep beside a DKMS module" "linux-aurora files do not match the package mtree"
TEST_QKK_FAIL=linux-aurora:builtin-size run_check
expect_fail "modules.builtin, which depmod reads but does not write" "linux-aurora files do not match the package mtree"
unset TEST_QKK_FAIL

TEST_QKK_NODB=1 run_check
expect_pass "missing sync databases on a fresh image"
TEST_QKK_NODB=1 TEST_QKK_FAIL=linux-aurora run_check
expect_fail "altered files next to missing sync databases" "linux-aurora files do not match the package mtree"
pass "missing sync database warnings are not altered package files"

# A Limine Mac: the menu, UKI and Limine binary live on the ESP that
# /etc/default/limine names, the entry's rootflags follow the root
# filesystem, and the hash-verified UKI carries the installed kernel.
cat >"$stub_bin/objcopy" <<'SH'
#!/bin/bash
# Fixture UKIs are the kernel bytes followed by a marker: .linux is the file,
# and .initrd stands for the embedded initramfs.
[[ "$1 $2" == "-O binary" && -f $4 ]] || exit 1
case $3 in
  --only-section=.linux) cp "$4" "$5" ;;
  --only-section=.initrd)
    if [[ ${TEST_UKI_INITRD_FAIL:-0} == "1" ]]; then
      exit 1
    elif [[ ${TEST_EMPTY_UKI_INITRD:-0} == "1" ]]; then
      : >"$5"
    else
      printf 'initrd of %s\n' "$4" >"$5"
    fi
    ;;
  *) exit 1 ;;
esac
SH
chmod +x "$stub_bin/objcopy"
limine_system() {
  local limine_esp=$1 fstab_row=$2 cmdline=$3 uki
  system linux-asahi
  mkdir -p "$root/var/lib/omarchy" "$root/etc" "$root/usr/share/limine" "$root$limine_esp/EFI/Linux" "$root$limine_esp/EFI/BOOT"
  # m1n1 sits on the system ESP, which on these Macs is the one Limine uses.
  [[ $limine_esp == /boot/efi ]] || mv "$esp/m1n1" "$root$limine_esp/m1n1"
  : >"$root/var/lib/omarchy/limine.enabled"
  printf 'ESP_PATH="%s"\nENABLE_UKI=yes\n' "$limine_esp" >"$root/etc/default/limine"
  [[ -z $fstab_row ]] || printf '%s\n' "$fstab_row" >"$root/etc/fstab"
  printf 'LIMINE\n' >"$root/usr/share/limine/BOOTAA64.EFI"
  cp "$root/usr/share/limine/BOOTAA64.EFI" "$root$limine_esp/EFI/BOOT/BOOTAA64.EFI"
  uki="$root$limine_esp/EFI/Linux/omarchy_linux-asahi.efi"
  { cat "$modules/vmlinuz"; printf 'initrd\n'; } >"$uki"
  printf '/+Omarchy\n  //linux-asahi\n    protocol: efi\n    path: boot():/EFI/Linux/omarchy_linux-asahi.efi#%s\n    cmdline: %s\n' \
    "$(b2sum "$uki" | cut -d' ' -f1)" "$cmdline" >"$root$limine_esp/limine.conf"
  rm -f "$root/boot/grub/grub.cfg"
}

limine_system /boot/efi 'UUID=r / btrfs rw,subvol=/@ 0 0' 'root=UUID=r rw rootflags=subvol=@,x-systemd.device-timeout=0 quiet'
run_check
expect_pass "a Limine Mac with its ESP at /boot/efi"
limine_system /boot 'UUID=r / btrfs rw,subvol=/@ 0 0' 'root=UUID=r rw rootflags=subvol=@ quiet'
run_check
expect_pass "a Limine Mac with its ESP at /boot"
printf "ESP_PATH='/boot' # older installs\nENABLE_UKI=yes\n" >"$root/etc/default/limine"
run_check
expect_pass "a single-quoted ESP_PATH with a trailing comment"
rm "$root/boot/EFI/Linux/omarchy_linux-asahi.efi"
run_check
expect_fail "a Limine Mac missing its UKI on the /boot ESP" "/boot/EFI/Linux/omarchy_linux-asahi.efi (the Limine UKI) is missing"
pass "the Limine files are checked on the ESP /etc/default/limine names"

limine_system /boot/efi 'UUID=r / btrfs rw,subvol=/@ 0 0' 'root=UUID=r rw rootflags=subvol=@ quiet'
printf 'stale' >>"$root/boot/efi/EFI/Linux/omarchy_linux-asahi.efi"
run_check
expect_fail "a UKI rebuilt after the menu" "does not match the hash in limine.conf"
limine_system /boot/efi 'UUID=r / btrfs rw,subvol=/@ 0 0' 'root=UUID=r rw rootflags=subvol=@ quiet'
sed -i 's/#[0-9a-f]*$//' "$root/boot/efi/limine.conf"
run_check
expect_fail "an entry without a hash" "does not name a hash-verified omarchy_linux-asahi.efi"
limine_system /boot/efi 'UUID=r / btrfs rw,subvol=/@ 0 0' 'root=UUID=r rw rootflags=subvol=@ quiet'
uki="$root/boot/efi/EFI/Linux/omarchy_linux-asahi.efi"
printf 'an older kernel\n' >"$uki"
sed -i "s/#[0-9a-f]*$/#$(b2sum "$uki" | cut -d' ' -f1)/" "$root/boot/efi/limine.conf"
run_check
expect_fail "a UKI from another kernel" "does not carry the installed $kver kernel"
# The initramfs checked on a Limine Mac is the UKI's .initrd, not /boot/initramfs-*.img.
limine_system /boot/efi 'UUID=r / btrfs rw,subvol=/@ 0 0' 'root=UUID=r rw rootflags=subvol=@ quiet'
printf 'usr/lib/modules/6.13.0-old-ARCH/kernel/x.ko\nusr/bin/init\n' >"$test_tmp/stale-initramfs"
TEST_UKI_INITRAMFS_LIST="$test_tmp/stale-initramfs" run_check
expect_fail "a Limine Mac whose UKI initramfs lacks the installed kernel modules" \
  "the initramfs inside /boot/efi/EFI/Linux/omarchy_linux-asahi.efi does not hold the $kver modules"
limine_system /boot/efi 'UUID=r / btrfs rw,subvol=/@ 0 0' 'root=UUID=r rw rootflags=subvol=@ quiet'
cp "$test_tmp/initramfs" "$test_tmp/current-uki-initramfs"
printf 'usr/lib/modules/6.13.0-old-ARCH/kernel/x.ko\nusr/bin/init\n' >"$test_tmp/initramfs"
TEST_UKI_INITRAMFS_LIST="$test_tmp/current-uki-initramfs" run_check
expect_pass "a Limine Mac with a stale /boot/initramfs and current UKI initramfs"
rm "$root/boot/initramfs-linux-asahi.img"
TEST_UKI_INITRAMFS_LIST="$test_tmp/current-uki-initramfs" run_check
expect_pass "a Limine Mac with no /boot/initramfs and current UKI initramfs"
limine_system /boot/efi 'UUID=r / btrfs rw,subvol=/@ 0 0' 'root=UUID=r rw rootflags=subvol=@ quiet'
TEST_EMPTY_UKI_INITRD=1 run_check
expect_fail "a Limine Mac whose UKI initramfs is empty" \
  "cannot read the initramfs inside /boot/efi/EFI/Linux/omarchy_linux-asahi.efi"
TEST_UKI_INITRD_FAIL=1 run_check
expect_fail "a Limine Mac whose UKI has no .initrd section" \
  "cannot read the initramfs inside /boot/efi/EFI/Linux/omarchy_linux-asahi.efi"
# Without binutils both UKI section checks are skipped and reported on stderr.
no_objcopy_path=$test_tmp/no-objcopy-path
mkdir -p "$no_objcopy_path"
IFS=: read -ra host_path <<<"$PATH"
# Walk PATH backwards so ln -sf leaves the first match, as command lookup would.
for (( i = ${#host_path[@]} - 1; i >= 0; i-- )); do
  dir=${host_path[i]}
  [[ $dir == /* && -d $dir ]] || continue
  find "$dir" -maxdepth 1 -xtype f -perm /111 ! -name objcopy -exec ln -sf -t "$no_objcopy_path" {} +
done
limine_system /boot/efi 'UUID=r / btrfs rw,subvol=/@ 0 0' 'root=UUID=r rw rootflags=subvol=@ quiet'
mv "$stub_bin/objcopy" "$test_tmp/objcopy"
TEST_PATH="$no_objcopy_path" run_check
expect_pass "a Limine Mac without binutils"
grep -Fq "objcopy (binutils) is not installed; not checking the initramfs inside the UKI" "$test_tmp/err" ||
  fail "a skipped initramfs check is named" "$(cat "$test_tmp/err")"
grep -Fq "not checking the kernel inside the UKI" "$test_tmp/err" ||
  fail "a skipped kernel check is named" "$(cat "$test_tmp/err")"
# An encrypted Limine Mac without binutils skips UKI initramfs checks (including sd-encrypt) too.
limine_system /boot/efi '/dev/mapper/root / btrfs rw,subvol=/@ 0 0' \
  'root=UUID=r rw rootflags=subvol=@ rd.luks.name=0422663f-9969-4953-900f-b342703b7e84=root quiet'
mkdir -p "$root/var/lib/omarchy/mac-first-boot"
: >"$root/var/lib/omarchy/mac-first-boot/pending"
printf 'root UUID=0422663f-9969-4953-900f-b342703b7e84 none luks\n' >"$root/etc/crypttab"
rm "$root/boot/initramfs-linux-asahi.img"
TEST_PATH="$no_objcopy_path" run_check --boot-chain
expect_pass "an encrypted Limine Mac without binutils and without /boot/initramfs"
grep -Fq "objcopy (binutils) is not installed; not checking the initramfs inside the UKI" "$test_tmp/err" ||
  fail "a skipped encrypted initramfs check is named" "$(cat "$test_tmp/err")"
sed -i 's/root=UUID=r/root=UUID=wrong/' "$esp/limine.conf"
TEST_PATH="$no_objcopy_path" run_check --boot-chain
mv "$test_tmp/objcopy" "$stub_bin/objcopy"
expect_fail "a Limine entry naming the wrong root UUID" "does not name the filesystem on /dev/mapper/root"
pass "the Limine entry's hash and the UKI's kernel and initramfs are checked"

limine_system /boot/efi 'UUID=r / ext4 rw,relatime 0 1' 'root=UUID=r rw quiet'
run_check
expect_pass "an ext4 root with no subvolume flag"
limine_system /boot/efi 'UUID=r / ext4 rw,relatime 0 1' 'root=UUID=r rw rootflags=subvol=@ quiet'
run_check
expect_fail "an ext4 root given subvol=" "selects rootflags=subvol=@, but the root filesystem is ext4"
limine_system /boot/efi 'UUID=r / btrfs rw,subvol=@root 0 0' 'root=UUID=r rw rootflags=subvol=@ quiet'
run_check
expect_fail "a btrfs root booted from another subvolume" "does not select rootflags=subvol=@root"
limine_system /boot/efi 'UUID=r / btrfs rw,subvol=@root 0 0' 'root=UUID=r rw rootflags=subvol=@root quiet'
run_check
expect_pass "a btrfs root booted from its own subvolume"
limine_system /boot/efi '' 'root=UUID=r rw quiet'
run_check
expect_fail "no fstab row (Omarchy's btrfs @) and no subvolume flag" "does not select rootflags=subvol=@"
pass "the Limine entry's rootflags follow the root filesystem"

# U-Boot boots the loader on the system ESP the device tree names, so the
# Limine files checked on ESP_PATH must be the ones there.
limine_on_system_esp() {
  limine_system /boot/efi 'UUID=r / btrfs rw,subvol=/@ 0 0' 'root=UUID=r rw rootflags=subvol=@ quiet'
  mkdir -p "$root/proc/device-tree/chosen" "$existing"
  printf '%s\0' "$partuuid" >"$root/proc/device-tree/chosen/asahi,efi-system-partition"
  cp -a "$esp/." "$existing/"
}
limine_on_system_esp
TEST_EXISTING_MOUNT="$existing" run_check
expect_pass "a Limine Mac whose system ESP holds the Limine files ESP_PATH names"
limine_on_system_esp
rm -rf "$existing/EFI" "$existing/limine.conf"
TEST_EXISTING_MOUNT="$existing" run_check
expect_fail "a Limine Mac whose ESP_PATH is another ESP than the system one" "/boot/efi/EFI/BOOT/BOOTAA64.EFI is not the one on the system ESP (PARTUUID=$partuuid), which U-Boot boots"
limine_on_system_esp
printf 'GRUB\n' >"$existing/EFI/BOOT/BOOTAA64.EFI"
TEST_EXISTING_MOUNT="$existing" run_check
expect_fail "a system ESP whose loader slot is not the checked Limine" "/boot/efi/EFI/BOOT/BOOTAA64.EFI is not the one on the system ESP"
limine_on_system_esp
printf 'older\n' >>"$existing/EFI/Linux/omarchy_linux-asahi.efi"
TEST_EXISTING_MOUNT="$existing" run_check
expect_fail "a system ESP with another UKI" "/boot/efi/EFI/Linux/omarchy_linux-asahi.efi is not the one on the system ESP"
limine_on_system_esp
sed -i 's/quiet$/quiet splash/' "$existing/limine.conf"
TEST_EXISTING_MOUNT="$existing" run_check
expect_fail "a system ESP with another menu" "/boot/efi/limine.conf is not the one on the system ESP"
limine_on_system_esp
printf 'M1N1_UPDATE_DISABLED=1\n' >"$root/etc/default/update-m1n1"
printf 'GRUB\n' >"$existing/EFI/BOOT/BOOTAA64.EFI"
TEST_EXISTING_MOUNT="$existing" run_check --boot-chain
expect_fail "an m1n1 left to its owner beside another loader on the system ESP" "/boot/efi/EFI/BOOT/BOOTAA64.EFI is not the one on the system ESP"
pass "a Limine Mac boots the Limine, menu and UKI on the system ESP"

# On an M4 or later with stock update-m1n1, a regular m1n1/boot-ctxr.bin on the
# system ESP is checked beside m1n1/boot.bin against the same built image.
system linux-aurora
ctxr_match="Apple Silicon boot check: running linux-aurora $kver; installed boot files match"
ctxr_mismatch="is not m1n1, linux-aurora $kver's device trees, U-Boot and /etc/m1n1.conf as installed"
cp "$esp/m1n1/boot.bin" "$esp/m1n1/boot-ctxr.bin"
for mode in --boot-chain ""; do
  run_check ${mode:+"$mode"}
  expect_pass "matching boot.bin and boot-ctxr.bin (${mode:-full})"
  [[ $(<"$test_tmp/out") == "$ctxr_match" ]] ||
    fail "matching boot-ctxr.bin prints the standard match summary (${mode:-full})" "$(<"$test_tmp/out")"
done
# Device trees in another order pass via dtb_order; a missing device tree fails.
write_boot_bin "${dtbs[1]}" "${dtbs[2]}" "${dtbs[0]}"
mv "$esp/m1n1/boot.bin" "$esp/m1n1/boot-ctxr.bin"
write_boot_bin "${dtbs[2]}" "${dtbs[0]}" "${dtbs[1]}"
run_check --boot-chain
expect_pass "boot.bin and boot-ctxr.bin holding the expected device trees in different orders"
write_boot_bin "${dtbs[@]:0:2}"
mv "$esp/m1n1/boot.bin" "$esp/m1n1/boot-ctxr.bin"
write_boot_bin "${dtbs[@]}"
for mode in --boot-chain ""; do
  run_check ${mode:+"$mode"}
  expect_fail "a stale boot-ctxr.bin missing a device tree (${mode:-full})" \
    "m1n1/boot-ctxr.bin on the system ESP (/boot/efi) $ctxr_mismatch; run sudo /usr/share/libalpm/scripts/omarchy-mac-boot-ctxr, then omarchy update"
done
# Stand-downs leave the stale boot-ctxr.bin above alone and name it in their note.
OMARCHY_BOOT_CHECK_ROLLBACK_ESP=1 run_check --boot-chain
expect_pass "OMARCHY_BOOT_CHECK_ROLLBACK_ESP=1 with a stale boot-ctxr.bin"
grep -Fxq "Apple Silicon boot check: m1n1/boot.bin, m1n1/boot-ctxr.bin and Limine on the system ESP are the ones that booted this snapshot" "$test_tmp/out" ||
  fail "rollback-ESP mode names boot-ctxr.bin when present" "$(<"$test_tmp/out")"
printf 'M1N1_UPDATE_DISABLED=1\n' >"$root/etc/default/update-m1n1"
run_check --boot-chain
expect_pass "M1N1_UPDATE_DISABLED with a stale boot-ctxr.bin"
grep -Fxq "Apple Silicon boot check: M1N1_UPDATE_DISABLED is set in /etc/default/update-m1n1, so m1n1/boot.bin and m1n1/boot-ctxr.bin are their owner's and are not checked" "$test_tmp/out" ||
  fail "M1N1_UPDATE_DISABLED names both images when boot-ctxr.bin is present" "$(<"$test_tmp/out")"
rm "$esp/m1n1/boot-ctxr.bin"
run_check --boot-chain
expect_pass "M1N1_UPDATE_DISABLED without boot-ctxr.bin"
grep -Fxq "Apple Silicon boot check: M1N1_UPDATE_DISABLED is set in /etc/default/update-m1n1, so m1n1/boot.bin is its owner's and is not checked" "$test_tmp/out" ||
  fail "M1N1_UPDATE_DISABLED without boot-ctxr.bin keeps today's note" "$(<"$test_tmp/out")"
rm "$root/etc/default/update-m1n1"
# Inverses: no boot-ctxr.bin or a symlinked boot-ctxr.bin keeps today's behaviour.
run_check --boot-chain
expect_pass "no boot-ctxr.bin (pre-M4) with matching boot.bin"
[[ $(<"$test_tmp/out") == "$ctxr_match" ]] ||
  fail "without boot-ctxr.bin stdout stays identical" "$(<"$test_tmp/out")"
OMARCHY_BOOT_CHECK_ROLLBACK_ESP=1 run_check --boot-chain
expect_pass "rollback-ESP mode without boot-ctxr.bin"
grep -Fxq "Apple Silicon boot check: m1n1/boot.bin and Limine on the system ESP are the ones that booted this snapshot" "$test_tmp/out" ||
  fail "rollback-ESP mode without boot-ctxr.bin keeps today's note" "$(<"$test_tmp/out")"
printf 'stale target\n' >"$test_tmp/stale-ctxr.bin"
ln -s "$test_tmp/stale-ctxr.bin" "$esp/m1n1/boot-ctxr.bin"
run_check --boot-chain
expect_pass "a symlinked boot-ctxr.bin is left alone"
[[ $(<"$test_tmp/out") == "$ctxr_match" ]] ||
  fail "a symlinked boot-ctxr.bin keeps today's stdout" "$(<"$test_tmp/out")"
# System ESP named by the device tree and mounted elsewhere: read that ESP, not /boot/efi.
rm "$esp/m1n1/boot-ctxr.bin"
cp "$esp/m1n1/boot.bin" "$esp/m1n1/boot-ctxr.bin"
mkdir -p "$root/proc/device-tree/chosen" "$existing"
printf '%s\0' "$partuuid" >"$root/proc/device-tree/chosen/asahi,efi-system-partition"
cp -a "$esp/." "$existing/"
printf 'stale on system esp\n' >"$existing/m1n1/boot-ctxr.bin"
TEST_EXISTING_MOUNT="$existing" run_check --boot-chain
expect_fail "stale boot-ctxr.bin on the system ESP beside a matching one in /boot/efi" \
  "m1n1/boot-ctxr.bin on the system ESP (PARTUUID=$partuuid) $ctxr_mismatch; run sudo /usr/share/libalpm/scripts/omarchy-mac-boot-ctxr, then omarchy update"
# Stale boot.bin beside boot-ctxr.bin advises both commands; without it, today's message.
rm -rf "$root/proc/device-tree"
write_boot_bin "${dtbs[@]:0:2}"
run_check --boot-chain
expect_fail "stale boot.bin beside boot-ctxr.bin" \
  "m1n1/boot.bin on the system ESP (/boot/efi) $ctxr_mismatch; run sudo update-m1n1 and sudo /usr/share/libalpm/scripts/omarchy-mac-boot-ctxr, then omarchy update"
rm "$esp/m1n1/boot-ctxr.bin"
run_check --boot-chain
expect_fail "stale boot.bin without boot-ctxr.bin" \
  "m1n1/boot.bin on the system ESP (/boot/efi) $ctxr_mismatch; run sudo update-m1n1, then omarchy update"
# A build_image failure during the reordered fallback aborts via set -e rather
# than reporting a stale image.
write_boot_bin "${dtbs[1]}" "${dtbs[2]}" "${dtbs[0]}"
mv "$esp/m1n1/boot.bin" "$esp/m1n1/boot-ctxr.bin"
write_boot_bin "${dtbs[@]}"
cat >"$stub_bin/gzip" <<SH
#!/bin/bash
[[ ! -f "$test_tmp/gzip-once" ]] || exit 2
: >"$test_tmp/gzip-once"
exec "$(command -v gzip)" "\$@"
SH
chmod +x "$stub_bin/gzip"
run_check --boot-chain
rm -f "$stub_bin/gzip" "$test_tmp/gzip-once"
(( status == 2 )) || fail "a failed reordered rebuild stops the check" "status $status: $(<"$test_tmp/err")"
! grep -Fq 'is not m1n1' "$test_tmp/err" ||
  fail "a failed reordered rebuild does not report a stale image" "$(<"$test_tmp/err")"
mounts_were_read_only "a failed reordered rebuild"
pass "stock update-m1n1 checks a regular m1n1/boot-ctxr.bin on the system ESP beside m1n1/boot.bin"

# Aura's 16 MiB slot for m1n1/boot-ctxr.bin: fail on size before comparing
# either image so neither mismatch path advises omarchy-mac-boot-ctxr in a loop.
size_m1n1_for_image() {
  local target_size=$1 tail_size
  : >"$root/usr/lib/asahi-boot/m1n1.bin"
  write_boot_bin "${dtbs[@]}"
  tail_size=$(stat -c %s "$esp/m1n1/boot.bin")
  truncate -s $(( target_size - tail_size )) "$root/usr/lib/asahi-boot/m1n1.bin"
  write_boot_bin "${dtbs[@]}"
  (( $(stat -c %s "$esp/m1n1/boot.bin") == target_size )) ||
    fail "rebuilt fixture image is $target_size bytes" "$(stat -c %s "$esp/m1n1/boot.bin")"
}
system linux-aurora
ctxr_slot=$((16 << 20))
ctxr_over=$(( ctxr_slot + 1 ))
ctxr_slot_fail="the rebuilt m1n1 image is $ctxr_over bytes, larger than aura's 16 MiB slot for m1n1/boot-ctxr.bin"
expect_slot_fail() {
  expect_fail "$1" "$ctxr_slot_fail"
  ! grep -Fq 'omarchy-mac-boot-ctxr' "$test_tmp/err" ||
    fail "$1 does not advise omarchy-mac-boot-ctxr" "$(<"$test_tmp/err")"
}
size_m1n1_for_image "$ctxr_over"
printf 'stale ctxr\n' >"$esp/m1n1/boot-ctxr.bin"
for mode in --boot-chain ""; do
  run_check ${mode:+"$mode"}
  expect_slot_fail "rebuilt image over 16 MiB with matching boot.bin and stale boot-ctxr.bin (${mode:-full})"
done
cp "$esp/m1n1/boot.bin" "$esp/m1n1/boot-ctxr.bin"
run_check --boot-chain
expect_slot_fail "rebuilt image over 16 MiB with matching boot.bin and boot-ctxr.bin"
printf 'stale boot\n' >"$esp/m1n1/boot.bin"
printf 'stale ctxr\n' >"$esp/m1n1/boot-ctxr.bin"
run_check --boot-chain
expect_slot_fail "rebuilt image over 16 MiB with stale boot.bin and stale boot-ctxr.bin"
OMARCHY_BOOT_CHECK_ROLLBACK_ESP=1 run_check --boot-chain
expect_pass "OMARCHY_BOOT_CHECK_ROLLBACK_ESP=1 stands down over 16 MiB when boot-ctxr.bin is present"
grep -Fxq "Apple Silicon boot check: m1n1/boot.bin, m1n1/boot-ctxr.bin and Limine on the system ESP are the ones that booted this snapshot" "$test_tmp/out" ||
  fail "rollback-ESP stand-down over 16 MiB keeps its note" "$(<"$test_tmp/out")"
printf 'M1N1_UPDATE_DISABLED=1\n' >"$root/etc/default/update-m1n1"
run_check --boot-chain
expect_pass "M1N1_UPDATE_DISABLED stands down over 16 MiB when boot-ctxr.bin is present"
grep -Fxq "Apple Silicon boot check: M1N1_UPDATE_DISABLED is set in /etc/default/update-m1n1, so m1n1/boot.bin and m1n1/boot-ctxr.bin are their owner's and are not checked" "$test_tmp/out" ||
  fail "M1N1_UPDATE_DISABLED stand-down over 16 MiB keeps its note" "$(<"$test_tmp/out")"
rm "$root/etc/default/update-m1n1"
write_boot_bin "${dtbs[@]}"
rm "$esp/m1n1/boot-ctxr.bin"
run_check --boot-chain
expect_pass "rebuilt image over 16 MiB without boot-ctxr.bin"
printf 'stale target\n' >"$test_tmp/stale-ctxr.bin"
ln -s "$test_tmp/stale-ctxr.bin" "$esp/m1n1/boot-ctxr.bin"
run_check --boot-chain
expect_pass "rebuilt image over 16 MiB with a symlinked boot-ctxr.bin"
rm "$esp/m1n1/boot-ctxr.bin"
size_m1n1_for_image "$ctxr_slot"
cp "$esp/m1n1/boot.bin" "$esp/m1n1/boot-ctxr.bin"
run_check --boot-chain
expect_pass "rebuilt image of exactly 16 MiB with matching boot.bin and boot-ctxr.bin"
printf 'stale ctxr\n' >"$esp/m1n1/boot-ctxr.bin"
run_check --boot-chain
expect_fail "rebuilt image of exactly 16 MiB with stale boot-ctxr.bin" \
  "m1n1/boot-ctxr.bin on the system ESP (/boot/efi) $ctxr_mismatch; run sudo /usr/share/libalpm/scripts/omarchy-mac-boot-ctxr, then omarchy update"
pass "stock update-m1n1 enforces aura's 16 MiB slot for m1n1/boot-ctxr.bin before stale advice, without affecting pre-M4 Macs or stand-downs"

machine_system j616c t6041
size_m1n1_for_image "$ctxr_slot"
cp "$esp/m1n1/boot.bin" "$esp/m1n1/boot-ctxr.bin"
write_boot_bin "${dtbs[1]}"
run_check --boot-chain
expect_pass "full confined image at the slot limit beside a single-tree boot.bin"
size_m1n1_for_image "$ctxr_over"
cp "$esp/m1n1/boot.bin" "$esp/m1n1/boot-ctxr.bin"
write_boot_bin "${dtbs[1]}"
run_check --boot-chain
expect_fail "full confined image one byte over the slot limit" "run sudo /usr/share/libalpm/scripts/omarchy-mac-boot-ctxr"
pass "the full-image fallback respects the confined slot size"

# Aurora's update-m1n1 (asahi-scripts 20261023-9, test/fixtures/aurora) builds
# Stage 2 with bootchain.py. On an M4 with aura's monitor-free marker that is
# m1n1/boot-ctxr.bin with only this board's device tree, tried once (aura-try).
aurora_fixtures=$ROOT/test/fixtures/aurora
aurora_compatible=("apple,j616c" "apple,t6041" "apple,arm-platform")

# A device tree whose body names its compatibles, as fdtget reads them.
write_aurora_dtb() {
  local body size
  body="device tree ${1##*/}"$'\n'"compatible=$2"$'\n'
  size=$(( 8 + ${#body} ))
  {
    printf '\xd0\x0d\xfe\xed'
    printf "$(printf '\\x%02x' $(( size >> 24 & 255 )) $(( size >> 16 & 255 )) $(( size >> 8 & 255 )) $(( size & 255 )))"
    printf '%s' "$body"
  } >"$root$1"
}

# Stage 2 as bootchain.py lays it out: aura's m1n1 ($1), the device trees ($3
# onwards) in file name order, U-Boot gzipped with no timestamp, and the
# m1n1.conf lines that start with an option it passes on. Written to $2.
write_aurora_stage2() {
  local m1n1=$1 out=$2 dtb
  shift 2
  {
    cat "$root$m1n1"
    for dtb; do
      cat "$root/usr/lib/modules/$kver/dtbs/$dtb"
    done
    python3 -I -c 'import gzip, sys; sys.stdout.buffer.write(gzip.compress(open(sys.argv[1], "rb").read(), mtime=0))' \
      "$root/usr/lib/asahi-boot/u-boot-nodtb.bin"
    grep -E '^(chosen\.[^=]+|display|mitigations)=' "$root/etc/m1n1.conf" || true
  } >"$out"
}

# A J616c with aura, Aurora's update-m1n1 and the Stage 2 it builds on its ESP.
aurora_system() {
  local dtb
  system linux-aurora t6000-j314s.dtb t6041-j616c.dtb t6041-j616s.dtb t8103-j274.dtb
  write_aurora_dtb "/usr/lib/modules/$kver/dtbs/t6000-j314s.dtb" "apple,j314s apple,t6000 apple,arm-platform"
  write_aurora_dtb "/usr/lib/modules/$kver/dtbs/t6041-j616c.dtb" "${aurora_compatible[*]}"
  write_aurora_dtb "/usr/lib/modules/$kver/dtbs/t6041-j616s.dtb" "apple,j616s apple,t6041 apple,arm-platform"
  write_aurora_dtb "/usr/lib/modules/$kver/dtbs/t8103-j274.dtb" "apple,j274 apple,t8103 apple,arm-platform"
  printf 'linux-aurora\n' >"$modules/pkgbase"
  sed -i 's/^m1n1-aurora$/aura/' "$test_tmp/files/installed"
  mv "$test_tmp/files/m1n1-aurora" "$test_tmp/files/aura"
  printf 'aura m1n1\n' >"$root/usr/lib/asahi-boot/m1n1.bin"
  install -Dm755 "$aurora_fixtures/update-m1n1" "$root/usr/bin/update-m1n1"
  install -Dm644 "$aurora_fixtures/bootchain.py" "$root/usr/libexec/aurora/bootchain.py"
  install -Dm644 "$aurora_fixtures/bootchain_arch.py" "$root/usr/libexec/aurora/bootchain_arch.py"
  mkdir -p "$root/usr/share/aura" "$root/proc/device-tree/chosen" "$root/usr/local/lib/aura"
  : >"$root/usr/share/aura/monitor-free"
  printf '%s\0' "${aurora_compatible[@]}" >"$root/proc/device-tree/compatible"
  printf 'aura m1n1 94d8e6e4\n' >"$root/usr/local/lib/aura/m1n1-94d8e6e4.bin"
  printf 'previous aura m1n1\n' >"$root/usr/local/lib/aura/m1n1-previous.bin"
  rm -f "$esp/m1n1/boot.bin"
  write_aurora_stage2 /usr/lib/asahi-boot/m1n1.bin "$test_tmp/aurora-expected.bin" t6041-j616c.dtb
  write_aurora_stage2 /usr/local/lib/aura/m1n1-previous.bin "$test_tmp/aurora-previous.bin" t6041-j616c.dtb
  cp "$test_tmp/aurora-expected.bin" "$esp/m1n1/boot-ctxr.bin"
}

# A trial update-m1n1 staged of the expected Stage 2 over the previous one:
# the candidate, its receipt and attempt record, and aura-try in state $1
# (none when empty). The live image is the previous one.
aurora_trial() {
  local state=$1 sha receipt
  cp "$test_tmp/aurora-previous.bin" "$esp/m1n1/boot-ctxr.bin"
  cp "$test_tmp/aurora-expected.bin" "$esp/m1n1/boot-ctxr.bin.next"
  sha=$(sha256sum <"$test_tmp/aurora-expected.bin")
  sha=${sha%% *}
  receipt=$(printf '{"dtb_offset": %d, "generation": 1, "kernel": "%s", "path": "m1n1/boot-ctxr.bin.next", "sha256": "%s"}' \
    "$(stat -c %s "$root/usr/lib/asahi-boot/m1n1.bin")" "$kver" "$sha")
  printf '%s\n' "$receipt" >"$esp/m1n1/boot-ctxr.bin.next.json"
  mkdir -p "$root/var/lib/aurora-stage2/attempts"
  printf '%s\n' "$receipt" >"$root/var/lib/aurora-stage2/attempts/$sha"
  [[ -z $state ]] || printf '%s\nm1n1/boot-ctxr.bin.next\n' "$state" >"$esp/aura-try"
}

esp_snapshot() {
  (cd "$root" && find boot var -type f -print0 | sort -z | xargs -0 sha256sum)
}

aurora_system
before=$(esp_snapshot)
run_check --boot-chain
expect_pass "Aurora's Stage 2 as bootchain.py builds it"
grep -Fq "running linux-aurora $kver; installed boot files match" "$test_tmp/out" ||
  fail "Aurora's Stage 2 reports the installed kernel identity" "$(cat "$test_tmp/out")"
[[ $(esp_snapshot) == "$before" && ! -e $root/boot/dtb ]] ||
  fail "checking Aurora's Stage 2 changes nothing on the ESP, in /boot or in /var" "$(diff <(echo "$before") <(esp_snapshot))"
run_check
expect_pass "Aurora's Stage 2 in the full check"
grep -Fq 'Stage 2 is built from M1N1=' "$test_tmp/out" &&
  fail "a packaged aura m1n1 is not reported as configured" "$(cat "$test_tmp/out")"
aurora_system
write_aurora_stage2 /usr/lib/asahi-boot/m1n1.bin "$esp/m1n1/boot-ctxr.bin" t6000-j314s.dtb t6041-j616c.dtb t6041-j616s.dtb t8103-j274.dtb
run_check --boot-chain
expect_fail "a Stage 2 with every board's device trees" "m1n1/boot-ctxr.bin on the system ESP (/boot/efi) is not aura, linux-aurora $kver's device trees, U-Boot and /etc/m1n1.conf as Aurora's update-m1n1 builds them"
aurora_system
cp "$test_tmp/aurora-previous.bin" "$esp/m1n1/boot-ctxr.bin"
run_check --boot-chain
expect_fail "a Stage 2 from another aura m1n1" "m1n1/boot-ctxr.bin on the system ESP (/boot/efi) is not aura"
aurora_system
rm "$esp/m1n1/boot-ctxr.bin"
write_aurora_stage2 /usr/lib/asahi-boot/m1n1.bin "$esp/m1n1/boot.bin" t6041-j616c.dtb
run_check --boot-chain
expect_fail "a ctxr Mac's ESP without m1n1/boot-ctxr.bin" "the system ESP (/boot/efi) has no m1n1/boot-ctxr.bin"
aurora_system
cp "$test_tmp/aurora-previous.bin" "$esp/m1n1/boot-ctxr.bin"
OMARCHY_BOOT_CHECK_ROLLBACK_ESP=1 run_check --boot-chain
expect_pass "a snapshot restore's Aurora Stage 2"
grep -Fq "m1n1/boot-ctxr.bin and Limine on the system ESP are the ones that booted this snapshot" "$test_tmp/out" ||
  fail "a snapshot restore's Aurora Stage 2 is reported as the one that booted" "$(cat "$test_tmp/out")"
pass "Aurora's m1n1/boot-ctxr.bin is checked against the image bootchain.py builds, with only this board's device tree"

# Without the monitor-free marker bootchain.py writes m1n1/boot.bin with every
# Apple device tree, the way it does on a Mac whose Stage 1 is not a Mach-O.
aurora_system
rm "$root/usr/share/aura/monitor-free" "$esp/m1n1/boot-ctxr.bin"
write_aurora_stage2 /usr/lib/asahi-boot/m1n1.bin "$esp/m1n1/boot.bin" t6000-j314s.dtb t6041-j616c.dtb t6041-j616s.dtb t8103-j274.dtb
run_check --boot-chain
expect_pass "Aurora's m1n1/boot.bin without the monitor-free marker"
write_aurora_stage2 /usr/lib/asahi-boot/m1n1.bin "$esp/m1n1/boot.bin" t6041-j616c.dtb
run_check --boot-chain
expect_fail "Aurora's m1n1/boot.bin with only one board's device tree" "m1n1/boot.bin on the system ESP (/boot/efi) is not aura"
pass "without the monitor-free marker Aurora's Stage 2 is m1n1/boot.bin with every Apple device tree"

# The image pins M1N1 in /etc/default/update-m1n1 to a Stage 2 no package
# installs; the check follows the pin and says so.
aurora_system
printf 'M1N1=/usr/local/lib/aura/m1n1-94d8e6e4.bin\n' >"$root/etc/default/update-m1n1"
run_check --boot-chain
expect_fail "a Stage 2 from the packaged m1n1 where M1N1 is pinned" "m1n1/boot-ctxr.bin on the system ESP (/boot/efi) is not aura"
write_aurora_stage2 /usr/local/lib/aura/m1n1-94d8e6e4.bin "$esp/m1n1/boot-ctxr.bin" t6041-j616c.dtb
run_check --boot-chain
expect_pass "a Stage 2 from the m1n1 /etc/default/update-m1n1 pins"
grep -Fq "Stage 2 is built from M1N1=/usr/local/lib/aura/m1n1-94d8e6e4.bin, which /etc/default/update-m1n1 names and aura does not install" "$test_tmp/out" ||
  fail "a pinned M1N1 no package installs is reported" "$(cat "$test_tmp/out")"
printf 'M1N1=/usr/local/lib/aura/missing.bin\n' >"$root/etc/default/update-m1n1"
run_check --boot-chain
expect_fail "a pinned M1N1 that is missing" "M1N1 /usr/local/lib/aura/missing.bin does not exist"
aurora_system
printf '/usr/lib/asahi-boot/\n' >"$test_tmp/files/aura"
run_check --boot-chain
expect_fail "a default M1N1 aura does not own" "M1N1 /usr/lib/asahi-boot/m1n1.bin is not owned by aura"
pass "a pinned M1N1 is followed and reported, and a default M1N1 must be aura's"

# Trials: one update-m1n1 armed, or that this boot is running, of exactly the
# image it builds now passes; a stale, fallen-back or orphaned one does not.
aurora_system
aurora_trial armed
before=$(esp_snapshot)
run_check --boot-chain
expect_pass "an armed Stage 2 trial of the current build"
grep -Fq "a Stage 2 trial is armed: the next boot tries m1n1/boot-ctxr.bin.next, what Aurora's update-m1n1 builds now, once, and keeps m1n1/boot-ctxr.bin to fall back to" "$test_tmp/out" ||
  fail "an armed trial is reported" "$(cat "$test_tmp/out")"
[[ $(esp_snapshot) == "$before" ]] || fail "checking an armed trial changes nothing" "$(diff <(echo "$before") <(esp_snapshot))"
TEST_UNAME=6.16.0-old-ARCH OMARCHY_BOOT_CHECK_ALLOW_PENDING_REBOOT=1 run_check --boot-chain
expect_pass "an armed Stage 2 trial with the reboot pending"
grep -Fq "boot files match; running 6.16.0-old-ARCH, reboot pending" "$test_tmp/out" ||
  fail "an armed trial with the reboot pending says so" "$(cat "$test_tmp/out")"
aurora_trial spent
printf 'm1n1/boot-ctxr.bin.next\0' >"$root/proc/device-tree/chosen/aurora,trial"
run_check --boot-chain
expect_pass "this boot running the Stage 2 trial of the current build"
grep -Fq "this boot is the Stage 2 trial of m1n1/boot-ctxr.bin.next, what Aurora's update-m1n1 builds now" "$test_tmp/out" ||
  fail "a running trial is reported" "$(cat "$test_tmp/out")"
pass "an armed or running Stage 2 trial of the current build passes"

aurora_system
aurora_trial armed
cp "$test_tmp/aurora-previous.bin" "$esp/m1n1/boot-ctxr.bin.next"
run_check --boot-chain
expect_fail "an armed trial of an older build" "the armed Stage 2 trial m1n1/boot-ctxr.bin.next on the system ESP (/boot/efi) is not what Aurora's update-m1n1 builds now"
aurora_system
aurora_trial armed
rm "$esp/m1n1/boot-ctxr.bin.next"
run_check --boot-chain
expect_fail "an armed trial without its candidate" "the armed Stage 2 trial names m1n1/boot-ctxr.bin.next, which is not on the system ESP"
aurora_system
aurora_trial armed
rm "$esp/m1n1/boot-ctxr.bin.next.json"
run_check --boot-chain
expect_fail "an armed trial without its receipt" "has no receipt for it on the system ESP"
aurora_system
aurora_trial armed
rm -r "$root/var/lib/aurora-stage2/attempts"
run_check --boot-chain
expect_fail "an armed trial without its attempt record" "has no matching attempt record in /var/lib/aurora-stage2/attempts"
aurora_system
aurora_trial armed
printf 'armed\nm1n1/other.bin.next\n' >"$esp/aura-try"
run_check --boot-chain
expect_fail "aura-try arming another image" "aura-try on the system ESP (/boot/efi) arms m1n1/other.bin.next"
aurora_system
aurora_trial armed
printf 'armed\nm1n1/boot-ctxr.bin.next' >"$esp/aura-try"
run_check --boot-chain
expect_fail "an aura-try marker bootchain.py does not recognise" "aura-try on the system ESP (/boot/efi) is not a marker"
aurora_system
aurora_trial spent
run_check --boot-chain
expect_fail "a Stage 2 trial that fell back" "the Stage 2 trial of m1n1/boot-ctxr.bin.next fell back, so this Mac boots the previous m1n1/boot-ctxr.bin"
cp "$test_tmp/aurora-expected.bin" "$esp/m1n1/boot-ctxr.bin"
run_check --boot-chain
expect_pass "a fallen-back trial's leftovers beside the current Stage 2"
grep -Fq "warning: an earlier Stage 2 trial of m1n1/boot-ctxr.bin.next fell back" "$test_tmp/err" ||
  fail "a fallen-back trial's leftovers are reported" "$(cat "$test_tmp/err")"
aurora_system
aurora_trial spent
printf 'm1n1/boot-ctxr.bin.next\0' >"$root/proc/device-tree/chosen/aurora,trial"
cp "$test_tmp/aurora-previous.bin" "$esp/m1n1/boot-ctxr.bin.next"
run_check --boot-chain
expect_fail "this boot running a trial of an older build" "the running Stage 2 trial m1n1/boot-ctxr.bin.next on the system ESP (/boot/efi) is not what Aurora's update-m1n1 builds now"
# A trial disarmed by hand: the candidate stays, with no aura-try.
aurora_system
aurora_trial ""
printf 'armed\nm1n1/boot-ctxr.bin.next\n' >"$esp/aura-try.disarmed"
run_check --boot-chain
expect_fail "an orphaned trial beside a stale Stage 2" "m1n1/boot-ctxr.bin.next is there with no aura-try marker arming it, an orphaned Stage 2 trial"
cp "$test_tmp/aurora-expected.bin" "$esp/m1n1/boot-ctxr.bin"
run_check --boot-chain
expect_pass "an orphaned trial beside the current Stage 2"
grep -Fq "warning: m1n1/boot-ctxr.bin.next is on the system ESP (/boot/efi) with no aura-try marker arming it" "$test_tmp/err" ||
  fail "an orphaned trial is reported" "$(cat "$test_tmp/err")"
pass "a stale, incomplete, foreign, fallen-back or orphaned Stage 2 trial is reported"

# M1N1_UPDATE_DISABLED stops Aurora's update-m1n1 before anything, the trials'
# commit and guard included, so it fails both checks.
aurora_system
printf 'M1N1_UPDATE_DISABLED=1\n' >"$root/etc/default/update-m1n1"
run_check --boot-chain
expect_fail "Aurora's Stage 2 updates disabled, boot chain" "M1N1_UPDATE_DISABLED is set in /etc/default/update-m1n1, so Aurora's update-m1n1 neither rebuilds Stage 2 nor commits or guards its trials"
run_check
expect_fail "Aurora's Stage 2 updates disabled, full check" "M1N1_UPDATE_DISABLED is set in /etc/default/update-m1n1, so Aurora's update-m1n1"
printf 'M1N1_UPDATE_DISABLED=\n' >"$root/etc/default/update-m1n1"
run_check --boot-chain
expect_pass "an empty M1N1_UPDATE_DISABLED"
pass "M1N1_UPDATE_DISABLED fails Aurora's Stage 2 in both checks"

# What bootchain.py refuses, the check reports; a wrapper it cannot read, or
# a Stage 2 built from another kernel's device trees, fails closed.
aurora_system
printf 'apple,j999\0apple,t6041\0' >"$root/proc/device-tree/compatible"
run_check --boot-chain
expect_fail "a board with no device tree" "Aurora's update-m1n1 would not build Stage 2: selected DTBs have no apple,j999"
aurora_system
sed -i '/python3 "$AURORA_BOOTCHAIN" --check/d' "$root/usr/bin/update-m1n1"
run_check --boot-chain
expect_fail "an Aurora update-m1n1 without its preflight" "/usr/bin/update-m1n1 is Aurora's, but does not build Stage 2 the way this check reproduces it"
aurora_system
sed -i '/^export M1N1=/d' "$root/usr/bin/update-m1n1"
run_check --boot-chain
expect_fail "an Aurora update-m1n1 without an M1N1 default" "Aurora's /usr/bin/update-m1n1 has no M1N1 default this check recognises"
aurora_system
sed -i 's|^: "${SOURCE:=.*|: "${SOURCE:=$(aura-dir)}"|' "$root/usr/bin/update-m1n1"
run_check --boot-chain
expect_fail "an Aurora update-m1n1 default this check cannot read" "Aurora's /usr/bin/update-m1n1 has a SOURCE default this check does not recognise"
aurora_system
rm "$root/usr/libexec/aurora/bootchain_arch.py"
run_check --boot-chain
expect_fail "an Aurora update-m1n1 without bootchain_arch.py" "builds Stage 2 with /usr/libexec/aurora/bootchain_arch.py, which is not installed"
aurora_system
mkdir -p "$root/usr/lib/modules/6.18.0-aurora1-ARCH/dtbs"
printf 'newer kernel\n' >"$root/usr/lib/modules/6.18.0-aurora1-ARCH/vmlinuz"
printf 'linux-aurora-wip\n' >"$root/usr/lib/modules/6.18.0-aurora1-ARCH/pkgbase"
printf 'linux-aurora-wip\n' >"$root/boot/vmlinuz-linux-aurora-wip"
cp "$modules/dtbs/"*.dtb "$root/usr/lib/modules/6.18.0-aurora1-ARCH/dtbs/"
run_check --boot-chain
expect_fail "a Stage 2 from a newer kernel's device trees" "Aurora's update-m1n1 builds Stage 2 with kernel 6.18.0-aurora1-ARCH's device trees, not linux-aurora $kver's"
pass "what bootchain.py refuses is reported, and an unrecognised Aurora update-m1n1 or another kernel's device trees fail closed"

# A DTBS the configuration sets reaches bootchain.py, empty or not, and a
# record update-m1n1 has of an image it tried decides what the check advises.
aurora_system
printf 'DTBS=/usr/lib/modules/%s/dtbs/t6041-j616c.dtb\n' "$kver" >"$root/etc/default/update-m1n1"
run_check --boot-chain
expect_pass "a configured DTBS naming the kernel's own device tree"
mkdir -p "$root/etc/dtbs"
write_aurora_dtb /etc/dtbs/t6041-j616c.dtb "${aurora_compatible[*]} apple,edited"
printf 'DTBS=/etc/dtbs/t6041-j616c.dtb\n' >"$root/etc/default/update-m1n1"
run_check --boot-chain
expect_fail "a configured DTBS no installed kernel ships" "Aurora's update-m1n1 would not build Stage 2: custom DTBS have no installed DT ABI source"
printf 'DTBS=\n' >"$root/etc/default/update-m1n1"
run_check --boot-chain
expect_fail "a configured DTBS that is empty" "Aurora's update-m1n1 would not build Stage 2: DTBS config unset or empty"
aurora_system
aurora_trial armed
sha=$(sha256sum <"$test_tmp/aurora-expected.bin")
mv "$root/var/lib/aurora-stage2/attempts/${sha%% *}" "$root/var/lib/aurora-stage2/attempts/$kver"
run_check --boot-chain
expect_pass "an armed trial whose attempt record has the older, kernel-named form"
aurora_system
aurora_trial ""
run_check --boot-chain
expect_fail "an orphaned trial update-m1n1 has already tried" "update-m1n1 has already tried this image (/var/lib/aurora-stage2/attempts/${sha%% *}) and does not arm it again"
aurora_system
cp "$test_tmp/aurora-previous.bin" "$esp/m1n1/boot-ctxr.bin"
run_check --boot-chain
expect_fail "a stale Stage 2 with no trial of the current build" "as Aurora's update-m1n1 builds them; run sudo update-m1n1, then omarchy update"
aurora_system
printf 'spent\nm1n1/other.bin.next\n' >"$esp/aura-try"
run_check --boot-chain
expect_pass "a spent aura-try of another image beside the current Stage 2"
grep -Fq "warning: aura-try on the system ESP (/boot/efi) names m1n1/other.bin.next, a trial Aurora's update-m1n1 does not manage" "$test_tmp/err" ||
  fail "a spent aura-try of another image is reported" "$(cat "$test_tmp/err")"
cp "$test_tmp/aurora-previous.bin" "$esp/m1n1/boot-ctxr.bin"
run_check --boot-chain
expect_fail "a spent aura-try of another image beside a stale Stage 2" "update-m1n1 stages no trial while aura-try on the system ESP names m1n1/other.bin.next"
aurora_system
aurora_trial ""
mv "$root/var/lib/aurora-stage2/attempts/${sha%% *}" "$root/var/lib/aurora-stage2/attempts/$kver"
run_check --boot-chain
expect_fail "an orphaned trial with a kernel-named attempt record" "update-m1n1 has already tried this image (/var/lib/aurora-stage2/attempts/$kver)"
pass "a configured DTBS reaches bootchain.py, kernel-named attempt records count, and an image update-m1n1 already tried is not advised a rebuild"

# linux-aurora 7.3+ requires mesa-aurora and vulkan-aurora when Mesa/Vulkan is installed (#234).
setup_kver_system() {
  local target_kver=$1
  system linux-aurora
  local old_kver=$kver
  kver=$target_kver
  mv "$root/usr/lib/modules/$old_kver" "$root/usr/lib/modules/$kver"
  sed -i "s|$old_kver|$kver|g" "$test_tmp/files/linux-aurora" "$test_tmp/initramfs"
  modules="$root/usr/lib/modules/$kver"
  dtbs=("/usr/lib/modules/$kver/dtbs/t6000-j314s.dtb" "/usr/lib/modules/$kver/dtbs/t6020-j414s.dtb" "/usr/lib/modules/$kver/dtbs/t8103-j274.dtb")
  write_boot_bin "${dtbs[@]}"
}

setup_kver_system 7.3.0-2-2-ARCH
printf 'mesa\nvulkan-asahi\n' >>"$test_tmp/files/installed"
run_check --boot-chain
expect_fail "linux-aurora 7.3 with stock mesa and vulkan-asahi" \
  "linux-aurora 7.3.0-2-2-ARCH needs mesa-aurora and vulkan-aurora, but stock mesa vulkan-asahi is installed; swap before rebooting: sudo pacman -S --needed --ask=4 omarchy/mesa-aurora omarchy/vulkan-aurora"

setup_kver_system 7.3.0-2-2-ARCH
printf 'mesa-aurora\nvulkan-asahi\n' >>"$test_tmp/files/installed"
run_check --boot-chain
expect_fail "linux-aurora 7.3 with mesa-aurora but stock vulkan-asahi" \
  "but stock vulkan-asahi is installed"

setup_kver_system 7.3.0-2-2-ARCH
printf 'mesa-aurora\nvulkan-aurora\n' >>"$test_tmp/files/installed"
run_check --boot-chain
expect_pass "linux-aurora 7.3 with mesa-aurora and vulkan-aurora"

setup_kver_system 7.3.0-2-2-ARCH
run_check --boot-chain
expect_pass "linux-aurora 7.3 headless without Mesa or Vulkan"

setup_kver_system 7.2.11-10-1-ARCH
printf 'mesa\nvulkan-asahi\n' >>"$test_tmp/files/installed"
run_check --boot-chain
expect_pass "linux-aurora 7.2 with stock mesa and vulkan-asahi"

# PostTransaction hook warns manual pacman -Syu users, stays silent under omarchy update, and stages cleanly.
bash "$ROOT/install" "$test_tmp/mesa-stage"
[[ -x $test_tmp/mesa-stage/usr/share/libalpm/scripts/omarchy-mac-boot-mesa-check &&
   -f $test_tmp/mesa-stage/usr/share/libalpm/hooks/94-omarchy-mac-boot-mesa-check.hook ]] ||
  fail "install stages the 94 Mesa check hook and script"
grep -Fxq 'Target = vulkan-asahi-aurora' "$test_tmp/mesa-stage/usr/share/libalpm/hooks/94-omarchy-mac-boot-mesa-check.hook" ||
  fail "94 Mesa check hook watches vulkan-asahi-aurora"

mesa_hook_script=$ROOT/files/usr/share/libalpm/scripts/omarchy-mac-boot-mesa-check
mesa_root=$test_tmp/mesa-hook-root
mkdir -p "$mesa_root" "$test_tmp/mesa-bin"
cat >"$test_tmp/mesa-bin/pacman" <<'SH'
#!/bin/bash
while (($#)); do
  case $1 in
    --root|--dbpath) shift 2 ;;
    -Q)
      [[ ${2:-} == linux-aurora && -n ${TEST_AURORA_VER:-} ]] || exit 1
      echo "linux-aurora $TEST_AURORA_VER"
      exit 0
      ;;
    -Qq)
      printf '%s\n' $TEST_INSTALLED
      exit 0
      ;;
    *) shift ;;
  esac
done
SH
chmod +x "$test_tmp/mesa-bin/pacman"

TEST_AURORA_VER=7.3.0.aurora2-2 TEST_INSTALLED="linux-aurora mesa vulkan-asahi" \
  OMARCHY_MAC_BOOT_ROOT=$mesa_root PATH="$test_tmp/mesa-bin:$PATH" \
  bash "$mesa_hook_script" 2>"$test_tmp/mesa-hook.err" || fail "mesa check hook exits 0 on mismatch"
grep -Fq 'sudo pacman -S --needed --ask=4 omarchy/mesa-aurora omarchy/vulkan-aurora' "$test_tmp/mesa-hook.err" ||
  fail "mesa check hook warns on 7.3 + stock mesa" "$(cat "$test_tmp/mesa-hook.err")"

OMARCHY_UPDATE_PACMAN=1 TEST_AURORA_VER=7.3.0.aurora2-2 TEST_INSTALLED="linux-aurora mesa vulkan-asahi" \
  OMARCHY_MAC_BOOT_ROOT=$mesa_root PATH="$test_tmp/mesa-bin:$PATH" \
  bash "$mesa_hook_script" 2>"$test_tmp/mesa-hook.err" || fail "mesa check hook exits 0 during omarchy update"
[[ ! -s $test_tmp/mesa-hook.err ]] ||
  fail "mesa check hook stays quiet during omarchy update" "$(cat "$test_tmp/mesa-hook.err")"

TEST_AURORA_VER=7.3.0.aurora2-2 TEST_INSTALLED="linux-aurora mesa-aurora vulkan-aurora" \
  OMARCHY_MAC_BOOT_ROOT=$mesa_root PATH="$test_tmp/mesa-bin:$PATH" \
  bash "$mesa_hook_script" 2>"$test_tmp/mesa-hook.err" || fail "mesa check hook exits 0 when paired"
[[ ! -s $test_tmp/mesa-hook.err ]] ||
  fail "mesa check hook stays quiet once mesa-aurora/vulkan-aurora are installed"
pass "linux-aurora 7.3 boot check and pacman hook catch stock mesa/vulkan-asahi while allowing paired and headless installs"

# On an Aurora Limine Mac, the Aurora Stage 2 path exits before the stock
# check, so it must compare Limine, its menu and UKI against the system ESP.
aurora_system
mkdir -p "$root/usr/share/limine" "$esp/EFI/Linux" "$esp/EFI/BOOT" "$existing"
: >"$root/var/lib/omarchy/limine.enabled"
printf 'ESP_PATH="/boot/efi"\nENABLE_UKI=yes\n' >"$root/etc/default/limine"
printf 'UUID=r / btrfs rw,subvol=/@ 0 0\n' >"$root/etc/fstab"
printf 'LIMINE\n' >"$root/usr/share/limine/BOOTAA64.EFI"
cp "$root/usr/share/limine/BOOTAA64.EFI" "$esp/EFI/BOOT/BOOTAA64.EFI"
uki="$esp/EFI/Linux/omarchy_linux-aurora.efi"
{ cat "$modules/vmlinuz"; printf 'initrd\n'; } >"$uki"
printf '/+Omarchy\n  //linux-aurora\n    protocol: efi\n    path: boot():/EFI/Linux/omarchy_linux-aurora.efi#%s\n    cmdline: root=UUID=r rw rootflags=subvol=@ quiet\n' \
  "$(b2sum "$uki" | cut -d' ' -f1)" >"$esp/limine.conf"
rm -f "$root/boot/grub/grub.cfg"
printf '%s\0' "$partuuid" >"$root/proc/device-tree/chosen/asahi,efi-system-partition"
cp -a "$esp/." "$existing/"
esp_mismatch="is not the one on the system ESP (PARTUUID=$partuuid), which U-Boot boots"
for mode in --boot-chain ""; do
  TEST_EXISTING_MOUNT="$existing" run_check ${mode:+"$mode"}
  expect_pass "an Aurora Limine Mac whose system ESP holds the Limine files (${mode:-full check})"
  grep -Fq "running linux-aurora $kver; installed boot files match" "$test_tmp/out" ||
    fail "an Aurora Limine Mac reports the installed kernel identity (${mode:-full check})" "$(cat "$test_tmp/out")"
  grep -Fq "aurora-stage2.py plan" "$calls" ||
    fail "an Aurora Limine Mac takes the Aurora Stage 2 path (${mode:-full check})" "$(cat "$calls")"
done
rm -rf "$existing/EFI" "$existing/limine.conf"
TEST_EXISTING_MOUNT="$existing" run_check --boot-chain
expect_fail "an Aurora Limine Mac whose ESP_PATH is another ESP than the system one" "/boot/efi/EFI/BOOT/BOOTAA64.EFI $esp_mismatch"
cp -a "$esp/EFI" "$esp/limine.conf" "$existing/"
printf 'GRUB\n' >"$existing/EFI/BOOT/BOOTAA64.EFI"
TEST_EXISTING_MOUNT="$existing" run_check --boot-chain
expect_fail "an Aurora Limine Mac whose system ESP loader slot is not the checked Limine" "/boot/efi/EFI/BOOT/BOOTAA64.EFI $esp_mismatch"
TEST_EXISTING_MOUNT="$existing" run_check
expect_fail "an Aurora Limine Mac whose system ESP loader slot diverges in the full check" "/boot/efi/EFI/BOOT/BOOTAA64.EFI $esp_mismatch"
cp "$esp/EFI/BOOT/BOOTAA64.EFI" "$existing/EFI/BOOT/BOOTAA64.EFI"
printf 'older\n' >>"$existing/EFI/Linux/omarchy_linux-aurora.efi"
TEST_EXISTING_MOUNT="$existing" run_check --boot-chain
expect_fail "an Aurora Limine Mac whose system ESP holds another UKI" "/boot/efi/EFI/Linux/omarchy_linux-aurora.efi $esp_mismatch"
cp "$esp/EFI/Linux/omarchy_linux-aurora.efi" "$existing/EFI/Linux/omarchy_linux-aurora.efi"
sed -i 's/quiet$/quiet splash/' "$existing/limine.conf"
TEST_EXISTING_MOUNT="$existing" run_check --boot-chain
expect_fail "an Aurora Limine Mac whose system ESP holds another menu" "/boot/efi/limine.conf $esp_mismatch"
cp "$esp/limine.conf" "$existing/limine.conf"
cp "$test_tmp/aurora-previous.bin" "$existing/m1n1/boot-ctxr.bin"
OMARCHY_BOOT_CHECK_ROLLBACK_ESP=1 TEST_EXISTING_MOUNT="$existing" run_check --boot-chain
expect_pass "a snapshot restore on an Aurora Limine Mac whose system ESP holds the checked Limine files"
grep -Fq "m1n1/boot-ctxr.bin and Limine on the system ESP are the ones that booted this snapshot" "$test_tmp/out" ||
  fail "a snapshot restore on an Aurora Limine Mac reports the Stage 2 and Limine that booted" "$(cat "$test_tmp/out")"
printf 'GRUB\n' >"$existing/EFI/BOOT/BOOTAA64.EFI"
OMARCHY_BOOT_CHECK_ROLLBACK_ESP=1 TEST_EXISTING_MOUNT="$existing" run_check --boot-chain
expect_fail "a snapshot restore on an Aurora Limine Mac whose system ESP loader diverges" "/boot/efi/EFI/BOOT/BOOTAA64.EFI $esp_mismatch"
aurora_system
mkdir -p "$existing"
printf '%s\0' "$partuuid" >"$root/proc/device-tree/chosen/asahi,efi-system-partition"
cp -a "$esp/." "$existing/"
mkdir -p "$esp/EFI/BOOT"
printf 'ESP_PATH="/boot/efi"\nENABLE_UKI=yes\n' >"$root/etc/default/limine"
printf 'LIMINE\n' >"$esp/EFI/BOOT/BOOTAA64.EFI"
printf 'menu\n' >"$esp/limine.conf"
TEST_EXISTING_MOUNT="$existing" run_check --boot-chain
expect_pass "an Aurora GRUB Mac without limine.enabled ignores absent Limine files on the system ESP"
mkdir -p "$existing/EFI/BOOT"
printf 'GRUB\n' >"$existing/EFI/BOOT/BOOTAA64.EFI"
TEST_EXISTING_MOUNT="$existing" run_check --boot-chain
expect_pass "an Aurora GRUB Mac without limine.enabled ignores differing Limine files on the system ESP"
pass "an Aurora Limine Mac compares Limine, its menu and UKI against the system ESP"

# Matching kernels need no redundant sha256sum pass after cmp -s, and an
# initramfs listing that already proves sd-encrypt skips lsinitcpio -a.
system linux-aurora
mkdir -p "$root/etc" "$root/var/lib/omarchy/mac-first-boot" "$root/boot/omarchy"
printf '/dev/mapper/root / btrfs subvol=@ 0 0\n' >"$root/etc/fstab"
printf 'root UUID=0422663f-9969-4953-900f-b342703b7e84 none luks\n' >"$root/etc/crypttab"
printf 'linux /vmlinuz-linux-aurora root=/dev/mapper/root rd.luks.name=0422663f-9969-4953-900f-b342703b7e84=root rd.luks.key=0422663f-9969-4953-900f-b342703b7e84=/omarchy/luks-key:UUID=b\ninitrd /initramfs-linux-aurora.img\n' >"$root/boot/grub/grub.cfg"
: >"$root/var/lib/omarchy/mac-first-boot/pending"
printf 'usr/lib/modules/%s/kernel/drivers/gpu/drm/apple/appledrm.ko.zst\nusr/bin/init\nusr/bin/systemd-cryptsetup\nusr/lib/systemd/system-generators/systemd-cryptsetup-generator\n' "$kver" >"$test_tmp/initramfs"
printf '==> Image: initramfs\n==> Early hook run order:\n  asahi\n' >"$test_tmp/initramfs.analyze"
run_check linux-aurora
expect_pass "an encrypted root with cached systemd-cryptsetup entries"
! grep -Fq 'sudo:sha256sum ' "$calls" ||
  fail "identical vmlinuz files are not hashed with sha256sum after cmp -s" "$(cat "$calls")"
(( $(grep -Fc 'sudo:lsinitcpio -l ' "$calls") == 1 )) ||
  fail "the initramfs is listed once with lsinitcpio -l" "$(cat "$calls")"
! grep -Fq 'sudo:lsinitcpio -a ' "$calls" ||
  fail "lsinitcpio -a is skipped when cached listing proves systemd sd-encrypt" "$(cat "$calls")"

printf 'usr/lib/modules/%s/kernel/drivers/gpu/drm/apple/appledrm.ko.zst\nusr/lib/initcpio/hooks/sd-encrypt\n' "$kver" >"$test_tmp/initramfs"
run_check linux-aurora
expect_pass "an encrypted root with cached hooks/sd-encrypt entry"
! grep -Fq 'sudo:lsinitcpio -a ' "$calls" ||
  fail "lsinitcpio -a is skipped when cached listing proves hooks/sd-encrypt" "$(cat "$calls")"

printf 'usr/lib/modules/%s/kernel/drivers/gpu/drm/apple/appledrm.ko.zst\nusr/bin/init\n' "$kver" >"$test_tmp/initramfs"
printf 'HOOKS="base systemd autodetect block sd-encrypt filesystems fsck"\n' >"$test_tmp/initramfs.analyze"
run_check linux-aurora
expect_pass "an encrypted root whose sd-encrypt is only reported by lsinitcpio -a"
grep -Fq 'sudo:lsinitcpio -a ' "$calls" ||
  fail "lsinitcpio -a runs as fallback when cached listing does not prove sd-encrypt" "$(cat "$calls")"

printf 'usr/lib/modules/%s/kernel/drivers/gpu/drm/apple/appledrm.ko.zst\nusr/bin/systemd-cryptsetup\n' "$kver" >"$test_tmp/initramfs"
printf 'HOOKS="base systemd autodetect block filesystems fsck"\n' >"$test_tmp/initramfs.analyze"
run_check linux-aurora
expect_fail "an encrypted root with only systemd-cryptsetup and no sd-encrypt in lsinitcpio -a" "/boot/initramfs-linux-aurora.img does not contain sd-encrypt"
grep -Fq 'sudo:lsinitcpio -a ' "$calls" ||
  fail "lsinitcpio -a fallback runs before failing on incomplete systemd-cryptsetup entries" "$(cat "$calls")"

printf 'usr/lib/modules/%s/kernel/drivers/gpu/drm/apple/appledrm.ko.zst\nusr/bin/init\n' "$kver" >"$test_tmp/initramfs"
printf 'HOOKS="base systemd autodetect block sd-encrypt filesystems fsck"\n' >"$test_tmp/initramfs.analyze"
TEST_LSINITCPIO_ANALYZE_FAIL=1 run_check linux-aurora
expect_fail "an encrypted root when lsinitcpio -a fails and listing lacks sd-encrypt proof" "/boot/initramfs-linux-aurora.img does not contain sd-encrypt"
grep -Fq 'sudo:lsinitcpio -a ' "$calls" ||
  fail "lsinitcpio -a runs before failing when listing lacks sd-encrypt proof" "$(cat "$calls")"

printf 'usr/lib/modules/%s/kernel/drivers/gpu/drm/apple/appledrm.ko.zst\nusr/bin/systemd-cryptsetup\nusr/lib/systemd/system-generators/systemd-cryptsetup-generator\n' "$kver" >"$test_tmp/initramfs"
TEST_LSINITCPIO_ANALYZE_FAIL=1 run_check linux-aurora
expect_pass "an encrypted root when lsinitcpio -a would fail but listing proves sd-encrypt"
! grep -Fq 'sudo:lsinitcpio -a ' "$calls" ||
  fail "lsinitcpio -a is not called when cached listing proves sd-encrypt" "$(cat "$calls")"
pass "boot check skips redundant vmlinuz sha256sum and lsinitcpio -a while preserving the lsinitcpio -a fallback"

# limine_on_system_esp short-circuits when the checked ESP_PATH file and the
# system ESP mount resolve to the same inode, while still comparing distinct
# files byte-for-byte.
limine_system /boot/efi 'UUID=r / btrfs rw,subvol=/@ 0 0' 'root=UUID=r rw rootflags=subvol=@ quiet'
TEST_MOUNT_HARDLINK=1 run_check
expect_pass "a Limine Mac whose system ESP bind shares inodes with ESP_PATH"
! grep -Fq "sudo:cmp -s $esp/EFI/Linux/omarchy_linux-asahi.efi " "$calls" ||
  fail "limine_on_system_esp skips cmp -s when ESP_PATH and system ESP share an inode" "$(cat "$calls")"
! grep -Fq "sudo:cmp -s $esp/limine.conf " "$calls" ||
  fail "limine_on_system_esp skips cmp -s on limine.conf when inodes match" "$(cat "$calls")"

limine_on_system_esp
TEST_EXISTING_MOUNT="$existing" run_check
expect_pass "a Limine Mac whose system ESP has distinct inodes still compares files"
grep -Fq "sudo:cmp -s $esp/EFI/Linux/omarchy_linux-asahi.efi " "$calls" ||
  fail "limine_on_system_esp runs cmp -s when ESP_PATH and system ESP are distinct inodes" "$(cat "$calls")"
printf 'different\n' >>"$existing/EFI/Linux/omarchy_linux-asahi.efi"
TEST_EXISTING_MOUNT="$existing" run_check
expect_fail "distinct inodes with different UKI bytes still fail" "/boot/efi/EFI/Linux/omarchy_linux-asahi.efi is not the one on the system ESP"
pass "limine_on_system_esp short-circuits same-inode comparisons and compares distinct files"

# Non-US keyboard layout check extracts only etc/vconsole.conf from a real
# concatenated initramfs (early uncompressed cpio + gzipped main cpio) and
# verifies loader/keymap/XKB files from the cached lsinitcpio -l listing
# without unpacking the full archive with lsinitcpio -x.
if command -v bsdtar >/dev/null 2>&1; then
  build_concat_initramfs() {
    local out=$1 vconsole_body=$2
    local stage=$test_tmp/concat-stage
    rm -rf "$stage"
    mkdir -p "$stage/early/usr/share/kbd/keymaps/i386/qwerty" \
      "$stage/main/etc" "$stage/main/usr/lib/systemd" "$stage/main/usr/bin" \
      "$stage/main/usr/share/X11/xkb/symbols"
    printf 'fake keymap\n' >"$stage/early/usr/share/kbd/keymaps/i386/qwerty/dk-latin1.map.gz"
    printf '%s\n' "$vconsole_body" >"$stage/main/etc/vconsole.conf"
    : >"$stage/main/usr/lib/systemd/systemd-vconsole-setup"
    : >"$stage/main/usr/bin/loadkeys"
    : >"$stage/main/usr/bin/plymouthd"
    : >"$stage/main/usr/share/X11/xkb/symbols/dk"
    bsdtar -cf "$stage/early.cpio" --format=newc -C "$stage/early" .
    bsdtar -czf "$stage/main.cpio.gz" --format=newc -C "$stage/main" .
    {
      cat "$stage/early.cpio"
      printf '\0\0\0\0\0\0\0\0'
      cat "$stage/main.cpio.gz"
    } >"$out"
  }

  system linux-aurora
  mkdir -p "$root/etc" "$root/var/lib/omarchy/mac-first-boot" "$root/boot/omarchy"
  printf '/dev/mapper/root / btrfs subvol=@ 0 0\n' >"$root/etc/fstab"
  printf 'root UUID=0422663f-9969-4953-900f-b342703b7e84 none luks\n' >"$root/etc/crypttab"
  printf 'linux /vmlinuz-linux-aurora root=/dev/mapper/root rd.luks.name=0422663f-9969-4953-900f-b342703b7e84=root rd.luks.key=0422663f-9969-4953-900f-b342703b7e84=/omarchy/luks-key:UUID=b\ninitrd /initramfs-linux-aurora.img\n' >"$root/boot/grub/grub.cfg"
  : >"$root/var/lib/omarchy/mac-first-boot/pending"
  printf '# host layout\nKEYMAP="dk-latin1" # comment\nXKBLAYOUT='\''dk'\''\nXKBMODEL=pc105\nFONT=ter-132n\n' >"$root/etc/vconsole.conf"
  build_concat_initramfs "$root/boot/initramfs-linux-aurora.img" $'KEYMAP=dk-latin1\nXKBLAYOUT=dk\nXKBMODEL=pc105'
  printf '%s\n' \
    "usr/lib/modules/$kver/kernel/drivers/gpu/drm/apple/appledrm.ko.zst" \
    "usr/bin/systemd-cryptsetup" \
    "usr/lib/systemd/system-generators/systemd-cryptsetup-generator" \
    "etc/vconsole.conf" \
    "usr/lib/systemd/systemd-vconsole-setup" \
    "usr/bin/loadkeys" \
    "usr/bin/plymouthd" \
    "usr/share/kbd/keymaps/i386/qwerty/dk-latin1.map.gz" \
    "usr/share/X11/xkb/symbols/dk" >"$test_tmp/initramfs"
  run_check linux-aurora
  expect_pass "a concatenated initramfs with Danish layout checked without lsinitcpio -x"
  ! grep -Fq 'sudo:lsinitcpio -x ' "$calls" ||
    fail "lsinitcpio -x is skipped when etc/vconsole.conf is extracted directly" "$(cat "$calls")"

  grep -v 'dk-latin1\.map\.gz$' "$test_tmp/initramfs" >"$test_tmp/initramfs.nokm"
  mv "$test_tmp/initramfs.nokm" "$test_tmp/initramfs"
  run_check linux-aurora
  expect_fail "a concatenated initramfs missing its keymap in the cached listing" "missing the dk-latin1 keymap"
  ! grep -Fq 'sudo:lsinitcpio -x ' "$calls" ||
    fail "missing keymap is caught from the cached listing without lsinitcpio -x" "$(cat "$calls")"

  printf 'usr/share/kbd/keymaps/i386/qwerty/dk-latin1.map.gz\n' >>"$test_tmp/initramfs"
  build_concat_initramfs "$root/boot/initramfs-linux-aurora.img" $'KEYMAP=us\nXKBLAYOUT=us'
  run_check linux-aurora
  expect_fail "a concatenated initramfs carrying stale vconsole.conf" "does not carry the keyboard layout of /etc/vconsole.conf"
  ! grep -Fq 'sudo:lsinitcpio -x ' "$calls" ||
    fail "stale vconsole.conf is caught without lsinitcpio -x" "$(cat "$calls")"

  # Fallback: a non-archive initramfs falls back to lsinitcpio -x.
  printf 'not a cpio\n' >"$root/boot/initramfs-linux-aurora.img"
  fallback_tree=$test_tmp/fallback-initrd
  rm -rf "$fallback_tree"
  mkdir -p "$fallback_tree/etc" "$fallback_tree/usr/lib/systemd" "$fallback_tree/usr/bin" \
    "$fallback_tree/usr/share/kbd/keymaps/i386/qwerty" "$fallback_tree/usr/share/X11/xkb/symbols"
  printf 'KEYMAP=dk-latin1\nXKBLAYOUT=dk\nXKBMODEL=pc105\n' >"$fallback_tree/etc/vconsole.conf"
  : >"$fallback_tree/usr/lib/systemd/systemd-vconsole-setup"
  : >"$fallback_tree/usr/bin/loadkeys"
  : >"$fallback_tree/usr/bin/plymouthd"
  : >"$fallback_tree/usr/share/kbd/keymaps/i386/qwerty/dk-latin1.map.gz"
  : >"$fallback_tree/usr/share/X11/xkb/symbols/dk"
  TEST_INITRD_TREE="$fallback_tree" run_check linux-aurora
  expect_pass "a non-archive initramfs falls back to lsinitcpio -x"
  grep -Fq 'sudo:lsinitcpio -x ' "$calls" ||
    fail "lsinitcpio -x runs as fallback when direct vconsole extraction fails" "$(cat "$calls")"

  # Symlinked etc/vconsole.conf in the cpio archive falls back to lsinitcpio -x
  # so the symlink target inside the image is resolved.
  sym_stage=$test_tmp/symlink-stage
  rm -rf "$sym_stage"
  mkdir -p "$sym_stage/etc"
  printf 'KEYMAP=dk-latin1\nXKBLAYOUT=dk\nXKBMODEL=pc105\n' >"$sym_stage/etc/vconsole.target"
  ln -s vconsole.target "$sym_stage/etc/vconsole.conf"
  bsdtar -cf "$root/boot/initramfs-linux-aurora.img" --format=newc -C "$sym_stage" .
  TEST_INITRD_TREE="$fallback_tree" run_check linux-aurora
  expect_pass "a symlinked etc/vconsole.conf in the cpio falls back to lsinitcpio -x"
  grep -Fq 'sudo:lsinitcpio -x ' "$calls" ||
    fail "lsinitcpio -x runs as fallback for symlinked etc/vconsole.conf" "$(cat "$calls")"
  pass "non-US keyboard layout check avoids lsinitcpio -x on real initramfs archives and keeps the fallback"
fi

# boot-image-layout.sh parses vconsole.conf in Bash without executing shell code.
(
  # shellcheck source=../lib/boot-image-layout.sh
  source "$ROOT/lib/boot-image-layout.sh"
  vc=$test_tmp/vconsole-parse.conf
  printf 'KEYMAP=$(touch %s/should-not-exist)\nXKBLAYOUT="dk"\n' "$test_tmp" >"$vc"
  [[ $(vconsole_value KEYMAP "$vc") == "\$(touch $test_tmp/should-not-exist)" ]] || exit 1
  [[ ! -e $test_tmp/should-not-exist ]] || exit 1
  [[ $(vconsole_value XKBLAYOUT "$vc") == "dk" ]] || exit 1
  printf 'KEYMAP=dk-latin1 # see #123\nXKBLAYOUT=ru\t# upstream #6229\n' >"$vc"
  [[ $(vconsole_value KEYMAP "$vc") == "dk-latin1" ]] || exit 1
  [[ $(vconsole_value XKBLAYOUT "$vc") == "ru" ]] || exit 1
  ! vconsole_layout_carried "$vc" || exit 1
) || fail "boot-image-layout.sh parses vconsole.conf safely without shell execution"
pass "boot-image-layout.sh parses vconsole.conf in pure Bash without spawning subshells"

# Encrypted root UUID checks probe "$(path /dev/mapper/root)" under
# OMARCHY_BOOT_CHECK_ROOT rather than the host's /dev/mapper/root.
limine_system /boot/efi '/dev/mapper/root / btrfs rw,subvol=/@ 0 0' \
  'root=UUID=r rw rootflags=subvol=@ rd.luks.name=0422663f-9969-4953-900f-b342703b7e84=root quiet'
mkdir -p "$root/var/lib/omarchy/mac-first-boot"
: >"$root/var/lib/omarchy/mac-first-boot/pending"
printf 'root UUID=0422663f-9969-4953-900f-b342703b7e84 none luks\n' >"$root/etc/crypttab"
printf 'usr/lib/modules/%s/kernel/drivers/gpu/drm/apple/appledrm.ko.zst\nusr/bin/systemd-cryptsetup\nusr/lib/systemd/system-generators/systemd-cryptsetup-generator\n' "$kver" >"$test_tmp/initramfs"
run_check --boot-chain
expect_pass "an encrypted Limine Mac probes OMARCHY_BOOT_CHECK_ROOT/dev/mapper/root"
grep -Fq "sudo:blkid -o value -s UUID $root/dev/mapper/root" "$calls" ||
  fail "Limine boot check passes OMARCHY_BOOT_CHECK_ROOT/dev/mapper/root to blkid" "$(cat "$calls")"
sed -i 's/root=UUID=r/root=UUID=wrong/' "$esp/limine.conf"
run_check --boot-chain
expect_fail "a Limine entry naming another root UUID fails against the prefixed blkid probe" "does not name the filesystem on /dev/mapper/root"

system linux-aurora
mkdir -p "$root/etc" "$root/var/lib/omarchy/mac-first-boot" "$root/boot/omarchy"
printf '/dev/mapper/root / btrfs subvol=@ 0 0\n' >"$root/etc/fstab"
printf 'root UUID=0422663f-9969-4953-900f-b342703b7e84 none luks\n' >"$root/etc/crypttab"
printf 'linux /vmlinuz-linux-aurora root=UUID=r rd.luks.name=0422663f-9969-4953-900f-b342703b7e84=root rd.luks.key=0422663f-9969-4953-900f-b342703b7e84=/omarchy/luks-key:UUID=b\ninitrd /initramfs-linux-aurora.img\n' >"$root/boot/grub/grub.cfg"
: >"$root/var/lib/omarchy/mac-first-boot/pending"
printf 'usr/lib/modules/%s/kernel/drivers/gpu/drm/apple/appledrm.ko.zst\nusr/bin/systemd-cryptsetup\nusr/lib/systemd/system-generators/systemd-cryptsetup-generator\n' "$kver" >"$test_tmp/initramfs"
run_check linux-aurora
expect_pass "an encrypted GRUB Mac probes OMARCHY_BOOT_CHECK_ROOT/dev/mapper/root"
grep -Fq "sudo:blkid -o value -s UUID $root/dev/mapper/root" "$calls" ||
  fail "GRUB boot check passes OMARCHY_BOOT_CHECK_ROOT/dev/mapper/root to blkid" "$(cat "$calls")"
sed -i 's/root=UUID=r/root=UUID=wrong/' "$root/boot/grub/grub.cfg"
run_check linux-aurora
expect_fail "a GRUB entry naming another root UUID fails against the prefixed blkid probe" "does not name the filesystem on /dev/mapper/root"
pass "encrypted root UUID checks probe OMARCHY_BOOT_CHECK_ROOT/dev/mapper/root"
