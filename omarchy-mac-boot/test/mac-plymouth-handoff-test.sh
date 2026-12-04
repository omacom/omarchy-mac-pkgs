#!/bin/bash

set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/base-test.sh"

# Plymouth hands its last frame to the login screen or the desktop: it is
# deactivated, the compositor adopts the frame, and only then does it quit.
# The DRM reads are stubbed with a list of frames; the rest is the real script.
FILES=$ROOT/files
SCRIPT=$FILES/usr/lib/omarchy/mac-boot/plymouth-handoff
UNIT=$FILES/usr/lib/systemd/system/omarchy-mac-plymouth-handoff.service
QUIT=$FILES/usr/lib/systemd/system/plymouth-quit.service.d/30-mac-plymouth-handoff.conf
WAIT=$FILES/usr/lib/systemd/system/plymouth-quit-wait.service.d/30-mac-plymouth-handoff.conf
require_command python3

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

cat >"$tmp/driver.py" <<'PY'
import importlib.machinery, importlib.util, os, signal, socket, sys

script, work, *argv = sys.argv[1:]
loader = importlib.machinery.SourceFileLoader("plymouth_handoff", script)
handoff = importlib.util.module_from_spec(importlib.util.spec_from_loader(loader.name, loader))
loader.exec_module(handoff)
handoff.PLYMOUTH, handoff.SYSTEMCTL, handoff.LOGINCTL = (f"{work}/bin/{name}" for name in ("plymouth", "systemctl", "loginctl"))
handoff.SYSFS = f"{work}/sys"
handoff.BAR_REST = f"{work}/bar-rest"
handoff.PROGRESS = f"{work}/run/omarchy-splash-progress"
handoff.ADOPT = f"{work}/run/omarchy-splash-hold/adopt"
handoff.TIMEOUT, handoff.INTERVAL = 1, 0.01


def note(line):
    with open(f"{work}/calls", "a") as calls:
        calls.write(line + "\n")


# One line per look at the displays, "card:crtc=fb ...", the last one repeating;
# TERM stops the handoff as systemd would.
with open(f"{work}/frames") as frames_file:
    frames = frames_file.read().splitlines()
looks = 0


def scanout(cards):
    global looks
    line = frames[min(looks, len(frames) - 1)]
    looks += 1
    note(f"look adopt={'yes' if os.path.exists(handoff.ADOPT) else 'no'}")
    if line == "TERM":
        os.kill(os.getpid(), signal.SIGTERM)
        line = frames[looks - 2]
    shown = {}
    for entry in line.split():
        key, fb = entry.split("=")
        card, crtc = key.split(":")
        shown[(f"/dev/dri/{card}", int(crtc))] = int(fb)
    return shown


handoff.scanout = scanout
handoff.open_cards = lambda: {"/dev/dri/card1": -1}

notify = socket.socket(socket.AF_UNIX, socket.SOCK_DGRAM)
if os.path.exists(f"{work}/notify"):
    os.unlink(f"{work}/notify")
notify.bind(f"{work}/notify")
os.environ["NOTIFY_SOCKET"] = f"{work}/notify"
send_ready = handoff.notify_ready


def notify_ready():
    send_ready()
    notify.settimeout(1)
    note(notify.recv(64).decode())


handoff.notify_ready = notify_ready
sys.exit(handoff.main(argv))
PY

# A Mac at the handoff: Plymouth up with its frame (58) on the panel's CRTC 39,
# greetd queued, the disk unlocked, and the theme resting its bar at 0.65.
new_boot() {
  work=$tmp/boot
  rm -rf "$work"
  mkdir -p "$work/bin" "$work/run" "$work/units" "$work/sys/block/dm-0/dm"
  echo CRYPT-LUKS2-0123456789abcdef-root >"$work/sys/block/dm-0/dm/uuid"
  echo 0.65 >"$work/bar-rest"
  : >"$work/plymouth-running"
  printf 'Job=\nActiveState=inactive\n' >"$work/units/default"
  printf 'Job=\nActiveState=inactive\n' >"$work/units/omarchy-mac-plymouth-handoff.service"
  printf 'Job=104\nActiveState=inactive\n' >"$work/units/display-manager.service"
  printf '%s\n' 'card1:39=58' 'card1:39=58' 'card1:39=58' 'card1:39=71' >"$work/frames"
  cat >"$work/bin/plymouth" <<STUB
#!/bin/bash
echo "plymouth \$*" >>"$work/calls"
case \$1 in
  --ping) [[ -e "$work/plymouth-running" ]] ;;
  deactivate) [[ ! -e "$work/deactivate-fails" ]] ;;
  quit) rm -f "$work/plymouth-running" ;;
