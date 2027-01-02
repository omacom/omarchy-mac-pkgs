#!/bin/bash
set -euo pipefail
# shellcheck disable=SC1091
source "$(dirname "$0")/base-test.sh"

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

stage="$work/stage"
"$ROOT/install" "$stage"

rule="$stage/usr/lib/udev/rules.d/66-omarchy-mac-ddc-i2c.rules"
hook="$stage/usr/share/libalpm/hooks/92-omarchy-mac-ddc-i2c.hook"

[[ -f $rule ]] || fail 'DDC/CI udev rule is staged'
[[ -f $hook ]] || fail 'DDC/CI pacman hook is staged'
grep -Fxq 'SUBSYSTEM=="i2c-dev", KERNEL=="i2c-[0-9]*", SUBSYSTEMS=="platform", DRIVERS=="apple-drm", TAG+="uaccess"' "$rule" ||
  fail 'udev rule grants uaccess only to platform apple-drm i2c-dev buses'

first_uaccess=$(printf '%s\n%s\n' '66-omarchy-mac-ddc-i2c.rules' '70-uaccess.rules' | LC_ALL=C sort | head -n1)
[[ $first_uaccess == "66-omarchy-mac-ddc-i2c.rules" ]] || fail "udev rule must sort before 70-uaccess.rules: $first_uaccess"

first_seat=$(printf '%s\n%s\n' '66-omarchy-mac-ddc-i2c.rules' '73-seat-late.rules' | LC_ALL=C sort | head -n1)
[[ $first_seat == "66-omarchy-mac-ddc-i2c.rules" ]] || fail "udev rule must sort before 73-seat-late.rules: $first_seat"

last_hook=$(printf '%s\n%s\n' '35-systemd-udev-reload.hook' '92-omarchy-mac-ddc-i2c.hook' | LC_ALL=C sort | tail -n1)
[[ $last_hook == "92-omarchy-mac-ddc-i2c.hook" ]] || fail "pacman hook must sort after 35-systemd-udev-reload.hook: $last_hook"

if command -v udevadm >/dev/null && udevadm verify --help >/dev/null 2>&1; then
  udevadm verify --resolve-names=never "$rule" >/dev/null ||
    fail 'udevadm verify rejected 66-omarchy-mac-ddc-i2c.rules'
fi
pass 'DDC/CI udev rule and hook stage with valid ordering and syntax'

{
  grep -Fxq 'Type = Path' "$hook" &&
    grep -Fxq 'Operation = Install' "$hook" &&
    grep -Fxq 'Operation = Upgrade' "$hook" &&
    grep -Fxq 'Target = usr/lib/udev/rules.d/66-omarchy-mac-ddc-i2c.rules' "$hook" &&
    grep -Fxq 'When = PostTransaction' "$hook"
} || fail 'pacman hook triggers PostTransaction on install and upgrade of the rule'

exec_line=$(sed -n 's/^Exec = \/usr\/bin\/sh -c '\''\(.*\)'\''$/\1/p' "$hook")
[[ -n $exec_line ]] || fail 'pacman hook defines a sh -c Exec command'
[[ $exec_line == *"[ -e /etc/systemd/do-not-udevadm-trigger-on-update ]"* ]] ||
  fail 'pacman hook honors /etc/systemd/do-not-udevadm-trigger-on-update'

opt_out="$work/do-not-udevadm-trigger-on-update"
test_exec_line=${exec_line//\/etc\/systemd\/do-not-udevadm-trigger-on-update/\'$opt_out\'}
[[ $test_exec_line != "$exec_line" ]] ||
  fail 'failed to substitute opt-out path for isolated hook execution tests'

mkdir -p "$work/bin"
cat >"$work/bin/systemd-detect-virt" <<'STUB'
#!/bin/bash
[[ ${IN_CHROOT:-0} == "1" ]]
STUB
cat >"$work/bin/systemd-notify" <<'STUB'
#!/bin/bash
[[ ${IS_BOOTED:-1} == "1" ]]
STUB
cat >"$work/bin/udevadm" <<'STUB'
#!/bin/bash
printf '%s\n' "$*" >>"$UDEVADM_LOG"
exit "${UDEVADM_RC:-0}"
STUB
chmod +x "$work/bin/"*

export UDEVADM_LOG="$work/udevadm.log"

: >"$UDEVADM_LOG"
PATH="$work/bin:$PATH" IN_CHROOT=1 IS_BOOTED=1 sh -c "$test_exec_line" ||
  fail 'hook must exit 0 in a chroot'
[[ ! -s $UDEVADM_LOG ]] || fail 'hook must not invoke udevadm in a chroot'

: >"$UDEVADM_LOG"
PATH="$work/bin:$PATH" IN_CHROOT=0 IS_BOOTED=0 sh -c "$test_exec_line" ||
  fail 'hook must exit 0 in an unbooted root'
[[ ! -s $UDEVADM_LOG ]] || fail 'hook must not invoke udevadm in an unbooted root'

: >"$UDEVADM_LOG"
: >"$opt_out"
PATH="$work/bin:$PATH" IN_CHROOT=0 IS_BOOTED=1 sh -c "$test_exec_line" ||
  fail 'hook must exit 0 when do-not-udevadm-trigger-on-update is present'
[[ ! -s $UDEVADM_LOG ]] ||
  fail 'hook must not invoke udevadm when do-not-udevadm-trigger-on-update is present'
rm -f "$opt_out"

: >"$UDEVADM_LOG"
PATH="$work/bin:$PATH" IN_CHROOT=0 IS_BOOTED=1 sh -c "$test_exec_line" ||
  fail 'hook must exit 0 on a booted system'
[[ $(<"$UDEVADM_LOG") == "trigger --action=change --subsystem-match=i2c-dev" ]] ||
  fail 'hook must trigger change events on i2c-dev on a booted system'

: >"$UDEVADM_LOG"
PATH="$work/bin:$PATH" IN_CHROOT=0 IS_BOOTED=1 UDEVADM_RC=1 sh -c "$test_exec_line" ||
  fail 'hook must never fail the pacman transaction when udevadm returns non-zero'
[[ $(<"$UDEVADM_LOG") == "trigger --action=change --subsystem-match=i2c-dev" ]] ||
  fail 'hook still invokes udevadm on a booted system when udevadm fails'
pass 'DDC/CI pacman hook skips chroot/unbooted/opt-out roots, triggers i2c-dev on booted systems, and never fails transactions'
