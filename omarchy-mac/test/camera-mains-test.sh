#!/bin/bash
set -euo pipefail
source "$(dirname "$0")/base-test.sh"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
stage="$work/stage"
"$ROOT/install" "$stage"
rule="$stage/usr/lib/udev/rules.d/94-omarchy-mac-camera-mains.rules"
helper="$stage/usr/lib/omarchy-mac/camera-mains"
[[ -x $helper && -f $rule ]] || fail 'stages the camera mains helper and udev rule'
grep -Fxq 'ACTION=="add", SUBSYSTEM=="video4linux", DRIVERS=="apple-isp", RUN+="/usr/lib/omarchy-mac/camera-mains $devnode"' "$rule" ||
  fail 'rule runs the staged helper only for the Apple ISP camera'
if command -v udevadm >/dev/null && udevadm verify --help >/dev/null 2>&1; then
  udevadm verify --resolve-names=never "$rule" >/dev/null || fail 'udev rule verifies'
fi
pass 'stages a udev rule that sets the mains frequency for the Apple ISP camera only'

zoneinfo="$work/usr/share/zoneinfo"
mkdir -p "$zoneinfo/America" "$zoneinfo/Europe" "$zoneinfo/Asia"
printf '#code\tcoordinates\tTZ\tcomments\nUS\t+415100-0873900\tAmerica/Chicago\tCentral (most areas)\nDE\t+5230+01322\tEurope/Berlin\tmost of Germany\nJP\t+353916+1394441\tAsia/Tokyo\n' >"$zoneinfo/zone.tab"
: >"$zoneinfo/America/Chicago"; : >"$zoneinfo/Europe/Berlin"; : >"$zoneinfo/Asia/Tokyo"
# Exercise the helper's Python, intercepting only the kernel call.
cat >"$work/fcntl.py" <<'STUB'
import os, sys
def ioctl(fd, request, data):
    with open(os.environ["SET_LOG"], "a") as log:
        print(sys.argv[1], hex(request), data.hex(), file=log)
    raise OSError("control unavailable")
STUB
mkdir -p "$work/bin"
printf '#!/bin/bash\necho "${PLATFORM:-aarch64-apple}"\n' >"$work/bin/omarchy-hw-platform"
chmod +x "$work/bin/omarchy-hw-platform"
stub_apple_predicate "$work/bin"
export PATH="$work/bin:$PATH" PYTHONPATH="$work" SET_LOG="$work/set.log"
export CAMERA_MAINS_ZONETAB="$zoneinfo/zone.tab" CAMERA_MAINS_LOCALTIME="$work/localtime"

check_zone() {
  : >"$SET_LOG"
  ln -sfn "$zoneinfo/$1" "$work/localtime"
  "$helper" "${2:-/dev/null}" || fail "helper fails the event for $1"
  [[ $(<"$SET_LOG") == "${3:-}" ]] || fail "unexpected camera write for $1" "$(<"$SET_LOG")"
}
write='0xc008561c 1809980002000000'
check_zone America/Chicago /dev/null "/dev/null $write"
check_zone Europe/Berlin
check_zone Asia/Tokyo
PLATFORM=x86 check_zone America/Chicago
check_zone America/Chicago "$work/not-a-device"
check_zone America/Chicago "$zoneinfo/Asia/Tokyo"
CAMERA_MAINS_LOCALTIME="$work/missing" "$helper" /dev/null || fail 'a missing timezone fails the event'
[[ ! -s $SET_LOG ]] || fail 'a missing timezone keeps the default'
pass 'sets 60 Hz only for the timezone of a 60 Hz country'

hook="$stage/usr/share/libalpm/hooks/94-omarchy-mac-camera-mains.hook"
[[ -f $hook ]] || fail 'an install or upgrade must reach existing cameras'
mkdir -p "$work/sys/class/video4linux"/video{0,1}/device "$work/dev" "$work/etc"
ln -s /drivers/uvcvideo "$work/sys/class/video4linux/video0/device/driver"
ln -s /drivers/apple-isp "$work/sys/class/video4linux/video1/device/driver"
ln -s /dev/null "$work/dev/video0"
ln -s /dev/null "$work/dev/video1"
sed -i "s|/sys/|$work/sys/|g; s|\"/dev/|\"$work/dev/|g; s|/etc/udev/|$work/etc/udev/|g" "$helper"
printf '#!/bin/bash\nexit "${CHROOT:-1}"\n' >"$work/bin/systemd-detect-virt"
printf '#!/bin/bash\nexit "${BOOTED:-0}"\n' >"$work/bin/systemd-notify"
chmod +x "$work/bin"/systemd-*
hook_command=$(sed -n "s|^Exec = /usr/bin/sh -c '\(.*\)'$|\1|p" "$hook")
hook_command=${hook_command//\/usr\/lib\/omarchy-mac\/camera-mains/$helper}
sh -c "$hook_command"
[[ $(<"$SET_LOG") == "$work/dev/video1 $write" ]] || fail 'upgrade reaches only the existing Apple ISP camera'
: >"$SET_LOG"
CHROOT=0 sh -c "$hook_command"
BOOTED=1 sh -c "$hook_command"
[[ ! -s $SET_LOG ]] || fail 'offline installs leave cameras alone'
mkdir -p "$work/etc/udev/rules.d"
ln -s /dev/null "$work/etc/udev/rules.d/${rule##*/}"
sh -c "$hook_command"
[[ ! -s $SET_LOG ]] || fail 'upgrade respects a masked rule'
pass 'applies the camera setting on live installs and upgrades'
