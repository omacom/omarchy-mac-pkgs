#!/bin/bash
# shellcheck disable=SC2034 # the state variables are read by the functions taken from the helper
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/base-test.sh"

t=$(mktemp -d); trap 'rm -rf "$t"' EXIT

"$ROOT/install" "$t/stage"
auto="$t/stage/usr/bin/omarchy-brightness-keyboard-auto"
unit="$t/stage/usr/lib/systemd/user/omarchy-brightness-keyboard-auto.service"
wants="$t/stage/usr/lib/systemd/user/graphical-session.target.wants/omarchy-brightness-keyboard-auto.service"

[[ -x $auto ]] || fail "omarchy-brightness-keyboard-auto is installed executable"
grep -F 'Drive keyboard backlight from the ambient light sensor' "$auto" >/dev/null || fail "command metadata"
[[ -f $unit ]] || fail "user unit staged"
[[ -L $wants && $(readlink "$wants") == "../omarchy-brightness-keyboard-auto.service" ]] || fail "vendor wants link enables the user unit"
grep -qxF 'ConditionPathExists=!%h/.local/state/omarchy/toggles/keyboard-light-auto-off' "$unit" || fail "unit has the off toggle"

if command -v systemd-analyze >/dev/null 2>&1; then
  systemd-analyze --root="$t/stage" cat-config systemd/user/omarchy-brightness-keyboard-auto.service 2>/dev/null |
    grep -qx 'ExecStart=/usr/bin/omarchy-brightness-keyboard-auto' ||
    fail "systemd cat-config reads staged omarchy-brightness-keyboard-auto.service"

  # systemd-analyze forbids --user with a non-root --root, so verify the staged
  # unit and wants graph under --root in a self-contained staging tree.
  verify_root="$t/verify-root"
  stub_systemd_boot_targets "$verify_root"
  mkdir -p "$verify_root/usr/lib/systemd/system/graphical-session.target.wants" "$verify_root/usr/bin"
  cp "$unit" "$verify_root/usr/lib/systemd/system/omarchy-brightness-keyboard-auto.service"
  ln -sfn ../omarchy-brightness-keyboard-auto.service \
    "$verify_root/usr/lib/systemd/system/graphical-session.target.wants/omarchy-brightness-keyboard-auto.service"
  printf '[Unit]\nDescription=Graphical Session\nDefaultDependencies=no\n' >"$verify_root/usr/lib/systemd/system/graphical-session.target"
  printf '[Service]\nExecStart=/usr/bin/omarchy-hw-apple-silicon\n' >"$verify_root/usr/lib/systemd/system/probe.service"
  cp "$auto" "$verify_root/usr/bin/omarchy-brightness-keyboard-auto"
  printf '#!/bin/bash\nexit 0\n' >"$verify_root/usr/bin/omarchy-hw-apple-silicon"
  chmod +x "$verify_root/usr/bin/omarchy-hw-apple-silicon" "$verify_root/usr/bin/omarchy-brightness-keyboard-auto"
  if verify_out=$(systemd-analyze --root="$verify_root" verify --man=no /usr/lib/systemd/system/omarchy-brightness-keyboard-auto.service 2>&1) && [[ -z $verify_out ]]; then
    pass "staging installs the keyboard light loop and systemd-analyze verified the staged unit"
  elif probe_out=$(systemd-analyze --root="$verify_root" verify --man=no /usr/lib/systemd/system/probe.service 2>&1) && [[ -z $probe_out ]]; then
    fail "systemd-analyze verifies staged omarchy-brightness-keyboard-auto.service" "$verify_out"
  else
    pass "staging installs the keyboard light loop and systemd cat-config reads the unit (systemd-analyze verify unsupported in this container)"
  fi
else
  pass "staging installs the keyboard light loop and graphical-session user unit (systemd-analyze unavailable here)"
fi

mkdir -p "$t/bin" "$t/run" "$t/home"
printf '#!/bin/bash\nexit 0\n' >"$t/bin/omarchy-hw-apple-silicon"; chmod +x "$t/bin/omarchy-hw-apple-silicon"
export PATH="$t/bin:$PATH" XDG_RUNTIME_DIR="$t/run" HOME="$t/home" CALLS="$t/calls"
unset XDG_STATE_HOME
state="$t/home/.local/state/omarchy/keyboard-light-auto"
: >"$CALLS"

