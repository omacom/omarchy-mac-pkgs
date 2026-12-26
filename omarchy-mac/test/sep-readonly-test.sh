#!/bin/bash
set -euo pipefail
source "$(dirname "$0")/base-test.sh"
unset PLATFORM OMARCHY_MAC_SEP_READY_TIMEOUT OMARCHY_MAC_SEP_LOCK_WAIT
real_sleep=$(command -v sleep)
real_flock=$(command -v flock)
real_stat=$(command -v stat)
export REAL_SLEEP=$real_sleep REAL_FLOCK=$real_flock REAL_STAT=$real_stat
bg_pids=()
work=$(mktemp -d)
cleanup() {
  local pid
  for pid in "${bg_pids[@]}"; do
    kill "$pid" 2>/dev/null || true
    wait "$pid" 2>/dev/null || true
  done
  chmod -R u+w "$work" 2>/dev/null || true
  rm -rf "$work"
}
trap cleanup EXIT
"$ROOT/install" "$work/stage"
units=$work/stage/usr/lib/systemd/system
unit=omarchy-mac-sep-readonly.service
helper=$work/stage/usr/lib/omarchy-mac/sep-readonly
[[ -x $helper && $(readlink "$units/multi-user.target.wants/$unit") == "../$unit" ]] ||
  fail 'the package installs one read-only loader at boot'
for line in 'ConditionPathExists=|/etc/omarchy-mac/sep-deep-sleep' \
  'ConditionPathExists=|/etc/omarchy-mac/m1-microphone' \
  'ConditionPathExists=|/run/omarchy-mac/sep-readonly' \
  'ConditionPathExists=!/etc/omarchy-mac/touchid-on' \
  'ExecCondition=/usr/bin/omarchy-hw-apple-silicon' \
  'ExecCondition=/usr/lib/omarchy-mac/sep-readonly --needed' \
  'ExecStart=/usr/lib/omarchy-mac/sep-readonly' \
  'After=local-fs.target systemd-modules-load.service omarchy-mac-touchid-status.service omarchy-mac-touchid-load.service' \
  'Before=omarchy-mac-m1-pro-sleep.service omarchy-mac-touchid-wait.service sleep.target' \
  'Type=oneshot' 'TimeoutStartSec=60s'; do
  grep -Fxq "$line" "$units/$unit" || fail "missing unit directive: $line"
done
! grep -q '^RemainAfterExit=' "$units/$unit" || fail 'no RemainAfterExit that masks no-op skips as active'
! grep -Eq '^Before=.*display-manager\.service' "$units/$unit" || fail 'read-only SEP startup never blocks display-manager'
! grep -Eq '^(Wants|Requires|BindsTo|After)=.*\.device' "$units/$unit" || fail 'no unconditional partition wait'

export OMARCHY_MAC_SEP_ROOT=$work/fixture
root=$OMARCHY_MAC_SEP_ROOT
tree=$root/proc/device-tree
settings=$root/etc/omarchy-mac
mode=$root/sys/power/mem_sleep
module=$root/sys/module/apple_sep
diag=$root/sys/bus/platform/drivers/apple_sep/396400000.sep/diag
stamp=$root/run/omarchy-mac/sep-readonly
if command -v systemd-analyze >/dev/null; then
  stub_systemd_boot_targets "$work/stage"
  printf '#!/bin/sh\nexit 0\n' >"$work/stage/usr/bin/omarchy-hw-apple-silicon"
  chmod +x "$work/stage/usr/bin/omarchy-hw-apple-silicon"
  systemd-analyze --root="$work/stage" verify --man=no "/usr/lib/systemd/system/$unit"
  mapfile -t conditions < <(sed -n -e "s|/etc/omarchy-mac/|$settings/|p" -e "s|/run/omarchy-mac/|$root/run/omarchy-mac/|p" "$units/$unit")
  enabled() { systemd-analyze condition "${conditions[@]}" >/dev/null 2>&1; }
  mkdir -p "$settings" "$root/run/omarchy-mac"
  ! enabled || fail 'no opt-in or stamp skips the unit'
  for trigger in "$settings/m1-microphone" "$settings/sep-deep-sleep" "$stamp"; do
    touch "$trigger"
    enabled || fail "$trigger alone starts the unit"
    touch "$settings/touchid-on"
    ! enabled || fail 'Touch ID takes precedence'
    rm "$trigger" "$settings/touchid-on"
  done
  pass 'systemd accepts the unit and triggers on either opt-in or an existing stamp while Touch ID is off'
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
if [[ ! -f $root/concurrent && -e $root/run/omarchy-mac/touchid.lock ]] &&
  ! flock -n "$root/run/omarchy-mac/touchid.lock" true; then
  exit 1
fi
[[ $* == "wait --timeout=20 $root/dev/disk/by-partlabel/iBootSystemContainer" ]] || exit 1
if [[ -f $root/wait-gate-once ]] && rm -f "$root/wait-gate-once" 2>/dev/null; then
  # Only the first helper blocks here while the second runs to completion.
  if [[ -e $root/run/omarchy-mac/touchid.lock ]] && ! flock -n "$root/run/omarchy-mac/touchid.lock" true; then
    exit 1
  fi
  touch "$root/wait-entered"
  while [[ -d $root && -f $root/wait-release ]]; do
    "$REAL_SLEEP" 0.05
  done
fi
if [[ -f $root/revoke ]]; then rm "$root/etc/omarchy-mac/sep-deep-sleep"; fi
if [[ -f $root/agree ]]; then touch "$root/etc/omarchy-mac/touchid-on"; fi
if [[ -f $root/idle ]]; then echo '[s2idle] deep' >"$root/sys/power/mem_sleep"; fi
if [[ -f $root/deep-conflict ]]; then
  echo 's2idle [deep]' >"$root/sys/power/mem_sleep"
  echo 'options apple_sep trusted_keys=1' >"$root/config"
