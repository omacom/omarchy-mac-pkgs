#!/bin/bash
# shellcheck disable=SC2034 # state variables are read by sourced functions
set -euo pipefail

source "$(dirname -- "${BASH_SOURCE[0]}")/runtime-test.sh"

require_command jq

# Pin the contract between omarchy-mac's keyboard backlight loop and the
# runtime's real omarchy-brightness-keyboard (off/restore stash and lock) and
# omarchy-hyprland-session-locked (0 locked, 1 unlocked, 2 undetermined).
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

"$MAC/install" "$tmp/pkg" >/dev/null
auto="$tmp/pkg/usr/bin/omarchy-brightness-keyboard-auto"

# Single-owner check: the runtime no longer ships the loop or its unit anywhere.
[[ -z $(find "$ROOT" -name 'omarchy-brightness-keyboard-auto*' -not -path '*/.git/*') ]] ||
  fail "the runtime must not ship omarchy-brightness-keyboard-auto or its unit"

# Runtime contract: Ctrl + display brightness keys drive the keyboard backlight,
# and only lock (never unlocked idle) calls omarchy-brightness-keyboard off.
grep -Fq '"CTRL + XF86MonBrightnessUp"' "$ROOT/default/hypr/bindings/media.lua" &&
  grep -Fq '"CTRL + XF86MonBrightnessDown"' "$ROOT/default/hypr/bindings/media.lua" ||
  fail "the runtime binds Ctrl plus the display brightness keys to the keyboard backlight"
[[ -f $ROOT/shell/plugins/services/idle/Service.qml ]] ||
  fail "the runtime idle service file exists"
! grep -Fq 'omarchy-brightness-keyboard off' "$ROOT/shell/plugins/services/idle/Service.qml" ||
  fail "the runtime idle service does not blank the keyboard while unlocked"
grep -Fq 'omarchy-brightness-keyboard off' "$ROOT/shell/plugins/lock/Service.qml" ||
  fail "the runtime lock service blanks the keyboard on lock"
pass "single ownership, Ctrl bindings, and lock-only blanking match the pinned runtime"

mkdir -p "$tmp/bin" "$tmp/run" "$tmp/home" "$tmp/iio/iio:device0" "$tmp/leds/kbd_backlight"
printf 'aop-sensors-als\n' >"$tmp/iio/iio:device0/name"
echo 0 >"$tmp/iio/iio:device0/in_illuminance_input"
echo 255 >"$tmp/leds/kbd_backlight/max_brightness"
echo 0 >"$tmp/leds/kbd_backlight/brightness"

# Point copies of the runtime's real scripts at the fixture sysfs and PATH.
sed "s|/sys/class/leds|$tmp/leds|g" "$ROOT/bin/omarchy-brightness-keyboard" >"$tmp/bin/omarchy-brightness-keyboard"
cp "$ROOT/bin/omarchy-hyprland-session-locked" "$tmp/bin/omarchy-hyprland-session-locked"
printf '#!/bin/bash\nexit 0\n' >"$tmp/bin/omarchy-hw-apple-silicon"
printf '#!/bin/bash\nexit 1\n' >"$tmp/bin/omarchy-hw-laptop-closed"
cat >"$tmp/bin/hyprctl" <<'SH'
#!/bin/bash
case ${HYPR_LOCK_MODE:-unlocked} in
  locked) echo '[{"solitaryBlockedBy":["LOCK"]}]' ;;
  unlocked) echo '[{"solitaryBlockedBy":[]}]' ;;
  undetermined) echo '[{"solitaryBlockedBy":["WORKSPACE"]}]' ;;
  *) exit 1 ;;
esac
SH
cat >"$tmp/bin/brightnessctl" <<'SH'
#!/bin/bash
[[ $1 == -d ]] && { d=$2; shift 2; }
led="$OMARCHY_LEDS_DIR/$d"
if [[ $1 == set ]]; then
  lock="$XDG_RUNTIME_DIR/omarchy-brightness-keyboard-$d.lock"
  if [[ ! -e $lock ]] || flock -n "$lock" true; then
    echo "unlocked-write" >>"$CALLS"
  fi
  echo "$2" >"$led/brightness"
fi
case $1 in get) cat "$led/brightness" ;; max) cat "$led/max_brightness" ;; esac
SH
chmod +x "$tmp/bin/"*

export PATH="$tmp/bin:$PATH"
export XDG_RUNTIME_DIR="$tmp/run" HOME="$tmp/home" CALLS="$tmp/calls"
export OMARCHY_IIO_DEVICES_DIR="$tmp/iio" OMARCHY_LEDS_DIR="$tmp/leds"
unset XDG_STATE_HOME
: >"$CALLS"

