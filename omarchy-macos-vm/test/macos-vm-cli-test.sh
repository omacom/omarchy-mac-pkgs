#!/bin/bash
set -euo pipefail

package=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
command=$package/cli/omarchy-macos-vm
test_tmp=$(mktemp -d)
trap 'rm -rf "$test_tmp"' EXIT

unset XDG_CONFIG_HOME XDG_STATE_HOME XDG_DATA_HOME XDG_RUNTIME_DIR WAYLAND_DISPLAY HYPRLAND_INSTANCE_SIGNATURE
unset $(compgen -v | grep -E '^(OMARCHY_|OMVM_|TEST_)' || true)
export OMARCHY_APPLE_COMPATIBLE=$test_tmp/no-compatible
export OMVM_APPLE_SERVICES_SUPPORT=$test_tmp/apple-services-support.json
printf '{"schema": 1, "default": "unsupported", "models": {"apple,j314c": "experimental"}}\n' >"$OMVM_APPLE_SERVICES_SUPPORT"
stub_bin=$test_tmp/bin
log=$test_tmp/calls
mkdir -p "$stub_bin"

fail() {
  printf 'not ok - %s\n' "$1"
  [[ -z ${2:-} ]] || printf '%s\n' "$2" | sed 's/^/# /'
  exit 1
}
pass() { printf 'ok - %s\n' "$1"; }
stub() { printf '#!/bin/bash\n%s\n' "$2" >"$stub_bin/$1"; chmod +x "$stub_bin/$1"; }

state=$test_tmp/state
vm=$test_tmp/vm
home=$test_tmp/home
images=$home/.local/share/omvm/images
kvm_caps=$test_tmp/kvm-caps
progress=$home/.local/state/omarchy-macos-vm/progress
marker=$test_tmp/macos-vm.enabled

stub omarchy-notification-send 'printf "notify %s\n" "$*" >>"$TEST_LOG"'
stub systemd-run 'echo "systemd-run $*" >>"$TEST_LOG"'
stub systemctl 'echo "systemctl $*" >>"$TEST_LOG"; [[ $* != *is-active* || -n ${TEST_CREATING:-} ]]'
stub virsh 'cat "$TEST_VMDIR/state" 2>/dev/null'
stub omvm 'echo "omvm $*" >>"$TEST_LOG"
case $1 in
  mode) [[ -e $TEST_VMDIR/exists ]] && echo local ;;
  ingest) if flock -n "$XDG_STATE_HOME/omarchy-macos-vm.create.lock" true; then
            echo "ingest ran without the create lock" >&2
            exit 1
          fi
          echo "== verifying transfer checksums"; echo "== unpacking bundle"; echo "== wrote vm.env"
          mkdir -p "$OMVM_IMAGES/b-restore" && touch "$OMVM_IMAGES/b-restore/.ingested" ;;
  setup) echo "==> creating guest account x"; [[ -z ${TEST_SETUP_FAIL:-} ]] || exit 1; mkdir -p "$OMVM_IMAGES/b-v0" ;;
  virt) touch "$TEST_VMDIR/exists" ;;
  kvm-params) [[ $2 != status ]] || { printf "%b" "${TEST_KVM_OUTPUT:-}"; [[ -z ${TEST_KVM_OFF:-} ]]; } ;;
esac'

run_cmd() {
  : >"$log"
  set +e
  env PATH="$stub_bin:$PATH" TEST_LOG="$log" TEST_VMDIR="$vm" \
    HOME="$home" XDG_CONFIG_HOME="$home/.config" XDG_STATE_HOME="$home/.local/state" XDG_DATA_HOME="$home/.local/share" \
    XDG_RUNTIME_DIR="$test_tmp/run" OMVM_IMAGES="$images" OMARCHY_MACOS_VM_STATE="$state" \
    OMARCHY_MACOS_VM_MARKER="$marker" \
    OMARCHY_MACOS_VM_APPLE_SEP_CONF="$test_tmp/no-sep-conf" \
    OMARCHY_MACOS_VM_APPLE_TEMPLATE="$test_tmp/no-apple-template" \
    OMVM_APPLE_QEMU="$test_tmp/no-apple-qemu" \
    OMARCHY_MACOS_VM_APPLE_HELPER="$test_tmp/no-apple-helper" \
    OMARCHY_MACOS_VM_KVM_CAPS="$kvm_caps" OMARCHY_MACOS_VM_REQUIRED_GB=0 OMARCHY_MACOS_VM_NOTIFY_WAIT=0 \
    OMARCHY_MACOS_VM_NO_LAUNCH="${TEST_NO_LAUNCH-1}" OMARCHY_MACOS_VM_PROGRESS_POLL=0 \
    bash "$command" "$@" >"$test_tmp/out" 2>&1
  status=$?
  set -e
}
reset() { rm -rf "$state" "$vm" "$home" "$kvm_caps" "$marker" "$test_tmp/run"; mkdir -p "$state" "$vm" "$test_tmp/run"; }
kvm_on() { printf 'nisv_ldst 1\napple_pauth 1\n' >"$kvm_caps"; }
value() { sed -n "s/^$1=//p" "$progress"; }

