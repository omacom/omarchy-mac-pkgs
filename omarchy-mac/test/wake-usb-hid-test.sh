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

grep -Fq 'ACTION=="add", SUBSYSTEM=="usb", ENV{DEVTYPE}=="usb_interface", ATTR{bInterfaceClass}=="03", RUN+="/usr/lib/omarchy-mac/wake-usb-hid-apply %k"' "$rule" ||
  fail 'rule missing USB HID match or wake-usb-hid-apply dispatch'
if command -v udevadm >/dev/null && udevadm verify --help >/dev/null 2>&1; then
  udevadm verify --resolve-names=never --no-style "$rule" >/dev/null ||
    fail 'udevadm verify rejected 63-omarchy-mac-wake-usb-hid.rules'
fi
pass '63-omarchy-mac-wake-usb-hid.rules stages with mode 644 and passes udevadm verify'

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
pass '90-omarchy-mac-wake-usb-hid.hook skips chroot/unbooted roots, runs on booted systems, and never fails pacman'

mock_sys=$work/mock-sys
mock_bin=$work/mock-bin
udev_log=$work/udev.log
mkdir -p "$mock_bin"

add_usb_dev() {
  local dev=$1 iface=$2 class=$3 rem=$4 has_wakeup=$5
  local usb=$mock_sys/bus/usb/devices
  mkdir -p "$usb/$dev/power" "$usb/$iface"
  printf '%s\n' "$class" >"$usb/$iface/bInterfaceClass"
  printf '%s\n' "$rem" >"$usb/$dev/removable"
  if [[ $has_wakeup == "yes" ]]; then
    printf 'disabled\n' >"$usb/$dev/power/wakeup"
  fi
}