# With no level ever set by hand the dark end is 25 %, macOS's own dark point, not full.
[[ $("$auto" --map-lux 0) == 25 && $("$auto" --map-lux 08) == 25 && $("$auto" --map-lux 94) == 12 && $("$auto" --map-lux 400) == 0 ]] ||
  fail "lux line" "$("$auto" --map-lux 0) $("$auto" --map-lux 08) $("$auto" --map-lux 94) $("$auto" --map-lux 400)"
"$auto" --map-lux >/dev/null 2>&1 && fail "map-lux without a value should fail"
mkdir -p "${state%/*}"; echo "60 0" >"$state"
[[ $("$auto" --map-lux 0) == 60 && $("$auto" --map-lux 94) == 30 ]] || fail "the saved dark end moves the line" "$("$auto" --map-lux 0) $("$auto" --map-lux 94)"
for bad in "0 0" "101 0" "08 0" "x y" ""; do
  printf '%s\n' "$bad" >"$state"
  [[ $("$auto" --map-lux 0) == 25 ]] || fail "a bad state file ($bad) keeps the default" "$("$auto" --map-lux 0)"
done
rm -f "$state"
pass "lux maps to the dark/bright line, its dark end 25 % until a level is set by hand"

# A Mac with a sensor and a keyboard light, and a Neo: a sensor but no keyboard light.
mkdir -p "$t/iio/iio:device0" "$t/leds/kbd_backlight" "$t/neo-leds/apple-panel-bl"
printf 'aop-sensors-als\n' >"$t/iio/iio:device0/name"; echo 0 >"$t/iio/iio:device0/in_illuminance_input"
echo 255 >"$t/leds/kbd_backlight/max_brightness"; echo 0 >"$t/leds/kbd_backlight/brightness"
echo 255 >"$t/neo-leds/apple-panel-bl/max_brightness"; echo 0 >"$t/neo-leds/apple-panel-bl/brightness"
export OMARCHY_IIO_DEVICES_DIR="$t/iio"
OMARCHY_LEDS_DIR="$t/leds" "$auto" --available || fail "--available with sensor and LED"
OMARCHY_LEDS_DIR="$t/neo-leds" "$auto" --available && fail "--available on the Neo (no keyboard light)"
OMARCHY_LEDS_DIR="$t/neo-leds" "$auto" --once || fail "--once on the Neo exits cleanly"
pass "--available answers for the sensor and the LED, and skips the Neo"

# Stand-ins: brightnessctl (checks stock's blank lock and can simulate failure),
# stock omarchy-brightness-keyboard (off keeps the level in $XDG_RUNTIME_DIR until restore),
# and the lock and lid helpers.
cat >"$t/bin/brightnessctl" <<'SH'
#!/bin/bash
[[ $1 == -d ]] && { d=$2; shift 2; }
led="$OMARCHY_LEDS_DIR/$d"
echo "brightnessctl $*" >>"$CALLS"
if [[ $1 == set ]]; then
  flock -n "$XDG_RUNTIME_DIR/omarchy-brightness-keyboard-$d.lock" true && echo "write without the lock" >>"$CALLS"
  [[ ${BRIGHTNESSCTL_FAIL:-0} == 1 ]] && exit 1
  echo "$2" >"$led/brightness"
fi
case $1 in get) cat "$led/brightness" ;; max) cat "$led/max_brightness" ;; esac
SH
cat >"$t/bin/stock-keyboard" <<'SH'
#!/bin/bash
led="$OMARCHY_LEDS_DIR/kbd_backlight"; saved="$XDG_RUNTIME_DIR/omarchy-brightness-keyboard-kbd_backlight"
case $1 in
  off) [[ -s $saved ]] || cat "$led/brightness" >"$saved"; echo 0 >"$led/brightness" ;;
  restore) [[ -f $saved ]] && { cat "$saved" >"$led/brightness"; rm -f "$saved"; } ;;
