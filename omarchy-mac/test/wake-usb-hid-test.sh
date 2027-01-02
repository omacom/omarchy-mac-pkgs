#!/bin/bash
set -euo pipefail
source "$(dirname "$0")/base-test.sh"

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
"$ROOT/install" "$work/stage"

rule=$work/stage/usr/lib/udev/rules.d/63-omarchy-mac-wake-usb-hid.rules
hook=$work/stage/usr/share/libalpm/hooks/90-omarchy-mac-wake-usb-hid.hook
helper=$work/stage/usr/lib/omarchy-mac/wake-usb-hid-apply

[[ -f $rule && ! -L $rule ]] || fail 'missing 63-omarchy-mac-wake-usb-hid.rules'
[[ -f $hook && ! -L $hook ]] || fail 'missing 90-omarchy-mac-wake-usb-hid.hook'
[[ -x $helper && $(stat -c %a "$helper" 2>/dev/null || stat -f %Lp "$helper") == "755" ]] ||
  fail 'wake-usb-hid-apply is not executable 755'
[[ $(stat -c %a "$rule" 2>/dev/null || stat -f %Lp "$rule") == "644" ]] ||
  fail '63-omarchy-mac-wake-usb-hid.rules does not have mode 644'

expected_rule='ACTION=="add", SUBSYSTEM=="usb", ENV{DEVTYPE}=="usb_interface", ENV{OMARCHY_MAC_WAKE_USB_HID}!="0", ATTR{bInterfaceClass}=="03", ATTR{bInterfaceSubClass}=="01", ATTR{bInterfaceProtocol}=="01|02", TEST=="../power/wakeup", PROGRAM="/usr/lib/omarchy-mac/wake-usb-hid-apply --eligible", RESULT=="desktop", ATTR{../power/wakeup}="enabled"'
grep -Fxq "$expected_rule" "$rule" ||
  fail 'rule missing exact desktop USB keyboard/mouse wakeup match or inline ATTR assignment'
! grep -Fq 'RUN+=' "$rule" ||
  fail 'rule must set ATTR{../power/wakeup} inline rather than via RUN+= so later rules can opt out'
if command -v udevadm >/dev/null && udevadm verify --help >/dev/null 2>&1; then
  udevadm verify --resolve-names=never --no-style "$rule" >/dev/null ||
    fail 'udevadm verify rejected 63-omarchy-mac-wake-usb-hid.rules'
fi
pass '63-omarchy-mac-wake-usb-hid.rules stages with mode 644, matches boot keyboards/mice inline, and passes udevadm verify'

python3 - "$rule" <<'PY'
import fnmatch
import re
import sys
from pathlib import Path

TOKEN = re.compile(r'([A-Z_]+(?:\{[^}]*\})?)\s*(==|!=|\+=|-=|:=|=)\s*"([^"]*)"')

def eval_rules(files, dev, program_result="desktop"):
    env = dict(dev.get("env", {}))
    attrs = dict(dev.get("attrs", {}))
    tests = set(dev.get("tests", ()))
    for name in sorted(files):
        for raw in files[name].splitlines():
            line = raw.strip()
            if not line or line.startswith("#"):
                continue
            tokens = TOKEN.findall(line)
            matched = True
            result = ""
            for key, op, val in tokens:
                if op in ("==", "!="):
                    if key == "ACTION":
                        cur = dev.get("action", "")
                    elif key == "SUBSYSTEM":
                        cur = dev.get("subsystem", "")
                    elif key == "RESULT":
                        cur = result
                    elif key == "TEST":
                        ok = val in tests
                        matched = matched and (ok if op == "==" else not ok)
                        continue
                    elif key.startswith("ENV{") and key.endswith("}"):
                        cur = env.get(key[4:-1], "")
                    elif key.startswith("ATTR{") and key.endswith("}"):
                        cur = attrs.get(key[5:-1], "")
                    elif key.startswith("ATTRS{") and key.endswith("}"):
                        cur = dev.get("attrs_parent", {}).get(key[6:-1], "")
                    else:
                        cur = ""
                    hit = any(fnmatch.fnmatchcase(cur, alt) for alt in val.split("|"))
                    matched = matched and (hit if op == "==" else not hit)
                elif key == "PROGRAM" and op == "=":
                    if matched:
                        result = program_result
            if not matched:
                continue
            for key, op, val in tokens:
                if op in ("=", ":="):
                    if key.startswith("ENV{") and key.endswith("}"):
                        env[key[4:-1]] = val
                    elif key.startswith("ATTR{") and key.endswith("}"):
                        attrs[key[5:-1]] = val
    return attrs.get("../power/wakeup")

