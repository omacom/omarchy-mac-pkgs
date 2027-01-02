#!/bin/bash
set -euo pipefail
source "$(dirname "$0")/base-test.sh"

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
"$ROOT/install" "$work/stage"

rule=$work/stage/usr/lib/udev/rules.d/65-omarchy-mac-usb-bdi.rules
unit=$work/stage/usr/lib/systemd/system/omarchy-mac-usb-bdi-btrfs@.service
helper=$work/stage/usr/lib/omarchy-mac/usb-bdi-apply

[[ -f $rule && ! -L $rule ]] || fail 'missing 65-omarchy-mac-usb-bdi.rules'
[[ -f $unit && ! -L $unit ]] || fail 'missing omarchy-mac-usb-bdi-btrfs@.service'
[[ ! -e $work/stage/usr/share/libalpm/hooks/90-omarchy-mac-usb-bdi.hook ]] ||
  fail '90-omarchy-mac-usb-bdi.hook should not be shipped (35-systemd-udev-reload.hook sends change)'
[[ -x $helper && $(stat -c %a "$helper" 2>/dev/null || stat -f %Lp "$helper") == "755" ]] ||
  fail 'usb-bdi-apply is not executable 755'
[[ $(stat -c %a "$rule" 2>/dev/null || stat -f %Lp "$rule") == "644" ]] ||
  fail '65-omarchy-mac-usb-bdi.rules does not have mode 644'
[[ ! -e $work/stage/usr/lib/omarchy-mac/usb-bdi-retrigger ]] ||
  fail 'obsolete usb-bdi-retrigger helper must not be shipped'

grep -Fxq 'ACTION=="add|change", SUBSYSTEM=="block", ENV{DEVTYPE}=="disk", SUBSYSTEMS=="usb", ATTR{bdi/max_ratio}="40", ATTR{bdi/strict_limit}="1"' "$rule" ||
  fail 'rule missing active USB physical disk BDI cap'
grep -Fxq 'ACTION=="add|change", SUBSYSTEM=="block", KERNEL=="dm-[0-9]*", RUN+="/usr/lib/omarchy-mac/usb-bdi-apply dm %k"' "$rule" ||
  fail 'rule missing active device-mapper helper dispatch'
grep -Fxq 'ACTION=="add|change", SUBSYSTEM=="bdi", KERNEL=="btrfs-*", TAG+="systemd", ENV{SYSTEMD_WANTS}+="omarchy-mac-usb-bdi-btrfs@%k.service"' "$rule" ||
  fail 'rule missing active asynchronous Btrfs systemd dispatch'
if command -v udevadm >/dev/null && udevadm verify --help >/dev/null 2>&1; then
  udevadm verify --resolve-names=never --no-style "$rule" >/dev/null ||
    fail 'udevadm verify rejected 65-omarchy-mac-usb-bdi.rules'
fi
pass '65-omarchy-mac-usb-bdi.rules covers USB disks, dm-crypt/LVM, and async Btrfs dispatch and passes udevadm verify'

for line in \
  'After=local-fs.target' \
  'Type=oneshot' \
  'ExecCondition=/usr/bin/omarchy-hw-apple-silicon' \
  'ExecStart=/usr/lib/omarchy-mac/usb-bdi-apply btrfs %i' \
  'TimeoutStartSec=30s'; do
  grep -Fxq "$line" "$unit" || fail "missing service directive: $line"
done
if command -v systemd-analyze >/dev/null; then
  stub_systemd_boot_targets "$work/stage"
  printf '#!/bin/sh\nexit 0\n' >"$work/stage/usr/bin/omarchy-hw-apple-silicon"
  chmod +x "$work/stage/usr/bin/omarchy-hw-apple-silicon"
  systemd-analyze --root="$work/stage" verify --man=no "/usr/lib/systemd/system/omarchy-mac-usb-bdi-btrfs@btrfs-1.service"
fi
pass 'omarchy-mac-usb-bdi-btrfs@.service stages cleanly and passes systemd-analyze verify'

# Build mock sysfs covering internal NVMe, internal LUKS+Btrfs, plain USB disk,
# LUKS-on-USB (dm-2), stacked LUKS+LVM-on-USB (dm-3 -> dm-2), plain Btrfs on USB
# (btrfs-2), LUKS+Btrfs on USB (btrfs-3), and virtual zram0.
mock_sys=$work/mock-sys
mock_bin=$work/mock-bin
udev_log=$work/udev.log
mkdir -p "$mock_bin"

