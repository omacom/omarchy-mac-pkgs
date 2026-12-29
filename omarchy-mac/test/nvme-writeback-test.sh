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