fi
if [[ -f $root/revoke-mic ]]; then rm "$root/etc/omarchy-mac/m1-microphone"; fi
if [[ -f $root/preload ]]; then mkdir -p "$root/sys/module/apple_sep"; fi
touch "$root/wait-done"
[[ ! -e $root/missing ]] || exit 1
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
echo sleep >>"$OMARCHY_MAC_SEP_ROOT/sleeps"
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
  unset PLATFORM OMARCHY_MAC_SEP_READY_TIMEOUT OMARCHY_MAC_SEP_LOCK_WAIT
  chmod -R u+w "$root" 2>/dev/null || true
  rm -rf "$root"
  mkdir -p "$tree/chosen" "$tree/soc/sep@1" "$settings" "$root/sys/power" "$root/sys/devices/system/cpu"
  printf 'apple,%s\0apple,%s\0apple,arm-platform\0' "${1:-j313}" "${2:-t8103}" >"$tree/compatible"
  printf 'apple,sep\0' >"$tree/soc/sep@1/compatible"
  printf 'okay\0' >"$tree/soc/sep@1/status"
  printf '13.5\0' >"$tree/chosen/asahi,os-fw-version"
  echo 0-7 >"$root/sys/devices/system/cpu/present"
  touch "$tree/chosen/aurora,s2r-mailbox" "$root/config" "$root/calls" "$root/sleeps" "$root/proc/cmdline"
  printf '%s\n' keystore_only:byte trusted_keys:u8 filevault_api:u8 xart_guard:i8 >"$root/parameters"
  echo 1 >"$root/keystore_only"
  mkdir "$root/diag"
  echo disabled >"$root/diag/xart"
  echo awake >"$root/diag/sleep"
  echo open >"$root/diag/keystore"
  echo attached >"$root/diag/attach"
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
  [[ $(<"$root/calls") == $'wait\n-C /dev/null --first-time --ignore-install apple-sep keystore_only=1 trusted_keys=0 filevault_api=0 xart_guard=2' ]] ||
    fail "$1 must wait outside the lock and load isolated once" "$(cat "$root/calls")"
  [[ $(<"$stamp") == "396400000.sep "* ]] || fail "$1 must record the bound device in the runtime stamp"
  [[ $(stat -c '%a' "$stamp") == "600" ]] || fail "$1 must keep the runtime stamp private"
  [[ $(stat -c '%a' "$root/run/omarchy-mac") == "755" ]] || fail "$1 must keep /run/omarchy-mac world-traversable"
  [[ ! -e $settings/touchid-on ]] || fail 'read-only startup never grants Touch ID consent'
}
for feature in sleep microphone both; do
  fixture
  if [[ $feature != "microphone" ]]; then touch "$settings/sep-deep-sleep"; fi
  if [[ $feature != "sleep" ]]; then touch "$settings/m1-microphone"; fi
  if [[ $feature == "microphone" ]]; then
    rm "$tree/chosen/"* "$mode"
  fi
  "$helper" --needed || fail "$feature must pass ExecCondition before load"
  touch "$root/delay"
  echo closed >"$root/diag/keystore"
  one_load "$feature"
  if [[ $feature != "microphone" ]]; then
    [[ $(<"$mode") == "deep" ]] || fail "$feature must restore deep on Aurora 15"
    show_mode
  fi
  if "$helper" --needed; then fail "$feature must skip ExecCondition once healthy"; fi
  "$helper" >"$work/log" 2>&1 || fail "$feature re-run must stay idempotent" "$(cat "$work/log")"
  [[ $(<"$root/calls") == $'wait\n-C /dev/null --first-time --ignore-install apple-sep keystore_only=1 trusted_keys=0 filevault_api=0 xart_guard=2' ]] ||
    fail "$feature re-run must not wait or load again" "$(cat "$root/calls")"
  if [[ $feature != "microphone" ]]; then
    [[ $(<"$mode") == 's2idle [deep]' ]] || fail "$feature re-run must keep deep selected"
  fi
done
for release in 7.3.0-11-1-ARCH 7.3.0-14-1-ARCH 7.3.0-15-1-ARCH; do
  fixture j700 t8140
  rm "$tree/chosen/asahi,os-fw-version"
  kernel "$release"
  touch "$settings/sep-deep-sleep"
  one_load "Neo on $release"
  [[ $(<"$mode") == "deep" ]] || fail "the Neo restores deep on $release"
done
pass 'two independent Air opt-ins share one idempotent load and the Neo works on Aurora 11+'

fixture
touch "$settings/sep-deep-sleep"
one_load 'initial sleep load before module replacement'
show_mode
mv "$module" "$root/old-module"
cp -R "$root/old-module" "$module"
: >"$root/calls"
"$helper" --needed || fail 'a replacement module at the same device must pass ExecCondition'
if "$helper" >"$work/log" 2>&1; then fail 'a replacement module must not inherit the stamp'; fi
grep -q reboot "$work/log" || fail 'a replacement module needs reboot guidance'
[[ ! -s $root/calls && $(<"$mode") == "s2idle" ]] || fail 'a replacement must keep s2idle without a second load'

# Module replacement between the initial identity check and diagnostic reads
# must be caught by the post-readback identity recheck on both paths.
mkdir -p "$work/stat-wrap"
cat >"$work/stat-wrap/stat" <<'STUB'
#!/bin/bash
out=$("$REAL_STAT" "$@") || exit $?
printf '%s\n' "$out"
if [[ -f $OMARCHY_MAC_SEP_ROOT/swap-module-mid ]] && rm -f "$OMARCHY_MAC_SEP_ROOT/swap-module-mid" 2>/dev/null; then
  mod=$OMARCHY_MAC_SEP_ROOT/sys/module/apple_sep
  mv "$mod" "$OMARCHY_MAC_SEP_ROOT/old-module-mid"
  cp -R "$OMARCHY_MAC_SEP_ROOT/old-module-mid" "$mod"
fi
STUB
chmod +x "$work/stat-wrap/stat"
fixture
touch "$settings/sep-deep-sleep"
one_load 'initial sleep load before mid-check module replacement'
show_mode
: >"$root/calls"
touch "$root/swap-module-mid"
PATH="$work/stat-wrap:$PATH" "$helper" --needed || fail 'mid-check module replacement must fail stamp health check'
fixture
touch "$settings/sep-deep-sleep"
one_load 'initial sleep load before locked mid-check module replacement'
show_mode
: >"$root/calls"
touch "$root/swap-module-mid"
if PATH="$work/stat-wrap:$PATH" "$helper" >"$work/log" 2>&1; then
  fail 'locked revalidation must catch mid-check module replacement'
fi
grep -q reboot "$work/log" || fail 'mid-check module replacement needs reboot guidance'
[[ ! -s $root/calls && $(<"$mode") == "s2idle" ]] || fail 'mid-check replacement must keep s2idle without reloading'
pass 'another module cannot reuse the same device stamp'

# Tampering with a stamped load (e.g. a later complete_attach) must fail closed,
# even when sleep-only consent sees [s2idle] or opt-in files were removed.
for tamper_mode in 's2idle [deep]' '[s2idle] deep' removed-optin; do
  fixture
  touch "$settings/sep-deep-sleep"
  one_load "initial sleep load before tamper ($tamper_mode)"
  if [[ $tamper_mode == "removed-optin" ]]; then
    show_mode
    rm "$settings/sep-deep-sleep"
  else
    echo "$tamper_mode" >"$mode"
  fi
  echo enabled >"$diag/xart"
  "$helper" --needed || fail "ExecCondition must run when a stamped load becomes writable ($tamper_mode)"
  if "$helper" >"$work/log" 2>&1; then fail "re-run must reject a stamped load whose writes opened ($tamper_mode)"; fi
  [[ $(<"$mode") == "s2idle" || $(<"$mode") == '[s2idle] deep' ]] ||
    fail "re-run must keep s2idle when a stamped load becomes writable ($tamper_mode)"
done
# A stale stamp whose removal fails must fail rather than silently continuing.
fixture
touch "$settings/sep-deep-sleep"
mkdir -p "$root/run/omarchy-mac" "$work/fail-rm"
echo 396400000.sep >"$stamp"
printf '#!/bin/bash\nexit 1\n' >"$work/fail-rm/rm"
chmod +x "$work/fail-rm/rm"
if PATH="$work/fail-rm:$PATH" "$helper" >"$work/log" 2>&1; then fail 'failing to delete a stale stamp must fail'; fi
pass 'stamped re-runs detect later writable attaches under any sleep mode and fail closed on stamp errors'

