#!/bin/bash
# Turning Touch ID on invalidates any staged 27.2 readiness receipt on ESP1.
set -euo pipefail
source "$(dirname "$0")/base-test.sh"

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

"$ROOT/install" "$work/root"
enable_bin=$work/root/usr/lib/omarchy-mac/touchid-enable

fixture=$work/fixture
mkdir -p "$fixture/bin" "$fixture/dt/chosen" "$fixture/etc" "$fixture/esp/omarchy/upgrade-272" \
  "$fixture/fw/apple" "$fixture/run" "$fixture/modprobe.d" "$fixture/helpers"
printf '#!/bin/sh\nexit 0\n' >"$fixture/bin/omarchy-hw-apple-silicon"
printf '#!/bin/sh\nif [ "$1" = sensor ]; then echo "%s/dt/soc/fingerprint@0"; else echo available; fi\n' "$fixture" >"$fixture/helpers/touchid-eligibility"
printf '#!/bin/sh\nexit 0\n' >"$fixture/helpers/sep-readonly"
printf '#!/bin/sh\nexit 0\n' >"$fixture/helpers/touchid-options"
printf '#!/bin/sh\nexit 0\n' >"$fixture/helpers/touchid-pam"
cat >"$fixture/bin/modprobe" <<STUB
#!/bin/sh
echo modprobe "\$@" >>"$fixture/calls"
touch "$fixture/sep-bio" "$fixture/keybag"
STUB
cat >"$fixture/bin/systemctl" <<STUB
#!/bin/sh
[ "\$1" = start ] && printf 'ready\n' >"$fixture/run/touchid"
exit 0
STUB
chmod +x "$fixture/bin/"* "$fixture/helpers/"*

printf 'apple,j613\0apple,t8122\0' >"$fixture/dt/compatible"
printf '11111111-1111-4111-8111-111111111111\0' >"$fixture/dt/chosen/apfs-preboot-uuid"
printf 'cal' >"$fixture/fw/apple/mesa_calibration.bin"

run_enable() {
  PATH="$fixture/bin:$PATH" \
    OMARCHY_MAC_TOUCHID_TREE="$fixture/dt" \
    OMARCHY_MAC_TOUCHID_FIRMWARE="$fixture/fw" \
    OMARCHY_MAC_TOUCHID_AGREED="$fixture/etc/touchid-on" \
    OMARCHY_MAC_TOUCHID_OPTIONS="$fixture/modprobe.d/omarchy-mac-touchid.conf" \
    OMARCHY_MAC_TOUCHID_MODULE="$fixture/no-module" \
    OMARCHY_MAC_TOUCHID_STATUS="$fixture/run/touchid" \
    OMARCHY_MAC_TOUCHID_HELPERS="$fixture/helpers" \
    OMARCHY_MAC_TOUCHID_NODE="$fixture/sep-bio" \
    OMARCHY_MAC_TOUCHID_KEYBAG="$fixture/keybag" \
    OMARCHY_MAC_TOUCHID_ESP="$fixture/esp" \
    "$enable_bin"
}

# 1. Existing readiness file and temp leftovers are removed; sibling files and T6034 boot.bin stay.
printf '{"schema":1,"touchIDOff":true}\n' >"$fixture/esp/omarchy/upgrade-272-ready.json"
printf 'tmp\n' >"$fixture/esp/omarchy/.upgrade-272-ready.json.tmp.123"
printf 'keep=1\n' >"$fixture/esp/omarchy/install.conf"
printf 't6034-stage2\n' >"$fixture/esp/omarchy/upgrade-272/boot.bin"
out=$(run_enable 2>&1) || fail 'touchid-enable should succeed and remove readiness file' "$out"
[[ ! -e $fixture/esp/omarchy/upgrade-272-ready.json && ! -e $fixture/esp/omarchy/.upgrade-272-ready.json.tmp.123 ]] ||
  fail 'turning Touch ID on must remove upgrade-272-ready.json and temp leftovers'
[[ -f $fixture/esp/omarchy/install.conf && -f $fixture/esp/omarchy/upgrade-272/boot.bin ]] ||
  fail 'turning Touch ID on must keep sibling files and T6034 boot.bin intact'
pass 'turning Touch ID on removes upgrade-272-ready.json while keeping sibling files and T6034 boot.bin'

# 2. If upgrade-272-ready.json cannot be removed (e.g. non-empty dir at that path), fail before modprobe.
rm -f "$fixture/etc/touchid-on" "$fixture/sep-bio" "$fixture/keybag" "$fixture/calls"
mkdir -p "$fixture/esp/omarchy/upgrade-272-ready.json/blocker"
if out=$(run_enable 2>&1); then
  fail 'touchid-enable must refuse if upgrade-272-ready.json cannot be removed' "$out"
fi
grep -Fq 'could not be removed' <<<"$out" || fail 'wrong error on unremovable readiness file' "$out"
[[ ! -e $fixture/calls && ! -e $fixture/etc/touchid-on ]] ||
  fail 'must not write touchid-on or call modprobe when readiness file remains'
rm -rf "$fixture/esp/omarchy/upgrade-272-ready.json"
pass 'unremovable readiness file stops touchid-enable before recording touchid-on or loading apple-sep'

# 3. No readiness file present works normally.
out=$(run_enable 2>&1) || fail 'touchid-enable should work when no readiness file exists' "$out"
pass 'touchid-enable succeeds cleanly when no readiness file exists'
