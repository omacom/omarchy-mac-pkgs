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
export OMARCHY_MAC_SLEEP_CONFIG=$work/stage/usr/lib/omarchy-mac/sleep-config
# The same table with every row that may sleep deeply as opt-in, or as default.
for state in opt-in default; do
  sed '/^sleep_models/,/^}/s/^\(j[^ ]* t[^ ]* [^ ]* [^ ]* [^ ]* [^ ]*\) \(opt-in\|default\)/\1 '$state'/' "$shipped" >"$work/$state"
  chmod +x "$work/$state"
  opposite=$([[ $state == opt-in ]] && echo default || echo opt-in)
  ! grep -Eq "^j[^ ]* t[^ ]* [^ ]* [^ ]* [^ ]* [^ ]* $opposite( |$)" < <(sed -n '/^sleep_models/,/^}/p' "$work/$state") ||
    fail "sed failed to rewrite sleep_models states to $state"
done
mkdir "$work/bin"
stub_apple_predicate "$work/bin"
printf '#!/bin/bash\necho "${PLATFORM:-aarch64-apple}"\n' >"$work/bin/omarchy-hw-platform"
printf '#!/bin/bash\necho "$*" >>"%s/sudo"\nexec "$@"\n' "$work" >"$work/bin/sudo"
cat >"$work/bin/modprobe" <<'STUB'
#!/bin/bash
[[ $* == "-c" ]] || exit 1
root=${0%/*}/../root
[[ ! -f $root/config ]] || cat "$root/config"
STUB
chmod +x "$work/bin/"*
export PATH="$work/bin:$PATH"

# mac BOARD CHIP FIRMWARE KERNEL ROWS: a Mac just started, light sleep selected.
mac() {
  rm -rf "$root"
  : >"$work/sudo"
  mkdir -p "$root/proc/device-tree/chosen" "$root/proc/sys/kernel" "$root/usr/lib/modules/$4" "$root/sys/power" "$root/sys/devices/system/cpu"
  printf 'apple,%s\0apple,%s\0' "$1" "$2" >"$root/proc/device-tree/compatible"
  printf '%s\0' "$3" >"$root/proc/device-tree/chosen/asahi,os-fw-version"
  printf 'mBoot-20457.41.3\0' >"$root/proc/device-tree/chosen/asahi,iboot1-version"
  touch "$root/proc/device-tree/chosen/aurora,s2r-mailbox" "$root/proc/cmdline"
  echo 0-7 >"$root/sys/devices/system/cpu/present"
  echo "$4" >"$root/proc/sys/kernel/osrelease"
  echo linux-aurora >"$root/usr/lib/modules/$4/pkgbase"
  echo '[s2idle] deep' >"$mode"
  export OMARCHY_MAC_SEP_HELPER=$work/$5
}
j604() {
  mac j604 t8132 26.6.2 "7.3.0-${2:-22}-1-ARCH" "$1"
  mkdir -p "$root/sys/module/apple_sleep/parameters"
  echo Y >"$root/sys/module/apple_sleep/parameters/deep"
}
# What the loader leaves after a good start: a bound driver, its stamp and deep.
running() {
  mkdir -p "$driver/396400000.sep/diag" "${stamp%/*}"
  echo attached >"$driver/396400000.sep/diag/attach"
  echo open >"$driver/396400000.sep/diag/keystore"
  echo awake >"$driver/396400000.sep/diag/sleep"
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
j604 default; expect 'a default Mac not started yet' off not-running yes 'restart this Mac to start it'
j604 default; running; expect 'a default Mac' on default no 'the default on this Mac'
j604 opt-in; running; mkdir -p "$settings"; touch "$settings/sep-deep-sleep"; expect 'an owner who opted in' on chosen no 'you turned it on'
j604 opt-in; running foreign; expect "another tool's driver" on other-loader no 'another tool'
j604 default; echo 's2idle [deep]' >"$mode"; expect 'deep selected without an enclave' off not-running yes 'restart this Mac'
for part in 'attach failed' 'keystore closed' 'sleep held'; do
  read -r file value <<<"$part"
  j604 default; running; echo "$value" >"$driver/396400000.sep/diag/$file"; expect "an enclave that isn't ready ($part)" off not-running yes 'restart this Mac'
done
j604 default; mkdir -p "${stamp%/*}"; echo 'the iBoot System Container is missing' >"${stamp%/*}/sep-not-started"
expect 'a start that failed' off not-started yes 'it could not start, because the iBoot System Container is missing'
j604 default; mkdir -p "${stamp%/*}"; echo 'the driver is unsupported. Disable any other loader and reboot.' >"${stamp%/*}/sep-not-started"
expect 'a reason that ends its own sentence' off not-started yes 'loader and reboot.'
[[ $("$tool" status) != *.. ]] || fail 'one full stop is enough'
# Started for an opt-in or the microphone that no longer asks for deep sleep.
mac j293 t8103 13.5 7.3.0-22-1-ARCH opt-in; running; expect 'an opt-in withdrawn since the start' on until-restart yes 'ends when you restart'
mac j313 t8103 13.5 7.3.0-21-1-ARCH opt-in; running; expect 'a mic-only stamp on a refused kernel with manual deep' unavailable model no 'needs linux-aurora 7.3.0-22 or newer'
if out=$("$tool" on 2>&1); then fail 'on must not write sep-deep-sleep for a refused kernel' "$out"; fi
[[ ! -e $settings/sep-deep-sleep ]] || fail 'a refused until-restart must not create sep-deep-sleep'
j604 default; running; expect 'an opt-in withdrawn on a default Mac' on default no 'the default on this Mac'
# lib/m1-pro-sleep keeps an M1 Pro with Touch ID on in light sleep.
for cores in 8 10; do
  mac j314s t6000 13.5 7.3.0-22-1-ARCH opt-in; touchid; echo '[s2idle] deep' >"$mode"; echo "0-$((cores - 1))" >"$root/sys/devices/system/cpu/present"
  if (( cores == 8 )); then why='while Touch ID is on'; else why='have restarted'; fi
  expect "a $cores-core M1 Pro with Touch ID on" unavailable model no "$why"
  if out=$("$tool" on 2>&1); then fail "on must refuse a $cores-core M1 Pro with Touch ID on" "$out"; fi
  [[ $out == *"$why"* && ! -e $settings/sep-deep-sleep ]] || fail "on must say why a $cores-core M1 Pro stays light" "$out"
done
# But not where the owner had chosen deep sleep there: on undoes off, and the next
# start agrees. A 10-core one stays refused.
for choice in file cmdline; do
  for cores in 8 10; do
    mac j314s t6000 13.5 7.3.0-22-1-ARCH opt-in; touchid; echo "0-$((cores - 1))" >"$root/sys/devices/system/cpu/present"
    if [[ $choice == "file" ]]; then touch "$settings/m1-pro-deep-sleep"; else echo mem_sleep_default=deep >"$root/proc/cmdline"; fi
    "$tool" off >/dev/null; echo '[s2idle] deep' >"$mode"
    if (( cores == 10 )); then
      if out=$("$tool" on 2>&1); then fail "on must refuse a 10-core M1 Pro with its own choice ($choice)" "$out"; fi
      [[ -e $settings/no-deep-sleep ]] || fail "a refusal must keep the off switch ($choice)"
      continue
    fi
    out=$("$tool" on 2>&1) || fail "on must undo off on an M1 Pro with its own choice ($choice)" "$out"
    [[ $out == *"Restart this Mac"* && ! -e $settings/no-deep-sleep && ! -e $settings/sep-deep-sleep ]] || fail "on must only remove the off switch ($choice)" "$out"
    echo 's2idle [deep]' >"$mode"
    OMARCHY_MAC_SLEEP_ROOT=$root "${shipped%/*}/m1-pro-sleep" >/dev/null 2>&1
    [[ $(<"$mode") == *"[deep]"* ]] || fail "the next start must keep the deep sleep that on promised ($choice)"
  done
done
mac j314s t6000 13.5 7.3.0-22-1-ARCH default; echo 0-9 >"$root/sys/devices/system/cpu/present"
if out=$("$tool" on 2>&1); then fail 'on must refuse a 10-core M1 Pro' "$out"; fi
j604 default 21; expect 'an older kernel' unavailable model no 'needs linux-aurora 7.3.0-22 or newer'
mac j493 t8112 13.5 7.3.0-23-1-ARCH default; expect 'a model not tested yet' unavailable model no 'untested'
mac j316s t6000 13.5 7.3.0-22-1-ARCH default; expect 'a model that restarts' unavailable model no 'have restarted'
j604 default; echo '[s2idle]' >"$mode"; expect 'a kernel without deep sleep' unavailable kernel no 'does not offer it'
j604 default; running; mkdir -p "$settings"; touch "$settings/no-deep-sleep"; expect 'the off switch' off turned-off no 'you turned it off'
j604 default; mkdir -p "$root/etc/systemd/sleep.conf.d"; running
printf '[Sleep]\nMemorySleepMode=s2idle\n' >"$root/etc/systemd/sleep.conf.d/own.conf"; expect 'light sleep in sleep.conf' off systemd no 'MemorySleepMode=s2idle'
printf '[Sleep]\nMemorySleepMode="deep" s2idle\n' >"$root/etc/systemd/sleep.conf.d/own.conf"
expect 'quoted deep sleep in sleep.conf' on default no 'the default on this Mac'
printf '[Sleep]\nMemorySleepMode=shallow deep\n' >"$root/etc/systemd/sleep.conf.d/own.conf"
expect 'fallback deep sleep in sleep.conf' on default no 'the default on this Mac'
printf '[Sleep]\nMemorySleepMode=shallow s2idle\n' >"$root/etc/systemd/sleep.conf.d/own.conf"
expect 'fallback light sleep in sleep.conf' off systemd no 'MemorySleepMode=s2idle'
printf '[Other]\nMemorySleepMode=s2idle\n' >"$root/etc/systemd/sleep.conf.d/own.conf"
expect 'MemorySleepMode outside [Sleep] is ignored' on default no 'the default on this Mac'
printf '[Sleep]\nMemorySleepMode=s2idle\nMemorySleepMode=\n' >"$root/etc/systemd/sleep.conf.d/own.conf"
expect 'reset MemorySleepMode in sleep.conf' on default no 'the default on this Mac'
rm -f "$root/etc/systemd/sleep.conf.d/"*.conf
printf '[Sleep]\nMemorySleepMode=deep\n' >"$root/etc/systemd/sleep.conf.d/10-a.conf"
printf '[Sleep]\nMemorySleepMode=s2idle\n' >"$root/etc/systemd/sleep.conf.d/20-b.conf"
expect 'later drop-in MemorySleepMode=s2idle replaces deep' off systemd no 'MemorySleepMode=s2idle'
printf '[Sleep]\nMemorySleepMode=s2idle\n' >"$root/etc/systemd/sleep.conf.d/10-a.conf"
printf '[Sleep]\nMemorySleepMode=deep\n' >"$root/etc/systemd/sleep.conf.d/20-b.conf"
expect 'later drop-in MemorySleepMode=deep replaces s2idle' on default no 'the default on this Mac'
"$tool" off >/dev/null
echo '[s2idle] deep' >"$mode"
"$tool" on >/dev/null && [[ ! -e $settings/no-deep-sleep ]] ||
  fail 'on must succeed when a later drop-in replaces MemorySleepMode=s2idle with deep'
echo 's2idle [deep]' >"$mode"
: >"$work/sudo"
printf '[Sleep]\nMemorySleepMode=deep\nMemorySleepMode=shallow s2idle\n' >"$root/etc/systemd/sleep.conf.d/10-a.conf"
rm -f "$root/etc/systemd/sleep.conf.d/20-b.conf"
expect 'later same-file MemorySleepMode replaces earlier value' off systemd no 'MemorySleepMode=s2idle'
printf '[Sleep]\n# /sys/power/mem_sleep mode\n# /etc/other.conf\nMemorySleepMode=s2idle\n' >"$root/etc/systemd/sleep.conf.d/10-a.conf"
expect 'comment starting with # / does not end [Sleep]' off systemd no 'MemorySleepMode=s2idle'
printf '[Sleep]\nMemorySleepMode=deep\n# /etc/systemd/sleep.conf\nMemorySleepMode=\n' >"$root/etc/systemd/sleep.conf.d/10-a.conf"
mkdir -p "$root/var/lib/omarchy-mac" "$root/proc/sys/kernel/random"
echo now >"$root/proc/sys/kernel/random/boot_id"
echo 'before 7.3.0-22-1-ARCH' >"$root/var/lib/omarchy-mac/deep-sleep-started"
expect 'comment matching sleep.conf path does not end [Sleep] or bypass did-not-wake' off did-not-wake no 'restarted or lost power'
rm -f "$root/var/lib/omarchy-mac/deep-sleep-started"
printf '[Sleep]\n# comment\n' >"$root/etc/systemd/sleep.conf.d/10-a.conf"
printf 'MemorySleepMode=s2idle\n' >"$root/etc/systemd/sleep.conf.d/20-b.conf"
expect 'drop-in without [Sleep] header does not inherit previous file section' on default no 'the default on this Mac'
rm -f "$root/etc/systemd/sleep.conf.d/20-b.conf"
mkdir -p "$root/etc/target"
printf 'MemorySleepMode=s2idle\n' >"$root/etc/target/real.conf"
ln -s /etc/target/real.conf "$root/etc/systemd/sleep.conf.d/20-link.conf"
expect 'symlink drop-in without [Sleep] header does not inherit previous file section' on default no 'the default on this Mac'
rm -f "$root/etc/systemd/sleep.conf.d/20-link.conf" "$root/etc/target/real.conf"
printf '[Sleep]\nMemorySleepMode=shallow \\\n# comment between continued lines\ndeep\n' >"$root/etc/systemd/sleep.conf.d/10-a.conf"
expect 'backslash continuation in sleep.conf joins lines' on default no 'the default on this Mac'
printf '[Sleep]\nMemorySleepMode=shallow \\\ns2idle\n' >"$root/etc/systemd/sleep.conf.d/10-a.conf"
expect 'backslash continuation in sleep.conf selects s2idle' off systemd no 'MemorySleepMode=s2idle'
rm -f "$root/etc/systemd/sleep.conf.d/"*.conf
printf '\xef\xbb\xbf[Sleep]\nMemorySleepMode=s2idle\n' >"$root/etc/systemd/sleep.conf.d/10-a.conf"
expect 'a UTF-8 BOM before the first section' off systemd no 'MemorySleepMode=s2idle'
printf '%s\n' '[Sleep]' 'Unused=\\' 'MemorySleepMode=s2idle' >"$root/etc/systemd/sleep.conf.d/10-a.conf"
expect 'a pair of backslashes ends the line' off systemd no 'MemorySleepMode=s2idle'
printf '%s\n' '[Sleep]' 'Unused=\\\' 'MemorySleepMode=s2idle' >"$root/etc/systemd/sleep.conf.d/10-a.conf"
expect 'an odd backslash continues the line' on default no 'the default on this Mac'
rm "$root/etc/systemd/sleep.conf.d/10-a.conf"
# Dangling symlinks are skipped (not treated as masks), matching systemd.
mkdir -p "$root/usr/lib/systemd/sleep.conf.d"
printf '[Sleep]\nMemorySleepMode=s2idle\n' >"$root/usr/lib/systemd/sleep.conf.d/10-x.conf"
ln -s /etc/gone "$root/etc/systemd/sleep.conf.d/10-x.conf"
expect 'dangling drop-in symlink does not mask lower s2idle' off systemd no 'MemorySleepMode=s2idle'
# A /dev/null symlink or same-name file in /etc masks/overrides the lower drop-in.
ln -sfn /dev/null "$root/etc/systemd/sleep.conf.d/10-x.conf"
expect '/dev/null drop-in symlink masks lower s2idle' on default no 'the default on this Mac'
rm -f "$root/etc/systemd/sleep.conf.d/10-x.conf"
printf '[Sleep]\nMemorySleepMode=deep\n' >"$root/etc/systemd/sleep.conf.d/10-x.conf"
expect 'same-name higher drop-in overrides lower s2idle' on default no 'the default on this Mac'
rm -rf "$root/usr/lib/systemd/sleep.conf.d" "$root/etc/systemd/sleep.conf.d/10-x.conf"
# /run and /usr/local/lib drop-in directories are read.
mkdir -p "$root/run/systemd/sleep.conf.d"
printf '[Sleep]\nMemorySleepMode=s2idle\n' >"$root/run/systemd/sleep.conf.d/10-run.conf"
expect '/run drop-in MemorySleepMode=s2idle is read' off systemd no 'MemorySleepMode=s2idle'
rm -rf "$root/run/systemd/sleep.conf.d"
mkdir -p "$root/usr/local/lib/systemd/sleep.conf.d"
printf '[Sleep]\nMemorySleepMode=s2idle\n' >"$root/usr/local/lib/systemd/sleep.conf.d/10-local.conf"
expect '/usr/local/lib drop-in MemorySleepMode=s2idle is read' off systemd no 'MemorySleepMode=s2idle'
rm -rf "$root/usr/local/lib/systemd/sleep.conf.d"
# Main sleep.conf precedence: /etc wins over /usr/lib, and a dangling /etc link falls through.
mkdir -p "$root/etc/systemd" "$root/usr/lib/systemd"
printf '[Sleep]\nMemorySleepMode=s2idle\n' >"$root/usr/lib/systemd/sleep.conf"
printf '[Sleep]\nMemorySleepMode=deep\n' >"$root/etc/systemd/sleep.conf"
expect 'higher main sleep.conf wins over lower main sleep.conf' on default no 'the default on this Mac'
ln -sfn /etc/gone "$root/etc/systemd/sleep.conf"
expect 'dangling main sleep.conf symlink falls through to /usr/lib' off systemd no 'MemorySleepMode=s2idle'
rm -f "$root/etc/systemd/sleep.conf" "$root/usr/lib/systemd/sleep.conf"
printf '[Other]\nMemorySleepMode=deep\n' >"$root/etc/systemd/sleep.conf.d/own.conf"
mkdir -p "$root/var/lib/omarchy-mac" "$root/proc/sys/kernel/random"
echo now >"$root/proc/sys/kernel/random/boot_id"
echo 'before 7.3.0-22-1-ARCH' >"$root/var/lib/omarchy-mac/deep-sleep-started"
expect 'MemorySleepMode=deep outside [Sleep] does not suppress did-not-wake' off did-not-wake no 'restarted or lost power'
j604 default; echo 'mem_sleep_default=s2idle' >"$root/proc/cmdline"; expect 'light sleep on the command line' off command-line no 'mem_sleep_default=s2idle'
j604 default; echo 'mem_sleep_default="a\b"' >"$root/proc/cmdline"; expect 'an odd command line' off command-line no 'mem_sleep_default="a\b"'
j604 default; printf 'mem_sleep_default=a\001b\n' >"$root/proc/cmdline"; expect 'a control character' off command-line no 'mem_sleep_default=a b'
j604 default; mkdir -p "${stamp%/*}"; touch "${stamp%/*}/sep-sleep-gave-up"; expect 'deep sleep that gave up' off failed yes 'failed three times'
started=$root/var/lib/omarchy-mac/deep-sleep-started
# did_not_wake KERNEL: a deep sleep in an earlier boot had no end.
did_not_wake() {
  mkdir -p "${started%/*}" "$root/proc/sys/kernel/random"
  echo now >"$root/proc/sys/kernel/random/boot_id"
  echo "before $1" >"$started"
}
j604 default; did_not_wake 7.3.0-22-1-ARCH; expect 'a Mac that restarted in deep sleep' off did-not-wake no 'restarted or lost power in its last deep sleep. To use it again, run omarchy-mac-deep-sleep on'
j604 opt-in; touchid; did_not_wake 7.3.0-22-1-ARCH; expect 'the same with Touch ID on' off did-not-wake no 'restarted or lost power'
mac j713 t8132 27.2 7.3.0-1-100-ARCH opt-in
running foreign
echo '[s2idle] deep' >"$mode"
did_not_wake 7.3.0-1-100-ARCH
expect 'a restart with another loader on unsupported firmware' unavailable did-not-wake no 'restarted or lost power'
if "$tool" on >"$work/out" 2>&1; then fail 'a failed wake must not make unsupported firmware eligible'; fi
[[ -e $started && ! -s $work/sudo ]] || fail 'a refusal must leave the failed wake in place'
j604 default; did_not_wake 7.3.0-21-1-ARCH; expect 'a restart on another kernel' off not-running yes 'restart this Mac'
j604 opt-in; touchid; expect 'Touch ID on' on touch-id no "Touch ID's driver"
j604 opt-in 21; touchid; echo '[s2idle] deep' >"$mode"; expect 'Touch ID on a kernel with a known fault' unavailable kernel no 'linux#6746'
mac j514s t6030 27.2 7.3.0-22-1-ARCH opt-in; touchid; expect 'Touch ID on a model outside the table' on touch-id no "Touch ID's driver"
mac j415 t8112 13.5 7.3.0-23-1-ARCH opt-in; touchid; echo '[s2idle] deep' >"$mode"; expect 'Touch ID where its owner has to choose' off not-chosen no 'not turned on'
mac j493 t8112 13.5 7.3.0-23-1-ARCH opt-in; touchid; echo '[s2idle] deep' >"$mode"; expect 'Touch ID on an untested model' unavailable model no 'untested'
for board in j413 j415; do
  mac "$board" t8112 13.5 7.3.0-23-1-ARCH opt-in
  export OMARCHY_MAC_SEP_HELPER=$shipped
  touchid
  chmod 0700 "$settings"
  expect "manually selected deep on $board" on until-restart yes 'ends when you restart'
  "$tool" on >/dev/null
  [[ -f $settings/sep-deep-sleep ]] || fail "on must save the choice on $board"
  [[ $(stat -c %a "$settings") == "700" ]] || fail 'on must keep private settings private'
  "$tool" off >/dev/null
  [[ $(stat -c %a "$settings") == "700" ]] || fail 'off must keep private settings private'
done
# Touch ID Macs whose kernel booted [s2idle] deep outside touchid_sleep_follows_row.
for case in 'j604 t8132 26.6.2 default kernel' 'j713 t8132 26.6.2 opt-in kernel' 'j616c t6041 26.6.2 opt-in kernel' 'j514s t6030 27.2 opt-in model' 'j704 t8142 26.6.2 opt-in model'; do
  read -r board chip fw rows code <<<"$case"
  mac "$board" "$chip" "$fw" 7.3.0-23-1-ARCH "$rows"
  touchid
  echo '[s2idle] deep' >"$mode"
  if [[ $code == "kernel" ]]; then why='suspend-to-idle is already selected'; else why='deep sleep'; fi
  expect "Touch ID with kernel-selected s2idle ($board)" unavailable "$code" no "$why"
  touch "$settings/no-deep-sleep"
  did_not_wake 7.3.0-23-1-ARCH
  if out=$("$tool" on 2>&1); then fail "on must refuse Touch ID with kernel-selected s2idle ($board)" "$out"; fi
  [[ -e $settings/no-deep-sleep && -e $started && ! -e $settings/sep-deep-sleep ]] ||
    fail "a refused on must keep protection files ($board)" "$out"
done
# With apple_sleep.deep=1 on an opt-in Touch ID Mac, on must write sep-deep-sleep.
mac j713 t8132 26.6.2 7.3.0-23-1-ARCH opt-in
touchid
echo '[s2idle] deep' >"$mode"
mkdir -p "$root/sys/module/apple_sleep/parameters"
echo Y >"$root/sys/module/apple_sleep/parameters/deep"
expect 'Touch ID with apple_sleep.deep=1 and no opt-in' off not-chosen no 'not turned on'
out=$("$tool" on 2>&1) || fail 'on must opt in when Touch ID needs sep-deep-sleep for apple_sleep.deep=1' "$out"
[[ -f $settings/sep-deep-sleep ]] || fail 'on must create sep-deep-sleep for Touch ID + apple_sleep.deep=1' "$out"
# Turning off a Touch ID Mac that booted in deep keeps the way back without sep-deep-sleep.
mac j713 t8132 26.6.2 7.3.0-23-1-ARCH opt-in
touchid
"$tool" off >/dev/null
echo '[s2idle] deep' >"$mode"
out=$("$tool" on 2>&1) || fail 'on must undo off on a Touch ID Mac that booted in deep' "$out"
[[ ! -e $settings/no-deep-sleep && ! -e $settings/sep-deep-sleep ]] ||
  fail 'on must not create sep-deep-sleep when Touch ID booted in deep' "$out"
# With apple_sleep.deep=1, turning off manual deep leaves sep-held-deep, yet next
# boot starts in s2idle and still needs sep-deep-sleep on an opt-in Touch ID Mac.
mac j713 t8132 26.6.2 7.3.0-23-1-ARCH opt-in
touchid
mkdir -p "$root/sys/module/apple_sleep/parameters"
echo Y >"$root/sys/module/apple_sleep/parameters/deep"
"$tool" off >/dev/null
: >"$work/sudo"
echo '[s2idle] deep' >"$mode"
rm -f "$settings/no-deep-sleep"
expect 'Touch ID with apple_sleep.deep=1 and sep-held-deep' off not-chosen no 'not turned on'
touch "$settings/no-deep-sleep"
out=$("$tool" on 2>&1) || fail 'on must opt in after off on a Touch ID Mac with apple_sleep.deep=1' "$out"
[[ ! -e $settings/no-deep-sleep && -f $settings/sep-deep-sleep ]] ||
  fail 'on must create sep-deep-sleep when Touch ID + apple_sleep.deep=1 has sep-held-deep' "$out"
# 8-core M1 Pro with Touch ID + m1-pro-deep-sleep + apple_sleep.deep=1 also needs sep-deep-sleep.
mac j314s t6000 13.5 7.3.0-23-1-ARCH opt-in
touchid
touch "$settings/m1-pro-deep-sleep"
echo '[s2idle] deep' >"$mode"
mkdir -p "$root/sys/module/apple_sleep/parameters"
echo Y >"$root/sys/module/apple_sleep/parameters/deep"
expect '8-core M1 Pro with Touch ID, m1-pro-deep-sleep and apple_sleep.deep=1' off not-chosen no 'not turned on'
out=$("$tool" on 2>&1) || fail 'on must opt in an 8-core M1 Pro with Touch ID and apple_sleep.deep=1' "$out"
[[ -f $settings/sep-deep-sleep ]] ||
  fail 'on must create sep-deep-sleep for 8-core M1 Pro + Touch ID + m1-pro-deep-sleep + apple_sleep.deep=1' "$out"
# Inverse: 8-core M1 Pro with Touch ID + m1-pro-deep-sleep whose kernel booted deep keeps deep without sep-deep-sleep.
mac j314s t6000 13.5 7.3.0-23-1-ARCH opt-in
touchid
touch "$settings/m1-pro-deep-sleep"
echo 's2idle [deep]' >"$mode"
"$tool" off >/dev/null
: >"$work/sudo"
echo '[s2idle] deep' >"$mode"
out=$("$tool" on 2>&1) || fail 'on must undo off on an 8-core M1 Pro with Touch ID that booted in deep' "$out"
[[ ! -e $settings/no-deep-sleep && ! -e $settings/sep-deep-sleep ]] ||
  fail 'on must not create sep-deep-sleep for 8-core M1 Pro + Touch ID that booted in deep' "$out"
# Touch ID with leftover apple_sleep.deep=1, deep selected and firmware outside the table:
# off then on must undo off cleanly instead of refusing as untested.
for unrow in 'j604 t8132 27.3' 'j415 t8112 27.2' 'j414c t6021 14.5'; do
  read -r board chip fw <<<"$unrow"
  mac "$board" "$chip" "$fw" 7.3.0-23-1-ARCH opt-in
  touchid
  mkdir -p "$root/sys/module/apple_sleep/parameters"
  echo Y >"$root/sys/module/apple_sleep/parameters/deep"
  echo 's2idle [deep]' >"$mode"
  "$tool" off >/dev/null
  echo '[s2idle] deep' >"$mode"
  out=$("$tool" on 2>&1) || fail "on must undo off with Touch ID + apple_sleep.deep=1 on unrowed firmware ($unrow)" "$out"
  [[ ! -e $settings/no-deep-sleep && ! -e $settings/sep-deep-sleep ]] ||
    fail "on must clear no-deep-sleep without sep-deep-sleep on unrowed firmware ($unrow)" "$out"
done
pass 'status says in one line, or in JSON, whether deep sleep is on and why, and changes nothing'

# Shipped table: J614c allows 27.2 as opt-in from 7.3.0-22 like J616c.
mac j614c t6041 27.2 7.3.0-22-1-ARCH opt-in
export OMARCHY_MAC_SEP_HELPER=$shipped
echo 's2idle [deep]' >"$mode"
expect 'shipped J614c on 27.2/7.3.0-22 is opt-in' off not-chosen no 'not turned on'
"$tool" on >/dev/null || fail 'shipped J614c on 27.2/7.3.0-22 must allow on'
[[ -f $settings/sep-deep-sleep ]] || fail 'shipped J614c on 27.2/7.3.0-22 must write sep-deep-sleep'
"$tool" off >/dev/null
: >"$work/sudo"
echo '[s2idle] deep' >"$mode"
expect 'off wins on shipped J614c on 27.2' off turned-off no 'you turned it off'
mac j614c t6041 27.2 7.3.0-21-1-ARCH opt-in
export OMARCHY_MAC_SEP_HELPER=$shipped
echo 's2idle [deep]' >"$mode"
expect 'shipped J614c on 27.2/7.3.0-21 needs 7.3.0-22' unavailable model no 'needs linux-aurora 7.3.0-22 or newer'
pass 'shipped J614c allows 27.2 as opt-in from 7.3.0-22 like J616c'

# A kernel can offer deep sleep without letting this loader select it.
mac j516s t6030 27.2 7.3.0-22-1-ARCH opt-in
expect 'deep offered but not selectable' unavailable kernel no 'suspend-to-idle is already selected'
if out=$("$tool" on 2>&1); then fail 'on must refuse a mode the loader cannot select' "$out"; fi
[[ ! -e $settings/sep-deep-sleep && ! -s $work/sudo ]] || fail 'a refused mode must not leave an opt-in'
mac j314s t6000 13.5 7.3.0-22-1-ARCH opt-in
expect 'an 8-core M1 Pro whose kernel selected s2idle' unavailable kernel no 'suspend-to-idle is already selected, by the kernel or since startup; if you just updated omarchy-mac, restart first'
if out=$("$tool" on 2>&1); then fail 'on must refuse an 8-core M1 Pro whose kernel selected s2idle' "$out"; fi
[[ $out == *"if you just updated omarchy-mac, restart first"* ]] ||
  fail 'on refusal on an 8-core M1 Pro without sep-held-deep must mention restarting after an update' "$out"
[[ ! -e $settings/sep-deep-sleep && ! -s $work/sudo ]] || fail 'a refused M1 Pro mode must not leave an opt-in'
echo 's2idle [deep]' >"$mode"
OMARCHY_MAC_SLEEP_ROOT=$root "${shipped%/*}/m1-pro-sleep" >/dev/null 2>&1
echo '[s2idle] deep' >"$mode"
expect 'an 8-core M1 Pro that m1-pro-sleep switched to s2idle' off not-chosen no 'available, but not turned on'
out=$("$tool" on 2>&1) || fail 'on must succeed after m1-pro-sleep switched an 8-core M1 Pro to s2idle' "$out"
[[ -f $settings/sep-deep-sleep ]] || fail 'on must opt in an 8-core M1 Pro after m1-pro-sleep' "$out"
mac j414s t6020 13.5 7.3.0-23-1-ARCH default
expect 'the same where deep sleep is the default' unavailable kernel no 'suspend-to-idle is already selected'
if out=$("$tool" on 2>&1); then fail 'on must not promise what the kernel refuses a default Mac' "$out"; fi
mac j516s t6030 27.2 7.3.0-22-1-ARCH opt-in
echo 's2idle [deep]' >"$mode"
expect 'deep selected on the same Mac' off not-chosen no 'available, but not turned on'
"$tool" off >/dev/null
echo '[s2idle] deep' >"$mode"
"$tool" on >/dev/null || fail 'off must be reversible when it changed the mode'
[[ ! -e $settings/no-deep-sleep && -f $settings/sep-deep-sleep ]] || fail 'on must restore the opt-in'

# Turning it on and off, on a Mac where it is the default and one where it isn't.
for rows in opt-in default; do
  j604 "$rows"
  if [[ $rows == "opt-in" ]]; then
    out=$("$tool" on) || fail 'turning deep sleep on must succeed' "$out"
    [[ $out == "Deep sleep is turned on. Restart this Mac to start it." && -f $settings/sep-deep-sleep ]] || fail 'on must opt in and ask for a restart' "$out"
  fi
  running
  [[ $("$tool" on) == "Deep sleep is on; no restart is needed." ]] || fail "on must say when there is nothing to do ($rows)"
  out=$("$tool" off) || fail 'turning deep sleep off must succeed' "$out"
  [[ $out == "Deep sleep is off."*"no restart is needed." && -e $settings/no-deep-sleep && $(<"$mode") == "s2idle" ]] || fail "off must work at once ($rows)" "$out"
  echo '[s2idle] deep' >"$mode"
  if (( EUID != 0 )); then [[ $(grep -c '^sh -c' "$work/sudo") == $(grep -c . "$work/sudo") && $(grep -c . "$work/sudo") -ge 1 ]] || fail 'changes are made as root' "$(cat "$work/sudo")"; fi
  : >"$work/sudo"
  expect "deep sleep turned off ($rows)" off turned-off no 'you turned it off'
  out=$("$tool" on) || fail 'turning deep sleep on again must succeed' "$out"
  [[ $out == *"Restart this Mac to start it." && ! -e $settings/no-deep-sleep ]] || fail "on must remove the off switch ($rows)" "$out"
  if [[ $rows == "default" ]]; then [[ ! -e $settings/sep-deep-sleep ]] || fail 'a default Mac needs no opt-in file'; fi
done
# The s2idle that off chose isn't the kernel's, so the way back stays open.
for rows in opt-in default; do
  mac j604 t8132 26.6.2 7.3.0-22-1-ARCH "$rows"
  running
  "$tool" off >/dev/null
  echo '[s2idle] deep' >"$mode"
  for again in once twice; do
    out=$("$tool" on 2>&1) || fail "on must work after off, also $again ($rows)" "$out"
    [[ $out == "Deep sleep is turned on. Restart this Mac to start it." ]] || fail "on must ask for a restart, also $again ($rows)" "$out"
    [[ $("$tool") == "Deep sleep is off: restart this Mac to start it." ]] || fail "status must agree with on ($rows)" "$("$tool")"
  done
done
# Off works without its note, but not without the sleep mode.
j604 default; running; rm -r "${stamp%/*}"; touch "${stamp%/*}"
out=$("$tool" off 2>&1) || fail 'off must work when its note cannot be written' "$out"
[[ $out == "Deep sleep is off."* && $(<"$mode") == "s2idle" && -e $settings/no-deep-sleep ]] || fail 'a missing note must not change what off does or says' "$out"
if (( EUID != 0 )); then
  j604 default; running; chmod a-w "$mode"
  if out=$("$tool" off 2>&1); then fail 'off must fail if light sleep cannot be selected' "$out"; fi
fi
# A Mac that restarted in deep sleep gets another try when its owner asks.
for rows in opt-in default touchid; do
  for turned_off in no yes; do
    j604 "${rows/touchid/opt-in}"
    if [[ $rows == "touchid" ]]; then touchid; echo '[s2idle] deep' >"$mode"; fi
    mkdir -p "$settings"
    did_not_wake 7.3.0-22-1-ARCH
    [[ $turned_off == "no" ]] || touch "$settings/no-deep-sleep"
    out=$("$tool" on) || fail "on must succeed after a restart in deep sleep ($rows)" "$out"
    [[ $out == "Deep sleep is turned on. Restart this Mac to start it." && ! -e $started && ! -e $settings/no-deep-sleep ]] || fail "on must forget the restart in deep sleep ($rows)" "$out"
  done
done
# Beside another tool's loader, on must agree with the notice, before the first
# sleep of this start (deep still selected) and after it.
for board in 'j713 t8132 27.2 7.3.0-1-100-ARCH' 'j416c t6021 13.5 7.3.0-23-1-ARCH' 'j713 t8132 26.6.2 7.3.0-23-1-ARCH'; do
  for selected in 's2idle [deep]' '[s2idle] deep'; do
    for turned_off in no yes; do
      # shellcheck disable=SC2086
      mac $board opt-in
      running foreign
      echo "$selected" >"$mode"
      mkdir -p "$settings"
      did_not_wake "${board##* }"
      [[ $turned_off == "no" ]] || touch "$settings/no-deep-sleep"
      before=$(ls -A "$settings")
      [[ $turned_off == "yes" ]] || expect "another loader's failed wake ($board, $selected)" unavailable did-not-wake no 'Omarchy cannot turn deep sleep on'
      if out=$("$tool" on 2>&1); then fail "on must refuse after another loader's failed wake ($board, $selected, off: $turned_off)" "$out"; fi
      [[ -e $started && $(ls -A "$settings") == "$before" && ! -s $work/sudo ]] || fail "a refused on must keep the note ($board, $selected, off: $turned_off)" "$out"
    done
  done
done
# With Touch ID on, where the kernel has a fault or the Mac is an M1 Pro, and with
# the off switch made by hand: deep is still selected, but on must not clear a thing.
for board in 'j604 t8132 26.6.2 7.3.0-21-1-ARCH' 'j614s t6040 26.6.2 7.3.0-23-1-ARCH' 'j316s t6000 13.5 7.3.0-23-1-ARCH'; do
  for kept in note off; do
    # shellcheck disable=SC2086
    mac $board opt-in
    touchid
    if [[ $kept == "note" ]]; then did_not_wake "${board##* }"; else touch "$settings/no-deep-sleep"; fi
    if out=$("$tool" on 2>&1); then fail "on must refuse with Touch ID on ($board, $kept)" "$out"; fi
    [[ ( $kept == "note" && -e $started ) || ( $kept == "off" && -e $settings/no-deep-sleep ) ]] || fail "a refused on must change nothing with Touch ID on ($board, $kept)" "$out"
  done
done
for board in 'j713 t8132 27.2 7.3.0-1-100-ARCH' 'j416c t6021 13.5 7.3.0-23-1-ARCH' 'j713 t8132 26.6.2 7.3.0-23-1-ARCH'; do
  # shellcheck disable=SC2086
  mac $board opt-in
  running foreign
  mkdir -p "$settings"
  touch "$settings/no-deep-sleep"
  if out=$("$tool" on 2>&1); then fail "on must refuse beside another loader with the off switch made by hand ($board)" "$out"; fi
  [[ -e $settings/no-deep-sleep ]] || fail "a refused on must keep the off switch ($board)" "$out"
done
# An opt-in from before the other loader changes nothing: ours would still fail.
mac j713 t8132 26.6.2 7.3.0-23-1-ARCH opt-in
running foreign
mkdir -p "$settings"
touch "$settings/sep-deep-sleep"
did_not_wake 7.3.0-23-1-ARCH
echo '[s2idle] deep' >"$mode"
touch "${stamp%/*}/sep-held-deep"
expect 'an old opt-in beside another loader' unavailable did-not-wake no 'something else already started'
if out=$("$tool" on 2>&1); then fail 'on must refuse with an old opt-in beside another loader' "$out"; fi
[[ -e $started ]] || fail 'a refused on must keep the note with an old opt-in' "$out"
# Without another loader, on is the way back, and the notice says so.
mac j713 t8132 26.6.2 7.3.0-23-1-ARCH opt-in
did_not_wake 7.3.0-23-1-ARCH
mkdir -p "${stamp%/*}"
touch "${stamp%/*}/sep-held-deep"
expect 'an opt-in Mac without another loader' off did-not-wake no 'run omarchy-mac-deep-sleep on'
# Where the kernel itself chose light sleep, a restart brings no deep sleep.
for rows in opt-in default; do
  mac j713 t8132 26.6.2 7.3.0-23-1-ARCH "$rows"
  did_not_wake 7.3.0-23-1-ARCH
  expect "a failed wake where the kernel now chooses light sleep ($rows)" unavailable did-not-wake no 'suspend-to-idle is already selected'
  if out=$("$tool" on 2>&1); then fail "on must not promise what the kernel refuses after a failed wake ($rows)" "$out"; fi
  [[ -e $started && ! -e $settings/sep-deep-sleep ]] || fail "a refused on must change nothing there ($rows)" "$out"
done
# Where deep sleep is the default, on gives it another try.
for selected in 's2idle [deep]' '[s2idle] deep'; do
  mac j713 t8132 26.6.2 7.3.0-23-1-ARCH default
  running foreign
  mkdir -p "${stamp%/*}"
  [[ $selected == "s2idle [deep]" ]] || touch "${stamp%/*}/sep-held-deep"
  echo "$selected" >"$mode"
  did_not_wake 7.3.0-23-1-ARCH
  expect "a default Mac beside another loader ($selected)" off did-not-wake no 'run omarchy-mac-deep-sleep on'
  out=$("$tool" on) || fail "on must work there ($selected)" "$out"
  [[ $out == "Deep sleep is turned on. Restart this Mac to start it." && ! -e $started ]] || fail "on must remove the note there ($selected)" "$out"
done
# On a default may-select Mac (J314c, J415) with [s2idle] deep and another loader
# running, restarting leaves s2idle because sep-readonly conflicts without selecting deep.
for board in 'j314c t6001' 'j415 t8112'; do
  # shellcheck disable=SC2086
  mac $board 13.5 7.3.0-23-1-ARCH default
  running foreign
  echo '[s2idle] deep' >"$mode"
  expect "default may-select Mac ($board) with another loader and light sleep" unavailable other-loader no 'something else already started'
  if out=$("$tool" on 2>&1); then
    fail "on must refuse default may-select Mac ($board) beside another loader in s2idle" "$out"
  fi
  [[ ! -e $settings/sep-deep-sleep && ! -s $work/sudo ]] ||
    fail "refused on must change nothing ($board)" "$out"
done
# On must not claim what it can't do.
for scenario in unavailable command-line systemd; do
  case $scenario in
    unavailable) mac j416c t6021 13.5 7.3.0-22-1-ARCH opt-in ;;
    command-line) j604 opt-in; echo 'mem_sleep_default=s2idle' >"$root/proc/cmdline" ;;
    systemd) j604 opt-in; mkdir -p "$root/etc/systemd/sleep.conf.d"; printf '[Sleep]\nMemorySleepMode=s2idle\n' >"$root/etc/systemd/sleep.conf.d/own.conf" ;;
  esac
  mkdir -p "$settings"
  touch "$settings/no-deep-sleep"
  if out=$("$tool" on 2>&1); then fail "on must fail where deep sleep can't start ($scenario)" "$out"; fi
  [[ $out == "Deep sleep is "@(not available|off)* ]] || fail "on must say why ($scenario)" "$out"
  [[ $(ls -A "$settings") == "no-deep-sleep" && ! -s $work/sudo ]] || fail "on must change nothing if it can't turn deep sleep on ($scenario)" "$(ls -A "$settings")"
done
# Beside another tool's loader an opt-in would make ours fail and select s2idle.
for board in 'j713 t8132 26.6.2' 'j413 t8112 13.5' 'j314s t6000 13.5'; do
  for turned_off in no yes; do
    # shellcheck disable=SC2086
    mac $board 7.3.0-23-1-ARCH opt-in
    running foreign
    mkdir -p "$settings"
    [[ $turned_off == "no" ]] || "$tool" off >/dev/null
    echo '[s2idle] deep' >"$mode"
    before=$(ls -A "$settings")
    for again in once twice; do
      if out=$("$tool" on 2>&1); then fail "on must refuse beside another loader ($board, off: $turned_off, $again)" "$out"; fi
      [[ $out == *"something else already started the Secure Enclave. If that was Touch ID, restart first."* && $(ls -A "$settings") == "$before" ]] || fail "on must not opt in beside another loader ($board, off: $turned_off, $again)" "$out $(ls -A "$settings")"
    done
  done
done
mac j415 t8112 13.5 7.3.0-23-1-ARCH default; running foreign; "$tool" off >/dev/null; echo '[s2idle] deep' >"$mode"
"$tool" on >/dev/null && [[ -z $(ls -A "$settings") ]] || fail 'on must undo off beside another loader where deep sleep is the default' "$(ls -A "$settings")"
touch "$settings/sep-deep-sleep"
: >"$work/sudo"
expect 'a default Mac with an old opt-in beside another loader' unavailable other-loader no 'something else already started'
"$tool" off >/dev/null
if out=$("$tool" on 2>&1); then fail 'on must refuse when the old opt-in would make our loader fail' "$out"; fi
[[ -e $settings/no-deep-sleep && -e $settings/sep-deep-sleep ]] || fail 'a refusal must keep both settings'
# Installed-but-inactive loaders and custom apple-sep module settings must also
# fail on preflight without writing sep-deep-sleep or clearing protections.
for rows in opt-in default; do
  for conflict in binary unit modules-load modprobe cmdline; do
    j604 "$rows"
    mkdir -p "$settings" "${stamp%/*}"
    touch "$settings/no-deep-sleep"
    did_not_wake 7.3.0-22-1-ARCH
    case $conflict in
      binary) mkdir -p "$root/usr/bin"; touch "$root/usr/bin/aurora-sep-load"; why='another loader is installed at /usr/bin/aurora-sep-load' ;;
      unit) mkdir -p "$root/usr/lib/systemd/system"; printf '[Unit]\nDescription=Aurora\n' >"$root/usr/lib/systemd/system/aurora-sep.service"; why='another loader is installed at /usr/lib/systemd/system/aurora-sep.service' ;;
      modules-load) mkdir -p "$root/etc/modules-load.d"; echo 'apple-sep' >"$root/etc/modules-load.d/sep.conf"; why='another loader requests apple-sep in /etc/modules-load.d/sep.conf' ;;
      modprobe) echo 'options apple_sep xart_writes=1' >"$root/config"; why='apple-sep has custom module settings' ;;
      cmdline) echo 'quiet apple_sep.keystore_only=0' >"$root/proc/cmdline"; why='apple-sep has custom module settings' ;;
    esac
    if [[ $rows == "default" ]]; then
      echo "$why" >"${stamp%/*}/sep-not-started"
    fi
    if out=$("$tool" on 2>&1); then fail "on must refuse inactive policy conflict ($rows, $conflict)" "$out"; fi
    [[ $out == *"$why"* && -e $settings/no-deep-sleep && -e $started && ! -e $settings/sep-deep-sleep && ! -s $work/sudo ]] ||
      fail "on must report policy conflict and change nothing ($rows, $conflict)" "$out"
    rm -f "$settings/no-deep-sleep" "$started"
    expect "inactive policy conflict ($rows, $conflict)" unavailable other-loader no "$why"
  done
done
# A masked aurora-sep.service does not block opt-in; a default Mac with a live
# independent loader keeps its exception when off is undone.
j604 opt-in
mkdir -p "$root/usr/lib/systemd/system" "$root/etc/systemd/system"
printf '[Unit]\nDescription=Aurora\n' >"$root/usr/lib/systemd/system/aurora-sep.service"
ln -s /dev/null "$root/etc/systemd/system/aurora-sep.service"
expect 'masked aurora-sep.service is ignored' off not-chosen no 'available, but not turned on'
j604 default
mkdir -p "$root/usr/bin"
touch "$root/usr/bin/aurora-sep-load"
running foreign
"$tool" off >/dev/null
echo '[s2idle] deep' >"$mode"
"$tool" on >/dev/null && [[ ! -e $settings/no-deep-sleep ]] ||
  fail 'a default Mac with a live independent loader must still let on undo off'
if (( EUID != 0 )); then
  j604 opt-in
  mkdir -p "$root/etc/modules-load.d"
  echo 'unrelated' >"$root/etc/modules-load.d/secret.conf"
  chmod 000 "$root/etc/modules-load.d/secret.conf"
  expect 'unreadable modules-load.d entry does not break rootless status' off not-chosen no 'available, but not turned on'
  if out=$("$tool" on 2>&1); then
    chmod 644 "$root/etc/modules-load.d/secret.conf"
    fail 'on must refuse when strict policy scan cannot read modules-load.d' "$out"
  fi
  [[ ! -e $settings/sep-deep-sleep ]] || { chmod 644 "$root/etc/modules-load.d/secret.conf"; fail 'refused strict on must not write sep-deep-sleep' "$out"; }
  chmod 644 "$root/etc/modules-load.d/secret.conf"
  j604 default
  mkdir -p "${stamp%/*}"
  echo 'secret' >"${stamp%/*}/sep-not-started"
  chmod 000 "${stamp%/*}/sep-not-started"
  expect 'unreadable sep-not-started does not break rootless status' off not-running yes 'restart this Mac to start it'
  chmod 644 "${stamp%/*}/sep-not-started"
fi
# Microphone-only stamp + manual [deep] with a newly added module conflict must not let on save consent.
mac j313 t8103 13.5 7.3.0-22-1-ARCH opt-in
running
mkdir -p "$settings"
touch "$settings/m1-microphone"
echo 'options apple_sep trusted_keys=1' >"$root/config"
if out=$("$tool" on 2>&1); then
  fail 'on must refuse microphone-only until-restart when module policy conflicts' "$out"
fi
[[ ! -e $settings/sep-deep-sleep && $out == *"apple-sep has custom module settings"* ]] ||
  fail 'microphone-only policy conflict must report custom module settings without writing sep-deep-sleep' "$out"
# Failing modprobe -c must be caught by strict preflight on `on`.
j604 opt-in
cat >"$work/bin/modprobe" <<'STUB'
#!/bin/bash
exit 1
STUB
chmod +x "$work/bin/modprobe"
if out=$("$tool" on 2>&1); then
  fail 'on must refuse when modprobe -c fails under strict preflight' "$out"
fi
[[ ! -e $settings/sep-deep-sleep && $out == *"cannot read the module configuration"* ]] ||
  fail 'failed modprobe -c must report unreadable module configuration without writing sep-deep-sleep' "$out"
cat >"$work/bin/modprobe" <<'STUB'
#!/bin/bash
[[ $* == "-c" ]] || exit 1
root=${0%/*}/../root
[[ ! -f $root/config ]] || cat "$root/config"
STUB
chmod +x "$work/bin/modprobe"
if (( EUID != 0 )); then
  j604 opt-in
  chmod 000 "$root/proc/cmdline"
  if out=$("$tool" on 2>&1); then
    chmod 644 "$root/proc/cmdline"
    fail 'on must refuse when /proc/cmdline is unreadable under strict preflight' "$out"
  fi
  chmod 644 "$root/proc/cmdline"
  [[ ! -e $settings/sep-deep-sleep && $out == *"cannot read /proc/cmdline"* ]] ||
    fail 'unreadable /proc/cmdline must refuse without writing sep-deep-sleep' "$out"
fi
# A failed or in-progress read-only probe (sep-readonly-probing present without
# a stamp) must not be misreported as another loader or as deep sleep being on.
j604 opt-in
mkdir -p "$settings" "${stamp%/*}"
touch "$settings/sep-deep-sleep"
running foreign
echo '[s2idle] deep' >"$mode"
touch "${stamp%/*}/sep-readonly-probing" "${stamp%/*}/sep-held-deep"
echo 'xart_writes is enabled' >"${stamp%/*}/sep-not-started"
expect 'failed read-only probe is not misreported as another loader' off not-started yes 'xart_writes is enabled'
j604 default
running foreign
mkdir -p "${stamp%/*}"
touch "${stamp%/*}/sep-readonly-probing"
echo 'probe not verified' >"${stamp%/*}/sep-not-started"
expect 'unverified read-only probe in deep is not reported as on' off not-started yes 'probe not verified'
# One password at most, and a canceled one changes nothing.
j604 opt-in
running
for change in off on; do
  : >"$work/sudo"
  "$tool" "$change" >/dev/null
  # As sysfs shows it.
  [[ $change != "off" ]] || echo '[s2idle] deep' >"$mode"
  if (( EUID != 0 )); then [[ $(grep -c . "$work/sudo") == 1 ]] || fail "$change must ask for a password once" "$(cat "$work/sudo")"; fi
done
if (( EUID != 0 )); then
  j604 opt-in
  running
  printf '#!/bin/bash\nexit 1\n' >"$work/bin/sudo"
  if "$tool" off >"$work/out" 2>&1; then fail 'off must fail without the password'; fi
  [[ $(<"$mode") == 's2idle [deep]' && ! -e $settings/no-deep-sleep && ! -s $work/out ]] || fail 'a canceled password must change nothing'
  printf '#!/bin/bash\necho "$*" >>"%s/sudo"\nexec "$@"\n' "$work" >"$work/bin/sudo"
fi
magsafe_node() {
  local chip=$1 where=$2 bus mag usbc compat
  if [[ $chip == "t8142" ]]; then
    bus=$root/proc/device-tree/soc/spmi@388908000 mag=usb-pd@8 usbc=usb-pd@c compat='apple,sn201202x'
  else
    bus=$root/proc/device-tree/soc/i2c@235010000 mag=usb-pd@3a usbc=usb-pd@38 compat='apple,cd321x'
  fi
  rm -rf "$bus"
  mkdir -p "$bus/$mag" "$bus/$usbc/connector"
  printf '%s\0' "$compat" >"$bus/$mag/compatible"
  printf '%s\0' "$compat" >"$bus/$usbc/compatible"
  printf 'usb-c-connector\0' >"$bus/$usbc/connector/compatible"
  case $where in
    magsafe) : >"$bus/$mag/apple,charger-lost-in-deep-sleep" ;;
    usbc-only) : >"$bus/$usbc/apple,charger-lost-in-deep-sleep" ;;
    no-magsafe) rm -rf "$bus" ;;
    disabled-magsafe)
      : >"$bus/$mag/apple,charger-lost-in-deep-sleep"
      printf 'disabled\0' >"$bus/$mag/status"
      ;;
    none) ;;
    *) fail "unknown magsafe_node mode: $where" ;;
  esac
}
# Shipped table: J815 is allowed as opt-in on 7.3.0-22/7.3.0-23 (warning on `on`
# only when the live device tree lacks the MagSafe property) and defaults from
# 7.3.0-24 only with MagSafe apple,charger-lost-in-deep-sleep.
for opt_kr in 7.3.0-22-1-ARCH 7.3.0-23-143-ARCH; do
  mac j815 t8142 27.2 "$opt_kr" opt-in
  magsafe_node t8142 none
  export OMARCHY_MAC_SEP_HELPER=$shipped
  echo 's2idle [deep]' >"$mode"
  expect "shipped J815 on 27.2/$opt_kr without MagSafe property is opt-in" off not-chosen no 'not turned on'
  out=$("$tool" on 2>&1) || fail "shipped J815 on 27.2/$opt_kr must allow on" "$out"
  [[ -f $settings/sep-deep-sleep && $out == *"MagSafe charger fix"* ]] ||
    fail "shipped J815 on 27.2/$opt_kr without MagSafe property must opt in and warn" "$out"
  mac j815 t8142 27.2 "$opt_kr" opt-in
  magsafe_node t8142 magsafe
  export OMARCHY_MAC_SEP_HELPER=$shipped
  echo 's2idle [deep]' >"$mode"
  out=$("$tool" on 2>&1) || fail "shipped J815 on 27.2/$opt_kr with MagSafe property must allow on" "$out"
  [[ -f $settings/sep-deep-sleep && $out != *"MagSafe charger fix"* ]] ||
    fail "shipped J815 on 27.2/$opt_kr with MagSafe property must not warn" "$out"
done
for dt_state in none usbc-only no-magsafe disabled-magsafe; do
  mac j815 t8142 27.2 7.3.0-24-1-ARCH default
  magsafe_node t8142 "$dt_state"
  export OMARCHY_MAC_SEP_HELPER=$shipped
  echo 's2idle [deep]' >"$mode"
  expect "shipped J815 on 27.2/7.3.0-24 without MagSafe property ($dt_state)" off not-chosen no 'the device tree this Mac started with lacks the MagSafe charger fix'
  out=$("$tool" on 2>&1) || fail "shipped J815 on 7.3.0-24 ($dt_state) must allow opt-in" "$out"
  [[ -f $settings/sep-deep-sleep && $out == *"the device tree this Mac started with lacks the MagSafe charger fix"* ]] ||
    fail "shipped J815 on 7.3.0-24 ($dt_state) must warn about missing MagSafe fix on opt-in" "$out"
done
mac j815 t8142 27.2 7.3.0-24-1-ARCH default
magsafe_node t8142 magsafe
export OMARCHY_MAC_SEP_HELPER=$shipped
echo 's2idle [deep]' >"$mode"
expect 'shipped J815 on 27.2/7.3.0-24 with MagSafe property is default' off not-running yes 'restart this Mac'
"$tool" off >/dev/null
: >"$work/sudo"
echo '[s2idle] deep' >"$mode"
expect 'off wins on shipped J815 default' off turned-off no 'you turned it off'
out=$("$tool" on 2>&1) || fail 'on must re-enable J815 default on 7.3.0-24 with MagSafe property' "$out"
[[ $out != *"MagSafe charger fix"* ]] || fail 'on must not print MagSafe fault warning when fix is present' "$out"
mac j815 t8142 27.2 7.3.0-24-1-ARCH default
magsafe_node t8142 magsafe
export OMARCHY_MAC_SEP_HELPER=$shipped
touchid
expect 'Touch ID on shipped J815 on 7.3.0-24 with MagSafe property keeps deep sleep' on touch-id no "Touch ID's driver"
"$tool" off >/dev/null
: >"$work/sudo"
echo '[s2idle] deep' >"$mode"
expect 'off wins on shipped J815 with Touch ID on' off turned-off no 'you turned it off'
mac j815 t8142 27.2 7.3.0-23-143-ARCH default
magsafe_node t8142 none
export OMARCHY_MAC_SEP_HELPER=$shipped
touchid
echo '[s2idle] deep' >"$mode"
expect 'Touch ID on shipped J815 before 7.3.0-24 reports MagSafe fault' unavailable kernel no 'charger can drop out in deep sleep on MagSafe'
mac j815 t8142 27.2 7.3.0-24-1-ARCH default
magsafe_node t8142 none
export OMARCHY_MAC_SEP_HELPER=$shipped
touchid
echo '[s2idle] deep' >"$mode"
expect 'Touch ID on shipped J815 on 7.3.0-24 without MagSafe property reports missing MagSafe fix' unavailable kernel no 'the device tree this Mac started with lacks the MagSafe charger fix'
pass 'shipped J815 is opt-in on 7.3.0-22/7.3.0-23 and defaults from 7.3.0-24 only with MagSafe property, and Touch ID/off behave safely'

# Shipped table: J614s and J616s default on 26.6.2 from 7.3.0-24, allow 27.2 as
# opt-in from 7.3.0-24, and allow no opt-in below 7.3.0-24 (#7901).
for m4pro in j614s j616s; do
  mac "$m4pro" t6040 26.6.2 7.3.0-23-1-ARCH opt-in
  export OMARCHY_MAC_SEP_HELPER=$shipped
  echo 's2idle [deep]' >"$mode"
  expect "shipped $m4pro on 26.6.2/7.3.0-23 needs 7.3.0-24" unavailable model no 'needs linux-aurora 7.3.0-24 or newer'
  mac "$m4pro" t6040 26.6.2 7.3.0-24-1-ARCH default
  export OMARCHY_MAC_SEP_HELPER=$shipped
  echo 's2idle [deep]' >"$mode"
  expect "shipped $m4pro on 26.6.2/7.3.0-24 is default" off not-running yes 'restart this Mac'
  "$tool" off >/dev/null
  : >"$work/sudo"
  echo '[s2idle] deep' >"$mode"
  expect "off wins on shipped $m4pro default" off turned-off no 'you turned it off'
  mac "$m4pro" t6040 27.2 7.3.0-24-1-ARCH opt-in
  export OMARCHY_MAC_SEP_HELPER=$shipped
  echo 's2idle [deep]' >"$mode"
  expect "shipped $m4pro on 27.2/7.3.0-24 is opt-in" off not-chosen no 'not turned on'
  "$tool" on >/dev/null || fail "shipped $m4pro on 27.2/7.3.0-24 must allow on"
  [[ -f $settings/sep-deep-sleep ]] || fail "shipped $m4pro on 27.2/7.3.0-24 must write sep-deep-sleep"
  mac "$m4pro" t6040 26.6.2 7.3.0-23-1-ARCH default
  export OMARCHY_MAC_SEP_HELPER=$shipped
  touchid
  echo '[s2idle] deep' >"$mode"
  expect "Touch ID on shipped $m4pro before 7.3.0-24 reports #7901" unavailable kernel no 'before linux-aurora 7.3.0-24'
  mac "$m4pro" t6040 26.6.2 7.3.0-24-1-ARCH default
  export OMARCHY_MAC_SEP_HELPER=$shipped
  touchid
  expect "Touch ID on shipped $m4pro on 7.3.0-24 keeps deep sleep" on touch-id no "Touch ID's driver"
  "$tool" off >/dev/null
  : >"$work/sudo"
  echo '[s2idle] deep' >"$mode"
  expect "off wins on shipped $m4pro with Touch ID on" off turned-off no 'you turned it off'
  # Without a runtime hold marker (sep-held-deep), status cannot prove that a
  # restart will select deep sleep on [s2idle] deep (for example DT nodes not
  # named sleep-controller@*, missing s2r-mailbox, apple_sleep.deep=0, or a
  # kernel/DT that defaulted to s2idle). Never promise a restart when unsure.
  # 1A: apple,sleep-default-s2idle on a sleep node not named sleep-controller@*.
  mac "$m4pro" t6040 26.6.2 7.3.0-24-1-ARCH default
  export OMARCHY_MAC_SEP_HELPER=$shipped
  touchid
  echo '[s2idle] deep' >"$mode"
  mkdir -p "$root/proc/device-tree/soc/sleep@502888000"
  printf 'okay\0' >"$root/proc/device-tree/soc/sleep@502888000/status"
  : >"$root/proc/device-tree/soc/sleep@502888000/apple,sleep-default-s2idle"
  expect "1A: $m4pro with sleep@*/apple,sleep-default-s2idle never promises restart" unavailable kernel no 'suspend-to-idle is already selected'
  if out=$("$tool" on 2>&1); then fail "1A: on must refuse $m4pro when sleep@* selects s2idle" "$out"; fi
  # On a real Mac /proc/device-tree is a symlink, which find skips by default.
  mkdir -p "$root/sys/firmware/devicetree"
  mv "$root/proc/device-tree" "$root/sys/firmware/devicetree/base"
  ln -s ../sys/firmware/devicetree/base "$root/proc/device-tree"
  expect "1A: $m4pro through a symlinked /proc/device-tree never promises restart" unavailable kernel no 'suspend-to-idle is already selected'
  if out=$("$tool" on 2>&1); then fail "1A: on must refuse $m4pro through a symlinked /proc/device-tree" "$out"; fi
  rm "$root/proc/device-tree"
  mv "$root/sys/firmware/devicetree/base" "$root/proc/device-tree"
  # 1A-fail: a failed device-tree traversal must fail closed (never promise a
  # restart even when no apple,sleep-default-s2idle property was seen).
  mac "$m4pro" t6040 26.6.2 7.3.0-24-1-ARCH default
  export OMARCHY_MAC_SEP_HELPER=$shipped
  touchid
  echo '[s2idle] deep' >"$mode"
  mkdir -p "$root/sys/firmware/devicetree" "$work/fail-find"
  mv "$root/proc/device-tree" "$root/sys/firmware/devicetree/base"
  ln -s ../sys/firmware/devicetree/base "$root/proc/device-tree"
  expect "1A-fail: healthy symlinked /proc/device-tree on $m4pro still asks for restart" off not-running yes 'restart this Mac'
  cat >"$work/fail-find/find" <<'STUB'
#!/bin/bash
if [[ ${1:-} == "-H" ]]; then exit 1; fi
exec /usr/bin/find "$@"
STUB
  chmod +x "$work/fail-find/find"
  PATH="$work/fail-find:$PATH" expect "1A-fail: failed find on $m4pro never promises restart" unavailable kernel no 'suspend-to-idle is already selected'
  if out=$(PATH="$work/fail-find:$PATH" "$tool" on 2>&1); then fail "1A-fail: on must refuse $m4pro when find fails" "$out"; fi
  if (( EUID != 0 )); then
    mkdir -p "$root/sys/firmware/devicetree/base/soc/unreadable"
    chmod 000 "$root/sys/firmware/devicetree/base/soc/unreadable"
    line=$("$tool" status 2>&1) || {
      chmod 755 "$root/sys/firmware/devicetree/base/soc/unreadable"
      fail "1A-fail: unreadable DT dir status on $m4pro must exit cleanly" "$line"
    }
    json=$("$tool" status --json 2>&1) || {
      chmod 755 "$root/sys/firmware/devicetree/base/soc/unreadable"
      fail "1A-fail: unreadable DT dir status --json on $m4pro must exit cleanly" "$json"
    }
    if [[ $line != "Deep sleep is not available on this Mac: "*"suspend-to-idle is already selected"* ]] ||
      [[ $json != *'"state":"unavailable","code":"kernel","restart_needed":false,'* ]]; then
      chmod 755 "$root/sys/firmware/devicetree/base/soc/unreadable"
      fail "1A-fail: unreadable DT dir on $m4pro must fail closed" "$line | $json"
    fi
    if out=$("$tool" on 2>&1); then
      chmod 755 "$root/sys/firmware/devicetree/base/soc/unreadable"
      fail "1A-fail: on must refuse $m4pro when DT traversal hits EACCES" "$out"
    fi
    chmod 755 "$root/sys/firmware/devicetree/base/soc/unreadable"
  fi
  rm -rf "$work/fail-find" "$root/proc/device-tree"
  mv "$root/sys/firmware/devicetree/base" "$root/proc/device-tree"
  # 1B: missing /chosen/aurora,s2r-mailbox (old boot loader).
  mac "$m4pro" t6040 26.6.2 7.3.0-24-1-ARCH default
  export OMARCHY_MAC_SEP_HELPER=$shipped
  touchid
  echo '[s2idle] deep' >"$mode"
  rm -f "$root/proc/device-tree/chosen/aurora,s2r-mailbox"
  expect "1B: $m4pro without aurora,s2r-mailbox never promises restart" unavailable model no 'deep sleep mailbox'
  if out=$("$tool" on 2>&1); then fail "1B: on must refuse $m4pro without aurora,s2r-mailbox" "$out"; fi
  # 1C: 27.2 opt-in row with Touch ID on and [s2idle] deep. Without
  # apple_sleep.deep=1, never promise a restart; with apple_sleep.deep=1, report
  # opt-in not-chosen (matching other opt-in Touch ID Macs) without promising a
  # restart.
  mac "$m4pro" t6040 27.2 7.3.0-24-1-ARCH opt-in
  export OMARCHY_MAC_SEP_HELPER=$shipped
  touchid
  echo '[s2idle] deep' >"$mode"
  expect "1C: $m4pro on 27.2 in [s2idle] deep without sep-held-deep never promises restart" unavailable kernel no 'suspend-to-idle is already selected'
  if out=$("$tool" on 2>&1); then fail "1C: on must refuse $m4pro on 27.2 in unheld [s2idle] deep" "$out"; fi
  mkdir -p "$root/sys/module/apple_sleep/parameters"
  echo Y >"$root/sys/module/apple_sleep/parameters/deep"
  expect "1C: $m4pro on 27.2 in [s2idle] deep with apple_sleep.deep=1 stays opt-in not-chosen" off not-chosen no 'not turned on'
  out=$("$tool" on 2>&1) || fail "1C: on must opt in $m4pro on 27.2 with apple_sleep.deep=1" "$out"
  [[ -f $settings/sep-deep-sleep ]] || fail "1C: on must write sep-deep-sleep for $m4pro on 27.2 with apple_sleep.deep=1" "$out"
  # 1D: 0.2.14-6 upgrade path — j614s/j616s on 26.6.2 + 7.3.0-24, Touch ID on,
  # unheld [s2idle] deep, mailbox present, and no available sleep node with
  # apple,sleep-default-s2idle (a disabled one is ignored). A restart will
  # select deep sleep, so status reports off/not-running/yes and on asks for a
  # restart (and clears any leftover deep-sleep-started) without writing
  # sep-deep-sleep or flipping mem_sleep mid-session.
  for disabled_prop in no yes; do
    mac "$m4pro" t6040 26.6.2 7.3.0-24-1-ARCH default
    export OMARCHY_MAC_SEP_HELPER=$shipped
    touchid
    echo '[s2idle] deep' >"$mode"
    if [[ $disabled_prop == "yes" ]]; then
      mkdir -p "$root/proc/device-tree/soc/sleep@502888000"
      printf 'disabled\0' >"$root/proc/device-tree/soc/sleep@502888000/status"
      : >"$root/proc/device-tree/soc/sleep@502888000/apple,sleep-default-s2idle"
    fi
    "$shipped" --touchid-sleep >/dev/null 2>&1 || fail "$m4pro (disabled=$disabled_prop) --touchid-sleep must exit cleanly"
    [[ $(<"$mode") == '[s2idle] deep' ]] || fail "$m4pro (disabled=$disabled_prop) --touchid-sleep must never select deep mid-session" "$(<"$mode")"
    "$shipped" >/dev/null 2>&1 || fail "$m4pro (disabled=$disabled_prop) start must exit cleanly"
    [[ $(<"$mode") == '[s2idle] deep' ]] || fail "$m4pro (disabled=$disabled_prop) start must never select deep mid-session" "$(<"$mode")"
    expect "1D: $m4pro in unheld [s2idle] deep (disabled_prop=$disabled_prop) asks for restart" off not-running yes 'restart this Mac'
    out=$("$tool" on 2>&1) || fail "1D: on must ask for restart on $m4pro upgrade path (disabled_prop=$disabled_prop)" "$out"
    [[ $out == *"Restart this Mac"* && ! -e $settings/sep-deep-sleep ]] ||
      fail "1D: on must ask for restart without creating sep-deep-sleep ($m4pro, disabled_prop=$disabled_prop)" "$out"
    : >"$work/sudo"
    did_not_wake 7.3.0-24-1-ARCH
    expect "1D: $m4pro upgrade path with leftover deep-sleep-started stays off/did-not-wake" off did-not-wake no 'restarted or lost power'
    out=$("$tool" on 2>&1) || fail "1D: on must clear leftover deep-sleep-started on $m4pro upgrade path" "$out"
    [[ $out == *"Restart this Mac"* && ! -e $started && ! -e $settings/sep-deep-sleep ]] ||
      fail "1D: on must clear deep-sleep-started and ask for restart without sep-deep-sleep ($m4pro)" "$out"
    : >"$work/sudo"
    "$tool" off >/dev/null
    : >"$work/sudo"
    expect "off still wins on $m4pro in unheld [s2idle] deep (disabled_prop=$disabled_prop)" off turned-off no 'you turned it off'
  done
  # When this boot actually started in deep and off recorded sep-held-deep, on
  # still cleanly undoes off without creating sep-deep-sleep on 26.6.2 or 27.2.
  for fw in 26.6.2 27.2; do
    mac "$m4pro" t6040 "$fw" 7.3.0-24-1-ARCH default
    export OMARCHY_MAC_SEP_HELPER=$shipped
    touchid
    echo 's2idle [deep]' >"$mode"
    "$tool" off >/dev/null
    : >"$work/sudo"
    echo '[s2idle] deep' >"$mode"
    expect "off wins on $m4pro ($fw) with Touch ID on and sep-held-deep" off turned-off no 'you turned it off'
    out=$("$tool" on 2>&1) || fail "on must undo off on $m4pro ($fw) with Touch ID on and sep-held-deep" "$out"
    [[ $out == *"Restart this Mac"* && ! -e $settings/no-deep-sleep && ! -e $settings/sep-deep-sleep ]] ||
      fail "undoing off on $m4pro ($fw) with sep-held-deep must ask for restart without sep-deep-sleep" "$out"
  done
  # Honesty: kernel-chosen light sleep (apple,sleep-default-s2idle, Touch ID off,
  # deep unoffered, non-Aurora kernel, or explicit settings/did-not-wake) stays honest.
  mac "$m4pro" t6040 26.6.2 7.3.0-24-1-ARCH default
  export OMARCHY_MAC_SEP_HELPER=$shipped
  touchid
  echo '[s2idle] deep' >"$mode"
  mkdir -p "$root/proc/device-tree/soc/sleep-controller@502888000"
  printf 'okay\0' >"$root/proc/device-tree/soc/sleep-controller@502888000/status"
  : >"$root/proc/device-tree/soc/sleep-controller@502888000/apple,sleep-default-s2idle"
  expect "Touch ID on shipped $m4pro with apple,sleep-default-s2idle stays unavailable" unavailable kernel no 'suspend-to-idle is already selected'
  if out=$("$tool" on 2>&1); then fail "on must refuse $m4pro when DT selects s2idle" "$out"; fi
  mac "$m4pro" t6040 26.6.2 7.3.0-24-1-ARCH default
  export OMARCHY_MAC_SEP_HELPER=$shipped
  echo '[s2idle] deep' >"$mode"
  expect "Touch ID off on shipped $m4pro with kernel s2idle stays unavailable" unavailable kernel no 'suspend-to-idle is already selected'
  mac "$m4pro" t6040 26.6.2 7.3.0-24-1-ARCH default
  export OMARCHY_MAC_SEP_HELPER=$shipped
  touchid
  echo '[s2idle]' >"$mode"
  expect "Touch ID on shipped $m4pro without deep offered stays unavailable" unavailable kernel no 'this kernel does not offer it here'
  mac "$m4pro" t6040 26.6.2 7.3.0-24-1-ARCH default
  export OMARCHY_MAC_SEP_HELPER=$shipped
  touchid
  echo '[s2idle] deep' >"$mode"
  echo 'mem_sleep_default=s2idle' >"$root/proc/cmdline"
  expect "Touch ID on shipped $m4pro with mem_sleep_default=s2idle stays command-line off" off command-line no 'mem_sleep_default=s2idle'
  mac "$m4pro" t6040 26.6.2 7.3.0-24-1-ARCH default
  export OMARCHY_MAC_SEP_HELPER=$shipped
  touchid
  echo '[s2idle] deep' >"$mode"
  mkdir -p "$root/etc/systemd"
  printf '[Sleep]\nMemorySleepMode=s2idle\n' >"$root/etc/systemd/sleep.conf"
  expect "Touch ID on shipped $m4pro with MemorySleepMode=s2idle stays systemd off" off systemd no 'MemorySleepMode=s2idle'
  mac "$m4pro" t6040 26.6.2 7.3.0-24-1-ARCH default
  export OMARCHY_MAC_SEP_HELPER=$shipped
  touchid
  echo '[s2idle] deep' >"$mode"
  did_not_wake 7.3.0-24-1-ARCH
  expect "Touch ID on shipped $m4pro after failed wake in unheld s2idle stays did-not-wake" off did-not-wake no 'restarted or lost power'
  mkdir -p "$root/proc/device-tree/soc/sleep@502888000"
  printf 'okay\0' >"$root/proc/device-tree/soc/sleep@502888000/status"
  : >"$root/proc/device-tree/soc/sleep@502888000/apple,sleep-default-s2idle"
  expect "Touch ID on shipped $m4pro after failed wake with apple,sleep-default-s2idle stays unavailable" unavailable did-not-wake no 'restarted or lost power'
  if out=$("$tool" on 2>&1); then fail "on must refuse $m4pro with failed wake and apple,sleep-default-s2idle" "$out"; fi
  [[ -e $started ]] || fail "refused on must keep deep-sleep-started on $m4pro when DT selects s2idle"
  mac "$m4pro" t6040 26.6.2 7.3.0-24-1-ARCH default
  export OMARCHY_MAC_SEP_HELPER=$shipped
  touchid
  echo '[s2idle] deep' >"$mode"
  echo linux-other >"$root/usr/lib/modules/7.3.0-24-1-ARCH/pkgbase"
  expect "Touch ID on shipped $m4pro on non-Aurora kernel with s2idle stays unavailable" unavailable model no 'needs linux-aurora 7.3.0-24 or newer'
done
# Honesty on J815: 0.2.14-6 did not hold J815, so kernel-selected s2idle on 7.3.0-24 stays unavailable.
mac j815 t8142 27.2 7.3.0-24-1-ARCH default
magsafe_node t8142 magsafe
export OMARCHY_MAC_SEP_HELPER=$shipped
touchid
echo '[s2idle] deep' >"$mode"
expect 'Touch ID on shipped J815 on 7.3.0-24 with kernel s2idle stays unavailable' unavailable kernel no 'suspend-to-idle is already selected'
pass 'shipped J614s and J616s default on 26.6.2 (opt-in on 27.2) from 7.3.0-24, with no opt-in below 7.3.0-24'
# The opt-in withdrawn and asked for again before a restart.
mac j293 t8103 13.5 7.3.0-22-1-ARCH opt-in
running
out=$("$tool" on)
[[ $out == "Deep sleep stays on; no restart is needed." && -f $settings/sep-deep-sleep ]] || fail 'on must keep a deep sleep that would end at the restart' "$out"
# Shipped table: J313 defaults on from 7.3.0-24 and system firmware 27.0+
# (asahi,iboot1-version >= 20457.1.29). On 7.3.0-22/-23 or older/unreadable
# system firmware it falls through to opt-in, and J293 stays opt-in.
for sysfw_case in '27.0 mBoot-20457.1.29' '27.2 mBoot-20457.41.3' 'unknown mBoot-20457.61.4'; do
  read -r sysfw_label iboot_ver <<<"$sysfw_case"
  mac j313 t8103 13.5 7.3.0-24-1-ARCH default
  export OMARCHY_MAC_SEP_HELPER=$shipped
  printf '%s\0' "$sysfw_label" >"$root/proc/device-tree/chosen/asahi,system-fw-version"
  printf '%s\0' "$iboot_ver" >"$root/proc/device-tree/chosen/asahi,iboot1-version"
  echo 's2idle [deep]' >"$mode"
  expect "shipped J313 ($iboot_ver, sysfw=$sysfw_label) on 7.3.0-24 is default" off not-running yes 'restart this Mac'
  running
  expect "shipped J313 running ($iboot_ver) on 7.3.0-24 is default" on default no 'the default on this Mac'
  mkdir -p "$settings"
  touch "$settings/m1-microphone"
  expect "shipped J313 with m1-microphone running ($iboot_ver) is default" on default no 'the default on this Mac'
  "$tool" off >/dev/null
  [[ -f $settings/m1-microphone ]] || fail "shipped J313 ($iboot_ver) off must keep m1-microphone intact"
  echo '[s2idle] deep' >"$mode"
  : >"$work/sudo"
  expect "shipped J313 turned off ($iboot_ver)" off turned-off no 'you turned it off'
  out=$("$tool" on 2>&1) || fail "shipped J313 ($iboot_ver) on 7.3.0-24 must undo off" "$out"
  [[ ! -e $settings/no-deep-sleep && ! -e $settings/sep-deep-sleep ]] || fail "shipped J313 ($iboot_ver) must undo off without sep-deep-sleep" "$out"
  : >"$work/sudo"
  expect "shipped J313 after undoing off ($iboot_ver)" off not-running yes 'restart this Mac'
done
for release in 7.3.0-22-1-ARCH 7.3.0-23-1-ARCH; do
  for sysfw_case in '27.0 mBoot-20457.1.29' 'unknown mBoot-20457.61.4'; do
    read -r sysfw_label iboot_ver <<<"$sysfw_case"
    mac j313 t8103 13.5 "$release" opt-in
    export OMARCHY_MAC_SEP_HELPER=$shipped
    printf '%s\0' "$sysfw_label" >"$root/proc/device-tree/chosen/asahi,system-fw-version"
    printf '%s\0' "$iboot_ver" >"$root/proc/device-tree/chosen/asahi,iboot1-version"
    echo 's2idle [deep]' >"$mode"
    expect "shipped J313 ($iboot_ver) on $release falls through to opt-in" off not-chosen no 'not turned on'
    out=$("$tool" on 2>&1) || fail "shipped J313 ($iboot_ver) on $release must allow manual opt-in" "$out"
    [[ -f $settings/sep-deep-sleep ]] || fail "shipped J313 ($iboot_ver) on $release must opt in with sep-deep-sleep" "$out"
    running
    : >"$work/sudo"
    expect "shipped J313 ($iboot_ver) on $release running after opt-in" on chosen no 'you turned it on'
    rm -f "$settings/sep-deep-sleep"
    expect "shipped J313 ($iboot_ver) on $release with opt-in withdrawn" on until-restart yes 'ends when you restart'
    out=$("$tool" on 2>&1) || fail "shipped J313 ($iboot_ver) on $release must keep deep sleep on until-restart" "$out"
    [[ $out == "Deep sleep stays on; no restart is needed." && -f $settings/sep-deep-sleep ]] ||
      fail "shipped J313 ($iboot_ver) on $release must restore sep-deep-sleep" "$out"
  done
done
mac j313 t8103 13.5 7.3.0-21-1-ARCH opt-in
export OMARCHY_MAC_SEP_HELPER=$shipped
printf 'unknown\0' >"$root/proc/device-tree/chosen/asahi,system-fw-version"
printf 'mBoot-20457.61.4\0' >"$root/proc/device-tree/chosen/asahi,iboot1-version"
echo 's2idle [deep]' >"$mode"
expect 'shipped J313 (27.x) on 7.3.0-21 reports opt-in kernel floor' unavailable model no 'needs linux-aurora 7.3.0-22 or newer'
if out=$("$tool" on 2>&1); then fail 'shipped J313 (27.x) on 7.3.0-21 must refuse on' "$out"; fi
[[ ! -e $settings/sep-deep-sleep ]] || fail 'refused J313 (27.x) on 7.3.0-21 must not create sep-deep-sleep'
mac j413 t8112 13.5 7.3.0-22-1-ARCH default
expect 'default J413 on 13.5 and 7.3.0-22 keeps kernel refusal' unavailable model no 'needs linux-aurora 7.3.0-23 or newer'
for old_case in '26.3|iBoot-13822.81.10' '26.4|mBoot-18000.161.10' 'missing|__MISSING__' 'unknown|unknown' 'bad|mBoot-20457.1.x'; do
  IFS='|' read -r label iboot_ver <<<"$old_case"
  mac j313 t8103 13.5 7.3.0-24-1-ARCH opt-in
  export OMARCHY_MAC_SEP_HELPER=$shipped
  printf '%s\0' "$label" >"$root/proc/device-tree/chosen/asahi,system-fw-version"
  if [[ $iboot_ver != "__MISSING__" ]]; then
    printf '%s\0' "$iboot_ver" >"$root/proc/device-tree/chosen/asahi,iboot1-version"
  else
    rm -f "$root/proc/device-tree/chosen/asahi,iboot1-version"
  fi
  echo 's2idle [deep]' >"$mode"
  expect "shipped J313 ($label: $iboot_ver) on 7.3.0-24 stays opt-in" off not-chosen no 'not turned on'
  out=$("$tool" on 2>&1) || fail "shipped J313 ($label: $iboot_ver) must still allow manual opt-in" "$out"
  [[ -f $settings/sep-deep-sleep ]] || fail "shipped J313 ($label: $iboot_ver) must opt in with sep-deep-sleep" "$out"
done
mac j293 t8103 13.5 7.3.0-22-1-ARCH opt-in
export OMARCHY_MAC_SEP_HELPER=$shipped
echo 's2idle [deep]' >"$mode"
expect 'shipped J293 on 7.3.0-22 is opt-in' off not-chosen no 'not turned on'
out=$("$tool" on 2>&1) || fail 'shipped J293 on 7.3.0-22 must allow on' "$out"
[[ -f $settings/sep-deep-sleep ]] || fail 'shipped J293 on 7.3.0-22 must opt in with sep-deep-sleep' "$out"
# Shipped table on 7.3.0-23: J415 is opt-in, J416s is on by default.
mac j415 t8112 13.5 7.3.0-23-1-ARCH opt-in
export OMARCHY_MAC_SEP_HELPER=$shipped
expect 'shipped J415 on 7.3.0-23 is opt-in' off not-chosen no 'not turned on'
out=$("$tool" on 2>&1) || fail 'shipped J415 on 7.3.0-23 must allow on' "$out"
[[ -f $settings/sep-deep-sleep ]] || fail 'shipped J415 on 7.3.0-23 must opt in with sep-deep-sleep' "$out"
mac j416s t6020 13.5 7.3.0-23-1-ARCH default
export OMARCHY_MAC_SEP_HELPER=$shipped
echo 's2idle [deep]' >"$mode"
expect 'shipped J416s on 7.3.0-23 is default' off not-running yes 'restart this Mac'
pass 'on and off change one file, say whether a restart is needed, and on admits what it cannot do'

# Shipped table: J713 and J715 stay opt-in on 7.3.0-22/7.3.0-23 and default from 7.3.0-24.
for m4air in j713 j715; do
  for opt_kr in 7.3.0-22-1-ARCH 7.3.0-23-143-ARCH; do
    mac "$m4air" t8132 26.6.2 "$opt_kr" opt-in
    export OMARCHY_MAC_SEP_HELPER=$shipped
    echo 's2idle [deep]' >"$mode"
    expect "shipped $m4air on 26.6.2/$opt_kr is opt-in" off not-chosen no 'not turned on'
    out=$("$tool" on 2>&1) || fail "shipped $m4air on $opt_kr must allow on" "$out"
    [[ -f $settings/sep-deep-sleep && $out != *"MagSafe charger fix"* ]] ||
      fail "shipped $m4air on $opt_kr must opt in cleanly" "$out"
  done
  mac "$m4air" t8132 26.6.2 7.3.0-24-1-ARCH default
  export OMARCHY_MAC_SEP_HELPER=$shipped
  echo 's2idle [deep]' >"$mode"
  expect "shipped $m4air on 26.6.2/7.3.0-24 is default" off not-running yes 'restart this Mac'
  "$tool" off >/dev/null
  : >"$work/sudo"
  echo '[s2idle] deep' >"$mode"
  expect "off wins on shipped $m4air default" off turned-off no 'you turned it off'
  out=$("$tool" on 2>&1) || fail "on must re-enable $m4air default on 7.3.0-24" "$out"
  [[ ! -e $settings/no-deep-sleep && $out != *"MagSafe charger fix"* ]] ||
    fail "on must clear no-deep-sleep cleanly on $m4air default" "$out"
  mac "$m4air" t8132 26.6.2 7.3.0-24-1-ARCH default
  export OMARCHY_MAC_SEP_HELPER=$shipped
  touchid
  expect "Touch ID on shipped $m4air on 7.3.0-24 keeps deep sleep" on touch-id no "Touch ID's driver"
  "$tool" off >/dev/null
  : >"$work/sudo"
  echo '[s2idle] deep' >"$mode"
  expect "off wins on shipped $m4air with Touch ID on" off turned-off no 'you turned it off'
done
pass 'shipped J713 and J715 stay opt-in on 7.3.0-22/7.3.0-23 and default from 7.3.0-24, and off wins'

# Shipped table: J813 is allowed as opt-in on 7.3.0-22/7.3.0-23 (warning on `on`
# only when the live device tree lacks the MagSafe property) and defaults from
# 7.3.0-24 only with MagSafe apple,charger-lost-in-deep-sleep.
for opt_kr in 7.3.0-22-1-ARCH 7.3.0-23-143-ARCH; do
  mac j813 t8142 27.2 "$opt_kr" opt-in
  magsafe_node t8142 none
  export OMARCHY_MAC_SEP_HELPER=$shipped
  echo 's2idle [deep]' >"$mode"
  expect "shipped J813 on 27.2/$opt_kr without MagSafe property is opt-in" off not-chosen no 'not turned on'
  out=$("$tool" on 2>&1) || fail "shipped J813 on 27.2/$opt_kr must allow on" "$out"
  [[ -f $settings/sep-deep-sleep && $out == *"MagSafe charger fix"* ]] ||
    fail "shipped J813 on 27.2/$opt_kr without MagSafe property must opt in and warn" "$out"
  mac j813 t8142 27.2 "$opt_kr" opt-in
  magsafe_node t8142 magsafe
  export OMARCHY_MAC_SEP_HELPER=$shipped
  echo 's2idle [deep]' >"$mode"
  out=$("$tool" on 2>&1) || fail "shipped J813 on 27.2/$opt_kr with MagSafe property must allow on" "$out"
  [[ -f $settings/sep-deep-sleep && $out != *"MagSafe charger fix"* ]] ||
    fail "shipped J813 on 27.2/$opt_kr with MagSafe property must not warn" "$out"
done
for dt_state in none usbc-only; do
  mac j813 t8142 27.2 7.3.0-24-1-ARCH default
  magsafe_node t8142 "$dt_state"
  export OMARCHY_MAC_SEP_HELPER=$shipped
  echo 's2idle [deep]' >"$mode"
  expect "shipped J813 on 27.2/7.3.0-24 without MagSafe property ($dt_state)" off not-chosen no 'the device tree this Mac started with lacks the MagSafe charger fix'
  out=$("$tool" on 2>&1) || fail "shipped J813 on 7.3.0-24 ($dt_state) must allow opt-in" "$out"
  [[ -f $settings/sep-deep-sleep && $out == *"the device tree this Mac started with lacks the MagSafe charger fix"* ]] ||
    fail "shipped J813 on 7.3.0-24 ($dt_state) must warn about missing MagSafe fix on opt-in" "$out"
done
mac j813 t8142 27.2 7.3.0-24-1-ARCH default
magsafe_node t8142 magsafe
export OMARCHY_MAC_SEP_HELPER=$shipped
echo 's2idle [deep]' >"$mode"
expect 'shipped J813 on 27.2/7.3.0-24 with MagSafe property is default' off not-running yes 'restart this Mac'
"$tool" off >/dev/null
: >"$work/sudo"
echo '[s2idle] deep' >"$mode"
expect 'off wins on shipped J813 default' off turned-off no 'you turned it off'
out=$("$tool" on 2>&1) || fail 'on must re-enable J813 default on 7.3.0-24 with MagSafe property' "$out"
[[ $out != *"MagSafe charger fix"* ]] || fail 'on must not print MagSafe fault warning when fix is present' "$out"
mac j813 t8142 27.2 7.3.0-24-1-ARCH default
magsafe_node t8142 magsafe
export OMARCHY_MAC_SEP_HELPER=$shipped
touchid
expect 'Touch ID on shipped J813 on 7.3.0-24 with MagSafe property keeps deep sleep' on touch-id no "Touch ID's driver"
"$tool" off >/dev/null
: >"$work/sudo"
echo '[s2idle] deep' >"$mode"
expect 'off wins on shipped J813 with Touch ID on' off turned-off no 'you turned it off'
mac j813 t8142 27.2 7.3.0-23-143-ARCH default
magsafe_node t8142 none
export OMARCHY_MAC_SEP_HELPER=$shipped
touchid
echo '[s2idle] deep' >"$mode"
expect 'Touch ID on shipped J813 before 7.3.0-24 reports MagSafe fault' unavailable kernel no 'charger can drop out in deep sleep on MagSafe'
mac j813 t8142 27.2 7.3.0-24-1-ARCH default
magsafe_node t8142 none
export OMARCHY_MAC_SEP_HELPER=$shipped
touchid
echo '[s2idle] deep' >"$mode"
expect 'Touch ID on shipped J813 on 7.3.0-24 without MagSafe property reports missing MagSafe fix' unavailable kernel no 'the device tree this Mac started with lacks the MagSafe charger fix'
pass 'shipped J813 is opt-in on 7.3.0-22/7.3.0-23 and defaults from 7.3.0-24 only with MagSafe property, and Touch ID/off behave safely'

# Shipped table: J616c and J614c default on 27.2 from 7.3.0-24 while 26.6.2 and
# 7.3.0-22/7.3.0-23 stay opt-in; off wins with Touch ID on or off.
for m4max in j616c j614c; do
  for opt_kr in 7.3.0-22-1-ARCH 7.3.0-23-143-ARCH; do
    mac "$m4max" t6041 27.2 "$opt_kr" opt-in
    export OMARCHY_MAC_SEP_HELPER=$shipped
    echo 's2idle [deep]' >"$mode"
    expect "shipped $m4max on 27.2/$opt_kr is opt-in" off not-chosen no 'not turned on'
    "$tool" on >/dev/null || fail "shipped $m4max on 27.2/$opt_kr must allow on"
    [[ -f $settings/sep-deep-sleep ]] || fail "shipped $m4max on 27.2/$opt_kr must write sep-deep-sleep"
  done
  mac "$m4max" t6041 26.6.2 7.3.0-24-1-ARCH opt-in
  export OMARCHY_MAC_SEP_HELPER=$shipped
  echo 's2idle [deep]' >"$mode"
  expect "shipped $m4max on 26.6.2/7.3.0-24 stays opt-in" off not-chosen no 'not turned on'
  mac "$m4max" t6041 27.2 7.3.0-24-1-ARCH default
  export OMARCHY_MAC_SEP_HELPER=$shipped
  echo 's2idle [deep]' >"$mode"
  expect "shipped $m4max on 27.2/7.3.0-24 is default" off not-running yes 'restart this Mac'
  "$tool" off >/dev/null
  : >"$work/sudo"
  echo '[s2idle] deep' >"$mode"
  expect "off wins on shipped $m4max default" off turned-off no 'you turned it off'
  mac "$m4max" t6041 27.2 7.3.0-24-1-ARCH default
  export OMARCHY_MAC_SEP_HELPER=$shipped
  touchid
  expect "Touch ID on shipped $m4max on 27.2/7.3.0-24 keeps deep sleep" on touch-id no "Touch ID's driver"
  "$tool" off >/dev/null
  : >"$work/sudo"
  echo '[s2idle] deep' >"$mode"
  expect "off wins on shipped $m4max with Touch ID on" off turned-off no 'you turned it off'
done
pass 'shipped J616c and J614c default on 27.2 from 7.3.0-24 while 26.6.2 and older kernels stay opt-in, and off wins'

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

# Shipped table: J413 stays opt-in on 7.3.0-23 (warning on `on` only when the
# live device tree lacks the MagSafe property) and defaults from 7.3.0-24
# (j413_default_kernel) only with MagSafe property.
j413_default_kernel=$(sed -n 's/^j413_default_kernel=//p' "$shipped")
[[ $j413_default_kernel == "7.3.0-24" ]] ||
  fail 'shipped helper must set j413_default_kernel=7.3.0-24' "$j413_default_kernel"
for opt_kr in 7.3.0-23-1-ARCH 7.3.0-23-143-ARCH; do
  mac j413 t8112 13.5 "$opt_kr" opt-in
  magsafe_node t8112 none
  export OMARCHY_MAC_SEP_HELPER=$shipped
  expect "shipped J413 on $opt_kr without MagSafe property is opt-in" off not-chosen no 'not turned on'
  out=$("$tool" on 2>&1) || fail "shipped J413 on $opt_kr must allow on" "$out"
  [[ -f $settings/sep-deep-sleep && $out == *"MagSafe charger fix"* ]] ||
    fail "shipped J413 on $opt_kr without MagSafe property must opt in and warn" "$out"
  mac j413 t8112 13.5 "$opt_kr" opt-in
  magsafe_node t8112 magsafe
  export OMARCHY_MAC_SEP_HELPER=$shipped
  out=$("$tool" on 2>&1) || fail "shipped J413 on $opt_kr with MagSafe property must allow on" "$out"
  [[ -f $settings/sep-deep-sleep && $out != *"MagSafe charger fix"* ]] ||
    fail "shipped J413 on $opt_kr with MagSafe property must not warn" "$out"
done
for dt_state in none usbc-only; do
  mac j413 t8112 13.5 7.3.0-24-1-ARCH default
  magsafe_node t8112 "$dt_state"
  export OMARCHY_MAC_SEP_HELPER=$shipped
  expect "shipped J413 on 7.3.0-24 without MagSafe property ($dt_state)" off not-chosen no 'the device tree this Mac started with lacks the MagSafe charger fix'
  out=$("$tool" on 2>&1) || fail "shipped J413 on 7.3.0-24 ($dt_state) must allow opt-in" "$out"
  [[ -f $settings/sep-deep-sleep && $out == *"the device tree this Mac started with lacks the MagSafe charger fix"* ]] ||
    fail "shipped J413 on 7.3.0-24 ($dt_state) must warn about missing MagSafe fix on opt-in" "$out"
done
mac j413 t8112 13.5 7.3.0-24-1-ARCH default
magsafe_node t8112 magsafe
export OMARCHY_MAC_SEP_HELPER=$shipped
expect 'shipped J413 on 7.3.0-24 with MagSafe property is default' off not-running yes 'restart this Mac'
"$tool" off >/dev/null
: >"$work/sudo"
echo '[s2idle] deep' >"$mode"
expect 'off wins on shipped J413 default' off turned-off no 'you turned it off'
out=$("$tool" on 2>&1) || fail 'on must re-enable J413 default on 7.3.0-24 with MagSafe property' "$out"
[[ $out != *"MagSafe charger fix"* ]] || fail 'on must not print MagSafe fault warning when fix is present' "$out"
mac j413 t8112 13.5 7.3.0-24-1-ARCH default
magsafe_node t8112 magsafe
export OMARCHY_MAC_SEP_HELPER=$shipped
touchid
expect 'Touch ID on shipped J413 on 7.3.0-24 with MagSafe property keeps deep sleep' on touch-id no "Touch ID's driver"
"$tool" off >/dev/null
: >"$work/sudo"
echo '[s2idle] deep' >"$mode"
expect 'off wins on shipped J413 with Touch ID on' off turned-off no 'you turned it off'
pass 'shipped J413 stays opt-in on 7.3.0-23 and defaults from 7.3.0-24 only with MagSafe property, and off wins'

# Shipped table: J415 stays opt-in on 7.3.0-23 (warning on `on` only when the
# live device tree lacks the MagSafe property) and defaults from 7.3.0-24
# (j415_default_kernel) only with MagSafe property.
j415_default_kernel=$(sed -n 's/^j415_default_kernel=//p' "$shipped")
[[ $j415_default_kernel == "7.3.0-24" ]] ||
  fail 'shipped helper must set j415_default_kernel=7.3.0-24' "$j415_default_kernel"
for opt_kr in 7.3.0-23-1-ARCH 7.3.0-23-143-ARCH; do
  mac j415 t8112 13.5 "$opt_kr" opt-in
  magsafe_node t8112 none
  export OMARCHY_MAC_SEP_HELPER=$shipped
  expect "shipped J415 on $opt_kr without MagSafe property is opt-in" off not-chosen no 'not turned on'
  out=$("$tool" on 2>&1) || fail "shipped J415 on $opt_kr must allow on" "$out"
  [[ -f $settings/sep-deep-sleep && $out == *"MagSafe charger fix"* ]] ||
    fail "shipped J415 on $opt_kr without MagSafe property must opt in and warn" "$out"
  mac j415 t8112 13.5 "$opt_kr" opt-in
  magsafe_node t8112 magsafe
  export OMARCHY_MAC_SEP_HELPER=$shipped
  out=$("$tool" on 2>&1) || fail "shipped J415 on $opt_kr with MagSafe property must allow on" "$out"
  [[ -f $settings/sep-deep-sleep && $out != *"MagSafe charger fix"* ]] ||
    fail "shipped J415 on $opt_kr with MagSafe property must not warn" "$out"
done
for dt_state in none usbc-only; do
  mac j415 t8112 13.5 7.3.0-24-1-ARCH default
  magsafe_node t8112 "$dt_state"
  export OMARCHY_MAC_SEP_HELPER=$shipped
  expect "shipped J415 on 7.3.0-24 without MagSafe property ($dt_state)" off not-chosen no 'the device tree this Mac started with lacks the MagSafe charger fix'
  out=$("$tool" on 2>&1) || fail "shipped J415 on 7.3.0-24 ($dt_state) must allow opt-in" "$out"
  [[ -f $settings/sep-deep-sleep && $out == *"the device tree this Mac started with lacks the MagSafe charger fix"* ]] ||
    fail "shipped J415 on 7.3.0-24 ($dt_state) must warn about missing MagSafe fix on opt-in" "$out"
done
mac j415 t8112 13.5 7.3.0-24-1-ARCH default
magsafe_node t8112 magsafe
export OMARCHY_MAC_SEP_HELPER=$shipped
expect 'shipped J415 on 7.3.0-24 with MagSafe property is default' off not-running yes 'restart this Mac'
"$tool" off >/dev/null
: >"$work/sudo"
echo '[s2idle] deep' >"$mode"
expect 'off wins on shipped J415 default' off turned-off no 'you turned it off'
out=$("$tool" on 2>&1) || fail 'on must re-enable J415 default on 7.3.0-24 with MagSafe property' "$out"
[[ $out != *"MagSafe charger fix"* ]] || fail 'on must not print MagSafe fault warning when fix is present' "$out"
mac j415 t8112 13.5 7.3.0-24-1-ARCH default
magsafe_node t8112 magsafe
export OMARCHY_MAC_SEP_HELPER=$shipped
touchid
expect 'Touch ID on shipped J415 on 7.3.0-24 with MagSafe property keeps deep sleep' on touch-id no "Touch ID's driver"
"$tool" off >/dev/null
: >"$work/sudo"
echo '[s2idle] deep' >"$mode"
expect 'off wins on shipped J415 with Touch ID on' off turned-off no 'you turned it off'
pass 'shipped J415 stays opt-in on 7.3.0-23 and defaults from 7.3.0-24 only with MagSafe property, and off wins'

# J293 requires 27.0+ system firmware (iboot1-version >= 20457.1.29) across
# read-only and Touch ID paths, while J313 keeps opt-in below 27.0.
want='needs system firmware 27.0 or newer; update macOS on this Mac'
for bad in '__MISSING__' 'unknown' 'iBoot-13822.81.10' 'mBoot-18000.161.10'; do
  for rows in opt-in default; do
    mac j293 t8103 13.5 7.3.0-22-1-ARCH "$rows"
    echo 's2idle [deep]' >"$mode"
    rm -f "$root/proc/device-tree/chosen/asahi,iboot1-version" "$root/proc/device-tree/chosen/aurora,iboot1-version"
    [[ $bad == "__MISSING__" ]] || printf '%s\0' "$bad" >"$root/proc/device-tree/chosen/asahi,iboot1-version"
    expect "j293 ($rows) with iboot1=$bad" unavailable model no "$want"
    if out=$("$tool" on 2>&1); then
      fail "on must refuse j293 ($rows) with iboot1=$bad" "$out"
    fi
    [[ $out == *"$want"* && ! -e $settings/sep-deep-sleep ]] ||
      fail "on must explain refusal without writing sep-deep-sleep (j293 $rows $bad)" "$out"
    "$tool" off >/dev/null
    [[ -e $settings/no-deep-sleep ]] || fail "off must still write no-deep-sleep (j293 $rows $bad)"
  done
  mac j293 t8103 13.5 7.3.0-22-1-ARCH opt-in
  touchid
  rm -f "$root/proc/device-tree/chosen/asahi,iboot1-version" "$root/proc/device-tree/chosen/aurora,iboot1-version"
  [[ $bad == "__MISSING__" ]] || printf '%s\0' "$bad" >"$root/proc/device-tree/chosen/asahi,iboot1-version"
  expect "j293 Touch ID with iboot1=$bad" unavailable model no "$want"
  if out=$("$tool" on 2>&1); then
    fail "on must refuse j293 Touch ID with iboot1=$bad" "$out"
  fi
done
# Let mode 000 make the firmware unreadable even when the test runs as root.
if (( EUID == 0 )); then
  sed -i '1c#!/usr/bin/env -S setpriv --bounding-set=-dac_override,-dac_read_search /bin/bash' "$shipped"
fi
for bad in 'iBoot-13822.81.10' '__MISSING__' '__UNREADABLE__'; do
  mac j313 t8103 13.5 7.3.0-24-1-ARCH default
  export OMARCHY_MAC_SEP_HELPER=$shipped
  touchid
  rm -f "$root/proc/device-tree/chosen/asahi,iboot1-version" "$root/proc/device-tree/chosen/aurora,iboot1-version"
  if [[ $bad == "__UNREADABLE__" ]]; then
    printf 'mBoot-20457.41.3\0' >"$root/proc/device-tree/chosen/asahi,iboot1-version"
    chmod 000 "$root/proc/device-tree/chosen/asahi,iboot1-version"
  elif [[ $bad != "__MISSING__" ]]; then
    printf '%s\0' "$bad" >"$root/proc/device-tree/chosen/asahi,iboot1-version"
  fi
  expect "j313 Touch ID with iboot1=$bad" unavailable model no "$want"
  if out=$("$tool" on 2>&1); then
    fail "on must refuse j313 Touch ID with iboot1=$bad" "$out"
  fi
  [[ $out == *'linux#8329'* ]] || fail "on must cite #8329 for j313 Touch ID ($bad)" "$out"
  if [[ $bad == "__UNREADABLE__" ]]; then chmod 644 "$root/proc/device-tree/chosen/asahi,iboot1-version"; fi
  # Read-only J313 below 27.0 keeps #454 opt-in behavior.
  mac j313 t8103 13.5 7.3.0-24-1-ARCH default
  export OMARCHY_MAC_SEP_HELPER=$shipped
  echo 's2idle [deep]' >"$mode"
  rm -f "$root/proc/device-tree/chosen/asahi,iboot1-version" "$root/proc/device-tree/chosen/aurora,iboot1-version"
  if [[ $bad == "__UNREADABLE__" ]]; then
    printf 'mBoot-20457.41.3\0' >"$root/proc/device-tree/chosen/asahi,iboot1-version"
    chmod 000 "$root/proc/device-tree/chosen/asahi,iboot1-version"
  elif [[ $bad != "__MISSING__" ]]; then
    printf '%s\0' "$bad" >"$root/proc/device-tree/chosen/asahi,iboot1-version"
  fi
  expect "j313 read-only with iboot1=$bad stays opt-in" off not-chosen no 'not turned on'
  out=$("$tool" on 2>&1) || fail "j313 read-only with iboot1=$bad must still allow on" "$out"
  [[ -f $settings/sep-deep-sleep ]] || fail "j313 read-only with iboot1=$bad must write sep-deep-sleep" "$out"
  if [[ $bad == "__UNREADABLE__" ]]; then chmod 644 "$root/proc/device-tree/chosen/asahi,iboot1-version"; fi
done
mac j313 t8103 13.5 7.3.0-24-1-ARCH default
export OMARCHY_MAC_SEP_HELPER=$shipped
touchid
printf 'mBoot-20457.1.29\0' >"$root/proc/device-tree/chosen/asahi,iboot1-version"
expect 'j313 Touch ID on mBoot-20457.1.29 keeps deep sleep' on touch-id no "Touch ID's driver"
mac j293 t8103 13.5 7.3.0-22-1-ARCH opt-in
echo 's2idle [deep]' >"$mode"
printf 'mBoot-20457.61.4\0' >"$root/proc/device-tree/chosen/asahi,iboot1-version"
expect 'j293 opt-in on mBoot-20457.61.4' off not-chosen no 'available, but not turned on'
out=$("$tool" on 2>&1) || fail 'on must succeed on j293 with mBoot-20457.61.4' "$out"
[[ -f $settings/sep-deep-sleep ]] || fail 'on must write sep-deep-sleep on j293 with mBoot-20457.61.4'
"$tool" off >/dev/null
: >"$work/sudo"
echo '[s2idle] deep' >"$mode"
expect 'off wins on j293 with mBoot-20457.61.4' off turned-off no 'you turned it off'
pass 'omarchy-mac-deep-sleep enforces 27.0+ system firmware on J293 and J313 Touch ID and keeps off winning'

# Shipped table: J293 stays opt-in on 7.3.0-22/7.3.0-23 and defaults from
# 7.3.0-24 (27.0+ system firmware).
for opt_kr in 7.3.0-22-1-ARCH 7.3.0-23-143-ARCH; do
  mac j293 t8103 13.5 "$opt_kr" opt-in
  export OMARCHY_MAC_SEP_HELPER=$shipped
  echo 's2idle [deep]' >"$mode"
  expect "shipped J293 on 13.5/$opt_kr is opt-in" off not-chosen no 'not turned on'
  out=$("$tool" on 2>&1) || fail "shipped J293 on $opt_kr must allow on" "$out"
  [[ -f $settings/sep-deep-sleep && $out != *"MagSafe charger fix"* ]] ||
    fail "shipped J293 on $opt_kr must opt in cleanly" "$out"
done
mac j293 t8103 13.5 7.3.0-24-1-ARCH default
export OMARCHY_MAC_SEP_HELPER=$shipped
echo 's2idle [deep]' >"$mode"
expect 'shipped J293 on 13.5/7.3.0-24 is default' off not-running yes 'restart this Mac'
printf 'iBoot-13822.81.10\0' >"$root/proc/device-tree/chosen/asahi,iboot1-version"
expect 'shipped J293 on 13.5/7.3.0-24 with 26.3 system firmware is unavailable' unavailable model no 'needs system firmware 27.0 or newer; update macOS on this Mac'
printf 'mBoot-20457.41.3\0' >"$root/proc/device-tree/chosen/asahi,iboot1-version"
"$tool" off >/dev/null
: >"$work/sudo"
echo '[s2idle] deep' >"$mode"
expect 'off wins on shipped J293 default' off turned-off no 'you turned it off'
out=$("$tool" on 2>&1) || fail 'on must re-enable J293 default on 7.3.0-24' "$out"
[[ ! -e $settings/no-deep-sleep && $out != *"MagSafe charger fix"* ]] ||
  fail 'on must clear no-deep-sleep cleanly on J293 default' "$out"
pass 'shipped J293 stays opt-in on 7.3.0-22/7.3.0-23 and defaults from 7.3.0-24, and off wins'

# Shipped table: J414c (14-inch M2 Max) is default from 7.3.0-23, unavailable before 7.3.0-23, and off wins.
mac j414c t6021 13.5 7.3.0-22-1-ARCH opt-in
export OMARCHY_MAC_SEP_HELPER=$shipped
echo 's2idle [deep]' >"$mode"
expect 'shipped J414c on 13.5/7.3.0-22 is unavailable' unavailable model no 'needs linux-aurora 7.3.0-23 or newer'
mac j414c t6021 13.5 7.3.0-23-1-ARCH default
export OMARCHY_MAC_SEP_HELPER=$shipped
echo 's2idle [deep]' >"$mode"
expect 'shipped J414c on 13.5/7.3.0-23 is default' off not-running yes 'restart this Mac'
"$tool" off >/dev/null
: >"$work/sudo"
echo '[s2idle] deep' >"$mode"
expect 'off wins on shipped J414c default' off turned-off no 'you turned it off'
out=$("$tool" on 2>&1) || fail 'on must re-enable J414c default on 7.3.0-23' "$out"
[[ ! -e $settings/no-deep-sleep ]] || fail 'on must clear no-deep-sleep on J414c default' "$out"
pass 'shipped J414c defaults to deep sleep from 7.3.0-23, refuses older kernels, and off wins'

# Shipped table: J416c (16-inch M2 Max) is default from 7.3.0-24 (first kernel with #8642),
# unavailable on 7.3.0-23, Touch ID fault below 7.3.0-22, and off wins.
mac j416c t6021 13.5 7.3.0-23-1-ARCH opt-in
export OMARCHY_MAC_SEP_HELPER=$shipped
echo 's2idle [deep]' >"$mode"
expect 'shipped J416c on 13.5/7.3.0-23 is unavailable' unavailable model no 'needs linux-aurora 7.3.0-24 or newer'
mac j416c t6021 13.5 7.3.0-24-1-ARCH default
export OMARCHY_MAC_SEP_HELPER=$shipped
echo 's2idle [deep]' >"$mode"
expect 'shipped J416c on 13.5/7.3.0-24 is default' off not-running yes 'restart this Mac'
"$tool" off >/dev/null
: >"$work/sudo"
echo '[s2idle] deep' >"$mode"
expect 'off wins on shipped J416c default' off turned-off no 'you turned it off'
out=$("$tool" on 2>&1) || fail 'on must re-enable J416c default on 7.3.0-24' "$out"
[[ ! -e $settings/no-deep-sleep ]] || fail 'on must clear no-deep-sleep on J416c default' "$out"
mac j416c t6021 13.5 7.3.0-21-1-ARCH opt-in
export OMARCHY_MAC_SEP_HELPER=$shipped
touchid
echo '[s2idle] deep' >"$mode"
expect 'shipped J416c Touch ID on 7.3.0-21 hits #5619 fault' unavailable kernel no 'linux#5619'
pass 'shipped J416c defaults to deep sleep from 7.3.0-24, refuses 7.3.0-23, guards Touch ID below 7.3.0-22, and off wins'

# Shipped table: J316c (16-inch M1 Max) is default (may-select) from 7.3.0-24,
# unavailable on 7.3.0-23 (including Touch ID), and off wins.
mac j316c t6001 13.5 7.3.0-23-1-ARCH opt-in
export OMARCHY_MAC_SEP_HELPER=$shipped
echo '[s2idle] deep' >"$mode"
expect 'shipped J316c on 13.5/7.3.0-23 is unavailable' unavailable model no 'needs linux-aurora 7.3.0-24 or newer'
mac j316c t6001 13.5 7.3.0-24-1-ARCH default
export OMARCHY_MAC_SEP_HELPER=$shipped
echo '[s2idle] deep' >"$mode"
expect 'shipped J316c on 13.5/7.3.0-24 is default' off not-running yes 'restart this Mac'
"$tool" off >/dev/null
: >"$work/sudo"
echo '[s2idle] deep' >"$mode"
expect 'off wins on shipped J316c default' off turned-off no 'you turned it off'
out=$("$tool" on 2>&1) || fail 'on must re-enable J316c default on 7.3.0-24' "$out"
[[ ! -e $settings/no-deep-sleep ]] || fail 'on must clear no-deep-sleep on J316c default' "$out"
mac j316c t6001 13.5 7.3.0-23-1-ARCH opt-in
export OMARCHY_MAC_SEP_HELPER=$shipped
touchid
echo 's2idle [deep]' >"$mode"
expect 'shipped J316c Touch ID on 7.3.0-23 follows row and is unavailable' unavailable model no 'needs linux-aurora 7.3.0-24 or newer'
pass 'shipped J316c defaults to deep sleep from 7.3.0-24, refuses 7.3.0-23, follows row with Touch ID, and off wins'

# Shipped table: J604 defaults on 27.2 from 7.3.0-24; J713 and J715 are opt-in on 27.2 from 7.3.0-24.
mac j604 t8132 27.2 7.3.0-23-1-ARCH opt-in
export OMARCHY_MAC_SEP_HELPER=$shipped
echo 's2idle [deep]' >"$mode"
expect 'shipped J604 on 27.2/7.3.0-23 is unavailable' unavailable model no 'needs linux-aurora 7.3.0-24 or newer'
mac j604 t8132 27.2 7.3.0-24-1-ARCH default
export OMARCHY_MAC_SEP_HELPER=$shipped
echo 's2idle [deep]' >"$mode"
expect 'shipped J604 on 27.2/7.3.0-24 is default' off not-running yes 'restart this Mac'
"$tool" off >/dev/null
: >"$work/sudo"
echo '[s2idle] deep' >"$mode"
expect 'off wins on shipped J604 27.2 default' off turned-off no 'you turned it off'
mac j604 t8132 27.2 7.3.0-24-1-ARCH default
export OMARCHY_MAC_SEP_HELPER=$shipped
touchid
echo 's2idle [deep]' >"$mode"
expect 'Touch ID on shipped J604 on 27.2/7.3.0-24 keeps deep sleep' on touch-id no "Touch ID's driver"
mac j604 t8132 27.2 7.3.0-21-1-ARCH opt-in
export OMARCHY_MAC_SEP_HELPER=$shipped
touchid
echo '[s2idle] deep' >"$mode"
expect 'Touch ID on shipped J604 on 27.2/7.3.0-21 hits #6746 fault' unavailable kernel no 'linux#6746'

for m4air in j713 j715; do
  mac "$m4air" t8132 27.2 7.3.0-23-1-ARCH opt-in
  export OMARCHY_MAC_SEP_HELPER=$shipped
  echo 's2idle [deep]' >"$mode"
  expect "shipped $m4air on 27.2/7.3.0-23 is unavailable" unavailable model no 'needs linux-aurora 7.3.0-24 or newer'
  mac "$m4air" t8132 27.2 7.3.0-24-1-ARCH opt-in
  export OMARCHY_MAC_SEP_HELPER=$shipped
  echo 's2idle [deep]' >"$mode"
  expect "shipped $m4air on 27.2/7.3.0-24 is opt-in" off not-chosen no 'not turned on'
  "$tool" on >/dev/null || fail "shipped $m4air on 27.2/7.3.0-24 must allow on"
  [[ -f $settings/sep-deep-sleep ]] || fail "shipped $m4air on 27.2/7.3.0-24 must write sep-deep-sleep"
  "$tool" off >/dev/null
  : >"$work/sudo"
  echo '[s2idle] deep' >"$mode"
  expect "off wins on shipped $m4air on 27.2" off turned-off no 'you turned it off'
  mac "$m4air" t8132 27.2 7.3.0-24-1-ARCH opt-in
  export OMARCHY_MAC_SEP_HELPER=$shipped
  touchid
  echo 's2idle [deep]' >"$mode"
  expect "Touch ID on shipped $m4air on 27.2/7.3.0-24 keeps deep sleep" on touch-id no "Touch ID's driver"
  mac "$m4air" t8132 27.2 7.3.0-21-1-ARCH opt-in
  export OMARCHY_MAC_SEP_HELPER=$shipped
  touchid
  echo '[s2idle] deep' >"$mode"
  expect "Touch ID on shipped $m4air on 27.2/7.3.0-21 hits #6746 fault" unavailable kernel no 'linux#6746'
done
pass 'shipped J604 defaults and J713/J715 are opt-in on 27.2 from 7.3.0-24, refusing 7.3.0-23, with Touch ID #6746 guard'