esac
SH
cat >"$t/bin/omarchy-hyprland-session-locked" <<'SH'
#!/bin/bash
echo locked-helper >>"$CALLS"
case ${LOCKED:-0} in 1) exit 0 ;; 0) exit 1 ;; hang) sleep 10 ;; *) exit 2 ;; esac
SH
# shellcheck disable=SC2016 # the stand-in expands $CALLS when it runs
printf '#!/bin/bash\necho lid-helper >>"$CALLS"\nexit 1\n' >"$t/bin/omarchy-hw-laptop-closed"
chmod +x "$t/bin/"*
export OMARCHY_LEDS_DIR="$t/leds"

eval "$(grep -E '^(DARK_LUX|BRIGHT_LUX|DEADBAND_PERCENT|OVERRIDE_LUX_DELTA|OVERRIDE_LUX_RATIO|EFFECTIVELY_OFF_PERCENT|DARK_DEFAULT_PERCENT|STATE_FILE)=' "$auto")"
for fn in lux_to_percent load_state save_state read_lux read_level session_locked lid_closed write_level apply_percent remember_hand_level adopt_start_level left_off tick; do
  eval "$(sed -n "/^$fn()/,/^}/p" "$auto")"
done
als_path="$t/iio/iio:device0/in_illuminance_input"; kbd_path="$t/leds/kbd_backlight"; device=kbd_backlight
max=255; last_set=""; paused=0; pause_lux=0; pending_restore=""; dark_percent=$DARK_DEFAULT_PERCENT; auto_level=""
[[ $STATE_FILE == "$state" ]] || fail "state file under ~/.local/state/omarchy" "$STATE_FILE"
led() { cat "$t/leds/kbd_backlight/brightness"; }
lux() { echo "$1" >"$als_path"; }

tick; (( $(led) == 63 )) || fail "a dark room lights the keys to 25 %" "got $(led)"
! grep -q 'write without the lock' "$CALLS" || fail "the write holds stock's blank lock"
[[ $(<"$state") == "25 63" ]] || fail "the loop records the level it wrote" "$(<"$state")"
leftovers=("${state%/*}"/.keyboard-light-auto.*)
[[ ! -e ${leftovers[0]} ]] || fail "atomic save_state leaves no temp file" "${leftovers[*]}"
pass "a dark room lights the keys to 25 %, written under stock's blank lock"

: >"$CALLS"; tick; tick; tick
[[ ! -s $CALLS ]] || fail "steady state starts no helper" "$(tr '\n' ' ' <"$CALLS")"
lux "08"; tick; (( $(led) == 63 )) || fail "leading-zero lux parses base 10" "got $(led)"
lux ".5"; tick; (( $(led) == 63 )) || fail "leading-decimal lux parses as 0" "got $(led)"
lux 0
pass "steady state asks no helper and parses leading-zero or fractional lux"

stock-keyboard off
LOCKED=1 tick; (( $(led) == 0 )) || fail "locked: the keys stay blank" "got $(led)"
LOCKED=2 tick; (( $(led) == 0 )) || fail "lock state unknown (exit 2) counts as locked" "got $(led)"
LOCKED=hang tick; (( $(led) == 0 )) || fail "a lock helper that hangs counts as locked" "got $(led)"
pass "locked, unknown or hung lock state: the lock's blank is kept"

tick; (( $(led) == 63 )) || fail "keys blanked by the lock light up again" "got $(led)"
stock-keyboard restore; tick; (( $(led) == 63 )) || fail "restore leaves the room's level" "got $(led)"
pass "keys blanked by the lock screen light up again in a room that wants them"

# Off by hand (stock leaves no record): a choice, kept until the room changes a lot.
lux 94; tick; (( $(led) == 30 )) || fail "half the dark end in a dim room" "got $(led)"
echo 0 >"$t/leds/kbd_backlight/brightness"
tick; tick; (( $(led) == 0 )) || fail "keys turned off by hand stay off" "got $(led)"
(( dark_percent == 25 )) || fail "off by hand does not become the dark end" "$dark_percent"
lux 0; tick; (( $(led) == 63 )) || fail "a big change in the room resumes" "got $(led)"
pass "keys turned off by hand stay off until the room changes enough"

