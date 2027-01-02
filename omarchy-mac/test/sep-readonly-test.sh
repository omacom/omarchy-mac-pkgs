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
# Which rows are "default" is decided Mac by Mac, so test the rest on copies of
# the helper in which every such row is "opt-in", or every one "default".
shipped_helper=$helper
export OMARCHY_MAC_SLEEP_CONFIG=$work/stage/usr/lib/omarchy-mac/sleep-config
for state in opt-in default; do
  mkdir "$work/$state"
  sed '/^sleep_models/,/^}/s/^\(j[^ ]* t[^ ]* [^ ]* [^ ]* [^ ]* [^ ]*\) \(opt-in\|default\)/\1 '$state'/' "$shipped_helper" >"$work/$state/sep-readonly"
  chmod +x "$work/$state/sep-readonly"
  opposite=$([[ $state == opt-in ]] && echo default || echo opt-in)
  ! grep -Eq "^j[^ ]* t[^ ]* [^ ]* [^ ]* [^ ]* [^ ]* $opposite( |$)" < <(sed -n '/^sleep_models/,/^}/p' "$work/$state/sep-readonly") ||
    fail "sed failed to rewrite sleep_models states to $state"
done
opt_in_helper=$work/opt-in/sep-readonly
default_helper=$work/default/sep-readonly
helper=$opt_in_helper
for line in 'ExecCondition=/usr/bin/omarchy-hw-apple-silicon' \
  'ExecCondition=/usr/lib/omarchy-mac/sep-readonly --needed' \
  'ExecStart=/usr/lib/omarchy-mac/sep-readonly' \
  'After=local-fs.target systemd-modules-load.service omarchy-mac-touchid-status.service omarchy-mac-touchid-load.service' \
  'Before=omarchy-mac-m1-pro-sleep.service omarchy-mac-touchid-wait.service sleep.target' \
  'Type=oneshot' 'TimeoutStartSec=60s'; do
  grep -Fxq "$line" "$units/$unit" || fail "missing unit directive: $line"
done
# A Mac that sleeps deeply by default has no file to trigger on.
! grep -q '^Condition' "$units/$unit" || fail 'only the helper knows which Macs the unit is for'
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
  pass 'systemd accepts the unit'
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
if [[ -f $root/turn-off ]]; then touch "$root/etc/omarchy-mac/no-deep-sleep"; fi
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
  if [[ -f $root/policy-gate-once ]] && rm -f "$root/policy-gate-once" 2>/dev/null; then
    touch "$root/policy-entered"
    while [[ -d $root && -f $root/policy-release ]]; do
      command -p sleep 0.05
    done
  fi
  if [[ -f $root/turn-off-at-scan ]]; then touch "$root/etc/omarchy-mac/no-deep-sleep"; fi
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
# Run in the helper's shell so a delayed handshake can simulate a wall clock step.
sleep() {
  echo sleep >>"$OMARCHY_MAC_SEP_ROOT/sleeps"
  if [[ -f $OMARCHY_MAC_SEP_ROOT/turn-off-late ]]; then touch "$OMARCHY_MAC_SEP_ROOT/etc/omarchy-mac/no-deep-sleep"; fi
  if [[ -f $OMARCHY_MAC_SEP_ROOT/fifo-mode-on-sleep ]]; then
    rm -f "$OMARCHY_MAC_SEP_ROOT/fifo-mode-on-sleep" "$OMARCHY_MAC_SEP_ROOT/sys/power/mem_sleep"
    mkfifo "$OMARCHY_MAC_SEP_ROOT/sys/power/mem_sleep"
  fi
  if [[ -f $OMARCHY_MAC_SEP_ROOT/delay ]]; then
    ((SECONDS += 36))
    echo '11.00 4.00' >"$OMARCHY_MAC_SEP_ROOT/proc/uptime"
    echo open >"$OMARCHY_MAC_SEP_ROOT/sys/bus/platform/drivers/apple_sep/396400000.sep/diag/keystore"
  fi
}
export -f sleep
chmod +x "$work/bin/"*
export PATH="$work/bin:$PATH"
export MODPROBE_OPTIONS='--config=/unexpected'
kernel() {
  mkdir -p "$root/proc/sys/kernel" "$root/usr/lib/modules/$1"
  echo "$1" >"$root/proc/sys/kernel/osrelease"
  echo "${2:-linux-aurora}" >"$root/usr/lib/modules/$1/pkgbase"
}
# The mailbox has a second cell only where the enclave names it.
enclave_nodes() {
  local enclave=$tree$1 mailbox=$tree$3
  rm -rf "$tree"/soc* "$tree"/sep@* "$tree"/m*box@*
  mkdir -p "$enclave" "$mailbox" "${mailbox%/*}/mbox@9"
  printf 'apple,sep\0' >"$enclave/compatible"
  printf '\0\0\0\145\0\0\0\7' >"$enclave/mboxes"
  printf '\0\0\0\145' >"$mailbox/phandle"
  printf '\0\0\0\146' >"${mailbox%/*}/mbox@9/phandle"
  if [[ $2 != "absent" ]]; then printf '%s\0' "$2" >"$enclave/status"; fi
  if [[ $4 != "absent" ]]; then printf '%s\0' "$4" >"$mailbox/status"; fi
}
fixture() {
  unset PLATFORM OMARCHY_MAC_SEP_READY_TIMEOUT OMARCHY_MAC_SEP_LOCK_WAIT
  chmod -R u+w "$root" 2>/dev/null || true
  rm -rf "$root"
  mkdir -p "$tree/chosen" "$settings" "$root/run" "$root/sys/power" "$root/sys/devices/system/cpu"
  printf 'apple,%s\0apple,%s\0apple,arm-platform\0' "${1:-j313}" "${2:-t8103}" >"$tree/compatible"
  enclave_nodes /soc/sep@1 okay /soc/mbox@2 absent
  printf '13.5\0' >"$tree/chosen/asahi,os-fw-version"
  printf 'mBoot-20457.41.3\0' >"$tree/chosen/asahi,iboot1-version"
  echo 0-7 >"$root/sys/devices/system/cpu/present"
  touch "$tree/chosen/aurora,s2r-mailbox" "$root/config" "$root/calls" "$root/sleeps" "$root/proc/cmdline"
  echo '10.00 3.00' >"$root/proc/uptime"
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
  kernel 7.3.0-22-1-ARCH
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
    [[ $(<"$mode") == "deep" ]] || fail "$feature must restore deep on Aurora 22"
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
touch "$settings/sep-deep-sleep" "$root/delay"
echo closed >"$root/diag/keystore"
if OMARCHY_MAC_SEP_READY_TIMEOUT=1 "$helper" >"$work/log" 2>&1; then fail 'the keystore opened at the deadline'; fi
[[ $(<"$root/sleeps") == "sleep" ]] && grep -q 'did not become ready' "$work/log" || fail 'expected a timeout after one second' "$(cat "$work/log")"
pass 'the readiness timeout follows elapsed uptime'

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

for with_consent in yes no refuse-kernel t6000-unbound healthy; do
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
    elif [[ $with_consent == "healthy" ]]; then
      one_load 'the first start before a lock timeout'
      show_mode
      : >"$root/calls"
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
    if [[ $with_consent == "healthy" ]]; then
      [[ $(<"$mode") == 's2idle [deep]' ]] || fail 'a lock timeout must not end deep sleep on a verified load'
    else
      [[ $(<"$mode") == "s2idle" ]] || fail "lock timeout ($with_consent) must not leave deep selected without the enclave"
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

for scenario in microphone other-firmware firmware mailbox old-kernel revoked idle offered; do
  fixture
  touch "$settings/m1-microphone"
  case $scenario in firmware | mailbox | old-kernel | revoked) touch "$settings/sep-deep-sleep" ;; esac
  case $scenario in
    other-firmware | firmware) printf '14.6\0' >"$tree/chosen/asahi,os-fw-version" ;;
    mailbox) rm "$tree/chosen/aurora,s2r-mailbox" ;;
    old-kernel) kernel 7.3.0-21-2-ARCH ;;
    revoked) touch "$root/revoke" ;;
    idle) echo '[s2idle]' >"$mode" ;;
    offered) echo '[s2idle] deep' >"$mode" ;;
  esac
  echo held >"$root/diag/sleep"
  one_load "$scenario"
  show_mode
  [[ $(<"$mode") == "[s2idle]" || $(<"$mode") == "[s2idle] deep" ]] || fail "$scenario must leave the Air in s2idle"
  case $scenario in
    microphone) [[ $("$helper" --status without-off) == $'off\tnot-chosen\t'* ]] || fail 'a microphone-only start must still allow opting in' ;;
    offered) [[ $("$helper" --status without-off) == $'unavailable\tkernel\t'* ]] || fail 'a microphone load must not make a kernel-selected s2idle reversible' ;;
  esac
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
  if [[ $conflict != "supported-kernel" ]]; then kernel 7.3.0-21-2-ARCH; fi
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
  [[ $(<"$mode") == "s2idle" ]] || fail "asking for sleep must end in s2idle when the policy fails ($conflict)"
done

# Aurora's own builds of release 1 can't be compared, so they never qualify.
for release in 7.2.0-99-1-ARCH 7.2.10-99-1-ARCH 7.3.0-21-9-ARCH 7.3.0-9-1-ARCH 7.4.0-1-1-ARCH 7.4.0-1-92-ARCH unknown 7.3.0-23-2-ARCH; do
  fixture
  kernel "$release"
  if [[ $release == "7.3.0-23-2-ARCH" ]]; then kernel "$release" linux-other; fi
  touch "$settings/sep-deep-sleep"
  echo 'mem_sleep_default=deep' >"$root/proc/cmdline"
  "$helper" --needed || fail "pre-cutoff J313 on $release needs ExecStart to hold s2idle"
  "$helper" >"$work/log" 2>&1
  [[ ! -s $root/calls && $(<"$mode") == "s2idle" && ! -e $stamp ]] ||
    fail "refuse sleep on $release even when deep is forced"
  show_mode
  "$helper" >"$work/log" 2>&1
  [[ ! -s $root/calls && $(<"$mode") == '[s2idle] deep' ]] || fail "a repeat start on $release must stay in s2idle"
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
    kernel 7.3.0-21-2-ARCH
  fi
  "$helper" --needed || fail "healthy stamp must not suppress s2idle enforcement ($case_name)"
  "$helper" >"$work/log" 2>&1
  [[ $(<"$mode") == "s2idle" ]] || fail "stamped re-run must pin s2idle ($case_name)"
done

# Revoking m1-microphone during the wait on a pre-aurora22 Air still pins s2idle.
fixture
kernel 7.3.0-21-2-ARCH
touch "$settings/sep-deep-sleep" "$settings/m1-microphone" "$root/revoke-mic"
"$helper" >"$work/log" 2>&1
[[ $(<"$root/calls") == "wait" && $(<"$mode") == "s2idle" ]] ||
  fail 'revoking m1-microphone on a pre-aurora22 Air still pins s2idle'
# A rebuild numbered below 1 still has the release's fixes, and a later kernel
# version has them all.
for release in 7.3.0-22-1.1-ARCH 7.3.0-22-0.1-ARCH 7.3.0-23-2-ARCH 7.3.0-100-1-ARCH 7.3.1-2-1-ARCH 7.10.0-2-1-ARCH; do
  fixture
  kernel "$release"
  touch "$settings/sep-deep-sleep"
  one_load "Air on $release"
  [[ $(<"$mode") == "deep" ]] || fail "Air restores deep on $release"
done
pass 'Air sleep checks the running Aurora release (including decimal pkgrel and forced deep)'

for scenario in platform none touchid touchid-mic wrong-chip wrong-board mic-chip mic-board neo-chip neo-mic idle firmware mailbox ten-cores hidden-cores bad-cpus reversed-cpus trailing-comma dup-cpus no-consent pro-firmware pro-board; do
  fixture
  case $scenario in
    platform) export PLATFORM=x86 ;;
    wrong-chip) fixture j313 t81030 ;;
    wrong-board) fixture j999 t8103 ;;
    mic-chip) fixture j313 t81030; touch "$settings/m1-microphone" ;;
    mic-board) fixture j293 t8103; touch "$settings/m1-microphone" ;;
    neo-chip) fixture j700 t81400 ;;
    neo-mic) fixture j700 t8140; touch "$settings/m1-microphone" ;;
    idle) echo '[s2idle] deep' >"$mode" ;;
    firmware) printf '13.50\0' >"$tree/chosen/asahi,os-fw-version" ;;
    mailbox) rm "$tree/chosen/aurora,s2r-mailbox" ;;
    touchid) fixture j700 t8140; touch "$settings/touchid-on" ;;
    touchid-mic) touch "$settings/touchid-on" "$settings/m1-microphone" ;;
    ten-cores | hidden-cores | bad-cpus | reversed-cpus | trailing-comma | dup-cpus | no-consent | pro-firmware | pro-board)
      fixture j314s t6000
      if [[ $scenario == "pro-board" ]]; then fixture j316s t6000; fi
      if [[ $scenario == "pro-firmware" ]]; then printf '27.2\0' >"$tree/chosen/asahi,os-fw-version"; fi
      touch "$settings/m1-pro-deep-sleep"
      if [[ $scenario == "ten-cores" ]]; then echo 0-9 >"$root/sys/devices/system/cpu/present"; fi
      if [[ $scenario == "hidden-cores" ]]; then
        echo 'quiet nr_cpus=8' >"$root/proc/cmdline"
        mkdir -p "$tree"/cpus/cpu@{0,1,100,101,102,103,200,201,202,203}
      fi
      if [[ $scenario == "bad-cpus" ]]; then echo '0-7,broken' >"$root/sys/devices/system/cpu/present"; fi
      if [[ $scenario == "reversed-cpus" ]]; then echo '0-7,8-7' >"$root/sys/devices/system/cpu/present"; fi
      if [[ $scenario == "trailing-comma" ]]; then echo '0-7,' >"$root/sys/devices/system/cpu/present"; fi
      if [[ $scenario == "dup-cpus" ]]; then echo '0-3,0-3' >"$root/sys/devices/system/cpu/present"; fi
      ;;
  esac
  case $scenario in none | touchid-mic | mic-chip | mic-board | neo-mic | no-consent) ;; *) touch "$settings/sep-deep-sleep" ;; esac
  original=$(<"$mode")
  case $scenario in
    platform | none | touchid | touchid-mic | mic-chip | mic-board | neo-mic | no-consent)
      if "$helper" --needed; then fail "$scenario must be skipped by ExecCondition"; fi
      "$helper"
      [[ $(<"$mode") == "$original" ]] || fail "$scenario must remain untouched"
      ;;
    *)
      "$helper" --needed || fail "$scenario must run to select s2idle"
      "$helper" 2>"$work/log"
      grep -q '^No deep sleep on this Mac: ' "$work/log" || fail "$scenario must say why" "$(cat "$work/log")"
      [[ $(<"$mode") == "s2idle" || $(<"$mode") == '[s2idle] deep' ]] || fail "$scenario must stop choosing a deep sleep that cannot work"
      ;;
  esac
  [[ ! -s $root/calls && ! -e $stamp ]] || fail "$scenario must not load the driver"
  unset PLATFORM
done
# On J313 and J293 with Touch ID on and sep-deep-sleep present, the helper runs
# only to log display advice without touching the driver or sleep mode.
for t8103_board in j313 j293; do
  fixture "$t8103_board" t8103
  touch "$settings/touchid-on" "$settings/sep-deep-sleep"
  if [[ $t8103_board == "j313" ]]; then touch "$settings/m1-microphone"; fi
  "$helper" --needed || fail "$t8103_board with Touch ID and sep-deep-sleep must run to log display advice"
  "$helper" >"$work/log" 2>&1 || fail "$t8103_board with Touch ID and sep-deep-sleep must exit cleanly" "$(cat "$work/log")"
  grep -q '^Unplug external displays before this Mac sleeps' "$work/log" ||
    fail "$t8103_board with Touch ID and sep-deep-sleep must log display advice" "$(cat "$work/log")"
  [[ $(<"$mode") == 's2idle [deep]' && ! -s $root/calls && ! -e $stamp ]] ||
    fail "$t8103_board with Touch ID must keep mem_sleep untouched and not load the driver"
done
# Invalid readiness or lock timeout fails before waiting or loading the driver.
for var in OMARCHY_MAC_SEP_READY_TIMEOUT OMARCHY_MAC_SEP_LOCK_WAIT; do
  fixture
  touch "$settings/sep-deep-sleep"
  if env "$var=invalid" "$helper" >"$work/log" 2>&1 || [[ -s $root/calls ]]; then
    fail "invalid $var must fail before waiting or loading"
  fi
done
pass 'no load on other platforms, unsupported boards, bad CPU ranges, invalid timeouts, Touch ID or s2idle, and a refused opt-in sleeps in s2idle'

for change in agree revoke revoke-mic; do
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
# during a failed wait exits 0 and leaves the s2idle selected before the wait, even if another driver appears.
fixture
touch "$settings/sep-deep-sleep" "$root/revoke" "$root/preload" "$root/missing"
"$helper" >"$work/log" 2>&1 || fail 'revoked opt-in during a failed wait must exit 0 cleanly' "$(cat "$work/log")"
[[ $(<"$root/calls") == "wait" && $(<"$mode") == "s2idle" ]] ||
  fail 'revoked opt-in during a failed wait must stay in s2idle'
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
touch "$settings/sep-deep-sleep" "$settings/m1-microphone" "$root/revoke"
echo held >"$root/diag/sleep"
one_load 'the microphone after sleep was deselected'
[[ $(<"$mode") == "s2idle" ]] || fail 'microphone startup must respect the new sleep choice'
# A stop or the unit's timeout during the partition wait must not leave deep
# selected without the enclave, before or after the wait ends.
for signal in TERM KILL; do
  for board in 'j313 t8103' 'j293 t8103' 'j700 t8140'; do
    # shellcheck disable=SC2086
    fixture $board
    touch "$settings/sep-deep-sleep" "$root/concurrent" "$root/wait-gate-once" "$root/wait-release"
    setsid "$helper" >"$work/log" 2>&1 &
    stopped=$!
    bg_pids+=("$stopped")
    for ((i = 0; i < 60; i++)); do
      [[ -f $root/wait-entered ]] && break
      "$real_sleep" 0.05
    done
    [[ -f $root/wait-entered ]] || fail "the helper on $board never entered the partition wait"
    # systemd signals the whole control group, the wait included.
    kill "-$signal" -- "-$stopped"
    stopped_rc=0
    wait "$stopped" || stopped_rc=$?
    bg_pids=()
    (( stopped_rc != 0 )) || fail "a helper stopped by $signal must fail ($board)"
    [[ $(<"$mode") == "s2idle" && ! -d $module ]] || fail "a helper stopped by $signal must sleep lightly ($board)"
  done
done
# Nor may a stop while Touch ID holds the lock, before anything is selected.
# With the enclave already running, it must not end a deep sleep that works.
for scenario in first repeat refused-repeat interrupt; do
  fixture
  touch "$settings/sep-deep-sleep"
  expected=s2idle signal=TERM expected_rc=143
  if [[ $scenario == "interrupt" ]]; then
    signal=INT expected_rc=130
  elif [[ $scenario != "first" ]]; then
    one_load 'the start before a stopped one'
    show_mode
    if [[ $scenario == "repeat" ]]; then expected='s2idle [deep]'; else kernel 7.3.0-21-1-ARCH; fi
  fi
  mkdir -p "$root/run/omarchy-mac"
  exec 8>>"$root/run/omarchy-mac/touchid.lock"
  "$real_flock" 8
  # A background job ignores SIGINT unless it is given back its default.
  OMARCHY_MAC_SEP_LOCK_WAIT=30 setsid env --default-signal=INT "$helper" >"$work/log" 2>&1 8>&- &
  stopped=$!
  bg_pids+=("$stopped")
  for ((i = 0; i < 60; i++)); do
    pgrep -g "$stopped" -x flock >/dev/null && break
    "$real_sleep" 0.05
  done
  pgrep -g "$stopped" -x flock >/dev/null || fail 'the helper never waited for the lock'
  kill "-$signal" -- "-$stopped"
  stopped_rc=0
  wait "$stopped" || stopped_rc=$?
  bg_pids=()
  exec 8>&-
  (( stopped_rc == expected_rc )) && [[ $(<"$mode") == "$expected" ]] || fail "a helper stopped while it waits for the lock must end in $expected ($scenario)" "$stopped_rc $(<"$mode")"
  [[ $scenario != "refused-repeat" || ! -e $root/run/omarchy-mac/sep-held-deep ]] || fail 'a deep sleep that was refused is not held for a later start'
done
pass 'a stop or timeout while waiting for the partition or the lock ends in s2idle unless the enclave already runs'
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
  touch "$settings/sep-deep-sleep"
}
policy() {
  show_mode
  OMARCHY_MAC_SLEEP_ROOT=$root "$work/stage/usr/lib/omarchy-mac/m1-pro-sleep" >"$work/policy"
}
for choice in file both cmdline split-cpus; do
  pro
  if [[ $choice == "both" ]]; then
    touch "$settings/m1-pro-deep-sleep"
  elif [[ $choice == "cmdline" ]]; then
    echo 'rw mem_sleep_default=deep quiet' >"$root/proc/cmdline"
  elif [[ $choice == "split-cpus" ]]; then
    echo '0-3,4-7' >"$root/sys/devices/system/cpu/present"
    mkdir -p "$tree"/cpus/cpu@{0,1,100,101,102,103,200,201}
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
pass 'one opt-in file is enough on an 8-core M1 Pro, which parses CPU ranges and waits in s2idle for the handshake'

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
grep -q 'did not finish verification.*reboot' "$work/log" || fail 'explain how to recover from a failed attach'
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
    [[ $(<"$mode") == "s2idle" ]] || fail "$board must not keep trying deep sleep after ($rule)"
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
pass 'competing loaders and module policy honor systemd masks and fail before waiting, and leave the sleep mode alone for the microphone only'

for scenario in disabled custom cmdline terminator config-error loader service missing load-error unbound attach writes timeout held preloaded; do
  pro
  case $scenario in
    disabled) printf 'disabled\0' >"$tree/soc/mbox@2/status" ;;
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

# Every M-series device tree of linux-aurora 7.3.0-21, as test/sep-device-trees
# reads them. The Air stands in for each Mac: only the enclave's nodes differ.
while IFS=$'\t' read -r name _ _ enclave enclave_status mailbox mailbox_status; do
  [[ $name != "#"* ]] || continue
  fixture
  touch "$settings/sep-deep-sleep"
  if [[ $enclave == "none" ]]; then
    rm -r "$tree/soc"
  else
    enclave_nodes "$enclave" "$enclave_status" "$mailbox" "$mailbox_status"
  fi
  if [[ $enclave == "none" || $mailbox_status == "disabled" ]]; then
    if "$helper" >"$work/log" 2>&1 || [[ -s $root/calls ]]; then fail "$name has no usable enclave to load for"; fi
  else
    one_load "the enclave of $name"
  fi
done <"$ROOT/test/sep-device-trees.tsv"
for broken in enclave-compatible no-mboxes other-mailbox; do
  fixture
  touch "$settings/sep-deep-sleep"
  case $broken in
    enclave-compatible) printf 'apple,sep-other\0' >"$tree/soc/sep@1/compatible" ;;
    no-mboxes) rm "$tree/soc/sep@1/mboxes" ;;
    other-mailbox) rm -r "$tree/soc/mbox@2" ;;
  esac
  if "$helper" >"$work/log" 2>&1 || [[ -s $root/calls ]]; then fail "$broken must fail before waiting"; fi
done
pass 'the enclave is found in every M1 to M6 device tree that has a usable one, and only there'

