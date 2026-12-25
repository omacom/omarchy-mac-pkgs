#!/bin/bash
set -euo pipefail
source "$(dirname "$0")/base-test.sh"

# setup-boot, omarchy-lifecycle-dispatch's boot setup operation: the GRUB
# console leaf, then the Limine leaf, from the staged package, with the rebuild
# request only on an image's first boot. kernel-cmdline runs the console leaf alone.
(( EUID != 0 )) || { pass 'fixture roots are ignored as root; behaviour cases skipped'; exit 0; }
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
root=$work/root
"$ROOT/install" "$root"
entry=$root/usr/lib/omarchy/mac-boot/setup-boot
[[ -x $entry && $(stat -c %a "$entry") == 755 ]] || fail 'the setup-boot entrypoint is staged for omarchy-lifecycle-dispatch'
for leaf in grub-console limine-boot m1n1-display; do
  cat >"$root/usr/lib/omarchy-mac/boot/setup/$leaf.sh" <<SH
echo "$leaf rebuild=\${OMARCHY_IMAGE_BOOT_REBUILD:-none}" >>"$work/ran"
[[ ! -e $work/$leaf-fail ]] || return 1
SH
done
run() { rm -f "$work/ran"; OMARCHY_MAC_BOOT_ROOT=$root "$entry" "$@"; }

run
[[ $(<"$work/ran") == $'grub-console rebuild=none\nlimine-boot rebuild=none\nm1n1-display rebuild=none' ]] || fail 'the console leaf runs, then the Limine leaf, then the display default' "$(cat "$work/ran")"
run image-first-boot
[[ $(<"$work/ran") == $'grub-console rebuild='"$root"$'/var/lib/omarchy/image/boot-rebuild\nlimine-boot rebuild='"$root"$'/var/lib/omarchy/image/boot-rebuild\nm1n1-display rebuild='"$root"'/var/lib/omarchy/image/boot-rebuild' ]] ||
  fail "an image's first boot asks for the deferred rebuild" "$(cat "$work/ran")"
pass 'setup-boot runs the console leaf, the Limine leaf, then the display default, asking for the rebuild on an image first boot'

run kernel-cmdline || fail 'setup-boot takes kernel-cmdline'
[[ $(<"$work/ran") == 'grub-console rebuild=none' ]] || fail 'kernel-cmdline runs the console leaf alone, without a rebuild request' "$(cat "$work/ran")"
pass 'setup-boot kernel-cmdline runs only the console leaf'

touch "$work/grub-console-fail"
if run 2>/dev/null; then fail 'a failed console leaf fails setup-boot'; fi
[[ $(<"$work/ran") == 'grub-console rebuild=none' ]] || fail 'the Limine leaf does not run after the console leaf failed'
if run kernel-cmdline 2>/dev/null; then fail 'a failed console leaf fails setup-boot kernel-cmdline'; fi
rm "$work/grub-console-fail"
touch "$work/limine-boot-fail"
if run 2>/dev/null; then fail 'a failed Limine leaf fails setup-boot'; fi
rm "$work/limine-boot-fail"
touch "$work/m1n1-display-fail"
if run 2>/dev/null; then fail 'a failed display leaf fails setup-boot'; fi
rm "$work/m1n1-display-fail"
for arguments in first-boot 'image-first-boot extra' 'kernel-cmdline extra' 'kernel-cmdline image-first-boot' 'image-first-boot kernel-cmdline'; do
  status=0
  # shellcheck disable=SC2086
  run $arguments 2>/dev/null || status=$?
  (( status == 2 )) || fail "setup-boot refuses '$arguments'"
  [[ ! -e $work/ran ]] || fail "setup-boot runs no leaf for '$arguments'"
done
pass 'a failed leaf fails setup-boot, and it takes only image-first-boot or kernel-cmdline'

# kernel-cmdline on an activated Limine Mac, through the staged leaves and boot
# updater: its boot update rebuilds Limine with the new argument and redeploys a
# drifted ESP loader; the owner's Limine defaults bar the command line and masked hook stay.
mac=$work/mac
stubs=$mac/stubs
esp=$mac/esp
etc=$mac/etc
hook=$etc/boot/hooks/pre.d/20-omarchy-mac-cmdline
"$ROOT/install" "$mac/root"
mkdir -p "$stubs" "$esp/EFI/BOOT" "$esp/EFI/Linux" "$etc/boot/hooks/pre.d" "$mac/limine" "$mac/runtime/default/limine" "$mac/boot/grub"
printf '#!/bin/bash\nexec "$@"\n' >"$stubs/sudo"
printf '#!/bin/bash\nexit 0\n' >"$stubs/omarchy-hw-apple-silicon"
printf '#!/bin/bash\necho linux-aurora\n' >"$stubs/omarchy-mac-kernel"
printf '#!/bin/bash\necho "base systemd autodetect"\n' >"$stubs/omarchy-mac-initramfs-hooks"
for name in grub-probe grub-mkconfig; do
  printf '#!/bin/bash\nexit 0\n' >"$stubs/$name"
