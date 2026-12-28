#!/bin/bash
set -euo pipefail
source "$(dirname "$0")/base-test.sh"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

stage="$work/root"
"$ROOT/install" "$stage"

[[ ! -e $stage/usr/lib/modprobe.d/asahi-notch.conf ]] ||
  fail 'no unconditional /usr/lib/modprobe.d/asahi-notch.conf is staged'
[[ -x $stage/usr/lib/omarchy-mac/notch-modprobe-sync ]] ||
  fail 'notch-modprobe-sync is staged executable'
[[ -f $stage/usr/share/libalpm/hooks/85-omarchy-mac-notch-modprobe.hook ]] ||
  fail 'the notch modprobe post-transaction hook is staged ahead of 90-mkinitcpio'
! grep -Fq 'systemd-detect-virt' "$stage/usr/share/libalpm/hooks/85-omarchy-mac-notch-modprobe.hook" &&
  grep -Fq '/usr/lib/omarchy-mac/notch-modprobe-sync || true' "$stage/usr/share/libalpm/hooks/85-omarchy-mac-notch-modprobe.hook" ||
  fail 'the 85 notch modprobe hook runs in chroots too and never fails the transaction'
[[ -f $stage/usr/share/libalpm/hooks/85-omarchy-mac-notch-modprobe-remove.hook ]] ||
  fail 'the notch modprobe remove hook is staged'
! grep -Fq 'systemd-detect-virt' "$stage/usr/share/libalpm/hooks/85-omarchy-mac-notch-modprobe-remove.hook" &&
  grep -Fq '/usr/lib/omarchy-mac/notch-modprobe-sync --remove || true' "$stage/usr/share/libalpm/hooks/85-omarchy-mac-notch-modprobe-remove.hook" ||
  fail 'the 85 notch modprobe remove hook runs in chroots too and never fails the transaction'
[[ -f $stage/usr/share/libalpm/hooks/91-omarchy-mac-notch-initramfs.hook ]] ||
  fail 'the notch initramfs rebuild hook is staged'
pass 'notch sync helper and pre-mkinitcpio hooks are staged without static vendor asahi-notch.conf'

mkdir -p "$work/bin"
cat >"$work/bin/omarchy-hw-apple-silicon" <<'STUB'
#!/bin/bash
[[ ${APPLE:-1} == "1" ]]
STUB
cat >"$work/bin/modinfo" <<'STUB'
#!/bin/bash
if [[ ${MODINFO_FAIL:-0} == "1" ]]; then
  exit 1
fi
printf '%s\n' "${APPLEDRM_PARMS:-}"
STUB
chmod +x "$work/bin/"*

sync_bin="$stage/usr/lib/omarchy-mac/notch-modprobe-sync"
conf="$stage/etc/modprobe.d/asahi-notch.conf"
ko_dir="$stage/usr/lib/modules/7.3.0-test/kernel/drivers/gpu/drm/apple"
mkdir -p "$ko_dir"
touch "$ko_dir/appledrm.ko"

run_sync() {
  PATH="$work/bin:$PATH" "$sync_bin" "$@"
}

# Off Apple Silicon: no file written.
APPLE=0 APPLEDRM_PARMS="show_notch:Use the full display height (bool)" run_sync "$stage"
[[ ! -e $conf ]] || fail 'non-Apple machines get no asahi-notch.conf'

# Kernel with show_notch (Asahi 6.x / early 7.3): writes managed /etc/modprobe.d/asahi-notch.conf.
APPLEDRM_PARMS=$'hdmi_audio:DP/HDMI audio (bool)\nshow_notch:Use the full display height (bool)' run_sync "$stage"
[[ -f $conf && ! -L $conf && $(stat -c %a "$conf") == "644" ]] ||
  fail 'a kernel declaring show_notch gets a 0644 managed asahi-notch.conf'
grep -Fxq 'options appledrm show_notch=1' "$conf" ||
  fail 'managed asahi-notch.conf sets options appledrm show_notch=1'
# Re-running is idempotent.
APPLEDRM_PARMS=$'show_notch:Use the full display height (bool)' run_sync "$stage"
grep -Fxq 'options appledrm show_notch=1' "$conf" ||
  fail 're-running notch-modprobe-sync preserves managed asahi-notch.conf'
pass 'kernels exposing show_notch get a managed /etc/modprobe.d/asahi-notch.conf'

# Upgrade to Linux 7.3 runtime-notch kernel (no show_notch): removes managed file.
APPLEDRM_PARMS=$'hdmi_audio:DP/HDMI audio (bool)\nfw27_panel_boot_mode:FW27 panel boot mode (int)' run_sync "$stage"
[[ ! -e $conf ]] || fail 'upgrading to a kernel without show_notch removes the managed asahi-notch.conf'

# Fresh 7.3 runtime-notch install: writes nothing.
APPLEDRM_PARMS=$'hdmi_audio:DP/HDMI audio (bool)' run_sync "$stage"
[[ ! -e $conf ]] || fail 'a kernel without show_notch writes no asahi-notch.conf'
pass 'kernels without show_notch write nothing and drop the earlier managed file'

