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
cat >"$work/python" <<'STUB'
#!/bin/bash
printf '%s\n' "$2" >>"$SET_LOG"
cat >/dev/null
STUB
chmod +x "$work/python"
mkdir -p "$work/bin"
printf '#!/bin/bash\necho aarch64-apple\n' >"$work/bin/omarchy-hw-platform"
chmod +x "$work/bin/omarchy-hw-platform"
stub_apple_predicate "$work/bin"
export PATH="$work/bin:$PATH"
export CAMERA_MAINS_ZONETAB="$zoneinfo/zone.tab" CAMERA_MAINS_PYTHON="$work/python" SET_LOG="$work/set.log"

run() { # zone -> number of 60 Hz writes
  : >"$SET_LOG"
  ln -sfn "$zoneinfo/$1" "$work/localtime"
  CAMERA_MAINS_LOCALTIME="$work/localtime" "$helper" /dev/null || fail "helper fails the event for $1"
  wc -l <"$SET_LOG"
}
[[ $(run America/Chicago) == 1 ]] || fail 'a 60 Hz country sets 60 Hz'
[[ $(run Europe/Berlin) == 0 ]] || fail 'a 50 Hz country keeps the default'
[[ $(run Asia/Tokyo) == 0 ]] || fail 'Japan keeps the default'
: >"$SET_LOG"
CAMERA_MAINS_LOCALTIME="$work/missing" "$helper" /dev/null || fail 'a missing timezone fails the event'
[[ ! -s $SET_LOG ]] || fail 'a missing timezone keeps the default'
CAMERA_MAINS_LOCALTIME="$work/localtime" "$helper" "$work/not-a-device" || fail 'a missing device fails the event'
[[ ! -s $SET_LOG ]] || fail 'a missing device writes nothing'
pass 'sets 60 Hz only for the timezone of a 60 Hz country'