init_bdi() {
  local dir=$1
  mkdir -p "$dir"
  printf '100\n' >"$dir/max_ratio"
  printf '0\n' >"$dir/strict_limit"
}

seed_mock_sysfs() {
  rm -rf "$mock_sys"
  local usb_dev=$mock_sys/devices/platform/soc/usb1/1-1/host0/target0:0:0/0:0:0:0
  local nvme_dev=$mock_sys/devices/platform/soc/27bcc0000.nvme/nvme/nvme0
  mkdir -p \
    "$usb_dev/block/sda/sda1" \
    "$nvme_dev/nvme0n1/nvme0n1p6" \
    "$mock_sys/devices/virtual/block/dm-0/slaves" \
    "$mock_sys/devices/virtual/block/dm-2/slaves" \
    "$mock_sys/devices/virtual/block/dm-3/slaves" \
    "$mock_sys/devices/virtual/block/zram0" \
    "$mock_sys/block" \
    "$mock_sys/fs/btrfs/uuid-root/devices" \
    "$mock_sys/fs/btrfs/uuid-usb-plain/devices" \
    "$mock_sys/fs/btrfs/uuid-usb-luks/devices"

  init_bdi "$mock_sys/devices/virtual/bdi/8:0"
  init_bdi "$mock_sys/devices/virtual/bdi/259:0"
  init_bdi "$mock_sys/devices/virtual/bdi/252:0"
  init_bdi "$mock_sys/devices/virtual/bdi/252:2"
  init_bdi "$mock_sys/devices/virtual/bdi/252:3"
  init_bdi "$mock_sys/devices/virtual/bdi/251:0"
  init_bdi "$mock_sys/devices/virtual/bdi/btrfs-1"
  init_bdi "$mock_sys/devices/virtual/bdi/btrfs-2"
  init_bdi "$mock_sys/devices/virtual/bdi/btrfs-3"

  ln -s "$mock_sys/devices/virtual/bdi/8:0" "$usb_dev/block/sda/bdi"
  ln -s "$mock_sys/devices/virtual/bdi/259:0" "$nvme_dev/nvme0n1/bdi"
  ln -s "$mock_sys/devices/virtual/bdi/252:0" "$mock_sys/devices/virtual/block/dm-0/bdi"
  ln -s "$mock_sys/devices/virtual/bdi/252:2" "$mock_sys/devices/virtual/block/dm-2/bdi"
  ln -s "$mock_sys/devices/virtual/bdi/252:3" "$mock_sys/devices/virtual/block/dm-3/bdi"
  ln -s "$mock_sys/devices/virtual/bdi/251:0" "$mock_sys/devices/virtual/block/zram0/bdi"

  ln -s "$usb_dev/block/sda" "$mock_sys/block/sda"
  ln -s "$nvme_dev/nvme0n1" "$mock_sys/block/nvme0n1"
  ln -s "$mock_sys/devices/virtual/block/dm-0" "$mock_sys/block/dm-0"
  ln -s "$mock_sys/devices/virtual/block/dm-2" "$mock_sys/block/dm-2"
  ln -s "$mock_sys/devices/virtual/block/dm-3" "$mock_sys/block/dm-3"
  ln -s "$mock_sys/devices/virtual/block/zram0" "$mock_sys/block/zram0"

  # dm-0 -> internal NVMe partition; dm-2 -> USB partition; dm-3 -> dm-2 (stacked).
  ln -s "$nvme_dev/nvme0n1/nvme0n1p6" "$mock_sys/devices/virtual/block/dm-0/slaves/nvme0n1p6"
  ln -s "$usb_dev/block/sda/sda1" "$mock_sys/devices/virtual/block/dm-2/slaves/sda1"
  ln -s "$mock_sys/devices/virtual/block/dm-2" "$mock_sys/devices/virtual/block/dm-3/slaves/dm-2"

  # Btrfs filesystems: root on dm-0 (NVMe), plain USB on sda1, LUKS USB on dm-2.
  ln -s "$mock_sys/devices/virtual/bdi/btrfs-1" "$mock_sys/fs/btrfs/uuid-root/bdi"
  ln -s "$mock_sys/devices/virtual/block/dm-0" "$mock_sys/fs/btrfs/uuid-root/devices/dm-0"

  ln -s "$mock_sys/devices/virtual/bdi/btrfs-2" "$mock_sys/fs/btrfs/uuid-usb-plain/bdi"
  ln -s "$usb_dev/block/sda/sda1" "$mock_sys/fs/btrfs/uuid-usb-plain/devices/sda1"

  ln -s "$mock_sys/devices/virtual/bdi/btrfs-3" "$mock_sys/fs/btrfs/uuid-usb-luks/bdi"
  ln -s "$mock_sys/devices/virtual/block/dm-2" "$mock_sys/fs/btrfs/uuid-usb-luks/devices/dm-2"
}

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

