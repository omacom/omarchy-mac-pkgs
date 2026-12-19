#!/bin/bash
set -euo pipefail
source "$(dirname -- "${BASH_SOURCE[0]}")/base-test.sh"

stage=$(mktemp -d)
work=$(mktemp -d)
trap 'rm -rf "$stage" "$work"' EXIT
"$ROOT/install" "$stage"

helper="$stage/usr/lib/omarchy-mac/gsk-renderer-env"
gen="$stage/usr/lib/systemd/user-environment-generators/60-omarchy-mac-gsk-renderer"
[[ -x $helper && ! -L $helper ]] || fail 'gsk-renderer-env helper is staged executable'
[[ -L $gen ]] || fail 'user-environment-generator symlink is staged'
[[ $(readlink "$gen") == "../../omarchy-mac/gsk-renderer-env" ]] || fail 'generator points at gsk-renderer-env'
[[ ! -e $stage/etc/profile.d/60-omarchy-mac-gsk-renderer.sh ]] || fail 'no /etc/profile.d drop-in is staged'
pass 'gsk-renderer-env helper and vendor generator symlink are staged without /etc files'

bash -n "$helper"
pass 'gsk-renderer-env passes bash syntax check'

mkdir -p "$work/bin-apple" "$work/bin-other" "$work/bin-empty"
printf '#!/bin/bash\nexit 0\n' >"$work/bin-apple/omarchy-hw-apple-silicon"
printf '#!/bin/bash\nexit 1\n' >"$work/bin-other/omarchy-hw-apple-silicon"
chmod +x "$work/bin-apple/omarchy-hw-apple-silicon" "$work/bin-other/omarchy-hw-apple-silicon"

run_helper() {
  local bin_dir=$1
  shift
  env -i PATH="$bin_dir" "$@" "$helper"
}

# Off Apple Silicon -> emits nothing.
out=$(run_helper "$work/bin-other")
[[ -z $out ]] || fail 'non-Apple host emits no GSK_RENDERER' "$out"

# Missing detector -> fails open and emits nothing (never falls back to host PATH).
out=$(run_helper "$work/bin-empty")
[[ -z $out ]] || fail 'missing detector fails open and emits nothing' "$out"
pass 'non-Apple hosts and missing detector emit nothing'

# On Apple Silicon without a pre-set value -> emits GSK_RENDERER=gl.
out=$(run_helper "$work/bin-apple")
[[ $out == "GSK_RENDERER=gl" ]] || fail 'Apple Silicon defaults GSK_RENDERER to gl' "$out"
pass 'Apple Silicon defaults GSK_RENDERER to gl when unset'

# Inherited values win, including an empty value passed in by the environment.
out=$(run_helper "$work/bin-apple" GSK_RENDERER=vulkan)
[[ -z $out ]] || fail 'pre-set non-empty GSK_RENDERER is preserved' "$out"

out=$(run_helper "$work/bin-apple" GSK_RENDERER=)
[[ -z $out ]] || fail 'inherited empty GSK_RENDERER is preserved' "$out"
pass 'existing GSK_RENDERER values (including an inherited empty value) win over the default'
