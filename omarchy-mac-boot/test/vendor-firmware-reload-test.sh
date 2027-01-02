#!/bin/bash
set -euo pipefail
source "$(dirname "$0")/base-test.sh"

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

stage=$work/stage
"$ROOT/install" "$stage"

helper=$stage/usr/lib/omarchy/mac-boot/vendor-firmware-reload
unit=$stage/etc/systemd/system/omarchy-vendor-firmware.service
[[ -x $helper ]] || fail "vendor-firmware-reload is staged executable"
[[ -f $unit ]] || fail "omarchy-vendor-firmware.service is staged"
grep -Fxq 'ExecStartPost=-/usr/lib/omarchy/mac-boot/vendor-firmware-reload' "$unit" ||
  fail "omarchy-vendor-firmware.service invokes vendor-firmware-reload"
if command -v systemd-analyze >/dev/null 2>&1; then
  mkdir -p "$stage/usr/bin"
  printf '#!/bin/sh\nexit 0\n' >"$stage/usr/bin/sh"
  chmod +x "$stage/usr/bin/sh"
  printf '[Unit]\nDescription=Fixture system initialization\nDefaultDependencies=no\n' >"$stage/usr/lib/systemd/system/sysinit.target"
  systemd-analyze --root="$stage" --man=no verify omarchy-vendor-firmware.service >/dev/null ||
    fail "omarchy-vendor-firmware.service verifies cleanly"
fi
pass "stages omarchy-vendor-firmware.service and vendor-firmware-reload"

mkdir -p "$work/bin"
cat >"$work/bin/modprobe" <<'SH'
#!/bin/bash
printf 'modprobe %s\n' "$*" >>"$CALLS_LOG"
[[ $* != "${FAIL_MODPROBE:-}" ]]
SH
cat >"$work/bin/mountpoint" <<'SH'
#!/bin/bash
[[ ${VENDOR_MOUNTED:-0} == "1" ]]
SH
chmod +x "$work/bin/modprobe" "$work/bin/mountpoint"

helper_run=$helper
if (( EUID == 0 )); then
  helper_run=$work/vendor-firmware-reload
  sed -e "s|^run_root=/run$|run_root=$work/run|" \
    -e "s|^sys_root=/sys$|sys_root=$work/sys|" \
    -e "s|^proc_root=/proc$|proc_root=$work/proc|" \
    -e "s|^vendor_dir=/lib/firmware/vendor$|vendor_dir=$work/vendor|" "$helper" >"$helper_run"
  chmod +x "$helper_run"
fi

reset_fixture() {
  rm -rf "${work:?}/run" "${work:?}/sys" "${work:?}/proc" "${work:?}/vendor" "${work:?}/calls.log"
  mkdir -p "$work/run" "$work/sys/module" "$work/sys/bus/pci/devices" "$work/proc/device-tree" "$work/vendor"
  : >"$work/calls.log"
  : >"$work/run/omarchy-vendor-firmware.changed"
}

add_pci() {
  local slot=$1 vendor=$2 device=$3 pci_class=${4:-0x028000}
  mkdir -p "$work/sys/bus/pci/devices/$slot"
  printf '%s\n' "$vendor" >"$work/sys/bus/pci/devices/$slot/vendor"
  printf '%s\n' "$device" >"$work/sys/bus/pci/devices/$slot/device"
  printf '%s\n' "$pci_class" >"$work/sys/bus/pci/devices/$slot/class"
}

run_reload() {
  OMARCHY_RUN_ROOT="$work/run" OMARCHY_SYS_ROOT="$work/sys" \
    OMARCHY_PROC_ROOT="$work/proc" OMARCHY_VENDOR_FW_DIR="$work/vendor" \
    CALLS_LOG="$work/calls.log" VENDOR_MOUNTED="${VENDOR_MOUNTED:-0}" \
    PATH="$work/bin:$PATH" "$helper_run"
}

# Broadcom Mac with brcmfmac_wcc, brcmfmac and hci_bcm4377 loaded.
reset_fixture
mkdir -p "$work/sys/module/brcmfmac_wcc" "$work/sys/module/brcmfmac" "$work/sys/module/hci_bcm4377"
run_reload >/dev/null
expected=$'modprobe -r hci_bcm4377\nmodprobe -r brcmfmac_wcc brcmfmac\nmodprobe brcmfmac\nmodprobe hci_bcm4377'
[[ $(<"$work/calls.log") == "$expected" ]] ||
  fail "Broadcom Mac reloads brcmfmac (unloading brcmfmac_wcc) and hci_bcm4377 only" "$(cat "$work/calls.log")"
[[ ! -e $work/run/omarchy-vendor-firmware.changed ]] || fail "changed marker is removed"
pass "Broadcom Mac reloads brcmfmac and hci_bcm4377 without touching Centauri"