rule_text = Path(sys.argv[1]).read_text(encoding="utf-8")
base = {"63-omarchy-mac-wake-usb-hid.rules": rule_text}

def usb_iface(cls, sub, proto, vid="046d", pid="c52b", has_wakeup=True, removable="removable"):
    return {
        "action": "add",
        "subsystem": "usb",
        "env": {"DEVTYPE": "usb_interface"},
        "attrs": {
            "bInterfaceClass": cls,
            "bInterfaceSubClass": sub,
            "bInterfaceProtocol": proto,
            "../power/wakeup": "disabled",
        },
        "attrs_parent": {"idVendor": vid, "idProduct": pid, "removable": removable},
        "tests": {"../power/wakeup"} if has_wakeup else set(),
    }

# Desktop enables boot keyboards (03/01/01) and boot mice (03/01/02), including hub-attached removable=fixed.
assert eval_rules(base, usb_iface("03", "01", "01", removable="fixed"), "desktop") == "enabled"
assert eval_rules(base, usb_iface("03", "01", "02"), "desktop") == "enabled"

# Non-keyboard/mouse HID (security keys, headsets, display controls: 03/00/00) and mass storage (08) stay disabled.
assert eval_rules(base, usb_iface("03", "00", "00"), "desktop") == "disabled"
assert eval_rules(base, usb_iface("08", "06", "50"), "desktop") == "disabled"
assert eval_rules(base, usb_iface("03", "01", "02", has_wakeup=False), "desktop") == "disabled"

# MacBook / non-desktop returns empty PROGRAM result -> stays disabled.
assert eval_rules(base, usb_iface("03", "01", "02"), "") == "disabled"

# Higher-numbered per-device rule overrides 63- cleanly.
with_70 = {
    **base,
    "70-no-wake-mouse.rules": 'ACTION=="add", SUBSYSTEM=="usb", ENV{DEVTYPE}=="usb_interface", ATTRS{idVendor}=="046d", ATTRS{idProduct}=="c52b", ATTR{../power/wakeup}="disabled"\n',
}
assert eval_rules(with_70, usb_iface("03", "01", "02", vid="046d", pid="c52b"), "desktop") == "disabled"
assert eval_rules(with_70, usb_iface("03", "01", "02", vid="05ac", pid="024f"), "desktop") == "enabled"

# Earlier per-device rule setting OMARCHY_MAC_WAKE_USB_HID="0" suppresses 63- cleanly.
with_60 = {
    "60-no-wake-mouse.rules": 'ACTION=="add", SUBSYSTEM=="usb", ENV{DEVTYPE}=="usb_interface", ATTRS{idVendor}=="046d", ATTRS{idProduct}=="c52b", ENV{OMARCHY_MAC_WAKE_USB_HID}="0"\n',
    **base,
}
assert eval_rules(with_60, usb_iface("03", "01", "02", vid="046d", pid="c52b"), "desktop") == "disabled"
PY
pass 'rule matches desktop boot keyboards and mice (including fixed-hub keyboards), skips other HID, and supports per-device opt-outs'