reset
touch "$state/done" "$state/vmxfer-ready"
run_cmd create --auto
(( status == 1 )) || fail "create without the KVM capabilities fails cleanly (exit 1)" "$(cat "$test_tmp/out")"
[[ $(value stage) == failed && $(value failed_stage) == kernel ]] || fail "the progress records kernel failure" "$(cat "$progress")"
grep -Fq '== unpacking bundle' "$home/.local/state/omarchy-macos-vm/create.log" || fail "omvm's output goes to the create log"
grep -Fq 'KVM capabilities' "$test_tmp/out" && grep -Fq 'update linux-aurora' "$test_tmp/out" &&
  ! grep -qi 'linux-aurora-vmapple\|limine\|kvm\.' "$test_tmp/out" ||
  fail "missing KVM capabilities print a clear diagnostic that asks for a newer linux-aurora, not kernel switches" "$(cat "$test_tmp/out")"
run_cmd progress
(( status == 1 )) && grep -Fq 'Failed (kernel)' "$test_tmp/out" && ! grep -Fq 'Restart needed' "$test_tmp/out" ||
  fail "the progress view shows Failed (kernel)" "$(cat "$test_tmp/out")"
pass "without the KVM capabilities create fails cleanly with a KVM diagnostic"

reset
touch "$state/done" "$state/vmxfer-ready"; kvm_on
WAYLAND_DISPLAY=wayland-1 HYPRLAND_INSTANCE_SIGNATURE=sig-create-1 TEST_NO_LAUNCH="" run_cmd create --auto
(( status == 0 )) && [[ $(value stage) == ready && $(value percent) == 100 ]] || fail "create ends Ready at 100%" "$(cat "$test_tmp/out")"
grep -q '^notify macOS VM ready — open it from Super+Space' "$log" &&
  ! grep -qi 'restart\|limine\|linux-aurora-vmapple' "$log" ||
  fail "create finishes ready with no reboot prompt" "$(cat "$log")"
grep -q '^systemd-run --user --unit=omarchy-macos-vm-launch .*--setenv=WAYLAND_DISPLAY=wayland-1 --setenv=HYPRLAND_INSTANCE_SIGNATURE=sig-create-1 .*omarchy-macos-vm launch' "$log" ||
  fail "create --auto forwards Wayland/Hyprland env to omarchy-macos-vm-launch" "$(cat "$log")"
run_cmd progress
(( status == 0 )) && grep -Fq '[x] Importing' "$test_tmp/out" && grep -Fq '[x] Setting up' "$test_tmp/out" &&
  grep -Fq '[x] Ready' "$test_tmp/out" && ! grep -Fq 'Restart needed' "$test_tmp/out" &&
  grep -Fq 'macOS VM ready: open it from Super + Space' "$test_tmp/out" &&
  grep -Fq '"macOS VM"' "$test_tmp/out" && grep -Fq 'Ctrl+Alt+M' "$test_tmp/out" &&
  grep -Fq 'Ctrl+Alt+Super' "$test_tmp/out" || fail "the progress view shows the 3 unified stages and ends at Ready" "$(cat "$test_tmp/out")"
pass "with the KVM capabilities create runs Importing -> Setting up -> Ready with no reboot needed"

creds=$home/.config/omarchy/macos-vm-credentials
me=$(id -un); [[ $me =~ ^[a-z_][a-z0-9_-]{0,30}$ ]] || me=macos
[[ $(<"$creds") == $'USERNAME='"$me"$'\nPASSWORD=macos' ]] || fail "create --auto stores the default account" "$(cat "$creds")"
[[ $(stat -c %a "$creds") == 600 ]] || fail "the credentials file is 0600"
[[ $(<"$home/.local/share/omvm/guest-password") == macos && $(stat -c %a "$home/.local/share/omvm/guest-password") == 600 ]] ||
  fail "omvm gets the password in its 0600 guest-password"
grep -Fxq "OMVM_GUEST_USER=$me" "$home/.config/omvm/gui.env" || fail "omvm gets the username in gui.env"
grep -Fq "  Username:  $me" "$test_tmp/out" && grep -Fq '  Password:  macos' "$test_tmp/out" ||
  fail "the Ready screen shows the username and password" "$(cat "$test_tmp/out")"
pass "create --auto defaults to this user's name and the password macos, 0600, and Ready shows them"

