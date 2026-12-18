#!/bin/bash
set -euo pipefail

package=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
cli=$package/cli/omarchy-macos-vm
setup_bin=$package/bin/omarchy-macos-vm-setup
user_setup_bin=$package/bin/omarchy-macos-vm-user-setup
vmxfer_bin=$package/bin/omarchy-macos-vm-vmxfer
login_bin=$package/bin/omarchy-macos-vm-login

test_tmp=$(mktemp -d)
trap 'rm -rf "$test_tmp"' EXIT

unset XDG_CONFIG_HOME XDG_STATE_HOME XDG_DATA_HOME XDG_RUNTIME_DIR WAYLAND_DISPLAY HYPRLAND_INSTANCE_SIGNATURE
unset $(compgen -v | grep -E '^(OMARCHY_|OMVM_|TEST_)' || true)
export OMARCHY_APPLE_COMPATIBLE=$test_tmp/no-compatible
export OMVM_APPLE_SERVICES_SUPPORT=$test_tmp/apple-services-support.json
printf '{"schema": 1, "default": "unsupported", "models": {"apple,j314c": "experimental"}}\n' >"$OMVM_APPLE_SERVICES_SUPPORT"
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
  kvm-params) [[ $2 != status ]] || { printf "%b" "${TEST_KVM_OUTPUT:-}"; [[ -z ${TEST_KVM_OFF:-} ]]; } ;;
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
stub omarchy-pkg-missing 'echo "pkg-missing $*" >>"$TEST_CALLS"; [[ -n ${TEST_UID1_MISSING:-} ]]'
stub omarchy-pkg-add 'echo "pkg-add $*" >>"$TEST_CALLS"; [[ -z ${TEST_PKG_ADD_FAIL:-} ]]'
stub omarchy-notification-send 'printf "notify %s\n" "$*" >>"$TEST_CALLS"'
stub gum 'shift; while [[ $1 == --* ]]; do shift 2; done; printf "%s\n" "$@"'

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

state=$test_tmp/state
vm=$test_tmp/vm
home=$test_tmp/home
images=$home/.local/share/omvm/images
kvm_caps=$test_tmp/kvm-caps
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
printf 'apple,j314c\0apple,t6001\0apple,arm-platform\0' >"$test_tmp/compatible-j314c"
printf 'apple,j316c\0apple,t6001\0apple,arm-platform\0' >"$test_tmp/compatible-j316c"
board=$test_tmp/compatible-j314c

kvm_on() { printf 'nisv_ldst 1\napple_pauth 1\n' >"$kvm_caps"; }