# Pause one helper in the partition wait while another runs concurrently.
for board in j313 j313-both j314s j314s-reselected; do
  if [[ $board == j314s* ]]; then
    fixture j314s t6000
    touch "$settings/m1-pro-deep-sleep"
  else
    fixture
    if [[ $board == "j313-both" ]]; then
      touch "$settings/m1-microphone"
      # Simulate helper 2 starting while helper 1 holds temporary s2idle during probe.
      echo '[s2idle] deep' >"$mode"
    fi
  fi
  touch "$settings/sep-deep-sleep" "$root/concurrent" "$root/wait-gate-once" "$root/wait-release"
  "$helper" >"$work/p2.log" 2>&1 &
  p2=$!
  bg_pids+=("$p2")
  for ((i = 0; i < 60; i++)); do
    [[ -f $root/wait-entered ]] && break
    "$real_sleep" 0.05
  done
  [[ -f $root/wait-entered ]] || fail "concurrent helper on $board never entered partition wait"
  if [[ $board == "j314s" ]]; then
    # Ordinary overlap: helper 2 already pinned s2idle, so helper 1 sees [s2idle] deep and exits.
    show_mode
    [[ $(<"$mode") == '[s2idle] deep' ]] || fail 'J314s helper must pin s2idle before waiting'
  else
    # Simulate deep still (or externally re-)selected when helper 1 starts.
    echo 's2idle [deep]' >"$mode"
  fi
  "$helper" >"$work/p1.log" 2>&1 || fail "first concurrent helper on $board must succeed" "$(cat "$work/p1.log")"
  show_mode
  rm -f "$root/wait-release"
  p2_rc=0
  wait "$p2" || p2_rc=$?
  bg_pids=()
  (( p2_rc == 0 )) || fail "second concurrent helper on $board must finish cleanly" "$(cat "$work/p2.log")"
  show_mode
  [[ $(grep -c -- 'apple-sep' "$root/calls") == 1 && $(<"$mode") == 's2idle [deep]' ]] ||
    fail "concurrent helpers on $board must load once and preserve deep" "$(cat "$root/calls")"
done

# Deterministic lock-timeout test (OMARCHY_MAC_SEP_LOCK_WAIT=1): hold the lock
# until after the helper exits, and for the consent case create touchid-on only
# once flock is actually entered so the timeout fallback branch always executes.
mkdir -p "$work/flock-wrap"
cat >"$work/flock-wrap/flock" <<'STUB'
#!/bin/bash
if [[ -f $OMARCHY_MAC_SEP_ROOT/consent-on-flock ]]; then
  touch "$OMARCHY_MAC_SEP_ROOT/etc/omarchy-mac/touchid-on"
fi
if [[ -f $OMARCHY_MAC_SEP_ROOT/unload-on-flock ]]; then
  rmdir "$OMARCHY_MAC_SEP_ROOT/sys/module/apple_sep"
fi
if [[ -f $OMARCHY_MAC_SEP_ROOT/timeout-after-wait && -f $OMARCHY_MAC_SEP_ROOT/wait-done ]]; then
  exit 1
fi
exec "$REAL_FLOCK" "$@"
STUB
chmod +x "$work/flock-wrap/flock"
fixture
touch "$settings/sep-deep-sleep" "$root/unload-on-flock"
echo '[s2idle] deep' >"$mode"
mkdir -p "$module"
PATH="$work/flock-wrap:$PATH" "$helper" >"$work/log" 2>&1 || fail 'an unloaded driver no longer needs refusal'
[[ ! -d $module && ! -s $root/calls ]] || fail 'an unload under the lock must not trigger a wait or probe'

for with_consent in yes no refuse-kernel t6000-unbound; do
  if [[ $with_consent == "t6000-unbound" ]]; then
    fixture j314s t6000
    touch "$settings/sep-deep-sleep" "$settings/m1-pro-deep-sleep"
    # Module loaded without a bound .sep device must still count as unbound on T6000,
    # even when a stamp is present so the generic unstamped fallback does not apply.
    mkdir -p "$module" "$root/run/omarchy-mac"
    echo '396400000.sep 1:1' >"$stamp"
  else
    fixture
    touch "$settings/sep-deep-sleep"
    if [[ $with_consent == "yes" ]]; then
      touch "$root/consent-on-flock"
    elif [[ $with_consent == "refuse-kernel" ]]; then
      kernel 7.3.0-14-2-ARCH
      echo 'mem_sleep_default=deep' >"$root/proc/cmdline"
    fi
  fi
  mkdir -p "$root/run/omarchy-mac"
  (
    exec 9>>"$root/run/omarchy-mac/touchid.lock"
    "$real_flock" 9
    touch "$root/lock-held"
    while [[ -d $root && ! -f $root/release-lock ]]; do
      "$real_sleep" 0.05
    done
  ) &
  holder=$!
  bg_pids+=("$holder")
  for ((i = 0; i < 60; i++)); do
    [[ -f $root/lock-held ]] && break
    "$real_sleep" 0.05
  done
  [[ -f $root/lock-held ]] || fail "lock holder never acquired lock ($with_consent)"
  if [[ $with_consent == "yes" ]]; then
    PATH="$work/flock-wrap:$PATH" OMARCHY_MAC_SEP_LOCK_WAIT=1 "$helper" >"$work/log" 2>&1 ||
      fail 'Touch ID consent recorded during lock timeout must exit 0' "$(cat "$work/log")"
  else
    if PATH="$work/flock-wrap:$PATH" OMARCHY_MAC_SEP_LOCK_WAIT=1 "$helper" >"$work/log" 2>&1; then
      touch "$root/release-lock"
      wait "$holder" || true
      bg_pids=()
      fail "lock timeout without Touch ID consent must fail ($with_consent)"
    fi
    grep -q 'Touch ID setup is in progress' "$work/log" || fail 'lock timeout must explain why it failed'
    if [[ $with_consent == "refuse-kernel" || $with_consent == "t6000-unbound" ]]; then
      [[ $(<"$mode") == "s2idle" ]] || fail "lock timeout ($with_consent) must still pin s2idle"
    fi
  fi
  touch "$root/release-lock"
  holder_rc=0
  wait "$holder" || holder_rc=$?
  bg_pids=()
  (( holder_rc == 0 )) || fail "lock holder failed ($with_consent)"
  [[ ! -s $root/calls ]] || fail "lock contention ($with_consent) must not wait or probe"
done
pass 'concurrent helpers serialize cleanly on J313 and T6000 and handle lock-timeout consent precedence'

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

for conflict in before-wait during-wait failed-wait supported-kernel; do
  fixture
  touch "$settings/sep-deep-sleep" "$settings/m1-microphone"
  echo mem_sleep_default=deep >"$root/proc/cmdline"
  if [[ $conflict != "supported-kernel" ]]; then kernel 7.3.0-14-2-ARCH; fi
  if [[ $conflict == "during-wait" || $conflict == "failed-wait" ]]; then
    echo '[s2idle] deep' >"$mode"
    touch "$root/deep-conflict"
    if [[ $conflict == "failed-wait" ]]; then touch "$root/missing"; fi
  else
    echo 'options apple_sep trusted_keys=1' >"$root/config"
  fi
  if "$helper" >"$work/log" 2>&1; then fail "reject custom settings with both opt-ins ($conflict)"; fi
  if [[ $conflict == "during-wait" || $conflict == "failed-wait" ]]; then
    [[ $(<"$root/calls") == "wait" ]] || fail "recheck after wait without probing ($conflict)"
  else
    [[ ! -s $root/calls ]] || fail 'reject custom settings before waiting'
  fi
  if [[ $conflict == "supported-kernel" ]]; then
    [[ $(<"$mode") == 's2idle [deep]' ]] || fail 'an ordinary conflict must leave deep selected'
  else
    [[ $(<"$mode") == "s2idle" ]] || fail "kernel refusal must hold s2idle before failing ($conflict)"
  fi
