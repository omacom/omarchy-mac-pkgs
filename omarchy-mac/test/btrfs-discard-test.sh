#!/bin/bash
set -euo pipefail
source "$(dirname "$0")/base-test.sh"

stage=$(mktemp -d)
trap 'rm -rf "$stage"' EXIT
"$ROOT/install" "$stage"

dropin=$stage/usr/lib/systemd/system/fstrim.timer.d/10-omarchy-mac.conf
unit=$stage/usr/lib/systemd/system/omarchy-mac-btrfs-discard.service
wants=$stage/usr/lib/systemd/system/multi-user.target.wants/omarchy-mac-btrfs-discard.service
helper=$stage/usr/lib/omarchy-mac/btrfs-discard-tune

[[ -f $dropin ]] || fail 'missing fstrim.timer.d/10-omarchy-mac.conf'
[[ -f $unit ]] || fail 'missing omarchy-mac-btrfs-discard.service'
[[ -L $wants ]] || fail 'missing multi-user.target.wants/omarchy-mac-btrfs-discard.service'
[[ $(readlink "$wants") == '../omarchy-mac-btrfs-discard.service' ]] || fail 'bad wants symlink target'
[[ -x $helper ]] || fail 'btrfs-discard-tune is not executable'

grep -qx 'OnCalendar=' "$dropin" || fail 'drop-in does not reset OnCalendar'
grep -qx 'OnCalendar=daily' "$dropin" || fail 'drop-in missing OnCalendar=daily'
grep -qx 'OnBootSec=45s' "$dropin" || fail 'drop-in missing OnBootSec=45s'
grep -qx 'RandomizedDelaySec=0' "$dropin" || fail 'drop-in missing RandomizedDelaySec=0'
grep -qx 'Type=oneshot' "$unit" || fail 'btrfs-discard unit is not oneshot'
grep -qx 'ExecCondition=/usr/bin/omarchy-hw-apple-silicon' "$unit" || fail 'btrfs-discard unit missing ExecCondition'
grep -qx 'ExecStart=/usr/lib/omarchy-mac/btrfs-discard-tune' "$unit" || fail 'btrfs-discard unit ExecStart mismatch'
pass 'fstrim boot/daily drop-in and btrfs-discard oneshot unit stage cleanly'

if command -v systemd-analyze >/dev/null; then
  stub_systemd_boot_targets "$stage"
  mkdir -p "$stage/usr/bin"
  printf '#!/bin/sh\nexit 0\n' >"$stage/usr/bin/omarchy-hw-apple-silicon"
  chmod +x "$stage/usr/bin/omarchy-hw-apple-silicon"
  cat >"$stage/usr/lib/systemd/system/fstrim.service" <<'UNIT'
[Unit]
Description=Discard unused blocks on filesystems from /etc/fstab

[Service]
Type=oneshot
ExecStart=/usr/bin/true
UNIT
  cat >"$stage/usr/lib/systemd/system/fstrim.timer" <<'UNIT'
[Unit]
Description=Discard unused blocks once a week

[Timer]
OnCalendar=weekly
AccuracySec=1h
Persistent=true
RandomizedDelaySec=6000

[Install]
WantedBy=timers.target
UNIT
  printf '[Service]\nExecStart=sh -c true\n' >"$stage/usr/lib/systemd/system/probe.service"
  if verify=$(systemd-analyze --root="$stage" verify --man=no \
        /usr/lib/systemd/system/omarchy-mac-btrfs-discard.service \
        /usr/lib/systemd/system/fstrim.timer 2>&1) && [[ -z $verify ]]; then
    pass 'systemd accepts omarchy-mac-btrfs-discard.service and fstrim.timer drop-in without warnings'
  elif probe=$(systemd-analyze --root="$stage" verify --man=no /usr/lib/systemd/system/probe.service 2>&1) && [[ -z $probe ]]; then
    fail 'systemd accepts omarchy-mac-btrfs-discard.service and fstrim.timer drop-in without warnings' "$verify"
  else
    pass 'systemd-analyze cannot verify units here; unit verification not run'
  fi
