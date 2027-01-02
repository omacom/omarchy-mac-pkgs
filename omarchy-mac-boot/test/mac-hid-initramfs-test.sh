#!/bin/bash

set -euo pipefail

ROOT=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
files=$ROOT/files
hid_conf=$files/etc/mkinitcpio.conf.d/92-omarchy-mac-hid.conf
install_hook=$files/etc/initcpio/install/omarchy-vendorfw
late_sh=$files/usr/lib/omarchy/initcpio/omarchy-vendorfw.sh
late_unit=$files/usr/lib/omarchy/initcpio/omarchy-vendorfw.service
early_sh=$files/usr/lib/omarchy/initcpio/omarchy-vendorfw-initrd.sh
early_unit=$files/usr/lib/omarchy/initcpio/omarchy-vendorfw-initrd.service
cryptsetup_dropin=$files/usr/lib/omarchy/initcpio/omarchy-vendorfw-cryptsetup.conf

fail() {
  echo "not ok - $1" >&2
  [[ $# -lt 2 ]] || printf '%s\n' "$2" >&2
  exit 1
}

[[ -f $hid_conf ]] || fail "92-omarchy-mac-hid.conf is in the package files tree"
[[ -f $install_hook ]] || fail "the omarchy-vendorfw install hook is in the package files tree"
[[ -f $late_sh ]] || fail "omarchy-vendorfw.sh is in the package files tree"
[[ -f $late_unit ]] || fail "the post-mount vendorfw unit is in the package files tree"
[[ -f $early_sh ]] || fail "omarchy-vendorfw-initrd.sh is in the package files tree"
[[ -f $early_unit ]] || fail "omarchy-vendorfw-initrd.service is in the package files tree"
[[ -f $cryptsetup_dropin ]] || fail "the systemd-cryptsetup@.service drop-in is in the package files tree"
[[ ! -e $files/usr/lib/omarchy/initcpio/omarchy-vendorfw-sysroot.service ]] ||
  fail "omarchy-vendorfw-sysroot.service must not ship"
# T3a may ship etc/systemd/system/omarchy-vendor-firmware.service in this
# files/ tree. That is a companion; this test does not forbid it.

grep -Fq 'After=sysroot.mount' "$late_unit" ||
  fail "the late unit still waits for sysroot.mount"
grep -Fq 'Before=cryptsetup-pre.target' "$early_unit" ||
  fail "the early unit is ordered Before=cryptsetup-pre.target"
if grep -E '^(After|Wants|Requires|BindsTo)=' "$early_unit" | grep -Fq 'dev-disk-by'; then
  fail "the early unit must not wait on one ESP device: a migrated Mac keeps its own ESP"
fi
grep -Eq '^JobTimeoutSec=' "$early_unit" ||
  fail "the early unit sets JobTimeoutSec so a missing ESP cannot hang forever"
grep -Fq 'DefaultDependencies=no' "$early_unit" ||
  fail "the early unit sets DefaultDependencies=no"
grep -Fq 'WantedBy=initrd-root-device.target' "$early_unit" ||
  fail "the early unit is WantedBy initrd-root-device.target"
grep -E '^WantedBy=' "$early_unit" | grep -Fq 'sysinit.target' ||
  fail "the early unit is WantedBy sysinit.target"
if grep -Fq 'After=sysroot.mount' "$early_unit"; then
  fail "the early unit must not wait for sysroot.mount"
fi
grep -Fq 'omarchy-vendorfw-initrd.service' "$install_hook" ||
  fail "the combined hook installs omarchy-vendorfw-initrd.service"
grep -Fq 'omarchy-vendorfw.service' "$install_hook" ||
  fail "the combined hook still installs the post-mount unit"
grep -Fq 'initrd-root-device.target.wants/omarchy-vendorfw-initrd.service' "$install_hook" ||
  fail "the install hook links the early unit into initrd-root-device.target.wants"
grep -Fq 'sysinit.target.wants/omarchy-vendorfw-initrd.service' "$install_hook" ||
  fail "the install hook links the early unit into sysinit.target.wants"
grep -Fq 'systemd-cryptsetup@.service.d/omarchy-vendorfw-initrd.conf' "$install_hook" ||
  fail "the install hook installs the systemd-cryptsetup@.service drop-in"
grep -Fq 'add_systemd_unit cryptsetup-pre.target' "$install_hook" ||
  fail "the install hook adds cryptsetup-pre.target when systemd is in the initramfs"
grep -Fq 'Wants=omarchy-vendorfw-initrd.service' "$cryptsetup_dropin" ||
  fail "the cryptsetup drop-in Wants the early vendorfw unit"
grep -Fq 'After=omarchy-vendorfw-initrd.service' "$cryptsetup_dropin" ||
  fail "the cryptsetup drop-in is After the early vendorfw unit"
if grep -E 'add_dir[[:space:]]+/vendorfw' "$install_hook"; then
  fail "the install hook must not pre-create /vendorfw or /vendorfw/apple"
fi
grep -Fq '4F4D-5801' "$early_sh" ||
  fail "the early helper discovers the image ESP UUID"
grep -Fq 'vendorfw/firmware.cpio' "$early_sh" ||
  fail "the early helper unpacks ESP vendorfw/firmware.cpio"
grep -Fq '/run/omarchy-vendorfw-initrd.status' "$early_sh" ||
  fail "the early helper records /run/omarchy-vendorfw-initrd.status when firmware is missing"
grep -Fq 'missing' "$early_sh" ||
  fail "the early helper records status=missing"
# The passphrase prompt waits for this helper, so it waits only for the
# events it replays, never for the whole udev queue (a display driver can be
# probing for seconds).
if grep -Eq '^[[:space:]]*[^#]*udevadm settle' "$early_sh"; then
  fail "the early helper must not wait for the whole udev queue"
fi
settled=$(grep -E '^[[:space:]]*[^#]*udevadm trigger .*--settle' "$early_sh" || true)
[[ $(grep -c . <<<"$settled") == 1 ]] ||
  fail "the early helper waits for exactly one replay" "$settled"
for subsystem in hid input spi; do
  grep -Fq -- "--subsystem-match=$subsystem" <<<"$settled" ||
    fail "the early helper waits for the replayed $subsystem events (keyboard path)" "$settled"
done
if grep -Fq -- '--subsystem-match=platform' <<<"$settled"; then
  fail "the early helper must not wait for replayed platform events" "$settled"
fi
grep -Eq '^[[:space:]]*udevadm trigger --action=add --subsystem-match=platform' "$early_sh" ||
  fail "the early helper still replays platform devices"
grep -Fq 'add_binary timeout' "$install_hook" ||
  fail "the install hook adds timeout, which bounds the replay wait"
grep -Eq '^[[:space:]]*bound="timeout 10"' "$early_sh" ||
  fail "the early helper bounds the input replay wait to 10 seconds"
grep -Fq '$bound udevadm trigger' <<<"$settled" ||
  fail "the early helper runs the waited-for input replay under \$bound" "$settled"
grep -Fq 'menci/archlinuxarm:latest' "${BASH_SOURCE[0]}" ||
  fail "the container image is Arch Linux ARM"
if grep -Eq '[|][|] image=' "${BASH_SOURCE[0]}"; then
  fail "the test must not silently fall back to another container image"
fi
grep -Fq -- '--privileged' "${BASH_SOURCE[0]}" ||
  fail "the container run is privileged"
grep -Fq 'PARTUUID' "$late_sh" ||
  fail "the late script still mounts the ESP by PARTUUID"
grep -Fq 'apple/tpmtfw-' "$hid_conf" ||
  fail "the HID drop-in documents the MTP firmware path"
grep -Fq 'dockchannel-hid' "$hid_conf" ||
  fail "the HID drop-in names dockchannel-hid"
if grep -v '^#' "$hid_conf" | grep -Eq '(^|[^[:alnum:]_-])apple[-_]mtp([^[:alnum:]_-]|$)'; then
  fail "linux-aurora has no standalone apple-mtp module to name"
fi
echo 'ok - original late vendorfw preserved; distinct omarchy-vendorfw-initrd predecessor'

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
stub=$tmp/bin
mkdir -p "$stub" "$tmp/modinfo"

cat >"$stub/modinfo" <<'SH'
#!/bin/sh
kernel=
want_filename=0
if [ -n "$MODINFO_LOG" ]; then
  printf '%s\n' "$*" >>"$MODINFO_LOG"
fi
while [ $# -gt 0 ]; do
  case $1 in
    -F)
      [ "$2" = filename ] && want_filename=1
      shift 2
      ;;
    -k)
      kernel=$2
      shift 2
      ;;
    *) break ;;
  esac