assert_bdi() {
  local bdi=$1 exp_ratio=$2 exp_strict=$3 label=$4
  local got_ratio got_strict
  got_ratio=$(<"$mock_sys/devices/virtual/bdi/$bdi/max_ratio")
  got_strict=$(<"$mock_sys/devices/virtual/bdi/$bdi/strict_limit")
  [[ $got_ratio == "$exp_ratio" && $got_strict == "$exp_strict" ]] ||
    fail "$label (expected $exp_ratio/$exp_strict, got $got_ratio/$got_strict)"
}

helper_run=$helper
if (( EUID == 0 )); then
  helper_run=$work/usb-bdi-apply-root
  sed -e "s|^sys_root=/sys$|sys_root=$mock_sys|" \
    -e "s|^etc_root=/etc$|etc_root=$work/mock-etc|" \
    -e "s|^max_tries=200$|max_tries=\${OMARCHY_USB_BDI_TRIES:-200}|" \
    -e "s|^retry_delay=0.05$|retry_delay=\${OMARCHY_USB_BDI_DELAY:-0.05}|" \
    "$helper" >"$helper_run"
  chmod +x "$helper_run"
fi

run_apply() {
  PATH="$mock_bin:$PATH" OMARCHY_SYS_ROOT=$mock_sys OMARCHY_ETC_ROOT=$work/mock-etc UDEV_LOG=$udev_log \
    OMARCHY_USB_BDI_TRIES=5 OMARCHY_USB_BDI_DELAY=0.01 "$helper_run" "$@"
}

# 1. Off Apple Silicon, helper exits 0 without touching udevadm or any BDI.
seed_mock_sysfs
: >"$udev_log"
PLATFORM=x86 run_apply --all
[[ ! -s $udev_log ]] || fail 'ran udevadm off Apple Silicon' "$(<"$udev_log")"
assert_bdi 8:0 100 0 'USB disk modified off Apple Silicon'
assert_bdi 252:2 100 0 'USB dm-2 modified off Apple Silicon'
assert_bdi btrfs-2 100 0 'USB btrfs-2 modified off Apple Silicon'
pass 'usb-bdi-apply is a no-op off Apple Silicon'

# 2. Individual udev dispatch modes: dm and btrfs.
seed_mock_sysfs
run_apply dm dm-0
run_apply dm dm-2
run_apply dm dm-3
run_apply btrfs btrfs-1
run_apply btrfs btrfs-2
run_apply btrfs btrfs-3
assert_bdi 252:0 100 0 'internal NVMe dm-0 must remain untouched'
assert_bdi 252:2 40 1 'USB LUKS dm-2 did not receive BDI cap'
assert_bdi 252:3 40 1 'stacked USB dm-3 did not receive BDI cap'
assert_bdi btrfs-1 100 0 'internal NVMe btrfs-1 must remain untouched'
assert_bdi btrfs-2 40 1 'plain USB btrfs-2 did not receive BDI cap'
assert_bdi btrfs-3 40 1 'LUKS USB btrfs-3 did not receive BDI cap'
pass 'dm and btrfs udev handlers bound USB-backed volumes and leave internal NVMe untouched'

# 3. Delayed /sys/fs/btrfs/<uuid> population during Btrfs mount still succeeds.
seed_mock_sysfs
rm -rf "$mock_sys/fs/btrfs/uuid-usb-plain"
(
  sleep 0.03
  mkdir -p "$mock_sys/fs/btrfs/uuid-usb-plain/devices"
  ln -s "$mock_sys/devices/virtual/bdi/btrfs-2" "$mock_sys/fs/btrfs/uuid-usb-plain/bdi"
  ln -s "$mock_sys/devices/platform/soc/usb1/1-1/host0/target0:0:0/0:0:0:0/block/sda/sda1" \
    "$mock_sys/fs/btrfs/uuid-usb-plain/devices/sda1"
) &
wait_pid=$!
PATH="$mock_bin:$PATH" OMARCHY_SYS_ROOT=$mock_sys UDEV_LOG=$udev_log \
  OMARCHY_USB_BDI_TRIES=30 OMARCHY_USB_BDI_DELAY=0.01 "$helper_run" btrfs btrfs-2
