#!/bin/bash

set -euo pipefail

source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/base-test.sh"

(( EUID != 0 )) || { pass 'fixture roots are ignored as root; behaviour cases skipped'; exit 0; }

update="$ROOT/bin/omarchy-mac-boot-update"
test_tmp=$(mktemp -d)
trap 'rm -rf "$test_tmp"' EXIT

stub_bin="$test_tmp/bin"
calls="$test_tmp/calls"
gate="$test_tmp/limine.enabled"
limine_default="$test_tmp/limine"
grub_default="$test_tmp/grub"
fstab="$test_tmp/fstab"
mkdir -p "$stub_bin" "$test_tmp/run-systemd"
printf '#!/bin/bash\nexit "${TEST_CHROOT:-1}"\n' >"$stub_bin/systemd-detect-virt"
chmod +x "$stub_bin/systemd-detect-virt"

for name in update-grub limine-update omarchy-mac-limine-deploy; do
  cat >"$stub_bin/$name" <<SH
#!/bin/bash
echo "$name \$*" >>"$calls"
[[ -z \${FAIL_$(tr - _ <<<"$name")-} ]] || exit 1
SH
  chmod +x "$stub_bin/$name"
done
cat >"$stub_bin/omarchy-hw-apple-silicon" <<'SH'
#!/bin/bash
exit 0
SH
printf '#!/bin/bash\nexit 0\n' >"$stub_bin/grub-probe"
printf '#!/bin/bash\nexit 0\n' >"$stub_bin/grub-mkconfig"
chmod +x "$stub_bin/omarchy-hw-apple-silicon" "$stub_bin/grub-probe" "$stub_bin/grub-mkconfig"
ln -s "$ROOT/bin/omarchy-mac-limine-active" "$stub_bin/omarchy-mac-limine-active"
ln -s "$ROOT/bin/omarchy-mac-limine-cmdline" "$stub_bin/omarchy-mac-limine-cmdline"

printf 'GRUB_CMDLINE_LINUX="rd.luks.name=abc=root"\nGRUB_CMDLINE_LINUX_DEFAULT="quiet splash"\n' >"$grub_default"
printf 'UUID=root-uuid / btrfs subvol=@ 0 0\n' >"$fstab"

unset OMARCHY_DEVICE_TREE_COMPATIBLE OMARCHY_SYSTEMD_RUN TEST_CHROOT

run() {
  OMARCHY_LIMINE_GATE="$gate" OMARCHY_LIMINE_DEFAULT="$limine_default" OMARCHY_GRUB_DEFAULT="$grub_default" \
    OMARCHY_FSTAB="$fstab" OMARCHY_LIMINE_DROPINS="$test_tmp/limine-entry-tool.d" OMARCHY_CRYPTTAB_INITRAMFS="$test_tmp/crypttab.initramfs" \
    OMARCHY_CRYPTTAB="$test_tmp/crypttab" OMARCHY_DEVICE_TREE_COMPATIBLE="$test_tmp/compatible" \
    OMARCHY_SYSTEMD_RUN="${OMARCHY_SYSTEMD_RUN:-$test_tmp/run-systemd}" PATH="$stub_bin:$PATH" bash "$update"
}

# A GRUB Mac: no gate, no Limine defaults.
: >"$calls"
run || fail "boot update on a GRUB Mac succeeds"
[[ $(cat "$calls") == "update-grub " ]] || fail "a GRUB Mac only regenerates GRUB" "$(cat "$calls")"
pass "a GRUB Mac regenerates GRUB only"

# A Limine Mac: GRUB, then the command line, the UKI and the ESP's Limine.
: >"$gate"
printf 'ESP_PATH="/boot/efi"\nKERNEL_CMDLINE[default]="root=UUID=stale rw"\n' >"$limine_default"
: >"$calls"
run || fail "boot update on a Limine Mac succeeds"
[[ $(cat "$calls") == $'update-grub \nlimine-update \nomarchy-mac-limine-deploy ' ]] ||
  fail "a Limine Mac still refreshes the GRUB image it carries, then rebuilds and deploys Limine" "$(cat "$calls")"
