#!/bin/bash
# Interrupted and failed shrinks before the first-boot conversion. Every block
# device command is a stub and the "file system" is a size in a text file.
set -euo pipefail

ROOT=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
SCRIPT=$ROOT/files/usr/lib/omarchy/initcpio/omarchy-mac-encrypt
FULL=209715200
SHRUNK=176160768
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

fail() {
  echo "not ok - $*" >&2
  cat "$tmp/out" "$tmp/calls" "$tmp/boot/omarchy/encrypt.state" >&2 2>/dev/null || true
  exit 1
}

mkdir -p "$tmp/bin" "$tmp/esp/omarchy" "$tmp/boot/omarchy"
printf 'format=1\nencrypt=1\n' >"$tmp/esp/omarchy/install.conf"

cat >"$tmp/bin/btrfs" <<'STUB'
#!/bin/bash
size=$(<"$CASE/fs-size")
case $2 in
  usage) printf 'Overall:\n    Device size:\t\t%s\n' "$size" ;;
  resize)
    [[ $3 == -32M ]] || exit 2
    echo "resize phase=$(sed -n 's/^phase=//p' "$CASE/boot/omarchy/encrypt.state")" >>"$CASE/calls"
    case $(<"$CASE/resize-mode") in
      error) echo 'ERROR: unable to resize' >&2; exit 1 ;;
      cut-before) kill -KILL "$PPID"; exit 1 ;;
      cut-after) echo $((size - 33554432)) >"$CASE/fs-size"; kill -KILL "$PPID"; exit 1 ;;
      ok) echo $((size - 33554432)) >"$CASE/fs-size" ;;
    esac
    ;;
  *) exit 2 ;;
esac
STUB
cat >"$tmp/bin/cryptsetup" <<'STUB'
#!/bin/bash
case $1 in
  isLuks) [[ -e $CASE/luks ]] ;;
  luksUUID) echo 00000000-0000-0000-0000-000000000001 ;;
  reencrypt)
    while (($#)); do
      [[ $1 != --device-size ]] || size=$2
      shift
    done
    echo "reencrypt $size" >>"$CASE/calls"
    if ((size + 33554432 > $(<"$CASE/part-size"))); then
      echo 'Reduced data size is larger than real device size.' >&2
      exit 1
    fi
    [[ ! -e $CASE/reencrypt-fails ]] || exit 1
    : >"$CASE/luks"
    ;;
  *) exit 2 ;;
esac
STUB
cat >"$tmp/bin/lsblk" <<'STUB'
#!/bin/bash
[[ " $* " != *" SIZE "* ]] || cat "$CASE/part-size"
STUB
cat >"$tmp/bin/blkid" <<'STUB'
#!/bin/bash
case " $* " in
  *" TYPE "*) echo btrfs ;;
  *" PARTUUID "*) echo test-part ;;
esac
STUB
for tool in mount umount udevadm; do
  printf '#!/bin/bash\nexit 0\n' >"$tmp/bin/$tool"
done
for tool in findmnt plymouth; do
  printf '#!/bin/bash\nexit 1\n' >"$tmp/bin/$tool"
done
chmod +x "$tmp/bin/"*

