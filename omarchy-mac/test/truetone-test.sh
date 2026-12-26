#!/bin/bash
set -euo pipefail
# shellcheck source=base-test.sh
source "$(dirname -- "${BASH_SOURCE[0]}")/base-test.sh"
root=$ROOT
t=$(mktemp -d); trap 'rm -rf "$t"' EXIT

mkdir -p "$t/bin" "$t/iio/iio:device0" "$t/dcp" "$t/etc"
printf 'apple,j604\0apple,t8132\0apple,arm-platform\0' >"$t/compatible"
printf '#!/bin/bash\nexit 0\n' >"$t/bin/omarchy-hw-apple-silicon"; chmod +x "$t/bin/omarchy-hw-apple-silicon"
id="4294967296 0 0 0 4294967296 0 0 0 4294967296"
echo "$id" >"$t/dcp/panel_adaptation"
echo enabled >"$t/eDP-1-enabled"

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

wait_grep() { # file pattern [count] [iters]
  local file=$1 pat=$2 want_n=${3:-1} iters=${4:-100} got=0
  for _ in $(seq 1 "$iters"); do
    got=$(grep -c -E "$pat" "$file" 2>/dev/null || true)
    (( got >= want_n )) && return 0
    /usr/bin/sleep 0.05
  done
  return 1
}

# Warm room (3000 K): white moves 0.2 of the way along CIE xy with off-diagonal von Kries terms.
want="0.90672 0.08312 0.01015 -0.00737 0.84637 -0.00102 -0.00327 -0.02199 0.74088"
run 150 3000
w=$(diff9 "$want"); awk -v w="$w" 'BEGIN { exit !(w <= 0.0002) }' || fail "3000 K room matrix: $w off"
read -r x y <"$t/white"; awk -v x="$x" -v y="$y" 'BEGIN { exit !(x > 0.337 && x < 0.338 && y > 0.343 && y < 0.345) }' ||
  fail "white for a 3000 K room: $x $y"
awk -v a="$(m)" 'BEGIN { split(a, x, " "); exit !(x[2] / 4294967296 > 0.05) }' || fail "no off-diagonal term: $(m)"

# The ramp: one matrix per frame over 1.93 s along the eased curve; ramp rejects bad args.
read -r rx ry <"$t/white"
PATH="$t/bin:$PATH" OMARCHY_MAC_TRUETONE_DIR="$root/share/omarchy-mac/truetone" OMARCHY_MAC_DT_COMPATIBLE="$t/compatible" \
  bash "$root/bin/omarchy-mac-truetone" ramp 0.3127 0.3290 "$rx" "$ry" >"$t/frames"
n=$(grep -c . "$t/frames"); (( n == 116 )) || fail "ramp frames: $n (1.93 s at 60 Hz = 116)"
awk -v f="$(sed -n 30p "$t/frames")" -v e="$(tail -1 "$t/frames")" 'BEGIN { split(f, a, " "); split(e, b, " ");
  left = 1 - (a[1] - 4294967296) / (b[1] - 4294967296); exit !(left > 0.57 && left < 0.60) }' ||
  fail "ramp shape at 0.5 s: $(sed -n 30p "$t/frames" | cut -d" " -f1)"
! PATH="$t/bin:$PATH" OMARCHY_MAC_TRUETONE_DIR="$root/share/omarchy-mac/truetone" OMARCHY_MAC_DT_COMPATIBLE="$t/compatible" \
  bash "$root/bin/omarchy-mac-truetone" ramp 0.3127 0.3290 2>/dev/null || fail "ramp accepted missing args"
! PATH="$t/bin:$PATH" OMARCHY_MAC_TRUETONE_DIR="$root/share/omarchy-mac/truetone" OMARCHY_MAC_DT_COMPATIBLE="$t/compatible" \
  bash "$root/bin/omarchy-mac-truetone" ramp 0.0 0.0 "$rx" "$ry" 2>/dev/null || fail "ramp accepted zero xy"

# Deadband, dark hold, and daylight return.
cp "$t/dcp/panel_adaptation" "$t/before"
run 150 3010
cmp -s "$t/before" "$t/dcp/panel_adaptation" || fail "a 10 K wobble moved the white"
run 1 6500; cmp -s "$t/before" "$t/dcp/panel_adaptation" || fail "a 1 lux reading moved the white"
run 800 6504; w=$(diff9 "1 0 0 0 1 0 0 0 1"); awk -v w="$w" 'BEGIN { exit !(w < 0.01) }' || fail "6500 K room: $w from the panel's white"

# Off restores identity and stays there; on resumes.
run 150 3000; touch "$t/etc/truetone-off"; run 150 3000
[[ $(m) == "$id" ]] || fail "off did not give the panel its white back: $(m)"
run 150 2700; [[ $(m) == "$id" ]] || fail "off moved with the room: $(m)"
rm "$t/etc/truetone-off"; run 150 3000
w=$(diff9 "$want"); awk -v w="$w" 'BEGIN { exit !(w <= 0.0002) }' || fail "on did not resume: $w"

# Off inside DEADBAND_XY (6504 K) still writes identity and resets white_file.
run 800 6504
[[ $(m) != "$id" ]] || fail "6504 K test setup unexpectedly produced identity"
touch "$t/etc/truetone-off"; run 800 6504
[[ $(m) == "$id" ]] || fail "sub-deadband off left non-identity panel_adaptation: $(m)"
[[ $(cat "$t/white") == "0.3127 0.3290" ]] || fail "sub-deadband off did not reset white_file: $(cat "$t/white")"

