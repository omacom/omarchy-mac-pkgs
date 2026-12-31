#!/bin/bash
set -euo pipefail
# shellcheck source=base-test.sh
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/base-test.sh"

t=$(mktemp -d)
loop=""
cleanup() {
  if [[ -n $loop ]] && kill -0 "$loop" 2>/dev/null; then
    kill "$loop" 2>/dev/null || true
    "$REAL_SLEEP" 0.1
    kill -KILL "$loop" 2>/dev/null || true
  fi
  rm -rf "$t"
}
trap cleanup EXIT
REAL_SLEEP=$(command -v sleep)
export REAL_SLEEP
"$ROOT/install" "$t/stage"
auto="$t/stage/usr/bin/omarchy-display-white-point-auto"
units="$t/stage/usr/lib/systemd/user"
unit="$units/omarchy-display-white-point-auto.service"
wants="$units/graphical-session.target.wants/omarchy-display-white-point-auto.service"
[[ -x $auto ]] || fail "omarchy-display-white-point-auto is staged executable"
grep -F 'Follow the colour of the room light with the display white point' "$auto" >/dev/null || fail "command metadata"
[[ -f $unit ]] || fail "user unit is staged"
[[ -L $wants && $(readlink "$wants") == "../omarchy-display-white-point-auto.service" ]] || fail "unit linked to the session"
grep -qxF 'ConditionPathExists=%h/.local/state/omarchy/toggles/white-point-auto-on' "$unit" || fail "unit waits for the on toggle"
grep -qxF 'ExecCondition=/usr/bin/omarchy-hw-apple-silicon' "$unit" || fail "unit gates on omarchy-hw-apple-silicon"
grep -qxF 'ExecCondition=/usr/bin/omarchy-display-white-point-auto --available' "$unit" || fail "unit gates on the colour sensor"
grep -qxF 'ExecStart=/usr/bin/omarchy-display-white-point-auto' "$unit" || fail "unit runs the loop"

if command -v systemd-analyze >/dev/null 2>&1; then
  systemd-analyze --root="$t/stage" cat-config systemd/user/omarchy-display-white-point-auto.service 2>/dev/null |
    grep -qxF 'ExecStart=/usr/bin/omarchy-display-white-point-auto' ||
    fail "systemd cat-config reads the staged unit"
  # As in gpu-check-test.sh: verify under --root, and accept a container where even a trivial unit cannot verify.
  verify_root="$t/verify-root"
  stub_systemd_boot_targets "$verify_root"
  mkdir -p "$verify_root/usr/lib/systemd/system/graphical-session.target.wants" "$verify_root/usr/bin"
  cp "$unit" "$verify_root/usr/lib/systemd/system/omarchy-display-white-point-auto.service"
  ln -sfn ../omarchy-display-white-point-auto.service \
    "$verify_root/usr/lib/systemd/system/graphical-session.target.wants/omarchy-display-white-point-auto.service"
  printf '[Unit]\nDescription=Graphical Session\nDefaultDependencies=no\n' >"$verify_root/usr/lib/systemd/system/graphical-session.target"
  printf '[Service]\nExecStart=/usr/bin/omarchy-hw-apple-silicon\n' >"$verify_root/usr/lib/systemd/system/probe.service"
  cp "$auto" "$verify_root/usr/bin/omarchy-display-white-point-auto"
  printf '#!/bin/bash\nexit 0\n' >"$verify_root/usr/bin/omarchy-hw-apple-silicon"
  chmod +x "$verify_root/usr/bin/"*
  if verify_out=$(systemd-analyze --root="$verify_root" verify --man=no /usr/lib/systemd/system/omarchy-display-white-point-auto.service 2>&1) && [[ -z $verify_out ]]; then
    pass "the staged unit passes systemd-analyze verify"
  elif probe_out=$(systemd-analyze --root="$verify_root" verify --man=no /usr/lib/systemd/system/probe.service 2>&1) && [[ -z $probe_out ]]; then
    fail "systemd-analyze verifies the staged unit" "$verify_out"
  else
    pass "the staged unit is read by systemd (systemd-analyze verify unsupported in this container)"
  fi
else
  pass "the white point loop is staged with its user unit (systemd-analyze unavailable here)"
fi

