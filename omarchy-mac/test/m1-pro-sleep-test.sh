#!/bin/bash
set -euo pipefail
source "$(dirname "$0")/base-test.sh"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
"$ROOT/install" "$work/stage"
units=$work/stage/usr/lib/systemd/system
unit=omarchy-mac-m1-pro-sleep.service
helper=$work/stage/usr/lib/omarchy-mac/m1-pro-sleep
[[ -x $helper && $(readlink "$units/multi-user.target.wants/$unit") == "../$unit" ]] ||
  fail 'the package installs the sleep helper and starts it at boot'
for line in 'ExecCondition=/usr/bin/omarchy-hw-apple-silicon' 'ConditionPathExists=!/etc/omarchy-mac/touchid-on' \
  'ExecStart=/usr/lib/omarchy-mac/m1-pro-sleep' 'Before=sleep.target' \
  'After=local-fs.target systemd-modules-load.service omarchy-mac-touchid-status.service'; do
  grep -Fxq "$line" "$units/$unit" || fail "missing unit directive: $line"
done
if command -v systemd-analyze >/dev/null; then
  stub_systemd_boot_targets "$work/stage"
  printf '#!/bin/sh\nexit 0\n' >"$work/stage/usr/bin/omarchy-hw-apple-silicon"
  chmod +x "$work/stage/usr/bin/omarchy-hw-apple-silicon"
  systemd-analyze --root="$work/stage" verify --man=no "/usr/lib/systemd/system/$unit"
fi
pass 'the boot unit runs before sleep and respects Touch ID setup'

export OMARCHY_MAC_SLEEP_ROOT=$work/fixture
root=$OMARCHY_MAC_SLEEP_ROOT
tree=$root/proc/device-tree
mode=$root/sys/power/mem_sleep
module=$root/sys/module/apple_sep
driver=$root/sys/bus/platform/drivers/apple_sep
consent=$root/etc/omarchy-mac/m1-pro-deep-sleep
mkdir -p "$work/bin"
stub_apple_predicate "$work/bin"
cat >"$work/bin/omarchy-hw-platform" <<'STUB'
#!/bin/bash
echo "${PLATFORM:-aarch64-apple}"
STUB
cat >"$work/bin/modinfo" <<'STUB'
#!/bin/bash
[[ $* == "-F parm apple-sep" ]] || exit 1
cat "$OMARCHY_MAC_SLEEP_ROOT/parameters"
STUB
cat >"$work/bin/udevadm" <<'STUB'
#!/bin/bash
echo wait >>"$OMARCHY_MAC_SLEEP_ROOT/calls"
[[ $* == "wait --timeout=20 $OMARCHY_MAC_SLEEP_ROOT/dev/disk/by-partlabel/iBootSystemContainer" && ! -e $OMARCHY_MAC_SLEEP_ROOT/missing ]]
STUB
cat >"$work/bin/modprobe" <<'STUB'
#!/bin/bash
root=$OMARCHY_MAC_SLEEP_ROOT
if [[ $* == "-c" ]]; then
  cat "$root/config"
  exit $?
fi
echo "$*" >>"$root/calls"
[[ $(<"$root/sys/power/mem_sleep") == "s2idle" ]] || exit 1
[[ ! -e $root/load-error ]] || exit 1
mkdir -p "$root/sys/module/apple_sep/parameters"
echo "${ATTACH:-1}" >"$root/sys/module/apple_sep/parameters/keystore_only"
[[ ! -e $root/unbound ]] || exit 0
diag=$root/sys/bus/platform/drivers/apple_sep/396400000.sep/diag
mkdir -p "$diag"
echo "${WRITES:-disabled}" >"$diag/xart"
echo "${STATE:-awake}" >"$diag/sleep"
echo "${KEYSTORE:-open}" >"$diag/keystore"
STUB
cat >"$work/bin/sleep" <<'STUB'
#!/bin/bash
if [[ -f $OMARCHY_MAC_SLEEP_ROOT/delay ]]; then
  echo open >"$OMARCHY_MAC_SLEEP_ROOT/sys/bus/platform/drivers/apple_sep/396400000.sep/diag/keystore"
fi
STUB
chmod +x "$work/bin/"*
export PATH="$work/bin:$PATH"