done

for release in 7.2.0-99-1-ARCH 7.3.0-14-9-ARCH 7.3.0-9-1-ARCH unknown 7.3.0-18-2-ARCH; do
  fixture
  kernel "$release"
  if [[ $release == "7.3.0-18-2-ARCH" ]]; then kernel "$release" linux-other; fi
  touch "$settings/sep-deep-sleep"
  echo 'mem_sleep_default=deep' >"$root/proc/cmdline"
  "$helper" --needed || fail "pre-cutoff J313 on $release needs ExecStart to hold s2idle"
  "$helper" >"$work/log" 2>&1
  [[ ! -s $root/calls && $(<"$mode") == "s2idle" && ! -e $stamp ]] ||
    fail "refuse sleep on $release even when deep is forced"
  show_mode
  if "$helper" --needed; then fail "after holding s2idle on $release, ExecCondition skips"; fi
done
# Even with a healthy existing stamp, an unsupported Air kernel (with or without
# m1-microphone) or a mic-only boot with deep reselected must still pin s2idle.
for case_name in sleep-only both mic-only; do
  fixture
  if [[ $case_name == "mic-only" ]]; then
    touch "$settings/m1-microphone"
    one_load 'initial mic load before reselect check'
    echo 's2idle [deep]' >"$mode"
  else
    touch "$settings/sep-deep-sleep"
    if [[ $case_name == "both" ]]; then touch "$settings/m1-microphone"; fi
    one_load "initial Air load before kernel refusal check ($case_name)"
    show_mode
    kernel 7.3.0-14-2-ARCH
  fi
  "$helper" --needed || fail "healthy stamp must not suppress s2idle enforcement ($case_name)"
  "$helper" >"$work/log" 2>&1
  [[ $(<"$mode") == "s2idle" ]] || fail "stamped re-run must pin s2idle ($case_name)"
done

# Revoking m1-microphone during the wait on a pre-aurora15 Air still pins s2idle.
fixture
kernel 7.3.0-14-2-ARCH
touch "$settings/sep-deep-sleep" "$settings/m1-microphone" "$root/revoke-mic"
"$helper" >"$work/log" 2>&1
[[ $(<"$root/calls") == "wait" && $(<"$mode") == "s2idle" ]] ||
  fail 'revoking m1-microphone on a pre-aurora15 Air still pins s2idle'
for release in 7.3.0-15-1.1-ARCH 7.3.0-18-2-ARCH; do
  fixture
  kernel "$release"
  touch "$settings/sep-deep-sleep"
  one_load "Air on $release"
  [[ $(<"$mode") == "deep" ]] || fail "Air restores deep on $release"
done
pass 'Air sleep checks the running Aurora release (including decimal pkgrel and forced deep)'

for scenario in platform none touchid wrong-chip wrong-board mic-chip mic-board neo-chip neo-mic idle firmware mailbox ten-cores bad-cpus reversed-cpus trailing-comma dup-cpus no-policy no-consent pro-firmware pro-board; do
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
    ten-cores | bad-cpus | reversed-cpus | trailing-comma | dup-cpus | no-policy | no-consent | pro-firmware | pro-board)
      fixture j314s t6000
      if [[ $scenario == "pro-board" ]]; then fixture j316s t6000; fi
      if [[ $scenario == "pro-firmware" ]]; then printf '27.2\0' >"$tree/chosen/asahi,os-fw-version"; fi
      [[ $scenario == "no-policy" ]] || touch "$settings/m1-pro-deep-sleep"
      if [[ $scenario == "ten-cores" ]]; then echo 0-9 >"$root/sys/devices/system/cpu/present"; fi
      if [[ $scenario == "bad-cpus" ]]; then echo '0-7,broken' >"$root/sys/devices/system/cpu/present"; fi
      if [[ $scenario == "reversed-cpus" ]]; then echo '0-7,8-7' >"$root/sys/devices/system/cpu/present"; fi
      if [[ $scenario == "trailing-comma" ]]; then echo '0-7,' >"$root/sys/devices/system/cpu/present"; fi
      if [[ $scenario == "dup-cpus" ]]; then echo '0-3,0-3' >"$root/sys/devices/system/cpu/present"; fi
      ;;
  esac
  case $scenario in none | mic-chip | mic-board | neo-mic | no-consent) ;; *) touch "$settings/sep-deep-sleep" ;; esac
  original=$(<"$mode")
  if "$helper" --needed; then fail "$scenario must be skipped by ExecCondition"; fi
  "$helper"
  [[ ! -s $root/calls && $(<"$mode") == "$original" && ! -e $stamp ]] || fail "$scenario must remain untouched"
  unset PLATFORM
done
# Invalid readiness or lock timeout fails before waiting or loading the driver.
for var in OMARCHY_MAC_SEP_READY_TIMEOUT OMARCHY_MAC_SEP_LOCK_WAIT; do
  fixture
  touch "$settings/sep-deep-sleep"
  if env "$var=invalid" "$helper" >"$work/log" 2>&1 || [[ -s $root/calls ]]; then
    fail "invalid $var must fail before waiting or loading"
  fi
done
pass 'no load on other platforms, unsupported boards, bad CPU ranges, invalid timeouts, Touch ID or s2idle'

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
# Failed partition wait shares the same locked reconciliation: revoking consent
# during a failed wait exits 0 without touching mem_sleep, even if another driver appears.
fixture
touch "$settings/sep-deep-sleep" "$root/revoke" "$root/preload" "$root/missing"
"$helper" >"$work/log" 2>&1 || fail 'revoked opt-in during a failed wait must exit 0 cleanly' "$(cat "$work/log")"
[[ $(<"$root/calls") == "wait" && $(<"$mode") == 's2idle [deep]' ]] ||
  fail 'revoked opt-in during a failed wait must leave mem_sleep untouched'
# Failed partition wait with a preloaded driver and second lock timeout must still pin s2idle.
fixture
touch "$settings/sep-deep-sleep" "$root/preload" "$root/missing" "$root/timeout-after-wait"
if PATH="$work/flock-wrap:$PATH" "$helper" >"$work/log" 2>&1; then
  fail 'failed wait followed by lock timeout must fail'
fi
grep -q 'Touch ID setup is in progress' "$work/log" || fail 'post-wait lock timeout must explain why it failed'
[[ $(<"$root/calls") == "wait" && $(<"$mode") == "s2idle" ]] ||
  fail 'failed wait with a preloaded driver and lock timeout must still pin s2idle'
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
for choice in file cmdline split-cpus; do
  pro
  if [[ $choice == "cmdline" ]]; then
    rm "$settings/m1-pro-deep-sleep"
    echo 'rw mem_sleep_default=deep quiet' >"$root/proc/cmdline"
  elif [[ $choice == "split-cpus" ]]; then
    echo '0-3,4-7' >"$root/sys/devices/system/cpu/present"
  fi
  one_load "8-core M1 Pro with $choice"
  [[ $(<"$mode") == "deep" ]] || fail 'restore deep only after readback'
  policy
  [[ $(<"$mode") == 's2idle [deep]' ]] || fail 'the M1 Pro policy accepts a verified opt-in'
