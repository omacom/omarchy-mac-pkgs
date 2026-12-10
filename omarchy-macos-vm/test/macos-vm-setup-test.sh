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
# Online unless a test says otherwise: the mirrors resolve and answer.
# TEST_ACTIVE_REPOS joins core in the configuration, TEST_SIGLEVEL is every
# repository's effective SigLevel, and a call whose arguments hold TEST_CONF_FAIL fails.
stub pacman-conf 'if [[ -n ${TEST_CONF_FAIL:-} && $* == *"$TEST_CONF_FAIL"* ]]; then exit 1
elif [[ $1 == --config && $3 == --repo-list ]]; then
  while read -r file; do sed -n "s/^\[\(.*\)\]$/\1/p" "$file"; done < <(sed -n "s/^Include = //p" "$2")
elif [[ $1 == --repo-list ]]; then printf "%s\n" core ${TEST_ACTIVE_REPOS:-}
elif [[ $3 == SigLevel ]]; then printf "%s\n" ${TEST_SIGLEVEL-PackageRequired PackageTrustedOnly DatabaseOptional DatabaseTrustedOnly}
else echo "https://mirror.example.invalid/aarch64/core"; fi'
stub getent 'echo "getent $*" >>"$TEST_CALLS"; [[ -z ${TEST_OFFLINE:-} ]]'
stub curl 'printf 404'
stub users 'echo "users $*" >>"$TEST_CALLS"'
stub credentials 'echo "credentials $*" >>"$TEST_CALLS"'

