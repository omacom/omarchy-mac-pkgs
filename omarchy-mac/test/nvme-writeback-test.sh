#!/bin/bash
set -euo pipefail
source "$(dirname "$0")/base-test.sh"

stage=$(mktemp -d)
trap 'rm -rf "$stage"' EXIT
"$ROOT/install" "$stage"

sysctl_conf=$stage/usr/lib/sysctl.d/99-zz-omarchy-mac-nvme-writeback.conf
udev_rule=$stage/usr/lib/udev/rules.d/99-omarchy-mac-nvme-scheduler.rules
helper=$stage/usr/lib/omarchy-mac/nvme-scheduler-apply

[[ -f $sysctl_conf ]] || fail 'missing 99-zz-omarchy-mac-nvme-writeback.conf'
[[ -f $udev_rule ]] || fail 'missing 99-omarchy-mac-nvme-scheduler.rules'
[[ -x $helper ]] || fail 'nvme-scheduler-apply is not executable'

grep -qx 'vm\.dirty_background_bytes = 8388608' "$sysctl_conf" || fail 'missing vm.dirty_background_bytes = 8388608'
grep -qx 'vm\.dirty_bytes = 67108864' "$sysctl_conf" || fail 'missing vm.dirty_bytes = 67108864'
if grep -Eq '^[[:space:]]*[^#].*dirty_writeback_centisecs' "$sysctl_conf"; then
  fail 'must not override vm.dirty_writeback_centisecs'
fi
pass 'sysctl drop-in sets 8 MiB / 64 MiB writeback bounds and keeps writeback_centisecs untouched'

last_sysctl=$(printf '%s\n%s\n' '99-omarchy-sysctl.conf' '99-zz-omarchy-mac-nvme-writeback.conf' | LC_ALL=C sort | tail -n1)
[[ $last_sysctl == '99-zz-omarchy-mac-nvme-writeback.conf' ]] || fail "sysctl sort order wrong: $last_sysctl"

last_udev=$(printf '%s\n%s\n' '60-omarchy-io-scheduler.rules' '99-omarchy-mac-nvme-scheduler.rules' | LC_ALL=C sort | tail -n1)
[[ $last_udev == '99-omarchy-mac-nvme-scheduler.rules' ]] || fail "udev sort order wrong: $last_udev"
pass 'drop-in filenames sort after 99-omarchy-sysctl.conf and 60-omarchy-io-scheduler.rules'

grep -q 'DRIVERS=="nvme-apple"' "$udev_rule" || fail 'udev rule not scoped to nvme-apple'
grep -q 'ENV{DEVTYPE}=="disk"' "$udev_rule" || fail 'udev rule missing DEVTYPE==disk'
grep -q 'RUN+="/usr/lib/omarchy-mac/nvme-scheduler-apply %k"' "$udev_rule" || fail 'udev rule missing RUN+= helper'
if command -v udevadm >/dev/null && udevadm verify --help >/dev/null 2>&1; then
  udevadm verify --resolve-names=never --no-style "$udev_rule" >/dev/null ||
    fail 'udevadm verify rejected 99-omarchy-mac-nvme-scheduler.rules'
fi
pass 'udev rule is scoped to Apple NVMe disks and passes syntax verification'

# The reset rule follows only an Apple controller's "connected" event: a disk
# event, another controller event and another transport's controller lack a key.
controller_rule=$(grep -v '^#' "$udev_rule" | grep -F -- '--controller') || fail 'no udev rule re-applies the tuning for a controller'
[[ $controller_rule != *$'\n'* ]] || fail 'more than one udev rule re-applies the tuning for a controller'
for key in 'ACTION=="change"' 'SUBSYSTEM=="nvme"' 'ENV{NVME_EVENT}=="connected"' 'ENV{NVME_TRTYPE}=="apple-nvme"' \
  'RUN+="/usr/lib/omarchy-mac/nvme-scheduler-apply --controller %k"'; do
  [[ $controller_rule == *"$key"* ]] || fail "the controller reset rule lacks $key"
done
disk_rule=$(grep -v '^#' "$udev_rule" | grep -F 'nvme-scheduler-apply %k') || fail 'no udev rule tunes a disk as it appears'
[[ $disk_rule == *'ACTION=="add|change"'* && $disk_rule == *'SUBSYSTEM=="block"'* && $disk_rule == *'DRIVERS=="nvme-apple"'* ]] ||
  fail 'the disk rule no longer matches an Apple NVMe disk add or change'
