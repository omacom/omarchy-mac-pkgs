#!/bin/bash
set -euo pipefail
source "$(dirname "$0")/base-test.sh"
unset PLATFORM
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
"$ROOT/install" "$work/stage"
helper=$work/stage/usr/lib/omarchy-mac/idle-suspend
unit=omarchy-mac-idle-suspend.service
units=$work/stage/usr/lib/systemd/user
[[ $(readlink "$units/graphical-session.target.wants/$unit") == "../$unit" ]] || fail 'a vendor link starts the helper at login'
for gate in omarchy-hw-apple-silicon omarchy-battery-present; do
  grep -qxF "ExecCondition=/usr/bin/$gate" "$units/$unit" || fail "the unit gates on $gate"
done
grep -qxF 'ConditionEnvironment=!OMARCHY_TINY=1' "$units/$unit" || fail 'the unit stays off in Tiny'
grep -qxF 'ExecStart=/usr/lib/omarchy-mac/idle-suspend' "$units/$unit" || fail 'the unit runs the helper'
verify_staged_unit "$work/stage" "$unit" /usr/lib/omarchy-mac/idle-suspend omarchy-hw-apple-silicon omarchy-battery-present
pass 'the helper starts with the desktop session, only on a Mac with a battery'

# The stubbed sleep is the clock: each call is one minute, which first applies
# the change a case planned for it, and ends the helper with status 100 when a
# case is over.
state=$work/state
mkdir -p "$work/bin" "$state/toggles" "$work/sys/power/suspend_stats" "$work/sys/class/drm/card1-eDP-1"
export STATE=$state OMARCHY_SYS_ROOT=$work/sys XDG_STATE_HOME=$state/home PATH="$work/bin:$PATH"
stub_apple_predicate "$work/bin"
cat >"$work/bin/omarchy-hw-platform" <<'STUB'
#!/bin/bash
echo "${PLATFORM:-aarch64-apple}"
STUB
cat >"$work/bin/sleep" <<'STUB'
#!/bin/bash
[[ $* == "60" ]] || exit 1
minute=$(($(<"$STATE/minute") + 1))
(( minute <= $(<"$STATE/minutes") )) || exit 100
echo "$minute" >"$STATE/minute"
[[ ! -d $STATE/at-$minute ]] || cp -r "$STATE/at-$minute/." "$STATE/"
STUB
cat >"$work/bin/omarchy-toggle-enabled" <<'STUB'
#!/bin/bash
exit "$(<"$STATE/toggles/$1")"
STUB
cat >"$work/bin/omarchy-hw-external-monitors" <<'STUB'
#!/bin/bash
exit "$(<"$STATE/monitor")"
STUB
cat >"$work/bin/omarchy-notification-wait" <<'STUB'
#!/bin/bash
[[ ! -e $STATE/no-notifications ]]
STUB
cat >"$work/bin/omarchy-notification-send" <<'STUB'
#!/bin/bash
[[ ! -e $STATE/notice-refused ]] || exit 1
echo "$*" >>"$STATE/sent"
STUB
# The queries give the answer a case set, and fail after it where a case says so.
cat >"$work/bin/query" <<'STUB'
#!/bin/bash
case "${0##*/} $*" in
  "omarchy-shell idle status") answer=idle ;;
  "omarchy-shell lock isLocked") answer=locked ;;
  "loginctl show-session auto --property=Active --value") answer=session ;;
  "busctl "*" OnExternalPower BlockInhibited BlockWeakInhibited") answer=logind ;;
  "pactl --format=json list") [[ $LC_ALL == "C" ]] && answer=streams || exit 1 ;;
  *) exit 1 ;;
esac
cat "$STATE/$answer"
exit "$(<"$STATE/$answer-status")"
STUB
for command in omarchy-shell loginctl busctl pactl; do
  ln -s query "$work/bin/$command"
done
cat >"$work/bin/systemctl" <<'STUB'
#!/bin/bash
[[ $* == "--no-ask-password suspend" ]] || exit 1
cat "$STATE/minute" >>"$STATE/suspended"
[[ ! -e $STATE/refused ]]
STUB
chmod +x "$work/bin/"*
ln -s "$state/sleep-count" "$work/sys/power/suspend_stats/success"

filter='{"corked":false,"properties":{"node.name":"effect_output.j314-convolver","node.link-group":"filter-chain-1"}}'
paused='{"corked":true,"properties":{"node.name":"Brave"}}'
running='{"corked":false,"properties":{"node.name":"Brave"}}'

