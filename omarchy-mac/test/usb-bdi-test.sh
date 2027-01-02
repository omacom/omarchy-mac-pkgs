#!/bin/bash
set -euo pipefail
source "$(dirname "$0")/base-test.sh"

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
"$ROOT/install" "$work/stage"

rule=$work/stage/usr/lib/udev/rules.d/65-omarchy-mac-usb-bdi.rules
hook=$work/stage/usr/share/libalpm/hooks/90-omarchy-mac-usb-bdi.hook
helper=$work/stage/usr/lib/omarchy-mac/usb-bdi-retrigger

[[ -f $rule && ! -L $rule ]] || fail 'missing 65-omarchy-mac-usb-bdi.rules'
[[ -f $hook && ! -L $hook ]] || fail 'missing 90-omarchy-mac-usb-bdi.hook'
[[ -x $helper && $(stat -c %a "$helper") == "755" ]] || fail 'usb-bdi-retrigger is not executable 755'
[[ $(stat -c %a "$rule") == "644" ]] || fail '65-omarchy-mac-usb-bdi.rules does not have mode 644'

grep -Fq 'ACTION=="add|change"' "$rule" || fail 'rule missing add|change action'
grep -Fq 'SUBSYSTEM=="block"' "$rule" || fail 'rule missing SUBSYSTEM==block'
grep -Fq 'ENV{DEVTYPE}=="disk"' "$rule" || fail 'rule missing DEVTYPE==disk'
grep -Fq 'SUBSYSTEMS=="usb"' "$rule" || fail 'rule missing SUBSYSTEMS==usb'
grep -Fq 'ATTR{bdi/max_ratio}="40"' "$rule" || fail 'rule missing bdi/max_ratio=40'
grep -Fq 'ATTR{bdi/strict_limit}="1"' "$rule" || fail 'rule missing bdi/strict_limit=1'
if command -v udevadm >/dev/null && udevadm verify --help >/dev/null 2>&1; then
  udevadm verify --resolve-names=never --no-style "$rule" >/dev/null ||
    fail 'udevadm verify rejected 65-omarchy-mac-usb-bdi.rules'
fi
pass '65-omarchy-mac-usb-bdi.rules stages with mode 644, matches USB block disks, and passes udevadm verify'

grep -Fxq 'Target = usr/lib/udev/rules.d/65-omarchy-mac-usb-bdi.rules' "$hook" ||
  fail 'hook does not target 65-omarchy-mac-usb-bdi.rules'
grep -Fxq 'When = PostTransaction' "$hook" || fail 'hook does not run PostTransaction'
grep -Fq 'systemd-detect-virt --quiet --chroot' "$hook" || fail 'hook missing chroot guard'
grep -Fq '! systemd-notify --booted' "$hook" || fail 'hook missing unbooted-root guard'
grep -Fq '/usr/lib/omarchy-mac/usb-bdi-retrigger' "$hook" || fail 'hook does not call usb-bdi-retrigger'
pass '90-omarchy-mac-usb-bdi.hook has PostTransaction, chroot, and unbooted-root guards'

# Mock sysfs with one USB disk (sda), one internal NVMe disk (nvme0n1), and one virtual zram0.
mock_sys=$work/mock-sys
mock_bin=$work/mock-bin
udev_log=$work/udev.log
mkdir -p "$mock_bin" \
  "$mock_sys/devices/platform/soc/usb1/1-1/host0/target0:0:0/0:0:0:0" \
  "$mock_sys/devices/platform/soc/nvme0/nvme0n1" \
  "$mock_sys/block/sda" \
  "$mock_sys/block/nvme0n1" \
  "$mock_sys/block/zram0"
ln -s "$mock_sys/devices/platform/soc/usb1/1-1/host0/target0:0:0/0:0:0:0" "$mock_sys/block/sda/device"
ln -s "$mock_sys/devices/platform/soc/nvme0/nvme0n1" "$mock_sys/block/nvme0n1/device"

cat >"$mock_bin/udevadm" <<'STUB'
#!/bin/bash
printf '%s\n' "$*" >>"$UDEV_LOG"
exit "${UDEV_RC:-0}"
STUB
cat >"$mock_bin/omarchy-hw-platform" <<'STUB'
#!/bin/bash
echo "${PLATFORM:-aarch64-apple}"
STUB
stub_apple_predicate "$mock_bin"
chmod +x "$mock_bin/udevadm" "$mock_bin/omarchy-hw-platform"

# Off Apple Silicon, helper exits 0 without touching udevadm.
: >"$udev_log"
PATH="$mock_bin:$PATH" PLATFORM=x86 OMARCHY_SYS_ROOT=$mock_sys UDEV_LOG=$udev_log "$helper"
[[ ! -s $udev_log ]] || fail 'retrigger ran udevadm off Apple Silicon' "$(<"$udev_log")"

: >"$udev_log"
PATH="$mock_bin:$PATH" OMARCHY_SYS_ROOT=$mock_sys UDEV_LOG=$udev_log "$helper"
expected=$'control --reload\ntrigger --action=change --sysname-match=sda --subsystem-match=block'
[[ $(<"$udev_log") == "$expected" ]] || fail 'retrigger did not reload and target only USB disk sda' "$(<"$udev_log")"

# Without any USB disk present, helper does nothing and skips udevadm entirely.
rm -rf "$mock_sys/block/sda"
: >"$udev_log"
PATH="$mock_bin:$PATH" OMARCHY_SYS_ROOT=$mock_sys UDEV_LOG=$udev_log "$helper"
[[ ! -s $udev_log ]] || fail 'retrigger ran udevadm when no USB disks were present' "$(<"$udev_log")"

# Even if udevadm returns non-zero, helper still exits 0 so pacman never fails.
mkdir -p "$mock_sys/block/sdb"
ln -s "$mock_sys/devices/platform/soc/usb1/1-1/host0/target0:0:0/0:0:0:0" "$mock_sys/block/sdb/device"
PATH="$mock_bin:$PATH" OMARCHY_SYS_ROOT=$mock_sys UDEV_LOG=$udev_log UDEV_RC=1 "$helper"
pass 'usb-bdi-retrigger reloads and triggers only USB disks, skips when absent, and never fails'