# mac TREE FIRMWARE RELEASE [CPUS]: an opted-in Mac with that tree's nodes.
mac() {
  local name board chip enclave enclave_status mailbox mailbox_status
  IFS=$'\t' read -r name board chip enclave enclave_status mailbox mailbox_status < <(grep -P "^$1\t" "$ROOT/test/sep-device-trees.tsv")
  fixture "$board" "$chip"
  enclave_nodes "$enclave" "$enclave_status" "$mailbox" "$mailbox_status"
  printf '%s\0' "$2" >"$tree/chosen/asahi,os-fw-version"
  kernel "$3"
  echo "0-$((${4:-8} - 1))" >"$root/sys/devices/system/cpu/present"
  touch "$settings/sep-deep-sleep" "$settings/m1-pro-deep-sleep"
}
touchid_mac() {
  mac "$@"
  rm "$settings/"*
  touch "$settings/touchid-on"
  mkdir -p "$module/parameters" "$diag"
  echo 0 >"$module/parameters/keystore_only"
  echo enabled >"$diag/xart"
  echo attached >"$diag/attach"
  echo open >"$diag/keystore"
  echo awake >"$diag/sleep"
}
# The oldest linux-aurora on which each Mac loads the enclave for deep sleep.
# Any other Mac or startup firmware stays in s2idle on the newest kernel too.
declare -A oldest=(
  [t8103-j313/13.5]=7.3.0-22 [t8103-j293/13.5]=7.3.0-22 [t6000-j314s/13.5]=7.3.0-22
  [t8122-j613/27.2]=7.3.0-22 [t8122-j615/27.2]=7.3.0-22 [t6030-j514s/27.2]=7.3.0-24 [t6030-j516s/27.2]=7.3.0-22 [t6031-j516c/27.2]=7.3.0-22 [t6031-j514c/27.2]=7.3.0-24
  [t6034-j514m/27.2]=7.3.0-26 [t6034-j516m/27.2]=7.3.0-26
  [t8132-j604/26.6.2]=7.3.0-22 [t8132-j604/27.2]=7.3.0-24
  [t8132-j713/26.6.2]=7.3.0-22 [t8132-j713/27.2]=7.3.0-24
  [t8132-j715/26.6.2]=7.3.0-22 [t8132-j715/27.2]=7.3.0-24
  [t6041-j614c/26.6.2]=7.3.0-22 [t6041-j614c/27.2]=7.3.0-22 [t6041-j616c/26.6.2]=7.3.0-22 [t6041-j616c/27.2]=7.3.0-22
  [t8142-j815/27.2]=7.3.0-22 [t8142-j813/27.2]=7.3.0-22
  [t6040-j614s/26.6.2]=7.3.0-24 [t6040-j616s/26.6.2]=7.3.0-24
  [t6040-j614s/27.2]=7.3.0-24 [t6040-j616s/27.2]=7.3.0-24
  [t8112-j413/13.5]=7.3.0-23 [t8112-j415/13.5]=7.3.0-23 [t6001-j314c/13.5]=7.3.0-23 [t6001-j316c/13.5]=7.3.0-24
  [t6020-j414s/13.5]=7.3.0-23 [t6020-j416s/13.5]=7.3.0-23 [t6021-j414c/13.5]=7.3.0-23 [t6021-j416c/13.5]=7.3.0-24
  [t8140-j700/13.5]=7.3.0-11 [t8140-j700/14.8.3]=7.3.0-11 [t8140-j700/26.6.2]=7.3.0-11 [t8140-j700/27.2]=7.3.0-11
)
loads() {
  "$helper" >"$work/log" 2>&1 || fail "$1 must not fail" "$(cat "$work/log")"
  if grep -q apple-sep "$root/calls"; then
    [[ $(<"$mode") == "deep" ]] || fail "$1 loads the enclave without deep sleep"
  else
    [[ ! -s $root/calls && $(<"$mode") == @(s2idle|"[s2idle] deep") ]] || fail "$1 must refuse in s2idle without waiting"
    return 1
  fi
}
while IFS=$'\t' read -r name _; do
  # The variants differ in nothing the loader reads.
  [[ $name != "#"* && $name != *-fw27 && $name != *-25g83 && $name != *-tether && $name != "t8152-j833ct" ]] || continue
  for firmware in 13.5 14.8.3 26.6.2 27.2; do
    mac "$name" "$firmware" 7.9.0-99-1-ARCH
    if [[ -n ${oldest[$name/$firmware]:-} ]]; then
      loads "$name on $firmware" || fail "$name on $firmware must sleep deeply" "$(cat "$work/log")"
    elif loads "$name on $firmware"; then
      fail "$name must not load the enclave on $firmware"
    fi
  done
done <"$ROOT/test/sep-device-trees.tsv"
for key in "${!oldest[@]}"; do
  release=${oldest[$key]}
  mac "${key%/*}" "${key#*/}" "$release-1-ARCH"
  loads "$key" || fail "$key must sleep deeply from linux-aurora $release" "$(cat "$work/log")"
  if [[ $key == @(t60[02]*|t8103-j313/*|t8103-j293/*|t6030-j514s/*|t6031-j514c/*|t6034-j51[46]m/*|t8142-j81[35]/*) ]]; then advice=1; else advice=0; fi
  [[ $(grep -c '^Unplug external displays before this Mac sleeps' "$work/log") == "$advice" ]] || fail "$key must be told about displays only where deep sleep was tested without one" "$(cat "$work/log")"
  [[ $release != *-11 ]] || continue
  mac "${key%/*}" "${key#*/}" "7.3.0-$((${release##*-} - 1))-9-ARCH"
  if loads "$key"; then fail "$key must not load the enclave before linux-aurora $release"; fi
  grep -q "needs linux-aurora $release or newer" "$work/log" || fail "$key must name the kernel it needs"
done
pass 'each Mac, startup firmware and kernel gets deep sleep only where the model table allows it'

# Known to restart or lose the display: refused whatever the firmware or kernel.
for unsafe in 't6000-j314s 13.5 10 restarted' 't6000-j314s 27.2 10 restarted' 't6000-j316s 13.5 10 restarted' \
  't6020-j414s 27.2 12 untested' 't6020-j416s 27.2 12 untested' 't6021-j416c 27.2 12 untested' 't6021-j414c 27.2 12 untested' \
  't8112-j413 27.2 8 read-only' 't8112-j415 27.2 8 read-only' 't8112-j493 13.5 8 untested' 't8112-j493 27.2 8 untested' \
  't6001-j316c 27.2 10 untested' 't8122-j504 27.2 8 unfinished' 't6030-j514s 26.6.2 11 untested' 't6034-j514m 14.8.3 14 untested' 't6034-j516m 14.8.3 14 untested' 't6001-j314c 27.2 10 untested' \
  't8122-j613 14.8.3 8 untested' 't8132-j773g 26.6.2 10 desktop'; do
  read -r name firmware cpus reason <<<"$unsafe"
  mac "$name" "$firmware" 7.9.0-99-1-ARCH "$cpus"
  if loads "$unsafe"; then fail "$unsafe must stay in s2idle"; fi
  grep -q "$reason" "$work/log" || fail "$unsafe must say why" "$(cat "$work/log")"
  show_mode
  if loads "$unsafe again"; then fail "$unsafe must not come back to deep sleep"; fi
done
pass 'Macs that restart or lose the display in deep sleep stay in s2idle and say why'

# An opt-in also covers a deep sleep the kernel offers but leaves to its owner.
# Every other s2idle stays, and the log says who may have chosen it.
for scenario in offered explicit explicit-last deep-last not-owner not-offered no-modes gave-up gave-up-unloaded; do
  mac t8103-j313 13.5 7.3.0-22-1-ARCH
  mkdir -p "$root/sys/module/apple_sleep/parameters"
  echo Y >"$root/sys/module/apple_sleep/parameters/deep"
  echo '[s2idle] deep' >"$mode"
  expected='[s2idle] deep' reason=""
  case $scenario in
    offered) expected=deep ;;
    explicit) echo 'quiet mem_sleep_default=s2idle' >"$root/proc/cmdline"; reason='command line asks for s2idle' ;;
    explicit-last) echo 'mem_sleep_default=deep mem_sleep_default=s2idle' >"$root/proc/cmdline"; reason='command line asks for s2idle' ;;
    deep-last) echo 'mem_sleep_default=s2idle mem_sleep_default=deep' >"$root/proc/cmdline"; expected=deep ;;
    not-owner) echo N >"$root/sys/module/apple_sleep/parameters/deep"; reason='already selected' ;;
    not-offered) echo '[s2idle]' >"$mode"; expected='[s2idle]' reason='does not offer deep sleep' ;;
    no-modes) rm "$mode"; expected="" reason='does not offer deep sleep' ;;
    gave-up)
      # The failure hook ended deep sleep after a good start: a repeat start
      # must not bring it back.
      one_load 'the start before deep sleep gave up'
      echo '[s2idle] deep' >"$mode"
      : >"$root/calls"
      if "$helper" --needed; then fail 'a deep sleep that gave up must stay off'; fi
      ;;
    gave-up-unloaded)
      # Nor may one that finds no driver, as after the first one failed.
      mkdir -p "$root/run/omarchy-mac"
      touch "$root/run/omarchy-mac/sep-sleep-gave-up"
      reason='kept failing'
      ;;
  esac
  "$helper" >"$work/log" 2>&1 || fail "$scenario must exit cleanly" "$(cat "$work/log")"
  [[ $(cat "$mode" 2>/dev/null) == "$expected" ]] || fail "$scenario must end in ${expected:-no mode}" "$(cat "$work/log")"
  if [[ $expected != "deep" ]]; then [[ ! -s $root/calls ]] || fail "$scenario must not load the driver"; fi
  [[ -z $reason ]] || grep -q "$reason" "$work/log" || fail "$scenario must say why" "$(cat "$work/log")"
done
# The Macs whose kernel may keep s2idle as the default from 7.3.0-23.
for name in t8112-j413 t8112-j415 t6001-j314c; do
  for scenario in offered explicit dashed init-argument old-kernel gave-up; do
    mac "$name" 13.5 7.3.0-23-1-ARCH
    echo '[s2idle] deep' >"$mode"
    expected='[s2idle] deep'
    case $scenario in
      offered) expected=deep ;;
      explicit) echo 'mem_sleep_default=s2idle' >"$root/proc/cmdline" ;;
      dashed) echo 'mem_sleep_default=deep mem-sleep-default=s2idle' >"$root/proc/cmdline" ;;
      init-argument) echo 'mem_sleep_default=s2idle -- mem_sleep_default=deep' >"$root/proc/cmdline" ;;
      old-kernel) kernel 7.3.0-22-1-ARCH ;;
      gave-up)
        mkdir -p "$root/run/omarchy-mac"
        touch "$root/run/omarchy-mac/sep-sleep-gave-up"
        ;;
    esac
    "$helper" >"$work/log" 2>&1 || fail "$name ($scenario) must exit cleanly" "$(cat "$work/log")"
    [[ $(<"$mode") == "$expected" ]] || fail "$name ($scenario) must end in $expected" "$(cat "$work/log")"
    if [[ $scenario == "offered" ]]; then
      # On the M2 Airs this kernel sleeps lightly itself with a display attached.
      if [[ $name == t8112-* ]]; then advice=0; else advice=1; fi
      [[ $(grep -c '^Unplug .*displays before this Mac sleeps' "$work/log") == "$advice" ]] || fail "$name must warn about displays only where the kernel doesn't take care of them"
    fi
  done
done
pass 'an opt-in selects a deep sleep the kernel leaves to its owner, and no other'

# A start that failed or was stopped left s2idle selected itself, so the next
# one can still bring deep sleep, without a reboot.
for name in 't8103-j313 13.5' 't8103-j293 13.5' 't6000-j314s 13.5' 't8140-j700 26.6.2' 't8132-j604 26.6.2'; do
  read -r name firmware <<<"$name"
  for first in partition load lock killed; do
    mac "$name" "$firmware" 7.3.0-22-1-ARCH
    rm "$settings/m1-pro-deep-sleep"
    case $first in
      partition) touch "$root/missing" ;;
      load) touch "$root/load-error" ;;
      lock) mkdir -p "$root/run/omarchy-mac"; touch "$root/timeout-after-wait" "$root/wait-done" ;;
      killed) printf '#!/bin/bash\nkill -KILL $PPID\n' >"$root/killer"; chmod +x "$root/killer" ;;
    esac
    if [[ $first == "killed" ]]; then
      mkdir -p "$root/killbin"
      mv "$root/killer" "$root/killbin/udevadm"
      PATH="$root/killbin:$PATH" "$helper" >"$work/log" 2>&1 && fail "$name: the killed start must not finish"
    elif PATH="$work/flock-wrap:$PATH" "$helper" >"$work/log" 2>&1; then
      fail "$name: the first start must fail ($first)"
    fi
    [[ $(<"$mode") == "s2idle" && ! -d $module ]] || fail "$name: a failed start must sleep lightly ($first)"
    show_mode
    rm -f "$root/missing" "$root/load-error" "$root/timeout-after-wait" "$root/wait-done"
    : >"$root/calls"
    "$helper" --needed || fail "$name: a restart after a failed start must run ($first)"
    one_load "$name: a restart after a failed start ($first)"
    [[ $(<"$mode") == "deep" ]] || fail "$name: a restart after a failed start must bring deep sleep back ($first)" "$(cat "$work/log")"
    [[ ! -e $root/run/omarchy-mac/sep-held-deep ]] || fail "$name: deep sleep is back, so nothing is held ($first)"
  done
done
pass 'a restart after a failed or stopped start brings deep sleep back without a reboot'

# But not once deep sleep itself has failed three times since that start.
mac t8103-j313 13.5 7.3.0-22-1-ARCH
touch "$root/missing"
if "$helper" >"$work/log" 2>&1; then fail 'the first start must fail'; fi
show_mode
rm "$root/missing"
: >"$root/calls"
touch "$root/run/omarchy-mac/sep-sleep-gave-up"
"$helper" >"$work/log" 2>&1 || fail 'a start after deep sleep gave up must exit cleanly' "$(cat "$work/log")"
[[ -e $root/run/omarchy-mac/sep-held-deep && ! -s $root/calls && $(<"$mode") == "[s2idle] deep" ]] && grep -q 'kept failing' "$work/log" ||
  fail 'a restart must not bring back a deep sleep that gave up' "$(<"$mode") $(cat "$work/log")"
pass 'a restart after a failed start does not bring back a deep sleep that gave up'

# A row's state is one word: with "default" in place of "opt-in" the same Mac
# starts the enclave without a file, and nothing else about its row changes.
default_mac() {
  mac "$@"
  rm "$settings/"*
  # The kernel leaves these to the loader.
  if [[ $1 == @(t8112-j41[35]|t6001-j31[46]c) ]]; then echo '[s2idle] deep' >"$mode"; fi
}
# The Macs that sleep deeply by default. J416s rests on J414s; J815, J813,
# J413 and J415 turn default from 7.3.0-24 with their live MagSafe property.
declare -A by_default=([t8103-j313/13.5]=7.3.0-24 [t8132-j604/26.6.2]=7.3.0-22 [t8132-j604/27.2]=7.3.0-24 [t6001-j314c/13.5]=7.3.0-23 [t6001-j316c/13.5]=7.3.0-24 [t6020-j414s/13.5]=7.3.0-23 [t6020-j416s/13.5]=7.3.0-23 [t6021-j414c/13.5]=7.3.0-23 [t6021-j416c/13.5]=7.3.0-24 [t6040-j614s/26.6.2]=7.3.0-24 [t6040-j616s/26.6.2]=7.3.0-24 [t6040-j614s/27.2]=7.3.0-24 [t6040-j616s/27.2]=7.3.0-24)
helper=$shipped_helper
for key in "${!oldest[@]}"; do
  release=${by_default[$key]:-${oldest[$key]}}
  default_mac "${key%/*}" "${key#*/}" "$release-1-ARCH"
  if [[ $key == "t8103-j313/13.5" ]]; then
    printf 'mBoot-20457.1.29\0' >"$tree/chosen/asahi,iboot1-version"
  fi
  before=$(<"$mode")
  if [[ -n ${by_default[$key]:-} ]]; then
    one_load "$key as shipped"
    [[ $(<"$mode") == "deep" ]] || fail "$key must sleep deeply as shipped"
  else
    if "$helper" --needed; then fail "$key must wait for its owner as shipped"; fi
    "$helper"
    [[ ! -s $root/calls && $(<"$mode") == "$before" ]] || fail "$key must be left alone as shipped"
  fi
done
# J313 sleeps deeply by default from 7.3.0-24 with system firmware 27.0+
# (asahi,iboot1-version >= 20457.1.29), regardless of asahi,system-fw-version.
for sysfw_case in '27.0 mBoot-20457.1.29' '27.2 mBoot-20457.41.3' 'unknown mBoot-20457.61.4' \
  'unknown mBoot-20457.1.100' 'unknown mBoot-20457.08.09' 'unknown mBoot-20457.2' \
  'unknown mBoot-20457.1.29.0' 'unknown mBoot-20457.1.29.1' 'unknown mBoot-21000.0.0'; do
  read -r sysfw_label iboot_ver <<<"$sysfw_case"
  default_mac t8103-j313 13.5 7.3.0-24-1-ARCH
  printf '%s\0' "$sysfw_label" >"$tree/chosen/asahi,system-fw-version"
  printf '%s\0' "$iboot_ver" >"$tree/chosen/asahi,iboot1-version"
  one_load "t8103-j313 on 7.3.0-24 as shipped ($iboot_ver, sysfw=$sysfw_label)"
  [[ $(<"$mode") == "deep" && -e $root/run/omarchy-mac/sep-deep-by-default ]] ||
    fail "J313 on 7.3.0-24 ($iboot_ver) must sleep deeply by default"
  grep -q '^Unplug external displays before this Mac sleeps' "$work/log" ||
    fail "J313 on 7.3.0-24 ($iboot_ver) must print display advice"
done
# On 7.3.0-22 and 7.3.0-23 with 27.0+ firmware, J313's default row falls
# through to opt-in: untouched without sep-deep-sleep, microphone-only stays
# in s2idle, and manual opt-in still enables deep sleep.
for release in 7.3.0-22-1-ARCH 7.3.0-23-1-ARCH 7.3.0-23-9-ARCH; do
  for sysfw_case in '27.0 mBoot-20457.1.29' 'unknown mBoot-20457.61.4'; do
    read -r sysfw_label iboot_ver <<<"$sysfw_case"
    default_mac t8103-j313 13.5 "$release"
    printf '%s\0' "$sysfw_label" >"$tree/chosen/asahi,system-fw-version"
    printf '%s\0' "$iboot_ver" >"$tree/chosen/asahi,iboot1-version"
    before=$(<"$mode")
    if "$helper" --needed; then fail "J313 ($iboot_ver) on $release must stay opt-in without sep-deep-sleep"; fi
    "$helper"
    [[ ! -s $root/calls && $(<"$mode") == "$before" && ! -e $root/run/omarchy-mac/sep-deep-by-default ]] ||
      fail "J313 ($iboot_ver) on $release must stay untouched without opt-in"
    touch "$settings/m1-microphone"
    echo held >"$root/diag/sleep"
    one_load "J313 ($iboot_ver) on $release mic-only"
    [[ $(<"$mode") == "s2idle" && ! -e $root/run/omarchy-mac/sep-deep-by-default ]] ||
      fail "J313 ($iboot_ver) on $release mic-only must stay in s2idle"
    default_mac t8103-j313 13.5 "$release"
    printf '%s\0' "$sysfw_label" >"$tree/chosen/asahi,system-fw-version"
    printf '%s\0' "$iboot_ver" >"$tree/chosen/asahi,iboot1-version"
    touch "$settings/m1-microphone"
    echo 'options apple_sep trusted_keys=1' >"$root/config"
    if "$helper" >"$work/log" 2>&1; then
      fail "J313 ($iboot_ver) on $release mic-only must fail on custom apple_sep settings"
    fi
    [[ $(<"$mode") == 's2idle [deep]' && ! -s $root/calls ]] ||
      fail "J313 ($iboot_ver) on $release mic-only custom apple_sep conflict must leave mem_sleep untouched" "$(<"$mode")"
    default_mac t8103-j313 13.5 "$release"
    printf '%s\0' "$sysfw_label" >"$tree/chosen/asahi,system-fw-version"
    printf '%s\0' "$iboot_ver" >"$tree/chosen/asahi,iboot1-version"
    touch "$settings/sep-deep-sleep"
    "$helper" --needed || fail "J313 ($iboot_ver) on $release with sep-deep-sleep must run"
    one_load "J313 ($iboot_ver) on $release opted in"
    [[ $(<"$mode") == "deep" && ! -e $root/run/omarchy-mac/sep-deep-by-default ]] ||
      fail "J313 ($iboot_ver) on $release manual opt-in must still sleep deeply"
    grep -q '^Unplug external displays before this Mac sleeps' "$work/log" ||
      fail "J313 ($iboot_ver) on $release manual opt-in must print display advice"
  done
done
# Below 7.3.0-22 (or on non-Aurora builds), J313 with 27.0+ system firmware
# still falls through to the opt-in row's 7.3.0-22 kernel refusal.
for release in 7.3.0-21-1-ARCH 7.3.0-1-92-ARCH; do
  default_mac t8103-j313 13.5 "$release"
  printf 'unknown\0' >"$tree/chosen/asahi,system-fw-version"
  printf 'mBoot-20457.61.4\0' >"$tree/chosen/asahi,iboot1-version"
  before=$(<"$mode")
  if "$helper" --needed; then fail "J313 (27.x) on $release must be skipped without opt-in"; fi
  "$helper"
  [[ ! -s $root/calls && $(<"$mode") == "$before" ]] || fail "J313 (27.x) on $release must stay untouched without opt-in"
  touch "$settings/sep-deep-sleep"
  "$helper" --needed || fail "J313 (27.x) on $release opted in must run to select s2idle"
  "$helper" >"$work/log" 2>&1
  [[ ! -s $root/calls && $(<"$mode") == "s2idle" ]] || fail "J313 (27.x) on $release opted in must refuse in s2idle"
  grep -q 'needs linux-aurora 7.3.0-22 or newer' "$work/log" ||
    fail "J313 (27.x) on $release must report the opt-in row kernel requirement" "$(cat "$work/log")"
done
# A default row with no later opt-in row keeps its kernel refusal rather than
# falling through to "untested" or a catch-all not-yet row.
default_mac t8132-j604 26.6.2 7.3.0-21-1-ARCH
touch "$settings/sep-deep-sleep"
"$helper" >"$work/log" 2>&1
[[ ! -s $root/calls && $(<"$mode") == "s2idle" ]] && grep -q 'needs linux-aurora 7.3.0-22 or newer' "$work/log" ||
  fail 'shipped J604 on 7.3.0-21 must keep its kernel refusal' "$(cat "$work/log")"
default_mac t8112-j413 13.5 7.3.0-22-1-ARCH
touch "$settings/sep-deep-sleep"
"$default_helper" >"$work/log" 2>&1
[[ ! -s $root/calls && $(<"$mode") == '[s2idle] deep' ]] && grep -q 'needs linux-aurora 7.3.0-23 or newer' "$work/log" ||
  fail 'default J413 on 13.5 and 7.3.0-22 must keep its kernel refusal rather than hitting the catch-all not-yet row' "$(cat "$work/log")"
# After falling through to opt-in, a kernel-selected s2idle refusal on the
# opt-in row must not be overwritten by the deferred kernel error.
default_mac t8103-j313 13.5 7.3.0-23-1-ARCH
printf 'unknown\0' >"$tree/chosen/asahi,system-fw-version"
printf 'mBoot-20457.61.4\0' >"$tree/chosen/asahi,iboot1-version"
echo '[s2idle] deep' >"$mode"
touch "$settings/sep-deep-sleep"
"$helper" >"$work/log" 2>&1
[[ ! -s $root/calls && $(<"$mode") == '[s2idle] deep' ]] && grep -q 'suspend-to-idle is already selected' "$work/log" ||
  fail 'J313 (27.x) on 7.3.0-23 with kernel-selected s2idle must report s2idle refusal from the opt-in row' "$(cat "$work/log")"