# Off when white_file is at reference or empty/corrupt while panel_adaptation is non-identity.
echo "4000000000 0 0 0 4000000000 0 0 0 4000000000" >"$t/dcp/panel_adaptation"
echo "0.3127 0.3290" >"$t/white"
run 150 3000
[[ $(m) == "$id" ]] || fail "off with reference white_file left stale non-identity panel_adaptation: $(m)"
[[ $(cat "$t/white") == "0.3127 0.3290" ]] || fail "off with stale panel_adaptation broke white_file: $(cat "$t/white")"

echo "4000000000 0 0 0 4000000000 0 0 0 4000000000" >"$t/dcp/panel_adaptation"
: >"$t/white"
run 150 3000
[[ $(m) == "$id" ]] || fail "off with empty white_file did not restore identity: $(m)"
[[ $(cat "$t/white") == "0.3127 0.3290" ]] || fail "off with empty white_file did not repair white_file: $(cat "$t/white")"

echo "4000000000 0 0 0 4000000000 0 0 0 4000000000" >"$t/dcp/panel_adaptation"
echo "0.0 bad" >"$t/white"
rm -f "$t/etc/truetone-off"
run 150 3000
w=$(diff9 "$want"); awk -v w="$w" 'BEGIN { exit !(w <= 0.0002) }' || fail "corrupt white_file wedged warm ramp: $w"

# on/off propagate write/sudo failures as non-zero.
mkdir -p "$t/failbin"
printf '#!/bin/bash\nexit 1\n' >"$t/failbin/sudo"; chmod +x "$t/failbin/sudo"
if (( EUID != 0 )); then
  ! PATH="$t/failbin:$t/bin:$PATH" OMARCHY_MAC_TRUETONE_OFF="$t/etc/truetone-off" \
    bash "$root/bin/omarchy-mac-truetone" off >/dev/null 2>&1 || fail "off exited 0 on sudo failure"
  ! PATH="$t/failbin:$t/bin:$PATH" OMARCHY_MAC_TRUETONE_OFF="$t/etc/truetone-off" \
    bash "$root/bin/omarchy-mac-truetone" on >/dev/null 2>&1 || fail "on exited 0 on sudo failure"
else
  touch "$t/file-blocker"
  ! PATH="$t/bin:$PATH" OMARCHY_MAC_TRUETONE_OFF="$t/file-blocker/off" \
    bash "$root/bin/omarchy-mac-truetone" off >/dev/null 2>&1 || fail "off exited 0 when install failed"
  mkdir -p "$t/dir-blocker"
  ! PATH="$t/bin:$PATH" OMARCHY_MAC_TRUETONE_OFF="$t/dir-blocker" \
    bash "$root/bin/omarchy-mac-truetone" on >/dev/null 2>&1 || fail "on exited 0 when rm failed"
fi

# status queries systemctl on PATH and distinguishes active, enabled (inactive), masked, off, and unsupported.
cat >"$t/bin/systemctl" <<'STUB'
#!/bin/bash
case ${1:-} in
  is-active) [[ ${STUB_SYSTEMCTL_STATE:-active} == active ]] ;;
  is-enabled)
    printf '%s\n' "${STUB_SYSTEMCTL_ENABLED:-enabled}"
    [[ ${STUB_SYSTEMCTL_ENABLED:-enabled} == enabled ]]
    ;;
  *) exit 0 ;;
esac
STUB
chmod +x "$t/bin/systemctl"
out_s=$(STUB_SYSTEMCTL_STATE=active STUB_SYSTEMCTL_ENABLED=enabled run 150 3000 status)
[[ $out_s == "True Tone: active, white x y "* ]] || fail "status active mismatch: $out_s"
out_s=$(STUB_SYSTEMCTL_STATE=inactive STUB_SYSTEMCTL_ENABLED=enabled run 150 3000 status)
[[ $out_s == "True Tone: enabled (service inactive), white x y "* ]] || fail "status inactive mismatch: $out_s"
out_s=$(STUB_SYSTEMCTL_STATE=inactive STUB_SYSTEMCTL_ENABLED=masked run 150 3000 status)
[[ $out_s == "True Tone: masked, white x y "* ]] || fail "status masked mismatch: $out_s"
touch "$t/etc/truetone-off"
out_s=$(STUB_SYSTEMCTL_STATE=active STUB_SYSTEMCTL_ENABLED=enabled run 150 3000 status)
[[ $out_s == "True Tone: off, white x y "* ]] || fail "status off mismatch: $out_s"
rm -f "$t/etc/truetone-off"
printf 'apple,j313\0' >"$t/compatible"
out_s=$(STUB_SYSTEMCTL_STATE=active STUB_SYSTEMCTL_ENABLED=enabled run 150 3000 status)
[[ $out_s == "True Tone: unsupported"* ]] || fail "status unsupported mismatch: $out_s"
printf 'apple,j604\0apple,t8132\0apple,arm-platform\0' >"$t/compatible"

