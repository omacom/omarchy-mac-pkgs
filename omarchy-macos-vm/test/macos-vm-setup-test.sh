#!/bin/bash
# omarchy-macos-vm-setup against a staged root with stubbed pacman, systemctl,
# omvm and boot tools; the script under test is the real one.

set -euo pipefail

package=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
setup=$package/bin/omarchy-macos-vm-setup
test_tmp=$(mktemp -d)
trap 'rm -rf "$test_tmp"' EXIT
stub_bin=$test_tmp/bin
calls=$test_tmp/calls
mkdir -p "$stub_bin"

fail() {
  printf 'not ok - %s\n' "$1"
  [[ -z ${2:-} ]] || printf '%s\n' "$2" | sed 's/^/# /'
  exit 1
}
pass() { printf 'ok - %s\n' "$1"; }

stub() {
  printf '#!/bin/bash\n%s\n' "$2" >"$stub_bin/$1"
  chmod +x "$stub_bin/$1"
}
stub pacman 'echo "pacman $*" >>"$TEST_CALLS"
case $1 in
  -Q) for p in "${@:2}"; do grep -Fxq "$p" "$TEST_INSTALLED" || exit 1; echo "$p 1-1"; done ;;
  -U) [[ -z ${TEST_PACMAN_FAIL:-} ]] || exit 1
      for f in "${@:4}"; do b=${f##*/}; echo "${b%-*-*-*}" >>"$TEST_INSTALLED"; done ;;
  -S) [[ -z ${TEST_PACMAN_FAIL:-} ]] || exit 1
      if [[ -z ${TEST_PACMAN_SKIP:-} ]]; then
        for p in "${@:4}"; do echo "$p" >>"$TEST_INSTALLED"; done
      fi ;;
esac'
stub systemctl 'echo "systemctl $*" >>"$TEST_CALLS"; [[ $* != *is-active* || -n ${TEST_ACTIVE:-} ]]'
stub systemd-run 'echo "systemd-run $*" >>"$TEST_CALLS"'
# No VMXFER unless a test says so: the host running the tests may have one.
stub lsblk 'exit 0'
stub systemd-tmpfiles 'echo "systemd-tmpfiles $*" >>"$TEST_CALLS"'
stub systemd-sysusers 'echo "systemd-sysusers $*" >>"$TEST_CALLS"'
stub omvm 'echo "omvm $* home=${HOME:-}" >>"$TEST_CALLS"; echo "The one-time macOS step"'
stub omarchy-mac-limine-active 'exit 0'
stub omarchy-mac-boot-update 'echo "boot-update" >>"$TEST_CALLS"; printf "/+Omarchy\n  //linux-aurora\n  //linux-aurora-vmapple\n" >"$OMARCHY_ESP/limine.conf"; mkdir -p "$OMARCHY_ESP/EFI/Linux"; echo uki >"$OMARCHY_ESP/EFI/Linux/omarchy_linux-aurora-vmapple.efi"'
# Online unless a test says otherwise: the mirrors resolve and answer.
stub pacman-conf 'if [[ $1 == --repo-list ]]; then echo core; else echo "https://mirror.example.invalid/aarch64/core"; fi'
stub getent 'echo "getent $*" >>"$TEST_CALLS"; [[ -z ${TEST_OFFLINE:-} ]]'
stub curl 'printf 404'
stub users 'echo "users $*" >>"$TEST_CALLS"'
stub credentials 'echo "credentials $*" >>"$TEST_CALLS"'
stub boot-default 'echo "boot-default $*" >>"$TEST_CALLS"
if [[ $1 == enable ]]; then
  mkdir -p "$OMARCHY_ESP/EFI/Linux" "$OMARCHY_MACOS_VM_ROOT/etc/omarchy-mac-boot"
  printf "linux-aurora-vmapple\n" >"$OMARCHY_MACOS_VM_ROOT/etc/omarchy-mac-boot/default-side-kernel"
  printf "default_entry: 2\n/+Omarchy\n  //linux-aurora-vmapple\n  //linux-aurora\n" >"$OMARCHY_ESP/limine.conf"
  echo uki >"$OMARCHY_ESP/EFI/Linux/omarchy_linux-aurora-vmapple.efi"
fi'
stub omarchy-apple-silicon-boot-check 'echo "boot-check $* pending=$OMARCHY_BOOT_CHECK_ALLOW_PENDING_REBOOT" >>"$TEST_CALLS"; [[ -z ${TEST_BOOT_CHECK_FAIL:-} ]]'

