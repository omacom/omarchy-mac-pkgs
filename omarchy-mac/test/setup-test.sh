#!/bin/bash
set -euo pipefail
source "$(dirname "$0")/base-test.sh"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
mkdir -p "$work/bin"
cat >"$work/bin/omarchy-hw-platform" <<'STUB'
#!/bin/bash
[[ -z ${PLATFORM_ERROR:-} ]] || { echo "Error: $PLATFORM_ERROR" >&2; exit 1; }
echo "${PLATFORM:-aarch64-apple}"
STUB
stub_apple_predicate "$work/bin"
cat >"$work/bin/lspci" <<'STUB'
#!/bin/bash
echo "Broadcom [14e4:${WIFI_ID:-4433}]"
STUB
cat >"$work/bin/systemctl" <<'STUB'
#!/bin/bash
printf '%s\n' "$*" >>"$CALLS"
exit "${SYSTEMCTL_STATUS:-0}"
STUB
# Keep user-session fixtures hermetic from host Steam installations.
printf '#!/bin/bash\nexit 1\n' >"$work/bin/pacman"
chmod +x "$work/bin/"*
export PATH="$work/bin:$PATH" CALLS="$work/calls"
stage="$work/root"
"$ROOT/install" "$stage"
setup="$stage/usr/bin/omarchy-mac-setup-system"
unit="$stage/etc/systemd/system/omarchy-wifi-resume-fix.service"
mkdir -p "${unit%/*}"
"$setup" "$stage"
[[ ! -e $unit ]] || fail 'fresh setup uses vendor unit'
grep -q 'enable omarchy-wifi-resume-fix.service' "$CALLS" || fail 'fresh setup enables recovery'
"$setup" "$stage"
printf 'custom service\n' >"$unit"
: >"$CALLS"
"$setup" "$stage"
[[ $(cat "$unit") == 'custom service' && ! -s $CALLS ]] || fail 'custom unit survives setup'
rm "$unit"
ln -s /dev/null "$unit"
"$setup" "$stage"
[[ $(readlink "$unit") == /dev/null && ! -s $CALLS ]] || fail 'mask survives setup'
rm "$unit"
for spec in 'x86 4433' 'qualcomm 4434' 'aarch64-apple 0000'; do
  read -r platform wifi <<<"$spec"
  PLATFORM=$platform WIFI_ID=$wifi "$setup" "$stage"
  [[ ! -s $CALLS ]] || fail 'non-Apple and excluded hardware are untouched'
done
rm "$stage/var/lib/omarchy-mac/wifi-configured"
if SYSTEMCTL_STATUS=42 "$setup" "$stage"; then fail 'enable failure must be retryable'; fi
"$setup" "$stage"
pass 'fresh, repeated, overrides, masks and hardware gates'
# Each fresh root: recovery is enabled for BCM4378, BCM4387 and BCM4388 on Apple Silicon only,
# by the platform's name or by its name on a runtime from before the rename.
for spec in 'aarch64-apple 4425 1' 'aarch64-apple 4433 1' 'aarch64-apple 4434 1' 'aarch64-apple 4488 0' \
  'apple-silicon 4433 1' 'x86 4433 0' 'aarch64 4434 0' 'qualcomm 4434 0'; do
  read -r platform wifi enabled <<<"$spec"
  fresh="$work/fresh-$platform-$wifi"
  "$ROOT/install" "$fresh"
  : >"$CALLS"
  PLATFORM=$platform WIFI_ID=$wifi "$fresh/usr/bin/omarchy-mac-setup-system" "$fresh"
  if (( enabled )); then
    grep -q 'enable omarchy-wifi-resume-fix.service' "$CALLS" || fail "recovery enabled on $platform $wifi"
    [[ -f $fresh/var/lib/omarchy-mac/wifi-configured ]] || fail "recovery setup recorded on $platform $wifi"
  else
    [[ ! -s $CALLS && ! -e $fresh/var/lib/omarchy-mac ]] || fail "recovery left off on $platform $wifi"
  fi