# Internal DCP selection: skip external dcpext (286e00000.dcp) even when it sorts first.
mkdir -p "$t/multi-dcp/286e00000.dcp/of_node" "$t/multi-dcp/30ae00000.dcp/of_node"
printf 'apple,t8132-dcpext\0apple,dcpext\0' >"$t/multi-dcp/286e00000.dcp/of_node/compatible"
printf 'apple,t8132-dcp\0apple,dcp\0' >"$t/multi-dcp/30ae00000.dcp/of_node/compatible"
echo "$id" >"$t/multi-dcp/286e00000.dcp/panel_adaptation"
echo "$id" >"$t/multi-dcp/30ae00000.dcp/panel_adaptation"
rm -f "$t/white"
PATH="$t/bin:$PATH" OMARCHY_MAC_TRUETONE_ONCE=1 OMARCHY_MAC_TRUETONE_FRAME_SLEEP=0 \
  OMARCHY_MAC_TRUETONE_DIR="$root/share/omarchy-mac/truetone" OMARCHY_MAC_IIO_ROOT="$t/iio" \
  OMARCHY_MAC_DT_COMPATIBLE="$t/compatible" OMARCHY_MAC_PANEL_ADAPTATION="$t/multi-dcp/*/panel_adaptation" \
  OMARCHY_MAC_TRUETONE_OFF="$t/etc/truetone-off" OMARCHY_MAC_TRUETONE_WHITE="$t/white" \
  OMARCHY_MAC_PANEL_CONNECTOR="$t/eDP-1-enabled" \
  bash "$root/bin/omarchy-mac-truetone"
[[ $(<"$t/multi-dcp/286e00000.dcp/panel_adaptation") == "$id" ]] || fail "wrote to external dcpext@286e00000"
[[ $(<"$t/multi-dcp/30ae00000.dcp/panel_adaptation") != "$id" ]] || fail "did not write to internal dcp@30ae00000"

# External-only DCP with panel_adaptation must not be written.
rm -f "$t/multi-dcp/30ae00000.dcp/panel_adaptation"
PATH="$t/bin:$PATH" OMARCHY_MAC_TRUETONE_ONCE=1 OMARCHY_MAC_TRUETONE_FRAME_SLEEP=0 \
  OMARCHY_MAC_TRUETONE_DIR="$root/share/omarchy-mac/truetone" OMARCHY_MAC_IIO_ROOT="$t/iio" \
  OMARCHY_MAC_DT_COMPATIBLE="$t/compatible" OMARCHY_MAC_PANEL_ADAPTATION="$t/multi-dcp/*/panel_adaptation" \
  OMARCHY_MAC_TRUETONE_OFF="$t/etc/truetone-off" OMARCHY_MAC_TRUETONE_WHITE="$t/white" \
  OMARCHY_MAC_PANEL_CONNECTOR="$t/eDP-1-enabled" \
  bash "$root/bin/omarchy-mac-truetone"
[[ $(<"$t/multi-dcp/286e00000.dcp/panel_adaptation") == "$id" ]] || fail "wrote to external-only dcpext"

# Panel off (disabled or missing connector fails closed): nothing is written.
echo "$id" >"$t/dcp/panel_adaptation"; rm -f "$t/white"; echo disabled >"$t/eDP-1-enabled"
run 150 3000; [[ $(m) == "$id" ]] || fail "wrote while the panel was off: $(m)"
rm -f "$t/eDP-1-enabled"
run 150 3000; [[ $(m) == "$id" ]] || fail "wrote when eDP connector was missing: $(m)"
echo enabled >"$t/eDP-1-enabled"; run 150 3000
w=$(diff9 "$want"); awk -v w="$w" 'BEGIN { exit !(w <= 0.0002) }' || fail "lit again did not move: $w"

# Night light is not touched: the script never calls hyprsunset/hyprctl.
! grep -q -E 'hyprctl|hyprsunset' "$root/bin/omarchy-mac-truetone" || fail "True Tone still drives hyprsunset"

# Spy wrappers for zero-fork checks.
mkdir -p "$t/ttfast" "$t/spybin"
sed 's/^POLL_SECONDS=.*/POLL_SECONDS=0.1/' "$root/share/omarchy-mac/truetone/apple,j604.conf" >"$t/ttfast/apple,j604.conf"
for cmd in awk sleep; do
  printf '#!/bin/bash\necho %s >>"%s/tt-steady-execs"\nexec /usr/bin/%s "$@"\n' "$cmd" "$t" "$cmd" >"$t/spybin/$cmd"
  chmod +x "$t/spybin/$cmd"
done

# Bounded startup wait: late sensor and panel_adaptation probe after startup are picked up.
mkdir -p "$t/late-iio" "$t/late-dcp"
: >"$t/tt-late-xtrace"
exec 9>"$t/tt-late-xtrace"
PATH="$t/spybin:$t/bin:$PATH" BASH_XTRACEFD=9 OMARCHY_MAC_TRUETONE_ONCE=1 \
  OMARCHY_MAC_TRUETONE_FRAME_SLEEP=0 OMARCHY_MAC_TRUETONE_WAIT_SECONDS=5 OMARCHY_MAC_TRUETONE_WAIT_POLL=0.05 \
  OMARCHY_MAC_TRUETONE_DIR="$t/ttfast" OMARCHY_MAC_IIO_ROOT="$t/late-iio" \
  OMARCHY_MAC_DT_COMPATIBLE="$t/compatible" OMARCHY_MAC_PANEL_ADAPTATION="$t/late-dcp/panel_adaptation" \
  OMARCHY_MAC_TRUETONE_OFF="$t/etc/truetone-off" OMARCHY_MAC_TRUETONE_WHITE="$t/late-white" \
  OMARCHY_MAC_PANEL_CONNECTOR="$t/eDP-1-enabled" \
  bash -x "$root/bin/omarchy-mac-truetone" &
