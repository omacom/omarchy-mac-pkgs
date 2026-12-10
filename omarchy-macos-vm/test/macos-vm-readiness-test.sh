#!/bin/bash
# Fail-closed readiness tests for omarchy-macos-vm:
# Every failed or skipped stage must exit non-zero, never write done/vm-created
# or mark progress ready, and record actionable diagnostics. Basic-tier and
# Apple-services-tier full runs report ready only after every required stage
# succeeds and passes verification.

set -euo pipefail

package=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
cli=$package/cli/omarchy-macos-vm
setup_bin=$package/bin/omarchy-macos-vm-setup
user_setup_bin=$package/bin/omarchy-macos-vm-user-setup
vmxfer_bin=$package/bin/omarchy-macos-vm-vmxfer
login_bin=$package/bin/omarchy-macos-vm-login

test_tmp=$(mktemp -d)
trap 'rm -rf "$test_tmp"' EXIT

# The host's session, Apple opt-in, omvm settings and stub knobs never reach a case;
# cases that need one pass it explicitly, and the board defaults to none.
unset XDG_CONFIG_HOME XDG_STATE_HOME XDG_DATA_HOME XDG_RUNTIME_DIR WAYLAND_DISPLAY HYPRLAND_INSTANCE_SIGNATURE
unset $(compgen -v | grep -E '^(OMARCHY_|OMVM_|TEST_)' || true)
export OMARCHY_APPLE_COMPATIBLE=$test_tmp/no-compatible
stub_bin=$test_tmp/bin
calls=$test_tmp/calls
mkdir -p "$stub_bin"

fail() {
  printf 'not ok - %s\n' "$1"
  [[ -z ${2:-} ]] || printf '%s\n' "$2" | sed 's/^/# /'
  exit 1
}
pass() { printf 'ok - %s\n' "$1"; }
stub() { printf '#!/bin/bash\n%s\n' "$2" >"$stub_bin/$1"; chmod +x "$stub_bin/$1"; }

# --- Part 1: system setup, user-setup, and vmxfer fail-closed checks ---------

stub pacman 'echo "pacman $*" >>"$TEST_CALLS"
case $1 in
  -Q) for p in "${@:2}"; do grep -Fxq "$p" "$TEST_INSTALLED" || exit 1; echo "$p 1-1"; done ;;
  -U) [[ -z ${TEST_PACMAN_FAIL:-} ]] || exit 1
      if [[ -z ${TEST_PACMAN_SKIP:-} ]]; then
        for f in "${@:4}"; do b=${f##*/}; echo "${b%-*-*-*}" >>"$TEST_INSTALLED"; done
      fi ;;
  -S) [[ -z ${TEST_PACMAN_FAIL:-} ]] || exit 1
      if [[ -z ${TEST_PACMAN_SKIP:-} ]]; then
        for p in "${@:4}"; do echo "$p" >>"$TEST_INSTALLED"; done
      fi ;;
esac'
stub pacman-conf 'if [[ $1 == --repo-list ]]; then echo core; else echo "https://mirror.example.invalid/aarch64/core"; fi'
stub getent 'exit 0'
stub curl 'printf 404'
stub lsblk 'if [[ -n ${TEST_VMXFER_DEV:-} ]]; then printf "%s VMXFER\n" "$TEST_VMXFER_DEV"; fi'
stub findmnt 'exit 0'
stub mount 'echo "mount $*" >>"$TEST_CALLS"; [[ -z ${TEST_MOUNT_FAIL:-} ]]'
stub umount 'exit 0'
stub systemd-tmpfiles '[[ ${TEST_HOST_FAIL:-} != tmpfiles ]]'
stub systemd-sysusers '[[ ${TEST_HOST_FAIL:-} != sysusers ]]'
stub systemctl 'echo "systemctl $*" >>"$TEST_CALLS"
[[ ${TEST_HOST_FAIL:-} != user-service || $* != --global* ]] || exit 1
[[ ${TEST_HOST_FAIL:-} != vmxfer-service || $* != "enable omarchy-macos-vm-vmxfer.service" ]] || exit 1
[[ $* != *is-active* || -n ${TEST_CREATING:-} ]]'
stub systemd-run 'echo "systemd-run $*" >>"$TEST_CALLS"'
stub users 'echo "users $*" >>"$TEST_CALLS"'
stub credentials 'echo "credentials $*" >>"$TEST_CALLS"'
stub omvm 'echo "omvm $*" >>"$TEST_CALLS"
case $1 in
  macos-step) [[ -z ${TEST_MACOS_STEP_FAIL:-} ]] || { echo "macos-step boom"; exit 1; }; echo "The one-time macOS step" ;;
  prepare) [[ -z ${TEST_PREPARE_FAIL:-} ]] || exit 1 ;;
  doctor) exit 0 ;;
  mode) [[ -e $TEST_VMDIR/exists ]] && echo remote ;;
  ingest)
    [[ -z ${TEST_INGEST_FAIL:-} ]] || exit 1
    echo "== verifying transfer checksums"
    echo "== unpacking bundle"
    if [[ -z ${TEST_INGEST_SKIP:-} ]]; then
      mkdir -p "$OMVM_IMAGES/b-restore" && touch "$OMVM_IMAGES/b-restore/.ingested"
    fi ;;
  setup)
    [[ -z ${TEST_SETUP_FAIL:-} ]] || exit 1
    echo "==> creating guest account x"
    if [[ -z ${TEST_SETUP_SKIP:-} ]]; then
      mkdir -p "$OMVM_IMAGES/b-v0"
    fi ;;
  virt)
    if [[ $* == *--experimental-apple-services* ]]; then
      [[ -z ${TEST_APPLE_VIRT_FAIL:-} ]] || exit 1
      if [[ -z ${TEST_APPLE_VIRT_SKIP:-} ]]; then
        mkdir -p "$OMVM_IMAGES/vms/$2"
        touch "$OMVM_IMAGES/vms/$2/apple_services"
        touch "$TEST_VMDIR/apple_xml"
      fi
    else
      echo "virt-size RAM_GIB=${RAM_GIB:-} CPUS=${CPUS:-}" >>"$TEST_CALLS"
      [[ -z ${TEST_VIRT_FAIL:-} ]] || exit 1
      if [[ -z ${TEST_VIRT_SKIP:-} ]]; then
        touch "$TEST_VMDIR/exists"
      fi
    fi ;;
  ssh)
    if [[ $3 == true ]]; then
      [[ -z ${TEST_SSH_FAIL:-} ]] || exit 1
    else
      echo "\"IOPlatformUUID\" = \"11111111-2222-3333-4444-555555555555\""
    fi ;;
  stop) exit 0 ;;