# One boot of the unit. Finding the root and configuring the opened system are
# replaced; the journal, shrink and conversion steps are the shipped ones.
boot() {
  : >"$tmp/calls"
  CASE=$tmp PATH="$tmp/bin:$PATH" OMARCHY_MAC_ENCRYPT_ESP=$tmp/esp OMARCHY_MAC_ENCRYPT_BOOT=$tmp/boot \
    OMARCHY_MAC_ENCRYPT_PROGRESS_FILE=$tmp/progress OMARCHY_MAC_ENCRYPT_FAILED_FILE=$tmp/failed \
    OMARCHY_MAC_ENCRYPT_CONSOLE=$tmp/console bash -c '
      source "$1"
      mkdir() { [[ ${*: -1} == /run/omarchy-mac-encrypt/* ]] || command mkdir "$@"; }
      omarchy_mac_encrypt_resolve_root() { ROOT_DEV=/dev/omarchy-test-root; }
      omarchy_mac_encrypt_check_root_device() { :; }
      omarchy_mac_encrypt_boot_keydev() { :; }
      omarchy_mac_encrypt_fresh_image() { :; }
      omarchy_mac_encrypt_finish() { omarchy_mac_encrypt_write_state configured; }
      omarchy_mac_encrypt_point_sysroot() { :; }
      omarchy_mac_encrypt_main
    ' bash "$SCRIPT" >"$tmp/out" 2>&1
}

# reset FS_SIZE [PHASE] [PART_SIZE]: a plaintext root, journaled when PHASE is set.
reset() {
  rm -f "$tmp/luks" "$tmp/reencrypt-fails" "$tmp/boot/omarchy/"*
  echo "$1" >"$tmp/fs-size"
  echo "${3:-$FULL}" >"$tmp/part-size"
  echo ok >"$tmp/resize-mode"
  [[ -z ${2:-} ]] ||
    printf 'format=1\nphase=%s\npartition=test-part\nluks_uuid=\n' "$2" >"$tmp/boot/omarchy/encrypt.state"
}

phase() { sed -n 's/^phase=//p' "$tmp/boot/omarchy/encrypt.state"; }
resizes() { grep -c '^resize' "$tmp/calls" || true; }

converted() {
  [[ $(phase) == configured && -e $tmp/luks ]] || fail "$1: the conversion finishes"
  [[ $(<"$tmp/fs-size") == "$SHRUNK" ]] || fail "$1: the file system gave up exactly 32 MiB"
  grep -Fxq "reencrypt $SHRUNK" "$tmp/calls" || fail "$1: cryptsetup gets the shrunk extent"
}

for partition in "$FULL" "$((FULL + 64 * 1024 * 1024))"; do
  reset "$FULL" "" "$partition"
  boot || fail "first boot converts on a $partition-byte partition"
  converted "first boot on a $partition-byte partition"
  [[ $(resizes) == 1 ]] || fail "a first boot shrinks once"
done
echo 'ok - first boot shrinks once and converts with or without spare partition space'

reset $FULL
echo error >"$tmp/resize-mode"
for attempt in first second; do
  if boot; then fail "a failed resize stops the $attempt boot"; fi
  [[ $(phase) == plaintext ]] || fail "a failed resize must not be journaled as phase=$(phase)"
  [[ $(resizes) == 1 ]] || fail "the $attempt boot tries the shrink"
  ! grep -q '^reencrypt' "$tmp/calls" || fail "an unshrunk file system must not reach cryptsetup"
done
echo ok >"$tmp/resize-mode"
boot || fail "a retry after a failed resize converts"
converted "retry after a failed resize"
[[ $(resizes) == 1 ]] || fail "the retry shrinks once"
echo 'ok - a failed resize is not journaled as shrunk and the next boot shrinks again'

for cut in cut-before cut-after; do
  reset $FULL
  echo "$cut" >"$tmp/resize-mode"
  if boot 2>/dev/null; then fail "$cut: the interrupted boot stops"; fi
  [[ $(phase) == plaintext ]] || fail "$cut: an unconfirmed resize must not be journaled as phase=$(phase)"
  echo ok >"$tmp/resize-mode"
  boot || fail "$cut: the next boot converts"
  converted "$cut"
done
[[ $(resizes) == 0 ]] || fail "a shrink that reached the disk is not repeated"
echo 'ok - an interruption on either side of the resize ends in one 32 MiB shrink'

for journaled in shrunk reencrypting; do
  reset $FULL "$journaled"
  boot || fail "phase=$journaled on an unshrunk file system recovers"
  converted "unshrunk phase=$journaled"
  [[ $(resizes) == 1 ]] || fail "phase=$journaled on an unshrunk file system shrinks once"

  reset $SHRUNK "$journaled"
  boot || fail "phase=$journaled resumes after a finished shrink"
  converted "shrunk phase=$journaled"
  [[ $(resizes) == 0 ]] || fail "phase=$journaled must not shrink twice"
done
echo 'ok - phase=shrunk and phase=reencrypting shrink only when the shrink is missing'

reset $FULL
: >"$tmp/reencrypt-fails"
if boot; then fail "a failed conversion stops the boot"; fi
[[ $(phase) == reencrypting ]] || fail "the conversion is journaled before cryptsetup runs"
rm "$tmp/reencrypt-fails"
boot || fail "a conversion that never started is retried"
converted "retried conversion"
[[ $(resizes) == 0 ]] || fail "a retried conversion must not shrink again"
echo 'ok - a conversion that failed before its header restarts from the shrunk extent'

for partition in unknown 0; do
  reset "$FULL" shrunk "$partition"
  if boot; then fail "partition size $partition must stop the boot"; fi
  [[ $(phase) == "shrunk" && ! -s $tmp/calls ]] || fail "nothing changes with partition size $partition"
done
reset 0 shrunk
if boot; then fail "a zero filesystem size must stop the boot"; fi
[[ $(phase) == "shrunk" && ! -s $tmp/calls ]] || fail "nothing changes with a zero filesystem size"
echo 'ok - invalid partition or filesystem sizes stop the retry before resize or conversion'
