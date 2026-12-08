#!/bin/bash
set -euo pipefail
source "$(dirname "$0")/base-test.sh"

# omarchy-vendorfw.sh reuses firmware staged by omarchy-vendorfw-initrd.sh
# before cryptsetup without remounting the ESP, re-extracting firmware.cpio,
# losing preloaded files, or leaking /run/omarchy-vendorfw-extract.
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

late_sh=$ROOT/files/usr/lib/omarchy/initcpio/omarchy-vendorfw.sh
early_sh=$ROOT/files/usr/lib/omarchy/initcpio/omarchy-vendorfw-initrd.sh

grep -Fq 'cp -a' "$early_sh" || fail 'early helper preserves hardlinks with cp -a'
grep -Fq 'cp -a' "$late_sh" || fail 'late helper preserves hardlinks with cp -a'
grep -Fq 'mount --bind' "$late_sh" || fail 'late helper reuses staged tmpfs with mount --bind'
grep -Fq 'umount "$extract"' "$late_sh" || fail 'late helper unmounts staged tmpfs to avoid leaking it in /run'

# Case 1b: a driver still holds /vendorfw (umount reports busy) -> detach it lazily, keep going.
busy_calls=$work/busy-calls
busy_stub=$work/busy-bin
mkdir -p "$busy_stub" "$work/busy-extract/apple" "$work/busy-dst" "$work/busy-vendorfw"
touch "$work/staged"
printf 'blob\n' >"$work/busy-extract/apple/fw.bin"
printf 'omarchy-vendorfw-extract %s tmpfs rw 0 0\nomarchy-vendorfw-extract %s tmpfs rw 0 0\n' \
  "$work/busy-extract" "$work/busy-vendorfw" >"$work/busy-mounts"
cat >"$busy_stub/mount" <<SH
#!/bin/sh
printf 'mount %s\n' "\$*" >>"$busy_calls"
exit 0
SH
cat >"$busy_stub/umount" <<SH
#!/bin/sh
printf 'umount %s\n' "\$*" >>"$busy_calls"
[ "\$1" = -l ] && exit 0
[ "\$1" = "$work/busy-vendorfw" ] && { echo "umount: \$1: target is busy." >&2; exit 32; }
exit 0
SH
chmod +x "$busy_stub"/{mount,umount}
: >"$busy_calls"
PATH="$busy_stub:$PATH" \
  OMARCHY_VENDORFW_EXTRACT="$work/busy-extract" \
  OMARCHY_VENDORFW_STAGED="$work/staged" \
  OMARCHY_VENDORFW_SYSROOT_DEST="$work/busy-dst" \
  OMARCHY_VENDORFW_PROC_MOUNTS="$work/busy-mounts" \
  OMARCHY_VENDORFW_DIR="$work/busy-vendorfw" \
  sh "$late_sh" || fail 'late helper survives a busy /vendorfw' "$(cat "$busy_calls")"
grep -Fxq "umount -l $work/busy-vendorfw" "$busy_calls" ||
  fail 'late helper detaches a busy /vendorfw lazily' "$(cat "$busy_calls")"
grep -Fxq "umount $work/busy-extract" "$busy_calls" ||
  fail 'late helper still unmounts the staged extract after a busy /vendorfw' "$(cat "$busy_calls")"


# Case 1: staged + both extract and /vendorfw bind-mounted -> bind-mount into sysroot and unmount both.
calls=$work/calls
stub=$work/bin
mkdir -p "$stub" "$work/extract/apple" "$work/dst" "$work/vendorfw"
touch "$work/staged"
printf 'blob\n' >"$work/extract/apple/fw.bin"
printf 'omarchy-vendorfw-extract %s tmpfs rw 0 0\nomarchy-vendorfw-extract %s tmpfs rw 0 0\n' \
  "$work/extract" "$work/vendorfw" >"$work/mounts"

cat >"$stub/mount" <<SH
#!/bin/sh
printf 'mount %s\n' "\$*" >>"$calls"
exit 0
SH
cat >"$stub/umount" <<SH
#!/bin/sh
printf 'umount %s\n' "\$*" >>"$calls"
exit 0
SH
cat >"$stub/cpio" <<SH
#!/bin/sh
printf 'cpio %s\n' "\$*" >>"$calls"
exit 99
SH
chmod +x "$stub"/{mount,umount,cpio}