esac'
stub virsh 'echo "virsh $*" >>"$TEST_CALLS"
case "$*" in
  *domstate*) echo "${TEST_VM_STATE:-running}" ;;
  *dumpxml*)
    if [[ -e $TEST_VMDIR/apple_xml ]]; then
      echo "relay-socket=/run/omvm-fairplay-managed-macos/fp.sock"
    fi ;;
  *start*) echo running >"$TEST_VMDIR/state" ;;
esac'
stub sudo '"$@"'
stub omarchy-notification-send 'printf "notify %s\n" "$*" >>"$TEST_CALLS"'
stub gum 'shift; while [[ $1 == --* ]]; do shift 2; done; printf "%s\n" "$@"'

# 1a. Stack install silent skip (pacman exits 0 without installing packages)
root=$test_tmp/root-skip-pkg
mkdir -p "$root/etc/omarchy" "$root/var/lib/pacman" "$root/boot/efi"
printf '[options]\n' >"$root/etc/pacman.conf"
printf '{"version":1,"requested_by":"installer"}\n' >"$root/etc/omarchy/macos-vm.enabled"
: >"$test_tmp/installed"
set +e
env -u HOME OMARCHY_MACOS_VM_ROOT="$root" OMARCHY_ESP="$root/boot/efi" OMARCHY_MACOS_VM_SKIP_HW=1 \
  OMARCHY_MACOS_VM_USERS="$stub_bin/users" OMARCHY_MACOS_VM_CREDENTIALS="$stub_bin/credentials" \
  OMARCHY_MACOS_VM_NETWORK_WAIT=0 TEST_CALLS="$calls" TEST_INSTALLED="$test_tmp/installed" \
  TEST_PACMAN_SKIP=1 PATH="$stub_bin:$PATH" bash "$setup_bin" >"$test_tmp/out" 2>&1
status=$?
set -e
(( status == 75 )) && [[ ! -e $root/var/lib/omarchy/macos-vm/done ]] &&
  grep -Fq 'stack=failed' "$root/var/lib/omarchy/macos-vm/stages" &&
  grep -Fq 'missing after install' "$root/var/lib/omarchy/macos-vm/last-error" ||
  fail "skipped pacman install fails closed without writing done" "status=$status $(cat "$test_tmp/out")"
pass "stack install silent skip exits non-zero, records stack=failed and leaves no done stamp"

# 1b. Failed omvm macos-step fails closed
root=$test_tmp/root-fail-step
mkdir -p "$root/etc/omarchy" "$root/var/lib/pacman" "$root/boot/efi"
printf '[options]\n' >"$root/etc/pacman.conf"
printf '{"version":1,"requested_by":"installer"}\n' >"$root/etc/omarchy/macos-vm.enabled"
: >"$test_tmp/installed"
set +e
env -u HOME OMARCHY_MACOS_VM_ROOT="$root" OMARCHY_ESP="$root/boot/efi" OMARCHY_MACOS_VM_SKIP_HW=1 \
  OMARCHY_MACOS_VM_USERS="$stub_bin/users" OMARCHY_MACOS_VM_CREDENTIALS="$stub_bin/credentials" \
  OMARCHY_MACOS_VM_NETWORK_WAIT=0 TEST_CALLS="$calls" TEST_INSTALLED="$test_tmp/installed" \
  TEST_MACOS_STEP_FAIL=1 PATH="$stub_bin:$PATH" bash "$setup_bin" >"$test_tmp/out" 2>&1
status=$?
set -e
(( status == 1 )) && [[ ! -e $root/var/lib/omarchy/macos-vm/done ]] &&
  grep -Fq 'macos_step=failed' "$root/var/lib/omarchy/macos-vm/stages" &&
  grep -Fq 'omvm macos-step failed' "$root/var/lib/omarchy/macos-vm/last-error" ||
  fail "failed omvm macos-step fails closed" "status=$status $(cat "$test_tmp/out")"
pass "failed omvm macos-step exits 1, records macos_step=failed and leaves no done stamp"

# Required host setup operations must finish before any completion stamp is written.
for host_failure in sysusers tmpfiles user-service vmxfer-service; do
  root=$test_tmp/root-fail-$host_failure
  mkdir -p "$root/etc/omarchy" "$root/var/lib/pacman" "$root/boot/efi"
  printf '[options]\n' >"$root/etc/pacman.conf"
  printf '{}\n' >"$root/etc/omarchy/macos-vm.enabled"
  : >"$test_tmp/installed"
  set +e
  env -u HOME OMARCHY_MACOS_VM_ROOT="$root" OMARCHY_ESP="$root/boot/efi" OMARCHY_MACOS_VM_SKIP_HW=1 \
    OMARCHY_MACOS_VM_USERS="$stub_bin/users" OMARCHY_MACOS_VM_CREDENTIALS="$stub_bin/credentials" \
    OMARCHY_MACOS_VM_NETWORK_WAIT=0 \
    TEST_HOST_FAIL="$host_failure" TEST_CALLS="$calls" TEST_INSTALLED="$test_tmp/installed" \
    PATH="$stub_bin:$PATH" bash "$setup_bin" >"$test_tmp/out" 2>&1
  status=$?
  set -e
  (( status == 1 )) && [[ ! -e $root/var/lib/omarchy/macos-vm/done ]] &&
    grep -Fxq 'host=failed' "$root/var/lib/omarchy/macos-vm/stages" ||
    fail "$host_failure failure must stop host setup" "status=$status $(cat "$test_tmp/out")"
  pass "$host_failure failure leaves host=failed and no completion stamp"
done

# 1c. Per-user setup launcher failure fails closed
uhome=$test_tmp/uhome-launcher-fail
mkdir -p "$uhome/.local/share/applications/macos-vm.desktop"
set +e
env -u XDG_STATE_HOME -u XDG_DATA_HOME HOME="$uhome" TEST_CALLS="$calls" PATH="$stub_bin:$PATH" \
  bash "$user_setup_bin" >"$test_tmp/out" 2>&1
status=$?
set -e
(( status == 1 )) && [[ ! -e $uhome/.local/state/omarchy-macos-vm/done ]] &&
  grep -Fq 'could not create or verify launcher' "$uhome/.local/state/omarchy-macos-vm/user-setup-error" ||
  fail "user-setup launcher failure must not write done" "status=$status $(cat "$test_tmp/out")"
pass "omarchy-macos-vm-user-setup fails closed when launcher creation fails"

# 1e. VMXFER mount failure clears stale vmxfer-ready and exits non-zero
root=$test_tmp/root-vmxfer-fail
mkdir -p "$root/var/lib/omarchy/macos-vm"
touch "$root/var/lib/omarchy/macos-vm/vmxfer-ready"
set +e
env OMARCHY_MACOS_VM_ROOT="$root" OMARCHY_MACOS_VM_VMXFER_MNT="$test_tmp/vmxfer-mnt" \
  OMARCHY_MACOS_VM_CREDENTIALS="$stub_bin/credentials" TEST_CALLS="$calls" \
  TEST_VMXFER_DEV=/dev/nvme0n1p3 TEST_MOUNT_FAIL=1 PATH="$stub_bin:$PATH" \
  bash "$vmxfer_bin" >"$test_tmp/out" 2>&1
