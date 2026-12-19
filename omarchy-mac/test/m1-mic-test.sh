#!/bin/bash
set -euo pipefail
source "$(dirname "$0")/base-test.sh"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
"$ROOT/install" "$work/stage"
units=$work/stage/usr/lib/systemd/system
unit=omarchy-mac-m1-mic.service
helper=$work/stage/usr/lib/omarchy-mac/m1-mic
[[ -x $helper && $(readlink "$units/multi-user.target.wants/$unit") == "../$unit" ]] ||
  fail 'the package installs the microphone helper and starts it at boot'
for line in 'ExecCondition=/usr/bin/omarchy-hw-apple-silicon' 'ConditionPathExists=/etc/omarchy-mac/m1-microphone' \
  'ConditionPathExists=!/etc/omarchy-mac/touchid-on' 'ExecStart=/usr/lib/omarchy-mac/m1-mic'; do
  grep -Fxq "$line" "$units/$unit" || fail "missing unit directive: $line"
done
if command -v systemd-analyze >/dev/null; then
  stub_systemd_boot_targets "$work/stage"
  printf '#!/bin/sh\nexit 0\n' >"$work/stage/usr/bin/omarchy-hw-apple-silicon"
  chmod +x "$work/stage/usr/bin/omarchy-hw-apple-silicon"
  systemd-analyze --root="$work/stage" verify --man=no "/usr/lib/systemd/system/$unit"
fi
pass 'the boot unit needs permission and respects Touch ID setup'

export OMARCHY_MAC_MIC_ROOT=$work/fixture
root=$OMARCHY_MAC_MIC_ROOT
tree=$root/proc/device-tree
module=$root/sys/module/apple_sep
driver=$root/sys/bus/platform/drivers/apple_sep
consent=$root/etc/omarchy-mac/m1-microphone
mkdir -p "$work/bin"
stub_apple_predicate "$work/bin"
cat >"$work/bin/omarchy-hw-platform" <<'STUB'
#!/bin/bash
echo "${PLATFORM:-aarch64-apple}"
STUB
cat >"$work/bin/modinfo" <<'STUB'
#!/bin/bash
[[ $* == "-F parm apple-sep" ]] || exit 1
cat "$OMARCHY_MAC_MIC_ROOT/parameters"
STUB
cat >"$work/bin/udevadm" <<'STUB'
#!/bin/bash
[[ ! -e $OMARCHY_MAC_MIC_ROOT/missing ]]
STUB
cat >"$work/bin/modprobe" <<'STUB'
#!/bin/bash
root=$OMARCHY_MAC_MIC_ROOT
if [[ $* == "-c" ]]; then
  cat "$root/config"
  exit $?
fi
echo "$*" >>"$root/calls"
[[ ! -e $root/load-error ]] || exit 1
mkdir -p "$root/sys/module/apple_sep/parameters"
echo "${ATTACH:-1}" >"$root/sys/module/apple_sep/parameters/keystore_only"
diag=$root/sys/bus/platform/drivers/apple_sep/242400000.sep/diag
mkdir -p "$diag"
echo "${WRITES:-disabled}" >"$diag/xart"
echo "${KEYSTORE:-open}" >"$diag/keystore"
STUB
printf '#!/bin/bash\n' >"$work/bin/sleep"
chmod +x "$work/bin/"*
export PATH="$work/bin:$PATH"

fixture() {
  rm -rf "$root"
  mkdir -p "$tree" "$root/etc/omarchy-mac"
  printf 'apple,%s\0apple,t8103\0apple,arm-platform\0' "${1:-j313}" >"$tree/compatible"
  touch "$consent" "$root/config" "$root/calls"
  printf '%s:description\n' keystore_only trusted_keys filevault_api xart_guard >"$root/parameters"
}

for board in j313 j293; do
  fixture "$board"
  "$helper" >/dev/null
  [[ $(<"$root/calls") == '--first-time --ignore-install apple-sep keystore_only=1 trusted_keys=0 filevault_api=0 xart_guard=2' ]] ||
    fail "$board loads the driver read-only"
done
pass 'both M1 MacBooks load the driver read-only'

for scenario in platform desktop pro no-consent touchid existing; do
  fixture
  case $scenario in
    platform) export PLATFORM=x86 ;;
    desktop) fixture j274 ;;
    pro) printf 'apple,j314s\0apple,t6000\0' >"$tree/compatible" ;;
    no-consent) rm "$consent" ;;
    touchid) touch "$root/etc/omarchy-mac/touchid-on" ;;
    existing) mkdir -p "$driver/242400000.sep" ;;
  esac
  "$helper"
  [[ ! -s $root/calls ]] || fail "$scenario must remain untouched"
  unset PLATFORM
done
pass 'other Macs, missing permission, Touch ID and existing bindings are left alone'

for scenario in old-kernel config-error custom missing preloaded load-error attach writes timeout; do
  fixture
  case $scenario in
    old-kernel) sed -i '/keystore_only/d' "$root/parameters" ;;
    config-error) rm "$root/config" ;;
    custom) echo 'options apple-sep xart_guard=0' >"$root/config" ;;
    missing | load-error) touch "$root/$scenario" ;;
    preloaded) mkdir -p "$module" ;;
    attach) export ATTACH=0 ;;
    writes) export WRITES=enabled ;;
    timeout) export KEYSTORE=closed ;;
  esac
  if "$helper" >"$work/log" 2>&1; then fail "$scenario must report a failure"; fi
  grep -q 'stays off' "$work/log" || fail "$scenario must say why" "$(cat "$work/log")"
  case $scenario in
    load-error | attach | writes | timeout) grep -q 'apple-sep' "$root/calls" || fail "$scenario never attempted a load" ;;
    *) [[ ! -s $root/calls ]] || fail "$scenario must not load a driver" ;;
  esac
  unset ATTACH WRITES KEYSTORE
done
pass 'unsafe options and driver failures are reported'