# Administrator edits and symlinks are never overwritten or removed.
mkdir -p "$stage/etc/modprobe.d"
printf 'options appledrm show_notch=0\n' >"$conf"
APPLEDRM_PARMS='show_notch:bool' run_sync "$stage"
[[ $(<"$conf") == "options appledrm show_notch=0" ]] ||
  fail 'an administrator file is not overwritten when show_notch exists'
APPLEDRM_PARMS='hdmi_audio:bool' run_sync "$stage"
[[ $(<"$conf") == "options appledrm show_notch=0" ]] ||
  fail 'an administrator file is not removed when show_notch is absent'
run_sync --remove "$stage"
[[ $(<"$conf") == "options appledrm show_notch=0" ]] ||
  fail '--remove leaves an administrator file alone'

rm -f "$conf"
ln -s /dev/null "$conf"
APPLEDRM_PARMS='show_notch:bool' run_sync "$stage"
[[ -L $conf && $(readlink "$conf") == "/dev/null" ]] ||
  fail 'an administrator /dev/null mask survives sync with show_notch'
APPLEDRM_PARMS='hdmi_audio:bool' run_sync "$stage"
[[ -L $conf && $(readlink "$conf") == "/dev/null" ]] ||
  fail 'an administrator /dev/null mask survives sync without show_notch'
run_sync --remove "$stage"
[[ -L $conf && $(readlink "$conf") == "/dev/null" ]] ||
  fail '--remove leaves an administrator symlink alone'
rm -f "$conf"

# Appending an administrator opt-out without a trailing newline must not be treated as managed.
APPLEDRM_PARMS='show_notch:bool' run_sync "$stage"
printf 'options appledrm show_notch=0' >>"$conf"
APPLEDRM_PARMS='hdmi_audio:bool' run_sync "$stage"
[[ -f $conf ]] && grep -Fq 'show_notch=0' "$conf" ||
  fail 'an appended line without a trailing newline is preserved as an administrator edit'
run_sync --remove "$stage"
[[ -f $conf ]] || fail '--remove preserves a file with an appended line lacking a trailing newline'
rm -f "$conf"
pass 'administrator edits and /dev/null symlinks are never modified or removed'

# --remove deletes only the managed file.
APPLEDRM_PARMS='show_notch:bool' run_sync "$stage"
[[ -f $conf ]] || fail 'managed file created before --remove check'
run_sync --remove "$stage"
[[ ! -e $conf ]] || fail '--remove deletes the package-managed asahi-notch.conf'

# Missing modules leave no stale file, and built-in appledrm falls back to sysfs.
rm -rf "$stage/usr/lib/modules"
APPLEDRM_PARMS='show_notch:bool' run_sync "$stage"
[[ ! -e $conf ]] || fail 'missing modules leave no stale file'
mkdir -p "$stage/sys/module/appledrm/parameters"
touch "$stage/sys/module/appledrm/parameters/show_notch"
MODINFO_FAIL=1 run_sync "$stage"
grep -Fxq 'options appledrm show_notch=1' "$conf" ||
  fail 'built-in appledrm falls back to /sys/module/appledrm/parameters'
rm -f "$stage/sys/module/appledrm/parameters/show_notch"
MODINFO_FAIL=1 run_sync "$stage"
[[ ! -e $conf ]] || fail 'built-in appledrm without show_notch drops managed file'
pass '--remove and built-in sysfs fallback work cleanly'

# During a kernel upgrade, kernel-modules-hook restores the running kernel's
# unowned module tree. Exclude unowned trees when package-owned modules exist.
rm -rf "$stage/sys/module/appledrm"
old_ko="$stage/usr/lib/modules/6.19.0-old/kernel/drivers/gpu/drm/apple/appledrm.ko.zst"
new_ko="$stage/usr/lib/modules/7.3.0-new/kernel/drivers/gpu/drm/apple/appledrm.ko.zst"
mkdir -p "${old_ko%/*}" "${new_ko%/*}" "$stage/var/lib/pacman/local"
touch "$old_ko" "$new_ko"

cat >"$work/bin/modinfo" <<'STUB'
#!/bin/bash
mod="${!#}"
[[ $mod != "${UNREADABLE_MODULE:-}" ]] || exit 1
case "$mod" in
  *6.19.0-old*) printf 'hdmi_audio:bool\nshow_notch:bool\n' ;;
  *7.3.0-new*) printf 'hdmi_audio:bool\n' ;;
  *) exit 1 ;;
esac
STUB
cat >"$work/bin/pacman" <<'STUB'
#!/bin/bash
mod="${!#}"
[[ -n ${PACMAN_OWNED:-} && $mod == *"$PACMAN_OWNED"* ]]
STUB
chmod +x "$work/bin/modinfo" "$work/bin/pacman"

# Seed a managed file from the old kernel, then upgrade to 7.3.0-new (owned)
# while 6.19.0-old remains restored by kernel-modules-hook (unowned).
PACMAN_OWNED="6.19.0-old" run_sync "$stage"
grep -Fxq 'options appledrm show_notch=1' "$conf" ||
  fail 'owned old kernel with show_notch writes managed asahi-notch.conf'

