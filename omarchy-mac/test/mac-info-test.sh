#!/bin/bash
set -euo pipefail
source "$(dirname "$0")/base-test.sh"

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
"$ROOT/install" "$work/stage"
tool=$work/stage/usr/bin/omarchy-mac-info
[[ -x $tool ]] || fail 'omarchy-mac-info is installed executable'

unset PLATFORM CHANNEL DETECTOR_STATUS OMARCHY_PATH
mkdir "$work/bin"
cat >"$work/bin/omarchy-hw-platform" <<'STUB'
#!/bin/bash
echo "${PLATFORM:-aarch64-apple}"
exit "${DETECTOR_STATUS:-0}"
STUB
cat >"$work/bin/omarchy-channel-current" <<'STUB'
#!/bin/bash
# Like the runtime's: no OMARCHY_PATH is an error, and another path is a dev checkout.
set -u
[[ $OMARCHY_PATH == "/usr/share/omarchy" ]] || { echo dev; exit 0; }
echo "${CHANNEL:-edge}"
STUB
cat >"$work/bin/pacman" <<'STUB'
#!/bin/bash
[[ $1 == "-Q" && " $* " == *" omarchy-mac "* && " $* " == *" linux-aurora "* ]] || exit 2
echo 'private message from pacman' >&2
echo 'omarchy-dev 4.6.0.r10054.g3bb4045-1'
echo 'omarchy-dev 4.6.0.r10054.g3bb4045-1'
echo 'omarchy-mac 0.2.14-8'
echo 'linux-aurora 7.3.0.aurora24-1'
echo 'mesa-aurora 1:27.0.0_devel.20261220.243657.d3ab9bb2a08-3'
echo 'private-software 1.0'
exit 1
STUB
cat >"$work/bin/pacman-conf" <<'STUB'
#!/bin/bash
[[ $* == "--repo-list" ]] || exit 1
printf '%s\n' omarchy private-mirror core extra alarm
STUB
chmod +x "$work/bin/"*
export OMARCHY_MAC_INFO_ROOT=$work/root
tree=$work/root/proc/device-tree
mkdir -p "$tree/chosen" "$work/root/proc/sys/kernel"
printf 'Apple MacBook Pro (16-inch, M1 Max, 2021)\0' >"$tree/model"
printf 'private-token\0apple,j316c\0apple,t6001\0apple,arm-platform\0' >"$tree/compatible"
printf 'private-id\0' >"$tree/serial-number"
echo '7.3.0-22-1-ARCH' >"$work/root/proc/sys/kernel/osrelease"
printf '13.5\0' >"$tree/chosen/aurora,os-fw-version"
printf '12.4\0' >"$tree/chosen/asahi,os-fw-version"
printf '26.6.2\0' >"$tree/chosen/aurora,system-fw-version"
printf '27.2\0' >"$tree/chosen/asahi,system-fw-version"
printf 'mBoot-18000.161.10\0' >"$tree/chosen/aurora,iboot1-version"
printf 'mBoot-20457.41.3\0' >"$tree/chosen/asahi,iboot1-version"
printf 'v1.6.1-dirty\0' >"$tree/chosen/asahi,m1n1-stage1-version"
printf '1.0.0b21-gb31fa7f6\0' >"$tree/chosen/aurora,aura-stage2-version"
printf 'v1.6.2\0' >"$tree/chosen/asahi,m1n1-stage2-version"
printf '2026.07-g84382f65f672-dirty\0' >"$tree/chosen/u-boot,version"

# Only the stubs are on PATH. No installed commands, logging or upload tools.
info() { PATH="$work/bin" "$tool" "$@"; }
info >"$work/out" 2>"$work/err"
info --json >"$work/json" 2>>"$work/err"
if [[ -s $work/err ]] || grep -q private "$work/out" "$work/json"; then fail 'unrelated and private fields must stay out'; fi
python3 - "$work/json" "$work/out" <<'PY'
import json, pathlib, sys
data = json.loads(pathlib.Path(sys.argv[1]).read_text())
text = pathlib.Path(sys.argv[2]).read_text()
for key, value in {
    "model": "Apple MacBook Pro (16-inch, M1 Max, 2021)", "platform": "aarch64-apple",
    "board": "apple,j316c", "soc": "apple,t6001", "channel": "edge",
    "kernel": "7.3.0-22-1-ARCH", "os_fw_version": "13.5", "system_fw_version": "26.6.2",
    "iboot1_version": "mBoot-18000.161.10", "stage1_version": "v1.6.1-dirty",
    "stage2_version": "1.0.0b21-gb31fa7f6",
    "uboot_version": "2026.07-g84382f65f672-dirty",
}.items():
    assert data[key] == value and value in text, (key, data, text)
assert "OS firmware        13.5" in text.splitlines()
assert "System firmware    26.6.2" in text.splitlines()
assert data["packages"]["linux-aurora"] == "7.3.0.aurora24-1"
assert data["packages"]["mesa-aurora"].startswith("1:27.0.0_devel")
assert data["packages"]["omarchy-mac"] == "0.2.14-8"
assert text.count("omarchy-dev") == 1 and "7.3.0.aurora24-1" in text
assert data["repositories"] == ["omarchy", "other", "core", "extra", "alarm"]
PY
pass 'M1 Max report separates running kernel, installed packages and firmware and omits private fields'

