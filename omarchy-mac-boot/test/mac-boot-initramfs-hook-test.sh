#!/bin/bash

set -euo pipefail
# shellcheck disable=SC1091
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/base-test.sh"

mac_hook=$ROOT/files/usr/share/libalpm/hooks/91-omarchy-mac-boot-initramfs.hook
settings_hook=$ROOT/files/usr/share/libalpm/hooks/92-omarchy-mac-boot-settings-initramfs.hook
script=$ROOT/files/usr/share/libalpm/scripts/omarchy-mac-boot-initramfs
post_hook=$ROOT/files/etc/initcpio/post/omarchy-mac-boot-initramfs
post_hook_target=$ROOT/files/usr/share/libalpm/scripts/omarchy-mac-boot-initramfs-post

[[ -L $post_hook && -f $post_hook && -x $post_hook &&
   $(readlink "$post_hook") == "../../../usr/share/libalpm/scripts/omarchy-mac-boot-initramfs-post" ]] ||
  fail "initcpio post hook is a relative symlink to usr/share/libalpm/scripts/omarchy-mac-boot-initramfs-post"
[[ -f $post_hook_target && ! -L $post_hook_target && $(stat -c %a "$post_hook_target") == 755 ]] ||
  fail "initcpio post hook target is installed at usr/share/libalpm/scripts with mode 0755"
[[ ! -e $ROOT/files/usr/lib/initcpio/post/omarchy-mac-boot-initramfs ]] ||
  fail "usr/lib/initcpio/post/omarchy-mac-boot-initramfs does not exist"

# 91-omarchy-mac-boot-initramfs.hook preserves the apple_limine.py maintenance
# contract (3 required lines) while delegating all drop-in, local-hook, and
# udev rule targets to 92-omarchy-mac-boot-settings-initramfs.hook.
mac_targets=$(sed -n 's/^Target = //p' "$mac_hook")
[[ $mac_targets == "usr/lib/omarchy/initcpio/*" ]] ||
  fail "91-omarchy-mac-boot-initramfs.hook targets only usr/lib/omarchy/initcpio/*" "$mac_targets"
for line in \
  'Operation = Install' \
  'Operation = Upgrade' \
  'Operation = Remove' \
  'Target = usr/lib/omarchy/initcpio/*' \
  'Exec = /usr/share/libalpm/scripts/mkinitcpio install' \
  'NeedsTargets'; do
  grep -Fxq "$line" "$mac_hook" || fail "91-omarchy-mac-boot-initramfs.hook contains: $line"
done

# 92-omarchy-mac-boot-settings-initramfs.hook watches mkinitcpio drop-ins,
# etc/initcpio/{install,hooks}, kbd backlight udev rule, and Plymouth/splash
# assets via the content-hash helper.
! grep -Fxq 'Target = !etc/initcpio/install/omarchy-vendorfw' "$settings_hook" ||
  fail "92-omarchy-mac-boot-settings-initramfs.hook covers omarchy-vendorfw without exclusion"
for line in \
  'Operation = Install' \
  'Operation = Upgrade' \
  'Operation = Remove' \
  'Target = etc/mkinitcpio.conf.d/*.conf' \
  'Target = etc/initcpio/install/*' \
  'Target = etc/initcpio/hooks/*' \
  'Target = usr/lib/udev/rules.d/90-omarchy-mac-kbd-backlight.rules' \
  'Target = etc/plymouth/plymouthd.conf' \
  'Target = usr/share/plymouth/themes/omarchy/*' \
  'Target = usr/share/omarchy/default/splash/*' \
  'Exec = /usr/share/libalpm/scripts/omarchy-mac-boot-initramfs' \
  'NeedsTargets'; do
  grep -Fxq "$line" "$settings_hook" || fail "92-omarchy-mac-boot-settings-initramfs.hook contains: $line"
done
grep -Fxq 'export _builderrors' "$ROOT/files/etc/mkinitcpio.conf.d/90-omarchy-mac.conf" ||
  fail "90-omarchy-mac.conf exports _builderrors for the initcpio post hook"