status=$?
set -e
(( status == 1 )) && [[ ! -e $root/var/lib/omarchy/macos-vm/vmxfer-ready ]] &&
  grep -Fq 'cannot mount /dev/nvme0n1p3' "$root/var/lib/omarchy/macos-vm/vmxfer-error" ||
  fail "vmxfer mount failure must clear stale stamp and exit non-zero" "status=$status $(cat "$test_tmp/out")"
pass "omarchy-macos-vm-vmxfer mount failure clears stale stamp, records error and exits 1"

# --- Part 2: CLI create / progress / status / launch / login fail-closed -----

state=$test_tmp/state
vm=$test_tmp/vm
home=$test_tmp/home
images=$home/.local/share/omvm/images
kvm_param=$test_tmp/emulate_nisv_ldst
marker=$test_tmp/marker
apple_sep_conf=$test_tmp/apple/sep-identity.conf
apple_template=$test_tmp/apple/apple-helpers.template.json
apple_qemu=$test_tmp/apple/qemu-system-aarch64
apple_helper=$test_tmp/apple/apple-helper
user_state=$home/.local/state/omarchy-macos-vm
progress=$user_state/progress
stages=$user_state/stages
vm_created=$user_state/vm-created
desktop_file=$home/.local/share/applications/macos-vm.desktop
# Apple services are verified on the J314c only; the other board shares its SoC.
printf 'apple,j314c\0apple,t6001\0apple,arm-platform\0' >"$test_tmp/compatible-j314c"
printf 'apple,j316c\0apple,t6001\0apple,arm-platform\0' >"$test_tmp/compatible-j316c"
board=$test_tmp/compatible-j314c

# Both opt-in KVM switches on, as after omvm kvm-params apply and a restart.
kvm_on() { printf 'Y\n' >"$kvm_param"; printf 'Y\n' >"${kvm_param%/*}/apple_pauth"; }

reset_cli() {
  rm -rf "$state" "$vm" "$home" "$kvm_param" "${kvm_param%/*}/apple_pauth" "$marker" "$test_tmp/apple" "$test_tmp/run"
  mkdir -p "$state" "$vm" "$home" "$test_tmp/run"
  : >"$calls"
}

run_cli() {
  : >"$calls"
  set +e
  env PATH="$stub_bin:$PATH" TEST_CALLS="$calls" TEST_VMDIR="$vm" \
    HOME="$home" XDG_CONFIG_HOME="$home/.config" XDG_STATE_HOME="$home/.local/state" XDG_DATA_HOME="$home/.local/share" \
    XDG_RUNTIME_DIR="$test_tmp/run" OMVM_IMAGES="$images" OMARCHY_MACOS_VM_STATE="$state" \
    OMARCHY_MACOS_VM_MARKER="$marker" OMARCHY_APPLE_COMPATIBLE="$board" \
    OMARCHY_MACOS_VM_APPLE_SEP_CONF="$apple_sep_conf" \
    OMARCHY_MACOS_VM_APPLE_TEMPLATE="$apple_template" \
    OMVM_APPLE_QEMU="$apple_qemu" \
    OMARCHY_MACOS_VM_APPLE_HELPER="$apple_helper" \
    OMARCHY_MACOS_VM_KVM_PARAM="$kvm_param" OMARCHY_MACOS_VM_REQUIRED_GB="${TEST_REQUIRED_GB-0}" OMARCHY_MACOS_VM_NOTIFY_WAIT=0 \
    OMARCHY_MACOS_VM_NO_LAUNCH=1 OMARCHY_MACOS_VM_PROGRESS_POLL=0 \
    bash "$cli" "$@" >"$test_tmp/out" 2>&1
  status=$?
  set -e
}

run_login_cli() {
  : >"$calls"
  set +e
  env PATH="$stub_bin:$PATH" TEST_CALLS="$calls" TEST_VMDIR="$vm" \
    HOME="$home" XDG_CONFIG_HOME="$home/.config" XDG_STATE_HOME="$home/.local/state" XDG_DATA_HOME="$home/.local/share" \
    OMVM_IMAGES="$images" OMARCHY_MACOS_VM_STATE="$state" \
    OMARCHY_MACOS_VM_MARKER="$marker" OMARCHY_APPLE_COMPATIBLE="$board" \
    OMARCHY_MACOS_VM_APPLE_SEP_CONF="$apple_sep_conf" \
    OMARCHY_MACOS_VM_APPLE_TEMPLATE="$apple_template" \
    OMVM_APPLE_QEMU="$apple_qemu" \
    OMARCHY_MACOS_VM_KVM_PARAM="$kvm_param" OMARCHY_MACOS_VM_NOTIFY_WAIT=0 \
    bash "$login_bin" >"$test_tmp/login_out" 2>&1
  login_status=$?
  set -e
}

pval() { sed -n "s/^$1=//p" "$progress" 2>/dev/null | tail -1; }
sval() { sed -n "s/^$1=//p" "$stages" 2>/dev/null | tail -1; }

assert_not_ready() {
  local label=$1
  [[ ! -e $vm_created ]] || fail "$label: vm-created must not exist" "$(cat "$test_tmp/out")"
  ! grep -q '^notify macOS VM ready' "$calls" || fail "$label: must not send ready notification" "$(cat "$calls")"
  [[ $(pval stage) != ready ]] || fail "$label: progress stage must not be ready" "$(cat "$progress")"
}

install_apple_prereqs() {
  mkdir -p "$test_tmp/apple" "$home/.config/omvm/apple-services"
  echo 'SEP_IDENTITY_PUBLIC_KEY=/var/lib/sep.pub' >"$apple_sep_conf"
  echo '{"provider":{}}' >"$apple_template"
  echo '{"socket":"/run/omvm-identity/sep.sock"}' >"$home/.config/omvm/apple-services/identity-provider.json"
  printf '#!/bin/bash\nexit 0\n' >"$apple_qemu"; chmod +x "$apple_qemu"
  printf '#!/bin/bash\necho "apple-helper $*" >>"$TEST_CALLS"\n[[ -z ${TEST_APPLE_HELPER_FAIL:-} ]]\n' >"$apple_helper"
  chmod +x "$apple_helper"
}

# 2a. Stack not installed -> create fails closed
reset_cli
printf 'stage=failed\nfailed_stage=stack\n' >"$state/status"
printf 'pacman -U failed\n' >"$state/last-error"
run_cli create --auto
(( status == 1 )) && [[ $(pval stage) == failed && $(pval failed_stage) == stack && $(sval stack) == failed ]] &&
  grep -Fq 'pacman -U failed' "$test_tmp/out" ||
  fail "missing stack done must fail closed with stack diagnostic" "status=$status $(cat "$test_tmp/out"; cat "$progress")"