: >"$calls"
PATH="$stub:$PATH" \
  OMARCHY_VENDORFW_EXTRACT="$work/extract" \
  OMARCHY_VENDORFW_STAGED="$work/staged" \
  OMARCHY_VENDORFW_SYSROOT_DEST="$work/dst" \
  OMARCHY_VENDORFW_PROC_MOUNTS="$work/mounts" \
  OMARCHY_VENDORFW_DIR="$work/vendorfw" \
  sh "$late_sh"

grep -Fxq "mount --bind $work/extract $work/dst" "$calls" ||
  fail 'late helper bind-mounts staged extract onto sysroot destination' "$(cat "$calls")"
grep -Fxq "umount $work/vendorfw" "$calls" ||
  fail 'late helper unmounts /vendorfw bind mount before switch-root' "$(cat "$calls")"
grep -Fxq "umount $work/extract" "$calls" ||
  fail 'late helper unmounts staged extract mountpoint' "$(cat "$calls")"
if grep -q '^cpio ' "$calls"; then
  fail 'late helper must not re-run cpio when early helper already staged firmware' "$(cat "$calls")"
fi
pass 'late helper reuses mounted staged tmpfs via bind-mount and cleans up'

# Case 2: staged + early helper merged into preloaded /vendorfw (not bind-mounted) -> copies merged /vendorfw with hardlinks intact.
work2=$work/case2
mkdir -p "$work2/extract/brcm" "$work2/vendorfw/keep" "$work2/vendorfw/brcm" "$work2/dst"
touch "$work2/staged"
printf 'omarchy-vendorfw-extract %s tmpfs rw 0 0\n' "$work2/extract" >"$work2/extract-only-mounts"
printf 'preloaded\n' >"$work2/vendorfw/keep/already-there.bin"
printf 'shared-firmware\n' >"$work2/vendorfw/brcm/a.bin"
ln "$work2/vendorfw/brcm/a.bin" "$work2/vendorfw/brcm/b.bin"

: >"$calls"
PATH="$stub:$PATH" \
  OMARCHY_VENDORFW_EXTRACT="$work2/extract" \
  OMARCHY_VENDORFW_STAGED="$work2/staged" \
  OMARCHY_VENDORFW_SYSROOT_DEST="$work2/dst" \
  OMARCHY_VENDORFW_PROC_MOUNTS="$work2/extract-only-mounts" \
  OMARCHY_VENDORFW_DIR="$work2/vendorfw" \
  sh "$late_sh"

[[ $(cat "$work2/dst/keep/already-there.bin") == preloaded ]] ||
  fail 'merged fallback preserves preloaded firmware from /vendorfw'
[[ -f $work2/dst/brcm/a.bin && -f $work2/dst/brcm/b.bin ]] ||
  fail 'merged fallback copies extracted firmware from /vendorfw'
inode_a=$(stat -c %i "$work2/dst/brcm/a.bin")
inode_b=$(stat -c %i "$work2/dst/brcm/b.bin")
[[ $inode_a == "$inode_b" ]] ||
  fail 'merged fallback preserves hardlinks' "inodes $inode_a vs $inode_b"
grep -Fxq "umount $work2/extract" "$calls" ||
  fail 'merged fallback unmounts leftover extract mountpoint if still mounted' "$(cat "$calls")"
[[ ! -e $work2/extract ]] ||
  fail 'merged fallback removes leftover extract directory'
if grep -q '^cpio ' "$calls"; then
  fail 'merged fallback must not re-run cpio when early helper already staged firmware' "$(cat "$calls")"
fi
pass 'merged fallback preserves preloaded files and hardlinks and cleans up leftover extract'

# Late unit is scoped to the initramfs.
late_unit=$ROOT/files/usr/lib/omarchy/initcpio/omarchy-vendorfw.service
grep -Fxq 'ConditionPathExists=/etc/initrd-release' "$late_unit" ||
  fail 'omarchy-vendorfw.service is gated by ConditionPathExists=/etc/initrd-release'
if command -v systemd-analyze >/dev/null 2>&1; then
  verify_root=$work/verify-root
  mkdir -p "$verify_root/usr/lib/systemd/system" "$verify_root/usr/lib/omarchy/initcpio"
  cp "$late_unit" "$verify_root/usr/lib/systemd/system/omarchy-vendorfw.service"
  cp "$late_sh" "$verify_root/usr/lib/omarchy/initcpio/omarchy-vendorfw.sh"
  chmod +x "$verify_root/usr/lib/omarchy/initcpio/omarchy-vendorfw.sh"
  verify_out=$(systemd-analyze --root="$verify_root" --man=no verify omarchy-vendorfw.service 2>&1) ||
    fail 'systemd-analyze verify accepts omarchy-vendorfw.service' "$verify_out"