reset
touch "$state/done" "$state/vmxfer-ready"
kvm_caps="" TEST_KVM_OFF=1 run_cmd create --auto
(( status == 1 )) && [[ $(value failed_stage) == kernel ]] && grep -q '^omvm kvm-params status' "$log" &&
  ! grep -q '^omvm setup' "$log" ||
  fail "create asks omvm kvm-params status and stops before the guest when it fails" "$(cat "$test_tmp/out"; cat "$log")"
grep -Fq 'KVM capabilities' "$test_tmp/out" && grep -Fq 'update linux-aurora' "$test_tmp/out" ||
  fail "when omvm names no problem create falls back to asking for a newer linux-aurora" "$(cat "$test_tmp/out")"
pass "without an override create checks the KVM capabilities through omvm kvm-params status"

chip_line="this Mac's chip (M3) doesn't give VMs Apple's pointer-authentication registers; macOS VMs need an M1 or M2 Mac"
reset
touch "$state/done" "$state/vmxfer-ready"
kvm_caps="" TEST_KVM_OFF=1 TEST_KVM_OUTPUT="  \e[31m✗\e[0m $chip_line\n  ✓ no kernel command line switches needed\n" run_cmd create --auto
(( status == 1 )) && [[ $(value failed_stage) == kernel ]] && grep -Fq "$chip_line (omvm kvm-params status)" "$test_tmp/out" &&
  grep -Fq "$chip_line" "$progress" && ! grep -Fq 'update linux-aurora' "$test_tmp/out" &&
  ! grep -Fq 'no kernel command line' "$test_tmp/out" && ! grep -q $'\e' "$test_tmp/out" && ! grep -q '^omvm setup' "$log" ||
  fail "on a chip omvm rejects, create shows omvm's line and no kernel update hint" "$(cat "$test_tmp/out"; cat "$log")"
grep -Fq "macOS VM setup failed (kernel) $chip_line (omvm kvm-params status)" "$log" ||
  fail "the failure notification carries omvm's line" "$(cat "$log")"
reset
touch "$state/done" "$state/vmxfer-ready"
kernel_line="the running kernel (7.2.0-ARCH) lacks KVM_CAP_ARM_NISV_LDST: boot a linux-aurora with the macOS-guest KVM support"
pauth_line="the running kernel (7.2.0-ARCH) does not offer KVM_CAP_ARM_APPLE_PAUTH"
kvm_caps="" TEST_KVM_OFF=1 TEST_KVM_OUTPUT="  ✗ $kernel_line\n  ✗ $pauth_line\n" run_cmd create --auto
(( status == 1 )) && grep -Fq "$kernel_line; $pauth_line (omvm kvm-params status)" "$test_tmp/out" ||
  fail "on an M1 or M2 without the kernel support create shows each of omvm's lines" "$(cat "$test_tmp/out")"
pass "create passes omvm kvm-params status's failing lines on, an M3-style chip line included"

untested_line="macOS VMs are untested on this Mac's chip (M3) and will most likely fail"
reset
touch "$state/done" "$state/vmxfer-ready"
kvm_caps="" TEST_KVM_OUTPUT="  \e[33m!\e[0m $untested_line\n  ✓ no kernel command line switches needed\n" run_cmd create --auto
(( status == 0 )) && [[ $(value stage) == ready ]] && grep -Fq "⚠️  $untested_line" "$test_tmp/out" &&
  grep -Fq "notify macOS VM: untested Mac $untested_line (omvm kvm-params status)." "$log" &&
  ! grep -q $'\e' "$test_tmp/out" && grep -q '^omvm setup' "$log" ||
  fail "on a chip omvm warns about, create shows the warning and goes on" "status=$status $(cat "$test_tmp/out"; cat "$log")"
pass "create passes omvm kvm-params status's untested-chip warning on without failing"

reset
touch "$state/done"; kvm_on
mkdir -p "$images/b-restore" "${creds%/*}"; touch "$images/b-restore/.ingested"
printf 'USERNAME=jdoe\nPASSWORD=pa ss=word\n' >"$creds"; chmod 600 "$creds"
run_cmd create --auto
(( status == 0 )) || fail "create with the installer's account" "$(cat "$test_tmp/out")"
[[ $(<"$home/.local/share/omvm/guest-password") == 'pa ss=word' ]] && grep -Fxq 'OMVM_GUEST_USER=jdoe' "$home/.config/omvm/gui.env" ||
  fail "omvm gets the installer's account" "$(cat "$home/.config/omvm/gui.env")"
stub gum 'shift; while [[ $1 == --* ]]; do shift 2; done; printf "%s\n" "$@"'
printf 'running\n' >"$vm/state"
run_cmd status
grep -Fxq 'Username:  jdoe' "$test_tmp/out" && grep -Fxq 'Password:  pa ss=word' "$test_tmp/out" ||
  fail "status shows the username and password" "$(cat "$test_tmp/out")"
