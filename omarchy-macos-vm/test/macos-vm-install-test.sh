#!/bin/bash
# What ./install stages and with which modes, and that it fails when it
# cannot list the package's files instead of staging part of them.

set -euo pipefail

package=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
test_tmp=$(mktemp -d)
trap 'rm -rf "$test_tmp"' EXIT

fail() {
  printf 'not ok - %s\n' "$1"
  [[ -z ${2:-} ]] || printf '%s\n' "$2" | sed 's/^/# /'
  exit 1
}
pass() { printf 'ok - %s\n' "$1"; }

expect_mode() {
  local path=$1 mode=$2
  [[ -f $path ]] || fail "install stages ${path#"$stage"/}"
  [[ $(stat -c %a "$path") == "$mode" ]] || fail "${path#"$stage"/} is $mode" "$(stat -c %a "$path")"
}

stage=$test_tmp/stage
"$package/install" "$stage"
for unit in omarchy-macos-vm-setup.service omarchy-macos-vm-vmxfer.service; do
  expect_mode "$stage/usr/lib/systemd/system/$unit" 644
done
expect_mode "$stage/usr/lib/systemd/system-preset/80-omarchy-macos-vm.preset" 644
for unit in omarchy-macos-vm-create.path omarchy-macos-vm-create.service omarchy-macos-vm-user.service; do
  expect_mode "$stage/usr/lib/systemd/user/$unit" 644
done
expect_mode "$stage/usr/lib/NetworkManager/dispatcher.d/90-omarchy-macos-vm" 755
pass "install stages the units and preset 0644 and the dispatcher hook 0755"

# vmxfer runs omarchy-macos-vm-users only when it is executable, whatever its mode in git.
expect_mode "$stage/usr/lib/omarchy-macos-vm/omarchy-macos-vm-users" 755
for helper in "$package"/bin/*; do
  expect_mode "$stage/usr/lib/omarchy-macos-vm/${helper##*/}" 755
done
pass "install stages every helper, omarchy-macos-vm-users included, 0755"

# A copy of the package, so fixtures and a stub find never touch the real tree.
copy_package() {
  copy=$test_tmp/package-$1
  mkdir -p "$copy"
  cp -a "$package/install" "$package/bin" "$package/cli" "$package/files" "$package/LICENSE" "$copy/"
}

copy_package names
printf 'spaced\n' >"$copy/files/usr/lib/omarchy-macos-vm/with space.conf"
printf 'newline\n' >"$copy/files/usr/lib/omarchy-macos-vm/with"$'\n'"newline.conf"
"$copy/install" "$test_tmp/stage-names"
expect_mode "$test_tmp/stage-names/usr/lib/omarchy-macos-vm/with space.conf" 644
expect_mode "$test_tmp/stage-names/usr/lib/omarchy-macos-vm/with"$'\n'"newline.conf" 644
pass "install stages files whose names hold a space or a newline"

# Runs the copied install with a stub find first in PATH; sets status and output.
run_with_find() {
  local name=$1 body=$2
  mkdir -p "$test_tmp/stub-$name"
  printf '#!/bin/bash\n%s\n' "$body" >"$test_tmp/stub-$name/find"
  chmod 755 "$test_tmp/stub-$name/find"
  status=0
  output=$(PATH="$test_tmp/stub-$name:$PATH" "$copy/install" "$test_tmp/stage-$name" 2>&1) || status=$?
}

copy_package failing
run_with_find failing "printf 'files/usr/lib/systemd/system/omarchy-macos-vm-setup.service\\0'; exit 1"
(( status != 0 )) || fail "install fails when find fails after a partial list" "$output"
[[ $output == *"Could not list the package's files"* ]] || fail "install says it could not list the files" "$output"
[[ ! -e $test_tmp/stage-failing/usr/lib/systemd/system/omarchy-macos-vm-setup.service ]] ||
  fail "install stages nothing from a failed listing"
pass "a failing find fails install before anything from its partial list is staged"

run_with_find empty "exit 0"
(( status != 0 )) || fail "install fails when find lists no files" "$output"
[[ $output == *"The package has no files to stage"* ]] || fail "install says it found no files" "$output"
pass "an empty listing fails install"