fi
pass 'omarchy-vendorfw.service carries ConditionPathExists=/etc/initrd-release'

# Build a real firmware.cpio archive for fallback ESP extraction cases.
# Support both GNU cpio and libarchive's bsdcpio (shipped in CI's Arch container).
cpio_bin=$(command -v cpio || command -v bsdcpio || true)
[[ -n $cpio_bin ]] || fail 'cpio or bsdcpio is available to build firmware.cpio fixture'
esp_partuuid=5e1f0c2a-0d6b-4c3e-9a7f-1b2c3d4e5f60
cpio_src=$work/cpio-src
mkdir -p "$cpio_src/vendorfw/brcm"
printf 'wifi-blob\n' >"$cpio_src/vendorfw/brcm/brcmfmac.bin"
(cd "$cpio_src" && find . -print | "$cpio_bin" -o -H newc --quiet) >"$work/firmware.cpio"

# Case 3: ESP already mounted (multiple targets, first with spaces) -> reuse existing mount and never mount or unmount it.
work3=$work/case3
existing_esp="$work3/existing esp"
mkdir -p "$work3/bin" "$existing_esp/vendorfw" "$work3/root" "$work3/dst"
cp "$work/firmware.cpio" "$existing_esp/vendorfw/firmware.cpio"
printf '%s\0' "$esp_partuuid" >"$work3/dt-esp"
calls3=$work3/calls
: >"$calls3"
cat >"$work3/bin/findmnt" <<SH
#!/bin/sh
printf 'findmnt %s\n' "\$*" >>"$calls3"
printf '%s\n%s\n' "$existing_esp" "$work3/second-esp"
SH
cat >"$work3/bin/mount" <<SH
#!/bin/sh
printf 'mount %s\n' "\$*" >>"$calls3"
exit 0
SH
cat >"$work3/bin/umount" <<SH
#!/bin/sh
printf 'umount %s\n' "\$*" >>"$calls3"
exit 0
SH
chmod +x "$work3/bin"/{findmnt,mount,umount}
ln -s "$cpio_bin" "$work3/bin/cpio"

PATH="$work3/bin:$PATH" \
  OMARCHY_VENDORFW_STAGED="$work3/no-staged" \
  OMARCHY_VENDORFW_DEVICE_TREE_ESP="$work3/dt-esp" \
  OMARCHY_VENDORFW_ESP_MOUNT="$work3/temp-esp" \
  OMARCHY_VENDORFW_EXTRACT_ROOT="$work3/root" \
  OMARCHY_VENDORFW_DIR="$work3/root/vendorfw" \
  OMARCHY_VENDORFW_SYSROOT_DEST="$work3/dst" \
  sh "$late_sh" || fail 'already-mounted ESP case exits 0' "$(cat "$calls3")"

[[ $(cat "$work3/dst/brcm/brcmfmac.bin") == wifi-blob ]] ||
  fail 'already-mounted ESP extracts and copies firmware to sysroot'
grep -Fxq "findmnt -fnluo TARGET -S PARTUUID=$esp_partuuid" "$calls3" ||
  fail 'late helper queries findmnt by ESP PARTUUID' "$(cat "$calls3")"
if grep -q "^mount .*PARTUUID=$esp_partuuid" "$calls3"; then
  fail 'already-mounted ESP must not be mounted again' "$(cat "$calls3")"
fi
grep -Fxq "mount -t tmpfs -o mode=0755 vendorfw $work3/dst" "$calls3" ||
  fail 'already-mounted ESP still mounts sysroot vendorfw tmpfs' "$(cat "$calls3")"
if grep -q '^umount ' "$calls3"; then
  fail 'already-mounted ESP must never be unmounted' "$(cat "$calls3")"
fi
[[ -d $existing_esp ]] || fail 'existing ESP mount directory stays intact'
[[ ! -e $work3/temp-esp ]] || fail 'temporary ESP mountpoint is not created when reusing an existing mount'
pass 'already-mounted ESP is reused without remounting or unmounting'

# Case 4: ESP not mounted -> mounts RO, extracts firmware, unmounts and removes temp mountpoint.
work4=$work/case4
mkdir -p "$work4/bin" "$work4/esp-src/vendorfw" "$work4/root" "$work4/dst"
cp "$work/firmware.cpio" "$work4/esp-src/vendorfw/firmware.cpio"
printf '%s\0' "$esp_partuuid" >"$work4/dt-esp"
calls4=$work4/calls
: >"$calls4"
cat >"$work4/bin/findmnt" <<SH
#!/bin/sh
printf 'findmnt %s\n' "\$*" >>"$calls4"
exit 1
SH
cat >"$work4/bin/mount" <<SH
#!/bin/sh
printf 'mount %s\n' "\$*" >>"$calls4"
case " \$* " in
  *" -t tmpfs "*) exit 0 ;;