lpid=$!
wait_grep "$t/tt-late-xtrace" 'read -r -t 0\.05' 1 80 || { kill "$lpid" 2>/dev/null || true; fail "late probe did not wait"; }
mkdir -p "$t/late-iio/iio:device0"
echo 150 >"$t/late-iio/iio:device0/in_illuminance_input"
echo 3000 >"$t/late-iio/iio:device0/in_colortemp_input"
echo "$id" >"$t/late-dcp/panel_adaptation"
wait "$lpid" || fail "late-probe daemon exited non-zero"
exec 9>&-
[[ $(<"$t/late-dcp/panel_adaptation") != "$id" ]] || fail "late-probed sensor/dcp did not adapt panel"

# TERM restores identity and white_file so stopping the service never leaves the panel tinted.
echo "$id" >"$t/dcp/panel_adaptation"
rm -f "$t/white" "$t/etc/truetone-off"
echo 150 >"$t/iio/iio:device0/in_illuminance_input"
echo 3000 >"$t/iio/iio:device0/in_colortemp_input"
: >"$t/tt-term-xtrace"
exec 9>"$t/tt-term-xtrace"
PATH="$t/bin:$PATH" BASH_XTRACEFD=9 OMARCHY_MAC_TRUETONE_FRAME_SLEEP=0 \
  OMARCHY_MAC_TRUETONE_DIR="$t/ttfast" OMARCHY_MAC_IIO_ROOT="$t/iio" \
  OMARCHY_MAC_DT_COMPATIBLE="$t/compatible" OMARCHY_MAC_PANEL_ADAPTATION="$t/dcp/panel_adaptation" \
  OMARCHY_MAC_TRUETONE_OFF="$t/etc/truetone-off" OMARCHY_MAC_TRUETONE_WHITE="$t/white" \
  OMARCHY_MAC_PANEL_CONNECTOR="$t/eDP-1-enabled" \
  bash -x "$root/bin/omarchy-mac-truetone" &
spid=$!
wait_grep "$t/tt-term-xtrace" 'last_room=3000$' 1 80 || { kill "$spid" 2>/dev/null || true; fail "TERM test did not settle warm"; }
[[ $(m) != "$id" ]] || { kill "$spid" 2>/dev/null || true; fail "TERM test did not tint panel"; }
kill -TERM "$spid"
wait "$spid" || fail "TERM handler exited non-zero"
exec 9>&-
[[ $(m) == "$id" ]] || fail "TERM did not restore identity: $(m)"
[[ $(cat "$t/white") == "0.3127 0.3290" ]] || fail "TERM did not reset white_file: $(cat "$t/white")"

# reset subcommand (ExecStopPost) restores identity after SIGKILL.
run 150 3000
[[ $(m) != "$id" ]] || fail "reset test setup did not tint panel"
run 150 3000 reset
[[ $(m) == "$id" ]] || fail "reset subcommand did not restore identity: $(m)"
[[ $(cat "$t/white") == "0.3127 0.3290" ]] || fail "reset subcommand did not reset white_file: $(cat "$t/white")"

# Failed identity write on stop/reset drops white_file so a restart in a ~6500 K room corrects the warm matrix.
if (( EUID != 0 )); then
  echo "$id" >"$t/dcp/panel_adaptation"
  rm -f "$t/white" "$t/etc/truetone-off"
  echo 150 >"$t/iio/iio:device0/in_illuminance_input"
  echo 3000 >"$t/iio/iio:device0/in_colortemp_input"
  : >"$t/tt-failreset-xtrace"
  exec 9>"$t/tt-failreset-xtrace"
  PATH="$t/bin:$PATH" BASH_XTRACEFD=9 OMARCHY_MAC_TRUETONE_FRAME_SLEEP=0 \
    OMARCHY_MAC_TRUETONE_DIR="$t/ttfast" OMARCHY_MAC_IIO_ROOT="$t/iio" \
    OMARCHY_MAC_DT_COMPATIBLE="$t/compatible" OMARCHY_MAC_PANEL_ADAPTATION="$t/dcp/panel_adaptation" \
    OMARCHY_MAC_TRUETONE_OFF="$t/etc/truetone-off" OMARCHY_MAC_TRUETONE_WHITE="$t/white" \
    OMARCHY_MAC_PANEL_CONNECTOR="$t/eDP-1-enabled" \
    bash -x "$root/bin/omarchy-mac-truetone" &
  spid=$!
  wait_grep "$t/tt-failreset-xtrace" 'last_room=3000$' 1 80 || { kill "$spid" 2>/dev/null || true; fail "failed-reset test did not settle warm"; }
  warm_fail_mat=$(m)
  warm_fail_white=$(cat "$t/white")
  chmod 0444 "$t/dcp/panel_adaptation"
  kill -TERM "$spid"
  wait "$spid" || { chmod 0644 "$t/dcp/panel_adaptation"; fail "TERM handler exited non-zero on write failure"; }
  exec 9>&-
  [[ $(m) == "$warm_fail_mat" ]] || { chmod 0644 "$t/dcp/panel_adaptation"; fail "read-only panel_adaptation unexpectedly changed"; }
  [[ ! -e $t/white ]] || { chmod 0644 "$t/dcp/panel_adaptation"; fail "failed TERM identity write still left white_file: $(cat "$t/white")"; }
  echo "$warm_fail_white" >"$t/white"
  run 150 3000 reset
  [[ ! -e $t/white ]] || { chmod 0644 "$t/dcp/panel_adaptation"; fail "failed reset identity write still left white_file: $(cat "$t/white")"; }
  chmod 0644 "$t/dcp/panel_adaptation"
  run 800 6504
  w=$(diff9 "1 0 0 0 1 0 0 0 1"); awk -v w="$w" 'BEGIN { exit !(w < 0.01) }' ||
    fail "restart in 6504 K room after failed reset left stale warm matrix: $w"
