#!/bin/bash

set -euo pipefail

ROOT=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
SCRIPT=$ROOT/files/usr/lib/omarchy/initcpio/omarchy-mac-encrypt
KEYDEV_DROPIN=$ROOT/files/usr/lib/omarchy/initcpio/omarchy-mac-encrypt-keydev.conf
BOOT_UUID=4f4d5801-424f-4f54-8000-000000000001
MAIN_ESP=686cac40-333f-40fb-8330-31b3f7d1a5ff
MAIN_BOOT=0ad12062-c43f-4bc4-b7c5-0b9f3c131d01
DEV_ESP=821ede84-db0d-4bfc-b54b-8a5a4ca362d0
DEV_BOOT=8c35d14d-2f04-4079-88cf-8ddd0469a6e9
LUKS=66666666-7777-4888-9999-aaaaaaaaaaaa

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
w=$tmp/world

fail() {
  echo "not ok - $1" >&2
  [[ ! -f $w/out ]] || sed 's/^/    out: /' "$w/out" >&2
  exit 1
}
pass() { echo "ok - $1"; }

stubs=$tmp/stubs
mkdir -p "$stubs"
cat >"$stubs/blkid" <<'STUB'
#!/bin/bash
tab=$WORLD/blkid.tab tag="" dev="" mode="" filter=""
while (( $# )); do
  case $1 in
    -c) shift ;;
    -o) mode=$2; shift ;;
    -s) tag=$2; shift ;;
    -t) filter=$2; shift ;;
    *) dev=$1 ;;
  esac
  shift
done
if [[ -n $filter ]]; then
  key=${filter%%=*} value=${filter#*=}
  while read -r d type uuid partuuid; do
    [[ $key == UUID && ${uuid,,} == "${value,,}" ]] && echo "$d"
    [[ $key == PARTUUID && $partuuid == "${value,,}" ]] && echo "$d"
  done <"$tab"
  exit 0
fi
while read -r d type uuid partuuid; do
  [[ $d == "$dev" ]] || continue
  case $tag in
    TYPE) value=$type ;;
    UUID) value=$uuid ;;
    PARTUUID) value=$partuuid ;;
  esac
  [[ $value == - ]] || echo "$value"
  exit 0
