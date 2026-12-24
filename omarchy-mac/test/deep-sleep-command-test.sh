#!/bin/bash
set -euo pipefail
source "$(dirname "$0")/base-test.sh"
unset PLATFORM
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
"$ROOT/install" "$work/stage"
tool=$work/stage/usr/bin/omarchy-mac-deep-sleep
[[ -x $tool ]] || fail 'omarchy-mac-deep-sleep is installed executable'
export OMARCHY_MAC_SEP_ROOT=$work/root
root=$OMARCHY_MAC_SEP_ROOT
settings=$root/etc/omarchy-mac
mode=$root/sys/power/mem_sleep
driver=$root/sys/bus/platform/drivers/apple_sep
stamp=$root/run/omarchy-mac/sep-readonly
shipped=$work/stage/usr/lib/omarchy-mac/sep-readonly
# The same table with every row that may sleep deeply as opt-in, or as default.
for state in opt-in default; do
  sed '/^sleep_models/,/^}/s/^\(j[^ ]* t[^ ]* [^ ]* [^ ]* [^ ]*\) \(opt-in\|default\)/\1 '$state'/' "$shipped" >"$work/$state"
  chmod +x "$work/$state"
done
mkdir "$work/bin"
stub_apple_predicate "$work/bin"
printf '#!/bin/bash\necho "${PLATFORM:-aarch64-apple}"\n' >"$work/bin/omarchy-hw-platform"
printf '#!/bin/bash\necho "$*" >>"%s/sudo"\nexec "$@"\n' "$work" >"$work/bin/sudo"
chmod +x "$work/bin/"*
export PATH="$work/bin:$PATH"

# mac BOARD CHIP FIRMWARE KERNEL ROWS: a Mac just started, light sleep selected.
mac() {
  rm -rf "$root"
  : >"$work/sudo"
  mkdir -p "$root/proc/device-tree/chosen" "$root/proc/sys/kernel" "$root/usr/lib/modules/$4" "$root/sys/power" "$root/sys/devices/system/cpu"
  printf 'apple,%s\0apple,%s\0' "$1" "$2" >"$root/proc/device-tree/compatible"
  printf '%s\0' "$3" >"$root/proc/device-tree/chosen/asahi,os-fw-version"
  touch "$root/proc/device-tree/chosen/aurora,s2r-mailbox" "$root/proc/cmdline"
  echo 0-7 >"$root/sys/devices/system/cpu/present"
  echo "$4" >"$root/proc/sys/kernel/osrelease"
  echo linux-aurora >"$root/usr/lib/modules/$4/pkgbase"
  echo '[s2idle] deep' >"$mode"
  export OMARCHY_MAC_SEP_HELPER=$work/$5
}
j604() { mac j604 t8132 26.6.2 "7.3.0-${2:-22}-1-ARCH" "$1"; }
# What the loader leaves after a good start: a bound driver, its stamp and deep.
running() {
  mkdir -p "$driver/396400000.sep/diag" "${stamp%/*}"
  echo attached >"$driver/396400000.sep/diag/attach"
  if [[ ${1:-} != "foreign" ]]; then echo '396400000.sep 1:1' >"$stamp"; fi
  echo 's2idle [deep]' >"$mode"
}
touchid() {
  running foreign
  mkdir -p "$settings"
  touch "$settings/touchid-on"
}
# expect NAME STATE CODE RESTART TEXT: both forms of status, which change nothing.
expect() {
  local before json line
  before=$(find "$root" -printf '%p %T@ %s\n' | sort)
  line=$("$tool" status) || fail "$1: status must exit cleanly"
  json=$("$tool" status --json) || fail "$1: status --json must exit cleanly"
  [[ $(wc -l <<<"$line") == 1 && $line == *"$5"* ]] || fail "$1 must say: $5" "$line"
  case $2 in
    on) [[ $line == "Deep sleep is on: "* ]] ;;
    off) [[ $line == "Deep sleep is off: "* ]] ;;
    unavailable) [[ $line == "Deep sleep is not available on this Mac: "* ]] ;;
  esac || fail "$1 must read as $2" "$line"
  python3 - "$json" "$2" "$3" "$4" <<'PY' || fail "$1: wrong JSON" "$json"
import json, sys
status = json.loads(sys.argv[1])
assert list(status) == ["state", "code", "restart_needed", "reason"], status
assert [status["state"], status["code"], status["restart_needed"]] == [sys.argv[2], sys.argv[3], sys.argv[4] == "yes"], status
assert status["reason"], status
PY
  [[ $("$tool") == "$line" ]] || fail "$1: status is the default"
  [[ $(find "$root" -printf '%p %T@ %s\n' | sort) == "$before" && ! -s $work/sudo ]] || fail "$1: status must change nothing and need no root"
}