done
for name in update-grub limine-snapper-sync systemctl; do
  printf '#!/bin/bash\necho "${0##*/} $*" >>"$TEST_CALLS"\n' >"$stubs/$name"
done
# limine-update builds the UKI and the menu entry's cmdline from the command line in the
# Limine defaults; with TEST_UKI_FAILS it carries on as limine-entry-tool can, building neither.
cat >"$stubs/limine-update" <<'SH'
#!/bin/bash
echo limine-update >>"$TEST_CALLS"
[[ -z ${TEST_UKI_FAILS:-} ]] || exit 0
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
for name in omarchy-mac-boot-update omarchy-mac-limine-active omarchy-mac-limine-cmdline omarchy-mac-limine-deploy; do
  ln -s "$mac/root/usr/bin/$name" "$stubs/$name"
done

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
ln -s /dev/null "$hook"
printf 'LIMINE\n' >"$mac/limine/BOOTAA64.EFI"
printf 'LIMINE older\n' >"$esp/EFI/BOOT/BOOTAA64.EFI"
printf 'UKI root=UUID=root-uuid rw rootflags=subvol=@ quiet splash\n' >"$esp/EFI/Linux/omarchy_linux-aurora.efi"
printf 'timeout: 5\ninterface_branding: Omarchy Bootloader\n\n/+Omarchy\ncomment: machine-id=aaaabbbbccccddddeeeeffff00001111\n  //linux-aurora\n    protocol: efi\n    path: boot():/EFI/Linux/omarchy_linux-aurora.efi\n    cmdline: root=UUID=root-uuid rw rootflags=subvol=@ quiet splash\n' >"$esp/limine.conf"
printf 'timeout: 5\nquiet: yes\ninterface_branding: Omarchy Bootloader\n' >"$mac/runtime/default/limine/limine.conf"
: >"$mac/limine.enabled"
cp "$etc/limine" "$mac/limine-before"

mac_run() {
  rm -f "$mac/calls"
  env TEST_CALLS="$mac/calls" PATH="$stubs:$PATH" OMARCHY_MAC_BOOT_ROOT="$mac/root" OMARCHY_PATH="$mac/runtime" \
    OMARCHY_GRUB_DEFAULT="$etc/grub" OMARCHY_GRUB_CONSOLE_PENDING="$mac/state/grub-console.pending" \
    OMARCHY_CRYPTTAB_INITRAMFS="$etc/crypttab.initramfs" OMARCHY_CRYPTTAB="$etc/crypttab" OMARCHY_FSTAB="$etc/fstab" \
    OMARCHY_SYSTEMD_RUN="$mac/no-systemd" OMARCHY_LIMINE_GATE="$mac/limine.enabled" OMARCHY_LIMINE_DEFAULT="$etc/limine" \
    OMARCHY_ESP="$esp" OMARCHY_LIMINE_EFI="$mac/limine/BOOTAA64.EFI" OMARCHY_UPDATE_GRUB_DEFAULT="$etc/update-grub" \
    OMARCHY_GRUB_TARGET="$mac/boot/grub/grub-aa64.efi" OMARCHY_GRUB_DIR="$mac/boot/grub" \
    OMARCHY_LIMINE_BOOT_HOOKS_DIR="$etc/boot/hooks/pre.d" OMARCHY_PACMAN_HOOKS_DIR="$etc/pacman.d/hooks" \
    OMARCHY_SYSTEMD_DIR="$etc/systemd/system" OMARCHY_MACHINE_ID="$etc/machine-id" \
    OMARCHY_LIMINE_MENU_DEFAULTS="$mac/root/usr/lib/omarchy/mac-boot/limine-menu-defaults" \
    "$mac/root/usr/lib/omarchy/mac-boot/setup-boot" "$@"
}