done <"$tab"
exit 2
STUB
cat >"$stubs/findmnt" <<'STUB'
#!/bin/bash
[[ " $* " == *" SOURCE "* && -f $WORLD/boot-source ]] || exit 1
cat "$WORLD/boot-source"
STUB
printf '#!/bin/bash\nexit 1\n' >"$stubs/plymouth"
chmod +x "$stubs"/*

new_world() {
  local n part uuid
  local -a uuids=("" "" "" "" "" "$MAIN_ESP" "$MAIN_BOOT" cd99b5d0-c74b-4209-baee-9158f2dddb0f
    e1c1a8f0-8d64-4b5e-9a57-5a1c2b3d4e5f "$DEV_ESP" "$DEV_BOOT" 3a826483-1b18-45ab-b90c-adab7506c00c)
  rm -rf "$w"
  mkdir -p "$w/sys/devices/nvme0n1" "$w/sys/class/block" "$w/dev" "$w/boot/omarchy" "$w/root/etc/default"
  : >"$w/blkid.tab"
  for n in 5 6 7 8 9 10 11; do
    part=$w/sys/devices/nvme0n1/nvme0n1p$n
    uuid=${uuids[n]}
    mkdir -p "$part"
    echo "$n" >"$part/partition"
    echo $((n * 1000000)) >"$part/start"
    printf 'MAJOR=259\nMINOR=%s\nDEVNAME=nvme0n1p%s\nDEVTYPE=partition\nPARTN=%s\nPARTUUID=%s\n' \
      "$n" "$n" "$n" "$uuid" >"$part/uevent"
    ln -s "../../devices/nvme0n1/nvme0n1p$n" "$w/sys/class/block/nvme0n1p$n"
    : >"$w/dev/nvme0n1p$n"
    case $n in
      5 | 9) echo "$w/dev/nvme0n1p$n vfat 4F4D-5801 $uuid" >>"$w/blkid.tab" ;;
      6 | 10) echo "$w/dev/nvme0n1p$n ext4 $BOOT_UUID $uuid" >>"$w/blkid.tab" ;;
      *) echo "$w/dev/nvme0n1p$n btrfs 4f4d5801-524f-4f54-8000-000000000001 $uuid" >>"$w/blkid.tab" ;;
    esac
  done
  printf '%s\0' "$DEV_ESP" >"$w/esp-partuuid"
  rm -f "$w/boot-source" "$w/failed" "$w/out"
}

keydev() {
  WORLD=$w PATH="$stubs:$PATH" \
    OMARCHY_MAC_ENCRYPT_SYSFS_BLOCK=$w/sys/class/block OMARCHY_MAC_ENCRYPT_DEV_DIR=$w/dev \
    OMARCHY_MAC_ENCRYPT_DEVICE_TREE_ESP=$w/esp-partuuid \
    OMARCHY_MAC_ENCRYPT_FAILED_FILE=$w/failed OMARCHY_MAC_ENCRYPT_CONSOLE=$w/console \
    bash -c 'source "$1"; BOOT_DEV=$2; BOOT_MNT=$3; omarchy_mac_encrypt_boot_keydev; printf "%s\n" "$BOOT_KEYDEV"' \
    bash "$SCRIPT" "${1:-}" "$w/boot" >"$w/out" 2>&1
}

refused() {
  local why=$1 said=$2
  shift 2
  if keydev "$@"; then fail "$why: refused"; fi
  grep -Fq "$said" "$w/out" || fail "$why: says '$said'"
  grep -Fq "$said" "$w/failed" || fail "$why: the failure marker says why, for the installed system to show"
  ! grep -q 'PARTUUID=' <(tail -n 1 "$w/out") || fail "$why: names no key device"
}

! grep -Fq 'luks-key:UUID=' "$SCRIPT" || fail "the hook never names the shared Boot UUID as the key device"
grep -Fq '"rd.luks.key=${uuid}=/omarchy/luks-key:$BOOT_KEYDEV"' "$SCRIPT" ||
  fail "the hook's rd.luks.key= names BOOT_KEYDEV"
grep -Fq 'PARTUUID=<Boot>' "$KEYDEV_DROPIN" && grep -Fxq 'After=omarchy-mac-encrypt.service' "$KEYDEV_DROPIN" ||
  fail "the keydev mount drop-in still orders after the unit"
pass "the hook's key device is BOOT_KEYDEV, never UUID=<shared Boot>"

new_world
keydev "$w/dev/nvme0n1p10" || fail "Dev's own Boot partition is named"
[[ $(tail -n 1 "$w/out") == "PARTUUID=$DEV_BOOT" ]] || fail "the key device is Dev's Boot PARTUUID"
pass "KEYDEV-1: Dev's boot names Dev's Boot partition by PARTUUID"

new_world
sed -i "s/^PARTUUID=.*/PARTUUID=${DEV_BOOT^^}/" "$w/sys/devices/nvme0n1/nvme0n1p10/uevent"
printf '%s\0' "${DEV_ESP^^}" >"$w/esp-partuuid"
keydev "$w/dev/nvme0n1p10" && [[ $(tail -n 1 "$w/out") == "PARTUUID=$DEV_BOOT" ]] ||
  fail "an upper-case PARTUUID is named in lower case"
pass "PARTUUIDs compare and are written in lower case"

new_world
printf '%s\0' "$MAIN_ESP" >"$w/esp-partuuid"
keydev "$w/dev/nvme0n1p6" && [[ $(tail -n 1 "$w/out") == "PARTUUID=$MAIN_BOOT" ]] ||
  fail "main's boot names main's Boot partition"
pass "main Omarchy's boot names its own Boot partition"