assert_not_ready "missing stack"
run_cli progress
(( status == 1 )) && grep -Fq 'pacman -U failed' "$test_tmp/out" && ! grep -Fq 'macOS VM ready' "$test_tmp/out" ||
  fail "progress must show stack failure" "$(cat "$test_tmp/out")"
run_cli status
(( status == 1 )) && grep -Fq 'pacman -U failed' "$test_tmp/out" || fail "status must report stack failure" "$(cat "$test_tmp/out")"
pass "stack install failure stops create, progress, and status with diagnostics"

# 2b. VMXFER ingest failure & silent skip
reset_cli
touch "$state/done" "$state/vmxfer-ready"; kvm_on
TEST_INGEST_FAIL=1 run_cli create --auto
(( status == 1 )) && [[ $(pval stage) == failed && $(pval failed_stage) == ingest && $(sval ingest) == failed ]] ||
  fail "omvm ingest failure must fail closed" "status=$status $(cat "$test_tmp/out"; cat "$progress")"
assert_not_ready "ingest fail"

reset_cli
touch "$state/done" "$state/vmxfer-ready"; kvm_on
TEST_INGEST_SKIP=1 run_cli create --auto
(( status == 1 )) && [[ $(pval stage) == failed && $(pval failed_stage) == ingest && $(sval ingest) == skipped ]] &&
  grep -Fq '.ingested' "$progress" ||
  fail "omvm ingest silent skip must fail closed" "status=$status $(cat "$test_tmp/out"; cat "$progress")"
assert_not_ready "ingest skip"
pass "vmxfer ingest failure and silent skip both fail closed with ingest diagnostics"

# 2c. Unpatched kernel (emulate_nisv_ldst missing) fails closed
reset_cli
touch "$state/done" "$state/vmxfer-ready"
run_cli create --auto
(( status == 1 )) && [[ $(pval stage) == failed && $(pval failed_stage) == kernel && $(sval kernel) == failed ]] &&
  grep -Fq 'KVM support' "$test_tmp/out" && ! grep -qi 'linux-aurora-vmapple\|limine' "$test_tmp/out" ||
  fail "missing emulate_nisv_ldst must fail closed with kernel diagnostic" "status=$status $(cat "$test_tmp/out"; cat "$progress")"
assert_not_ready "missing kvm support"
run_cli progress
(( status == 1 )) && grep -Fq 'Failed (kernel)' "$test_tmp/out" && ! grep -Fq 'macOS VM ready' "$test_tmp/out" ||
  fail "progress on unpatched kernel must show Failed (kernel) and never claim ready" "$(cat "$test_tmp/out")"
run_cli status
(( status == 1 )) && grep -Fq 'stage: kernel' "$test_tmp/out" ||
  fail "status on unpatched kernel must report stage: kernel" "$(cat "$test_tmp/out")"
run_login_cli
(( login_status == 0 )) && grep -q '^notify .*KVM support missing' "$calls" && ! grep -q '^systemd-run' "$calls" &&
  [[ ! -e $vm_created ]] ||
  fail "login on unpatched kernel must diagnose missing KVM support without launching create" "status=$login_status $(cat "$calls")"
pass "unpatched kernel exits 1, records kernel=failed, diagnoses missing KVM support and never reports ready"

# 2d. omvm setup failure & silent skip
reset_cli
touch "$state/done" "$state/vmxfer-ready"; kvm_on
TEST_SETUP_FAIL=1 run_cli create --auto
(( status == 1 )) && [[ $(pval stage) == failed && $(pval failed_stage) == setup && $(sval setup) == failed ]] ||
  fail "omvm setup failure must fail closed" "status=$status $(cat "$test_tmp/out"; cat "$progress")"
assert_not_ready "setup fail"

reset_cli
touch "$state/done" "$state/vmxfer-ready"; kvm_on
TEST_SETUP_SKIP=1 run_cli create --auto
(( status == 1 )) && [[ $(pval stage) == failed && $(pval failed_stage) == setup && $(sval setup) == skipped ]] &&
  grep -Fq '*-v0' "$progress" ||
  fail "omvm setup silent skip must fail closed" "status=$status $(cat "$test_tmp/out"; cat "$progress")"
assert_not_ready "setup skip"
pass "omvm setup failure and silent skip both fail closed with setup diagnostics"

# 2e. omvm virt failure & silent skip
reset_cli
touch "$state/done" "$state/vmxfer-ready"; kvm_on
TEST_VIRT_FAIL=1 run_cli create --auto
(( status == 1 )) && [[ $(pval stage) == failed && $(pval failed_stage) == virt && $(sval virt) == failed ]] ||
  fail "omvm virt failure must fail closed" "status=$status $(cat "$test_tmp/out"; cat "$progress")"
assert_not_ready "virt fail"

reset_cli
touch "$state/done" "$state/vmxfer-ready"; kvm_on
TEST_VIRT_SKIP=1 run_cli create --auto
(( status == 1 )) && [[ $(pval stage) == failed && $(pval failed_stage) == virt && $(sval virt) == skipped ]] &&
  grep -Fq 'without defining VM' "$progress" ||
  fail "omvm virt silent skip must fail closed" "status=$status $(cat "$test_tmp/out"; cat "$progress")"
assert_not_ready "virt skip"
pass "omvm virt failure and silent skip both fail closed with virt diagnostics"

# 2f. Launcher creation failure (even though vm_exists is now true!)
reset_cli
touch "$state/done" "$state/vmxfer-ready"; kvm_on
mkdir -p "$desktop_file"
run_cli create --auto
(( status == 1 )) && [[ $(pval stage) == failed && $(pval failed_stage) == launcher && $(sval launcher) == failed ]] ||
  fail "launcher creation failure must fail closed" "status=$status $(cat "$test_tmp/out"; cat "$progress")"
assert_not_ready "launcher fail"
run_cli progress
(( status == 1 )) && grep -Fq 'Failed (launcher)' "$test_tmp/out" && ! grep -Fq 'macOS VM ready' "$test_tmp/out" ||
  fail "progress must NOT report ready when launcher failed despite vm_exists" "$(cat "$test_tmp/out")"
run_cli status
(( status == 1 )) && grep -Fq 'stage: launcher' "$test_tmp/out" ||
  fail "status must fail when launcher failed despite vm_exists" "$(cat "$test_tmp/out")"
run_cli launch
(( status == 1 )) && grep -Fq 'failed at launcher' "$test_tmp/out" ||
  fail "launch must refuse incomplete VM when launcher failed" "$(cat "$test_tmp/out")"