grep -Fxq 'KERNEL_CMDLINE[default]+="root=UUID=root-uuid rw rootflags=subvol=@ rd.luks.name=abc=root quiet splash rd.luks.options=abc=tries=0"' "$limine_default" ||
  fail "the Limine command line is re-derived from GRUB's defaults before limine-update" "$(cat "$limine_default")"
pass "a Limine Mac rebuilds Limine from GRUB's defaults file"

printf 'apple,j815\0apple,t8142\0apple,arm-platform\0' >"$test_tmp/compatible"
cp "$grub_default" "$test_tmp/grub-before-m5"
run || fail "an M5 Limine rebuild succeeds before setup-boot"
grep -Fq ' arm64.nomte"' "$limine_default" || fail "the M5 rebuild adds arm64.nomte" "$(cat "$limine_default")"
rm "$test_tmp/compatible"
OMARCHY_SYSTEMD_RUN="$test_tmp/no-systemd" run || fail "offline boot update after live M5 rebuild succeeds"
grep -Fq ' arm64.nomte"' "$limine_default" && cmp -s "$grub_default" "$test_tmp/grub-before-m5" ||
  fail "offline boot update preserves arm64.nomte without mutating GRUB" "$(cat "$limine_default")"
TEST_CHROOT=0 run || fail "chroot boot update after live M5 rebuild succeeds"
grep -Fq ' arm64.nomte"' "$limine_default" && cmp -s "$grub_default" "$test_tmp/grub-before-m5" ||
  fail "chroot boot update preserves arm64.nomte without mutating GRUB" "$(cat "$limine_default")"
printf 'GRUB_CMDLINE_LINUX="rd.luks.name=abc=root"\nGRUB_CMDLINE_LINUX_DEFAULT="quiet -- rescue"\n' >"$grub_default"
TEST_CHROOT=0 run || fail "chroot boot update with init arguments succeeds"
grep -Eq ' arm64\.nomte ([^ ]+ )*-- rescue( |"$)' "$limine_default" ||
  fail "chroot boot update keeps arm64.nomte ahead of --" "$(cat "$limine_default")"
cp "$test_tmp/grub-before-m5" "$grub_default"
printf 'apple,j716s\0apple,t6050\0apple,arm-platform\0' >"$test_tmp/compatible"
run || fail "live non-T8142 boot update drops stale arm64.nomte"
! grep -Fq 'arm64.nomte' "$limine_default" || fail "live non-T8142 boot update drops stale arm64.nomte" "$(cat "$limine_default")"
pass "M5 Limine rebuilds add arm64.nomte before setup-boot and preserve it across offline and chroot repairs"

# A fresh image's first boot never booted GRUB: it leaves GRUB alone.
: >"$calls"
OMARCHY_MAC_BOOT_UPDATE_GRUB=0 run || fail "boot update without GRUB on a Limine Mac succeeds"
[[ $(cat "$calls") == $'limine-update \nomarchy-mac-limine-deploy ' ]] ||
  fail "OMARCHY_MAC_BOOT_UPDATE_GRUB=0 only rebuilds and deploys Limine" "$(cat "$calls")"
pass "a Limine Mac asked to leave GRUB alone runs no GRUB step"

# An image that never shipped GRUB: update-grub still ships with asahi-scripts,
# so the absence of GRUB's own tools is what must stop the refresh.
cat >"$stub_bin/omarchy-cmd-present" <<'SH'
#!/bin/bash
[[ $1 != "grub-probe" ]] && command -v "$1" >/dev/null 2>&1
SH
chmod +x "$stub_bin/omarchy-cmd-present"
mv "$stub_bin/grub-probe" "$test_tmp/grub-probe.away"
: >"$calls"
run || fail "boot update succeeds without GRUB installed"
[[ $(cat "$calls") == $'limine-update \nomarchy-mac-limine-deploy ' ]] ||
  fail "without GRUB the boot update only rebuilds and deploys Limine" "$(cat "$calls")"