if ! grep -Fq 'test/shell.d/fixtures/omarchy-mac-boot-mkinitcpio/90-omarchy-mac.conf' \
  "$ROOT/files/etc/mkinitcpio.conf.d/90-omarchy-mac.conf" ||
  ! grep -Fq 'tests/fixtures/settings-boot/omarchy-mac-boot/90-omarchy-mac.conf' \
    "$ROOT/files/etc/mkinitcpio.conf.d/90-omarchy-mac.conf"; then
  fail "90-omarchy-mac.conf documents both upstream fixture sync targets"
fi
pass "91- and 92- initramfs hooks split Mac boot and settings triggers cleanly"

(( EUID != 0 )) || { pass 'fixture roots are ignored as root; behaviour cases skipped'; exit 0; }

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

fake_root=$tmp/root
calls=$tmp/calls
received_targets=$tmp/targets
stub_mkinitcpio=$tmp/mkinitcpio-hook
state=$fake_root/var/lib/omarchy-mac-boot/initramfs.sha256

mkdir -p \
  "$fake_root/boot" \
  "$fake_root/efi/EFI/Linux" \
  "$fake_root/etc/mkinitcpio.conf.d" \
  "$fake_root/etc/initcpio/install" \
  "$fake_root/etc/initcpio/hooks" \
  "$fake_root/etc/plymouth" \
  "$fake_root/usr/lib/omarchy/initcpio" \
  "$fake_root/usr/lib/udev/rules.d" \
  "$fake_root/usr/share/plymouth/themes/omarchy" \
  "$fake_root/usr/share/omarchy/default/splash"

cat >"$stub_mkinitcpio" <<'SH'
#!/bin/bash
set -euo pipefail
echo "$*" >>"$TEST_CALLS"
cat >"$TEST_TARGETS"
if [[ -n ${PARTIAL_FAIL_MKINITCPIO:-} ]]; then
  printf 'partial-image-B\n' >"$TEST_FAKE_ROOT/boot/initramfs-linux-aurora.img"
  # Simulate real mkinitcpio invoking run_post_hooks before exiting 1 on _builderrors > 0.
  MKINITCPIO_PROCESS_PRESET="linux-aurora-default" \
    _builderrors="${PARTIAL_FAIL_BUILDERRORS:-1}" \
    OMARCHY_MAC_BOOT_ROOT="$TEST_FAKE_ROOT" \
    OMARCHY_MAC_BOOT_INITRAMFS_STATE="$TEST_STATE" \
    OMARCHY_MAC_BOOT_INITRAMFS_HELPER="$TEST_SCRIPT" \
    bash "$TEST_POST_HOOK" "/boot/vmlinuz-linux-aurora" "/boot/initramfs-linux-aurora.img" || true
  exit 1
fi
if [[ -n ${FAIL_MKINITCPIO:-} ]]; then
  exit 1
fi
printf 'built-image-%s\n' "$(date +%s%N)" >"$TEST_FAKE_ROOT/boot/initramfs-linux-aurora.img"
SH
chmod +x "$stub_mkinitcpio"

printf 'HOOKS=(base systemd)\n' >"$fake_root/etc/mkinitcpio.conf.d/00-omarchy-hooks.conf"
printf 'MODULES=(btrfs)\n' >"$fake_root/etc/mkinitcpio.conf.d/90-omarchy-mac.conf"
printf 'build() { :; }\n' >"$fake_root/etc/initcpio/install/omarchy-vendorfw"
printf '#!/bin/bash\n' >"$fake_root/usr/lib/omarchy/initcpio/omarchy-mac-encrypt"
chmod 0644 "$fake_root/usr/lib/omarchy/initcpio/omarchy-mac-encrypt"
printf 'ACTION=="add"\n' >"$fake_root/usr/lib/udev/rules.d/90-omarchy-mac-kbd-backlight.rules"
printf 'Window.SetBackgroundTopColor(0,0,0);\n' >"$fake_root/usr/share/plymouth/themes/omarchy/omarchy.script"
printf 'png-v1\n' >"$fake_root/usr/share/plymouth/themes/omarchy/logo.png"
printf '[Daemon]\nTheme=omarchy\n' >"$fake_root/etc/plymouth/plymouthd.conf"

run_post_hook() {
  local builderrors=${TEST_BUILDERRORS-0}
  OMARCHY_MAC_BOOT_ROOT=$fake_root \
    OMARCHY_MAC_BOOT_INITRAMFS_STATE=$state \
    OMARCHY_MAC_BOOT_INITRAMFS_HELPER=$script \
    _builderrors=$builderrors \
    bash "$post_hook" "$@"
}

