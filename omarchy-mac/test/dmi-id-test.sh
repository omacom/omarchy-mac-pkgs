#!/bin/bash
set -euo pipefail
source "$(dirname "$0")/base-test.sh"

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
"$ROOT/install" "$work/stage"

hwdb=$work/stage/usr/lib/udev/hwdb.d/60-omarchy-mac-dmi-vendor.hwdb
rule=$work/stage/usr/lib/udev/rules.d/61-omarchy-mac-dmi-id.rules
hook=$work/stage/usr/share/libalpm/hooks/36-omarchy-mac-dmi-id.hook
helper=$work/stage/usr/lib/omarchy-mac/dmi-id-apply

[[ -f $hwdb && ! -L $hwdb && $(stat -c '%a' "$hwdb") == "644" ]] ||
  fail 'missing or wrong mode on 60-omarchy-mac-dmi-vendor.hwdb'
[[ -f $rule && ! -L $rule && $(stat -c '%a' "$rule") == "644" ]] ||
  fail 'missing or wrong mode on 61-omarchy-mac-dmi-id.rules'
[[ -f $hook && ! -L $hook && $(stat -c '%a' "$hook") == "644" ]] ||
  fail 'missing or wrong mode on 36-omarchy-mac-dmi-id.hook'
[[ -x $helper && $(stat -c '%a' "$helper") == "755" ]] ||
  fail 'dmi-id-apply is not executable 755'

python3 - "$rule" "$hook" <<'PY'
import sys
from pathlib import Path
rule_path, hook_path = map(Path, sys.argv[1:3])
assert "60-dmi-id.rules" < rule_path.name, f"{rule_path.name} must sort after 60-dmi-id.rules"
assert "25-systemd-hwdb.hook" < "35-systemd-udev-reload.hook" < hook_path.name, (
    f"{hook_path.name} must sort after systemd hwdb and udev reload hooks"
)
PY

if command -v udevadm >/dev/null && udevadm verify --help >/dev/null 2>&1; then
  udevadm verify --resolve-names=never --no-style "$rule" >/dev/null ||
    fail 'udevadm verify rejected 61-omarchy-mac-dmi-id.rules'
  pass 'udevadm verifies the DMI rule'
fi

# Verify the exact sed command imported by 61-omarchy-mac-dmi-id.rules preserves parentheses and only line 1.
printf 'MacBook Air (M1)\nignored second line\n' >"$work/product_name"
program=$(sed -n 's/.*IMPORT{program}="\([^"]*\)".*/\1/p' "$rule")
read -r -a command <<<"${program//%S%p/.}"
imported=$(cd "$work" && "${command[@]}")
[[ $imported == "ID_MODEL=MacBook Air (M1)" ]] ||
  fail 'sed import mangled product_name' "$imported"
pass '61-omarchy-mac-dmi-id.rules stages after 60-dmi-id.rules and preserves parentheses'

if command -v systemd-hwdb >/dev/null 2>&1; then
  hwdb_root=$work/hwdb-root
  mkdir -p "$hwdb_root/etc/udev/hwdb.d" "$hwdb_root/usr/lib/udev/hwdb.d"
  cp "$hwdb" "$hwdb_root/usr/lib/udev/hwdb.d/60-omarchy-mac-dmi-vendor.hwdb"
  printf 'dmi:*:svnOtherVendor:*\n ID_VENDOR_FROM_DATABASE=Other\n' >"$hwdb_root/usr/lib/udev/hwdb.d/99-other.hwdb"
  systemd-hwdb --root="$hwdb_root" --usr update
  [[ -f $hwdb_root/usr/lib/udev/hwdb.bin ]] ||
    fail 'systemd-hwdb --usr update did not write /usr/lib/udev/hwdb.bin'
  [[ ! -e $hwdb_root/etc/udev/hwdb.bin ]] ||
    fail 'systemd-hwdb --usr update unexpectedly created /etc/udev/hwdb.bin'
  apple_out=$(systemd-hwdb --root="$hwdb_root" query 'dmi:bvnAuroraSilicon:svnAppleInc.:pnMacBookAir(M1):')
  [[ $apple_out == "ID_VENDOR_FROM_DATABASE=Apple" ]] ||
    fail 'systemd-hwdb missed Apple DMI vendor mapping' "$apple_out"
  other_out=$(systemd-hwdb --root="$hwdb_root" query 'dmi:bvnOther:svnOtherVendor:pnLaptop:')
  [[ $other_out == "ID_VENDOR_FROM_DATABASE=Other" ]] ||
    fail 'systemd-hwdb corrupted unrelated DMI vendor' "$other_out"
  ln -s /dev/null "$hwdb_root/etc/udev/hwdb.d/60-omarchy-mac-dmi-vendor.hwdb"
  systemd-hwdb --root="$hwdb_root" --usr update
  [[ ! -e $hwdb_root/etc/udev/hwdb.bin ]] ||
    fail 'masked systemd-hwdb --usr update unexpectedly created /etc/udev/hwdb.bin'
  masked_out=$(systemd-hwdb --root="$hwdb_root" query 'dmi:bvnAuroraSilicon:svnAppleInc.:pnMacBookAir(M1):' || true)
  [[ -z $masked_out ]] ||
    fail '/dev/null hwdb mask did not suppress Apple vendor mapping' "$masked_out"
  other_after=$(systemd-hwdb --root="$hwdb_root" query 'dmi:bvnOther:svnOtherVendor:pnLaptop:')
  [[ $other_after == "ID_VENDOR_FROM_DATABASE=Other" ]] ||
    fail 'masking Apple hwdb broke unrelated hwdb entry' "$other_after"
  pass 'real systemd-hwdb --usr maps Apple Inc. to Apple, preserves other vendors, honors /dev/null masks, and avoids /etc/udev/hwdb.bin'
