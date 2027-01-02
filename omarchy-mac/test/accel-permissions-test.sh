#!/bin/bash
set -euo pipefail
source "$(dirname "$0")/base-test.sh"

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
"$ROOT/install" "$work/stage"

rule=$work/stage/usr/lib/udev/rules.d/70-omarchy-mac-accel.rules
sysusers=$work/stage/usr/lib/sysusers.d/omarchy-mac-accel.conf
hook=$work/stage/usr/share/libalpm/hooks/36-omarchy-mac-accel-permissions.hook
helper=$work/stage/usr/lib/omarchy-mac/accel-permissions-apply

[[ -f $rule && ! -L $rule ]] || fail 'missing 70-omarchy-mac-accel.rules'
[[ -f $sysusers && ! -L $sysusers ]] || fail 'missing omarchy-mac-accel.conf sysusers drop-in'
[[ -f $hook && ! -L $hook ]] || fail 'missing 36-omarchy-mac-accel-permissions.hook'
[[ -x $helper && $(stat -c %a "$helper" 2>/dev/null || stat -f %Lp "$helper") == "755" ]] ||
  fail 'accel-permissions-apply is not executable 755'
[[ $(stat -c %a "$rule" 2>/dev/null || stat -f %Lp "$rule") == "644" ]] ||
  fail '70-omarchy-mac-accel.rules does not have mode 644'
[[ $(stat -c %a "$sysusers" 2>/dev/null || stat -f %Lp "$sysusers") == "644" ]] ||
  fail 'omarchy-mac-accel.conf does not have mode 644'

if command -v udevadm >/dev/null && udevadm verify --help >/dev/null 2>&1; then
  udevadm verify --resolve-names=never --no-style "$rule" >/dev/null ||
    fail 'udevadm verify rejected 70-omarchy-mac-accel.rules'
fi

python3 - "$rule" "$sysusers" "$hook" <<'PY'
import fnmatch
import re
import sys
from pathlib import Path

rule_path, sysusers_path, hook_path = map(Path, sys.argv[1:4])

assert "50-udev-default.rules" < rule_path.name < "71-seat.rules" < "73-seat-late.rules", (
    f"unexpected rule sort order: {rule_path.name}"
)
assert "20-systemd-sysusers.hook" < "35-systemd-udev-reload.hook" < hook_path.name, (
    f"hook must sort after systemd sysusers and udev reload hooks: {hook_path.name}"
)

sysusers_lines = [
    line.split()
    for line in sysusers_path.read_text(encoding="utf-8").splitlines()
    if line.strip() and not line.lstrip().startswith("#")
]
assert sysusers_lines == [["g", "accel", "-"]], f"unexpected sysusers entries: {sysusers_lines!r}"

TOKEN = re.compile(r'([A-Z_]+(?:\{[^}]*\})?)\s*(==|!=|\+=|-=|:=|=)\s*"([^"]*)"')

def eval_udev(files, device):
    state = {"GROUP": "root", "MODE": "0600", "TAG": set()}
    for name in sorted(files):
        for line in files[name].splitlines():
            line = line.strip()
            if not line or line.startswith("#"):
                continue
            tokens = TOKEN.findall(line)
            ok = True
            for key, op, value in tokens:
                if op == "==":
                    ok = ok and any(fnmatch.fnmatchcase(device.get(key, ""), alt) for alt in value.split("|"))
                elif op == "!=":
                    ok = ok and not any(fnmatch.fnmatchcase(device.get(key, ""), alt) for alt in value.split("|"))
            if not ok:
                continue
            for key, op, value in tokens:
                if key == "TAG" and op == "+=":
                    state["TAG"].add(value)
                elif key in ("GROUP", "MODE") and op in ("=", ":="):
                    state[key] = value
    return state

rule_text = rule_path.read_text(encoding="utf-8")
default_rules = {"50-udev-default.rules": 'SUBSYSTEM=="accel", GROUP="render", MODE="0666"\n'}

active = eval_udev({**default_rules, rule_path.name: rule_text}, {"SUBSYSTEM": "accel", "KERNEL": "accel0"})
assert (active["GROUP"], active["MODE"]) == ("accel", "0660"), f"accel0 wrong group/mode: {active!r}"
assert "uaccess" in active["TAG"], f"accel0 missing uaccess tag: {active!r}"

second = eval_udev({**default_rules, rule_path.name: rule_text}, {"SUBSYSTEM": "accel", "KERNEL": "accel3"})
assert (second["GROUP"], second["MODE"]) == ("accel", "0660") and "uaccess" in second["TAG"], second

other = eval_udev({**default_rules, rule_path.name: rule_text}, {"SUBSYSTEM": "drm", "KERNEL": "renderD128"})
assert (other["GROUP"], other["MODE"]) == ("root", "0600") and not other["TAG"], other

masked = eval_udev({**default_rules, rule_path.name: ""}, {"SUBSYSTEM": "accel", "KERNEL": "accel0"})
assert (masked["GROUP"], masked["MODE"]) == ("render", "0666") and not masked["TAG"], masked
PY
pass '70-omarchy-mac-accel.rules and omarchy-mac-accel.conf stage with valid ordering, syntax, and permissions'