mv "$test_tmp/grub-probe.away" "$stub_bin/grub-probe"
rm "$stub_bin/omarchy-cmd-present"
pass "a Mac with no GRUB needs none"

: >"$calls"
FAIL_limine_update=1 run && fail "a failed limine-update fails the boot update"
! grep -q omarchy-mac-limine-deploy "$calls" || fail "Limine is not deployed after a failed limine-update"
pass "a failed limine-update stops the boot update"

# Guarded GRUB refresh (--grub, --grub-if-drifted, and 93-omarchy-mac-boot-grub.hook).
grub_root=$test_tmp/grub-root
hook_script=$ROOT/files/usr/share/libalpm/scripts/omarchy-mac-boot-grub
hook_file=$ROOT/files/usr/share/libalpm/hooks/93-omarchy-mac-boot-grub.hook
initramfs_hook=$ROOT/files/usr/share/libalpm/hooks/91-omarchy-mac-boot-initramfs.hook

bash "$ROOT/install" "$test_tmp/stage"
[[ -x $test_tmp/stage/usr/share/libalpm/scripts/omarchy-mac-boot-grub &&
   -f $test_tmp/stage/usr/share/libalpm/hooks/93-omarchy-mac-boot-grub.hook ]] ||
  fail "install stages the GRUB hook and its script"
grep -Fxq 'Operation = Install' "$hook_file" &&
  grep -Fxq 'Operation = Upgrade' "$hook_file" &&
  grep -Fxq 'Operation = Remove' "$hook_file" &&
  grep -Fxq 'Target = usr/lib/modules/*/vmlinuz' "$hook_file" &&
  grep -Fxq 'Target = omarchy-mac-boot' "$hook_file" ||
  fail "93-omarchy-mac-boot-grub.hook watches vmlinuz install/upgrade/remove and omarchy-mac-boot"
grep -Fxq 'Target = etc/mkinitcpio.conf.d/00-omarchy-hooks.conf' "$initramfs_hook" ||
  fail "91-omarchy-mac-boot-initramfs.hook watches 00-omarchy-hooks.conf"
pass "GRUB and initramfs hooks are staged with expected triggers"

cat >"$stub_bin/grub-mkconfig" <<'SH'
#!/bin/bash
echo "grub-mkconfig $*" >>"$TEST_CALLS"
[[ -z ${FAIL_GRUB_MKCONFIG:-} ]] || exit 1
out=""
while (($#)); do
  case $1 in
    -o) out=$2; shift 2 ;;
    *) shift ;;
  esac
done
cat "$TEST_GRUB_OUTPUT" >"$out"
SH
cat >"$stub_bin/grub-script-check" <<'SH'
#!/bin/bash
echo "grub-script-check $*" >>"$TEST_CALLS"
[[ -z ${FAIL_GRUB_CHECK:-} ]] || exit 1
SH
cat >"$stub_bin/omarchy-cmd-present" <<'SH'
#!/bin/bash
[[ -z ${MISSING_CMD:-} || $1 != "$MISSING_CMD" ]] && command -v "$1" >/dev/null 2>&1
SH
chmod +x "$stub_bin/grub-mkconfig" "$stub_bin/grub-script-check" "$stub_bin/omarchy-cmd-present"
ln -sf "$update" "$stub_bin/omarchy-mac-boot-update"

