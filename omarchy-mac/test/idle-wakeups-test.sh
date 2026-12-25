#!/bin/bash
set -euo pipefail
source "$(dirname "$0")/base-test.sh"

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

"$ROOT"/install "$work/root"

conf=$work/root/usr/lib/sysctl.d/60-omarchy-mac-idle.conf
[[ -f $conf ]] || fail '60-omarchy-mac-idle.conf is staged into /usr/lib/sysctl.d'
mode=$(stat -c %a "$conf" 2>/dev/null || stat -f %Lp "$conf")
[[ $mode == "644" ]] || fail "60-omarchy-mac-idle.conf has mode 644 (got $mode)"
grep -qxE 'vm\.stat_interval[[:space:]]*=[[:space:]]*10' "$conf" ||
  fail '60-omarchy-mac-idle.conf sets vm.stat_interval = 10'
grep -qxE -- '-kernel\.watchdog_thresh[[:space:]]*=[[:space:]]*30' "$conf" ||
  fail '60-omarchy-mac-idle.conf sets -kernel.watchdog_thresh = 30'
pass '60-omarchy-mac-idle.conf stages vm.stat_interval=10 and -kernel.watchdog_thresh=30'

mapper=$work/root/usr/bin/omarchy-audio-asahi-mic-map
python3 - "$mapper" <<'PY' || fail 'Subscription default poll interval is 10.0 seconds'
import importlib.machinery, importlib.util, inspect, sys
loader = importlib.machinery.SourceFileLoader("mapper", sys.argv[1])
spec = importlib.util.spec_from_loader(loader.name, loader)
mod = importlib.util.module_from_spec(spec)
loader.exec_module(mod)
sig = inspect.signature(mod.Subscription.__init__)
poll = sig.parameters["poll"].default
assert poll == 10.0, f"expected poll=10.0, got {poll!r}"
PY
pass 'omarchy-audio-asahi-mic-map defaults Subscription poll to 10.0 seconds'
