#!/bin/bash
set -euo pipefail
source "$(dirname "$0")/base-test.sh"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
stage="$work/stage"
"$ROOT/install" "$stage"
rule="$stage/usr/lib/udev/rules.d/94-omarchy-mac-camera-mains.rules"
helper="$stage/usr/lib/omarchy-mac/camera-mains"
units="$stage/usr/lib/systemd/system"
timer_unit="$units/omarchy-mac-camera-mains.timer"
service_unit="$units/omarchy-mac-camera-mains.service"
wants_link="$units/multi-user.target.wants/omarchy-mac-camera-mains.timer"
[[ -x $helper && -f $rule && -f $timer_unit && -f $service_unit ]] ||
  fail 'stages the camera mains helper, udev rule and timezone watcher units'
[[ $(readlink "$wants_link") == "../omarchy-mac-camera-mains.timer" ]] ||
  fail 'enables the timezone timer through multi-user.target.wants'
grep -Fxq 'ACTION=="add", SUBSYSTEM=="video4linux", DRIVERS=="apple-isp", RUN+="/usr/lib/omarchy-mac/camera-mains $devnode"' "$rule" ||
  fail 'rule runs the staged helper only for the Apple ISP camera'
grep -Fxq 'OnTimezoneChange=yes' "$timer_unit" ||
  fail 'timer reacts to timezone changes'
for line in 'Type=oneshot' 'ExecCondition=/usr/bin/omarchy-hw-apple-silicon' \
  'ExecStart=/usr/lib/omarchy-mac/camera-mains --present' 'TimeoutStartSec=30s'; do
  grep -Fxq "$line" "$service_unit" || fail "missing service directive: $line"
done
if command -v udevadm >/dev/null && udevadm verify --help >/dev/null 2>&1; then
  udevadm verify --resolve-names=never "$rule" >/dev/null || fail 'udev rule verifies'
fi
if command -v systemd-analyze >/dev/null; then
  stub_systemd_boot_targets "$stage"
  printf '#!/bin/sh\nexit 0\n' >"$stage/usr/bin/omarchy-hw-apple-silicon"
  chmod +x "$stage/usr/bin/omarchy-hw-apple-silicon"
  systemd-analyze --root="$stage" verify --man=no \
    /usr/lib/systemd/system/omarchy-mac-camera-mains.timer \
    /usr/lib/systemd/system/omarchy-mac-camera-mains.service
fi
pass 'stages the Apple ISP udev rule and verified timezone units'

zoneinfo="$work/usr/share/zoneinfo"
mkdir -p "$zoneinfo/Africa" "$zoneinfo/America" "$zoneinfo/Europe" "$zoneinfo/Asia" "$zoneinfo/Pacific" "$zoneinfo/US" "$zoneinfo/Etc"
cat >"$zoneinfo/zone.tab" <<'ZONES'
#code	coordinates	TZ	comments
US	+415100-0873900	America/Chicago	Central (most areas)
US	+404251-0740023	America/New_York	Eastern (most areas)
AI	+1812-06304	America/Anguilla
MS	+1643-06213	America/Montserrat
SX	+180305-0630250	America/Lower_Princes
MF	+1804-06305	America/Marigot
BL	+1753-06251	America/St_Barthelemy
LR	+0618-01047	Africa/Monrovia
PR	+182806-0660622	America/Puerto_Rico
GP	+1614-06132	America/Guadeloupe
DE	+5230+01322	Europe/Berlin	most of Germany
JP	+353916+1394441	Asia/Tokyo
KP	+3901+12545	Asia/Pyongyang
PF	-1732-14934	Pacific/Tahiti
ZONES
for z in America/Chicago America/New_York America/Anguilla America/Montserrat \
  America/Marigot America/St_Barthelemy Africa/Monrovia \
  America/Lower_Princes America/Puerto_Rico Europe/Berlin Asia/Tokyo \
  Asia/Pyongyang Pacific/Tahiti Etc/UTC; do
  : >"$zoneinfo/$z"
done
# Symlinked alias, unambiguous hardlinked alias, and conflicting hardlink group.
ln -s ../America/Chicago "$zoneinfo/US/Central"
ln "$zoneinfo/America/New_York" "$zoneinfo/US/Eastern"
ln "$zoneinfo/America/Puerto_Rico" "$zoneinfo/America/Guadeloupe"
ln "$zoneinfo/America/Puerto_Rico" "$zoneinfo/America/Ambiguous_Alias"

