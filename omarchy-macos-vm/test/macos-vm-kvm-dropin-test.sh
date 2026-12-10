#!/bin/bash
set -euo pipefail

package=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
template=$package/files/usr/lib/omarchy-macos-vm/omvm-kvm.conf
test_tmp=$(mktemp -d)
trap 'rm -rf "$test_tmp"' EXIT

fail() {
  printf 'not ok - %s\n' "$1"
  [[ -z ${2:-} ]] || printf '%s\n' "$2" | sed 's/^/# /'
  exit 1
}
pass() { printf 'ok - %s\n' "$1"; }

expected=$'# omvm: macOS-guest KVM switches, off by default in the patched kernel.\n# Written by `omvm kvm-params apply`; `omvm kvm-params undo` takes them out.\nKERNEL_CMDLINE[default]+="kvm.emulate_nisv_ldst=1 kvm.apple_pauth=1"\n'
[[ $(cat "$template"; printf x) == "${expected}x" ]] || fail "the template is omvm's drop-in, byte for byte" "$(cat "$template")"
grep -Ev '^#' "$template" | grep -Eqx 'KERNEL_CMDLINE\[default\]\+="[^"\\'"'"']*"' ||
  fail "the template's one setting is a plain KERNEL_CMDLINE[default]+= line"
pass "the template is omvm's KVM drop-in with kvm.emulate_nisv_ldst=1 kvm.apple_pauth=1"

stage=$test_tmp/stage
"$package/install" "$stage"
[[ -f $stage/usr/lib/omarchy-macos-vm/omvm-kvm.conf ]] || fail "install stages the template"
[[ $(stat -c %a "$stage/usr/lib/omarchy-macos-vm/omvm-kvm.conf") == 644 ]] || fail "the template is 0644"
[[ ! -e $stage/etc/limine-entry-tool.d ]] || fail "the package itself ships no active drop-in"
pass "the package installs the template inertly, outside limine-entry-tool.d"

if [[ -n ${OMVM_SHARE:-} ]]; then
  editor=$OMVM_SHARE/kvm-cmdline.py
  [[ -f $editor ]] || fail "OMVM_SHARE has kvm-cmdline.py"
  current=$(cat "$template")
  [[ $(printf '%s' "$current" | python3 -I "$editor" apply) == "$current" ]] ||
    fail "omvm kvm-params apply leaves the drop-in as it is (no limine-update)"
  status=0
  printf '%s' "$current" | python3 -I "$editor" undo >/dev/null || status=$?
  (( status == 3 )) || fail "omvm kvm-params undo empties the drop-in, so omvm removes the file (exit $status)"
  [[ "$(printf '' | python3 -I "$editor" apply)"$'\n' == "$expected" ]] ||
    fail "omvm writes the template's bytes into a missing drop-in"
  pass "omvm's kvm-params editor treats the drop-in as its own (apply: unchanged; undo: removed)"
else
  pass "# SKIP omvm editor check (set OMVM_SHARE to omvm's share/)"
fi
