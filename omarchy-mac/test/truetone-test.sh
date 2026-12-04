#!/bin/bash
set -euo pipefail
root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
t=$(mktemp -d); trap 'rm -rf "$t"' EXIT
fail() { echo "truetone-test: $*" >&2; exit 1; }

mkdir -p "$t/bin" "$t/iio/iio:device0" "$t/dcp" "$t/etc"
printf 'apple,j604\0apple,t8132\0apple,arm-platform\0' >"$t/compatible"
printf '#!/bin/bash\nexit 0\n' >"$t/bin/omarchy-hw-apple-silicon"; chmod +x "$t/bin/omarchy-hw-apple-silicon"
id="4294967296 0 0 0 4294967296 0 0 0 4294967296"
echo "$id" >"$t/dcp/panel_adaptation"

run() { # lux kelvin-of-room [args]
  echo "$1" >"$t/iio/iio:device0/in_illuminance_input"
  echo "$2" >"$t/iio/iio:device0/in_colortemp_input"
  PATH="$t/bin:$PATH" OMARCHY_MAC_TRUETONE_ONCE=1 OMARCHY_MAC_TRUETONE_FRAME_SLEEP=0 \
    OMARCHY_MAC_TRUETONE_DIR="$root/share/omarchy-mac/truetone" OMARCHY_MAC_IIO_ROOT="$t/iio" \
    OMARCHY_MAC_DT_COMPATIBLE="$t/compatible" OMARCHY_MAC_PANEL_ADAPTATION="$t/dcp/panel_adaptation" \
    OMARCHY_MAC_TRUETONE_OFF="$t/etc/truetone-off" OMARCHY_MAC_TRUETONE_WHITE="$t/white" \
    OMARCHY_MAC_PANEL_CONNECTOR="$t/eDP-1-enabled" \
    bash "$root/bin/omarchy-mac-truetone" "${@:3}"
}
m() { cat "$t/dcp/panel_adaptation"; }
# Largest difference between the driver's matrix (S31.32) and a reference in plain numbers.
diff9() { awk -v a="$(m)" -v b="$1" 'BEGIN { split(a, x, " "); split(b, y, " "); for (i = 1; i <= 9; i++) {
  d = x[i] / 4294967296 - y[i]; if (d < 0) d = -d; if (d > w) w = d }; printf "%.4f\n", w }'; }

# A warm room at night (3000 K): the white goes 0.2 of the way (macOS's strength) along CIE xy, to
# 5288 K (macOS's own white in such a room is 5269 K at x 0.3382, y 0.3517: its y sits above the
# Planckian locus, which the room points of q10-rows-tt-5 settle). The matrix is the fitted von Kries
# adaptation for that white (within 0.003 of macOS's matrices at macOS's own whites, catfit.py).
want="0.90672 0.08312 0.01015 -0.00737 0.84637 -0.00102 -0.00327 -0.02199 0.74088"
run 150 3000
w=$(diff9 "$want"); awk -v w="$w" 'BEGIN { exit !(w <= 0.0002) }' || fail "3000 K room matrix: $w off"
read -r x y <"$t/white"; awk -v x="$x" -v y="$y" 'BEGIN { exit !(x > 0.337 && x < 0.338 && y > 0.343 && y < 0.345) }' ||
  fail "white for a 3000 K room: $x $y"
# A full 3x3, not a diagonal: the off-diagonal terms macOS uses are there.
awk -v a="$(m)" 'BEGIN { split(a, x, " "); exit !(x[2] / 4294967296 > 0.05) }' || fail "no off-diagonal term: $(m)"

# The ramp: one matrix per frame over macOS's 1.93 s, each closer to the target, along its curve.
read -r rx ry <"$t/white"
PATH="$t/bin:$PATH" OMARCHY_MAC_TRUETONE_DIR="$root/share/omarchy-mac/truetone" OMARCHY_MAC_DT_COMPATIBLE="$t/compatible" \
  bash "$root/bin/omarchy-mac-truetone" ramp 0.3127 0.3290 "$rx" "$ry" >"$t/frames"