# N1 M5 (t8142) Mac with apple_centauri and btcentauri loaded.
reset_fixture
mkdir -p "$work/sys/module/apple_centauri" "$work/sys/module/btcentauri"
run_reload >/dev/null
expected=$'modprobe -r btcentauri\nmodprobe -r apple_centauri\nmodprobe apple_centauri\nmodprobe btcentauri'
[[ $(<"$work/calls.log") == "$expected" ]] ||
  fail "N1 M5 Mac reloads apple_centauri and btcentauri only" "$(cat "$work/calls.log")"
pass "N1 M5 Mac reloads apple_centauri and btcentauri without touching Broadcom"

for failure in "-r apple_centauri" "apple_centauri"; do
  reset_fixture
  mkdir -p "$work/sys/module/apple_centauri" "$work/sys/module/btcentauri"
  if FAIL_MODPROBE="$failure" run_reload >"$work/output" 2>&1; then
    fail "modprobe $failure failure reaches the caller" "$(cat "$work/output")"
  fi
  grep -Fxq 'modprobe btcentauri' "$work/calls.log" ||
    fail "Bluetooth is still restored after modprobe $failure fails"
done
pass "a failed unload or load is reported without abandoning Bluetooth"

# N1 M5 (t8142) Mac with unloaded modules detected via PCI (plus Broadcom GbE ignored).
reset_fixture
printf 'apple,j813\0apple,t8142\0' >"$work/proc/device-tree/compatible"
add_pci 0000:01:00.0 0x106b 0x1900 0x028000
add_pci 0000:01:00.1 0x106b 0x1903 0x028000
add_pci 0000:03:00.0 0x14e4 0x1682 0x020000
run_reload >/dev/null
expected=$'modprobe -r btcentauri\nmodprobe -r apple_centauri\nmodprobe apple_centauri\nmodprobe btcentauri'
[[ $(<"$work/calls.log") == "$expected" ]] ||
  fail "unloaded N1 PCI devices reload apple_centauri/btcentauri and ignore Broadcom Ethernet" "$(cat "$work/calls.log")"
pass "unloaded N1 M5 PCI devices reload Centauri and ignore Broadcom Gigabit Ethernet"

# N1 M5 Pro/Max (t6050) Mac with unloaded modules detected via PCI and compatible.
reset_fixture
printf 'apple,j716c\0apple,t6050\0' >"$work/proc/device-tree/compatible"
add_pci 0000:01:00.0 0x106b 0x1901 0x028000
add_pci 0000:01:00.1 0x106b 0x1903 0x028000
run_reload >/dev/null
expected=$'modprobe -r btcentauri_t6050\nmodprobe -r apple_centauri_t6050\nmodprobe apple_centauri_t6050\nmodprobe btcentauri_t6050'
[[ $(<"$work/calls.log") == "$expected" ]] ||
  fail "t6050 N1 unloads btcentauri_t6050 before apple_centauri_t6050 and reloads in forward order" "$(cat "$work/calls.log")"
pass "t6050 N1 unloads dependent btcentauri_t6050 first and reloads both"

# Broadcom Mac with unloaded modules detected via PCI.
reset_fixture
add_pci 0000:01:00.0 0x14e4 0x4425 0x028000
add_pci 0000:01:00.1 0x14e4 0x5f69 0x028000
run_reload >/dev/null
expected=$'modprobe -r hci_bcm4377\nmodprobe -r brcmfmac\nmodprobe brcmfmac\nmodprobe hci_bcm4377'
[[ $(<"$work/calls.log") == "$expected" ]] ||
  fail "unloaded Broadcom PCI devices reload brcmfmac and hci_bcm4377" "$(cat "$work/calls.log")"
pass "unloaded Broadcom PCI devices reload brcmfmac and hci_bcm4377"

# Mounted /lib/firmware/vendor skips all reloads.
reset_fixture
mkdir -p "$work/sys/module/apple_centauri"
VENDOR_MOUNTED=1 run_reload >/dev/null
[[ ! -s $work/calls.log ]] || fail "mounted vendor firmware skips driver reloads" "$(cat "$work/calls.log")"
pass "mounted vendor firmware skips driver reloads"

# Missing changed marker skips all reloads.
reset_fixture
rm -f "$work/run/omarchy-vendor-firmware.changed"
mkdir -p "$work/sys/module/brcmfmac"
run_reload >/dev/null
[[ ! -s $work/calls.log ]] || fail "missing changed marker skips driver reloads" "$(cat "$work/calls.log")"
pass "missing changed marker skips driver reloads"

# No matching wireless modules or PCI devices exits cleanly without modprobe calls.
reset_fixture
run_reload >/dev/null
[[ ! -s $work/calls.log ]] || fail "absent wireless hardware performs no modprobe calls" "$(cat "$work/calls.log")"
pass "absent wireless hardware skips modprobe cleanly"