printf '1.0.0b21\0' >"$tree/chosen/aura,stage1-version"
printf '1.0.0b18\0' >"$tree/chosen/aurora,aura-stage1-version"
info --json >"$work/aura"
printf 'unknown\0' >"$tree/chosen/aura,stage1-version"
info --json >"$work/alias"
python3 - "$work/aura" "$work/alias" <<'PY'
import json, pathlib, sys
primary, fallback = (json.loads(pathlib.Path(path).read_text()) for path in sys.argv[1:])
assert primary["stage1_version"] == "1.0.0b21"
assert fallback["stage1_version"] == "1.0.0b18"
PY
rm "$tree/chosen/aura,stage1-version" "$tree/chosen/aurora,aura-stage1-version"
pass 'the Aura stage 1 version takes priority and unknown values fall back to the Aurora alias'

printf 'Apple iMac (J833ct)\0' >"$tree/model"
printf 'apple,j833ctz\0apple,j833ct.private\0apple,t8152\0apple,j833ct\0apple,arm-platform\0' >"$tree/compatible"
info --json >"$work/json"
python3 - "$work/json" <<'PY'
import json, pathlib, sys
data = json.loads(pathlib.Path(sys.argv[1]).read_text())
assert data["board"] == "apple,j833ct" and data["soc"] == "apple,t8152"
PY
pass 'the board keeps both suffix letters and ignores malformed compatible entries'

printf 'apple,j313\0apple,t8103\0' >"$tree/compatible"
printf 'invalid\nprivate\0' >"$tree/model"
printf 'private\033[31m\0' >"$tree/chosen/aurora,os-fw-version"
printf '13.5\0' >"$tree/chosen/asahi,os-fw-version"
printf 'unknown\0' >"$tree/chosen/aurora,system-fw-version"
printf 'unknown\0' >"$tree/chosen/aurora,iboot1-version"
info --json >"$work/unknown-build"
rm "$tree/chosen/aurora,iboot1-version"
rm "$tree/chosen/aurora,aura-stage2-version" "$work/bin/pacman" "$work/bin/pacman-conf"
mkdir -p "$work/root/sys/firmware/devicetree"
mv "$tree" "$work/root/sys/firmware/devicetree/base"
channel() { info --json | grep -Fq "\"channel\": \"$1\""; }
channel edge || fail 'the installed channel is reported without OMARCHY_PATH'
OMARCHY_PATH='' channel edge || fail 'an empty OMARCHY_PATH counts as unset'
OMARCHY_PATH=/home/me/omarchy channel dev || fail 'a session on a linked checkout is reported as dev'
bootstrap=$work/root/usr/share/omarchy/default/bash/env-bootstrap
mkdir -p "${bootstrap%/*}"
echo 'export OMARCHY_PATH=/home/me/omarchy' >"$bootstrap"
channel dev || fail "a checkout the runtime's bootstrap finds is reported as dev without OMARCHY_PATH"
OMARCHY_PATH=/usr/share/omarchy channel edge || fail "the session's own OMARCHY_PATH comes first"
echo 'export OMARCHY_PATH=/usr/share/omarchy' >"$bootstrap"
channel edge || fail "the package the runtime's bootstrap falls back to is reported"
pass 'the channel is found with and without a desktop session, for the package and a linked checkout'
PLATFORM=apple-silicon CHANNEL=private info --json >"$work/json"
python3 - "$work/json" "$work/unknown-build" <<'PY'
import json, pathlib, sys
data = json.loads(pathlib.Path(sys.argv[1]).read_text())
unknown = json.loads(pathlib.Path(sys.argv[2]).read_text())
assert "private" not in str(data)
assert data["model"] is None and data["channel"] is None
assert data["board"] == "apple,j313" and data["soc"] == "apple,t8103"
assert data["os_fw_version"] == "13.5" and data["system_fw_version"] == "27.2"
assert data["iboot1_version"] == unknown["iboot1_version"] == "mBoot-20457.41.3"
assert data["stage1_version"] == "v1.6.1-dirty" and data["stage2_version"] == "v1.6.2"
assert not data["packages"] and not data["repositories"]
PY
pass 'M1 Air report accepts legacy firmware and platform names without a package database'

mkdir "$work/empty"
OMARCHY_MAC_INFO_ROOT="$work/empty" info --json >"$work/json"
python3 - "$work/json" <<'PY'
import json, pathlib, sys
data = json.loads(pathlib.Path(sys.argv[1]).read_text())
assert all(data[key] is None for key in (
    "board", "soc", "kernel", "os_fw_version", "system_fw_version", "iboot1_version",
    "stage1_version", "stage2_version", "uboot_version",
))
PY
pass 'missing firmware and kernel values stay unknown'

for platform in x86 aarch64; do
  if PLATFORM=$platform info >"$work/out" 2>"$work/err"; then fail "refuse $platform"; fi
  [[ ! -s $work/out ]] || fail 'off-platform reports must be empty'
done
if DETECTOR_STATUS=1 info >"$work/out" 2>"$work/err"; then fail 'refuse a failed platform check'; fi
rm "$work/bin/omarchy-hw-platform"
if info >"$work/out" 2>"$work/err"; then fail 'refuse a missing detector'; fi
info --help >"$work/out" || fail 'help must work without a detector'
grep -q -- '--json' "$work/out" || fail 'help must describe JSON'
if info --unknown >"$work/out" 2>"$work/err"; then fail 'reject unknown options'; fi
pass 'the report requires an Apple platform and help needs no detector'