pass 'a second udev rule follows only the connected event of an apple-nvme controller, and the disk rule is unchanged'

mock_sys=$stage/mock-sys
mock_bin=$stage/mock-bin
mkdir -p "$mock_bin" "$mock_sys/block/nvme0n1/queue" "$mock_sys/block/nvme0n2/queue" "$mock_sys/block/sda/queue"
printf '#!/bin/bash\necho aarch64-apple\n' >"$mock_bin/omarchy-hw-platform"
chmod +x "$mock_bin/omarchy-hw-platform"
stub_apple_predicate "$mock_bin"
printf 'none mq-deadline [kyber] bfq \n' >"$mock_sys/block/nvme0n1/queue/scheduler"
printf '126\n' >"$mock_sys/block/nvme0n1/queue/nr_requests"
printf '[none] kyber\n' >"$mock_sys/block/nvme0n2/queue/scheduler"
printf '63\n' >"$mock_sys/block/nvme0n2/queue/nr_requests"
printf '[kyber] mq-deadline\n' >"$mock_sys/block/sda/queue/scheduler"
printf '128\n' >"$mock_sys/block/sda/queue/nr_requests"

PATH="$mock_bin:$PATH" OMARCHY_SYS_ROOT=$mock_sys OMARCHY_NVME_DELAY=0 "$helper" nvme0n1
[[ $(<"$mock_sys/block/nvme0n1/queue/scheduler") == 'mq-deadline' ]] || fail 'did not apply mq-deadline on nvme0n1'
[[ $(<"$mock_sys/block/nvme0n1/queue/nr_requests") == '1024' ]] || fail 'did not apply nr_requests=1024 on nvme0n1'

PATH="$mock_bin:$PATH" OMARCHY_SYS_ROOT=$mock_sys OMARCHY_NVME_DELAY=0 "$helper" nvme0n2
[[ $(<"$mock_sys/block/nvme0n2/queue/scheduler") == '[none] kyber' ]] || fail 'touched scheduler when mq-deadline unavailable'
[[ $(<"$mock_sys/block/nvme0n2/queue/nr_requests") == '63' ]] || fail 'touched nr_requests when mq-deadline unavailable'

for bad in '' 'sda' 'nvme0n1p6' '../etc'; do
  PATH="$mock_bin:$PATH" OMARCHY_SYS_ROOT=$mock_sys OMARCHY_NVME_DELAY=0 "$helper" "$bad"
done
[[ $(<"$mock_sys/block/sda/queue/scheduler") == '[kyber] mq-deadline' ]] || fail 'touched non-nvme sda'
[[ $(<"$mock_sys/block/sda/queue/nr_requests") == '128' ]] || fail 'touched non-nvme sda nr_requests'

PATH="$mock_bin:$PATH" OMARCHY_SYS_ROOT=$mock_sys OMARCHY_NVME_DELAY=0 "$helper" nvme9n9
pass 'nvme-scheduler-apply sets mq-deadline + 1024 safely and ignores non-NVMe or missing devices'

# Refuse the first scheduler switch and accept the first depth write without
# changing the value. Restore each old value after the shell truncates the file.
retry_queue=$mock_sys/block/nvme0n3/queue
mkdir -p "$retry_queue"
printf '[none] mq-deadline\n' >"$retry_queue/scheduler"
printf '126\n' >"$retry_queue/nr_requests"
(
  printf() {
    if [[ ${2:-} == "mq-deadline" && ! -e $retry_queue/busy ]]; then
      : >"$retry_queue/busy"
      builtin printf '[none] mq-deadline\n'
      return 1
    fi
    if [[ ${2:-} == "1024" && ! -e $retry_queue/stale ]]; then
      : >"$retry_queue/stale"
      builtin printf '126\n'
      return 0
    fi
    builtin printf "$@"
  }
  export PATH="$mock_bin:$PATH" OMARCHY_SYS_ROOT="$mock_sys" OMARCHY_NVME_DELAY=0 OMARCHY_NVME_TRIES=2
  # shellcheck disable=SC1090
  source "$helper" nvme0n3
) 2>"$retry_queue/err"
# The last write can stick even if the helper never reads it back and reports failure.
[[ ! -s $retry_queue/err ]] || fail "unexpected queue error: $(<"$retry_queue/err")"
[[ -e $retry_queue/busy && $(<"$retry_queue/scheduler") == "mq-deadline" ]] || fail 'did not retry a busy scheduler switch'
[[ -e $retry_queue/stale && $(<"$retry_queue/nr_requests") == "1024" ]] || fail 'did not retry a stale queue depth'
pass 'nvme-scheduler-apply retries a busy scheduler switch and checks the depth it sets'