rm -f "$stub_bin/gum" "$vm/state"
pass "a stored account goes to omvm as is, and status shows it"

reset
touch "$state/done" "$state/credentials-pending"; kvm_on
mkdir -p "$images/b-restore"; touch "$images/b-restore/.ingested"
run_cmd create --auto
(( status == 2 )) && ! grep -q '^omvm setup' "$log" && [[ ! -e $creds ]] ||
  fail "create waits for the installer's account" "$(cat "$test_tmp/out"; cat "$log")"
pass "with the installer's account still to be handed over, create waits for the restart"

reset
touch "$state/done"; kvm_on
mkdir -p "$images/b-restore"; touch "$images/b-restore/.ingested"
TEST_SETUP_FAIL=1 run_cmd create --auto
(( status == 1 )) && [[ $(value stage) == failed ]] || fail "a failed setup is recorded" "$(cat "$progress")"
run_cmd progress
(( status == 1 )) && grep -Fq 'Retry: omarchy-macos-vm create' "$test_tmp/out" || fail "the progress view ends at a failure" "$(cat "$test_tmp/out")"
pass "a failed step ends the progress view with how to retry"

reset
touch "$state/done" "$state/vmxfer-ready"
mkdir -p "${progress%/*}"; printf 'stage=importing\npercent=10\ndetail=Unpacking\n' >"$progress"
TEST_CREATING=1 WAYLAND_DISPLAY=wayland-1 run_cmd launch
(( status == 0 )) || fail "launch while creating is not an error" "$(cat "$test_tmp/out")"
grep -q "^notify macOS VM Still setting up (Importing, 10%)… --exec omarchy-launch-floating-terminal-with-presentation 'omarchy-macos-vm progress'" "$log" &&
  grep -q '^systemd-run --user --unit=omarchy-macos-vm-progress-view .*omarchy-macos-vm progress' "$log" && ! grep -q '^omvm \(start\|show\)' "$log" ||
  fail "launch while creating shows the stage and opens the progress view" "$(cat "$log")"
reset
printf 'stage=waiting-for-internet\n' >"$state/status"
run_cmd launch
(( status == 0 )) && grep -q '^notify macOS VM Still setting up (Waiting for internet)…' "$log" ||
  fail "launch while the stack waits for internet says so" "$(cat "$log")"
rm -f "$state/status"
run_cmd launch
(( status == 1 )) && grep -q '^notify .*not set up yet' "$log" || fail "launch with nothing running still says what is next" "$(cat "$log")"
pass "the macOS launcher, clicked while the VM is being made, shows the stage and the progress view"

reset
touch "$marker" "$state/done" "$state/vmxfer-ready" "$state/oneshot-armed" "$state/oneshot-tries"
stub gum 'exit 0'
stub sudo 'exec "$@"'
stub omarchy-pkg-present 'echo "pkg-present $*" >>"$TEST_LOG"; exit 0'
stub omarchy-pkg-remove 'flock -n "$XDG_STATE_HOME/omarchy-macos-vm.create.lock" true && exit 1
echo "pkg-remove $*" >>"$TEST_LOG"; exit 0'
run_cmd remove
(( status == 0 )) || fail "remove succeeds" "$(cat "$test_tmp/out")"
grep -Fxq 'systemctl --user stop omarchy-macos-vm-creating.service' "$log" &&
  [[ -f $home/.local/state/omarchy-macos-vm.create.lock ]] ||
  fail "remove stops automatic creation and preserves the shared lock"
grep -Fxq 'pkg-remove omvm qemu-vmapple mesa-honeykrisp-vmapple' "$log" &&
  ! grep -q 'linux-aurora-vmapple\|boot-default' "$log" ||
  fail "remove removes the 3 VM packages without touching linux-aurora-vmapple or boot-default" "$(cat "$log")"
[[ ! -e $marker && ! -e $state/done && ! -e $state/oneshot-armed ]] ||
  fail "remove cleans up marker and state" "$(cat "$log")"
undo_line=$(grep -n '^omvm kvm-params undo' "$log" | cut -d: -f1 | head -1)
remove_line=$(grep -n '^pkg-remove' "$log" | cut -d: -f1 | head -1)
[[ -n $undo_line ]] && (( undo_line < remove_line )) ||
  fail "remove drops an old install's KVM switches while omvm is still installed" "$(cat "$log")"
pass "remove removes the VM stack and cleans up state without boot-default"

reset
touch "$marker" "$state/done"
cp "$stub_bin/omvm" "$test_tmp/omvm.stub"
stub omvm 'echo "omvm $*" >>"$TEST_LOG"; [[ $1 != kvm-params ]]'
run_cmd remove
mv "$test_tmp/omvm.stub" "$stub_bin/omvm"
(( status == 0 )) && grep -Fxq 'pkg-remove omvm qemu-vmapple mesa-honeykrisp-vmapple' "$log" &&
  grep -Fq 'omvm-kvm.conf' "$test_tmp/out" || fail "a failed kvm-params undo warns and remove goes on" "$(cat "$test_tmp/out"; cat "$log")"
