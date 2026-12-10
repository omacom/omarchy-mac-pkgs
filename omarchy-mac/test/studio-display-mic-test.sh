#!/bin/bash
set -euo pipefail
source "$(dirname "$0")/base-test.sh"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

stage=$work/stage
"$ROOT/install" "$stage"

mic=$stage/usr/share/wireplumber/wireplumber.conf.d/99-studio-display-mic.conf
[[ -f $mic && ! -L $mic ]] || fail 'stages the Studio Display mic WirePlumber drop-in'

python3 - "$mic" <<'PY'
import json
import sys
from pathlib import Path

text = Path(sys.argv[1]).read_text(encoding="utf-8")
assert "session.suspend-timeout-seconds = 0" in text, (
    "mic rule pins suspend-timeout to 0")
assert "node.pause-on-idle = false" in text, (
    "mic rule disables pause-on-idle")
assert "05ac:1114" in text, "the file documents the device it matches"
PY

rules=$stage/usr/lib/udev/rules.d/99-studio-display-audio.rules
[[ -f $rules && ! -L $rules ]] || fail 'stages the Studio Display udev rule'

grep -q 'ATTR{idVendor}=="05ac"' "$rules" \
  || fail 'the udev rule matches the 05ac vendor'
grep -q 'ATTR{idProduct}=="1114"' "$rules" \
  || fail 'the udev rule matches the 1114 product'
grep -q 'ATTR{power/control}="on"' "$rules" \
  || fail 'the udev rule pins power/control to on'

pass 'studio display mic: the WirePlumber drop-in and the udev rule stage correctly'