setup_grub_root() {
  rm -rf "$grub_root"
  mkdir -p "$grub_root/boot/grub" "$grub_root/var/lib/omarchy-mac-boot" "$grub_root/etc/omarchy-mac-boot"
  printf 'kernel\n' >"$grub_root/boot/vmlinuz-linux-aurora"
  printf 'initramfs\n' >"$grub_root/boot/initramfs-linux-aurora.img"
  cat >"$grub_root/boot/grub/grub.cfg" <<'CFG'
#
# DO NOT EDIT THIS FILE
#
menuentry 'Arch Linux' {
  linux /boot/vmlinuz-linux-asahi root=UUID=abc rw
  initrd /boot/initramfs-linux-asahi.img
}
CFG
  cat >"$test_tmp/new-grub.cfg" <<'CFG'
#
# DO NOT EDIT THIS FILE
#
menuentry 'Arch Linux' {
  linux /boot/vmlinuz-linux-aurora root=UUID=abc rw
  initrd /boot/initramfs-linux-aurora.img
}
CFG
}

run_grub() {
  TEST_CALLS=$calls TEST_GRUB_OUTPUT=$test_tmp/new-grub.cfg \
    OMARCHY_MAC_BOOT_ROOT=$grub_root PATH="$stub_bin:$PATH" \
    bash "$update" "$@"
}

export TEST_GRUB_BOOT_PATH=/boot

# Swapping linux-asahi -> linux-aurora refreshes grub.cfg atomically and backs up the old one.
setup_grub_root
: >"$calls"
run_grub --grub || fail "--grub refreshes a drifted grub.cfg"
grep -Fq 'vmlinuz-linux-aurora' "$grub_root/boot/grub/grub.cfg" &&
  grep -Fq 'vmlinuz-linux-asahi' "$grub_root/boot/grub/grub.cfg.bak" &&
  [[ ! -e $grub_root/boot/grub/grub.cfg.omarchy-new ]] &&
  [[ ! -e $grub_root/var/lib/omarchy-mac-boot/grub-refresh-failed ]] ||
  fail "--grub installs validated config, backs up the old one, and clears the marker"
pass "--grub refreshes grub.cfg atomically with backup and validation"

# --grub-if-drifted is a no-op when grub.cfg already matches, and heals drift on omarchy-mac-boot upgrade.
: >"$calls"
printf 'omarchy-mac-boot\n' | TEST_CALLS=$calls TEST_GRUB_OUTPUT=$test_tmp/new-grub.cfg \
  OMARCHY_MAC_BOOT_ROOT=$grub_root PATH="$stub_bin:$PATH" bash "$hook_script" ||
  fail "package trigger succeeds on an up-to-date grub.cfg"
[[ ! -s $calls ]] || fail "package trigger skips grub-mkconfig when grub.cfg is already current" "$(cat "$calls")"

setup_grub_root
: >"$calls"
printf 'omarchy-mac-boot\n' | TEST_CALLS=$calls TEST_GRUB_OUTPUT=$test_tmp/new-grub.cfg \
  OMARCHY_MAC_BOOT_ROOT=$grub_root PATH="$stub_bin:$PATH" bash "$hook_script" ||
  fail "package trigger heals a drifted grub.cfg"
grep -Fq 'vmlinuz-linux-aurora' "$grub_root/boot/grub/grub.cfg" ||
  fail "package trigger replaces stale linux-asahi entries with linux-aurora"
pass "package trigger skips healthy GRUB configs and heals drifted ones"

# An extra test kernel is bootable, but must not replace the packaged kernel.
setup_grub_root
cp "$grub_root/boot/vmlinuz-linux-aurora" "$grub_root/boot/vmlinuz-linux-aurora-wip"
cp "$grub_root/boot/initramfs-linux-aurora.img" "$grub_root/boot/initramfs-linux-aurora-wip.img"
cp "$test_tmp/new-grub.cfg" "$test_tmp/current.cfg"
sed 's/linux-aurora/linux-aurora-wip/g' "$test_tmp/current.cfg" >"$test_tmp/new-grub.cfg"
echo '# Found /boot/vmlinuz-linux-aurora' >>"$test_tmp/new-grub.cfg"
cp "$test_tmp/current.cfg" "$grub_root/boot/grub/grub.cfg"
run_grub --grub 2>/dev/null && fail "a menu with only the test kernel must not replace the working menu"
cmp -s "$test_tmp/current.cfg" "$grub_root/boot/grub/grub.cfg" &&
  grep -Fq 'vmlinuz-linux-aurora' "$grub_root/var/lib/omarchy-mac-boot/grub-refresh-failed" ||
  fail "an omitted Apple kernel is reported without replacing grub.cfg"