new_root() {
  root=$test_tmp/root-$1
  mkdir -p "$root/etc/omarchy" "$root/var/lib/pacman" "$root/boot/efi/omarchy/macos-vm/repo"
  : >"$test_tmp/installed"
  : >"$calls"
  printf '[options]\n' >"$root/etc/pacman.conf"
}
add_archives() {
  local p
  for p in linux-aurora-vmapple qemu-vmapple mesa-honeykrisp-vmapple omvm; do
    : >"$1/$p-1.0-1-aarch64.pkg.tar.zst"
  done
  : >"$1/linux-aurora-vmapple-headers-1.0-1-aarch64.pkg.tar.zst"
}
run_setup() {
  set +e
  env -u HOME OMARCHY_MACOS_VM_ROOT="$root" OMARCHY_ESP="$root/boot/efi" OMARCHY_MACOS_VM_SKIP_HW=1 \
    OMARCHY_MACOS_VM_USERS="$stub_bin/users" OMARCHY_MACOS_VM_CREDENTIALS="$stub_bin/credentials" \
    OMARCHY_MACOS_VM_BOOT_DEFAULT="$stub_bin/boot-default" OMARCHY_MACOS_VM_NETWORK_WAIT="${NETWORK_WAIT:-0}" \
    TEST_CALLS="$calls" TEST_INSTALLED="$test_tmp/installed" PATH="$stub_bin:$PATH" \
    bash "$setup" >"$test_tmp/out" 2>&1
  status=$?
  set -e
}

new_root none
run_setup
(( status == 0 )) || fail "no marker exits 0" "$(cat "$test_tmp/out")"
[[ ! -s $calls && ! -e $root/var/lib/omarchy/macos-vm ]] || fail "no marker does nothing" "$(cat "$calls")"
pass "without /etc/omarchy/macos-vm.enabled nothing runs"

new_root esp
printf '{"version":1,"requested_by":"installer"}\n' >"$root/etc/omarchy/macos-vm.enabled"
add_archives "$root/boot/efi/omarchy/macos-vm/repo"
run_setup
(( status == 0 )) || fail "a marker with packages on the ESP succeeds" "$(cat "$test_tmp/out")"
grep -q '^pacman -U --needed --noconfirm .*linux-aurora-vmapple-1.0-1-aarch64.pkg.tar.zst' "$calls" || fail "the ESP packages are installed" "$(cat "$calls")"
grep -Fxq 'pacman -S --needed --noconfirm virt-manager python-gobject gtk4 libadwaita' "$calls" ||
  fail "the ESP path installs virt-manager and GTK4/libadwaita GUI packages" "$(cat "$calls")"
! grep -q 'headers' "$calls" || fail "a headers archive is not taken for the kernel" "$(cat "$calls")"
sync_line=$(grep -n '^pacman -Sy' "$calls" | cut -d: -f1 | head -1)
install_line=$(grep -n '^pacman -U' "$calls" | cut -d: -f1 | head -1)
[[ -n $sync_line ]] && (( sync_line < install_line )) || fail "the sync databases are refreshed before pacman -U" "$(cat "$calls")"
grep -q '^omvm macos-step home=/' "$calls" || fail "omvm runs with HOME set" "$(cat "$calls")"
grep -Fxq 'boot-default enable' "$calls" || fail "setup enables persistent default boot for linux-aurora-vmapple" "$(cat "$calls")"
grep -q '^boot-check --boot-chain pending=1' "$calls" || fail "the boot chain is checked"
grep -q 'systemctl --global enable omarchy-macos-vm-user.service' "$calls" || fail "the user step is enabled"
! grep -q 'systemctl enable .*oneshot-restore' "$calls" || fail "oneshot-restore is never enabled" "$(cat "$calls")"
grep -q '^omvm macos-step' "$calls" || fail "the macOS step is staged"
[[ ! -e $root/etc/libvirt/hooks/qemu ]] || fail "the libvirt hook is left to the omvm package"
grep -q '^package=omvm' "$root/var/lib/omarchy/macos-vm/done" || fail "the done stamp names the packages" "$(cat "$root/var/lib/omarchy/macos-vm/done")"
grep -q 'systemctl disable omarchy-macos-vm-setup.service' "$calls" || fail "the service disables itself"
grep -q '^systemctl start --no-block omarchy-macos-vm-vmxfer.service' "$calls" || fail "the setup looks on VMXFER right away" "$(cat "$calls")"
grep -q '^getent ahosts mirror.example.invalid' "$calls" || fail "the setup checks that the mirror resolves" "$(cat "$calls")"
grep -Fxq 'users kick' "$calls" || fail "the setup starts the per-user steps in running sessions" "$(cat "$calls")"
grep -Fxq 'credentials ' "$calls" || fail "the setup hands the installer's macOS account to the owner" "$(cat "$calls")"
grep -Fxq 'stage=done' "$root/var/lib/omarchy/macos-vm/status" || fail "the status says done"
pass "a marker installs the ESP packages, builds the side-kernel entry, checks the boot chain and stages the macOS step"

: >"$calls"
run_setup
(( status == 0 )) && ! grep -q pacman "$calls" || fail "a second run does nothing" "$(cat "$calls")"
pass "a finished setup does not run again"

new_root fails
: >"$root/etc/omarchy/macos-vm.enabled"
add_archives "$root/boot/efi/omarchy/macos-vm/repo"
TEST_PACMAN_FAIL=1 run_setup
(( status == 75 )) || fail "a failed install fails the unit, to be restarted"
[[ ! -e $root/var/lib/omarchy/macos-vm/done && -s $root/var/lib/omarchy/macos-vm/last-error ]] ||
  fail "a failed install leaves no done stamp, only the error"
pass "a failed install is retried"

