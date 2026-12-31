#!/bin/bash
set -euo pipefail
source "$(dirname "$0")/base-test.sh"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
"$ROOT/install" "$work/stage"
units=$work/stage/usr/lib/systemd/system
unit=omarchy-mac-m1-pro-sleep.service
helper=$work/stage/usr/lib/omarchy-mac/m1-pro-sleep
hook=$work/stage/usr/share/libalpm/hooks/90-omarchy-mac-m1-pro-sleep.hook

[[ -x $helper && $(readlink "$units/multi-user.target.wants/$unit") == "../$unit" ]] ||
  fail 'the package installs the sleep helper and starts it at boot'
for line in 'ConditionFirmware=device-tree-compatible(apple,t6000)' 'ExecCondition=/usr/bin/omarchy-hw-apple-silicon' \
  'ExecStart=/usr/lib/omarchy-mac/m1-pro-sleep' 'Before=sleep.target' 'Type=oneshot' 'TimeoutStartSec=30s' \
  'After=local-fs.target omarchy-mac-touchid-load.service omarchy-mac-sep-readonly.service'; do
  grep -Fxq "$line" "$units/$unit" || fail "missing unit directive: $line"
done
! grep -q '^ConditionPathExists' "$units/$unit" || fail 'Touch ID or a bound Secure Enclave never skips the unit'
if command -v systemd-analyze >/dev/null; then
  stub_systemd_boot_targets "$work/stage"
  printf '#!/bin/sh\nexit 0\n' >"$work/stage/usr/bin/omarchy-hw-apple-silicon"
  chmod +x "$work/stage/usr/bin/omarchy-hw-apple-silicon"
  systemd-analyze --root="$work/stage" verify --man=no "/usr/lib/systemd/system/$unit"
fi
pass 'the boot unit runs on T6000 only, before sleep, whatever Touch ID is set to'

grep -Fxq 'Target = usr/lib/omarchy-mac/m1-pro-sleep' "$hook" && grep -Fxq 'When = PostTransaction' "$hook" ||
  fail 'the hook runs after an install or upgrade that brings the helper'
grep -Fq "systemd-detect-virt --quiet --chroot || ! systemd-notify --booted || systemctl --quiet start $unit; true'" "$hook" ||
  fail 'the hook starts the unit only on a booted system and never fails the transaction'
exec_line=$(sed -n 's/^Exec = //p' "$hook")
hook_bin=$work/hook-bin
mkdir -p "$hook_bin"
for command in systemd-detect-virt systemd-notify; do
  printf '#!/bin/bash\nexit "${%s:-1}"\n' "$(tr a-z- A-Z_ <<<"$command")" >"$hook_bin/$command"
done
printf '#!/bin/bash\necho "systemctl $*" >>"$HOOK_CALLS"\nexit "${SYSTEMCTL_STATUS:-0}"\n' >"$hook_bin/systemctl"
chmod +x "$hook_bin/"*
# The Exec line is /usr/bin/sh -c '<script>': run that script as pacman would.
eval "hook_args=(${exec_line#/usr/bin/sh -c })"
hook_run() {
  : >"$work/hook-calls"
  env PATH="$hook_bin:/usr/bin:/bin" HOOK_CALLS="$work/hook-calls" "$@" sh -c "${hook_args[0]}" ||
    fail 'the hook never fails the transaction' "$*"
}
hook_run SYSTEMD_DETECT_VIRT=0
[[ ! -s $work/hook-calls ]] || fail 'the hook does nothing in a chroot' "$(cat "$work/hook-calls")"
hook_run SYSTEMD_DETECT_VIRT=1 SYSTEMD_NOTIFY=1
[[ ! -s $work/hook-calls ]] || fail 'the hook does nothing on an unbooted root' "$(cat "$work/hook-calls")"
hook_run SYSTEMD_DETECT_VIRT=1 SYSTEMD_NOTIFY=0
[[ $(<"$work/hook-calls") == "systemctl --quiet start $unit" ]] || fail 'the hook starts the unit on a booted system' "$(cat "$work/hook-calls")"
hook_run SYSTEMD_DETECT_VIRT=1 SYSTEMD_NOTIFY=0 SYSTEMCTL_STATUS=1
pass 'an install or upgrade applies the default without a reboot'