# A Mac left alone on battery, where nothing holds off the suspend.
reset() {
  rm -rf "$state"
  mkdir -p "$state/toggles"
  echo 0 >"$state/sleep-count"
  echo $'b false\ns "shutdown"\ns ""' >"$state/logind"
  echo yes >"$state/session"
  echo '{"enabled":true,"idle":true}' >"$state/idle"
  echo false >"$state/locked"
  echo "{\"sink_inputs\":[$filter,$paused],\"source_outputs\":[$paused]}" >"$state/streams"
  # Exit statuses: 1 is an unset switch, and no monitor.
  echo 1 | tee "$state/toggles/idle-suspend-off" "$state/toggles/suspend-off" >"$state/monitor"
  echo 0 | tee "$state/"{logind,session,idle,locked,streams}-status >/dev/null
}

# change_at <minute> <state file> <value>
change_at() {
  mkdir -p "$state/at-$1/toggles"
  echo "$3" >"$state/at-$1/$2"
}

# expect <minutes> <minutes a suspend was asked for> <description>
expect() {
  local suspended="" status=0
  echo 0 >"$state/minute"
  echo "$1" >"$state/minutes"
  "$helper" >"$work/log" 2>&1 || status=$?
  (( status == 100 )) || fail "$3" "exit status $status: $(<"$work/log")"
  if [[ -e $state/suspended ]]; then
    suspended=$(paste -sd ' ' "$state/suspended")
  fi
  [[ $suspended == "$2" ]] || fail "$3" "suspended at: ${suspended:-never}"
  pass "$3"
}

reset
expect 7 '' 'a Mac that has not been idle for 8 checks stays awake'
reset
expect 9 8 'a Mac left alone on battery suspends at the 8th check'
reset
PLATFORM=x86 "$helper" || fail 'another machine is left to Omarchy'
[[ ! -e $state/sent ]] || fail 'another machine gets no notice'
pass 'another machine is left to Omarchy'
mv "$work/sys/class/drm/card1-eDP-1" "$work/sys/class/drm/card0-Unknown-1"
"$helper" >"$work/log" || fail 'a Mac without its display driver is left alone'
[[ ! -e $state/sent ]] || fail 'a Mac that never suspends by itself gets no notice'
mv "$work/sys/class/drm/card0-Unknown-1" "$work/sys/class/drm/card1-eDP-1"
pass 'a Mac without its display driver, where the display looks like a monitor, is left alone'
reset
touch "$state/refused"
expect 185 '8 24 56 120 184' 'a refused suspend is asked for again after twice as many checks, up to 64'
(( $(grep -c 'The suspend was refused' "$work/log") == 5 )) || fail 'each refusal is logged' "$(<"$work/log")"
reset
touch "$state/refused"
change_at 10 session no
change_at 11 session yes
expect 19 '8 18' 'a reason to stay awake ends the longer wait after a refusal'
reset
change_at 5 sleep-count 1
expect 13 13 'a sleep in between starts the count over'

# Omarchy's default times: idle after 2.5 minutes, active when the lock closes the
# screensaver after 5, and idle again after 7.5.
reset
echo '{"enabled":true,"idle":false}' >"$state/idle"
change_at 3 idle '{"enabled":true,"idle":true}'
change_at 5 idle '{"enabled":true,"idle":false}'
change_at 8 idle '{"enabled":true,"idle":true}'
expect 16 15 'with the default times a Mac suspends 15 minutes after its last input'

# holds_off <state file> <value in the way> <description>: in the way from
# minute 5 to 10, after which the count starts over.
holds_off() {
  reset
  change_at 5 "$1" "$2"
  change_at 10 "$1" "$(<"$state/$1")"
  expect 17 17 "$3"
}
holds_off idle '{"enabled":true,"idle":false}' 'someone using the Mac holds off the suspend'
holds_off idle '{"enabled":false,"idle":true}' 'Stay awake or a video holds off the suspend'
holds_off session no 'someone in a text console holds off the suspend'
holds_off idle '' 'a desktop that does not answer holds off the suspend'
holds_off streams "{\"sink_inputs\":[$running],\"source_outputs\":[]}" 'an app playing sound holds off the suspend'
holds_off streams "{\"sink_inputs\":[],\"source_outputs\":[$running]}" 'an app using the microphone holds off the suspend'
holds_off streams '' 'audio that does not answer holds off the suspend'
holds_off logind $'b true\ns ""\ns ""' 'the charger holds off the suspend'
holds_off logind $'b false\ns "shutdown:sleep"\ns ""' 'a program blocking sleep holds off the suspend'
holds_off logind $'b false\ns "idle"\ns ""' 'a program blocking idle holds off the suspend'
holds_off logind $'b false\ns ""\ns "sleep"' 'a program weakly blocking sleep holds off the suspend'
holds_off logind '' 'logind that does not answer holds off the suspend'
holds_off toggles/idle-suspend-off 0 'the idle-suspend-off toggle holds off the suspend'
holds_off toggles/suspend-off 0 'the suspend-off toggle holds off the suspend'
holds_off toggles/idle-suspend-off 127 'an idle-suspend-off toggle that cannot be read holds off the suspend'
holds_off toggles/suspend-off 127 'a suspend-off toggle that cannot be read holds off the suspend'
for query in logind session idle streams; do
  holds_off "$query-status" 1 "a failed $query query holds off the suspend, whatever it printed"
