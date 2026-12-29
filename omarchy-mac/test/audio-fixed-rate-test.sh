#!/bin/bash
set -euo pipefail
source "$(dirname "$0")/base-test.sh"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

stage=$work/stage
"$ROOT/install" "$stage"

conf=$stage/usr/share/pipewire/pipewire.conf.d/zz-omarchy-fixed-rate.conf
[[ -f $conf && ! -L $conf ]] || fail 'stages the PipeWire fixed 48 kHz clock policy'
[[ "$(basename "$conf")" > "99-asahi.conf" ]] || fail 'loads after 99-asahi.conf'

python3 - "$conf" <<'PY'
import re
import sys
from pathlib import Path

text = Path(sys.argv[1]).read_text(encoding="utf-8")
lines = [line for line in text.splitlines() if not line.lstrip().startswith("#")]
body = "\n".join(lines)
assert re.search(r"default\.clock\.rate\s*=\s*48000\b", body), body
assert re.search(r"default\.clock\.allowed-rates\s*=\s*\[\s*48000\s*\]", body), body
PY
pass 'locks PipeWire clock to 48 kHz after 99-asahi.conf'
