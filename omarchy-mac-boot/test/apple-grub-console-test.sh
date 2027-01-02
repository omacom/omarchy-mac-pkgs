#!/bin/bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/base-test.sh"

test_tmp=$(mktemp -d)
trap 'rm -rf "$test_tmp"' EXIT
mkdir -p "$test_tmp/bin"
cat >"$test_tmp/bin/sudo" <<'STUB'
#!/bin/bash
exec "$@"
STUB
printf '#!/bin/bash\nexit "${TEST_NOT_APPLE:-0}"\n' >"$test_tmp/bin/omarchy-hw-apple-silicon"
printf '#!/bin/bash\nexit "${TEST_NOT_LIMINE:-1}"\n' >"$test_tmp/bin/omarchy-mac-limine-active"
for name in grub-probe grub-mkconfig; do
  printf '#!/bin/bash\nexit 0\n' >"$test_tmp/bin/$name"
done
for name in update-grub omarchy-mac-boot-update; do
  cat >"$test_tmp/bin/$name" <<'STUB'
#!/bin/bash
echo "${0##*/}" >>"$TEST_CALLS"
exit "${TEST_UPDATE_FAILURE:-0}"
STUB
done
chmod +x "$test_tmp/bin"/*
# Keep the existing GRUB checks independent of the host's kernel package.
cat >"$test_tmp/bin/omarchy-mac-kernel" <<'STUB'
#!/bin/bash
printf '%s\n' linux-asahi
STUB
chmod +x "$test_tmp/bin/omarchy-mac-kernel"
export PATH="$test_tmp/bin:$ROOT/bin:$PATH" TEST_CALLS="$test_tmp/calls"
export OMARCHY_GRUB_DEFAULT="$test_tmp/grub" OMARCHY_GRUB_CONSOLE_PENDING="$test_tmp/state/pending"
export OMARCHY_CRYPTTAB_INITRAMFS="$test_tmp/crypttab.initramfs" OMARCHY_CRYPTTAB="$test_tmp/crypttab"
export OMARCHY_MKINITCPIO_CONF_DIR="$test_tmp/mkinitcpio.conf.d" OMARCHY_MKINITCPIO_PRESET_DIR="$test_tmp/presets"
export OMARCHY_MKINITCPIO_KERNEL=linux-asahi
# No host device tree, systemd or kernel parameters: the M4 cases write their own.
printf '#!/bin/bash\nexit "${TEST_CHROOT:-1}"\n' >"$test_tmp/bin/systemd-detect-virt"
chmod +x "$test_tmp/bin/systemd-detect-virt"
mkdir -p "$test_tmp/run-systemd"
export OMARCHY_SYSTEMD_RUN="$test_tmp/run-systemd" OMARCHY_DEVICE_TREE_COMPATIBLE="$test_tmp/compatible"
export OMARCHY_APPLE_DART_PARAMETERS="$test_tmp/apple_dart"
systemd_conf="$ROOT/test/fixtures/mkinitcpio/systemd.conf"
busybox_conf="$ROOT/test/fixtures/mkinitcpio/busybox-encrypt.conf"
run() {
  OMARCHY_MKINITCPIO_CONF="${MKINITCPIO_CONF:-$systemd_conf}" bash -e -c 'source "$1"' _ "$ROOT/setup/grub-console.sh"
}
cat >"$test_tmp/grub" <<'CONF'
GRUB_VIDEO_BACKEND="obsolete"
GRUB_CMDLINE_LINUX="ignored"
#GRUB_VIDEO_BACKEND="unused"
GRUB_VIDEO_BACKEND="old"
GRUB_CMDLINE_LINUX="rd.luks.uuid=luks-id rootflags=subvol=@"
GRUB_CMDLINE_LINUX_DEFAULT="quiet splash"
GRUB_FONT="/keep/font.pf2"
CONF
cp "$test_tmp/grub" "$test_tmp/original"
TEST_NOT_APPLE=1 run
OMARCHY_MAC_IMAGE_BUILD=1 run
cmp -s "$test_tmp/grub" "$test_tmp/original" || fail "non-Apple and deferred image paths are untouched"
[[ ! -e $TEST_CALLS ]] || fail "deferred runs do not update boot files"
pass "non-Apple and image preparation remain unchanged"

if TEST_UPDATE_FAILURE=7 run; then fail "failed regeneration is reported"; fi
[[ -e $OMARCHY_GRUB_CONSOLE_PENDING ]] || fail "failed regeneration remains pending"
grep -Fxq 'GRUB_VIDEO_BACKEND="efi_gop"' "$test_tmp/grub" || fail "GOP backend is pinned"
(( $(grep -c '^GRUB_VIDEO_BACKEND=' "$test_tmp/grub") == 1 )) || fail "duplicate backend assignments are collapsed"
grep -Fxq 'GRUB_CMDLINE_LINUX="rd.luks.uuid=luks-id rootflags=subvol=@,x-systemd.device-timeout=0"' "$test_tmp/grub" || fail "last cmdline and encryption options are preserved, the wait joining its rootflags="
grep -Fxq 'GRUB_FONT="/keep/font.pf2"' "$test_tmp/grub" || fail "visual settings remain untouched"
run
[[ ! -e $OMARCHY_GRUB_CONSOLE_PENDING ]] || fail "successful retry clears pending regeneration"
(( $(wc -l <"$TEST_CALLS") == 2 )) || fail "retry regenerates unchanged defaults"
run
(( $(wc -l <"$TEST_CALLS") == 2 )) || fail "configured defaults are idempotent"
pass "GOP and root wait preserve effective cmdline and retry regeneration"

# Existing Limine installs need their UKI rebuilt from the edited defaults.
sed -i 's/,x-systemd.device-timeout=0//' "$test_tmp/grub"
TEST_NOT_LIMINE=0 run
[[ $(tail -n 1 "$TEST_CALLS") == "omarchy-mac-boot-update" ]] || fail "Limine command-line edits rebuild the active UKI"
pass "active Limine uses the coordinated boot updater"

# The same defaults are required by a fresh image with no GRUB installed.
sed -i 's/,x-systemd.device-timeout=0//' "$test_tmp/grub"
OMARCHY_GRUB_PROBE=omarchy-test-no-grub run
(( $(wc -l <"$TEST_CALLS") == 3 )) || fail "a fresh no-GRUB image does not regenerate GRUB"
grep -Fq 'rootflags=subvol=@,x-systemd.device-timeout=0' "$test_tmp/grub" || fail "no-GRUB image still gets the root wait"
pass "fresh no-GRUB images receive shared command-line defaults"

# A systemd initramfs merges every rootflags=, so the wait joins a rootflags=
# the line already has; mkinitcpio's busybox init keeps only the last one,
# which would drop 10_linux's rootflags=subvol=@, so there the wait never goes
# on and an old one comes off (omarchy-mx-mac #238/#248).
printf 'GRUB_VIDEO_BACKEND="efi_gop"\nGRUB_CMDLINE_LINUX="zswap.enabled=0"\n' >"$test_tmp/grub"
run
grep -Fxq 'GRUB_CMDLINE_LINUX="zswap.enabled=0 rootflags=x-systemd.device-timeout=0"' "$test_tmp/grub" ||
  fail "a systemd initramfs gets the wait as its own rootflags=" "$(cat "$test_tmp/grub")"
run
(( $(grep -c 'x-systemd.device-timeout=0' "$test_tmp/grub") == 1 )) || fail "the wait is not added twice"
pass "on a systemd initramfs the wait never adds a second rootflags= beside the Mac's own"

printf 'GRUB_VIDEO_BACKEND="efi_gop"\nGRUB_CMDLINE_LINUX=""\nGRUB_CMDLINE_LINUX_DEFAULT="loglevel=3 cryptdevice=UUID=0422663f:root:allow-discards"\n' >"$test_tmp/grub"
cp "$test_tmp/grub" "$test_tmp/busybox-original"
MKINITCPIO_CONF=$busybox_conf run
cmp -s "$test_tmp/grub" "$test_tmp/busybox-original" || fail "a busybox initramfs gets no second rootflags=" "$(cat "$test_tmp/grub")"
printf 'GRUB_VIDEO_BACKEND="efi_gop"\nGRUB_CMDLINE_LINUX="zswap.enabled=0 rootflags=x-systemd.device-timeout=0 rootflags=noatime,x-systemd.device-timeout=0"\n' >"$test_tmp/grub"
MKINITCPIO_CONF=$busybox_conf run
grep -Fxq 'GRUB_CMDLINE_LINUX="zswap.enabled=0 rootflags=noatime"' "$test_tmp/grub" ||
  fail "the wait comes off a busybox Mac's line" "$(cat "$test_tmp/grub")"
pass "a busybox initramfs gets no root-device wait, and loses one it had"

# The HOOKS mkinitcpio builds with include the drop-ins, in version order, and
# a preset that names its configuration builds without them.
mkdir -p "$OMARCHY_MKINITCPIO_CONF_DIR"
printf 'HOOKS=(base udev block filesystems)\n' >"$test_tmp/stock.conf"
printf 'HOOKS=(base systemd block filesystems)\n' >"$OMARCHY_MKINITCPIO_CONF_DIR/91-test.conf"
printf 'GRUB_VIDEO_BACKEND="efi_gop"\nGRUB_CMDLINE_LINUX="zswap.enabled=0"\n' >"$test_tmp/grub"
MKINITCPIO_CONF="$test_tmp/stock.conf" run
grep -Fxq 'GRUB_CMDLINE_LINUX="zswap.enabled=0 rootflags=x-systemd.device-timeout=0"' "$test_tmp/grub" ||
  fail "a drop-in that makes the initramfs systemd keeps the wait" "$(cat "$test_tmp/grub")"
printf 'HOOKS=(base udev block encrypt filesystems)\n' >"$OMARCHY_MKINITCPIO_CONF_DIR/100-local.conf"
printf 'GRUB_VIDEO_BACKEND="efi_gop"\nGRUB_CMDLINE_LINUX="zswap.enabled=0"\n' >"$test_tmp/grub"
MKINITCPIO_CONF="$test_tmp/stock.conf" run
grep -Fxq 'GRUB_CMDLINE_LINUX="zswap.enabled=0"' "$test_tmp/grub" || fail "100-local.conf applies after 91-test.conf" "$(cat "$test_tmp/grub")"
rm "$OMARCHY_MKINITCPIO_CONF_DIR/100-local.conf"
mkdir -p "$OMARCHY_MKINITCPIO_PRESET_DIR"
# Presets are Bash: quote paths, and exercise a space even in CI checkouts
# whose own paths contain none.
preset_config="$test_tmp/preset config.conf"
cp "$busybox_conf" "$preset_config"
printf 'PRESETS=(default)\nALL_config=%q\n' "$preset_config" >"$OMARCHY_MKINITCPIO_PRESET_DIR/linux-asahi.preset"
MKINITCPIO_CONF="$test_tmp/stock.conf" run
grep -Fxq 'GRUB_CMDLINE_LINUX="zswap.enabled=0"' "$test_tmp/grub" || fail "the preset's configuration, without drop-ins, decides" "$(cat "$test_tmp/grub")"
rm -rf "$OMARCHY_MKINITCPIO_CONF_DIR" "$OMARCHY_MKINITCPIO_PRESET_DIR"
MKINITCPIO_CONF="$test_tmp/missing.conf" run
grep -Fxq 'GRUB_CMDLINE_LINUX="zswap.enabled=0 rootflags=x-systemd.device-timeout=0"' "$test_tmp/grub" ||
  fail "an unreadable configuration keeps the wait, as every image boots systemd" "$(cat "$test_tmp/grub")"
pass "the initramfs kind comes from the preset, mkinitcpio.conf and its drop-ins in mkinitcpio's order"

# The M4 Macs' native display: both switches, only where the running kernel has them.
display='apple_dart.j713_dcp=1 apple_dart.j713_display=1'
printf 'apple,j604\0apple,t8132\0apple,arm-platform\0' >"$test_tmp/compatible"
mkdir -p "$OMARCHY_APPLE_DART_PARAMETERS"
touch "$OMARCHY_APPLE_DART_PARAMETERS/j713_dcp" "$OMARCHY_APPLE_DART_PARAMETERS/j713_display"
rm -f "$TEST_CALLS"
printf 'GRUB_VIDEO_BACKEND="efi_gop"\nGRUB_CMDLINE_LINUX="rd.luks.uuid=luks-id rootflags=subvol=@,x-systemd.device-timeout=0"\nGRUB_CMDLINE_LINUX_DEFAULT="quiet splash"\n' >"$test_tmp/grub"
if TEST_UPDATE_FAILURE=7 TEST_NOT_LIMINE=0 run; then fail "a failed M4 rebuild is reported"; fi
[[ -e $OMARCHY_GRUB_CONSOLE_PENDING ]] || fail "a failed M4 rebuild stays pending"
grep -Fxq "GRUB_CMDLINE_LINUX=\"rd.luks.uuid=luks-id rootflags=subvol=@,x-systemd.device-timeout=0 $display\"" "$test_tmp/grub" ||
  fail "an M4 gets both display switches after its own options" "$(cat "$test_tmp/grub")"
TEST_NOT_LIMINE=0 run
[[ ! -e $OMARCHY_GRUB_CONSOLE_PENDING ]] || fail "a successful M4 retry clears the pending state"
[[ $(tail -n 1 "$TEST_CALLS") == omarchy-mac-boot-update ]] || fail "an M4 on Limine rebuilds its UKI"
cp "$test_tmp/grub" "$test_tmp/m4-configured"
calls=$(wc -l <"$TEST_CALLS")
run
cmp -s "$test_tmp/grub" "$test_tmp/m4-configured" || fail "the M4 defaults are idempotent"
[[ $(wc -l <"$TEST_CALLS") == "$calls" ]] || fail "a configured M4 is not rebuilt again"
pass "an M4 whose kernel has the display switches gets both, with retry and idempotence"

printf 'UUID=test-root / btrfs subvol=@ 0 0\n' >"$test_tmp/fstab"
printf 'KERNEL_CMDLINE[default]=""\n' >"$test_tmp/limine"
mkdir -p "$test_tmp/limine-entry-tool.d"
OMARCHY_LIMINE_DEFAULT="$test_tmp/limine" OMARCHY_FSTAB="$test_tmp/fstab" OMARCHY_LIMINE_DROPINS="$test_tmp/limine-entry-tool.d" \
  bash "$ROOT/bin/omarchy-mac-limine-cmdline"
grep -Eq "^KERNEL_CMDLINE\[default\]\+?=\".* $display quiet splash\"$" "$test_tmp/limine" ||
  fail "Limine's entry gets the display switches from the GRUB defaults" "$(cat "$test_tmp/limine")"
[[ $(grep -o 'apple_dart\.j713_d' "$test_tmp/limine" | wc -l) == 2 ]] || fail "Limine carries each switch once"
pass "the shared GRUB defaults carry the display switches into Limine"

# An Omarchy image's first boot: the defaults finalize-root writes.
printf 'GRUB_VIDEO_BACKEND="efi_gop"\nGRUB_CMDLINE_LINUX="zswap.enabled=0 rootfstype=btrfs"\nGRUB_CMDLINE_LINUX_DEFAULT="quiet splash loglevel=0"\n' >"$test_tmp/grub"
run
grep -Fxq "GRUB_CMDLINE_LINUX=\"zswap.enabled=0 rootfstype=btrfs rootflags=x-systemd.device-timeout=0 $display\"" "$test_tmp/grub" ||
  fail "an image's first boot on an M4 gets the switches with the root wait" "$(cat "$test_tmp/grub")"
printf 'GRUB_VIDEO_BACKEND="efi_gop"\nGRUB_CMDLINE_LINUX=""\n' >"$test_tmp/grub"
MKINITCPIO_CONF=$busybox_conf run
grep -Fxq "GRUB_CMDLINE_LINUX=\"$display\"" "$test_tmp/grub" || fail "a busybox M4 gets the switches alone" "$(cat "$test_tmp/grub")"
pass "an image's first boot and a busybox initramfs get the switches"

for choice in apple_dart.j713_dcp=0 apple_dart.j713_display=0 apple-dart.j713-dcp=0 apple_dart.j713_display apple_dart.j713_dcp=1; do
  for variable in GRUB_CMDLINE_LINUX GRUB_CMDLINE_LINUX_DEFAULT; do
    if [[ $variable == "GRUB_CMDLINE_LINUX" ]]; then
      printf 'GRUB_VIDEO_BACKEND="efi_gop"\nGRUB_CMDLINE_LINUX="rootflags=subvol=@,x-systemd.device-timeout=0 %s"\n' "$choice" >"$test_tmp/grub"
    else
      printf 'GRUB_VIDEO_BACKEND="efi_gop"\nGRUB_CMDLINE_LINUX="rootflags=subvol=@,x-systemd.device-timeout=0"\n' >"$test_tmp/grub"
      printf '%s="quiet %s"\n' "$variable" "$choice" >>"$test_tmp/grub"
    fi
    cp "$test_tmp/grub" "$test_tmp/owner"
    run
    cmp -s "$test_tmp/grub" "$test_tmp/owner" || fail "the owner's $choice in $variable keeps both switches as they are" "$(cat "$test_tmp/grub")"
  done
done
pass "an owner's own value for either switch, in either variable, is kept and nothing is added"

no_display() {
  printf 'GRUB_VIDEO_BACKEND="efi_gop"\nGRUB_CMDLINE_LINUX="rootflags=subvol=@,x-systemd.device-timeout=0"\n' >"$test_tmp/grub"
  cp "$test_tmp/grub" "$test_tmp/before"
  run
  cmp -s "$test_tmp/grub" "$test_tmp/before" || fail "$1" "$(cat "$test_tmp/grub")"
}
rm "$OMARCHY_APPLE_DART_PARAMETERS/j713_display"
no_display "a kernel with only one switch gets neither"
rm -r "$OMARCHY_APPLE_DART_PARAMETERS"
no_display "a kernel without the switches gets nothing"
mkdir -p "$OMARCHY_APPLE_DART_PARAMETERS"
touch "$OMARCHY_APPLE_DART_PARAMETERS/j713_dcp" "$OMARCHY_APPLE_DART_PARAMETERS/j713_display"
printf 'apple,j613\0apple,t8122\0apple,arm-platform\0' >"$test_tmp/compatible"
no_display "an M3 Air gets nothing"
printf 'apple,j604\0apple,t8132x\0' >"$test_tmp/compatible"
no_display "only the whole compatible apple,t8132 counts"
rm "$test_tmp/compatible"
no_display "a Mac without a readable device tree gets nothing"
printf 'apple,j604\0apple,t8132\0apple,arm-platform\0' >"$test_tmp/compatible"
TEST_CHROOT=0 no_display "a chroot gets nothing"
OMARCHY_SYSTEMD_RUN="$test_tmp/no-systemd" no_display "a root without a booted systemd gets nothing"
OMARCHY_MAC_IMAGE_BUILD=1 no_display "an image build gets nothing"
pass "nothing changes without both switches in the running kernel, off an M4, or outside the booted Mac"

# Off an M4 from here, so the display switches stay out of these lines.
rm -f "$test_tmp/compatible"
# Aurora uses host mixed-page support; Asahi's muvm Steam path does not.
cat >"$test_tmp/bin/omarchy-mac-kernel" <<'STUB'
#!/bin/bash
printf '%s\n' "${TEST_KERNEL:-linux-aurora}"
STUB
chmod +x "$test_tmp/bin/omarchy-mac-kernel"
printf 'GRUB_VIDEO_BACKEND="efi_gop"\nGRUB_CMDLINE_LINUX="rd.luks.uuid=luks-id rootflags=subvol=@"\nGRUB_CMDLINE_LINUX_DEFAULT="quiet splash"\n' >"$test_tmp/grub"
if TEST_UPDATE_FAILURE=7 run; then fail "failed Aurora boot rebuild is reported"; fi
[[ -e $OMARCHY_GRUB_CONSOLE_PENDING ]] || fail "Aurora rebuild failure stays pending"
grep -Fxq 'GRUB_CMDLINE_LINUX="rd.luks.uuid=luks-id rootflags=subvol=@,x-systemd.device-timeout=0 user4k=on"' "$test_tmp/grub" ||
  fail "Aurora enables user4k without losing root or encryption flags"
TEST_NOT_LIMINE=0 run
[[ ! -e $OMARCHY_GRUB_CONSOLE_PENDING ]] || fail "successful Aurora retry clears pending state"
[[ $(tail -n 1 "$TEST_CALLS") == omarchy-mac-boot-update ]] || fail "Aurora retries the active Limine rebuild"
cp "$test_tmp/grub" "$test_tmp/aurora-configured"
calls=$(wc -l <"$TEST_CALLS")
run
cmp -s "$test_tmp/grub" "$test_tmp/aurora-configured" || fail "Aurora defaults are idempotent"
[[ $(wc -l <"$TEST_CALLS") == "$calls" ]] || fail "Aurora does not rebuild again when configured"
pass "Aurora enables user4k for both loaders with retry and idempotence"

printf 'UUID=test-root / btrfs subvol=@ 0 0\n' >"$test_tmp/fstab"
printf 'KERNEL_CMDLINE[default]=""\n' >"$test_tmp/limine"
# No host limine-entry-tool drop-ins, and either assignment form the helper writes.
mkdir -p "$test_tmp/limine-entry-tool.d"
OMARCHY_LIMINE_DEFAULT="$test_tmp/limine" OMARCHY_FSTAB="$test_tmp/fstab" OMARCHY_LIMINE_DROPINS="$test_tmp/limine-entry-tool.d" \
  bash "$ROOT/bin/omarchy-mac-limine-cmdline"
grep -Exq 'KERNEL_CMDLINE\[default\]\+?="root=UUID=test-root rw rootflags=subvol=@,x-systemd.device-timeout=0 rd\.luks\.uuid=luks-id user4k=on quiet splash"' "$test_tmp/limine" ||
  fail "Limine receives user4k and the existing root/encryption options" "$(cat "$test_tmp/limine")"
[[ $(grep -o 'user4k=' "$test_tmp/limine" | wc -l) == 1 ]] || fail "Limine carries user4k once"
pass "the shared GRUB defaults carry user4k into Limine"

# An Omarchy Mac image's first boot: the defaults finalize-root writes.
printf 'GRUB_VIDEO_BACKEND="efi_gop"\nGRUB_CMDLINE_LINUX="zswap.enabled=0 rootfstype=btrfs"\nGRUB_CMDLINE_LINUX_DEFAULT="quiet splash loglevel=0"\n' >"$test_tmp/grub"
TEST_NOT_LIMINE=0 run
grep -Fxq 'GRUB_CMDLINE_LINUX="zswap.enabled=0 rootfstype=btrfs rootflags=x-systemd.device-timeout=0 user4k=on"' "$test_tmp/grub" ||
  fail "an image's first boot gets user4k with the root wait" "$(cat "$test_tmp/grub")"
TEST_NOT_LIMINE=0 run
[[ $(grep -o 'user4k=' "$test_tmp/grub" | wc -l) == 1 ]] || fail "a second setup-boot does not repeat user4k"
pass "an image's first boot gets user4k once"

for choice in off on 0 1; do
  for variable in GRUB_CMDLINE_LINUX GRUB_CMDLINE_LINUX_DEFAULT; do
    printf 'GRUB_VIDEO_BACKEND="efi_gop"\nGRUB_CMDLINE_LINUX="rootflags=subvol=@,x-systemd.device-timeout=0"\n' >"$test_tmp/grub"
    printf '%s="quiet user4k=%s"\n' "$variable" "$choice" >>"$test_tmp/grub"
    run
    grep -q "user4k=$choice" "$test_tmp/grub" || fail "explicit user4k=$choice survives in $variable"
    [[ $(grep -o 'user4k=' "$test_tmp/grub" | wc -l) == 1 ]] || fail "an explicit user4k choice is not duplicated"
  done
done
pass "explicit user4k choices in either GRUB variable are preserved"

printf 'GRUB_VIDEO_BACKEND="efi_gop"\nGRUB_CMDLINE_LINUX="rootflags=subvol=@,x-systemd.device-timeout=0"\n' >"$test_tmp/grub"
TEST_KERNEL=linux-asahi run
! grep -q 'user4k=' "$test_tmp/grub" || fail "Asahi keeps its existing host page policy"
TEST_KERNEL=unknown run
! grep -q 'user4k=' "$test_tmp/grub" || fail "an unknown kernel does not acquire Aurora's policy"
printf 'GRUB_VIDEO_BACKEND="efi_gop"\nGRUB_CMDLINE_LINUX=""\n' >"$test_tmp/grub"
MKINITCPIO_CONF=$busybox_conf run
grep -Fxq 'GRUB_CMDLINE_LINUX="user4k=on"' "$test_tmp/grub" || fail "busybox Aurora gets user4k without the systemd root wait"
pass "user4k is Aurora-specific and works with a busybox initramfs"

# An Aurora M4 gets the user4k word and both display switches in one line.
printf 'apple,j604\0apple,t8132\0apple,arm-platform\0' >"$test_tmp/compatible"
printf 'GRUB_VIDEO_BACKEND="efi_gop"\nGRUB_CMDLINE_LINUX="rd.luks.uuid=luks-id rootflags=subvol=@"\nGRUB_CMDLINE_LINUX_DEFAULT="quiet splash"\n' >"$test_tmp/grub"
TEST_KERNEL=linux-aurora run
grep -Fxq "GRUB_CMDLINE_LINUX=\"rd.luks.uuid=luks-id rootflags=subvol=@,x-systemd.device-timeout=0 user4k=on $display\"" "$test_tmp/grub" ||
  fail "an Aurora M4 gets user4k=on, then both display switches" "$(cat "$test_tmp/grub")"
cp "$test_tmp/grub" "$test_tmp/aurora-m4"
calls=$(wc -l <"$TEST_CALLS")
TEST_KERNEL=linux-aurora run
cmp -s "$test_tmp/grub" "$test_tmp/aurora-m4" || fail "a second Aurora M4 run changes nothing" "$(cat "$test_tmp/grub")"
[[ $(wc -l <"$TEST_CALLS") == "$calls" ]] || fail "a configured Aurora M4 is not rebuilt again"
pass "an Aurora M4 gets user4k and the display switches together, and a second run is a no-op"

# Encrypted systemd roots get tries=0 in GRUB_CMDLINE_LINUX unless tries= is set.
luks_uuid=1111aaaa-2222-bbbb-3333-cccc4444dddd
printf 'apple,j314\0apple,t6000\0apple,arm-platform\0' >"$test_tmp/compatible"
printf 'GRUB_VIDEO_BACKEND="efi_gop"\nGRUB_CMDLINE_LINUX="rd.luks.name=%s=root rootflags=subvol=@,x-systemd.device-timeout=0"\nGRUB_CMDLINE_LINUX_DEFAULT="quiet splash"\n' "$luks_uuid" >"$test_tmp/grub"
TEST_KERNEL=linux-asahi run
grep -Fxq "GRUB_CMDLINE_LINUX=\"rd.luks.name=$luks_uuid=root rootflags=subvol=@,x-systemd.device-timeout=0 rd.luks.options=$luks_uuid=tries=0\"" "$test_tmp/grub" ||
  fail "an encrypted systemd root gets tries=0" "$(cat "$test_tmp/grub")"
printf 'GRUB_VIDEO_BACKEND="efi_gop"\nGRUB_CMDLINE_LINUX="rd.luks.name=%s=root rd.luks.options=%s=discard rootflags=subvol=@,x-systemd.device-timeout=0"\nGRUB_CMDLINE_LINUX_DEFAULT="quiet splash"\n' "$luks_uuid" "$luks_uuid" >"$test_tmp/grub"
TEST_KERNEL=linux-asahi run
grep -Fq "rd.luks.options=$luks_uuid=discard,tries=0" "$test_tmp/grub" ||
  fail "existing UUID options keep discard and gain tries=0" "$(cat "$test_tmp/grub")"
printf 'GRUB_VIDEO_BACKEND="efi_gop"\nGRUB_CMDLINE_LINUX="rd.luks.name=%s=root rootflags=subvol=@,x-systemd.device-timeout=0"\nGRUB_CMDLINE_LINUX_DEFAULT="quiet splash rd.luks.options=%s=discard"\n' "$luks_uuid" "$luks_uuid" >"$test_tmp/grub"
TEST_KERNEL=linux-asahi run
grep -Fxq "GRUB_CMDLINE_LINUX_DEFAULT=\"quiet splash rd.luks.options=$luks_uuid=discard,tries=0\"" "$test_tmp/grub" &&
  grep -Fxq "GRUB_CMDLINE_LINUX=\"rd.luks.name=$luks_uuid=root rootflags=subvol=@,x-systemd.device-timeout=0 rd.luks.options=$luks_uuid=tries=0\"" "$test_tmp/grub" ||
  fail "root options in GRUB_CMDLINE_LINUX_DEFAULT gain tries=0 in place and recovery gets tries=0 too" "$(cat "$test_tmp/grub")"
printf 'GRUB_VIDEO_BACKEND="efi_gop"\nGRUB_CMDLINE_LINUX="rd.luks.name=%s=root rd.luks.options=%s=tries=5 rootflags=subvol=@,x-systemd.device-timeout=0"\nGRUB_CMDLINE_LINUX_DEFAULT="quiet splash rd.luks.options=%s=discard"\n' "$luks_uuid" "$luks_uuid" "$luks_uuid" >"$test_tmp/grub"
TEST_KERNEL=linux-asahi run
grep -Fxq "GRUB_CMDLINE_LINUX_DEFAULT=\"quiet splash rd.luks.options=$luks_uuid=discard,tries=0\"" "$test_tmp/grub" &&
  grep -Fxq "GRUB_CMDLINE_LINUX=\"rd.luks.name=$luks_uuid=root rd.luks.options=$luks_uuid=tries=5 rootflags=subvol=@,x-systemd.device-timeout=0\"" "$test_tmp/grub" ||
  fail "updating _DEFAULT preserves an explicit tries=5 in GRUB_CMDLINE_LINUX" "$(cat "$test_tmp/grub")"
printf 'GRUB_VIDEO_BACKEND="efi_gop"\nGRUB_CMDLINE_LINUX="rd.luks.name=%s=root rd.luks.options=readonly,tries=5 rootflags=subvol=@,x-systemd.device-timeout=0"\nGRUB_CMDLINE_LINUX_DEFAULT="quiet splash rd.luks.options=discard"\n' "$luks_uuid" >"$test_tmp/grub"
TEST_KERNEL=linux-asahi run
grep -Fxq "GRUB_CMDLINE_LINUX=\"rd.luks.name=$luks_uuid=root rd.luks.options=readonly,tries=5 rootflags=subvol=@,x-systemd.device-timeout=0\"" "$test_tmp/grub" &&
  grep -Fxq "GRUB_CMDLINE_LINUX_DEFAULT=\"quiet splash rd.luks.options=discard rd.luks.options=$luks_uuid=discard,tries=0\"" "$test_tmp/grub" ||
  fail "normal-only global option in _DEFAULT never overwrites GRUB_CMDLINE_LINUX recovery policy" "$(cat "$test_tmp/grub")"
printf 'GRUB_VIDEO_BACKEND="efi_gop"\nGRUB_CMDLINE_LINUX="rd.luks.name=%s=root rootflags=subvol=@,x-systemd.device-timeout=0"\nGRUB_CMDLINE_LINUX_DEFAULT='\''quiet dyndbg="file drivers/usb/* +p" rd.luks.options=%s=discard'\''\n' "$luks_uuid" "$luks_uuid" >"$test_tmp/grub"
TEST_KERNEL=linux-asahi run
bash -n "$test_tmp/grub" &&
  grep -Fxq "GRUB_CMDLINE_LINUX_DEFAULT='quiet dyndbg=\"file drivers/usb/* +p\" rd.luks.options=$luks_uuid=discard,tries=0'" "$test_tmp/grub" ||
  fail "single-quoted GRUB_CMDLINE_LINUX_DEFAULT with inner double quotes stays valid shell" "$(cat "$test_tmp/grub")"
printf 'GRUB_VIDEO_BACKEND="efi_gop"\nGRUB_CMDLINE_LINUX="rd.luks.name=%s=root rootflags=subvol=@,x-systemd.device-timeout=0"\nGRUB_CMDLINE_LINUX_DEFAULT="quiet splash rd.luks.options=tries=+5"\n' "$luks_uuid" >"$test_tmp/grub"
TEST_KERNEL=linux-asahi run
! grep -Fq 'tries=0' "$test_tmp/grub" || fail "explicit tries=+5 in GRUB_CMDLINE_LINUX_DEFAULT is preserved" "$(cat "$test_tmp/grub")"
printf 'GRUB_VIDEO_BACKEND="efi_gop"\nGRUB_CMDLINE_LINUX="rd.luks.name=%s=root rd.luks.options=%s=tries=08 rootflags=subvol=@,x-systemd.device-timeout=0"\nGRUB_CMDLINE_LINUX_DEFAULT="quiet splash"\n' "$luks_uuid" "$luks_uuid" >"$test_tmp/grub"
TEST_KERNEL=linux-asahi run
grep -Fq "rd.luks.options=$luks_uuid=tries=08,tries=0" "$test_tmp/grub" || fail "invalid tries=08 still receives tries=0" "$(cat "$test_tmp/grub")"
printf 'root UUID=%s none tries=5\n' "$luks_uuid" >"$test_tmp/crypttab.initramfs"
printf 'GRUB_VIDEO_BACKEND="efi_gop"\nGRUB_CMDLINE_LINUX="rd.luks.name=%s=root rootflags=subvol=@,x-systemd.device-timeout=0"\nGRUB_CMDLINE_LINUX_DEFAULT="quiet splash"\n' "$luks_uuid" >"$test_tmp/grub"
TEST_KERNEL=linux-asahi run
! grep -Fq 'rd.luks.options=' "$test_tmp/grub" || fail "owner crypttab.initramfs root entry is preserved" "$(cat "$test_tmp/grub")"
rm -f "$test_tmp/crypttab.initramfs"
printf 'GRUB_VIDEO_BACKEND="efi_gop"\nGRUB_CMDLINE_LINUX="rd.luks.name=%s=root"\nGRUB_CMDLINE_LINUX_DEFAULT="quiet splash"\n' "$luks_uuid" >"$test_tmp/grub"
MKINITCPIO_CONF=$busybox_conf TEST_KERNEL=linux-asahi run
! grep -Fq 'rd.luks.options=' "$test_tmp/grub" || fail "busybox initramfs gets no sd-encrypt tries=0" "$(cat "$test_tmp/grub")"
pass "encrypted systemd roots get tries=0 in GRUB defaults while preserving owner choices and busybox installs"

# M5 (apple,t8142): arm64.nomte stays on until MTE is qualified there.
for board in apple,j813 apple,j815 apple,j704; do
  printf '%s\0apple,t8142\0apple,arm-platform\0' "$board" >"$test_tmp/compatible"
  rm -f "$TEST_CALLS"
  printf 'GRUB_VIDEO_BACKEND="efi_gop"\nGRUB_CMDLINE_LINUX="rd.luks.uuid=luks-id rootflags=subvol=@,x-systemd.device-timeout=0"\nGRUB_CMDLINE_LINUX_DEFAULT="quiet splash"\n' >"$test_tmp/grub"
  if TEST_UPDATE_FAILURE=7 TEST_NOT_LIMINE=0 TEST_KERNEL=linux-asahi run; then fail "a failed M5 ($board) rebuild is reported"; fi
  [[ -e $OMARCHY_GRUB_CONSOLE_PENDING ]] || fail "a failed M5 ($board) rebuild stays pending"
  grep -Fxq 'GRUB_CMDLINE_LINUX="rd.luks.uuid=luks-id rootflags=subvol=@,x-systemd.device-timeout=0 arm64.nomte"' "$test_tmp/grub" ||
    fail "an M5 ($board) gets arm64.nomte after its own options" "$(cat "$test_tmp/grub")"
  TEST_NOT_LIMINE=0 TEST_KERNEL=linux-asahi run
  [[ ! -e $OMARCHY_GRUB_CONSOLE_PENDING ]] || fail "a successful M5 ($board) retry clears the pending state"
  [[ $(tail -n 1 "$TEST_CALLS") == omarchy-mac-boot-update ]] || fail "an M5 ($board) on Limine rebuilds its UKI"
  cp "$test_tmp/grub" "$test_tmp/m5-configured"
  calls=$(wc -l <"$TEST_CALLS")
  TEST_KERNEL=linux-asahi run
  cmp -s "$test_tmp/grub" "$test_tmp/m5-configured" || fail "M5 ($board) defaults are idempotent" "$(cat "$test_tmp/grub")"
  [[ $(wc -l <"$TEST_CALLS") == "$calls" ]] || fail "a configured M5 ($board) is not rebuilt again"
  [[ $(grep -o 'arm64\.nomte' "$test_tmp/grub" | wc -l) == 1 ]] || fail "arm64.nomte appears once for $board"
done
pass "M5 (apple,t8142: J813, J815, J704) gets arm64.nomte with retry and idempotence"

# Limine inherits arm64.nomte from GRUB defaults without duplicating it.
printf 'apple,j813\0apple,t8142\0apple,arm-platform\0' >"$test_tmp/compatible"
printf 'UUID=test-root / btrfs subvol=@ 0 0\n' >"$test_tmp/fstab"
printf 'KERNEL_CMDLINE[default]=""\n' >"$test_tmp/limine"
mkdir -p "$test_tmp/limine-entry-tool.d"
OMARCHY_LIMINE_DEFAULT="$test_tmp/limine" OMARCHY_FSTAB="$test_tmp/fstab" OMARCHY_LIMINE_DROPINS="$test_tmp/limine-entry-tool.d" \
  bash "$ROOT/bin/omarchy-mac-limine-cmdline"
grep -Eq '^KERNEL_CMDLINE\[default\]\+?=".* arm64\.nomte quiet splash"$' "$test_tmp/limine" ||
  fail "Limine receives arm64.nomte from GRUB defaults" "$(cat "$test_tmp/limine")"
[[ $(grep -o 'arm64\.nomte' "$test_tmp/limine" | wc -l) == 1 ]] || fail "Limine carries arm64.nomte once"
pass "the shared GRUB defaults carry arm64.nomte into Limine once"

# Recovery uses only GRUB_CMDLINE_LINUX. Normal boots also use _DEFAULT.
for variable in GRUB_CMDLINE_LINUX GRUB_CMDLINE_LINUX_DEFAULT; do
  if [[ $variable == "GRUB_CMDLINE_LINUX" ]]; then
    printf 'GRUB_VIDEO_BACKEND="efi_gop"\nGRUB_CMDLINE_LINUX="rootflags=subvol=@,x-systemd.device-timeout=0 arm64.nomte"\n' >"$test_tmp/grub"
  else
    printf 'GRUB_VIDEO_BACKEND="efi_gop"\nGRUB_CMDLINE_LINUX="rootflags=subvol=@,x-systemd.device-timeout=0"\n' >"$test_tmp/grub"
    printf '%s="quiet arm64.nomte"\n' "$variable" >>"$test_tmp/grub"
  fi
  TEST_KERNEL=linux-asahi run
  grep -Fxq 'GRUB_CMDLINE_LINUX="rootflags=subvol=@,x-systemd.device-timeout=0 arm64.nomte"' "$test_tmp/grub" ||
    fail "recovery gets arm64.nomte from $variable" "$(cat "$test_tmp/grub")"
  [[ $(grep -o 'arm64\.nomte' "$test_tmp/grub" | wc -l) == 1 ]] || fail "normal boots get arm64.nomte once"
  if [[ $variable == "GRUB_CMDLINE_LINUX_DEFAULT" ]]; then
    grep -Fxq 'GRUB_CMDLINE_LINUX_DEFAULT="quiet"' "$test_tmp/grub" || fail "quiet stays normal-only"
  fi
  cp "$test_tmp/grub" "$test_tmp/nomte-present"
  TEST_KERNEL=linux-asahi run
  cmp -s "$test_tmp/grub" "$test_tmp/nomte-present" || fail "repeating setup preserves the guard from $variable"
done
cat >"$test_tmp/grub" <<'CONF'
GRUB_CMDLINE_LINUX="rootflags=subvol=@,x-systemd.device-timeout=0"
GRUB_CMDLINE_LINUX_DEFAULT='note="keep arm64.nomte here" arm64.nomte quiet -- arm64.nomte'
CONF
TEST_KERNEL=linux-asahi run
grep -Fqx "GRUB_CMDLINE_LINUX_DEFAULT='note=\"keep arm64.nomte here\" quiet -- arm64.nomte'" "$test_tmp/grub" ||
  fail "only the standalone kernel flag moves out of _DEFAULT" "$(cat "$test_tmp/grub")"
cat >"$test_tmp/grub" <<'CONF'
GRUB_CMDLINE_LINUX="rootflags=subvol=@,x-systemd.device-timeout=0"
GRUB_CMDLINE_LINUX_DEFAULT="note='keep arm64.nomte here' quiet"
CONF
TEST_KERNEL=linux-asahi run
grep -Fqx "GRUB_CMDLINE_LINUX_DEFAULT=\"note='keep arm64.nomte here' quiet\"" "$test_tmp/grub" ||
  fail "a single-quoted value stays intact" "$(cat "$test_tmp/grub")"
printf 'GRUB_CMDLINE_LINUX_DEFAULT="quiet arm64.nomte"\n' >>"$test_tmp/grub"
TEST_KERNEL=linux-asahi run
grep -Fxq 'GRUB_CMDLINE_LINUX_DEFAULT="quiet"' "$test_tmp/grub" || fail "retry removes the normal-only copy"
pass "existing arm64.nomte in either GRUB variable reaches recovery and normal boots once"

printf 'GRUB_CMDLINE_LINUX="rootflags=subvol=@,x-systemd.device-timeout=0 -- rescue"\n' >"$test_tmp/grub"
TEST_KERNEL=linux-asahi run
grep -Eq '^GRUB_CMDLINE_LINUX="([^ ]+ )*arm64\.nomte ([^ ]+ )*-- rescue"$' "$test_tmp/grub" ||
  fail "GRUB passes arm64.nomte to the kernel before the init arguments" "$(cat "$test_tmp/grub")"

# Aurora M5 gets user4k=on and arm64.nomte together; busybox M5 gets arm64.nomte alone.
printf 'GRUB_VIDEO_BACKEND="efi_gop"\nGRUB_CMDLINE_LINUX="rd.luks.uuid=luks-id rootflags=subvol=@"\nGRUB_CMDLINE_LINUX_DEFAULT="quiet splash"\n' >"$test_tmp/grub"
TEST_KERNEL=linux-aurora run
grep -Fxq 'GRUB_CMDLINE_LINUX="rd.luks.uuid=luks-id rootflags=subvol=@,x-systemd.device-timeout=0 user4k=on arm64.nomte"' "$test_tmp/grub" ||
  fail "an Aurora M5 gets user4k=on and arm64.nomte" "$(cat "$test_tmp/grub")"
printf 'GRUB_VIDEO_BACKEND="efi_gop"\nGRUB_CMDLINE_LINUX=""\n' >"$test_tmp/grub"
MKINITCPIO_CONF=$busybox_conf TEST_KERNEL=linux-asahi run
grep -Fxq 'GRUB_CMDLINE_LINUX="arm64.nomte"' "$test_tmp/grub" || fail "a busybox M5 gets arm64.nomte alone" "$(cat "$test_tmp/grub")"
pass "M5 combines arm64.nomte with Aurora user4k and works on busybox initramfs"

# Non-T8142 SoCs (M1, M5 Pro/Max T6050, substring T8142x) and non-booted contexts get nothing.
no_nomte() {
  printf 'GRUB_VIDEO_BACKEND="efi_gop"\nGRUB_CMDLINE_LINUX="rootflags=subvol=@,x-systemd.device-timeout=0"\n' >"$test_tmp/grub"
  cp "$test_tmp/grub" "$test_tmp/before"
  TEST_KERNEL=linux-asahi run
  cmp -s "$test_tmp/grub" "$test_tmp/before" || fail "$1" "$(cat "$test_tmp/grub")"
}
printf 'apple,j274\0apple,t8103\0apple,arm-platform\0' >"$test_tmp/compatible"
no_nomte "an M1 Mac mini (apple,j274 / apple,t8103) gets no arm64.nomte"
printf 'apple,j716s\0apple,t6050\0apple,arm-platform\0' >"$test_tmp/compatible"
no_nomte "an M5 Pro/Max (apple,t6050) gets no arm64.nomte"
printf 'apple,j813\0apple,t8142x\0apple,arm-platform\0' >"$test_tmp/compatible"
no_nomte "only the exact compatible apple,t8142 counts"
rm -f "$test_tmp/compatible"
no_nomte "a Mac without a readable device tree gets no arm64.nomte"
printf 'apple,j813\0apple,t8142\0apple,arm-platform\0' >"$test_tmp/compatible"
TEST_CHROOT=0 no_nomte "a chroot gets no arm64.nomte"
OMARCHY_SYSTEMD_RUN="$test_tmp/no-systemd" no_nomte "a root without a booted systemd gets no arm64.nomte"
OMARCHY_MAC_IMAGE_BUILD=1 no_nomte "an image build gets no arm64.nomte"
pass "non-T8142 SoCs (M1/T8103, M5 Pro/Max T6050) and non-booted contexts get no arm64.nomte"

cat >"$test_tmp/grub" <<'CONF'
GRUB_CMDLINE_LINUX='rootflags=subvol=@,x-systemd.device-timeout=0' # arm64.nomte for recovery
GRUB_CMDLINE_LINUX_DEFAULT="quiet splash" # arm64.nomte here
CONF
TEST_KERNEL=linux-asahi run
grep -Fxq "GRUB_CMDLINE_LINUX='rootflags=subvol=@,x-systemd.device-timeout=0 arm64.nomte' # arm64.nomte for recovery" "$test_tmp/grub" &&
  grep -Fxq 'GRUB_CMDLINE_LINUX_DEFAULT="quiet splash" # arm64.nomte here' "$test_tmp/grub" ||
  fail "GRUB keeps trailing comments outside both assignments" "$(cat "$test_tmp/grub")"
pass "a commented arm64.nomte neither supplies the guard nor breaks GRUB defaults"