new_world
refused "Dev booted, main's Boot" "does not follow the ESP this Mac booted" "$w/dev/nvme0n1p6"
new_world
printf '%s\0' "$MAIN_ESP" >"$w/esp-partuuid"
refused "main booted, Dev's Boot" "does not follow the ESP this Mac booted" "$w/dev/nvme0n1p10"
new_world
echo "$w/dev/nvme0n1p6" >"$w/boot-source"
refused "the pre-slot-fix mount picked main's Boot" "does not follow the ESP this Mac booted"
new_world
echo "$w/dev/nvme0n1p6" >"$w/boot-source"
refused "BOOT_DEV and the mount disagree" "is $w/dev/nvme0n1p6, not $w/dev/nvme0n1p10" "$w/dev/nvme0n1p10"
pass "a Boot partition that does not follow the booted ESP is never named"

new_world
echo "$w/dev/nvme0n1p10" >"$w/boot-source"
keydev && [[ $(tail -n 1 "$w/out") == "PARTUUID=$DEV_BOOT" ]] ||
  fail "without BOOT_DEV the partition mounted at the Boot mount point is named once proven"
pass "without BOOT_DEV (before the slot fix) the mounted Boot partition is named once proven"

new_world
refused "nothing mounted, no BOOT_DEV" "cannot tell which partition is this boot's Boot partition"
new_world
sed -i "s|^\($w/dev/nvme0n1p10\) ext4 $BOOT_UUID|\1 ext4 0ad12062-0000-4000-8000-000000000000|" "$w/blkid.tab"
refused "a re-UUID'd ext4" "is not the image's ext4 Boot partition" "$w/dev/nvme0n1p10"
new_world
sed -i "s|^\($w/dev/nvme0n1p10\) ext4|\1 vfat|" "$w/blkid.tab"
refused "not ext4" "is not the image's ext4 Boot partition" "$w/dev/nvme0n1p10"
new_world
sed -i '/^PARTUUID=/d' "$w/sys/devices/nvme0n1/nvme0n1p10/uevent"
sed -i "s|^\($w/dev/nvme0n1p10 ext4 $BOOT_UUID\) .*|\1 -|" "$w/blkid.tab"
refused "no PARTUUID (MBR or unpartitioned)" "has no GPT PARTUUID" "$w/dev/nvme0n1p10"
new_world
sed -i "s/^PARTUUID=.*/PARTUUID=$DEV_BOOT/" "$w/sys/devices/nvme0n1/nvme0n1p6/uevent"
refused "a duplicated PARTUUID (a cloned disk)" "2 partitions carry the Boot partition's PARTUUID" "$w/dev/nvme0n1p10"
pass "only an image ext4 Boot partition with one GPT PARTUUID is named"

new_world
for n in 5 6 7 8 9 10 11; do sed -i '/^PARTUUID=/d' "$w/sys/devices/nvme0n1/nvme0n1p$n/uevent"; done
keydev "$w/dev/nvme0n1p10" && [[ $(tail -n 1 "$w/out") == "PARTUUID=$DEV_BOOT" ]] ||
  fail "blkid finds the booted ESP and the Boot partition when no uevent has PARTUUID="
new_world
sed -i "s/^PARTUUID=.*/PARTUUID=00000000-0000-4000-8000-0000000000ff/" "$w/sys/devices/nvme0n1/nvme0n1p9/uevent"
refused "no partition carries the booted ESP's PARTUUID" "0 partitions carry the device tree's ESP PARTUUID" "$w/dev/nvme0n1p10"
new_world
sed -i '/^PARTUUID=/d' "$w/sys/devices/nvme0n1/nvme0n1p10/uevent"
keydev "$w/dev/nvme0n1p10" && [[ $(tail -n 1 "$w/out") == "PARTUUID=$DEV_BOOT" ]] ||
  fail "blkid supplies the PARTUUID the uevent lacks"
pass "UEVENT-1: blkid supplies a missing uevent PARTUUID; an unfindable booted ESP is refused"