# No internet at first boot (Wi-Fi not joined yet): wait, tell the owner, exit 75 to be restarted.
new_root offline
: >"$root/etc/omarchy/macos-vm.enabled"
TEST_OFFLINE=1 run_setup
(( status == 75 )) || fail "offline the setup exits 75 so the unit restarts" "status $status: $(cat "$test_tmp/out")"
! grep -q '^pacman -[SU]' "$calls" || fail "offline pacman is not run" "$(cat "$calls")"
grep -q '^users notify .*waiting for internet' "$calls" || fail "offline the logged-in owner is told" "$(cat "$calls")"
grep -Fxq 'stage=retrying' "$root/var/lib/omarchy/macos-vm/status" && [[ ! -e $root/var/lib/omarchy/macos-vm/done ]] ||
  fail "offline the status says it retries" "$(cat "$root/var/lib/omarchy/macos-vm/status")"
stub curl 'printf 000'
run_setup
(( status == 75 )) || fail "a mirror that resolves but does not answer is not online"
stub curl 'printf 404'
add_archives "$root/boot/efi/omarchy/macos-vm/repo"
run_setup
(( status == 0 )) && [[ -e $root/var/lib/omarchy/macos-vm/done ]] || fail "once online the setup finishes" "$(cat "$test_tmp/out")"
new_root transient
: >"$root/etc/omarchy/macos-vm.enabled"
add_archives "$root/boot/efi/omarchy/macos-vm/repo"
TEST_PACMAN_FAIL=1 run_setup
(( status == 75 )) || fail "a pacman failure (a mirror's 404) is retried"
unit=$package/files/usr/lib/systemd/system/omarchy-macos-vm-setup.service
grep -Fxq 'Restart=on-failure' "$unit" && grep -Fxq 'RestartPreventExitStatus=1' "$unit" && grep -Fxq 'StartLimitIntervalSec=0' "$unit" ||
  fail "the unit restarts after exit 75, not after a hard failure"
hook=$package/files/usr/lib/NetworkManager/dispatcher.d/90-omarchy-macos-vm
bash -n "$hook" && grep -q 'systemctl start --no-block omarchy-macos-vm-setup.service' "$hook" || fail "NetworkManager starts the setup when a link comes up"
"$package/install" "$test_tmp/stage" && [[ -x $test_tmp/stage/usr/lib/NetworkManager/dispatcher.d/90-omarchy-macos-vm ]] ||
  fail "the dispatcher hook is installed executable"
pass "without internet the setup waits, tells the owner, and is restarted (and started by NetworkManager) until it is online"

new_root boot-check
: >"$root/etc/omarchy/macos-vm.enabled"
add_archives "$root/boot/efi/omarchy/macos-vm/repo"
TEST_BOOT_CHECK_FAIL=1 run_setup
(( status == 1 )) && [[ ! -e $root/var/lib/omarchy/macos-vm/done ]] || fail "a failing boot check stops before done"
pass "a failing boot check stops the setup before it is marked done"

new_root repo
printf '{"version":1,"requested_by":"installer","repo":"https://example.invalid/aarch64"}\n' >"$root/etc/omarchy/macos-vm.enabled"
rm -rf "$root/boot/efi/omarchy/macos-vm/repo"
run_setup
grep -Fq 'Server = https://example.invalid/aarch64' "$root/etc/pacman.d/omarchy-macos-vm.conf" || fail "a repository URL is configured" "$(cat "$test_tmp/out")"
grep -Fqx 'Include = /etc/pacman.d/omarchy-macos-vm.conf' "$root/etc/pacman.conf" || fail "pacman.conf includes it"
grep -q '^pacman -S --needed --noconfirm linux-aurora-vmapple qemu-vmapple' "$calls" || fail "packages come from the repository" "$(cat "$calls")"
grep -Fxq 'pacman -S --needed --noconfirm virt-manager python-gobject gtk4 libadwaita' "$calls" ||
  fail "the remote repo path installs virt-manager and GTK4/libadwaita GUI packages" "$(cat "$calls")"
pass "a marker's https repo becomes the omarchy-macos-vm pacman repository"

new_root optional-missing
printf '{"version":1,"requested_by":"installer"}\n' >"$root/etc/omarchy/macos-vm.enabled"
add_archives "$root/boot/efi/omarchy/macos-vm/repo"
stub pacman 'echo "pacman $*" >>"$TEST_CALLS"
case $1 in
  -Q) for p in "${@:2}"; do grep -Fxq "$p" "$TEST_INSTALLED" || exit 1; echo "$p 1-1"; done ;;
  -U) for f in "${@:4}"; do b=${f##*/}; echo "${b%-*-*-*}" >>"$TEST_INSTALLED"; done ;;
  -S) for p in "${@:4}"; do [[ $p == virt-manager ]] && exit 1; done
      for p in "${@:4}"; do echo "$p" >>"$TEST_INSTALLED"; done ;;
esac'
run_setup
(( status == 0 )) && [[ -e $root/var/lib/omarchy/macos-vm/done ]] &&
  grep -Fxq 'python-gobject' "$test_tmp/installed" &&
  grep -Fxq 'gtk4' "$test_tmp/installed" &&
  grep -Fxq 'libadwaita' "$test_tmp/installed" ||
  fail "unavailable optional package must not fail the stack and remaining GUI packages still install" "$(cat "$test_tmp/out"; cat "$test_tmp/installed")"