run_hook() {
  local input=${1:-etc/mkinitcpio.conf.d/00-omarchy-hooks.conf}
  printf '%s\n' "$input" |
    TEST_CALLS=$calls \
    TEST_TARGETS=$received_targets \
    TEST_FAKE_ROOT=$fake_root \
    TEST_STATE=$state \
    TEST_SCRIPT=$script \
    TEST_POST_HOOK=$post_hook \
    OMARCHY_MAC_BOOT_ROOT=$fake_root \
    OMARCHY_MAC_BOOT_MKINITCPIO_HOOK=$stub_mkinitcpio \
    OMARCHY_MAC_BOOT_INITRAMFS_STATE=$state \
    bash "$script"
}

# Without any kernel preset, the hook exits cleanly without recording a hash.
: >"$calls"
run_hook || fail "hook exits 0 when no mkinitcpio presets exist"
[[ ! -s $calls && ! -e $state ]] ||
  fail "no presets means no rebuild and no state file written"
pass "missing presets skip rebuild without recording state"

# First run with a preset rebuilds once, forwards targets, and records state.
mkdir -p "$fake_root/etc/mkinitcpio.d"
cat >"$fake_root/etc/mkinitcpio.d/linux-aurora.preset" <<'PRESET'
PRESETS=('default')
default_image="/boot/initramfs-linux-aurora.img"
PRESET
: >"$calls"
: >"$received_targets"
run_hook $'etc/mkinitcpio.conf.d/00-omarchy-hooks.conf\netc/initcpio/install/omarchy-splash' ||
  fail "initial run rebuilds when no prior state exists"
[[ $(cat "$calls") == "install" ]] || fail "initial run calls mkinitcpio install once" "$(cat "$calls")"
if ! grep -Fxq 'etc/mkinitcpio.conf.d/00-omarchy-hooks.conf' "$received_targets" ||
  ! grep -Fxq 'etc/initcpio/install/omarchy-splash' "$received_targets"; then
  fail "initial run forwards pacman targets to mkinitcpio install"
fi
[[ -s $state ]] || fail "initial run writes the state file"
pass "initial run rebuilds, forwards targets, and records state"

# Byte-identical reinstall (e.g. routine omarchy-settings upgrade) skips rebuild.
: >"$calls"
run_hook || fail "unchanged inputs exit 0"
[[ ! -s $calls ]] || fail "byte-identical inputs skip mkinitcpio install" "$(cat "$calls")"
pass "unchanged initramfs inputs skip redundant rebuild"

# Pacman backup files (.pacnew/.pacsave/.pacorig) do not trigger a rebuild.
printf 'backup\n' >"$fake_root/etc/mkinitcpio.conf.d/00-omarchy-hooks.conf.pacnew"
printf 'backup\n' >"$fake_root/etc/initcpio/install/omarchy-vendorfw.pacsave"
printf 'backup\n' >"$fake_root/usr/lib/omarchy/initcpio/omarchy-mac-encrypt.pacorig"
printf 'backup\n' >"$fake_root/usr/share/plymouth/themes/omarchy/omarchy.script.pacnew"
: >"$calls"
run_hook || fail "pacnew/pacsave/pacorig files exit 0"
[[ ! -s $calls ]] || fail "pacnew/pacsave/pacorig files do not trigger a rebuild" "$(cat "$calls")"
rm -f \
  "$fake_root/etc/mkinitcpio.conf.d/00-omarchy-hooks.conf.pacnew" \
  "$fake_root/etc/initcpio/install/omarchy-vendorfw.pacsave" \
  "$fake_root/usr/lib/omarchy/initcpio/omarchy-mac-encrypt.pacorig" \
  "$fake_root/usr/share/plymouth/themes/omarchy/omarchy.script.pacnew"
pass "pacman backup files are ignored by the content hash"

# Changing Plymouth theme script or assets triggers a rebuild.
printf 'Window.SetBackgroundTopColor(0.1,0.1,0.1);\n' >"$fake_root/usr/share/plymouth/themes/omarchy/omarchy.script"
: >"$calls"
run_hook 'usr/share/plymouth/themes/omarchy/omarchy.script' || fail "modified plymouth script rebuilds"
[[ $(cat "$calls") == "install" ]] || fail "modified omarchy.script triggers rebuild"