cp "$test_tmp/new-grub.cfg" "$grub_root/boot/grub/grub.cfg"
cp "$test_tmp/current.cfg" "$test_tmp/new-grub.cfg"
run_grub --grub-if-drifted || fail "an omitted kernel can be put back"
cmp -s "$test_tmp/current.cfg" "$grub_root/boot/grub/grub.cfg" || fail "a comment cannot stand in for a kernel entry"
pass "the installed Apple kernel needs its own linux entry before and after a refresh"

# Hand-edited grub.cfg without the generated header is left untouched.
setup_grub_root
printf '# custom grub\nmenuentry custom { linux /boot/vmlinuz-linux-asahi }\n' >"$grub_root/boot/grub/grub.cfg"
: >"$calls"
run_grub --grub 2>"$test_tmp/hand.err" || fail "hand-edited grub.cfg returns 0 without overwriting"
[[ ! -s $calls ]] && grep -Fq 'leaving hand-edited' "$test_tmp/hand.err" &&
  grep -Fq '# custom grub' "$grub_root/boot/grub/grub.cfg" ||
  fail "hand-edited grub.cfg is preserved with a warning"
pass "hand-edited grub.cfg is never overwritten"

# owner-boot-chain skips regeneration completely.
setup_grub_root
: >"$grub_root/etc/omarchy-mac-boot/owner-boot-chain"
: >"$calls"
run_grub --grub || fail "owner-boot-chain skips --grub cleanly"
[[ ! -s $calls ]] && grep -Fq 'vmlinuz-linux-asahi' "$grub_root/boot/grub/grub.cfg" ||
  fail "owner-boot-chain leaves grub.cfg untouched"
pass "owner-boot-chain skips GRUB regeneration"

# Missing initramfs or zero kernels refuses to regenerate and records the failure marker.
setup_grub_root
rm "$grub_root/boot/initramfs-linux-aurora.img"
: >"$calls"
run_grub --grub 2>/dev/null && fail "missing initramfs fails --grub"
[[ ! -s $calls ]] && grep -Fq 'missing or empty /boot/initramfs-linux-aurora.img' "$grub_root/var/lib/omarchy-mac-boot/grub-refresh-failed" &&
  grep -Fq 'vmlinuz-linux-asahi' "$grub_root/boot/grub/grub.cfg" ||
  fail "missing initramfs records the failure marker without touching grub.cfg"

setup_grub_root
rm "$grub_root/boot/vmlinuz-linux-aurora" "$grub_root/boot/initramfs-linux-aurora.img"
run_grub --grub 2>/dev/null && fail "zero kernels fails --grub"
grep -Fq 'no kernel images found under /boot' "$grub_root/var/lib/omarchy-mac-boot/grub-refresh-failed" ||
  fail "zero kernels records the failure marker"
pass "missing initramfs and empty /boot refuse to overwrite grub.cfg and set the failure marker"

# Failed grub-script-check or missing path in generated output keeps the existing grub.cfg.
setup_grub_root
FAIL_GRUB_CHECK=1 run_grub --grub 2>/dev/null && fail "failed grub-script-check fails --grub"
grep -Fq 'vmlinuz-linux-asahi' "$grub_root/boot/grub/grub.cfg" &&
  grep -Fq 'grub-script-check' "$grub_root/var/lib/omarchy-mac-boot/grub-refresh-failed" ||
  fail "failed grub-script-check leaves grub.cfg intact and records the marker"

