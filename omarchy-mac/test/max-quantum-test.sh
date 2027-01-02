#!/bin/bash
set -euo pipefail
source "$(dirname "$0")/base-test.sh"

stage=$(mktemp -d)
trap 'rm -rf "$stage"' EXIT
"$ROOT/install" "$stage"

conf=$stage/usr/share/pipewire/pipewire.conf.d/90-omarchy-mac-max-quantum.conf
[[ -f $conf && ! -L $conf && $(stat -c '%a' "$conf") == "644" ]] ||
  fail 'missing or wrong mode on 90-omarchy-mac-max-quantum.conf'

python3 - "$conf" <<'PY'
import re
import sys
from pathlib import Path

conf_path = Path(sys.argv[1])
assert conf_path.name < "99-asahi.conf", f"{conf_path.name} must sort before 99-asahi.conf"

text = re.sub(r'#[^\n]*', '', conf_path.read_text()).strip()
match = re.fullmatch(r'context\.properties\s*=\s*\{(.*)\}', text, re.S)
assert match, f'unexpected top-level PipeWire fragment structure: {text!r}'

body = match.group(1).strip()
entries = [line.strip() for line in body.splitlines() if line.strip()]
assert len(entries) == 1, f'expected only default.clock.max-quantum, got: {entries!r}'
kv = re.fullmatch(r'([A-Za-z0-9_.-]+)\s*=\s*(\d+)', entries[0])
assert kv, f'unexpected property assignment: {entries[0]!r}'
assert kv.group(1) == 'default.clock.max-quantum', kv.group(1)
assert int(kv.group(2)) == 1024, kv.group(2)
PY

if command -v pw-config >/dev/null 2>&1; then
  pw_work=$stage/pw-check
  mkdir -p "$pw_work/cfg/pipewire.conf.d"
  printf 'context.properties = {\n  default.clock.max-quantum = 2048\n}\n' >"$pw_work/cfg/pipewire.conf"
  cp "$conf" "$pw_work/cfg/pipewire.conf.d/"
  run_pw_config() {
    env -u PIPEWIRE_NO_CONFIG -u PIPEWIRE_CONFIG_PREFIX -u PIPEWIRE_CONFIG_NAME \
      -u XDG_CONFIG_HOME PIPEWIRE_CONFIG_DIR="$pw_work/cfg" \
      pw-config -N -n pipewire.conf merge context.properties
  }
  merged=$(run_pw_config)
  python3 - "$merged" <<'PY'
import json
import sys
data = json.loads(sys.argv[1])
assert data.get("default.clock.max-quantum") == 1024, data
PY

  printf 'context.properties = {\n  default.clock.max-quantum = 2048\n}\n' \
    >"$pw_work/cfg/pipewire.conf.d/99-restore-max-quantum.conf"
  overridden=$(run_pw_config)
  python3 - "$overridden" <<'PY'
import json
import sys
data = json.loads(sys.argv[1])
assert data.get("default.clock.max-quantum") == 2048, data
PY
  pass '90-omarchy-mac-max-quantum.conf stages cleanly at 0644, and pw-config merges 1024 and administrator override to 2048'
else
  printf 'skip - pw-config not installed; skipping PipeWire merge and override checks\n'
  pass '90-omarchy-mac-max-quantum.conf stages cleanly at 0644 with valid default.clock.max-quantum = 1024 syntax'
fi
