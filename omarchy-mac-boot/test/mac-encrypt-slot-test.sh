#!/bin/bash
# omarchy-mac-encrypt must touch only the install this Mac booted, anchored to the
# device tree's ESP: on a J314c with main on p5-p7 and Dev on p9-p11 every image
# shares the ESP and Boot UUIDs. sysfs, /dev, blkid, mount and cryptsetup are fixtures.

set -euo pipefail

ROOT=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
SCRIPT=$ROOT/files/usr/lib/omarchy/initcpio/omarchy-mac-encrypt
ESP_UUID=4F4D-5801
BOOT_UUID=4f4d5801-424f-4f54-8000-000000000001
ROOT_UUID=4f4d5801-524f-4f54-8000-000000000001
MAIN_ESP=686cac40-333f-40fb-8330-31b3f7d1a5ff
MAIN_BOOT=0ad12062-c43f-4bc4-b7c5-0b9f3c131d01
MAIN_ROOT=cd99b5d0-c74b-4209-baee-9158f2dddb0f
DEV_ESP=821ede84-db0d-4bfc-b54b-8a5a4ca362d0
DEV_BOOT=8c35d14d-2f04-4079-88cf-8ddd0469a6e9
DEV_ROOT=3a826483-1b18-45ab-b90c-adab7506c00c
MAIN_LUKS=11111111-2222-4333-8444-555555555555
DEV_LUKS=66666666-7777-4888-9999-aaaaaaaaaaaa

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

fail() {
  echo "not ok - $1" >&2
  [[ ! -f $w/out ]] || sed 's/^/    out: /' "$w/out" >&2
  [[ ! -f $w/mount.log ]] || sed 's/^/    mount: /' "$w/mount.log" >&2
  exit 1
}

stubs=$tmp/stubs
mkdir -p "$stubs"
# blkid answers from $WORLD/blkid.tab: device TYPE UUID PARTUUID.
cat >"$stubs/blkid" <<'STUB'
#!/bin/bash
tab=$WORLD/blkid.tab
tag="" dev="" mode="" filter=""
while (( $# )); do
  case $1 in
    -c) shift ;;
    -o) mode=$2; shift ;;
    -s) tag=$2; shift ;;
    -t) filter=$2; shift ;;
    -l|-U) ;;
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
    TYPE) echo "$type" ;;
    UUID) echo "$uuid" ;;
    PARTUUID) echo "$partuuid" ;;
  esac
  exit 0
done <"$tab"
exit 2
STUB
cat >"$stubs/cryptsetup" <<'STUB'
#!/bin/bash
printf 'cryptsetup %s\n' "$*" >>"$WORLD/cryptsetup.log"
dev=${@: -1}
type_of() { awk -v d="$1" '$1 == d { print $2 }' "$WORLD/blkid.tab"; }
case $1 in
  isLuks) [[ $(type_of "$dev") == crypto_LUKS ]] ;;
  luksUUID) awk -v d="$dev" '$1 == d && $2 == "crypto_LUKS" { print $3; found = 1 } END { exit !found }' "$WORLD/blkid.tab" ;;
  open) [[ " $* " != *" --test-passphrase "* ]] || exit 0; exit 0 ;;
  status) exit 4 ;;
  reencrypt)
    [[ -s $WORLD/reencrypt-to ]] || exit 1
    awk -v d="$dev" -v u="$(<"$WORLD/reencrypt-to")" '$1 == d { $2 = "crypto_LUKS"; $3 = u } { print }' \
      "$WORLD/blkid.tab" >"$WORLD/blkid.tab.new" && mv "$WORLD/blkid.tab.new" "$WORLD/blkid.tab" ;;
  *) exit 0 ;;
esac
STUB
# mount maps a fixture device to its contents with a symlink at the target.
cat >"$stubs/mount" <<'STUB'
#!/bin/bash
opts="" type="" bind="" args=()
while (( $# )); do
  case $1 in
    -o) opts=$2; shift ;;
    -t) type=$2; shift ;;
    --bind|--rbind|--make-rslave) bind=$1 ;;
    *) args+=("$1") ;;
  esac
  shift
done
if [[ -n $bind ]]; then
  printf '%s %s\n' "$bind" "${args[*]}" >>"$WORLD/mount.log"
  exit 0
fi
if [[ ,$opts, == *,remount,* ]]; then
  printf 'remount %s %s\n' "$opts" "${args[0]}" >>"$WORLD/mount.log"
  printf '%s\n' "$opts" >"$WORLD/opts.${args[0]//\//_}"
  exit 0
fi
dev=${args[0]} target=${args[1]}
# UUID= resolves the way the J314c's by-uuid links did: to the first match.
[[ $dev != UUID=* ]] || dev=$(awk -v u="${dev#UUID=}" 'tolower($3) == tolower(u) { print $1; exit }' "$WORLD/blkid.tab")
printf 'mount %s %s %s %s\n' "${opts:--}" "${type:--}" "$dev" "$target" >>"$WORLD/mount.log"
content=$WORLD/content/${dev##*/}
[[ ,$opts, != *,noload,* || ! -d $content.noload ]] || content=$content.noload
[[ ,$opts, != *,subvol=@,* ]] || content=$content/@
[[ -d $content ]] || exit 32
rmdir "$target" 2>/dev/null || exit 32
ln -s "$content" "$target"
printf '%s\n' "${opts:-rw}" >"$WORLD/opts.${target//\//_}"
STUB
cat >"$stubs/umount" <<'STUB'
#!/bin/bash
target=${@: -1}
printf 'umount %s\n' "$target" >>"$WORLD/mount.log"
[[ -L $target ]] || exit 32
rm -f "$target" "$WORLD/opts.${target//\//_}"
mkdir -p "$target"
STUB
cat >"$stubs/findmnt" <<'STUB'
#!/bin/bash
target="" want=""
while (( $# )); do
  case $1 in
    --mountpoint) target=$2; shift ;;
    -no|-nro) want=$2; shift ;;
    -*) ;;
    *) target=$1 ;;
  esac
  shift
