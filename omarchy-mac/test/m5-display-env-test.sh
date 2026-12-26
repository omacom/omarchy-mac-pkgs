#!/bin/bash
set -euo pipefail
source "$(dirname -- "${BASH_SOURCE[0]}")/base-test.sh"

stage=$(mktemp -d)
work=$(mktemp -d)
trap 'rm -rf "$stage" "$work"' EXIT
"$ROOT/install" "$stage"

helper_src="$stage/usr/lib/omarchy-mac/m5-display-env"
[[ -x $helper_src ]] || fail 'm5-display-env helper is staged executable'
[[ -L $stage/usr/lib/systemd/user-environment-generators/60-omarchy-mac-m5-display ]] || fail 'user-environment-generator symlink is staged'
[[ $(readlink "$stage/usr/lib/systemd/user-environment-generators/60-omarchy-mac-m5-display") == "../../omarchy-mac/m5-display-env" ]] || fail 'generator points at m5-display-env'
[[ ! -e $stage/etc/profile.d/60-omarchy-mac-m5-display.sh ]] || fail 'no /etc/profile.d drop-in is staged'
pass 'M5 display-env helper and vendor generator symlink are staged without /etc files'

bash -n "$helper_src"
pass 'm5-display-env passes bash syntax check'

mkdir -p "$work/bin-apple" "$work/bin-other"
printf '#!/bin/bash\nexit 0\n' >"$work/bin-apple/omarchy-hw-apple-silicon"
printf '#!/bin/bash\nexit 1\n' >"$work/bin-other/omarchy-hw-apple-silicon"
chmod +x "$work/bin-apple/omarchy-hw-apple-silicon" "$work/bin-other/omarchy-hw-apple-silicon"

run_helper() {
  local bin_dir=$1 root=$2
  shift 2
  local helper="$work/m5-display-env-copy"
  sed -e "s|^  proc=/proc$|  proc=$root/proc|" -e "s|^  dev=/dev$|  dev=$root/dev|" "$helper_src" >"$helper"
  chmod +x "$helper"
  env -i PATH="$bin_dir:$PATH" "$@" "$helper"
}

make_tree() {
  local dir=$1 compat=$2 dt_sub=$3 card_name=${4:-}
  mkdir -p "$dir/proc/device-tree/$dt_sub" "$dir/dev/dri/by-path"
  printf '%b' "$compat" >"$dir/proc/device-tree/compatible"
  if [[ -n $card_name ]]; then
    : >"$dir/dev/dri/by-path/$card_name"
  fi
}

expected_all=$'AQ_DRM_DEVICES=/dev/dri/by-path/platform-display-subsystem-card\nAQ_NO_MODIFIERS=1\nMESA_LOADER_DRIVER_OVERRIDE=zink'

# M5 Pro (J714s / T6050) with DCP handoff
make_tree "$work/m5-pro-dcp" 'apple,j714s\0apple,t6050\0apple,arm-platform\0' 'display-subsystem' 'platform-display-subsystem-card'

# Off Apple Silicon -> empty output even if M5 paths exist
out=$(run_helper "$work/bin-other" "$work/m5-pro-dcp")
[[ -z $out ]] || fail 'off Apple Silicon emits nothing' "$out"
pass 'off Apple Silicon emits nothing'

# M1/M2 (soc/display-subsystem) -> empty output
make_tree "$work/m1-max" 'apple,j316c\0apple,t6001\0apple,arm-platform\0' 'soc/display-subsystem' 'platform-soc:display-subsystem-card'
out=$(run_helper "$work/bin-apple" "$work/m1-max")
[[ -z $out ]] || fail 'M1/M2 emits no M5 display env' "$out"

# M3/M4 with root-level display-subsystem and card -> empty output
make_tree "$work/m3-max" 'apple,j514c\0apple,t6031\0apple,arm-platform\0' 'display-subsystem' 'platform-display-subsystem-card'
out=$(run_helper "$work/bin-apple" "$work/m3-max")
[[ -z $out ]] || fail 'M3 Max with root-level display-subsystem emits no M5 display env' "$out"