# Both kernels are installed but modinfo can only read the newer one.
PACMAN_OWNED="appledrm.ko" UNREADABLE_MODULE="$old_ko" run_sync "$stage"
[[ -f $conf ]] || fail 'a partial module inspection keeps the managed option'
pass 'a failed modinfo query leaves the managed notch option in place'

PACMAN_OWNED="7.3.0-new" run_sync "$stage"
[[ ! -e $conf ]] ||
  fail 'unowned kernel-modules-hook saved tree does not keep stale show_notch=1 after upgrade'

# Custom kernel with no pacman-owned modules still falls back to inspecting all trees.
PACMAN_OWNED="" run_sync "$stage"
grep -Fxq 'options appledrm show_notch=1' "$conf" ||
  fail 'when no module tree is package-owned, all installed modules are still inspected'
pass 'unowned kernel-modules-hook saved module trees are excluded when package-owned modules exist'

# --rebuild-if-retired refreshes Limine UKIs only when the static vendor file
# was retired on a kernel without show_notch and no /etc/modprobe.d/asahi-notch.conf
# exists (90-mkinitcpio-install.hook already handles /boot initramfs on Remove
# of usr/lib/modprobe.d/).
calls="$work/rebuild-calls"
cat >"$work/bin/mkinitcpio" <<STUB
#!/bin/bash
echo "mkinitcpio \$*" >>"$calls"
STUB
cat >"$work/bin/omarchy-mac-boot-update" <<STUB
#!/bin/bash
echo "omarchy-mac-boot-update" >>"$calls"
STUB
cat >"$work/bin/omarchy-mac-limine-active" <<'STUB'
#!/bin/bash
[[ ${LIMINE:-0} == "1" ]]
STUB
chmod +x "$work/bin/mkinitcpio" "$work/bin/omarchy-mac-boot-update" "$work/bin/omarchy-mac-limine-active"

# --rebuild-if-retired rejects a non-live ROOT argument so it can never touch
# the host's boot images while inspecting an alternate root.
: >"$calls"
if PACMAN_OWNED="7.3.0-new" LIMINE=1 run_sync --rebuild-if-retired "$stage" 2>/dev/null; then
  fail 'rebuild-if-retired rejects an explicit alternate ROOT'
fi
[[ ! -s $calls ]] || fail 'rejected rebuild-if-retired invokes no boot updater' "$(cat "$calls")"

rebuild_bin="$sync_bin"
if (( EUID == 0 )); then
  rebuild_bin="$work/notch-modprobe-sync-rebuild"
  sed -e "s|^root=\${1:-}$|root=$stage|" -e "s|^if \[\[ \$mode == \"rebuild\" && -n \$root && \$root != \"/\" \]\]; then$|if false; then|" "$sync_bin" >"$rebuild_bin"
  chmod +x "$rebuild_bin"
fi
run_rebuild() {
  OMARCHY_NOTCH_ROOT="$stage" PATH="$work/bin:$PATH" "$rebuild_bin" --rebuild-if-retired
}

# Still has managed/owner asahi-notch.conf: no rebuild needed.
: >"$calls"
PACMAN_OWNED="7.3.0-new" LIMINE=1 run_rebuild
[[ ! -s $calls ]] || fail 'rebuild-if-retired skips when asahi-notch.conf exists' "$(cat "$calls")"

# Missing asahi-notch.conf on a kernel that STILL declares show_notch: no rebuild.
rm -f "$conf"
: >"$calls"
PACMAN_OWNED="6.19.0-old" LIMINE=1 run_rebuild
[[ ! -s $calls ]] || fail 'rebuild-if-retired skips when kernel still declares show_notch' "$(cat "$calls")"

# Retired on a kernel without show_notch (no asahi-notch.conf): skips off Apple Silicon
# and on GRUB Macs (90-mkinitcpio already fires on Remove of usr/lib/modprobe.d/),
# and refreshes Limine UKIs via omarchy-mac-boot-update on Limine Macs.
: >"$calls"
APPLE=0 PACMAN_OWNED="7.3.0-new" LIMINE=1 run_rebuild
[[ ! -s $calls ]] || fail 'rebuild-if-retired skips off Apple Silicon' "$(cat "$calls")"

: >"$calls"
PACMAN_OWNED="7.3.0-new" LIMINE=0 run_rebuild
[[ ! -s $calls ]] || fail 'rebuild-if-retired avoids redundant mkinitcpio -P on GRUB Macs' "$(cat "$calls")"

: >"$calls"
PACMAN_OWNED="7.3.0-new" LIMINE=1 run_rebuild
[[ $(<"$calls") == 'omarchy-mac-boot-update' ]] ||
  fail 'rebuild-if-retired runs omarchy-mac-boot-update on Limine Macs without show_notch' "$(cat "$calls")"
pass 'retiring static vendor asahi-notch.conf refreshes Limine UKIs only on kernels without show_notch'