default_mac t8103-j313 13.5 7.3.0-22-1-ARCH
printf 'mBoot-20457.61.4\0' >"$tree/chosen/asahi,iboot1-version"
touch "$settings/sep-deep-sleep"
"$opt_in_helper" >"$work/log" 2>&1 || fail 'opt-in helper must also fall through on J313 (27.x) and 7.3.0-22' "$(cat "$work/log")"
[[ $(<"$mode") == "deep" ]] || fail 'opt-in helper must restore deep on J313 (27.x) and 7.3.0-22' "$(cat "$work/log")"
# J313 on older, missing, unknown or malformed system firmware stays opt-in
# even on 7.3.0-24 (leaves light/unloaded without sep-deep-sleep, mic-only
# stays s2idle), and manual opt-in still enables deep sleep.
for old_case in '26.3|iBoot-13822.81.10' '26.4|mBoot-18000.161.10' '26.4|mBoot-18000.1.1' \
  '26.9|mBoot-20457.1.28' '26.9|mBoot-20457.1.9' '26.9|mBoot-20457.1' '26.9|mBoot-20456.99.99' \
  'missing|__MISSING__' 'unknown|unknown' 'empty|' \
  'bad-prefix|20457.1.29' 'bad-other|xBoot-20457.1.29' 'bad-tail|mBoot-20457.1.29-extra' \
  'bad-alpha|mBoot-20457.1.x' 'bad-dots|mBoot-20457..29' 'bad-empty-ver|mBoot-' \
  'bad-overflow|mBoot-99999999999999999999.1.1' 'bad-multi|__MULTI__'; do
  IFS='|' read -r label iboot_ver <<<"$old_case"
  default_mac t8103-j313 13.5 7.3.0-24-1-ARCH
  if [[ $iboot_ver == "__MULTI__" ]]; then
    printf 'mBoot-20457.1.29\0extra\0' >"$tree/chosen/asahi,iboot1-version"
  elif [[ $iboot_ver != "__MISSING__" ]]; then
    printf '%s\0' "$iboot_ver" >"$tree/chosen/asahi,iboot1-version"
  else
    rm -f "$tree/chosen/asahi,iboot1-version"
  fi
  printf '%s\0' "$label" >"$tree/chosen/asahi,system-fw-version"
  before=$(<"$mode")
  if "$helper" --needed; then fail "J313 ($label: $iboot_ver) must stay opt-in without sep-deep-sleep"; fi
  "$helper"
  [[ ! -s $root/calls && $(<"$mode") == "$before" && ! -e $root/run/omarchy-mac/sep-deep-by-default ]] ||
    fail "J313 ($label: $iboot_ver) must stay untouched without opt-in"
  # Microphone-only on pre-27.0 J313 loads SEP and keeps s2idle.
  touch "$settings/m1-microphone"
  echo held >"$root/diag/sleep"
  one_load "J313 mic-only ($label: $iboot_ver)"
  [[ $(<"$mode") == "s2idle" && ! -e $root/run/omarchy-mac/sep-deep-by-default ]] ||
    fail "J313 mic-only ($label: $iboot_ver) must stay in s2idle"
  # Manual opt-in still works on older or unreadable system firmware.
  default_mac t8103-j313 13.5 7.3.0-22-1-ARCH
  if [[ $iboot_ver == "__MULTI__" ]]; then
    printf 'mBoot-20457.1.29\0extra\0' >"$tree/chosen/asahi,iboot1-version"
  elif [[ $iboot_ver != "__MISSING__" ]]; then
    printf '%s\0' "$iboot_ver" >"$tree/chosen/asahi,iboot1-version"
  else
    rm -f "$tree/chosen/asahi,iboot1-version"
  fi
  touch "$settings/sep-deep-sleep"
  one_load "J313 opted in ($label: $iboot_ver)"
  [[ $(<"$mode") == "deep" && ! -e $root/run/omarchy-mac/sep-deep-by-default ]] ||
    fail "J313 manual opt-in ($label: $iboot_ver) must still sleep deeply"
done
# Qualifying J313 with m1-microphone keeps default deep sleep, uses s2idle
# with no-deep-sleep, and fails in s2idle on a conflicting loader; pure
# default leaves deep alone.
default_mac t8103-j313 13.5 7.3.0-24-1-ARCH
printf 'mBoot-20457.41.3\0' >"$tree/chosen/asahi,iboot1-version"
touch "$settings/m1-microphone"
one_load 't8103-j313 with m1-microphone as shipped'
[[ $(<"$mode") == "deep" && -e $root/run/omarchy-mac/sep-deep-by-default ]] ||
  fail 'J313 with m1-microphone on 7.3.0-24 (27.0+) must keep default deep sleep'
default_mac t8103-j313 13.5 7.3.0-24-1-ARCH
printf 'mBoot-20457.41.3\0' >"$tree/chosen/asahi,iboot1-version"
touch "$settings/m1-microphone" "$settings/no-deep-sleep"
echo held >"$root/diag/sleep"
one_load 't8103-j313 with m1-microphone and no-deep-sleep as shipped'
[[ $(<"$mode") == "s2idle" && ! -e $root/run/omarchy-mac/sep-deep-by-default ]] ||
  fail 'J313 with no-deep-sleep must keep s2idle while starting the microphone'
default_mac t8103-j313 13.5 7.3.0-24-1-ARCH
printf 'mBoot-20457.41.3\0' >"$tree/chosen/asahi,iboot1-version"
touch "$settings/m1-microphone"
echo 'options apple_sep trusted_keys=1' >"$root/config"
if "$helper" >"$work/log" 2>&1; then
  fail 'J313 (27.0+, 7.3.0-24) with m1-microphone must fail on a conflicting loader'
fi
[[ $(<"$mode") == "s2idle" && ! -s $root/calls ]] ||
  fail 'J313 (27.0+, 7.3.0-24) with m1-microphone must leave s2idle on a conflicting loader'
default_mac t8103-j313 13.5 7.3.0-24-1-ARCH
printf 'mBoot-20457.41.3\0' >"$tree/chosen/asahi,iboot1-version"
echo 'options apple_sep trusted_keys=1' >"$root/config"
"$helper" >"$work/log" 2>&1 || fail 'pure default J313 (27.0+, 7.3.0-24) must exit 0 on a conflicting loader' "$(cat "$work/log")"
[[ $(<"$mode") == "deep" && ! -s $root/calls ]] ||
  fail 'pure default J313 (27.0+, 7.3.0-24) must leave deep alone on a conflicting loader' "$(<"$mode")"
# Non-qualifying J313 (older firmware or kernel) with only m1-microphone is
# microphone-only: custom apple_sep config fails without changing mem_sleep,
# while a preloaded driver fails and pins s2idle.
default_mac t8103-j313 13.5 7.3.0-24-1-ARCH
printf 'iBoot-13822.81.10\0' >"$tree/chosen/asahi,iboot1-version"
touch "$settings/m1-microphone"
echo 'options apple_sep trusted_keys=1' >"$root/config"
if "$helper" >"$work/log" 2>&1; then
  fail 'J313 (26.3) mic-only must fail on custom apple_sep settings'
fi
[[ $(<"$mode") == 's2idle [deep]' && ! -s $root/calls ]] ||
  fail 'J313 (26.3) mic-only custom apple_sep conflict must leave mem_sleep untouched' "$(<"$mode")"
default_mac t8103-j313 13.5 7.3.0-24-1-ARCH
printf 'iBoot-13822.81.10\0' >"$tree/chosen/asahi,iboot1-version"
touch "$settings/m1-microphone"
mkdir -p "$module"
if "$helper" >"$work/log" 2>&1; then
  fail 'J313 (26.3) mic-only must fail on a preloaded driver'
fi
[[ $(<"$mode") == "s2idle" && ! -s $root/calls ]] ||
  fail 'J313 (26.3) mic-only preloaded driver must leave s2idle selected' "$(<"$mode")"
default_mac t8103-j313 13.5 7.3.0-21-1-ARCH
printf 'mBoot-20457.41.3\0' >"$tree/chosen/asahi,iboot1-version"
touch "$settings/m1-microphone"
echo 'options apple_sep trusted_keys=1' >"$root/config"
if "$helper" >"$work/log" 2>&1; then
  fail 'J313 (27.2, old kernel) mic-only must fail on custom apple_sep settings'
fi
[[ $(<"$mode") == 's2idle [deep]' && ! -s $root/calls ]] ||
  fail 'J313 (27.2, old kernel) mic-only custom apple_sep conflict must leave mem_sleep untouched' "$(<"$mode")"
mac t8103-j293 13.5 7.3.0-22-1-ARCH
one_load 't8103-j293 opted in as shipped'
[[ $(<"$mode") == "deep" ]] || fail 't8103-j293 opted in on 7.3.0-22 must sleep deeply'
# J815 as shipped: allowed as opt-in on 7.3.0-22/7.3.0-23 and default from
# 7.3.0-24 (m5_air_default_kernel) ONLY when the live device tree carries
# apple,charger-lost-in-deep-sleep on its MagSafe port (hpm5). Without that
# property (or with it only on a USB-C port), 7.3.0-24 falls through to opt-in.
m5_air_default_kernel=$(sed -n 's/^m5_air_default_kernel=//p' "$shipped_helper")
[[ $m5_air_default_kernel == "7.3.0-24" ]] ||
  fail 'shipped helper must set m5_air_default_kernel=7.3.0-24' "$m5_air_default_kernel"
default_mac t8142-j815 27.2 7.3.0-24-1-ARCH
magsafe_node t8142 magsafe
one_load 't8142-j815 on 27.2/7.3.0-24 with MagSafe property as shipped'
[[ $(<"$mode") == "deep" && -e $root/run/omarchy-mac/sep-deep-by-default ]] &&
  grep -q 'Unplug external displays before this Mac sleeps: its deep sleep has been tested only with the built-in one\.' "$work/log" ||
  fail 'J815 default start on 7.3.0-24 with MagSafe property must select deep and log built-in-display advice' "$(cat "$work/log")"
# Without the property, with it only on a USB-C port, with no MagSafe port at
# all, or with a disabled MagSafe port carrying it: 7.3.0-24 falls through to opt-in.
for dt_state in none usbc-only no-magsafe disabled-magsafe; do
  default_mac t8142-j815 27.2 7.3.0-24-1-ARCH
  magsafe_node t8142 "$dt_state"
  if "$helper" --needed; then fail "J815 on 7.3.0-24 without MagSafe property ($dt_state) must stay opt-in"; fi
  "$helper" >"$work/log" 2>&1 || fail "J815 on 7.3.0-24 ($dt_state) without opt-in must exit cleanly" "$(cat "$work/log")"
  [[ ! -s $root/calls && $(<"$mode") == 's2idle [deep]' ]] ||
    fail "J815 on 7.3.0-24 ($dt_state) without opt-in must leave sleep untouched"
  [[ $("$helper" --status) == $'off\tnot-chosen\tno\t'*'the device tree this Mac started with lacks the MagSafe charger fix'* ]] ||
    fail "J815 status on 7.3.0-24 ($dt_state) must explain missing MagSafe fix" "$("$helper" --status)"
  mac t8142-j815 27.2 7.3.0-24-1-ARCH
  magsafe_node t8142 "$dt_state"
  one_load "t8142-j815 opted in on 27.2/7.3.0-24 ($dt_state) as shipped"
  [[ $(<"$mode") == "deep" && ! -e $root/run/omarchy-mac/sep-deep-by-default ]] ||
    fail "J815 opted in on 27.2/7.3.0-24 ($dt_state) must sleep deeply as opt-in"
done
# Off always wins on 7.3.0-24 with the property, Touch ID off or on.
default_mac t8142-j815 27.2 7.3.0-24-1-ARCH
magsafe_node t8142 magsafe
touch "$settings/no-deep-sleep"
"$helper" >"$work/log" 2>&1 || fail 'J815 with no-deep-sleep on 7.3.0-24 must exit cleanly' "$(cat "$work/log")"
[[ ! -s $root/calls && $(<"$mode") == "s2idle" ]] || fail 'J815 no-deep-sleep must win over 7.3.0-24 default'
touchid_mac t8142-j815 27.2 7.3.0-24-1-ARCH
magsafe_node t8142 magsafe
if "$helper" --needed; then fail 'J815 with Touch ID on 7.3.0-24 with MagSafe property must stay untouched'; fi
"$helper" >"$work/log" 2>&1 || fail 'J815 with Touch ID on 7.3.0-24 with MagSafe property must exit cleanly' "$(cat "$work/log")"
[[ ! -s $root/calls && $(<"$mode") == "s2idle [deep]" ]] || fail 'J815 with Touch ID on 7.3.0-24 with MagSafe property must keep deep'
touch "$settings/no-deep-sleep"
"$helper" >"$work/log" 2>&1 || fail 'J815 with Touch ID and no-deep-sleep on 7.3.0-24 must exit cleanly' "$(cat "$work/log")"
[[ ! -s $root/calls && $(<"$mode") == "s2idle" ]] || fail 'J815 no-deep-sleep must win with Touch ID on 7.3.0-24'
# Older kernels (7.3.0-22, 7.3.0-23, 7.3.0-23-143) stay opt-in even WITH the property.
for opt_kr in 7.3.0-22-1-ARCH 7.3.0-23-1-ARCH 7.3.0-23-143-ARCH; do
  for dt_state in none magsafe; do
    for boot_mode in 's2idle [deep]' '[s2idle] deep'; do
      default_mac t8142-j815 27.2 "$opt_kr"
      magsafe_node t8142 "$dt_state"
      echo "$boot_mode" >"$mode"
      if "$helper" --needed; then fail "J815 on 27.2/$opt_kr ($dt_state) without opt-in must stay idle"; fi
      "$helper" >"$work/log" 2>&1 || fail "J815 on 27.2/$opt_kr ($dt_state) without opt-in must exit cleanly" "$(cat "$work/log")"
      [[ ! -s $root/calls && $(<"$mode") == "$boot_mode" ]] || fail "J815 on 27.2/$opt_kr ($dt_state) without opt-in must leave $boot_mode untouched"
    done
    mac t8142-j815 27.2 "$opt_kr"
    magsafe_node t8142 "$dt_state"
    one_load "t8142-j815 opted in on 27.2/$opt_kr ($dt_state) as shipped"
    [[ $(<"$mode") == "deep" && ! -e $root/run/omarchy-mac/sep-deep-by-default ]] ||
      fail "J815 opted in on 27.2/$opt_kr ($dt_state) must sleep deeply as opt-in"
  done
done
for skip in '27.2 7.3.0-21-1-ARCH' '26.6.2 7.3.0-24-1-ARCH'; do
  read -r fw kr <<<"$skip"
  for boot_mode in 's2idle [deep]' '[s2idle] deep'; do
    default_mac t8142-j815 "$fw" "$kr"
    magsafe_node t8142 magsafe
    echo "$boot_mode" >"$mode"
    if "$helper" --needed; then fail "J815 on $fw/$kr ($boot_mode) must be skipped"; fi
    "$helper" >"$work/log" 2>&1 || fail "J815 on $fw/$kr ($boot_mode) must exit cleanly" "$(cat "$work/log")"
    [[ ! -s $root/calls && $(<"$mode") == "$boot_mode" ]] || fail "J815 on $fw/$kr must leave $boot_mode untouched"
  done
done
mac t8142-j815 27.2 7.3.0-21-1-ARCH
magsafe_node t8142 magsafe
if loads 't8142-j815 on 7.3.0-21 as shipped'; then fail 'J815 on 7.3.0-21 must refuse'; fi
grep -q 'needs linux-aurora 7.3.0-22 or newer' "$work/log" ||
  fail 'J815 on 7.3.0-21 must report the 7.3.0-22 opt-in floor' "$(cat "$work/log")"
pass 'J815 is opt-in on 7.3.0-22/7.3.0-23 and turns default from 7.3.0-24 only with MagSafe property, and off wins'
# J616c and J614c as shipped: default on 27.2 from 7.3.0-24 (opt-in below 24),
# while 26.6.2 stays opt-in on 7.3.0-24 too; off wins with Touch ID on or off.
for m4max in t6041-j616c t6041-j614c; do
  default_mac "$m4max" 27.2 7.3.0-24-1-ARCH
  one_load "$m4max on 27.2/7.3.0-24 as shipped"
  [[ $(<"$mode") == "deep" && -e $root/run/omarchy-mac/sep-deep-by-default ]] ||
    fail "$m4max on 27.2/7.3.0-24 must sleep deeply by default"
  default_mac "$m4max" 27.2 7.3.0-24-1-ARCH
  touch "$settings/no-deep-sleep"
  "$helper" >"$work/log" 2>&1 || fail "$m4max off switch on 27.2/7.3.0-24 must exit cleanly" "$(cat "$work/log")"
  [[ ! -s $root/calls && $(<"$mode") == "s2idle" ]] || fail "off switch must win on $m4max default"
  touchid_mac "$m4max" 27.2 7.3.0-24-1-ARCH
  if "$helper" --needed; then fail "$m4max with Touch ID on 27.2/7.3.0-24 needs no sleep change"; fi
  touch "$settings/no-deep-sleep"
  "$helper" >"$work/log" 2>&1 || fail "$m4max off switch with Touch ID must exit cleanly" "$(cat "$work/log")"
  [[ ! -s $root/calls && $(<"$mode") == "s2idle" ]] || fail "off switch must win on $m4max with Touch ID"
  for opt_kr in 7.3.0-22-1-ARCH 7.3.0-23-143-ARCH; do
    default_mac "$m4max" 27.2 "$opt_kr"
    if "$helper" --needed; then fail "$m4max on 27.2/$opt_kr without opt-in must stay opt-in"; fi
    mac "$m4max" 27.2 "$opt_kr"
    one_load "$m4max opted in on 27.2/$opt_kr as shipped"
    [[ $(<"$mode") == "deep" && ! -e $root/run/omarchy-mac/sep-deep-by-default ]] ||
      fail "$m4max opted in on 27.2/$opt_kr must sleep deeply as opt-in"
  done
  default_mac "$m4max" 26.6.2 7.3.0-24-1-ARCH
  if "$helper" --needed; then fail "$m4max on 26.6.2/7.3.0-24 without opt-in must stay opt-in"; fi
  mac "$m4max" 26.6.2 7.3.0-24-1-ARCH
  one_load "$m4max opted in on 26.6.2/7.3.0-24 as shipped"
  [[ $(<"$mode") == "deep" && ! -e $root/run/omarchy-mac/sep-deep-by-default ]] ||
    fail "$m4max opted in on 26.6.2/7.3.0-24 must stay opt-in"
  mac "$m4max" 27.2 7.3.0-21-1-ARCH
  if loads "$m4max on 27.2/7.3.0-21 as shipped"; then fail "$m4max on 27.2/7.3.0-21 must refuse"; fi
  grep -q 'needs linux-aurora 7.3.0-22 or newer' "$work/log" ||
    fail "$m4max on 27.2/7.3.0-21 must report the 7.3.0-22 opt-in floor" "$(cat "$work/log")"
done
pass 'J616c and J614c default on 27.2 from 7.3.0-24 while 26.6.2 and older kernels stay opt-in, and off wins'
# J415 stays opt-in on 7.3.0-23 and turns default from 7.3.0-24 only with
# apple,charger-lost-in-deep-sleep on its MagSafe port (hpm5).
j415_default_kernel=$(sed -n 's/^j415_default_kernel=//p' "$shipped_helper")
[[ $j415_default_kernel == "7.3.0-24" ]] ||
  fail 'shipped helper must set j415_default_kernel=7.3.0-24' "$j415_default_kernel"
default_mac t8112-j415 13.5 7.3.0-24-1-ARCH
magsafe_node t8112 magsafe
echo '[s2idle] deep' >"$mode"
one_load 't8112-j415 on 7.3.0-24 with MagSafe property as shipped'
[[ $(<"$mode") == "deep" && -e $root/run/omarchy-mac/sep-deep-by-default ]] ||
  fail 'J415 on 7.3.0-24 with MagSafe property must sleep deeply by default'
for dt_state in none usbc-only; do
  default_mac t8112-j415 13.5 7.3.0-24-1-ARCH
  magsafe_node t8112 "$dt_state"
  echo '[s2idle] deep' >"$mode"
  if "$helper" --needed; then fail "J415 on 7.3.0-24 without MagSafe property ($dt_state) must stay opt-in"; fi
  "$helper" >"$work/log" 2>&1 || fail "J415 on 7.3.0-24 ($dt_state) without opt-in must exit cleanly" "$(cat "$work/log")"
  [[ ! -s $root/calls && $(<"$mode") == '[s2idle] deep' ]] ||
    fail "J415 on 7.3.0-24 ($dt_state) without opt-in must leave sleep untouched"
  [[ $("$helper" --status) == $'off\tnot-chosen\tno\t'*'the device tree this Mac started with lacks the MagSafe charger fix'* ]] ||
    fail "J415 status on 7.3.0-24 ($dt_state) must explain missing MagSafe fix" "$("$helper" --status)"
  mac t8112-j415 13.5 7.3.0-24-1-ARCH
  magsafe_node t8112 "$dt_state"
  echo '[s2idle] deep' >"$mode"
  one_load "t8112-j415 opted in on 7.3.0-24 ($dt_state) as shipped"
  [[ $(<"$mode") == "deep" && ! -e $root/run/omarchy-mac/sep-deep-by-default ]] ||
    fail "J415 opted in on 7.3.0-24 ($dt_state) must sleep deeply as opt-in"
  touchid_mac t8112-j415 13.5 7.3.0-24-1-ARCH
  magsafe_node t8112 "$dt_state"
  echo '[s2idle] deep' >"$mode"
  if "$helper" --needed; then fail "J415 with Touch ID on 7.3.0-24 ($dt_state) without opt-in must stay idle in s2idle"; fi
  echo 's2idle [deep]' >"$mode"
  "$helper" >"$work/log" 2>&1 || fail "J415 with Touch ID on 7.3.0-24 ($dt_state) without opt-in must exit cleanly" "$(cat "$work/log")"
  [[ ! -s $root/calls && $(<"$mode") == "s2idle" ]] || fail "J415 with Touch ID on 7.3.0-24 ($dt_state) without opt-in must hold s2idle"
done
default_mac t8112-j415 13.5 7.3.0-24-1-ARCH
magsafe_node t8112 magsafe
touch "$settings/no-deep-sleep"
echo 's2idle [deep]' >"$mode"
"$helper" >"$work/log" 2>&1 || fail 'J415 off switch must exit cleanly' "$(cat "$work/log")"
[[ ! -s $root/calls && $(<"$mode") == "s2idle" ]] || fail 'off switch must win on J415 default'
touchid_mac t8112-j415 13.5 7.3.0-24-1-ARCH
magsafe_node t8112 magsafe
echo '[s2idle] deep' >"$mode"
"$helper" --needed && "$helper" >"$work/log" 2>&1 || fail 'J415 with Touch ID on 7.3.0-24 with MagSafe property must select deep' "$(cat "$work/log")"
[[ ! -s $root/calls && $(<"$mode") == "deep" ]] || fail 'J415 with Touch ID on 7.3.0-24 with MagSafe property must select deep without loading'
touchid_mac t8112-j415 13.5 7.3.0-24-1-ARCH
magsafe_node t8112 magsafe
touch "$settings/no-deep-sleep"
echo 's2idle [deep]' >"$mode"
"$helper" >"$work/log" 2>&1 || fail 'J415 off switch with Touch ID must exit cleanly' "$(cat "$work/log")"
[[ ! -s $root/calls && $(<"$mode") == "s2idle" ]] || fail 'off switch must win on J415 with Touch ID'
for opt_kr in 7.3.0-23-1-ARCH 7.3.0-23-143-ARCH; do
  for dt_state in magsafe none; do
    default_mac t8112-j415 13.5 "$opt_kr"
    magsafe_node t8112 "$dt_state"
    echo '[s2idle] deep' >"$mode"
    if "$helper" --needed; then fail "J415 on $opt_kr ($dt_state) without opt-in must stay opt-in"; fi
    "$helper" >"$work/log" 2>&1 || fail "J415 on $opt_kr ($dt_state) without opt-in must exit cleanly" "$(cat "$work/log")"
    [[ ! -s $root/calls && $(<"$mode") == '[s2idle] deep' ]] || fail "J415 on $opt_kr ($dt_state) without opt-in must leave sleep untouched"
    mac t8112-j415 13.5 "$opt_kr"
    magsafe_node t8112 "$dt_state"
    echo '[s2idle] deep' >"$mode"
    one_load "t8112-j415 opted in on $opt_kr ($dt_state) as shipped"
    [[ $(<"$mode") == "deep" && ! -e $root/run/omarchy-mac/sep-deep-by-default ]] ||
      fail "J415 opted in on $opt_kr ($dt_state) must sleep deeply as opt-in"
    touchid_mac t8112-j415 13.5 "$opt_kr"
    magsafe_node t8112 "$dt_state"
    echo '[s2idle] deep' >"$mode"
    if "$helper" --needed; then fail "J415 with Touch ID on $opt_kr ($dt_state) without opt-in must stay idle in s2idle"; fi
    echo 's2idle [deep]' >"$mode"
    "$helper" >"$work/log" 2>&1 || fail "J415 with Touch ID on $opt_kr ($dt_state) without opt-in must exit cleanly" "$(cat "$work/log")"
    [[ ! -s $root/calls && $(<"$mode") == "s2idle" ]] || fail "J415 with Touch ID on $opt_kr ($dt_state) without opt-in must hold s2idle"
  done
done
default_mac t8112-j415 27.2 7.3.0-24-1-ARCH
magsafe_node t8112 magsafe
echo 's2idle [deep]' >"$mode"
if "$helper" --needed; then fail 'J415 on 27.2/7.3.0-24 without opt-in must stay idle'; fi
"$helper"
[[ ! -s $root/calls && $(<"$mode") == 's2idle [deep]' ]] || fail 'J415 on 27.2/7.3.0-24 without opt-in must stay untouched'
mac t8112-j415 27.2 7.3.0-24-1-ARCH
magsafe_node t8112 magsafe
if loads 't8112-j415 on 27.2/7.3.0-24 as shipped'; then fail 'J415 on 27.2/7.3.0-24 with opt-in must refuse'; fi
grep -q 'read-only enclave has not been tested' "$work/log" ||
  fail 'J415 on 27.2/7.3.0-24 must report untested firmware' "$(cat "$work/log")"
mac t8112-j415 13.5 7.3.0-22-1-ARCH
magsafe_node t8112 magsafe
if loads 't8112-j415 on 7.3.0-22 as shipped'; then fail 'J415 on 7.3.0-22 must refuse'; fi
grep -q 'needs linux-aurora 7.3.0-23 or newer' "$work/log" ||
  fail 'J415 on 7.3.0-22 must report the 7.3.0-23 opt-in floor' "$(cat "$work/log")"