pass "a failed kvm-params undo is a warning that names the drop-in, not a stopped removal"

reset
touch "$marker" "$state/done"
printf '1. Log in\n' >"$state/next-steps.txt"
printf 'apple,t6001\n' >"$test_tmp/compatible"
mkdir -p "$home/.config/hypr"
printf '%s\n' '-- existing user binding' >"$home/.config/hypr/bindings.lua"
hypr_fixture=$test_tmp/hypr-macos-vm.lua
printf 'hl.bind("CTRL + ALT + M", function() end)\n' >"$hypr_fixture"
stub omarchy-hw-apple 'exit 0'
stub omarchy-pkg-missing 'exit 1'
stub omarchy-pkg-add 'exit 0'
export OMARCHY_MACOS_VM_MEMINFO=$test_tmp/meminfo
printf 'MemTotal: 16777216 kB\n' >"$OMARCHY_MACOS_VM_MEMINFO"
stub free 'printf "Mem: 16Gi\nMem: 16Gi\n"'
stub nproc 'echo 8'
stub omvm-gui 'echo "omvm-gui $*" >>"$TEST_LOG"'
stub hyprctl 'echo "hyprctl $*" >>"$TEST_LOG"'
stub gum 'case $1 in
  choose) echo "8G" ;;
  input) if [[ $* == *CPU* ]]; then echo "4"; elif [[ $* == *password* ]]; then echo "fixture="; else echo "jdoe"; fi ;;
  confirm) exit 0 ;;
esac'
OMARCHY_APPLE_COMPATIBLE="$test_tmp/compatible" OMARCHY_MACOS_VM_HYPR_BINDINGS="$hypr_fixture" \
  HYPRLAND_INSTANCE_SIGNATURE=sig-install-1 run_cmd install
(( status == 0 )) || fail "install succeeds" "$(cat "$test_tmp/out")"
[[ $(<"$home/.local/share/omvm/guest-password") == "fixture=" ]] ||
  fail "install preserves a trailing equals sign"
grep -Fxq -- '-- omarchy-macos-vm: hypr-macos-vm.lua' "$home/.config/hypr/bindings.lua" &&
  grep -Fq 'CTRL + ALT + M' "$home/.config/hypr/bindings.lua" ||
  fail "install wires hypr-macos-vm.lua into bindings.lua" "$(cat "$home/.config/hypr/bindings.lua")"
grep -Fxq 'omvm-gui --install' "$log" && grep -Fxq 'hyprctl reload' "$log" ||
  fail "install invokes omvm-gui --install and hyprctl reload" "$(cat "$log")"
cp "$home/.config/hypr/bindings.lua" "$test_tmp/install-bindings.after1"
printf 'APPLE_SERVICES=0\n' >>"$home/.config/omarchy/macos-vm.conf"
OMARCHY_APPLE_COMPATIBLE="$test_tmp/compatible" OMARCHY_MACOS_VM_HYPR_BINDINGS="$hypr_fixture" \
  HYPRLAND_INSTANCE_SIGNATURE=sig-install-1 run_cmd install
(( status == 0 )) && cmp -s "$test_tmp/install-bindings.after1" "$home/.config/hypr/bindings.lua" ||
  fail "re-running install is idempotent for bindings.lua" "$(cat "$home/.config/hypr/bindings.lua")"
grep -Fxq 'APPLE_SERVICES=0' "$home/.config/omarchy/macos-vm.conf" ||
  fail "re-running install preserves the basic tier"
pass "install wires hypr-macos-vm.lua, runs omvm-gui --install, and reloads Hyprland idempotently"

printf 'apple,j504\0apple,t8122\0apple,arm-platform\0' >"$test_tmp/compatible-m3"
OMARCHY_APPLE_COMPATIBLE="$test_tmp/compatible-m3" OMARCHY_MACOS_VM_HYPR_BINDINGS="$hypr_fixture" run_cmd install
(( status == 0 )) && grep -Fq "macOS VMs are untested on this Mac's chip (M3) and will most likely fail; continuing." "$test_tmp/out" &&
  ! grep -Fq 'need an M1 or M2' "$test_tmp/out" ||
  fail "install on an M3 warns and goes on" "status=$status $(cat "$test_tmp/out")"
printf 'apple,j604\0apple,t8132\0apple,arm-platform\0' >"$test_tmp/compatible-m4"
cp "$home/.config/hypr/bindings.lua" "$test_tmp/install-bindings.before-m4"
m4_line="this Mac's chip (M4) doesn't give VMs Apple's pointer-authentication registers; macOS VMs need an M1 or M2 Mac"
OMARCHY_APPLE_COMPATIBLE="$test_tmp/compatible-m4" OMARCHY_MACOS_VM_HYPR_BINDINGS="$hypr_fixture" \
  kvm_caps="" TEST_KVM_OFF=1 TEST_KVM_OUTPUT="  ✗ $m4_line\n" run_cmd install