seed_usb_sysfs() {
  rm -rf "$mock_sys"
  add_usb_dev 1-1 1-1:1.0 03 removable yes
  add_usb_dev 1-2.3 1-2.3:1.1 03 unknown yes
  add_usb_dev 1-4 1-4:1.0 03 fixed yes
  add_usb_dev 1-5 1-5:1.0 08 removable yes
  add_usb_dev 1-6 1-6:1.0 03 removable no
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

run_apply() {
  PATH="$mock_bin:$PATH" OMARCHY_SYS_ROOT=$mock_sys OMARCHY_ETC_ROOT=$work/mock-etc OMARCHY_RUN_ROOT=$work/mock-run UDEV_LOG=$udev_log "$helper" "$@"
}

assert_wakeup() {
  local dev=$1 expected=$2 label=$3
  local got
  got=$(<"$mock_sys/bus/usb/devices/$dev/power/wakeup")
  [[ $got == "$expected" ]] || fail "$label (expected $expected, got $got)"
}

# 1. Off Apple Silicon, helper exits 0 without touching udevadm or wakeup files.
seed_usb_sysfs
: >"$udev_log"
PLATFORM=x86 run_apply --all
[[ ! -s $udev_log ]] || fail 'ran udevadm off Apple Silicon' "$(<"$udev_log")"
assert_wakeup 1-1 disabled 'modified removable HID off Apple Silicon'
pass 'wake-usb-hid-apply is a no-op off Apple Silicon'

# 2. Per-interface udev dispatch enables only external wakeup-capable HID devices.
seed_usb_sysfs
run_apply 1-1:1.0
run_apply 1-2.3:1.1
run_apply 1-4:1.0
run_apply 1-5:1.0
run_apply 1-6:1.0
run_apply ../bad
run_apply usb1
assert_wakeup 1-1 enabled 'removable USB HID was not enabled'
assert_wakeup 1-2.3 enabled 'hub-attached unknown-removability USB HID was not enabled'
assert_wakeup 1-4 disabled 'fixed internal USB HID must remain disabled'
assert_wakeup 1-5 disabled 'non-HID USB mass storage must remain disabled'
[[ ! -e $mock_sys/bus/usb/devices/1-6/power/wakeup ]] ||
  fail 'must not create power/wakeup on non-wakeup-capable HID device'
pass 'per-interface dispatch enables external USB HID and skips fixed, non-HID, and non-wakeup devices'

# 3. --all mode reloads udev, enables attached external HID, and never fails on udevadm error.
seed_usb_sysfs
: >"$udev_log"
UDEV_RC=1 run_apply --all
[[ $(<"$udev_log") == "control --reload" ]] || fail '--all did not reload udev rules' "$(<"$udev_log")"
assert_wakeup 1-1 enabled 'removable USB HID missed by --all'
assert_wakeup 1-2.3 enabled 'hub-attached USB HID missed by --all'
assert_wakeup 1-4 disabled 'fixed internal USB HID modified by --all'
assert_wakeup 1-5 disabled 'non-HID device modified by --all'
[[ ! -e $mock_sys/bus/usb/devices/1-6/power/wakeup ]] ||
  fail '--all created power/wakeup on non-wakeup-capable device'
pass 'wake-usb-hid-apply --all enables attached external USB HID devices and skips fixed/non-HID'

# 4. Missing/vanishing sysfs attributes mid-scan (hot-unplug TOCTOU) do not abort --all.
seed_usb_sysfs
mkdir -p "$mock_sys/bus/usb/devices/1-0/power" "$mock_sys/bus/usb/devices/1-0:1.0"
mkdir -p "$mock_sys/bus/usb/devices/1-0.1/power" "$mock_sys/bus/usb/devices/1-0.1:1.0"
printf '03\n' >"$mock_sys/bus/usb/devices/1-0.1:1.0/bInterfaceClass"
ln -s /nonexistent "$mock_sys/bus/usb/devices/1-0.1/removable"
printf 'disabled\n' >"$mock_sys/bus/usb/devices/1-0.1/power/wakeup"
mkdir -p "$mock_sys/bus/usb/devices/1-0.2/power/wakeup" "$mock_sys/bus/usb/devices/1-0.2:1.0"
printf '03\n' >"$mock_sys/bus/usb/devices/1-0.2:1.0/bInterfaceClass"
printf 'removable\n' >"$mock_sys/bus/usb/devices/1-0.2/removable"
stderr_out=$(run_apply --all 2>&1 >/dev/null)
[[ -z $stderr_out ]] || fail 'failed sysfs read leaked stderr' "$stderr_out"
assert_wakeup 1-0.1 disabled 'unreadable removable did not fail closed'
assert_wakeup 1-1 enabled 'failed sysfs read aborted --all before 1-1'
assert_wakeup 1-2.3 enabled 'failed sysfs read aborted --all before 1-2.3'
pass 'failed sysfs reads mid-scan fail closed and do not abort wake-usb-hid-apply --all'

# 5. Administrator mask (/etc/udev/rules.d/63-omarchy-mac-wake-usb-hid.rules -> /dev/null) suppresses --all.
seed_usb_sysfs
mkdir -p "$work/mock-etc/udev/rules.d"
ln -s /dev/null "$work/mock-etc/udev/rules.d/63-omarchy-mac-wake-usb-hid.rules"
: >"$udev_log"
run_apply --all
[[ $(<"$udev_log") == "control --reload" ]] || fail 'masked --all did not reload udev rules' "$(<"$udev_log")"
assert_wakeup 1-1 disabled 'masked --all enabled removable USB HID'
assert_wakeup 1-2.3 disabled 'masked --all enabled hub-attached USB HID'
rm -rf "$work/mock-etc"
pass 'administrator mask in /etc/udev/rules.d prevents --all from enabling USB HID wakeup'

# 6. Runtime mask (/run/udev/rules.d/63-omarchy-mac-wake-usb-hid.rules -> /dev/null) also suppresses --all.
seed_usb_sysfs
mkdir -p "$work/mock-run/udev/rules.d"
ln -s /dev/null "$work/mock-run/udev/rules.d/63-omarchy-mac-wake-usb-hid.rules"
: >"$udev_log"
run_apply --all
[[ $(<"$udev_log") == "control --reload" ]] || fail 'runtime-masked --all did not reload udev rules' "$(<"$udev_log")"
assert_wakeup 1-1 disabled 'runtime-masked --all enabled removable USB HID'
assert_wakeup 1-2.3 disabled 'runtime-masked --all enabled hub-attached USB HID'
rm -rf "$work/mock-run"
pass 'runtime mask in /run/udev/rules.d prevents --all from enabling USB HID wakeup'
