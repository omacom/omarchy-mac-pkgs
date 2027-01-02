#!/bin/bash
set -euo pipefail
source "$(dirname -- "${BASH_SOURCE[0]}")/runtime-test.sh"

# omarchy-mac's idle-suspend asks the runtime whether the owner is away. A
# renamed field, command or toggle would break it without any error.
service=$ROOT/shell/plugins/services/idle/Service.qml

for line in 'target: "idle"' 'function status(): string {' 'enabled: root.idleEnabled,' 'idle: idleMonitor.isIdle,'; do
  grep -qF "$line" "$service" || fail "the runtime's idle service answers omarchy-shell idle status" "missing: $line"
done
for line in 'target: "lock"' 'function isLocked(): string {' 'return root.currentlyLocked() ? "true" : "false"'; do
  grep -qF "$line" "$ROOT/shell/plugins/lock/Service.qml" || fail "the runtime's lock answers omarchy-shell lock isLocked" "missing: $line"
done
for command in omarchy-shell omarchy-toggle omarchy-toggle-enabled omarchy-battery-present omarchy-hw-external-monitors \
  omarchy-notification-wait omarchy-notification-send; do
  [[ -x $ROOT/bin/$command ]] || fail "the runtime has $command"
done
HOME=$(mktemp -d)
export HOME
trap 'rm -rf "$HOME"' EXIT
status=0
"$ROOT/bin/omarchy-toggle-enabled" idle-suspend-off || status=$?
(( status == 1 )) || fail 'omarchy-toggle-enabled exits 1 for a switch that is not set' "status: $status"
"$ROOT/bin/omarchy-toggle" idle-suspend-off on
"$ROOT/bin/omarchy-toggle-enabled" idle-suspend-off || fail 'omarchy toggle sets what omarchy-toggle-enabled reads'
grep -qxF 'omarchy-toggle suspend-off' "$ROOT/bin/omarchy-toggle-suspend" || fail 'omarchy toggle suspend sets suspend-off'
mkdir -p "$HOME/drm/card1-eDP-1" "$HOME/drm/card1-HDMI-A-1"
echo connected >"$HOME/drm/card1-eDP-1/status"
echo disconnected >"$HOME/drm/card1-HDMI-A-1/status"
status=0
OMARCHY_DRM_PATH=$HOME/drm "$ROOT/bin/omarchy-hw-external-monitors" || status=$?
(( status == 1 )) || fail 'omarchy-hw-external-monitors exits 1 with only the built-in display' "status: $status"
echo connected >"$HOME/drm/card1-HDMI-A-1/status"
OMARCHY_DRM_PATH=$HOME/drm "$ROOT/bin/omarchy-hw-external-monitors" || fail 'omarchy-hw-external-monitors finds a monitor'
mkdir "$HOME/bin"
printf '#!/bin/bash\necho "$*" >"$HOME/sent"\n' >"$HOME/bin/busctl"
chmod +x "$HOME/bin/busctl"
XDG_RUNTIME_DIR=$HOME PATH="$HOME/bin:$PATH" "$ROOT/bin/omarchy-notification-send" --app-name "Idle suspend" -g x --sticky headline body
grep -qF 'omarchy-sticky b true' "$HOME/sent" || fail 'a notice can stay until it is closed' "$(<"$HOME/sent")"
pass 'the runtime answers what idle-suspend asks'