# Real runtime lock helper exit codes (0 locked, 1 unlocked, 2 undetermined).
HYPR_LOCK_MODE=locked "$tmp/bin/omarchy-hyprland-session-locked" || fail "real lock helper exits 0 when locked"
rc=0; HYPR_LOCK_MODE=unlocked "$tmp/bin/omarchy-hyprland-session-locked" || rc=$?
(( rc == 1 )) || fail "real lock helper exits 1 when unlocked" "rc=$rc"
rc=0; HYPR_LOCK_MODE=undetermined "$tmp/bin/omarchy-hyprland-session-locked" || rc=$?
(( rc == 2 )) || fail "real lock helper exits 2 when undetermined" "rc=$rc"
pass "pinned runtime lock helper reports locked (0), unlocked (1), and undetermined (2)"

# Real runtime off/restore stash + lock contract with the loop's tick().
# Pin stock's lock filename in a fresh XDG_RUNTIME_DIR before any tick runs.
mkdir -p "$tmp/run-lock"
echo 63 >"$tmp/leds/kbd_backlight/brightness"
XDG_RUNTIME_DIR="$tmp/run-lock" "$tmp/bin/omarchy-brightness-keyboard" off
[[ -e $tmp/run-lock/omarchy-brightness-keyboard-kbd_backlight.lock ]] ||
  fail "runtime off creates the expected lock file in a fresh runtime dir"
[[ -s $tmp/run-lock/omarchy-brightness-keyboard-kbd_backlight ]] ||
  fail "runtime off creates the expected stash file in a fresh runtime dir"
XDG_RUNTIME_DIR="$tmp/run-lock" "$tmp/bin/omarchy-brightness-keyboard" restore
echo 0 >"$tmp/leds/kbd_backlight/brightness"
: >"$CALLS"

eval "$(grep -E '^(DARK_LUX|BRIGHT_LUX|DEADBAND_PERCENT|OVERRIDE_LUX_DELTA|OVERRIDE_LUX_RATIO|EFFECTIVELY_OFF_PERCENT|DARK_DEFAULT_PERCENT|STATE_FILE)=' "$auto")"
for fn in lux_to_percent load_state save_state read_lux read_level session_locked lid_closed write_level apply_percent remember_hand_level adopt_start_level left_off tick; do
  eval "$(sed -n "/^$fn()/,/^}/p" "$auto")"
done
als_path="$tmp/iio/iio:device0/in_illuminance_input"
kbd_path="$tmp/leds/kbd_backlight"
device=kbd_backlight
max=255; last_set=""; paused=0; pause_lux=0; pending_restore=""; dark_percent=$DARK_DEFAULT_PERCENT; auto_level=""

HYPR_LOCK_MODE=unlocked tick
(( $(<"$kbd_path/brightness") == 63 )) || fail "unlocked dark tick lights keys to 63" "$(<"$kbd_path/brightness")"
! grep -q 'unlocked-write' "$CALLS" || fail "auto write holds the runtime's blank lock"

"$tmp/bin/omarchy-brightness-keyboard" off
[[ -s $XDG_RUNTIME_DIR/omarchy-brightness-keyboard-kbd_backlight ]] ||
  fail "runtime off creates the expected stash file"
(( $(<"$kbd_path/brightness") == 0 )) || fail "runtime off blanks the LED"

HYPR_LOCK_MODE=locked tick
(( $(<"$kbd_path/brightness") == 0 )) || fail "real locked state keeps keys blank"
HYPR_LOCK_MODE=undetermined tick
(( $(<"$kbd_path/brightness") == 0 )) || fail "real undetermined lock state keeps keys blank"

# Room brightens while locked, unlock tick sees 0, runtime restore writes 63 and
# deletes its stash, and the next tick turns keys off without pausing.
echo 400 >"$als_path"
HYPR_LOCK_MODE=unlocked tick
(( $(<"$kbd_path/brightness") == 0 )) || fail "bright unlock tick leaves keys off"
"$tmp/bin/omarchy-brightness-keyboard" restore
[[ ! -e $XDG_RUNTIME_DIR/omarchy-brightness-keyboard-kbd_backlight ]] ||
  fail "runtime restore removes the stash file"
(( $(<"$kbd_path/brightness") == 63 )) || fail "runtime restore restores saved level"
HYPR_LOCK_MODE=unlocked tick
(( $(<"$kbd_path/brightness") == 0 && paused == 0 && dark_percent == 25 )) ||
  fail "loop clears runtime restore in bright room without pausing" "led=$(<"$kbd_path/brightness") paused=$paused dark=$dark_percent"
pass "loop integrates with the pinned runtime's real off/restore stash, flock, and lock helper"
