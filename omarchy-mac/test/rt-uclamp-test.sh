#!/bin/bash
set -euo pipefail
source "$(dirname "$0")/base-test.sh"
stage=$(mktemp -d); trap 'rm -rf "$stage"' EXIT
"$ROOT/install" "$stage"
conf=$stage/usr/lib/sysctl.d/90-omarchy-mac-rt-uclamp.conf
[[ -f $conf && ! -L $conf ]] || fail 'the realtime clamp default is staged in the vendor sysctl directory'
# systemd-sysctl skips an unknown key without an error, so a misspelt key would ship and do nothing.
settings=$(grep -Ev '^[[:space:]]*([#;]|$)' "$conf")
[[ $settings == 'kernel.sched_util_clamp_min_rt_default = 0' ]] || fail 'the file sets exactly kernel.sched_util_clamp_min_rt_default = 0' "$settings"
pass 'realtime threads get no default clamp floor (kernel.sched_util_clamp_min_rt_default = 0)'