new_root() {
  root=$test_tmp/root-$1
  mkdir -p "$root/etc/omarchy" "$root/var/lib/pacman" "$root/boot/efi/omarchy/macos-vm/repo"
  : >"$test_tmp/installed"
  : >"$calls"
  printf '[options]\n' >"$root/etc/pacman.conf"
}
add_archives() {
  local p
  for p in qemu-vmapple mesa-honeykrisp-vmapple omvm; do
    : >"$1/$p-1.0-1-aarch64.pkg.tar.zst"
  done
  : >"$1/linux-aurora-1.0-1-aarch64.pkg.tar.zst"
  : >"$1/linux-aurora-headers-1.0-1-aarch64.pkg.tar.zst"
  : >"$1/omvm-debug-1.0-1-aarch64.pkg.tar.zst"
}
# Arguments are NAME=value assignments; NOTIFY_SOCKET is set only when a test says so.
run_setup() {
  set +e
  env -u HOME -u NOTIFY_SOCKET OMARCHY_MACOS_VM_ROOT="$root" OMARCHY_ESP="$root/boot/efi" OMARCHY_MACOS_VM_SKIP_HW=1 \
    OMARCHY_MACOS_VM_USERS="$stub_bin/users" OMARCHY_MACOS_VM_CREDENTIALS="$stub_bin/credentials" \
    OMARCHY_MACOS_VM_NETWORK_WAIT="${NETWORK_WAIT:-0}" OMARCHY_MACOS_VM_KVM_PARAM="$test_tmp/kvm-setup/emulate_nisv_ldst" \
    TEST_CALLS="$calls" TEST_INSTALLED="$test_tmp/installed" PATH="$stub_bin:$PATH" \
    "$@" bash "$setup" >"$test_tmp/out" 2>&1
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
grep -q '^pacman -U --needed --noconfirm .*qemu-vmapple-1.0-1-aarch64.pkg.tar.zst.*mesa-honeykrisp-vmapple-1.0-1-aarch64.pkg.tar.zst.*omvm-1.0-1-aarch64.pkg.tar.zst' "$calls" ||
  fail "the 3 VM stack ESP packages are installed" "$(cat "$calls")"
grep -Fxq 'pacman -S --needed --noconfirm virt-manager python-gobject gtk4 libadwaita usbutils' "$calls" ||
  fail "the ESP path installs virt-manager, GTK4/libadwaita GUI, and usbutils packages" "$(cat "$calls")"
! grep -qE 'linux-aurora|boot-default|headers|debug' "$calls" ||
  fail "linux-aurora-vmapple, boot-default, headers, and debug archives are not installed or invoked" "$(cat "$calls")"
sync_line=$(grep -n '^pacman -Sy' "$calls" | cut -d: -f1 | head -1)
install_line=$(grep -n '^pacman -U' "$calls" | cut -d: -f1 | head -1)
[[ -n $sync_line ]] && (( sync_line < install_line )) || fail "the sync databases are refreshed before pacman -U" "$(cat "$calls")"
grep -q '^omvm macos-step home=/' "$calls" || fail "omvm runs with HOME set" "$(cat "$calls")"
grep -q 'systemctl --global enable omarchy-macos-vm-user.service' "$calls" || fail "the user step is enabled"
! grep -q 'systemctl enable .*oneshot-restore' "$calls" || fail "oneshot-restore is never enabled" "$(cat "$calls")"
grep -q '^omvm macos-step' "$calls" || fail "the macOS step is staged"
[[ ! -e $root/etc/libvirt/hooks/qemu ]] || fail "the libvirt hook is left to the omvm package"
grep -q '^package=omvm' "$root/var/lib/omarchy/macos-vm/done" &&
  ! grep -q 'linux-aurora-vmapple' "$root/var/lib/omarchy/macos-vm/done" ||
  fail "the done stamp names the 3 stack packages without linux-aurora-vmapple" "$(cat "$root/var/lib/omarchy/macos-vm/done")"
grep -q 'systemctl disable omarchy-macos-vm-setup.service' "$calls" || fail "the service disables itself"
grep -q '^systemctl start --no-block omarchy-macos-vm-vmxfer.service' "$calls" || fail "the setup looks on VMXFER right away" "$(cat "$calls")"
grep -q '^getent ahosts mirror.example.invalid' "$calls" || fail "the setup checks that the mirror resolves" "$(cat "$calls")"
grep -Fxq 'users kick' "$calls" || fail "the setup starts the per-user steps in running sessions" "$(cat "$calls")"
grep -Fxq 'credentials ' "$calls" || fail "the setup hands the installer's macOS account to the owner" "$(cat "$calls")"
grep -Fxq 'stage=done' "$root/var/lib/omarchy/macos-vm/status" || fail "the status says done"
apply_line=$(grep -n '^omvm kvm-params apply' "$calls" | cut -d: -f1 | head -1)
step_line=$(grep -n '^omvm macos-step' "$calls" | cut -d: -f1 | head -1)
[[ -n $apply_line ]] && (( apply_line < step_line )) || fail "host setup puts the KVM switches on the kernel command line" "$(cat "$calls")"
head -1 "$root/var/lib/omarchy/macos-vm/next-steps.txt" | grep -q '^Restart Omarchy once first: .*kvm.emulate_nisv_ldst=1 kvm.apple_pauth=1' ||
  fail "with the switches not yet on, the first next step is a restart" "$(cat "$root/var/lib/omarchy/macos-vm/next-steps.txt")"
pass "a marker installs the 3 VM ESP packages without linux-aurora-vmapple or boot-default and stages the macOS step"

: >"$calls"
run_setup
(( status == 0 )) && ! grep -q pacman "$calls" || fail "a second run does nothing" "$(cat "$calls")"
pass "a finished setup does not run again"

new_root kvm-on
: >"$root/etc/omarchy/macos-vm.enabled"
add_archives "$root/boot/efi/omarchy/macos-vm/repo"
mkdir -p "$test_tmp/kvm-setup"; printf 'Y\n' >"$test_tmp/kvm-setup/emulate_nisv_ldst"; printf 'Y\n' >"$test_tmp/kvm-setup/apple_pauth"
run_setup
(( status == 0 )) && ! grep -q '^Restart' "$root/var/lib/omarchy/macos-vm/next-steps.txt" ||
  fail "with both switches already on no restart is asked for" "$(cat "$root/var/lib/omarchy/macos-vm/next-steps.txt")"
rm -rf "$test_tmp/kvm-setup"
pass "a kernel already running with both KVM switches needs no restart"

new_root kvm-apply-fails
: >"$root/etc/omarchy/macos-vm.enabled"
add_archives "$root/boot/efi/omarchy/macos-vm/repo"
stub omvm 'echo "omvm $* home=${HOME:-}" >>"$TEST_CALLS"; [[ $1 != kvm-params ]] || exit 1; echo "The one-time macOS step"'
run_setup
(( status == 1 )) && [[ ! -e $root/var/lib/omarchy/macos-vm/done ]] && grep -q 'kvm-params apply' "$root/var/lib/omarchy/macos-vm/last-error" ||
  fail "a failed kvm-params apply fails host setup and leaves no done stamp" "status $status: $(cat "$test_tmp/out")"
stub omvm 'echo "omvm $* home=${HOME:-}" >>"$TEST_CALLS"; echo "The one-time macOS step"'
pass "a kernel command line that cannot be changed fails the setup"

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
grep -Fxq 'Restart=no' "$unit" && grep -Fxq 'RestartForceExitStatus=75' "$unit" && grep -Fxq 'StartLimitIntervalSec=0' "$unit" &&
  ! grep -Eq '^(Restart=on-failure|RestartPreventExitStatus=)' "$unit" ||
  fail "the unit restarts only after exit 75, not after a hard failure, timeout or signal"
# systemd refuses RestartForceExitStatus= on Type=oneshot; the start must still block until setup succeeded.
grep -Fxq 'Type=notify' "$unit" && grep -Fxq 'NotifyAccess=main' "$unit" &&
  [[ $(grep '^ExecStart=' "$unit") == 'ExecStart=/usr/lib/omarchy-macos-vm/omarchy-macos-vm-setup' ]] &&
  ! { grep -Fxq 'Type=oneshot' "$unit" && grep -q '^RestartForceExitStatus=' "$unit"; } ||
  fail "the unit is Type=notify with NotifyAccess=main and ExecStart the setup itself, never oneshot with RestartForceExitStatus" "$(cat "$unit")"
hook=$package/files/usr/lib/NetworkManager/dispatcher.d/90-omarchy-macos-vm
bash -n "$hook" && grep -q 'systemctl start --no-block omarchy-macos-vm-setup.service' "$hook" || fail "NetworkManager starts the setup when a link comes up"
"$package/install" "$test_tmp/stage" && [[ -x $test_tmp/stage/usr/lib/NetworkManager/dispatcher.d/90-omarchy-macos-vm ]] ||
  fail "the dispatcher hook is installed executable"
pass "without internet the setup waits, tells the owner, and is restarted (and started by NetworkManager) until it is online"

# Under the unit the setup's own PID sends READY once, after the done stamp, and only on success.
notified=$test_tmp/notified
stub systemd-notify 'printf "%s done=%s\n" "$*" "$([[ -e $TEST_DONE ]] && echo yes || echo no)" >>"$TEST_NOTIFIED"'
notify_env=(NOTIFY_SOCKET=/run/test-notify TEST_NOTIFIED="$notified")
new_root notify-ok
: >"$root/etc/omarchy/macos-vm.enabled"
add_archives "$root/boot/efi/omarchy/macos-vm/repo"
: >"$notified"
run_setup "${notify_env[@]}" TEST_DONE="$root/var/lib/omarchy/macos-vm/done"
(( status == 0 )) && [[ $(cat "$notified") == '--ready done=yes' ]] ||
  fail "a successful setup sends READY exactly once, after the done stamp" "status $status: $(cat "$notified" "$test_tmp/out")"
: >"$notified"
run_setup "${notify_env[@]}" TEST_DONE="$root/var/lib/omarchy/macos-vm/done"
(( status == 0 )) && [[ $(cat "$notified") == '--ready done=yes' ]] || fail "an already finished setup sends READY once" "status $status: $(cat "$notified")"
new_root notify-transient
: >"$root/etc/omarchy/macos-vm.enabled"
add_archives "$root/boot/efi/omarchy/macos-vm/repo"
: >"$notified"
TEST_PACMAN_FAIL=1 run_setup "${notify_env[@]}" TEST_DONE="$root/var/lib/omarchy/macos-vm/done"
(( status == 75 )) && [[ ! -s $notified ]] || fail "exit 75 sends no READY and keeps its status" "status $status: $(cat "$notified")"
new_root notify-hard
: >"$root/etc/omarchy/macos-vm.enabled"
add_archives "$root/boot/efi/omarchy/macos-vm/repo"
stub omvm 'echo "omvm $* home=${HOME:-}" >>"$TEST_CALLS"; [[ $1 != kvm-params ]] || exit 1; echo "The one-time macOS step"'
: >"$notified"
run_setup "${notify_env[@]}" TEST_DONE="$root/var/lib/omarchy/macos-vm/done"
stub omvm 'echo "omvm $* home=${HOME:-}" >>"$TEST_CALLS"; echo "The one-time macOS step"'
(( status == 1 )) && [[ ! -s $notified ]] || fail "exit 1 sends no READY and keeps its status" "status $status: $(cat "$notified")"
: >"$notified"
run_setup TEST_NOTIFIED="$notified"
[[ ! -s $notified ]] || fail "without NOTIFY_SOCKET the setup never calls systemd-notify"
rm -f "$stub_bin/systemd-notify"
if command -v systemd-analyze >/dev/null; then
  # A minimal sysinit.target lets the verifier load the unit's default dependencies.
  printf '[Unit]\nDescription=Test sysinit target\nDefaultDependencies=no\n' >"$test_tmp/stage/usr/lib/systemd/system/sysinit.target"
  systemd-analyze verify --root="$test_tmp/stage" --man=no omarchy-macos-vm-setup.service >"$test_tmp/verify" 2>&1 ||
    fail "systemd-analyze verify accepts the staged setup unit" "$(cat "$test_tmp/verify")"
  pass "systemd-analyze verify accepts the staged setup unit"
else
  printf 'ok - systemd-analyze verify of the setup unit # SKIP no systemd-analyze\n'
fi
pass "the setup unit's start completes only when the setup succeeded: READY once on success, none on exit 75 or 1"

new_root repo
printf '{"version":1,"requested_by":"installer","repo":"https://example.invalid/aarch64"}\n' >"$root/etc/omarchy/macos-vm.enabled"
rm -rf "$root/boot/efi/omarchy/macos-vm/repo"
run_setup
(( status == 0 )) && grep -q '^package=omvm' "$root/var/lib/omarchy/macos-vm/done" &&
  grep -Fxq 'stage=done' "$root/var/lib/omarchy/macos-vm/status" && grep -Fxq omvm "$test_tmp/installed" ||
  fail "the setup from a marker's https repo finishes with the stack installed" "status $status: $(cat "$test_tmp/out")"
grep -Fq 'Server = https://example.invalid/aarch64' "$root/etc/pacman.d/omarchy-macos-vm.conf" || fail "a repository URL is configured" "$(cat "$test_tmp/out")"
grep -Fqx 'Include = /etc/pacman.d/omarchy-macos-vm.conf' "$root/etc/pacman.conf" || fail "pacman.conf includes it"
grep -q '^pacman -S --needed --noconfirm qemu-vmapple mesa-honeykrisp-vmapple omvm$' "$calls" &&
  ! grep -q 'linux-aurora-vmapple' "$calls" ||
  fail "the 3 VM packages come from the repository without linux-aurora-vmapple" "$(cat "$calls")"
grep -Fxq 'pacman -S --needed --noconfirm virt-manager python-gobject gtk4 libadwaita usbutils' "$calls" ||
  fail "the remote repo path installs virt-manager, GTK4/libadwaita GUI, and usbutils packages" "$(cat "$calls")"
pass "a marker's https repo becomes the omarchy-macos-vm pacman repository"

repository_header="# Written by omarchy-macos-vm-setup from the marker's repo; it is rewritten, not edited."
expected_repository() {
  printf '%s\n[omarchy-macos-vm]\nSigLevel = Required DatabaseOptional TrustedOnly\nServer = %s\n' "$repository_header" "$1"
}
[[ $(cat "$root/etc/pacman.d/omarchy-macos-vm.conf") == "$(expected_repository https://example.invalid/aarch64)" ]] ||
  fail "the repository requires trusted signatures for packages" "$(cat "$root/etc/pacman.d/omarchy-macos-vm.conf")"
! grep -qE 'TrustAll|Optional TrustAll|Never' "$root/etc/pacman.d/omarchy-macos-vm.conf" ||
  fail "the repository is never TrustAll, Optional or Never"
[[ $(stat -c %a "$root/etc/pacman.d/omarchy-macos-vm.conf" 2>/dev/null || stat -f %Lp "$root/etc/pacman.d/omarchy-macos-vm.conf") == 644 ]] ||
  fail "the repository file is world-readable and owner-writable only"
! compgen -G "$root/etc/pacman.d/.omarchy-macos-vm.conf.*" >/dev/null || fail "no temporary repository file is left"
pass "the marker's https repo requires package signatures from the host keyring, trusted only"

new_root repo-malformed
printf '{"version":1,"requested_by":"installer","repo":"https://exa mple.invalid/x"}\n' >"$root/etc/omarchy/macos-vm.enabled"
rm -rf "$root/boot/efi/omarchy/macos-vm/repo"
run_setup
(( status == 1 )) && ! grep -q '^pacman -S' "$calls" && [[ ! -e $root/etc/pacman.d/omarchy-macos-vm.conf ]] &&
  [[ ! -e $root/var/lib/omarchy/macos-vm/done ]] && grep -q 'is not an https:// URL' "$root/var/lib/omarchy/macos-vm/last-error" ||
  fail "a malformed repo URL is rejected before pacman runs" "status $status: $(cat "$test_tmp/out"; cat "$calls")"
pass "a marker's repo with a space in its URL fails the setup without configuring or installing anything"

# A permissive [options] does not leak in: TrustedOnly is spelled out, and a
# second run leaves the file as it is.
new_root repo-global-trustall
printf '[options]\nSigLevel = Optional TrustAll\n' >"$root/etc/pacman.conf"
printf '{"version":1,"requested_by":"installer","repo":"https://example.invalid/aarch64"}\n' >"$root/etc/omarchy/macos-vm.enabled"
rm -rf "$root/boot/efi/omarchy/macos-vm/repo"
mkdir -p "$root/etc/pacman.d"
expected_repository https://example.invalid/aarch64 >"$root/etc/pacman.d/omarchy-macos-vm.conf"
run_setup
(( status == 0 )) && grep -Fxq 'SigLevel = Required DatabaseOptional TrustedOnly' "$root/etc/pacman.d/omarchy-macos-vm.conf" &&
  [[ $(grep -c '^Include = /etc/pacman.d/omarchy-macos-vm.conf$' "$root/etc/pacman.conf") == 1 ]] ||
  fail "a current repository file is kept and the include is added once" "$(cat "$test_tmp/out")"
! grep -q 'now requires signatures' "$test_tmp/out" || fail "a current repository file is not rewritten" "$(cat "$test_tmp/out")"
pass "the repository's TrustedOnly overrides a TrustAll in [options], and a current file is not rewritten"

# An earlier setup wrote Optional TrustAll: the next online install, or any later
# run with the stack installed, rewrites that file and nothing else.
for scenario in online installed other-url; do
  new_root "stale-$scenario"
  printf '{"version":1,"requested_by":"installer","repo":"https://example.invalid/aarch64"}\n' >"$root/etc/omarchy/macos-vm.enabled"
  rm -rf "$root/boot/efi/omarchy/macos-vm/repo"
  mkdir -p "$root/etc/pacman.d"
  stale_url=https://example.invalid/aarch64
  [[ $scenario != other-url ]] || stale_url=https://old.example.invalid/repo/aarch64
  printf '[omarchy-macos-vm]\nSigLevel = Optional TrustAll\nServer = %s\n' "$stale_url" >"$root/etc/pacman.d/omarchy-macos-vm.conf"
  printf '\nInclude = /etc/pacman.d/omarchy-macos-vm.conf\n' >>"$root/etc/pacman.conf"
  [[ $scenario != installed ]] || printf '%s\n' qemu-vmapple mesa-honeykrisp-vmapple omvm >"$test_tmp/installed"
  run_setup
  (( status == 0 )) || fail "a stale generated repository file ($scenario) does not stop the setup" "$(cat "$test_tmp/out")"
  if [[ $scenario == installed ]]; then
    [[ $(cat "$root/etc/pacman.d/omarchy-macos-vm.conf") == "$(expected_repository "$stale_url")" ]] &&
      ! grep -q '^pacman -S' "$calls" ||
      fail "with the stack installed the stale file is still repaired, keeping its server" "$(cat "$root/etc/pacman.d/omarchy-macos-vm.conf"; cat "$calls")"
  else
    [[ $(cat "$root/etc/pacman.d/omarchy-macos-vm.conf") == "$(expected_repository https://example.invalid/aarch64)" ]] ||
      fail "the stale file ($scenario) is replaced before pacman syncs" "$(cat "$root/etc/pacman.d/omarchy-macos-vm.conf")"
  fi
  [[ $(grep -c '^Include = /etc/pacman.d/omarchy-macos-vm.conf$' "$root/etc/pacman.conf") == 1 ]] ||
    fail "the include stays single ($scenario)" "$(cat "$root/etc/pacman.conf")"
done
pass "an Optional TrustAll file an earlier setup wrote is rewritten to the trusted policy on the next run"

# The ESP archives path syncs too: a stale generated file is repaired first.
new_root stale-esp
printf '{"version":1,"requested_by":"installer"}\n' >"$root/etc/omarchy/macos-vm.enabled"
add_archives "$root/boot/efi/omarchy/macos-vm/repo"
mkdir -p "$root/etc/pacman.d"
printf '[omarchy-macos-vm]\nSigLevel = Optional TrustAll\nServer = https://example.invalid/aarch64\n' >"$root/etc/pacman.d/omarchy-macos-vm.conf"
run_setup
(( status == 0 )) && grep -q '^pacman -U --needed --noconfirm .*omvm-1.0-1-aarch64.pkg.tar.zst' "$calls" &&
  [[ $(cat "$root/etc/pacman.d/omarchy-macos-vm.conf") == "$(expected_repository https://example.invalid/aarch64)" ]] ||
  fail "the local archives still install, after the stale file is repaired" "$(cat "$test_tmp/out"; cat "$calls")"
pass "the local archive path still installs, and repairs a stale generated repository file first"

# A file this setup did not write is the owner's: a marker's repo is never
# written over it, whether pacman uses it or not.
owner_files=(
  $'[omarchy-macos-vm]\nSigLevel = Optional TrustAll\nServer = https://example.invalid/aarch64\nServer = https://mirror.example.invalid/aarch64'
  $'[omarchy-macos-vm]\nSigLevel = Never\nServer = https://example.invalid/aarch64'
  $'[omarchy-macos-vm]\nSigLevel = Required\nServer = file:///home/owner/omarchy-macos-vm-repo/$arch'
  "$(expected_repository https://example.invalid/aarch64 | sed 's/TrustedOnly/TrustAll/')"
)
for index in "${!owner_files[@]}"; do
  for active in '' omarchy-macos-vm; do
    new_root "owner-$index-${active:-inactive}"
    printf '{"version":1,"requested_by":"installer","repo":"https://example.invalid/aarch64"}\n' >"$root/etc/omarchy/macos-vm.enabled"
    rm -rf "$root/boot/efi/omarchy/macos-vm/repo"
    mkdir -p "$root/etc/pacman.d"
    printf '%s\n' "${owner_files[index]}" >"$root/etc/pacman.d/omarchy-macos-vm.conf"
    TEST_ACTIVE_REPOS=$active TEST_CONF_FAIL=--config run_setup
    (( status == 1 )) && [[ ! -e $root/var/lib/omarchy/macos-vm/done ]] &&
      [[ $(cat "$root/etc/pacman.d/omarchy-macos-vm.conf") == "${owner_files[index]}" ]] &&
      ! grep -qE '^pacman -(Sy|S |U)' "$calls" &&
      grep -Fxq "$root/etc/pacman.d/omarchy-macos-vm.conf was not written by this setup, so the marker's repo is not written over it; move it aside" "$root/var/lib/omarchy/macos-vm/last-error" ||
      fail "a marker's repo never replaces an owner's repository file ($index, ${active:-inactive})" "status $status: $(cat "$test_tmp/out"; cat "$calls")"
  done
done
pass "a marker's repo is never written over an owner's repository file, without asking pacman-conf"

# Installing from local archives or the configured repositories, an owner's file
# is fine when pacman does not use it or takes only trusted signatures through it.
insecure_error=" was not written by this setup and pacman may use it without trusted package signatures; check its SigLevel, then remove it or move it aside"
owner_cases=(
  'inactive|0||PackageOptional PackageTrustAll DatabaseOptional DatabaseTrustAll|'
  'secure-active|0|omarchy-macos-vm||'
  'insecure-active|1|omarchy-macos-vm|PackageOptional PackageTrustAll DatabaseOptional DatabaseTrustAll|'
  'inherited-trustall|1|omarchy-macos-vm|PackageRequired PackageTrustAll DatabaseOptional DatabaseTrustAll|'
  'no-trust-level|1|omarchy-macos-vm|PackageRequired DatabaseOptional|'
  'unknown-siglevel|1|omarchy-macos-vm|PackageRequired PackageTrustedOnly SigLevel=Never|'
  'empty-siglevel|1|omarchy-macos-vm|-|'
  'failed-siglevel|1|omarchy-macos-vm||SigLevel'
  'failed-defined-repos|1|||--config'
)
for owner_case in "${owner_cases[@]}"; do
  IFS='|' read -r name expected active level conf_fail <<<"$owner_case"
  for path in esp sync; do
    new_root "owner-$name-$path"
    printf '{"version":1,"requested_by":"installer"}\n' >"$root/etc/omarchy/macos-vm.enabled"
    if [[ $path == esp ]]; then
      add_archives "$root/boot/efi/omarchy/macos-vm/repo"
    else
      rm -rf "$root/boot/efi/omarchy/macos-vm/repo"
    fi
    mkdir -p "$root/etc/pacman.d"
    printf '%s\n' "${owner_files[0]}" >"$root/etc/pacman.d/omarchy-macos-vm.conf"
    if [[ -z $level ]]; then
      TEST_ACTIVE_REPOS=$active TEST_CONF_FAIL=$conf_fail run_setup
    else
      siglevel=$level
      [[ $siglevel != '-' ]] || siglevel=''
      TEST_ACTIVE_REPOS=$active TEST_CONF_FAIL=$conf_fail TEST_SIGLEVEL=$siglevel run_setup
    fi
    [[ $(cat "$root/etc/pacman.d/omarchy-macos-vm.conf") == "${owner_files[0]}" ]] ||
      fail "an owner's repository file ($name, $path) is never changed" "$(cat "$root/etc/pacman.d/omarchy-macos-vm.conf")"
    if (( expected == 0 )); then
      (( status == 0 )) && [[ -e $root/var/lib/omarchy/macos-vm/done ]] && grep -qE '^pacman -(U|S --needed --noconfirm qemu-vmapple)' "$calls" ||
        fail "an owner's repository file ($name, $path) does not stop the install" "status $status: $(cat "$test_tmp/out"; cat "$calls")"
    else
      (( status == 1 )) && [[ ! -e $root/var/lib/omarchy/macos-vm/done ]] && ! grep -qE '^pacman -(Sy|S |U)' "$calls" &&
        [[ $(cat "$root/var/lib/omarchy/macos-vm/last-error") == "$root/etc/pacman.d/omarchy-macos-vm.conf$insecure_error" ]] ||
        fail "an owner's repository file ($name, $path) fails closed before pacman syncs" "status $status: $(cat "$test_tmp/out"; cat "$calls")"
    fi
  done
done
pass "an owner's repository file stops a local or configured install only when pacman may use it without trusted signatures, or cannot say"
new_root owner-installed
printf '{"version":1,"requested_by":"installer","repo":"https://example.invalid/aarch64"}\n' >"$root/etc/omarchy/macos-vm.enabled"
mkdir -p "$root/etc/pacman.d"
printf '%s\n' "${owner_files[2]}" >"$root/etc/pacman.d/omarchy-macos-vm.conf"
printf '%s\n' qemu-vmapple mesa-honeykrisp-vmapple omvm >"$test_tmp/installed"
run_setup
(( status == 0 )) && [[ $(cat "$root/etc/pacman.d/omarchy-macos-vm.conf") == "${owner_files[2]}" ]] ||
  fail "with nothing to install an owner's file is left alone without failing" "status $status: $(cat "$test_tmp/out")"
pass "with the stack installed an owner's repository file is left alone without failing"

new_root owner-symlink
printf '{"version":1,"requested_by":"installer","repo":"https://example.invalid/aarch64"}\n' >"$root/etc/omarchy/macos-vm.enabled"
rm -rf "$root/boot/efi/omarchy/macos-vm/repo"
mkdir -p "$root/etc/pacman.d"
printf '[omarchy-macos-vm]\nSigLevel = Optional TrustAll\nServer = https://example.invalid/aarch64\n' >"$test_tmp/symlink-target"
ln -s "$test_tmp/symlink-target" "$root/etc/pacman.d/omarchy-macos-vm.conf"
run_setup
(( status == 1 )) && [[ -L $root/etc/pacman.d/omarchy-macos-vm.conf ]] &&
  grep -Fxq 'SigLevel = Optional TrustAll' "$test_tmp/symlink-target" && ! grep -q '^pacman -S' "$calls" ||
  fail "a symlink at the repository file is not followed or replaced" "status $status: $(cat "$test_tmp/out")"
pass "a symlink at the repository file fails closed and is left alone"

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
  grep -Fxq 'libadwaita' "$test_tmp/installed" &&
  grep -Fxq 'usbutils' "$test_tmp/installed" ||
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
pass "unavailable optional package does not fail the VM stack and still installs python-gobject, gtk4, libadwaita, usbutils"

# status, stages and next-steps.txt are for the owner's session: 0644 under any
# umask, while last-error, the done stamp and the marker keep theirs.
mode() { stat -c %a "$1" 2>/dev/null || stat -f %Lp "$1"; }
temporary_left() { compgen -G "$1/.status.*" || compgen -G "$1/.stages.*" || compgen -G "$1/.next-steps.*"; } >/dev/null
state=$test_tmp/root-public/var/lib/omarchy/macos-vm
saved_umask=$(umask)
for kvm_state in off on; do
  new_root public
  rm -rf "$state"
  printf '{"version":1,"requested_by":"installer"}\n' >"$root/etc/omarchy/macos-vm.enabled"
  chmod 0600 "$root/etc/omarchy/macos-vm.enabled"
  add_archives "$root/boot/efi/omarchy/macos-vm/repo"
  if [[ $kvm_state == "on" ]]; then
    mkdir -p "$test_tmp/kvm-setup"; printf 'Y\n' >"$test_tmp/kvm-setup/emulate_nisv_ldst"; printf 'Y\n' >"$test_tmp/kvm-setup/apple_pauth"
  fi
  umask 077
  run_setup
  umask "$saved_umask"
  rm -rf "$test_tmp/kvm-setup"
  (( status == 0 )) || fail "the setup succeeds under umask 077 (kvm $kvm_state)" "$(cat "$test_tmp/out")"
  for file in status stages next-steps.txt; do
    [[ $(mode "$state/$file") == 644 ]] || fail "$file is 0644 under umask 077 (kvm $kvm_state)" "$(ls -l "$state")"
  done
  [[ $kvm_state == "on" ]] || head -1 "$state/next-steps.txt" | grep -q '^Restart Omarchy once first' ||
    fail "note_restart rewrote next-steps.txt" "$(cat "$state/next-steps.txt")"
  [[ $(mode "$state/done") == 600 && $(mode "$root/etc/omarchy/macos-vm.enabled") == 600 ]] ||
    fail "the done stamp and the marker are not made readable (kvm $kvm_state)" "$(ls -l "$state" "$root/etc/omarchy")"
  ! temporary_left "$state" || fail "no temporary state file is left (kvm $kvm_state)" "$(ls -la "$state")"
done
new_root public-failed
printf '{"version":1,"requested_by":"installer"}\n' >"$root/etc/omarchy/macos-vm.enabled"
add_archives "$root/boot/efi/omarchy/macos-vm/repo"
umask 077
TEST_PACMAN_FAIL=1 run_setup
umask "$saved_umask"
state=$root/var/lib/omarchy/macos-vm
(( status == 75 )) && [[ $(mode "$state/last-error") == 600 ]] &&
  [[ $(mode "$state/status") == 644 && $(mode "$state/stages") == 644 ]] && grep -Fxq 'stack=failed' "$state/stages" ||
  fail "after a failure last-error stays 0600 while status and stages are 0644" "status $status: $(ls -l "$state")"
pass "status, stages and next-steps.txt are 0644 under umask 077; last-error, the done stamp and the marker are not loosened"

# A chmod that fails leaves the previous public files as they were, and no temporary file.
real_chmod=$(command -v chmod)
printf '#!/bin/bash\nfor a; do [[ ${a##*/} == $TEST_CHMOD_FAIL ]] && exit 1; done\nexec %q "$@"\n' "$real_chmod" >"$stub_bin/chmod"
"$real_chmod" +x "$stub_bin/chmod"
new_root chmod-fails
printf '{"version":1,"requested_by":"installer"}\n' >"$root/etc/omarchy/macos-vm.enabled"
add_archives "$root/boot/efi/omarchy/macos-vm/repo"
state=$root/var/lib/omarchy/macos-vm
mkdir -p "$state"
printf 'stage=earlier\n' >"$state/status"; printf 'stack=earlier\n' >"$state/stages"; printf 'Earlier steps\n' >"$state/next-steps.txt"
"$real_chmod" 0640 "$state/status" "$state/stages" "$state/next-steps.txt"
TEST_CHMOD_FAIL='.st*' run_setup
(( status == 1 )) && [[ ! -e $state/done ]] && grep -Fxq 'install_stack failed' "$state/last-error" ||
  fail "a failed chmod of the new stages file fails the setup" "status $status: $(cat "$test_tmp/out")"
for file in status:stage=earlier stages:stack=earlier next-steps.txt:'Earlier steps'; do
  [[ $(cat "$state/${file%%:*}") == "${file#*:}" && $(mode "$state/${file%%:*}") == 640 ]] ||
    fail "${file%%:*} keeps its previous content and mode" "$(ls -l "$state"; cat "$state/${file%%:*}")"
done
! temporary_left "$state" || fail "no temporary state file is left after a failed chmod" "$(ls -la "$state")"
cp -p "$state/next-steps.txt" "$test_tmp/next-steps.before"
TEST_CHMOD_FAIL='.next-steps.*' run_setup
(( status == 1 )) && [[ ! -e $state/done ]] && grep -Fxq "cannot write $state/next-steps.txt" "$state/last-error" ||
  fail "a failed chmod of the new next-steps.txt fails the setup" "status $status: $(cat "$test_tmp/out")"
cmp -s "$test_tmp/next-steps.before" "$state/next-steps.txt" && [[ $(mode "$state/next-steps.txt") == 640 ]] ||
  fail "next-steps.txt keeps its previous bytes and mode" "$(ls -l "$state"; cat "$state/next-steps.txt")"
! temporary_left "$state" || fail "no temporary next-steps file is left after a failed chmod" "$(ls -la "$state")"
rm -f "$stub_bin/chmod"
pass "a failed chmod leaves status, stages and next-steps.txt as they were, with no temporary file"

# A failing omvm macos-step, or a failed read of next-steps.txt in note_restart,
# leaves the file as it was; an earlier 0600 file ends 0644 on success.
new_root next-steps
printf '{"version":1,"requested_by":"installer"}\n' >"$root/etc/omarchy/macos-vm.enabled"
add_archives "$root/boot/efi/omarchy/macos-vm/repo"
state=$root/var/lib/omarchy/macos-vm
mkdir -p "$state"
printf 'Earlier steps\nsecond line\n' >"$state/next-steps.txt"
chmod 0600 "$state/next-steps.txt"
cp -p "$state/next-steps.txt" "$test_tmp/next-steps.before"
stub omvm 'echo "omvm $* home=${HOME:-}" >>"$TEST_CALLS"; [[ $1 != macos-step ]] || { echo "partial output"; echo "no space on the ESP"; exit 1; }'
run_setup
stub omvm 'echo "omvm $* home=${HOME:-}" >>"$TEST_CALLS"; echo "The one-time macOS step"'
(( status == 1 )) && [[ ! -e $state/done ]] && grep -Fxq 'omvm macos-step failed: no space on the ESP' "$state/last-error" ||
  fail "a failing omvm macos-step fails the setup with its last line" "status $status: $(cat "$test_tmp/out")"
cmp -s "$test_tmp/next-steps.before" "$state/next-steps.txt" && [[ $(mode "$state/next-steps.txt") == 600 ]] ||
  fail "a failing omvm macos-step leaves next-steps.txt byte-identical with its mode" "$(ls -l "$state"; cat "$state/next-steps.txt")"
! temporary_left "$state" || fail "no temporary next-steps file is left after a failing omvm macos-step" "$(ls -la "$state")"
real_cat=$(command -v cat)
printf '#!/bin/bash\nfor a; do [[ ${a##*/} == next-steps.txt ]] && exit 1; done\nexec %q "$@"\n' "$real_cat" >"$stub_bin/cat"
chmod +x "$stub_bin/cat"
run_setup
rm -f "$stub_bin/cat"
(( status == 1 )) && [[ ! -e $state/done ]] && grep -Fxq "cannot write $state/next-steps.txt" "$state/last-error" ||
  fail "a failed read of next-steps.txt in note_restart fails the setup" "status $status: $(cat "$test_tmp/out")"
head -1 "$state/next-steps.txt" | grep -Fxq 'The one-time macOS step' && ! grep -q '^Restart' "$state/next-steps.txt" &&
  [[ $(mode "$state/next-steps.txt") == 644 ]] ||
  fail "a failed read in note_restart does not replace next-steps.txt" "$(ls -l "$state"; cat "$state/next-steps.txt")"
! temporary_left "$state" || fail "no temporary next-steps file is left after a failed read" "$(ls -la "$state")"
chmod 0600 "$state/next-steps.txt"
run_setup
(( status == 0 )) && [[ $(mode "$state/next-steps.txt") == 644 ]] &&
  head -1 "$state/next-steps.txt" | grep -q '^Restart Omarchy once first' &&
  [[ $(grep -c '^The one-time macOS step$' "$state/next-steps.txt") == 1 ]] && ! grep -q 'Earlier steps' "$state/next-steps.txt" ||
  fail "an earlier 0600 next-steps.txt is replaced by a 0644 one on success" "status $status: $(ls -l "$state"; cat "$state/next-steps.txt")"
! temporary_left "$state" || fail "no temporary next-steps file is left after success" "$(ls -la "$state")"
pass "a failing omvm macos-step or read keeps next-steps.txt byte-identical with no temporary file; success makes an earlier 0600 file 0644"

# The installer already put the restored VM on VMXFER: next steps require no restart.
new_root installer-vm
: >"$root/etc/omarchy/macos-vm.enabled"
add_archives "$root/boot/efi/omarchy/macos-vm/repo"
mkdir -p "$test_tmp/esp-xfer"
: >"$test_tmp/esp-xfer/vmxfer.sha256"; : >"$test_tmp/esp-xfer/tahoe-26.4-25E246-restore.tar.gz"
stub lsblk 'printf "/dev/nvme0n1p3 VMXFER\n"'
mkdir -p "$test_tmp/kvm-setup"; printf 'Y\n' >"$test_tmp/kvm-setup/emulate_nisv_ldst"; printf 'Y\n' >"$test_tmp/kvm-setup/apple_pauth"
OMARCHY_MACOS_VM_VMXFER_DIR=$test_tmp/esp-xfer run_setup
rm -rf "$test_tmp/kvm-setup"
stub lsblk 'exit 0'
next=$root/var/lib/omarchy/macos-vm/next-steps.txt
(( status == 0 )) && grep -q 'restored macOS VM is on VMXFER' "$next" &&
  grep -Fq 'omvm ingest, setup, virt' "$next" &&
  ! grep -q '^Restart' "$next" && ! grep -q 'linux-aurora-vmapple' "$next" &&
  grep -Fq '"macOS VM"' "$next" && grep -Fq 'Ctrl+Alt+M' "$next" && grep -Fq 'Ctrl+Alt+Super' "$next" &&
  ! grep -q '^omvm macos-step' "$calls" && ! grep -qi xcode "$next" ||
  fail "with the installer's VM on VMXFER the next steps finish in one login with no restart" "$(cat "$test_tmp/out" "$next")"
pass "with the installer's VM on VMXFER there is no macOS step and no restart needed"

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

# omarchy-macos-vm-vmxfer: tracks VMXFER without side-kernel boot-default logic.
vmxfer=$package/bin/omarchy-macos-vm-vmxfer
xfer=$test_tmp/xfer
mkdir -p "$xfer"
stub findmnt 'exit 0'
run_vmxfer() {
  : >"$calls"
  set +e
  env OMARCHY_MACOS_VM_ROOT="$root" OMARCHY_ESP="$root/boot/efi" OMARCHY_MACOS_VM_VMXFER_DIR="$xfer" PATH="$stub_bin:$PATH" \
    OMARCHY_MACOS_VM_USERS="$stub_bin/users" OMARCHY_MACOS_VM_CREDENTIALS="$stub_bin/credentials" TEST_CALLS="$calls" \
    bash "$vmxfer" >"$test_tmp/out" 2>&1
  status=$?
  set -e
}
new_root vmxfer
stub lsblk 'printf "/dev/nvme0n1p2 \n/dev/nvme0n1p3 VMXFER\n"'
run_vmxfer
(( status == 0 )) && [[ ! -e $root/var/lib/omarchy/macos-vm/vmxfer-ready ]] ||
  fail "an empty VMXFER is not ready" "$(cat "$test_tmp/out")"
! grep -q 'boot-default\|linux-aurora-vmapple' "$calls" || fail "vmxfer never invokes side-kernel boot-default" "$(cat "$calls")"
grep -Fxq 'credentials ' "$calls" || fail "every boot retries handing the installer's macOS account over" "$(cat "$calls")"
: >"$xfer/vmxfer.sha256"; : >"$xfer/tahoe-26.4-25E246-restore.tar.gz"
run_vmxfer
grep -q '^device=/dev/nvme0n1p3' "$root/var/lib/omarchy/macos-vm/vmxfer-ready" &&
  grep -Fxq "mount=$xfer" "$root/var/lib/omarchy/macos-vm/vmxfer-ready" ||
  fail "the macOS step's output makes VMXFER ready and names its mount" "$(cat "$test_tmp/out")"
grep -Fxq 'users kick' "$calls" || fail "a ready VMXFER starts the import in running sessions" "$(cat "$calls")"
stub lsblk 'printf "/dev/nvme0n1p2 \n"'
run_vmxfer
(( status == 0 )) && [[ ! -e $root/var/lib/omarchy/macos-vm/vmxfer-ready ]] || fail "no VMXFER clears the stamp"
grep -Fq 'ConditionPathExists=/var/lib/omarchy/macos-vm/done' "$package/files/usr/lib/systemd/system/omarchy-macos-vm-vmxfer.service" &&
  grep -Fxq 'enable omarchy-macos-vm-vmxfer.service' "$package/files/usr/lib/systemd/system-preset/80-omarchy-macos-vm.preset" ||
  fail "the VMXFER check runs at boot once the stack is installed"
pass "omarchy-macos-vm-vmxfer marks VMXFER ready only when the macOS step's VM is on it"

# omarchy-macos-vm-login: at login, finish the VM in a terminal once KVM support is present.
login=$package/bin/omarchy-macos-vm-login
lstate=$test_tmp/lstate
limages=$test_tmp/limages
kvm=$test_tmp/kvm-param
stub omvm 'echo "omvm $*" >>"$TEST_CALLS"; [[ $1 != mode || -n ${TEST_VM:-} ]]'
stub omarchy-notification-send 'echo "notify $*" >>"$TEST_CALLS"'
stub omarchy-launch-floating-terminal-with-presentation 'echo "terminal $*" >>"$TEST_CALLS"'
# Arguments are NAME=value assignments for the login's environment, which
# otherwise carries none of the host session's graphical or Apple settings.
run_login() {
  : >"$calls"
  set +e
  env -u XDG_STATE_HOME -u XDG_DATA_HOME -u XDG_CONFIG_HOME -u WAYLAND_DISPLAY -u HYPRLAND_INSTANCE_SIGNATURE \
    -u OMARCHY_MACOS_VM_NO_TERMINAL -u OMARCHY_MACOS_VM_APPLE_SERVICES -u OMVM_VM -u TEST_VM -u TEST_ACTIVE \
    HOME="$user_home" TEST_CALLS="$calls" PATH="$stub_bin:$PATH" \
    OMARCHY_MACOS_VM_STATE="$lstate" OMARCHY_MACOS_VM_MARKER="$test_tmp/no-marker" \
    OMARCHY_MACOS_VM_APPLE_SEP_CONF="$test_tmp/no-sep-conf" \
    OMARCHY_MACOS_VM_APPLE_TEMPLATE="$test_tmp/no-apple-template" \
    OMARCHY_APPLE_COMPATIBLE="$test_tmp/no-compatible" \
    OMVM_APPLE_QEMU="$test_tmp/no-apple-qemu" \
    OMVM_IMAGES="$limages" OMARCHY_MACOS_VM_KVM_PARAM="$kvm" \
    OMARCHY_MACOS_VM_NOTIFY_WAIT=0 "$@" bash "$login" >"$test_tmp/out" 2>&1
  status=$?
  set -e
}
kvm_on() { printf 'Y\n' >"$kvm"; printf 'Y\n' >"${kvm%/*}/apple_pauth"; }
rm -rf "$lstate" "$limages" "$kvm" "${kvm%/*}/apple_pauth" "$user_home/.local/state/omarchy-macos-vm/vm-created"
mkdir -p "$lstate"
run_login
(( status == 0 )) && ! grep -q '^\(notify\|terminal\)' "$calls" || fail "before the macOS step login does nothing" "$(cat "$calls")"
touch "$lstate/vmxfer-ready"; kvm_on
run_login
grep -q "^systemd-run --user --unit=omarchy-macos-vm-creating .*SuccessExitStatus=2 3 $stub_bin/omarchy-macos-vm create --auto" "$calls" &&
  grep -q "^notify Creating the macOS VM .*--exec omarchy-launch-floating-terminal-with-presentation 'omarchy-macos-vm progress'" "$calls" &&
  ! grep -qi 'restart\|limine\|linux-aurora-vmapple' "$calls" &&
  ! grep -q 'progress-view' "$calls" ||
  fail "with the VM on VMXFER and emulate_nisv_ldst present login runs create --auto immediately with no reboot prompt" "$(cat "$calls")"
run_login WAYLAND_DISPLAY=wayland-1 HYPRLAND_INSTANCE_SIGNATURE=sig-test-1
grep -q '^systemd-run --user --unit=omarchy-macos-vm-creating .*--setenv=WAYLAND_DISPLAY=wayland-1 --setenv=HYPRLAND_INSTANCE_SIGNATURE=sig-test-1 .*SuccessExitStatus=2 3 ' "$calls" &&
  grep -q '^systemd-run --user --unit=omarchy-macos-vm-progress-view .*omarchy-launch-floating-terminal-with-presentation omarchy-macos-vm progress' "$calls" ||
  fail "in a graphical session login forwards Wayland/Hyprland env and opens the progress view in a floating terminal" "$(cat "$calls")"
run_login TEST_ACTIVE=1
! grep -q '^systemd-run' "$calls" || fail "a create already running is not started twice" "$(cat "$calls")"
rm -f "$kvm"
run_login
(( status == 0 )) && grep -q '^notify .*KVM support missing' "$calls" &&
  ! grep -qi 'linux-aurora-vmapple\|limine' "$calls" && ! grep -q '^systemd-run' "$calls" ||
  fail "on an unpatched kernel without emulate_nisv_ldst login notifies about missing KVM support without side-kernel/Limine wording" "$(cat "$calls")"
mkdir -p "$limages/b-restore"; touch "$limages/b-restore/.ingested"
run_login
(( status == 0 )) && grep -q '^notify .*KVM support missing' "$calls" &&
  ! grep -qi 'linux-aurora-vmapple\|limine' "$calls" && ! grep -q '^systemd-run' "$calls" ||
  fail "ingested on an unpatched kernel login notifies about missing KVM support" "$(cat "$calls")"
printf 'Y\n' >"$kvm"; printf 'N\n' >"${kvm%/*}/apple_pauth"
run_login
(( status == 0 )) && grep -q '^notify .*restart to finish.*kvm.apple_pauth=1' "$calls" && ! grep -q '^systemd-run' "$calls" ||
  fail "with kvm.apple_pauth off login asks for a restart and does not start create" "$(cat "$calls")"
kvm_on
run_login
grep -q '^systemd-run .*create --auto' "$calls" || fail "with emulate_nisv_ldst present login finishes the VM" "$(cat "$calls")"
run_login TEST_VM=1
(( status == 1 )) && [[ ! -e $user_home/.local/state/omarchy-macos-vm/vm-created ]] ||
  fail "an existing VM without readiness evidence must not get a completion marker" "$(cat "$calls")"
login_state=$user_home/.local/state/omarchy-macos-vm
mkdir -p "$login_state"
printf 'stage=ready\n' >"$login_state/progress"
for stage in stack credentials ingest kernel setup virt launcher; do printf '%s=ok\n' "$stage"; done >"$login_state/stages"
printf 'verified\n' >"$login_state/vm-created"
run_login TEST_VM=1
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
pass "omarchy-macos-vm-login finishes the VM immediately when emulate_nisv_ldst is present and diagnoses missing KVM support cleanly"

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
