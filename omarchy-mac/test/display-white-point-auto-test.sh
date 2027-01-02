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
      identity=$(<"$SCREEN.identity")
      if [[ -e $SCREEN.during-read ]]; then
        mv "$SCREEN.during-read" "$SCREEN"
        echo false >"$SCREEN.identity"
      fi
      echo "$identity"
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
# Shorten the 3 s poll sleep, record durations, and optionally publish the sleep child PID.
cat >"$t/bin/sleep" <<'SH'
#!/bin/bash
[[ $1 == 0.* ]] && exit 0
[[ -n ${SLEEPS:-} ]] && printf '%s\n' "$1" >>"$SLEEPS"
if [[ -n ${SLEEP_PID_FILE:-} ]]; then
  printf '%s\n' "$$" >"$SLEEP_PID_FILE.tmp" && mv -f "$SLEEP_PID_FILE.tmp" "$SLEEP_PID_FILE"
fi
if [[ $1 == "3" ]]; then
  set -- "${POLL_STUB:-0.01}"
fi
exec "$REAL_SLEEP" "$@" >/dev/null 2>&1
SH
chmod +x "$t/bin/"*
export PATH="$t/bin:$PATH" HOME="$t/home" XDG_RUNTIME_DIR="$t/run" SCREEN="$t/screen" CALLS="$t/calls" READS="$t/reads" SLEEPS="$t/sleeps" PAUSED="$t/paused" RELEASE="$t/release"
: >"$READS"
: >"$SLEEPS"
unset XDG_STATE_HOME
mkdir -p "$t/drm/card1-eDP-1"
printf 'connected\n' >"$t/drm/card1-eDP-1/status"
printf 'On\n' >"$t/drm/card1-eDP-1/dpms"
export OMARCHY_DRM_DEVICES_DIR="$t/drm"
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
mkdir -p "${toggle%/*}"; : >"$toggle"
pass "the loop does nothing until its toggle is created"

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

# Night light can take over after the last temperature write, before its reply.
reset 6480; echo 6480 >"$state"; room 1000 7000
pause_fade 6500
"$auto" --once & loop=$!
wait_paused
write_screen 4000
release_fade
wait_exit "the daylight fade exits cleanly"
[[ $(screen) == 4000 && $(<"$SCREEN.identity") == "false" && ! -e $state ]] ||
  fail "returning to daylight must not clear night light" "$(tr '\n' ' ' <"$CALLS")"
pass "night light takes priority even during the final step to native white"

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

# Night light is switched on while the daylight profile query is in flight.
for identity in true false; do
  rm -f "$state"; reset 6000; room 300 4000
  echo "$identity" >"$SCREEN.identity"
  echo 4000 >"$SCREEN.during-read"
  "$auto" --once
  [[ $(screen) == 4000 && ! -e $state ]] || fail "night light before the first step must win" "$(screen)"
  grep -q '^temperature' "$CALLS" && fail "no temperature write follows a stale daylight profile"
done
pass "night light takes priority while the daylight profile is queried"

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