mkdir -p "$t/bin" "$t/home" "$t/run"
printf '#!/bin/bash\nexit 0\n' >"$t/bin/omarchy-hw-apple-silicon"
# hyprsunset as hyprctl sees it: its temperature in $SCREEN, no answer while $SCREEN is missing.
# FAIL_AT refuses that temperature; PAUSE_AT holds the call open, right after the write, until $RELEASE exists.
cat >"$t/bin/hyprctl" <<'SH'
#!/bin/bash
[[ $1 == hyprsunset && -f $SCREEN ]] || exit 3
case $2 in
  temperature)
    if [[ -n ${3:-} ]]; then
      [[ ${FAIL_AT:-} == "$3" ]] && exit 4
      echo false >"$SCREEN.identity"
      echo "$3" >"$SCREEN"; echo "temperature $3" >>"$CALLS"
      if [[ ${PAUSE_AT:-} == "$3" ]]; then
        printf '%s\n' "$$" >"$PAUSED.tmp" && mv -f "$PAUSED.tmp" "$PAUSED"
        while [[ ! -e $RELEASE ]]; do "$REAL_SLEEP" 0.05; done
      fi
      echo ok
    else
      temperature=$(<"$SCREEN")
      [[ -n ${READS:-} ]] && echo "$temperature" >>"$READS"
      echo "$temperature"
    fi
    ;;
  identity)
    if [[ ${3:-} == get ]]; then
      cat "$SCREEN.identity"
    elif [[ -e $SCREEN.fail-identity ]]; then
      mv "$SCREEN.fail-identity" "$SCREEN"
      exit 4
    else
      echo true >"$SCREEN.identity"
      echo identity >>"$CALLS"; echo ok
    fi
    ;;
esac
SH
printf '#!/bin/bash\nexit 1\n' >"$t/bin/pgrep"
# shellcheck disable=SC2016 # the stand-in expands $CALLS when it runs
printf '#!/bin/bash\necho "start $*" >>"$CALLS"\n' >"$t/bin/uwsm-app"
# shellcheck disable=SC2016 # the stand-in expands $CALLS when it runs
printf '#!/bin/bash\necho "shell $*" >>"$CALLS"\n' >"$t/bin/omarchy-shell"
# The fade's short pauses are skipped and the loop's 3 s poll is shortened.
# shellcheck disable=SC2016 # the stand-in expands its own $1 when it runs
printf '#!/bin/bash\n[[ $1 == 0.* ]] && exit 0\n[[ $1 == "3" ]] && set -- "${POLL_STUB:-0.01}"\nexec "$REAL_SLEEP" "$@" >/dev/null 2>&1\n' >"$t/bin/sleep"
chmod +x "$t/bin/"*
export PATH="$t/bin:$PATH" HOME="$t/home" XDG_RUNTIME_DIR="$t/run" SCREEN="$t/screen" CALLS="$t/calls" READS="$t/reads" PAUSED="$t/paused" RELEASE="$t/release"
: >"$READS"
unset XDG_STATE_HOME
state="$t/run/omarchy-display-white-point-auto"
toggle="$t/home/.local/state/omarchy/toggles/white-point-auto-on"

# A quarter of the way from the panel's 6500 K to the room, in mired, kept between 4800 K and 6500 K.
[[ $("$auto" --map-cct 2700) == 4800 && $("$auto" --map-cct 4000) == 5600 && $("$auto" --map-cct 5000) == 6050 ]] ||
  fail "warm rooms" "$("$auto" --map-cct 2700) $("$auto" --map-cct 4000) $("$auto" --map-cct 5000)"
[[ $("$auto" --map-cct 6500) == 6500 && $("$auto" --map-cct 9000) == 6500 && $("$auto" --map-cct 1000) == 4800 ]] ||
  fail "daylight and the warm limit" "$("$auto" --map-cct 6500) $("$auto" --map-cct 9000) $("$auto" --map-cct 1000)"
"$auto" --map-cct >/dev/null 2>&1 && fail "map-cct without a value should fail"
"$auto" --map-cct warm >/dev/null 2>&1 && fail "map-cct with a word should fail"
pass "a room's colour temperature maps to a white point between 4800 K and native 6500 K"

# A skipped systemd condition can return success from start without running the unit.
cat >"$t/bin/systemctl" <<'SH'
#!/bin/bash
set -eu
unit=omarchy-display-white-point-auto.service
toggle="$HOME/.local/state/omarchy/toggles/white-point-auto-on"
active="$XDG_RUNTIME_DIR/active"
echo "$*" >>"$XDG_RUNTIME_DIR/service-calls"
case "$*" in
  "--user start $unit")
    [[ -f $toggle ]] || exit 1
    case ${START_RESULT:-} in
      fail) exit 1 ;;
      skip) exit 0 ;;
      *) touch "$active" ;;
    esac
    ;;
  "--user is-active --quiet $unit") [[ -e $active ]] ;;
  "--user show --property=ActiveState --value $unit")
    [[ -z ${QUERY_FAIL:-} ]] || exit 1
    if [[ -e $active ]]; then
      echo active
    else
      echo inactive
    fi
    ;;
  "--user stop $unit")
    [[ ! -e $toggle && -z ${STOP_FAIL:-} ]] || exit 1
    rm -f "$active"
    ;;
  *) exit 2 ;;