pass 'J415 stays opt-in on 7.3.0-23 and turns default from 7.3.0-24 only with MagSafe property, and off wins'
default_mac t6020-j416s 13.5 7.3.0-23-1-ARCH
one_load 't6020-j416s on 7.3.0-23 as shipped'
[[ $(<"$mode") == "deep" && -e $root/run/omarchy-mac/sep-deep-by-default ]] ||
  fail 'J416s on 7.3.0-23 must sleep deeply by default'
pass 'as shipped, only the default Macs sleep deeply by default'

# J713 and J715 as shipped: stay opt-in on 7.3.0-22/7.3.0-23 and turn default
# from 7.3.0-24 on 26.6.2; off switch wins with Touch ID on or off.
for m4air in t8132-j713 t8132-j715; do
  default_mac "$m4air" 26.6.2 7.3.0-24-1-ARCH
  one_load "$m4air on 26.6.2/7.3.0-24 as shipped"
  [[ $(<"$mode") == "deep" && -e $root/run/omarchy-mac/sep-deep-by-default ]] ||
    fail "$m4air on 26.6.2/7.3.0-24 must sleep deeply by default"
  default_mac "$m4air" 26.6.2 7.3.0-24-1-ARCH
  touch "$settings/no-deep-sleep"
  "$helper" >"$work/log" 2>&1 || fail "$m4air off switch on 7.3.0-24 must exit cleanly" "$(cat "$work/log")"
  [[ ! -s $root/calls && $(<"$mode") == "s2idle" ]] || fail "off switch must win on $m4air default"
  touchid_mac "$m4air" 26.6.2 7.3.0-24-1-ARCH
  if "$helper" --needed; then fail "$m4air with Touch ID on 7.3.0-24 needs no sleep change"; fi
  touch "$settings/no-deep-sleep"
  "$helper" >"$work/log" 2>&1 || fail "$m4air off switch with Touch ID must exit cleanly" "$(cat "$work/log")"
  [[ ! -s $root/calls && $(<"$mode") == "s2idle" ]] || fail "off switch must win on $m4air with Touch ID"
  for opt_kr in 7.3.0-22-1-ARCH 7.3.0-23-143-ARCH; do
    default_mac "$m4air" 26.6.2 "$opt_kr"
    if "$helper" --needed; then fail "$m4air on $opt_kr without opt-in must stay opt-in"; fi
    "$helper" >"$work/log" 2>&1 || fail "$m4air on $opt_kr without opt-in must exit cleanly" "$(cat "$work/log")"
    [[ ! -s $root/calls && $(<"$mode") == 's2idle [deep]' ]] || fail "$m4air on $opt_kr without opt-in must leave sleep untouched"
    mac "$m4air" 26.6.2 "$opt_kr"
    one_load "$m4air opted in on $opt_kr as shipped"
    [[ $(<"$mode") == "deep" && ! -e $root/run/omarchy-mac/sep-deep-by-default ]] ||
      fail "$m4air opted in on $opt_kr must sleep deeply as opt-in"
  done
  mac "$m4air" 26.6.2 7.3.0-21-1-ARCH
  if loads "$m4air on 7.3.0-21 as shipped"; then fail "$m4air on 7.3.0-21 must refuse"; fi
  grep -q 'needs linux-aurora 7.3.0-22 or newer' "$work/log" ||
    fail "$m4air on 7.3.0-21 must report the 7.3.0-22 opt-in floor" "$(cat "$work/log")"
  default_mac "$m4air" 27.2 7.3.0-24-1-ARCH
  if "$helper" --needed; then fail "$m4air on 27.2/7.3.0-24 without opt-in must stay opt-in"; fi
  "$helper" >"$work/log" 2>&1 || fail "$m4air on 27.2/7.3.0-24 without opt-in must exit cleanly" "$(cat "$work/log")"
  [[ ! -s $root/calls && $(<"$mode") == 's2idle [deep]' ]] || fail "$m4air on 27.2/7.3.0-24 without opt-in must leave sleep untouched"
  mac "$m4air" 27.2 7.3.0-24-1-ARCH
  one_load "$m4air opted in on 27.2/7.3.0-24 as shipped"
  [[ $(<"$mode") == "deep" && ! -e $root/run/omarchy-mac/sep-deep-by-default ]] ||
    fail "$m4air opted in on 27.2/7.3.0-24 must sleep deeply as opt-in"
  mac "$m4air" 27.2 7.3.0-23-1-ARCH
  if loads "$m4air on 27.2/7.3.0-23 as shipped"; then fail "$m4air on 27.2/7.3.0-23 must refuse"; fi
  grep -q 'needs linux-aurora 7.3.0-24 or newer' "$work/log" ||
    fail "$m4air on 27.2/7.3.0-23 must report the 7.3.0-24 floor" "$(cat "$work/log")"
done
pass 'J713 and J715 default from 7.3.0-24 on 26.6.2 and allow opt-in from 7.3.0-24 on 27.2, and off wins'

# J604 as shipped on 27.2: default from 7.3.0-24, refused on 7.3.0-23, and off wins.
default_mac t8132-j604 27.2 7.3.0-24-1-ARCH
one_load 't8132-j604 on 27.2/7.3.0-24 as shipped'
[[ $(<"$mode") == "deep" && -e $root/run/omarchy-mac/sep-deep-by-default ]] ||
  fail 'J604 on 27.2/7.3.0-24 must sleep deeply by default'
default_mac t8132-j604 27.2 7.3.0-24-1-ARCH
touch "$settings/no-deep-sleep"
"$helper" >"$work/log" 2>&1 || fail 'J604 off switch on 27.2/7.3.0-24 must exit cleanly' "$(cat "$work/log")"
[[ ! -s $root/calls && $(<"$mode") == "s2idle" ]] || fail 'off switch must win on J604 27.2 default'
touchid_mac t8132-j604 27.2 7.3.0-24-1-ARCH
if "$helper" --needed; then fail 'J604 with Touch ID on 27.2/7.3.0-24 needs no sleep change'; fi
touch "$settings/no-deep-sleep"
"$helper" >"$work/log" 2>&1 || fail 'J604 off switch with Touch ID on 27.2 must exit cleanly' "$(cat "$work/log")"
[[ ! -s $root/calls && $(<"$mode") == "s2idle" ]] || fail 'off switch must win on J604 27.2 with Touch ID'
mac t8132-j604 27.2 7.3.0-23-1-ARCH
if loads 't8132-j604 on 27.2/7.3.0-23 as shipped'; then fail 'J604 on 27.2/7.3.0-23 must refuse'; fi
grep -q 'needs linux-aurora 7.3.0-24 or newer' "$work/log" ||
  fail 'J604 on 27.2/7.3.0-23 must report the 7.3.0-24 floor' "$(cat "$work/log")"
pass 'J604 defaults to deep sleep on 27.2 from 7.3.0-24, refuses 7.3.0-23, and off wins'

# J514c as shipped on 27.2: opt-in from 7.3.0-24 once deep is offered, skipped
# when the kernel DTB does not offer deep, refused on 7.3.0-23, and off wins.
default_mac t6031-j514c 27.2 7.3.0-24-1-ARCH
if "$helper" --needed; then fail 'J514c on 27.2/7.3.0-24 without opt-in must stay opt-in'; fi
"$helper" >"$work/log" 2>&1 || fail 'J514c on 27.2/7.3.0-24 without opt-in must exit cleanly' "$(cat "$work/log")"
[[ ! -s $root/calls && $(<"$mode") == 's2idle [deep]' ]] || fail 'J514c on 27.2/7.3.0-24 without opt-in must leave sleep untouched'
mac t6031-j514c 27.2 7.3.0-24-1-ARCH
one_load 't6031-j514c opted in on 27.2/7.3.0-24 as shipped'
[[ $(<"$mode") == "deep" && ! -e $root/run/omarchy-mac/sep-deep-by-default ]] &&
  grep -q '^Unplug external displays before this Mac sleeps: its deep sleep has been tested only with the built-in one\.$' "$work/log" ||
  fail 'J514c opted in on 27.2/7.3.0-24 must sleep deeply as opt-in and log display advice' "$(cat "$work/log")"
mac t6031-j514c 27.2 7.3.0-24-1-ARCH
echo '[s2idle]' >"$mode"
"$helper" >"$work/log" 2>&1 || fail 'J514c without deep in mem_sleep must exit cleanly' "$(cat "$work/log")"
[[ ! -s $root/calls && $(<"$mode") == '[s2idle]' ]] ||
  fail 'J514c on 27.2/7.3.0-24 without deep in mem_sleep must stay in s2idle without waiting'
grep -q 'this kernel does not offer deep sleep here' "$work/log" ||
  fail 'J514c without deep in mem_sleep must explain why' "$(cat "$work/log")"
mac t6031-j514c 27.2 7.3.0-24-1-ARCH
touch "$settings/no-deep-sleep"
"$helper" >"$work/log" 2>&1 || fail 'J514c off switch on 27.2/7.3.0-24 must exit cleanly' "$(cat "$work/log")"
[[ ! -s $root/calls && $(<"$mode") == "s2idle" ]] || fail 'off switch must win on J514c opt-in'
touchid_mac t6031-j514c 27.2 7.3.0-24-1-ARCH
if "$helper" --needed; then fail 'J514c with Touch ID on 27.2/7.3.0-24 needs no sleep change'; fi
touch "$settings/sep-deep-sleep"
"$helper" --needed || fail 'J514c with Touch ID and sep-deep-sleep must run to log display advice'
"$helper" >"$work/log" 2>&1 || fail 'J514c with Touch ID and sep-deep-sleep must exit cleanly' "$(cat "$work/log")"
[[ ! -s $root/calls && $(<"$mode") == 's2idle [deep]' ]] &&
  grep -q '^Unplug external displays before this Mac sleeps' "$work/log" ||
  fail 'J514c with Touch ID and sep-deep-sleep must log display advice only' "$(cat "$work/log")"
rm -f "$settings/sep-deep-sleep"
touch "$settings/no-deep-sleep"
"$helper" >"$work/log" 2>&1 || fail 'J514c off switch with Touch ID on 27.2 must exit cleanly' "$(cat "$work/log")"
[[ ! -s $root/calls && $(<"$mode") == "s2idle" ]] || fail 'off switch must win on J514c 27.2 with Touch ID'
mac t6031-j514c 27.2 7.3.0-23-1-ARCH
if loads 't6031-j514c on 27.2/7.3.0-23 as shipped'; then fail 'J514c on 27.2/7.3.0-23 must refuse'; fi
grep -q 'needs linux-aurora 7.3.0-24 or newer' "$work/log" ||
  fail 'J514c on 27.2/7.3.0-23 must report the 7.3.0-24 floor' "$(cat "$work/log")"
pass 'J514c allows opt-in deep sleep on 27.2 from 7.3.0-24 when offered, refuses 7.3.0-23, and off wins'

# J514s as shipped on 27.2: opt-in from 7.3.0-24 once deep is offered,
# refused without deep, on 7.3.0-23 and on other firmware, and off wins.
default_mac t6030-j514s 27.2 7.3.0-24-1-ARCH
if "$helper" --needed; then fail 'J514s on 27.2/7.3.0-24 without opt-in must stay opt-in'; fi
"$helper" >"$work/log" 2>&1 || fail 'J514s on 27.2/7.3.0-24 without opt-in must exit cleanly' "$(cat "$work/log")"
[[ ! -s $root/calls && $(<"$mode") == 's2idle [deep]' ]] || fail 'J514s on 27.2/7.3.0-24 without opt-in must leave sleep untouched'
mac t6030-j514s 27.2 7.3.0-24-1-ARCH
one_load 't6030-j514s opted in on 27.2/7.3.0-24 as shipped'
[[ $(<"$mode") == "deep" && ! -e $root/run/omarchy-mac/sep-deep-by-default ]] &&
  grep -q '^Unplug external displays before this Mac sleeps: its deep sleep has been tested only with the built-in one\.$' "$work/log" ||
  fail 'J514s opted in on 27.2/7.3.0-24 must sleep deeply as opt-in and log display advice' "$(cat "$work/log")"
mac t6030-j514s 27.2 7.3.0-24-1-ARCH
echo '[s2idle]' >"$mode"
"$helper" >"$work/log" 2>&1 || fail 'J514s without deep in mem_sleep must exit cleanly' "$(cat "$work/log")"
[[ ! -s $root/calls && $(<"$mode") == '[s2idle]' ]] ||
  fail 'J514s on 27.2/7.3.0-24 without deep in mem_sleep must stay in s2idle without waiting'
grep -q 'this kernel does not offer deep sleep here' "$work/log" ||
  fail 'J514s without deep in mem_sleep must explain why' "$(cat "$work/log")"
mac t6030-j514s 27.2 7.3.0-24-1-ARCH
touch "$settings/no-deep-sleep"
"$helper" >"$work/log" 2>&1 || fail 'J514s off switch on 27.2/7.3.0-24 must exit cleanly' "$(cat "$work/log")"
[[ ! -s $root/calls && $(<"$mode") == "s2idle" ]] || fail 'off switch must win on J514s opt-in'
touchid_mac t6030-j514s 27.2 7.3.0-24-1-ARCH
touch "$settings/sep-deep-sleep"
"$helper" --needed || fail 'J514s with Touch ID and sep-deep-sleep must run to log display advice'
"$helper" >"$work/log" 2>&1 || fail 'J514s with Touch ID and sep-deep-sleep must exit cleanly' "$(cat "$work/log")"
[[ ! -s $root/calls && $(<"$mode") == 's2idle [deep]' ]] &&
  grep -q '^Unplug external displays before this Mac sleeps' "$work/log" ||
  fail 'J514s with Touch ID and sep-deep-sleep must log display advice only' "$(cat "$work/log")"
rm -f "$settings/sep-deep-sleep"
touch "$settings/no-deep-sleep"
"$helper" >"$work/log" 2>&1 || fail 'J514s off switch with Touch ID on 27.2 must exit cleanly' "$(cat "$work/log")"
[[ ! -s $root/calls && $(<"$mode") == "s2idle" ]] || fail 'off switch must win on J514s 27.2 with Touch ID'
mac t6030-j514s 27.2 7.3.0-23-1-ARCH
if loads 't6030-j514s on 27.2/7.3.0-23 as shipped'; then fail 'J514s on 27.2/7.3.0-23 must refuse'; fi
grep -q 'needs linux-aurora 7.3.0-24 or newer' "$work/log" ||
  fail 'J514s on 27.2/7.3.0-23 must report the 7.3.0-24 floor' "$(cat "$work/log")"
mac t6030-j514s 26.6.2 7.3.0-24-1-ARCH
if loads 't6030-j514s on 26.6.2/7.3.0-24 as shipped'; then fail 'J514s on 26.6.2 must refuse'; fi
pass 'J514s allows opt-in deep sleep on 27.2 from 7.3.0-24 when offered, refuses 7.3.0-23 and other firmware, and off wins'

# The 14-core M3 Maxes as shipped on 27.2: opt-in from 7.3.0-26. Their kernel
# offers deep only to an owner who asks for it, so without that they stay light.
for name in t6034-j514m t6034-j516m; do
  default_mac "$name" 27.2 7.3.0-26-1-ARCH
  if "$helper" --needed; then fail "$name without opt-in must stay opt-in"; fi
  mac "$name" 27.2 7.3.0-26-1-ARCH
  one_load "$name opted in on 27.2/7.3.0-26 as shipped"
  [[ $(<"$mode") == "deep" && ! -e $root/run/omarchy-mac/sep-deep-by-default ]] ||
    fail "$name opted in must sleep deeply as opt-in" "$(cat "$work/log")"
  mac "$name" 27.2 7.3.0-26-1-ARCH
  echo '[s2idle]' >"$mode"
  "$helper" >"$work/log" 2>&1 || fail "$name without deep in mem_sleep must exit cleanly" "$(cat "$work/log")"
  [[ ! -s $root/calls && $(<"$mode") == '[s2idle]' ]] && grep -q 'this kernel does not offer deep sleep here' "$work/log" ||
    fail "$name without deep in mem_sleep must start nothing and say why" "$(cat "$work/log")"
  mac "$name" 27.2 7.3.0-26-1-ARCH
  touch "$settings/no-deep-sleep"
  "$helper" >"$work/log" 2>&1 || fail "$name off switch must exit cleanly" "$(cat "$work/log")"
  [[ ! -s $root/calls && $(<"$mode") == "s2idle" ]] || fail "off switch must win on $name"
done
pass 'the 14-core M3 Maxes allow opt-in deep sleep on 27.2 from 7.3.0-26 when offered, and off wins'

# J813 as shipped: rests on J815, allowed as opt-in on 7.3.0-22/7.3.0-23 and
# default from 7.3.0-24 only with MagSafe apple,charger-lost-in-deep-sleep,
# with honest display advice; off wins with Touch ID on or off.
default_mac t8142-j813 27.2 7.3.0-24-1-ARCH
magsafe_node t8142 magsafe
one_load 't8142-j813 on 27.2/7.3.0-24 with MagSafe property as shipped'
[[ $(<"$mode") == "deep" && -e $root/run/omarchy-mac/sep-deep-by-default ]] &&
  grep -q 'Unplug external displays before this Mac sleeps: deep sleep on the M5 Air has been tested only on the 15-inch model with its built-in display\.' "$work/log" &&
  ! grep -q 'its deep sleep has been tested' "$work/log" ||
  fail 'J813 default start on 7.3.0-24 with MagSafe property must select deep and log honest M5 Air display advice' "$(cat "$work/log")"
for dt_state in none usbc-only; do
  default_mac t8142-j813 27.2 7.3.0-24-1-ARCH
  magsafe_node t8142 "$dt_state"
  if "$helper" --needed; then fail "J813 on 7.3.0-24 without MagSafe property ($dt_state) must stay opt-in"; fi
  "$helper" >"$work/log" 2>&1 || fail "J813 on 7.3.0-24 ($dt_state) without opt-in must exit cleanly" "$(cat "$work/log")"
  [[ ! -s $root/calls && $(<"$mode") == 's2idle [deep]' ]] ||
    fail "J813 on 7.3.0-24 ($dt_state) without opt-in must leave sleep untouched"
  [[ $("$helper" --status) == $'off\tnot-chosen\tno\t'*'the device tree this Mac started with lacks the MagSafe charger fix'* ]] ||
    fail "J813 status on 7.3.0-24 ($dt_state) must explain missing MagSafe fix" "$("$helper" --status)"
  mac t8142-j813 27.2 7.3.0-24-1-ARCH
  magsafe_node t8142 "$dt_state"
  one_load "t8142-j813 opted in on 27.2/7.3.0-24 ($dt_state) as shipped"
  [[ $(<"$mode") == "deep" && ! -e $root/run/omarchy-mac/sep-deep-by-default ]] ||
    fail "J813 opted in on 27.2/7.3.0-24 ($dt_state) must sleep deeply as opt-in"
done
default_mac t8142-j813 27.2 7.3.0-24-1-ARCH
magsafe_node t8142 magsafe
touch "$settings/no-deep-sleep"
"$helper" >"$work/log" 2>&1 || fail 'J813 with no-deep-sleep on 7.3.0-24 must exit cleanly' "$(cat "$work/log")"
[[ ! -s $root/calls && $(<"$mode") == "s2idle" ]] || fail 'J813 no-deep-sleep must win over 7.3.0-24 default'
touchid_mac t8142-j813 27.2 7.3.0-24-1-ARCH
magsafe_node t8142 magsafe
if "$helper" --needed; then fail 'J813 with Touch ID on 7.3.0-24 with MagSafe property must stay untouched'; fi
"$helper" >"$work/log" 2>&1 || fail 'J813 with Touch ID on 7.3.0-24 with MagSafe property must exit cleanly' "$(cat "$work/log")"
[[ ! -s $root/calls && $(<"$mode") == "s2idle [deep]" ]] || fail 'J813 with Touch ID on 7.3.0-24 with MagSafe property must keep deep'
touch "$settings/sep-deep-sleep"
"$helper" --needed || fail 'J813 with Touch ID and opt-in on 7.3.0-24 with MagSafe property must run only to log display advice'
"$helper" >"$work/log" 2>&1 || fail 'J813 with Touch ID and opt-in must exit cleanly' "$(cat "$work/log")"
grep -q 'Unplug external displays before this Mac sleeps: deep sleep on the M5 Air has been tested only on the 15-inch model with its built-in display\.' "$work/log" ||
  fail 'J813 with Touch ID and opt-in must log honest display advice' "$(cat "$work/log")"
[[ ! -s $root/calls && $(<"$mode") == "s2idle [deep]" ]] || fail 'J813 with Touch ID and opt-in must leave driver and deep mode alone'
touch "$settings/no-deep-sleep"
"$helper" >"$work/log" 2>&1 || fail 'J813 with Touch ID and no-deep-sleep on 7.3.0-24 must exit cleanly' "$(cat "$work/log")"
[[ ! -s $root/calls && $(<"$mode") == "s2idle" ]] || fail 'J813 no-deep-sleep must win with Touch ID on 7.3.0-24'
for opt_kr in 7.3.0-22-1-ARCH 7.3.0-23-1-ARCH 7.3.0-23-143-ARCH; do
  for dt_state in none magsafe; do
    for boot_mode in 's2idle [deep]' '[s2idle] deep'; do
      default_mac t8142-j813 27.2 "$opt_kr"
      magsafe_node t8142 "$dt_state"
      echo "$boot_mode" >"$mode"
      if "$helper" --needed; then fail "J813 on 27.2/$opt_kr ($dt_state) without opt-in must stay idle"; fi
      "$helper" >"$work/log" 2>&1 || fail "J813 on 27.2/$opt_kr ($dt_state) without opt-in must exit cleanly" "$(cat "$work/log")"
      [[ ! -s $root/calls && $(<"$mode") == "$boot_mode" ]] || fail "J813 on 27.2/$opt_kr ($dt_state) without opt-in must leave $boot_mode untouched"
    done
    mac t8142-j813 27.2 "$opt_kr"
    magsafe_node t8142 "$dt_state"
    one_load "t8142-j813 opted in on 27.2/$opt_kr ($dt_state) as shipped"
    [[ $(<"$mode") == "deep" && ! -e $root/run/omarchy-mac/sep-deep-by-default ]] ||
      fail "J813 opted in on 27.2/$opt_kr ($dt_state) must sleep deeply as opt-in"
  done
done
for skip in '27.2 7.3.0-21-1-ARCH' '26.6.2 7.3.0-24-1-ARCH'; do
  read -r fw kr <<<"$skip"
  for boot_mode in 's2idle [deep]' '[s2idle] deep'; do
    default_mac t8142-j813 "$fw" "$kr"
    magsafe_node t8142 magsafe
    echo "$boot_mode" >"$mode"
    if "$helper" --needed; then fail "J813 on $fw/$kr ($boot_mode) must be skipped"; fi
    "$helper" >"$work/log" 2>&1 || fail "J813 on $fw/$kr ($boot_mode) must exit cleanly" "$(cat "$work/log")"
    [[ ! -s $root/calls && $(<"$mode") == "$boot_mode" ]] || fail "J813 on $fw/$kr must leave $boot_mode untouched"
  done
done
mac t8142-j813 27.2 7.3.0-21-1-ARCH
magsafe_node t8142 magsafe
if loads 't8142-j813 on 7.3.0-21 as shipped'; then fail 'J813 on 7.3.0-21 must refuse'; fi
grep -q 'needs linux-aurora 7.3.0-22 or newer' "$work/log" ||
  fail 'J813 on 7.3.0-21 must report the 7.3.0-22 opt-in floor' "$(cat "$work/log")"
pass 'J813 is opt-in on 7.3.0-22/7.3.0-23 and turns default from 7.3.0-24 only with MagSafe property, and off wins'

default_mac t8132-j604 26.6.2 7.3.0-22-1-ARCH
mkdir -p "$root/etc/systemd"
printf '[Sleep]\nMemorySleepMode=s2idle\n' >"$root/etc/systemd/sleep.conf"
echo 'options apple_sep trusted_keys=1' >"$root/config"
"$helper" >"$work/log" 2>&1 || fail 'a policy conflict must leave light sleep selected' "$(cat "$work/log")"
show_mode
[[ $(<"$mode") == '[s2idle] deep' ]] || fail 'systemd must keep the conflicting start in light sleep'
rm "$root/etc/systemd/sleep.conf"
: >"$root/config"
"$helper" --needed || fail 'removing both conflicts must let the default start retry'
one_load 'retry after a conflict kept light sleep'
[[ $(<"$mode") == "deep" ]] || fail 'retry must restore the original deep mode'
pass 'a default Mac can retry after systemd held back a conflicting start'
# J413 stays opt-in on 7.3.0-23 (including 7.3.0-23-143) and turns default from
# 7.3.0-24 (j413_default_kernel) ONLY when the live device tree carries
# apple,charger-lost-in-deep-sleep on its MagSafe port (usb-pd@3a, no connector).
j413_default_kernel=$(sed -n 's/^j413_default_kernel=//p' "$shipped_helper")
[[ $j413_default_kernel == "7.3.0-24" ]] ||
  fail 'shipped helper must set j413_default_kernel=7.3.0-24' "$j413_default_kernel"
