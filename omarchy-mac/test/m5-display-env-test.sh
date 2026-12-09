#!/bin/bash
set -euo pipefail
source "$(dirname -- "${BASH_SOURCE[0]}")/base-test.sh"

stage=$(mktemp -d)
work=$(mktemp -d)
trap 'rm -rf "$stage" "$work"' EXIT
"$ROOT/install" "$stage"

[[ -x $stage/usr/lib/omarchy-mac/m5-display-env ]] || fail 'm5-display-env helper is staged executable'
[[ -L $stage/usr/lib/systemd/user-environment-generators/60-omarchy-mac-m5-display ]] || fail 'user-environment-generator symlink is staged'
[[ $(readlink "$stage/usr/lib/systemd/user-environment-generators/60-omarchy-mac-m5-display") == "../../omarchy-mac/m5-display-env" ]] || fail 'generator points at m5-display-env'
[[ -r $stage/etc/profile.d/60-omarchy-mac-m5-display.sh ]] || fail 'profile.d drop-in is staged'
pass 'M5 display-env helper, generator symlink, and profile.d drop-in are staged'

mkdir -p "$work/bin-apple" "$work/bin-other"
printf '#!/bin/sh\nexit 0\n' >"$work/bin-apple/omarchy-hw-apple-silicon"
printf '#!/bin/sh\nexit 1\n' >"$work/bin-other/omarchy-hw-apple-silicon"
chmod +x "$work/bin-apple/omarchy-hw-apple-silicon" "$work/bin-other/omarchy-hw-apple-silicon"

# Off Apple Silicon -> empty output even if paths exist
mkdir -p "$work/m5-dcp/proc/device-tree/display-subsystem" "$work/m5-dcp/dev/dri/by-path"
: >"$work/m5-dcp/dev/dri/by-path/platform-display-subsystem-card"
out=$(PATH="$work/bin-other:$PATH" OMARCHY_MAC_PROC="$work/m5-dcp/proc" OMARCHY_MAC_DEV="$work/m5-dcp/dev" "$stage/usr/lib/omarchy-mac/m5-display-env")
[[ -z $out ]] || fail 'off Apple Silicon emits nothing' "$out"
pass 'off Apple Silicon emits nothing'

# M1-M4 (no root-level display-subsystem) -> empty output
mkdir -p "$work/m4/proc/device-tree/soc/display-subsystem" "$work/m4/dev/dri/by-path"
: >"$work/m4/dev/dri/by-path/platform-soc:display-subsystem-card"
out=$(PATH="$work/bin-apple:$PATH" OMARCHY_MAC_PROC="$work/m4/proc" OMARCHY_MAC_DEV="$work/m4/dev" "$stage/usr/lib/omarchy-mac/m5-display-env")
[[ -z $out ]] || fail 'M1-M4 emits no M5 display env' "$out"
pass 'M1-M4 emits no M5 display env'

# M5 without DCP handoff (simpledrm, card absent) -> empty output
mkdir -p "$work/m5-simple/proc/device-tree/display-subsystem" "$work/m5-simple/dev/dri/by-path"
out=$(PATH="$work/bin-apple:$PATH" OMARCHY_MAC_PROC="$work/m5-simple/proc" OMARCHY_MAC_DEV="$work/m5-simple/dev" "$stage/usr/lib/omarchy-mac/m5-display-env")
[[ -z $out ]] || fail 'M5 without DCP card emits no env (simpledrm fallback)' "$out"
pass 'M5 without DCP card keeps simpledrm fallback'

# M5 with DCP handoff -> emits all 4 variables
out=$(PATH="$work/bin-apple:$PATH" OMARCHY_MAC_PROC="$work/m5-dcp/proc" OMARCHY_MAC_DEV="$work/m5-dcp/dev" "$stage/usr/lib/omarchy-mac/m5-display-env")
expected=$(printf 'AQ_DRM_DEVICES=%s/m5-dcp/dev/dri/by-path/platform-display-subsystem-card\nAQ_NO_MODIFIERS=1\nMESA_LOADER_DRIVER_OVERRIDE=zink\nASAHI_M5_BRINGUP=1' "$work")
[[ $out == "$expected" ]] || fail 'M5 with DCP card emits two-card Zink environment' "$out"
pass 'M5 with DCP card emits two-card Zink environment'

# profile.d snippet passes sh -n
sh -n "$stage/etc/profile.d/60-omarchy-mac-m5-display.sh"
pass 'profile.d drop-in passes POSIX sh syntax check'

# Sourcing the profile.d drop-in exports exactly the helper's valid KEY=VALUE lines
profile="$stage/etc/profile.d/60-omarchy-mac-m5-display.sh"
helper="$work/m5-display-env"
sed "s|/usr/lib/omarchy-mac/m5-display-env|$helper|g" "$profile" >"$work/profile.sh"
check_profile() {
  local shell=$1 output=$2 expected=$3 description=$4 got
  printf '#!/bin/sh\n%s\n' "$output" >"$helper"
  chmod +x "$helper"
  got=$(env -i PATH="$PATH" "$shell" -c '. "$1"; for name in AQ_DRM_DEVICES AQ_NO_MODIFIERS MESA_LOADER_DRIVER_OVERRIDE ASAHI_M5_BRINGUP BAD_AFTER _omarchy_m5_kv; do eval "value=\${$name-unset}"; printf "%s=%s\n" "$name" "$value"; done' sh "$work/profile.sh")
  [[ $got == "$expected" ]] || fail "$shell: $description" "$got"
  pass "$shell: $description"
}
unset_all=$'AQ_DRM_DEVICES=unset\nAQ_NO_MODIFIERS=unset\nMESA_LOADER_DRIVER_OVERRIDE=unset\nASAHI_M5_BRINGUP=unset\nBAD_AFTER=unset\n_omarchy_m5_kv=unset'
for shell in sh dash zsh; do
  if ! command -v "$shell" >/dev/null 2>&1; then
    printf 'skip: %s not installed\n' "$shell"
    continue
  fi
  check_profile "$shell" "printf 'AQ_DRM_DEVICES=/dev/dri/by-path/platform-display-subsystem-card\nAQ_NO_MODIFIERS=1\nMESA_LOADER_DRIVER_OVERRIDE=zink\nASAHI_M5_BRINGUP=1\n'" \
    $'AQ_DRM_DEVICES=/dev/dri/by-path/platform-display-subsystem-card\nAQ_NO_MODIFIERS=1\nMESA_LOADER_DRIVER_OVERRIDE=zink\nASAHI_M5_BRINGUP=1\nBAD_AFTER=unset\n_omarchy_m5_kv=unset' \
    'profile.d drop-in exports all four display variables'
  check_profile "$shell" 'exit 0' "$unset_all" 'profile.d drop-in exports nothing for empty helper output'
  check_profile "$shell" "printf '1BAD=x\nBAD-NAME=x\n=x\nno equals sign\nBAD AFTER=x\n'" "$unset_all" 'profile.d drop-in rejects invalid variable names'
done