fixture() {
  rm -rf "$root"
  mkdir -p "$root/sys/power" "$tree/chosen" "$tree/soc/sep@1" "$root/etc/omarchy-mac"
  printf 'apple,%s\0apple,t6000\0apple,arm-platform\0' "${1:-j314s}" >"$tree/compatible"
  printf 'apple,sep\0' >"$tree/soc/sep@1/compatible"
  printf 'okay\0' >"$tree/soc/sep@1/status"
  touch "$tree/chosen/aurora,s2r-mailbox" "$consent" "$root/config" "$root/calls"
  printf '%s:description\n' keystore_only trusted_keys filevault_api xart_guard >"$root/parameters"
  echo 's2idle [deep]' >"$mode"
}

for board in j314s j316s; do
  fixture "$board"
  touch "$root/delay"
  KEYSTORE=unknown "$helper"
  [[ $(<"$mode") == "deep" && $(<"$root/calls") == $'wait\n--first-time --ignore-install apple-sep keystore_only=1 trusted_keys=0 filevault_api=0 xart_guard=2' ]] ||
    fail "$board waits for a verified read-only attach before restoring deep sleep"
done
pass 'both M1 Pro boards wait for a read-only driver and keep Touch ID off'

for scenario in platform max wrong-chip no-mailbox idle no-deep touchid existing; do
  fixture
  case $scenario in
    platform) export PLATFORM=x86 ;;
    max) printf 'apple,j314c\0apple,t6001\0' >"$tree/compatible" ;;
    wrong-chip) printf 'apple,j314s\0apple,t60001\0' >"$tree/compatible" ;;
    no-mailbox) rm "$tree/chosen/aurora,s2r-mailbox" ;;
    idle) echo '[s2idle] deep' >"$mode" ;;
    no-deep) echo '[s2idle]' >"$mode" ;;
    touchid) touch "$root/etc/omarchy-mac/touchid-on" ;;
    existing) mkdir -p "$driver/396400000.sep" ;;
  esac
  original=$(<"$mode")
  "$helper"
  [[ ! -s $root/calls && $(<"$mode") == "$original" ]] || fail "$scenario must remain untouched"
  unset PLATFORM
done
pass 'other boards, existing bindings, Touch ID and an explicit s2idle keep their settings'

fixture
rm "$consent"
"$helper"
[[ $(<"$mode") == "s2idle" && ! -s $root/calls ]] || fail 'no load without separate owner consent'
pass 'without consent the boot selects s2idle and never loads the driver'

for scenario in disabled wrong-node old-kernel config-error custom terminator missing preloaded load-error unbound attach writes timeout held; do
  fixture
  case $scenario in
    disabled) printf 'disabled\0' >"$tree/soc/sep@1/status" ;;
    wrong-node) printf 'apple,sep-other\0' >"$tree/soc/sep@1/compatible" ;;
    old-kernel) sed -i '/keystore_only/d' "$root/parameters" ;;
    config-error) rm "$root/config" ;;
    custom) echo 'options apple-sep xart_guard=0' >"$root/config" ;;
    terminator) echo 'options apple_sep --' >"$root/config" ;;
    missing | load-error | unbound) touch "$root/$scenario" ;;
    preloaded) mkdir -p "$module" ;;
    attach) export ATTACH=0 ;;
    writes) export WRITES=enabled ;;
    timeout) export KEYSTORE=closed ;;
    held) export STATE=held ;;
  esac
  if "$helper" >"$work/log" 2>&1; then fail "$scenario must report a failed attach"; fi
  if [[ $(<"$mode") != "s2idle" ]] || ! grep -q 'Keeping s2idle' "$work/log"; then
    fail "$scenario must retain the fallback" "$(cat "$work/log")"
  fi
  case $scenario in
    load-error | unbound | attach | writes | timeout | held) grep -q 'apple-sep' "$root/calls" || fail "$scenario never attempted a load" ;;
    *) if grep -q 'apple-sep' "$root/calls"; then fail "$scenario must not load a driver"; fi ;;
  esac
  unset ATTACH WRITES KEYSTORE STATE
done
pass 'invalid inputs, unsafe options and driver failures keep s2idle selected'