printf 'png-v2\n' >"$fake_root/usr/share/plymouth/themes/omarchy/logo.png"
: >"$calls"
run_hook 'usr/share/plymouth/themes/omarchy/logo.png' || fail "modified plymouth asset rebuilds"
[[ $(cat "$calls") == "install" ]] || fail "modified plymouth asset triggers rebuild"
pass "changes to Plymouth theme scripts and assets trigger rebuilds"

# Permission-only changes (0644 -> 0755) with identical bytes trigger a rebuild.
chmod 0755 "$fake_root/usr/lib/omarchy/initcpio/omarchy-mac-encrypt"
: >"$calls"
run_hook || fail "permission-only change rebuilds"
[[ $(cat "$calls") == "install" ]] || fail "0644 -> 0755 mode change triggers rebuild"
pass "permission-only changes trigger rebuilds"

# Changing any watched drop-in, hook, payload, or udev rule triggers a rebuild.
printf 'HOOKS=(base systemd sd-encrypt)\n' >"$fake_root/etc/mkinitcpio.conf.d/00-omarchy-hooks.conf"
: >"$calls"
run_hook || fail "modified drop-in rebuilds"
[[ $(cat "$calls") == "install" ]] || fail "modified 00-omarchy-hooks.conf triggers rebuild"

printf 'build() { add_binary foo; }\n' >"$fake_root/etc/initcpio/install/omarchy-vendorfw"
: >"$calls"
run_hook || fail "modified etc/initcpio/install hook rebuilds"
[[ $(cat "$calls") == "install" ]] || fail "modified etc/initcpio/install file triggers rebuild"

printf '#!/bin/bash\n# updated\n' >"$fake_root/usr/lib/omarchy/initcpio/omarchy-mac-encrypt"
: >"$calls"
run_hook || fail "modified usr/lib/omarchy/initcpio payload rebuilds"
[[ $(cat "$calls") == "install" ]] || fail "modified usr/lib/omarchy/initcpio file triggers rebuild"

printf 'ACTION=="add", ATTR{brightness}="128"\n' >"$fake_root/usr/lib/udev/rules.d/90-omarchy-mac-kbd-backlight.rules"
: >"$calls"
run_hook || fail "modified kbd backlight rule rebuilds"
[[ $(cat "$calls") == "install" ]] || fail "modified udev rule triggers rebuild"
pass "changes to drop-ins, initcpio hooks, payload scripts, and udev rules trigger rebuilds"

# Symlink target changes and edits through symlinks both trigger rebuilds.
printf 'v1\n' >"$tmp/link-target"
ln -s "$tmp/link-target" "$fake_root/usr/lib/omarchy/initcpio/linked-helper"
: >"$calls"
run_hook || fail "added symlink rebuilds"
[[ $(cat "$calls") == "install" ]] || fail "added symlink triggers rebuild"

printf 'v2\n' >"$tmp/link-target"
: >"$calls"
run_hook || fail "edit through symlink rebuilds"
[[ $(cat "$calls") == "install" ]] || fail "content change through symlink triggers rebuild"

rm "$fake_root/usr/lib/omarchy/initcpio/linked-helper"
: >"$calls"
run_hook || fail "removed payload file rebuilds"
[[ $(cat "$calls") == "install" ]] || fail "removed payload file triggers rebuild"
pass "symlink additions, target edits, and file removals trigger rebuilds"

# Deleting or replacing the /boot initramfs output forces a rebuild even when
# inputs are unchanged.
rm -f "$fake_root/boot/initramfs-linux-aurora.img"
: >"$calls"
run_hook || fail "missing /boot initramfs image rebuilds"
[[ $(cat "$calls") == "install" ]] || fail "deleted /boot initramfs image triggers rebuild"
[[ -s $fake_root/boot/initramfs-linux-aurora.img ]] || fail "rebuild recreated /boot initramfs image"