fi

# Same-room lid reopen (panel disabled -> enabled with existing white_file) rewrites matrix.
echo "$id" >"$t/dcp/panel_adaptation"
rm -f "$t/white" "$t/etc/truetone-off"
echo enabled >"$t/eDP-1-enabled"
run 150 3000
warm_mat=$(m)
warm_white=$(cat "$t/white")
: >"$t/tt-lid-xtrace"
exec 9>"$t/tt-lid-xtrace"
PATH="$t/bin:$PATH" BASH_XTRACEFD=9 OMARCHY_MAC_TRUETONE_FRAME_SLEEP=0 \
  OMARCHY_MAC_TRUETONE_DIR="$t/ttfast" OMARCHY_MAC_IIO_ROOT="$t/iio" \
  OMARCHY_MAC_DT_COMPATIBLE="$t/compatible" OMARCHY_MAC_PANEL_ADAPTATION="$t/dcp/panel_adaptation" \
  OMARCHY_MAC_TRUETONE_OFF="$t/etc/truetone-off" OMARCHY_MAC_TRUETONE_WHITE="$t/white" \
  OMARCHY_MAC_PANEL_CONNECTOR="$t/eDP-1-enabled" \
  bash -x "$root/bin/omarchy-mac-truetone" &
spid=$!
wait_grep "$t/tt-lid-xtrace" 'checked_room=3000$' 1 80 || { kill "$spid" 2>/dev/null || true; fail "same-room lid test did not settle"; }
echo disabled >"$t/eDP-1-enabled"
wait_grep "$t/tt-lid-xtrace" 'panel_was_off=1$' 1 80 || { kill "$spid" 2>/dev/null || true; fail "same-room lid test did not observe panel off"; }
# Simulate power cycle losing panel_adaptation while white_file remains at warm_white.
echo "$id" >"$t/dcp/panel_adaptation"
echo enabled >"$t/eDP-1-enabled"
wait_grep "$t/tt-lid-xtrace" 'did_change=1$' 1 80 || { kill "$spid" 2>/dev/null || true; fail "same-room lid reopen did not rewrite matrix"; }
[[ $(m) == "$warm_mat" ]] || { kill "$spid" 2>/dev/null || true; fail "same-room lid reopen matrix mismatch"; }
kill -TERM "$spid" 2>/dev/null || true
wait "$spid" 2>/dev/null || true
exec 9>&-

# Steady-state zero-fork check (lit jitter + sub-deadband shift + dark room).
echo "$warm_mat" >"$t/dcp/panel_adaptation"
echo "$warm_white" >"$t/white"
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
wait_grep "$t/tt-xtrace" 'checked_room=3000$' 1 80 || { kill "$spid" 2>/dev/null || true; fail "steady check did not settle"; }
: >"$t/tt-steady-execs"
for k in 3010 2992 3008 2995 3004 2998; do
  echo "$k" >"$t/iio/iio:device0/in_colortemp_input"
  wait_grep "$t/tt-xtrace" "room_int=$k$" 1 60 || { kill "$spid" 2>/dev/null || true; fail "jitter did not sample $k"; }
done
tt_awks=$(grep -c '^awk$' "$t/tt-steady-execs" || true)
tt_sleeps=$(grep -c '^sleep$' "$t/tt-steady-execs" || true)
(( tt_awks == 0 && tt_sleeps == 0 )) || { kill "$spid" 2>/dev/null || true; wait "$spid" 2>/dev/null || true; fail "10 K jitter spawned awk=$tt_awks sleep=$tt_sleeps"; }

# Dark room (< MIN_LUX): holds white with 0 awk and 0 sleep forks across multiple ticks.
: >"$t/tt-steady-execs"
dark_before=$(grep -c 'did_change=0$' "$t/tt-xtrace" || true)
echo 1 >"$t/iio/iio:device0/in_illuminance_input"
wait_grep "$t/tt-xtrace" 'did_change=0$' $(( dark_before + 4 )) 80 || { kill "$spid" 2>/dev/null || true; fail "dark room ticks did not run"; }
dark_awks=$(grep -c '^awk$' "$t/tt-steady-execs" || true)
dark_sleeps=$(grep -c '^sleep$' "$t/tt-steady-execs" || true)
(( dark_awks == 0 && dark_sleeps == 0 )) || { kill "$spid" 2>/dev/null || true; wait "$spid" 2>/dev/null || true; fail "dark room spawned awk=$dark_awks sleep=$dark_sleeps"; }
echo 150 >"$t/iio/iio:device0/in_illuminance_input"