run_login_cli
(( login_status == 1 )) && [[ ! -e $vm_created ]] ||
  fail "login helper must NOT write vm-created when launcher failed" "status=$login_status $(cat "$test_tmp/login_out")"
# Fix launcher collision and retry -> succeeds cleanly
rmdir "$desktop_file"
run_cli create --auto
(( status == 0 )) && [[ -s $vm_created && $(pval stage) == ready && $(sval launcher) == ok ]] ||
  fail "retrying create after fixing launcher must finish ready" "status=$status $(cat "$test_tmp/out"; cat "$progress")"
pass "launcher creation failure fails closed across create/progress/status/launch/login and recovers on retry"

# 2g. Requested Apple services skipped due to missing prerequisites (flag, marker, and partial files)
reset_cli
touch "$state/done" "$state/vmxfer-ready"; kvm_on
run_cli create --auto --apple-services
(( status == 1 )) && [[ $(pval stage) == failed && $(pval failed_stage) == apple_services && $(pval tier) == apple-services && $(sval apple_services) == skipped ]] &&
  grep -Fq 'prerequisites are missing' "$progress" && grep -Fq 'apple-services import' "$progress" ||
  fail "requested apple-services with missing prereqs must fail closed" "status=$status $(cat "$test_tmp/out"; cat "$progress")"
assert_not_ready "apple-services missing prereqs via flag"
run_cli progress
(( status == 1 )) && grep -Fq 'Failed (apple_services)' "$test_tmp/out" && ! grep -Fq 'macOS VM ready' "$test_tmp/out" ||
  fail "progress must NOT report ready when requested apple-services was skipped" "$(cat "$test_tmp/out")"
run_cli status
(( status == 1 )) && grep -Fq 'stage: apple_services' "$test_tmp/out" ||
  fail "status must fail when requested apple-services was skipped" "$(cat "$test_tmp/out")"
run_cli launch
(( status == 1 )) || fail "launch must fail when requested apple-services was skipped" "$(cat "$test_tmp/out")"
run_login_cli
(( login_status == 1 )) && [[ ! -e $vm_created ]] ||
  fail "login helper must NOT write vm-created when apple-services was skipped" "status=$login_status"

# Partial host apple-services files (only sep-identity.conf present) must also fail closed, never silently skip
reset_cli
touch "$state/done" "$state/vmxfer-ready"; kvm_on
mkdir -p "$test_tmp/apple"
echo 'SEP_IDENTITY_PUBLIC_KEY=/var/lib/sep.pub' >"$apple_sep_conf"
run_cli create --auto
(( status == 1 )) && [[ $(pval stage) == failed && $(pval failed_stage) == apple_services && $(sval apple_services) == skipped ]] ||
  fail "partial apple-services prereqs must fail closed instead of silently skipping" "status=$status $(cat "$test_tmp/out"; cat "$progress")"
assert_not_ready "partial apple-services prereqs"

# Marker-requested apple-services with missing prereqs must also fail closed
reset_cli
touch "$state/done" "$state/vmxfer-ready"; kvm_on
printf '{"version":1,"requested_by":"installer","apple_services":true}\n' >"$marker"
run_cli create --auto
(( status == 1 )) && [[ $(pval stage) == failed && $(pval failed_stage) == apple_services && $(sval apple_services) == skipped ]] ||
  fail "marker-requested apple-services with missing prereqs must fail closed" "status=$status $(cat "$test_tmp/out"; cat "$progress")"
assert_not_ready "marker apple-services missing prereqs"
pass "requested/partial Apple services with missing prerequisites fails closed across all views"

# 2h. Requested Apple services enablement fails (helper error) & silent skip (virt omits apple_services)
reset_cli
touch "$state/done" "$state/vmxfer-ready"; kvm_on
install_apple_prereqs
TEST_APPLE_HELPER_FAIL=1 run_cli create --auto --apple-services
(( status == 1 )) && [[ $(pval stage) == failed && $(pval failed_stage) == apple_services && $(sval apple_services) == failed ]] ||
  fail "apple-services enablement error must fail closed" "status=$status $(cat "$test_tmp/out"; cat "$progress")"
assert_not_ready "apple-services helper fail"
run_cli progress
(( status == 1 )) && grep -Fq 'Apple services enablement' "$test_tmp/out" && ! grep -Fq 'macOS VM ready' "$test_tmp/out" ||
  fail "progress must show Apple services failure" "$(cat "$test_tmp/out")"

reset_cli
touch "$state/done" "$state/vmxfer-ready"; kvm_on
install_apple_prereqs
TEST_APPLE_VIRT_SKIP=1 run_cli create --auto --apple-services
(( status == 1 )) && [[ $(pval stage) == failed && $(pval failed_stage) == apple_services ]] ||
  fail "apple-services silent skip (no relay XML / marker) must fail closed" "status=$status $(cat "$test_tmp/out"; cat "$progress")"
assert_not_ready "apple-services silent skip"

# Retry with working Apple services -> completes cleanly with Apple services tier ready
run_cli create --auto --apple-services
(( status == 0 )) && [[ -s $vm_created && $(pval stage) == ready && $(pval percent) == 100 &&
  $(pval tier) == apple-services && $(sval apple_services) == ok && $(sval launcher) == ok ]] ||
  fail "clean apple-services retry must succeed and report ready" "status=$status $(cat "$test_tmp/out"; cat "$progress"; cat "$stages")"
run_cli progress
(( status == 0 )) && grep -Fq 'macOS VM ready: open it from Super + Space' "$test_tmp/out" &&
  grep -Fq 'Apple services: enabled' "$test_tmp/out" ||
  fail "progress must show ready with Apple services enabled" "$(cat "$test_tmp/out")"
run_cli status
(( status == 0 )) && grep -Fq 'Apple services: enabled' "$test_tmp/out" ||
  fail "status must show Apple services enabled" "$(cat "$test_tmp/out")"
pass "Apple services failure/skip fails closed, and clean Apple services run reports ready only after verification"

# 2i. Stale stage=ready must still fail closed if a required artifact disappears
rm -f "$desktop_file"
run_cli progress
(( status == 1 )) && grep -Fq 'VM is not ready' "$test_tmp/out" && ! grep -Fq 'macOS VM ready' "$test_tmp/out" ||
  fail "progress must not trust stale stage=ready when launcher is missing" "$(cat "$test_tmp/out")"
run_cli status
(( status == 1 )) && grep -Fq 'incomplete' "$test_tmp/out" ||
  fail "status must fail closed when launcher is missing" "$(cat "$test_tmp/out")"
pass "progress and status fail closed even if progress file has stale stage=ready"

# 2j. Clean full basic-tier setup run (no Apple services requested/present)
reset_cli
touch "$state/done" "$state/vmxfer-ready"; kvm_on
run_cli create --auto
(( status == 0 )) || fail "clean basic-tier create must succeed" "status=$status $(cat "$test_tmp/out")"
[[ -s $vm_created && $(pval stage) == ready && $(pval percent) == 100 && $(pval tier) == basic ]] ||
  fail "clean basic-tier run must write vm-created and ready progress" "$(cat "$progress")"
