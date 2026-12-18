#!/bin/bash
set -euo pipefail
source "$(dirname "$0")/base-test.sh"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
"$ROOT/install" "$work/root"
dropin="$work/root/usr/lib/systemd/system/sddm.service.d/10-omarchy-mac-wait-for-display.conf"
wait="$work/root/usr/lib/omarchy-mac/wait-for-display"
grep -qx 'ExecStartPre=-/usr/lib/omarchy-mac/wait-for-display' "$dropin" || fail 'greeter waits through a non-fatal hook'
# greetd shows the login screen since omacom/omarchy#20404 and waits the same way.
cmp -s "$dropin" "${dropin/sddm.service.d/greetd.service.d}" || fail 'greetd waits for the display as SDDM does'
[[ -x $wait ]] || fail 'greeter wait helper is staged'
pass 'greeter drop-in and helper are staged'

(( EUID != 0 )) || { pass 'fixture roots are ignored as root; behaviour cases skipped'; exit 0; }

mkdir -p "$work/bin"
cat >"$work/bin/omarchy-hw-apple-silicon" <<'STUB'
#!/bin/bash
[[ ${APPLE:-1} == "1" ]]
STUB
chmod +x "$work/bin/omarchy-hw-apple-silicon"
export PATH="$work/bin:$PATH" OMARCHY_PROC_ROOT="$work/proc" OMARCHY_DEV_ROOT="$work/dev"
node="$work/proc/device-tree/soc/display-subsystem"
card="$work/dev/dri/by-path/platform-soc:display-subsystem-card"
mkdir -p "$node" "${card%/*}"

APPLE=0 timeout 2 "$wait" || fail 'other platforms start the greeter at once'
rmdir "$node"
timeout 2 "$wait" || fail 'a Mac without the display controller starts the greeter at once'
mkdir -p "$node"
touch "$card"
timeout 2 "$wait" || fail 'a ready display controller starts the greeter at once'
pass 'no wait off Apple Silicon, without the controller, or once its card exists'

rm "$card"
"$wait" &
waiter=$!
sleep 0.5
kill -0 "$waiter" 2>/dev/null || fail 'greeter waits for the display controller card'
touch "$card"
for _ in {1..40}; do
  kill -0 "$waiter" 2>/dev/null || break
  sleep 0.05
done
if kill -0 "$waiter" 2>/dev/null; then
  kill "$waiter"
  fail 'greeter starts as soon as the display controller card appears'
fi
wait "$waiter" || fail 'the wait never fails the greeter'
pass 'greeter waits for the display controller and starts when its card appears'

# M5 (T6050 Pro/Max and T8142 base M5) exposes /proc/device-tree/display-subsystem
# at the root and platform-display-subsystem-card under /dev/dri/by-path/.
rm -rf "$node" "$card"
m5_node="$work/proc/device-tree/display-subsystem"
m5_card="$work/dev/dri/by-path/platform-display-subsystem-card"
compat="$work/proc/device-tree/compatible"
mkdir -p "$m5_node"

printf 'apple,j714s\0apple,t6050\0apple,arm-platform\0' >"$compat"
printf 'disabled\0' >"$m5_node/status"
timeout 2 "$wait" || fail 'disabled root-level display-subsystem on T6050 starts the greeter at once'

printf 'apple,j815\0apple,t8142\0apple,arm-platform\0' >"$compat"
printf 'disabled\0' >"$m5_node/status"
timeout 2 "$wait" || fail 'disabled root-level display-subsystem on T8142 starts the greeter at once'

printf 'okay\0' >"$m5_node/status"
chmod 000 "$m5_node/status"
timeout 2 "$wait" || { chmod 644 "$m5_node/status"; fail 'unreadable display-subsystem status starts the greeter at once'; }
chmod 644 "$m5_node/status"

printf 'apple,j616c\0apple,t6041\0apple,arm-platform\0' >"$compat"
printf 'okay\0' >"$m5_node/status"
timeout 2 "$wait" || fail 'root-level display-subsystem on another SoC starts the greeter at once'
pass 'root-level display-subsystem wait skips disabled/unreadable M5 nodes and non-M5 Macs'

wait_for_m5_card() {
  local label=$1
  touch "$m5_card"
  timeout 2 "$wait" || fail "a ready root-level display controller ($label) starts the greeter at once"

  rm "$m5_card"
  "$wait" &
  waiter=$!
  sleep 0.5
  kill -0 "$waiter" 2>/dev/null || fail "greeter waits for root-level display-subsystem card ($label)"
  touch "$m5_card"
  for _ in {1..40}; do
    kill -0 "$waiter" 2>/dev/null || break
    sleep 0.05
  done
  if kill -0 "$waiter" 2>/dev/null; then
    kill "$waiter"
    fail "greeter starts as soon as root-level display-subsystem card appears ($label)"
  fi
  wait "$waiter" || fail "root-level display-subsystem wait never fails the greeter ($label)"
  rm -f "$m5_card"
}

printf 'apple,j714s\0apple,t6050\0apple,arm-platform\0' >"$compat"
printf 'okay\0' >"$m5_node/status"
wait_for_m5_card 'T6050 J714s'

printf 'apple,j815\0apple,t8142\0apple,arm-platform\0' >"$compat"
rm -f "$m5_node/status"
wait_for_m5_card 'T8142 J815 Air'
pass 'greeter waits for root-level display-subsystem card (T6050 and T8142) and starts when it appears'

stage="$work/root"
user_setup="$stage/usr/bin/omarchy-mac-setup-user"
export HOME="$work/home" XDG_RUNTIME_DIR="$work/no-session"
unset XDG_CONFIG_HOME XDG_STATE_HOME
looknfeel="$HOME/.config/hypr/looknfeel.lua"
marker="$HOME/.local/state/omarchy/mac-cursor-configured"
wants="$HOME/.config/systemd/user/graphical-session.target.wants/omarchy-asahi-mic.service"
software_cursor() {
  if command -v lua >/dev/null; then
    lua - "$looknfeel" <<'LUA'
hl = { config = function(c) software = c.cursor and c.cursor.no_hardware_cursors or software end }
dofile(arg[1])
os.exit(software == true and 0 or 1)
LUA
  else
    grep -q 'no_hardware_cursors = true' "$looknfeel"
  fi
}

"$user_setup" "$stage"
[[ -L $wants ]] || fail 'without a Hyprland config the microphone is still set up'
mkdir -p "${looknfeel%/*}"
printf '%s\n' '-- User look and feel' >"$looknfeel"
"$user_setup" "$stage"
[[ $(<"$looknfeel") == '-- User look and feel' && ! -e $marker ]] ||
  fail "user setup leaves the user's looknfeel.lua alone" "$(cat "$looknfeel")"
software_cursor && fail 'the software cursor is not written into the user file'
pass "user setup writes nothing into the user's looknfeel.lua"