done
# A detector that cannot decide stops setup before it changes anything.
fresh="$work/fresh-contradiction"
"$ROOT/install" "$fresh"
mkdir -p "$fresh/etc/NetworkManager/conf.d"
printf '%s\n' '[device]' 'wifi.backend=iwd' >"$fresh/etc/NetworkManager/conf.d/wifi_backend.conf"
: >"$CALLS"
if PLATFORM_ERROR='contradictory platform identity' "$fresh/usr/bin/omarchy-mac-setup-system" "$fresh" 2>"$work/err"; then
  fail 'a detector failure fails setup'
fi
grep -q 'contradictory platform identity' "$work/err" || fail 'setup reports the detector failure'
[[ -f $fresh/etc/NetworkManager/conf.d/wifi_backend.conf && ! -s $CALLS ]] || fail 'a detector failure changes nothing'
pass 'BCM4378, BCM4387 and BCM4388 on Apple Silicon only, and a detector failure stops setup'
user_setup="$stage/usr/bin/omarchy-mac-setup-user"
export XDG_RUNTIME_DIR="$work/no-session"
unset XDG_CONFIG_HOME XDG_STATE_HOME
for name in alice bob; do
  export HOME="$work/$name"
  policy="$HOME/.config/wireplumber/wireplumber.conf.d/asahi-headset-mic.conf"
  wants="$HOME/.config/systemd/user/graphical-session.target.wants/omarchy-asahi-mic.service"
  : >"$CALLS"
  "$user_setup" "$stage"
  "$user_setup" "$stage"
  [[ -L $wants && ! -s $CALLS && ! -e $policy ]] || fail 'offline setup needs no bus or private policy'
  mkdir -p "${policy%/*}"
  printf 'custom policy\n' >"$policy"
  "$user_setup" "$stage"
  [[ $(cat "$policy") == 'custom policy' ]] || fail 'custom user policy survives'
  rm "$policy"
  ln -s /missing-custom-target "$policy"
  "$user_setup" "$stage"
  [[ -L $policy ]] || fail 'dangling policy override survives'
done
for scope in "$HOME/.config/systemd/user" "$stage/etc/systemd/user"; do
  mkdir -p "$scope"
  rm -f "$wants"
  ln -s /dev/null "$scope/omarchy-asahi-mic.service"
  "$user_setup" "$stage"
  [[ ! -e $wants && ! -L $wants ]] || fail 'user and global masks remain disabled'
  rm "$scope/omarchy-asahi-mic.service"
  echo custom >"$scope/omarchy-asahi-mic.service"
  "$user_setup" "$stage"
  [[ ! -L $wants ]] || fail 'custom user fragment is left alone'
  rm "$scope/omarchy-asahi-mic.service"
done
ln -s /dev/null "$wants"
"$user_setup" "$stage"
[[ $(readlink "$wants") == /dev/null ]] || fail 'activation mask survives'
pass 'multiple users, offline setup, user policies, custom fragments and masks'
# First-session activation and activation failures use a real fake bus socket.
python3 - "$user_setup" "$stage" "$work" <<'PY'
import os, socket, subprocess, sys
from pathlib import Path
setup, stage, work = sys.argv[1:]
# Redirect filesystem paths while exercising the default live-session branch,
# stubbing electron-desktop-entries so host Electron helpers are never called.
script = Path(work)/'session-setup'
text = Path(setup).read_text().replace('$root/usr/', stage+'/usr/').replace('$root/etc/', stage+'/etc/').replace('$root/run/', stage+'/run/')
script.write_text(text.replace(f'"{stage}/usr/lib/omarchy-mac/electron-desktop-entries"', 'true'))
script.chmod(0o755)
setup = str(script)
env = dict(os.environ, HOME=work+'/session', XDG_RUNTIME_DIR=work+'/runtime')
Path(env['XDG_RUNTIME_DIR']).mkdir()
with socket.socket(socket.AF_UNIX) as bus:
    bus.bind(env['XDG_RUNTIME_DIR']+'/bus')
    subprocess.run([setup], env=env, check=True)
    calls = Path(env['CALLS']).read_text()
    assert '--user daemon-reload' in calls and '--user start omarchy-asahi-mic.service' in calls
    result = subprocess.run([setup], env=dict(env, SYSTEMCTL_STATUS='42'))
    assert result.returncode == 42