export OMARCHY_MAC_SLEEP_ROOT=$work/fixture
root=$OMARCHY_MAC_SLEEP_ROOT
tree=$root/proc/device-tree
mode=$root/sys/power/mem_sleep
opt_in=$root/etc/omarchy-mac/m1-pro-deep-sleep
driver=$root/sys/bus/platform/drivers/apple_sep
mkdir -p "$work/bin"
stub_apple_predicate "$work/bin"
cat >"$work/bin/omarchy-hw-platform" <<'STUB'
#!/bin/bash
echo "${PLATFORM:-aarch64-apple}"
STUB
# Nothing here may touch the Secure Enclave driver or wait for its partition.
for command in modprobe modinfo insmod rmmod udevadm; do
  printf '#!/bin/bash\necho "%s $*" >>"$OMARCHY_MAC_SLEEP_ROOT/calls"\n' "$command" >"$work/bin/$command"
done
chmod +x "$work/bin/"*
export PATH="$work/bin:$PATH"

# A J314s or J316s whose boot loader dropped absent cores, so the kernel's
# present CPUs count the real ones.
fixture() {
  local board=${1:-j314s} chip=${2:-t6000} cores=${3:-10} firmware=${4-13.5}
  rm -rf "$root"
  mkdir -p "$root/sys/power" "$root/sys/devices/system/cpu" "$tree/chosen" "$root/etc/omarchy-mac" "$driver"
  touch "$driver/bind" "$driver/unbind" "$driver/uevent"
  printf 'apple,%s\0apple,%s\0apple,arm-platform\0' "$board" "$chip" >"$tree/compatible"
  echo "0-$((cores - 1))" >"$root/sys/devices/system/cpu/present"
  [[ -z $firmware ]] || printf '%s\0' "$firmware" >"$tree/chosen/asahi,os-fw-version"
  echo 'root=UUID=1 rw quiet' >"$root/proc/cmdline"
  echo 's2idle [deep]' >"$mode"
  : >"$root/calls"
}
run() {
  "$helper" >"$work/out" 2>"$work/err" || fail "$1: the helper fails" "$(cat "$work/out" "$work/err")"
}

for board in j314s j316s; do
  for cores in 8 10; do
    fixture "$board" t6000 "$cores"
    run "$board-$cores"
    [[ $(<"$mode") == "s2idle" && -e $root/run/omarchy-mac/sep-held-deep ]] || fail "$board with $cores cores defaults to s2idle and notes held deep" "$(<"$mode")"
    [[ ! -s $root/calls && ! -s $work/err ]] || fail "$board loads nothing and warns of nothing" "$(cat "$root/calls" "$work/err")"
  done
done
pass 'every 14-inch and 16-inch M1 Pro defaults to s2idle'

for scenario in bound loaded touchid; do
  fixture
  case $scenario in
    bound) mkdir "$driver/396400000.sep" ;;
    loaded) mkdir -p "$root/sys/module/apple_sep/parameters" ;;
    touchid) touch "$root/etc/omarchy-mac/touchid-on" ;;
  esac
  run "$scenario"
  [[ $(<"$mode") == "s2idle" ]] || fail "$scenario still defaults to s2idle" "$(<"$mode")"
done
pass 'a bound or loaded Secure Enclave driver, or Touch ID, keeps the s2idle default'

# lib/sep-readonly's opt-in is enough once it has started the enclave.
for scenario in started not-started unbound no-opt-in default default-not-started turned-off default-turned-off; do
  fixture j314s t6000 8
  mkdir -p "$root/run/omarchy-mac"
  [[ $scenario == @(no-opt-in|default*) ]] || touch "$root/etc/omarchy-mac/sep-deep-sleep"
  [[ $scenario != default* ]] || touch "$root/run/omarchy-mac/sep-deep-by-default"
  [[ $scenario != *turned-off ]] || touch "$root/etc/omarchy-mac/no-deep-sleep" "$opt_in"
  [[ $scenario == *not-started ]] || echo '396400000.sep 1:1' >"$root/run/omarchy-mac/sep-readonly"
  [[ $scenario == "unbound" ]] || mkdir "$driver/396400000.sep"
  run "$scenario"
  if [[ $scenario == @(started|default) ]]; then expected='s2idle [deep]'; else expected=s2idle; fi
  [[ $(<"$mode") == "$expected" ]] || fail "sep-deep-sleep with the enclave $scenario must end in $expected" "$(<"$mode")"