# A lit level set by hand becomes the dark end of the line, and is kept across a restart.
echo 128 >"$t/leds/kbd_backlight/brightness"
tick; (( $(led) == 128 )) || fail "a level set by hand holds" "got $(led)"
[[ $(<"$state") == "50 63" ]] || fail "the hand level is saved as the dark end" "$(<"$state")"
lux 94; tick; (( $(led) == 63 )) || fail "a dim room: half the hand level" "got $(led)"
lux 0; tick; (( $(led) == 127 )) || fail "a dark room goes to the hand level, not full" "got $(led)"
[[ $("$auto" --map-lux 0) == 50 ]] || fail "a new loop reads the saved dark end" "$("$auto" --map-lux 0)"
pass "the dark end follows the last level set by hand"

# First boot: udev sets leds_pwm backlights to 128 with no state file yet. Keep
# 128 until room light changes, without learning 50 % over the 25 % default.
rm -f "$state"; dark_percent=$DARK_DEFAULT_PERCENT; auto_level=""; last_set=""; paused=0; pending_restore=""
echo 128 >"$t/leds/kbd_backlight/brightness"; lux 0
LOCKED=0 "$auto" --once; (( $(led) == 128 )) || fail "first-boot 128 is kept at start" "got $(led)"
[[ ! -e $state ]] || fail "first-boot 128 with no state file does not save 50 %" "$(<"$state")"
[[ $("$auto" --map-lux 0) == 25 ]] || fail "first-boot 128 leaves the 25 % default" "$("$auto" --map-lux 0)"
load_state; adopt_start_level; tick; tick
(( $(led) == 128 && paused == 1 && dark_percent == 25 )) || fail "first-boot 128 holds without replacing dark_percent" "$(led) $paused $dark_percent"
lux 94; tick; (( $(led) == 30 )) || fail "room change after first-boot 128 uses 25 % default" "got $(led)"
lux 0; tick; (( $(led) == 63 )) || fail "dark room after first-boot 128 goes to 25 %" "got $(led)"
pass "first-boot 128 with no state file is held without replacing the 25 % default"

# Start with an existing state file: a different lit level was set by hand, so
# it is kept and updates the dark end.
echo "25 63" >"$state"; dark_percent=$DARK_DEFAULT_PERCENT; auto_level=""; last_set=""; paused=0; pending_restore=""
echo 25 >"$t/leds/kbd_backlight/brightness"; lux 0
LOCKED=0 "$auto" --once; (( $(led) == 25 )) || fail "a level set before restart is kept" "got $(led)"
[[ $(<"$state") == "10 63" ]] || fail "a start level with existing state becomes the dark end" "$(<"$state")"
load_state; adopt_start_level; tick; tick
(( $(led) == 25 && paused == 1 && pause_lux == 0 )) || fail "the start level holds like a hand level" "$(led) $paused $pause_lux"
lux 94; tick; (( $(led) == 12 )) || fail "a big change in the room resumes from the start level" "got $(led)"
pass "a level lit when the loop restarts with existing state is kept and becomes the dark end"

# Start: the level this loop wrote last (restored at boot) is not a choice, and off is not either.
echo "25 30" >"$state"; echo 30 >"$t/leds/kbd_backlight/brightness"; lux 0
LOCKED=0 "$auto" --once; (( $(led) == 63 )) || fail "the loop's own level does not pause it" "got $(led)"
[[ $(<"$state") == "25 63" ]] || fail "the dark end is unchanged by the loop's own level" "$(<"$state")"
echo 0 >"$t/leds/kbd_backlight/brightness"
LOCKED=0 "$auto" --once; (( $(led) == 63 )) || fail "keys off at the start follow the room" "got $(led)"
pass "a start level the loop wrote itself, or off, lets the room decide"