esac
SH
chmod +x "$t/bin/systemctl"
unset START_RESULT STOP_FAIL QUERY_FAIL

# The M1 Air's sensor, an older kernel's sensor without colour channels, and the lid angle sensor alone.
mkdir -p "$t/iio/iio:device0" "$t/old/iio:device0" "$t/lid/iio:device0"
printf 'aop-sensors-als\n' >"$t/iio/iio:device0/name"
printf 'aop-sensors-als\n' >"$t/old/iio:device0/name"
printf 'aop-sensors-las\n' >"$t/lid/iio:device0/name"
echo 0.041814 >"$t/old/iio:device0/in_illuminance_input"
echo 1 >"$t/lid/iio:device0/in_colortemp_input"; echo 1 >"$t/lid/iio:device0/in_illuminance_input"
sensor="$t/iio/iio:device0"
room() { echo "$1" >"$sensor/in_illuminance_input"; echo "$2" >"$sensor/in_colortemp_input"; }
room 92.265228 6200.377929
OMARCHY_IIO_DEVICES_DIR="$t/iio" "$auto" --available || fail "--available with a colour sensor"
OMARCHY_IIO_DEVICES_DIR="$t/old" "$auto" --available && fail "--available with a sensor that has no colour temperature"
OMARCHY_IIO_DEVICES_DIR="$t/lid" "$auto" --available && fail "--available with only the lid angle sensor"
printf '#!/bin/bash\nexit 1\n' >"$t/bin/omarchy-hw-apple-silicon"
OMARCHY_IIO_DEVICES_DIR="$t/iio" "$auto" --available && fail "--available off Apple Silicon"
if map_out=$("$auto" --map-cct 2700 2>"$t/map-err"); then fail "--map-cct off Apple Silicon should fail"; fi
[[ -z $map_out ]] || fail "--map-cct off Apple Silicon prints nothing" "$map_out"
grep -q 'Apple Silicon' "$t/map-err" || fail "--map-cct off Apple Silicon says why" "$(<"$t/map-err")"
"$auto" --once || fail "the loop off Apple Silicon has nothing to do and exits 0"
for action in on off status; do
  if OMARCHY_IIO_DEVICES_DIR="$t/iio" "$auto" "$action" >/dev/null 2>&1; then fail "$action off Apple Silicon"; fi
done
printf '#!/bin/bash\nexit 0\n' >"$t/bin/omarchy-hw-apple-silicon"
pass "--available needs an ambient light sensor with a colour temperature channel"
export OMARCHY_IIO_DEVICES_DIR="$t/iio"

