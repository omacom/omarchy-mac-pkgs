#!/bin/bash
set -euo pipefail
source "$(dirname "$0")/base-test.sh"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
"$ROOT/install" "$work/stage"
units=$work/stage/usr/lib/systemd/system
unit=omarchy-mac-sep-readonly.service
helper=$work/stage/usr/lib/omarchy-mac/sep-readonly
[[ -x $helper && $(readlink "$units/multi-user.target.wants/$unit") == "../$unit" ]] ||
  fail 'the package installs one read-only loader at boot'
for line in 'ExecCondition=/usr/bin/omarchy-hw-apple-silicon' 'ExecStart=/usr/lib/omarchy-mac/sep-readonly' \
  'After=local-fs.target systemd-modules-load.service omarchy-mac-touchid-status.service omarchy-mac-touchid-load.service' \
  'Before=omarchy-mac-m1-pro-sleep.service omarchy-mac-touchid-wait.service display-manager.service sleep.target' \
  'Type=oneshot' 'TimeoutStartSec=45s'; do
  grep -Fxq "$line" "$units/$unit" || fail "missing unit directive: $line"
done
! grep -Eq '^(Wants|Requires|BindsTo|After)=.*\.device' "$units/$unit" || fail 'no unconditional partition wait'

export OMARCHY_MAC_SEP_ROOT=$work/fixture
root=$OMARCHY_MAC_SEP_ROOT
tree=$root/proc/device-tree
settings=$root/etc/omarchy-mac
mode=$root/sys/power/mem_sleep
module=$root/sys/module/apple_sep
diag=$root/sys/bus/platform/drivers/apple_sep/396400000.sep/diag
if command -v systemd-analyze >/dev/null; then
  stub_systemd_boot_targets "$work/stage"
  printf '#!/bin/sh\nexit 0\n' >"$work/stage/usr/bin/omarchy-hw-apple-silicon"
  chmod +x "$work/stage/usr/bin/omarchy-hw-apple-silicon"
  systemd-analyze --root="$work/stage" verify --man=no "/usr/lib/systemd/system/$unit"
  mapfile -t conditions < <(sed -n "s|/etc/omarchy-mac/|$settings/|p" "$units/$unit")
  enabled() { systemd-analyze condition "${conditions[@]}" >/dev/null 2>&1; }
  mkdir -p "$settings"
  ! enabled || fail 'no opt-in skips the unit'
  for option in m1-microphone sep-deep-sleep; do
    touch "$settings/$option"
    enabled || fail "$option alone starts the unit"
    touch "$settings/touchid-on"
    ! enabled || fail 'Touch ID takes precedence'
    rm "$settings/$option" "$settings/touchid-on"
  done
  pass 'systemd accepts the unit and either opt-in while Touch ID is off'
fi