j604 opt-in; expect 'an opt-in Mac' off not-chosen no 'available, but not turned on'
j604 default; expect 'a default Mac not started yet' off not-running yes 'Restart to start it'
j604 default; running; expect 'a default Mac' on default no 'the default on this Mac'
j604 opt-in; running; mkdir -p "$settings"; touch "$settings/sep-deep-sleep"; expect 'an owner who opted in' on chosen no 'you turned it on'
j604 opt-in; running foreign; expect "another tool's driver" on other-loader no 'another tool'
j604 default; echo 's2idle [deep]' >"$mode"; expect 'deep selected without an enclave' off not-running yes 'not running'
j604 default; running; echo failed >"$driver/396400000.sep/diag/attach"; expect 'a failed enclave' off not-running yes 'not running'
j604 default 21; expect 'an older kernel' unavailable model no 'needs linux-aurora 7.3.0-22 or newer'
mac j416s t6020 13.5 7.3.0-22-1-ARCH default; expect 'a model not tested yet' unavailable model no 'linux#5619'
mac j316s t6000 13.5 7.3.0-22-1-ARCH default; expect 'a model that restarts' unavailable model no 'have restarted'
j604 default; echo '[s2idle]' >"$mode"; expect 'a kernel without deep sleep' unavailable kernel no 'does not offer it'
j604 default; running; mkdir -p "$settings"; touch "$settings/no-deep-sleep"; expect 'the off switch' off turned-off no 'you turned it off'
j604 default; mkdir -p "$root/etc/systemd/sleep.conf.d"; running
printf '[Sleep]\nMemorySleepMode=s2idle\n' >"$root/etc/systemd/sleep.conf.d/own.conf"; expect 'light sleep in sleep.conf' off systemd no 'MemorySleepMode=s2idle'
j604 default; echo 'mem_sleep_default=s2idle' >"$root/proc/cmdline"; expect 'light sleep on the command line' off command-line no 'mem_sleep_default=s2idle'
j604 default; echo 'mem_sleep_default="a\b"' >"$root/proc/cmdline"; expect 'an odd command line' off command-line no 'mem_sleep_default="a\b"'
j604 default; mkdir -p "${stamp%/*}"; touch "${stamp%/*}/sep-sleep-gave-up"; expect 'deep sleep that gave up' off failed yes 'failed three times'
j604 opt-in; touchid; expect 'Touch ID on' on touch-id no "Touch ID's driver"
j604 opt-in 21; touchid; echo '[s2idle] deep' >"$mode"; expect 'Touch ID on a kernel with a known fault' unavailable kernel no 'linux#6746'
mac j414s t6020 13.5 7.3.0-22-1-ARCH opt-in; touchid; expect 'Touch ID on a model outside the table' on touch-id no "Touch ID's driver"
mac j415 t8112 13.5 7.3.0-23-1-ARCH opt-in; touchid; echo '[s2idle] deep' >"$mode"; expect 'Touch ID where its owner has to choose' off not-chosen no 'not turned on'
mac j493 t8112 13.5 7.3.0-23-1-ARCH opt-in; touchid; echo '[s2idle] deep' >"$mode"; expect 'Touch ID on an untested model' unavailable model no 'untested'
pass 'status says in one line, or in JSON, whether deep sleep is on and why, and changes nothing'

# Turning it on and off, on a Mac where it is the default and one where it isn't.
for rows in opt-in default; do
  j604 "$rows"
  if [[ $rows == "opt-in" ]]; then
    out=$("$tool" on) || fail 'turning deep sleep on must succeed' "$out"
    [[ $out == "Deep sleep is turned on. Restart this Mac to start it." && -f $settings/sep-deep-sleep ]] || fail 'on must opt in and ask for a restart' "$out"
  fi
  running
  [[ $("$tool" on) == "Deep sleep is already on; no restart is needed." ]] || fail "on must say when there is nothing to do ($rows)"
  out=$("$tool" off) || fail 'turning deep sleep off must succeed' "$out"
  [[ $out == "Deep sleep is off."*"no restart is needed." && -e $settings/no-deep-sleep && $(<"$mode") == "s2idle" ]] || fail "off must work at once ($rows)" "$out"
  echo '[s2idle] deep' >"$mode"
  if (( EUID != 0 )); then grep -q "^touch $settings/no-deep-sleep" "$work/sudo" || fail 'changes are made as root'; fi
  : >"$work/sudo"
  expect "deep sleep turned off ($rows)" off turned-off no 'you turned it off'
  out=$("$tool" on) || fail 'turning deep sleep on again must succeed' "$out"
  [[ $out == *"Restart this Mac to start it." && ! -e $settings/no-deep-sleep ]] || fail "on must remove the off switch ($rows)" "$out"
  if [[ $rows == "default" ]]; then [[ ! -e $settings/sep-deep-sleep ]] || fail 'a default Mac needs no opt-in file'; fi
done
# On must not claim what it can't do.
for scenario in unavailable command-line; do
  if [[ $scenario == "unavailable" ]]; then mac j416s t6020 13.5 7.3.0-22-1-ARCH opt-in; else j604 opt-in; echo 'mem_sleep_default=s2idle' >"$root/proc/cmdline"; fi
  if out=$("$tool" on 2>&1); then fail "on must fail where deep sleep can't start ($scenario)" "$out"; fi
  [[ $out == "Deep sleep is "@(not available|off)* ]] || fail "on must say why ($scenario)" "$out"
done
[[ ! -e $settings/no-deep-sleep ]] || fail 'on never leaves the off switch behind'
pass 'on and off change one file, say whether a restart is needed, and on admits what it cannot do'

for arguments in --help -h; do
  out=$("$tool" "$arguments") || fail "$arguments must succeed"
  [[ $out == "Usage: omarchy-mac-deep-sleep "* && $out == *"Back up macOS"* ]] || fail "$arguments must explain the command" "$out"
done
for arguments in 'start' 'on now' 'status --yaml' 'status --json more' 'off --json'; do
  rc=0
  # shellcheck disable=SC2086
  "$tool" $arguments >"$work/out" 2>&1 || rc=$?
  (( rc == 2 )) && grep -q '^Usage: ' "$work/out" || fail "'$arguments' must print the usage and fail"
done
if PLATFORM=x86 "$tool" status >"$work/out" 2>&1; then fail 'other platforms must be refused'; fi
grep -q 'only be chosen on Apple Silicon' "$work/out" || fail 'say why other platforms are refused'
pass 'the command explains itself and refuses other arguments and platforms'
