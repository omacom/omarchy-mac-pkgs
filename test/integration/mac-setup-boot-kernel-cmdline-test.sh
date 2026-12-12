#!/bin/bash
# The runtime's real omarchy-lifecycle-dispatch running omarchy-mac-boot's staged
# setup-boot kernel-cmdline on a fixture Limine Mac with a masked command-line hook:
# Limine is rebuilt with arm64.nosme, and the Limine activation never runs.

set -euo pipefail

source "$(dirname -- "${BASH_SOURCE[0]}")/runtime-test.sh"

require_platform_fixtures "setup-boot kernel-cmdline through the dispatcher"

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
fake_platform "$tmp/apple" "$(runtime_platform aarch64-apple)"
root=$tmp/root
stubs=$tmp/stubs
mac=$tmp/mac
esp=$mac/esp
etc=$mac/etc
hook=$etc/boot/hooks/pre.d/20-omarchy-mac-cmdline
calls=$tmp/calls
bash "$BOOT/install" "$root"
mkdir -p "$stubs" "$esp/EFI/BOOT" "$esp/EFI/Linux" "$etc/boot/hooks/pre.d" "$mac/limine" "$mac/runtime/default/limine" "$mac/boot/grub"

# The kernel package, initramfs and boot tools are stubs; the Limine activation's
# own tools only record that they ran.
printf '#!/bin/bash\nexec "$@"\n' >"$stubs/sudo"
printf '#!/bin/bash\necho linux-aurora\n' >"$stubs/omarchy-mac-kernel"
printf '#!/bin/bash\necho "base systemd autodetect"\n' >"$stubs/omarchy-mac-initramfs-hooks"
for name in grub-probe grub-mkconfig; do
  printf '#!/bin/bash\nexit 0\n' >"$stubs/$name"
done
for name in update-grub limine-snapper-sync systemctl; do
  printf '#!/bin/bash\necho "${0##*/} $*" >>"$TEST_CALLS"\n' >"$stubs/$name"
