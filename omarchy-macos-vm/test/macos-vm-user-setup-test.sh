#!/bin/bash
# omarchy-macos-vm-user-setup --ui against a temporary home: the Hyprland
# bindings gain the macOS VM shortcuts once, keep the owner's lines and mode, and
# stay untouched when the new file cannot be written in full or take the old mode.

set -euo pipefail

package=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
helper=${OMARCHY_MACOS_VM_USER_SETUP_UNDER_TEST:-$package/bin/omarchy-macos-vm-user-setup}
test_tmp=$(mktemp -d)
trap 'rm -rf "$test_tmp"' EXIT

fail() {
  printf 'not ok - %s\n' "$1"
  [[ -z ${2:-} ]] || printf '%s\n' "$2" | sed 's/^/# /'
  exit 1
}
pass() { printf 'ok - %s\n' "$1"; }

owner_bindings=$'-- owner: my own shortcuts\nbind("SUPER + T", "exec", "kitty")\n'
source_bindings=$'bind("CTRL + ALT + M", "exec", "omarchy-macos-vm launch")\n'

# A home with a 0640 bindings.lua, the shortcuts fixture and stubs for every external command.
new_home() {
  home=$test_tmp/home-$1
  bindings=$home/.config/hypr/bindings.lua
  src=$test_tmp/src-$1/hypr-macos-vm.lua
  stubs=$test_tmp/stubs-$1
  mkdir -p "${bindings%/*}" "${src%/*}" "$stubs" "$home/runtime"
  printf '%s' "$owner_bindings" >"$bindings"
  chmod 0640 "$bindings"
  printf '%s' "$source_bindings" >"$src"
  for command in hyprctl omvm-gui omvm uwsm notify-send systemctl; do
    printf '#!/bin/bash\nprintf "%%s %%s\\n" "${0##*/}" "$*" >>"%s/calls"\n' "$stubs" >"$stubs/$command"
    chmod 755 "$stubs/$command"
  done
}

# A cat that writes the first line of FILE and fails, and runs the real cat otherwise.
stub_failing_cat() {
  local file=$1 real_cat
  real_cat=$(type -P cat)
  printf '#!/bin/bash\nfor arg; do\n  if [[ $arg == "%s" ]]; then\n    head -n 1 -- "$arg"\n    exit 1\n  fi\ndone\nexec "%s" "$@"\n' \
    "$file" "$real_cat" >"$stubs/cat"
  chmod 755 "$stubs/cat"
}

# A chmod that fails to copy a mode with --reference, and runs the real chmod otherwise.
stub_failing_chmod_reference() {
  local real_chmod
  real_chmod=$(type -P chmod)
  printf '#!/bin/bash\nfor arg; do\n  if [[ $arg == "--reference"* ]]; then\n    exit 1\n  fi\ndone\nexec "%s" "$@"\n' \
    "$real_chmod" >"$stubs/chmod"
  chmod 755 "$stubs/chmod"
}

run_helper() {
  set +e
  env -i PATH="$stubs:/usr/bin:/bin" HOME="$home" XDG_CONFIG_HOME="$home/.config" \
    XDG_DATA_HOME="$home/.local/share" XDG_STATE_HOME="$home/.local/state" \
    XDG_RUNTIME_DIR="$home/runtime" HYPRLAND_INSTANCE_SIGNATURE=test \
    OMARCHY_MACOS_VM_HYPR_BINDINGS="$src" \
    bash "$helper" --ui >"$test_tmp/out" 2>&1
  status=$?
  set -e
}

checksum() { sha256sum -- "$1" | cut -d ' ' -f 1; }

temporary_files() { find "${bindings%/*}" -maxdepth 1 -name '.bindings.lua.*' -print; }

new_home success
run_helper
(( status == 0 )) || fail "--ui succeeds" "$(cat "$test_tmp/out")"
expected=$owner_bindings$'\n-- omarchy-macos-vm: hypr-macos-vm.lua\n'$source_bindings
[[ $(cat "$bindings"; printf x) == "${expected}x" ]] ||
  fail "bindings.lua holds the owner's lines, then the marker and the shortcuts" "$(cat "$bindings")"
[[ $(stat -c %a "$bindings") == 640 ]] || fail "bindings.lua keeps mode 0640" "$(stat -c %a "$bindings")"
[[ $(stat -c %u "$bindings") == "$(id -u)" ]] || fail "bindings.lua keeps its owner"
[[ -z $(temporary_files) ]] || fail "no temporary file is left" "$(temporary_files)"
grep -q '^hyprctl reload' "$stubs/calls" || fail "Hyprland reloads after the change" "$(cat "$stubs/calls")"
pass "the shortcuts follow the owner's bindings, and the file keeps its mode and owner"

before=$(checksum "$bindings")
run_helper
(( status == 0 )) || fail "a second --ui succeeds" "$(cat "$test_tmp/out")"
[[ $(checksum "$bindings") == "$before" ]] || fail "a second run leaves bindings.lua as it was" "$(cat "$bindings")"
pass "a second run changes nothing"

# The source ends in a newline, so only a checked copy can notice the failed cat.
for failing in source owner; do
  new_home "fail-$failing"
  if [[ $failing == "source" ]]; then
    stub_failing_cat "$src"
  else
    stub_failing_cat "$bindings"
  fi
  before=$(checksum "$bindings")
  run_helper
  (( status == 0 )) || fail "a failed copy of the $failing bindings is a warning" "$(cat "$test_tmp/out")"
  [[ $(checksum "$bindings") == "$before" ]] ||
    fail "a failed copy of the $failing bindings leaves bindings.lua as it was" "$(cat "$bindings")"
  grep -q 'warning: could not update' "$test_tmp/out" || fail "the helper warns that it could not update" "$(cat "$test_tmp/out")"
  [[ $(stat -c %a "$bindings") == 640 ]] || fail "bindings.lua keeps mode 0640 after a failed copy"
  [[ -z $(temporary_files) ]] || fail "no temporary file is left after a failed copy" "$(temporary_files)"
  pass "a cat of the $failing bindings that fails partway leaves bindings.lua untouched"
done

new_home private-mode
chmod 0600 "$bindings"
stub_failing_chmod_reference
# A failing omvm-gui --install leaves only a bindings change to reload Hyprland.
printf '#!/bin/bash\nexit 1\n' >"$stubs/omvm-gui"
before=$(checksum "$bindings")
run_helper
(( status == 0 )) || fail "a mode that cannot be copied is a warning" "$(cat "$test_tmp/out")"
[[ $(checksum "$bindings") == "$before" ]] ||
  fail "a mode that cannot be copied leaves bindings.lua as it was" "$(cat "$bindings")"
[[ $(stat -c %a "$bindings") == 600 ]] || fail "bindings.lua keeps mode 0600" "$(stat -c %a "$bindings")"
grep -q 'warning: could not update' "$test_tmp/out" || fail "the helper warns that it could not update" "$(cat "$test_tmp/out")"
[[ -z $(temporary_files) ]] || fail "no temporary file is left after a failed mode copy" "$(temporary_files)"
! grep -q '^hyprctl reload' "$stubs/calls" 2>/dev/null || fail "Hyprland does not reload when nothing changed" "$(cat "$stubs/calls")"
pass "a mode that cannot be copied leaves the private bindings.lua untouched"