done
pass 'the read-only startup opt-in or default alone keeps deep sleep, once its enclave is verified'

for scenario in platform m1-max m1 m2-pro no-tree; do
  fixture
  case $scenario in
    platform) export PLATFORM=x86 ;;
    m1-max) printf 'apple,j314c\0apple,t6001\0apple,arm-platform\0' >"$tree/compatible" ;;
    m1) printf 'apple,j313\0apple,t8103\0apple,arm-platform\0' >"$tree/compatible" ;;
    m2-pro) printf 'apple,j414s\0apple,t6020\0apple,arm-platform\0' >"$tree/compatible" ;;
    no-tree) rm "$tree/compatible" ;;
  esac
  run "$scenario"
  [[ $(<"$mode") == 's2idle [deep]' && ! -s $root/calls && ! -s $work/out ]] || fail "$scenario must stay untouched" "$(<"$mode")"
  unset PLATFORM
done
pass 'M1 Max, M1, other SoCs and other platforms keep their sleep mode'

for scenario in idle idle-only deep-only none; do
  fixture
  case $scenario in
    idle) echo '[s2idle] deep' >"$mode" ;;
    idle-only) echo '[s2idle]' >"$mode" ;;
    deep-only) echo '[deep]' >"$mode" ;;
    none) rm "$mode" ;;
  esac
  original=$(cat "$mode" 2>/dev/null || true)
  run "$scenario"
  [[ $(cat "$mode" 2>/dev/null || true) == "$original" && ! -s $work/err && ! -e $root/run/omarchy-mac/sep-held-deep ]] || fail "$scenario must stay as it is without noting held deep" "$(cat "$mode" "$work/err")"
done
fixture
echo '[s2idle]' >"$mode"
run 'no deep offered'
grep -qx 'This kernel offers this M1 Pro no deep sleep, so it uses s2idle.' "$work/out" ||
  fail 'a kernel that offers no deep sleep yet says so' "$(cat "$work/out")"
for bound in yes no; do
  fixture j314s t6000 10 13.5
  echo '[s2idle] deep' >"$mode"
  touch "$opt_in"
  [[ $bound == no ]] || mkdir "$driver/396400000.sep"
  run "opted in, s2idle current, driver bound: $bound"
  [[ $(<"$mode") == '[s2idle] deep' && ! -s $work/err ]] || fail "an opt-in leaves an s2idle already chosen alone (bound: $bound)" "$(cat "$mode" "$work/err")"
done
pass 'an s2idle already chosen, a kernel without s2idle and a missing mem_sleep are left alone'

# A sleep cut short before its post hook leaves a restore pending. An upgrade
# must apply the M1 Pro policy even though the SD card already chose s2idle.
sleep_hook=$work/stage/usr/lib/systemd/system-sleep/omarchy-mac-sep-sleep
for scenario in default unbound opted-in m1-max; do
  case $scenario in
    default) fixture j316s t6000 10 ;;
    unbound | opted-in) fixture j314s t6000 8; touch "$opt_in" ;;
    m1-max) fixture j314c t6001 10 ;;
  esac
  [[ $scenario == "unbound" ]] || mkdir "$driver/396400000.sep"
  card=$root/sys/block/mmcblk0
  mkdir -p "$card/holders"
  echo 179:0 >"$card/dev"
  touch "$card/holders/dm-1"
  OMARCHY_MAC_SEP_ROOT=$root "$sleep_hook" pre suspend 2>"$work/log"
  [[ $(<"$mode") == "s2idle" && -e $root/run/omarchy-mac/sep-sleep-spares-sd-card ]] || fail 'the first sleep must spare the SD card'
  echo '[s2idle] deep' >"$mode"
  rm "$card/holders/dm-1"
  run "update after a cut-short SD card sleep ($scenario)"
  OMARCHY_MAC_SEP_ROOT=$root "$sleep_hook" pre suspend 2>"$work/log"
  if [[ $scenario == @(default|unbound) ]]; then
    [[ $(<"$mode") == '[s2idle] deep' && -e $root/run/omarchy-mac/sep-held-deep ]] || fail "the update must prevent a stale restore ($scenario)" "$(<"$mode")"
  else
    [[ $(<"$mode") == "deep" ]] || fail "the update must allow a normal restore ($scenario)" "$(<"$mode")"
  fi
