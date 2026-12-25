#!/bin/bash
set -euo pipefail
source "$(dirname "$0")/base-test.sh"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

stage=$work/stage
"$ROOT/install" "$stage"

conf=$stage/usr/share/wireplumber/wireplumber.conf.d/asahi-audio-no-suspend.conf
[[ -f $conf && ! -L $conf ]] || fail 'stages the WirePlumber audio suspend policy'

python3 - "$conf" "$(dirname "$0")" <<'PY'
import sys
from pathlib import Path

sys.path.insert(0, sys.argv[2])
from wp_rules import eval_rules, parse

doc = parse(Path(sys.argv[1]).read_text(encoding="utf-8"))
rules = doc.get("monitor.alsa.rules")
assert isinstance(rules, list) and len(rules) >= 2, f"expected >=2 monitor.alsa.rules, got {rules!r}"

# J604 (Mac16,1 / apple,j604) speaker sink (PCM 1; PCM 0 is route-only and the
# headphone jack is a separate sound-jack card) must restore the 5-second idle
# suspend timeout.
out = eval_rules(
    rules,
    {
        "api.alsa.path": "hw:AppleJ604,1",
        "media.class": "Audio/Sink",
        "node.name": "alsa_output.platform-sound.HiFi__Speaker__sink",
    },
)
assert out.get("session.suspend-timeout-seconds") == 5, (
    f"J604 hw:AppleJ604,1 expected suspend timeout 5, got {out!r}"
)

# Exact path match must not match unrelated strings containing hw:AppleJ604,1.
out = eval_rules(rules, {"api.alsa.path": "xhw:AppleJ604,1x", "media.class": "Audio/Sink"})
assert out.get("session.suspend-timeout-seconds") != 5, (
    f"substring match xhw:AppleJ604,1x must not get J604 timeout 5, got {out!r}"
)

# Non-J604 Apple Silicon speaker and shared-card jack sinks must keep
# session.suspend-timeout-seconds = 0.
for path in (
    "hw:AppleJ293,1",
    "hw:AppleJ314,0",
    "hw:AppleJ314,1",
    "hw:AppleJ413,0",
    "hw:AppleJ416,1",
    "hw:AppleJ614,1",
    "hw:AppleJ616,1",
    "hw:AppleJ700,1",
    "hw:AppleJ713,1",
):
    out = eval_rules(rules, {"api.alsa.path": path, "media.class": "Audio/Sink"})
    assert out.get("session.suspend-timeout-seconds") == 0, (
        f"non-J604 {path} expected suspend timeout 0, got {out!r}"
    )

# Separate sound-jack card sinks (M4 MacBooks) stay open with a UCM profile
# (hw:AppleJack,0) and on ACP's fallback profiles (card index paths like hw:2).
for path, name in (
    ("hw:AppleJack,0", "alsa_output.platform-sound-jack.HiFi__Headphones__sink"),
    ("hw:2", "alsa_output.platform-sound-jack.stereo-fallback"),
    ("hw:3", "alsa_output.platform-sound-jack.analog-stereo"),
):
    out = eval_rules(
        rules,
        {"api.alsa.path": path, "media.class": "Audio/Sink", "node.name": name},
    )
    assert out.get("session.suspend-timeout-seconds") == 0, (
        f"sound-jack sink {path} ({name}) expected suspend timeout 0, got {out!r}"
    )

# Capture nodes (exercising the media.class = "Audio/Sink" guard on all rules)
# and unrelated sinks with lookalike names must remain untouched.
for path, mclass, name in (
    ("hw:AppleJ604,1", "Audio/Source", "alsa_input.platform-sound.HiFi__Mic__source"),
    ("hw:AppleJ416,1", "Audio/Source", "alsa_input.platform-sound.HiFi__Mic__source"),
    ("hw:AppleJ314,0", "Audio/Source", "alsa_input.platform-sound.HiFi__Mic__source"),
    ("hw:AppleJ604,2", "Audio/Source", "alsa_input.platform-sound.HiFi__Mic__source"),
    ("hw:AppleJ604HPAI,0", "Audio/Source", "alsa_input.platform-sound-hpai.HiFi__Mic__source"),
    ("hw:AppleJ416HPAI,0", "Audio/Source", "alsa_input.platform-sound-hpai.HiFi__Mic__source"),
    ("hw:AppleJ713HPAI,0", "Audio/Source", "alsa_input.platform-sound-hpai.HiFi__Mic__source"),
    ("hw:AppleJ604Mic,0", "Audio/Source", "alsa_input.platform-sound-mic.HiFi__Mic__source"),
    ("hw:AppleJ604Mic,0", "Audio/Sink", None),
    ("hw:AppleJ416Mic,0", "Audio/Source", "alsa_input.platform-sound-mic.HiFi__Mic__source"),
    ("hw:AppleJ700Mic,0", "Audio/Source", "alsa_input.platform-sound-mic.HiFi__Mic__source"),
    ("hw:AppleJack,0", "Audio/Source", "alsa_input.platform-sound-jack.HiFi__Headset__source"),
    ("hw:2", "Audio/Source", "alsa_input.platform-sound-jack.mono-fallback"),
    ("hw:AppleJack,1", "Audio/Sink", "alsa_output.platform-sound-jack2.HiFi__Headphones__sink"),
    ("hw:2", "Audio/Sink", "alsa_output.platform-sound-jacket.stereo-fallback"),
    ("hw:1", "Audio/Sink", "my-alsa_output.platform-sound-jack.stereo-fallback"),
    ("hw:2", "Audio/Sink", "alsa_outputXplatform-sound-jackXstereo-fallback"),
    ("hw:PCH,0", "Audio/Sink", "alsa_output.pci-0000_00_1f.3.analog-stereo"),
    ("hw:AppleJack,0", "Audio/Sink", None),
):
    props = {"api.alsa.path": path, "media.class": mclass}
    if name is not None:
        props["node.name"] = name
    out = eval_rules(rules, props)
    assert "session.suspend-timeout-seconds" not in out, (
        f"unrelated node {path} ({mclass}, {name}) should be untouched, got {out!r}"
    )

# Sanity check that rule ordering is actively enforced (reversing would yield 0 on J604).
rev_out = eval_rules(list(reversed(rules)), {"api.alsa.path": "hw:AppleJ604,1", "media.class": "Audio/Sink"})
assert rev_out.get("session.suspend-timeout-seconds") == 0, (
    f"reversed rules sanity check failed: {rev_out!r}"
)
PY
pass 'keeps Apple Silicon speaker and sound-jack sinks open while restoring 5s idle suspend on J604 speakers'