done

reset
echo 0 >"$state/monitor"
expect 20 '' 'an external monitor holds off the suspend'
reset
change_at 5 monitor 127
change_at 6 monitor 1
expect 30 '' 'a monitor check that fails counts as a monitor'

# The monitor blanks once the lock is up and looks disconnected from then on.
reset
echo 0 >"$state/monitor"
echo '{"enabled":true,"idle":false}' >"$state/idle"
change_at 3 idle '{"enabled":true,"idle":true}'
change_at 5 idle '{"enabled":true,"idle":false}'
change_at 5 locked true
change_at 5 monitor 1
change_at 8 idle '{"enabled":true,"idle":true}'
expect 40 '' 'a monitor that blanks behind the lock still holds off the suspend'

reset
echo 0 >"$state/monitor"
change_at 1 monitor 1
change_at 1 locked true
expect 20 '' 'a monitor that blanks before the first check still holds off the suspend'

# without_monitor <description> <suspended at> [<state file> <value>]: a monitor
# goes away at minute 5, and the idle service reports activity at minute 10, when
# the state file holds the value instead.
without_monitor() {
  reset
  echo 0 >"$state/monitor"
  change_at 5 monitor 1
  change_at 10 idle '{"enabled":true,"idle":false}'
  change_at 11 idle '{"enabled":true,"idle":true}'
  if (( $# > 2 )); then
    change_at 10 "$3" "$4"
    change_at 11 "$3" "$(<"$state/$3")"
  fi
  expect 25 "$2" "$1"
}
without_monitor 'a monitor no longer counts once someone uses the Mac without it' 18
without_monitor 'a monitor still counts while the Mac is idle' '' idle '{"enabled":true,"idle":true}'
without_monitor 'a monitor still counts when Stay awake or a video ends' '' idle '{"enabled":false,"idle":false}'
without_monitor 'a monitor still counts when the lock does not answer' '' locked ''
without_monitor 'a monitor still counts when the lock query fails' '' locked-status 1
without_monitor 'a monitor still counts when the idle query fails' '' idle-status 1

reset
echo 0 >"$state/monitor"
change_at 5 monitor 1
change_at 5 locked true
change_at 5 sleep-count 1
expect 14 13 'a monitor from before a sleep no longer counts'

sent() { cat "$state/sent" 2>/dev/null || true; }
reset
expect 1 '' 'the helper starts for an owner who was not told yet'
[[ $(sent) == *"--sticky"*"Downloads, builds and SSH stop"*"omarchy toggle idle-suspend-off on" ]] ||
  fail 'the owner is told what stops, and how to turn it off' "$(sent)"
expect 1 '' 'the helper starts again at the next login'
(( $(sent | wc -l) == 1 )) || fail 'the owner is told once' "$(sent)"
pass 'the owner is told once what stops, and how to turn it off'
for trouble in no-notifications notice-refused; do
  reset
  touch "$state/$trouble"
  expect 9 8 "a notice that cannot be shown does not stop the helper ($trouble)"
  rm "$state/$trouble" "$state/suspended"
  expect 1 '' "the next login starts the helper ($trouble)"
  (( $(sent | wc -l) == 1 )) || fail 'a notice that was not shown comes at the next login' "$(sent)"
done
reset
touch "$state/home"
expect 9 8 'a notice that cannot be noted does not stop the helper'
[[ -z $(sent) ]] || fail 'a notice that cannot be noted is not shown at every login' "$(sent)"
for toggle in idle-suspend-off suspend-off; do
  reset
  echo 0 >"$state/toggles/$toggle"
  expect 1 '' "the helper starts with $toggle on"
  [[ -z $(sent) ]] || fail "an owner with $toggle on is told nothing" "$(sent)"
done