esac
STUB
  cat >"$work/bin/systemctl" <<STUB
#!/bin/bash
echo "systemctl \$*" >>"$work/calls"
[[ \$1 == show ]] || exit 1
if [[ -f "$work/units/\$2" ]]; then cat "$work/units/\$2"; else cat "$work/units/default"; fi
STUB
  cat >"$work/bin/loginctl" <<STUB
#!/bin/bash
cat "$work/seat" 2>/dev/null
STUB
  chmod +x "$work/bin/"*
}

handoff() {
  python3 -I -B "$tmp/driver.py" "$SCRIPT" "$work" "$@" >"$work/out" 2>&1
}

plymouth_calls() { grep '^plymouth' "$work/calls" | grep -v -e '--ping' | paste -sd ';' -; }
progress() { cat "$work/run/omarchy-splash-progress" 2>/dev/null || echo '(none written)'; }

# ── the handoff ────────────────────────────────────────────────────────────
new_boot
handoff run || fail "the handoff succeeds" "$(cat "$work/out")"
[[ $(plymouth_calls) == 'plymouth deactivate;plymouth quit --retain-splash' ]] ||
  fail "Plymouth is deactivated, then quit keeping its frame once the compositor drew: $(plymouth_calls)" "$(cat "$work/out")"
[[ $(sed -n '/^plymouth deactivate/,$p' "$work/calls" | grep -v '^systemctl' | sed -n 2p) == "look adopt=yes" ]] ||
  fail "the splash's frame is read after the deactivate, with the adopt file in place" "$(cat "$work/calls")"
grep -A1 -m1 '^look' "$work/calls" | grep -Fxq 'READY=1' ||
  fail "systemd hears the handoff is ready once Plymouth let go, so the display manager starts" "$(cat "$work/calls")"
(( $(grep -c '^look adopt=yes' "$work/calls") == 4 )) || fail "it looks until the frame changes, with the adopt file there" "$(cat "$work/calls")"
[[ ! -e $work/run/omarchy-splash-hold/adopt ]] || fail "the adopt file goes once the compositor drew"
[[ $(progress) == 0.65 ]] || fail "the startup cover's bar starts where the theme's rests: $(progress)"
[[ $(stat -c %a "$work/run/omarchy-splash-progress") == 644 ]] || fail "the desktop session can read the bar's value"
grep -Fq 'the compositor drew in' "$work/out" || fail "the journal says the compositor drew" "$(cat "$work/out")"
pass "Plymouth is deactivated, the compositor adopts its frame, and Plymouth quits keeping it"

new_boot
printf '%s\n' 'card1:39=58 card1:41=58' 'card1:39=71 card1:41=58' >"$work/frames"
handoff run || fail "a partial redraw succeeds"
(( $(grep -c '^look' "$work/calls") > 10 )) || fail "a display still showing the splash keeps the handoff waiting" "$(cat "$work/calls")"
[[ $(plymouth_calls) == 'plymouth deactivate;plymouth quit --retain-splash' ]] ||
  fail "once the compositor drew anywhere, the time limit keeps the frame: $(plymouth_calls)"
pass "the handoff waits until every display the splash was on has been redrawn"

# ── the bar's value ────────────────────────────────────────────────────────
for case in plain-dm no-dm bad-value two-lines percent no-theme; do
  new_boot
  case $case in
    plain-dm) echo CRYPT-PLAIN-swap >"$work/sys/block/dm-0/dm/uuid" ;;
    no-dm) rm -r "$work/sys/block/dm-0" ;;
    bad-value) echo 1.5 >"$work/bar-rest" ;;
    two-lines) printf '0.65\n0.70\n' >"$work/bar-rest" ;;
    percent) echo 65 >"$work/bar-rest" ;;
    no-theme) rm "$work/bar-rest" ;;
  esac
  handoff run || fail "the handoff succeeds ($case)"
  case $case in
    plain-dm | no-dm) expected=none ;;
    *) expected='(none written)' ;;
  esac
  [[ $(progress) == "$expected" ]] || fail "the bar's value is $expected ($case): $(progress)"
  [[ $(plymouth_calls) == 'plymouth deactivate;plymouth quit --retain-splash' ]] || fail "the handoff still runs ($case)"