stub pacman 'echo "pacman $*" >>"$TEST_CALLS"
case $1 in
  -Q) for p in "${@:2}"; do grep -Fxq "$p" "$TEST_INSTALLED" || exit 1; echo "$p 1-1"; done ;;
  -U) [[ -z ${TEST_PACMAN_FAIL:-} ]] || exit 1
      for f in "${@:4}"; do b=${f##*/}; echo "${b%-*-*-*}" >>"$TEST_INSTALLED"; done ;;
  -S) [[ -z ${TEST_PACMAN_FAIL:-} ]] || exit 1
      if [[ -z ${TEST_PACMAN_SKIP:-} ]]; then
        for p in "${@:4}"; do echo "$p" >>"$TEST_INSTALLED"; done
      fi ;;
esac'
pass "unavailable optional package does not fail the VM stack and still installs python-gobject, gtk4, libadwaita"

# The installer already put the restored VM on VMXFER: next steps are one restart.
new_root installer-vm
: >"$root/etc/omarchy/macos-vm.enabled"
add_archives "$root/boot/efi/omarchy/macos-vm/repo"
mkdir -p "$test_tmp/esp-xfer"
: >"$test_tmp/esp-xfer/vmxfer.sha256"; : >"$test_tmp/esp-xfer/tahoe-26.4-25E246-restore.tar.gz"
stub lsblk 'printf "/dev/nvme0n1p3 VMXFER\n"'
OMARCHY_MACOS_VM_VMXFER_DIR=$test_tmp/esp-xfer run_setup
stub lsblk 'exit 0'
next=$root/var/lib/omarchy/macos-vm/next-steps.txt
(( status == 0 )) && grep -q 'restored macOS VM is on VMXFER' "$next" && grep -q 'Restart once' "$next" &&
  grep -Fq '"macOS VM"' "$next" && grep -Fq 'Ctrl+Alt+M' "$next" && grep -Fq 'Ctrl+Alt+Super' "$next" &&
  ! grep -q '^omvm macos-step' "$calls" && ! grep -qi xcode "$next" ||
  fail "with the installer's VM on VMXFER the next steps are a login and one restart" "$(cat "$test_tmp/out" "$next")"
pass "with the installer's VM on VMXFER there is no macOS step, only one restart"

for unit in "$package"/files/usr/lib/systemd/system/*.service; do
  grep -Fq 'ConditionPathExists=/etc/omarchy/macos-vm.enabled' "$unit" || fail "$unit is gated on the marker"
  grep -Fxq 'Environment=HOME=/root' "$unit" || fail "$unit gives omvm a HOME"
done
pass "the system unit is gated on /etc/omarchy/macos-vm.enabled"

user_setup=$package/bin/omarchy-macos-vm-user-setup
user_home=$test_tmp/home
no_gui_path=""
IFS=':' read -r -a path_dirs <<<"$PATH"
for idx in "${!path_dirs[@]}"; do
  dir=${path_dirs[idx]}
  if [[ -x $dir/omvm-gui ]]; then
    clean_dir=$test_tmp/no-gui-bin-$idx
    mkdir -p "$clean_dir"
    for item in "$dir"/*; do
      [[ -e $item && ${item##*/} != omvm-gui ]] && ln -sf "$item" "$clean_dir/${item##*/}"
    done
    dir=$clean_dir
  fi
  no_gui_path+="${no_gui_path:+:}$dir"
done

: >"$calls"
stub omarchy-macos-vm 'exit 0'
stub hyprctl 'echo "hyprctl $*" >>"$TEST_CALLS"'
hypr_fixture=$test_tmp/hypr-macos-vm.lua
cat >"$hypr_fixture" <<'LUA'
hl.bind("CTRL + ALT + M", function() end)
for i = 1, 5 do
  hl.bind("CTRL + ALT + " .. i, function() end)
end
LUA

# Missing bindings.lua & absent omvm-gui: succeeds cleanly without creating bindings.lua or reloading Hyprland.
env -u XDG_STATE_HOME -u XDG_DATA_HOME -u XDG_CONFIG_HOME -u HYPRLAND_INSTANCE_SIGNATURE \
  HOME="$user_home" XDG_RUNTIME_DIR="$test_tmp/no-hypr-run" OMARCHY_MACOS_VM_HYPR_BINDINGS="$hypr_fixture" \
  TEST_CALLS="$calls" PATH="$stub_bin:$no_gui_path" \
  bash "$user_setup" >"$test_tmp/out" 2>&1 || fail "the user step succeeds without bindings.lua or omvm-gui" "$(cat "$test_tmp/out")"
entry=$user_home/.local/share/applications/macos-vm.desktop
grep -Fxq 'Name=macOS' "$entry" && grep -Fxq 'Exec=uwsm app -- omarchy-macos-vm launch' "$entry" ||
  fail "the user step adds the macOS launcher entry" "$(cat "$entry" 2>&1)"