mkdir "$work/bin"
stub_apple_predicate "$work/bin"
printf '#!/bin/bash\necho "${PLATFORM:-aarch64-apple}"\n' >"$work/bin/omarchy-hw-platform"
cat >"$work/bin/modinfo" <<'STUB'
#!/bin/bash
[[ -z ${MODPROBE_OPTIONS+x} && $* == "-F parmtype apple-sep" ]] || exit 1
cat "${0%/*}/../fixture/parameters"
STUB
cat >"$work/bin/udevadm" <<'STUB'
#!/bin/bash
root=$OMARCHY_MAC_SEP_ROOT
echo wait >>"$root/calls"
[[ $* == "wait --timeout=20 $root/dev/disk/by-partlabel/iBootSystemContainer" ]] || exit 1
[[ ! -e $root/missing ]] || exit 1
if [[ -f $root/revoke ]]; then rm "$root/etc/omarchy-mac/sep-deep-sleep"; fi
if [[ -f $root/agree ]]; then touch "$root/etc/omarchy-mac/touchid-on"; fi
if [[ -f $root/idle ]]; then echo '[s2idle] deep' >"$root/sys/power/mem_sleep"; fi
if [[ -f $root/revoke-mic ]]; then rm "$root/etc/omarchy-mac/m1-microphone"; fi
STUB
cat >"$work/bin/modprobe" <<'STUB'
#!/bin/bash
[[ -z ${MODPROBE_OPTIONS+x} ]] || exit 1
root=${0%/*}/../fixture
if [[ $* == "-c" ]]; then
  cat "$root/config"
  exit $?
fi
echo "$*" >>"$root/calls"
if flock -n "$root/run/omarchy-mac/touchid.lock" true; then exit 1; fi
[[ ! -e $root/load-error ]] || exit 1
mode=$root/sys/power/mem_sleep
if [[ -e $mode ]]; then
  case $(<"$mode") in
    s2idle | "[s2idle]" | "[s2idle] deep") ;;
    *) exit 1 ;;
  esac
fi
mkdir -p "$root/sys/module/apple_sep/parameters"
cp "$root/keystore_only" "$root/sys/module/apple_sep/parameters/"
[[ ! -e $root/unbound ]] || exit 0
diag=$root/sys/bus/platform/drivers/apple_sep/396400000.sep/diag
mkdir -p "${diag%/*}"
cp -R "$root/diag" "$diag"
STUB
cat >"$work/bin/sleep" <<'STUB'
#!/bin/bash
if [[ -f $OMARCHY_MAC_SEP_ROOT/delay ]]; then
  echo open >"$OMARCHY_MAC_SEP_ROOT/sys/bus/platform/drivers/apple_sep/396400000.sep/diag/keystore"
fi
STUB
chmod +x "$work/bin/"*
export PATH="$work/bin:$PATH"
export MODPROBE_OPTIONS='--config=/unexpected'
kernel() {
  mkdir -p "$root/proc/sys/kernel" "$root/usr/lib/modules/$1"
  echo "$1" >"$root/proc/sys/kernel/osrelease"
  echo "${2:-linux-aurora}" >"$root/usr/lib/modules/$1/pkgbase"
}
fixture() {
  rm -rf "$root"
  mkdir -p "$tree/chosen" "$tree/soc/sep@1" "$settings" "$root/sys/power" "$root/sys/devices/system/cpu"
  printf 'apple,%s\0apple,%s\0apple,arm-platform\0' "${1:-j313}" "${2:-t8103}" >"$tree/compatible"
  printf 'apple,sep\0' >"$tree/soc/sep@1/compatible"
  printf 'okay\0' >"$tree/soc/sep@1/status"
  printf '13.5\0' >"$tree/chosen/asahi,os-fw-version"
  echo 0-7 >"$root/sys/devices/system/cpu/present"
  touch "$tree/chosen/aurora,s2r-mailbox" "$root/config" "$root/calls" "$root/proc/cmdline"
  printf '%s\n' keystore_only:byte trusted_keys:u8 filevault_api:u8 xart_guard:i8 >"$root/parameters"
  echo 1 >"$root/keystore_only"
  mkdir "$root/diag"
  echo disabled >"$root/diag/xart"
  echo awake >"$root/diag/sleep"
  echo open >"$root/diag/keystore"
  echo 0 >"$root/diag/xart_guard"
  echo 'xart_writes=0 provision_keybag=1 xart_guard=0 trusted_keys=0 filevault_api=0 xarm_trace=0' >"$root/diag/policy"
  echo 's2idle [deep]' >"$mode"
  kernel 7.3.0-15-1-ARCH
}
show_mode() {
  # Emulate how sysfs shows a mode after a write.
  case $(<"$mode") in
    deep) echo 's2idle [deep]' >"$mode" ;;
    s2idle) echo '[s2idle] deep' >"$mode" ;;
  esac
}
one_load() {
  "$helper" >"$work/log" 2>&1 || fail "$1 should succeed" "$(cat "$work/log")"
  [[ $(<"$root/calls") == $'wait\n--first-time --ignore-install apple-sep keystore_only=1 trusted_keys=0 filevault_api=0 xart_guard=2' ]] ||
    fail "$1 must wait and load exactly once" "$(cat "$root/calls")"
  [[ ! -e $settings/touchid-on ]] || fail 'read-only startup never grants Touch ID consent'
}
for feature in sleep microphone both; do
  fixture
  if [[ $feature != "microphone" ]]; then touch "$settings/sep-deep-sleep"; fi
  if [[ $feature != "sleep" ]]; then touch "$settings/m1-microphone"; fi
  if [[ $feature == "microphone" ]]; then
    rm "$tree/chosen/"* "$mode"
  fi
  touch "$root/delay"
  echo closed >"$root/diag/keystore"
  one_load "$feature"
  if [[ $feature != "microphone" ]]; then
    [[ $(<"$mode") == "deep" ]] || fail "$feature must restore deep on Aurora 15"
  fi
done
fixture j700 t8140
rm "$tree/chosen/asahi,os-fw-version"
touch "$settings/sep-deep-sleep"
one_load Neo
[[ $(<"$mode") == "deep" ]] || fail 'the Neo restores deep after the handshake'
pass 'two independent Air opt-ins share one load and the Neo accepts the sleep opt-in'

for scenario in microphone other-firmware firmware mailbox old-kernel revoked idle; do
  fixture
  touch "$settings/m1-microphone"
  case $scenario in firmware | mailbox | old-kernel | revoked) touch "$settings/sep-deep-sleep" ;; esac
  case $scenario in
    other-firmware | firmware) printf '14.6\0' >"$tree/chosen/asahi,os-fw-version" ;;
    mailbox) rm "$tree/chosen/aurora,s2r-mailbox" ;;
    old-kernel) kernel 7.3.0-14-2-ARCH ;;
    revoked) touch "$root/revoke" ;;
    idle) echo '[s2idle]' >"$mode" ;;
  esac
  echo held >"$root/diag/sleep"
  one_load "$scenario"
  [[ $(<"$mode") == "s2idle" || $(<"$mode") == "[s2idle]" ]] || fail "$scenario must leave the Air in s2idle"
done
fixture
touch "$settings/m1-microphone"
echo '[deep]' >"$mode"
if "$helper" >"$work/log" 2>&1 || grep -q apple-sep "$root/calls"; then fail 'no microphone load if s2idle is unavailable'; fi
pass 'microphone startup alone or with a refused sleep choice never enables deep sleep'

for release in 7.2.0-99-1-ARCH 7.3.0-14-9-ARCH 7.3.0-9-1-ARCH unknown 7.3.0-18-2-ARCH; do
  fixture
  kernel "$release"
  if [[ $release == "7.3.0-18-2-ARCH" ]]; then kernel "$release" linux-other; fi
  touch "$settings/sep-deep-sleep"
  echo 'mem_sleep_default=deep' >"$root/proc/cmdline"
  "$helper" >"$work/log" 2>&1
  [[ ! -s $root/calls && $(<"$mode") == "s2idle" ]] || fail "refuse sleep on $release even when deep is forced"
done
fixture
kernel 7.3.0-18-2-ARCH
touch "$settings/sep-deep-sleep"
one_load 'newer Aurora kernel'
[[ $(<"$mode") == "deep" ]] || fail 'a newer Aurora restores deep'
pass 'sleep checks the running Aurora release, including a forced deep default'

for scenario in platform none touchid wrong-chip wrong-board mic-chip mic-board neo-chip neo-mic idle firmware mailbox ten-cores no-policy no-consent pro-firmware pro-board; do
  fixture
  case $scenario in
    platform) export PLATFORM=x86 ;;
    wrong-chip) fixture j313 t81030 ;;
    wrong-board) fixture j293 t8103 ;;
    mic-chip) fixture j313 t81030; touch "$settings/m1-microphone" ;;
    mic-board) fixture j293 t8103; touch "$settings/m1-microphone" ;;
    neo-chip) fixture j700 t81400 ;;
    neo-mic) fixture j700 t8140; touch "$settings/m1-microphone" ;;
    idle) echo '[s2idle] deep' >"$mode" ;;
    firmware) printf '13.50\0' >"$tree/chosen/asahi,os-fw-version" ;;
    mailbox) rm "$tree/chosen/aurora,s2r-mailbox" ;;
    touchid) touch "$settings/touchid-on" "$settings/m1-microphone" ;;
    ten-cores | no-policy | no-consent | pro-firmware | pro-board)
      fixture j314s t6000
      if [[ $scenario == "pro-board" ]]; then fixture j316s t6000; fi
      if [[ $scenario == "pro-firmware" ]]; then printf '27.2\0' >"$tree/chosen/asahi,os-fw-version"; fi
      [[ $scenario == "no-policy" ]] || touch "$settings/m1-pro-deep-sleep"
      if [[ $scenario == "ten-cores" ]]; then echo 0-9 >"$root/sys/devices/system/cpu/present"; fi
      ;;
  esac
  case $scenario in none | mic-chip | mic-board | neo-mic | no-consent) ;; *) touch "$settings/sep-deep-sleep" ;; esac
  original=$(<"$mode")
  "$helper"
  [[ ! -s $root/calls && $(<"$mode") == "$original" ]] || fail "$scenario must remain untouched"
  unset PLATFORM
done
pass 'no load on other platforms, unsupported boards, missing consent, Touch ID or an explicit s2idle'

for change in agree revoke idle revoke-mic; do
  fixture
  touch "$root/$change"
  if [[ $change == "revoke-mic" ]]; then
    touch "$settings/m1-microphone"
  else
    touch "$settings/sep-deep-sleep"
  fi
  "$helper"
  [[ $(<"$root/calls") == "wait" ]] || fail "recheck $change after the partition wait"
done
fixture
touch "$settings/sep-deep-sleep" "$settings/m1-microphone" "$root/idle"
echo held >"$root/diag/sleep"
one_load 'the microphone after sleep was deselected'
[[ $(<"$mode") == '[s2idle] deep' ]] || fail 'microphone startup must respect the new sleep choice'
for parameter in keystore_only xart_guard trusted_keys filevault_api; do
  for change in missing type; do
    fixture
    touch "$settings/sep-deep-sleep"
    sed -i "/^$parameter:/d" "$root/parameters"
    if [[ $change == "type" ]]; then echo "$parameter:bool" >>"$root/parameters"; fi
    if "$helper" >"$work/log" 2>&1 || [[ -s $root/calls ]]; then fail "reject $parameter ($change) before waiting"; fi
  done
done
pass 'the loader rechecks permission and requires all four parameter names and types'

pro() {
  fixture j314s t6000
  touch "$settings/sep-deep-sleep" "$settings/m1-pro-deep-sleep"
}
policy() {
  show_mode
  OMARCHY_MAC_SLEEP_ROOT=$root "$work/stage/usr/lib/omarchy-mac/m1-pro-sleep" >"$work/policy"
}
for choice in file cmdline; do
  pro
  if [[ $choice == "cmdline" ]]; then
    rm "$settings/m1-pro-deep-sleep"
    echo 'rw mem_sleep_default=deep quiet' >"$root/proc/cmdline"
  fi
  one_load "8-core M1 Pro with $choice"
  [[ $(<"$mode") == "deep" ]] || fail 'restore deep only after readback'
  policy
  [[ $(<"$mode") == 's2idle [deep]' ]] || fail 'the M1 Pro policy accepts a verified opt-in'
done
pass 'M1 Pro requires both permissions and waits in s2idle for the handshake'

for board in j313 j700; do
  if [[ $board == "j313" ]]; then fixture; else fixture j700 t8140; fi
  touch "$settings/sep-deep-sleep"
  echo held >"$root/diag/sleep"
  if "$helper" >"$work/log" 2>&1; then fail "$board must reject an incomplete handshake"; fi
  [[ -d $diag && $(<"$mode") == "s2idle" ]] || fail "$board must stay in s2idle after a failed readback"
done
pass 'failed sleep readbacks leave both the Air and Neo in s2idle'

for source in fresh preloaded; do
  for scenario in valid trusted_keys filevault_api xart_writes partial duplicate missing-policy missing-guard wrong-guard mismatch; do
    fixture
    touch "$settings/sep-deep-sleep"
    if [[ $source == "preloaded" ]]; then
      echo 2 >"$root/diag/xart_guard"
      sed -i 's/xart_guard=0/xart_guard=2/' "$root/diag/policy"
    fi
    case $scenario in
      trusted_keys | filevault_api | xart_writes) sed -i "s/$scenario=0/$scenario=1/" "$root/diag/policy" ;;
      partial) sed -i 's/trusted_keys=0/other_trusted_keys=0/' "$root/diag/policy" ;;
      duplicate) sed -i 's/$/ filevault_api=1/' "$root/diag/policy" ;;
      missing-policy) rm "$root/diag/policy" ;;
      missing-guard) rm "$root/diag/xart_guard" ;;
      wrong-guard)
        echo 1 >"$root/diag/xart_guard"
        sed -i 's/xart_guard=./xart_guard=1/' "$root/diag/policy"
        ;;
      mismatch) sed -i 's/xart_guard=./xart_guard=1/' "$root/diag/policy" ;;
    esac
    if [[ $source == "preloaded" ]]; then
      mkdir -p "$module/parameters" "${diag%/*}"
      cp "$root/keystore_only" "$module/parameters/"
      cp -R "$root/diag" "$diag"
    fi
    if [[ $scenario == "valid" ]]; then
      "$helper" >"$work/log" 2>&1 || fail "$source must accept a verified driver" "$(cat "$work/log")"
      [[ $(<"$mode") == "deep" ]] || fail "$source must restore deep"
    else
      if "$helper" >"$work/log" 2>&1; then fail "$source must reject $scenario"; fi
      [[ $(<"$mode") == "s2idle" ]] || fail "$source must keep s2idle for $scenario"
    fi
    if [[ $source == "preloaded" ]]; then
      [[ ! -s $root/calls ]] || fail 'a preloaded driver must never be probed again'
    else
      [[ -d $diag ]] || fail "$scenario must reach readback"
    fi
  done
done
fixture
touch "$settings/sep-deep-sleep"
one_load 'inactive guard on our own read-only load'
show_mode
if "$helper" >"$work/log" 2>&1; then fail 'guard zero cannot prove what a preloaded driver requested'; fi
[[ $(<"$mode") == "s2idle" && $(wc -l <"$root/calls") == 2 ]] || fail 'an unverified preload stays in s2idle without reloading'
pass 'fresh and preloaded drivers require a consistent read-only policy and a known guard request'

for path in usr/lib/aurora-sep/aurora-sep-load usr/lib/systemd/system/aurora-sep.service \
  run/systemd/system/aurora-sep-attach.service etc/modules-load.d/local.conf usr/lib/modules-load.d/sep.conf; do
  fixture
  touch "$settings/m1-microphone"
  mkdir -p "$root/${path%/*}"
  case $path in
    etc/*.conf) echo '  apple_sep' >"$root/$path" ;;
    usr/*.conf) echo 'apple-sep' >"$root/$path" ;;
    *) touch "$root/$path" ;;
  esac
  if "$helper" >"$work/log" 2>&1 || grep -q apple-sep "$root/calls"; then fail "refuse competing loader at $path"; fi
done
fixture
touch "$settings/m1-microphone"
mkdir -p "$root/etc/modules-load.d"
printf '# apple_sep\napple_separator\n' >"$root/etc/modules-load.d/other.conf"
one_load 'unrelated modules-load entries'
pass 'packaged loaders, Aurora units and explicit modules-load entries prevent a second load'

for scenario in disabled custom cmdline terminator config-error loader service missing load-error unbound attach writes timeout held preloaded; do
  pro
  case $scenario in
    disabled) printf 'disabled\0' >"$tree/soc/sep@1/status" ;;
    custom) echo 'install apple-sep /bin/true' >"$root/config" ;;
    cmdline) echo 'quiet apple_sep.xart_guard=0' >"$root/proc/cmdline" ;;
    terminator) echo 'options apple_sep --' >"$root/config" ;;
    config-error) rm "$root/config" ;;
    loader) mkdir -p "$root/usr/local/sbin"; touch "$root/usr/local/sbin/aurora-sep-load" ;;
    service) mkdir -p "$root/etc/systemd/system"; touch "$root/etc/systemd/system/aurora-sep.service" ;;
    missing | load-error | unbound) touch "$root/$scenario" ;;
    attach) echo 0 >"$root/keystore_only" ;;
    writes) echo enabled >"$root/diag/xart" ;;
    timeout) echo closed >"$root/diag/keystore" ;;
    held) echo held >"$root/diag/sleep" ;;
    preloaded) mkdir -p "$module/parameters" "$diag"; echo 0 >"$module/parameters/keystore_only" ;;
  esac
  if "$helper" >"$work/log" 2>&1; then fail "$scenario must report failure"; fi
  policy
  [[ $(<"$mode") == '[s2idle] deep' ]] || fail "$scenario must stay in s2idle even with a binding"
  case $scenario in
    load-error | unbound | attach | writes | timeout | held) grep -q 'apple-sep' "$root/calls" || fail "$scenario never attempted a load" ;;
    *) if grep -q 'apple-sep' "$root/calls"; then fail "$scenario must not load a driver"; fi ;;
  esac
done
pass 'conflicts, missing prerequisites and incomplete or writable attaches fail closed through the M1 Pro policy'