esac
last=
for last; do :; done
cp -a "$work4/esp-src"/. "\$last"/
exit 0
SH
cat >"$work4/bin/umount" <<SH
#!/bin/sh
printf 'umount %s\n' "\$*" >>"$calls4"
rm -rf "\${1:?}"/*
exit 0
SH
chmod +x "$work4/bin"/{findmnt,mount,umount}
ln -s "$cpio_bin" "$work4/bin/cpio"

PATH="$work4/bin:$PATH" \
  OMARCHY_VENDORFW_STAGED="$work4/no-staged" \
  OMARCHY_VENDORFW_DEVICE_TREE_ESP="$work4/dt-esp" \
  OMARCHY_VENDORFW_ESP_MOUNT="$work4/temp-esp" \
  OMARCHY_VENDORFW_EXTRACT_ROOT="$work4/root" \
  OMARCHY_VENDORFW_DIR="$work4/root/vendorfw" \
  OMARCHY_VENDORFW_SYSROOT_DEST="$work4/dst" \
  sh "$late_sh" || fail 'unmounted ESP case exits 0' "$(cat "$calls4")"

[[ $(cat "$work4/dst/brcm/brcmfmac.bin") == wifi-blob ]] ||
  fail 'unmounted ESP extracts and copies firmware to sysroot'
grep -Fxq "mount -o ro PARTUUID=$esp_partuuid $work4/temp-esp" "$calls4" ||
  fail 'unmounted ESP is mounted read-only by PARTUUID' "$(cat "$calls4")"
grep -Fxq "umount $work4/temp-esp" "$calls4" ||
  fail 'unmounted ESP is unmounted after extraction' "$(cat "$calls4")"
[[ ! -d $work4/temp-esp ]] || fail 'temporary ESP mountpoint is removed after unmount'
pass 'unmounted ESP mounts read-only, extracts firmware, and unmounts cleanly'

# Case 5: mount fails -> logs non-fatal message, cleans up empty mountpoint, exits 0.
work5=$work/case5
mkdir -p "$work5/bin" "$work5/root" "$work5/dst"
printf '%s\0' "$esp_partuuid" >"$work5/dt-esp"
calls5=$work5/calls
err5=$work5/stderr
: >"$calls5"
cat >"$work5/bin/findmnt" <<SH
#!/bin/sh
printf 'findmnt %s\n' "\$*" >>"$calls5"
exit 1
SH
cat >"$work5/bin/mount" <<SH
#!/bin/sh
printf 'mount %s\n' "\$*" >>"$calls5"
echo "mount: \$4: already mounted or unavailable" >&2
exit 32
SH
cat >"$work5/bin/umount" <<SH
#!/bin/sh
printf 'umount %s\n' "\$*" >>"$calls5"
exit 0
SH
chmod +x "$work5/bin"/{findmnt,mount,umount}

PATH="$work5/bin:$PATH" \
  OMARCHY_VENDORFW_STAGED="$work5/no-staged" \
  OMARCHY_VENDORFW_DEVICE_TREE_ESP="$work5/dt-esp" \
  OMARCHY_VENDORFW_ESP_MOUNT="$work5/temp-esp" \
  OMARCHY_VENDORFW_EXTRACT_ROOT="$work5/root" \
  OMARCHY_VENDORFW_DIR="$work5/root/vendorfw" \
  OMARCHY_VENDORFW_SYSROOT_DEST="$work5/dst" \
  sh "$late_sh" 2>"$err5" || fail 'failed ESP mount must exit 0 non-fatally' "$(cat "$err5")"

grep -Fq "PARTUUID=$esp_partuuid" "$err5" ||
  fail 'failed ESP mount logs the PARTUUID to stderr' "$(cat "$err5")"
[[ ! -d $work5/temp-esp ]] || fail 'failed ESP mount cleans up empty temp mountpoint'
if grep -q '^umount ' "$calls5"; then
  fail 'failed ESP mount must not call umount' "$(cat "$calls5")"
fi
if grep -q 'tmpfs' "$calls5"; then
  fail 'failed ESP mount must not mount sysroot vendorfw tmpfs' "$(cat "$calls5")"
fi
pass 'failed ESP mount logs non-fatally, cleans up temp mountpoint, and exits 0'