# The off toggle: the loop does nothing while the file exists.
rm -f "$state"; lux 0; echo 0 >"$t/leds/kbd_backlight/brightness"
mkdir -p "$HOME/.local/state/omarchy/toggles"; touch "$HOME/.local/state/omarchy/toggles/keyboard-light-auto-off"
LOCKED=0 "$auto" --once; (( $(led) == 0 )) || fail "the off toggle leaves the keys alone" "got $(led)"
rm "$HOME/.local/state/omarchy/toggles/keyboard-light-auto-off"
LOCKED=0 "$auto" --once; (( $(led) == 63 )) || fail "without the toggle --once lights the keys" "got $(led)"
pass "keyboard-light-auto-off turns the loop off"

# Target 0 is exempt from the 4 % deadband so bright rooms turn dim keys (including 2 and 5) all the way off.
rm -f "$state"; dark_percent=$DARK_DEFAULT_PERCENT; auto_level=""; last_set=""; paused=0; pending_restore=""
echo 0 >"$t/leds/kbd_backlight/brightness"; lux 0; tick
(( $(led) == 63 )) || fail "dark room lights keys first" "got $(led)"
lux 146; tick
(( $(led) == 10 )) || fail "dim level near the bright end" "got $(led)"
lux 180; tick
(( $(led) == 0 )) || fail "bright room turns keys off despite deadband" "got $(led)"
: >"$CALLS"; tick
[[ ! -s $CALLS ]] || fail "off in bright light is steady state" "$(tr '\n' ' ' <"$CALLS")"
for dim in 2 5; do
  echo "$dim" >"$t/leds/kbd_backlight/brightness"; last_set=$dim; paused=0; lux 180; tick
  (( $(led) == 0 )) || fail "bright room turns dim level $dim fully off" "got $(led)"
done
pass "bright light turns keys off even inside the deadband"

# Near the bright end (173/174 lux), jitter from off must not flip 0 -> 2 -> 0 on alternating ticks.
rm -f "$state"; dark_percent=$DARK_DEFAULT_PERCENT; auto_level=""; last_set=""; paused=0; pending_restore=""
echo 0 >"$t/leds/kbd_backlight/brightness"; lux 174; tick
(( $(led) == 0 )) || fail "174 lux keeps keys off" "got $(led)"
: >"$CALLS"
for j in 173 174 173 174; do
  lux "$j"; tick
  (( $(led) == 0 )) || fail "bright-end jitter at $j lux must keep keys off" "got $(led)"
done
[[ ! -s $CALLS ]] || fail "bright-end 173/174 lux jitter from off makes no helper calls" "$(tr '\n' ' ' <"$CALLS")"
pass "bright-end 173/174 lux jitter from off stays quiet without flipping"

# A dim hand level (e.g. 10/255 -> 4 % dark end) must still relight from off in the dark
# instead of being suppressed by the 4 % deadband.
rm -f "$state"; dark_percent=$DARK_DEFAULT_PERCENT; auto_level=""; last_set=""; paused=0; pending_restore=""
echo 0 >"$t/leds/kbd_backlight/brightness"; lux 0; tick
echo 10 >"$t/leds/kbd_backlight/brightness"
tick; (( $(led) == 10 && paused == 1 && dark_percent == 4 )) || fail "dim hand level 10 is learned as 4 % dark end" "led=$(led) paused=$paused dark=$dark_percent"
lux 400; tick; (( $(led) == 0 && paused == 0 )) || fail "bright room turns dim hand level off" "led=$(led) paused=$paused"
lux 0; tick; (( $(led) == 10 )) || fail "dark room relights learned dim hand level 10 from off" "got $(led)"
: >"$CALLS"; tick
[[ ! -s $CALLS ]] || fail "relit dim hand level 10 is steady state" "$(tr '\n' ' ' <"$CALLS")"
pass "a dim hand level below the deadband still relights from off in the dark"