printf 'stale-old-copy\n' >"$fake_root/boot/initramfs-linux-aurora.img"
touch -d '2025-01-01 00:00:00 UTC' "$fake_root/boot/initramfs-linux-aurora.img"
: >"$calls"
run_hook || fail "replaced /boot initramfs image rebuilds"
[[ $(cat "$calls") == "install" ]] || fail "replaced /boot initramfs image triggers rebuild"
pass "missing or replaced /boot initramfs outputs trigger rebuilds"

# Partial rebuild failure (A -> failed B -> revert to A) invalidates state
# even when mkinitcpio invokes post hooks before exiting 1 on _builderrors > 0.
config_a=$(cat "$fake_root/etc/mkinitcpio.conf.d/90-omarchy-mac.conf")
printf 'MODULES=(btrfs apple_pmp)\n' >"$fake_root/etc/mkinitcpio.conf.d/90-omarchy-mac.conf"
: >"$calls"
if PARTIAL_FAIL_MKINITCPIO=1 PARTIAL_FAIL_BUILDERRORS=1 run_hook; then
  fail "partial failed mkinitcpio install propagates non-zero exit status"
fi
[[ $(cat "$calls") == "install" ]] || fail "partial failure attempted mkinitcpio install"
[[ ! -e $state ]] || fail "failed rebuild with _builderrors > 0 does not poison state"

# Even if an earlier preset had _builderrors=0 before a later preset failed,
# 92-* suppresses post recording and removes state on failure.
: >"$calls"
if PARTIAL_FAIL_MKINITCPIO=1 PARTIAL_FAIL_BUILDERRORS=0 run_hook; then
  fail "multi-preset partial failure propagates non-zero exit status"
fi
[[ ! -e $state ]] || fail "failed 92-* run leaves no recorded state behind"

printf '%s\n' "$config_a" >"$fake_root/etc/mkinitcpio.conf.d/90-omarchy-mac.conf"
: >"$calls"
run_hook || fail "revert to A after partial failure rebuilds"
[[ $(cat "$calls") == "install" ]] || fail "revert to A after partial failure triggers rebuild"
[[ -s $state ]] || fail "successful rebuild after revert writes fresh state"
pass "partial rebuild failures never poison state even when post hooks run"

# Changing /etc/plymouth/plymouthd.conf invalidates the hash and triggers a rebuild.
printf '[Daemon]\nTheme=omarchy\nShowDelay=0\n' >"$fake_root/etc/plymouth/plymouthd.conf"
: >"$calls"
run_hook || fail "modified plymouthd.conf rebuilds"
[[ $(cat "$calls") == "install" ]] || fail "modified /etc/plymouth/plymouthd.conf triggers rebuild"
pass "changes to /etc/plymouth/plymouthd.conf trigger rebuilds"

# External mkinitcpio runs with _builderrors > 0 or unset _builderrors never
# poison state, so the next 92-* run rebuilds.
rm -f "$state"
printf 'broken-by-90-hook\n' >"$fake_root/boot/initramfs-linux-aurora.img"
TEST_BUILDERRORS=1 MKINITCPIO_PROCESS_PRESET="linux-aurora-default" \
  run_post_hook "/boot/vmlinuz-linux-aurora" "/boot/initramfs-linux-aurora.img" ||
  fail "post hook exits 0 on _builderrors > 0"
[[ ! -e $state ]] || fail "post hook does not record state when _builderrors > 0"

env -u _builderrors \
  MKINITCPIO_PROCESS_PRESET="linux-aurora-default" \
  OMARCHY_MAC_BOOT_ROOT="$fake_root" \
  OMARCHY_MAC_BOOT_INITRAMFS_STATE="$state" \
  OMARCHY_MAC_BOOT_INITRAMFS_HELPER="$script" \
  bash "$post_hook" "/boot/vmlinuz-linux-aurora" "/boot/initramfs-linux-aurora.img" ||
  fail "post hook exits 0 when _builderrors is unset"
[[ ! -e $state ]] || fail "post hook fails safe without recording when _builderrors is unset"

: >"$calls"
run_hook || fail "92 hook rebuilds after external _builderrors > 0 run"
[[ $(cat "$calls") == "install" ]] || fail "unrecorded failed external build triggers 92 rebuild" "$(cat "$calls")"
pass "post hook refuses to poison state when _builderrors is non-zero or unset"