for st in stack credentials ingest kernel setup virt launcher; do
  [[ $(sval "$st") == ok ]] || fail "clean basic-tier run must record $st=ok" "$(cat "$stages")"
done
[[ $(sval apple_services) == not-requested ]] || fail "clean basic-tier run must record apple_services=not-requested" "$(cat "$stages")"
grep -q '^notify macOS VM ready — open it from Super+Space' "$calls" ||
  fail "clean basic-tier run must send ready notification" "$(cat "$calls")"
run_cli progress
(( status == 0 )) && grep -Fq 'macOS VM ready: open it from Super + Space' "$test_tmp/out" &&
  ! grep -Fq 'Apple services: enabled' "$test_tmp/out" ||
  fail "clean basic-tier progress must report basic ready without claiming Apple services" "$(cat "$test_tmp/out")"
run_cli status
(( status == 0 )) && ! grep -Fq 'Apple services: enabled' "$test_tmp/out" ||
  fail "clean basic-tier status must succeed without claiming Apple services" "$(cat "$test_tmp/out")"
pass "clean full basic-tier run writes ready only after all required basic stages succeed"

# Existing domains and stale ready markers do not replace required stage evidence.
rm -f "$stages" "$vm_created"
run_login_cli
(( login_status == 1 )) && [[ ! -e $vm_created ]] ||
  fail "login must not manufacture completion evidence for an unverified domain"
run_cli status
(( status == 1 )) && grep -Fq 'incomplete' "$test_tmp/out" ||
  fail "status must reject an existing domain with missing stage evidence" "$(cat "$test_tmp/out")"
run_cli create --auto
(( status == 0 )) || fail "create must recover missing readiness evidence" "$(cat "$test_tmp/out")"
printf 'launcher=pending\n' >>"$stages"
run_login_cli
(( login_status == 1 )) || fail "login must reject a pending required stage"
run_cli status
(( status == 1 )) || fail "status must reject a pending required stage"
run_cli progress
(( status == 1 )) && ! grep -Fq 'macOS VM ready: open it' "$test_tmp/out" ||
  fail "progress must reject a pending required stage" "$(cat "$test_tmp/out")"
run_cli launch
(( status == 1 )) && ! grep -q '^omvm start ' "$calls" ||
  fail "launch must not start a VM with a pending required stage"
pass "missing and pending stage evidence is rejected across login, status, progress and launch"

# Optional tools do not opt a basic VM into Apple services.
reset_cli
touch "$state/done" "$state/vmxfer-ready"; kvm_on
mkdir -p "$test_tmp/apple"
printf '#!/bin/bash\nexit 0\n' >"$apple_qemu"
chmod +x "$apple_qemu"
printf '{"provider":{}}\n' >"$apple_template"
run_cli create --auto
(( status == 0 )) && [[ $(pval tier) == basic && $(sval apple_services) == not-requested ]] ||
  fail "inert optional Apple tools must not opt into Apple services" "$(cat "$test_tmp/out")"
run_login_cli
(( login_status == 0 )) || fail "login must accept verified basic VM with inert optional tools"
pass "inert optional Apple helper binaries and templates keep the basic tier"

# Explicit basic selection takes precedence over a partially imported legacy tier.
printf '{"tier":"basic"}\n' >"$marker"
printf 'partial legacy configuration\n' >"$apple_sep_conf"
rm -f "$vm_created"
run_cli create --auto
(( status == 0 )) && [[ $(pval tier) == basic ]] ||
  fail "explicit basic tier must ignore unused legacy Apple configuration" "$(cat "$test_tmp/out")"
run_login_cli
(( login_status == 0 )) || fail "login must respect explicit basic tier"
rm -f "$marker" "$vm_created"
run_cli create --auto
(( status == 1 )) && [[ $(pval failed_stage) == apple_services ]] ||
  fail "partially imported legacy identity must still fail closed without explicit basic selection" "$(cat "$test_tmp/out")"
pass "explicit basic tier wins while partial legacy Apple setup still fails closed"

# 2k. Apple services on another board: refused when asked for, basic VM otherwise.
board=$test_tmp/compatible-j316c
reset_cli
touch "$state/done" "$state/vmxfer-ready"; kvm_on
install_apple_prereqs
run_cli create --auto --apple-services
(( status == 1 )) && grep -Fq 'supported only on the J314c (MacBookPro18,4' "$test_tmp/out" &&
  [[ ! -e $progress && ! -e $vm_created ]] && ! grep -q 'apple-helper\|^omvm ' "$calls" ||
  fail "create --apple-services on another board must refuse before changing anything" "status=$status $(cat "$test_tmp/out"; cat "$calls")"
for cmd in import enable; do
  run_cli apple-services "$cmd" old-root
  (( status == 1 )) && grep -Fq 'supported only on the J314c' "$test_tmp/out" && ! grep -q 'apple-helper' "$calls" ||
    fail "apple-services $cmd on another board must refuse without running the helper" "status=$status $(cat "$test_tmp/out"; cat "$calls")"
done
printf '{"version":1,"requested_by":"installer","apple_services":true}\n' >"$marker"
run_cli create --auto
(( status == 0 )) && [[ -s $vm_created && $(pval stage) == ready && $(pval tier) == basic && $(sval apple_services) == unsupported-board ]] &&
  grep -Fq 'supported only on the J314c' "$test_tmp/out" && ! grep -q 'apple-helper\|experimental-apple-services' "$calls" ||
  fail "a marker request on another board must finish the basic VM without Apple services" "status=$status $(cat "$test_tmp/out"; cat "$progress"; cat "$stages")"
run_login_cli
(( login_status == 0 )) || fail "login must accept the basic VM on another board" "$(cat "$test_tmp/login_out")"
run_cli status
(( status == 0 )) && ! grep -Fq 'Apple services: enabled' "$test_tmp/out" ||
  fail "status on another board must report the basic VM without Apple services" "$(cat "$test_tmp/out")"
board=$test_tmp/compatible-j314c
pass "Apple services are refused on other boards, and a request there still finishes the basic VM"

# 2l. With no saved settings the VM is sized from this host, never a fixed 16G and 8 cores.
reset_cli
touch "$state/done" "$state/vmxfer-ready"; kvm_on
printf 'MemTotal:        8388608 kB\n' >"$test_tmp/meminfo-8g"
stub nproc 'echo 8'
OMARCHY_MACOS_VM_MEMINFO="$test_tmp/meminfo-8g" run_cli create
(( status == 0 )) && grep -Fxq 'virt-size RAM_GIB=4 CPUS=6' "$calls" ||
  fail "an 8G, 8-core host without saved settings gets a 4G, 6-core VM" "status=$status $(cat "$test_tmp/out"; cat "$calls")"
