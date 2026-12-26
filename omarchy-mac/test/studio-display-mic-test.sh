#!/bin/bash
set -euo pipefail
source "$(dirname "$0")/base-test.sh"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

stage=$work/stage
"$ROOT/install" "$stage"

mic=$stage/usr/share/wireplumber/wireplumber.conf.d/99-studio-display-mic.conf
[[ -f $mic && ! -L $mic ]] || fail 'stages the Studio Display mic WirePlumber drop-in'

# Evaluate the rules against the capture node's properties as `wpctl inspect`
# reports them on a Mac with the display attached (serial-bearing names left
# out), and against the two nodes the rule must leave alone.
python3 - "$mic" "$(dirname "$0")" <<'PY'
import sys
from pathlib import Path

sys.path.insert(0, sys.argv[2])
from wp_rules import eval_rules, parse

rules = parse(Path(sys.argv[1]).read_text(encoding="utf-8")).get("monitor.alsa.rules")
assert isinstance(rules, list) and rules, f"expected monitor.alsa.rules, got {rules!r}"

mic = {
    "alsa.card_name": "Studio Display",
    "alsa.components": "USB05ac:1114",
    "alsa.id": "Display",
    "api.alsa.path": "hw:2",
    "api.alsa.pcm.stream": "capture",
    "media.class": "Audio/Source",
    "node.description": "Studio Display Mono",
}
out = eval_rules(rules, mic)
assert out.get("session.suspend-timeout-seconds") == 0, (
    f"the Studio Display mic must never suspend, got {out!r}")

speaker = dict(mic, **{"media.class": "Audio/Sink", "api.alsa.pcm.stream": "playback"})
out = eval_rules(rules, speaker)
assert "session.suspend-timeout-seconds" not in out, (
    f"the display's own speaker sink is not the mic, got {out!r}")

other_mic = dict(mic, **{"alsa.components": "USB046d:0825", "alsa.card_name": "Webcam C270"})
out = eval_rules(rules, other_mic)
assert "session.suspend-timeout-seconds" not in out, (
    f"an unrelated USB mic keeps its suspend timeout, got {out!r}")
PY
pass 'studio display mic: only the display mic node (05ac:1114, Audio/Source) keeps its capture open'

rules=$stage/usr/lib/udev/rules.d/99-omarchy-mac-studio-display-audio.rules
[[ -f $rules && ! -L $rules ]] || fail 'stages the Studio Display udev rule'
grep -Fxq 'ACTION=="add|change", SUBSYSTEM=="usb", ATTR{idVendor}=="05ac", ATTR{idProduct}=="1114", ATTR{power/control}="on"' "$rules" ||
  fail 'the Studio Display power rule must handle both a new connection and the change event from the upgrade hook'

# The update that installs the rule sends no add event for a display already
# plugged in, so a pacman hook re-triggers it, as AGENTS.md asks.
hook=$stage/usr/share/libalpm/hooks/90-omarchy-mac-studio-display-audio.hook
[[ -f $hook ]] || fail 'the Studio Display audio pacman hook is staged'
grep -Fxq 'Target = usr/lib/udev/rules.d/99-omarchy-mac-studio-display-audio.rules' "$hook" &&
  grep -Fxq 'Operation = Install' "$hook" && grep -Fxq 'Operation = Upgrade' "$hook" &&
  grep -Fxq 'When = PostTransaction' "$hook" ||
  fail 'the hook runs after the transaction that installs or updates the rule'

hook_command=$(sed -n "s|^Exec = /usr/bin/sh -c '\(.*\)'$|\1|p" "$hook")
[[ -n $hook_command ]] || fail 'the hook has a single sh -c command'
bin=$work/hookbin
mkdir -p "$bin"
run_hook() { # chroot-exit booted-exit udevadm-exit
  printf '#!/bin/sh\nexit %s\n' "$1" >"$bin/systemd-detect-virt"
  printf '#!/bin/sh\nexit %s\n' "$2" >"$bin/systemd-notify"
  printf '#!/bin/sh\necho "$@" >>"%s"\nexit %s\n' "$work/calls" "$3" >"$bin/udevadm"
  chmod +x "$bin"/*
  rm -f "$work/calls"
  PATH=$bin:$PATH /bin/sh -c "$hook_command"
}

run_hook 1 0 0 && grep -Fxq 'trigger --action=change --subsystem-match=usb --attr-match=idVendor=05ac --attr-match=idProduct=1114' "$work/calls" ||
  fail 'a booted update re-triggers the display so the rule reaches it'
run_hook 0 0 0 && [[ ! -e $work/calls ]] || fail 'a chroot skips the trigger'
run_hook 1 1 0 && [[ ! -e $work/calls ]] || fail 'an unbooted root skips the trigger'
run_hook 1 0 1 || fail 'a failing trigger never fails the transaction'
pass 'studio display mic: the udev rule and its pacman hook reach a display that is already attached'