done
pass 'an interrupted SD card sleep cannot undo the M1 Pro default after an update'

# Opt-in with a bound Secure Enclave: the kernel's mode stays, with warnings
# where deep sleep has reset 10-core Macs.
check_opt_in() {
  local name=$1 expected=$2
  run "$name"
  [[ $(<"$mode") == 's2idle [deep]' && ! -s $root/calls ]] || fail "$name keeps the kernel's mode and loads nothing" "$(<"$mode")"
  grep -q "as the owner chose" "$work/out" || fail "$name says why it kept the mode" "$(cat "$work/out")"
  [[ $(grep -c '^Warning:' "$work/err" || true) == "$(wc -w <<<"$expected")" ]] || fail "$name warns $expected" "$(cat "$work/err")"
  for warning in $expected; do
    case $warning in
      stub) grep -q '10-core M1 Pro boots the macOS 13.5 stub' "$work/err" ;;
      untested) grep -q 'passed only with no display on (OS firmware 27.2)' "$work/err" ;;
    esac || fail "$name warns: $warning" "$(cat "$work/err")"
  done
  ! grep -qi 'safe' "$work/err" || fail "$name never calls deep sleep safe" "$(cat "$work/err")"
}
opt_in_bound() {
  fixture "$@"
  touch "$opt_in"
  mkdir "$driver/396400000.sep"
}

opt_in_bound j314s t6000 10 13.5
check_opt_in '10-core on 13.5' 'stub'

opt_in_bound j316s t6000 10 27.2
check_opt_in '10-core on 27.2' 'untested'
grep -q "this Mac's OS firmware: 27.2" "$work/err" || fail 'the warning names the OS firmware' "$(cat "$work/err")"

opt_in_bound j314s t6000 10 ''
check_opt_in '10-core, OS firmware unknown' 'untested'

for list in '0,1-9' '0-5,6,7-9'; do
  opt_in_bound j314s t6000 10 13.5
  echo "$list" >"$root/sys/devices/system/cpu/present"
  check_opt_in "present CPUs $list" 'stub'
done
for list in '0-7' '' 'garbage'; do
  opt_in_bound j314s t6000 10 13.5
  if [[ -n $list ]]; then echo "$list" >"$root/sys/devices/system/cpu/present"; else rm "$root/sys/devices/system/cpu/present"; fi
  check_opt_in "present CPUs '$list'" ''
done

opt_in_bound j314s t6000 8 13.5
mkdir -p "$tree"/cpus/cpu@{0,1,100,101,102,103,200,201,202,203}
check_opt_in '10-core started with nr_cpus=8' 'stub'

opt_in_bound j314s t6000 8 13.5
mkdir -p "$tree"/cpus/cpu@{0,1,100,101,102,103,200,201}
check_opt_in '8-core on 13.5' ''

opt_in_bound j314s t6000 8 13.5
mkdir "$driver/396400000.sep/diag"
echo attached >"$driver/396400000.sep/diag/attach"
check_opt_in 'successful attach' ''
echo failed >"$driver/396400000.sep/diag/attach"
run 'failed attach after binding'
[[ $(<"$mode") == "s2idle" && -e $root/run/omarchy-mac/sep-held-deep && ! -s $root/calls ]] ||
  fail 'a failed attach must hold back deep sleep without touching the driver' "$(<"$mode")"
grep -q 'Secure Enclave failed to attach' "$work/err" || fail 'the warning must distinguish a failed attach' "$(cat "$work/err")"
pass 'a driver that bound but failed to attach does not keep an M1 Pro in deep sleep'

fixture j316s t6000 10 13.5
mkdir "$driver/396400000.sep"
echo 'root=UUID=1 rw mem_sleep_default=deep quiet' >"$root/proc/cmdline"
check_opt_in 'mem_sleep_default on the command line' 'stub'
pass "with a bound Secure Enclave, the opt-in file or mem_sleep_default=deep keeps deep sleep, warning on 10-core Macs"