default_mac t8112-j413 13.5 7.3.0-24-1-ARCH
magsafe_node t8112 magsafe
one_load 't8112-j413 on 7.3.0-24 with MagSafe property as shipped'
[[ $(<"$mode") == "deep" && -e $root/run/omarchy-mac/sep-deep-by-default ]] ||
  fail 'J413 on 7.3.0-24 with MagSafe property must sleep deeply by default'
for dt_state in none usbc-only; do
  default_mac t8112-j413 13.5 7.3.0-24-1-ARCH
  magsafe_node t8112 "$dt_state"
  if "$helper" --needed; then fail "J413 on 7.3.0-24 without MagSafe property ($dt_state) must stay opt-in"; fi
  "$helper"
  [[ ! -s $root/calls && $(<"$mode") == '[s2idle] deep' ]] ||
    fail "J413 on 7.3.0-24 ($dt_state) without opt-in must stay in light sleep"
  [[ $("$helper" --status) == $'off\tnot-chosen\tno\t'*'the device tree this Mac started with lacks the MagSafe charger fix'* ]] ||
    fail "J413 status on 7.3.0-24 ($dt_state) must explain missing MagSafe fix" "$("$helper" --status)"
  mac t8112-j413 13.5 7.3.0-24-1-ARCH
  magsafe_node t8112 "$dt_state"
  echo '[s2idle] deep' >"$mode"
  one_load "t8112-j413 opted in on 7.3.0-24 ($dt_state) as shipped"
  [[ $(<"$mode") == "deep" && ! -e $root/run/omarchy-mac/sep-deep-by-default ]] ||
    fail "J413 opted in on 7.3.0-24 ($dt_state) must sleep deeply as opt-in"
  touchid_mac t8112-j413 13.5 7.3.0-24-1-ARCH
  magsafe_node t8112 "$dt_state"
  echo '[s2idle] deep' >"$mode"
  if "$helper" --needed; then fail "J413 with Touch ID on 7.3.0-24 ($dt_state) without opt-in must stay idle in s2idle"; fi
  echo 's2idle [deep]' >"$mode"
  "$helper" >"$work/log" 2>&1 || fail "J413 with Touch ID on 7.3.0-24 ($dt_state) without opt-in must exit cleanly" "$(cat "$work/log")"
  [[ ! -s $root/calls && $(<"$mode") == "s2idle" ]] || fail "J413 with Touch ID on 7.3.0-24 ($dt_state) without opt-in must hold s2idle"
done
default_mac t8112-j413 13.5 7.3.0-24-1-ARCH
magsafe_node t8112 magsafe
echo 's2idle [deep]' >"$mode"
touch "$settings/no-deep-sleep"
"$helper" >"$work/log" 2>&1 || fail 'J413 with no-deep-sleep on 7.3.0-24 must exit cleanly' "$(cat "$work/log")"
[[ ! -s $root/calls && $(<"$mode") == "s2idle" ]] || fail 'J413 no-deep-sleep must win over 7.3.0-24 default'
touchid_mac t8112-j413 13.5 7.3.0-24-1-ARCH
magsafe_node t8112 magsafe
echo '[s2idle] deep' >"$mode"
"$helper" >"$work/log" 2>&1 || fail 'J413 with Touch ID on 7.3.0-24 with MagSafe property must exit cleanly' "$(cat "$work/log")"
[[ $(<"$mode") == "deep" && ! -s $root/calls ]] || fail 'J413 with Touch ID on 7.3.0-24 with MagSafe property must sleep deeply by default' "$(<"$mode")"
touchid_mac t8112-j413 13.5 7.3.0-24-1-ARCH
magsafe_node t8112 magsafe
touch "$settings/no-deep-sleep"
"$helper" >"$work/log" 2>&1 || fail 'J413 with Touch ID and no-deep-sleep on 7.3.0-24 must exit cleanly' "$(cat "$work/log")"
[[ ! -s $root/calls && $(<"$mode") == "s2idle" ]] || fail 'J413 no-deep-sleep must win with Touch ID on 7.3.0-24'
for opt_kr in 7.3.0-23-1-ARCH 7.3.0-23-143-ARCH; do
  for dt_state in none magsafe; do
    default_mac t8112-j413 13.5 "$opt_kr"
    magsafe_node t8112 "$dt_state"
    if "$helper" --needed; then fail "J413 on $opt_kr ($dt_state) without opt-in must stay idle"; fi
    "$helper"
    [[ ! -s $root/calls && $(<"$mode") == '[s2idle] deep' ]] || fail "J413 on $opt_kr ($dt_state) without opt-in must stay in light sleep"
    mac t8112-j413 13.5 "$opt_kr"
    magsafe_node t8112 "$dt_state"
    echo '[s2idle] deep' >"$mode"
    one_load "t8112-j413 opted in on $opt_kr ($dt_state) as shipped"
    [[ $(<"$mode") == "deep" && ! -e $root/run/omarchy-mac/sep-deep-by-default ]] ||
      fail "J413 opted in on $opt_kr ($dt_state) must sleep deeply as opt-in"
    touchid_mac t8112-j413 13.5 "$opt_kr"
    magsafe_node t8112 "$dt_state"
    echo '[s2idle] deep' >"$mode"
    if "$helper" --needed; then fail "J413 with Touch ID on $opt_kr ($dt_state) without opt-in must stay idle in s2idle"; fi
    echo 's2idle [deep]' >"$mode"
    "$helper" >"$work/log" 2>&1 || fail "J413 with Touch ID on $opt_kr ($dt_state) without opt-in must exit cleanly" "$(cat "$work/log")"
    [[ ! -s $root/calls && $(<"$mode") == "s2idle" ]] || fail "J413 with Touch ID on $opt_kr ($dt_state) without opt-in must hold s2idle"
  done
done
default_mac t8112-j413 27.2 7.3.0-24-1-ARCH
magsafe_node t8112 magsafe
echo 's2idle [deep]' >"$mode"
if "$helper" --needed; then fail 'J413 on 27.2/7.3.0-24 without opt-in must stay idle'; fi
"$helper"
[[ ! -s $root/calls && $(<"$mode") == 's2idle [deep]' ]] || fail 'J413 on 27.2/7.3.0-24 without opt-in must stay untouched'
mac t8112-j413 27.2 7.3.0-24-1-ARCH
magsafe_node t8112 magsafe
if loads 't8112-j413 on 27.2/7.3.0-24 as shipped'; then fail 'J413 on 27.2/7.3.0-24 with opt-in must refuse'; fi
grep -q 'read-only enclave has not been tested' "$work/log" ||
  fail 'J413 on 27.2/7.3.0-24 must report untested firmware' "$(cat "$work/log")"
mac t8112-j413 13.5 7.3.0-22-1-ARCH
magsafe_node t8112 magsafe
if loads 't8112-j413 on 7.3.0-22 as shipped'; then fail 'J413 on 7.3.0-22 must refuse'; fi
grep -q 'needs linux-aurora 7.3.0-23 or newer' "$work/log" ||
  fail 'J413 on 7.3.0-22 must report the 7.3.0-23 opt-in floor' "$(cat "$work/log")"
pass 'J413 stays opt-in on 7.3.0-23 and turns default from 7.3.0-24 only with MagSafe property, and off wins'
# J293 as shipped: stays opt-in on 7.3.0-22/7.3.0-23 and turns default from
# 7.3.0-24 on 13.5 with 27.0+ system firmware; off wins.
default_mac t8103-j293 13.5 7.3.0-24-1-ARCH
one_load 't8103-j293 on 13.5/7.3.0-24 as shipped'
[[ $(<"$mode") == "deep" && -e $root/run/omarchy-mac/sep-deep-by-default ]] ||
  fail 'J293 on 13.5/7.3.0-24 must sleep deeply by default'
grep -q '^Unplug external displays before this Mac sleeps' "$work/log" ||
  fail 'J293 on 13.5/7.3.0-24 must print display advice' "$(cat "$work/log")"
default_mac t8103-j293 13.5 7.3.0-24-1-ARCH
printf 'iBoot-13822.81.10\0' >"$tree/chosen/asahi,iboot1-version"
if "$helper" --needed; then fail 'J293 on 13.5/7.3.0-24 with 26.3 system firmware must not sleep deeply by default'; fi
default_mac t8103-j293 13.5 7.3.0-24-1-ARCH
touch "$settings/no-deep-sleep"
"$helper" >"$work/log" 2>&1 || fail 'J293 off switch on 7.3.0-24 must exit cleanly' "$(cat "$work/log")"
[[ ! -s $root/calls && $(<"$mode") == "s2idle" ]] || fail 'off switch must win on J293 default'
for opt_kr in 7.3.0-22-1-ARCH 7.3.0-23-143-ARCH; do
  default_mac t8103-j293 13.5 "$opt_kr"
  if "$helper" --needed; then fail "J293 on $opt_kr without opt-in must stay opt-in"; fi
  mac t8103-j293 13.5 "$opt_kr"
  one_load "t8103-j293 opted in on $opt_kr as shipped"
  [[ $(<"$mode") == "deep" && ! -e $root/run/omarchy-mac/sep-deep-by-default ]] ||
    fail "J293 opted in on $opt_kr must sleep deeply as opt-in"
done
mac t8103-j293 13.5 7.3.0-21-1-ARCH
if loads 't8103-j293 on 7.3.0-21 as shipped'; then fail 'J293 on 7.3.0-21 must refuse'; fi
grep -q 'needs linux-aurora 7.3.0-22 or newer' "$work/log" ||
  fail 'J293 on 7.3.0-21 must report the 7.3.0-22 opt-in floor' "$(cat "$work/log")"
default_mac t8103-j293 27.2 7.3.0-24-1-ARCH
if "$helper" --needed; then fail 'J293 on 27.2/7.3.0-24 without opt-in must stay idle'; fi
mac t8103-j293 27.2 7.3.0-24-1-ARCH
if loads 't8103-j293 on 27.2/7.3.0-24 as shipped'; then fail 'J293 on 27.2/7.3.0-24 must refuse'; fi
pass 'J293 stays opt-in on 7.3.0-22/7.3.0-23 and turns default from 7.3.0-24, and off wins'
helper=$default_helper
for key in "${!oldest[@]}"; do
  release=${oldest[$key]}
  default_mac "${key%/*}" "${key#*/}" "$release-1-ARCH"
  "$helper" --needed || fail "$key must start by default"
  one_load "$key by default"
  [[ $(<"$mode") == "deep" && -e $root/run/omarchy-mac/sep-deep-by-default ]] || fail "$key must sleep deeply by default" "$(cat "$work/log")"
  grep -q 'Deep sleep is on, the default on this Mac' "$work/log" || fail "$key must say why deep sleep is on" "$(cat "$work/log")"
  show_mode
  if "$helper" --needed; then fail "$key must start only once"; fi
  # Another kernel or startup firmware than the row's: not refused, left alone.
  for other in kernel firmware; do
    default_mac "${key%/*}" "${key#*/}" "$release-1-ARCH"
    before=$(<"$mode")
    if [[ $other == "kernel" ]]; then
      [[ $release != *-11 ]] || continue
      kernel "7.3.0-$((${release##*-} - 1))-9-ARCH"
    else
      [[ ${key%/*} != "t8140-j700" ]] || continue
      printf '15.5\0' >"$tree/chosen/asahi,os-fw-version"
    fi
    if "$helper" --needed; then fail "$key on another $other must be skipped"; fi
    "$helper" >"$work/log" 2>&1 || fail "$key on another $other must exit cleanly" "$(cat "$work/log")"
    [[ ! -s $root/calls && $(<"$mode") == "$before" ]] || fail "$key on another $other must be left alone" "$(cat "$work/log")"
  done
  # A kernel whose sleep driver doesn't start there, or that has none.
  default_mac "${key%/*}" "${key#*/}" "$release-1-ARCH"
  echo '[s2idle]' >"$mode"
  if "$helper" --needed; then fail "$key must be skipped on a kernel without deep sleep"; fi
  "$helper" >"$work/log" 2>&1 || fail "$key without deep sleep must exit cleanly" "$(cat "$work/log")"
  [[ ! -s $root/calls && $(<"$mode") == '[s2idle]' ]] || fail "$key must stay in light sleep on a kernel without deep sleep" "$(cat "$work/log")"
done
pass 'a default Mac sleeps deeply without a file, and is left alone on another kernel or startup firmware'

# Another loader or the owner's own settings: a default Mac stays as it was,
# also when they turn up during the start. An owner who opted in is told.
for scenario in options cmdline loader modules-load preloaded late-options late-preload; do
  for opt_in in no yes; do
    default_mac t8132-j604 26.6.2 7.3.0-22-1-ARCH
    [[ $opt_in == "no" ]] || touch "$settings/sep-deep-sleep"
    case $scenario in
      options) echo 'options apple_sep xart_writes=1' >"$root/config" ;;
      cmdline) echo 'apple_sep.keystore_only=0' >"$root/proc/cmdline" ;;
      loader) mkdir -p "$root/usr/bin"; touch "$root/usr/bin/aurora-sep-load" ;;
      modules-load) mkdir -p "$root/etc/modules-load.d"; echo apple-sep >"$root/etc/modules-load.d/own.conf" ;;
      preloaded) mkdir -p "$module/parameters" "$diag" ;;
      late-options) touch "$root/deep-conflict" ;;
      late-preload) touch "$root/preload" ;;
    esac
    if [[ $opt_in == "yes" ]]; then
      if "$helper" >"$work/log" 2>&1; then fail "$scenario must be reported to an owner who opted in"; fi
      [[ $(<"$mode") == "s2idle" ]] || fail "$scenario must leave an owner who opted in on light sleep"
    else
      "$helper" >"$work/log" 2>&1 || fail "$scenario must not fail on a default Mac" "$(cat "$work/log")"
      [[ $(<"$mode") == *deep* && $(<"$mode") != "[s2idle]"* ]] || fail "$scenario must leave a default Mac's sleep mode" "$(<"$mode")"
      grep -q "Leaving this Mac's sleep as it is: " "$work/log" || fail "$scenario must say why" "$(cat "$work/log")"
      grep -Eq 'loader|custom module settings' "$root/run/omarchy-mac/sep-not-started" || fail "$scenario must keep the reason for --status"
      [[ ! -e $root/run/omarchy-mac/sep-held-deep ]] || fail "$scenario must not keep a note of a held deep sleep"
    fi
    ! grep -q apple-sep "$root/calls" && [[ ! -e $stamp ]] || fail "$scenario must not load the driver"
  done
done
pass 'another loader or custom driver settings leave a default Mac as it was'

# A concurrent helper on a default Mac must never restore deep sleep after
# another instance loaded the driver and failed verification.
for failure in attach-failed readback-failed; do
  default_mac t8132-j604 26.6.2 7.3.0-22-1-ARCH
  if [[ $failure == "attach-failed" ]]; then
    echo failed >"$root/diag/attach"
  else
    echo 'xart_writes=1 trusted_keys=0 filevault_api=0 xart_guard=0' >"$root/diag/policy"
  fi
  touch "$root/concurrent" "$root/wait-gate-once" "$root/wait-release"
  "$helper" >"$work/p2.log" 2>&1 &
  p2=$!
  bg_pids+=("$p2")
  for ((i = 0; i < 60; i++)); do
    [[ -f $root/wait-entered ]] && break
    "$real_sleep" 0.05
  done
  [[ -f $root/wait-entered ]] || fail "concurrent default helper ($failure) never entered partition wait"
  show_mode
  if "$helper" >"$work/p1.log" 2>&1; then
    fail "first concurrent default helper ($failure) must fail verification"
  fi
  show_mode
  rm -f "$root/wait-release"
  p2_rc=0
  wait "$p2" || p2_rc=$?
  bg_pids=()
  (( p2_rc != 0 )) || fail "second concurrent default helper ($failure) must not restore deep sleep" "$(cat "$work/p2.log")"
  show_mode
  [[ $(<"$mode") == '[s2idle] deep' && ! -e $stamp ]] ||
    fail "concurrent failure ($failure) must leave a default Mac in s2idle" "$(<"$mode")"
  [[ $("$helper" --status) == $'off\tnot-started\tyes\t'* ]] ||
    fail "status after concurrent failure ($failure) must report not-started, not another loader" "$("$helper" --status)"
done
# Same race via pre-wait check_policy (unlocked) hitting conflict() after a concurrent probe fails.
default_mac t8132-j604 26.6.2 7.3.0-22-1-ARCH
echo failed >"$root/diag/attach"
touch "$root/concurrent" "$root/policy-gate-once" "$root/policy-release"
"$helper" >"$work/p2.log" 2>&1 &
p2=$!
bg_pids+=("$p2")
for ((i = 0; i < 60; i++)); do
  [[ -f $root/policy-entered ]] && break
  "$real_sleep" 0.05
done
[[ -f $root/policy-entered ]] || fail 'concurrent default helper never entered pre-wait check_policy'
show_mode
if "$helper" >"$work/p1.log" 2>&1; then
  fail 'first concurrent default helper must fail verification'
fi
show_mode
echo 'options apple_sep trusted_keys=1' >"$root/config"
rm -f "$root/policy-release"
wait "$p2" || true
bg_pids=()
show_mode
[[ $(<"$mode") == '[s2idle] deep' && ! -e $stamp && -e $root/run/omarchy-mac/sep-held-deep ]] ||
  fail 'unlocked pre-wait conflict must not restore deep sleep after a failed concurrent probe' "$(<"$mode") $(cat "$work/p2.log")"
# conflict() must wait for touchid.lock (and give up on timeout) before restoring deep.
for lock_case in timeout serialize; do
  default_mac t8132-j604 26.6.2 7.3.0-22-1-ARCH
  touch "$root/policy-gate-once" "$root/policy-release"
  if [[ $lock_case == "timeout" ]]; then lock_wait_val=1; else lock_wait_val=5; fi
  OMARCHY_MAC_SEP_LOCK_WAIT=$lock_wait_val "$helper" >"$work/p2.log" 2>&1 &
  p2=$!
  bg_pids+=("$p2")
  for ((i = 0; i < 60; i++)); do
    [[ -f $root/policy-entered ]] && break
    "$real_sleep" 0.05
  done
  [[ -f $root/policy-entered ]] || fail "conflict lock test ($lock_case) never entered pre-wait check_policy"
  show_mode
  echo 'options apple_sep trusted_keys=1' >"$root/config"
  mkdir -p "$root/run/omarchy-mac"
  exec {lock_hold}>>"$root/run/omarchy-mac/touchid.lock"
  flock "$lock_hold"
  rm -f "$root/policy-release"
  if [[ $lock_case == "serialize" ]]; then
    "$real_sleep" 0.25
    kill -0 "$p2" 2>/dev/null && [[ $(<"$mode") == '[s2idle] deep' ]] || {
      exec {lock_hold}>&-
      fail 'conflict() must wait on touchid.lock before restoring deep sleep' "$(<"$mode")"
    }
    : >"$root/run/omarchy-mac/sep-readonly-probing"
    exec {lock_hold}>&-
    wait "$p2" || true
  else
    wait "$p2" || true
    exec {lock_hold}>&-
  fi
  bg_pids=()
  show_mode
  [[ $(<"$mode") == '[s2idle] deep' && ! -e $stamp && -e $root/run/omarchy-mac/sep-held-deep ]] ||
    fail "conflict() lock $lock_case must not restore deep sleep or remove sep-held-deep" "$(<"$mode") $(cat "$work/p2.log")"
done
pass 'a concurrent default-on start never restores deep sleep after a failed enclave check'

# The owner's choice of light sleep wins, and an enclave that can't start still
# means light sleep.
for scenario in cmdline gave-up load partition; do
  default_mac t6001-j314c 13.5 7.3.0-23-1-ARCH
  case $scenario in
    cmdline) echo 'mem_sleep_default=s2idle' >"$root/proc/cmdline" ;;
    gave-up) mkdir -p "$root/run/omarchy-mac"; touch "$root/run/omarchy-mac/sep-sleep-gave-up" ;;
    load) touch "$root/load-error" ;;
    partition) touch "$root/missing" ;;
  esac
  rc=0
  "$helper" >"$work/log" 2>&1 || rc=$?
  if [[ $scenario == @(load|partition) ]]; then expected=1; else expected=0; fi
  (( rc == expected )) && [[ $(<"$mode") == '[s2idle] deep' && ! -e $stamp ]] || fail "a default Mac must stay on light sleep ($scenario)" "$rc $(<"$mode")"
done
for name in t8112-j415 t6001-j314c t8132-j604; do
  touchid_mac "$name" 13.5 7.3.0-23-1-ARCH
  if [[ $name == "t8132-j604" ]]; then printf '26.6.2\0' >"$tree/chosen/asahi,os-fw-version"; else echo '[s2idle] deep' >"$mode"; fi
  "$helper" >"$work/log" 2>&1 || fail "$name with Touch ID on must exit cleanly" "$(cat "$work/log")"
  [[ $(<"$mode") == @(deep|"s2idle [deep]") && ! -s $root/calls ]] || fail "$name with Touch ID on must sleep deeply by default" "$(cat "$work/log")"
done
# Nor does a kernel that selects deep itself make these two ask for a choice.
for name in t8112-j415 t6001-j314c; do
  touchid_mac "$name" 13.5 7.3.0-23-1-ARCH
  if "$helper" --needed; then fail "$name with Touch ID on needs no change if its kernel selects deep"; fi
  "$helper" >"$work/log" 2>&1
  [[ $(<"$mode") == 's2idle [deep]' ]] || fail "$name with Touch ID on must keep its default" "$(cat "$work/log")"
done
touchid_mac t8132-j604 26.6.2 7.3.0-21-1-ARCH
"$helper" >"$work/log" 2>&1
[[ $(<"$mode") == "s2idle" ]] || fail 'a known fault still comes before the default'
helper=$opt_in_helper
pass 'on a default Mac light sleep can be chosen, a failed start sleeps lightly, and Touch ID needs no file'

# The owner's off switch wins over the file, the default, the command line and
# another loader, and nothing starts for sleep.
off=$settings/no-deep-sleep
for name in 't8103-j313 13.5' 't8132-j604 26.6.2' 't8140-j700 26.6.2' 't8112-j415 13.5' 't6001-j314c 13.5' 't6020-j414s 13.5' 't6020-j416s 13.5'; do
  read -r name firmware <<<"$name"
  for on_by in file default cmdline nothing loader preloaded; do
    mac "$name" "$firmware" 7.3.0-23-1-ARCH
    [[ $on_by == "file" ]] || rm "$settings/"*
    if [[ $on_by == "default" ]]; then helper=$default_helper; else helper=$opt_in_helper; fi
    case $on_by in
      cmdline) echo 'mem_sleep_default=deep' >"$root/proc/cmdline" ;;
      loader) mkdir -p "$root/usr/bin"; touch "$root/usr/bin/aurora-sep-load" ;;
      preloaded) mkdir -p "$module/parameters" "$diag" ;;
    esac
    touch "$off"
    "$helper" --needed || fail "$name ($on_by) must start to turn deep sleep off"
    "$helper" >"$work/log" 2>&1 || fail "$name ($on_by) must exit cleanly with deep sleep off" "$(cat "$work/log")"
    [[ $(<"$mode") == "s2idle" && ! -s $root/calls && ! -e $stamp ]] || fail "$name ($on_by) must sleep lightly and start nothing" "$(cat "$work/log")"
    grep -q 'turned off (/etc/omarchy-mac/no-deep-sleep)' "$work/log" || fail "$name ($on_by) must say that deep sleep is off" "$(cat "$work/log")"
  done
done
# Also with Touch ID on, whose driver isn't ours to stop.
for name in 't8132-j604 26.6.2' 't8112-j415 13.5' 't6001-j314c 13.5' 't6020-j414s 13.5' 't6020-j416s 13.5' 't8140-j700 26.6.2'; do
  read -r name firmware <<<"$name"
  for how in '' --touchid-sleep; do
    for on_by in file default cmdline offered; do
      touchid_mac "$name" "$firmware" 7.3.0-23-1-ARCH
      if [[ $on_by == "default" ]]; then helper=$default_helper; else helper=$opt_in_helper; fi
      case $on_by in
        file) touch "$settings/sep-deep-sleep" ;;
        cmdline) echo 'mem_sleep_default=deep' >"$root/proc/cmdline" ;;
        offered) touch "$settings/sep-deep-sleep"; echo '[s2idle] deep' >"$mode" ;;
      esac
      touch "$off"
      if [[ $on_by != "offered" ]]; then "$helper" --needed || fail "$name with Touch ID on ($on_by) must start to turn deep sleep off"; fi
      "$helper" $how >"$work/log" 2>&1 || fail "$name with Touch ID on ($on_by) must exit cleanly" "$(cat "$work/log")"
      [[ $(<"$mode") == @(s2idle|"[s2idle] deep") && ! -s $root/calls ]] || fail "$name with Touch ID on ($on_by) must sleep lightly" "$(cat "$work/log")"
    done
  done