# Exercise the helper's Python, intercepting only kernel open/ioctl calls.
cat >"$work/fcntl.py" <<'STUB'
import errno, os, sys
def ioctl(fd, request, data):
    with open(os.environ["SET_LOG"], "a") as log:
        print(sys.argv[1], hex(request), data.hex(), file=log)
    code = os.environ.get("IOCTL_ERRNO", "")
    if code:
        num = getattr(errno, code)
        raise OSError(num, os.strerror(num))
STUB
cat >"$work/sitecustomize.py" <<'STUB'
import errno, os
_real_open = os.open
def _fake_open(path, flags, *args, **kwargs):
    code = os.environ.get("OPEN_ERRNO", "")
    if code and path == os.environ.get("OPEN_FAIL_PATH"):
        num = getattr(errno, code)
        raise OSError(num, os.strerror(num))
    return _real_open(path, flags, *args, **kwargs)
os.open = _fake_open
STUB

mkdir -p "$work/bin"
printf '#!/bin/bash\necho "${PLATFORM:-aarch64-apple}"\n' >"$work/bin/omarchy-hw-platform"
chmod +x "$work/bin/omarchy-hw-platform"
stub_apple_predicate "$work/bin"
export PATH="$work/bin:$PATH" PYTHONPATH="$work" SET_LOG="$work/set.log"
export CAMERA_MAINS_ZONETAB="$zoneinfo/zone.tab" CAMERA_MAINS_LOCALTIME="$work/localtime"

check_zone() {
  local zone=$1 dev=${2:-/dev/null} expected=${3:-}
  : >"$SET_LOG"
  ln -sfn "$zoneinfo/$zone" "$work/localtime"
  err=$("$helper" "$dev" 2>&1) || fail "helper fails the event for $zone"
  [[ -z $err ]] || fail "unexpected stderr for $zone" "$err"
  [[ $(<"$SET_LOG") == "$expected" ]] || fail "unexpected camera write for $zone" "$(<"$SET_LOG")"
}
write50='0xc008561c 1809980001000000'
write60='0xc008561c 1809980002000000'
check_zone America/Chicago /dev/null "/dev/null $write60"
check_zone America/Anguilla /dev/null "/dev/null $write60"
check_zone America/Montserrat /dev/null "/dev/null $write60"
check_zone America/Lower_Princes /dev/null "/dev/null $write60"
check_zone America/Marigot /dev/null "/dev/null $write60"
check_zone America/St_Barthelemy /dev/null "/dev/null $write60"
check_zone Africa/Monrovia /dev/null "/dev/null $write50"
check_zone US/Central /dev/null "/dev/null $write60"
check_zone US/Eastern /dev/null "/dev/null $write60"
check_zone America/Puerto_Rico /dev/null "/dev/null $write60"
check_zone America/Guadeloupe /dev/null "/dev/null $write50"
check_zone Europe/Berlin /dev/null "/dev/null $write50"
check_zone Asia/Tokyo /dev/null "/dev/null $write50"
check_zone Asia/Pyongyang /dev/null "/dev/null $write50"
check_zone Pacific/Tahiti /dev/null "/dev/null $write50"
check_zone Etc/UTC /dev/null ""
check_zone America/Ambiguous_Alias /dev/null ""
PLATFORM=x86 check_zone America/Chicago /dev/null ""
check_zone America/Chicago "$work/not-a-device" ""
check_zone America/Chicago "$zoneinfo/Asia/Tokyo" ""
CAMERA_MAINS_LOCALTIME="$work/missing" "$helper" /dev/null || fail 'a missing timezone fails the event'
[[ ! -s $SET_LOG ]] || fail 'a missing timezone keeps the default'
pass 'sets 60 Hz and 50 Hz from zone.tab and alias links while leaving UTC and ambiguous zones alone'

# Older firmware (EINVAL/ENOTTY) stays quiet; real failures log one warning and exit 0.
ln -sfn "$zoneinfo/America/Chicago" "$work/localtime"
for quiet in EINVAL ENOTTY; do
  : >"$SET_LOG"
  err=$(IOCTL_ERRNO="$quiet" "$helper" /dev/null 2>&1) || fail "helper failed on $quiet"
  [[ -z $err && $(<"$SET_LOG") == "/dev/null $write60" ]] || fail "$quiet should stay quiet" "$err"
done
for loud in EBUSY EIO; do
  : >"$SET_LOG"
  err=$(IOCTL_ERRNO="$loud" "$helper" /dev/null 2>&1) || fail "helper failed on $loud"
  lines=$(printf '%s\n' "$err" | wc -l)
  [[ -n $err && $lines == 1 && $err == *"camera-mains: /dev/null:"* ]] || fail "$loud should warn once" "$err"