fi

# Build mock /sys tree:
# - uuid-luks-delay: dm-0 -> slave nvme0n1p6 -> nvme0n1 -> driver nvme-apple (with delay knobs)
# - uuid-luks-stock: dm-1 -> slave nvme0n1p7 -> nvme0n1 -> driver nvme-apple (stock kernel, no delay knobs)
# - uuid-usb:        sda1 -> sda -> driver usb-storage (must stay untouched)
# - uuid-mixed:      dm-0 + sda1 (mixed Apple NVMe + USB Btrfs devices, must stay untouched)
# - uuid-mixed-dm:   dm-2 -> slaves nvme0n1p6 + sda1 (stacked LVM/RAID spanning Apple NVMe + USB, must stay untouched)
mock_sys=$stage/mock-sys
mock_bin=$stage/mock-bin
mkdir -p "$mock_bin" \
  "$mock_sys/bus/platform/drivers/nvme-apple" \
  "$mock_sys/bus/usb/drivers/usb-storage" \
  "$mock_sys/class/block/dm-0/slaves" \
  "$mock_sys/class/block/dm-1/slaves" \
  "$mock_sys/class/block/dm-2/slaves" \
  "$mock_sys/class/block/nvme0n1/device/device" \
  "$mock_sys/class/block/nvme0n1p6" \
  "$mock_sys/class/block/nvme0n1p7" \
  "$mock_sys/class/block/sda/device" \
  "$mock_sys/class/block/sda1" \
  "$mock_sys/fs/btrfs/uuid-luks-delay/devices" \
  "$mock_sys/fs/btrfs/uuid-luks-delay/discard" \
  "$mock_sys/fs/btrfs/uuid-luks-stock/devices" \
  "$mock_sys/fs/btrfs/uuid-luks-stock/discard" \
  "$mock_sys/fs/btrfs/uuid-usb/devices" \
  "$mock_sys/fs/btrfs/uuid-usb/discard" \
  "$mock_sys/fs/btrfs/uuid-mixed/devices" \
  "$mock_sys/fs/btrfs/uuid-mixed/discard" \
  "$mock_sys/fs/btrfs/uuid-mixed-dm/devices" \
  "$mock_sys/fs/btrfs/uuid-mixed-dm/discard"

printf '#!/bin/bash\necho aarch64-apple\n' >"$mock_bin/omarchy-hw-platform"
chmod +x "$mock_bin/omarchy-hw-platform"
stub_apple_predicate "$mock_bin"

ln -s "$mock_sys/bus/platform/drivers/nvme-apple" "$mock_sys/class/block/nvme0n1/device/device/driver"
ln -s "$mock_sys/bus/usb/drivers/usb-storage" "$mock_sys/class/block/sda/device/driver"
ln -s "$mock_sys/class/block/nvme0n1p6" "$mock_sys/class/block/dm-0/slaves/nvme0n1p6"
ln -s "$mock_sys/class/block/nvme0n1p7" "$mock_sys/class/block/dm-1/slaves/nvme0n1p7"
ln -s "$mock_sys/class/block/nvme0n1p6" "$mock_sys/class/block/dm-2/slaves/nvme0n1p6"
ln -s "$mock_sys/class/block/sda1" "$mock_sys/class/block/dm-2/slaves/sda1"
ln -s "$mock_sys/class/block/dm-0" "$mock_sys/fs/btrfs/uuid-luks-delay/devices/dm-0"
ln -s "$mock_sys/class/block/dm-1" "$mock_sys/fs/btrfs/uuid-luks-stock/devices/dm-1"
ln -s "$mock_sys/class/block/sda1" "$mock_sys/fs/btrfs/uuid-usb/devices/sda1"
ln -s "$mock_sys/class/block/dm-0" "$mock_sys/fs/btrfs/uuid-mixed/devices/dm-0"
ln -s "$mock_sys/class/block/sda1" "$mock_sys/fs/btrfs/uuid-mixed/devices/sda1"
ln -s "$mock_sys/class/block/dm-2" "$mock_sys/fs/btrfs/uuid-mixed-dm/devices/dm-2"