n=$(grep -c . "$t/frames"); (( n == 116 )) || fail "ramp frames: $n (1.93 s at 60 Hz = 116)"
# At 0.5 s (frame 30) macOS has 58 % of the move still to go: the red gain is that far from the end.
awk -v f="$(sed -n 30p "$t/frames")" -v e="$(tail -1 "$t/frames")" 'BEGIN { split(f, a, " "); split(e, b, " ");
  left = 1 - (a[1] - 4294967296) / (b[1] - 4294967296); exit !(left > 0.57 && left < 0.60) }' ||
  fail "ramp shape at 0.5 s: $(sed -n 30p "$t/frames" | cut -d" " -f1)"

# The same room again: inside the dead band, nothing is written.
cp "$t/dcp/panel_adaptation" "$t/before"
run 150 3010
cmp -s "$t/before" "$t/dcp/panel_adaptation" || fail "a 10 K wobble moved the white"
# Too dark to trust the colour: the white holds.
run 1 6500; cmp -s "$t/before" "$t/dcp/panel_adaptation" || fail "a 1 lux reading moved the white"
# Daylight (6500 K, on the Planckian locus just below D65): back beside the panel's own white.
run 800 6504; w=$(diff9 "1 0 0 0 1 0 0 0 1"); awk -v w="$w" 'BEGIN { exit !(w < 0.01) }' || fail "6500 K room: $w from the panel's white"

# Off: the panel's own white, and it stays there whatever the room; on resumes.
run 150 3000; touch "$t/etc/truetone-off"; run 150 3000
[[ $(m) == "$id" ]] || fail "off did not give the panel its white back: $(m)"
run 150 2700; [[ $(m) == "$id" ]] || fail "off moved with the room: $(m)"
rm "$t/etc/truetone-off"; run 150 3000
w=$(diff9 "$want"); awk -v w="$w" 'BEGIN { exit !(w <= 0.0002) }' || fail "on did not resume: $w"

# Off inside DEADBAND_XY (e.g. 6504 K daylight white is 0.00109 < 0.0015 from D65): must still write
# identity to panel_adaptation and reset white_file to REFERENCE_X REFERENCE_Y.
run 800 6504
[[ $(m) != "$id" ]] || fail "6504 K test setup unexpectedly produced identity"
touch "$t/etc/truetone-off"; run 800 6504
[[ $(m) == "$id" ]] || fail "sub-deadband off left non-identity panel_adaptation: $(m)"
[[ $(cat "$t/white") == "0.3127 0.3290" ]] || fail "sub-deadband off did not reset white_file: $(cat "$t/white")"

# Off when white_file is already at reference (or missing) while panel_adaptation is non-identity:
# must still restore identity directly and keep white_file at reference.
echo "4000000000 0 0 0 4000000000 0 0 0 4000000000" >"$t/dcp/panel_adaptation"
echo "0.3127 0.3290" >"$t/white"
run 150 3000
[[ $(m) == "$id" ]] || fail "off with reference white_file left stale non-identity panel_adaptation: $(m)"
[[ $(cat "$t/white") == "0.3127 0.3290" ]] || fail "off with stale panel_adaptation broke white_file: $(cat "$t/white")"
rm "$t/etc/truetone-off"; run 150 3000
w=$(diff9 "$want"); awk -v w="$w" 'BEGIN { exit !(w <= 0.0002) }' || fail "on did not resume after deadband-off: $w"

# Panel off (its connector disabled; the driver may have powered the display down): nothing is
# written. Lit again, the next poll moves to the room's white.
echo "$id" >"$t/dcp/panel_adaptation"; rm -f "$t/white"; echo disabled >"$t/eDP-1-enabled"
run 150 3000; [[ $(m) == "$id" ]] || fail "wrote while the panel was off: $(m)"
echo enabled >"$t/eDP-1-enabled"; run 150 3000
w=$(diff9 "$want"); awk -v w="$w" 'BEGIN { exit !(w <= 0.0002) }' || fail "lit again did not move: $w"
rm "$t/eDP-1-enabled"

# Night light is not touched: the script never calls hyprsunset/hyprctl.
! grep -q -E 'hyprctl|hyprsunset' "$root/bin/omarchy-mac-truetone" || fail "True Tone still drives hyprsunset"

