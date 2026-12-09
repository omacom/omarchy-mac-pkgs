#!/bin/bash
# The KVM switches' Limine drop-in an image is built with: the template the
# package installs, the recipe's install scriptlet that copies it into an image
# being built, and (with OMVM_SHARE pointing at omvm's share/) that omvm's own
# kvm-params editor treats it as its file.

set -euo pipefail

package=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
recipe=$package/pkgbuilds/omarchy-macos-vm
scriptlet=$recipe/omarchy-macos-vm.install
template=$package/files/usr/lib/omarchy-macos-vm/omvm-kvm.conf
test_tmp=$(mktemp -d)
trap 'rm -rf "$test_tmp"' EXIT

fail() {
  printf 'not ok - %s\n' "$1"
  [[ -z ${2:-} ]] || printf '%s\n' "$2" | sed 's/^/# /'
  exit 1
}
pass() { printf 'ok - %s\n' "$1"; }

# Byte for byte what `omvm kvm-params apply` writes into a missing drop-in
# (share/kvm-cmdline.py's HEADER and line, then printf '%s\n').
expected=$'# omvm: macOS-guest KVM switches, off by default in the patched kernel.\n# Written by `omvm kvm-params apply`; `omvm kvm-params undo` takes them out.\nKERNEL_CMDLINE[default]+="kvm.emulate_nisv_ldst=1 kvm.apple_pauth=1"\n'
[[ $(cat "$template"; printf x) == "${expected}x" ]] || fail "the template is omvm's drop-in, byte for byte" "$(cat "$template")"
# The image builder reads only the plain double-quoted form, with no quote or backslash inside.
grep -Ev '^#' "$template" | grep -Eqx 'KERNEL_CMDLINE\[default\]\+="[^"\\'"'"']*"' ||
  fail "the template's one setting is a plain KERNEL_CMDLINE[default]+= line"
pass "the template is omvm's KVM drop-in with kvm.emulate_nisv_ldst=1 kvm.apple_pauth=1"

stage=$test_tmp/stage
"$package/install" "$stage"
[[ -f $stage/usr/lib/omarchy-macos-vm/omvm-kvm.conf ]] || fail "install stages the template"
[[ $(stat -c %a "$stage/usr/lib/omarchy-macos-vm/omvm-kvm.conf") == 644 ]] || fail "the template is 0644"
[[ ! -e $stage/etc/limine-entry-tool.d ]] || fail "the package itself ships no active drop-in"
pass "the package installs the template inertly, outside limine-entry-tool.d"

grep -Fxq 'install=omarchy-macos-vm.install' "$recipe/PKGBUILD" || fail "the recipe names its install scriptlet"
bash -n "$scriptlet" || fail "the scriptlet parses"
! grep -Eq '^(pre|post)_(upgrade|remove)\(\)' "$scriptlet" || fail "only a first install writes the drop-in"
pass "the recipe runs omarchy-macos-vm.install, which acts on first install only"

# The scriptlet with its absolute paths moved under a test root, as pacman --root
# runs it chrooted into the image.
run_scriptlet() {
  local root=$1
  sed -e "s#^_omvm_kvm_template=/#_omvm_kvm_template=$root/#" \
    -e "s#^_omvm_kvm_dropin=/#_omvm_kvm_dropin=$root/#" \
    -e "s#^_image_manifest=/#_image_manifest=$root/#" "$scriptlet" >"$test_tmp/scriptlet"
  grep -Fq "_image_manifest=$root/" "$test_tmp/scriptlet" || fail "the scriptlet's paths can be staged"
  bash -c '. "$1"; post_install 0.1.0-15' scriptlet "$test_tmp/scriptlet"
}
new_root() {
  root=$test_tmp/root-$1
  mkdir -p "$root"
  cp -a "$stage/." "$root/"
}
dropin() { printf '%s' "$root/etc/limine-entry-tool.d/omvm-kvm.conf"; }

new_root image
mkdir -p "$root/var/lib/omarchy/image"
: >"$root/var/lib/omarchy/image/target"
run_scriptlet "$root"
cmp -s "$template" "$(dropin)" || fail "in an image being built the scriptlet writes the drop-in"
[[ $(stat -c %a "$(dropin)") == 644 ]] || fail "the drop-in is 0644"
pass "in an image being built (image manifest present) the drop-in is written before the boot entry is made"

new_root booted
mkdir -p "$root/var/lib/omarchy/image"
: >"$root/var/lib/omarchy/image/target.booted"
run_scriptlet "$root"
[[ ! -e $(dropin) ]] || fail "on an installed system the scriptlet writes nothing"
pass "on an installed system (no image manifest) the scriptlet writes nothing; the setup's omvm kvm-params apply does"

new_root kept
mkdir -p "$root/var/lib/omarchy/image" "$root/etc/limine-entry-tool.d"
: >"$root/var/lib/omarchy/image/target"
printf 'KERNEL_CMDLINE[default]+="kvm.apple_pauth=1"\n' >"$(dropin)"
run_scriptlet "$root"
[[ $(<"$(dropin)") == 'KERNEL_CMDLINE[default]+="kvm.apple_pauth=1"' ]] || fail "an existing drop-in is left as it is"
new_root no-template
mkdir -p "$root/var/lib/omarchy/image"
: >"$root/var/lib/omarchy/image/target"
rm "$root/usr/lib/omarchy-macos-vm/omvm-kvm.conf"
run_scriptlet "$root"
[[ ! -e $(dropin) ]] || fail "without the template (a pin from before it) the scriptlet does nothing"
pass "the scriptlet never overwrites a drop-in and needs the template"

# omvm's own editor: apply finds the drop-in already right, undo leaves nothing.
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