setup_grub_root
cat >"$test_tmp/new-grub.cfg" <<'CFG'
# DO NOT EDIT THIS FILE
menuentry 'Broken' {
  linux /boot/vmlinuz-linux-aurora root=UUID=abc rw
}
CFG
run_grub --grub 2>/dev/null && fail "generated grub.cfg without initrd fails --grub"
grep -Fq 'no initrd entries' "$grub_root/var/lib/omarchy-mac-boot/grub-refresh-failed" &&
  grep -Fq 'vmlinuz-linux-asahi' "$grub_root/boot/grub/grub.cfg" ||
  fail "missing initrd in generated grub.cfg leaves the old file intact"
pass "validation rejects broken generated grub.cfg before replacing the live file"

# Missing grub-mkconfig exits 0 cleanly (isolated PATH so a host /usr/bin/grub-mkconfig never leaks in).
setup_grub_root
: >"$calls"
no_grub_bin=$test_tmp/no-grub-bin
mkdir -p "$no_grub_bin"
for tool in grep tr dirname rm cp mv sync cat; do
  ln -sf "$(command -v "$tool")" "$no_grub_bin/$tool"
done
cp "$stub_bin/omarchy-hw-apple-silicon" "$stub_bin/grub-probe" "$no_grub_bin/"
PATH="$no_grub_bin" TEST_CALLS=$calls TEST_GRUB_OUTPUT=$test_tmp/new-grub.cfg \
  OMARCHY_MAC_BOOT_ROOT=$grub_root /bin/bash "$update" --grub || fail "missing grub-mkconfig exits 0"
[[ ! -s $calls ]] || fail "missing grub-mkconfig runs nothing"
pass "missing grub-mkconfig is a clean no-op"

# Btrfs subvolume paths (/@/boot/vmlinuz-...) validate cleanly and do not trigger false drift.
setup_grub_root
TEST_GRUB_BOOT_PATH=/@/boot
cat >"$test_tmp/new-grub.cfg" <<'CFG'
#
# DO NOT EDIT THIS FILE
#
menuentry 'Arch Linux' {
  linux /@/boot/vmlinuz-linux-aurora root=UUID=abc rootflags=subvol=@ rw
  initrd /@/boot/initramfs-linux-aurora.img
}
CFG
: >"$calls"
run_grub --grub || fail "--grub accepts btrfs subvolume /@/boot paths"
grep -Fq '/@/boot/vmlinuz-linux-aurora' "$grub_root/boot/grub/grub.cfg" ||
  fail "--grub writes btrfs subvolume config cleanly"
: >"$calls"
run_grub --grub-if-drifted || fail "--grub-if-drifted passes on valid btrfs subvolume config"
[[ ! -s $calls ]] || fail "--grub-if-drifted does not falsely regenerate valid /@/boot paths" "$(cat "$calls")"
pass "btrfs subvolume /@/boot paths validate cleanly without false drift"

cp "$test_tmp/new-grub.cfg" "$test_tmp/current.cfg"
sed 's|/@/boot/|/@old/boot/|g' "$test_tmp/current.cfg" >"$test_tmp/new-grub.cfg"
run_grub --grub 2>/dev/null && fail "a different subvolume cannot stand in for the mounted boot directory"
cmp -s "$test_tmp/current.cfg" "$grub_root/boot/grub/grub.cfg" &&
  grep -Fq '/@old/boot/' "$grub_root/var/lib/omarchy-mac-boot/grub-refresh-failed" ||
  fail "the stale subvolume is reported and the working menu survives"
cp "$test_tmp/new-grub.cfg" "$grub_root/boot/grub/grub.cfg"
run_grub --grub-if-drifted 2>/dev/null && fail "a stale generated menu cannot clear the failure marker"
[[ -s $grub_root/var/lib/omarchy-mac-boot/grub-refresh-failed ]] || fail "the failed repair stays recorded"
cp "$test_tmp/current.cfg" "$test_tmp/new-grub.cfg"
run_grub --grub-if-drifted || fail "a new menu for the mounted subvolume repairs the stale one"
cmp -s "$test_tmp/current.cfg" "$grub_root/boot/grub/grub.cfg" || fail "the repair installs the right subvolume"
pass "GRUB refresh and drift checks use the mounted boot directory"