done
# The hook's note of a deep sleep that ended in a restart counts the same, but
# not one from this start or from another kernel.
started=$root/var/lib/omarchy-mac/deep-sleep-started
for name in 't8103-j313 13.5' 't8132-j604 26.6.2' 't6020-j414s 13.5' 't8140-j700 26.6.2'; do
  read -r name firmware <<<"$name"
  for on_by in file default touch-id; do
    for note in earlier rebuilt this-start other-kernel damaged; do
      if [[ $on_by == "touch-id" ]]; then touchid_mac "$name" "$firmware" 7.3.0-23-1-ARCH; else mac "$name" "$firmware" 7.3.0-23-1-ARCH; fi
      [[ $on_by != "default" ]] || rm "$settings/"*
      if [[ $on_by == "default" ]]; then helper=$default_helper; else helper=$opt_in_helper; fi
      mkdir -p "$root/proc/sys/kernel/random" "${started%/*}"
      echo now >"$root/proc/sys/kernel/random/boot_id"
      case $note in
        earlier) echo 'before 7.3.0-23-1-ARCH' >"$started" ;;
        rebuilt) echo 'before 7.3.0-23-9-ARCH' >"$started" ;;
        this-start) echo 'now 7.3.0-23-1-ARCH' >"$started" ;;
        other-kernel) echo 'before 7.3.0-22-1-ARCH' >"$started" ;;
        damaged) : >"$started" ;;
      esac
      if [[ $note == @(earlier|rebuilt) ]]; then
        "$helper" --needed || fail "$name ($on_by) must start to sleep lightly after a restart in deep sleep"
        expected=s2idle
      elif [[ $on_by == "touch-id" ]]; then
        expected='s2idle [deep]'
      else
        expected=deep
      fi
      "$helper" >"$work/log" 2>&1 || fail "$name ($on_by, $note) must exit cleanly" "$(cat "$work/log")"
      [[ $(<"$mode") == "$expected" ]] || fail "$name ($on_by, $note) must end in $expected" "$(cat "$work/log")"
      [[ $note != @(earlier|rebuilt) ]] || { [[ ! -s $root/calls && ! -e $stamp ]] && grep -q 'restarted or lost power in its last deep sleep' "$work/log"; } ||
        fail "$name ($on_by) must start nothing and say why" "$(cat "$work/log")"
    done
  done
done
pass 'after a restart in deep sleep nothing starts for sleep, by file, default or Touch ID'
# Turned off during a start, after one, and with the microphone still wanted.
for scenario in during late after microphone; do
  for by in file default; do
    helper=$opt_in_helper
    mac t8103-j313 13.5 7.3.0-22-1-ARCH
    if [[ $by == "default" ]]; then rm "$settings/"*; helper=$default_helper; fi
    case $scenario in
      during) touch "$root/turn-off" ;;
      # With the driver loaded and its enclave not yet up.
      late)
        mkdir -p "$root/run/omarchy-mac"
        echo 'earlier start failed' >"$root/run/omarchy-mac/sep-not-started"
        touch "$root/turn-off-late" "$root/delay"
        echo closed >"$root/diag/keystore"
        ;;
      after)
        one_load "deep sleep before it is turned off ($by)"
        show_mode
        touch "$off"
        "$helper" --needed || fail "turning deep sleep off must take effect without a restart ($by)"
        ;;
      microphone) touch "$off" "$settings/m1-microphone" ;;
    esac
    "$helper" >"$work/log" 2>&1 || fail "deep sleep turned off ($scenario, $by) must exit cleanly" "$(cat "$work/log")"
    [[ $(<"$mode") == "s2idle" ]] || fail "deep sleep turned off ($scenario, $by) must stay off" "$(cat "$work/log")"
    if [[ $scenario == "late" ]]; then
      [[ ! -e $root/run/omarchy-mac/sep-deep-by-default && -e $root/run/omarchy-mac/sep-held-deep && -e $root/run/omarchy-mac/sep-not-started ]] ||
        fail "late off ($by) must not write sep-deep-by-default or clear sep-held-deep/sep-not-started" "$(ls -A "$root/run/omarchy-mac")"
    fi
    if [[ $scenario == "microphone" ]]; then grep -q apple-sep "$root/calls" || fail "the microphone must still start with deep sleep off"; fi
    [[ $scenario != "during" ]] || ! grep -q apple-sep "$root/calls" || fail "deep sleep turned off during a start must not load the driver ($by)"
  done
done
# Turned off while select_deep is writing deep: the helper must re-select s2idle
# and must not record sep-deep-by-default or clear sep-held-deep/sep-not-started.
for by in file default; do
  helper=$opt_in_helper
  mac t8103-j313 13.5 7.3.0-22-1-ARCH
  if [[ $by == "default" ]]; then rm "$settings/"*; helper=$default_helper; fi
  mkdir -p "$root/run/omarchy-mac"
  echo 'earlier start failed' >"$root/run/omarchy-mac/sep-not-started"
  touch "$root/fifo-mode-on-sleep" "$root/delay"
  echo closed >"$root/diag/keystore"
  "$helper" >"$work/log" 2>&1 &
  helper_pid=$!
  bg_pids+=("$helper_pid")
  for ((i = 0; i < 200; i++)); do
    [[ $(cat "/proc/$helper_pid/wchan" 2>/dev/null || true) == "wait_for_partner" ]] && break
    "$real_sleep" 0.02
  done
  [[ $(cat "/proc/$helper_pid/wchan" 2>/dev/null || true) == "wait_for_partner" ]] ||
    fail "helper ($by) did not block in select_deep write" "$(cat "$work/log")"
  touch "$off"
  exec 3<>"$mode"
  IFS= read -r -t 2 first <&3 || first=""
  IFS= read -r -t 2 second <&3 || second=""
  exec 3<&-
  wait "$helper_pid" || fail "off racing with select_deep ($by) must exit cleanly" "$(cat "$work/log")"
  bg_pids=()
  [[ $first == "deep" && $second == "s2idle" ]] ||
    fail "off racing with select_deep ($by) must re-select s2idle" "$first/$second"
  [[ ! -e $root/run/omarchy-mac/sep-deep-by-default && -e $root/run/omarchy-mac/sep-held-deep && -e $root/run/omarchy-mac/sep-not-started ]] ||
    fail "off racing with select_deep ($by) must not write sep-deep-by-default or clear sep-held-deep/sep-not-started" "$(ls -A "$root/run/omarchy-mac")"
  ! grep -q 'Deep sleep is on' "$work/log" ||
    fail "off racing with select_deep ($by) must not say deep sleep is on" "$(cat "$work/log")"
done
# While Touch ID's enclave comes up, and just as a conflict is found, which gives
# a default Mac back the deep sleep this helper had held.
helper=$default_helper
for name in t8112-j415 t6001-j314c; do
  touchid_mac "$name" 13.5 7.9.0-99-1-ARCH
  echo '[s2idle] deep' >"$mode"
  echo closed >"$diag/keystore"
  touch "$root/delay" "$root/turn-off-late"
  "$helper" >"$work/log" 2>&1 || fail "$name turned off during Touch ID's start must exit cleanly" "$(cat "$work/log")"
  [[ $(<"$mode") == s2idle* || $(<"$mode") == "[s2idle]"* ]] && [[ $(<"$mode") != *"[deep]"* ]] && ! grep -q 'Deep sleep is on' "$work/log" ||
    fail "$name must stay off when it is turned off during Touch ID's start" "$(<"$mode") $(cat "$work/log")"
done
default_mac t8132-j604 26.6.2 7.3.0-22-1-ARCH
echo 'options apple_sep xart_guard=0' >"$root/config"
touch "$root/turn-off-at-scan"
"$helper" >"$work/log" 2>&1 || fail 'a conflict found while deep sleep is turned off must exit cleanly' "$(cat "$work/log")"
[[ $(<"$mode") == "s2idle" && -e $root/run/omarchy-mac/sep-held-deep ]] || fail 'a conflict found while deep sleep is turned off must stay in s2idle and keep sep-held-deep' "$(<"$mode")"
show_mode
rm -f "$off" "$root/turn-off-at-scan"
: >"$root/config"
"$helper" --needed || fail 'clearing off and the conflict must let the default start retry'
one_load 'retry after off during a conflicting policy scan'
[[ $(<"$mode") == "deep" ]] || fail 'retrying after off during a conflicting scan must restore deep sleep' "$(<"$mode")"
helper=$opt_in_helper
pass 'the off switch wins over every choice and default, with Touch ID on or off'

# Consent stays the owner's: without an opt-in or Touch ID nothing changes,
# even on a kernel or startup firmware below the model's floor.
for name in t8132-j604 t8132-j713 t6040-j616s t8122-j613 t6020-j416s t8142-j815 t8112-j415; do
  mac "$name" 14.8.3 7.3.0-21-1-ARCH
  rm "$settings/"*
  if "$helper" --needed; then fail "$name without an opt-in must be skipped"; fi
  "$helper"
  [[ ! -s $root/calls && $(<"$mode") == 's2idle [deep]' ]] || fail "$name without an opt-in must be left alone"
done
pass 'no Mac changes without an opt-in or Touch ID'

# Touch ID's driver makes deep sleep work, so a kernel with a known fault gets
# s2idle with it on. Every other Mac, firmware and kernel keeps its sleep mode,
# and the driver and every other file always stay as they were.
snapshot() {
  find "$root" ! -path "$mode" ! -path "$root/run*" -printf '%P %y %i %T@ %s\n' | sort
}
keyboard='keyboard and trackpad can stop working.*linux#6746' charger='charger change.*linux#5619'
cases=()
for name in t8132-j604 t8132-j713 t8132-j715; do
  cases+=("$name 26.6.2 7.3.0-21-1-ARCH $keyboard" "$name 27.2 7.3.0-21-1-ARCH $keyboard" "$name 26.6.2 7.3.0-14-2-ARCH $keyboard")
done
for name in t6020-j414s t6020-j416s t6021-j414c t6021-j416c t8112-j413 t8112-j415 t8112-j493; do
  cases+=("$name 13.5 7.3.0-21-1-ARCH $charger" "$name 27.2 7.3.0-21-1-ARCH $charger")
done
for name in t8132-j604 t8132-j713 t8132-j715 t6020-j414s t6020-j416s t6021-j414c t6021-j416c; do
  for firmware in 13.5 26.6.2 27.2; do cases+=("$name $firmware 7.3.0-22-1-ARCH" "$name $firmware 7.3.0-22-0.1-ARCH"); done
  # A kernel that can't be compared is not limited, Aurora's own among them.
  cases+=("$name 27.2 7.3.0-1-92-ARCH" "$name 27.2 7.3.0-1-1-ARCH" "$name 27.2 7.3.0-0lab47a4-1-ARCH" "$name 27.2 7.3.0-21-1-ARCH linux-other")
done
for name in t6041-j614c t6041-j616c t8140-j700 t8132-j773g t6020-j474s; do
  for firmware in 14.8.3 26.6.2 27.2 27.3; do cases+=("$name $firmware 7.3.0-21-1-ARCH"); done
done
for case in "${cases[@]}"; do
  read -r name firmware release fault <<<"$case"
  outcome=keep pkgbase=linux-aurora
  if [[ $fault == "linux-other" ]]; then pkgbase=$fault; elif [[ -n $fault ]]; then outcome=light; fi
  for opt_in in no yes; do
    touchid_mac "$name" "$firmware" "$release"
    kernel "$release" "$pkgbase"
    # The kernel's own deep default and the owner's explicit one count alike.
    if [[ $opt_in == "yes" ]]; then
      touch "$settings/sep-deep-sleep"
      echo 'quiet mem_sleep_default=deep' >"$root/proc/cmdline"
    fi
    before=$(snapshot)
    if [[ $outcome == "keep" ]]; then
      # An owner who opted in is told about displays, and nothing else happens.
      if [[ $opt_in == "yes" && $name == t602?-j41* ]]; then advice=1; else advice=0; fi
      needed=0
      ! "$helper" --needed || needed=1
      (( needed == advice )) || fail "$case with Touch ID must run only to give advice (opt-in: $opt_in)"
      "$helper" >"$work/log" 2>&1 || fail "$case with Touch ID must exit cleanly" "$(cat "$work/log")"
      [[ $(grep -c '^Unplug external displays' "$work/log") == "$advice" ]] || fail "$case with Touch ID: wrong display advice (opt-in: $opt_in)" "$(cat "$work/log")"
      [[ $(<"$mode") == 's2idle [deep]' ]] || fail "$case with Touch ID must keep deep sleep"
    else
      "$helper" --needed || fail "$case with Touch ID must run to select s2idle"
      "$helper" >"$work/log" 2>&1 || fail "$case with Touch ID must exit cleanly" "$(cat "$work/log")"
      [[ $(<"$mode") == "s2idle" ]] || fail "$case with Touch ID must sleep lightly"
      grep -q "before linux-aurora 7.3.0-22, .*$fault" "$work/log" || fail "$case with Touch ID must say why" "$(cat "$work/log")"
      show_mode
      if "$helper" --needed; then fail "$case with Touch ID must run only once"; fi
    fi
    [[ $(snapshot) == "$before" && ! -s $root/calls && ! -e $root/run/omarchy-mac ]] ||
      fail "$case: Touch ID's driver must be left alone (opt-in: $opt_in)"
  done
done
# M5 Airs with Touch ID on: known MagSafe charger-drop fault before 7.3.0-24,
# and on 7.3.0-24 without apple,charger-lost-in-deep-sleep on the MagSafe port.
# Like other versioned fault rows, this holds even with mem_sleep_default=deep
# and leaves Touch ID and its driver untouched; uncomparable kernels keep deep.
m5_fault='charger can drop out in deep sleep on MagSafe and wake the Mac again and again'
for name in t8142-j815 t8142-j813; do
  for scenario in 21 22 23 23-with-prop 24-no-prop 24-usbc-only 24-no-magsafe 24-disabled-magsafe 24-magsafe aurora-pkg other-pkg; do
    for opt_in in no yes; do
      touchid_mac "$name" 27.2 7.3.0-24-1-ARCH
      case $scenario in
        21) kernel 7.3.0-21-1-ARCH; magsafe_node t8142 none ;;
        22) kernel 7.3.0-22-1-ARCH; magsafe_node t8142 none ;;
        23) kernel 7.3.0-23-143-ARCH; magsafe_node t8142 none ;;
        23-with-prop) kernel 7.3.0-23-143-ARCH; magsafe_node t8142 magsafe ;;
        24-no-prop) kernel 7.3.0-24-1-ARCH; magsafe_node t8142 none ;;
        24-usbc-only) kernel 7.3.0-24-1-ARCH; magsafe_node t8142 usbc-only ;;
        24-no-magsafe) kernel 7.3.0-24-1-ARCH; magsafe_node t8142 no-magsafe ;;
        24-disabled-magsafe) kernel 7.3.0-24-1-ARCH; magsafe_node t8142 disabled-magsafe ;;
        24-magsafe) kernel 7.3.0-24-1-ARCH; magsafe_node t8142 magsafe ;;
        aurora-pkg) kernel 7.3.0-1-92-ARCH; magsafe_node t8142 none ;;
        other-pkg) kernel 7.3.0-21-1-ARCH linux-other; magsafe_node t8142 none ;;
      esac
      if [[ $opt_in == "yes" ]]; then
        touch "$settings/sep-deep-sleep"
        echo 'quiet mem_sleep_default=deep' >"$root/proc/cmdline"
      fi
      before=$(snapshot)
      case $scenario in
        24-magsafe | aurora-pkg | other-pkg)
          advice=0
          [[ $opt_in != "yes" ]] || advice=1
          needed=0
          ! "$helper" --needed || needed=1
          (( needed == advice )) || fail "$name ($scenario, opt-in: $opt_in) with Touch ID must run only for display advice"
          "$helper" >"$work/log" 2>&1 || fail "$name ($scenario, opt-in: $opt_in) with Touch ID must exit cleanly" "$(cat "$work/log")"
          [[ $(grep -c '^Unplug external displays' "$work/log") == "$advice" ]] ||
            fail "$name ($scenario, opt-in: $opt_in): wrong display advice" "$(cat "$work/log")"
          [[ $(<"$mode") == 's2idle [deep]' ]] || fail "$name ($scenario, opt-in: $opt_in) with Touch ID must keep deep"
          ;;
        *)
          "$helper" --needed || fail "$name ($scenario, opt-in: $opt_in) with Touch ID must run to select s2idle"
          "$helper" >"$work/log" 2>&1 || fail "$name ($scenario, opt-in: $opt_in) with Touch ID must exit cleanly" "$(cat "$work/log")"
          [[ $(<"$mode") == "s2idle" ]] || fail "$name ($scenario, opt-in: $opt_in) with Touch ID must select s2idle"
          grep -q "$m5_fault" "$work/log" || fail "$name ($scenario, opt-in: $opt_in) must name MagSafe fault" "$(cat "$work/log")"
          if [[ $scenario == 24-* ]]; then
            grep -q 'the device tree this Mac started with lacks the MagSafe charger fix' "$work/log" ||
              fail "$name ($scenario) must report missing MagSafe fix" "$(cat "$work/log")"
          else
            grep -q 'before linux-aurora 7.3.0-24' "$work/log" ||
              fail "$name ($scenario) must report kernel cutoff 7.3.0-24" "$(cat "$work/log")"
          fi
          show_mode
          if "$helper" --needed; then fail "$name ($scenario) with Touch ID must run only once"; fi
          ;;
      esac
      [[ $(snapshot) == "$before" && ! -s $root/calls && ! -e $root/run/omarchy-mac ]] ||
        fail "$name ($scenario, opt-in: $opt_in): Touch ID driver must be left alone"
    done
  done
done
pass 'M5 Airs with Touch ID on sleep lightly before 7.3.0-24 or without MagSafe property, leaving Touch ID untouched'

# On an M4 Pro linux-aurora 7.3.0-24 fixes #7901: before 7.3.0-24 Touch ID
# holds s2idle even with mem_sleep_default=deep; from 7.3.0-24 deep sleep
# stays on (and both 26.6.2 and 27.2 are default without Touch ID, with
# no opt-in below 7.3.0-24). The off switch always wins, and uncomparable
# kernels are left alone.
for name in t6040-j614s t6040-j616s; do
  for release in 7.3.0-15-1-ARCH 7.3.0-21-1-ARCH 7.3.0-22-1-ARCH 7.3.0-23-1-ARCH 7.3.0-24-1-ARCH 7.9.0-99-1-ARCH 7.3.0-1-99-ARCH linux-other; do
    for choice in none file deep last-deep s2idle off off-deep; do
      for how in '' --touchid-sleep; do
        for firmware in 26.6.2 27.2; do
          case="$name on $release with firmware $firmware, Touch ID on ($choice, ${how:-start})"
          touchid_mac "$name" "$firmware" "${release/linux-other/7.3.0-22-1-ARCH}"
          [[ $release != "linux-other" ]] || kernel 7.3.0-22-1-ARCH linux-other
          case $choice in
            file) touch "$settings/sep-deep-sleep" ;;
            deep | off-deep) echo 'quiet mem_sleep_default=deep' >"$root/proc/cmdline" ;;
            last-deep) echo 'mem_sleep_default=s2idle mem_sleep_default=deep' >"$root/proc/cmdline" ;;
            s2idle) echo 'quiet mem_sleep_default=s2idle' >"$root/proc/cmdline"; echo '[s2idle] deep' >"$mode" ;;
          esac
          [[ $choice != off* ]] || touch "$off"
          expected=s2idle says='before linux-aurora 7\.3\.0-24, .*keyboard and trackpad can stop working.*linux#7901'
          case $choice/$release in
            off*) says='turned off (/etc/omarchy-mac/no-deep-sleep)' ;;
            s2idle/*) expected='[s2idle] deep' says="" ;;
            */7.3.0-24-* | */7.9.0-99-* | */7.3.0-1-* | */linux-other) expected='s2idle [deep]' says="" ;;
          esac
          before=$(snapshot)
          needed=no
          ! "$helper" --needed || needed=yes
          [[ $needed == "$([[ -n $says ]] && echo yes || echo no)" ]] || fail "$case must start the unit only to change the sleep mode"
          "$helper" $how >"$work/log" 2>&1 || fail "$case must exit cleanly" "$(cat "$work/log")"
          [[ $(<"$mode") == "$expected" ]] || fail "$case must end in $expected" "$(<"$mode") $(cat "$work/log")"
          if [[ -n $says ]]; then grep -q "$says" "$work/log"; else [[ ! -s $work/log ]]; fi || fail "$case must say why, and only then" "$(cat "$work/log")"
          [[ $(snapshot) == "$before" && ! -s $root/calls ]] || fail "$case: Touch ID's driver must be left alone"
        done
      done
    done
  done
  # Below 7.3.0-24, --status reports unavailable (Touch ID names #7901; without
  # Touch ID it names the 7.3.0-24 kernel floor).
  for touchid in on off; do
    for choice in none file; do
      if [[ $touchid == "on" ]]; then touchid_mac "$name" 26.6.2 7.3.0-23-1-ARCH; else mac "$name" 26.6.2 7.3.0-23-1-ARCH; fi
      rm -f "$settings/sep-deep-sleep" "$settings/m1-pro-deep-sleep"
      [[ $choice == "none" ]] || touch "$settings/sep-deep-sleep"
      "$helper" >"$work/log" 2>&1 || fail "$name must exit cleanly (Touch ID $touchid, $choice)" "$(cat "$work/log")"
      [[ ! -s $root/calls ]] || fail "$name must not load the driver (Touch ID $touchid, $choice)"
      show_mode
      if [[ $touchid == "on" ]]; then
        [[ $("$helper" --status) == $'unavailable\tkernel\tno\t'*'before linux-aurora 7.3.0-24'*'linux#7901'* ]] ||
          fail "$name with Touch ID on 7.3.0-23 must name #7901 before 7.3.0-24" "$("$helper" --status)"
      else
        [[ $("$helper" --status) == $'unavailable\tmodel\tno\t'*'needs linux-aurora 7.3.0-24 or newer'* ]] ||
          fail "$name without Touch ID on 7.3.0-23 must report 7.3.0-24 floor" "$("$helper" --status)"
      fi
    done
  done
  # Shipped table: both 26.6.2 and 27.2 are default on 7.3.0-24,
  # and off always wins.
  helper=$shipped_helper
  for fw in 26.6.2 27.2; do
    default_mac "$name" "$fw" 7.3.0-24-1-ARCH
    one_load "$name on $fw/7.3.0-24 as shipped"
    [[ $(<"$mode") == "deep" && -e $root/run/omarchy-mac/sep-deep-by-default ]] ||
      fail "$name on $fw/7.3.0-24 must sleep deeply by default"
    default_mac "$name" "$fw" 7.3.0-24-1-ARCH
    touch "$off"
    "$helper" >"$work/log" 2>&1 || fail "$name off switch on $fw/7.3.0-24 must exit cleanly" "$(cat "$work/log")"
    [[ ! -s $root/calls && $(<"$mode") == "s2idle" ]] || fail "off switch must win on $name $fw default"
  done
  helper=$opt_in_helper
done
for name in t6040-j614s t8132-j604; do
  touchid_mac "$name" 26.6.2 7.3.0-23-1-ARCH
  echo '[s2idle] deep' >"$mode"
  mkdir -p "$root/run/omarchy-mac"
  spared=$root/run/omarchy-mac/sep-sleep-spares-sd-card
  touch "$spared"
  "$helper" --touchid-sleep
  if [[ $name == "t6040-j614s" ]]; then
    [[ ! -e $spared ]] || fail 'Touch ID must cancel a pending SD-card restore on a faulty kernel'
  else
    [[ -e $spared ]] || fail 'Touch ID must keep a safe pending SD-card restore'
  fi
done
pass 'an M4 Pro sleeps lightly with Touch ID on before 7.3.0-24 and defaults on 26.6.2 and 27.2 from 7.3.0-24'