# Sub-deadband 30 K shift must not move the panel or reset steady_ticks.
cp "$t/dcp/panel_adaptation" "$t/jitter-before"
echo 3030 >"$t/iio/iio:device0/in_colortemp_input"
wait_grep "$t/tt-xtrace" 'checked_room=3030$' 1 80 || { kill "$spid" 2>/dev/null || true; fail "3030 K shift not observed"; }
cmp -s "$t/jitter-before" "$t/dcp/panel_adaptation" || { kill "$spid" 2>/dev/null || true; wait "$spid" 2>/dev/null || true; fail "sub-deadband 30 K shift moved panel"; }
: >"$t/tt-steady-execs"
for k in 3038 3022 3035; do
  echo "$k" >"$t/iio/iio:device0/in_colortemp_input"
  wait_grep "$t/tt-xtrace" "room_int=$k$" 1 60 || { kill "$spid" 2>/dev/null || true; fail "post-30K jitter did not sample $k"; }
done
tt_awks2=$(grep -c '^awk$' "$t/tt-steady-execs" || true)
tt_sleeps2=$(grep -c '^sleep$' "$t/tt-steady-execs" || true)
kill -TERM "$spid" 2>/dev/null || true
wait "$spid" 2>/dev/null || true
exec 9>&-
(( tt_awks2 == 0 && tt_sleeps2 == 0 )) || fail "post-30K jitter spawned awk=$tt_awks2 sleep=$tt_sleeps2"
tt_ticks=$(grep -c 'did_change=0$' "$t/tt-xtrace" || true)
tt_resets=$(grep -c 'did_change=1$' "$t/tt-xtrace" || true)
(( tt_ticks >= 5 && tt_resets == 0 )) || fail "sub-deadband jitter/drift ticks=$tt_ticks did_change_resets=$tt_resets"

# Slow monotonic +10 K drift accumulates past 15 K and triggers True Tone past the deadband.
echo "$warm_mat" >"$t/dcp/panel_adaptation"
echo "$warm_white" >"$t/white"
echo 150 >"$t/iio/iio:device0/in_illuminance_input"
echo 3000 >"$t/iio/iio:device0/in_colortemp_input"
cp "$t/dcp/panel_adaptation" "$t/drift-before"
: >"$t/tt-drift-xtrace"
exec 9>"$t/tt-drift-xtrace"
PATH="$t/spybin:$t/bin:$PATH" BASH_XTRACEFD=9 OMARCHY_MAC_TRUETONE_FRAME_SLEEP=0 \
  OMARCHY_MAC_TRUETONE_DIR="$t/ttfast" OMARCHY_MAC_IIO_ROOT="$t/iio" \
  OMARCHY_MAC_DT_COMPATIBLE="$t/compatible" OMARCHY_MAC_PANEL_ADAPTATION="$t/dcp/panel_adaptation" \
  OMARCHY_MAC_TRUETONE_OFF="$t/etc/truetone-off" OMARCHY_MAC_TRUETONE_WHITE="$t/white" \
  OMARCHY_MAC_PANEL_CONNECTOR="$t/eDP-1-enabled" \
  bash -x "$root/bin/omarchy-mac-truetone" &
spid=$!
wait_grep "$t/tt-drift-xtrace" 'checked_room=3000$' 1 80 || { kill "$spid" 2>/dev/null || true; fail "drift test did not settle"; }
for k in 3010 3020 3030 3040 3050 3060 3070 3080 3090 3100 3120 3150 3200; do
  echo "$k" >"$t/iio/iio:device0/in_colortemp_input"
  wait_grep "$t/tt-drift-xtrace" "room_int=$k$" 1 60 || { kill "$spid" 2>/dev/null || true; fail "drift test did not sample $k"; }
done
wait_grep "$t/tt-drift-xtrace" 'did_change=1$' 1 80 || { kill "$spid" 2>/dev/null || true; fail "slow monotonic drift did not trigger move"; }
! cmp -s "$t/drift-before" "$t/dcp/panel_adaptation" || { kill "$spid" 2>/dev/null || true; fail "slow monotonic drift past deadband did not move white"; }
kill -TERM "$spid" 2>/dev/null || true
wait "$spid" 2>/dev/null || true
exec 9>&-

# Large K jump with non-zero frame_sleep ramps smoothly with 0 /usr/bin/sleep forks.
echo "$warm_mat" >"$t/dcp/panel_adaptation"
echo "$warm_white" >"$t/white"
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