done
pass "the cover gets the theme's rest after a LUKS unlock, none without one, and nothing without a valid value"

# ── fallbacks ──────────────────────────────────────────────────────────────
new_boot
echo 'card1:39=58' >"$work/frames"
handoff run || fail "a compositor that never draws still ends the handoff"
[[ $(plymouth_calls) == 'plymouth deactivate;plymouth quit' ]] || fail "nothing drew: Plymouth quits to the console: $(plymouth_calls)"
[[ ! -e $work/run/omarchy-splash-hold/adopt ]] || fail "the adopt file goes at the time limit"
grep -Fq 'quitting Plymouth to the console' "$work/out" || fail "the journal says why the console came back"

new_boot
echo 'card1:39=58' >"$work/frames"
echo c1 >"$work/seat"
handoff run || fail "a session that kept the frame still ends the handoff"
[[ $(plymouth_calls) == 'plymouth deactivate;plymouth quit --retain-splash' ]] ||
  fail "a session on seat0 keeps the frame rather than getting the console under it: $(plymouth_calls)"

new_boot
: >"$work/deactivate-fails"
handoff run || fail "a Plymouth that won't deactivate is quit"
[[ $(plymouth_calls) == 'plymouth deactivate;plymouth quit' ]] || fail "it is quit as plymouth-quit does: $(plymouth_calls)"
! grep -q '^look' "$work/calls" || fail "nothing waits for a compositor"
[[ ! -e $work/run/omarchy-splash-hold/adopt ]] || fail "no adopt file stays behind"

new_boot
printf '%s\n' 'card1:39=58' 'card1:39=58' 'TERM' >"$work/frames"
handoff run || fail "a stop during the handoff ends it cleanly" "$(cat "$work/out")"
[[ $(plymouth_calls) == 'plymouth deactivate;plymouth quit' ]] || fail "a stopped handoff quits Plymouth: $(plymouth_calls)"
[[ ! -e $work/run/omarchy-splash-hold/adopt ]] || fail "a stopped handoff leaves no adopt file"

new_boot
printf 'Job=\nActiveState=inactive\n' >"$work/units/display-manager.service"
handoff run || fail "a boot without a display manager succeeds"
[[ $(plymouth_calls) == 'plymouth quit' ]] || fail "without a display manager Plymouth quits at once: $(plymouth_calls)"
[[ ! -e $work/run/omarchy-splash-hold && $(progress) == '(none written)' ]] || fail "nothing is left for a compositor"
pass "nothing drawn, a stuck Plymouth, a stop or no display manager gives the screen back"

# ── plymouth-quit and plymouth-quit-wait ───────────────────────────────────
new_boot
printf 'Job=97\n' >"$work/units/omarchy-mac-plymouth-handoff.service"
handoff quit && handoff wait || fail "quit and wait succeed with the handoff queued"
[[ -z $(plymouth_calls) ]] || fail "with the handoff queued, neither touches Plymouth: $(plymouth_calls)"
grep -Fxq 'systemctl show omarchy-mac-plymouth-handoff.service --property=Job' "$work/calls" || fail "they ask systemd for the handoff's job"
new_boot
handoff quit || fail "quit succeeds without the handoff"
handoff wait || fail "wait succeeds without the handoff"
[[ $(plymouth_calls) == 'plymouth quit;plymouth --wait' ]] || fail "without the handoff they quit and wait as before: $(plymouth_calls)"
handoff || [[ $? == 2 ]] || fail "an unknown command is a usage error"
pass "plymouth-quit and plymouth-quit-wait step aside only for a queued handoff"