grep -q '^omvm prepare' "$calls" && [[ -s $user_home/.local/state/omarchy-macos-vm/done ]] ||
  fail "the user step prepares omvm" "$(cat "$calls")"
[[ ! -e $user_home/.config/hypr/bindings.lua ]] || fail "bindings.lua must not be created when absent"
! grep -q '^hyprctl reload' "$calls" || fail "hyprctl reload must not run when nothing changed" "$(cat "$calls")"
pass "the user step adds the macOS launcher entry, prepares omvm, and skips absent bindings.lua / omvm-gui"

# Existing bindings.lua (even without trailing newline) + omvm-gui + live Hyprland: wires shortcuts, runs GUI install after prepare, reloads Hyprland, and is idempotent.
gui_home=$test_tmp/home-gui
mkdir -p "$gui_home/.config/hypr" "$gui_home/.config/omvm"
printf 'o.bind("SUPER + X", "Custom", "true")' >"$gui_home/.config/hypr/bindings.lua"
printf 'o.window("^org\\.omarchy\\.demo$", { tag = "+floating-window" })\n' >"$gui_home/.config/hypr/looknfeel.lua"
stub omvm-gui 'echo "omvm-gui $*" >>"$TEST_CALLS"
mkdir -p "${XDG_DATA_HOME:-$HOME/.local/share}/applications"
printf "[Desktop Entry]\nName=macOS VM\n" >"${XDG_DATA_HOME:-$HOME/.local/share}/applications/omvm-gui.desktop"'
: >"$calls"
env -u XDG_STATE_HOME -u XDG_DATA_HOME -u XDG_CONFIG_HOME HOME="$gui_home" \
  HYPRLAND_INSTANCE_SIGNATURE=sig-user-1 OMARCHY_MACOS_VM_HYPR_BINDINGS="$hypr_fixture" \
  TEST_CALLS="$calls" PATH="$stub_bin:$PATH" \
  bash "$user_setup" >"$test_tmp/out" 2>&1 || fail "user step with bindings.lua and omvm-gui succeeds" "$(cat "$test_tmp/out")"
bindings=$gui_home/.config/hypr/bindings.lua
grep -Fxq 'o.bind("SUPER + X", "Custom", "true")' "$bindings" &&
  grep -Fxq -- '-- omarchy-macos-vm: hypr-macos-vm.lua' "$bindings" &&
  grep -Fq 'CTRL + ALT + M' "$bindings" &&
  grep -Fq 'CTRL + ALT + ' "$bindings" ||
  fail "bindings.lua preserves user bindings and appends hypr-macos-vm.lua cleanly" "$(cat "$bindings")"
prepare_line=$(grep -n '^omvm prepare' "$calls" | cut -d: -f1 | head -1)
gui_line=$(grep -n '^omvm-gui --install$' "$calls" | cut -d: -f1 | head -1)
reload_line=$(grep -n '^hyprctl reload$' "$calls" | cut -d: -f1 | head -1)
[[ -n $prepare_line && -n $gui_line && -n $reload_line ]] && (( prepare_line < gui_line && gui_line < reload_line )) ||
  fail "omvm-gui --install runs after omvm prepare and triggers hyprctl reload" "$(cat "$calls")"
grep -Fxq 'Name=macOS VM' "$gui_home/.local/share/applications/omvm-gui.desktop" ||
  fail "omvm-gui --install creates macOS VM desktop entry"
cp "$bindings" "$test_tmp/bindings.after1"
: >"$calls"
env -u XDG_STATE_HOME -u XDG_DATA_HOME -u XDG_CONFIG_HOME HOME="$gui_home" \
  HYPRLAND_INSTANCE_SIGNATURE=sig-user-1 OMARCHY_MACOS_VM_HYPR_BINDINGS="$hypr_fixture" \
  TEST_CALLS="$calls" PATH="$stub_bin:$PATH" \
  bash "$user_setup" >"$test_tmp/out" 2>&1 || fail "re-running user step succeeds" "$(cat "$test_tmp/out")"
cmp -s "$test_tmp/bindings.after1" "$bindings" &&
  (( $(grep -Fc 'hypr-macos-vm.lua' "$bindings") == 1 )) &&
  (( $(grep -Fc 'CTRL + ALT + M' "$bindings") == 1 )) ||
  fail "re-running user step is strictly idempotent for bindings.lua" "$(cat "$bindings")"

# Lowercase/manual CTRL + ALT + M marker prevents duplicate append; socket detection triggers hyprctl reload; failing omvm-gui is non-fatal.
manual_home=$test_tmp/home-manual
mkdir -p "$manual_home/.config/hypr" "$test_tmp/hypr-run/hypr/sig-sock"
printf 'hl.bind("ctrl + alt + m", function() end)\n' >"$manual_home/.config/hypr/bindings.lua"
: >"$test_tmp/hypr-run/hypr/sig-sock/.socket.sock"
stub omvm-gui 'echo "omvm-gui $*" >>"$TEST_CALLS"; exit 1'
: >"$calls"
env -u XDG_STATE_HOME -u XDG_DATA_HOME -u XDG_CONFIG_HOME -u HYPRLAND_INSTANCE_SIGNATURE \
  HOME="$manual_home" XDG_RUNTIME_DIR="$test_tmp/hypr-run" OMARCHY_MACOS_VM_HYPR_BINDINGS="$hypr_fixture" \
  TEST_CALLS="$calls" PATH="$stub_bin:$PATH" \
  bash "$user_setup" >"$test_tmp/out" 2>&1 || fail "failing omvm-gui --install must remain non-fatal" "$(cat "$test_tmp/out")"