# Steady-state off zero-fork check: synchronized on xtrace ticks.
echo "$id" >"$t/dcp/panel_adaptation"
echo "0.3127 0.3290" >"$t/white"
echo enabled >"$t/eDP-1-enabled"
touch "$t/etc/truetone-off"
: >"$t/tt-steady-execs"
: >"$t/tt-off-xtrace"
exec 9>"$t/tt-off-xtrace"
PATH="$t/spybin:$t/bin:$PATH" BASH_XTRACEFD=9 OMARCHY_MAC_TRUETONE_FRAME_SLEEP=0 \
  OMARCHY_MAC_TRUETONE_DIR="$t/ttfast" OMARCHY_MAC_IIO_ROOT="$t/iio" \
  OMARCHY_MAC_DT_COMPATIBLE="$t/compatible" OMARCHY_MAC_PANEL_ADAPTATION="$t/dcp/panel_adaptation" \
  OMARCHY_MAC_TRUETONE_OFF="$t/etc/truetone-off" OMARCHY_MAC_TRUETONE_WHITE="$t/white" \
  OMARCHY_MAC_PANEL_CONNECTOR="$t/eDP-1-enabled" \
  bash -x "$root/bin/omarchy-mac-truetone" &
spid=$!
wait_grep "$t/tt-off-xtrace" 'was_off=1$' 4 80 || { kill "$spid" 2>/dev/null || true; fail "steady-state off ticks did not run"; }
kill -TERM "$spid" 2>/dev/null || true
wait "$spid" 2>/dev/null || true
exec 9>&-
off_awks=$(grep -c '^awk$' "$t/tt-steady-execs" || true)
off_sleeps=$(grep -c '^sleep$' "$t/tt-steady-execs" || true)
rm -f "$t/etc/truetone-off"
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
: >"$t/tt-int-xtrace"
exec 9>"$t/tt-int-xtrace"
PATH="$t/bin:$PATH" BASH_XTRACEFD=9 OMARCHY_MAC_TRUETONE_FRAME_SLEEP=0.02 \
  OMARCHY_MAC_TRUETONE_DIR="$t/ttfast" OMARCHY_MAC_IIO_ROOT="$t/iio" \
  OMARCHY_MAC_DT_COMPATIBLE="$t/compatible" OMARCHY_MAC_PANEL_ADAPTATION="$t/dcp/panel_adaptation" \
  OMARCHY_MAC_TRUETONE_OFF="$t/etc/truetone-off" OMARCHY_MAC_TRUETONE_WHITE="$t/white" \
  OMARCHY_MAC_PANEL_CONNECTOR="$t/eDP-1-enabled" \
  bash -x "$root/bin/omarchy-mac-truetone" &
spid=$!
wait_grep "$t/tt-int-xtrace" 'checked_room=3000$' 1 80 || { kill "$spid" 2>/dev/null || true; fail "interrupted ramp did not settle"; }
touch "$t/etc/truetone-off"
for _ in $(seq 1 400); do
  cur=$(<"$t/dcp/panel_adaptation")
  [[ -n $cur && $cur != "$warm_mat" ]] && break
  /usr/bin/sleep 0.005
done
echo disabled >"$t/eDP-1-enabled"
wait_grep "$t/tt-int-xtrace" 'panel_was_off=1$' 1 80 || { kill "$spid" 2>/dev/null || true; fail "interrupted ramp did not observe panel off"; }
mid_mat=$(m)
mid_white=$(cat "$t/white")
if [[ $mid_mat == "$warm_mat" || $mid_mat == "$id" ]]; then
  kill "$spid" 2>/dev/null || true; wait "$spid" 2>/dev/null || true; exec 9>&-
  fail "ramp was not interrupted mid-way: $mid_mat"
fi
if [[ $mid_white == "$warm_white" || $mid_white == "0.3127 0.3290" ]]; then
  kill "$spid" 2>/dev/null || true; wait "$spid" 2>/dev/null || true; exec 9>&-
  fail "interrupted ramp left stale white_file: $mid_white (expected intermediate)"
fi
rm -f "$t/etc/truetone-off"
echo enabled >"$t/eDP-1-enabled"
wait_grep "$t/tt-int-xtrace" 'did_change=1$' 1 120 || { kill "$spid" 2>/dev/null || true; fail "interrupted ramp did not recover"; }
w=$(diff9 "$want"); awk -v w="$w" 'BEGIN { exit !(w <= 0.0002) }' || {
  kill "$spid" 2>/dev/null || true; wait "$spid" 2>/dev/null || true; exec 9>&-
  fail "interrupted ramp did not recover warm matrix in same room: $w"
}
[[ $(cat "$t/white") == "$warm_white" ]] || {
  kill "$spid" 2>/dev/null || true; wait "$spid" 2>/dev/null || true; exec 9>&-
  fail "interrupted ramp did not restore warm white_file: $(cat "$t/white")"
}
kill -TERM "$spid" 2>/dev/null || true
wait "$spid" 2>/dev/null || true
exec 9>&-