mac_run kernel-cmdline >/dev/null || fail 'setup-boot kernel-cmdline succeeds on a Limine Mac'
grep -Eq '^GRUB_CMDLINE_LINUX=".*arm64\.nosme' "$etc/grub" || fail 'kernel-cmdline puts arm64.nosme in the GRUB defaults' "$(cat "$etc/grub")"
grep -Fq 'arm64.nosme' "$esp/EFI/Linux/omarchy_linux-aurora.efi" || fail 'kernel-cmdline rebuilds the Limine UKI with arm64.nosme' "$(cat "$esp/EFI/Linux/omarchy_linux-aurora.efi")"
grep -Eq '^KERNEL_CMDLINE\[default\]\+?=".*arm64\.nosme' "$etc/limine" || fail "the Limine defaults' command line carries arm64.nosme" "$(cat "$etc/limine")"
diff <(grep -Ev '^KERNEL_CMDLINE\[default\]\+?=' "$mac/limine-before") <(grep -Ev '^KERNEL_CMDLINE\[default\]\+?=' "$etc/limine") >/dev/null ||
  fail 'kernel-cmdline keeps every Limine defaults line but the command line' "$(cat "$etc/limine")"
[[ -L $hook && $(readlink "$hook") == /dev/null ]] || fail "kernel-cmdline keeps the owner's masked command-line hook" "$(ls -l "$hook")"
cmp -s "$mac/limine/BOOTAA64.EFI" "$esp/EFI/BOOT/BOOTAA64.EFI" || fail 'the boot update kernel-cmdline runs redeploys a drifted ESP loader' "$(cat "$esp/EFI/BOOT/BOOTAA64.EFI")"
grep -q '^update-grub' "$mac/calls" || fail "the boot update refreshes GRUB's unused image where its tools are" "$(cat "$mac/calls")"
[[ ! -e $etc/pacman.d/hooks/81-omarchy-mac-limine-deploy.hook ]] || fail 'kernel-cmdline writes no Limine activation hook'
grep -Fxq limine-update "$mac/calls" || fail 'kernel-cmdline rebuilds Limine' "$(cat "$mac/calls")"
! grep -Eq '^(limine-snapper-sync|systemctl) ' "$mac/calls" || fail 'kernel-cmdline runs nothing of the Limine activation' "$(cat "$mac/calls")"
mac_run kernel-cmdline >/dev/null || fail 'a second setup-boot kernel-cmdline succeeds'
[[ ! -e $mac/calls ]] || fail 'a second kernel-cmdline run with nothing to change rebuilds nothing' "$(cat "$mac/calls")"
pass "setup-boot kernel-cmdline rebuilds Limine with the new argument through the boot update, keeping the owner's Limine defaults but the command line, and their masked hook"

# A Mac whose GRUB defaults and Limine entry predate arm64.nosme, and a boot update whose
# UKI fails to build but carries on, as limine-entry-tool can: kernel-cmdline finds the
# entry without the new word, keeps the journal and fails. The run that builds it clears it.
sed -i 's/ arm64\.nosme//' "$etc/grub" "$esp/limine.conf"
status=0
TEST_UKI_FAILS=1 mac_run kernel-cmdline >/dev/null 2>"$mac/err" || status=$?
(( status != 0 )) || fail 'kernel-cmdline fails when the rebuilt Limine entry lacks the new word'
grep -Fq 'linux-aurora entry in' "$mac/err" && grep -Fq 'lacks arm64.nosme;' "$mac/err" || fail 'kernel-cmdline names the word the Limine entry lacks' "$(cat "$mac/err")"
[[ -e $mac/state/grub-console.pending ]] || fail 'kernel-cmdline keeps the journal when the Limine entry lacks the new word'
grep -Fxq limine-update "$mac/calls" || fail 'the boot update ran limine-update' "$(cat "$mac/calls")"
mac_run kernel-cmdline >/dev/null || fail 'the next kernel-cmdline builds the Limine entry'
grep -Eq '^    cmdline: .*arm64\.nosme' "$esp/limine.conf" || fail 'the retry builds the Limine entry with arm64.nosme' "$(cat "$esp/limine.conf")"
[[ ! -e $mac/state/grub-console.pending ]] || fail 'a built Limine entry clears the journal'
pass "kernel-cmdline keeps its journal and fails when the boot update leaves the Limine entry without the new word, and clears it once the entry is built"

# A previous full setup can leave the defaults current and the menu stale without a journal.
sed -i 's/ arm64\.nosme//' "$esp/limine.conf"
if TEST_UKI_FAILS=1 mac_run kernel-cmdline >/dev/null 2>"$mac/err"; then fail 'kernel-cmdline accepted a stale Limine entry with unchanged defaults'; fi
grep -Fxq limine-update "$mac/calls" || fail 'kernel-cmdline did not try to rebuild the stale entry'
[[ -e $mac/state/grub-console.pending ]] || fail 'the stale entry repair stays pending'
mac_run kernel-cmdline >/dev/null || fail 'kernel-cmdline retries the stale entry repair'
grep -Eq '^    cmdline: .*arm64\.nosme' "$esp/limine.conf" || fail 'the retry left the Limine entry stale'
[[ ! -e $mac/state/grub-console.pending ]] || fail 'the repaired entry clears the journal'
pass 'kernel-cmdline repairs a stale Limine entry even when the defaults are current'