! grep -Fq 'hypr-macos-vm.lua' "$manual_home/.config/hypr/bindings.lua" ||
  fail "existing ctrl + alt + m skips appending hypr-macos-vm.lua" "$(cat "$manual_home/.config/hypr/bindings.lua")"
! grep -q '^hyprctl reload$' "$calls" ||
  fail "hyprctl reload must not run when bindings were unchanged and omvm-gui failed" "$(cat "$calls")"
stub omvm-gui 'echo "omvm-gui $*" >>"$TEST_CALLS"'
: >"$calls"
env -u XDG_STATE_HOME -u XDG_DATA_HOME -u XDG_CONFIG_HOME -u HYPRLAND_INSTANCE_SIGNATURE \
  HOME="$manual_home" XDG_RUNTIME_DIR="$test_tmp/hypr-run" OMARCHY_MACOS_VM_HYPR_BINDINGS="$hypr_fixture" \
  TEST_CALLS="$calls" PATH="$stub_bin:$PATH" \
  bash "$user_setup" >"$test_tmp/out" 2>&1 || fail "socket reload user step succeeds" "$(cat "$test_tmp/out")"
grep -Fxq 'hyprctl reload' "$calls" ||
  fail "live Hyprland socket triggers hyprctl reload when omvm-gui --install runs" "$(cat "$calls")"
sib_home=$test_tmp/home-sib
mkdir -p "$sib_home/.config/hypr" "$test_tmp/custom-omvm/bin" "$test_tmp/custom-omvm/share"
cp "$stub_bin/omvm" "$test_tmp/custom-omvm/bin/omvm"
chmod +x "$test_tmp/custom-omvm/bin/omvm"
cp "$hypr_fixture" "$test_tmp/custom-omvm/share/hypr-macos-vm.lua"
printf '%s\n' '-- existing' >"$sib_home/.config/hypr/bindings.lua"
env -u XDG_STATE_HOME -u XDG_DATA_HOME -u XDG_CONFIG_HOME -u OMARCHY_MACOS_VM_HYPR_BINDINGS \
  HOME="$sib_home" OMARCHY_MACOS_VM_HYPR_DEFAULT="$test_tmp/no-default-hypr.lua" \
  TEST_CALLS="$calls" PATH="$test_tmp/custom-omvm/bin:$stub_bin:$no_gui_path" \
  bash "$user_setup" >"$test_tmp/out" 2>&1 || fail "sibling share fallback succeeds" "$(cat "$test_tmp/out")"
grep -Fq 'CTRL + ALT + M' "$sib_home/.config/hypr/bindings.lua" ||
  fail "falls back to omvm sibling ../share/hypr-macos-vm.lua" "$(cat "$sib_home/.config/hypr/bindings.lua")"

def_home=$test_tmp/home-default-wins
mkdir -p "$def_home/.config/hypr"
printf '%s\n' '-- existing' >"$def_home/.config/hypr/bindings.lua"
printf 'hl.bind("CTRL + ALT + M", function() -- default-wins\nend)\n' >"$test_tmp/default-hypr.lua"
env -u XDG_STATE_HOME -u XDG_DATA_HOME -u XDG_CONFIG_HOME -u OMARCHY_MACOS_VM_HYPR_BINDINGS \
  HOME="$def_home" OMARCHY_MACOS_VM_HYPR_DEFAULT="$test_tmp/default-hypr.lua" \
  TEST_CALLS="$calls" PATH="$test_tmp/custom-omvm/bin:$stub_bin:$no_gui_path" \
  bash "$user_setup" >"$test_tmp/out" 2>&1 || fail "default path precedence check succeeds" "$(cat "$test_tmp/out")"
grep -Fq 'default-wins' "$def_home/.config/hypr/bindings.lua" ||
  fail "default path takes precedence over sibling fallback" "$(cat "$def_home/.config/hypr/bindings.lua")"
rm -f "$stub_bin/omvm-gui" "$stub_bin/hyprctl"
pass "omarchy-macos-vm-user-setup wires hypr-macos-vm.lua idempotently, installs omvm-gui non-fatally, and reloads Hyprland when live"

