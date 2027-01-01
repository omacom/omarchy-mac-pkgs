#!/bin/bash
set -euo pipefail

source "$(dirname -- "${BASH_SOURCE[0]}")/base-test.sh"

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

first_boot() (
  export OMARCHY_MAC_FIRST_BOOT_ROOT=$root
  source "$root/usr/lib/omarchy/mac-first-boot/omarchy-mac-first-boot"
  esp=$root/boot/efi/omarchy
  mkdir -p "$esp" "$root/var/log"
  printf 'format=1\nencrypt=1\nmacos_vm=%s\n' "$1" >"$esp/install.conf"
  printf 'macos_vm_user=guest\nmacos_vm_password=fixture\n' >"$esp/macos-vm-credentials"
  consume_install_conf
  [[ ! -e $esp/macos-vm-credentials ]] || fail "first boot left the account on the ESP"
)

stage() {
  root=$tmp/$1
  marker=$root/etc/omarchy/macos-vm.enabled
  bash "$BOOT/install" "$root"
  if [[ $1 != missing ]]; then
    bash "$REPO/omarchy-macos-vm/install" "$root"
  fi
  first_boot "$2"
}

stage missing 1
[[ ! -e $marker ]] || fail "first boot requested setup without the VM package"
stage disabled 0
[[ ! -e $marker ]] || fail "first boot ignored the installer opt-out"
pass "VM setup requires both the package and the installer request"

stage enabled 1
[[ $(stat -c %a "$marker") == 600 ]] || fail "the installer account needs a private marker"
pending=$root/var/lib/omarchy/macos-vm/credentials-pending
helper=$root/usr/lib/omarchy-macos-vm/omarchy-macos-vm-credentials
export OMARCHY_MACOS_VM_ROOT=$root OMARCHY_MACOS_VM_PASSWD=$root/etc/passwd
: >"$root/etc/passwd"
"$helper"
[[ -f $pending ]] || fail "the handoff must wait for owner provisioning"

uid=$(id -u)
(( uid != 0 )) || uid=1000
mkdir -p "$root/home/owner"
printf 'owner:x:%s:%s::/home/owner:/bin/bash\n' "$uid" "$(id -g)" >"$root/etc/passwd"
"$helper"
file=$root/home/owner/.config/omarchy/macos-vm-credentials
[[ ! -e $pending && $(stat -c %a "$file") == 600 ]] || fail "expected a private owner file"
printf 'USERNAME=guest\nPASSWORD=fixture\n' | cmp -s - "$file" || fail "installer account did not reach the owner"
jq -e '.requested_by == "installer" and (has("guest_password") | not)' "$marker" >/dev/null ||
  fail "the VM request must survive without the password"
pass "first boot hands the installer account to the new owner"