# linux-aurora 7.3.0-24 selects deep sleep by itself on these Macs. Turning Touch
# ID on must not start it: only the Mac's row and its owner's choice can.
for name in t8122-j613 t8122-j615 t6030-j514s t6030-j516s t6034-j514m t6034-j516m; do
  release=7.3.0-24
  [[ $name != t6034-* ]] || release=7.3.0-26
  for scenario in unchosen chosen chosen-offered cmdline kernel-23-chosen old-firmware old-firmware-chosen off off-chosen update update-offered spared spared-chosen; do
    touchid_mac "$name" 27.2 "$release-1-ARCH"
    call=() expected=s2idle
    case $scenario in
      chosen) touch "$settings/sep-deep-sleep"; expected='s2idle [deep]' ;;
      chosen-offered)
        # These rows have no may-select flag: an s2idle the kernel chose stays.
        touch "$settings/sep-deep-sleep"
        echo '[s2idle] deep' >"$mode"
        expected='[s2idle] deep'
        ;;
      cmdline) echo 'quiet mem_sleep_default=deep' >"$root/proc/cmdline"; expected='s2idle [deep]' ;;
      kernel-23-chosen)
        kernel 7.3.0-23-1-ARCH
        touch "$settings/sep-deep-sleep"
        # The 14-inch M3 Pro and the 14-core M3 Maxes need a newer one.
        [[ $name == @(*-j514s|t6034-*) ]] || expected='s2idle [deep]'
        ;;
      old-firmware*)
        printf '14.8.3\0' >"$tree/chosen/asahi,os-fw-version"
        [[ $scenario != *-chosen ]] || touch "$settings/sep-deep-sleep"
        ;;
      off*)
        touch "$settings/no-deep-sleep"
        echo 'quiet mem_sleep_default=deep' >"$root/proc/cmdline"
        [[ $scenario != *-chosen ]] || touch "$settings/sep-deep-sleep"
        ;;
      update) call=(--touchid-sleep) ;;
      update-offered)
        touch "$settings/sep-deep-sleep"
        echo '[s2idle] deep' >"$mode"
        call=(--touchid-sleep) expected='[s2idle] deep'
        ;;
      spared*)
        # A sleep cut short with an SD card in use, then an update.
        [[ $scenario != *-chosen ]] || touch "$settings/sep-deep-sleep"
        echo '[s2idle] deep' >"$mode"
        mkdir -p "$root/run/omarchy-mac" && : >"$root/run/omarchy-mac/sep-sleep-spares-sd-card"
        call=(--touchid-sleep) expected='[s2idle] deep'
        ;;
    esac
    before=$(snapshot)
    if [[ $expected == "s2idle" ]]; then
      "$helper" --needed || fail "$name ($scenario) with Touch ID must start the unit"
    fi
    "$helper" "${call[@]}" >"$work/log" 2>&1 || fail "$name ($scenario) with Touch ID must exit cleanly" "$(cat "$work/log")"
    [[ $(<"$mode") == "$expected" ]] || fail "$name ($scenario) with Touch ID must end in $expected" "$(<"$mode")"
    [[ $(snapshot) == "$before" && ! -s $root/calls ]] || fail "$name ($scenario): Touch ID's driver must be left alone"
    if [[ $scenario == "spared-chosen" ]]; then
      [[ -e $root/run/omarchy-mac/sep-sleep-spares-sd-card ]] || fail "$name: the deep sleep its owner chose must still come back"
    fi
    if [[ $scenario == @(unchosen|update|spared) ]]; then
      [[ ! -e $root/run/omarchy-mac/sep-sleep-spares-sd-card ]] || fail "$name: the next sleep must not bring back a deep sleep its owner has not chosen"
      show_mode
      [[ $("$helper" --status) == $'off\tnot-chosen\tno\t'* ]] || fail "$name ($scenario): its owner must still be able to turn deep sleep on" "$("$helper" --status)"
    fi
  done
done
pass 'Touch ID does not start a deep sleep its owner has not chosen on an M3 Air, M3 Pro or 14-core M3 Max'

# From 7.3.0-23 the kernel can select deep sleep by itself on these Macs. With
# Touch ID on, its owner gets it only by choosing it, with one file.
for name in t8112-j413 t8112-j415 t8112-j493 t6001-j314c; do
  for scenario in unchosen unchosen-aurora no-firmware cmdline chosen chosen-aurora chosen-offered chosen-explicit chosen-unbound chosen-gave-up unchosen-offered 27.2; do
    touchid_mac "$name" 13.5 7.3.0-23-1-ARCH
    expected='s2idle [deep]' needed=no says=""
    case $scenario in
      unchosen) expected=s2idle needed=yes says='run omarchy-mac-deep-sleep on and restart' ;;
      *-aurora)
        [[ $scenario == "unchosen-aurora" ]] || touch "$settings/sep-deep-sleep"
        kernel 7.3.0-1-99-ARCH
        expected=s2idle needed=yes says='needs linux-aurora 7.3.0-23 or newer'
        ;;
      no-firmware) rm "$tree/chosen/asahi,os-fw-version"; expected=s2idle needed=yes says='untested on this model with its startup firmware\|not been tested' ;;
      cmdline) echo 'quiet mem_sleep_default=deep' >"$root/proc/cmdline" ;;
      chosen)
        touch "$settings/sep-deep-sleep"
        if [[ $name == t6001-* ]]; then needed=yes says='^Unplug .*displays before this Mac sleeps'; fi
        ;;
      chosen-offered)
        touch "$settings/sep-deep-sleep"
        echo '[s2idle] deep' >"$mode"
        # The 13-inch MacBook Pro with M2 has no opt-in yet.
        if [[ $name == *-j493 ]]; then expected='[s2idle] deep'; else expected=deep needed=yes says='^Deep sleep is on, as '; fi
        ;;
      chosen-explicit)
        touch "$settings/sep-deep-sleep"
        echo '[s2idle] deep' >"$mode"
        echo 'quiet mem_sleep_default=s2idle' >"$root/proc/cmdline"
        expected='[s2idle] deep'
        ;;
      chosen-unbound) touch "$settings/sep-deep-sleep"; echo '[s2idle] deep' >"$mode"; rm -r "${diag%/*}"; expected='[s2idle] deep' ;;
      chosen-gave-up)
        touch "$settings/sep-deep-sleep"
        echo '[s2idle] deep' >"$mode"
        mkdir -p "$root/run/omarchy-mac"
        touch "$root/run/omarchy-mac/sep-sleep-gave-up"
        expected='[s2idle] deep'
        ;;
      unchosen-offered) echo '[s2idle] deep' >"$mode"; expected='[s2idle] deep' ;;
      27.2)
        printf '27.2\0' >"$tree/chosen/asahi,os-fw-version"
        # Only the M2 Airs already default to deep sleep there.
        if [[ $name == t6001-* ]]; then expected=s2idle needed=yes says='untested on this model with its startup firmware'; fi
        ;;
    esac
    # Nobody can choose deep sleep on the 13-inch M2 MacBook Pro yet, so nobody is asked to.
    if [[ $name == *-j493 && $scenario == @(unchosen|unchosen-aurora|no-firmware|chosen|chosen-aurora|27.2) ]]; then
      expected=s2idle needed=yes says='still marks deep sleep on this model as untested'
    fi
    before=$(snapshot)
    if [[ $needed == "yes" ]]; then
      "$helper" --needed || fail "$name ($scenario) must start the unit"
    elif "$helper" --needed; then
      fail "$name ($scenario) must not start the unit"
    fi
    "$helper" >"$work/log" 2>&1 || fail "$name ($scenario) must exit cleanly" "$(cat "$work/log")"
    [[ $(<"$mode") == "$expected" ]] || fail "$name ($scenario) must end in $expected" "$(cat "$work/log")"
    [[ -z $says ]] || grep -q "$says" "$work/log" || fail "$name ($scenario) must tell the owner" "$(cat "$work/log")"
    [[ $scenario == "unchosen" && $name != *-j493 ]] || ! grep -q 'omarchy-mac-deep-sleep on' "$work/log" || fail "$name ($scenario) must not be told to opt in" "$(cat "$work/log")"
    [[ $(snapshot) == "$before" && ! -s $root/calls ]] || fail "$name ($scenario): Touch ID's driver must be left alone"
  done
  if [[ $name == t8112-j41* ]]; then
    # On 27.x startup firmware they sleep deeply on kernels without that check too.
    for release in 7.3.0-22-1-ARCH 7.3.0-23-1-ARCH; do
      touchid_mac "$name" 27.2 "$release"
      touch "$settings/sep-deep-sleep"
      "$helper" >"$work/log" 2>&1
      if [[ $release == 7.3.0-22-* ]]; then advice=1; else advice=0; fi
      [[ $(grep -c '^Unplug USB-C displays' "$work/log") == "$advice" ]] || fail "$name on $release: wrong display advice" "$(cat "$work/log")"
    done
  fi
  # The driver is bound before its enclave is up, and stays bound if that fails.
  if [[ $name != *-j493 ]]; then
    for state in 'attach failed' 'keystore closed' 'sleep held' 'sleep missing' slow; do
      touchid_mac "$name" 13.5 7.3.0-23-1-ARCH
      touch "$settings/sep-deep-sleep"
      echo '[s2idle] deep' >"$mode"
      read -r file value <<<"$state"
      case $state in
        slow) echo closed >"$diag/keystore"; touch "$root/delay" ;;
        *missing) rm "$diag/$file" ;;
        *) echo "$value" >"$diag/$file" ;;
      esac
      "$helper" --needed || fail "$name ($state) must start the unit"
      if [[ $state == "slow" ]]; then
        "$helper" >"$work/log" 2>&1 || fail "$name must wait for a slow enclave" "$(cat "$work/log")"
        [[ $(<"$mode") == "deep" ]] || fail "$name must select deep sleep once its enclave is up"
      else
        if "$helper" >"$work/log" 2>&1; then fail "$name ($state) must report an enclave that is not ready"; fi
        [[ $(<"$mode") == '[s2idle] deep' ]] || fail "$name ($state) must not select deep sleep without the enclave"
        grep -q 'did not become ready' "$work/log" || fail "$name ($state) must say why" "$(cat "$work/log")"
      fi
      [[ ! -s $root/calls ]] || fail "$name ($state): Touch ID's driver must be left alone"
    done
  fi
  # An update or Touch ID setup can only end deep sleep, never start it.
  touchid_mac "$name" 13.5 7.3.0-23-1-ARCH
  "$helper" --touchid-sleep >"$work/log" 2>&1
  [[ $(<"$mode") == "s2idle" ]] || fail "$name: an update must not leave a deep sleep nobody chose"
  touchid_mac "$name" 13.5 7.3.0-23-1-ARCH
  touch "$settings/sep-deep-sleep"
  echo '[s2idle] deep' >"$mode"
  "$helper" --touchid-sleep >"$work/log" 2>&1
  [[ $(<"$mode") == '[s2idle] deep' ]] || fail "$name: an update must not select deep sleep in a running session"
done
# Their light sleep gets no note to bring deep sleep back: a may-select row
# needs none, and the 13-inch MacBook Pro has no choice to offer. So another
# start of the unit selects deep only where the row allows it.
for name in t8112-j413 t8112-j415 t8112-j493 t6001-j314c; do
  for opt_in in no yes; do
    touchid_mac "$name" 13.5 7.3.0-23-1-ARCH
    "$helper" >"$work/log" 2>&1 || fail "$name must exit cleanly" "$(cat "$work/log")"
    [[ $(<"$mode") == "s2idle" && ! -e $root/run/omarchy-mac/sep-held-deep ]] || fail "$name must select s2idle and leave no note"
    show_mode
    expected='[s2idle] deep'
    if [[ $opt_in == "yes" ]]; then
      touch "$settings/sep-deep-sleep"
      [[ $name == *-j493 ]] || expected=deep
    fi
    "$helper" >"$work/log" 2>&1 || fail "$name must exit cleanly after the unit restarts" "$(cat "$work/log")"
    [[ $(<"$mode") == "$expected" ]] || fail "$name after the unit restarts (opt-in: $opt_in) must end in $expected" "$(<"$mode")"
  done
done
pass 'with Touch ID on, the M2 Airs and the M1 Max sleep deeply only if their owner chose it'

# Consent that arrives while the helper waits for the lock gets the same check,
# whether it then gets the lock or times out.
for lock in taken timeout; do
  mac t8132-j713 26.6.2 7.3.0-21-1-ARCH
  touch "$root/consent-on-flock"
  if [[ $lock == "timeout" ]]; then touch "$root/timeout-after-wait" "$root/wait-done"; fi
  PATH="$work/flock-wrap:$PATH" "$helper" >"$work/log" 2>&1 || fail "consent during the lock wait must exit cleanly ($lock)" "$(cat "$work/log")"
  [[ $(<"$mode") == "s2idle" && ! -s $root/calls ]] || fail "consent during the lock wait must select s2idle without a load ($lock)"
done
pass 'with Touch ID on, only a kernel with a known fault loses deep sleep, and the driver is left alone'

# An update that replaces the running kernel can take its pkgbase away.
for builder in linux-aurora linux-other none; do
  for release in 7.3.0-21-1-ARCH 7.3.0-22-1-ARCH; do
    touchid_mac t8132-j713 26.6.2 "$release"
    rm -r "$root/usr/lib/modules"
    if [[ $builder != "none" ]]; then echo "Linux version $release ($builder@archlinux) (clang version 20.1.8)" >"$root/proc/version"; fi
    "$helper" --touchid-sleep >"$work/log" 2>&1 || fail "a replaced $builder kernel must exit cleanly ($release)"
    if [[ $builder == "linux-aurora" && $release == 7.3.0-21-* ]]; then expected=s2idle; else expected='s2idle [deep]'; fi
    [[ $(<"$mode") == "$expected" ]] || fail "$release built by $builder must use $expected once its files are gone"
  done
done
pass 'a running kernel whose files an update removed is known by its builder'

# The pacman hook runs only that check, on a booted Mac with Touch ID on.
hook=$work/stage/usr/share/libalpm/hooks/90-omarchy-mac-touchid-sleep.hook
for line in 'Type = Path' 'Operation = Install' 'Operation = Upgrade' 'Target = usr/lib/omarchy-mac/sep-readonly' 'When = PostTransaction'; do
  grep -Fxq "$line" "$hook" || fail "missing hook directive: $line"
done
hook_bin=$work/hook-bin
mkdir -p "$hook_bin"
for command in systemd-detect-virt systemd-notify; do
  printf '#!/bin/bash\nexit "${%s:-1}"\n' "$(tr a-z- A-Z_ <<<"$command")" >"$hook_bin/$command"
done
printf '#!/bin/bash\necho "systemctl $*" >>"$OMARCHY_MAC_SEP_ROOT/calls"\n' >"$hook_bin/systemctl"
cat >"$hook_bin/sep-readonly" <<STUB
#!/bin/bash
echo "\$*" >>"$root/hook-calls"
"$helper" "\$@"
exit \${HELPER_STATUS:-0}
STUB
chmod +x "$hook_bin/"*
# The Exec line is /usr/bin/sh -c '<script>': run that script as pacman would,
# with its two absolute paths pointed at the fixture.
exec_line=$(sed -n 's/^Exec = //p' "$hook")
hook_args=()
eval "hook_args=(${exec_line#/usr/bin/sh -c })"
hook_script=${hook_args[0]//\/etc\/omarchy-mac\//$settings/}
hook_script=${hook_script//\/usr\/lib\/omarchy-mac\//$hook_bin/}
[[ $hook_script == *"$settings/touchid-on"* && $hook_script == *"$hook_bin/sep-readonly"* ]] || fail 'the hook checks Touch ID and runs the helper' "$exec_line"
hook_run() {
  env PATH="$hook_bin:$PATH" "$@" sh -c "$hook_script" >"$work/log" 2>&1 || fail 'the hook never fails the transaction' "$*"
}
for where in chroot unbooted no-touchid opted-in booted new-kernel failing; do
  touchid_mac t8132-j713 26.6.2 7.3.0-21-1-ARCH
  virt=1 booted=0 status=0 expected='s2idle [deep]'
  case $where in
    chroot) virt=0 ;;
    unbooted) booted=1 ;;
    no-touchid) rm -r "$settings/touchid-on" "$module" "${diag%/*}"; touch "$settings/sep-deep-sleep" "$settings/m1-microphone" ;;
    opted-in) touch "$settings/sep-deep-sleep" "$settings/m1-microphone"; expected=s2idle ;;
    booted) expected=s2idle ;;
    new-kernel) kernel 7.3.0-22-1-ARCH ;;
    failing) status=1 expected=s2idle ;;
  esac
  hook_run SYSTEMD_DETECT_VIRT=$virt SYSTEMD_NOTIFY=$booted HELPER_STATUS=$status
  [[ $(<"$mode") == "$expected" ]] || fail "the hook must leave $expected ($where)" "$(cat "$work/log")"
  [[ ! -s $root/calls ]] || fail "the hook must not start a unit or load the driver ($where)" "$(cat "$root/calls")"
  case $where in
    chroot | unbooted | no-touchid) [[ ! -e $root/hook-calls ]] || fail "the hook must do nothing ($where)" ;;
    *) [[ $(<"$root/hook-calls") == "--touchid-sleep" ]] || fail "the hook must run only the Touch ID check ($where)" ;;
  esac
done
pass 'an install or upgrade applies the check without a reboot or a driver load, only with Touch ID on'

# An allowed Mac whose enclave cannot start must not try deep sleep, fail and
# try again: the kernel offers it whether or not the driver is there.
for name in t8103-j313 t8140-j700 t8122-j613 t8132-j713 t6041-j614c t6041-j616c; do
  for broken in mailbox-node partition parameter config load unbound keystore; do
    case $name in
      t8103-*) mac "$name" 13.5 7.3.0-22-1-ARCH ;;
      t8132-* | t6041-j614c) mac "$name" 26.6.2 7.3.0-22-1-ARCH ;;
      *) mac "$name" 27.2 7.3.0-22-1-ARCH ;;
    esac
    case $broken in
      mailbox-node) rm -r "$tree"/soc/mbox@* "$tree"/m*box@* "$tree"/soc/mailbox@* 2>/dev/null || true ;;
      partition) touch "$root/missing" ;;
      parameter) sed -i '/^xart_guard:/d' "$root/parameters" ;;
      config) echo 'options apple_sep xart_guard=0' >"$root/config" ;;
      load) touch "$root/load-error" ;;
      unbound) touch "$root/unbound" ;;
      keystore) echo closed >"$root/diag/keystore" ;;
    esac
    if "$helper" >"$work/log" 2>&1; then fail "$name with a broken $broken must fail"; fi
    [[ $(<"$mode") == "s2idle" && ! -e $stamp ]] || fail "$name with a broken $broken must sleep lightly"
    show_mode
    if [[ $broken == "config" ]]; then
      [[ $("$helper" --status) == $'unavailable\tother-loader\tno\tapple-sep has custom module settings' ]] ||
        fail "$name with a broken $broken must report the persistent policy conflict" "$("$helper" --status)"
    else
      [[ $("$helper" --status) == $'off\tnot-started\tyes\tit could not start, because '* ]] ||
        fail "$name with a broken $broken must keep the reason for --status" "$("$helper" --status)"
      [[ $(stat -c '%a' "$root/run/omarchy-mac/sep-not-started") == "644" ]] ||
        fail "$name with a broken $broken must leave sep-not-started world-readable"
    fi
  done
done
# Under a strict umask, note_not_started must still keep /run/omarchy-mac
# traversable and sep-not-started world-readable for rootless --status.
mac t8103-j313 13.5 7.3.0-22-1-ARCH
touch "$root/load-error"
if (umask 0077; "$helper" >"$work/log" 2>&1); then fail 'strict umask load failure must fail'; fi
[[ $(stat -c '%a' "$root/run/omarchy-mac") == "755" && $(stat -c '%a' "$root/run/omarchy-mac/sep-not-started") == "644" ]] ||
  fail 'strict umask must still leave /run/omarchy-mac 755 and sep-not-started 644' \
    "$(stat -c '%a' "$root/run/omarchy-mac") $(stat -c '%a' "$root/run/omarchy-mac/sep-not-started")"
pass 'an enclave that cannot start leaves an opted-in Mac in s2idle'

# What omarchy-mac-deep-sleep says is what the next start does, whatever was asked
# before and whoever starts the enclave: this package, another tool or Touch ID.
helper=$shipped_helper
export OMARCHY_MAC_SEP_HELPER=$helper
printf '#!/bin/bash\nexec "$@"\n' >"$work/bin/sudo"
chmod +x "$work/bin/sudo"
restart() {
  rm -rf "$root/run/omarchy-mac" "$module" "${diag%/*}"
  echo "$kernel_mode" >"$mode"
  if [[ $loader == @(another-tool|touch-id*) ]]; then
    mkdir -p "$module/parameters" "$diag"
    echo 0 >"$module/parameters/keystore_only"
    cp "$root/diag/"* "$diag/"
  fi
  if "$helper" --needed; then "$helper" >"$work/log" 2>&1 || true; fi
  show_mode
  OMARCHY_MAC_SLEEP_ROOT=$root "$ROOT/lib/m1-pro-sleep" >"$work/log" 2>&1
  show_mode
}
# promise deep|light WHAT [opted-in]: try a restart on a copy and compare, as things
# are or as if the owner had got past a refusal by hand.
promise() {
  local ends=light
  rm -rf "$work/aside"
  cp -a "$root" "$work/aside"
  if [[ -n ${3:-} ]]; then rm -f "$settings/no-deep-sleep"; touch "$settings/sep-deep-sleep"; fi
  restart
  if [[ $(<"$mode") == *"[deep]"* ]] && grep -qsx open "$diag/keystore"; then ends=deep; fi
  rm -rf "$root"
  mv "$work/aside" "$root"
  [[ $1 == "$ends" ]] || fail "$name, driver from $loader, $asked${3:+ ($3)}: the next start ends in $ends, not $1" "$2"
}
ask() {
  local out rc=0 before state restart_needed
  asked="$asked $1"
  before=$(ls "$settings")
  if [[ $1 != "status" ]]; then
    out=$("$ROOT/bin/omarchy-mac-deep-sleep" "$1" 2>&1) || rc=$?
    show_mode
    if [[ $1 == "on" ]] && (( rc == 0 )); then promise deep "$out"; fi
    if (( rc != 0 )); then
      [[ $(ls "$settings") == "$before" ]] || fail "$name, driver from $loader, $asked: a refusal must change nothing" "$out"
      promise light "$out" opted-in
    fi
  fi
  out=$("$helper" --status)
  IFS=$'\t' read -r state _ restart_needed _ <<<"$out"
  if [[ $state == "on" || $restart_needed == "yes" ]]; then promise deep "$out"; else promise light "$out"; fi
}
for name in t8132-j604 t8112-j415 t8132-j713 t8112-j413 t6000-j314s t6040-j614s t8142-j815 t8103-j313 t8103-j313-fw27-k23 t8103-j313-fw27 t8103-j293; do
  for loader in none another-tool touch-id touch-id-light kernel-light microphone microphone-light; do
    # The microphone option is the M1 Air's.
    if [[ $loader == microphone* && $name != t8103-j313* ]]; then continue; fi
    case $name in
      t8103-j313-fw27)
        mac t8103-j313 13.5 7.3.0-24-1-ARCH
        printf 'unknown\0' >"$tree/chosen/asahi,system-fw-version"
        printf 'mBoot-20457.61.4\0' >"$tree/chosen/asahi,iboot1-version"
        ;;
      t8103-j313-fw27-k23)
        mac t8103-j313 13.5 7.3.0-23-1-ARCH
        printf 'unknown\0' >"$tree/chosen/asahi,system-fw-version"
        printf 'mBoot-20457.61.4\0' >"$tree/chosen/asahi,iboot1-version"
        ;;
      t8103-j313)
        mac t8103-j313 13.5 7.3.0-24-1-ARCH
        printf '26.3\0' >"$tree/chosen/asahi,system-fw-version"
        printf 'iBoot-13822.81.10\0' >"$tree/chosen/asahi,iboot1-version"
        ;;
      t8112-* | t6000-* | t8103-*) mac "$name" 13.5 7.3.0-23-1-ARCH ;;
      *) mac "$name" 26.6.2 7.3.0-23-1-ARCH ;;
    esac
    rm "$settings/"*
    [[ $loader != touch-id* ]] || touch "$settings/touchid-on"
    # These kernels leave the choice to the loader.
    kernel_mode='s2idle [deep]' asked=""
    if [[ $name/$loader == @(t8112-*/none|*light) ]]; then kernel_mode='[s2idle] deep'; fi
    if [[ $loader == microphone* ]]; then touch "$settings/m1-microphone"; fi
    restart
    for step in status on off on on restart status on off restart status on on restart by-hand on on; do
      case $step in
        restart) restart; asked="$asked restart" ;;
        by-hand)
          touch "$settings/no-deep-sleep"
          "$ROOT/vendor/systemd/system-sleep/omarchy-mac-sep-sleep" pre suspend 2>/dev/null
          show_mode
          asked="$asked off-by-hand sleep"
          ;;
        *) ask "$step" ;;
      esac
    done
  done