grep -Fxq 'Operation = Install' "$hook" || fail 'hook missing Operation = Install'
grep -Fxq 'Operation = Upgrade' "$hook" || fail 'hook missing Operation = Upgrade'
grep -Fxq 'Target = usr/lib/udev/rules.d/63-omarchy-mac-wake-usb-hid.rules' "$hook" ||
  fail 'hook does not target 63-omarchy-mac-wake-usb-hid.rules'
grep -Fxq 'Target = usr/lib/omarchy-mac/wake-usb-hid-apply' "$hook" ||
  fail 'hook does not target wake-usb-hid-apply'
grep -Fxq 'When = PostTransaction' "$hook" || fail 'hook does not run PostTransaction'
grep -Fq 'systemd-detect-virt --quiet --chroot' "$hook" || fail 'hook missing chroot guard'
grep -Fq '! systemd-notify --booted' "$hook" || fail 'hook missing unbooted-root guard'
grep -Fq '/usr/lib/omarchy-mac/wake-usb-hid-apply --all' "$hook" || fail 'hook does not call wake-usb-hid-apply --all'

exec_line=$(sed -n 's/^Exec = //p' "$hook")
hook_cmd=${exec_line#/usr/bin/sh -c \'}
hook_cmd=${hook_cmd%\'}
hook_cmd=${hook_cmd//\/usr\/lib\/omarchy-mac\/wake-usb-hid-apply/wake-usb-hid-apply}
hook_bin=$work/hook-bin
mkdir -p "$hook_bin"
cat >"$hook_bin/systemd-detect-virt" <<'STUB'
#!/bin/bash
exit "${SYSTEMD_DETECT_VIRT:-1}"
STUB
cat >"$hook_bin/systemd-notify" <<'STUB'
#!/bin/bash
exit "${SYSTEMD_NOTIFY:-1}"
STUB
cat >"$hook_bin/wake-usb-hid-apply" <<'STUB'
#!/bin/bash
echo "wake-usb-hid-apply $*" >>"$HOOK_CALLS"
exit "${APPLY_STATUS:-0}"
STUB
chmod +x "$hook_bin/"*
hook_run() {
  : >"$work/hook-calls"
  env PATH="$hook_bin:/usr/bin:/bin" HOOK_CALLS="$work/hook-calls" "$@" sh -c "$hook_cmd" ||
    fail 'hook must never fail the pacman transaction' "$*"
}
hook_run SYSTEMD_DETECT_VIRT=0
[[ ! -s $work/hook-calls ]] || fail 'hook ran inside a chroot' "$(<"$work/hook-calls")"
hook_run SYSTEMD_DETECT_VIRT=1 SYSTEMD_NOTIFY=1
[[ ! -s $work/hook-calls ]] || fail 'hook ran on an unbooted root' "$(<"$work/hook-calls")"
hook_run SYSTEMD_DETECT_VIRT=1 SYSTEMD_NOTIFY=0
[[ $(<"$work/hook-calls") == "wake-usb-hid-apply --all" ]] ||
  fail 'hook did not run wake-usb-hid-apply --all on booted system' "$(<"$work/hook-calls")"
hook_run SYSTEMD_DETECT_VIRT=1 SYSTEMD_NOTIFY=0 APPLY_STATUS=1
pass '90-omarchy-mac-wake-usb-hid.hook runs on Install/Upgrade, skips chroot/unbooted roots, and never fails pacman'

mock_sys=$work/mock-sys
mock_bin=$work/mock-bin
udev_log=$work/udev.log
mkdir -p "$mock_bin"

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

sock=$work/udev.sock
python3 - "$sock" <<'PY'
import socket, sys
s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
s.bind(sys.argv[1])
PY

set_chassis() {
  rm -rf "$mock_sys"
  if [[ -n ${1:-} ]]; then
    mkdir -p "$mock_sys/firmware/devicetree/base"
    printf '%s\0' "$1" >"$mock_sys/firmware/devicetree/base/chassis-type"
  fi
}

helper_run=$helper
if (( EUID == 0 )); then
  helper_run=$work/wake-usb-hid-apply-root
  sed -e "s|^sys_root=/sys$|sys_root=$mock_sys|" \
    -e "s|^udev_control=/run/udev/control$|udev_control=\${OMARCHY_UDEV_CONTROL:-$sock}|" \
    "$helper" >"$helper_run"
  chmod +x "$helper_run"
fi

run_apply() {
  PATH="$mock_bin:$PATH" OMARCHY_SYS_ROOT=$mock_sys OMARCHY_UDEV_CONTROL=$sock UDEV_LOG=$udev_log "$helper_run" "$@"
}

# 1. Off Apple Silicon: --eligible outputs nothing, --all does not call udevadm.
set_chassis desktop
: >"$udev_log"
out=$(PLATFORM=x86 run_apply --eligible 2>&1)
[[ -z $out ]] || fail 'non-Apple platform must not report desktop eligibility' "$out"
PLATFORM=x86 run_apply --all
[[ ! -s $udev_log ]] || fail 'ran udevadm off Apple Silicon' "$(<"$udev_log")"
pass 'wake-usb-hid-apply is a no-op off Apple Silicon'

# 2. Laptop (MacBook) and missing chassis-type: --eligible outputs nothing, --all does not call udevadm.
for chassis in laptop ""; do
  set_chassis "$chassis"
  : >"$udev_log"
  out=$(run_apply --eligible 2>&1)
  [[ -z $out ]] || fail "chassis=$chassis must not be eligible" "$out"
  run_apply --all
  [[ ! -s $udev_log ]] || fail "chassis=$chassis must not run udevadm" "$(<"$udev_log")"
done
pass 'wake-usb-hid-apply skips MacBooks (laptop) and missing chassis-type'

# 3. Desktop Macs (Mac mini/Studio "desktop" and iMac "all-in-one", NUL-terminated): --eligible prints desktop with no stderr warnings.
for chassis in desktop all-in-one; do
  set_chassis "$chassis"
  stderr_file=$work/stderr
  out=$(run_apply --eligible 2>"$stderr_file")
  [[ $out == "desktop" ]] || fail "chassis=$chassis did not report desktop eligibility" "$out"
  [[ ! -s $stderr_file ]] || fail "NUL-terminated chassis=$chassis leaked stderr warnings" "$(<"$stderr_file")"
done
set_chassis desktop
pass 'desktop and all-in-one (iMac) Macs report eligibility cleanly with NUL-terminated device-tree chassis-type'

# 4. --all on desktop Mac without a live udev socket skips udevadm.
: >"$udev_log"
PATH="$mock_bin:$PATH" OMARCHY_SYS_ROOT=$mock_sys OMARCHY_UDEV_CONTROL="$work/missing.sock" UDEV_LOG=$udev_log "$helper_run" --all
[[ ! -s $udev_log ]] || fail '--all ran udevadm without a live udev socket' "$(<"$udev_log")"

# 5. --all on desktop Mac with a live udev socket reloads and triggers boot keyboards (01) and mice (02) cleanly.
: >"$udev_log"
UDEV_RC=1 run_apply --all
expected_udev=$(cat <<'EOF'
control --reload
trigger --action=add --subsystem-match=usb --property-match=DEVTYPE=usb_interface --attr-match=bInterfaceClass=03 --attr-match=bInterfaceSubClass=01 --attr-match=bInterfaceProtocol=01
trigger --action=add --subsystem-match=usb --property-match=DEVTYPE=usb_interface --attr-match=bInterfaceClass=03 --attr-match=bInterfaceSubClass=01 --attr-match=bInterfaceProtocol=02
settle --timeout=5
EOF
)
[[ $(<"$udev_log") == "$expected_udev" ]] ||
  fail '--all ran unexpected udevadm sequence' "$(<"$udev_log")"
pass 'wake-usb-hid-apply --all reloads udev and replays boot keyboard and mouse add events on desktop Macs'