screen() { cat "$SCREEN"; }
write_screen() { printf '%s\n' "$1" >"$SCREEN.tmp" && mv -f "$SCREEN.tmp" "$SCREEN"; }
reset() { write_screen "$1"; echo false >"$SCREEN.identity"; : >"$CALLS"; : >"$READS"; }
screen_is() { [[ $(screen 2>/dev/null || true) == "$1" ]]; }
refreshed_at() {
  local tail_lines line_one line_two
  tail_lines=$(tail -n 2 "$CALLS" 2>/dev/null || true)
  line_one=${tail_lines%%$'\n'*}
  line_two=${tail_lines#*$'\n'}
  [[ $tail_lines == *$'\n'* && $line_one == "temperature $1" && $line_two == "shell -q nightlight refresh" ]] &&
    screen_is "$1"
}
settled_between() {
  local tail_lines line_one line_two temperature
  tail_lines=$(tail -n 2 "$CALLS" 2>/dev/null || true)
  line_one=${tail_lines%%$'\n'*}
  line_two=${tail_lines#*$'\n'}
  if [[ $tail_lines == *$'\n'* && $line_two == "shell -q nightlight refresh" && $line_one =~ ^temperature\ ([0-9]+)$ ]]; then
    temperature=${BASH_REMATCH[1]}
    (( temperature >= $1 && temperature <= $2 )) && screen_is "$temperature"
  else
    return 1
  fi
}
read_at_least() {
  local count
  count=$(grep -cxF "$1" "$READS" 2>/dev/null) || count=0
  (( count >= $2 ))
}
state_cleared() { [[ ! -e $state ]]; }
fade_paused() {
  local pause_pid=""
  [[ -s $PAUSED ]] || return 1
  pause_pid=$(<"$PAUSED")
  if [[ $pause_pid =~ ^[0-9]+$ ]] && kill -0 "$pause_pid" 2>/dev/null; then
    return 0
  else
    fail "the fade pause expired before it was observed" "$(screen 2>/dev/null || echo missing)"
  fi
}
write_progress() {
  printf '%s:%s' "$(screen 2>/dev/null || true)" "$(wc -l <"$CALLS" 2>/dev/null || echo 0)"
}
read_progress() {
  local count
  count=$(grep -cxF "$expected_read" "$READS" 2>/dev/null) || count=0
  printf '%s' "$count"
}
# Wait for a condition while the loop stays alive and advances the chosen progress signal.
wait_loop() {
  local label=$1 progress_function=$2
  shift 2
  local idle=0 total=0 progress="" current_progress=""
  while true; do
    if ! kill -0 "$loop" 2>/dev/null; then
      fail "$label (loop exited)" "screen=$(screen 2>/dev/null || echo missing)"
    fi
    if "$@"; then
      if kill -0 "$loop" 2>/dev/null; then
        return 0
      else
        fail "$label (loop exited)" "screen=$(screen 2>/dev/null || echo missing)"
      fi
    fi
    current_progress=$("$progress_function")
    if [[ $current_progress != "$progress" ]]; then
      progress=$current_progress
      idle=0
    else
      idle=$(( idle + 1 ))
    fi
    total=$(( total + 1 ))
    if (( idle >= 80 || total >= 1200 )); then
      fail "$label (stalled)" "screen=$(screen 2>/dev/null || echo missing) calls=$(wc -l <"$CALLS" 2>/dev/null || echo 0)"
    fi
    "$REAL_SLEEP" 0.1
  done
}
wait_refresh_at() { wait_loop "$1" write_progress refreshed_at "$2"; }
wait_reads() {
  expected_read=$2
  wait_loop "$1" read_progress read_at_least "$2" "$3"
}
wait_exit() {
  local label=$1 idle=0 total=0 progress="" current_progress="" status=0
  while kill -0 "$loop" 2>/dev/null; do
    current_progress=$(write_progress)
    if [[ $current_progress != "$progress" ]]; then
      progress=$current_progress
      idle=0
    else
      idle=$(( idle + 1 ))
    fi
    total=$(( total + 1 ))
    if (( idle >= 80 || total >= 600 )); then
      fail "$label (stalled)" "screen=$(screen 2>/dev/null || echo missing)"
    fi
    "$REAL_SLEEP" 0.1
  done
  wait "$loop" || status=$?
  loop=""
  if (( status != 0 )); then
    fail "$label (exit $status)" "screen=$(screen 2>/dev/null || echo missing)"
  fi
}
stop_loop() {
  kill -TERM "$loop"
  wait_exit "$1"
}

reset 6000; room 300 2700
"$auto" --once
[[ ! -s $CALLS && $(screen) == 6000 ]] || fail "without the on toggle nothing is written" "$(tr '\n' ' ' <"$CALLS")"
pass "the loop does nothing until its toggle is created"

if "$auto" on --once >/dev/null 2>&1; then fail "on takes no options"; fi
if "$auto" --once off >/dev/null 2>&1; then fail "off cannot be combined with the loop"; fi
if OMARCHY_IIO_DEVICES_DIR="$t/old" "$auto" on >/dev/null 2>&1; then fail "on without a colour sensor"; fi
[[ ! -e $toggle && ! -e $t/run/service-calls ]] || fail "unsupported controls leave settings and services alone"
pass "the controls require Apple Silicon and on requires a colour sensor"

[[ $("$auto" status) == $'Automatic white point is off.\nThe user service is inactive.' ]] || fail "off by default"
for result in fail skip; do
  if START_RESULT=$result "$auto" on >/dev/null 2>&1; then fail "start reported success after $result"; fi
  [[ ! -e $toggle ]] || fail "a failed first start left the toggle on"
done
echo saved >"$toggle"
if START_RESULT=fail "$auto" on >/dev/null 2>&1; then fail "failed start with a previous opt-in"; fi
[[ $(<"$toggle") == saved && $("$auto" status) == *"is on."*"service is inactive."* ]] || fail "keep a previous opt-in and report an inactive unit"
pass "a failed or skipped start rolls back only a new opt-in"

"$auto" on >/dev/null
[[ -e $t/run/active && $("$auto" status) == *"is on."*"service is active."* ]] || fail "start the user service"
[[ $(OMARCHY_IIO_DEVICES_DIR="$t/old" "$auto" status) == *"service is active."*"No colour sensor"* ]] || fail "report both a running service and a missing sensor"
[[ $(QUERY_FAIL=1 "$auto" status) == *"is on."*"Could not check the user service."* ]] || fail "report an unreachable user service"
OMARCHY_IIO_DEVICES_DIR="$t/old" "$auto" off >/dev/null
[[ ! -e $toggle && ! -e $t/run/active ]] || fail "off stops the unit even if the sensor is gone"
"$auto" on >/dev/null
if STOP_FAIL=1 "$auto" off >/dev/null 2>&1; then fail "report failure to stop"; fi
[[ ! -e $toggle ]] || fail "the running loop must still see the off request"
[[ $("$auto" status) == *"is off."*"service is active."* ]] || fail "report the active service after a failed stop"
pass "status reports the saved setting, service state and missing sensor independently"
"$auto" off >/dev/null
"$auto" on >/dev/null
[[ -f $toggle && ! -s $CALLS && ! -s $READS && ! -e $state ]] || fail "only the loop touches the display and night light state"
pass "on and off manage the user's service and leave night light to the loop"

mkdir "$t/late"
( "$REAL_SLEEP" 0.2; ln -s "$sensor" "$t/late/iio:device0" ) &
OMARCHY_IIO_DEVICES_DIR="$t/late" "$auto" --available || fail "the session waits for a late colour sensor"
wait "$!"
pass "a late colour sensor can still start the unit"

"$auto" --once
[[ $(screen) == 4800 && $(<"$state") == 4800 ]] || fail "a warm room warms the screen" "$(screen) $(<"$state")"
grep -q identity "$CALLS" && fail "a warm white point is not the identity matrix"
reset 4800; room 300 4000; "$auto" --once
[[ $(screen) == 5600 && $(<"$state") == 5600 ]] || fail "a less warm room follows" "$(screen)"
pass "a warm room warms the screen from hyprsunset's default, and the record says what was written"

reset 5600; room 300 4100; "$auto" --once
[[ ! -s $CALLS ]] || fail "a change under 100 K is not written" "$(tr '\n' ' ' <"$CALLS")"
reset 5600; room 2 2700; "$auto" --once
[[ ! -s $CALLS ]] || fail "a dim room's colour is not used" "$(tr '\n' ' ' <"$CALLS")"
reset 5600; echo 0.041814 >"$sensor/in_illuminance_input"; : >"$sensor/in_colortemp_input"; "$auto" --once
[[ ! -s $CALLS ]] || fail "a dark room without a colour reading holds the white point" "$(tr '\n' ' ' <"$CALLS")"
pass "small changes, dim rooms and a dark room with no colour reading leave the white point"

reset 5600; room 1000 7000; "$auto" --once
[[ $(screen) == 6500 ]] || fail "daylight returns to native white" "$(screen)"
grep -qx identity "$CALLS" || fail "daylight puts the identity matrix back" "$(tr '\n' ' ' <"$CALLS")"
[[ ! -e $state ]] || fail "at native white the loop holds nothing" "$(<"$state")"
reset 6500; "$auto" --once
[[ ! -s $CALLS ]] || fail "native white already shown is left" "$(tr '\n' ' ' <"$CALLS")"
pass "daylight puts the identity matrix back and holds nothing"

for value in 6500 4000; do
  reset 6480; echo 6480 >"$state"
  echo "$value" >"$SCREEN.fail-identity"
  "$auto" --once
  if (( value == 6500 )); then
    [[ $(<"$SCREEN.identity") == "true" ]] || fail "retry a failed identity restore"
  else
    [[ $(<"$SCREEN.identity") == "false" && $(screen) == 4000 ]] || fail "a retry must not cancel night light"
  fi
done
pass "a failed identity restore is retried only while native white is still requested"

# A stale record from another session must not claim a matching night light.
echo 4800 >"$state"
mkdir "$t/new-run"
reset 4800; room 1000 7000
XDG_RUNTIME_DIR="$t/new-run" "$auto" --once
[[ ! -s $CALLS ]] || fail "night light in a new session belongs to that session"

# Night light is any warm temperature this loop did not write, including one warmer than its own limit or not.
for night in 4000 5000 5900; do
  reset "$night"; room 300 2700; "$auto" --once
  [[ ! -s $CALLS && $(screen) == "$night" ]] || fail "night light at $night K is left alone" "$(tr '\n' ' ' <"$CALLS")"
done
rm -f "$state"
reset 4000; room 1000 7000; "$auto" --once
[[ ! -s $CALLS ]] || fail "night light is left even in daylight" "$(tr '\n' ' ' <"$CALLS")"
pass "night light, at 4000, 5000 or 5900 K, is never overwritten"

# A restarted hyprsunset (6000 K) in a warm room.
echo 5600 >"$state"; reset 6000; room 300 4000; "$auto" --once
[[ $(screen) == 5600 ]] || fail "after a hyprsunset restart the room's white point comes back" "$(screen)"
# Night light seen and then turned off (6500 K and the identity matrix): the room's white point comes back.
echo 5600 >"$state"; reset 4000; room 300 4000; "$auto" --once
[[ ! -s $CALLS && ! -e $state ]] || fail "night light over the loop's white point ends its ownership" "$(tr '\n' ' ' <"$CALLS")"
echo 6500 >"$SCREEN"; "$auto" --once
[[ $(screen) == 5600 ]] || fail "after night light is turned off the room's white point comes back" "$(screen)"
pass "after night light is turned off, or hyprsunset restarts, the room's white point comes back"

# Ownership lost without a fade must not survive in the record, or a later night light at that value is claimed.
echo 4800 >"$state"; reset 4000; room 1000 7000; "$auto" --once
[[ ! -e $state ]] || fail "the record is cleared when night light takes the screen in daylight" "$(<"$state")"
reset 4800; room 1000 7000; "$auto" --once
[[ ! -s $CALLS ]] || fail "a later night light at the old value is not claimed" "$(tr '\n' ' ' <"$CALLS")"
pass "the state file is cleared when night light takes over without a fade"

# The loop holds 4800 K and night light is toggled: native white (6500 K) is left alone until night light
# is toggled again or the room shifts.
reset 6000; room 300 2700; rm -f "$state"
"$auto" & loop=$!
wait_refresh_at "the loop warms the screen" 4800
[[ $(screen) == "4800" ]] || fail "the loop warms the screen" "$(screen)"
: >"$CALLS"; : >"$READS"; write_screen 6500
wait_reads "a toggle to native white is held" 6500 3
[[ $(screen) == "6500" && ! -s $CALLS && ! -e $state ]] || fail "a toggle to native white is held" "$(screen) $(tr '\n' ' ' <"$CALLS")"
: >"$READS"; write_screen 4000
wait_reads "night light on is left alone" 4000 3
[[ $(screen) == "4000" && ! -s $CALLS ]] || fail "night light on is left alone" "$(screen) $(tr '\n' ' ' <"$CALLS")"
write_screen 6500
wait_refresh_at "night light turned off lets the room's white point back" 4800
[[ $(screen) == "4800" ]] || fail "night light turned off lets the room's white point back" "$(screen)"
: >"$CALLS"; : >"$READS"; write_screen 6500
wait_reads "native white is held again after the next toggle" 6500 3
[[ $(screen) == "6500" && ! -s $CALLS && ! -e $state ]] || fail "native white is held again after the next toggle" "$(screen)"
room 300 4000
wait_loop "the room shifting ends the step aside" write_progress settled_between 5500 5650
(( $(screen) >= 5500 && $(screen) <= 5650 )) || fail "the room shifting ends the step aside" "$(screen)"
stop_loop "stopping restores native white"
[[ $(screen) == "6500" ]] || fail "stopping restores native white" "$(screen)"
pass "an unowned native white is held until night light is toggled again or the room shifts"

rm -f "$SCREEN"; : >"$CALLS"; room 300 2700; "$auto" --once
for _ in $(seq 100); do grep -q '^start' "$CALLS" && break; "$REAL_SLEEP" 0.1; done
grep -q '^start -- hyprsunset' "$CALLS" || fail "a missing hyprsunset is started" "$(tr '\n' ' ' <"$CALLS")"
pass "hyprsunset is started when it does not answer"

# The loop: turning the toggle off, or stopping the unit, puts native white back.
reset 6000; room 300 2700; rm -f "$state"
"$auto" & loop=$!
wait_refresh_at "the loop warms the screen" 4800
[[ $(screen) == "4800" ]] || fail "the loop warms the screen" "$(screen)"
rm -f "$toggle"
wait_exit "the loop stops when the toggle goes"
[[ $(screen) == "6500" ]] || fail "turning it off restores native white" "$(screen)"
grep -qx identity "$CALLS" || fail "turning it off puts the identity matrix back"
pass "removing the toggle stops the loop and restores native white"

: >"$toggle"; reset 6000
"$auto" & loop=$!
wait_refresh_at "the loop warms the screen before stop" 4800
[[ $(screen) == "4800" ]] || fail "the loop warms the screen before stop" "$(screen)"
stop_loop "stopping the unit restores native white"
[[ $(screen) == "6500" ]] || fail "stopping the unit restores native white" "$(screen)"
reset 4000; echo 4800 >"$state"
"$auto" & loop=$!
wait_loop "the loop notices night light before stop" write_progress state_cleared
stop_loop "stopping leaves night light alone"
[[ $(screen) == "4000" ]] || fail "stopping leaves night light alone" "$(screen)"
pass "stopping the unit restores native white, but never undoes night light"

# A fade is paused after one of its writes (PAUSE_AT) and released by the test.
pause_fade() {
  rm -f "$PAUSED" "$RELEASE"
  export PAUSE_AT=$1
}
wait_paused() {
  wait_loop "the fade reached its pause" write_progress fade_paused
}
release_fade() {
  unset PAUSE_AT
  : >"$RELEASE"
}

# The loop is stopped part-way through its first fade: the step being written is still its own.
rm -f "$state"; reset 6500; room 300 2700
pause_fade 6180
"$auto" & loop=$!
wait_paused
kill -TERM "$loop"
release_fade
wait_exit "stopping mid-fade exits cleanly"
[[ $(screen) == 6500 && ! -e $state ]] || fail "stopping mid-fade restores native white and clears the record" "$(screen) $(cat "$state" 2>/dev/null)"
grep -qx identity "$CALLS" || fail "stopping mid-fade puts the identity matrix back"
pass "a stop part-way through a fade, even before its first poll, puts native white back"

# A write that fails part-way leaves the record at the last step written, which the next run still owns.
rm -f "$state"; reset 6500; room 300 2700
FAIL_AT=5900 "$auto" --once
[[ $(screen) == 5920 && $(<"$state") == 5920 ]] || fail "a failed step leaves the record at the last step written" "$(screen) $(cat "$state" 2>/dev/null)"
"$auto" --once
[[ $(screen) == 4800 && $(<"$state") == 4800 ]] || fail "the next run carries on from its own step" "$(screen) $(cat "$state" 2>/dev/null)"
pass "each step of a fade is recorded as it is written"

reset 4900; echo 4900 >"$state"
pause_fade 4800
"$auto" --once
[[ -e $PAUSED ]] || fail "the last step reached the screen before timeout"
release_fade
[[ $(screen) == 4800 && $(<"$state") == 4800 ]] || fail "a timed-out write that reached the screen is still ours"
pass "a step that reached the screen before timeout is recorded"

# Night light, or native white, turned on while the fade is writing: the fade stops and claims nothing.
for foreign in 4000 6500; do
  rm -f "$state"; reset 6500; room 300 2700
  pause_fade 6100
  "$auto" --once & loop=$!
  wait_paused
  write_screen "$foreign"; : >"$CALLS"
  release_fade
  wait_exit "the interrupted fade exits cleanly"
  grep -q '^temperature' "$CALLS" && fail "a fade does not write over $foreign K" "$(tr '\n' ' ' <"$CALLS")"
  [[ $(screen) == "$foreign" && ! -e $state ]] || fail "the fade steps aside for $foreign K and claims nothing" "$(screen) $(cat "$state" 2>/dev/null)"
done
pass "a white point written during a fade is left alone and never recorded as the loop's"

# The bar's night light indicator is refreshed once a fade or a restore has settled, and a failing shell is no matter.
rm -f "$state"; reset 6000; room 300 2700; "$auto" --once
grep -q '^temperature 4800' "$CALLS" || fail "the fade ran" "$(tr '\n' ' ' <"$CALLS")"
[[ $(tail -n 1 "$CALLS") == "shell -q nightlight refresh" ]] || fail "the bar is refreshed after a fade" "$(tail -n 2 "$CALLS" | tr '\n' ' ')"
reset 4800; room 300 2700; "$auto" --once
[[ ! -s $CALLS ]] || fail "the bar is not refreshed when nothing was written" "$(tr '\n' ' ' <"$CALLS")"
printf '#!/bin/bash\nexit 1\n' >"$t/bin/omarchy-shell"
reset 6000; rm -f "$state"; "$auto" --once || fail "a failing omarchy-shell does not fail the loop"
[[ $(screen) == 4800 ]] || fail "the fade completes without the shell" "$(screen)"
# shellcheck disable=SC2016 # the stand-in expands $CALLS when it runs
printf '#!/bin/bash\necho "shell $*" >>"$CALLS"\n' >"$t/bin/omarchy-shell"
reset 6000; rm -f "$state"
"$auto" & loop=$!
wait_refresh_at "the loop warms the screen before bar refresh stop test" 4800
[[ $(screen) == "4800" ]] || fail "the loop warms the screen" "$(screen)"
: >"$CALLS"
stop_loop "the bar is refreshed after native white is restored"
[[ $(screen) == "6500" && $(tail -n 1 "$CALLS") == "shell -q nightlight refresh" ]] || fail "the bar is refreshed after native white is restored" "$(tr '\n' ' ' <"$CALLS")"
pass "the bar's night light indicator is refreshed after a fade and after native white is restored"

# Stopping while night light holds the screen leaves it alone and drops the record, so a later night light
# at the old value is not claimed. The long poll keeps the loop from noticing before it is stopped.
reset 6000; room 300 2700; rm -f "$state"
POLL_STUB=30 "$auto" & loop=$!
wait_refresh_at "the loop warms the screen and records it" 4800
[[ $(screen) == "4800" && $(<"$state") == "4800" ]] || fail "the loop warms the screen and records it" "$(screen) $(cat "$state" 2>/dev/null)"
write_screen 4000; : >"$CALLS"
stop_loop "stopping over night light exits cleanly"
[[ $(screen) == 4000 && ! -s $CALLS ]] || fail "stopping leaves night light alone" "$(screen) $(tr '\n' ' ' <"$CALLS")"
[[ ! -e $state ]] || fail "stopping over night light clears the record" "$(<"$state")"
reset 4800; room 1000 7000; "$auto" --once
[[ ! -s $CALLS ]] || fail "a night light at the old value is not claimed after the stop" "$(tr '\n' ' ' <"$CALLS")"
pass "a stop while night light holds the screen clears the record"

# The daylight profile reports 6000 K even while the panel is at native white.
reset 6000; room 300 5000
echo true >"$SCREEN.identity"
"$auto" --once
[[ $(grep -m1 '^temperature' "$CALLS") == "temperature 6480" && $(screen) == 6050 ]] ||
  fail "identity fades from native white even when the target is within 100 K of 6000"
: >"$CALLS"
"$auto" --once
[[ ! -s $CALLS ]] || fail "the next check leaves the applied white point alone"
pass "the reported temperature of the identity profile does not mask a warm target"

# A white point of 6000 to 6499 K that the loop did not write is faded from where it is, not from 6500 K.
for start in 6000 6200; do
  rm -f "$state"; reset "$start"; room 300 2700; "$auto" --once
  first=$(grep -m1 '^temperature' "$CALLS")
  [[ $first == "temperature $(( start - 20 ))" && $(screen) == 4800 && $(<"$state") == 4800 ]] ||
    fail "a fade from $start K starts at $start K" "$first $(screen)"
done
rm -f "$state"; reset 6000; room 1000 7000; "$auto" --once
[[ ! -s $CALLS && $(screen) == 6000 ]] || fail "daylight leaves a near-native white point it did not write" "$(tr '\n' ' ' <"$CALLS")"
pass "an unowned 6000 to 6499 K is faded from its own value, and daylight still leaves it"

# The same value seen mid-fade is no different from one seen at a check: the loop takes over again.
rm -f "$state"; reset 6500; room 300 2700
pause_fade 6100
"$auto" & loop=$!
wait_paused
write_screen 6200
release_fade
wait_refresh_at "a foreign 6200 K seen mid-fade is faded from at the next check" 4800
[[ $(screen) == "4800" ]] || fail "a foreign 6200 K seen mid-fade is faded from at the next check" "$(screen)"
stop_loop "stopping after foreign 6200 K recovery"
pass "a foreign 6000 to 6499 K seen mid-fade is not held as native white"

# --once while the loop is running must not race on the state file or hyprsunset, and must not break ownership.
rm -f "$state"; reset 6000; room 300 2700
POLL_STUB=30 "$auto" & loop=$!
wait_refresh_at "the loop warms the screen before the lock check" 4800
[[ $(screen) == "4800" && $(<"$state") == "4800" ]] || fail "the loop warms the screen before the lock check" "$(screen) $(cat "$state" 2>/dev/null)"
: >"$CALLS"; room 300 4000
if "$auto" --once 2>"$t/lock-err"; then fail "--once should fail while the loop is running"; fi
status=0
env -u XDG_RUNTIME_DIR "$auto" --once 2>"$t/lock-err" || status=$?
(( status == 75 )) || fail "--once without XDG_RUNTIME_DIR must take the unit's lock" "$status"
grep -q 'already running' "$t/lock-err" || fail "--once says another instance is running" "$(<"$t/lock-err")"
[[ ! -s $CALLS && $(screen) == 4800 && $(<"$state") == 4800 ]] ||
  fail "a refused --once writes nothing and leaves ownership intact" "$(screen) $(cat "$state" 2>/dev/null) $(tr '\n' ' ' <"$CALLS")"
"$auto" --available || fail "--available still works while the loop is running"
[[ $("$auto" --map-cct 2700) == 4800 ]] || fail "--map-cct still works while the loop is running"
stop_loop "stopping the loop still restores native white after a refused --once"
[[ $(screen) == 6500 && ! -e $state ]] || fail "stopping the loop still restores native white after a refused --once" "$(screen) $(cat "$state" 2>/dev/null)"
"$auto" --once || fail "--once succeeds once the loop has exited"
[[ $(screen) == 5600 && $(<"$state") == 5600 ]] || fail "--once warms the screen once the lock is free" "$(screen) $(cat "$state" 2>/dev/null)"
pass "--once refuses to run beside a running loop and leaves ownership intact"

# Starting hyprsunset must not leak the lock fd to the spawned background process.
# shellcheck disable=SC2016 # the stand-in spawns a background sleeper and expands $REAL_SLEEP when it runs
printf '#!/bin/bash\n"$REAL_SLEEP" 2 &\n' >"$t/bin/uwsm-app"
chmod +x "$t/bin/uwsm-app"
rm -f "$SCREEN" "$state"; room 300 2700
"$auto" --once || fail "--once when hyprsunset is missing"
reset 6000
"$auto" --once || fail "a spawned hyprsunset does not hold the lock after --once exits"
[[ $(screen) == 4800 ]] || fail "the next --once runs after hyprsunset was started" "$(screen)"
pass "starting hyprsunset does not leak the instance lock"