done
# Clearing a stale stamp on an unloaded M1 Pro must never leave unbound deep
# selected, while still reloading cleanly if both opt-ins remain present.
for stale_case in optin-removed optin-kept; do
  pro
  one_load "8-core M1 Pro before stale stamp ($stale_case)"
  show_mode
  rm -rf "$module" "${diag%/*}"
  : >"$root/calls"
  if [[ $stale_case == "optin-removed" ]]; then
    rm -f "$settings/sep-deep-sleep" "$settings/m1-pro-deep-sleep"
    "$helper" --needed || fail 'stale M1 Pro stamp must pass ExecCondition even after opt-in removal'
    "$helper" >"$work/log" 2>&1 || fail 'clearing a stale M1 Pro stamp must exit 0' "$(cat "$work/log")"
    [[ ! -e $stamp && ! -s $root/calls && $(<"$mode") == "s2idle" ]] ||
      fail 'clearing a stale M1 Pro stamp after opt-in removal must pin s2idle without loading'
  else
    one_load '8-core M1 Pro reload after stale stamp'
    [[ $(<"$mode") == "deep" ]] || fail 'reloading an opted-in M1 Pro after a stale stamp must restore deep'
  fi
done
pass 'M1 Pro requires both permissions, parses CPU ranges and waits in s2idle for the handshake'

for board in j313 j700; do
  if [[ $board == "j313" ]]; then fixture; else fixture j700 t8140; fi
  touch "$settings/sep-deep-sleep"
  echo held >"$root/diag/sleep"
  if "$helper" >"$work/log" 2>&1; then fail "$board must reject an incomplete handshake"; fi
  [[ -d $diag && $(<"$mode") == "s2idle" && ! -e $stamp ]] || fail "$board must stay in s2idle after a failed readback"
done
# Fast-fail when diag/attach reports failed rather than burning the poll loop.
fixture
touch "$settings/sep-deep-sleep"
echo closed >"$root/diag/keystore"
echo failed >"$root/diag/attach"
if "$helper" >"$work/log" 2>&1; then fail 'a failed attach must fail'; fi
[[ ! -s $root/sleeps && $(<"$mode") == "s2idle" ]] || fail 'a failed attach must fail fast and keep s2idle'
pass 'failed sleep readbacks leave the Air and Neo in s2idle and attach failures fail fast'

show_mode
: >"$root/calls"
"$helper" --needed || fail 'a failed sleep-only attach must still pass ExecCondition in s2idle'
if "$helper" >"$work/log" 2>&1; then fail 'refuse the unstamped driver after a failed sleep-only attach'; fi
grep -q 'preloaded.*reboot' "$work/log" || fail 'explain how to recover from a failed attach'
[[ ! -s $root/calls && ! -e $stamp && $(<"$mode") == '[s2idle] deep' ]] ||
  fail 'an unstamped retry must keep s2idle without waiting or loading again'
touch "$settings/touchid-on"
if "$helper" --needed; then fail 'Touch ID takes precedence over an unstamped driver'; fi
"$helper" || fail 'defer to Touch ID after a failed attach'
rm "$settings/touchid-on" "$settings/sep-deep-sleep"
if "$helper" --needed; then fail 'an unstamped driver alone is not an opt-in'; fi
"$helper" || fail 'skip an unstamped driver without either opt-in'
[[ ! -s $root/calls ]] || fail 'skipping an unstamped driver must not wait or probe'
pass 'a failed sleep-only attach still needs refusal in s2idle while an opt-in exists'

# Consistent guard=2 in both diag/xart_guard and diag/policy with xart=disabled
# is accepted for forward compatibility; level 1 and mismatches are refused.
fixture
touch "$settings/sep-deep-sleep"
echo 2 >"$root/diag/xart_guard"
sed -i 's/xart_guard=0/xart_guard=2/' "$root/diag/policy"
one_load 'read-only with reported guard 2'
[[ $(<"$mode") == "deep" ]] || fail 'consistent guard 2 with xart disabled must pass'

for scenario in trusted_keys filevault_api xart_writes partial duplicate missing-policy missing-guard guard-one mismatch-two mismatch-one; do
  fixture
  touch "$settings/sep-deep-sleep"
  case $scenario in
    trusted_keys | filevault_api | xart_writes) sed -i "s/$scenario=0/$scenario=1/" "$root/diag/policy" ;;
    partial) sed -i 's/trusted_keys=0/other_trusted_keys=0/' "$root/diag/policy" ;;
    duplicate) sed -i 's/$/ filevault_api=1/' "$root/diag/policy" ;;
    missing-policy) rm "$root/diag/policy" ;;
    missing-guard) rm "$root/diag/xart_guard" ;;
    guard-one)
      echo 1 >"$root/diag/xart_guard"
      sed -i 's/xart_guard=0/xart_guard=1/' "$root/diag/policy"
      ;;
    mismatch-two) echo 2 >"$root/diag/xart_guard" ;;
    mismatch-one) sed -i 's/xart_guard=0/xart_guard=1/' "$root/diag/policy" ;;
  esac
  if "$helper" >"$work/log" 2>&1; then fail "the loader must reject $scenario"; fi
  [[ -d $diag && $(<"$mode") == "s2idle" && ! -e $stamp ]] || fail "$scenario must reach readback and keep s2idle"
done
pass 'read-only startup requires a consistent policy with xart_guard 0 or 2 and writes disabled'

for scenario in module binding unsupported-mic read-only during-wait idle-during-wait missing-during-wait with-modules-load with-custom-config; do
  fixture
  touch "$settings/sep-deep-sleep"
  case $scenario in
    module) mkdir -p "$module" ;;
    binding) mkdir -p "${diag%/*}" ;;
    unsupported-mic)
      fixture j700 t8140
      touch "$settings/m1-microphone"
      mkdir -p "${diag%/*}"
      ;;
    read-only)
      # A read-only preload has the same diagnostics as our own load.
      mkdir -p "$module/parameters" "${diag%/*}"
      cp "$root/keystore_only" "$module/parameters/"
      cp -R "$root/diag" "$diag"
      ;;
    during-wait) touch "$root/preload" ;;
    idle-during-wait) touch "$root/preload" "$root/idle" ;;
    missing-during-wait) touch "$root/preload" "$root/missing" ;;
    with-modules-load)
      mkdir -p "$module" "$root/etc/modules-load.d"
      echo 'apple_sep' >"$root/etc/modules-load.d/sep.conf"
      ;;
    with-custom-config)
      mkdir -p "$module"
      echo 'options apple_sep xart_writes=1' >"$root/config"
      ;;
  esac
  "$helper" --needed || fail "ExecCondition must allow preload checks ($scenario)"
  if "$helper" >"$work/log" 2>&1; then fail "refuse a preloaded driver ($scenario)"; fi
  grep -q 'preloaded.*reboot' "$work/log" || fail "explain how to recover from a preload ($scenario)"
  show_mode
  [[ $(<"$mode") == '[s2idle] deep' ]] || fail "a preload must keep s2idle ($scenario)"
  if [[ $scenario == *"during-wait" ]]; then
    [[ $(<"$root/calls") == "wait" ]] || fail 'a driver loaded during the wait must prevent a probe'
  else
    [[ ! -s $root/calls ]] || fail "a preload must prevent both the wait and the probe ($scenario)"
  fi