# ── wiring ─────────────────────────────────────────────────────────────────
constant() {
  python3 -I -B -c 'import importlib.machinery as m, importlib.util as u, sys
loader = m.SourceFileLoader("handoff", sys.argv[1])
module = u.module_from_spec(u.spec_from_loader(loader.name, loader))
loader.exec_module(module)
print(getattr(module, sys.argv[2]))' "$SCRIPT" "$1"
}
[[ -x $SCRIPT && $(head -1 "$SCRIPT") == '#!/usr/bin/python3 -I' ]] || fail "the script is executable and runs isolated from Python's environment"
(( $(constant DRM_IOCTL_DROP_MASTER) == 0x641F )) || fail "DROP_MASTER is DRM_IO(0x1f)"
(( $(constant DRM_IOCTL_MODE_GETRESOURCES) == 0xC04064A0 && $(constant DRM_IOCTL_MODE_GETCRTC) == 0xC06864A1 )) ||
  fail "GETRESOURCES and GETCRTC are DRM_IOWR with the kernel's struct sizes"
grep -Fxq 'After=plymouth-start.service systemd-user-sessions.service plymouth-quit.service plymouth-quit-wait.service omarchy-mac-external-displays.service' "$UNIT" ||
  fail "the handoff runs after plymouth-quit and after the external displays are back"
grep -Fxq 'Before=display-manager.service greetd.service sddm.service getty@tty1.service' "$UNIT" || fail "the handoff runs before the display manager"
grep -Fxq 'Type=notify' "$UNIT" && grep -Fxq 'ExecCondition=/usr/bin/plymouth --ping' "$UNIT" &&
  grep -Fxq 'ExecStart=/usr/lib/omarchy/mac-boot/plymouth-handoff run' "$UNIT" || fail "the unit runs the handoff while Plymouth is up"
grep -Fxq "ExecStopPost=-/bin/sh -c '[ \"\$\$SERVICE_RESULT\" = success ] || exec timeout 5 /usr/bin/plymouth quit'" "$UNIT" ||
  fail "a failed handoff quits Plymouth"
grep -Fxq 'RuntimeDirectory=omarchy-splash-hold' "$UNIT" || fail "the adopt file's directory goes with the unit, whatever ends it"
[[ $(readlink "$FILES/usr/lib/systemd/system/multi-user.target.wants/omarchy-mac-plymouth-handoff.service") == ../omarchy-mac-plymouth-handoff.service ]] ||
  fail "multi-user.target pulls the handoff in, as it does plymouth-quit"
[[ $(grep '^ExecStart' "$QUIT") == $'ExecStart=\nExecStart=-/usr/lib/omarchy/mac-boot/plymouth-handoff quit' ]] || fail "plymouth-quit goes through the handoff's quit"
[[ $(grep '^ExecStart' "$WAIT") == $'ExecStart=\nExecStart=-/usr/lib/omarchy/mac-boot/plymouth-handoff wait' ]] || fail "plymouth-quit-wait goes through the handoff's wait"
"$ROOT/install" "$tmp/stage"
[[ -x $tmp/stage/usr/lib/omarchy/mac-boot/plymouth-handoff && -L $tmp/stage/usr/lib/systemd/system/multi-user.target.wants/omarchy-mac-plymouth-handoff.service ]] ||
  fail "install stages the handoff and its pull-in"
if command -v systemd-analyze >/dev/null; then
  mkdir -p "$tmp/probe"
  printf '[Unit]\nDefaultDependencies=no\n[Service]\nType=oneshot\nExecStart=%s\n' "$SCRIPT" >"$tmp/probe/probe.service"
  if probe_out=$(systemd-analyze verify --man=no "$tmp/probe/probe.service" 2>&1) && [[ -z $probe_out ]]; then
    systemd-analyze --root="$tmp/stage" verify --man=no /usr/lib/systemd/system/omarchy-mac-plymouth-handoff.service 2>"$tmp/verify" ||
      ! grep -v -e 'not found' -e 'not executable' -e 'Cannot add dependency' -e 'No such file' "$tmp/verify" | grep -q . ||
      fail "the unit verifies: $(cat "$tmp/verify")"
  else
    echo 'ok - systemd-analyze cannot verify units here; unit verification not run'
  fi
fi
pass "the handoff, plymouth-quit and plymouth-quit-wait are wired"