# Steady-state zero-fork check: after the initial settle, steady ticks spawn 0 awk and 0 sleep.
mkdir -p "$t/ttfast" "$t/spybin"
sed 's/^POLL_SECONDS=.*/POLL_SECONDS=0.1/' "$root/share/omarchy-mac/truetone/apple,j604.conf" >"$t/ttfast/apple,j604.conf"
for cmd in awk sleep; do
  printf '#!/bin/bash\necho %s >>"%s/tt-steady-execs"\nexec /usr/bin/%s "$@"\n' "$cmd" "$t" "$cmd" >"$t/spybin/$cmd"
  chmod +x "$t/spybin/$cmd"
done
echo 150 >"$t/iio/iio:device0/in_illuminance_input"
echo 3000 >"$t/iio/iio:device0/in_colortemp_input"
echo enabled >"$t/eDP-1-enabled"
: >"$t/tt-steady-execs"
: >"$t/tt-xtrace"
exec 9>"$t/tt-xtrace"
PATH="$t/spybin:$t/bin:$PATH" BASH_XTRACEFD=9 OMARCHY_MAC_TRUETONE_FRAME_SLEEP=0 \
  OMARCHY_MAC_TRUETONE_DIR="$t/ttfast" OMARCHY_MAC_IIO_ROOT="$t/iio" \
  OMARCHY_MAC_DT_COMPATIBLE="$t/compatible" OMARCHY_MAC_PANEL_ADAPTATION="$t/dcp/panel_adaptation" \
  OMARCHY_MAC_TRUETONE_OFF="$t/etc/truetone-off" OMARCHY_MAC_TRUETONE_WHITE="$t/white" \
  OMARCHY_MAC_PANEL_CONNECTOR="$t/eDP-1-enabled" \
  bash -x "$root/bin/omarchy-mac-truetone" &
spid=$!
for _ in $(seq 1 60); do
  grep -q 'checked_room=3000$' "$t/tt-xtrace" && break
  /usr/bin/sleep 0.05
done
# Clear spy log after initial settle; apply +/-10 K jitter and verify 0 awk, 0 sleep, 0 did_change resets.
: >"$t/tt-steady-execs"
for k in 3010 2992 3008 2995 3004 2998; do
  echo "$k" >"$t/iio/iio:device0/in_colortemp_input"
  /usr/bin/sleep 0.12
done
tt_awks=$(grep -c '^awk$' "$t/tt-steady-execs" || true)
tt_sleeps=$(grep -c '^sleep$' "$t/tt-steady-execs" || true)
(( tt_awks == 0 && tt_sleeps == 0 )) || { kill "$spid" 2>/dev/null || true; wait "$spid" 2>/dev/null || true; fail "10 K jitter spawned awk=$tt_awks sleep=$tt_sleeps"; }
# Sub-deadband 30 K shift must not move the panel or reset steady_ticks (did_change stays 0).
cp "$t/dcp/panel_adaptation" "$t/jitter-before"
echo 3030 >"$t/iio/iio:device0/in_colortemp_input"
for _ in $(seq 1 60); do
  grep -q 'checked_room=3030$' "$t/tt-xtrace" && break
  /usr/bin/sleep 0.05
done
cmp -s "$t/jitter-before" "$t/dcp/panel_adaptation" || { kill "$spid" 2>/dev/null || true; wait "$spid" 2>/dev/null || true; fail "sub-deadband 30 K shift moved panel"; }
# After checking 3030 once, +/-10 K jitter around 3030 spawns 0 awk and 0 sleep.
: >"$t/tt-steady-execs"
for k in 3038 3022 3035; do
  echo "$k" >"$t/iio/iio:device0/in_colortemp_input"
  /usr/bin/sleep 0.12
done
tt_awks2=$(grep -c '^awk$' "$t/tt-steady-execs" || true)
tt_sleeps2=$(grep -c '^sleep$' "$t/tt-steady-execs" || true)
kill "$spid" 2>/dev/null || true
wait "$spid" 2>/dev/null || true
exec 9>&-
(( tt_awks2 == 0 && tt_sleeps2 == 0 )) || fail "post-30K jitter spawned awk=$tt_awks2 sleep=$tt_sleeps2"
# Verify multiple ticks ran and sub-deadband jitter/30 K shift caused 0 did_change resets.
tt_ticks=$(grep -c 'did_change=0$' "$t/tt-xtrace" || true)
tt_resets=$(grep -c 'did_change=1$' "$t/tt-xtrace" || true)
(( tt_ticks >= 5 && tt_resets == 0 )) || fail "sub-deadband jitter/drift ticks=$tt_ticks did_change_resets=$tt_resets"