# DPMS off pauses sensor and hyprctl polling while keeping the 3 s DRM check.
sleep_at_least() {
  local count
  count=$(grep -cxF "$1" "$SLEEPS" 2>/dev/null) || count=0
  (( count >= $2 ))
}
sleep_progress() {
  local count
  count=$(grep -cxF "$expected_sleep" "$SLEEPS" 2>/dev/null) || count=0
  printf '%s' "$count"
}
wait_sleeps() {
  expected_sleep=$2
  wait_loop "$1" sleep_progress sleep_at_least "$2" "$3"
}
refreshed_native() {
  local tail_lines line_one line_two
  tail_lines=$(tail -n 2 "$CALLS" 2>/dev/null || true)
  line_one=${tail_lines%%$'\n'*}
  line_two=${tail_lines#*$'\n'}
  [[ $tail_lines == *$'\n'* && $line_one == "identity" && $line_two == "shell -q nightlight refresh" ]] &&
    screen_is 6500
}
sleep_child_running() {
  local pid=""
  [[ -s $t/sleep-pid ]] || return 1
  pid=$(<"$t/sleep-pid")
  [[ $pid =~ ^[0-9]+$ ]] && kill -0 "$pid" 2>/dev/null
}
sleep_pid_progress() {
  cat "$t/sleep-pid" 2>/dev/null || true
}

rm -f "$state"; reset 6000; room 300 2700; : >"$SLEEPS"
printf 'Off\n' >"$t/drm/card1-eDP-1/dpms"
"$auto" & loop=$!
wait_sleeps "startup while DPMS off stays on the 3 s cadence" 3 12
[[ ! -s $CALLS && ! -s $READS && $(screen) == "6000" ]] ||
  fail "DPMS off skips sensor writes and hyprctl checks" "calls=$(tr '\n' ' ' <"$CALLS") reads=$(tr '\n' ' ' <"$READS")"
! grep -qvFx "3" "$SLEEPS" || fail "DPMS off keeps the 3 s sleep cadence" "$(tr '\n' ' ' <"$SLEEPS")"
printf 'On\n' >"$t/drm/card1-eDP-1/dpms"
wait_refresh_at "waking from DPMS off warms the screen" 4800
stop_loop "stopping after startup DPMS-off wake"
pass "DPMS off pauses sensor and hyprctl polling on the 3 s cadence and resumes on wake"

# Room changes while the display is dark apply at full weight on the first usable reading after wake,
# without clearing average (so a dark room on wake still checks night light).
rm -f "$state"; reset 6000; room 300 2700; : >"$SLEEPS"
printf 'On\n' >"$t/drm/card1-eDP-1/dpms"
"$auto" & loop=$!
wait_refresh_at "the loop warms the screen before a dark room shift" 4800
printf 'Off\n' >"$t/drm/card1-eDP-1/dpms"
: >"$SLEEPS"
wait_sleeps "DPMS off pauses before room change" 3 2
: >"$CALLS"; : >"$READS"; : >"$SLEEPS"
room 1000 7000
wait_sleeps "mid-run DPMS off skips room changes and hyprctl rechecks" 3 12
[[ ! -s $CALLS && ! -s $READS && $(screen) == "4800" ]] ||
  fail "mid-run DPMS off skips room changes and hyprctl rechecks" "calls=$(tr '\n' ' ' <"$CALLS") reads=$(tr '\n' ' ' <"$READS")"
printf 'On\n' >"$t/drm/card1-eDP-1/dpms"
wait_loop "waking after a room shift while dark settles directly to daylight" write_progress refreshed_native
[[ $(grep -cxF 'shell -q nightlight refresh' "$CALLS") == 1 && ! -e $state ]] ||
  fail "first usable reading after wake takes full weight in one fade" "$(tr '\n' ' ' <"$CALLS")"
stop_loop "stopping after dark room shift"

# Waking in a very dark room keeps the previous average so night light is still checked,
# and keeps full-weight reset armed until the first usable reading arrives.
rm -f "$state"; reset 6000; room 300 2700; : >"$SLEEPS"
printf 'On\n' >"$t/drm/card1-eDP-1/dpms"
POLL_STUB=0.25 "$auto" & loop=$!
wait_refresh_at "the loop warms the screen before dark-room wake" 4800
wait_sleeps "advance past poll zero before dark-room wake" 3 2
printf 'Off\n' >"$t/drm/card1-eDP-1/dpms"
: >"$SLEEPS"
wait_sleeps "DPMS off pauses before dark-room wake" 3 2
room 1 2700; write_screen 4000; : >"$CALLS"; : >"$READS"; : >"$SLEEPS"
printf 'On\n' >"$t/drm/card1-eDP-1/dpms"
wait_loop "waking in a very dark room still checks night light" write_progress state_cleared
wake_sleeps=$(wc -l <"$SLEEPS")
[[ $(screen) == "4000" && ! -s $CALLS ]] ||
  fail "dark-room wake leaves night light alone" "$(screen) $(tr '\n' ' ' <"$CALLS")"
(( wake_sleeps <= 3 )) || fail "dark-room wake ran the night-light check immediately" "$wake_sleeps"
stop_loop "stopping after dark-room wake night-light check"

rm -f "$state"; reset 6000; room 300 2700; : >"$SLEEPS"
printf 'On\n' >"$t/drm/card1-eDP-1/dpms"
"$auto" & loop=$!
wait_refresh_at "the loop warms the screen before deferred full-weight wake" 4800
printf 'Off\n' >"$t/drm/card1-eDP-1/dpms"
: >"$SLEEPS"
wait_sleeps "DPMS off pauses before dark-then-bright wake" 3 2
room 1 2700; : >"$CALLS"; : >"$READS"; : >"$SLEEPS"
printf 'On\n' >"$t/drm/card1-eDP-1/dpms"
wait_sleeps "waking into a dark room holds the prior white point" 3 3
[[ $(screen) == "4800" && ! -s $CALLS ]] ||
  fail "waking into a dark room holds the prior white point" "$(screen) $(tr '\n' ' ' <"$CALLS")"
room 300 4000
wait_refresh_at "first usable reading after a dark wake takes full weight" 5600
[[ $(grep -cxF 'shell -q nightlight refresh' "$CALLS") == 1 ]] ||
  fail "deferred first usable reading after wake takes full weight in one fade" "$(tr '\n' ' ' <"$CALLS")"
stop_loop "stopping after deferred full-weight wake"
pass "room changes while dark take full weight on the first usable wake reading without clearing average"

# Waking with an unchanged room resets polls=0 so night light is noticed on the first wake tick.
rm -f "$state"; reset 6000; room 300 2700; : >"$SLEEPS"
printf 'On\n' >"$t/drm/card1-eDP-1/dpms"
POLL_STUB=0.25 "$auto" & loop=$!
wait_refresh_at "the loop warms the screen before polls=0 wake test" 4800
wait_sleeps "advance past poll zero before unchanged-room DPMS off" 3 2
(( $(wc -l <"$SLEEPS") < 5 )) || fail "too many active sleeps before unchanged-room DPMS off" "$(wc -l <"$SLEEPS")"
printf 'Off\n' >"$t/drm/card1-eDP-1/dpms"
: >"$SLEEPS"
wait_sleeps "DPMS off pauses with unchanged room" 3 2
write_screen 4000; : >"$CALLS"; : >"$READS"; : >"$SLEEPS"
printf 'On\n' >"$t/drm/card1-eDP-1/dpms"
wait_loop "waking with unchanged room drops ownership immediately" write_progress state_cleared
wake_sleeps=$(wc -l <"$SLEEPS")
[[ $(screen) == "4000" && ! -s $CALLS ]] ||
  fail "waking into night light with unchanged room leaves night light untouched" "$(screen) $(tr '\n' ' ' <"$CALLS")"
(( wake_sleeps <= 3 )) || fail "unchanged-room wake waited for RECHECK_POLLS instead of resetting polls=0" "$wake_sleeps"
stop_loop "stopping after polls=0 wake test"
pass "waking with an unchanged room resets polls to recheck night light immediately"

# If the sensor is missing on the first pass after wake, polls=0 is kept for the first pass where it returns.
rm -f "$state"; reset 6000; room 300 2700; : >"$SLEEPS"
printf 'On\n' >"$t/drm/card1-eDP-1/dpms"
POLL_STUB=0.25 "$auto" & loop=$!
wait_refresh_at "the loop warms the screen before missing-sensor wake test" 4800
wait_sleeps "advance past poll zero before missing-sensor DPMS off" 3 2
(( $(wc -l <"$SLEEPS") < 5 )) || fail "too many active sleeps before missing-sensor DPMS off" "$(wc -l <"$SLEEPS")"
printf 'Off\n' >"$t/drm/card1-eDP-1/dpms"
: >"$SLEEPS"
wait_sleeps "DPMS off pauses before missing-sensor wake" 3 2
mv "$t/iio/iio:device0" "$t/iio-away"
write_screen 4000; : >"$CALLS"; : >"$READS"; : >"$SLEEPS"
printf 'On\n' >"$t/drm/card1-eDP-1/dpms"
wait_sleeps "missing sensor skips initial wake passes" 3 2
[[ -e $state && ! -s $READS ]] ||
  fail "missing sensor skips tick without probing hyprsunset" "state=$(cat "$state" 2>/dev/null || echo missing) reads=$(tr '\n' ' ' <"$READS")"
: >"$SLEEPS"
mv "$t/iio-away" "$t/iio/iio:device0"
wait_loop "sensor returning after wake still runs the immediate night-light check" write_progress state_cleared
wake_sleeps=$(wc -l <"$SLEEPS")
[[ $(screen) == "4000" && ! -s $CALLS ]] ||
  fail "missing-sensor wake leaves night light untouched" "$(screen) $(tr '\n' ' ' <"$CALLS")"
(( wake_sleeps <= 3 )) || fail "missing sensor on wake burned the polls=0 recheck" "$wake_sleeps"
stop_loop "stopping after missing-sensor wake test"
pass "a missing sensor on the first pass after wake keeps the immediate night-light check"

# Night light turning on and off again while the display is dark does not leave the screen stuck at native white.
rm -f "$state"; reset 6000; room 300 2700; : >"$SLEEPS"
printf 'On\n' >"$t/drm/card1-eDP-1/dpms"
"$auto" & loop=$!
wait_refresh_at "the loop warms the screen before dark night-light cycle" 4800
printf 'Off\n' >"$t/drm/card1-eDP-1/dpms"
: >"$SLEEPS"
wait_sleeps "DPMS off pauses before dark night-light cycle" 3 2
write_screen 4000
: >"$SLEEPS"
wait_sleeps "night light on while dark is not polled" 3 2
write_screen 6500; echo true >"$SCREEN.identity"; : >"$CALLS"; : >"$READS"
printf 'On\n' >"$t/drm/card1-eDP-1/dpms"
wait_refresh_at "night light cycling on and off while dark restores the room white point on wake" 4800
[[ $(screen) == "4800" && $(<"$state") == "4800" ]] ||
  fail "night light cycling while dark restores the room white point on wake" "$(screen) $(cat "$state" 2>/dev/null)"
: >"$CALLS"; : >"$READS"; write_screen 6500
wait_reads "a manual toggle to native white after wake is still held" 6500 3
[[ $(screen) == "6500" && ! -s $CALLS && ! -e $state ]] ||
  fail "a manual toggle to native white after wake is still held" "$(screen) $(tr '\n' ' ' <"$CALLS")"
printf 'Off\n' >"$t/drm/card1-eDP-1/dpms"
: >"$SLEEPS"
wait_sleeps "DPMS off while holding manual native white" 3 2
: >"$CALLS"; : >"$READS"
printf 'On\n' >"$t/drm/card1-eDP-1/dpms"
wait_reads "a pre-dark manual hold at native white survives wake" 6500 2
[[ $(screen) == "6500" && ! -s $CALLS && ! -e $state ]] ||
  fail "a pre-dark manual hold at native white survives wake" "$(screen) $(tr '\n' ' ' <"$CALLS")"
stop_loop "stopping after dark night-light cycle test"
pass "night light cycling on and off while dark restores the room white point on wake without breaking manual holds"

# Clamshell: external display on keeps active polling; both off pauses.
mkdir -p "$t/drm/card1-DP-1"
printf 'connected\n' >"$t/drm/card1-DP-1/status"
printf 'On\n' >"$t/drm/card1-DP-1/dpms"
printf 'Off\n' >"$t/drm/card1-eDP-1/dpms"
rm -f "$state"; reset 6000; room 300 2700; : >"$SLEEPS"
"$auto" & loop=$!
wait_refresh_at "external display on keeps polling active in clamshell mode" 4800
printf 'Off\n' >"$t/drm/card1-DP-1/dpms"
: >"$SLEEPS"
wait_sleeps "both displays off enters paused polling" 3 2
: >"$CALLS"; : >"$READS"; : >"$SLEEPS"
room 1000 7000
wait_sleeps "both displays off stays paused" 3 12
[[ ! -s $CALLS && ! -s $READS ]] ||
  fail "both displays off performs no hyprctl calls" "calls=$(tr '\n' ' ' <"$CALLS") reads=$(tr '\n' ' ' <"$READS")"
stop_loop "stopping after dual-display DPMS off"
pass "any active connected display keeps polling; all off pauses it"

# Disconnected ports are ignored even when their dpms file reports On.
mkdir -p "$t/drm/card1-DP-1" "$t/drm/card1-HDMI-A-1"
printf 'connected\n' >"$t/drm/card1-eDP-1/status"
printf 'Off\n' >"$t/drm/card1-eDP-1/dpms"
printf 'disconnected\n' >"$t/drm/card1-DP-1/status"
printf 'On\n' >"$t/drm/card1-DP-1/dpms"
printf 'disconnected\n' >"$t/drm/card1-HDMI-A-1/status"
printf 'On\n' >"$t/drm/card1-HDMI-A-1/dpms"
rm -f "$state"; reset 6000; room 300 2700; : >"$SLEEPS"
"$auto" & loop=$!
wait_sleeps "disconnected ports with dpms=On stay paused while connected display is off" 3 12
[[ ! -s $CALLS && ! -s $READS && $(screen) == "6000" ]] ||
  fail "disconnected ports with dpms=On are ignored" "calls=$(tr '\n' ' ' <"$CALLS") reads=$(tr '\n' ' ' <"$READS")"
printf 'connected\n' >"$t/drm/card1-DP-1/status"
wait_refresh_at "connecting a port with dpms=On resumes polling" 4800
stop_loop "stopping after disconnected-ports test"
rm -rf "$t/drm/card1-HDMI-A-1"
pass "disconnected ports are ignored even when they report dpms=On"

# A connected display with an unreadable or missing dpms, or missing DRM sysfs, falls back to active polling.
printf 'connected\n' >"$t/drm/card1-eDP-1/status"
printf 'Off\n' >"$t/drm/card1-eDP-1/dpms"
printf 'connected\n' >"$t/drm/card1-DP-1/status"
printf 'Off\n' >"$t/drm/card1-DP-1/dpms"
chmod 000 "$t/drm/card1-DP-1/dpms"
if [[ ! -r $t/drm/card1-DP-1/dpms ]]; then
  rm -f "$state"; reset 6000; room 300 2700; : >"$SLEEPS"
  "$auto" & loop=$!
  wait_refresh_at "connected display with unreadable dpms falls back to active polling" 4800
  stop_loop "stopping after unreadable-dpms test"
fi
chmod 644 "$t/drm/card1-DP-1/dpms"
rm -f "$t/drm/card1-DP-1/dpms"
rm -f "$state"; reset 6000; room 300 2700; : >"$SLEEPS"
"$auto" & loop=$!
wait_refresh_at "connected display with missing dpms falls back to active polling" 4800
stop_loop "stopping after missing-dpms test"
rm -rf "$t/drm/card1-DP-1"
printf 'On\n' >"$t/drm/card1-eDP-1/dpms"

rm -f "$state"; reset 6000; room 300 2700; : >"$SLEEPS"
OMARCHY_DRM_DEVICES_DIR="$t/no-drm" "$auto" & loop=$!
wait_refresh_at "missing DRM sysfs falls back to active polling" 4800
stop_loop "stopping after missing-DRM fallback test"
pass "unreadable or missing dpms and missing DRM sysfs fall back to active polling"

# SIGTERM during sleep exits promptly, leaves no sleep child behind, and restores native white.
rm -f "$state" "$t/sleep-pid"; reset 6000; room 300 2700; : >"$SLEEPS"
"$auto" --once
[[ $(screen) == "4800" ]] || fail "seed state before sleep stop test"
printf 'Off\n' >"$t/drm/card1-eDP-1/dpms"
POLL_STUB=30 SLEEP_PID_FILE="$t/sleep-pid" "$auto" & loop=$!
wait_loop "the sleep child started" sleep_pid_progress sleep_child_running
sleep_child=$(<"$t/sleep-pid")
stop_loop "SIGTERM interrupts the sleep immediately"
! kill -0 "$sleep_child" 2>/dev/null || fail "the sleep child is gone after a stop" "pid=$sleep_child"
[[ $(screen) == "6500" && ! -e $state ]] ||
  fail "SIGTERM during a DPMS-off sleep restores native white" "$(screen) $(cat "$state" 2>/dev/null)"
printf 'On\n' >"$t/drm/card1-eDP-1/dpms"
pass "SIGTERM during sleep exits immediately, kills the sleep child, and restores native"