reset_cli() {
  rm -rf "$state" "$vm" "$home" "$kvm_caps" "$marker" "$test_tmp/apple" "$test_tmp/run"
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
    OMARCHY_MACOS_VM_KVM_CAPS="$kvm_caps" OMARCHY_MACOS_VM_REQUIRED_GB="${TEST_REQUIRED_GB-0}" OMARCHY_MACOS_VM_NOTIFY_WAIT=0 \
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
    OMARCHY_MACOS_VM_KVM_CAPS="$kvm_caps" OMARCHY_MACOS_VM_NOTIFY_WAIT=0 \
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

reset_cli
touch "$state/done" "$state/vmxfer-ready"
run_cli create --auto
(( status == 1 )) && [[ $(pval stage) == failed && $(pval failed_stage) == kernel && $(sval kernel) == failed ]] &&
  grep -Fq 'KVM capabilities' "$test_tmp/out" && ! grep -qi 'linux-aurora-vmapple\|limine' "$test_tmp/out" ||
  fail "missing KVM capabilities must fail closed with kernel diagnostic" "status=$status $(cat "$test_tmp/out"; cat "$progress")"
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

chip_line="this Mac's chip (M4) doesn't give VMs Apple's pointer-authentication registers; macOS VMs need an M1 or M2 Mac"
kvm_caps="" TEST_KVM_OFF=1 TEST_KVM_OUTPUT="  ✗ $chip_line\n" run_login_cli
(( login_status == 0 )) && grep -Fq "KVM support missing $chip_line (omvm kvm-params status)." "$calls" &&
  ! grep -Fq 'update linux-aurora' "$calls" && ! grep -q '^systemd-run' "$calls" ||
  fail "login on a chip omvm rejects passes omvm's line on instead of asking for a kernel update" "status=$login_status $(cat "$calls")"
kvm_caps="" TEST_KVM_OFF=1 run_login_cli
(( login_status == 0 )) && grep -Fq 'update linux-aurora' "$calls" && ! grep -q '^systemd-run' "$calls" ||
  fail "login falls back to the kernel update hint when omvm names no problem" "status=$login_status $(cat "$calls")"
pass "login shows omvm kvm-params status's failing line, an M4-style chip line included, and falls back to the kernel hint"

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
rmdir "$desktop_file"
run_cli create --auto
(( status == 0 )) && [[ -s $vm_created && $(pval stage) == ready && $(sval launcher) == ok ]] ||
  fail "retrying create after fixing launcher must finish ready" "status=$status $(cat "$test_tmp/out"; cat "$progress")"
pass "launcher creation failure fails closed across create/progress/status/launch/login and recovers on retry"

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

reset_cli
touch "$state/done" "$state/vmxfer-ready"; kvm_on
mkdir -p "$test_tmp/apple"
echo 'SEP_IDENTITY_PUBLIC_KEY=/var/lib/sep.pub' >"$apple_sep_conf"
run_cli create --auto
(( status == 1 )) && [[ $(pval stage) == failed && $(pval failed_stage) == apple_services && $(sval apple_services) == skipped ]] ||
  fail "partial apple-services prereqs must fail closed instead of silently skipping" "status=$status $(cat "$test_tmp/out"; cat "$progress")"
assert_not_ready "partial apple-services prereqs"

reset_cli
touch "$state/done" "$state/vmxfer-ready"; kvm_on
printf '{"version":1,"requested_by":"installer","apple_services":true}\n' >"$marker"
run_cli create --auto
(( status == 1 )) && [[ $(pval stage) == failed && $(pval failed_stage) == apple_services && $(sval apple_services) == skipped ]] ||
  fail "marker-requested apple-services with missing prereqs must fail closed" "status=$status $(cat "$test_tmp/out"; cat "$progress")"
assert_not_ready "marker apple-services missing prereqs"
pass "requested/partial Apple services with missing prerequisites fails closed across all views"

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
TEST_UID1_MISSING=1 TEST_PKG_ADD_FAIL=1 run_cli create --auto --apple-services
(( status == 1 )) && [[ $(pval failed_stage) == apple_services && $(sval apple_services) == failed ]] &&
  grep -Fxq 'pkg-add omvm-uid1-provider' "$calls" && ! grep -q '^apple-helper enable' "$calls" &&
  grep -Fq 'Could not install omvm-uid1-provider' "$test_tmp/out" ||
  fail "a failed omvm-uid1-provider install stops apple-services enable before the helper" "status=$status $(cat "$test_tmp/out"; cat "$calls")"
assert_not_ready "omvm-uid1-provider install fail"

reset_cli
touch "$state/done" "$state/vmxfer-ready"; kvm_on
install_apple_prereqs
TEST_APPLE_VIRT_SKIP=1 run_cli create --auto --apple-services
(( status == 1 )) && [[ $(pval stage) == failed && $(pval failed_stage) == apple_services ]] ||
  fail "apple-services silent skip (no relay XML / marker) must fail closed" "status=$status $(cat "$test_tmp/out"; cat "$progress")"
assert_not_ready "apple-services silent skip"

TEST_UID1_MISSING=1 run_cli create --auto --apple-services
add_line=$(grep -nFx 'pkg-add omvm-uid1-provider' "$calls" | cut -d: -f1 | head -1)
enable_line=$(grep -n '^apple-helper enable macos' "$calls" | cut -d: -f1 | head -1)
[[ -n $add_line && -n $enable_line ]] && (( add_line < enable_line )) ||
  fail "apple-services enable installs omvm-uid1-provider before the helper enrolls the VM" "$(cat "$calls")"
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

rm -f "$desktop_file"
run_cli progress
(( status == 1 )) && grep -Fq 'VM is not ready' "$test_tmp/out" && ! grep -Fq 'macOS VM ready' "$test_tmp/out" ||
  fail "progress must not trust stale stage=ready when launcher is missing" "$(cat "$test_tmp/out")"
run_cli status
(( status == 1 )) && grep -Fq 'incomplete' "$test_tmp/out" ||
  fail "status must fail closed when launcher is missing" "$(cat "$test_tmp/out")"
pass "progress and status fail closed even if progress file has stale stage=ready"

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

reset_cli
touch "$state/done" "$state/vmxfer-ready"; kvm_on
run_cli create --auto
install_apple_prereqs
stub sudo 'echo "sudo $*" >>"$TEST_CALLS"; exit 1'
stub runuser '[[ $1 == -u && $3 == -- ]] || exit 99; echo "runuser $2 $4 $5" >>"$TEST_CALLS"; shift 3; exec "$@"'
stub getent '[[ $1 == passwd && $2 == alice ]] && echo "alice:x:$(id -u):$(id -g)::$HOME:/bin/bash"'
OMARCHY_MACOS_VM_EUID=0 SUDO_USER=alice run_cli apple-services enable
(( status == 0 )) && grep -Fxq 'apple-helper enable macos --uuid 11111111-2222-3333-4444-555555555555' "$calls" &&
  grep -q '^runuser alice omvm ssh' "$calls" && grep -q '^runuser alice omvm stop' "$calls" &&
  grep -q '^runuser alice omvm virt' "$calls" && grep -q '^runuser alice virsh' "$calls" &&
  ! grep -q '^sudo\|^runuser .*apple-helper' "$calls" ||
  fail "sudo apple-services enable drives the VM as SUDO_USER and runs the helper as root" "status=$status $(cat "$test_tmp/out"; cat "$calls")"
rm -f "$images/vms/macos/apple_services" "$vm/apple_xml"
OMARCHY_MACOS_VM_EUID=0 SUDO_USER= run_cli apple-services enable
(( status == 1 )) && grep -Fq 'or as root with --user NAME' "$test_tmp/out" && ! grep -q 'apple-helper\|^omvm \|^runuser' "$calls" ||
  fail "root apple-services enable without SUDO_USER or --user is refused" "status=$status $(cat "$test_tmp/out"; cat "$calls")"
stub sudo '"$@"'
stub getent 'exit 0'
rm -f "$stub_bin/runuser"
pass "sudo apple-services enable acts for SUDO_USER: omvm and virsh run as them, the helper as root without sudo"

board=$test_tmp/compatible-j316c
reset_cli
touch "$state/done" "$state/vmxfer-ready"; kvm_on
install_apple_prereqs
run_cli create --auto --apple-services
(( status == 1 )) && grep -Fq "Apple Services aren't available on this Mac yet; the macOS VM runs on the basic tier." "$test_tmp/out" &&
  [[ ! -e $progress && ! -e $vm_created ]] && ! grep -q 'apple-helper\|^omvm ' "$calls" ||
  fail "create --apple-services on another board must refuse before changing anything" "status=$status $(cat "$test_tmp/out"; cat "$calls")"
for cmd in import enable; do
  run_cli apple-services "$cmd" old-root
  expected=0; [[ $cmd == enable ]] && expected=1
  (( status == expected )) && grep -Fq "Apple Services aren't available on this Mac yet" "$test_tmp/out" && ! grep -q 'apple-helper' "$calls" ||
    fail "apple-services $cmd on another board must not run the helper (exit $expected)" "status=$status $(cat "$test_tmp/out"; cat "$calls")"
done
printf '{"version":1,"requested_by":"installer","apple_services":true}\n' >"$marker"
run_cli create --auto
(( status == 0 )) && [[ -s $vm_created && $(pval stage) == ready && $(pval tier) == basic && $(sval apple_services) == unsupported-board ]] &&
  grep -Fq "Apple Services aren't available on this Mac yet" "$test_tmp/out" && ! grep -q 'apple-helper\|experimental-apple-services' "$calls" ||
  fail "a marker request on another board must finish the basic VM without Apple services" "status=$status $(cat "$test_tmp/out"; cat "$progress"; cat "$stages")"
run_login_cli
(( login_status == 0 )) || fail "login must accept the basic VM on another board" "$(cat "$test_tmp/login_out")"
run_cli status
(( status == 0 )) && ! grep -Fq 'Apple services: enabled' "$test_tmp/out" ||
  fail "status on another board must report the basic VM without Apple services" "$(cat "$test_tmp/out")"
board=$test_tmp/compatible-j314c
pass "Apple services are unavailable on Macs the support table does not list, and a request there still finishes the basic VM"

reset_cli
touch "$state/done" "$state/vmxfer-ready"; kvm_on
printf 'MemTotal:        8388608 kB\n' >"$test_tmp/meminfo-8g"
stub nproc 'echo 8'
OMARCHY_MACOS_VM_MEMINFO="$test_tmp/meminfo-8g" run_cli create
(( status == 0 )) && grep -Fxq 'virt-size RAM_GIB=4 CPUS=6' "$calls" ||
  fail "an 8G, 8-core host without saved settings gets a 4G, 6-core VM" "status=$status $(cat "$test_tmp/out"; cat "$calls")"
pass "unsaved VM size follows the host (half the RAM, all but two cores)"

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