# omarchy-macos-vm-vmxfer: keeps persistent default enabled and tracks VMXFER.
vmxfer=$package/bin/omarchy-macos-vm-vmxfer
xfer=$test_tmp/xfer
mkdir -p "$xfer"
stub findmnt 'exit 0'
run_vmxfer() {
  : >"$calls"
  set +e
  env OMARCHY_MACOS_VM_ROOT="$root" OMARCHY_ESP="$root/boot/efi" OMARCHY_MACOS_VM_VMXFER_DIR="$xfer" PATH="$stub_bin:$PATH" \
    OMARCHY_MACOS_VM_BOOT_DEFAULT="$stub_bin/boot-default" OMARCHY_MACOS_VM_USERS="$stub_bin/users" OMARCHY_MACOS_VM_CREDENTIALS="$stub_bin/credentials" TEST_CALLS="$calls" \
    bash "$vmxfer" >"$test_tmp/out" 2>&1
  status=$?
  set -e
}
new_root vmxfer
stub lsblk 'printf "/dev/nvme0n1p2 \n/dev/nvme0n1p3 VMXFER\n"'
run_vmxfer
(( status == 0 )) && [[ ! -e $root/var/lib/omarchy/macos-vm/vmxfer-ready ]] ||
  fail "an empty VMXFER is not ready" "$(cat "$test_tmp/out")"
grep -Fxq 'boot-default enable' "$calls" || fail "every boot ensures persistent default boot stays enabled" "$(cat "$calls")"
grep -Fxq 'credentials ' "$calls" || fail "every boot retries handing the installer's macOS account over" "$(cat "$calls")"
: >"$xfer/vmxfer.sha256"; : >"$xfer/tahoe-26.4-25E246-restore.tar.gz"
run_vmxfer
grep -q '^device=/dev/nvme0n1p3' "$root/var/lib/omarchy/macos-vm/vmxfer-ready" &&
  grep -Fxq "mount=$xfer" "$root/var/lib/omarchy/macos-vm/vmxfer-ready" ||
  fail "the macOS step's output makes VMXFER ready and names its mount" "$(cat "$test_tmp/out")"
grep -Fxq 'boot-default enable' "$calls" || fail "a ready VMXFER keeps persistent default enabled" "$(cat "$calls")"
grep -Fxq 'users kick' "$calls" || fail "a ready VMXFER starts the import in running sessions" "$(cat "$calls")"
stub lsblk 'printf "/dev/nvme0n1p2 \n"'
run_vmxfer
(( status == 0 )) && [[ ! -e $root/var/lib/omarchy/macos-vm/vmxfer-ready ]] || fail "no VMXFER clears the stamp"
grep -Fq 'ConditionPathExists=/var/lib/omarchy/macos-vm/done' "$package/files/usr/lib/systemd/system/omarchy-macos-vm-vmxfer.service" &&
  grep -Fxq 'enable omarchy-macos-vm-vmxfer.service' "$package/files/usr/lib/systemd/system-preset/80-omarchy-macos-vm.preset" ||
  fail "the VMXFER check runs at boot once the stack is installed"
pass "omarchy-macos-vm-vmxfer keeps persistent default enabled and marks VMXFER ready only when the macOS step's VM is on it"

# omarchy-macos-vm-login: at login, finish the VM in a terminal once it can be.
login=$package/bin/omarchy-macos-vm-login
lstate=$test_tmp/lstate
limages=$test_tmp/limages
kvm=$test_tmp/kvm-param
ldefault=$test_tmp/default-side-kernel
stub omvm 'echo "omvm $*" >>"$TEST_CALLS"; [[ $1 != mode || -n ${TEST_VM:-} ]]'
stub omarchy-notification-send 'echo "notify $*" >>"$TEST_CALLS"'
stub omarchy-launch-floating-terminal-with-presentation 'echo "terminal $*" >>"$TEST_CALLS"'
run_login() {
  : >"$calls"
  set +e
  env -u XDG_STATE_HOME -u XDG_DATA_HOME HOME="$user_home" TEST_CALLS="$calls" PATH="$stub_bin:$PATH" \
    OMARCHY_MAC_DEFAULT_SIDE_KERNEL="$ldefault" \
    OMARCHY_MACOS_VM_STATE="$lstate" OMARCHY_MACOS_VM_MARKER="$test_tmp/no-marker" \
    OMARCHY_MACOS_VM_APPLE_SEP_CONF="$test_tmp/no-sep-conf" \
    OMARCHY_MACOS_VM_APPLE_TEMPLATE="$test_tmp/no-apple-template" \
    OMVM_APPLE_QEMU="$test_tmp/no-apple-qemu" \
    OMVM_IMAGES="$limages" OMARCHY_MACOS_VM_KVM_PARAM="$kvm" \
    OMARCHY_MACOS_VM_NOTIFY_WAIT=0 bash "$login" >"$test_tmp/out" 2>&1
  status=$?
  set -e
}
rm -rf "$lstate" "$limages" "$kvm" "$ldefault" "$user_home/.local/state/omarchy-macos-vm/vm-created"
mkdir -p "$lstate"
run_login
(( status == 0 )) && ! grep -q '^\(notify\|terminal\)' "$calls" || fail "before the macOS step login does nothing" "$(cat "$calls")"
touch "$lstate/vmxfer-ready"
run_login
grep -q "^systemd-run --user --unit=omarchy-macos-vm-creating .*SuccessExitStatus=2 $stub_bin/omarchy-macos-vm create --auto" "$calls" &&
  grep -q "^notify Creating the macOS VM .*--exec omarchy-launch-floating-terminal-with-presentation 'omarchy-macos-vm progress'" "$calls" &&
  ! grep -q 'progress-view' "$calls" ||
  fail "with the VM on VMXFER login runs omarchy-macos-vm create --auto in the background" "$(cat "$calls")"