done
: >"$SET_LOG"
err=$(OPEN_ERRNO=EACCES OPEN_FAIL_PATH=/dev/null "$helper" /dev/null 2>&1) || fail 'helper failed on open error'
lines=$(printf '%s\n' "$err" | wc -l)
[[ -n $err && $lines == 1 && $err == *"camera-mains: /dev/null:"* && ! -s $SET_LOG ]] ||
  fail 'open error should warn once without calling ioctl' "$err"
pass 'keeps EINVAL/ENOTTY quiet and warns once on real device errors while exiting 0'

hook="$stage/usr/share/libalpm/hooks/94-omarchy-mac-camera-mains.hook"
[[ -f $hook ]] || fail 'an install or upgrade must reach existing cameras'
mkdir -p "$work/sys/class/video4linux"/video{0,1}/device "$work/dev" "$work/etc" "$work/run"
ln -s /drivers/uvcvideo "$work/sys/class/video4linux/video0/device/driver"
ln -s /drivers/apple-isp "$work/sys/class/video4linux/video1/device/driver"
ln -s /dev/null "$work/dev/video0"
ln -s /dev/null "$work/dev/video1"
sed -i "s|/sys/|$work/sys/|g; s|\"/dev/|\"$work/dev/|g; s|/etc/udev/|$work/etc/udev/|g; s|/run/udev/|$work/run/udev/|g" "$helper"
printf '#!/bin/bash\nexit "${CHROOT:-1}"\n' >"$work/bin/systemd-detect-virt"
printf '#!/bin/bash\nexit "${BOOTED:-0}"\n' >"$work/bin/systemd-notify"
printf '#!/bin/bash\necho "systemctl $*" >>"$SYSTEMCTL_LOG"\n' >"$work/bin/systemctl"
chmod +x "$work/bin"/systemd-* "$work/bin/systemctl"
export SYSTEMCTL_LOG="$work/systemctl.log"
hook_command=$(sed -n "s|^Exec = /usr/bin/sh -c '\(.*\)'$|\1|p" "$hook")
hook_command=${hook_command//\/usr\/lib\/omarchy-mac\/camera-mains/$helper}
: >"$SET_LOG"; : >"$SYSTEMCTL_LOG"
sh -c "$hook_command"
[[ $(<"$SET_LOG") == "$work/dev/video1 $write60" ]] || fail 'upgrade reaches only the existing Apple ISP camera'
grep -Fxq 'systemctl --quiet start omarchy-mac-camera-mains.timer' "$SYSTEMCTL_LOG" ||
  fail 'upgrade starts the timezone timer on live boots'
# Only a busy camera needs another attempt after the stream ends.
status=0
IOCTL_ERRNO=EBUSY "$helper" --present 2>"$work/busy.log" || status=$?
(( status != 0 )) && grep -Fxq "RestartForceExitStatus=$status" "$service_unit" || fail 'a busy camera must request a retry from the service' "status=$status"
IOCTL_ERRNO=EIO "$helper" --present 2>"$work/io.log" || fail 'a permanent error must not start a retry loop'
IOCTL_ERRNO=EBUSY sh -c "$hook_command" 2>"$work/upgrade.log" || fail 'a busy camera must not fail the upgrade'
grep -Fxq 'systemctl --quiet --no-block start omarchy-mac-camera-mains.service' "$SYSTEMCTL_LOG" ||
  fail 'a busy upgrade hands the retry to the service'
pass 'retries a busy camera after timezone changes and upgrades without blocking pacman'

# Switching timezone to a 50 Hz country and re-running --present resets to 50 Hz.
: >"$SET_LOG"
ln -sfn "$zoneinfo/Europe/Berlin" "$work/localtime"
"$helper" --present
[[ $(<"$SET_LOG") == "$work/dev/video1 $write50" ]] || fail 'switching to a 50 Hz country sets 50 Hz'
: >"$SET_LOG"; : >"$SYSTEMCTL_LOG"
CHROOT=0 sh -c "$hook_command"
BOOTED=1 sh -c "$hook_command"
[[ ! -s $SET_LOG && ! -s $SYSTEMCTL_LOG ]] || fail 'offline installs leave cameras and systemd alone'
mkdir -p "$work/etc/udev/rules.d"
ln -s /dev/null "$work/etc/udev/rules.d/${rule##*/}"
"$helper" --present
[[ ! -s $SET_LOG ]] || fail 'respects an /etc/udev/rules.d mask'
rm "$work/etc/udev/rules.d/${rule##*/}"
mkdir -p "$work/run/udev/rules.d"
ln -s /dev/null "$work/run/udev/rules.d/${rule##*/}"
"$helper" --present
[[ ! -s $SET_LOG ]] || fail 'respects a /run/udev/rules.d mask'
pass 'applies 60/50 Hz on upgrades and timezone switches and respects /etc and /run rule masks'