wait "$wait_pid"
assert_bdi btrfs-2 40 1 'delayed /sys/fs/btrfs population missed btrfs-2'

# If /sys/fs/btrfs never appears while the BDI stays mounted, log a timeout warning.
seed_mock_sysfs
rm -rf "$mock_sys/fs/btrfs/uuid-usb-plain"
timeout_err=$(PATH="$mock_bin:$PATH" OMARCHY_SYS_ROOT=$mock_sys UDEV_LOG=$udev_log \
  OMARCHY_USB_BDI_TRIES=3 OMARCHY_USB_BDI_DELAY=0.01 "$helper_run" btrfs btrfs-2 2>&1)
grep -Fq 'timed out waiting for /sys/fs/btrfs entry for btrfs-2' <<<"$timeout_err" ||
  fail 'missing timeout warning when /sys/fs/btrfs entry never appears' "$timeout_err"
pass 'btrfs handler waits when /sys/fs/btrfs/<uuid> appears late and warns on timeout'

# 4. --all mode reloads udev, bounds all existing USB disks/dm/Btrfs, ignores NVMe/zram, never fails on udevadm error.
seed_mock_sysfs
: >"$udev_log"
UDEV_RC=1 run_apply --all
[[ $(<"$udev_log") == "control --reload" ]] || fail '--all did not reload udev rules' "$(<"$udev_log")"
assert_bdi 8:0 40 1 'USB disk sda missed by --all'
assert_bdi 252:2 40 1 'USB LUKS dm-2 missed by --all'
assert_bdi 252:3 40 1 'stacked USB dm-3 missed by --all'
assert_bdi btrfs-2 40 1 'plain USB btrfs-2 missed by --all'
assert_bdi btrfs-3 40 1 'LUKS USB btrfs-3 missed by --all'
assert_bdi 259:0 100 0 'internal NVMe modified by --all'
assert_bdi 252:0 100 0 'internal NVMe dm-0 modified by --all'
assert_bdi btrfs-1 100 0 'internal NVMe btrfs-1 modified by --all'
assert_bdi 251:0 100 0 'zram0 modified by --all'
pass 'usb-bdi-apply --all bounds attached USB disks, LUKS, and Btrfs while leaving internal storage untouched'

# 5. Administrator mask (/dev/null) clears package-applied 40/1 limits back to 100/0 while preserving custom values and /etc overrides.
seed_mock_sysfs
run_apply --all
assert_bdi 8:0 40 1 'pre-mask USB disk sda was not capped'
assert_bdi 252:2 40 1 'pre-mask USB LUKS dm-2 was not capped'
assert_bdi btrfs-2 40 1 'pre-mask USB btrfs-2 was not capped'
# Give btrfs-3 a custom admin-tuned value to verify reset only clears package-applied 40/1.
printf '60\n' >"$mock_sys/devices/virtual/bdi/btrfs-3/max_ratio"
mkdir -p "$work/mock-etc/udev/rules.d"
ln -s /dev/null "$work/mock-etc/udev/rules.d/65-omarchy-mac-usb-bdi.rules"
: >"$udev_log"
run_apply --all
[[ $(<"$udev_log") == "control --reload" ]] || fail 'masked --all did not reload udev rules' "$(<"$udev_log")"
assert_bdi 8:0 100 0 'masked --all did not reset USB disk sda'
assert_bdi 252:2 100 0 'masked --all did not reset USB LUKS dm-2'
assert_bdi 252:3 100 0 'masked --all did not reset stacked USB dm-3'
assert_bdi btrfs-2 100 0 'masked --all did not reset USB btrfs-2'
assert_bdi btrfs-3 60 1 'masked --all clobbered custom admin btrfs-3 setting'
assert_bdi 259:0 100 0 'masked --all modified internal NVMe'

# A non-/dev/null override rule in /etc leaves live values completely alone.
rm -f "$work/mock-etc/udev/rules.d/65-omarchy-mac-usb-bdi.rules"
printf '# custom rule\n' >"$work/mock-etc/udev/rules.d/65-omarchy-mac-usb-bdi.rules"
run_apply --all
assert_bdi 8:0 100 0 'custom /etc override still applied default cap to sda'
rm -rf "$work/mock-etc"
pass 'administrator /dev/null mask clears live 40/1 limits immediately and custom /etc overrides stay untouched'