# Slow monotonic +10 K drift accumulates past 15 K and triggers True Tone past the deadband.
echo 150 >"$t/iio/iio:device0/in_illuminance_input"
echo 3000 >"$t/iio/iio:device0/in_colortemp_input"
cp "$t/dcp/panel_adaptation" "$t/drift-before"
PATH="$t/spybin:$t/bin:$PATH" OMARCHY_MAC_TRUETONE_FRAME_SLEEP=0 \
  OMARCHY_MAC_TRUETONE_DIR="$t/ttfast" OMARCHY_MAC_IIO_ROOT="$t/iio" \
  OMARCHY_MAC_DT_COMPATIBLE="$t/compatible" OMARCHY_MAC_PANEL_ADAPTATION="$t/dcp/panel_adaptation" \
  OMARCHY_MAC_TRUETONE_OFF="$t/etc/truetone-off" OMARCHY_MAC_TRUETONE_WHITE="$t/white" \
  OMARCHY_MAC_PANEL_CONNECTOR="$t/eDP-1-enabled" \
  bash "$root/bin/omarchy-mac-truetone" &
spid=$!
for k in 3010 3020 3030 3040 3050 3060 3070 3080 3090 3100 3120 3150 3200; do
  echo "$k" >"$t/iio/iio:device0/in_colortemp_input"
  /usr/bin/sleep 0.12
done
kill "$spid" 2>/dev/null || true
wait "$spid" 2>/dev/null || true
! cmp -s "$t/drift-before" "$t/dcp/panel_adaptation" || fail "slow monotonic drift past deadband did not move white"

# Large K jump with non-zero frame_sleep ramps smoothly with 0 /usr/bin/sleep forks.
: >"$t/tt-steady-execs"
echo 800 >"$t/iio/iio:device0/in_illuminance_input"
echo 6504 >"$t/iio/iio:device0/in_colortemp_input"
PATH="$t/spybin:$t/bin:$PATH" OMARCHY_MAC_TRUETONE_ONCE=1 OMARCHY_MAC_TRUETONE_FRAME_SLEEP=0.001 \
  OMARCHY_MAC_TRUETONE_DIR="$root/share/omarchy-mac/truetone" OMARCHY_MAC_IIO_ROOT="$t/iio" \
  OMARCHY_MAC_DT_COMPATIBLE="$t/compatible" OMARCHY_MAC_PANEL_ADAPTATION="$t/dcp/panel_adaptation" \
  OMARCHY_MAC_TRUETONE_OFF="$t/etc/truetone-off" OMARCHY_MAC_TRUETONE_WHITE="$t/white" \
  OMARCHY_MAC_PANEL_CONNECTOR="$t/eDP-1-enabled" \
  bash "$root/bin/omarchy-mac-truetone"
w=$(diff9 "1 0 0 0 1 0 0 0 1"); awk -v w="$w" 'BEGIN { exit !(w < 0.01) }' || fail "non-zero frame_sleep ramp target: $w"
ramp_sleeps=$(grep -c '^sleep$' "$t/tt-steady-execs" || true)
(( ramp_sleeps == 0 )) || fail "ramp spawned sleep=$ramp_sleeps"
rm -f "$t/eDP-1-enabled"

# Steady-state off zero-fork check: once off at identity, ticks spawn 0 awk and 0 sleep.
echo "$id" >"$t/dcp/panel_adaptation"
echo "0.3127 0.3290" >"$t/white"
echo enabled >"$t/eDP-1-enabled"
touch "$t/etc/truetone-off"
: >"$t/tt-steady-execs"
PATH="$t/spybin:$t/bin:$PATH" OMARCHY_MAC_TRUETONE_FRAME_SLEEP=0 \
  OMARCHY_MAC_TRUETONE_DIR="$t/ttfast" OMARCHY_MAC_IIO_ROOT="$t/iio" \
  OMARCHY_MAC_DT_COMPATIBLE="$t/compatible" OMARCHY_MAC_PANEL_ADAPTATION="$t/dcp/panel_adaptation" \
  OMARCHY_MAC_TRUETONE_OFF="$t/etc/truetone-off" OMARCHY_MAC_TRUETONE_WHITE="$t/white" \
  OMARCHY_MAC_PANEL_CONNECTOR="$t/eDP-1-enabled" \
  bash "$root/bin/omarchy-mac-truetone" &
