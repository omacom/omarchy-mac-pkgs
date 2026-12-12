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
# headphone jack is AppleJack) must restore the 5-second idle suspend timeout.
out = eval_rules(rules, {"api.alsa.path": "hw:AppleJ604,1", "media.class": "Audio/Sink"})
assert out.get("session.suspend-timeout-seconds") == 5, (
    f"J604 hw:AppleJ604,1 expected suspend timeout 5, got {out!r}"
)

# Exact path match must not match unrelated strings containing hw:AppleJ604,1.
out = eval_rules(rules, {"api.alsa.path": "xhw:AppleJ604,1x", "media.class": "Audio/Sink"})
assert out.get("session.suspend-timeout-seconds") != 5, (
    f"substring match xhw:AppleJ604,1x must not get J604 timeout 5, got {out!r}"
)

# Non-J604 Apple Silicon Macs must keep session.suspend-timeout-seconds = 0.
for path in (
    "hw:AppleJ293,1",
    "hw:AppleJ314,0",
    "hw:AppleJ314,1",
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

# Capture nodes (including Audio/Source on PCM 1 paths, exercising the
# media.class = "Audio/Sink" guard on both rules) and separate jack cards must
# remain untouched.
for path, mclass in (
    ("hw:AppleJ604,1", "Audio/Source"),
    ("hw:AppleJ416,1", "Audio/Source"),
    ("hw:AppleJ604,2", "Audio/Source"),
    ("hw:AppleJ604HPAI,0", "Audio/Source"),
    ("hw:AppleJ416HPAI,0", "Audio/Source"),
    ("hw:AppleJack,0", "Audio/Sink"),
):
    out = eval_rules(rules, {"api.alsa.path": path, "media.class": mclass})
    assert "session.suspend-timeout-seconds" not in out, (
        f"unrelated node {path} ({mclass}) should be untouched, got {out!r}"
    )

# Sanity check that rule ordering is actively enforced (reversing would yield 0 on J604).
rev_out = eval_rules(list(reversed(rules)), {"api.alsa.path": "hw:AppleJ604,1", "media.class": "Audio/Sink"})
assert rev_out.get("session.suspend-timeout-seconds") == 0, (
    f"reversed rules sanity check failed: {rev_out!r}"
)
PY
pass 'restores 5-second idle audio suspend on J604 while keeping 0 on other AppleJ Macs'