# With the hook masked, both Limine files can agree on the old command line.
sed -i 's/ arm64\.nosme//; s/ user4k=on//' "$etc/limine" "$esp/limine.conf"
mac_run kernel-cmdline >/dev/null || fail 'kernel-cmdline repairs stale Limine defaults'
for file in "$etc/limine" "$esp/limine.conf"; do
  grep -Fq 'user4k=on arm64.nosme' "$file" || fail "kernel-cmdline left $file behind GRUB" "$(cat "$file")"
done
[[ $(readlink "$hook") == /dev/null ]] || fail 'repair replaced the masked hook'
pass 'kernel-cmdline catches a stale entry even when it matches stale Limine defaults'

# The same Mac through the whole setup-boot: the Limine activation runs again,
# rewriting the defaults and relinking the hook over the owner's mask.
mac_run >/dev/null || fail 'the whole setup-boot activates Limine again on the same Mac'
[[ $(readlink "$hook") == "$stubs/omarchy-mac-limine-cmdline" ]] || fail 'the whole setup-boot relinks the command-line hook' "$(ls -l "$hook")"
! grep -q '^MAX_SNAPSHOT_ENTRIES=' "$etc/limine" || fail 'the whole setup-boot rewrites the Limine defaults' "$(cat "$etc/limine")"
grep -q '^limine-snapper-sync' "$mac/calls" || fail 'the whole setup-boot runs the Limine activation' "$(cat "$mac/calls")"
pass 'the whole setup-boot reruns the Limine activation that kernel-cmdline leaves out'

# kernel-cmdline on a Mac nothing can rebuild (a Limine gate without its defaults, no
# GRUB tools): no leaf follows the console leaf, so it keeps the journal and fails, run
# after run, until something can build the change.
pending=$mac/state/grub-console.pending
printf 'GRUB_CMDLINE_LINUX=""\nGRUB_CMDLINE_LINUX_DEFAULT="quiet splash"\n' >"$etc/grub"
rm "$etc/limine"
for attempt in first second; do
  status=0
  OMARCHY_GRUB_PROBE=omarchy-test-absent-grub-probe mac_run kernel-cmdline >/dev/null 2>"$mac/err" || status=$?
  (( status != 0 )) || fail "kernel-cmdline fails when nothing can rebuild the boot files ($attempt run)"
  grep -Fq "neither an active Limine nor GRUB's tools" "$mac/err" || fail "kernel-cmdline says why it failed ($attempt run)" "$(cat "$mac/err")"
  [[ -e $pending ]] || fail "kernel-cmdline keeps the journal when nothing was rebuilt ($attempt run)"
  [[ ! -e $mac/calls ]] || fail "kernel-cmdline rebuilds nothing without Limine or GRUB's tools ($attempt run)" "$(cat "$mac/calls")"
done
grep -Eq '^GRUB_CMDLINE_LINUX=".*arm64\.nosme' "$etc/grub" || fail 'the GRUB defaults hold the change waiting to be built' "$(cat "$etc/grub")"
mac_run kernel-cmdline >/dev/null || fail 'kernel-cmdline succeeds once GRUB tools are back'
grep -q '^update-grub' "$mac/calls" || fail 'the pending change is built once GRUB tools are back' "$(cat "$mac/calls")"
[[ ! -e $pending ]] || fail 'a built change clears the journal'
pass 'kernel-cmdline keeps its journal and fails while nothing can rebuild the boot files, and builds the change once something can'

# The whole setup-boot on the same Mac still leaves the build to the Limine leaf after it.
printf 'GRUB_CMDLINE_LINUX=""\nGRUB_CMDLINE_LINUX_DEFAULT="quiet splash"\n' >"$etc/grub"
rm -f "$etc/limine"
OMARCHY_GRUB_PROBE=omarchy-test-absent-grub-probe mac_run >/dev/null || fail 'the whole setup-boot succeeds without GRUB tools on a Mac that opted into Limine'
grep -Fxq limine-update "$mac/calls" || fail 'the Limine leaf builds the change' "$(cat "$mac/calls")"
grep -Fq 'arm64.nosme' "$esp/EFI/Linux/omarchy_linux-aurora.efi" || fail 'the Limine leaf builds the UKI with the change' "$(cat "$esp/EFI/Linux/omarchy_linux-aurora.efi")"
[[ ! -e $pending ]] || fail 'the whole setup-boot clears the journal for the Limine leaf to build'
pass 'the whole setup-boot on that Mac clears the journal and leaves the build to the Limine leaf'