new_world
printf 'not-a-partuuid\0' >"$w/esp-partuuid"
refused "a malformed device-tree ESP and two Boot partitions" "2 partitions carry the image's Boot UUID" "$w/dev/nvme0n1p10"
new_world
printf 'not-a-partuuid\0' >"$w/esp-partuuid"
sed -i "\|^$w/dev/nvme0n1p6 |d" "$w/blkid.tab"
keydev "$w/dev/nvme0n1p10" && [[ $(tail -n 1 "$w/out") == "PARTUUID=$DEV_BOOT" ]] ||
  fail "a Stage 2 that names no PARTUUID still names a single install's Boot partition"
new_world
sed -i "s/^PARTUUID=.*/PARTUUID=$DEV_ESP/" "$w/sys/devices/nvme0n1/nvme0n1p5/uevent"
refused "two partitions with the booted ESP's PARTUUID" "2 partitions carry the device tree's ESP PARTUUID" "$w/dev/nvme0n1p10"
new_world
echo 9500000 >"$w/sys/devices/nvme0n1/nvme0n1p11/start"
refused "the root sits between Dev's ESP and Boot" "does not follow the ESP this Mac booted" "$w/dev/nvme0n1p10"
pass "the device tree's ESP must be one partition and the Boot partition the next one after it"

new_world
rm "$w/esp-partuuid"
refused "no device-tree ESP and two Boot partitions" "2 partitions carry the image's Boot UUID" "$w/dev/nvme0n1p10"
new_world
rm "$w/esp-partuuid"
sed -i "\|^$w/dev/nvme0n1p6 |d" "$w/blkid.tab"
keydev "$w/dev/nvme0n1p10" && [[ $(tail -n 1 "$w/out") == "PARTUUID=$DEV_BOOT" ]] ||
  fail "a VM's only Boot partition is named"
pass "without a device-tree ESP only a sole Boot partition is named"

new_world
printf 'GRUB_CMDLINE_LINUX="quiet rd.luks.key=%s=/omarchy/luks-key:UUID=%s"\n' "$LUKS" "$BOOT_UUID" \
  >"$w/root/etc/default/grub"
WORLD=$w PATH="$stubs:$PATH" OMARCHY_MAC_ENCRYPT_SYSFS_BLOCK=$w/sys/class/block OMARCHY_MAC_ENCRYPT_DEV_DIR=$w/dev \
  OMARCHY_MAC_ENCRYPT_DEVICE_TREE_ESP=$w/esp-partuuid OMARCHY_MAC_ENCRYPT_FAILED_FILE=$w/failed \
  bash -c 'source "$1"; BOOT_DEV=$2; BOOT_MNT=$3; ROOT_MNT=$4; omarchy_mac_encrypt_set_grub_cmdline "$5"' \
  bash "$SCRIPT" "$w/dev/nvme0n1p10" "$w/boot" "$w/root" "$LUKS" >"$w/out" 2>&1 ||
  fail "set_grub_cmdline writes Dev's command line"
grep -Fq "rd.luks.key=$LUKS=/omarchy/luks-key:PARTUUID=$DEV_BOOT" "$w/root/etc/default/grub" &&
  ! grep -Fq ":UUID=$BOOT_UUID" "$w/root/etc/default/grub" &&
  [[ $(grep -o 'rd\.luks\.key=' "$w/root/etc/default/grub" | wc -l) == 1 ]] ||
  fail "KEYDEV-1: /etc/default/grub has :PARTUUID=\$DEV_BOOT and never :UUID=\$BOOT_UUID: $(cat "$w/root/etc/default/grub")"
pass "KEYDEV-1: the GRUB defaults (and so Limine's command line) name Dev's Boot PARTUUID, not the shared UUID"