# Cross-hook / standalone mkinitcpio -P post hook updates per-output state so
# 92-* skips a redundant rebuild in the same transaction.
printf 'rebuilt-by-90-hook\n' >"$fake_root/boot/initramfs-linux-aurora.img"
MKINITCPIO_PROCESS_PRESET="linux-aurora-default" \
  run_post_hook "/boot/vmlinuz-linux-aurora" "/boot/initramfs-linux-aurora.img" ||
  fail "post hook records preset output cleanly"
: >"$calls"
run_hook || fail "92 hook skips rebuild after post hook recorded fresh output"
[[ ! -s $calls ]] || fail "post hook state sync prevents redundant 92 rebuild" "$(cat "$calls")"
pass "mkinitcpio post hook synchronizes state so 92-* skips redundant rebuilds"

# Non-preset post hook invocations (e.g. limine-mkinitcpio temp UKI builds)
# are strict no-ops and do not touch state.
rm -f "$state"
printf 'temp-uki-build\n' >"$tmp/temp-initramfs.img"
env -u MKINITCPIO_PROCESS_PRESET \
  OMARCHY_MAC_BOOT_ROOT="$fake_root" \
  OMARCHY_MAC_BOOT_INITRAMFS_STATE="$state" \
  OMARCHY_MAC_BOOT_INITRAMFS_HELPER="$script" \
  bash "$post_hook" "/boot/vmlinuz-linux-aurora" "$tmp/temp-initramfs.img" ||
  fail "non-preset post hook exits 0"
[[ ! -e $state ]] || fail "non-preset post hook does not create or modify state"
pass "non-preset post hook invocations are no-ops"

# Multi-preset partial failure: preset A recorded by post hook, preset B
# missing/unrecorded -> 92-* detects preset B mismatch and rebuilds.
cat >"$fake_root/etc/mkinitcpio.d/linux-aurora.preset" <<'PRESET'
PRESETS=('default' 'fallback')
default_image="/boot/initramfs-linux-aurora.img"
fallback_image="/boot/initramfs-linux-aurora-fallback.img"
PRESET
rm -f "$state" "$fake_root/boot/initramfs-linux-aurora-fallback.img"
printf 'preset-A-image\n' >"$fake_root/boot/initramfs-linux-aurora.img"
MKINITCPIO_PROCESS_PRESET="linux-aurora-default" \
  run_post_hook "/boot/vmlinuz-linux-aurora" "/boot/initramfs-linux-aurora.img" ||
  fail "post hook records preset A"
[[ -s $state ]] || fail "post hook wrote row for preset A"
: >"$calls"
run_hook || fail "92 hook rebuilds when preset B is missing"
[[ $(cat "$calls") == "install" ]] || fail "missing preset B triggers rebuild" "$(cat "$calls")"

# Now record both presets via post hook and verify 92-* skips rebuild.
printf 'preset-A-v2\n' >"$fake_root/boot/initramfs-linux-aurora.img"
printf 'preset-B-v2\n' >"$fake_root/boot/initramfs-linux-aurora-fallback.img"
MKINITCPIO_PROCESS_PRESET="linux-aurora-default" \
  run_post_hook "/boot/vmlinuz-linux-aurora" "/boot/initramfs-linux-aurora.img"
MKINITCPIO_PROCESS_PRESET="linux-aurora-fallback" \
  run_post_hook "/boot/vmlinuz-linux-aurora" "/boot/initramfs-linux-aurora-fallback.img"
: >"$calls"
run_hook || fail "92 hook skips rebuild when both presets match"
[[ ! -s $calls ]] || fail "both presets recorded by post hook skip redundant rebuild" "$(cat "$calls")"
pass "multi-preset partial failure triggers rebuild while complete post-hook sync skips it"