done
cat >"$stubs/limine-update" <<'SH'
#!/bin/bash
echo limine-update >>"$TEST_CALLS"
cmdline=$(sed -En 's/^KERNEL_CMDLINE\[default\]\+?="(.*)"$/\1/p' "$OMARCHY_LIMINE_DEFAULT")
printf 'UKI %s\n' "$cmdline" >"$OMARCHY_ESP/EFI/Linux/omarchy_linux-aurora.efi"
sed -i "s|^    cmdline: .*|    cmdline: $cmdline|" "$OMARCHY_ESP/limine.conf"
SH
cat >"$stubs/findmnt" <<'SH'
#!/bin/bash
[[ $* == "-no TARGET $OMARCHY_ESP" ]] || exit 1
echo "$OMARCHY_ESP"
SH
chmod +x "$stubs"/*

printf 'GRUB_CMDLINE_LINUX=""\nGRUB_CMDLINE_LINUX_DEFAULT="quiet splash"\n' >"$etc/grub"
printf 'UUID=root-uuid / btrfs rw,subvol=/@ 0 0\n' >"$etc/fstab"
printf 'aaaabbbbccccddddeeeeffff00001111\n' >"$etc/machine-id"
printf 'TARGET="%s"\n' "$mac/boot/grub/grub-aa64.efi" >"$etc/update-grub"
cat >"$etc/limine" <<CONF
TARGET_OS_NAME="Omarchy"
ENABLE_UKI=yes
CUSTOM_UKI_NAME="omarchy"
FIND_BOOTLOADERS=no
KERNEL_CMDLINE[default]="root=UUID=root-uuid rw rootflags=subvol=@ quiet splash"
ESP_PATH="$esp"
BOOT_ORDER="linux-aurora, *, *fallback, Snapshots"
MAX_SNAPSHOT_ENTRIES=3
CONF
cp "$etc/limine" "$tmp/limine-before"
ln -s /dev/null "$hook"
printf 'LIMINE\n' >"$mac/limine/BOOTAA64.EFI"
printf 'LIMINE older\n' >"$esp/EFI/BOOT/BOOTAA64.EFI"
printf 'UKI root=UUID=root-uuid rw rootflags=subvol=@ quiet splash\n' >"$esp/EFI/Linux/omarchy_linux-aurora.efi"
printf 'timeout: 5\ninterface_branding: Omarchy Bootloader\n\n/+Omarchy\ncomment: machine-id=aaaabbbbccccddddeeeeffff00001111\n  //linux-aurora\n    protocol: efi\n    path: boot():/EFI/Linux/omarchy_linux-aurora.efi\n    cmdline: root=UUID=root-uuid rw rootflags=subvol=@ quiet splash\n' >"$esp/limine.conf"
printf 'timeout: 5\nquiet: yes\ninterface_branding: Omarchy Bootloader\n' >"$mac/runtime/default/limine/limine.conf"
: >"$mac/limine.enabled"

# Dispatch runs an entrypoint with an empty environment: the fixture entrypoint
# records its arguments and hands them to the staged one with the fixture's paths.
lifecycle=$tmp/lifecycle
mkdir -p "$lifecycle/usr/lib/omarchy/mac-boot"
cat >"$lifecycle/usr/lib/omarchy/mac-boot/setup-boot" <<SH
#!/bin/bash
printf '%s\n' "setup-boot \$*" >"$tmp/arguments"
exec /usr/bin/env TEST_CALLS="$calls" PATH="$stubs:$root/usr/bin:$tmp/apple/bin:$ROOT/bin:/usr/bin:/bin" \\
  OMARCHY_MAC_BOOT_ROOT="$root" OMARCHY_PROC_ROOT="$tmp/apple/proc" OMARCHY_PATH="$mac/runtime" \\
  OMARCHY_GRUB_DEFAULT="$etc/grub" OMARCHY_GRUB_CONSOLE_PENDING="$mac/state/grub-console.pending" \\
  OMARCHY_CRYPTTAB_INITRAMFS="$etc/crypttab.initramfs" OMARCHY_CRYPTTAB="$etc/crypttab" OMARCHY_FSTAB="$etc/fstab" \\
  OMARCHY_SYSTEMD_RUN="$mac/no-systemd" OMARCHY_LIMINE_GATE="$mac/limine.enabled" OMARCHY_LIMINE_DEFAULT="$etc/limine" \\
  OMARCHY_ESP="$esp" OMARCHY_LIMINE_EFI="$mac/limine/BOOTAA64.EFI" OMARCHY_UPDATE_GRUB_DEFAULT="$etc/update-grub" \\
  OMARCHY_GRUB_TARGET="$mac/boot/grub/grub-aa64.efi" OMARCHY_GRUB_DIR="$mac/boot/grub" \\
  OMARCHY_LIMINE_BOOT_HOOKS_DIR="$etc/boot/hooks/pre.d" OMARCHY_PACMAN_HOOKS_DIR="$etc/pacman.d/hooks" \\
  OMARCHY_SYSTEMD_DIR="$etc/systemd/system" OMARCHY_MACHINE_ID="$etc/machine-id" \\
  OMARCHY_LIMINE_MENU_DEFAULTS="$root/usr/lib/omarchy/mac-boot/limine-menu-defaults" \\
  "$root/usr/lib/omarchy/mac-boot/setup-boot" "\$@"
SH
chmod -R go-w "$lifecycle"
chmod 755 "$lifecycle/usr/lib/omarchy/mac-boot/setup-boot"

dispatch() {
  rm -f "$calls" "$tmp/arguments"
  status=0
  PATH="$tmp/apple/bin:$PATH" OMARCHY_PROC_ROOT="$tmp/apple/proc" OMARCHY_LIFECYCLE_ROOT="$lifecycle" \
    "$ROOT/bin/omarchy-lifecycle-dispatch" "$@" >"$tmp/out" 2>"$tmp/err" || status=$?
}

dispatch setup-boot kernel-cmdline
(( status == 0 )) || fail "the dispatcher runs setup-boot kernel-cmdline on a Limine Mac" "status $status: $(cat "$tmp/out" "$tmp/err")"
[[ $(<"$tmp/arguments") == "setup-boot kernel-cmdline" ]] || fail "the dispatcher hands setup-boot its mode" "$(cat "$tmp/arguments")"
grep -Eq '^GRUB_CMDLINE_LINUX=".*arm64\.nosme' "$etc/grub" || fail "kernel-cmdline puts arm64.nosme in the GRUB defaults" "$(cat "$etc/grub")"
grep -Fq 'arm64.nosme' "$esp/EFI/Linux/omarchy_linux-aurora.efi" || fail "kernel-cmdline rebuilds the Limine UKI with arm64.nosme" "$(cat "$esp/EFI/Linux/omarchy_linux-aurora.efi")"
grep -Eq '^    cmdline: .*arm64\.nosme' "$esp/limine.conf" || fail "kernel-cmdline rebuilds the Limine entry with arm64.nosme" "$(cat "$esp/limine.conf")"
diff <(grep -Ev '^KERNEL_CMDLINE\[default\]\+?=' "$tmp/limine-before") <(grep -Ev '^KERNEL_CMDLINE\[default\]\+?=' "$etc/limine") >/dev/null ||
  fail "kernel-cmdline keeps every Limine defaults line but the command line" "$(cat "$etc/limine")"
[[ -L $hook && $(readlink "$hook") == /dev/null ]] || fail "kernel-cmdline keeps the owner's masked command-line hook" "$(ls -l "$hook")"
cmp -s "$mac/limine/BOOTAA64.EFI" "$esp/EFI/BOOT/BOOTAA64.EFI" || fail "the boot update redeploys a drifted ESP loader" "$(cat "$esp/EFI/BOOT/BOOTAA64.EFI")"
grep -Fxq limine-update "$calls" || fail "kernel-cmdline rebuilds Limine" "$(cat "$calls")"
! grep -Eq '^(limine-snapper-sync|systemctl) ' "$calls" || fail "kernel-cmdline runs nothing of the Limine activation" "$(cat "$calls")"
pass "the dispatcher hands setup-boot kernel-cmdline to the staged package, which rebuilds Limine with arm64.nosme and keeps the owner's masked hook"

dispatch setup-boot kernel-cmdline
(( status == 0 )) || fail "a second setup-boot kernel-cmdline succeeds" "status $status: $(cat "$tmp/err")"
[[ ! -e $calls ]] || fail "a second kernel-cmdline with nothing to change rebuilds nothing" "$(cat "$calls")"
pass "a second setup-boot kernel-cmdline through the dispatcher changes and rebuilds nothing"

# Without the mode, the same dispatch runs the whole setup-boot: the Limine
# activation relinks the hook over the owner's mask.
dispatch setup-boot
(( status == 0 )) || fail "the dispatcher runs the whole setup-boot" "status $status: $(cat "$tmp/out" "$tmp/err")"
[[ $(<"$tmp/arguments") == "setup-boot " ]] || fail "the dispatcher adds no mode of its own" "$(cat "$tmp/arguments")"
[[ $(readlink "$hook") == "$root/usr/bin/omarchy-mac-limine-cmdline" ]] || fail "the whole setup-boot relinks the command-line hook" "$(ls -l "$hook")"
grep -q '^limine-snapper-sync' "$calls" || fail "the whole setup-boot runs the Limine activation" "$(cat "$calls")"
pass "without the mode, the dispatcher runs the whole setup-boot and its Limine activation"