# Locking and unlocking while a hand hold is active must preserve the hold even when
# a tick runs between unlock and stock restore, and still release once room light shifts.
rm -f "$state"; dark_percent=$DARK_DEFAULT_PERCENT; auto_level=""; last_set=""; paused=0; pending_restore=""
echo 0 >"$t/leds/kbd_backlight/brightness"; lux 94; tick; (( $(led) == 30 )) || fail "dim room starts at curve level" "got $(led)"
echo 128 >"$t/leds/kbd_backlight/brightness"
tick; (( $(led) == 128 && paused == 1 && pause_lux == 94 )) || fail "hand hold 128 in dim room" "led=$(led) paused=$paused"
stock-keyboard off
LOCKED=1 tick; (( $(led) == 0 && paused == 1 )) || fail "locked blank keeps hand hold paused" "led=$(led) paused=$paused"
tick; (( $(led) == 128 && paused == 1 )) || fail "unlocked tick before restore relights hand hold 128" "led=$(led) paused=$paused"
stock-keyboard restore
tick; tick; (( $(led) == 128 && paused == 1 )) || fail "hand hold 128 survives restore in steady light" "led=$(led) paused=$paused"
lux 400; tick; (( $(led) == 0 && paused == 0 )) || fail "hand hold still releases when room brightens" "led=$(led) paused=$paused"
pass "lock and unlock preserve an active hand hold until room light shifts"

# A pending restore whose saved level was 0 (room darkened while locked, unlocked tick lit keys before
# restore ran) is not learned as a manual off; once consumed, a real manual off still pauses.
rm -f "$state"; dark_percent=$DARK_DEFAULT_PERCENT; auto_level=""; last_set=""; paused=0; pending_restore=""
echo 0 >"$t/leds/kbd_backlight/brightness"; lux 400; tick
(( $(led) == 0 )) || fail "bright room starts off" "got $(led)"
stock-keyboard off
lux 0; LOCKED=1 tick; (( $(led) == 0 )) || fail "dark while locked stays off" "got $(led)"
tick; (( $(led) == 63 )) || fail "unlocked tick before restore lights keys" "got $(led)"
stock-keyboard restore; (( $(led) == 0 )) || fail "restore writes its saved 0" "got $(led)"
tick; (( $(led) == 63 && paused == 0 )) || fail "restored 0 does not pause auto" "led=$(led) paused=$paused"
echo 0 >"$t/leds/kbd_backlight/brightness"
tick; (( $(led) == 0 && paused == 1 )) || fail "manual off after restore still pauses" "led=$(led) paused=$paused"
# Symmetric case: dark -> lock saves 63 -> room brightens -> unlock tick keeps 0 -> restore writes 63 -> next tick turns off.
rm -f "$state"; dark_percent=$DARK_DEFAULT_PERCENT; auto_level=""; last_set=""; paused=0; pending_restore=""
echo 0 >"$t/leds/kbd_backlight/brightness"; lux 0; tick; (( $(led) == 63 )) || fail "dark room lit" "got $(led)"
stock-keyboard off
lux 400; LOCKED=1 tick
tick; (( $(led) == 0 )) || fail "bright after unlock stays off" "got $(led)"
stock-keyboard restore; (( $(led) == 63 )) || fail "restore writes its saved 63" "got $(led)"
tick; (( $(led) == 0 && paused == 0 )) || fail "restored 63 in bright room turns off instead of pausing" "led=$(led) paused=$paused"
# A user adjustment made right after restore (before the next tick) does not match the saved restore level and is kept.
rm -f "$state"; dark_percent=$DARK_DEFAULT_PERCENT; auto_level=""; last_set=""; paused=0; pending_restore=""
echo 0 >"$t/leds/kbd_backlight/brightness"; lux 400; tick
stock-keyboard off
lux 0; LOCKED=1 tick
tick; (( $(led) == 63 )) || fail "unlocked tick before restore lights keys" "got $(led)"
stock-keyboard restore
echo 128 >"$t/leds/kbd_backlight/brightness"
tick; (( $(led) == 128 && paused == 1 && dark_percent == 50 )) || fail "hand adjustment after restore must be kept" "led=$(led) paused=$paused dark=$dark_percent"
pass "a late stock restore is not learned as a manual choice, while a hand change after restore is kept"