# Preset parser matches mkinitcpio process_preset() (${p}_image, ${p}_uki,
# _efi_image only when ! -v "${p}_uki"), ignores transient /tmp/mkinitcpio.*
# temp initramfs paths in record_outputs(), and forces rebuild on syntax errors.
rm -f "$fake_root/etc/mkinitcpio.d/"*.preset "$state"
cat >"$fake_root/etc/mkinitcpio.d/linux-custom.preset" <<'PRESET'
PRESETS=('default' 'legacy' 'fallback')
default_image="/boot/initramfs-${pkgbase}.img"
default_uki=""
default_efi_image="/efi/EFI/Linux/${pkgbase}-ignored.efi"
default_options="${UNSET_OPTIONAL_VAR}"
legacy_efi_image="/efi/EFI/Linux/${pkgbase}-legacy.efi"
fallback_image="/boot/initramfs-${pkgbase}-fallback.img"
PRESET
mkdir -p "$fake_root/tmp"
printf 'temp-initramfs\n' >"$fake_root/tmp/mkinitcpio.AbCdEf"
printf 'default-img\n' >"$fake_root/boot/initramfs-linux-custom.img"
printf 'legacy-efi\n' >"$fake_root/efi/EFI/Linux/linux-custom-legacy.efi"
printf 'fallback-img\n' >"$fake_root/boot/initramfs-linux-custom-fallback.img"
MKINITCPIO_PROCESS_PRESET="linux-custom-default" \
  run_post_hook "/boot/vmlinuz-linux-custom" \
  "/boot/initramfs-linux-custom.img"
MKINITCPIO_PROCESS_PRESET="linux-custom-legacy" \
  run_post_hook "/boot/vmlinuz-linux-custom" \
  "/tmp/mkinitcpio.AbCdEf" \
  "/efi/EFI/Linux/linux-custom-legacy.efi"
MKINITCPIO_PROCESS_PRESET="linux-custom-fallback" \
  run_post_hook "/boot/vmlinuz-linux-custom" \
  "/boot/initramfs-linux-custom-fallback.img"
! grep -q '/tmp/mkinitcpio\.' "$state" ||
  fail "record_outputs ignores transient /tmp/mkinitcpio.* paths"
: >"$calls"
run_hook || fail "preset matching process_preset() skips rebuild without ignored _efi_image"
[[ ! -s $calls ]] || fail "all process_preset() outputs matched without rebuild" "$(cat "$calls")"