# A detector that cannot tell the kernel (an unreadable package database, or not exactly one
# of linux-asahi and linux-aurora): kernel-cmdline, whose caller takes exit 0 as done, fails
# before changing anything. First on the Limine Mac, with a change already pending.
printf '#!/bin/bash\necho "Expected exactly one installed Apple Silicon kernel package" >&2\nexit 1\n' >"$stubs/omarchy-mac-kernel"
printf 'GRUB_CMDLINE_LINUX=""\nGRUB_CMDLINE_LINUX_DEFAULT="quiet splash"\n' >"$etc/grub"
cp "$etc/grub" "$mac/grub-before"
mkdir -p "$(dirname "$pending")"
touch "$pending"
[[ -e $mac/limine.enabled && -f $etc/limine ]] || fail 'the Limine Mac is still active for the detector case'
status=0
mac_run kernel-cmdline >/dev/null 2>"$mac/err" || status=$?
(( status != 0 )) || fail 'kernel-cmdline on a Limine Mac fails when the kernel detector fails'
grep -Fq 'cannot tell the installed Apple Silicon kernel' "$mac/err" || fail 'kernel-cmdline on a Limine Mac says it cannot tell the kernel' "$(cat "$mac/err")"
cmp -s "$mac/grub-before" "$etc/grub" || fail 'kernel-cmdline on a Limine Mac leaves the GRUB defaults alone when it cannot tell the kernel' "$(cat "$etc/grub")"
[[ -e $pending ]] || fail 'kernel-cmdline keeps the pending change when it cannot tell the kernel'
[[ ! -e $mac/calls ]] || fail 'kernel-cmdline on a Limine Mac runs no boot update when it cannot tell the kernel' "$(cat "$mac/calls")"
pass 'kernel-cmdline on a Limine Mac fails when it cannot tell the kernel, keeping the pending change and running no boot update'

# Then on a GRUB Mac with nothing pending: kernel-cmdline fails and writes no journal; the
# whole setup-boot's console leaf carries on as before, quietly, without Aurora's options.
rm "$mac/limine.enabled" "$pending"
status=0
mac_run kernel-cmdline >/dev/null 2>"$mac/err" || status=$?
(( status != 0 )) || fail 'kernel-cmdline on a GRUB Mac fails when the kernel detector fails'
grep -Fq 'cannot tell the installed Apple Silicon kernel' "$mac/err" || fail 'kernel-cmdline on a GRUB Mac says it cannot tell the kernel' "$(cat "$mac/err")"
cmp -s "$mac/grub-before" "$etc/grub" || fail 'kernel-cmdline on a GRUB Mac leaves the GRUB defaults alone when it cannot tell the kernel' "$(cat "$etc/grub")"
[[ ! -e $pending ]] || fail 'kernel-cmdline writes no journal when it cannot tell the kernel'
[[ ! -e $mac/calls ]] || fail 'kernel-cmdline on a GRUB Mac rebuilds nothing when it cannot tell the kernel' "$(cat "$mac/calls")"
mac_run >/dev/null 2>"$mac/err" || fail 'the whole setup-boot still succeeds on a GRUB Mac when the kernel detector fails' "$(cat "$mac/err")"
! grep -Fq 'Expected exactly one' "$mac/err" || fail "the whole setup-boot keeps the detector's message to itself" "$(cat "$mac/err")"
grep -Fxq 'GRUB_VIDEO_BACKEND="efi_gop"' "$etc/grub" || fail 'the whole setup-boot still writes the console settings' "$(cat "$etc/grub")"
! grep -Eq 'arm64\.nosme|user4k=' "$etc/grub" || fail 'the whole setup-boot adds no Aurora option for a kernel it cannot tell' "$(cat "$etc/grub")"
grep -q '^update-grub' "$mac/calls" || fail 'the whole setup-boot rebuilds GRUB with the console settings' "$(cat "$mac/calls")"
[[ ! -e $pending ]] || fail 'the whole setup-boot clears the journal once GRUB is rebuilt'
pass 'kernel-cmdline on a GRUB Mac fails and changes nothing when it cannot tell the kernel; the whole setup-boot carries on quietly without Aurora options'