make_tree "$work/m4-max" 'apple,j616c\0apple,t6041\0apple,arm-platform\0' 'display-subsystem' 'platform-display-subsystem-card'
out=$(run_helper "$work/bin-apple" "$work/m4-max")
[[ -z $out ]] || fail 'M4 Max with root-level display-subsystem emits no M5 display env' "$out"
pass 'M1-M4 Macs (including M3/M4 root-level display-subsystem) emit nothing'

# Production helper ignores fixture root env vars
out=$(run_helper "$work/bin-apple" "$work/m4-max" OMARCHY_MAC_PROC="$work/m5-pro-dcp/proc" OMARCHY_MAC_DEV="$work/m5-pro-dcp/dev")
[[ -z $out ]] || fail 'production helper ignores OMARCHY_MAC_PROC/DEV' "$out"
pass 'production helper ignores fixture root environment overrides'

# M5 Pro without DCP card (simpledrm fallback) -> empty output
make_tree "$work/m5-pro-simple" 'apple,j714s\0apple,t6050\0apple,arm-platform\0' 'display-subsystem'
out=$(run_helper "$work/bin-apple" "$work/m5-pro-simple")
[[ -z $out ]] || fail 'M5 Pro without DCP card emits no env' "$out"

# M5 Air (J815 / T8142) without DCP card -> empty output
make_tree "$work/m5-air-simple" 'apple,j815\0apple,t8142\0apple,arm-platform\0' 'display-subsystem'
out=$(run_helper "$work/bin-apple" "$work/m5-air-simple")
[[ -z $out ]] || fail 'M5 Air without DCP card emits no env' "$out"
pass 'M5 Pro and M5 Air without DCP card keep simpledrm fallback'

# M5 Pro with DCP card -> emits the 3 variables (no ASAHI_M5_BRINGUP)
out=$(run_helper "$work/bin-apple" "$work/m5-pro-dcp")
[[ $out == "$expected_all" ]] || fail 'M5 Pro with DCP card emits two-card Zink environment' "$out"

# M5 Air (J815 / T8142) with DCP card -> emits the same 3 variables
make_tree "$work/m5-air-dcp" 'apple,j815\0apple,t8142\0apple,arm-platform\0' 'display-subsystem' 'platform-display-subsystem-card'
out=$(run_helper "$work/bin-apple" "$work/m5-air-dcp")
[[ $out == "$expected_all" ]] || fail 'M5 Air with DCP card emits two-card Zink environment' "$out"
pass 'M5 Pro (T6050) and M5 Air (T8142) with DCP card emit two-card Zink environment'

# Existing values win, including intentionally empty ones
out=$(run_helper "$work/bin-apple" "$work/m5-pro-dcp" \
  AQ_DRM_DEVICES=/dev/dri/card9 AQ_NO_MODIFIERS=0 MESA_LOADER_DRIVER_OVERRIDE=asahi)
[[ -z $out ]] || fail 'pre-set non-empty variables are not overwritten' "$out"

out=$(run_helper "$work/bin-apple" "$work/m5-air-dcp" \
  AQ_DRM_DEVICES= AQ_NO_MODIFIERS= MESA_LOADER_DRIVER_OVERRIDE=)
[[ -z $out ]] || fail 'pre-set empty variables are not overwritten' "$out"

out=$(run_helper "$work/bin-apple" "$work/m5-pro-dcp" MESA_LOADER_DRIVER_OVERRIDE=)
expected_partial=$'AQ_DRM_DEVICES=/dev/dri/by-path/platform-display-subsystem-card\nAQ_NO_MODIFIERS=1'
[[ $out == "$expected_partial" ]] || fail 'partial override keeps the set variable and emits the rest' "$out"
pass 'existing environment values (including empty values) win over defaults'