pass "unsaved VM size follows the host (half the RAM, all but two cores)"

# 2m. Nothing on VMXFER or imported: create, by hand or at login, waits for the
# macOS step (exit 3) and records no failure, with or without a defined VM.
for mode in --auto manual; do
  for defined in no yes; do
    label="create ($mode, VM defined: $defined) with nothing on VMXFER"
    reset_cli
    touch "$state/done"; kvm_on
    printf '1. Do the macOS step\n' >"$state/next-steps.txt"
    [[ $defined == no ]] || touch "$vm/exists"
    if [[ $mode == manual ]]; then run_cli create; else run_cli create --auto; fi
    (( status == 3 )) && [[ $(pval stage) == waiting-for-macos-step && $(sval stack) == ok && $(sval ingest) == waiting ]] &&
      ! grep -Eq '=(failed|skipped)$' "$stages" && ! grep -q '^omvm \(ingest\|setup\|virt\)' "$calls" &&
      grep -q '^notify macOS VM: one step in macOS' "$calls" && ! grep -q '^notify .*failed' "$calls" ||
      fail "$label waits for the macOS step" "status=$status $(cat "$test_tmp/out"; cat "$progress" "$stages" "$calls")"
    assert_not_ready "$label"
    if [[ $defined == yes ]]; then
      [[ -e $vm/exists ]] && grep -Fq "The macOS VM macos is defined, but no restored macOS VM" "$test_tmp/out" ||
        fail "$label keeps the VM and says it is defined" "$(cat "$test_tmp/out")"
    else
      ! grep -Fq 'is defined' "$test_tmp/out" || fail "$label does not claim a defined VM" "$(cat "$test_tmp/out")"
    fi
    run_cli progress
    (( status == 0 )) && grep -Fq 'Waiting for the macOS step' "$test_tmp/out" && grep -q 'Next: ' "$test_tmp/out" ||
      fail "$label: the progress view ends at the wait" "status=$status $(cat "$test_tmp/out")"
    run_cli status
    (( status == 1 )) && grep -q '^Next: ' "$test_tmp/out" && ! grep -Fq 'failed' "$test_tmp/out" &&
      { [[ $defined == no ]] || grep -Fxq 'Then: omarchy-macos-vm create' "$test_tmp/out"; } ||
      fail "$label: status names the macOS step" "status=$status $(cat "$test_tmp/out")"
  done
done
pass "with nothing on VMXFER, create by hand and --auto wait for the macOS step (exit 3) without recording a failure"

# 2m-launch. The launcher on a defined VM waiting for the macOS step names the
# step (exit 0) instead of a failed setup; failures, a running create and VMXFER
# being ready keep the incomplete-setup refusal.
reset_cli
touch "$state/done" "$vm/exists"; kvm_on
printf '1. Do the macOS step\n' >"$state/next-steps.txt"
run_cli create
(( status == 3 )) || fail "a defined VM waits for the macOS step before launch" "status=$status $(cat "$test_tmp/out")"
run_cli launch
(( status == 0 )) && grep -Fq 'The macOS VM macos is defined, but no restored macOS VM is on VMXFER or imported yet' "$test_tmp/out" &&
  grep -Fq '1. Do the macOS step' "$test_tmp/out" && grep -q '^notify macOS VM: one step in macOS' "$calls" &&
  ! grep -q '^notify -u critical' "$calls" && ! grep -q '^omvm \(start\|show\)' "$calls" && ! grep -Fq 'incomplete' "$test_tmp/out" ||
  fail "launch of a defined VM waiting for the macOS step names the step" "status=$status $(cat "$test_tmp/out" "$calls")"
TEST_CREATING=1 run_cli launch
(( status == 1 )) && grep -Fq 'setup is incomplete' "$test_tmp/out" && ! grep -q '^omvm start' "$calls" ||
  fail "launch while create runs keeps the incomplete refusal" "status=$status $(cat "$test_tmp/out")"
touch "$state/vmxfer-ready"
run_cli launch
(( status == 1 )) && grep -Fq 'setup is incomplete' "$test_tmp/out" && ! grep -q '^omvm start' "$calls" ||
  fail "launch with VMXFER ready keeps the incomplete refusal" "status=$status $(cat "$test_tmp/out")"
TEST_INGEST_FAIL=1 run_cli create
(( status == 1 )) && [[ $(sval ingest) == failed ]] || fail "ingest failure on a defined VM" "status=$status $(cat "$test_tmp/out")"
rm -f "$state/vmxfer-ready"
run_cli launch
(( status == 1 )) && grep -Fq 'failed at ingest' "$test_tmp/out" && grep -q '^notify -u critical macOS VM setup incomplete' "$calls" &&
  ! grep -q '^omvm start' "$calls" || fail "launch after a failed ingest still reports the failure" "status=$status $(cat "$test_tmp/out" "$calls")"
pass "launch of a defined VM waiting for the macOS step names the step; failures and a running create are unchanged"

# 2n. The login step: a defined VM waiting for the macOS step is not a failed
# setup, create runs once VMXFER is ready, and exit 3 is a success for systemd.
stub omarchy-macos-vm 'exit 0'
reset_cli
touch "$state/done" "$vm/exists"; kvm_on
run_cli create --auto
(( status == 3 )) || fail "a defined VM waits for the macOS step" "status=$status $(cat "$test_tmp/out")"
run_login_cli
(( login_status == 0 )) && ! grep -q '^notify' "$calls" && ! grep -q '^systemd-run' "$calls" ||
  fail "login leaves a defined VM that waits for the macOS step alone" "status=$login_status $(cat "$test_tmp/login_out" "$calls")"
touch "$state/vmxfer-ready"
run_login_cli
(( login_status == 0 )) && grep -q '^systemd-run --user --unit=omarchy-macos-vm-creating .*--property=SuccessExitStatus=2 3 .*omarchy-macos-vm create --auto' "$calls" ||
  fail "login finishes a defined VM once VMXFER is ready" "status=$login_status $(cat "$test_tmp/login_out" "$calls")"
rm -f "$vm/exists"
run_login_cli
(( login_status == 0 )) && grep -q '^systemd-run .*--property=SuccessExitStatus=2 3 .*create --auto' "$calls" ||
  fail "login treats exit 2 and 3 of create as success" "status=$login_status $(cat "$calls")"
reset_cli
touch "$state/done" "$state/vmxfer-ready" "$vm/exists"; kvm_on
mkdir -p "$user_state"; printf 'stack=ok\ningest=failed\n' >"$stages"
run_login_cli
(( login_status == 1 )) && grep -q '^notify .*macOS VM setup incomplete' "$calls" && ! grep -q '^systemd-run' "$calls" ||
  fail "login still reports a failed setup of a defined VM" "status=$login_status $(cat "$calls")"