done
[[ -n $target && -L $target ]] || exit 1
[[ $want != OPTIONS ]] || cat "$WORLD/opts.${target//\//_}"
exit 0
STUB
cat >"$stubs/btrfs" <<'STUB'
#!/bin/bash
printf 'btrfs %s\n' "$*" >>"$WORLD/mount.log"
[[ "$1 $2" != "filesystem usage" ]] || printf 'Overall:\n    Device size:\t\t1073741824\n'
STUB
cat >"$stubs/sleep" <<'STUB'
#!/bin/bash
if [[ -n ${WORLD:-} && -f $WORLD/late ]]; then
  n=$(( $(cat "$WORLD/polls" 2>/dev/null || echo 0) + 1 ))
  echo "$n" >"$WORLD/polls"
  at=$(<"$WORLD/late")
  if [[ $at != never && -d $WORLD/late-block ]] && (( n >= at )); then
    mv "$WORLD"/late-block/* "$WORLD/sys/class/block/"
    rmdir "$WORLD/late-block"
  fi
  exit 0
fi
exec /usr/bin/sleep "$@"
STUB
cat >"$stubs/chroot" <<'STUB'
#!/bin/bash
printf 'chroot %s\n' "$*" >>"$WORLD/chroot.log"
STUB
for tool in lsblk udevadm plymouth systemctl; do
  printf '#!/bin/bash\nexit 0\n' >"$stubs/$tool"
done
chmod +x "$stubs"/*

# The J314c: macOS p1-p4, main p5-p7, p8 Dev stub, Dev p9-p11, p12 recovery.
# Partition number and position agree unless a case moves them.
new_world() {
  w=$tmp/world.$1
  rm -rf "$w"
  mkdir -p "$w/sys/devices/nvme0n1" "$w/sys/class/block" "$w/dev" "$w/content" "$w/run" "$w/systemd"
  : >"$w/blkid.tab"
  : >"$w/mount.log"
  : >"$w/cryptsetup.log"
  set_cmdline "quiet rw"
}

# add_part NAME START PARTUUID TYPE UUID [DISK]
add_part() {
  local name=$1 start=$2 partuuid=$3 type=$4 uuid=$5 disk=${6:-nvme0n1} dir
  dir=$w/sys/devices/$disk/$name
  mkdir -p "$dir" "$w/content/$name"
  : >"$dir/partition"
  printf '%s\n' "$start" >"$dir/start"
  printf 'MAJOR=259\nDEVNAME=%s\nDEVTYPE=partition\nPARTUUID=%s\n' "$name" "$partuuid" >"$dir/uevent"
  ln -sfn "../../devices/$disk/$name" "$w/sys/class/block/$name"
  : >"$w/dev/$name"
  printf '%s %s %s %s\n' "$w/dev/$name" "$type" "$uuid" "$partuuid" >>"$w/blkid.tab"
}

# retype NAME TYPE UUID: another filesystem on the same partition.
retype() {
  awk -v d="$w/dev/$1" -v t="$2" -v u="$3" '$1 == d { $2 = t; $3 = u } { print }' "$w/blkid.tab" >"$w/blkid.tab.new"
  mv "$w/blkid.tab.new" "$w/blkid.tab"
}

set_cmdline() {
  printf '%s\n' "$*" >"$w/cmdline"
}

set_anchor() {
  printf '%s\0' "$1" >"$w/dt-esp"
}

fresh_root() {
  local dir=$w/content/$1/@/var/lib/omarchy/mac-first-boot
  mkdir -p "$dir"
  : >"$dir/pending"
  printf 'hardware/apple/example.sh\n' >"$dir/deferred-steps"
}

state() {
  mkdir -p "$w/content/$1/omarchy"
  printf 'format=1\nphase=%s\npartition=%s\nluks_uuid=%s\n' "$2" "$3" "${4:-}" >"$w/content/$1/omarchy/encrypt.state"
}

key() {
  mkdir -p "$w/content/$1/omarchy"
  head -c 64 /dev/zero >"$w/content/$1/omarchy/luks-key"
}

# Main finished and re-keyed; Dev freshly installed with encrypt=1.
j314c() {
  new_world "$1"
  add_part nvme0n1p1 6 e3e8cba0-8087-490a-8857-56b6b2074614 apfs aaaa
  add_part nvme0n1p2 1000 e339ed2f-b4a7-4cdc-9883-e7f1f2756abf apfs bbbb
  add_part nvme0n1p3 2000 43c4e154-8fe8-4735-8222-bfc261e28e04 exfat cccc
  add_part nvme0n1p4 3000 18ad71cb-1494-438f-984b-f55a59954678 apfs dddd
  add_part nvme0n1p5 4000 "$MAIN_ESP" vfat "$ESP_UUID"
  add_part nvme0n1p6 5000 "$MAIN_BOOT" ext4 "$BOOT_UUID"
  add_part nvme0n1p7 6000 "$MAIN_ROOT" crypto_LUKS "$MAIN_LUKS"
  add_part nvme0n1p8 7000 76b7d1d4-a046-43e1-a7be-091d2fa7e1c3 apfs eeee
  add_part nvme0n1p9 8000 "$DEV_ESP" vfat "$ESP_UUID"
  add_part nvme0n1p10 9000 "$DEV_BOOT" ext4 "$BOOT_UUID"
  add_part nvme0n1p11 10000 "$DEV_ROOT" btrfs "$ROOT_UUID"
  add_part nvme0n1p12 11000 c197c568-6fe8-4240-a24f-760c861bce80 apfs ffff
  mkdir -p "$w/content/nvme0n1p5/omarchy" "$w/content/nvme0n1p9/omarchy"
  printf 'format=1\nencrypt=1\n' >"$w/content/nvme0n1p5/omarchy/install.conf"
  state nvme0n1p6 finished "$MAIN_ROOT" "$MAIN_LUKS"
  printf 'old\n' >"$w/content/nvme0n1p6/omarchy/encrypt.log"
  fresh_root nvme0n1p11
}

# Contents, modes and sizes of the named fixture partitions.
snapshot() {
  local name
  for name in "$@"; do
    (cd "$w/content/$name" && find . -printf '%p %m %s\n' | sort &&
      find . -type f -exec sha256sum {} + | sort)
  done
}

run() {
  local status=0 cmd=(bash "$SCRIPT")
  [[ -z ${SHIM:-} ]] || cmd=(bash -c "source \"\$1\"; $SHIM; omarchy_mac_encrypt_main" bash "$SCRIPT")
  WORLD=$w PATH="$stubs:$PATH" \
    OMARCHY_MAC_ENCRYPT_DEVICE_TREE_ESP=$w/dt-esp \
    OMARCHY_MAC_ENCRYPT_SYSFS_BLOCK=$w/sys/class/block \
    OMARCHY_MAC_ENCRYPT_DEV_DIR=$w/dev \
    OMARCHY_MAC_ENCRYPT_MOUNT_BASE=$w/run \
    OMARCHY_MAC_ENCRYPT_CMDLINE=$w/cmdline \
    OMARCHY_MAC_ENCRYPT_SYSTEMD_RUN=$w/systemd \
    OMARCHY_MAC_ENCRYPT_FAILED_FILE=$w/failed \
    OMARCHY_MAC_ENCRYPT_PROGRESS_FILE=$w/progress \
    OMARCHY_MAC_ENCRYPT_CONSOLE=/dev/null \
    OMARCHY_MAC_ENCRYPT_SLOT_WAIT=${SLOT_WAIT-0} \
    "${cmd[@]}" >"$w/out" 2>&1 || status=$?
  return "$status"
}

touched() {
  grep -E "(^| )$w/dev/($1)( |$)" "$w/mount.log" "$w/cryptsetup.log" || true
}

reencrypted() {
  grep -Eq "^cryptsetup reencrypt .* $1\$" "$w/cryptsetup.log"
}

nothing_mounted() {
  ! grep -q '^mount ' "$w/mount.log" && ! grep -q '^remount ' "$w/mount.log"
}

main_parts='nvme0n1p5|nvme0n1p6|nvme0n1p7'
dev_parts='nvme0n1p9|nvme0n1p10|nvme0n1p11'

# ── the J314c failure: Dev booted, main's journal says finished ───────────
j314c dev-boot
set_anchor "$DEV_ESP"
set_cmdline "quiet root=UUID=$ROOT_UUID rw"
main_before=$(snapshot nvme0n1p5 nvme0n1p6 nvme0n1p7)
if run; then
  fail "the Dev conversion stops where the stubbed cryptsetup reencrypt fails"
fi
grep -Fq 'cryptsetup reencrypt --encrypt failed' "$w/out" ||
  fail "Dev's fresh plaintext root is encrypted, not left raw beside main's finished journal"
[[ -z $(touched "$main_parts") ]] || fail "main's ESP, Boot and root are never mounted or opened: $(touched "$main_parts")"
[[ $(snapshot nvme0n1p5 nvme0n1p6 nvme0n1p7) == "$main_before" ]] || fail "nothing on main changes"
grep -Fxq "mount ro vfat $w/dev/nvme0n1p9 $w/run/esp" "$w/mount.log" ||
  fail "the device tree's ESP (p9) is mounted read-only"
grep -Fxq "mount ro,noload ext4 $w/dev/nvme0n1p10 $w/run/boot" "$w/mount.log" ||
  fail "the Boot partition after it (p10) is mounted ro,noload first"
[[ $(grep -n "^mount rw ext4 $w/dev/nvme0n1p10 $w/run/boot" "$w/mount.log" | cut -d: -f1) -gt \
   $(grep -n "nvme0n1p10" "$w/mount.log" | head -n 1 | cut -d: -f1) ]] ||
  fail "Dev's Boot becomes writable only after its root and journal were checked"
reencrypted "$w/dev/nvme0n1p11" ||
  fail "the conversion targets Dev's root p11"
grep -Fxq 'phase=reencrypting' "$w/content/nvme0n1p10/omarchy/encrypt.state" &&
  grep -Fxq "partition=$DEV_ROOT" "$w/content/nvme0n1p10/omarchy/encrypt.state" ||
  fail "Dev's own Boot journals Dev's root PARTUUID"
[[ $(stat -c %s "$w/content/nvme0n1p10/omarchy/luks-key") == 64 ]] || fail "the throwaway key lands on Dev's Boot"
[[ ! -e $w/content/nvme0n1p6/omarchy/luks-key ]] || fail "no key lands on main's Boot"
echo 'ok - Dev boot beside a finished main encrypts Dev only (the J314c wrong-slot regression)'

# ── main booted while Dev is still plaintext ──────────────────────────────
j314c main-boot
set_anchor "$MAIN_ESP"
# Every image boots root=UUID=<shared btrfs UUID>: on main it would name Dev's plaintext root.
set_cmdline "quiet rd.luks.name=$MAIN_LUKS=root root=UUID=$ROOT_UUID rw"
dev_before=$(snapshot nvme0n1p9 nvme0n1p10 nvme0n1p11)
run || fail "main's finished boot goes on"
grep -Fq 'phase=finished without a usable throwaway key; leaving unlock to sd-encrypt' "$w/out" ||
  fail "main's own journal is read"
[[ -z $(touched "$dev_parts") ]] || fail "Dev is never mounted or opened from main: $(touched "$dev_parts")"
[[ $(snapshot nvme0n1p9 nvme0n1p10 nvme0n1p11) == "$dev_before" ]] || fail "nothing on Dev changes"
echo "ok - main boot reads main's journal and never Dev's shared-UUID root"

# ── Dev's Boot carries a journal naming main's root ───────────────────────
j314c stale-state
set_anchor "$DEV_ESP"
set_cmdline "quiet root=UUID=$ROOT_UUID rw"
state nvme0n1p10 finished "$MAIN_ROOT" "$MAIN_LUKS"
before=$(snapshot nvme0n1p5 nvme0n1p6 nvme0n1p7 nvme0n1p9 nvme0n1p10 nvme0n1p11)
if run; then
  fail "a journal naming another slot's root must stop the boot"
fi
grep -Fq "encrypt.state partition=$MAIN_ROOT does not match $DEV_ROOT" "$w/out" || fail "the mismatch is named"
[[ $(snapshot nvme0n1p5 nvme0n1p6 nvme0n1p7 nvme0n1p9 nvme0n1p10 nvme0n1p11) == "$before" ]] ||
  fail "a partition mismatch writes nothing, not even the diagnostic log"
! grep -Eq "^(remount |mount rw ext4 )" "$w/mount.log" || fail "Boot stays read-only on a partition mismatch"
[[ -z $(touched "$main_parts") ]] || fail "main is never touched on a mismatch"
echo "ok - a journal naming another slot's root stops before any write"

# ── duplicate, missing, malformed and unrelated anchors ───────────────────
j314c dup-anchor
add_part sda1 100 "$DEV_ESP" vfat "$ESP_UUID" sda
set_anchor "$DEV_ESP"
before=$(snapshot nvme0n1p5 nvme0n1p6 nvme0n1p9 nvme0n1p10 sda1)
if run; then fail "a PARTUUID on two partitions must stop the boot"; fi
grep -Fq "2 partitions carry the device tree's ESP PARTUUID $DEV_ESP" "$w/out" || fail "the duplicate PARTUUID is named"
nothing_mounted || fail "a duplicated anchor mounts nothing"
[[ $(snapshot nvme0n1p5 nvme0n1p6 nvme0n1p9 nvme0n1p10 sda1) == "$before" ]] || fail "a duplicated anchor writes nothing"
[[ -s $w/failed ]] || fail "the refusal is surfaced for the greeter"
echo 'ok - a duplicated ESP PARTUUID refuses to touch any install'

j314c gone-anchor
set_anchor 01234567-89ab-cdef-0123-456789abcdef
if run; then fail "an ESP the device tree names but no disk carries must stop the boot"; fi
grep -Fq 'no partition carries the device tree' "$w/out" || fail "the missing anchor is named"
nothing_mounted || fail "a missing anchor never falls back to the shared UUIDs"
echo "ok - a device-tree ESP that isn't on any disk never falls back to another install"

j314c bad-anchor
printf 'not-a-partuuid\0' >"$w/dt-esp"
if run; then fail "two installs and a device-tree ESP that is no PARTUUID must stop the boot"; fi
grep -Fq "no PARTUUID for the booted ESP in the device tree" "$w/out" || fail "the unusable anchor is named"
nothing_mounted || fail "an unusable anchor on two installs mounts nothing"
echo 'ok - a device-tree ESP that is no PARTUUID never picks one of two installs'

j314c no-anchor
rm -f "$w/dt-esp"
if run; then fail "two image installs without a device-tree ESP must stop the boot"; fi
grep -Fq '2 image ESPs and 2 Boot partitions, and no PARTUUID for the booted ESP in the device tree' "$w/out" || fail "the ambiguity is named"
nothing_mounted || fail "an unanchored dual layout mounts nothing"
echo 'ok - two installs without a device-tree ESP refuse to pick one'

# ── the partition after the booted ESP is not a Boot partition ─────────────
j314c no-adjacent-boot
set_anchor "$DEV_ESP"
retype nvme0n1p10 ext4 0a0a0a0a-0000-4000-8000-000000000000
add_part sdb2 300 99999999-0000-4000-8000-000000000002 ext4 "$BOOT_UUID" sdb
if run; then fail "a booted ESP without its own Boot partition must stop on a dual layout"; fi
grep -Fq "no Boot partition follows the ESP this Mac booted, $w/dev/nvme0n1p9" "$w/out" || fail "the missing neighbour is named"
nothing_mounted || fail "no other install's Boot is borrowed"
echo "ok - another install's Boot is never borrowed when the booted ESP has none after it"

# ── this boot's ESP is not an image ESP (a legacy install beside main) ────
j314c legacy-beside-main
set_anchor "$DEV_ESP"
retype nvme0n1p9 vfat 1234-ABCD
retype nvme0n1p10 ext4 0b0b0b0b-0000-4000-8000-000000000000
retype nvme0n1p11 crypto_LUKS $DEV_LUKS
set_cmdline "quiet rd.luks.name=$DEV_LUKS=root rw"
before=$(snapshot nvme0n1p5 nvme0n1p6 nvme0n1p7 nvme0n1p9 nvme0n1p10 nvme0n1p11)
run || fail "a legacy install beside an image install boots on to its own unlock"
grep -Fq 'is not an Omarchy image ESP' "$w/out" || fail "the non-image ESP is named"
[[ -z $(touched "$main_parts") ]] || fail "main's image ESP and Boot are not mistaken for this install's"
[[ $(snapshot nvme0n1p5 nvme0n1p6 nvme0n1p7 nvme0n1p9 nvme0n1p10 nvme0n1p11) == "$before" ]] || fail "nothing changes"
echo "ok - a non-image install beside an image install is left alone and main stays untouched"

# ── the command line must boot the slot's root ────────────────────────────
j314c cmdline-plain
set_anchor "$DEV_ESP"
set_cmdline "quiet root=UUID=0a1b2c3d-4e5f-4061-8a9b-c0d1e2f3a4b5 rw"
before=$(snapshot nvme0n1p9 nvme0n1p10 nvme0n1p11)
if run; then fail "a root= naming another filesystem must stop the boot"; fi
grep -Fq "is not root=UUID=0a1b2c3d-4e5f-4061-8a9b-c0d1e2f3a4b5 from the command line" "$w/out" || fail "the root= mismatch is named"
[[ $(snapshot nvme0n1p9 nvme0n1p10 nvme0n1p11) == "$before" ]] || fail "a root= mismatch writes nothing"
echo 'ok - a plaintext slot root that root= does not name is refused before any write'

j314c cmdline-luks
set_anchor "$DEV_ESP"
retype nvme0n1p11 crypto_LUKS $DEV_LUKS
state nvme0n1p10 configured "$DEV_ROOT" "$DEV_LUKS"
key nvme0n1p10
set_cmdline "quiet rd.luks.name=$MAIN_LUKS=root rw"
if run; then fail "rd.luks.name= of another container must stop the boot"; fi
grep -Fq "but the command line unlocks $MAIN_LUKS" "$w/out" || fail "the rd.luks.name= mismatch is named"
! grep -q 'cryptsetup open' "$w/cryptsetup.log" || fail "nothing is opened on a container mismatch"
echo 'ok - a LUKS slot root that rd.luks.name= does not name is never opened'

# ── the continuing boot opens the slot's own root with the slot's own key ─
j314c dev-configured
set_anchor "$DEV_ESP"
retype nvme0n1p11 crypto_LUKS $DEV_LUKS
state nvme0n1p10 configured "$DEV_ROOT" "$DEV_LUKS"
key nvme0n1p10
key nvme0n1p6
set_cmdline "quiet rd.luks.name=$DEV_LUKS=root root=UUID=$ROOT_UUID rw"
run || fail "Dev's configured boot continues"
grep -Fq "cryptsetup open --batch-mode --key-file $w/run/boot/omarchy/luks-key --keyfile-size 64 $w/dev/nvme0n1p11 root" "$w/cryptsetup.log" ||
  fail "Dev's root is opened with the key on Dev's Boot"
[[ -z $(touched "$main_parts") ]] || fail "main's key and root are never used"
grep -Fxq 'What=/dev/mapper/root' "$w/systemd/sysroot.mount.d/omarchy-mac-encrypt.conf" || fail "sysroot follows the opened mapper"
echo "ok - a configured Dev opens its own root with its own key while main's key exists"

# ── reused partition numbers: position on the disk decides ───────────────
j314c reordered
set_anchor "$DEV_ESP"
set_cmdline "quiet root=UUID=$ROOT_UUID rw"
# Dev's Boot sits in slot 12, right after its ESP on the disk; slot 10 is now
# an unrelated partition after the root.
printf '8500\n' >"$w/sys/devices/nvme0n1/nvme0n1p12/start"
retype nvme0n1p12 ext4 "$BOOT_UUID"
retype nvme0n1p10 apfs 0a0a
printf '8900\n' >"$w/sys/devices/nvme0n1/nvme0n1p11/start"
if run; then fail "the reordered Dev stops where the stubbed reencrypt fails"; fi
grep -Fxq "mount ro,noload ext4 $w/dev/nvme0n1p12 $w/run/boot" "$w/mount.log" ||
  fail "the Boot partition is the one that starts right after the booted ESP (p12), not p10"
reencrypted "$w/dev/nvme0n1p11" || fail "the root is the one after that Boot"
[[ -z $(touched "$main_parts") ]] || fail "main is untouched"
echo 'ok - Boot and root are found by position on the disk, not by partition number'

# ── one install keeps working, with or without the device tree ────────────
single() {
  new_world "$1"
  add_part vda1 2048 aaaaaaaa-0000-4000-8000-000000000001 vfat "$ESP_UUID" vda
  add_part vda2 1026048 aaaaaaaa-0000-4000-8000-000000000002 ext4 "$BOOT_UUID" vda
  add_part vda3 5220352 aaaaaaaa-0000-4000-8000-000000000003 btrfs "$ROOT_UUID" vda
  mkdir -p "$w/content/vda1/omarchy"
  printf 'format=1\nencrypt=1\n' >"$w/content/vda1/omarchy/install.conf"
  fresh_root vda3
  set_cmdline "quiet root=UUID=$ROOT_UUID rw"
}
single single-anchored
set_anchor aaaaaaaa-0000-4000-8000-000000000001
if run; then fail "the single install stops where the stubbed reencrypt fails"; fi
reencrypted "$w/dev/vda3" || fail "a single anchored install encrypts its root"
grep -Fxq 'partition=aaaaaaaa-0000-4000-8000-000000000003' "$w/content/vda2/omarchy/encrypt.state" || fail "its Boot journals its root"
echo 'ok - a single install with a device-tree ESP still encrypts'

single single-vm
if run; then fail "the single VM install stops where the stubbed reencrypt fails"; fi
reencrypted "$w/dev/vda3" || fail "a single install without the device tree (the VM harness) encrypts"
echo 'ok - a single install without a device-tree ESP still encrypts'

single single-odd-anchor
printf 'not-a-partuuid\0' >"$w/dt-esp"
if run; then fail "the single install stops where the stubbed reencrypt fails"; fi
reencrypted "$w/dev/vda3" || fail "a Stage 2 that names no PARTUUID does not stop a single install"
echo 'ok - a single install whose device tree names no PARTUUID still encrypts'

single single-declined
set_anchor aaaaaaaa-0000-4000-8000-000000000001
printf 'format=1\nencrypt=0\n' >"$w/content/vda1/omarchy/install.conf"
run || fail "encrypt=0 on a single install boots on"
grep -Fxq 'phase=declined' "$w/content/vda2/omarchy/encrypt.state" || fail "the decline is recorded on its Boot"
grep -q "^mount rw ext4 $w/dev/vda2 $w/run/boot" "$w/mount.log" || fail "the decline mounts its Boot read-write to record it"
echo 'ok - a declined single install still records phase=declined'

j314c adv1
set_anchor "$DEV_ESP"
set_cmdline "quiet root=UUID=$ROOT_UUID rw"
retype nvme0n1p5 vfat 4F4D-5844
retype nvme0n1p10 ext4 11111111-0000-4000-8000-00000000beef
key nvme0n1p6
before=$(snapshot nvme0n1p5 nvme0n1p6 nvme0n1p7 nvme0n1p9 nvme0n1p10 nvme0n1p11)
if run; then fail "ADV-1: a booted ESP without its own Boot must stop the boot"; fi
grep -Fq "no Boot partition follows the ESP this Mac booted, $w/dev/nvme0n1p9" "$w/out" || fail "ADV-1: the refusal is named"
nothing_mounted || fail "ADV-1: nothing is mounted, least of all main's p6"
[[ -z $(touched "$main_parts") ]] || fail "ADV-1: main's Boot and root are never mounted or opened: $(touched "$main_parts")"
[[ ! -s $w/cryptsetup.log ]] || ! grep -q 'cryptsetup open' "$w/cryptsetup.log" || fail "ADV-1: nothing is opened"
[[ ! -e $w/systemd/sysroot.mount.d ]] || fail "ADV-1: sysroot is not redirected"
[[ $(snapshot nvme0n1p5 nvme0n1p6 nvme0n1p7 nvme0n1p9 nvme0n1p10 nvme0n1p11) == "$before" ]] || fail "ADV-1: nothing changes"
[[ -s $w/failed ]] || fail "ADV-1: the refusal is surfaced"
echo "ok - ADV-1: the only other image Boot (main's p6) is never borrowed by an anchored Dev boot"

j314c adv2
set_anchor "$DEV_ESP"
set_cmdline "quiet root=UUID=$ROOT_UUID rw"
retype nvme0n1p5 vfat 4F4D-5844
retype nvme0n1p10 - -
key nvme0n1p6
before=$(snapshot nvme0n1p5 nvme0n1p6 nvme0n1p7 nvme0n1p9 nvme0n1p10 nvme0n1p11)
if run; then fail "ADV-2: an unreadable Boot after the booted ESP must stop the boot"; fi
nothing_mounted || fail "ADV-2: nothing is mounted"
[[ -z $(touched "$main_parts") ]] || fail "ADV-2: main is never touched: $(touched "$main_parts")"
[[ $(snapshot nvme0n1p5 nvme0n1p6 nvme0n1p7 nvme0n1p9 nvme0n1p10 nvme0n1p11) == "$before" ]] || fail "ADV-2: nothing changes"
echo "ok - ADV-2: an unreadable Boot after the booted ESP never falls back to main's"

j314c adv3
set_anchor "$DEV_ESP"
set_cmdline "quiet rw"
retype nvme0n1p11 - -
printf '20000\n' >"$w/sys/devices/nvme0n1/nvme0n1p11/start"
state nvme0n1p10 configured "$DEV_ROOT" "$DEV_LUKS"
before=$(snapshot nvme0n1p10 nvme0n1p12)
if run; then fail "ADV-3: a journal naming a root that no longer follows Boot must stop the boot"; fi
grep -Fq "encrypt.state partition=$DEV_ROOT does not match" "$w/out" || fail "ADV-3: the mismatch is named"
! grep -Eq "^(remount .*|mount rw ext4 .*) $w/run/boot\$" "$w/mount.log" || fail "ADV-3: Boot never becomes writable"
[[ $(snapshot nvme0n1p10 nvme0n1p12) == "$before" ]] || fail "ADV-3: nothing changes"
echo "ok - ADV-3: a root that no longer follows Boot stops before Boot is writable"

j314c ret3
set_anchor "$DEV_ESP"
retype nvme0n1p6 ext4 22222222-0000-4000-8000-000000000006
retype nvme0n1p10 ext4 22222222-0000-4000-8000-000000000010
retype nvme0n1p11 crypto_LUKS "$DEV_LUKS"
set_cmdline "quiet rd.luks.name=$DEV_LUKS=root rw"
before=$(snapshot nvme0n1p5 nvme0n1p6 nvme0n1p7 nvme0n1p9 nvme0n1p10 nvme0n1p11)
if run; then fail "RET3-1: a LUKS slot without its Boot must stop the boot"; fi
grep -Fq 'the encryption journal and key are unreachable' "$w/out" || fail "RET3-1: the unreachable journal is named"
[[ -z $(touched "$main_parts") ]] || fail "RET3-1: main is never touched: $(touched "$main_parts")"
! grep -q 'cryptsetup open' "$w/cryptsetup.log" || fail "RET3-1: nothing is opened"
! grep -Eq "^(remount|mount [^ ]* ext4)" "$w/mount.log" || fail "RET3-1: no Boot is mounted"
[[ $(snapshot nvme0n1p5 nvme0n1p6 nvme0n1p7 nvme0n1p9 nvme0n1p10 nvme0n1p11) == "$before" ]] || fail "RET3-1: nothing changes"
echo "ok - RET3-1: an anchored LUKS slot without any image Boot refuses with the journal unreachable"

j314c probe-own
set_anchor "$DEV_ESP"
set_cmdline "quiet root=UUID=$ROOT_UUID rw"
retype nvme0n1p6 ext4 22222222-0000-4000-8000-000000000006
retype nvme0n1p10 ext4 22222222-0000-4000-8000-000000000010
retype nvme0n1p7 btrfs "$ROOT_UUID"
if run; then fail "P1-3: a fresh slot without its Boot must stop the boot"; fi
grep -Fq 'the ESP or Boot partition is unusable on a fresh image' "$w/out" || fail "P1-3: the fresh slot is named"
grep -Fq "$w/dev/nvme0n1p11 $w/run/probe" "$w/mount.log" || fail "P1-3: Dev's own root p11 is the one probed"
[[ -z $(touched "$main_parts") ]] || fail "P1-3: main's root is never probed: $(touched "$main_parts")"
echo "ok - P1-3: with an anchor, only the booted slot's own root is probed"

j314c noload
set_anchor "$DEV_ESP"
set_cmdline "quiet root=UUID=$ROOT_UUID rw"
if run; then fail "NOLOAD-1: the Dev conversion stops where the stubbed reencrypt fails"; fi
[[ $(grep -m1 " ext4 " "$w/mount.log") == "mount ro,noload ext4 $w/dev/nvme0n1p10 $w/run/boot" ]] ||
  fail "NOLOAD-1: the first Boot mount is ro,noload (no journal replay before the slot is proven)"
! grep -q "^remount .* $w/run/boot\$" "$w/mount.log" || fail "NOLOAD-1: Boot is never remounted rw from noload (that keeps norecovery)"
seq=$(grep -nE "( $w/run/boot\$)" "$w/mount.log" | head -n 3 | cut -d: -f2-)
[[ $seq == "mount ro,noload ext4 $w/dev/nvme0n1p10 $w/run/boot"$'\n'"umount $w/run/boot"$'\n'"mount rw ext4 $w/dev/nvme0n1p10 $w/run/boot" ]] ||
  fail "NOLOAD-1: Boot goes ro,noload -> umount -> fresh rw mount: $seq"
rw_line=$(grep -n "^mount rw ext4 $w/dev/nvme0n1p10" "$w/mount.log" | cut -d: -f1)
key_written=$([[ -f $w/content/nvme0n1p10/omarchy/luks-key ]] && echo yes)
[[ -n $rw_line && $key_written == yes ]] || fail "NOLOAD-1: Dev's Boot is written only through the rw mount"
echo "ok - NOLOAD-1: Boot is read ro,noload, then becomes writable by a fresh rw mount, never remount,rw"

j314c replay-phase
set_anchor "$DEV_ESP"
retype nvme0n1p11 crypto_LUKS "$DEV_LUKS"
set_cmdline "quiet rd.luks.name=$DEV_LUKS=root rw"
state nvme0n1p10 reencrypting "$DEV_ROOT" "$DEV_LUKS"
key nvme0n1p10
mkdir -p "$w/content/nvme0n1p10.noload/omarchy"
printf 'format=1\nphase=shrunk\npartition=%s\nluks_uuid=\n' "$DEV_ROOT" >"$w/content/nvme0n1p10.noload/omarchy/encrypt.state"
if run; then fail "NOLOAD-2: the resume stops where the stubbed reencrypt fails"; fi
grep -Fq 'replaying Boot'"'"'s journal changed encrypt.state' "$w/out" || fail "NOLOAD-2: the replayed change is named"
! grep -Fq 'inconsistent encryption state' "$w/out" || fail "NOLOAD-2: the stale noload view is not taken as inconsistent"
grep -Fq 'resuming interrupted LUKS2 reencrypt' "$w/out" || fail "NOLOAD-2: the interrupted conversion resumes"
echo "ok - NOLOAD-2: decisions use the replayed journal, not the stale noload view"

j314c replay-new
set_anchor "$DEV_ESP"
set_cmdline "quiet root=UUID=$ROOT_UUID rw"
state nvme0n1p10 plaintext "$DEV_ROOT"
mkdir -p "$w/content/nvme0n1p10.noload"
if run; then fail "NOLOAD-3: the conversion stops where the stubbed reencrypt fails"; fi
grep -Fq "(absent -> phase=plaintext partition=$DEV_ROOT" "$w/out" || fail "NOLOAD-3: the journal that appeared is named"
reencrypted "$w/dev/nvme0n1p11" || fail "NOLOAD-3: the conversion continues from the replayed phase=plaintext"
[[ -z $(touched "$main_parts") ]] || fail "NOLOAD-3: main is never touched"
echo "ok - NOLOAD-3: a journal that only the replay reveals is followed, not overwritten"

j314c dev-declined
set_anchor "$DEV_ESP"
set_cmdline "quiet root=UUID=$ROOT_UUID rw"
printf 'format=1\nencrypt=0\n' >"$w/content/nvme0n1p9/omarchy/install.conf"
main_before=$(snapshot nvme0n1p5 nvme0n1p6 nvme0n1p7)
run || fail "a declined Dev boots on"
grep -Fxq 'phase=declined' "$w/content/nvme0n1p10/omarchy/encrypt.state" || fail "the decline lands on Dev's Boot"
[[ $(snapshot nvme0n1p5 nvme0n1p6 nvme0n1p7) == "$main_before" ]] || fail "nothing on main changes"
j314c dev-declined-badroot
set_anchor "$DEV_ESP"
set_cmdline "quiet root=UUID=0a1b2c3d-4e5f-4061-8a9b-c0d1e2f3a4b5 rw"
printf 'format=1\nencrypt=0\n' >"$w/content/nvme0n1p9/omarchy/install.conf"
before=$(snapshot nvme0n1p10)
if run; then fail "a decline on a slot whose root the command line does not boot must stop"; fi
[[ $(snapshot nvme0n1p10) == "$before" ]] || fail "no decline is recorded before the root is proven"
! grep -q "^mount rw ext4" "$w/mount.log" || fail "Boot never becomes writable before the root is proven"
echo "ok - P1-4: phase=declined is recorded only after the slot's root is proven"

hide_late() {
  local name
  mkdir -p "$w/late-block"
  for name in "$@"; do mv "$w/sys/class/block/$name" "$w/late-block/"; done
}
j314c late1
set_anchor "$DEV_ESP"
set_cmdline "quiet root=UUID=$ROOT_UUID rw"
hide_late nvme0n1p1 nvme0n1p2 nvme0n1p3 nvme0n1p4 nvme0n1p5 nvme0n1p6 nvme0n1p7 nvme0n1p8 nvme0n1p9 nvme0n1p10 nvme0n1p11 nvme0n1p12
echo 4 >"$w/late"
if SLOT_WAIT=20 run; then fail "LATE-1: the conversion stops where the stubbed reencrypt fails"; fi
[[ $(<"$w/polls") == 4 ]] || fail "LATE-1: the hook polled until the partitions appeared ($(<"$w/polls"))"
reencrypted "$w/dev/nvme0n1p11" || fail "LATE-1: Dev is encrypted once its partitions appear"
! grep -Fq 'not a fresh image' "$w/out" || fail "LATE-1: never 'not a fresh image'"
echo "ok - LATE-1: late partitions are waited for and Dev still encrypts"

j314c late2
set_anchor "$DEV_ESP"
set_cmdline "quiet root=UUID=$ROOT_UUID rw"
hide_late nvme0n1p9
echo never >"$w/late"
if SLOT_WAIT='' run; then fail "LATE-2: a booted ESP that never appears beside image partitions must stop"; fi
[[ $(<"$w/polls") == 300 ]] || fail "LATE-2: the default wait is 300 polls of 0.1 s ($(<"$w/polls"))"
grep -Fq "no partition carries the device tree's ESP PARTUUID $DEV_ESP" "$w/out" || fail "LATE-2: the missing ESP is named"
[[ -s $w/failed ]] || fail "LATE-2: the failure is surfaced, not a silent rc=0"
nothing_mounted || fail "LATE-2: nothing is mounted"
echo "ok - LATE-2: a booted ESP that never appears is a surfaced failure after 30 s"

j314c uevent
set_anchor "$DEV_ESP"
set_cmdline "quiet root=UUID=$ROOT_UUID rw"
sed -i '/^PARTUUID=/d' "$w/sys/devices/nvme0n1/nvme0n1p9/uevent"
if run; then fail "UEVENT-1: the conversion stops where the stubbed reencrypt fails"; fi
reencrypted "$w/dev/nvme0n1p11" || fail "UEVENT-1: blkid's PARTUUID anchors Dev"
[[ -z $(touched "$main_parts") ]] || fail "UEVENT-1: main is never touched"
echo "ok - UEVENT-1: a uevent without PARTUUID falls back to blkid, not to the shared UUIDs"

j314c main-upd
set_anchor "$MAIN_ESP"
retype nvme0n1p9 apfs 9999
retype nvme0n1p10 apfs 9998
retype nvme0n1p11 apfs 9997
state nvme0n1p6 rekeyed "$MAIN_ROOT" "$MAIN_LUKS"
set_cmdline "quiet rd.luks.name=$MAIN_LUKS=root root=UUID=$ROOT_UUID rw"
before=$(snapshot nvme0n1p7)
state_before=$(sha256sum <"$w/content/nvme0n1p6/omarchy/encrypt.state")
files_before=$(cd "$w/content/nvme0n1p6" && find . | sort)
run || fail "MAIN-UPD-1: main boots on"
grep -Fq 'phase=rekeyed without a usable throwaway key; leaving unlock to sd-encrypt' "$w/out" || fail "MAIN-UPD-1: main's own journal is read"
[[ ! -s $w/failed ]] || fail "MAIN-UPD-1: no refusal"
[[ $(snapshot nvme0n1p7) == "$before" ]] || fail "MAIN-UPD-1: main's root is untouched"
[[ $(sha256sum <"$w/content/nvme0n1p6/omarchy/encrypt.state") == "$state_before" &&
   $(cd "$w/content/nvme0n1p6" && find . | sort) == "$files_before" ]] ||
  fail "MAIN-UPD-1: main's journal and files stay as they were (only its own encrypt.log grows)"
! grep -q 'cryptsetup open' "$w/cryptsetup.log" || fail "MAIN-UPD-1: nothing is opened"
echo "ok - MAIN-UPD-1: a finished, re-keyed main boots on without touching its journal, key or root"

# ── E2E-1: anchored Dev select_slot -> reencrypt -> finish -> GRUB key device ──
# Only the opened-root mount is shimmed: the hook's fixed /omarchy-mac-encrypt/root needs root.
j314c e2e
set_anchor "$DEV_ESP"
set_cmdline "quiet root=UUID=$ROOT_UUID rw"
printf '%s\n' "$DEV_LUKS" >"$w/reencrypt-to"
ln -s nvme0n1p11 "$w/content/root"
mkdir -p "$w/content/nvme0n1p11/@/etc/default"
printf 'GRUB_CMDLINE_LINUX_DEFAULT="quiet splash"\nGRUB_CMDLINE_LINUX="root=UUID=%s rw rootflags=subvol=@"\n' "$ROOT_UUID" \
  >"$w/content/nvme0n1p11/@/etc/default/grub"
main_before=$(snapshot nvme0n1p5 nvme0n1p6 nvme0n1p7)
SHIM='omarchy_mac_encrypt_mount_opened() { ROOT_MNT=$MOUNT_BASE/root; mkdir -p "$ROOT_MNT"; mount -o subvol=@ /dev/mapper/root "$ROOT_MNT"; ROOT_MOUNTED=1; }' \
  run || fail "E2E-1: Dev's anchored conversion runs through finish"
grub=$w/content/nvme0n1p11/@/etc/default/grub
grep -Fxq "GRUB_CMDLINE_LINUX=\"rw rootflags=subvol=@ rd.luks.name=$DEV_LUKS=root rd.luks.key=$DEV_LUKS=/omarchy/luks-key:PARTUUID=$DEV_BOOT rd.luks.options=$DEV_LUKS=tries=0\"" "$grub" ||
  fail "E2E-1: GRUB unlocks Dev's container with the key on Dev's Boot PARTUUID (p10): $(grep CMDLINE "$grub")"
grep -Fxq 'GRUB_CMDLINE_LINUX_DEFAULT="quiet splash"' "$grub" || fail "E2E-1: GRUB_CMDLINE_LINUX_DEFAULT is kept"
! grep -Eiq ":UUID=|$BOOT_UUID|$MAIN_BOOT|$MAIN_LUKS" "$grub" || fail "E2E-1: the key device is never the shared Boot UUID or main's Boot"
keydevs=$(grep -F 'key device for rd.luks.key=' "$w/out" | sed 's/.*: Boot partition //' | sort -u)
[[ $keydevs == "$w/dev/nvme0n1p10, PARTUUID=$DEV_BOOT" ]] || fail "E2E-1: every key-device proof names p10 only: $keydevs"
reencrypted "$w/dev/nvme0n1p11" || fail "E2E-1: the conversion targets Dev's root p11"
grep -Fq "cryptsetup open --batch-mode --key-file $w/run/boot/omarchy/luks-key --keyfile-size 64 $w/dev/nvme0n1p11 root" "$w/cryptsetup.log" ||
  fail "E2E-1: finish opens Dev's new container with Dev's key"
printf -v want 'format=1\nphase=configured\npartition=%s\nluks_uuid=%s' "$DEV_ROOT" "$DEV_LUKS"
[[ $(<"$w/content/nvme0n1p10/omarchy/encrypt.state") == "$want"* ]] || fail "E2E-1: Dev's Boot journals phase=configured for Dev's container"
grep -Fxq "root UUID=$DEV_LUKS none luks" "$w/content/nvme0n1p11/@/etc/crypttab" || fail "E2E-1: crypttab names Dev's container"
cmp -s "$w/content/nvme0n1p10/omarchy/luks-key" "$w/content/nvme0n1p11/@/var/lib/omarchy/provisioning/luks-key" ||
  fail "E2E-1: the provisioning key is Dev's throwaway key"
[[ $(<"$w/chroot.log") == "chroot $w/run/root update-grub"$'\n'"chroot $w/run/root /usr/bin/mkinitcpio -P" ]] ||
  fail "E2E-1: GRUB and the initramfs are rebuilt inside Dev's root: $(<"$w/chroot.log")"
grep -Fxq -- "--bind $w/run/boot $w/run/root/boot" "$w/mount.log" || fail "E2E-1: the chroot's /boot is Dev's proven Boot"
grep -Fxq 'What=/dev/mapper/root' "$w/systemd/sysroot.mount.d/omarchy-mac-encrypt.conf" || fail "E2E-1: sysroot follows the mapper"
[[ -z $(touched "$main_parts") ]] || fail "E2E-1: main is never mounted or opened: $(touched "$main_parts")"
[[ $(snapshot nvme0n1p5 nvme0n1p6 nvme0n1p7) == "$main_before" ]] || fail "E2E-1: nothing on main changes"
[[ ! -e $w/content/nvme0n1p6/omarchy/luks-key && ! -s $w/failed ]] || fail "E2E-1: no key on main's Boot and no refusal"
echo "ok - E2E-1: an anchored Dev boot encrypts p11 and GRUB names rd.luks.key=...:PARTUUID=<p10>, main untouched"

# ── the chroot only binds a Boot partition that was proven and remounted ──
if PATH="$stubs:$PATH" OMARCHY_MAC_ENCRYPT_FAILED_FILE=$tmp/chroot.failed OMARCHY_MAC_ENCRYPT_CONSOLE=/dev/null \
     BOOT_MNT=$tmp ESP_MNT=$tmp ROOT_MNT=$tmp/chroot BOOT_DEV=$tmp BOOT_WRITABLE=0 \
     bash -c 'source "$1"; omarchy_mac_encrypt_bind_chroot' bash "$SCRIPT" >"$tmp/chroot.out" 2>&1; then
  fail "the chroot must refuse a Boot partition that was never made writable after the slot checks"
fi
grep -Fq 'Boot partition node is absent; refusing to chroot' "$tmp/chroot.out" || fail "the chroot names the refusal"
echo 'ok - the finish chroot refuses an unproven Boot partition'