# Slow-poll off/on responsiveness: synchronized on xtrace sleep_s=5 markers.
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
wait_grep "$t/tt-p2-xtrace" 'sleep_s=5$' 1 80 || {
  kill "$spid" 2>/dev/null || true; wait "$spid" 2>/dev/null || true; exec 9>&-
  fail "daemon did not enter steady_poll=5 slow-poll backoff"
}
wait_grep "$t/tt-p2-xtrace" 'nap_wait 5 0$' 1 40 || {
  kill "$spid" 2>/dev/null || true; wait "$spid" 2>/dev/null || true; exec 9>&-
  fail "daemon did not enter nap_wait 5 0"
}
: >"$t/tt-steady-execs"
touch "$t/etc/truetone-off"
wait_grep "$t/tt-p2-xtrace" 'did_change=1$' 1 36 || {
  kill "$spid" 2>/dev/null || true; wait "$spid" 2>/dev/null || true; exec 9>&-
  fail "truetone-off during steady_poll=5 took > 1.8 s to restore identity: $(m)"
}
[[ $(m) == "$id" ]] || {
  kill "$spid" 2>/dev/null || true; wait "$spid" 2>/dev/null || true; exec 9>&-
  fail "truetone-off did not restore identity: $(m)"
}
[[ $(cat "$t/white") == "0.3127 0.3290" ]] || {
  kill "$spid" 2>/dev/null || true; wait "$spid" 2>/dev/null || true; exec 9>&-
  fail "truetone-off during steady_poll=5 did not reset white_file: $(cat "$t/white")"
}
wait_grep "$t/tt-p2-xtrace" 'nap_wait 5 1$' 1 80 || {
  kill "$spid" 2>/dev/null || true; wait "$spid" 2>/dev/null || true; exec 9>&-
  fail "off steady-state did not re-enter nap_wait 5 1"
}
rm -f "$t/etc/truetone-off"
wait_grep "$t/tt-p2-xtrace" 'did_change=1$' 2 36 || {
  kill "$spid" 2>/dev/null || true; wait "$spid" 2>/dev/null || true; exec 9>&-
  fail "truetone-on during steady_poll=5 took > 1.8 s to resume"
}
p2_sleeps=$(grep -c '^sleep$' "$t/tt-steady-execs" || true)
w=$(diff9 "$want")
kill -TERM "$spid" 2>/dev/null || true
wait "$spid" 2>/dev/null || true
exec 9>&-
rm -f "$t/etc/truetone-off"
awk -v w="$w" 'BEGIN { exit !(w <= 0.0002) }' || fail "truetone-on during steady_poll=5 target: $w"
(( p2_sleeps == 0 )) || fail "slow-poll off/on spawned sleep=$p2_sleeps"

# No table or no panel_adaptation: nothing happens.
echo "$id" >"$t/dcp/panel_adaptation"
printf 'apple,j313\0' >"$t/compatible"; run 150 3000; [[ $(m) == "$id" ]] || fail "no table: $(m)"
printf 'apple,j604\0' >"$t/compatible"; mv "$t/dcp/panel_adaptation" "$t/dcp/gone"; run 150 3000
[[ ! -e $t/dcp/panel_adaptation ]] || fail "wrote without panel_adaptation"

# Stage the package and verify the systemd unit with systemd-analyze --root.
stage=$t/stage
"$root/install" "$stage"
[[ -f $stage/usr/share/libalpm/hooks/92-omarchy-mac-truetone-remove.hook ]] ||
  fail "remove hook not staged"
# Exercise the remove hook's Exec line under chroot, unbooted, and booted environments.
hook_exec=$(sed -n 's/^Exec = //p' "$stage/usr/share/libalpm/hooks/92-omarchy-mac-truetone-remove.hook")
[[ -n $hook_exec ]] || fail "remove hook missing Exec line"
mkdir -p "$t/hookbin"
printf '#!/bin/bash\nexit "${STUB_CHROOT:-1}"\n' >"$t/hookbin/systemd-detect-virt"
printf '#!/bin/bash\nexit "${STUB_BOOTED:-0}"\n' >"$t/hookbin/systemd-notify"
printf '#!/bin/bash\nprintf "%%s\\n" "$*" >>"%s/hook-systemctl.log"\n' "$t" >"$t/hookbin/systemctl"
chmod +x "$t/hookbin/systemd-detect-virt" "$t/hookbin/systemd-notify" "$t/hookbin/systemctl"
: >"$t/hook-systemctl.log"
PATH="$t/hookbin:$PATH" STUB_CHROOT=0 STUB_BOOTED=0 bash -c "$hook_exec" || fail "remove hook failed in chroot"
[[ ! -s $t/hook-systemctl.log ]] || fail "remove hook ran systemctl inside chroot"
PATH="$t/hookbin:$PATH" STUB_CHROOT=1 STUB_BOOTED=1 bash -c "$hook_exec" || fail "remove hook failed in unbooted root"
[[ ! -s $t/hook-systemctl.log ]] || fail "remove hook ran systemctl in unbooted root"
PATH="$t/hookbin:$PATH" STUB_CHROOT=1 STUB_BOOTED=0 bash -c "$hook_exec" || fail "remove hook failed in booted root"
grep -Fq 'stop omarchy-mac-truetone.service' "$t/hook-systemctl.log" ||
  fail "remove hook did not stop service on booted root: $(cat "$t/hook-systemctl.log")"
if command -v systemd-analyze >/dev/null; then
  stub_systemd_boot_targets "$stage"
  mkdir -p "$stage/usr/bin"
  printf '#!/bin/sh\nexit 0\n' >"$stage/usr/bin/omarchy-hw-apple-silicon"
  chmod +x "$stage/usr/bin/omarchy-hw-apple-silicon"
  systemd-analyze --root="$stage" verify --man=no /usr/lib/systemd/system/omarchy-mac-truetone.service 2>"$t/verify" ||
    fail "systemd rejected omarchy-mac-truetone.service" "$(cat "$t/verify")"
  [[ ! -s $t/verify ]] || fail "systemd warnings on omarchy-mac-truetone.service" "$(cat "$t/verify")"
fi

pass "truetone"