new_world
printf 'GRUB_CMDLINE_LINUX="quiet"\n' >"$w/root/etc/default/grub"
grub_before=$(cat "$w/root/etc/default/grub")
if WORLD=$w PATH="$stubs:$PATH" OMARCHY_MAC_ENCRYPT_SYSFS_BLOCK=$w/sys/class/block OMARCHY_MAC_ENCRYPT_DEV_DIR=$w/dev \
  OMARCHY_MAC_ENCRYPT_DEVICE_TREE_ESP=$w/esp-partuuid OMARCHY_MAC_ENCRYPT_FAILED_FILE=$w/failed \
  bash -c 'source "$1"; BOOT_DEV=$2; BOOT_MNT=$3; ROOT_MNT=$4; omarchy_mac_encrypt_set_grub_cmdline "$5"' \
  bash "$SCRIPT" "$w/dev/nvme0n1p6" "$w/boot" "$w/root" "$LUKS" >"$w/out" 2>&1; then
  fail "set_grub_cmdline refuses main's Boot on Dev's boot"
fi
[[ $(cat "$w/root/etc/default/grub") == "$grub_before" ]] || fail "a refused key device leaves GRUB's defaults alone"
pass "set_grub_cmdline never writes an unproven key device"

for fn in omarchy_mac_encrypt_start omarchy_mac_encrypt_ensure_key omarchy_mac_encrypt_require_key; do
  new_world
  if WORLD=$w PATH="$stubs:$PATH" OMARCHY_MAC_ENCRYPT_SYSFS_BLOCK=$w/sys/class/block OMARCHY_MAC_ENCRYPT_DEV_DIR=$w/dev \
    OMARCHY_MAC_ENCRYPT_DEVICE_TREE_ESP=$w/esp-partuuid OMARCHY_MAC_ENCRYPT_FAILED_FILE=$w/failed \
    bash -c 'source "$1"; set -euo pipefail; BOOT_DEV=$2; BOOT_MNT=$3; ROOT_DEV=$4
      write_state() { echo "write_state $*" >>"$5"; }
      omarchy_mac_encrypt_write_state() { echo "write_state $*" >>"$5"; }
      omarchy_mac_encrypt_partuuid() { echo unknown; }
      dd() { echo "dd $*" >>"$5"; }
      '"$fn" \
    bash "$SCRIPT" "$w/dev/nvme0n1p6" "$w/boot" "$w/dev/nvme0n1p11" "$w/writes" >"$w/out" 2>&1; then
    fail "$fn refuses main's Boot on Dev's boot"
  fi
  [[ ! -e $w/writes && ! -e $w/boot/omarchy/luks-key ]] ||
    fail "$fn writes nothing before the key device is proven: $(cat "$w/writes" 2>/dev/null)"
  grep -Fq 'does not follow the ESP this Mac booted' "$w/failed" || fail "$fn surfaces why"
done
pass "start, ensure_key and require_key prove the key device before the journal, key or header is written"

gen=/usr/lib/systemd/system-generators/systemd-cryptsetup-generator
if [[ -x $gen ]] && (( EUID == 0 )); then
  out=$tmp/gen
  mkdir -p "$out"
  SYSTEMD_IN_INITRD=1 SYSTEMD_PROC_CMDLINE="rd.luks.name=$LUKS=root rd.luks.key=$LUKS=/omarchy/luks-key:PARTUUID=$DEV_BOOT" \
    "$gen" "$out" "$out" "$out" 2>"$tmp/gen.err" || fail "systemd-cryptsetup-generator accepts a PARTUUID= key device"
  unit="$out/run-systemd-cryptsetup-keydev\\x2droot.mount"
  [[ -f $unit ]] && grep -Fxq "What=/dev/disk/by-partuuid/$DEV_BOOT" "$unit" &&
    grep -Fxq 'Where=/run/systemd/cryptsetup/keydev-root' "$unit" &&
    grep -Fq '/run/systemd/cryptsetup/keydev-root/omarchy/luks-key' "$out/systemd-cryptsetup@root.service" ||
    fail "the keydev mount reads /dev/disk/by-partuuid/<Dev Boot> under the unit name the drop-in targets"
  pass "systemd-cryptsetup-generator mounts the key device by-partuuid as run-systemd-cryptsetup-keydev\\x2droot.mount"
else
  echo "ok - systemd-cryptsetup-generator is not installed or this is not root; generator check not run"
fi