spid=$!
/usr/bin/sleep 0.35
kill "$spid" 2>/dev/null || true
wait "$spid" 2>/dev/null || true
off_awks=$(grep -c '^awk$' "$t/tt-steady-execs" || true)
off_sleeps=$(grep -c '^sleep$' "$t/tt-steady-execs" || true)
rm -f "$t/etc/truetone-off" "$t/eDP-1-enabled"
(( off_awks == 0 && off_sleeps == 0 )) || fail "steady-state off spawned awk=$off_awks sleep=$off_sleeps"

# Interrupted ramp recovery: closing the lid mid-ramp updates white_file to the last written
# frame and marks the ramp unfinished so turning True Tone back on in the same warm room still
# restores the exact target white when the lid reopens.
echo "$id" >"$t/dcp/panel_adaptation"
rm -f "$t/white" "$t/etc/truetone-off"
echo enabled >"$t/eDP-1-enabled"
run 150 3000
warm_mat=$(m)
warm_white=$(cat "$t/white")
PATH="$t/bin:$PATH" OMARCHY_MAC_TRUETONE_FRAME_SLEEP=0.02 \
  OMARCHY_MAC_TRUETONE_DIR="$t/ttfast" OMARCHY_MAC_IIO_ROOT="$t/iio" \
  OMARCHY_MAC_DT_COMPATIBLE="$t/compatible" OMARCHY_MAC_PANEL_ADAPTATION="$t/dcp/panel_adaptation" \
  OMARCHY_MAC_TRUETONE_OFF="$t/etc/truetone-off" OMARCHY_MAC_TRUETONE_WHITE="$t/white" \
  OMARCHY_MAC_PANEL_CONNECTOR="$t/eDP-1-enabled" \
  bash "$root/bin/omarchy-mac-truetone" &
spid=$!
/usr/bin/sleep 0.15
touch "$t/etc/truetone-off"
for _ in $(seq 1 400); do
  cur=$(<"$t/dcp/panel_adaptation")
  [[ -n $cur && $cur != "$warm_mat" ]] && break
  /usr/bin/sleep 0.005
done
echo disabled >"$t/eDP-1-enabled"
/usr/bin/sleep 0.15
mid_mat=$(m)
mid_white=$(cat "$t/white")
if [[ $mid_mat == "$warm_mat" || $mid_mat == "$id" ]]; then
  kill "$spid" 2>/dev/null || true; wait "$spid" 2>/dev/null || true
  fail "ramp was not interrupted mid-way: $mid_mat"
fi
if [[ $mid_white == "$warm_white" || $mid_white == "0.3127 0.3290" ]]; then
  kill "$spid" 2>/dev/null || true; wait "$spid" 2>/dev/null || true
  fail "interrupted ramp left stale white_file: $mid_white (expected intermediate)"
fi
rm -f "$t/etc/truetone-off"
/usr/bin/sleep 0.15
echo enabled >"$t/eDP-1-enabled"
for _ in $(seq 1 120); do
  [[ $(<"$t/white") == "$warm_white" && $(<"$t/dcp/panel_adaptation") == "$warm_mat" ]] && break
  /usr/bin/sleep 0.05
done
kill "$spid" 2>/dev/null || true
wait "$spid" 2>/dev/null || true
w=$(diff9 "$want"); awk -v w="$w" 'BEGIN { exit !(w <= 0.0002) }' ||
  fail "interrupted ramp did not recover warm matrix in same room: $w"
[[ $(cat "$t/white") == "$warm_white" ]] ||
  fail "interrupted ramp did not restore warm white_file: $(cat "$t/white")"

