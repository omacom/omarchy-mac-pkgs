#!/bin/bash

set -euo pipefail

ROOT=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
script=$ROOT/files/usr/lib/omarchy/mac-first-boot/omarchy-mac-first-boot
unit=$ROOT/files/usr/lib/systemd/system/omarchy-mac-first-boot.service
hardware_dropin=$ROOT/files/usr/lib/systemd/system/omarchy-provision-hardware.service.d/20-mac-first-boot.conf
arm_key_file=${script%/*}/omarchy-arm-repository.key
arm_repository_key=C81AC3E2A99556F9B21D5FEA3DD49BC9F8360BDC
keyring_master_fpr=$(printf 'A%.0s' {1..40})
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
stubs=$tmp/bin
mkdir -p "$stubs"

fail() {
  echo "not ok - $1" >&2
  [[ -z ${case_dir:-} || ! -f $case_dir/out ]] || cat "$case_dir/out" >&2
  exit 1
}

cat >"$stubs/systemctl" <<'STUB'
#!/bin/bash
echo "systemctl $*" >>"$CASE/systemctl.log"
if [[ $1 == is-enabled && -e $CASE/is-enabled-fails ]]; then
  exit 1
fi
if [[ $1 == daemon-reload && -e $CASE/daemon-reload-fails ]]; then
  exit 1
fi
if [[ $1 == start && -e $CASE/start-fails ]]; then
  wanted=$(<"$CASE/start-fails")
  [[ -n $wanted && $* != *"$wanted"* ]] || exit 1
fi
STUB

cat >"$stubs/omarchy-system-login" <<'STUB'
#!/bin/bash
echo "omarchy-system-login $*" >>"$CASE/login.log"
[[ ! -e $CASE/login-fails ]]
STUB

cat >"$stubs/gum" <<'STUB'
#!/bin/bash
echo "gum $*" >>"$CASE/gum.log"
[[ -s $CASE/gum ]] || exit 1
answer=$(head -n 1 "$CASE/gum")
sed -i 1d "$CASE/gum"
printf '%s\n' "$answer"
STUB

cat >"$stubs/sync" <<'STUB'
#!/bin/bash
root=$OMARCHY_MAC_FIRST_BOOT_ROOT
target=${1-}
pending=$([[ -e $root/var/lib/omarchy/mac-first-boot/pending ]] && echo yes || echo no)
esp=$([[ -e $root/boot/efi/omarchy/install.conf ]] && echo yes || echo no)
echo "sync ${target:-all}" >>"$CASE/sync.log"
echo "pending=$pending" >>"$CASE/sync.log"
echo "esp=$esp" >>"$CASE/sync.log"
if [[ -e $CASE/sync-fails ]]; then
  exit 1
fi
if [[ -e $CASE/sync-fail-dir && -n $target && -d $target ]]; then
  exit 1
fi
# The commit sync is the directory sync right after pending is cleared.
if [[ -e $CASE/sync-fail-commit && -n $target && -d $target && $pending == no ]]; then
  rm -f "$CASE/sync-fail-commit"
  exit 1
fi
STUB

cat >"$stubs/pacman-key" <<'STUB'
#!/bin/bash
echo "pacman-key $*" >>"$CASE/pacman-key.log"
dir=""
while (($#)); do
  case $1 in
    --gpgdir) dir=$2; shift 2 ;;
    --populate-from) shift 2 ;;
    *) break ;;
  esac
done
case $1 in
  --init)
    mkdir -p -m 0755 "$dir"
    printf '%s\n' "$KEYRING_MASTER" >"$dir/omarchy-master"
    ;;
  --populate)
    shift
    for keyring in "$@"; do
      [[ $keyring == omarchy ]] || continue
      : >"$dir/omarchy-populated"
    done
    exit 0
    ;;
  --add) ;;
  --lsign-key)
    printf '%s\n' "$2" >"$dir/omarchy-lsigned"
    ;;
  *) exit 2 ;;
esac
STUB

cat >"$stubs/gpg" <<'STUB'
#!/bin/bash
homedir="" mode="" args=()
while (($#)); do
  case $1 in
    --batch|--with-colons) shift ;;
    --homedir) homedir=$2; shift 2 ;;
    --list-secret-keys|--check-sigs|--show-keys) mode=$1; shift ;;
    *) args+=("$1"); shift ;;
  esac
done
case $mode in
  --list-secret-keys)
    [[ -f $homedir/omarchy-master ]] || exit 0
    printf 'sec:u:255:22:0:0::::::\nfpr:::::::::%s:\n' "$(cat "$homedir/omarchy-master")"
    ;;
  --show-keys)
    [[ -f ${args[0]} ]] || exit 1
    printf 'pub:u:255:22:0:0::::::\nfpr:::::::::%s:\n' "$ARM_REPOSITORY_KEY"
    ;;
  --check-sigs)
    key=${args[0]}
    signer=$(cat "$homedir/omarchy-master" 2>/dev/null || true)
    if [[ $key == 40DFB630FF42BCFFB047046CF0134EE680CAC571 ]]; then
      # populate omarchy imports and locally signs the release key
      [[ -f $homedir/omarchy-populated ]] || exit 2
      printf 'pub:f:::::::::\nsig:!:::%s::::::l:\n' "${signer:24}"
      exit 0
    fi
    [[ -f $homedir/omarchy-master && -f $homedir/omarchy-lsigned ]] || exit 1
    [[ $(<"$homedir/omarchy-lsigned") == "$ARM_REPOSITORY_KEY" ]] || exit 1
    printf 'pub:f:::::::::\nsig:!:::%s::::::l:\n' "${signer:24}"
    ;;
  *) exit 2 ;;
esac
STUB

cat >"$stubs/plymouth" <<'STUB'
#!/bin/bash
if [[ $1 == --ping ]]; then
  [[ ! -e $CASE/no-splash ]]
  exit
fi
echo "$*" >>"$CASE/plymouth.log"
STUB

printf '#!/bin/bash\n' >"$stubs/sleep"
chmod +x "$stubs"/*

# omarchy-provision-hardware: runs the queue the image build deferred.
deferred_stub() {
  cat >"$1" <<'STUB'
#!/bin/bash
(( $# == 0 )) || {
  echo "omarchy-provision-hardware takes no arguments: $*" >&2
  exit 1
}
root=$OMARCHY_MAC_FIRST_BOOT_ROOT
state=$root/var/lib/omarchy/mac-first-boot
{
  echo "keyring=$([[ -f $state/keyring ]] && echo yes || echo no)"
  echo "owner-staged=$([[ -e $root/etc/systemd/system/omarchy-provision-owner.service ]] && echo yes || echo no)"
  echo "pending=$([[ -e $state/pending ]] && echo yes || echo no)"
  echo deferred
} >>"$CASE/deferred.log"
echo "kvm-dropin=$([[ -e $root/etc/limine-entry-tool.d/omvm-kvm.conf ]] && echo yes || echo no)" >>"$CASE/deferred-kvm.log"
if [[ -e $CASE/deferred-fails ]]; then
  rm -f "$CASE/deferred-fails"
  echo "deferred failed" >&2
  exit 75
fi
if [[ -e $CASE/deferred-refuses ]]; then
  echo "untrusted manifest" >&2
  exit 1
fi
STUB
  chmod +x "$1"
}

case_dir="" root=""
new_case() {
  case_dir=$tmp/case-$1
  root=$case_dir/root
  mkdir -p "$root/boot/efi/omarchy" "$root/var/log" "$root/var/lib/omarchy/provisioning" \
    "$root/usr/share/omarchy/install/provisioning" "$root/usr/bin" "$root/etc/systemd/system" \
    "$root/usr/share/pacman/keyrings"
  printf '[Unit]\nDescription=Omarchy provisioning first-boot user setup\n' \
    >"$root/usr/share/omarchy/install/provisioning/omarchy-provision-owner.service"
  printf '#!/bin/bash\n' >"$root/usr/bin/omarchy-provision-owner"
  chmod 755 "$root/usr/bin/omarchy-provision-owner"
  "$BASH" "$script" arm "$root"
  : >"$root/var/lib/omarchy/provisioning/pending"
  : >"$case_dir/systemctl.log"
  : >"$case_dir/sync.log"
  : >"$case_dir/deferred.log"
  : >"$case_dir/pacman-key.log"
  : >"$case_dir/login.log"
  deferred_stub "$root/usr/bin/omarchy-provision-hardware"
}

run() {
  timeout --kill-after=5 30 env OMARCHY_PATH="$root/usr/share/omarchy" PATH="$stubs:$PATH" CASE="$case_dir" \
    OMARCHY_MAC_FIRST_BOOT_ROOT="$root" \
    OMARCHY_MAC_ENCRYPT_PROGRESS_FILE="$case_dir/encrypt.progress" \
    KEYRING_MASTER="$keyring_master_fpr" \
    ARM_REPOSITORY_KEY="$arm_repository_key" \
    "$BASH" -c 'source "$1"; "$2"' _ "$script" "$1" \
    </dev/null >"$case_dir/out" 2>&1
}

expect_stop() {
  if run attempt; then fail "$1: the attempt succeeded"; fi
  grep -Fq -- "$2" "$root/var/lib/omarchy/mac-first-boot/last-error" || fail "$1: expected '$2'"
  [[ -f $root/var/lib/omarchy/mac-first-boot/pending ]] || fail "$1: first boot stays pending"
  [[ -f $root/var/lib/omarchy/provisioning/pending ]] || fail "$1: T1's provisioning marker stays"
  # A rejected start may have cleared pending for the gated units; it must be re-armed and synced last.
  [[ $(grep -F 'pending=' "$case_dir/sync.log" 2>/dev/null | tail -1) != 'pending=no' ]] ||
    fail "$1: pending is not re-armed after the failure"
  [[ ! -e $root/var/lib/omarchy/mac-first-boot/encrypt-pending ]] || fail "$1: encrypt-pending was written"
}

expect_handoff() {
  run attempt || fail "$1: the attempt failed"
  [[ ! -e $root/var/lib/omarchy/mac-first-boot/last-error ]] || fail "$1: a successful hand-off leaves no error behind"
  [[ ! -e $root/boot/efi/omarchy/install.conf ]] || fail "$1: the ESP copy is still there"
  [[ ! -e $root/var/lib/omarchy/mac-first-boot/pending ]] || fail "$1: pending remains"
  [[ ! -e $root/var/lib/omarchy/mac-first-boot/encrypt-pending ]] || fail "$1: encrypt-pending was written"
  [[ -f $root/var/lib/omarchy/provisioning/pending ]] || fail "$1: T1's provisioning marker was dropped"
  [[ ! -e $root/var/lib/omarchy/provisioning/luks-key ]] || fail "$1: first boot must not touch luks-key"
  ! grep -Fq reboot "$case_dir/systemctl.log" || fail "$1: rebooted"
  if [[ -f $root/usr/lib/systemd/system/greetd.service ]]; then
    grep -Fxq 'systemctl enable --force greetd.service' "$case_dir/systemctl.log" ||
      fail "$1: greetd is not enabled over an enabled SDDM's alias"
    [[ $(<"$case_dir/login.log") == "omarchy-system-login --root $root --reset" ]] ||
      fail "$1: the login screen's configuration is not written before greetd starts"
    grep -Fxq "sync $root/etc/greetd/config.toml" "$case_dir/sync.log" ||
      fail "$1: the login screen's configuration is not on disk before pending goes"
    ! grep -Fq sddm "$case_dir/systemctl.log" || fail "$1: SDDM is enabled beside greetd"
  else
    grep -Fxq 'systemctl enable sddm.service' "$case_dir/systemctl.log" ||
      fail "$1: the display manager is not enabled"
    [[ ! -s $case_dir/login.log ]] || fail "$1: greetd's configuration is written for SDDM"
  fi
  ! grep -Fq speakersafetyd "$case_dir/systemctl.log" || fail "$1: speaker protection is omarchy-mac's to enable"
  [[ $(grep -E 'daemon-reload|^systemctl start' "$case_dir/systemctl.log") == \
    $'systemctl daemon-reload\nsystemctl start --no-block omarchy-provision-owner.service\nsystemctl start --no-block display-manager.service' ]] ||
    fail "$1: reload then queued starts, then pending is cleared"
  grep -Fxq 'pending=no' "$case_dir/sync.log" || fail "$1: the commit syncs after removing pending"
}

bake_macos_vm_hook() {
  mkdir -p "$root/usr/lib/systemd/system"
  printf '[Unit]\nDescription=Omarchy: install the macOS VM stack\n' \
    >"$root/usr/lib/systemd/system/omarchy-macos-vm-setup.service"
}

write_esp() {
  printf '%s\n' "$@" >"$root/boot/efi/omarchy/install.conf"
}

# ── unit ───────────────────────────────────────────────────────────────────
[[ -x $script ]] || fail "the first-boot script is executable"
[[ ! -e $arm_key_file ]] || fail "the upstream ARM repository key must not be shipped"
for line in 'ConditionPathExists=/var/lib/omarchy/mac-first-boot/pending' \
  'Conflicts=getty@tty1.service' 'Before=getty@tty1.service' \
  'Conflicts=omarchy-first-boot.service' 'After=omarchy-first-boot.service' \
  'After=systemd-user-sessions.service' \
  'Restart=no' 'StandardInput=null' \
  'StandardOutput=journal' 'StandardError=journal' \
  'WantedBy=multi-user.target' \
  'ExecStart=/usr/lib/omarchy/mac-first-boot/omarchy-mac-first-boot' \
  'Environment=OMARCHY_PATH=/usr/share/omarchy'; do
  grep -Fxq "$line" "$unit" || fail "the unit has $line"
done
! grep -v '^#' "$unit" | grep -Fq omarchy-vendor-firmware.service ||
  fail "the unit must not order After=omarchy-vendor-firmware.service (blocks plymouth-quit and the display manager on non-first boots)"
grep -Fq 'wait_vendor_firmware' "$script" ||
  fail "first boot waits for omarchy-vendor-firmware.service inside the script when pending"
grep -Eq '^Environment=PATH=.*(/usr/share/omarchy/bin)' "$unit" ||
  fail "the unit puts /usr/share/omarchy/bin on PATH"
! grep -Fq NetworkManager "$unit" || fail "the unit does not wait for the network"
! grep -Fq encrypt-pending "$script" || fail "the script has no encrypt-pending path"
! grep -Fq reboot "$script" || fail "the script never reboots"
! grep -Eq '^(TTYPath|TTYReset|TTYVHangup|TTYVTDisallocate|StandardOutput=tty|StandardError=tty)' "$unit" ||
  fail "the unit acquires no terminal: systemd's TTY reset would switch the VT to text and drop the splash"
grep -Fq 'plymouth quit' "$script" && grep -Fq 'take_console' "$script" && grep -Fq 'release_console' "$script" ||
  fail "the script takes tty1 only for its failure screen, after dismissing the splash, and gives it back for the retry"
grep -Fq 'omarchy-mac-encrypt.failed' "$script" && grep -Fq 'last-encrypt-failure' "$script" ||
  fail "the script reports an encryption failure the initrd recorded, once"
echo 'ok - the unit logs to the journal and holds no terminal; the script owns tty1 only for its failure screen'

# The generic deferred-hardware service runs after first boot, which drains the
# queue once the keyring exists.
[[ $(grep -v '^#' "$hardware_dropin") == \
  $'[Unit]\nAfter=omarchy-mac-first-boot.service NetworkManager.service\nConditionPathExists=!/var/lib/omarchy/mac-first-boot/pending\n\n[Service]\nExecStartPre=-/usr/bin/nm-online -q -s -t 30' ]] ||
  fail "omarchy-provision-hardware.service waits for first boot and the network, and never starts while first boot is pending"
grep -Fq 'provision=$root/usr/bin/omarchy-provision-hardware' "$script" ||
  fail "first boot runs omarchy-provision-hardware"
! grep -Fq 'install/hardware/apple/limine-boot.sh"' "$script" ||
  fail "first boot no longer sources the Limine activation leaf itself"
echo 'ok - first boot hands deferred hardware setup to omarchy-provision-hardware, which waits for it'

new_case arm
pending_mode=$(stat -c %a "$root/var/lib/omarchy/mac-first-boot/pending" 2>/dev/null ||
  stat -f %OLp "$root/var/lib/omarchy/mac-first-boot/pending")
[[ -f $root/var/lib/omarchy/mac-first-boot/pending && $pending_mode == 644 ]] ||
  fail "arm leaves the pending marker a builder needs"
rm "$root/var/lib/omarchy/mac-first-boot/pending"
run main || fail "a root without first boot pending is left alone"
[[ ! -s $case_dir/systemctl.log && ! -s $case_dir/deferred.log ]] ||
  fail "nothing runs without first boot pending"
echo 'ok - arm marks an image root pending, and without the marker nothing runs'

# ── install.conf consumed and deleted ──────────────────────────────────────
new_case consume
write_esp 'format=1' 'encrypt=0' 'lane=rc'
expect_handoff "consuming install.conf"
[[ $(<"$root/var/lib/omarchy/mac-first-boot/install.conf") == $'format=1\nencrypt=0\nlane=rc' ]] ||
  fail "the consumed file matches the ESP copy"
grep -Fxq deferred "$case_dir/deferred.log" || fail "deferred steps run after consume"
echo 'ok - install.conf is consumed onto the root and deleted from the ESP'

# ── macos_vm=1 requests the macOS VM stack ─────────────────────────────────
new_case macos-vm
bake_macos_vm_hook
write_esp 'format=1' 'encrypt=0' 'lane=rc' 'macos_vm=1'
expect_handoff "an install.conf with macos_vm=1"
[[ $(<"$root/etc/omarchy/macos-vm.enabled") == '{"version":1,"requested_by":"installer"}' ]] ||
  fail "macos_vm=1 writes the macOS VM marker"
[[ $(<"$root/var/lib/omarchy/mac-first-boot/install.conf") == $'format=1\nencrypt=0\nlane=rc\nmacos_vm=1' ]] ||
  fail "the consumed file keeps the macos_vm line"
new_case macos-vm-off
bake_macos_vm_hook
write_esp 'format=1' 'encrypt=0' 'lane=rc'
expect_handoff "a three-line install.conf"
[[ ! -e $root/etc/omarchy/macos-vm.enabled ]] || fail "without macos_vm=1 no marker is written"
new_case macos-vm-odd
bake_macos_vm_hook
write_esp 'format=1' 'encrypt=0' 'macos_vm=yes'
expect_handoff "an install.conf with an unknown macos_vm value"
[[ ! -e $root/etc/omarchy/macos-vm.enabled ]] || fail "macos_vm=yes writes no marker"
new_case macos-vm-not-baked
write_esp 'format=1' 'encrypt=0' 'macos_vm=1'
printf '%s\n' 'macos_vm_user=jdoe' 'macos_vm_password=macos' >"$root/boot/efi/omarchy/macos-vm-credentials"
expect_handoff "macos_vm=1 in an image without omarchy-macos-vm"
[[ ! -e $root/etc/omarchy/macos-vm.enabled ]] || fail "an image without the hook gets no dangling macOS VM marker"
[[ ! -e $root/boot/efi/omarchy/macos-vm-credentials ]] || fail "an image without the hook still deletes the ESP credentials file"
grep -Fq 'does not carry omarchy-macos-vm' "$root/var/log/omarchy-mac-first-boot.log" ||
  fail "an unbaked macos_vm=1 request is logged"
echo 'ok - macos_vm=1 writes /etc/omarchy/macos-vm.enabled only in an image with the hook; its absence or another value writes nothing'

# ── the image's KVM switches stay only when the VM was asked for ──────────
# An image with omarchy-macos-vm is built with omvm's Limine drop-in (the
# package's scriptlet copies its template); first boot takes it back off before
# the deferred setup rebuilds the UKI unless macos_vm=1.
kvm_text=$'# omvm: macOS-guest KVM switches, off by default in the patched kernel.\n# Written by `omvm kvm-params apply`; `omvm kvm-params undo` takes them out.\nKERNEL_CMDLINE[default]+="kvm.emulate_nisv_ldst=1 kvm.apple_pauth=1"'
bake_kvm_dropin() {
  mkdir -p "$root/usr/lib/omarchy-macos-vm" "$root/etc/limine-entry-tool.d"
  printf '%s\n' "$kvm_text" >"$root/usr/lib/omarchy-macos-vm/omvm-kvm.conf"
  printf '%s\n' "${1:-$kvm_text}" >"$root/etc/limine-entry-tool.d/omvm-kvm.conf"
}
new_case kvm-ticked
bake_macos_vm_hook
bake_kvm_dropin
write_esp 'format=1' 'encrypt=0' 'macos_vm=1'
expect_handoff "macos_vm=1 in an image built with the KVM drop-in"
[[ $(<"$root/etc/limine-entry-tool.d/omvm-kvm.conf") == "$kvm_text" ]] || fail "macos_vm=1 keeps the image's KVM drop-in"
grep -Fxq 'kvm-dropin=yes' "$case_dir/deferred-kvm.log" || fail "the UKI rebuild after a ticked box keeps the switches"
for value in 0 '' yes; do
  new_case "kvm-unticked-${value:-none}"
  bake_macos_vm_hook
  bake_kvm_dropin
  if [[ -n $value ]]; then write_esp 'format=1' 'encrypt=0' "macos_vm=$value"; else write_esp 'format=1' 'encrypt=0'; fi
  expect_handoff "macos_vm=${value:-(none)} in an image built with the KVM drop-in"
  [[ ! -e $root/etc/limine-entry-tool.d/omvm-kvm.conf ]] || fail "macos_vm=${value:-(none)} removes the image's KVM drop-in"
  grep -Fxq 'kvm-dropin=no' "$case_dir/deferred-kvm.log" ||
    fail "the drop-in is gone before the deferred setup rebuilds the UKI (macos_vm=${value:-(none)})"
  [[ -f $root/usr/lib/omarchy-macos-vm/omvm-kvm.conf ]] || fail "the package's template stays"
  grep -Fq 'removed /etc/limine-entry-tool.d/omvm-kvm.conf' "$root/var/log/omarchy-mac-first-boot.log" ||
    fail "the removal is logged"
done
new_case kvm-unticked-edited
bake_macos_vm_hook
bake_kvm_dropin $'KERNEL_CMDLINE[default]+="kvm.emulate_nisv_ldst=1 kvm.apple_pauth=1 loglevel=4"'
write_esp 'format=1' 'encrypt=0' 'macos_vm=0'
expect_handoff "macos_vm=0 with a drop-in that is not the image's"
[[ -f $root/etc/limine-entry-tool.d/omvm-kvm.conf ]] || fail "a drop-in that differs from the template is kept"
new_case kvm-unticked-requested
bake_macos_vm_hook
bake_kvm_dropin
mkdir -p "$root/etc/omarchy"
printf '{}\n' >"$root/etc/omarchy/macos-vm.enabled"
write_esp 'format=1' 'encrypt=0'
expect_handoff "no macos_vm line on a Mac that already requested the VM"
[[ -f $root/etc/limine-entry-tool.d/omvm-kvm.conf ]] || fail "a requested VM keeps the drop-in"
new_case kvm-no-template
bake_macos_vm_hook
bake_kvm_dropin
rm "$root/usr/lib/omarchy-macos-vm/omvm-kvm.conf"
write_esp 'format=1' 'encrypt=0' 'macos_vm=0'
expect_handoff "macos_vm=0 with no template to compare against"
[[ -f $root/etc/limine-entry-tool.d/omvm-kvm.conf ]] || fail "without the template the drop-in is not touched"
echo 'ok - first boot keeps the image KVM drop-in for macos_vm=1 and removes only its own byte-identical copy otherwise, before the UKI rebuild'

# ── the installer's macOS account rides along in the marker, root-only ─────
creds=macos-vm-credentials
new_case macos-vm-credentials
bake_macos_vm_hook
write_esp 'format=1' 'encrypt=0' 'macos_vm=1'
printf '%s\n' 'macos_vm_user=jdoe' 'macos_vm_password=ab"c\d e' >"$root/boot/efi/omarchy/$creds"
expect_handoff "an install.conf with macos_vm=1 and a credentials file"
[[ $(<"$root/etc/omarchy/macos-vm.enabled") == '{"version":1,"requested_by":"installer","guest_user":"jdoe","guest_password":"ab\"c\\d e"}' ]] ||
  fail "the marker carries the account" "$(cat "$root/etc/omarchy/macos-vm.enabled")"
python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); assert d["guest_password"] == "ab\"c\\d e", d' \
  "$root/etc/omarchy/macos-vm.enabled" || fail "the marker is JSON with the password as typed"
file_mode() { stat -c %a "$1" 2>/dev/null || stat -f %Lp "$1"; }
[[ $(file_mode "$root/etc/omarchy/macos-vm.enabled") == 600 ]] || fail "a marker with a password is 0600"
[[ ! -e $root/boot/efi/omarchy/$creds ]] || fail "the ESP credentials file is deleted"
! grep -q password "$root/var/lib/omarchy/mac-first-boot/install.conf" || fail "install.conf never holds the password"
new_case macos-vm-credentials-invalid
bake_macos_vm_hook
write_esp 'format=1' 'encrypt=0' 'macos_vm=1'
printf '%s\n' 'macos_vm_user=Bad User' 'macos_vm_password=x' >"$root/boot/efi/omarchy/$creds"
expect_handoff "an invalid credentials file"
[[ $(<"$root/etc/omarchy/macos-vm.enabled") == '{"version":1,"requested_by":"installer"}' ]] ||
  fail "an invalid account is left out of the marker"
[[ $(file_mode "$root/etc/omarchy/macos-vm.enabled") == 644 ]] || fail "a marker without a password stays 0644"
[[ ! -e $root/boot/efi/omarchy/$creds ]] || fail "an invalid ESP credentials file is deleted too"
bad=0
for lines in 'macos_vm_user=jdoe|macos_vm_password' 'macos_vm_user=jdoe' 'macos_vm_user=jdoe|macos_vm_password=a'$'\x01''b'; do
  new_case macos-vm-credentials-bad-password-$((++bad))
  bake_macos_vm_hook
  write_esp 'format=1' 'encrypt=0' 'macos_vm=1'
  tr '|' '\n' <<<"$lines" >"$root/boot/efi/omarchy/$creds"
  expect_handoff "a credentials file with a missing, bare or non-printable password"
  [[ $(<"$root/etc/omarchy/macos-vm.enabled") == '{"version":1,"requested_by":"installer"}' &&
    $(file_mode "$root/etc/omarchy/macos-vm.enabled") == 644 ]] ||
    fail "a bad password leaves the account out and the marker 0644" "$(cat "$root/etc/omarchy/macos-vm.enabled")"
done
new_case macos-vm-credentials-duplicate
bake_macos_vm_hook
write_esp 'format=1' 'encrypt=0' 'macos_vm=1'
printf '%s\r\n' 'macos_vm_user=first' 'macos_vm_password=one' 'macos_vm_user=jdoe' 'macos_vm_password=two' \
  >"$root/boot/efi/omarchy/$creds"
expect_handoff "a CRLF credentials file with repeated keys"
[[ $(<"$root/etc/omarchy/macos-vm.enabled") == '{"version":1,"requested_by":"installer","guest_user":"jdoe","guest_password":"two"}' ]] ||
  fail "the last of repeated keys wins and CRLF is stripped" "$(cat "$root/etc/omarchy/macos-vm.enabled")"
new_case macos-vm-credentials-quote
bake_macos_vm_hook
write_esp 'format=1' 'encrypt=0' 'macos_vm=1'
printf '%s\n' 'macos_vm_user=jdoe' "macos_vm_password=it's" >"$root/boot/efi/omarchy/$creds"
expect_handoff "a password with a single quote"
[[ $(<"$root/etc/omarchy/macos-vm.enabled") == '{"version":1,"requested_by":"installer"}' ]] ||
  fail "a password with ' is refused (omvm types it inside single quotes)"
new_case macos-vm-credentials-unwanted
bake_macos_vm_hook
write_esp 'format=1' 'encrypt=0'
printf '%s\n' 'macos_vm_user=jdoe' 'macos_vm_password=macos' >"$root/boot/efi/omarchy/$creds"
expect_handoff "a credentials file without macos_vm=1"
[[ ! -e $root/etc/omarchy/macos-vm.enabled && ! -e $root/boot/efi/omarchy/$creds ]] ||
  fail "without macos_vm=1 no marker, and the ESP credentials file is still deleted"
echo 'ok - the ESP macos-vm-credentials file goes into a 0600 marker and is deleted from the ESP'

# ── format ≠ 1 stays pending ───────────────────────────────────────────────
new_case bad-format
write_esp 'format=2' 'encrypt=1'
expect_stop "format is not 1" "install.conf is not format=1"
[[ ! -e $root/boot/efi/omarchy/install.conf ]] || fail "a bad-format ESP copy is still consumed"
[[ -f $root/var/lib/omarchy/mac-first-boot/install.conf ]] || fail "the consumed copy is kept for retry"
echo 'ok - format≠1 is rejected with a clear message and stays pending'

# ── absent conf ⇒ encrypt=1 recorded, then provision ───────────────────────
new_case absent
expect_handoff "absent install.conf"
[[ $(<"$root/var/lib/omarchy/mac-first-boot/install.conf") == $'format=1\nencrypt=1' ]] ||
  fail "an absent conf is recorded as encrypt=1"
echo 'ok - an absent install.conf is recorded as encrypt=1 and hands off'

# ── LUKS root and plain root both go straight to provisioning ──────────────
new_case luks-root
write_esp 'format=1' 'encrypt=1' 'lane=stable'
expect_handoff "a LUKS root"
[[ $(<"$root/var/lib/omarchy/mac-first-boot/install.conf") == $'format=1\nencrypt=1\nlane=stable' ]] ||
  fail "a LUKS root keeps encrypt=1 for later tooling"

new_case plain-root
write_esp 'format=1' 'encrypt=0' 'lane=rc'
expect_handoff "a plain root"
[[ $(<"$root/var/lib/omarchy/mac-first-boot/install.conf") == $'format=1\nencrypt=0\nlane=rc' ]] ||
  fail "a plain root keeps encrypt=0 for later tooling"
echo 'ok - a LUKS root and a plain root both go straight to provisioning, keeping encrypt=0|1'

# ── a hardware step that cannot finish yet does not strand first boot ──────
# (say, one that needs the network on an offline first boot): it stays queued
# for omarchy-provision-hardware.service, which runs once first boot is done.
new_case unfinished-hardware
write_esp 'format=1' 'encrypt=0' 'lane=edge'
touch "$case_dir/deferred-fails"
expect_handoff "a deferred hardware step that failed"
[[ $(grep -c '^deferred$' "$case_dir/deferred.log") == 1 ]] || fail "first boot runs the deferred hardware setup once"
grep -Fq 'deferred failed' "$root/var/log/omarchy-mac-first-boot.log" &&
  grep -Fq 'deferred hardware setup is incomplete; omarchy-provision-hardware.service retries it' "$root/var/log/omarchy-mac-first-boot.log" ||
  fail "the unfinished step and its retry are in the first-boot log"
grep -Fq 'Some hardware setup could not finish yet (see /var/log/omarchy-mac-first-boot.log and /var/log/omarchy-install.log)' "$case_dir/out" ||
  fail "the journal names both logs"
echo 'ok - a deferred hardware step that cannot finish yet is left to its service and first boot hands off'

# Any other failure means no hardware setup ran (an untrusted manifest or
# queue): first boot stops and retries rather than handing off.
new_case refused-hardware
write_esp 'format=1' 'encrypt=0'
touch "$case_dir/deferred-refuses"
expect_stop "a deferred hardware setup that refused to run" 'the deferred hardware setup could not run (omarchy-provision-hardware exited 1)'
! grep -q '^systemctl start' "$case_dir/systemctl.log" || fail "nothing is started when the hardware setup refused to run"
rm -f "$case_dir/deferred-refuses"
: >"$case_dir/systemctl.log"
expect_handoff "a retry once the hardware setup runs"
echo 'ok - a deferred hardware setup that refused to run keeps first boot on its retry screen'

# ── pending removed only on success ────────────────────────────────────────
new_case pending-stays
write_esp 'format=1' 'encrypt=0'
rm "$root/usr/bin/omarchy-provision-owner"
expect_stop "a missing provision-owner" "does not ship owner provisioning"
[[ -f $root/var/lib/omarchy/mac-first-boot/pending ]] || fail "pending remains when hand-off fails"
grep -Fxq 'pending=yes' "$case_dir/sync.log" || fail "every sync during a failed attempt still sees pending"
! grep -q '^systemctl start' "$case_dir/systemctl.log" || fail "nothing is started when hand-off fails"

new_case pending-gone
write_esp 'format=1' 'encrypt=1'
expect_handoff "a successful hand-off"
echo 'ok - pending is removed only when first boot succeeds'

# ── the runtime's display manager: greetd since omacom/omarchy#20404 ───────
new_case greetd
write_esp 'format=1' 'encrypt=1'
mkdir -p "$root/usr/lib/systemd/system"
: >"$root/usr/lib/systemd/system/greetd.service"
expect_handoff "a runtime with greetd"

new_case greetd-config-fails
write_esp 'format=1' 'encrypt=1'
mkdir -p "$root/usr/lib/systemd/system"
: >"$root/usr/lib/systemd/system/greetd.service"
: >"$case_dir/login-fails"
expect_stop "an unwritable login configuration" "could not write the login screen's configuration"
! grep -Fq 'systemctl enable' "$case_dir/systemctl.log" || fail "nothing is enabled when greetd's configuration fails"
! grep -q '^systemctl start' "$case_dir/systemctl.log" || fail "nothing is started when greetd's configuration fails"

# greetd is held back while first boot is pending, as SDDM is.
for manager in sddm greetd; do
  dropin=$ROOT/files/usr/lib/systemd/system/$manager.service.d/20-mac-first-boot.conf
  [[ $(grep -v '^#' "$dropin") == $'[Unit]\nAfter=omarchy-mac-first-boot.service\nConditionPathExists=!/var/lib/omarchy/mac-first-boot/pending\nConditionPathExists=!/run/omarchy-first-boot/no-desktop' ]] ||
    fail "$manager.service waits for first boot and is gated on pending"
done
echo 'ok - first boot enables greetd where the runtime ships it, SDDM otherwise, and both wait for it'

# ── deferred-steps runner required ─────────────────────────────────────────
new_case no-deferred
write_esp 'format=1' 'encrypt=0'
rm -f "$root/usr/bin/omarchy-provision-hardware"
expect_stop "a runtime without omarchy-provision-hardware" "does not ship deferred hardware setup"
! grep -q '^systemctl start' "$case_dir/systemctl.log" || fail "nothing is started without the deferred hardware setup"
echo 'ok - a runtime without omarchy-provision-hardware keeps first boot pending'

# A fresh-image contract allows exactly the one fixed activation leaf. The
# existing no-marker cases exercise reset's normal first-boot path.
new_case supported-deferred-contract
write_esp 'format=1' 'encrypt=0'
printf '%s\n' 'install/hardware/apple/limine-boot.sh' >"$root/var/lib/omarchy/mac-first-boot/deferred-steps"
mkdir -p "$root/var/lib/omarchy/image"
printf 'format=1\nplatform=apple-silicon\n' >"$root/var/lib/omarchy/image/target"
expect_handoff "a supported deferred-steps contract"
new_case retried-deferred-contract
write_esp 'format=1' 'encrypt=0'
printf '%s\n' 'install/hardware/apple/limine-boot.sh' >"$root/var/lib/omarchy/mac-first-boot/deferred-steps"
mkdir -p "$root/var/lib/omarchy/image"
printf 'format=1\nplatform=apple-silicon\n' >"$root/var/lib/omarchy/image/target.booted"
expect_handoff "a fresh image whose manifest an earlier attempt retired"
new_case deferred-contract-without-manifest
write_esp 'format=1' 'encrypt=0'
printf '%s\n' 'install/hardware/apple/limine-boot.sh' >"$root/var/lib/omarchy/mac-first-boot/deferred-steps"
expect_stop "a fresh image without a build manifest" 'the image has no deferred hardware setup (/var/lib/omarchy/image/target is missing)'
[[ ! -s $case_dir/deferred.log ]] || fail "a fresh image without a build manifest runs no hardware setup"
for kind in other extra missing-newline symlink dangling-symlink directory; do
  new_case "unsupported-deferred-$kind"
  write_esp 'format=1' 'encrypt=0'
  steps=$root/var/lib/omarchy/mac-first-boot/deferred-steps
  case $kind in
    other) printf '%s\n' 'install/hardware/apple.sh' >"$steps" ;;
    extra) printf '%s\n' 'install/hardware/apple/limine-boot.sh' 'touch /tmp/unsafe' >"$steps" ;;
    missing-newline) printf '%s' 'install/hardware/apple/limine-boot.sh' >"$steps" ;;
    symlink) printf '%s\n' 'install/hardware/apple/limine-boot.sh' >"$case_dir/steps"; ln -s "$case_dir/steps" "$steps" ;;
    dangling-symlink) ln -s "$case_dir/missing" "$steps" ;;
    directory) mkdir "$steps" ;;
  esac
  expect_stop "an unsupported deferred-steps contract ($kind)" 'deferred-steps'
  [[ ! -s $case_dir/deferred.log ]] || fail "invalid deferred-steps must not execute the activation leaf"
done
echo 'ok - first boot accepts only the fixed fresh-image contract with its build manifest, and permits marker-free reset'

# ── durable persist before ESP deletion ────────────────────────────────────
new_case persist-sync-fails
write_esp 'format=1' 'encrypt=0' 'lane=rc'
touch "$case_dir/sync-fails"
expect_stop "a failed file fsync" "could not persist"
[[ -f $root/boot/efi/omarchy/install.conf ]] || fail "a failed fsync leaves the ESP copy"
[[ ! -e $root/var/lib/omarchy/mac-first-boot/install.conf ]] || fail "a failed fsync does not publish install.conf"
! grep -q '^systemctl start' "$case_dir/systemctl.log" || fail "nothing is started after a failed fsync"

new_case persist-dir-sync-fails
write_esp 'format=1' 'encrypt=0' 'lane=rc'
touch "$case_dir/sync-fail-dir"
expect_stop "a failed directory fsync" "could not persist"
[[ -f $root/boot/efi/omarchy/install.conf ]] || fail "a failed directory fsync leaves the ESP copy"
[[ -f $root/var/lib/omarchy/mac-first-boot/install.conf ]] || fail "the renamed copy exists before directory fsync"
rm -f "$case_dir/sync-fail-dir"
: >"$case_dir/systemctl.log"
: >"$case_dir/sync.log"
expect_handoff "retry after a failed directory fsync"
awk '
  $0 ~ /^sync / && $2 ~ /\/install\.conf$/ { wait="file" }
  file && !dir && $0 ~ /^sync / && $2 ~ /\/mac-first-boot$/ { wait="dir" }
  $0 == "esp=yes" {
    if (wait=="file") file=1
    if (wait=="dir") dir=1
    wait=""
  }
  $0 == "esp=no" {
    if (wait=="file" || wait=="dir") exit 2
    if (file && dir) gone=1
    wait=""
  }
  END { if (!(file && dir && gone)) exit 1 }
' "$case_dir/sync.log" || fail "retry fsyncs the existing record while the ESP copy is still there"
echo 'ok - fsync of the file and of its directory must succeed before the ESP copy is deleted'

new_case persist-order
write_esp 'format=1' 'encrypt=0' 'lane=rc'
expect_handoff "durable persist"
awk '
  $0 ~ /^sync / && $2 ~ /install\.conf\./ { wait="file" }
  file && !dir && $0 ~ /^sync / && $2 ~ /\/mac-first-boot$/ { wait="dir" }
  $0 == "esp=yes" {
    if (wait=="file") file=1
    if (wait=="dir") dir=1
    wait=""
  }
  $0 == "esp=no" {
    if (wait=="file" || wait=="dir") exit 2
    if (file && dir) gone=1
    wait=""
  }
  END { if (!(file && dir && gone)) exit 1 }
' "$case_dir/sync.log" || fail "file fsync, rename, directory fsync, then ESP deletion"
echo 'ok - the ESP copy is deleted only after file fsync, rename and directory fsync'

# ── rejected start leaves pending ──────────────────────────────────────────
new_case daemon-reload-fails
write_esp 'format=1' 'encrypt=0'
touch "$case_dir/daemon-reload-fails"
expect_stop "a failed daemon-reload" "could not reload systemd"
! grep -q '^systemctl start' "$case_dir/systemctl.log" || fail "starts are not queued when reload fails"

new_case rejected-start
write_esp 'format=1' 'encrypt=0'
printf '%s\n' omarchy-provision-owner.service >"$case_dir/start-fails"
expect_stop "a rejected provisioning start" "could not queue owner provisioning"
grep -Fxq 'systemctl daemon-reload' "$case_dir/systemctl.log" || fail "reload ran before the rejected start"
grep -Fq 'systemctl start --no-block omarchy-provision-owner.service' "$case_dir/systemctl.log" ||
  fail "the rejected start was attempted"
! grep -Fq display-manager "$case_dir/systemctl.log" || fail "the display manager is not queued after a rejected start"

new_case commit-sync-fails
write_esp 'format=1' 'encrypt=0'
touch "$case_dir/sync-fail-commit"
expect_stop "a failed commit sync" "could not persist the first-boot commit"
! grep -Fq 'systemctl start' "$case_dir/systemctl.log" ||
  fail "no unit is started when the commit sync fails"
: >"$case_dir/systemctl.log"
expect_handoff "retry after a failed commit sync"
echo 'ok - a failed commit sync re-arms pending and starts nothing; the retry hands off'

# ── retries prefer the persisted copy ──────────────────────────────────────
new_case prefer-persisted
printf '%s\n' 'format=1' 'encrypt=0' 'lane=edge' >"$root/var/lib/omarchy/mac-first-boot/install.conf"
write_esp 'format=1' 'encrypt=1' 'lane=stable'
expect_handoff "ESP present with a persisted copy"
[[ $(<"$root/var/lib/omarchy/mac-first-boot/install.conf") == $'format=1\nencrypt=0\nlane=edge' ]] ||
  fail "a remaining ESP copy must not replace the persisted install.conf"
echo 'ok - a retry keeps the persisted install.conf and still deletes the ESP copy'

# ── package keyring before deferred steps ──────────────────────────────────
new_case keyring
write_esp 'format=1' 'encrypt=0'
: >"$root/usr/share/pacman/keyrings/omarchy.gpg"
expect_handoff "keyring init"
[[ $(<"$root/var/lib/omarchy/mac-first-boot/keyring") == "master=$keyring_master_fpr" ]] ||
  fail "the keyring record names this Mac's master key"
[[ $(<"$case_dir/deferred.log") == $'keyring=yes\nowner-staged=no\npending=yes\ndeferred' ]] ||
  fail "deferred hardware setup runs once the keyring exists, before owner setup is staged and first boot commits"
[[ $(awk '/--init/{print "init"} /--populate /{print "populate"} /--add/{print "add"} /--lsign-key/{print "lsign"}' \
  "$case_dir/pacman-key.log") == $'init\npopulate' ]] ||
  fail "pacman-key initializes and populates the existing platform policy in order"
! grep -Eq -- '--(add|lsign-key)' "$case_dir/pacman-key.log" || fail "first boot imports no additional repository key"
grep -Eq -- '--populate archlinuxarm omarchy$' "$case_dir/pacman-key.log" ||
  fail "the Omarchy release keyring is populated when omarchy-keyring ships it (omarchy-update-keyring requires it)"

new_case keyring-retry
write_esp 'format=1' 'encrypt=0' 'lane=edge'
mv "$root/usr/bin/omarchy-provision-owner" "$case_dir/omarchy-provision-owner"
expect_stop "keyring before a failed hand-off" "does not ship owner provisioning"
mv "$case_dir/omarchy-provision-owner" "$root/usr/bin/omarchy-provision-owner"
: >"$case_dir/systemctl.log"
expect_handoff "retry after keyring init"
[[ $(grep -c -- '--init' "$case_dir/pacman-key.log") == 1 ]] || fail "a retry does not initialise the keyring again"
grep -Eq -- '--populate archlinuxarm$' "$case_dir/pacman-key.log" ||
  fail "without omarchy.gpg only Arch Linux ARM's keyring is populated"

new_case no-rearm-provisioning
write_esp 'format=1' 'encrypt=0'
rm -f "$root/var/lib/omarchy/provisioning/pending"
run attempt || fail "first boot still hands off when T1's provisioning marker is missing"
[[ ! -e $root/var/lib/omarchy/provisioning/pending ]] || fail "first boot does not re-arm provisioning/pending"
[[ ! -e $root/var/lib/omarchy/mac-first-boot/pending ]] || fail "pending is still cleared"
echo 'ok - provisioning/pending is left to T1'

# ── splash progress until account setup ────────────────────────────────────
# First boot has the whole bar when nothing was encrypted this boot, and
# carries on from where the initramfs left it otherwise.
new_case progress
write_esp 'format=1' 'encrypt=0'
expect_handoff "progress on the splash"
[[ $(<"$case_dir/plymouth.log") == $'system-update --progress=5\ndisplay-message --text=Setting up secure updates...\nsystem-update --progress=10\ndisplay-message --text=Setting up your Mac\'s hardware...\nsystem-update --progress=95\ndisplay-message --text=Almost ready...\nsystem-update --progress=100' ]] ||
  fail "first boot names each step on the splash and fills the bar: $(cat "$case_dir/plymouth.log")"

new_case progress-after-encrypt
write_esp 'format=1' 'encrypt=1'
printf '54\n' >"$case_dir/encrypt.progress"
expect_handoff "progress after the initramfs encrypted the root"
[[ $(sed -n 's/^system-update --progress=//p' "$case_dir/plymouth.log" | tr '\n' ' ') == '56 58 97 100 ' ]] ||
  fail "first boot carries the bar on from 54%: $(cat "$case_dir/plymouth.log")"

new_case progress-bad-file
write_esp 'format=1' 'encrypt=1'
printf '0400\n' >"$case_dir/encrypt.progress"
expect_handoff "an unreadable progress file"
[[ $(sed -n 's/^system-update --progress=//p' "$case_dir/plymouth.log" | tr '\n' ' ') == '5 10 95 100 ' ]] ||
  fail "a progress file that is not a percentage is ignored: $(cat "$case_dir/plymouth.log")"

# The bar follows the hardware queue as omarchy-provision-hardware drains it.
new_case progress-hardware
write_esp 'format=1' 'encrypt=0'
mkdir -p "$root/var/lib/omarchy/image"
printf 'install/hardware/step-%s.sh\n' 1 2 3 4 >"$root/var/lib/omarchy/image/deferred-steps"
cat >"$root/usr/bin/omarchy-provision-hardware" <<'STUB'
#!/bin/bash
queue=$OMARCHY_MAC_FIRST_BOOT_ROOT/var/lib/omarchy/image/deferred-steps
for _ in 1 2 3 4; do
  /usr/bin/sleep 0.3
  sed -i 1d "$queue"
done
/usr/bin/sleep 0.3
rm -f "$queue"
STUB
expect_handoff "progress through the hardware queue"
progress=$(sed -n 's/^system-update --progress=//p' "$case_dir/plymouth.log" | tr '\n' ' ')
[[ $progress == "5 10 "*" 95 100 " ]] || fail "the hardware steps sit between 10% and 95%: $progress"
hardware=$(tr ' ' '\n' <<<"$progress" | sed '/^$/d' | sed '1,2d;$d' | sed '$d')
[[ -n $hardware ]] || fail "the bar moves while the hardware queue drains: $progress"
[[ $(sort -n <<<"$hardware") == "$hardware" && $(sort -un <<<"$hardware") == "$hardware" ]] ||
  fail "the hardware progress only moves forward: $progress"
(( $(tail -n 1 <<<"$hardware") <= 92 && $(head -n 1 <<<"$hardware") > 10 )) ||
  fail "the hardware progress stays inside its band: $progress"
(( $(grep -c . <<<"$hardware") >= 3 )) || fail "each drained step moves the bar: $progress"

new_case progress-no-splash
write_esp 'format=1' 'encrypt=0'
: >"$case_dir/no-splash"
expect_handoff "first boot without a splash"
[[ ! -e $case_dir/plymouth.log ]] || fail "without a running splash nothing is sent to it"
! grep -Fq 'Setting up' "$case_dir/out" || fail "without a splash the progress text is not printed either"

# The splash stays up while first boot runs: plymouth's quit units wait for it.
for quit_unit in plymouth-quit plymouth-quit-wait; do
  dropin=$ROOT/files/usr/lib/systemd/system/$quit_unit.service.d/20-mac-first-boot.conf
  [[ $(grep -v '^#' "$dropin") == $'[Unit]\nAfter=omarchy-mac-first-boot.service' ]] ||
    fail "$quit_unit.service is only ordered after first boot"
done
echo 'ok - first boot shows its steps on the splash, carrying on from the initramfs, and keeps the splash up until it hands off'

# The installed unit supplies the runtime path before a user session exists.
[[ $(grep -c '^Environment=OMARCHY_PATH=/usr/share/omarchy$' "$unit") == 1 ]] || fail "the unit supplies one runtime path"
echo 'ok - the unit supplies the runtime environment without a login session'

# ── wait_vendor_firmware behavior on live root ─────────────────────────────
run_live_wait() {
  timeout --kill-after=5 30 env PATH="$stubs:$PATH" CASE="$case_dir" \
    "$BASH" -c '
      source "$1"
      root=""
      log_file=$CASE/first-boot.log
      eval "$2"
    ' _ "$script" "$1" </dev/null >"$case_dir/out" 2>&1
}

new_case vendor-fw-enabled
run_live_wait 'wait_vendor_firmware' || fail "enabled vendor firmware wait succeeds"
[[ $(<"$case_dir/systemctl.log") == $'systemctl is-enabled --quiet omarchy-vendor-firmware.service\nsystemctl start omarchy-vendor-firmware.service' ]] ||
  fail "enabled vendor firmware unit is started before first boot continues"

new_case vendor-fw-disabled
touch "$case_dir/is-enabled-fails"
run_live_wait 'wait_vendor_firmware' || fail "disabled vendor firmware wait still returns 0"
[[ $(<"$case_dir/systemctl.log") == 'systemctl is-enabled --quiet omarchy-vendor-firmware.service' ]] ||
  fail "disabled vendor firmware unit is not started"

new_case vendor-fw-start-fails
printf '%s\n' omarchy-vendor-firmware.service >"$case_dir/start-fails"
run_live_wait 'wait_vendor_firmware' || fail "failed vendor firmware start does not abort first boot"
grep -Fxq 'systemctl start omarchy-vendor-firmware.service' "$case_dir/systemctl.log" ||
  fail "failed vendor firmware start was still attempted"

new_case vendor-fw-before-work
run_live_wait '
  state_dir=$CASE/state
  error_file=$state_dir/last-error
  encrypt_failed_marker=$CASE/no-encrypt-failed
  consume_install_conf() { echo "consume" >>"$CASE/systemctl.log"; }
  make_keyring() { :; }
  run_deferred_steps() { :; }
  splash_progress() { :; }
  stage_provisioning() { :; }
  commit() { :; }
  attempt
' || fail "attempt runs wait_vendor_firmware before first-boot work"
[[ $(<"$case_dir/systemctl.log") == $'systemctl is-enabled --quiet omarchy-vendor-firmware.service\nsystemctl start omarchy-vendor-firmware.service\nconsume' ]] ||
  fail "vendor firmware wait finishes before consume_install_conf starts"
echo 'ok - live first boot waits for enabled vendor firmware before work, skips when disabled, and tolerates start failure'
