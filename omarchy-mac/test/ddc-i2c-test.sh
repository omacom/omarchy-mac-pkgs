#!/bin/bash
set -euo pipefail
source "$(dirname "$0")/base-test.sh"

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
"$ROOT/install" "$work/stage"

rule="$work/stage/usr/lib/udev/rules.d/66-omarchy-mac-ddc-i2c.rules"
[[ -f $rule ]] || fail 'DDC/CI udev rule is staged'
[[ $(grep -Ev '^[[:space:]]*(#|$)' "$rule") == 'SUBSYSTEM=="i2c-dev", KERNEL=="i2c-[0-9]*", SUBSYSTEMS=="platform", DRIVERS=="apple-drm", TAG+="uaccess"' ]] ||
  fail 'only apple-drm platform buses should receive uaccess on add and change'
if command -v udevadm >/dev/null && udevadm verify --help >/dev/null 2>&1; then
  udevadm verify --resolve-names=never "$rule" || fail 'udevadm rejected the DDC/CI rule'
else
  printf 'skip - udevadm verify unavailable\n'
fi
pass 'staged DDC/CI rule limits access to apple-drm'

# Arch already triggers change events unless the administrator opted out.
[[ ! -e $work/stage/usr/share/libalpm/hooks/92-omarchy-mac-ddc-i2c.hook ]] ||
  fail 'a second i2c-dev trigger bypasses the systemd update opt-out'
pass 'DDC/CI updates use the systemd udev hook'
