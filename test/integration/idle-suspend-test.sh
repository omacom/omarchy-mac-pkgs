#!/bin/bash
set -euo pipefail
source "$(dirname -- "${BASH_SOURCE[0]}")/runtime-test.sh"

# omarchy-mac's idle-suspend asks the runtime whether the owner is away. A
# renamed field, command or toggle would break it without any error.
service=$ROOT/shell/plugins/services/idle/Service.qml

for line in 'target: "idle"' 'function status(): string {' 'enabled: root.idleEnabled,' 'idle: idleMonitor.isIdle,'; do
  grep -qF "$line" "$service" || fail "the runtime's idle service answers omarchy-shell idle status" "missing: $line"
done
for command in omarchy-shell omarchy-toggle omarchy-toggle-enabled omarchy-battery-present; do
  [[ -x $ROOT/bin/$command ]] || fail "the runtime has $command"
done
HOME=$(mktemp -d)
export HOME
trap 'rm -rf "$HOME"' EXIT
"$ROOT/bin/omarchy-toggle" idle-suspend-off on
"$ROOT/bin/omarchy-toggle-enabled" idle-suspend-off || fail 'omarchy toggle sets what omarchy-toggle-enabled reads'
grep -qxF 'omarchy-toggle suspend-off' "$ROOT/bin/omarchy-toggle-suspend" || fail 'omarchy toggle suspend sets suspend-off'
pass 'the runtime answers what idle-suspend asks'