for u in uuid-luks-delay uuid-luks-stock uuid-usb uuid-mixed uuid-mixed-dm; do
  printf '1000\n' >"$mock_sys/fs/btrfs/$u/discard/iops_limit"
  printf '1024\n' >"$mock_sys/fs/btrfs/$u/discard/kbps_limit"
  printf '67108864\n' >"$mock_sys/fs/btrfs/$u/discard/max_discard_size"
done
printf '120000\n' >"$mock_sys/fs/btrfs/uuid-luks-delay/discard/discard_delay_ms"
printf '10000\n' >"$mock_sys/fs/btrfs/uuid-luks-delay/discard/discard_unused_delay_ms"
printf '120000\n' >"$mock_sys/fs/btrfs/uuid-usb/discard/discard_delay_ms"

PATH="$mock_bin:$PATH" OMARCHY_SYS_ROOT=$mock_sys "$helper"

[[ $(<"$mock_sys/fs/btrfs/uuid-luks-delay/discard/iops_limit") == 0 ]] || fail 'delay uuid iops_limit not 0'
[[ $(<"$mock_sys/fs/btrfs/uuid-luks-delay/discard/kbps_limit") == 0 ]] || fail 'delay uuid kbps_limit not 0'
[[ $(<"$mock_sys/fs/btrfs/uuid-luks-delay/discard/max_discard_size") == 0 ]] || fail 'delay uuid max_discard_size not 0'
[[ $(<"$mock_sys/fs/btrfs/uuid-luks-delay/discard/discard_delay_ms") == 1000 ]] || fail 'delay uuid discard_delay_ms not 1000'
[[ $(<"$mock_sys/fs/btrfs/uuid-luks-delay/discard/discard_unused_delay_ms") == 100 ]] || fail 'delay uuid discard_unused_delay_ms not 100'

[[ $(<"$mock_sys/fs/btrfs/uuid-luks-stock/discard/iops_limit") == 0 ]] || fail 'stock uuid iops_limit not 0'
[[ $(<"$mock_sys/fs/btrfs/uuid-luks-stock/discard/kbps_limit") == 0 ]] || fail 'stock uuid kbps_limit not 0'
[[ $(<"$mock_sys/fs/btrfs/uuid-luks-stock/discard/max_discard_size") == 0 ]] || fail 'stock uuid max_discard_size not 0'

for u in uuid-usb uuid-mixed uuid-mixed-dm; do
  [[ $(<"$mock_sys/fs/btrfs/$u/discard/iops_limit") == 1000 ]] || fail "$u iops_limit modified"
  [[ $(<"$mock_sys/fs/btrfs/$u/discard/kbps_limit") == 1024 ]] || fail "$u kbps_limit modified"
  [[ $(<"$mock_sys/fs/btrfs/$u/discard/max_discard_size") == 67108864 ]] || fail "$u max_discard_size modified"
done
[[ $(<"$mock_sys/fs/btrfs/uuid-usb/discard/discard_delay_ms") == 120000 ]] || fail 'usb uuid discard_delay_ms modified'
pass 'btrfs-discard-tune configures Apple ANS2 Btrfs mounts via LUKS dm-crypt and ignores non-Apple or mixed drives'

# Non-Apple platform must be a no-op
printf '#!/bin/bash\necho x86_64\n' >"$mock_bin/omarchy-hw-platform"
printf '1000\n' >"$mock_sys/fs/btrfs/uuid-luks-delay/discard/iops_limit"
PATH="$mock_bin:$PATH" OMARCHY_SYS_ROOT=$mock_sys "$helper"
[[ $(<"$mock_sys/fs/btrfs/uuid-luks-delay/discard/iops_limit") == 1000 ]] || fail 'ran on non-Apple platform'
pass 'btrfs-discard-tune is a no-op off Apple Silicon'