# Mid-tick restore: stock restore running between the stash check and the LED
# read (or right after the LED read) must not pause as "off by hand" or learn
# the restored level as the dark end.
real_read_level() {
  local raw=""
  read -r raw <"$kbd_path/brightness" 2>/dev/null || [[ -n $raw ]] || return 1
  [[ $raw =~ ^[0-9]+$ ]] || return 1
  level=$(( 10#$raw ))
}
# Window A: restore runs between reading the blank stash and reading the LED.
rm -f "$state"; dark_percent=$DARK_DEFAULT_PERCENT; auto_level=""; last_set=""; paused=0; pending_restore=""
echo 0 >"$t/leds/kbd_backlight/brightness"; lux 0; tick; (( $(led) == 63 )) || fail "dark lit before mid-tick restore A" "got $(led)"
stock-keyboard off
lux 400; LOCKED=1 tick
tick; (( $(led) == 0 )) || fail "unlocked bright tick keeps 0 before restore A" "got $(led)"
read_level() {
  stock-keyboard restore
  real_read_level
}
tick
(( $(led) == 0 && paused == 0 && dark_percent == 25 )) || fail "mid-tick restore between stash and LED read must not pause" "led=$(led) paused=$paused dark=$dark_percent"
# Window B: restore runs immediately after reading the LED (the old LED-before-stash race).
rm -f "$state"; dark_percent=$DARK_DEFAULT_PERCENT; auto_level=""; last_set=""; paused=0; pending_restore=""
echo 0 >"$t/leds/kbd_backlight/brightness"; lux 0; tick; (( $(led) == 63 )) || fail "dark lit before mid-tick restore B" "got $(led)"
stock-keyboard off
lux 400
restore_once=1
read_level() {
  real_read_level || return 1
  if (( restore_once )); then
    restore_once=0
    stock-keyboard restore
  fi
}
tick
(( paused == 0 && dark_percent == 25 )) || fail "mid-tick restore right after LED read must not pause as off by hand" "led=$(led) paused=$paused dark=$dark_percent"
eval "$(sed -n '/^read_level()/,/^}/p' "$auto")"
tick
(( $(led) == 0 && paused == 0 && dark_percent == 25 )) || fail "next tick after mid-tick restore turns keys off without learning dark end" "led=$(led) paused=$paused dark=$dark_percent"
pass "a restore running mid-tick is never learned as off by hand or a new dark end"

# write_level must hold the blank lock across LED readback and state save so a concurrent
# stock off cannot sneak in and cause auto_level 0 to be saved.
rm -f "$state" "$XDG_RUNTIME_DIR/omarchy-brightness-keyboard-$device"
dark_percent=$DARK_DEFAULT_PERCENT; auto_level=""; last_set=""; paused=0; pending_restore=""
echo 0 >"$t/leds/kbd_backlight/brightness"; lux 0
read_calls=0
read_level() {
  read_calls=$(( read_calls + 1 ))
  if (( read_calls >= 2 )); then
    flock -n "$XDG_RUNTIME_DIR/omarchy-brightness-keyboard-$device.lock" stock-keyboard off || true
  fi
  real_read_level
}
tick
eval "$(sed -n '/^read_level()/,/^}/p' "$auto")"
(( read_calls == 2 && $(led) == 63 && auto_level == 63 )) && [[ $(<"$state") == "25 63" ]] ||
  fail "write_level must keep the blank lock held through readback and state save" "calls=$read_calls led=$(led) auto=$auto_level state=$(cat "$state" 2>/dev/null || echo none)"
pass "write_level holds the blank lock through LED readback and state save"

# A failed brightnessctl write must not record the unchanged level as the loop's own.
rm -f "$state"; dark_percent=$DARK_DEFAULT_PERCENT; auto_level=""; last_set=""; paused=0; pending_restore=""
echo 0 >"$t/leds/kbd_backlight/brightness"; lux 0
BRIGHTNESSCTL_FAIL=1 tick
(( $(led) == 0 )) || fail "failed brightnessctl leaves LED unchanged" "got $(led)"
[[ ! -e $state && -z $auto_level && -z $last_set ]] || fail "failed write must not save state or auto_level" "state=$(cat "$state" 2>/dev/null || echo none) auto=$auto_level last=$last_set"
tick
(( $(led) == 63 )) || fail "next tick retries after a failed write" "got $(led)"
[[ $(<"$state") == "25 63" ]] || fail "successful retry saves state" "$(<"$state")"
pass "a failed brightnessctl write is not recorded as success"

# Locking or closing the lid after the initial check and before acquiring the blank lock aborts the write.
cat >"$t/bin/omarchy-hyprland-session-locked" <<'SH'
#!/bin/bash
echo locked-helper >>"$CALLS"
if [[ -n ${LOCK_ON_CALL:-} ]]; then
  n=0; [[ -r "$XDG_RUNTIME_DIR/lock-calls" ]] && n=$(<"$XDG_RUNTIME_DIR/lock-calls")
  n=$((n + 1)); echo "$n" >"$XDG_RUNTIME_DIR/lock-calls"
  (( n >= LOCK_ON_CALL )) && exit 0
  exit 1
fi
case ${LOCKED:-0} in 1) exit 0 ;; 0) exit 1 ;; hang) sleep 10 ;; *) exit 2 ;; esac
SH
cat >"$t/bin/omarchy-hw-laptop-closed" <<'SH'
#!/bin/bash
echo lid-helper >>"$CALLS"
if [[ -n ${LID_CLOSE_ON_CALL:-} ]]; then
  n=0; [[ -r "$XDG_RUNTIME_DIR/lid-calls" ]] && n=$(<"$XDG_RUNTIME_DIR/lid-calls")
  n=$((n + 1)); echo "$n" >"$XDG_RUNTIME_DIR/lid-calls"
  (( n >= LID_CLOSE_ON_CALL )) && exit 0
  exit 1