done
pass 'preloaded drivers are refused with reboot guidance and s2idle even alongside conflicting config'

for path in usr/lib/aurora-sep/aurora-sep-load usr/lib/systemd/system/aurora-sep.service \
  etc/systemd/system/aurora-sep.timer run/systemd/transient/aurora-sep.service \
  run/systemd/generator.early/aurora-sep.service \
  run/systemd/system/aurora-sep-attach.service etc/modules-load.d/local.conf usr/lib/modules-load.d/sep.conf; do
  fixture
  touch "$settings/m1-microphone"
  mkdir -p "$root/${path%/*}"
  case $path in
    etc/*.conf) echo '  apple_sep' >"$root/$path" ;;
    usr/*.conf) echo 'apple-sep' >"$root/$path" ;;
    *systemd*) printf '[Unit]\nDescription=Competing Aurora loader\n' >"$root/$path" ;;
    *) touch "$root/$path" ;;
  esac
  if [[ $path == "run/systemd/generator.early/aurora-sep.service" ]]; then
    mkdir -p "$root/etc/systemd/system"
    ln -s /dev/null "$root/etc/systemd/system/aurora-sep.service"
  fi
  if "$helper" >"$work/log" 2>&1 || [[ -s $root/calls ]]; then fail "refuse competing loader at $path before waiting"; fi
  [[ $(<"$mode") == 's2idle [deep]' ]] || fail "refusing $path on Air must not mutate mem_sleep"
done
# Configuration read errors must fail closed rather than looking clean.
fixture
touch "$settings/m1-microphone"
rm "$root/proc/cmdline"
if "$helper" >"$work/log" 2>&1 || [[ -s $root/calls ]]; then
  fail 'missing /proc/cmdline must fail policy check before waiting'
fi
[[ $(<"$mode") == 's2idle [deep]' ]] || fail 'missing /proc/cmdline must leave mem_sleep untouched'
if (( EUID != 0 )); then
  fixture
  touch "$settings/m1-microphone"
  mkdir -p "$root/etc/modules-load.d"
  echo 'unrelated' >"$root/etc/modules-load.d/unreadable.conf"
  chmod 000 "$root/etc/modules-load.d/unreadable.conf"
  if "$helper" >"$work/log" 2>&1 || [[ -s $root/calls ]]; then
    fail 'unreadable modules-load.d file must fail policy check before waiting'
  fi
  [[ $(<"$mode") == 's2idle [deep]' ]] || fail 'unreadable modules-load.d file must leave mem_sleep untouched'
fi
for board in j313 j700; do
  for rule in 'options apple_sep --' 'options apple_* xart_writes=1' 'options apple_[a-z]ep xart_writes=1' \
    'install apple_sep /bin/true' 'blacklist apple_sep' 'mask apple_sep' \
    'alias of:N*T*Capple,sep apple_sep' 'alias apple_sep other_sep' \
    'alias apple_* other_sep' 'alias apple_[a-z]ep other_sep' 'alias *_sep other_sep' \
    'alias ?pple_sep other_sep' 'alias [a-c]pple_sep other_sep' \
    'alias \apple_sep other_sep'; do
    if [[ $board == "j313" ]]; then fixture; else fixture j700 t8140; fi
    touch "$settings/sep-deep-sleep"
    echo "$rule" >"$root/config"
    if "$helper" >"$work/log" 2>&1 || [[ -s $root/calls ]]; then fail "$board must refuse ($rule) before waiting"; fi
    [[ $(<"$mode") == 's2idle [deep]' ]] || fail "$board must leave mem_sleep untouched on ($rule)"
  done
done
for path in modules-load.d/sep.conf systemd/system/aurora-sep.service; do
  for entry in directory dangling-link; do
    fixture
    touch "$settings/m1-microphone"
    mkdir -p "$root/etc/${path%/*}" "$root/usr/lib/${path%/*}"
    case $path in
      *.conf) echo 'apple-sep' >"$root/usr/lib/$path" ;;
      *.service) printf '[Unit]\nDescription=Vendor Aurora loader\n' >"$root/usr/lib/$path" ;;
    esac
    if [[ $entry == "directory" ]]; then
      mkdir "$root/etc/$path"
    else
      ln -s missing "$root/etc/$path"
    fi
    if "$helper" >"$work/log" 2>&1 || [[ -s $root/calls ]]; then
      fail "$entry must not hide the competing loader at /usr/lib/$path"
    fi
  done
done
# /etc masks (symlink to /dev/null or 0-byte file) suppress lower-priority
# vendor units and modules-load entries; kernel softdeps also pass.
for mask_kind in devnull empty; do
  fixture
  touch "$settings/m1-microphone"
  mkdir -p "$root/etc/systemd/system/aurora-sep.service.d" "$root/usr/lib/systemd/system" \
    "$root/etc/modules-load.d" "$root/usr/lib/modules-load.d"
  printf '[Service]\nRestart=no\n' >"$root/etc/systemd/system/aurora-sep.service.d/override.conf"
  printf '[Unit]\nDescription=Vendor Aurora loader\n' >"$root/usr/lib/systemd/system/aurora-sep.service"
  cp "$root/usr/lib/systemd/system/aurora-sep.service" "$root/etc/systemd/system/aurora-sep.service.bak"
  echo 'apple-sep' >"$root/usr/lib/modules-load.d/sep.conf"
  if [[ $mask_kind == "devnull" ]]; then
    ln -s /dev/null "$root/etc/systemd/system/aurora-sep.service"
    ln -s /dev/null "$root/etc/modules-load.d/sep.conf"
  else
    : >"$root/etc/systemd/system/aurora-sep.service"
    : >"$root/etc/modules-load.d/sep.conf"
  fi
  printf '%s\n' 'softdep apple_sep pre: apple_rtkit' 'alias usb:v0421p059[2-9]d* usb_storage' \
    'alias acpi*:SPT0001:* spidev' 'alias apple_separator other_sep' 'alias *_sep_extra other_sep' \
    'alias of:N*T*Cother apple_separator' 'options other_sep apple_sep' >"$root/config"
  printf '# apple_sep\napple_separator\n' >"$root/etc/modules-load.d/other.conf"
  one_load "masked vendor units with a drop-in and backup ($mask_kind), kernel softdep, unrelated aliases and modules-load entries"
done
pass 'competing loaders and module policy honor systemd masks and fail before waiting without mutating mem_sleep'

for scenario in disabled custom cmdline terminator config-error loader service missing load-error unbound attach writes timeout held preloaded; do
  pro
  case $scenario in
    disabled) printf 'disabled\0' >"$tree/soc/sep@1/status" ;;
    custom) echo 'install apple_sep /bin/true' >"$root/config" ;;
    cmdline) echo 'quiet apple_sep.xart_guard=0' >"$root/proc/cmdline" ;;
    terminator) echo 'options apple_sep --' >"$root/config" ;;
    config-error) rm "$root/config" ;;
    loader) mkdir -p "$root/usr/local/sbin"; touch "$root/usr/local/sbin/aurora-sep-load" ;;
    service) mkdir -p "$root/etc/systemd/system"; printf '[Unit]\nDescription=Local Aurora loader\n' >"$root/etc/systemd/system/aurora-sep.service" ;;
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

m4_fixture() {
  local board=$1 soc=$2 sep_path=$3 sep_status=$4 mbox_path=$5 mbox_status=$6 firmware=${7-26.6.2}
  fixture "$board" "$soc"
  rm -rf "$tree/soc/sep@1"
  mkdir -p "$tree/$sep_path" "$tree/$mbox_path"
  printf 'apple,sep\0' >"$tree/$sep_path/compatible"
  if [[ -n $sep_status ]]; then
    printf '%s\0' "$sep_status" >"$tree/$sep_path/status"
  fi
  printf '\x00\x00\x00\x42' >"$tree/$sep_path/mboxes"
  printf '\x00\x00\x00\x42' >"$tree/$mbox_path/phandle"
  if [[ -n $mbox_status ]]; then
    printf '%s\0' "$mbox_status" >"$tree/$mbox_path/status"
  fi
  if [[ -n $firmware ]]; then
    printf '%s\0' "$firmware" >"$tree/chosen/asahi,os-fw-version"
  else
    rm -f "$tree/chosen/asahi,os-fw-version"
  fi
}

# M4 (T8132), M4 Pro (T6040), and M4 Max (T6041) laptops and desktops opt into
# deep sleep without a 13.5 firmware check or aurora15 cutoff. T6040/T6041 have
# root /sep@* disabled in DT until apple_sep enables it, gated on sep_mbox.
m4_fixture j713 t8132 soc/sep@3aa600000 '' soc/mbox@3aa608000 okay 26.6.2
kernel 7.3.0-14-1-ARCH
touch "$settings/sep-deep-sleep"
"$helper" --needed || fail 'T8132 deep sleep must be needed'
one_load 'M4 (T8132) deep sleep with Touch ID off'
[[ $(<"$mode") == "deep" ]] || fail 'M4 (T8132) must restore deep sleep'
show_mode
if "$helper" --needed; then fail 'T8132 must skip ExecCondition once healthy'; fi

m4_fixture j616s t6040 sep@406600000 disabled mailbox@406608000 okay 26.6.2
touch "$settings/sep-deep-sleep"
"$helper" --needed || fail 'T6040 deep sleep must be needed'
one_load 'M4 Pro (T6040) deep sleep with root disabled SEP and enabled sep_mbox'
[[ $(<"$mode") == "deep" ]] || fail 'M4 Pro (T6040) must restore deep sleep'
show_mode
if "$helper" --needed; then fail 'T6040 must skip ExecCondition once healthy'; fi

m4_fixture j616c t6041 sep@406600000 disabled mailbox@406608000 ok 27.2
touch "$settings/sep-deep-sleep"
"$helper" --needed || fail 'T6041 deep sleep must be needed'
one_load 'M4 Max (T6041) laptop deep sleep with root disabled SEP and status=ok sep_mbox'
[[ $(<"$mode") == "deep" ]] || fail 'M4 Max (T6041) must restore deep sleep'

m4_fixture j575c t6041 sep@406600000 disabled mailbox@406608000 okay ''
[[ ! -e $tree/chosen/asahi,os-fw-version ]] || fail 'desktop fixture must omit os-fw-version'
touch "$settings/sep-deep-sleep"
"$helper" --needed || fail 'T6041 desktop without os-fw-version must be needed'
one_load 'M4 Max (T6041) desktop deep sleep without os-fw-version'
[[ $(<"$mode") == "deep" ]] || fail 'M4 Max (T6041) desktop must restore deep sleep'

# Existing non-M4 boards accept status="ok" and keep their existing DT path
# even when an mboxes property is present.
fixture j313 t8103
printf 'ok\0' >"$tree/soc/sep@1/status"
printf '\x00\x00\x00\x42' >"$tree/soc/sep@1/mboxes"
touch "$settings/sep-deep-sleep"
one_load 'M1 Air (J313) with status=ok and mboxes property stays unaffected'
[[ $(<"$mode") == "deep" ]] || fail 'J313 with status=ok and mboxes must restore deep sleep'

# linux,phandle fallback (when phandle is absent) and identical phandle aliases work.
m4_fixture j616s t6040 sep@406600000 disabled mailbox@406608000 okay 26.6.2
mv "$tree/mailbox@406608000/phandle" "$tree/mailbox@406608000/linux,phandle"
touch "$settings/sep-deep-sleep"
one_load 'M4 Pro (T6040) with linux,phandle fallback'
[[ $(<"$mode") == "deep" ]] || fail 'T6040 linux,phandle fallback must restore deep sleep'

m4_fixture j616s t6040 sep@406600000 disabled mailbox@406608000 okay 26.6.2
cp "$tree/mailbox@406608000/phandle" "$tree/mailbox@406608000/linux,phandle"
touch "$settings/sep-deep-sleep"
one_load 'M4 Pro (T6040) with matching phandle and linux,phandle aliases'
[[ $(<"$mode") == "deep" ]] || fail 'T6040 matching phandle aliases must restore deep sleep'

# Disabled sep_mbox, bad/conflicting/duplicate phandles, multiple SEP nodes,
# fail/reserved T604x status, or disabled non-root/T8132/non-T604x SEP nodes
# must fail closed before waiting.
for bad in t8132-sep-disabled t8132-root-sep-disabled t8132-mbox-off t8132-no-mboxes \
  t6040-soc-sep-disabled t6040-mbox-off t6041-mbox-off t6041-no-mboxes \
  t6040-short-mboxes t6040-bad-phandle t6040-zero-phandle t6040-all-ones-phandle \
  t6040-bad-provider-len t6040-conflicting-phandle t6040-conflicting-phandle-rev \
  t6040-duplicate-mbox-phandle t6040-duplicate-sep-nodes t6040-status-fail \
  t6041-status-reserved j313-disabled-with-mbox; do
  case $bad in
    t8132-sep-disabled) m4_fixture j713 t8132 soc/sep@3aa600000 disabled soc/mbox@3aa608000 okay 26.6.2 ;;
    t8132-root-sep-disabled) m4_fixture j713 t8132 sep@3aa600000 disabled soc/mbox@3aa608000 okay 26.6.2 ;;
    t8132-mbox-off) m4_fixture j713 t8132 soc/sep@3aa600000 '' soc/mbox@3aa608000 disabled 26.6.2 ;;
    t8132-no-mboxes) m4_fixture j713 t8132 soc/sep@3aa600000 '' soc/mbox@3aa608000 okay 26.6.2; rm "$tree/soc/sep@3aa600000/mboxes" ;;
    t6040-soc-sep-disabled) m4_fixture j616s t6040 soc/sep@406600000 disabled mailbox@406608000 okay 26.6.2 ;;
    t6040-mbox-off) m4_fixture j616s t6040 sep@406600000 disabled mailbox@406608000 disabled 26.6.2 ;;
    t6041-mbox-off) m4_fixture j616c t6041 sep@406600000 disabled mailbox@406608000 disabled 27.2 ;;
    t6041-no-mboxes) m4_fixture j616c t6041 sep@406600000 disabled mailbox@406608000 okay 27.2; rm "$tree/sep@406600000/mboxes" ;;
    t6040-short-mboxes) m4_fixture j616s t6040 sep@406600000 disabled mailbox@406608000 okay 26.6.2; printf '\x00\x00' >"$tree/sep@406600000/mboxes" ;;
    t6040-bad-phandle) m4_fixture j616s t6040 sep@406600000 disabled mailbox@406608000 okay 26.6.2; printf '\x00\x00\x00\x99' >"$tree/sep@406600000/mboxes" ;;
    t6040-zero-phandle) m4_fixture j616s t6040 sep@406600000 disabled mailbox@406608000 okay 26.6.2; printf '\x00\x00\x00\x00' >"$tree/sep@406600000/mboxes"; printf '\x00\x00\x00\x00' >"$tree/mailbox@406608000/phandle" ;;
    t6040-all-ones-phandle) m4_fixture j616s t6040 sep@406600000 disabled mailbox@406608000 okay 26.6.2; printf '\xff\xff\xff\xff' >"$tree/sep@406600000/mboxes"; printf '\xff\xff\xff\xff' >"$tree/mailbox@406608000/phandle" ;;
    t6040-bad-provider-len) m4_fixture j616s t6040 sep@406600000 disabled mailbox@406608000 okay 26.6.2; printf '\x00\x42' >"$tree/mailbox@406608000/phandle" ;;
    t6040-conflicting-phandle) m4_fixture j616s t6040 sep@406600000 disabled mailbox@406608000 okay 26.6.2; printf '\x00\x00\x00\x99' >"$tree/mailbox@406608000/phandle"; printf '\x00\x00\x00\x42' >"$tree/mailbox@406608000/linux,phandle" ;;
    t6040-conflicting-phandle-rev) m4_fixture j616s t6040 sep@406600000 disabled mailbox@406608000 okay 26.6.2; printf '\x00\x00\x00\x42' >"$tree/mailbox@406608000/phandle"; printf '\x00\x00\x00\x99' >"$tree/mailbox@406608000/linux,phandle" ;;
    t6040-duplicate-mbox-phandle)
      m4_fixture j616s t6040 sep@406600000 disabled mailbox@406608000 disabled 26.6.2
      mkdir -p "$tree/mailbox@1"
      printf '\x00\x00\x00\x42' >"$tree/mailbox@1/phandle"
      printf 'okay\0' >"$tree/mailbox@1/status" ;;
    t6040-duplicate-sep-nodes)
      m4_fixture j616s t6040 sep@406600000 disabled mailbox@406608000 okay 26.6.2
      mkdir -p "$tree/soc/sep@1"
      printf 'apple,sep\0' >"$tree/soc/sep@1/compatible"
      printf 'disabled\0' >"$tree/soc/sep@1/status" ;;
    t6040-status-fail) m4_fixture j616s t6040 sep@406600000 fail mailbox@406608000 okay 26.6.2 ;;
    t6041-status-reserved) m4_fixture j616c t6041 sep@406600000 reserved mailbox@406608000 okay 27.2 ;;
    j313-disabled-with-mbox) m4_fixture j313 t8103 soc/sep@242400000 disabled soc/mbox@242408000 okay 13.5 ;;
  esac
  touch "$settings/sep-deep-sleep"
  if "$helper" >"$work/log" 2>&1 || [[ -s $root/calls ]]; then fail "$bad must fail closed before waiting"; fi
  [[ $(<"$mode") == 's2idle [deep]' ]] || fail "$bad must leave mem_sleep untouched"
done

# False SoC prefixes must not match the M4 allowlist.
for prefix_soc in t81320 t60400 t60410; do
  m4_fixture j616s "$prefix_soc" sep@406600000 disabled mailbox@406608000 okay 26.6.2
  [[ $prefix_soc != "t81320" ]] || m4_fixture j713 "$prefix_soc" soc/sep@3aa600000 '' soc/mbox@3aa608000 okay 26.6.2
  touch "$settings/sep-deep-sleep"
  if "$helper" --needed; then fail "$prefix_soc must not match M4 allowlist"; fi
  "$helper" >"$work/log" 2>&1 || fail "$prefix_soc must exit 0 cleanly"
  [[ ! -s $root/calls && $(<"$mode") == 's2idle [deep]' && ! -e $stamp ]] || fail "$prefix_soc must stay untouched"
done

# M4 skips cleanly when s2idle is chosen, mailbox is absent, Touch ID is on, or
# only m1-microphone is present; policy refusals leave mem_sleep untouched.
for soc in t8132 t6040 t6041; do
  m4_fixture j616s "$soc" sep@406600000 disabled mailbox@406608000 okay 26.6.2
  [[ $soc != "t8132" ]] || m4_fixture j713 t8132 soc/sep@3aa600000 '' soc/mbox@3aa608000 okay 26.6.2
  touch "$settings/m1-microphone"
  if "$helper" --needed; then fail "$soc must skip m1-microphone alone"; fi
  "$helper" >"$work/log" 2>&1 || fail "$soc must exit 0 on m1-microphone alone"
  [[ ! -s $root/calls ]] || fail "$soc must not load for m1-microphone alone"

  touch "$settings/sep-deep-sleep"
  echo '[s2idle] deep' >"$mode"
  if "$helper" --needed; then fail "$soc must skip when s2idle is selected"; fi

  echo 's2idle [deep]' >"$mode"
  rm "$tree/chosen/aurora,s2r-mailbox"
  if "$helper" --needed; then fail "$soc must skip without aurora,s2r-mailbox"; fi

  touch "$tree/chosen/aurora,s2r-mailbox" "$settings/touchid-on"
  if "$helper" --needed; then fail "$soc must skip when touchid-on exists"; fi

  rm "$settings/touchid-on"
  echo 'options apple_sep xart_writes=1' >"$root/config"
  if "$helper" >"$work/log" 2>&1 || [[ -s $root/calls ]]; then fail "$soc must refuse custom options before waiting"; fi
  [[ $(<"$mode") == 's2idle [deep]' ]] || fail "$soc must leave mem_sleep untouched on policy refusal"
done

# Failed sleep readback and post-load writable tamper on M4 fail closed in s2idle.
m4_fixture j616c t6041 sep@406600000 disabled mailbox@406608000 okay 27.2
touch "$settings/sep-deep-sleep"
echo held >"$root/diag/sleep"
if "$helper" >"$work/log" 2>&1; then fail 'T6041 must reject an incomplete sleep handshake'; fi
[[ -d $diag && $(<"$mode") == "s2idle" && ! -e $stamp ]] || fail 'T6041 must stay in s2idle after failed readback'

m4_fixture j616c t6041 sep@406600000 disabled mailbox@406608000 okay 27.2
touch "$settings/sep-deep-sleep"
one_load 'T6041 initial load before tamper check'
show_mode
echo enabled >"$diag/xart"
"$helper" --needed || fail 'T6041 ExecCondition must run when stamped load becomes writable'
if "$helper" >"$work/log" 2>&1; then fail 'T6041 re-run must reject a writable attach'; fi
[[ $(<"$mode") == "s2idle" ]] || fail 'T6041 re-run must pin s2idle on writable tamper'
pass 'M4 (T8132/T6040/T6041) deep sleep honors SEP/mailbox DT availability, skips cleanly when ineligible, and fails closed'