fi

grep -Fxq 'Target = usr/lib/udev/hwdb.d/60-omarchy-mac-dmi-vendor.hwdb' "$hook" ||
  fail 'hook does not target 60-omarchy-mac-dmi-vendor.hwdb'
grep -Fxq 'Target = usr/lib/udev/rules.d/61-omarchy-mac-dmi-id.rules' "$hook" ||
  fail 'hook does not target 61-omarchy-mac-dmi-id.rules'
grep -Fxq 'Target = usr/lib/omarchy-mac/dmi-id-apply' "$hook" ||
  fail 'hook does not target dmi-id-apply'
grep -Fxq 'When = PostTransaction' "$hook" || fail 'hook does not run PostTransaction'
grep -Fq 'systemd-detect-virt --quiet --chroot' "$hook" || fail 'hook missing chroot guard'
grep -Fq '! systemd-notify --booted' "$hook" || fail 'hook missing unbooted-root guard'
grep -Fq '/usr/lib/omarchy-mac/dmi-id-apply' "$hook" || fail 'hook does not call dmi-id-apply'

exec_line=$(sed -n 's/^Exec = //p' "$hook")
hook_cmd=${exec_line#/usr/bin/sh -c \'}
hook_cmd=${hook_cmd%\'}
hook_cmd=${hook_cmd//\/usr\/lib\/omarchy-mac\/dmi-id-apply/dmi-id-apply}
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
cat >"$hook_bin/dmi-id-apply" <<'STUB'
#!/bin/bash
echo "dmi-id-apply" >>"$HOOK_CALLS"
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
[[ $(<"$work/hook-calls") == "dmi-id-apply" ]] ||
  fail 'hook did not run dmi-id-apply on booted system' "$(<"$work/hook-calls")"
hook_run SYSTEMD_DETECT_VIRT=1 SYSTEMD_NOTIFY=0 APPLY_STATUS=1
pass '36-omarchy-mac-dmi-id.hook skips chroot/unbooted roots, runs on booted systems, and never fails pacman'

mock_bin=$work/mock-bin
call_log=$work/calls.log
mkdir -p "$mock_bin"
cat >"$mock_bin/systemd-hwdb" <<'STUB'
#!/bin/bash
printf 'systemd-hwdb %s\n' "$*" >>"$CALL_LOG"
exit "${HWDB_RC:-0}"
STUB
cat >"$mock_bin/udevadm" <<'STUB'
#!/bin/bash
printf 'udevadm %s\n' "$*" >>"$CALL_LOG"
exit "${UDEV_RC:-0}"
STUB
cat >"$mock_bin/omarchy-hw-platform" <<'STUB'
#!/bin/bash
echo "${PLATFORM:-aarch64-apple}"
STUB
stub_apple_predicate "$mock_bin"
chmod +x "$mock_bin/"*

sock=$work/udev.sock
python3 - "$sock" <<'PY'
import socket, sys
s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
s.bind(sys.argv[1])
PY

etc_root=$work/etc
mkdir -p "$etc_root/udev"

run_apply() {
  PATH="$mock_bin:$PATH" OMARCHY_UDEV_CONTROL=$sock OMARCHY_ETC_ROOT=$etc_root CALL_LOG=$call_log "$helper"
}

# 1. Off Apple Silicon, helper exits 0 without touching systemd-hwdb or udevadm.
: >"$call_log"
PLATFORM=x86 run_apply
[[ ! -s $call_log ]] || fail 'ran commands off Apple Silicon' "$(<"$call_log")"
pass 'dmi-id-apply is a no-op off Apple Silicon'

# 2. Without a live udev control socket, helper exits 0 without running commands.
: >"$call_log"
PATH="$mock_bin:$PATH" OMARCHY_UDEV_CONTROL="$work/missing.sock" OMARCHY_ETC_ROOT=$etc_root CALL_LOG=$call_log "$helper"
[[ ! -s $call_log ]] || fail 'ran commands without a udev control socket' "$(<"$call_log")"
pass 'dmi-id-apply skips cleanly when udevd is not running'

# 3. Stock system (no /etc/udev/hwdb.bin): uses --usr so /etc/udev/hwdb.bin is not created.
: >"$call_log"
HWDB_RC=1 UDEV_RC=1 run_apply
expected=$'systemd-hwdb --usr update\nudevadm control --reload\nudevadm trigger --action=change --subsystem-match=dmi\nudevadm settle --timeout=5'
[[ $(<"$call_log") == "$expected" ]] ||
  fail 'dmi-id-apply ran unexpected commands without /etc/udev/hwdb.bin' "$(<"$call_log")"
pass 'dmi-id-apply updates /usr/lib/udev/hwdb.bin via --usr when /etc/udev/hwdb.bin is absent'

# 4. System with a pre-existing /etc/udev/hwdb.bin: updates it in place so udev does not read stale data.
: >"$etc_root/udev/hwdb.bin"
: >"$call_log"
HWDB_RC=1 UDEV_RC=1 run_apply
expected_etc=$'systemd-hwdb update\nudevadm control --reload\nudevadm trigger --action=change --subsystem-match=dmi\nudevadm settle --timeout=5'
[[ $(<"$call_log") == "$expected_etc" ]] ||
  fail 'dmi-id-apply ran unexpected commands with existing /etc/udev/hwdb.bin' "$(<"$call_log")"
pass 'dmi-id-apply updates /etc/udev/hwdb.bin in place when already present'