PY
pass 'first-session activation errors remain retryable'

# An explicit disable after successful setup remains a choice on later runs.
rm "$wants"
"$user_setup" "$stage"
[[ ! -L $wants ]] || fail 'repeat setup preserves disabled microphone service'
: >"$CALLS"
"$setup" "$stage"
[[ ! -s $CALLS ]] || fail 'repeat setup does not reenable disabled Wi-Fi recovery'
pass 'explicit disables survive repeated setup'

no_suspend=$stage/usr/share/wireplumber/wireplumber.conf.d/asahi-audio-no-suspend.conf
[[ -f $no_suspend ]] || fail 'the vendor speaker policy ships'
# The J716 microphone card is AppleJ716Mic from aurora12, AppleJ716HPAI before
# that and AppleJ716AOP during bring-up. Anchored or not, the "~" pattern
# keeps the jack and speakers open and leaves the microphone card alone.
python3 - "$no_suspend" <<'PY' || fail 'the speaker policy keeps every MacBook jack and speaker open, and no microphone card'
import re
import sys
paths = re.findall(r'api\.alsa\.path = "~([^"]*)"', open(sys.argv[1]).read())
assert len(paths) == 1, paths
for path in ('hw:AppleJ314,0', 'hw:AppleJ314,1', 'hw:AppleJ416,1', 'hw:AppleJ716,0', 'hw:AppleJ716,1'):
    assert re.search(paths[0], path) and re.fullmatch(paths[0], path), path
for path in ('hw:AppleJ416HPAI,0', 'hw:AppleJ700AOP,1', 'hw:AppleJ716AOP,0', 'hw:AppleJ716HPAI,0', 'hw:AppleJ716Mic,0', 'hw:AppleJ716,2', 'hw:Generic,0'):
    assert not re.search(paths[0], path) and not re.fullmatch(paths[0], path), path
PY
pass 'the vendor speaker no-suspend policy ships, for the jack and speakers only'

# sudo -i clears XDG_RUNTIME_DIR while the owner's session bus still exists at
# /run/user/UID. systemctl --user cannot reach it then, so setup must not try.
python3 - "$user_setup" "$stage" "$work" <<'PY'
import os, socket, subprocess, sys
from pathlib import Path
setup, stage, work = sys.argv[1:]
runtime = Path(work)/'run-user'
runtime.mkdir()
script = Path(work)/'resume-setup'
text = Path(setup).read_text().replace('$root/usr/', stage+'/usr/').replace('$root/etc/', stage+'/etc/').replace('$root/run/', stage+'/run/')
script.write_text(text.replace('/run/user/$UID', str(runtime)).replace(f'"{stage}/usr/lib/omarchy-mac/electron-desktop-entries"', 'true'))
script.chmod(0o755)
env = {k: v for k, v in os.environ.items() if k != 'XDG_RUNTIME_DIR'}
env['HOME'] = work+'/resume'
Path(env['CALLS']).write_text('')
with socket.socket(socket.AF_UNIX) as bus:
    bus.bind(str(runtime/'bus'))
    subprocess.run([str(script)], env=env, check=True)
    assert '--user' not in Path(env['CALLS']).read_text(), 'no user-bus call without XDG_RUNTIME_DIR'
    assert (Path(env['HOME'])/'.config/systemd/user/graphical-session.target.wants/omarchy-asahi-mic.service').is_symlink()
PY
pass 'user setup skips the user bus when sudo cleared XDG_RUNTIME_DIR'