(( status == 1 )) && grep -Fq "$m4_line." "$test_tmp/out" && ! grep -q '^omvm-gui' "$log" &&
  cmp -s "$test_tmp/install-bindings.before-m4" "$home/.config/hypr/bindings.lua" ||
  fail "install on an M4 without Apple PAuth stops with omvm's chip line before changing anything" "status=$status $(cat "$test_tmp/out"; cat "$log")"
OMARCHY_APPLE_COMPATIBLE="$test_tmp/compatible-m4" OMARCHY_MACOS_VM_HYPR_BINDINGS="$hypr_fixture" \
  kvm_caps="" TEST_KVM_OUTPUT="  ! macOS VMs are untested on this Mac's chip (M4) and will most likely fail\n" run_cmd install
(( status == 0 )) && grep -Fq "macOS VMs are untested on this Mac's chip (M4) and will most likely fail; continuing." "$test_tmp/out" ||
  fail "install on an M4 whose kernel offers both capabilities warns and goes on" "status=$status $(cat "$test_tmp/out")"
printf 'acme,x86-box\0' >"$test_tmp/compatible-other"
OMARCHY_APPLE_COMPATIBLE="$test_tmp/compatible-other" OMARCHY_MACOS_VM_HYPR_BINDINGS="$hypr_fixture" run_cmd install
(( status == 1 )) && grep -Fq 'macOS VMs need an M1 or M2 Mac running Omarchy.' "$test_tmp/out" ||
  fail "install on a non-Apple board refuses" "status=$status $(cat "$test_tmp/out")"
pass "install warns and goes on for an M3, and for a later chip only when the kernel offers both capabilities"

stub omarchy-pkg-missing 'if flock -n "$XDG_STATE_HOME/omarchy-macos-vm.create.lock" true; then
  echo "stack unlocked" >>"$TEST_LOG"
else
  echo "stack checked" >>"$TEST_LOG"
fi
exit 1'
OMARCHY_APPLE_COMPATIBLE="$test_tmp/compatible" OMVM_APPLE_SERVICES_SUPPORT="$test_tmp/no-support-table" \
  run_cmd install --apple-services
(( status == 1 )) && grep -Fxq 'stack checked' "$log" && grep -Fq 'without --apple-services' "$test_tmp/out" ||
  fail "a missing table is checked after stack setup and still fails closed" "$(cat "$test_tmp/out")"
stub omarchy-pkg-missing 'exit 1'

cp "$home/.config/hypr/bindings.lua" "$test_tmp/install-bindings.before-apple"
: >"$log"
OMARCHY_APPLE_COMPATIBLE="$test_tmp/compatible" OMARCHY_MACOS_VM_HYPR_BINDINGS="$hypr_fixture" \
  run_cmd install --apple-services
(( status == 1 )) && grep -Fq "Apple Services aren't available on this Mac yet; the macOS VM runs on the basic tier." "$test_tmp/out" &&
  grep -Fq 'without --apple-services' "$test_tmp/out" && [[ ! -s $log ]] &&
  cmp -s "$test_tmp/install-bindings.before-apple" "$home/.config/hypr/bindings.lua" ||
  fail "install --apple-services on another board refuses before changing anything" "status=$status $(cat "$test_tmp/out"; cat "$log")"
pass "install --apple-services fails closed with a clear message on a Mac the support table does not list"

stub sudo 'echo "sudo $*" >>"$TEST_LOG"'
for cmd in status repin import; do
  OMARCHY_APPLE_COMPATIBLE="$test_tmp/compatible" run_cmd apple-services "$cmd" old-root
  (( status == 0 )) && grep -Fxq "Apple Services aren't available on this Mac yet; the macOS VM runs on the basic tier." "$test_tmp/out" &&
    [[ ! -s $log ]] || fail "apple-services $cmd on an unsupported Mac explains and exits 0" "status=$status $(cat "$test_tmp/out"; cat "$log")"
done
OMARCHY_APPLE_COMPATIBLE="$test_tmp/compatible" run_cmd apple-services enable
(( status == 1 )) && grep -Fq "Apple Services aren't available on this Mac yet" "$test_tmp/out" && [[ ! -s $log ]] ||
  fail "apple-services enable on an unsupported Mac fails" "status=$status $(cat "$test_tmp/out"; cat "$log")"