TEST_GRUB_BOOT_PATH=/
sed -e 's|/@/boot/|/|g' -e 's/  linux /  linuxefi /' -e 's/  initrd /  initrdefi /' "$test_tmp/current.cfg" >"$test_tmp/new-grub.cfg"
update="$test_tmp/stage/usr/bin/omarchy-mac-boot-update" run_grub --grub || fail "a separate boot partition uses paths relative to its root"
pass "a separate boot partition supports linuxefi and initrdefi"

cp "$test_tmp/new-grub.cfg" "$test_tmp/current.cfg"
sed '/^  initrdefi/i }\nmenuentry Other {' "$test_tmp/current.cfg" >"$test_tmp/new-grub.cfg"
run_grub --grub 2>/dev/null && fail "an initramfs in another entry cannot complete the kernel entry"
cmp -s "$test_tmp/current.cfg" "$grub_root/boot/grub/grub.cfg" || fail "split entries leave the working menu intact"
pass "the kernel and initramfs belong to the same entry"

TEST_GRUB_BOOT_PATH=/boot

# os-prober entries for other Linux installations do not block --grub or cause false drift,
# and cannot mask a missing 10_linux section for this installation.
setup_grub_root
cat >"$test_tmp/new-grub.cfg" <<'CFG'
#
# DO NOT EDIT THIS FILE
#
### BEGIN /etc/grub.d/00_header ###
set timeout=5
### END /etc/grub.d/00_header ###
### BEGIN /etc/grub.d/10_linux ###
menuentry 'Arch Linux' {
  linux /boot/vmlinuz-linux-aurora root=UUID=abc rw
  initrd /boot/initramfs-linux-aurora.img
}
### END /etc/grub.d/10_linux ###
### BEGIN /etc/grub.d/30_os-prober ###
menuentry 'Fedora Asahi Remix' {
  linux /boot/vmlinuz-6.12.0-fedora root=UUID=other rw
  initrd /boot/initramfs-6.12.0-fedora.img
}
### END /etc/grub.d/30_os-prober ###
CFG
: >"$calls"
run_grub --grub || fail "--grub allows os-prober entries pointing to other partitions"
grep -Fq 'vmlinuz-linux-aurora' "$grub_root/boot/grub/grub.cfg" &&
  grep -Fq 'vmlinuz-6.12.0-fedora' "$grub_root/boot/grub/grub.cfg" ||
  fail "--grub installs config preserving 10_linux and 30_os-prober sections"
: >"$calls"
run_grub --grub-if-drifted || fail "--grub-if-drifted passes with os-prober entries present"
[[ ! -s $calls ]] || fail "--grub-if-drifted ignores os-prober kernels on other partitions" "$(cat "$calls")"

setup_grub_root
cat >"$test_tmp/new-grub.cfg" <<'CFG'
#
# DO NOT EDIT THIS FILE
#
### BEGIN /etc/grub.d/00_header ###
set timeout=5
### END /etc/grub.d/00_header ###
### BEGIN /etc/grub.d/30_os-prober ###
menuentry 'Other Omarchy' {
  linux /boot/vmlinuz-linux-aurora root=UUID=other rw
  initrd /boot/initramfs-linux-aurora.img
}
### END /etc/grub.d/30_os-prober ###
CFG
run_grub --grub 2>/dev/null && fail "generated grub.cfg without 10_linux fails even when 30_os-prober has entries"
grep -Fq 'no linux entries found' "$grub_root/var/lib/omarchy-mac-boot/grub-refresh-failed" &&
  grep -Fq 'vmlinuz-linux-asahi' "$grub_root/boot/grub/grub.cfg" ||
  fail "missing 10_linux section keeps existing grub.cfg intact"
pass "os-prober sections neither block valid refreshes nor mask missing 10_linux entries"