# Live setup restarts a speakersafetyd left dead by a start-limit, and leaves a
# running or disabled one alone.
live_stage="$work/live-stage"
"$ROOT/install" "$live_stage"
mkdir -p "$work/live" "$work/live-bin" "$live_stage/usr/lib/systemd/system"
touch "$live_stage/usr/lib/systemd/system/speakersafetyd.service"
# Keep this speaker-recovery fixture hermetic on booted Apple Silicon hosts.
for unrelated in mpv-default-sync notch-modprobe-sync notch-policy-apply wifi-iwd-profiles electron-launchers steam-launcher; do
  printf '#!/bin/bash\nexit 0\n' >"$live_stage/usr/lib/omarchy-mac/$unrelated"
  chmod +x "$live_stage/usr/lib/omarchy-mac/$unrelated"
done
sed -e "s|\$root/|$live_stage/|g" -e "s|\${root:-/}|$live_stage|g" -e "s|-d /run/systemd/system|-d $work/live|" "$live_stage/usr/bin/omarchy-mac-setup-system" >"$work/live-setup"
chmod +x "$work/live-setup"
cat >"$work/live-bin/systemctl" <<'STUB'
#!/bin/bash
printf '%s\n' "$*" >>"$CALLS"
case "$*" in
  "is-enabled --quiet speakersafetyd.service") exit "${SAFETY_ENABLED:-0}" ;;
  "is-active --quiet speakersafetyd.service") exit "${SAFETY_ACTIVE:-0}" ;;
  "start speakersafetyd.service") exit "${SAFETY_START:-0}" ;;
  "is-enabled --quiet omarchy-mac-powerprofiles-floor.service") exit "${FLOOR_ENABLED:-0}" ;;
  "is-active --quiet omarchy-mac-powerprofiles-floor.service") exit "${FLOOR_ACTIVE:-0}" ;;
  "start --no-block omarchy-mac-powerprofiles-floor.service") exit "${FLOOR_START:-0}" ;;
  "is-enabled --quiet fstrim.timer") exit "${FSTRIM_ENABLED:-0}" ;;
  "is-active --quiet fstrim.timer") exit "${FSTRIM_ACTIVE:-0}" ;;
  "start --no-block fstrim.timer") exit "${FSTRIM_START:-0}" ;;
esac
STUB
printf '#!/bin/bash\n' >"$work/live-bin/NetworkManager"
printf '#!/bin/bash\n' >"$work/live-bin/modprobe"
printf '#!/bin/bash\nexit 1\n' >"$work/live-bin/systemd-notify"
# This fixture exercises speaker recovery, without the host's optional Steam.
printf '#!/bin/bash\nexit 1\n' >"$work/live-bin/pacman"
chmod +x "$work/live-bin/"*
live() { : >"$CALLS"; PATH="$work/live-bin:$PATH" "$work/live-setup" 2>"$work/live-errors"; }
SAFETY_ACTIVE=3 live
grep -Fxq 'reset-failed speakersafetyd.service' "$CALLS" && grep -Fxq 'start speakersafetyd.service' "$CALLS" ||
  fail 'a dead speakersafetyd is reset and started' "$(cat "$CALLS")"
live
! grep -Eq '^(reset-failed|start) speakersafetyd' "$CALLS" || fail 'a running speakersafetyd is left alone'
SAFETY_ENABLED=1 SAFETY_ACTIVE=3 live
! grep -Eq '^(reset-failed|start) speakersafetyd' "$CALLS" || fail 'a disabled speakersafetyd is not started'
SAFETY_ACTIVE=3 SAFETY_START=1 live || fail 'a failed start does not fail setup'
grep -Fq 'speakers stay muted' "$work/live-errors" || fail 'a failed start is reported'
pass 'live setup recovers speakersafetyd from a start-limit'

# Live setup starts an enabled floor that is not running yet, as on an image's
# first boot, without waiting for it. A running one is left alone, and so is a
# disabled or masked one: is-enabled fails for both.
floor=omarchy-mac-powerprofiles-floor.service
FLOOR_ACTIVE=3 live
grep -Fxq "start --no-block $floor" "$CALLS" || fail 'an enabled floor that is not running is started' "$(cat "$CALLS")"
live
! grep -Eq "^start .*$floor" "$CALLS" || fail 'a running floor is left alone'
FLOOR_ENABLED=1 FLOOR_ACTIVE=3 live
! grep -Eq "^start .*$floor" "$CALLS" || fail 'a disabled or masked floor is not started'
FLOOR_ACTIVE=3 FLOOR_START=1 live || fail 'a failed floor start does not fail setup'
grep -Fq 'CPU frequency floor did not start' "$work/live-errors" || fail 'a failed floor start is reported'
pass 'live setup starts an enabled floor without waiting for it'