done
pass 'what omarchy-mac-deep-sleep on and status promise is what the next start does'

# Run off after selection, just before startup removes its temporary hold.
default_mac t8132-j604 26.6.2 7.3.0-22-1-ARCH
mkdir "$work/during-cleanup"
cat >"$work/during-cleanup/rm" <<'STUB'
#!/bin/bash
mode=$OMARCHY_MAC_SEP_ROOT/sys/power/mem_sleep
if [[ $* == *sep-held-deep* && $(<"$mode") == "deep" ]]; then
  echo 's2idle [deep]' >"$mode"
  omarchy-mac-deep-sleep off
fi
exec /usr/bin/rm "$@"
STUB
chmod +x "$work/during-cleanup/rm"
PATH="$work/during-cleanup:$ROOT/bin:$PATH" "$helper" >"$work/log" 2>&1 || fail 'off during startup cleanup' "$(cat "$work/log")"
show_mode
[[ -e $off && $(<"$mode") == "[s2idle] deep" ]] || fail 'off must win during cleanup'
"$ROOT/bin/omarchy-mac-deep-sleep" on >"$work/log" 2>&1 && [[ ! -e $off ]] ||
  fail 'on must undo off even during startup cleanup' "$(cat "$work/log")"
pass 'off during startup cleanup is reversible'

# A missing, unreadable or half-upgraded sleep-config must still honor the off
# switch and hold s2idle on start, --touchid-sleep and --needed, never deep.
for broken in missing unreadable syntax incomplete; do
  broken_cfg=$work/broken-sleep-config-$broken
  rm -f "$broken_cfg"
  case $broken in
    missing) ;;
    unreadable) printf '#!/bin/bash\n' >"$broken_cfg"; chmod 000 "$broken_cfg" ;;
    syntax) printf 'systemd_mode() {\n' >"$broken_cfg" ;;
    incomplete) printf '#!/bin/bash\n# truncated\n' >"$broken_cfg" ;;
  esac
  # Off switch wins on normal start and --touchid-sleep.
  for how in '' --touchid-sleep; do
    mac t8132-j604 26.6.2 7.3.0-23-1-ARCH
    rm "$settings/"*
    [[ -z $how ]] || touch "$settings/touchid-on"
    touch "$off"
    OMARCHY_MAC_SLEEP_CONFIG=$broken_cfg "$default_helper" --needed ||
      fail "sep-readonly --needed with $broken sleep-config and off ($how) must succeed"
    OMARCHY_MAC_SLEEP_CONFIG=$broken_cfg "$default_helper" $how >"$work/log" 2>&1 ||
      fail "sep-readonly with $broken sleep-config and off ($how) must exit 0" "$(cat "$work/log")"
    [[ $(<"$mode") == "s2idle" && -e $root/run/omarchy-mac/sep-held-deep && ! -s $root/calls ]] ||
      fail "sep-readonly with $broken sleep-config and off ($how) must hold s2idle" "$(<"$mode") $(cat "$work/log")"
  done
  # Failed wake and normal start with broken sleep-config must hold s2idle before failing.
  for state in normal failed-wake; do
    mac t8132-j604 26.6.2 7.3.0-23-1-ARCH
    rm "$settings/"*
    if [[ $state == "failed-wake" ]]; then
      mkdir -p "$root/proc/sys/kernel/random" "$root/var/lib/omarchy-mac"
      echo now >"$root/proc/sys/kernel/random/boot_id"
      echo 'earlier 7.3.0-23-1-ARCH' >"$root/var/lib/omarchy-mac/deep-sleep-started"
    fi
    OMARCHY_MAC_SLEEP_CONFIG=$broken_cfg "$default_helper" --needed ||
      fail "sep-readonly --needed with $broken sleep-config ($state) must request start to hold s2idle"
    if OMARCHY_MAC_SLEEP_CONFIG=$broken_cfg "$default_helper" >"$work/log" 2>&1; then
      fail "sep-readonly with $broken sleep-config ($state) must not exit 0 without off" "$(cat "$work/log")"
    fi
    [[ $(<"$mode") == "s2idle" && -e $root/run/omarchy-mac/sep-held-deep && ! -s $root/calls ]] ||
      fail "sep-readonly with $broken sleep-config ($state) must hold s2idle before failing" "$(<"$mode") $(cat "$work/log")"
  done
  # Status reports off when turned off and unavailable otherwise; on refuses.
  mac t8132-j604 26.6.2 7.3.0-23-1-ARCH
  rm "$settings/"*
  touch "$off"
  out=$(OMARCHY_MAC_SLEEP_CONFIG=$broken_cfg "$default_helper" --status)
  [[ $out == $'off\tturned-off\tno\t'* ]] ||
    fail "status with $broken sleep-config and off must report turned-off" "$out"
  out=$(OMARCHY_MAC_SLEEP_CONFIG=$broken_cfg "$default_helper" --status without-off)
  [[ $out == $'unavailable\thelper\tno\t'* ]] ||
    fail "status without-off with $broken sleep-config must report unavailable" "$out"
  [[ $broken != "unreadable" ]] || chmod 644 "$broken_cfg"
done
pass 'missing, unreadable or half-upgraded sleep-config still honors off and holds s2idle in sep-readonly'

# After a failed read-only check leaves sep-readonly-probing behind, turning on
# Touch ID and starting sep-readonly by hand in the same boot must not select deep.
mac t8132-j713 26.6.2 7.3.0-23-1-ARCH
echo '[s2idle] deep' >"$mode"
mkdir -p "$root/sys/module/apple_sleep/parameters"
echo Y >"$root/sys/module/apple_sleep/parameters/deep"
sed -i 's/xart_writes=0/xart_writes=1/' "$root/diag/policy"
if "$opt_in_helper" >"$work/log" 2>&1; then
  fail 'J713 read-only start with xart_writes=1 must fail' "$(cat "$work/log")"
fi
[[ -e $root/run/omarchy-mac/sep-readonly-probing && $(<"$mode") == '[s2idle] deep' ]] ||
  fail 'failed read-only check must leave sep-readonly-probing and s2idle' "$(<"$mode")"
touch "$settings/touchid-on"
if "$opt_in_helper" --needed; then
  fail 'Touch ID must not request deep sleep after a failed read-only check in the same boot'
fi
"$opt_in_helper" >"$work/log" 2>&1 || fail 'Touch ID start after a failed read-only check must exit cleanly' "$(cat "$work/log")"
[[ $(<"$mode") == '[s2idle] deep' ]] ||
  fail 'Touch ID must not select deep after a failed read-only check in the same boot' "$(<"$mode") $(cat "$work/log")"
pass 'Touch ID does not select deep after a failed read-only check in the same boot'

# J293 requires system firmware 27.0+ (iboot1-version >= 20457.1.29) across
# read-only and Touch ID paths (aurora-silicon/linux#8329).
set_iboot1() {
  rm -f "$tree/chosen/asahi,iboot1-version" "$tree/chosen/aurora,iboot1-version"
  [[ $1 == "__MISSING__" ]] || printf '%s\0' "$1" >"$tree/chosen/${2:-asahi},iboot1-version"
}
for bad in '__MISSING__' 'unknown' '' 'iBoot-13822.81.10' 'mBoot-18000.161.10' \
  'mBoot-20457.0.99' 'mBoot-20457.1.28' 'xBoot-20457.61.4'; do
  mac t8103-j293 13.5 7.3.0-22-1-ARCH
  set_iboot1 "$bad"
  helper=$opt_in_helper
  if loads "t8103-j293 opted in with iboot1=$bad"; then
    fail "t8103-j293 opted in with iboot1=$bad must not load SEP for sleep"
  fi
  [[ $(<"$mode") == "s2idle" ]] ||
    fail "t8103-j293 opted in with iboot1=$bad must select s2idle" "$(<"$mode")"
  grep -q 'update macOS on this Mac' "$work/log" ||
    fail "t8103-j293 refusal ($bad) must tell the owner to update macOS" "$(cat "$work/log")"
  mac t8103-j293 13.5 7.3.0-22-1-ARCH
  rm "$settings/"*
  set_iboot1 "$bad"
  helper=$default_helper
  if "$helper" --needed; then
    fail "t8103-j293 default without opt-in and iboot1=$bad must not need start"
  fi
  touchid_mac t8103-j293 13.5 7.3.0-22-1-ARCH
  set_iboot1 "$bad"
  "$shipped_helper" --needed ||
    fail "t8103-j293 with Touch ID and iboot1=$bad must run to refuse deep sleep"
  "$shipped_helper" >"$work/log" 2>&1 ||
    fail "t8103-j293 Touch ID refusal ($bad) must exit 0" "$(cat "$work/log")"
  if [[ $(<"$mode") != "s2idle" ]] || ! grep -q 'linux#8329' "$work/log"; then
    fail "t8103-j293 with Touch ID and iboot1=$bad must select s2idle and cite #8329" "$(<"$mode") $(cat "$work/log")"
  fi
done
for good in 'mBoot-20457.1.29|asahi' 'mBoot-20457.41.3|asahi' \
  'mBoot-20457.61.4|asahi' 'mBoot-20457.61.4|aurora' 'mBoot-22000.1.0|asahi'; do
  IFS='|' read -r ib pfx <<<"$good"
  mac t8103-j293 13.5 7.3.0-22-1-ARCH
  set_iboot1 "$ib" "$pfx"
  helper=$opt_in_helper
  one_load "t8103-j293 opted in with $pfx iboot1=$ib"
  [[ $(<"$mode") == "deep" ]] ||
    fail "t8103-j293 opted in with $pfx iboot1=$ib must restore deep" "$(<"$mode")"
  touchid_mac t8103-j293 13.5 7.3.0-22-1-ARCH
  set_iboot1 "$ib" "$pfx"
  if "$shipped_helper" --needed; then
    fail "t8103-j293 with Touch ID and $pfx iboot1=$ib must keep deep sleep"
  fi
done
# J313 with Touch ID on also requires 27.0+ system firmware (#8329), while
# read-only opt-in below 27.0 stays allowed as in #454.
# Let mode 000 make the firmware unreadable even when the test runs as root.
if (( EUID == 0 )); then
  sed -i '1c#!/usr/bin/env -S setpriv --bounding-set=-dac_override,-dac_read_search /bin/bash' "$shipped_helper"
fi
for bad in 'iBoot-13822.81.10' '__MISSING__' '__UNREADABLE__'; do
  touchid_mac t8103-j313 13.5 7.3.0-24-1-ARCH
  if [[ $bad == "__UNREADABLE__" ]]; then
    set_iboot1 'mBoot-20457.41.3'
    chmod 000 "$tree/chosen/asahi,iboot1-version"
  else
    set_iboot1 "$bad"
  fi
  "$shipped_helper" --needed ||
    fail "t8103-j313 with Touch ID and iboot1=$bad must run to refuse deep sleep"
  "$shipped_helper" >"$work/log" 2>&1 ||
    fail "t8103-j313 Touch ID refusal ($bad) must exit 0" "$(cat "$work/log")"
  if [[ $(<"$mode") != "s2idle" ]] || ! grep -q 'linux#8329' "$work/log"; then
    fail "t8103-j313 with Touch ID and iboot1=$bad must select s2idle and cite #8329" "$(<"$mode") $(cat "$work/log")"
  fi
  echo 's2idle [deep]' >"$mode"
  status_out=$("$shipped_helper" --status)
  [[ $status_out == $'unavailable\tmodel\tno\tit needs system firmware 27.0 or newer; update macOS on this Mac (deep sleep can fail to wake before system firmware 27.0 (aurora-silicon/linux#8329))' ]] ||
    fail "t8103-j313 Touch ID status ($bad) mismatch" "$status_out"
  if [[ $bad == "__UNREADABLE__" ]]; then chmod 644 "$tree/chosen/asahi,iboot1-version"; fi
  # Read-only opt-in below 27.0 stays unchanged from main.
  mac t8103-j313 13.5 7.3.0-24-1-ARCH
  if [[ $bad == "__UNREADABLE__" ]]; then
    set_iboot1 'mBoot-20457.41.3'
    chmod 000 "$tree/chosen/asahi,iboot1-version"
  else
    set_iboot1 "$bad"
  fi
  helper=$shipped_helper
  one_load "t8103-j313 read-only opt-in with iboot1=$bad"
  [[ $(<"$mode") == "deep" && ! -e $root/run/omarchy-mac/sep-deep-by-default ]] ||
    fail "t8103-j313 read-only opt-in with iboot1=$bad must still sleep deeply" "$(<"$mode")"
  if [[ $bad == "__UNREADABLE__" ]]; then chmod 644 "$tree/chosen/asahi,iboot1-version"; fi
done
for good in 'mBoot-20457.1.29|asahi' 'mBoot-20457.41.3|asahi' 'mBoot-20457.61.4|aurora'; do
  IFS='|' read -r ib pfx <<<"$good"
  touchid_mac t8103-j313 13.5 7.3.0-24-1-ARCH
  set_iboot1 "$ib" "$pfx"
  if "$shipped_helper" --needed; then
    fail "t8103-j313 with Touch ID and $pfx iboot1=$ib must keep deep sleep"
  fi
  "$shipped_helper" >"$work/log" 2>&1 ||
    fail "t8103-j313 with Touch ID and $pfx iboot1=$ib must exit 0" "$(cat "$work/log")"
  [[ $(<"$mode") == 's2idle [deep]' ]] ||
    fail "t8103-j313 with Touch ID and $pfx iboot1=$ib must leave deep selected" "$(<"$mode")"
done
# A touchid_sleep_faults row with both sys-firmware and kernel checks both.
both_helper=$work/sep-readonly-both-fault
sed 's|^j313,j293 t8103 20457\.1\.29 - .*|&\nj999 t8103 20457.1.29 7.3.0-24 combined sysfw and kernel fault|' \
  "$shipped_helper" >"$both_helper"
chmod +x "$both_helper"
touchid_mac t8103-j313 13.5 7.3.0-24-1-ARCH
printf 'apple,j999\0apple,t8103\0apple,arm-platform\0' >"$tree/compatible"
set_iboot1 'iBoot-13822.81.10'
"$both_helper" --needed || fail 'combined fault row must trigger on old system firmware'
"$both_helper" >"$work/log" 2>&1
[[ $(<"$mode") == "s2idle" ]] && grep -q 'combined sysfw and kernel fault' "$work/log" ||
  fail 'combined fault row must select s2idle on old system firmware' "$(<"$mode") $(cat "$work/log")"
echo 's2idle [deep]' >"$mode"
status_out=$("$both_helper" --status)
[[ $status_out == $'unavailable\tmodel\tno\t'*'combined sysfw and kernel fault'* ]] ||
  fail 'combined fault row must report model fault on old system firmware' "$status_out"
touchid_mac t8103-j313 13.5 7.3.0-23-1-ARCH
printf 'apple,j999\0apple,t8103\0apple,arm-platform\0' >"$tree/compatible"
set_iboot1 'mBoot-20457.41.3'
"$both_helper" --needed || fail 'combined fault row must still check kernel after system firmware passes'
"$both_helper" >"$work/log" 2>&1
[[ $(<"$mode") == "s2idle" ]] && grep -q 'before linux-aurora 7.3.0-24, combined sysfw and kernel fault' "$work/log" ||
  fail 'combined fault row must select s2idle on old kernel even with 27.0+ system firmware' "$(<"$mode") $(cat "$work/log")"
echo 's2idle [deep]' >"$mode"
status_out=$("$both_helper" --status)
[[ $status_out == $'unavailable\tkernel\tno\tbefore linux-aurora 7.3.0-24, combined sysfw and kernel fault' ]] ||
  fail 'combined fault row must report kernel fault on old kernel' "$status_out"
touchid_mac t8103-j313 13.5 7.3.0-24-1-ARCH
printf 'apple,j999\0apple,t8103\0apple,arm-platform\0' >"$tree/compatible"
set_iboot1 'mBoot-20457.41.3'
if "$both_helper" --needed; then
  fail 'combined fault row must pass when both system firmware and kernel qualify'
fi
helper=$shipped_helper
pass 'J293 and J313 Touch ID require 27.0+ system firmware, and combined fault rows check both'

# With Touch ID on, [s2idle] deep, apple_sleep.deep=1, sep-deep-sleep, a ready
# enclave and no held/probing markers, touchid_may_select_deep() must never
# select deep while touchid_sleep_has_fault is active, and healthy cases must
# still select deep.
touchid_s2idle_deep_optin() {
  touchid_mac "$@"
  touch "$settings/sep-deep-sleep"
  echo '[s2idle] deep' >"$mode"
  mkdir -p "$root/sys/module/apple_sleep/parameters"
  echo Y >"$root/sys/module/apple_sleep/parameters/deep"
}
for kr in 7.3.0-22-1-ARCH 7.3.0-24-1-ARCH; do
  for bad in 'iBoot-13822.81.10' 'mBoot-20457.1.28' '__MISSING__'; do
    for t8103 in t8103-j313 t8103-j293; do
      touchid_s2idle_deep_optin "$t8103" 13.5 "$kr"
      set_iboot1 "$bad"
      if "$shipped_helper" --needed; then
        fail "$t8103 ($kr, iboot1=$bad) with Touch ID fault must not need start to select deep"
      fi
      "$shipped_helper" >"$work/log" 2>&1 ||
        fail "$t8103 ($kr, iboot1=$bad) with Touch ID fault must exit 0" "$(cat "$work/log")"
      [[ $(<"$mode") == '[s2idle] deep' && ! -s $root/calls ]] ||
        fail "$t8103 ($kr, iboot1=$bad) with Touch ID fault must not select deep" "$(<"$mode") $(cat "$work/log")"
      [[ $("$shipped_helper" --status) == $'unavailable\tmodel\tno\t'*'linux#8329'* ]] ||
        fail "$t8103 ($kr, iboot1=$bad) status must report unavailable (#8329)" "$("$shipped_helper" --status)"
    done
  done
  for t8103 in t8103-j313 t8103-j293; do
    touchid_s2idle_deep_optin "$t8103" 13.5 "$kr"
    set_iboot1 'mBoot-20457.1.29'
    "$shipped_helper" --needed ||
      fail "healthy $t8103 ($kr, 27.0+) with Touch ID and apple_sleep.deep=1 must need start"
    "$shipped_helper" >"$work/log" 2>&1 ||
      fail "healthy $t8103 ($kr, 27.0+) with Touch ID and apple_sleep.deep=1 must exit 0" "$(cat "$work/log")"
    [[ $(<"$mode") == "deep" && ! -s $root/calls ]] ||
      fail "healthy $t8103 ($kr, 27.0+) with Touch ID and apple_sleep.deep=1 must select deep" "$(<"$mode") $(cat "$work/log")"
  done
done
for m5air in t8142-j813 t8142-j815; do
  for kr in 7.3.0-22-1-ARCH 7.3.0-23-1-ARCH; do
    for dt_state in none magsafe; do
      touchid_s2idle_deep_optin "$m5air" 27.2 "$kr"
      magsafe_node t8142 "$dt_state"
      if "$shipped_helper" --needed; then
        fail "$m5air ($kr, dt=$dt_state) with Touch ID fault must not need start to select deep"
      fi
      "$shipped_helper" >"$work/log" 2>&1 ||
        fail "$m5air ($kr, dt=$dt_state) with Touch ID fault must exit 0" "$(cat "$work/log")"
      [[ $(<"$mode") == '[s2idle] deep' && ! -s $root/calls ]] ||
        fail "$m5air ($kr, dt=$dt_state) with Touch ID fault must not select deep" "$(<"$mode") $(cat "$work/log")"
      [[ $("$shipped_helper" --status) == $'unavailable\tkernel\tno\t'*'before linux-aurora 7.3.0-24'* ]] ||
        fail "$m5air ($kr, dt=$dt_state) status must report unavailable" "$("$shipped_helper" --status)"
    done
  done
  for dt_state in none usbc-only; do
    touchid_s2idle_deep_optin "$m5air" 27.2 7.3.0-24-1-ARCH
    magsafe_node t8142 "$dt_state"
    if "$shipped_helper" --needed; then
      fail "$m5air (7.3.0-24, dt=$dt_state) without live MagSafe property must not need start to select deep"
    fi
    "$shipped_helper" >"$work/log" 2>&1 ||
      fail "$m5air (7.3.0-24, dt=$dt_state) without live MagSafe property must exit 0" "$(cat "$work/log")"
    [[ $(<"$mode") == '[s2idle] deep' && ! -s $root/calls ]] ||
      fail "$m5air (7.3.0-24, dt=$dt_state) without live MagSafe property must not select deep" "$(<"$mode") $(cat "$work/log")"
    [[ $("$shipped_helper" --status) == $'unavailable\tkernel\tno\t'*'lacks the MagSafe charger fix'* ]] ||
      fail "$m5air (7.3.0-24, dt=$dt_state) status must report missing MagSafe fix" "$("$shipped_helper" --status)"
  done
  touchid_s2idle_deep_optin "$m5air" 27.2 7.3.0-24-1-ARCH
  magsafe_node t8142 magsafe
  "$shipped_helper" --needed ||
    fail "healthy $m5air (7.3.0-24, magsafe) with Touch ID and apple_sleep.deep=1 must need start"
  "$shipped_helper" >"$work/log" 2>&1 ||
    fail "healthy $m5air (7.3.0-24, magsafe) with Touch ID and apple_sleep.deep=1 must exit 0" "$(cat "$work/log")"
  [[ $(<"$mode") == "deep" && ! -s $root/calls ]] ||
    fail "healthy $m5air (7.3.0-24, magsafe) with Touch ID and apple_sleep.deep=1 must select deep" "$(<"$mode") $(cat "$work/log")"
done
for m4pro in t6040-j614s t6040-j616s; do
  for fw in 26.6.2 27.2; do
    touchid_s2idle_deep_optin "$m4pro" "$fw" 7.3.0-23-1-ARCH
    if "$shipped_helper" --needed; then
      fail "$m4pro ($fw, 7.3.0-23) with Touch ID fault must not need start to select deep"
    fi
    "$shipped_helper" >"$work/log" 2>&1 ||
      fail "$m4pro ($fw, 7.3.0-23) with Touch ID fault must exit 0" "$(cat "$work/log")"
    [[ $(<"$mode") == '[s2idle] deep' && ! -s $root/calls ]] ||
      fail "$m4pro ($fw, 7.3.0-23) with Touch ID fault must not select deep" "$(<"$mode") $(cat "$work/log")"
    [[ $("$shipped_helper" --status) == $'unavailable\tkernel\tno\t'*'linux#7901'* ]] ||
      fail "$m4pro ($fw, 7.3.0-23) status must report unavailable (#7901)" "$("$shipped_helper" --status)"
    # A default Mac needs no opt-in file.
    for chosen in yes no; do
      touchid_s2idle_deep_optin "$m4pro" "$fw" 7.3.0-24-1-ARCH
      [[ $chosen == "yes" ]] || rm "$settings/sep-deep-sleep"
      "$shipped_helper" --needed ||
        fail "healthy $m4pro ($fw, 7.3.0-24) with Touch ID and apple_sleep.deep=1 (opt-in file: $chosen) must need start"
      "$shipped_helper" >"$work/log" 2>&1 ||
        fail "healthy $m4pro ($fw, 7.3.0-24) with Touch ID and apple_sleep.deep=1 (opt-in file: $chosen) must exit 0" "$(cat "$work/log")"
      [[ $(<"$mode") == "deep" && ! -s $root/calls ]] ||
        fail "healthy $m4pro ($fw, 7.3.0-24) with Touch ID and apple_sleep.deep=1 (opt-in file: $chosen) must select deep" "$(<"$mode") $(cat "$work/log")"
    done
  done
done
pass 'touchid_may_select_deep refuses deep sleep while a Touch ID fault is active and still selects deep on healthy Macs'

# From 7.3.0-24, moving M4 MacBook Pros from 26.6.2 to 27.2 must never lose
# default deep sleep.
helper=$shipped_helper
for m4 in t8132-j604 t6040-j614s t6040-j616s t6041-j614c t6041-j616c; do
  default_mac "$m4" 26.6.2 7.3.0-24-1-ARCH
  if "$helper" --needed; then
    default_mac "$m4" 27.2 7.3.0-24-1-ARCH
    "$helper" --needed ||
      fail "$m4 is default on 26.6.2/7.3.0-24 and must also be default on 27.2/7.3.0-24"
    one_load "$m4 parity check on 27.2/7.3.0-24"
    [[ $(<"$mode") == "deep" && -e $root/run/omarchy-mac/sep-deep-by-default ]] ||
      fail "$m4 is default on 26.6.2/7.3.0-24 and must sleep deeply by default on 27.2/7.3.0-24"
  fi
done
helper=$opt_in_helper
pass 'from 7.3.0-24, every M4 MacBook Pro that defaults to deep sleep on 26.6.2 also defaults on 27.2'