printf 'apple,j314c\0apple,t6001\0apple,arm-platform\0' >"$test_tmp/compatible-j314c"
OMARCHY_APPLE_COMPATIBLE="$test_tmp/compatible-j314c" run_cmd apple-services status
(( status == 0 )) && grep -Fxq "sudo $test_tmp/no-apple-helper status" "$log" ||
  fail "apple-services status on a Mac the table lists runs the helper" "status=$status $(cat "$test_tmp/out"; cat "$log")"
OMARCHY_APPLE_COMPATIBLE="$test_tmp/compatible-j314c" OMVM_APPLE_SERVICES_SUPPORT="$test_tmp/no-support-table" \
  run_cmd apple-services status
(( status == 0 )) && grep -Fq "aren't available on this Mac yet" "$test_tmp/out" && [[ ! -s $log ]] ||
  fail "a missing support table means unsupported" "status=$status $(cat "$test_tmp/out"; cat "$log")"
pass "apple-services follows the support table: unsupported Macs explain and only enable fails"

stub omarchy-pkg-missing 'echo "pkg-missing $*" >>"$TEST_LOG"; [[ -n ${TEST_UID1_MISSING:-} ]]'
stub omarchy-pkg-add 'echo "pkg-add $*" >>"$TEST_LOG"; [[ -z ${TEST_PKG_ADD_FAIL:-} ]]'
helper_import="sudo $test_tmp/no-apple-helper import old-root --user $(id -un)"
TEST_UID1_MISSING=1 OMARCHY_APPLE_COMPATIBLE="$test_tmp/compatible-j314c" run_cmd apple-services import old-root
add_line=$(grep -nFx 'pkg-add omvm-uid1-provider' "$log" | cut -d: -f1 | head -1)
import_line=$(grep -nFx "$helper_import" "$log" | cut -d: -f1 | head -1)
(( status == 0 )) && [[ -n $add_line && -n $import_line ]] && (( add_line < import_line )) ||
  fail "apple-services import installs omvm-uid1-provider before the helper runs" "status=$status $(cat "$test_tmp/out"; cat "$log")"
OMARCHY_APPLE_COMPATIBLE="$test_tmp/compatible-j314c" run_cmd apple-services import old-root
(( status == 0 )) && grep -Fxq 'pkg-missing omvm-uid1-provider' "$log" && ! grep -q '^pkg-add' "$log" &&
  grep -Fxq "$helper_import" "$log" ||
  fail "apple-services import with omvm-uid1-provider installed adds nothing" "status=$status $(cat "$test_tmp/out"; cat "$log")"
TEST_UID1_MISSING=1 TEST_PKG_ADD_FAIL=1 OMARCHY_APPLE_COMPATIBLE="$test_tmp/compatible-j314c" run_cmd apple-services import old-root
(( status == 1 )) && grep -Fxq 'pkg-add omvm-uid1-provider' "$log" && ! grep -q '^sudo' "$log" &&
  grep -Fq 'Could not install omvm-uid1-provider' "$test_tmp/out" ||
  fail "a failed omvm-uid1-provider install stops the import with a clear message" "status=$status $(cat "$test_tmp/out"; cat "$log")"
printf '#!/bin/bash\necho "helper $*" >>"$TEST_LOG"\n' >"$test_tmp/no-apple-helper"
chmod +x "$test_tmp/no-apple-helper"
me=$(id -un)
OMARCHY_MACOS_VM_EUID=0 SUDO_USER=$me OMARCHY_APPLE_COMPATIBLE="$test_tmp/compatible-j314c" run_cmd apple-services import old-root
(( status == 0 )) && grep -Fxq "helper import old-root --user $me" "$log" && ! grep -q '^sudo' "$log" ||
  fail "sudo apple-services import runs the helper as root for SUDO_USER, without sudo" "status=$status $(cat "$test_tmp/out"; cat "$log")"
OMARCHY_MACOS_VM_EUID=0 SUDO_USER=root OMARCHY_APPLE_COMPATIBLE="$test_tmp/compatible-j314c" \
  run_cmd apple-services import old-root --user "$me"
(( status == 0 )) && grep -Fxq "helper import old-root --user $me" "$log" ||
  fail "root apple-services import --user NAME passes that owner once" "status=$status $(cat "$test_tmp/out"; cat "$log")"
for cmd in import enable; do
  OMARCHY_MACOS_VM_EUID=0 SUDO_USER= OMARCHY_APPLE_COMPATIBLE="$test_tmp/compatible-j314c" run_cmd apple-services "$cmd" old-root
  (( status == 1 )) && grep -Fq 'with sudo from their account, or as root with --user NAME' "$test_tmp/out" && [[ ! -s $log ]] ||
    fail "root apple-services $cmd with no SUDO_USER and no --user is refused" "status=$status $(cat "$test_tmp/out"; cat "$log")"