fi
exit 1
SH
chmod +x "$t/bin/omarchy-hyprland-session-locked" "$t/bin/omarchy-hw-laptop-closed"
rm -f "$state" "$XDG_RUNTIME_DIR/lock-calls" "$XDG_RUNTIME_DIR/lid-calls"
dark_percent=$DARK_DEFAULT_PERCENT; auto_level=""; last_set=0; paused=0; pending_restore=""
echo 0 >"$t/leds/kbd_backlight/brightness"; lux 0; : >"$CALLS"
LOCK_ON_CALL=2 tick
(( $(led) == 0 )) || fail "session locking before flock must not light keys" "got $(led)"
! grep -q '^brightnessctl ' "$CALLS" || fail "brightnessctl must not run when session locks under flock" "$(cat "$CALLS")"
rm -f "$XDG_RUNTIME_DIR/lid-calls"; : >"$CALLS"
LID_CLOSE_ON_CALL=2 tick
(( $(led) == 0 )) || fail "lid closing before flock must not light keys" "got $(led)"
! grep -q '^brightnessctl ' "$CALLS" || fail "brightnessctl must not run when lid closes under flock" "$(cat "$CALLS")"
pass "locking or closing the lid before the shared lock is acquired skips the write"

# A concurrent --once run beside the running loop updates state with the new auto_level
# and must not be learned as a hand override on the loop's next tick.
rm -f "$state" "$XDG_RUNTIME_DIR/omarchy-brightness-keyboard-$device"
dark_percent=$DARK_DEFAULT_PERCENT; auto_level=""; last_set=""; paused=0; pending_restore=""
echo 0 >"$t/leds/kbd_backlight/brightness"; lux 0
tick
(( $(led) == 63 && dark_percent == 25 && paused == 0 )) || fail "initial dark tick lights keys to 63" "led=$(led) dark=$dark_percent paused=$paused"
lux 94
"$auto" --once
(( $(led) == 30 )) || fail "--once at 94 lux dims keys to 30" "got $(led)"
[[ $(<"$state") == "25 30" ]] || fail "--once records its own auto_level in state" "$(<"$state")"
tick
(( $(led) == 30 && paused == 0 && dark_percent == 25 )) || fail "loop tick after --once must not pause or learn 30 as dark end" "led=$(led) paused=$paused dark=$dark_percent"
lux 0
tick
(( $(led) == 63 && paused == 0 && dark_percent == 25 )) || fail "returning to dark after --once relights keys to 63" "led=$(led) paused=$paused dark=$dark_percent"
pass "a --once run beside the running loop is recognized as automatic and keeps the dark end"