WAYLAND_DISPLAY=wayland-1 HYPRLAND_INSTANCE_SIGNATURE=sig-test-1 run_login
grep -q '^systemd-run --user --unit=omarchy-macos-vm-creating .*--setenv=WAYLAND_DISPLAY=wayland-1 --setenv=HYPRLAND_INSTANCE_SIGNATURE=sig-test-1 .*SuccessExitStatus=2' "$calls" &&
  grep -q '^systemd-run --user --unit=omarchy-macos-vm-progress-view .*omarchy-launch-floating-terminal-with-presentation omarchy-macos-vm progress' "$calls" ||
  fail "in a graphical session login forwards Wayland/Hyprland env and opens the progress view in a floating terminal" "$(cat "$calls")"
TEST_ACTIVE=1 run_login
! grep -q '^systemd-run' "$calls" || fail "a create already running is not started twice" "$(cat "$calls")"
mkdir -p "$limages/b-restore"; touch "$limages/b-restore/.ingested"
run_login
grep -q '^notify .*restart to finish Boot linux-aurora-vmapple from the Limine menu' "$calls" && ! grep -q '^systemd-run' "$calls" ||
  fail "imported on the stock kernel without default-side-kernel login asks for the Limine menu" "$(cat "$calls")"
printf 'linux-aurora-vmapple\n' >"$ldefault"
run_login
grep -q '^notify .*restart to finish Restart once: Omarchy starts linux-aurora-vmapple by default' "$calls" ||
  fail "with persistent default enabled login asks only for a restart" "$(cat "$calls")"
touch "$kvm"
run_login
grep -q '^systemd-run .*create --auto' "$calls" || fail "on the side kernel login finishes the VM" "$(cat "$calls")"
TEST_VM=1 run_login
(( status == 1 )) && [[ ! -e $user_home/.local/state/omarchy-macos-vm/vm-created ]] ||
  fail "an existing VM without readiness evidence must not get a completion marker" "$(cat "$calls")"
login_state=$user_home/.local/state/omarchy-macos-vm
mkdir -p "$login_state"
printf 'stage=ready\n' >"$login_state/progress"
for stage in stack credentials ingest kernel setup virt launcher; do printf '%s=ok\n' "$stage"; done >"$login_state/stages"
printf 'verified\n' >"$login_state/vm-created"
TEST_VM=1 run_login
(( status == 0 )) && ! grep -q '^systemd-run' "$calls" ||
  fail "a verified VM needs no further login setup" "$(cat "$calls")"
unit=$package/files/usr/lib/systemd/user/omarchy-macos-vm-create.service
grep -Fq 'ConditionPathExists=!%h/.local/state/omarchy-macos-vm/vm-created' "$unit" && grep -Fxq 'WantedBy=graphical-session.target' "$unit" ||
  fail "the login unit runs at graphical login until the VM is created"
path_unit=$package/files/usr/lib/systemd/user/omarchy-macos-vm-create.path
grep -Fxq 'PathChanged=/var/lib/omarchy/macos-vm/vmxfer-ready' "$path_unit" && grep -Fxq 'PathChanged=/var/lib/omarchy/macos-vm/done' "$path_unit" &&
  grep -Fxq 'Unit=omarchy-macos-vm-create.service' "$path_unit" && ! grep -q '^PathExists' "$path_unit" ||
  fail "during a session the login step runs when the system side becomes ready"
grep -q 'global enable .*omarchy-macos-vm-create.path' "$setup" || fail "the path unit is enabled for every user"
pass "omarchy-macos-vm-login finishes the VM in the background at login, asking only for one restart"

# omarchy-macos-vm-users: root reaches the sessions running now.
users_helper=$package/bin/omarchy-macos-vm-users
stub loginctl 'printf "1000 alice no active\n42 daemon no active\n"'
stub id 'echo alice'
stub timeout 'shift; "$@"'
: >"$calls"
env PATH="$stub_bin:$PATH" TEST_CALLS="$calls" TEST_ACTIVE=1 bash "$users_helper" kick >"$test_tmp/out" 2>&1 || fail "kick succeeds" "$(cat "$test_tmp/out")"
grep -Fxq 'systemctl --user -M alice@ daemon-reload' "$calls" &&
  grep -Fxq 'systemctl --user -M alice@ start --no-block omarchy-macos-vm-user.service omarchy-macos-vm-create.path omarchy-macos-vm-create.service' "$calls" ||
  fail "kick reloads and starts the per-user steps in each running session" "$(cat "$calls")"
! grep -q 'daemon@\|42' "$calls" || fail "system users are skipped" "$(cat "$calls")"
: >"$calls"
env PATH="$stub_bin:$PATH" TEST_CALLS="$calls" TEST_ACTIVE=1 bash "$users_helper" notify "macOS VM: waiting for internet" "Connect" >/dev/null 2>&1
grep -q '^systemd-run --user -M alice@ .*notify macOS VM: waiting for internet Connect' "$calls" || fail "notify reaches each session" "$(cat "$calls")"
pass "omarchy-macos-vm-users kicks and notifies the users logged in now"