cat >"$fake_root/etc/mkinitcpio.d/broken.preset" <<'PRESET'
PRESETS=('default'
PRESET
: >"$calls"
run_hook || fail "preset syntax error falls back safely to rebuild"
[[ $(cat "$calls") == "install" ]] || fail "preset syntax error forces rebuild" "$(cat "$calls")"
rm -f "$fake_root/etc/mkinitcpio.d/broken.preset"
pass "preset parser matches process_preset(), skips /tmp/mkinitcpio.*, and handles syntax errors"

# Changes to /etc/vconsole.conf (create, edit, delete), /etc/mkinitcpio.conf,
# /boot/vmlinuz-*, custom ALL_kver/<p>_kver paths outside /boot/vmlinuz-*, and
# bare kernel version strings in ALL_kver all invalidate the hash and rebuild,
# while unchanged runs still skip.
rm -f "$fake_root/etc/mkinitcpio.d/"*.preset "$state"
cat >"$fake_root/etc/mkinitcpio.d/linux-aurora.preset" <<'PRESET'
ALL_kver="/boot/vmlinuz-linux-aurora"
PRESETS=('default')
default_image="/boot/initramfs-linux-aurora.img"
PRESET
printf 'vmlinuz-v1\n' >"$fake_root/boot/vmlinuz-linux-aurora"
printf 'MODULES=()\nHOOKS=(base systemd)\n' >"$fake_root/etc/mkinitcpio.conf"
rm -f "$fake_root/etc/vconsole.conf"

: >"$calls"
run_hook || fail "baseline run with vmlinuz and mkinitcpio.conf rebuilds"
[[ $(cat "$calls") == "install" ]] || fail "baseline run rebuilds" "$(cat "$calls")"

: >"$calls"
run_hook || fail "unchanged run with vmlinuz and mkinitcpio.conf skips"
[[ ! -s $calls ]] || fail "unchanged run skips rebuild" "$(cat "$calls")"

# Creating /etc/vconsole.conf triggers a rebuild.
printf 'KEYMAP=us\n' >"$fake_root/etc/vconsole.conf"
: >"$calls"
run_hook || fail "creating /etc/vconsole.conf rebuilds"
[[ $(cat "$calls") == "install" ]] || fail "creating /etc/vconsole.conf triggers rebuild" "$(cat "$calls")"

# Editing /etc/vconsole.conf triggers a rebuild.
printf 'KEYMAP=de-latin1\n' >"$fake_root/etc/vconsole.conf"
: >"$calls"
run_hook || fail "editing /etc/vconsole.conf rebuilds"
[[ $(cat "$calls") == "install" ]] || fail "editing /etc/vconsole.conf triggers rebuild" "$(cat "$calls")"

# Deleting /etc/vconsole.conf triggers a rebuild.
rm -f "$fake_root/etc/vconsole.conf"
: >"$calls"
run_hook || fail "deleting /etc/vconsole.conf rebuilds"
[[ $(cat "$calls") == "install" ]] || fail "deleting /etc/vconsole.conf triggers rebuild" "$(cat "$calls")"

# Editing /etc/mkinitcpio.conf triggers a rebuild.
printf 'MODULES=(dm_mod)\nHOOKS=(base systemd)\n' >"$fake_root/etc/mkinitcpio.conf"
: >"$calls"
run_hook || fail "editing /etc/mkinitcpio.conf rebuilds"
[[ $(cat "$calls") == "install" ]] || fail "editing /etc/mkinitcpio.conf triggers rebuild" "$(cat "$calls")"

# Updating /boot/vmlinuz-* (interrupted kernel upgrade leaving old initramfs)
# triggers a rebuild.
printf 'vmlinuz-v2\n' >"$fake_root/boot/vmlinuz-linux-aurora"
: >"$calls"
run_hook || fail "updating /boot/vmlinuz-* rebuilds"
[[ $(cat "$calls") == "install" ]] || fail "updating /boot/vmlinuz-* triggers rebuild" "$(cat "$calls")"

# Unchanged run after updates still skips.
: >"$calls"
run_hook || fail "unchanged run after kernel/config updates skips"
[[ ! -s $calls ]] || fail "unchanged run after kernel/config updates skips rebuild" "$(cat "$calls")"
pass "/etc/vconsole.conf, /etc/mkinitcpio.conf, and /boot/vmlinuz-* changes trigger rebuilds"

# Custom ALL_kver path outside /boot/vmlinuz-* and bare version string kver
# under /usr/lib/modules/<kver>/vmlinuz both trigger rebuilds when changed.
mkdir -p "$fake_root/opt/kernels" "$fake_root/usr/lib/modules/7.3.0-ARCH"
printf 'custom-kver-v1\n' >"$fake_root/opt/kernels/vmlinuz-custom"
printf 'mod-kver-v1\n' >"$fake_root/usr/lib/modules/7.3.0-ARCH/vmlinuz"
cat >"$fake_root/etc/mkinitcpio.d/linux-aurora.preset" <<'PRESET'
ALL_kver="/opt/kernels/vmlinuz-custom"
PRESETS=('default' 'alt')
default_image="/boot/initramfs-linux-aurora.img"
alt_kver="7.3.0-ARCH"
alt_image="/boot/initramfs-linux-aurora.img"
PRESET

: >"$calls"
run_hook || fail "switching to custom ALL_kver and bare alt_kver rebuilds"
[[ $(cat "$calls") == "install" ]] || fail "switching preset kvers triggers rebuild" "$(cat "$calls")"

: >"$calls"
run_hook || fail "unchanged custom kver run skips"
[[ ! -s $calls ]] || fail "unchanged custom kver run skips rebuild" "$(cat "$calls")"

printf 'custom-kver-v2\n' >"$fake_root/opt/kernels/vmlinuz-custom"
: >"$calls"
run_hook || fail "updating custom ALL_kver path rebuilds"
[[ $(cat "$calls") == "install" ]] || fail "updating custom ALL_kver path triggers rebuild" "$(cat "$calls")"

printf 'mod-kver-v2\n' >"$fake_root/usr/lib/modules/7.3.0-ARCH/vmlinuz"
: >"$calls"
run_hook || fail "updating bare kver module vmlinuz rebuilds"
[[ $(cat "$calls") == "install" ]] || fail "updating bare kver module vmlinuz triggers rebuild" "$(cat "$calls")"

: >"$calls"
run_hook || fail "unchanged run after custom/module kver updates skips"
[[ ! -s $calls ]] || fail "unchanged run after custom/module kver updates skips rebuild" "$(cat "$calls")"
pass "custom ALL_kver paths and bare kernel version kvers trigger rebuilds"