rm -f "$stub_bin/omarchy-macos-vm"
pass "login waits quietly for the macOS step, finishes the VM once VMXFER is ready and still reports failures"

# 2o. A saved RAM or core count is used only when it is a whole number the
# install would offer on this host (32G, 10 cores); anything else gets the default.
printf 'MemTotal:        33554432 kB\n' >"$test_tmp/meminfo-32g"
stub nproc 'echo 10'
while IFS='|' read -r saved_ram saved_cpus want_ram want_cpus; do
  reset_cli
  touch "$state/done" "$state/vmxfer-ready"; kvm_on
  mkdir -p "$home/.config/omarchy"
  printf 'RAM_GIB=%s\nCPUS=%s\n' "$saved_ram" "$saved_cpus" >"$home/.config/omarchy/macos-vm.conf"
  OMARCHY_MACOS_VM_MEMINFO="$test_tmp/meminfo-32g" run_cli create
  (( status == 0 )) && grep -Fxq "virt-size RAM_GIB=$want_ram CPUS=$want_cpus" "$calls" ||
    fail "saved RAM '$saved_ram' and cores '$saved_cpus' define a ${want_ram}G, $want_cpus-core VM" "status=$status $(cat "$test_tmp/out"; grep virt-size "$calls")"
done <<'CASES'
08|04|8|4
31|10|31|10
4|1|4|1
||16|8
abc|x1|16|8
2|0|16|8
32|11|16|8
1234567|999|16|8
12.5|-3|16|8
8G|+4|16|8
CASES
stub nproc 'echo 8'
pass "saved RAM and cores outside what the install offers fall back to the host default"

# 2p. OMARCHY_MACOS_VM_REQUIRED_GB: a plain decimal, else the 80 GB default.
stub df 'printf "Filesystem 1024-blocks Used Available Capacity Mounted on\nfixture 0 0 %s 0%% /\n" $((50 * 1048576))'
while IFS='|' read -r required want; do
  reset_cli
  touch "$state/done" "$state/vmxfer-ready"; kvm_on
  TEST_REQUIRED_GB=$required run_cli create
  if [[ $want == ok ]]; then
    (( status == 0 )) && [[ $(pval stage) == ready ]] ||
      fail "with 50 GB free, required '$required' lets create go on" "status=$status $(cat "$test_tmp/out")"
  else
    (( status == 1 )) && [[ $(pval failed_stage) == ingest ]] && grep -Fq "50GB free; the macOS VM needs ${want}GB" "$test_tmp/out" &&
      ! grep -q '^omvm ingest' "$calls" ||
      fail "with 50 GB free, required '$required' needs ${want} GB" "status=$status $(cat "$test_tmp/out")"
  fi
done <<'CASES'
040|ok
50|ok
0|ok
51|51
|80
abc|80
-5|80
1234567|80
CASES
rm -f "$stub_bin/df"
pass "the required free space is a plain decimal, else 80 GB"

# 2q. The boot wait stays within OMARCHY_MACOS_VM_BOOT_TIMEOUT (a positive
# decimal, else 180 s) on a fake clock, where every probe takes its full allowance.
real_date=$(command -v date)
clock=$test_tmp/clock
stub timeout 'echo "probe $1" >>"$TEST_CALLS"; echo $(( $(<"$TEST_CLOCK") + $1 )) >"$TEST_CLOCK"; shift; "$@"'
stub sleep 'echo "sleep $1" >>"$TEST_CALLS"; echo $(( $(<"$TEST_CLOCK") + $1 )) >"$TEST_CLOCK"'
stub date 'if [[ $1 == +%s ]]; then [[ -z ${TEST_CLOCK_BROKEN:-} ]] && cat "$TEST_CLOCK"; else exec "$TEST_REAL_DATE" "$@"; fi'
reset_cli
touch "$state/done" "$state/vmxfer-ready"; kvm_on
echo 1000 >"$clock"
TEST_CLOCK=$clock TEST_REAL_DATE=$real_date run_cli create
(( status == 0 )) || fail "a ready VM for the boot wait" "$(cat "$test_tmp/out")"
sum_calls() { awk -v kind="$1" '$1 == kind {total += $2} END {print total + 0}' "$calls"; }
while IFS='|' read -r boot_timeout deadline broken; do
  label="boot timeout '$boot_timeout'${broken:+ with no clock}"
  echo 1000 >"$clock"
  TEST_CLOCK=$clock TEST_REAL_DATE=$real_date TEST_CLOCK_BROKEN=$broken TEST_SSH_FAIL=1 \
    OMARCHY_MACOS_VM_BOOT_TIMEOUT=$boot_timeout run_cli launch --keep-alive
  elapsed=$(( $(<"$clock") - 1000 ))
  (( status == 0 )) && grep -Fq 'has not answered over SSH yet' "$test_tmp/out" &&
    (( elapsed <= deadline && elapsed >= deadline - 1 )) &&
    ! awk '($1 == "probe" && ($2 < 1 || $2 > 8)) || ($1 == "sleep" && ($2 < 1 || $2 > 3)) {bad = 1} END {exit !bad}' "$calls" ||
    fail "$label waits ${deadline} s at most" "status=$status elapsed=$elapsed $(cat "$test_tmp/out"; grep '^\(probe\|sleep\)' "$calls")"
  (( $(sum_calls probe) + $(sum_calls sleep) == elapsed )) || fail "$label: the clock moves only with probes and sleeps"
done <<'CASES'
|180|
abc|180|
0|180|
-5|180|
2.5|180|
1234567|180|
010|10|
7|7|
1|1|
010|10|1
|180|1
CASES
echo 1000 >"$clock"
TEST_CLOCK=$clock TEST_REAL_DATE=$real_date run_cli launch --keep-alive
(( status == 0 )) && [[ $(grep -c '^probe' "$calls") == 1 ]] && ! grep -q '^sleep' "$calls" &&
  ! grep -Fq 'has not answered' "$test_tmp/out" || fail "a guest that answers ends the wait at once" "$(cat "$test_tmp/out" "$calls")"
echo 1000 >"$clock"
TEST_CLOCK=$clock TEST_REAL_DATE=$real_date TEST_SSH_FAIL=1 TEST_VM_STATE="shut off" run_cli launch --keep-alive
(( status == 1 )) && grep -Fq 'stopped while booting' "$test_tmp/out" && [[ $(grep -c '^probe' "$calls") == 1 ]] &&
  ! grep -q '^sleep' "$calls" || fail "a guest that stops ends the wait with an error" "status=$status $(cat "$test_tmp/out" "$calls")"
rm -f "$stub_bin/timeout" "$stub_bin/sleep" "$stub_bin/date"
pass "the boot wait stays within its timeout, which falls back to 180 s unless it is a positive decimal"