# Live setup starts an enabled fstrim.timer that is not running yet, without
# waiting for it. A running, disabled, or masked timer is left alone.
fstrim=fstrim.timer
FSTRIM_ACTIVE=3 live
grep -Fxq "start --no-block $fstrim" "$CALLS" || fail 'an enabled fstrim.timer that is not running is started' "$(cat "$CALLS")"
live
! grep -Eq "^start .*$fstrim" "$CALLS" || fail 'a running fstrim.timer is left alone'
FSTRIM_ENABLED=1 FSTRIM_ACTIVE=3 live
! grep -Eq "^start .*$fstrim" "$CALLS" || fail 'a disabled or masked fstrim.timer is not started'
FSTRIM_ACTIVE=3 FSTRIM_START=1 live || fail 'a failed fstrim.timer start does not fail setup'
grep -Fq "weekly TRIM ($fstrim) did not start" "$work/live-errors" || fail 'a failed fstrim.timer start is reported'
pass 'live setup starts an enabled fstrim.timer without waiting for it'

# Failing notch-modprobe-sync or touchid-options --sync warns without aborting
# setup before Wi-Fi and speaker configuration, and setup cleans orphaned
# package-managed Touch ID options when touchid-on is missing.
warn_root="$work/warn-root"
"$ROOT/install" "$warn_root"
mkdir -p "$warn_root/usr/lib/systemd/system" "$warn_root/etc/modprobe.d"
touch "$warn_root/usr/lib/systemd/system/speakersafetyd.service"
printf '%s\n%s\n' \
  "# The owner turned on Touch ID; omarchy-mac's disable-fingerprint removes this." \
  "options apple_sep xart_writes=1 provision_keybag=1" >"$warn_root/etc/modprobe.d/omarchy-mac-touchid.conf"
"$warn_root/usr/bin/omarchy-mac-setup-system" "$warn_root"
[[ ! -e $warn_root/etc/modprobe.d/omarchy-mac-touchid.conf ]] ||
  fail 'setup cleans up an orphaned managed Touch ID options file'

fail_root="$work/fail-sync-root"
"$ROOT/install" "$fail_root"
mkdir -p "$fail_root/usr/lib/systemd/system" "$fail_root/etc/omarchy-mac"
touch "$fail_root/usr/lib/systemd/system/speakersafetyd.service" "$fail_root/etc/omarchy-mac/touchid-on"
printf '#!/bin/bash\nexit 1\n' >"$fail_root/usr/lib/omarchy-mac/notch-modprobe-sync"
printf '#!/bin/bash\nexit 1\n' >"$fail_root/usr/lib/omarchy-mac/touchid-options"
chmod +x "$fail_root/usr/lib/omarchy-mac/notch-modprobe-sync" "$fail_root/usr/lib/omarchy-mac/touchid-options"
: >"$CALLS"
"$fail_root/usr/bin/omarchy-mac-setup-system" "$fail_root" 2>"$work/sync-err" ||
  fail 'sync helper failures do not abort setup' "$(cat "$work/sync-err")"
grep -Fq 'Apple notch modprobe defaults could not be synced' "$work/sync-err" &&
  grep -Fq 'Touch ID modprobe options could not be synced' "$work/sync-err" &&
  grep -q 'enable omarchy-wifi-resume-fix.service' "$CALLS" &&
  grep -q 'preset speakersafetyd.service' "$CALLS" ||
  fail 'sync helper failures warn and continue to Wi-Fi and speaker steps' "$(cat "$work/sync-err"; cat "$CALLS")"
pass 'modprobe sync failures warn without stopping setup and orphaned Touch ID options are cleaned'
