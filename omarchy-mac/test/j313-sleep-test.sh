#!/bin/bash
set -euo pipefail
source "$(dirname "$0")/base-test.sh"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
"$ROOT/install" "$work/stage"
units=$work/stage/usr/lib/systemd/system
unit=omarchy-mac-j313-sleep.service
helper=$work/stage/usr/lib/omarchy-mac/j313-sleep
[[ -x $helper && -f $units/$unit && ! -L $units/multi-user.target.wants/$unit ]] || fail 'opt-in only'
grep -Fxq 'ExecStart=/usr/lib/omarchy-mac/j313-sleep' "$units/$unit" || fail 'unit runs the helper'
grep -Fxq 'WantedBy=multi-user.target' "$units/$unit" || fail 'unit can be enabled'

export OMARCHY_MAC_SLEEP_ROOT=$work
export PATH=$work/bin:$PATH
mkdir -p "$work"/{bin,proc/device-tree/chosen,sys/power,sys/module,etc/omarchy-mac}
stub_apple_predicate "$work/bin"
cat >"$work/bin/omarchy-hw-platform" <<'STUB'
#!/bin/bash
echo aarch64-apple
STUB
cat >"$work/bin/modinfo" <<'STUB'
#!/bin/bash
printf '%s:description\n' keystore_only trusted_keys filevault_api
if [[ ! -e $OMARCHY_MAC_SLEEP_ROOT/old ]]; then echo 'xart_guard:description'; fi
STUB
cat >"$work/bin/udevadm" <<'STUB'
#!/bin/bash
echo "wait $*" >>"$OMARCHY_MAC_SLEEP_ROOT/events"
[[ ! -e $OMARCHY_MAC_SLEEP_ROOT/timeout ]]
STUB
cat >"$work/bin/modprobe" <<'STUB'
#!/bin/bash
echo "load $*" >>"$OMARCHY_MAC_SLEEP_ROOT/events"
STUB
chmod +x "$work/bin/"*
tree=$work/proc/device-tree
firmware=$tree/chosen/asahi,os-fw-version
mode=$work/sys/power/mem_sleep
skip() {
  : >"$work/events"
  "$helper"
  [[ ! -s $work/events ]] || fail "$1"
}
printf 'apple,j313\0apple,t8103\0' >"$tree/compatible"
printf '13.5\0' >"$firmware"
echo 's2idle [deep]' >"$mode"
"$helper"
diff -u - "$work/events" <<EXPECTED
wait wait --timeout=20 $work/dev/disk/by-partlabel/iBootSystemContainer
load apple-sep keystore_only=1 xart_guard=2 trusted_keys=0 filevault_api=0
EXPECTED
touch "$work/timeout"
: >"$work/events"
if "$helper"; then fail 'partition timeout'; fi
if grep -q '^load ' "$work/events"; then fail 'loaded before partition'; fi
rm "$work/timeout"
touch "$work/old"
skip 'missing guard'
rm "$work/old"
mkdir "$work/sys/module/apple_sep"
skip 'already loaded'
rmdir "$work/sys/module/apple_sep"
touch "$work/etc/omarchy-mac/touchid-on"
skip 'Touch ID owns the driver'
rm "$work/etc/omarchy-mac/touchid-on"
echo '[s2idle] deep' >"$mode"
skip 's2idle selected'
echo 's2idle [deep]' >"$mode"
printf '27.2\0' >"$firmware"
skip 'other firmware'
printf '13.5\0' >"$firmware"
printf 'apple,j293\0apple,t8103\0' >"$tree/compatible"
skip 'other M1'
pass 'J313 sleep loads restricted SEP only on the selected configuration'
