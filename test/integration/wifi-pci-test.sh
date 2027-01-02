#!/bin/bash
set -euo pipefail
source "$(dirname -- "${BASH_SOURCE[0]}")/runtime-test.sh"

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
stage=$work/root
bin=$stage/usr/bin
gate=$stage/usr/lib/omarchy-mac/wifi-supported
devices=$stage/sys/bus/pci/devices
radio=$devices/0000:01:00.0
"$MAC/install" "$stage"
install -Dm755 "$ROOT/bin/omarchy-hw-pci" "$bin/omarchy-hw-pci"
cat >"$bin/omarchy-hw-platform" <<'SH'
#!/bin/bash
echo "${PLATFORM:-aarch64-apple}"
SH
stub_apple_predicate "$bin"
cat >"$bin/lspci" <<'SH'
#!/bin/bash
echo scan >>"$SCANS"
echo 14e4:4425
SH
chmod +x "$bin/omarchy-hw-platform" "$bin/lspci"
export PATH="$bin:$PATH" SCANS=$work/scans

mkdir -p "$radio"
echo 0x14e4 >"$radio/vendor"
for device in 4425 4433 4434; do
  echo "0x$device" >"$radio/device"
  OMARCHY_PCI_DEVICES_PATH="$devices" "$gate" || fail "find 14e4:$device in the PCI cache"
done
[[ ! -e $SCANS ]] || fail 'resume checks scanned PCI despite cached Wi-Fi IDs'
PLATFORM=x86 OMARCHY_PCI_DEVICES_PATH="$devices" "$gate" && fail 'T2 Mac with the same radio'
echo 0x1234 >"$radio/vendor"
OMARCHY_PCI_DEVICES_PATH="$devices" "$gate" && fail 'unrelated vendor with the same device ID'
echo 0x14e4 >"$radio/vendor"
echo 0x4488 >"$radio/device"
OMARCHY_PCI_DEVICES_PATH="$devices" "$gate" && fail 'unsupported Broadcom radio'
echo 0x4425 >"$radio/device"
"$bin/omarchy-mac-setup-system" "$stage" >/dev/null
[[ -f $stage/var/lib/omarchy-mac/wifi-configured ]] || fail 'staged setup detects the BCM4378'
[[ ! -e $SCANS ]] || fail 'cached PCI IDs need no lspci scan'
pass 'Wi-Fi setup and resume use the runtime PCI cache on Apple Silicon'

OMARCHY_PCI_DEVICES_PATH="$work/unmounted" "$gate" || fail 'find the BCM4378 without mounted sysfs'
[[ $(cat "$SCANS") == "scan" ]] || fail 'unmounted sysfs uses lspci'
: >"$SCANS"

# Drop the runtime helper and keep any installed copy off PATH.
rm "$bin/omarchy-hw-pci"
ln -s "$(command -v grep)" "$bin/grep"
PATH=$bin OMARCHY_PCI_DEVICES_PATH="$devices" "$gate" || fail 'older runtime still finds the BCM4378'
[[ $(cat "$SCANS") == "scan" ]] || fail 'older runtime uses lspci'
pass 'Wi-Fi detection still works on a runtime without omarchy-hw-pci'
