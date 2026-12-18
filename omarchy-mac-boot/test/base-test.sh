#!/bin/bash
ROOT=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
export ROOT
pass() { printf 'ok - %s\n' "$1"; }
fail() { printf '%s\n' "not ok - $1" "${@:2}" >&2; exit 1; }
require_command() { command -v "$1" >/dev/null || fail "required command is available: $1"; }
# Fixture core helpers without requiring an installed desktop.
export PATH="$ROOT/test/helpers:$PATH"
# Tests that read the Omarchy runtime (its HOOKS baseline, leaves and package
# lists) take it from the checkout OMARCHY_TEST_RUNTIME names, and skip without one.
requires_runtime() {
  if [[ -z ${OMARCHY_TEST_RUNTIME:-} ]]; then
    printf 'skip - %s: OMARCHY_TEST_RUNTIME names no runtime checkout\n' "$1"
    return 1
  fi
}
# The runtime's Apple predicate over the stubbed detector, which names a Mac
# aarch64-apple, or apple-silicon on a runtime from before the platform rename.
stub_apple_predicate() {
  cat >"$1/omarchy-hw-apple-silicon" <<'STUB'
#!/bin/bash
case $(omarchy-hw-platform) in
  aarch64-apple | apple-silicon) exit 0 ;;
  *) exit 1 ;;
esac
STUB
  chmod +x "$1/omarchy-hw-apple-silicon"
}
KEYDEV_MAIN_ESP=686cac40-333f-40fb-8330-31b3f7d1a5ff
KEYDEV_MAIN_BOOT=0ad12062-c43f-4bc4-b7c5-0b9f3c131d01
KEYDEV_DEV_ESP=821ede84-db0d-4bfc-b54b-8a5a4ca362d0
KEYDEV_DEV_BOOT=8c35d14d-2f04-4079-88cf-8ddd0469a6e9
stub_boot_keydev_world() {
  local stub_bin=$1 world=$2 n part
  local -a uuids=("" "" "" "" "" "$KEYDEV_MAIN_ESP" "$KEYDEV_MAIN_BOOT" cd99b5d0-c74b-4209-baee-9158f2dddb0f
    e1c1a8f0-8d64-4b5e-9a57-5a1c2b3d4e5f "$KEYDEV_DEV_ESP" "$KEYDEV_DEV_BOOT" 3a826483-1b18-45ab-b90c-adab7506c00c)
  rm -rf "$world"
  mkdir -p "$world/sys/devices/nvme0n1" "$world/sys/class/block"
  for n in 5 6 7 8 9 10 11; do
    part=$world/sys/devices/nvme0n1/nvme0n1p$n
    mkdir -p "$part"
    echo "$n" >"$part/partition"
    echo $((n * 1000000)) >"$part/start"
    printf 'MAJOR=259\nMINOR=%s\nDEVNAME=nvme0n1p%s\nDEVTYPE=partition\nPARTN=%s\nPARTUUID=%s\n' \
      "$n" "$n" "$n" "${uuids[n]}" >"$part/uevent"
    ln -s "../../devices/nvme0n1/nvme0n1p$n" "$world/sys/class/block/nvme0n1p$n"
  done
  printf '%s\0' "$KEYDEV_DEV_ESP" >"$world/esp-partuuid"
  export OMARCHY_SYSFS_BLOCK=$world/sys/class/block OMARCHY_ESP_PARTUUID_FILE=$world/esp-partuuid
  cat >"$stub_bin/blkid" <<'SH'
#!/bin/bash
if [[ " $* " == *" -o device "* && " $* " == *" -t UUID=4f4d5801-424f-4f54-8000-000000000001 "* ]]; then
  for dev in ${TEST_BOOT_DEVICES-/dev/nvme0n1p10}; do echo "$dev"; done
  exit 0
fi
exec /usr/bin/blkid "$@"
SH
  chmod +x "$stub_bin/blkid"
}