# Non-Apple platform must be a no-op
printf '#!/bin/bash\necho x86_64\n' >"$mock_bin/omarchy-hw-platform"
printf 'none mq-deadline [kyber] bfq \n' >"$mock_sys/block/nvme0n1/queue/scheduler"
printf '126\n' >"$mock_sys/block/nvme0n1/queue/nr_requests"
PATH="$mock_bin:$PATH" OMARCHY_SYS_ROOT=$mock_sys OMARCHY_NVME_DELAY=0 "$helper" nvme0n1
[[ $(<"$mock_sys/block/nvme0n1/queue/scheduler") == 'none mq-deadline [kyber] bfq ' ]] || fail 'ran scheduler change on non-Apple platform'
[[ $(<"$mock_sys/block/nvme0n1/queue/nr_requests") == '126' ]] || fail 'ran nr_requests change on non-Apple platform'
pass 'nvme-scheduler-apply is a no-op off Apple Silicon'

# A sysfs as the kernel lays it out: /sys/class/nvme/<controller> and
# /sys/block/<disk> link into the device tree, each disk under its controller.
reset_sys=$stage/reset-sys
mkdir -p "$reset_sys/class/nvme" "$reset_sys/block"
# $1: controller, $2: its transport, $3: the device it sits on.
mock_controller() {
  local device=$reset_sys/devices/$3/nvme/$1
  mkdir -p "$device"
  printf '%s\n' "$2" >"$device/transport"
  ln -s "../../devices/$3/nvme/$1" "$reset_sys/class/nvme/$1"
}
# $1: controller, $2: disk, $3: its scheduler line, $4: its nr_requests.
mock_disk() {
  local device
  device=$(realpath "$reset_sys/class/nvme/$1")/$2
  mkdir -p "$device/queue"
  printf '%s\n' "$3" >"$device/queue/scheduler"
  printf '%s\n' "$4" >"$device/queue/nr_requests"
  ln -sfn "$device" "$reset_sys/block/$2"
}
apply() {
  PATH="$mock_bin:$PATH" OMARCHY_SYS_ROOT=$reset_sys OMARCHY_NVME_DELAY=0 "$helper" "$@"
}
# $1: disk, $2: the scheduler line and $3: the nr_requests it must have, $4: why.
expect_queue() {
  local queue=$reset_sys/block/$1/queue
  [[ $(<"$queue/scheduler") == "$2" && $(<"$queue/nr_requests") == "$3" ]] ||
    fail "$4:" "$1 has '$(<"$queue/scheduler")' and nr_requests=$(<"$queue/nr_requests")"
}
# A J616c after resume: the reset kept mq-deadline on all three disks and put
# nr_requests back to 126. A Thunderbolt NVMe disk is beside it, on PCIe.
after_reset() {
  local disk
  for disk in nvme0n1 nvme0n2 nvme0n3; do
    mock_disk nvme0 "$disk" 'none [mq-deadline] kyber bfq' 126
  done
  mock_disk nvme1 nvme1n1 '[none] mq-deadline kyber bfq' 1023
}
expect_after_reset() {
  local disk
  for disk in nvme0n1 nvme0n2 nvme0n3; do
    expect_queue "$disk" 'none [mq-deadline] kyber bfq' 126 "$1"
  done
  expect_queue nvme1n1 '[none] mq-deadline kyber bfq' 1023 "$1"
}
printf '#!/bin/bash\necho aarch64-apple\n' >"$mock_bin/omarchy-hw-platform"
mock_controller nvme0 apple-nvme platform/soc/44dcc0000.nvme
mock_controller nvme1 pcie pci0000:00/0000:00:00.0/0000:01:00.0
# What else sits under a controller: the generic character device and a sensor.
mkdir -p "$reset_sys/class/nvme/nvme0/ng0n1" "$reset_sys/class/nvme/nvme0/hwmon1"
after_reset