# Slow-poll off/on responsiveness: after 10 unchanged ticks enter steady_poll=5, toggling
# truetone-off on or off still responds within <= 2 s without spawning /usr/bin/sleep.
echo "$warm_mat" >"$t/dcp/panel_adaptation"
echo "$warm_white" >"$t/white"
echo 150 >"$t/iio/iio:device0/in_illuminance_input"
echo 3000 >"$t/iio/iio:device0/in_colortemp_input"
echo enabled >"$t/eDP-1-enabled"
rm -f "$t/etc/truetone-off"
: >"$t/tt-steady-execs"
: >"$t/tt-p2-xtrace"
exec 9>"$t/tt-p2-xtrace"
PATH="$t/spybin:$t/bin:$PATH" BASH_XTRACEFD=9 OMARCHY_MAC_TRUETONE_FRAME_SLEEP=0 \
  OMARCHY_MAC_TRUETONE_STEADY_POLL=5 \
  OMARCHY_MAC_TRUETONE_DIR="$t/ttfast" OMARCHY_MAC_IIO_ROOT="$t/iio" \
  OMARCHY_MAC_DT_COMPATIBLE="$t/compatible" OMARCHY_MAC_PANEL_ADAPTATION="$t/dcp/panel_adaptation" \
  OMARCHY_MAC_TRUETONE_OFF="$t/etc/truetone-off" OMARCHY_MAC_TRUETONE_WHITE="$t/white" \
  OMARCHY_MAC_PANEL_CONNECTOR="$t/eDP-1-enabled" \
  bash -x "$root/bin/omarchy-mac-truetone" &
spid=$!
for _ in $(seq 1 80); do
  grep -q 'sleep_s=5$' "$t/tt-p2-xtrace" && break
  /usr/bin/sleep 0.05
done
if ! grep -q 'sleep_s=5$' "$t/tt-p2-xtrace"; then
  kill "$spid" 2>/dev/null || true; wait "$spid" 2>/dev/null || true; exec 9>&-
  fail "daemon did not enter steady_poll=5 slow-poll backoff"
fi
/usr/bin/sleep 0.15
: >"$t/tt-steady-execs"
touch "$t/etc/truetone-off"
for _ in $(seq 1 36); do
  [[ $(<"$t/dcp/panel_adaptation") == "$id" ]] && break
  /usr/bin/sleep 0.05
done
if [[ $(m) != "$id" ]]; then
  kill "$spid" 2>/dev/null || true; wait "$spid" 2>/dev/null || true; exec 9>&-
  fail "truetone-off during steady_poll=5 took > 1.8 s to restore identity: $(m)"
fi
[[ $(cat "$t/white") == "0.3127 0.3290" ]] || {
  kill "$spid" 2>/dev/null || true; wait "$spid" 2>/dev/null || true; exec 9>&-
  fail "truetone-off during steady_poll=5 did not reset white_file: $(cat "$t/white")"
}
# Wait for off steady-state to re-enter steady_poll=5, then turn back on and verify <= 1.8 s wake.
for _ in $(seq 1 80); do
  (( $(grep -c 'sleep_s=5$' "$t/tt-p2-xtrace" || true) >= 2 )) && break
  /usr/bin/sleep 0.05
done
/usr/bin/sleep 0.15
rm -f "$t/etc/truetone-off"
for _ in $(seq 1 36); do
  [[ $(<"$t/dcp/panel_adaptation") == "$warm_mat" ]] && break
  /usr/bin/sleep 0.05
done
p2_sleeps=$(grep -c '^sleep$' "$t/tt-steady-execs" || true)
kill "$spid" 2>/dev/null || true
wait "$spid" 2>/dev/null || true
exec 9>&-
rm -f "$t/etc/truetone-off" "$t/eDP-1-enabled"
w=$(diff9 "$want"); awk -v w="$w" 'BEGIN { exit !(w <= 0.0002) }' ||
  fail "truetone-on during steady_poll=5 took > 1.8 s to resume: $w"
(( p2_sleeps == 0 )) || fail "slow-poll off/on spawned sleep=$p2_sleeps"

# No table, no sensor or no panel_adaptation (an older kernel): nothing happens.
echo "$id" >"$t/dcp/panel_adaptation"
printf 'apple,j313\0' >"$t/compatible"; run 150 3000; [[ $(m) == "$id" ]] || fail "no table: $(m)"
printf 'apple,j604\0' >"$t/compatible"; mv "$t/dcp/panel_adaptation" "$t/dcp/gone"; run 150 3000
[[ ! -e $t/dcp/panel_adaptation ]] || fail "wrote without panel_adaptation"
echo "truetone-test: ok"