if command -v systemd-sysusers >/dev/null 2>&1; then
  sysroot=$work/sysroot
  mkdir -p "$sysroot/etc" "$sysroot/usr/lib/sysusers.d"
  : >"$sysroot/etc/passwd"
  : >"$sysroot/etc/group"
  cp "$sysusers" "$sysroot/usr/lib/sysusers.d/omarchy-mac-accel.conf"
  systemd-sysusers --root="$sysroot" >/dev/null
  grep -Eq '^accel:x:[0-9]+:$' "$sysroot/etc/group" ||
    fail 'systemd-sysusers did not create accel group' "$(<"$sysroot/etc/group")"
  pass 'real systemd-sysusers creates the accel group cleanly'
fi

grep -Fxq 'Target = usr/lib/udev/rules.d/70-omarchy-mac-accel.rules' "$hook" ||
  fail 'hook does not target 70-omarchy-mac-accel.rules'
grep -Fxq 'Target = usr/lib/sysusers.d/omarchy-mac-accel.conf' "$hook" ||
  fail 'hook does not target omarchy-mac-accel.conf'
grep -Fxq 'Target = usr/lib/omarchy-mac/accel-permissions-apply' "$hook" ||
  fail 'hook does not target accel-permissions-apply'
grep -Fxq 'When = PostTransaction' "$hook" || fail 'hook does not run PostTransaction'
grep -Fq 'systemd-detect-virt --quiet --chroot' "$hook" || fail 'hook missing chroot guard'
grep -Fq '! systemd-notify --booted' "$hook" || fail 'hook missing unbooted-root guard'
grep -Fq '/usr/lib/omarchy-mac/accel-permissions-apply' "$hook" || fail 'hook does not call accel-permissions-apply'

exec_line=$(sed -n 's/^Exec = //p' "$hook")
hook_cmd=${exec_line#/usr/bin/sh -c \'}
hook_cmd=${hook_cmd%\'}
hook_cmd=${hook_cmd//\/usr\/lib\/omarchy-mac\/accel-permissions-apply/accel-permissions-apply}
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
cat >"$hook_bin/accel-permissions-apply" <<'STUB'
#!/bin/bash
echo "accel-permissions-apply $*" >>"$HOOK_CALLS"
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
[[ $(<"$work/hook-calls") == "accel-permissions-apply " ]] ||
  fail 'hook did not run accel-permissions-apply on booted system' "$(<"$work/hook-calls")"
hook_run SYSTEMD_DETECT_VIRT=1 SYSTEMD_NOTIFY=0 APPLY_STATUS=1
pass '36-omarchy-mac-accel-permissions.hook skips chroot/unbooted roots, runs on booted systems, and never fails pacman'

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

helper_run=$helper
if (( EUID == 0 )); then
  helper_run=$work/accel-permissions-apply-root
  sed "s|^udev_control=/run/udev/control$|udev_control=\${OMARCHY_UDEV_CONTROL:-$sock}|" \
    "$helper" >"$helper_run"
  chmod +x "$helper_run"
fi

run_apply() {
  PATH="$mock_bin:$PATH" OMARCHY_UDEV_CONTROL=$sock UDEV_LOG=$udev_log "$helper_run"
}

# 1. Off Apple Silicon, helper exits 0 without touching udevadm.
: >"$udev_log"
PLATFORM=x86 run_apply
[[ ! -s $udev_log ]] || fail 'ran udevadm off Apple Silicon' "$(<"$udev_log")"
pass 'accel-permissions-apply is a no-op off Apple Silicon'

# 2. Without a live udev control socket, helper exits 0 without calling udevadm.
: >"$udev_log"
PATH="$mock_bin:$PATH" OMARCHY_UDEV_CONTROL="$work/missing.sock" UDEV_LOG=$udev_log "$helper_run"
[[ ! -s $udev_log ]] || fail 'ran udevadm without a udev control socket' "$(<"$udev_log")"
: >"$work/not-a-socket"
PATH="$mock_bin:$PATH" OMARCHY_UDEV_CONTROL="$work/not-a-socket" UDEV_LOG=$udev_log "$helper_run"
[[ ! -s $udev_log ]] || fail 'ran udevadm on a non-socket control path' "$(<"$udev_log")"
pass 'accel-permissions-apply skips cleanly when udevd is not running'

# 3. With a live udev control socket, helper reloads udev and triggers accel add events with a bounded settle, ignoring udevadm failures.
: >"$udev_log"
UDEV_RC=1 run_apply
expected=$'control --reload\ntrigger --action=add --subsystem-match=accel\nsettle --timeout=5'
[[ $(<"$udev_log") == "$expected" ]] ||
  fail 'accel-permissions-apply ran unexpected udevadm commands' "$(<"$udev_log")"
pass 'accel-permissions-apply reloads udev and replays accel add events with bounded settle'