apply nvme0n2 || fail 'a disk that kept mq-deadline through a reset is handled'
expect_queue nvme0n2 'none [mq-deadline] kyber bfq' 1024 'a disk that kept mq-deadline gets nr_requests=1024 again, its scheduler not rewritten'
expect_queue nvme0n1 'none [mq-deadline] kyber bfq' 126 'a disk event tunes only its own disk'
pass 'a disk that kept mq-deadline through a reset gets nr_requests=1024 again'

after_reset
apply --controller nvme0 || fail 'a controller reset is handled'
for disk in nvme0n1 nvme0n2 nvme0n3; do
  expect_queue "$disk" 'none [mq-deadline] kyber bfq' 1024 'every disk of the reset controller gets nr_requests=1024 again'
done
expect_queue nvme1n1 '[none] mq-deadline kyber bfq' 1023 'the reset of one controller leaves the disks of another alone'
apply --controller nvme0 || fail 'a second connected event is handled'
for disk in nvme0n1 nvme0n2 nvme0n3; do
  expect_queue "$disk" 'none [mq-deadline] kyber bfq' 1024 'a second connected event changes nothing'
done
pass '--controller re-applies nr_requests=1024 on every disk of an Apple controller after a reset'

# One disk that cannot be tuned does not keep the tuning from the ones after it.
after_reset
rm -rf "$reset_sys/block/nvme0n1/queue"
mock_disk nvme0 nvme0n2 '[none] kyber' 63
mock_disk nvme0 nvme0n3 'none mq-deadline [kyber] bfq' 126
apply --controller nvme0 || fail 'a controller with a disk that cannot be tuned is handled'
[[ ! -e $reset_sys/block/nvme0n1/queue ]] || fail '--controller makes no queue for a disk that has none'
expect_queue nvme0n2 '[none] kyber' 63 '--controller leaves a disk without mq-deadline alone'
expect_queue nvme0n3 'mq-deadline' 1024 '--controller switches the scheduler too where it was lost'
pass '--controller tunes each disk it can, whatever the disks before it'

after_reset
apply --controller nvme1 || fail 'a controller on another transport is handled'
expect_after_reset '--controller leaves a PCIe controller alone'
rm "$reset_sys/class/nvme/nvme0/transport"
apply --controller nvme0 || fail 'a controller whose transport cannot be read is handled'
expect_after_reset '--controller leaves a controller alone when its transport cannot be read'
printf 'apple-nvme\n' >"$reset_sys/class/nvme/nvme0/transport"
pass '--controller leaves a controller that is not apple-nvme alone'

# An Apple controller before its disks are scanned, one that is gone, and
# names that are no controller's: nothing in the fixture sysfs changes.
mock_controller nvme2 apple-nvme platform/soc/45dcc0000.nvme
sys_state() {
  find "$reset_sys" -print0 | sort -z | xargs -0 stat -c '%n %F'
  find "$reset_sys/devices" -type f -print0 | sort -z | xargs -0 sha256sum
}
before=$(sys_state)
apply --controller nvme2 || fail 'a controller without disks is handled'
apply --controller nvme9 || fail 'a missing controller is handled'
apply --controller || fail '--controller without a controller is handled'
for bad in '' 'nvme' 'nvmeX' 'nvme0n1' 'nvme0 ' 'nvme0/' './nvme0' '../nvme/nvme0' 'nvme0/../nvme0' '*' 'sda'; do
  apply --controller "$bad" || fail "the controller name '$bad' is handled"
done
[[ $(sys_state) == "$before" ]] || fail '--controller changes nothing without a controller that has disks'
pass '--controller rejects invalid names and passes an empty or missing controller, all with status 0'

printf '#!/bin/bash\necho x86_64\n' >"$mock_bin/omarchy-hw-platform"
apply --controller nvme0 || fail '--controller off Apple Silicon is handled'
expect_after_reset '--controller is a no-op off Apple Silicon'
pass '--controller is a no-op off Apple Silicon'