done
OMARCHY_MACOS_VM_EUID=0 SUDO_USER= OMARCHY_APPLE_COMPATIBLE="$test_tmp/compatible-j314c" run_cmd apple-services status
(( status == 0 )) && grep -Fxq 'helper status' "$log" && ! grep -q '^sudo' "$log" ||
  fail "root apple-services status runs the helper without sudo" "status=$status $(cat "$test_tmp/out"; cat "$log")"
OMARCHY_APPLE_COMPATIBLE="$test_tmp/compatible-j314c" run_cmd apple-services import old-root --user "not-$me"
(( status == 1 )) && grep -Fq -- "--user is for root; run omarchy-macos-vm apple-services import as not-$me" "$test_tmp/out" && [[ ! -s $log ]] ||
  fail "a normal user cannot import for someone else with --user" "status=$status $(cat "$test_tmp/out"; cat "$log")"
OMARCHY_APPLE_COMPATIBLE="$test_tmp/compatible-j314c" run_cmd apple-services export-attestation /tmp/x --tool /opt/tool
(( status == 0 )) && grep -Fxq "sudo $test_tmp/no-apple-helper export-attestation /tmp/x --tool /opt/tool" "$log" ||
  fail "apple-services export-attestation runs the helper through sudo" "status=$status $(cat "$test_tmp/out"; cat "$log")"
rm -f "$test_tmp/no-apple-helper"
stub omarchy-pkg-missing 'exit 1'
stub omarchy-pkg-add 'exit 0'
rm -f "$stub_bin/sudo"
pass "apple-services import installs omvm-uid1-provider first and stops when it cannot"
pass "under sudo apple-services acts for SUDO_USER without calling sudo again, and root needs SUDO_USER or --user"

reset
touch "$marker" "$state/done" "$vm/exists"
printf '1. Log in\n' >"$state/next-steps.txt"
mkdir -p "$home/.config/hypr"; printf '%s\n' '-- existing user binding' >"$home/.config/hypr/bindings.lua"
OMARCHY_APPLE_COMPATIBLE="$test_tmp/compatible" OMARCHY_MACOS_VM_HYPR_BINDINGS="$hypr_fixture" run_cmd install
(( status == 0 )) && grep -Fq 'The macOS VM macos is defined, but no restored macOS VM is on VMXFER or imported yet.' "$test_tmp/out" &&
  grep -Fxq 'Once the macOS step is done, run: omarchy-macos-vm create' "$test_tmp/out" &&
  ! grep -Fq 'on VMXFER: creating it now' "$test_tmp/out" && ! grep -q '^omvm \(ingest\|setup\|virt\)' "$log" &&
  [[ -e $vm/exists && $(value stage) == waiting-for-macos-step ]] ||
  fail "install with a defined VM and nothing on VMXFER waits for the macOS step" "status=$status $(cat "$test_tmp/out"; cat "$log")"
touch "$state/vmxfer-ready"
OMARCHY_APPLE_COMPATIBLE="$test_tmp/compatible" OMARCHY_MACOS_VM_HYPR_BINDINGS="$hypr_fixture" run_cmd install
(( status == 1 )) && grep -Fq 'The restored macOS VM is on VMXFER: creating it now.' "$test_tmp/out" &&
  [[ $(value stage) == failed && $(value failed_stage) == kernel ]] ||
  fail "install with the VM on VMXFER creates it and keeps a failure" "status=$status $(cat "$test_tmp/out")"
pass "install names a defined VM that waits for the macOS step, and still creates or fails as before once it is on VMXFER"

bindings=$home/.config/hypr/bindings.lua
gui=$home/.local/share/applications/omvm-gui.desktop
printf '%s\n' '-- later user binding' >>"$bindings"
mv "$bindings" "$home/dotfile"
ln -s "$home/dotfile" "$bindings"
printf '[Desktop Entry]\nName=macOS VM\nExec=omvm-gui\n' >"$gui"
stub sudo 'exec "$@"'
OMARCHY_MACOS_VM_HYPR_BINDINGS="$hypr_fixture" HYPRLAND_INSTANCE_SIGNATURE=sig-remove run_cmd remove
(( status == 0 )) && [[ -L $bindings && ! -e $gui ]] &&
  grep -Fxq -- '-- existing user binding' "$bindings" &&
  grep -Fxq -- '-- later user binding' "$bindings" &&
  ! grep -Eq 'hypr-macos-vm.lua|CTRL \+ ALT' "$bindings" &&
  grep -Fxq 'hyprctl reload' "$log" ||
  fail "remove clears the shortcuts and launcher, preserving user bindings and links" "$(cat "$bindings")"
pass "remove clears the shortcuts and launcher, preserving user bindings and links"
printf '[Desktop Entry]\nName=Custom\nExec=custom\n' >"$gui"
run_cmd remove
(( status == 0 )) && grep -Fxq 'Exec=custom' "$gui" || fail "remove preserves a custom launcher"
pass "remove preserves a custom launcher"