echo 'mem_sleep_default=deep mem_sleep_default=s2idle' >"$root/proc/cmdline"
run 'light sleep last'
[[ $(<"$mode") == "s2idle" ]] || fail 'a later s2idle cancels an earlier deep opt-in' "$(<"$mode")"
fixture j316s t6000 10 13.5
mkdir "$driver/396400000.sep"
echo 'mem_sleep_default=s2idle mem_sleep_default=deep' >"$root/proc/cmdline"
check_opt_in 'deep sleep last' 'stub'
fixture j316s t6000 10 13.5
mkdir "$driver/396400000.sep"
echo 'mem_sleep_default=deep mem_sleep_default=' >"$root/proc/cmdline"
check_opt_in 'an empty value leaves the earlier deep setting in effect' 'stub'
pass 'the last mem_sleep_default selects the sleep mode'

for command_line in 'mem_sleep_default=deep mem-sleep-default=s2idle' \
  'mem_sleep_default=deep mem_sleep_default=s2dle' \
  'mem_sleep_default=s2idle -- mem_sleep_default=deep' \
  'mem_sleep_default=deep mem_sleep_default="s2idle' \
  '"mem_sleep_default="deep""' \
  'quiet note="do not set mem_sleep_default=deep here"'; do
  fixture j316s t6000 10 13.5
  mkdir "$driver/396400000.sep"
  echo "$command_line" >"$root/proc/cmdline"
  run "$command_line"
  [[ $(<"$mode") == "s2idle" ]] || fail "no kernel opt-in: $command_line" "$(<"$mode")"
done
fixture j316s t6000 10 13.5
mkdir "$driver/396400000.sep"
echo 'note="ignore -- here" mem-sleep_default="deep" -- mem_sleep_default=s2idle' >"$root/proc/cmdline"
check_opt_in 'quoted kernel opt-in before init arguments' 'stub'
pass 'only kernel arguments can opt an M1 Pro in to deep sleep'

# An unbound opt-in still gets s2idle on kernels with their own fallback.
for scenario in file cmdline loaded touchid vanished; do
  fixture j314s t6000 8 13.5
  case $scenario in
    file) touch "$opt_in" ;;
    cmdline) echo 'root=UUID=1 rw mem_sleep_default=deep quiet' >"$root/proc/cmdline" ;;
    loaded) touch "$opt_in"; mkdir -p "$root/sys/module/apple_sep/parameters" ;;
    touchid) touch "$opt_in" "$root/etc/omarchy-mac/touchid-on" ;;
    vanished) touch "$opt_in"; ln -s ../gone "$driver/396400000.sep" ;;
  esac
  run "unbound $scenario"
  [[ $(<"$mode") == "s2idle" && ! -s $root/calls ]] || fail "an unbound opt-in ($scenario) still gets s2idle" "$(<"$mode")"
  grep -Fxq 'Warning: the owner opted in to deep sleep, but no Secure Enclave device is bound. Using s2idle.' "$work/err" ||
    fail "an unbound opt-in ($scenario) says why it was refused" "$(cat "$work/err")"
done
pass 'an opt-in with no bound Secure Enclave device is refused, and s2idle selected'

fixture j314s t6000 10 13.5
mkdir "$driver/396400000.sep"
echo 'root=UUID=1 rw nomem_sleep_default=deep quiet' >"$root/proc/cmdline"
run 'a lookalike parameter'
[[ $(<"$mode") == "s2idle" ]] || fail 'only mem_sleep_default= itself opts in' "$(<"$mode")"
for value in s2idle s2dle; do
  fixture j314s t6000 10 13.5
  mkdir "$driver/396400000.sep"
  echo "root=UUID=1 rw mem_sleep_default=$value quiet" >"$root/proc/cmdline"
  run "mem_sleep_default=$value"
  [[ $(<"$mode") == "s2idle" ]] || fail "only mem_sleep_default=deep opts in, not $value" "$(<"$mode")"
done
pass 'without an opt-in the opt-in paths never hide the s2idle default'

# An update may have replaced the helper before the shared parser.
fixture j316s t6000 10 13.5
mkdir "$driver/396400000.sep"
echo 'mem_sleep_default=deep' >"$root/proc/cmdline"
printf '#!/bin/bash\n' >"${helper%/*}/sleep-config"
run 'incomplete sleep-config'
[[ $(<"$mode") == "s2idle" ]] || fail 'a missing parser cannot opt in to deep sleep'
pass 'an incomplete sleep-config leaves the M1 Pro default in place'