done
# The drop-in must ask for the target kernel; a lookup without -k is refused too.
[ "$kernel" = "$EXPECTED_KERNEL" ] || exit 64
[ $# -gt 0 ] || exit 64
rc=0
for module in "$@"; do
  if [ -n "$MODINFO_DIR" ] && [ -f "$MODINFO_DIR/$module" ]; then
    read -r filename <"$MODINFO_DIR/$module" || { rc=1; continue; }
    if [ "$want_filename" -eq 1 ]; then
      printf '%s\n' "$filename"
    else
      printf 'filename:%s\n' "$filename"
    fi
  else
    rc=1
  fi
done
exit "$rc"
SH
chmod +x "$stub/modinfo"

write_modinfo() {
  rm -rf "$tmp/modinfo"
  mkdir -p "$tmp/modinfo"
  local spec name path
  for spec in "$@"; do
    name=${spec%%=*}
    path=${spec#*=}
    printf '%s\n' "$path" >"$tmp/modinfo/$name"
  done
}

source_hid() {
  write_modinfo "$@"
  : >"$tmp/modinfo.log"
  export MODINFO_DIR=$tmp/modinfo MODINFO_LOG=$tmp/modinfo.log EXPECTED_KERNEL=fixture-target-kernel
  PATH="$stub:$PATH" bash -c '
    MODULES=(btrfs)
    FILES=()
    KERNELVERSION=$EXPECTED_KERNEL
    source "$1"
    status=$?
    printf "%s\n" "$status" "${MODULES[*]}" "$(declare -p _omarchy_mac_hid_module _omarchy_mac_hid_found _omarchy_mac_hid_kver 2>/dev/null || echo unset)"
  ' bash "$hid_conf"
}

mapfile -t sourced < <(source_hid \
  hid_apple=/lib/modules/x/hid-apple.ko \
  hid_magicmouse=/lib/modules/x/hid-magicmouse.ko \
  dockchannel-hid=/lib/modules/x/dockchannel-hid.ko \
  usbhid=/lib/modules/x/usbhid.ko \
  thunderbolt=/lib/modules/x/thunderbolt.ko \
  thunderbolt_apple=/lib/modules/x/thunderbolt_apple.ko \
  dwc3-apple=/lib/modules/x/dwc3-apple.ko \
  sn201202x=/lib/modules/x/sn201202x.ko.zst \
  hid-apple-mtp-kiwi=/lib/modules/x/hid-apple-mtp-kiwi.ko \
  hid-apple-mtp-haptic=/lib/modules/x/hid-apple-mtp-haptic.ko \
  macsmc-power=/lib/modules/x/macsmc-power.ko \
  spi-hid-apple-of='(builtin)')
[[ ${sourced[0]} == 0 ]] || fail "the drop-in sources cleanly" "status ${sourced[0]}"
[[ ${sourced[1]} == "btrfs hid_apple hid_magicmouse dockchannel-hid usbhid thunderbolt thunderbolt_apple dwc3-apple sn201202x hid-apple-mtp-kiwi hid-apple-mtp-haptic macsmc-power" ]] ||
  fail "modular HID, MTP, USB4/Type-C and macsmc-power drivers are early-loaded; built-in SPI HID is left out" "MODULES=(${sourced[1]})"
[[ ${sourced[2]} == unset ]] || fail "the drop-in leaves no variable behind" "${sourced[2]}"
(( $(wc -l <"$tmp/modinfo.log") == 1 )) ||
  fail "the HID drop-in batches all module checks into one modinfo call" "$(cat "$tmp/modinfo.log")"
echo 'ok - modular HID, MTP, USB4/Type-C and macsmc-power drivers are early-loaded in one batched modinfo call'

mapfile -t sourced < <(source_hid hid_apple=/lib/modules/x/hid-apple.ko)
[[ ${sourced[0]} == 0 ]] || fail "a kernel missing some drivers still sources cleanly" "status ${sourced[0]}"
[[ ${sourced[1]} == "btrfs hid_apple" ]] ||
  fail "a driver the kernel does not build is left out" "MODULES=(${sourced[1]})"
echo 'ok - a driver the kernel does not build is left out'

mapfile -t sourced < <(source_hid hid_apple=/lib/modules/x/hid-apple.ko dwc3-apple='(builtin)')
[[ ${sourced[0]} == 0 ]] || fail "a built-in dwc3-apple still sources cleanly" "status ${sourced[0]}"
[[ ${sourced[1]} == "btrfs hid_apple" ]] ||
  fail "a built-in dwc3-apple is left out of MODULES" "MODULES=(${sourced[1]})"
echo 'ok - built-in dwc3-apple is left out of MODULES'

write_modinfo hid_apple=/lib/modules/x/hid-apple.ko
if EXPECTED_KERNEL=fixture-target-kernel MODINFO_DIR=$tmp/modinfo "$stub/modinfo" hid_apple >/dev/null 2>&1; then
  fail "the modinfo stub refuses a lookup without -k"
fi
if EXPECTED_KERNEL=fixture-target-kernel MODINFO_DIR=$tmp/modinfo "$stub/modinfo" -k other-kernel hid_apple >/dev/null 2>&1; then
  fail "the modinfo stub refuses a -k other than the target kernel"
fi
echo 'ok - the modinfo stub requires the target kernel on every lookup'

hook_calls=$tmp/vendorfw-hook.calls
hook_err=$(HOOK_CALLS=$hook_calls bash -c '
  add_binary() { :; }
  add_file() { :; }
  add_symlink() { :; }
  add_dir() { :; }
  add_systemd_unit() { printf "add_systemd_unit %s\n" "$*" >>"$HOOK_CALLS"; }
  source "$1"
  build
' bash "$install_hook" 2>&1) || fail "the vendorfw install hook builds with add_systemd_unit" "$hook_err"
[[ -z $hook_err ]] || fail "the vendorfw install hook emitted unexpected stderr with add_systemd_unit" "$hook_err"
grep -Fxq 'add_systemd_unit cryptsetup-pre.target' "$hook_calls" ||
  fail "the vendorfw install hook adds cryptsetup-pre.target in a systemd initramfs"
hook_fallback_calls=$tmp/vendorfw-hook-fallback.calls
hook_err=$(HOOK_CALLS=$hook_fallback_calls bash -c '
  add_binary() { :; }
  add_file() { printf "add_file %s\n" "$*" >>"$HOOK_CALLS"; }
  add_symlink() { :; }
  add_dir() { :; }
  source "$1"
  build
' bash "$install_hook" 2>&1) || fail "the vendorfw install hook still builds in a busybox initramfs without add_systemd_unit" "$hook_err"
[[ -z $hook_err ]] || fail "the vendorfw install hook emitted unexpected stderr without add_systemd_unit" "$hook_err"
if [[ -f /usr/lib/systemd/system/cryptsetup-pre.target ]]; then
  grep -Fxq 'add_file /usr/lib/systemd/system/cryptsetup-pre.target' "$hook_fallback_calls" ||
    fail "without add_systemd_unit the vendorfw hook still copies cryptsetup-pre.target"
fi
echo 'ok - vendorfw install hook adds cryptsetup-pre.target with or without add_systemd_unit'

if [[ ${OMARCHY_DISPOSABLE_BOOT_TESTS:-0} != "1" && ${IN_OMARCHY_MAC_HID_TEST:-0} != "1" ]]; then
  echo 'ok - source checks passed; disposable initramfs/block tests not run (OMARCHY_DISPOSABLE_BOOT_TESTS=1 opts in)'
  exit 0
fi

if [[ ${IN_OMARCHY_MAC_HID_TEST:-} != 1 ]]; then
  command -v docker >/dev/null 2>&1 ||
    fail "docker is required to generate the initramfs in an Arch container"
  image=menci/archlinuxarm:latest
  exec docker run --rm --privileged --platform linux/arm64 \
    -e IN_OMARCHY_MAC_HID_TEST=1 \
    -v "$ROOT:/repo" \
    -w /repo \
    "$image" \
    bash /repo/test/mac-hid-initramfs-test.sh
fi

[[ $(uname -m) == aarch64 ]] ||
  fail "the container architecture must be aarch64 (got $(uname -m)); never fall back to archlinux:base"

command -v pacman >/dev/null 2>&1 || fail "the Arch container has pacman"
pacman --disable-sandbox -Sy --noconfirm --needed \
  mkinitcpio cpio binutils systemd cryptsetup btrfs-progs kmod util-linux >/dev/null
command -v mkinitcpio >/dev/null 2>&1 || fail "mkinitcpio is installed in the container"
command -v lsinitcpio >/dev/null 2>&1 || fail "lsinitcpio is installed in the container"
command -v systemd-analyze >/dev/null 2>&1 || fail "systemd-analyze is installed in the container"

asahi_note=stub
if pacman --disable-sandbox -S --noconfirm --needed asahi-scripts >/dev/null 2>&1 &&
  [[ -f /usr/lib/initcpio/install/asahi || -f /etc/initcpio/install/asahi ]]; then
  asahi_note=asahi-scripts
else
  # Same install semantics as AsahiLinux/asahi-scripts initcpio/install/asahi:
  # optional Apple platform modules, /lib/firmware, and the vendor symlink.
  # The asahi runtime hook is not used under systemd initrd.
  install -Dm755 /dev/stdin /usr/lib/initcpio/install/asahi <<'HOOK'
#!/bin/bash
# SPDX-License-Identifier: MIT
# Stub: asahi-scripts is not in this container. Mirrors
# https://github.com/AsahiLinux/asahi-scripts/blob/main/initcpio/install/asahi

build() {
    add_module apple-mailbox?
    add_module nvme-apple?
    add_module pinctrl-apple-gpio?
    map add_module macsmc? macsmc-rtkit?
    map add_module i2c-pasemi-platform? tps6598x? sn201202x? apple-dart? dwc3? dwc3-of-simple? \
      nvmem-apple-efuses? phy-apple-atc? xhci-plat-hcd? xhci-pci? pcie-apple? gpio_macsmc?
    map add_module spi-apple? spi-hid-apple? spi-hid-apple-of?
    map add_module rtc-macsmc? simple-mfd-spmi? spmi-apple-controller? \
      nvmem_spmi_mfd?
    map add_module apple-dockchannel? dockchannel-hid? apple-rtkit-helper?
    add_dir /lib/firmware
    add_symlink /lib/firmware/vendor /vendorfw
}

help() {
    cat <<HELPEOF
Asahi install-hook stub (container has no asahi-scripts). Same install
semantics as the upstream asahi hook; runtime early/late hooks omitted
because they do not run under the systemd initrd.
HELPEOF
}
HOOK
fi
echo "ok - asahi hook is $asahi_note"

kver=$(uname -r)
moddir=/lib/modules/$kver/kernel/extra
mkdir -p "$moddir" /lib/modules/"$kver"/kernel/drivers/hid
touch "/lib/modules/$kver/modules.order" "/lib/modules/$kver/modules.builtin" \
  "/lib/modules/$kver/modules.builtin.modinfo"
elf=$(find /usr/lib -type f \( -name 'libgmp.so*' -o -name 'libc.so*' \) 2>/dev/null | head -1)
[[ -n $elf ]] || fail "the container has an ELF to mint fake .ko files from"

mint_ko() {
  local module=$1
  local hyphen=${module//_/-}
  local dest=/lib/modules/$kver/kernel/extra/${hyphen}.ko
  [[ -e $dest ]] && return 0
  printf 'name=%s\0vermagic=%s SMP preempt mod_unload\0' "${module//-/_}" "$kver" >"$tmp/modinfo.$hyphen"
  objcopy --add-section ".modinfo=$tmp/modinfo.$hyphen" \
    --set-section-flags .modinfo=contents,alloc,readonly,data \
    "$elf" "$dest" 2>/dev/null || cp "$elf" "$dest"
}

for module in hid-apple hid-magicmouse dockchannel-hid usbhid thunderbolt thunderbolt_apple \
  dwc3-apple sn201202x hid-apple-mtp-kiwi hid-apple-mtp-haptic macsmc-power \
  crypto_lzo crypto_lz4 dm_crypt dm_integrity ext4 vfat overlay btrfs; do
  mint_ko "$module"
done
# HID drop-in looks under drivers/hid as well as extra/.
for module in hid-apple hid-magicmouse dockchannel-hid usbhid; do
  ln -sfn "../../extra/${module}.ko" "/lib/modules/$kver/kernel/drivers/hid/${module}.ko"
done
depmod "$kver" >/dev/null 2>&1 || true
modinfo -k "$kver" -F filename hid_apple | grep -q '^/' ||
  fail "fake hid_apple is visible to modinfo"
modinfo -k "$kver" -F filename dockchannel-hid | grep -q '^/' ||
  fail "fake dockchannel-hid is visible to modinfo"

install -Dm755 "$late_sh" /usr/lib/omarchy/initcpio/omarchy-vendorfw.sh
install -Dm755 "$early_sh" /usr/lib/omarchy/initcpio/omarchy-vendorfw-initrd.sh
install -Dm644 "$late_unit" /usr/lib/omarchy/initcpio/omarchy-vendorfw.service
install -Dm644 "$early_unit" /usr/lib/omarchy/initcpio/omarchy-vendorfw-initrd.service
install -Dm644 "$cryptsetup_dropin" /usr/lib/omarchy/initcpio/omarchy-vendorfw-cryptsetup.conf
install -Dm755 "$install_hook" /usr/lib/initcpio/install/omarchy-vendorfw
install -Dm755 "$files/usr/lib/omarchy/initcpio/omarchy-mac-encrypt" /usr/lib/omarchy/initcpio/omarchy-mac-encrypt
install -Dm644 "$files/usr/lib/omarchy/initcpio/omarchy-mac-encrypt.service" /usr/lib/omarchy/initcpio/omarchy-mac-encrypt.service
install -Dm644 "$files/usr/lib/omarchy/initcpio/omarchy-mac-encrypt-cryptsetup.conf" /usr/lib/omarchy/initcpio/omarchy-mac-encrypt-cryptsetup.conf
install -Dm644 "$files/usr/lib/omarchy/initcpio/omarchy-mac-encrypt-keydev.conf" /usr/lib/omarchy/initcpio/omarchy-mac-encrypt-keydev.conf
install -Dm644 "$files/usr/lib/omarchy/initcpio/omarchy-mac-encrypt-keydev-umount.conf" /usr/lib/omarchy/initcpio/omarchy-mac-encrypt-keydev-umount.conf
cp -a "$files"/usr/lib/omarchy/initcpio/omarchy-mac-unlock-fail* /usr/lib/omarchy/initcpio/
install -Dm755 "$files/usr/lib/omarchy/initcpio/omarchy-mac-snapshot-overlay" /usr/lib/omarchy/initcpio/omarchy-mac-snapshot-overlay
install -Dm644 "$files/usr/lib/omarchy/initcpio/omarchy-mac-snapshot-overlay.service" /usr/lib/omarchy/initcpio/omarchy-mac-snapshot-overlay.service
install -Dm644 "$files/usr/lib/omarchy/initcpio/omarchy-mac-plymouth.script" /usr/lib/omarchy/initcpio/omarchy-mac-plymouth.script
install -Dm755 "$files/usr/lib/initcpio/install/omarchy-mac-encrypt" /usr/lib/initcpio/install/omarchy-mac-encrypt
install -Dm644 "$hid_conf" /etc/mkinitcpio.conf.d/92-omarchy-mac-hid.conf
install -Dm644 "$files/etc/mkinitcpio.conf.d/90-omarchy-mac.conf" /etc/mkinitcpio.conf.d/90-omarchy-mac.conf
install -Dm644 "$files/etc/mkinitcpio.conf.d/91-omarchy-mac-encrypt.conf" /etc/mkinitcpio.conf.d/91-omarchy-mac-encrypt.conf

cat >/etc/mkinitcpio.conf <<'CONF'
MODULES=()
BINARIES=()
FILES=()
HOOKS=(base systemd modconf block sd-encrypt filesystems)
COMPRESSION=gzip
CONF

img=$tmp/initramfs.img
mkinitcpio_log=$tmp/mkinitcpio.log
mkinitcpio_ok=0
for _mkinitcpio_try in 1 2 3 4 5 6 7 8; do
  if mkinitcpio -k "$kver" -g "$img" >"$mkinitcpio_log" 2>&1; then
    mkinitcpio_ok=1
    break
  fi
  mapfile -t missing < <(sed -n "s/.*module not found: '\\([^']*\\)'.*/\\1/p" "$mkinitcpio_log" | sort -u)
  (( ${#missing[@]} > 0 )) || break
  for module in "${missing[@]}"; do
    mint_ko "$module"
  done
  depmod "$kver" >/dev/null 2>&1 || true
done
if (( mkinitcpio_ok != 1 )); then
  fail "mkinitcpio failed" "$(cat "$mkinitcpio_log")"
fi
[[ -s $img ]] || fail "mkinitcpio produced an initramfs" "$(cat "$mkinitcpio_log")"
echo 'ok - mkinitcpio built a systemd+asahi+sd-encrypt+omarchy-vendorfw initramfs'

list=$tmp/lsinitcpio
lsinitcpio "$img" >"$list"
grep -Eq 'hid-apple|hid_apple' "$list" || fail "lsinitcpio lists hid_apple" "$(cat "$list")"
grep -Eq 'hid-magicmouse|hid_magicmouse' "$list" || fail "lsinitcpio lists hid_magicmouse" "$(cat "$list")"
grep -Eq 'dockchannel-hid|dockchannel_hid' "$list" || fail "lsinitcpio lists dockchannel-hid" "$(cat "$list")"
grep -Eq 'usbhid' "$list" || fail "lsinitcpio lists usbhid" "$(cat "$list")"
grep -Eq '(^|/)thunderbolt\.ko' "$list" || fail "lsinitcpio lists thunderbolt (dock keyboards, omarchy-mx-mac#86)" "$(cat "$list")"
grep -Eq '(^|/)thunderbolt[-_]apple\.ko' "$list" || fail "lsinitcpio lists thunderbolt_apple, the Apple Silicon USB4 host router" "$(cat "$list")"
grep -Eq '(^|/)dwc3[-_]apple\.ko' "$list" || fail "lsinitcpio lists dwc3-apple, the Type-C USB controller glue (omacom/linux-aurora#380)" "$(cat "$list")"
grep -Eq '(^|/)sn201202x\.ko' "$list" || fail "lsinitcpio lists sn201202x" "$(cat "$list")"
grep -Eq '(^|/)hid[-_]apple[-_]mtp[-_]kiwi\.ko' "$list" || fail "lsinitcpio lists hid-apple-mtp-kiwi" "$(cat "$list")"
grep -Eq '(^|/)hid[-_]apple[-_]mtp[-_]haptic\.ko' "$list" || fail "lsinitcpio lists hid-apple-mtp-haptic" "$(cat "$list")"
grep -Eq '(^|/)macsmc[-_]power\.ko' "$list" || fail "lsinitcpio lists macsmc-power" "$(cat "$list")"
grep -Fq 'omarchy-vendorfw.sh' "$list" || fail "lsinitcpio lists the late vendorfw script"
grep -Fq 'omarchy-vendorfw-initrd.sh' "$list" || fail "lsinitcpio lists the early vendorfw helper"
grep -Fq 'omarchy-vendorfw.service' "$list" || fail "lsinitcpio lists the late vendorfw unit"
grep -Fq 'omarchy-vendorfw-initrd.service' "$list" || fail "lsinitcpio lists the early vendorfw unit"
grep -Eq '(^|/)usr/lib/systemd/system/cryptsetup-pre\.target$' "$list" ||
  fail "lsinitcpio lists cryptsetup-pre.target" "$(cat "$list")"
grep -Fq 'cryptsetup-pre.target.wants/omarchy-vendorfw-initrd.service' "$list" ||
  fail "lsinitcpio lists the cryptsetup-pre.target wants symlink" "$(cat "$list")"
grep -Fq 'initrd-root-device.target.wants/omarchy-vendorfw-initrd.service' "$list" ||
  fail "lsinitcpio lists the initrd-root-device.target wants symlink" "$(cat "$list")"
grep -Fq 'sysinit.target.wants/omarchy-vendorfw-initrd.service' "$list" ||
  fail "lsinitcpio lists the sysinit.target wants symlink" "$(cat "$list")"
grep -Fq 'systemd-cryptsetup@.service.d/omarchy-vendorfw-initrd.conf' "$list" ||
  fail "lsinitcpio lists the systemd-cryptsetup@.service drop-in" "$(cat "$list")"
grep -Fq 'omarchy-mac-encrypt.service' "$list" ||
  fail "lsinitcpio lists omarchy-mac-encrypt.service" "$(cat "$list")"
grep -Fq 'initrd-root-device.target.requires/omarchy-mac-encrypt.service' "$list" ||
  fail "lsinitcpio lists the initrd-root-device.target requires symlink for omarchy-mac-encrypt" "$(cat "$list")"
grep -Fq 'systemd-cryptsetup@.service.d/omarchy-mac-encrypt.conf' "$list" ||
  fail "lsinitcpio lists the encrypt systemd-cryptsetup@.service drop-in" "$(cat "$list")"
grep -Fq 'run-systemd-cryptsetup-keydev\x2droot.mount.d/omarchy-mac-encrypt.conf' "$list" ||
  fail "lsinitcpio lists the keydev mount ordering drop-in" "$(cat "$list")"
grep -Fq 'keydev-root-umount.service.d/omarchy-mac-encrypt.conf' "$list" ||
  fail "lsinitcpio lists the keydev unmount drop-in" "$(cat "$list")"
grep -Fq 'initrd.target.wants/omarchy-vendorfw.service' "$list" ||
  fail "lsinitcpio lists the initrd.target wants symlink for the late unit" "$(cat "$list")"
if grep -Fq 'tpmtfw-' "$list"; then
  fail "the image must not bake MTP firmware; the early helper unpacks it from the ESP"
fi
echo 'ok - lsinitcpio lists HID modules, thunderbolt, dwc3-apple, vendorfw, encrypt units and cryptsetup ordering drop-ins'

extract=$tmp/initrd
mkdir -p "$extract"
(cd "$extract" && lsinitcpio -x "$img")
[[ -f $extract/usr/lib/systemd/system/omarchy-vendorfw-initrd.service ]] ||
  fail "extracted initramfs contains omarchy-vendorfw-initrd.service"
[[ -f $extract/usr/lib/systemd/system/cryptsetup-pre.target ]] ||
  fail "extracted initramfs contains cryptsetup-pre.target"
[[ -L $extract/usr/lib/systemd/system/cryptsetup-pre.target.wants/omarchy-vendorfw-initrd.service ]] ||
  fail "extracted initramfs contains cryptsetup-pre.target.wants/omarchy-vendorfw-initrd.service"
[[ -L $extract/usr/lib/systemd/system/initrd-root-device.target.wants/omarchy-vendorfw-initrd.service ]] ||
  fail "extracted initramfs contains initrd-root-device.target.wants/omarchy-vendorfw-initrd.service"
[[ -L $extract/usr/lib/systemd/system/sysinit.target.wants/omarchy-vendorfw-initrd.service ]] ||
  fail "extracted initramfs contains sysinit.target.wants/omarchy-vendorfw-initrd.service"
[[ -f "$extract/usr/lib/systemd/system/systemd-cryptsetup@.service.d/omarchy-vendorfw-initrd.conf" ]] ||
  fail "extracted initramfs contains the systemd-cryptsetup@.service drop-in"
[[ -f $extract/usr/lib/systemd/system/omarchy-mac-encrypt.service ]] ||
  fail "extracted initramfs contains omarchy-mac-encrypt.service"
[[ -L $extract/usr/lib/systemd/system/initrd-root-device.target.requires/omarchy-mac-encrypt.service ]] ||
  fail "extracted initramfs contains initrd-root-device.target.requires/omarchy-mac-encrypt.service"
[[ -f "$extract/usr/lib/systemd/system/systemd-cryptsetup@.service.d/omarchy-mac-encrypt.conf" ]] ||
  fail "extracted initramfs contains the encrypt systemd-cryptsetup@.service drop-in"
[[ -f "$extract/usr/lib/systemd/system/run-systemd-cryptsetup-keydev\\x2droot.mount.d/omarchy-mac-encrypt.conf" ]] ||
  fail "extracted initramfs contains the keydev mount ordering drop-in"
[[ -f "$extract/usr/lib/systemd/system/keydev-root-umount.service.d/omarchy-mac-encrypt.conf" ]] ||
  fail "extracted initramfs contains the keydev unmount drop-in"
[[ -L $extract/usr/lib/systemd/system/initrd.target.wants/omarchy-vendorfw.service ]] ||
  fail "extracted initramfs contains initrd.target.wants/omarchy-vendorfw.service"

verify_out=$tmp/verify.out
if ! systemd-analyze --root="$extract" --man=no verify \
  omarchy-vendorfw-initrd.service \
  omarchy-vendorfw.service \
  omarchy-mac-encrypt.service \
  cryptsetup-pre.target \
  >"$verify_out" 2>&1; then
  fail "systemd-analyze verify rejected the initrd units" "$(cat "$verify_out")"
fi
echo 'ok - systemd-analyze verify accepts the vendorfw, encrypt and cryptsetup-pre units from the built initramfs'

# In the initrd, Macs unlock via rd.luks.name= (and rd.luks.key= before owner
# re-key) on /proc/cmdline; run both cryptsetup and fstab generators per case.
for mode in nokey keyed; do
  gen=$tmp/cryptsetup-gen-$mode
  case_root=$tmp/initrd-$mode
  mkdir -p "$gen"
  cp -a "$extract" "$case_root"
  if [[ $mode == nokey ]]; then
    cmdline="rd.luks.crypttab=no rd.luks.name=00000000-0000-0000-0000-000000000001=root root=UUID=4f4d5801-524f-4f54-8000-000000000001 rw rootflags=subvol=@,x-systemd.device-timeout=0"
  else
    cmdline="rd.luks.crypttab=no rd.luks.name=00000000-0000-0000-0000-000000000001=root rd.luks.key=00000000-0000-0000-0000-000000000001=/omarchy/luks-key:UUID=4f4d5801-424f-4f54-8000-000000000001 root=UUID=4f4d5801-524f-4f54-8000-000000000001 rw rootflags=subvol=@,x-systemd.device-timeout=0"
  fi
  SYSTEMD_IN_INITRD=1 SYSTEMD_PROC_CMDLINE="$cmdline" \
    /usr/lib/systemd/system-generators/systemd-cryptsetup-generator "$gen" "$gen" "$gen"
  SYSTEMD_IN_INITRD=1 SYSTEMD_PROC_CMDLINE="$cmdline" \
    /usr/lib/systemd/system-generators/systemd-fstab-generator "$gen" "$gen" "$gen"
  [[ -f $gen/systemd-cryptsetup@root.service ]] ||
    fail "systemd-cryptsetup-generator ($mode) did not instantiate systemd-cryptsetup@root.service" "$(ls -la "$gen")"
  [[ -f $gen/sysroot.mount && -f $gen/initrd-root-device.target.d/50-root-device.conf ]] ||
    fail "systemd-fstab-generator ($mode) did not emit sysroot.mount and root device wiring" "$(ls -la "$gen")"
  cp -a "$gen"/. "$case_root/usr/lib/systemd/system/"
  if [[ $mode == keyed ]]; then
    [[ -f "$gen/run-systemd-cryptsetup-keydev\\x2droot.mount" && -f $gen/keydev-root-umount.service ]] ||
      fail "systemd-cryptsetup-generator (keyed) did not emit keydev mount and unmount units" "$(ls -la "$gen")"
  else
    [[ ! -e "$gen/run-systemd-cryptsetup-keydev\\x2droot.mount" && ! -e $gen/keydev-root-umount.service ]] ||
      fail "systemd-cryptsetup-generator (nokey) must not emit keydev units" "$(ls -la "$gen")"
  fi
  if ! systemd-analyze --root="$case_root" --man=no verify initrd.target >"$verify_out" 2>&1; then
    fail "systemd-analyze verify failed for the $mode initrd.target boot transaction" "$(cat "$verify_out")"
  fi
  if grep -Ei 'cyclic|cycle' "$verify_out"; then
    fail "the $mode initrd.target graph must not contain a cycle" "$(cat "$verify_out")"
  fi
  printf '[Unit]\nDefaultDependencies=no\nRequires=emergency.target systemd-cryptsetup@root.service\n' \
    >"$case_root/usr/lib/systemd/system/emergency-with-unlock.target"
  if ! systemd-analyze --root="$case_root" --man=no verify emergency-with-unlock.target >"$verify_out" 2>&1; then
    fail "systemd-analyze verify failed for combined $mode emergency + unlock transaction" "$(cat "$verify_out")"
  fi
  if grep -Ei 'cyclic|cycle' "$verify_out"; then
    fail "the combined $mode emergency + unlock graph must not contain a cycle" "$(cat "$verify_out")"
  fi
  cat_out=$(systemd-analyze --root="$case_root" cat-config systemd/system/systemd-cryptsetup@.service)
  grep -Fxq 'Wants=omarchy-vendorfw-initrd.service' <<<"$cat_out" &&
    grep -Fxq 'After=omarchy-vendorfw-initrd.service' <<<"$cat_out" &&
    grep -Fxq 'After=omarchy-mac-encrypt.service' <<<"$cat_out" &&
    ! grep -Eq '^[[:space:]]*(Wants|Requires|BindsTo|Requisite|PartOf|Upholds)=.*\bomarchy-mac-encrypt\.service\b' <<<"$cat_out" ||
    fail "merged systemd-cryptsetup@.service drop-ins ($mode) mismatch" "$cat_out"
done
echo 'ok - systemd-analyze verify accepts nokey, keyed and combined emergency+unlock initrd transactions without a cycle'

# Fixture ESP: fake UUID node + blkid, recorded mount/cpio, firmware at the
# kernel loader path, existing vendor file not hidden.
esp=$tmp/esp
cpiosrc=$tmp/cpio-src
calls=$tmp/helper.calls
: >"$calls"
mkdir -p "$esp/vendorfw" "$cpiosrc/vendorfw/apple" "$cpiosrc/vendorfw/brcm" "$tmp/helper-bin"
printf 'mtp-j416c\n' >"$cpiosrc/vendorfw/apple/tpmtfw-j416c.bin"
printf 'mtp-j413\n' >"$cpiosrc/vendorfw/apple/tpmtfw-j413.bin"
printf 'wifi\n' >"$cpiosrc/vendorfw/brcm/brcmfmac.bin"
printf 'manifest\n' >"$cpiosrc/vendorfw/.vendorfw.manifest"
(cd "$cpiosrc" && find . -print | cpio -o -H newc --quiet) >"$esp/vendorfw/firmware.cpio"

real_umount=$(command -v umount)
real_cpio=$(command -v cpio)
cat >"$tmp/helper-bin/mount" <<SH
#!/bin/sh
printf 'mount %s\n' "\$*" >>"$calls"
last=
for last; do :; done
mkdir -p "\$last"
case " \$* " in
  *" -t tmpfs "*|*" tmpfs "*) exit 0 ;;
esac
cp -a "$esp"/. "\$last"/
exit 0
SH
cat >"$tmp/helper-bin/umount" <<SH
#!/bin/sh
printf 'umount %s\n' "\$*" >>"$calls"
"$real_umount" "\$@" 2>/dev/null || true
exit 0
SH
cat >"$tmp/helper-bin/cpio" <<SH
#!/bin/sh
printf 'cpio %s\n' "\$*" >>"$calls"
exec "$real_cpio" "\$@"
SH
cat >"$tmp/helper-bin/blkid" <<SH
#!/bin/sh
printf 'blkid %s\n' "\$*" >>"$calls"
if [ "\$1" = -U ] && [ "\$2" = 4F4D-5801 ] && [ -e /dev/disk/by-uuid/4F4D-5801 ]; then
  printf '%s\n' /dev/disk/by-uuid/4F4D-5801
  exit 0
fi
if [ "\$1" = -l ] && [ "\$2" = -t ] && [ -f "$tmp/blkid-partuuid" ] &&
  [ "\$3" = "PARTUUID=\$(cat "$tmp/blkid-partuuid")" ]; then
  printf '%s\n' /dev/fixture-esp
  exit 0
fi
exit 1
SH
cat >"$tmp/helper-bin/udevadm" <<'SH'
#!/bin/sh
exit 0
SH
chmod +x "$tmp/helper-bin"/{mount,umount,cpio,blkid,udevadm}

# The host's device tree must not leak in; the partuuid case sets its own.
export OMARCHY_VENDORFW_DEVICE_TREE_ESP=$tmp/no-device-tree
mkdir -p /dev/disk/by-uuid /lib/firmware /vendorfw/keep
printf 'sentinel\n' >/vendorfw/keep/already-there.bin
ln -sfn /vendorfw /lib/firmware/vendor
touch /dev/disk/by-uuid/4F4D-5801
rm -f /run/omarchy-vendorfw-initrd.staged
rm -rf /run/omarchy-vendorfw-esp /run/omarchy-vendorfw-extract

PATH="$tmp/helper-bin:$PATH" /usr/lib/omarchy/initcpio/omarchy-vendorfw-initrd.sh ||
  fail "the early helper ran against the fixture ESP" "$(cat "$calls" 2>/dev/null || true)"

grep -q '^mount ' "$calls" || fail "the early helper mounted the ESP" "$(cat "$calls")"
grep -q '^cpio ' "$calls" || fail "the early helper extracted firmware.cpio" "$(cat "$calls")"
[[ -f /lib/firmware/vendor/apple/tpmtfw-j416c.bin ]] ||
  fail "firmware landed at /lib/firmware/vendor (kernel loader path)"
[[ $(cat /lib/firmware/vendor/apple/tpmtfw-j416c.bin) == mtp-j416c ]] ||
  fail "extracted MTP firmware contents are intact"
[[ -f /lib/firmware/vendor/apple/tpmtfw-j413.bin ]] ||
  fail "M2 Air MTP firmware was extracted"
[[ -f /lib/firmware/vendor/brcm/brcmfmac.bin ]] ||
  fail "Wi-Fi firmware from the cpio was extracted, not only trackpad blobs"
[[ $(cat /vendorfw/keep/already-there.bin) == sentinel ]] ||
  fail "existing firmware on the vendor tree must not be hidden"
[[ -f /run/omarchy-vendorfw-initrd.staged ]] ||
  fail "the early helper recorded what it staged"
grep -Fq '4F4D-5801' /run/omarchy-vendorfw-initrd.staged ||
  fail "the staging record names the ESP UUID device"
echo 'ok - early helper mounts the ESP, extracts firmware.cpio, and does not hide existing vendor files'

reset_helper() {
  : >"$calls"
  rm -f /run/omarchy-vendorfw-initrd.staged /run/omarchy-vendorfw-initrd.status
  rm -rf /run/omarchy-vendorfw-esp /run/omarchy-vendorfw-extract
}

reset_helper
rm -f /dev/disk/by-uuid/4F4D-5801
( sleep 0.3 && mkdir -p /dev/disk/by-uuid && touch /dev/disk/by-uuid/4F4D-5801 ) &
PATH="$tmp/helper-bin:$PATH" /usr/lib/omarchy/initcpio/omarchy-vendorfw-initrd.sh \
  >"$tmp/delayed.out" 2>"$tmp/delayed.err" ||
  fail "a delayed ESP must not fail the helper" "$(cat "$tmp/delayed.err")"
wait
[[ -f /run/omarchy-vendorfw-initrd.staged ]] ||
  fail "a delayed ESP still stages vendor firmware" "$(cat "$tmp/delayed.err")"
[[ ! -e /run/omarchy-vendorfw-initrd.status ]] ||
  fail "a delayed ESP that appears must not record status=missing"
echo 'ok - delayed ESP appearance still stages vendor firmware'

reset_helper
rm -f /dev/disk/by-uuid/4F4D-5801
esp_partuuid=5e1f0c2a-0d6b-4c3e-9a7f-1b2c3d4e5f60
printf '%s\0' "$esp_partuuid" >"$tmp/device-tree-esp"
mkdir -p /dev/disk/by-partuuid
touch "/dev/disk/by-partuuid/$esp_partuuid"
OMARCHY_VENDORFW_DEVICE_TREE_ESP=$tmp/device-tree-esp PATH="$tmp/helper-bin:$PATH" \
  /usr/lib/omarchy/initcpio/omarchy-vendorfw-initrd.sh >"$tmp/partuuid.out" 2>"$tmp/partuuid.err" ||
  fail "an ESP named only by the device tree must not fail the helper" "$(cat "$tmp/partuuid.err")"
grep -Fq "dev=/dev/disk/by-partuuid/$esp_partuuid" /run/omarchy-vendorfw-initrd.staged ||
  fail "a migrated Mac's own ESP, named by the device tree, stages vendor firmware" "$(cat "$tmp/partuuid.err")"
[[ ! -e /run/omarchy-vendorfw-initrd.status ]] ||
  fail "an ESP found by the device tree must not record status=missing"
rm -f "/dev/disk/by-partuuid/$esp_partuuid"
echo 'ok - a migrated ESP that is not the image ESP is found through the device tree'

reset_helper
touch /dev/disk/by-uuid/4F4D-5801 "/dev/disk/by-partuuid/$esp_partuuid"
OMARCHY_VENDORFW_DEVICE_TREE_ESP=$tmp/device-tree-esp PATH="$tmp/helper-bin:$PATH" \
  /usr/lib/omarchy/initcpio/omarchy-vendorfw-initrd.sh >"$tmp/twoesp.out" 2>"$tmp/twoesp.err" ||
  fail "two ESPs must not fail the helper" "$(cat "$tmp/twoesp.err")"
grep -Fq "dev=/dev/disk/by-partuuid/$esp_partuuid" /run/omarchy-vendorfw-initrd.staged ||
  fail "with an image ESP also present, the device tree's ESP wins, as the late unit mounts it" \
    "$(cat /run/omarchy-vendorfw-initrd.staged)"
rm -f /dev/disk/by-uuid/4F4D-5801 "/dev/disk/by-partuuid/$esp_partuuid"
echo 'ok - the device tree ESP wins over a second image ESP'

reset_helper
printf '%s\n' "$esp_partuuid" >"$tmp/blkid-partuuid"
OMARCHY_VENDORFW_DEVICE_TREE_ESP=$tmp/device-tree-esp PATH="$tmp/helper-bin:$PATH" \
  /usr/lib/omarchy/initcpio/omarchy-vendorfw-initrd.sh >"$tmp/blkid.out" 2>"$tmp/blkid.err" ||
  fail "an ESP blkid finds by PARTUUID must not fail the helper" "$(cat "$tmp/blkid.err")"
grep -Fq 'dev=/dev/fixture-esp' /run/omarchy-vendorfw-initrd.staged ||
  fail "blkid finds the device tree's ESP before udev makes the link" "$(cat "$tmp/blkid.err")"
rm -f "$tmp/blkid-partuuid"
echo 'ok - blkid finds the device tree ESP by PARTUUID without a by-partuuid link'

# The link comes up on the 60th poll: past the old 5 s, inside the new budget.
reset_helper
cat >"$tmp/helper-bin/sleep" <<SH
#!/bin/sh
count=\$((\$(cat "$tmp/sleep-count" 2>/dev/null || echo 0) + 1))
printf '%s\\n' "\$count" >"$tmp/sleep-count"
[ "\$count" -lt 60 ] || touch "/dev/disk/by-partuuid/$esp_partuuid"
exit 0
SH
chmod +x "$tmp/helper-bin/sleep"
OMARCHY_VENDORFW_DEVICE_TREE_ESP=$tmp/device-tree-esp PATH="$tmp/helper-bin:$PATH" \
  /usr/lib/omarchy/initcpio/omarchy-vendorfw-initrd.sh >"$tmp/slow.out" 2>"$tmp/slow.err" ||
  fail "a slow ESP must not fail the helper" "$(cat "$tmp/slow.err")"
grep -Fq "dev=/dev/disk/by-partuuid/$esp_partuuid" /run/omarchy-vendorfw-initrd.staged 2>/dev/null ||
  fail "an ESP that appears after 60 polls still stages vendor firmware" "$(cat "$tmp/slow.err")"
rm -f "$tmp/helper-bin/sleep" "$tmp/sleep-count" "/dev/disk/by-partuuid/$esp_partuuid"
echo 'ok - an ESP that appears six seconds in still stages vendor firmware'

reset_helper
touch /dev/disk/by-uuid/4F4D-5801
rm -f "$esp/vendorfw/firmware.cpio"
PATH="$tmp/helper-bin:$PATH" /usr/lib/omarchy/initcpio/omarchy-vendorfw-initrd.sh \
  >"$tmp/nocpio.out" 2>"$tmp/nocpio.err" ||
  fail "missing firmware.cpio must still exit 0" "$(cat "$tmp/nocpio.err")"
[[ $(cat /run/omarchy-vendorfw-initrd.status 2>/dev/null) == missing ]] ||
  fail "missing firmware.cpio records status=missing" "$(cat "$tmp/nocpio.err")"
grep -Fq 'firmware.cpio' "$tmp/nocpio.err" ||
  fail "missing firmware.cpio logs a specific error" "$(cat "$tmp/nocpio.err")"
echo 'ok - missing firmware.cpio records status=missing and exits 0'

reset_helper
rm -f /dev/disk/by-uuid/4F4D-5801
cat >"$tmp/helper-bin/sleep" <<'SH'
#!/bin/sh
exit 0
SH
chmod +x "$tmp/helper-bin/sleep"
PATH="$tmp/helper-bin:$PATH" /usr/lib/omarchy/initcpio/omarchy-vendorfw-initrd.sh \
  >"$tmp/noesp.out" 2>"$tmp/noesp.err" ||
  fail "a missing ESP must still exit 0" "$(cat "$tmp/noesp.err")"
[[ $(cat /run/omarchy-vendorfw-initrd.status 2>/dev/null) == missing ]] ||
  fail "a missing ESP records status=missing" "$(cat "$tmp/noesp.err")"
grep -Fq '4F4D-5801' "$tmp/noesp.err" ||
  fail "a missing ESP logs a specific error" "$(cat "$tmp/noesp.err")"
OMARCHY_VENDORFW_DEVICE_TREE_ESP=$tmp/device-tree-esp PATH="$tmp/helper-bin:$PATH" \
  /usr/lib/omarchy/initcpio/omarchy-vendorfw-initrd.sh >"$tmp/noesp-dt.out" 2>"$tmp/noesp-dt.err" ||
  fail "a missing device tree ESP must still exit 0" "$(cat "$tmp/noesp-dt.err")"
grep -Fq "$esp_partuuid" "$tmp/noesp-dt.err" ||
  fail "a missing ESP names the device tree's PARTUUID" "$(cat "$tmp/noesp-dt.err")"
echo 'ok - missing ESP records status=missing and exits 0'

# A udev queue that does not empty (a display driver still probing) must not
# hold the helper: it waits for the replayed input side only.
reset_helper
rm -f "$tmp/helper-bin/sleep"
touch /dev/disk/by-uuid/4F4D-5801
(cd "$cpiosrc" && find . -print | cpio -o -H newc --quiet) >"$esp/vendorfw/firmware.cpio"
cat >"$tmp/helper-bin/udevadm" <<SH
#!/bin/sh
printf 'udevadm %s\n' "\$*" >>"$calls"
case " \$* " in
  *" settle "*|*" --settle "*"--subsystem-match=platform"*) exec sleep 30 ;;
esac
exit 0
SH
chmod +x "$tmp/helper-bin/udevadm"
started=$(date +%s)
PATH="$tmp/helper-bin:$PATH" /usr/lib/omarchy/initcpio/omarchy-vendorfw-initrd.sh \
  >"$tmp/scoped.out" 2>"$tmp/scoped.err" ||
  fail "the helper ran with a busy udev queue" "$(cat "$tmp/scoped.err")"
elapsed=$(($(date +%s) - started))
((elapsed < 5)) || fail "a busy udev queue held the helper for ${elapsed}s" "$(cat "$calls")"
grep -Fxq 'udevadm trigger --settle --action=add --subsystem-match=hid --subsystem-match=input --subsystem-match=spi' "$calls" ||
  fail "the helper waited for the replayed keyboard and trackpad events" "$(cat "$calls")"
grep -Fxq 'udevadm trigger --action=add --subsystem-match=platform' "$calls" ||
  fail "the helper still replays platform devices" "$(cat "$calls")"
[[ $(grep '^udevadm' "$calls" | tail -1) == 'udevadm trigger --action=add --subsystem-match=platform' ]] ||
  fail "platform devices are replayed after the waited-for input replay" "$(cat "$calls")"
echo 'ok - the helper waits for its own input replay, not for the whole udev queue'

# A blocking input replay must hit the timeout limit, and the helper must still
# replay platform devices and exit 0. Wrap the real timeout binary so we check
# the 10 s argument while keeping the test fast.
reset_helper
rm -f "$tmp/helper-bin/sleep"
touch /dev/disk/by-uuid/4F4D-5801
(cd "$cpiosrc" && find . -print | cpio -o -H newc --quiet) >"$esp/vendorfw/firmware.cpio"
real_timeout=$(command -v timeout) || fail "timeout is installed in the test container"
cat >"$tmp/helper-bin/timeout" <<SH
#!/bin/sh
printf 'timeout %s\n' "\$1" >>"$calls"
shift
exec "$real_timeout" 1 "\$@"
SH
chmod +x "$tmp/helper-bin/timeout"
cat >"$tmp/helper-bin/udevadm" <<SH
#!/bin/sh
printf 'udevadm %s\n' "\$*" >>"$calls"
case " \$* " in
  *" --settle "*) exec sleep 30 ;;
esac
exit 0
SH
chmod +x "$tmp/helper-bin/udevadm"
started=$(date +%s)
"$real_timeout" 5 env PATH="$tmp/helper-bin:$PATH" /usr/lib/omarchy/initcpio/omarchy-vendorfw-initrd.sh \
  >"$tmp/timeout.out" 2>"$tmp/timeout.err" ||
  fail "a blocking input replay must be bounded by timeout and still exit 0" "$(cat "$tmp/timeout.err")"
elapsed=$(($(date +%s) - started))
((elapsed < 5)) || fail "a blocking input replay was not cut off by timeout (${elapsed}s)" "$(cat "$calls")"
grep -Fxq 'timeout 10' "$calls" ||
  fail "the helper bounds the input replay wait with timeout 10" "$(cat "$calls")"
grep -Fxq 'udevadm trigger --settle --action=add --subsystem-match=hid --subsystem-match=input --subsystem-match=spi' "$calls" ||
  fail "the helper invoked the waited-for input replay under timeout" "$(cat "$calls")"
grep -Fxq 'udevadm trigger --action=add --subsystem-match=platform' "$calls" ||
  fail "the helper still replays platform devices after input replay times out" "$(cat "$calls")"
[[ $(grep '^udevadm' "$calls" | tail -1) == 'udevadm trigger --action=add --subsystem-match=platform' ]] ||
  fail "platform devices are replayed after the timed-out input replay" "$(cat "$calls")"
rm -f "$tmp/helper-bin/timeout"
echo 'ok - a blocking input replay is bounded by timeout 10 and still replays platform devices'
echo 'ok - omarchy-mac-hid-initramfs'
