#!/bin/bash
set -euo pipefail
source "$(dirname "$0")/base-test.sh"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
mkdir -p "$work/bin"
printf '#!/bin/bash\necho "${PLATFORM:-aarch64-apple}"\n' >"$work/bin/omarchy-hw-platform"
stub_apple_predicate "$work/bin"
printf '#!/bin/bash\necho 14e4:4433\n' >"$work/bin/lspci"
chmod +x "$work/bin/"*

root="$work/root"
"$ROOT"/install "$root"
setup="$root/usr/bin/omarchy-mac-setup-system"
unit=omarchy-mac-powerprofiles-floor.service
wants="$root/etc/systemd/system/graphical.target.wants/$unit"
marker="$root/var/lib/omarchy-mac/powerprofiles-floor-configured"
# Arch disables every unit no preset names.
mkdir -p "$root/usr/lib/systemd/system-preset"
echo 'disable *' >"$root/usr/lib/systemd/system-preset/99-default.preset"
floor() { PATH="$work/bin:$PATH" "$setup" "$root" 2>&1; }

[[ -f $root/usr/lib/systemd/system/$unit ]] || fail 'the package ships the floor unit'
[[ -f $root/usr/lib/systemd/system-preset/80-omarchy-mac-powerprofiles-floor.preset ]] ||
  fail 'the package ships the floor vendor preset'
grep -qx "enable $unit" "$root/usr/lib/systemd/system-preset/80-omarchy-mac-powerprofiles-floor.preset" ||
  fail 'the vendor preset enables the floor unit'
hook="$root/usr/share/libalpm/hooks/92-omarchy-mac-powerprofiles-floor-remove.hook"
[[ -f $hook ]] || fail 'the package ships the floor removal hook'
[[ "${hook##*/}" > "91-omarchy-mac-touchid-pam-remove.hook" ]] ||
  fail 'the floor removal hook sorts after aborting removal hooks'
grep -qx 'Operation = Remove' "$hook" && grep -qx 'When = PreTransaction' "$hook" &&
  grep -qx 'Target = omarchy-mac' "$hook" &&
  ! grep -Fq 'systemd-detect-virt' "$hook" &&
  grep -Fq '/usr/lib/omarchy-mac/powerprofiles-floor-remove || true' "$hook" ||
  fail 'the removal hook cleans up in PreTransaction including chroots without failing'
[[ -x $root/usr/lib/omarchy-mac/powerprofiles-floor-remove ]] ||
  fail 'the package ships the executable floor removal helper'
enable_hook="$root/usr/share/libalpm/hooks/92-omarchy-mac-powerprofiles-floor.hook"
[[ -f $enable_hook && ! -L $enable_hook ]] || fail 'the package ships the floor enable hook'
grep -qx 'Type = Package' "$enable_hook" &&
  grep -qx 'Target = omarchy-mac' "$enable_hook" &&
  grep -qx 'Type = Path' "$enable_hook" &&
  grep -qx 'Target = usr/bin/omarchy-powerprofiles-floor' "$enable_hook" &&
  grep -qx 'Operation = Install' "$enable_hook" &&
  grep -qx 'Operation = Upgrade' "$enable_hook" &&
  grep -qx 'When = PostTransaction' "$enable_hook" &&
  grep -Fq 'systemd-detect-virt --quiet --chroot' "$enable_hook" &&
  grep -Fq '! systemd-notify --booted' "$enable_hook" &&
  grep -Fq '/usr/lib/omarchy-mac/powerprofiles-floor-enable || true' "$enable_hook" ||
  fail 'the enable hook runs PostTransaction on omarchy-mac and runtime floor updates on booted roots without failing'
[[ -x $root/usr/lib/omarchy-mac/powerprofiles-floor-enable ]] &&
  [[ $(stat -c %a "$root/usr/lib/omarchy-mac/powerprofiles-floor-enable") == "755" ]] ||
  fail 'the package ships the executable floor enable helper'
grep -qx 'ExecStart=/usr/bin/omarchy-powerprofiles-floor monitor' "$root/usr/lib/systemd/system/$unit" ||
  fail 'the unit runs the runtime command'
grep -qx 'ConditionPathExists=/usr/bin/omarchy-powerprofiles-floor' "$root/usr/lib/systemd/system/$unit" ||
  fail 'the unit is skipped, not failed, without the runtime command'
grep -qx 'ExecCondition=/usr/bin/omarchy-hw-apple-silicon' "$root/usr/lib/systemd/system/$unit" ||
  fail 'the unit runs only on Apple Silicon'
grep -qx 'ExecCondition=/usr/bin/omarchy-powerprofiles-floor supports smallest-core' "$root/usr/lib/systemd/system/$unit" ||
  fail 'the unit checks smallest-core support on every start'
grep -qx 'WantedBy=graphical.target' "$root/usr/lib/systemd/system/$unit" ||
  fail 'the unit is wanted by graphical.target, after power-profiles-daemon, without a cycle'
grep -qx 'Environment=OMARCHY_POWERPROFILES_FLOOR_BALANCED=smallest-core' "$root/usr/lib/systemd/system/$unit" ||
  fail 'balanced floors at the efficiency cores'
grep -Fq 'SERVICE_RESULT' "$root/usr/lib/systemd/system/$unit" ||
  fail 'ExecStopPost= is gated on SERVICE_RESULT'
pass 'the package ships a floor unit that runs the runtime command'

output=$(floor)
[[ ! -e $wants && ! -e $marker ]] || fail 'setup waits for a runtime with omarchy-powerprofiles-floor'
[[ $output == *"Deferring the CPU frequency floor"* ]] || fail 'setup says it defers the floor' "$output"
pass 'setup defers the floor on a runtime without the command'

# A runtime whose floor cannot follow the efficiency cores would hold them at 768,
# even if a comment or message mentions "smallest-core".
cat >"$root/usr/bin/omarchy-powerprofiles-floor" <<'SH'
#!/bin/bash
# smallest-core mentioned in a comment only; unsupported subcommands exit 1
exit 1
SH
chmod 755 "$root/usr/bin/omarchy-powerprofiles-floor"
output=$(floor)
[[ ! -e $wants && ! -e $marker ]] || fail 'setup waits for a runtime whose interface reports smallest-core support'
[[ $output == *"cannot follow the efficiency cores"* ]] || fail 'setup says why it waits' "$output"
pass 'setup defers the floor on a runtime that mentions smallest-core without supporting it'

cat >"$root/usr/bin/omarchy-powerprofiles-floor" <<'SH'
#!/bin/bash
[[ ${1:-} == "supports" && ${2:-} == "smallest-core" ]]
SH
chmod 755 "$root/usr/bin/omarchy-powerprofiles-floor"
floor >/dev/null
[[ $(readlink "$wants") == "/usr/lib/systemd/system/$unit" && -f $marker ]] || fail 'setup enables the floor and records it'
pass 'setup enables the floor once the runtime supports smallest-core'

# Transition test: on an already-enabled root with the marker, swap in an older
# runtime command and run the unit's own ExecCondition= line (as systemd does).
cond_line=$(sed -n 's/^ExecCondition=\(\/usr\/bin\/omarchy-powerprofiles-floor .*\)/\1/p' "$root/usr/lib/systemd/system/$unit")
[[ -n $cond_line ]] || fail 'the unit declares an omarchy-powerprofiles-floor ExecCondition='
cond_cmd=${cond_line/\/usr\/bin\/omarchy-powerprofiles-floor/$root/usr/bin/omarchy-powerprofiles-floor}
[[ -L $wants && -f $marker ]] || fail 'downgrade test starts from an enabled root with the marker'
cat >"$root/usr/bin/omarchy-powerprofiles-floor" <<'SH'
#!/bin/bash
echo "Usage: omarchy-powerprofiles-floor [monitor|apply|release]" >&2
exit 1
SH
chmod 755 "$root/usr/bin/omarchy-powerprofiles-floor"
rc=0
/usr/bin/sh -c "$cond_cmd" >/dev/null 2>&1 || rc=$?
(( rc >= 1 && rc <= 254 )) || fail 'a downgraded runtime fails the unit ExecCondition= line cleanly' "rc=$rc"
pass 'a downgraded runtime on an enabled root skips cleanly via the unit ExecCondition='

# Restore the capable stub and verify the unit's ExecCondition= passes again.
cat >"$root/usr/bin/omarchy-powerprofiles-floor" <<'SH'
#!/bin/bash
[[ ${1:-} == "supports" && ${2:-} == "smallest-core" ]]
SH
chmod 755 "$root/usr/bin/omarchy-powerprofiles-floor"
/usr/bin/sh -c "$cond_cmd" >/dev/null 2>&1 || fail 'a capable runtime passes the unit ExecCondition= line'

# ExecStopPost= must skip release when ExecCondition= skips the start (SERVICE_RESULT=exec-condition),
# and run release when the service actually ran.
stop_line=$(sed -n 's/^ExecStopPost=\/usr\/bin\/sh -c //p' "$root/usr/lib/systemd/system/$unit")
stop_cmd=${stop_line#\'}
stop_cmd=${stop_cmd%\'}
stop_cmd=${stop_cmd//\$\$/\$}
release_log="$work/release.log"
cat >"$work/stub-floor" <<SH
#!/bin/bash
echo "\$*" >>"$release_log"
SH
chmod 755 "$work/stub-floor"
stop_cmd=${stop_cmd//\/usr\/bin\/omarchy-powerprofiles-floor/$work/stub-floor}
: >"$release_log"
SERVICE_RESULT=exec-condition /usr/bin/sh -c "$stop_cmd"
[[ ! -s $release_log ]] || fail 'ExecStopPost= skips release on an ExecCondition= skip' "$(cat "$release_log")"
SERVICE_RESULT=success /usr/bin/sh -c "$stop_cmd"
[[ $(<"$release_log") == "release" ]] || fail 'ExecStopPost= runs release after a normal stop' "$(cat "$release_log")"
pass 'ExecStopPost= skips release on ExecCondition= skips and runs it after a start'

# A failed preset leaves no marker, so the next run presets it.
rm "$wants" "$marker"
printf '#!/bin/bash\nfor argument in "$@"; do [[ $argument == "preset" ]] && exit 1; done\nexec /usr/bin/systemctl "$@"\n' >"$work/bin/systemctl"
chmod +x "$work/bin/systemctl"
floor >/dev/null 2>&1 || fail 'a failed preset does not abort setup'
[[ ! -e $marker ]] || fail 'a failed preset records nothing'
rm "$work/bin/systemctl"
floor >/dev/null
[[ $(readlink "$wants") == "/usr/lib/systemd/system/$unit" && -f $marker ]] || fail 'a rerun after a failed preset enables the floor'
pass 'a rerun after a failed preset enables the floor'

systemctl --root="$root" disable "$unit" >/dev/null 2>&1
floor >/dev/null
[[ ! -e $wants ]] || fail 'an explicit disable after setup survives'
pass 'an explicit disable after setup survives'

rm "$marker"
ln -s /dev/null "$root/etc/systemd/system/$unit"
floor >/dev/null || fail 'a masked floor unit does not fail setup'
[[ $(readlink "$root/etc/systemd/system/$unit") == /dev/null && ! -e $wants && ! -e $marker ]] || fail 'a masked floor unit stays masked'
rm "$root/etc/systemd/system/$unit"
mkdir -p "$root/etc/systemd/system-preset"
echo "disable $unit" >"$root/etc/systemd/system-preset/10-local.preset"
floor >/dev/null
[[ ! -e $wants && -f $marker ]] || fail 'an administrator preset outranks the package preset'
rm -f "$root/etc/systemd/system-preset/10-local.preset" "$marker"
pass 'masks and administrator presets keep the floor unit disabled'

# Removal cleanup: in a staged/chroot root it removes the vendor wants link and
# marker, while leaving administrator-owned links, unit masks, and explicit disables untouched.
floor >/dev/null
[[ $(readlink "$wants") == "/usr/lib/systemd/system/$unit" && -f $marker ]] || fail 'setup re-enables before removal check'
PATH="$work/bin:$PATH" "$root/usr/lib/omarchy-mac/powerprofiles-floor-remove" "$root"
[[ ! -L $wants && ! -e $wants && ! -e $marker ]] || fail 'removal removes vendor wants link and setup marker'
# Cross-arch repair (e.g. arch-chroot from x86_64) still cleans up the vendor wants link.
floor >/dev/null
[[ $(readlink "$wants") == "/usr/lib/systemd/system/$unit" && -f $marker ]] || fail 'setup re-enables before cross-arch removal check'
PLATFORM=x86_64 PATH="$work/bin:$PATH" "$root/usr/lib/omarchy-mac/powerprofiles-floor-remove" "$root"
[[ ! -L $wants && ! -e $wants && ! -e $marker ]] || fail 'cross-arch removal still cleans up vendor wants link and marker'
# Explicit disable survives remove, reinstall, and setup because the marker is kept when no vendor link was removed.
floor >/dev/null
systemctl --root="$root" disable "$unit" >/dev/null 2>&1
[[ ! -e $wants && -f $marker ]] || fail 'disable removes wants link while keeping marker'
PATH="$work/bin:$PATH" "$root/usr/lib/omarchy-mac/powerprofiles-floor-remove" "$root"
[[ ! -e $wants && -f $marker ]] || fail 'removal keeps setup marker when the floor was already disabled'
"$ROOT"/install "$root"
floor >/dev/null
[[ ! -e $wants && -f $marker ]] || fail 'an explicit disable survives remove, reinstall, and setup'
rm -f "$marker"
mkdir -p "${wants%/*}"
ln -s "/etc/systemd/system/$unit" "$wants"
ln -s /dev/null "$root/etc/systemd/system/$unit"
touch "$marker"
PATH="$work/bin:$PATH" "$root/usr/lib/omarchy-mac/powerprofiles-floor-remove" "$root"
[[ $(readlink "$wants") == "/etc/systemd/system/$unit" ]] || fail 'removal leaves administrator-owned wants links untouched'
[[ $(readlink "$root/etc/systemd/system/$unit") == /dev/null ]] || fail 'removal leaves unit masks untouched'
[[ -f $marker ]] || fail 'removal keeps setup marker when no vendor wants link was removed'
rm -f "$wants" "$root/etc/systemd/system/$unit" "$marker"
pass 'removal cleans package-managed state while keeping disables, custom links and masks'

# Live removal runs the shipped helper directly, stops the unit only on a booted
# Apple Silicon system (so release runs), skips stop in a chroot/unbooted/non-Apple
# environment, and never fails even if systemctl stop fails.
live_rm_root="$work/live-remove-root"
"$ROOT"/install "$live_rm_root"
mkdir -p "$work/live-rm-run" "$work/live-rm-bin" "$live_rm_root/etc/systemd/system/graphical.target.wants" "$live_rm_root/var/lib/omarchy-mac"
live_rm_helper="$live_rm_root/usr/lib/omarchy-mac/powerprofiles-floor-remove"
rm_calls="$work/rm-calls"
printf '#!/bin/bash\necho "${PLATFORM:-aarch64-apple}"\n' >"$work/live-rm-bin/omarchy-hw-platform"
stub_apple_predicate "$work/live-rm-bin"
cat >"$work/live-rm-bin/systemctl" <<'STUB'
#!/bin/bash
printf '%s\n' "$*" >>"$RM_CALLS"
exit "${STOP_RC:-0}"
STUB
printf '#!/bin/bash\nexit "${CHROOT_RC:-1}"\n' >"$work/live-rm-bin/systemd-detect-virt"
printf '#!/bin/bash\nexit "${BOOTED_RC:-0}"\n' >"$work/live-rm-bin/systemd-notify"
chmod +x "$work/live-rm-bin/"*
run_live_rm() {
  OMARCHY_MAC_ROOT="$live_rm_root" OMARCHY_MAC_RUN_SYSTEMD="$work/live-rm-run" \
    RM_CALLS="$rm_calls" PATH="$work/live-rm-bin:$PATH" "$live_rm_helper"
}
ln -s "/usr/lib/systemd/system/$unit" "$live_rm_root/etc/systemd/system/graphical.target.wants/$unit"
touch "$live_rm_root/var/lib/omarchy-mac/powerprofiles-floor-configured"
: >"$rm_calls"
run_live_rm
grep -Fxq "stop $unit" "$rm_calls" &&
  [[ ! -e $live_rm_root/etc/systemd/system/graphical.target.wants/$unit && ! -e $live_rm_root/var/lib/omarchy-mac/powerprofiles-floor-configured ]] ||
  fail 'live removal stops the floor unit and removes vendor link and marker' "$(cat "$rm_calls")"
mkdir -p "$live_rm_root/etc/systemd/system/graphical.target.wants"
ln -s "/usr/lib/systemd/system/$unit" "$live_rm_root/etc/systemd/system/graphical.target.wants/$unit"
touch "$live_rm_root/var/lib/omarchy-mac/powerprofiles-floor-configured"
: >"$rm_calls"
CHROOT_RC=0 run_live_rm
[[ ! -s $rm_calls && ! -e $live_rm_root/etc/systemd/system/graphical.target.wants/$unit && ! -e $live_rm_root/var/lib/omarchy-mac/powerprofiles-floor-configured ]] ||
  fail 'chroot removal skips systemctl stop while still cleaning link and marker' "$(cat "$rm_calls")"
mkdir -p "$live_rm_root/etc/systemd/system/graphical.target.wants"
ln -s "/usr/lib/systemd/system/$unit" "$live_rm_root/etc/systemd/system/graphical.target.wants/$unit"
touch "$live_rm_root/var/lib/omarchy-mac/powerprofiles-floor-configured"
: >"$rm_calls"
BOOTED_RC=1 run_live_rm
[[ ! -s $rm_calls && ! -e $live_rm_root/etc/systemd/system/graphical.target.wants/$unit && ! -e $live_rm_root/var/lib/omarchy-mac/powerprofiles-floor-configured ]] ||
  fail 'unbooted removal skips systemctl stop while still cleaning link and marker' "$(cat "$rm_calls")"
mkdir -p "$live_rm_root/etc/systemd/system/graphical.target.wants"
ln -s "/usr/lib/systemd/system/$unit" "$live_rm_root/etc/systemd/system/graphical.target.wants/$unit"
touch "$live_rm_root/var/lib/omarchy-mac/powerprofiles-floor-configured"
: >"$rm_calls"
PLATFORM=x86_64 run_live_rm
[[ ! -s $rm_calls && ! -e $live_rm_root/etc/systemd/system/graphical.target.wants/$unit && ! -e $live_rm_root/var/lib/omarchy-mac/powerprofiles-floor-configured ]] ||
  fail 'non-Apple removal skips systemctl stop while still cleaning link and marker' "$(cat "$rm_calls")"
mkdir -p "$live_rm_root/etc/systemd/system/graphical.target.wants"
ln -s "/usr/lib/systemd/system/$unit" "$live_rm_root/etc/systemd/system/graphical.target.wants/$unit"
touch "$live_rm_root/var/lib/omarchy-mac/powerprofiles-floor-configured"
: >"$rm_calls"
OMARCHY_MAC_ROOT="$live_rm_root" OMARCHY_MAC_RUN_SYSTEMD="$work/missing-run-systemd" \
  RM_CALLS="$rm_calls" PATH="$work/live-rm-bin:$PATH" "$live_rm_helper"
[[ ! -s $rm_calls && ! -e $live_rm_root/etc/systemd/system/graphical.target.wants/$unit && ! -e $live_rm_root/var/lib/omarchy-mac/powerprofiles-floor-configured ]] ||
  fail 'missing /run/systemd/system skips systemctl stop while still cleaning link and marker' "$(cat "$rm_calls")"
STOP_RC=1 run_live_rm ||
  fail 'a failed systemctl stop never fails removal'
pass 'live removal stops the monitor only on a booted Apple Silicon system and never fails the transaction'

# Live upgrade helper and hook: verify deferral, atomic marker publication,
# newly-enabled live starts, override preservation, and chroot/unbooted guards.
live_enable_root="$work/live-enable-root"
"$ROOT"/install "$live_enable_root"
mkdir -p "$work/live-enable-run" "$work/live-enable-bin" "$live_enable_root/usr/lib/systemd/system-preset"
echo 'disable *' >"$live_enable_root/usr/lib/systemd/system-preset/99-default.preset"
live_enable_helper="$live_enable_root/usr/lib/omarchy-mac/powerprofiles-floor-enable"
live_enable_wants="$live_enable_root/etc/systemd/system/graphical.target.wants/$unit"
live_enable_marker="$live_enable_root/var/lib/omarchy-mac/powerprofiles-floor-configured"
enable_calls="$work/enable-calls"
printf '#!/bin/bash\necho "${PLATFORM:-aarch64-apple}"\n' >"$work/live-enable-bin/omarchy-hw-platform"
stub_apple_predicate "$work/live-enable-bin"
cat >"$work/live-enable-bin/systemctl" <<'STUB'
#!/bin/bash
if [[ ${1:-} == --root=* ]]; then
  exec /usr/bin/systemctl "$@"
fi
printf '%s\n' "$*" >>"$ENABLE_CALLS"
case "$*" in
  "show -p ActiveState --value omarchy-mac-powerprofiles-floor.service")
    printf '%s\n' "${UNIT_ACTIVE_STATE:-inactive}"
    exit 0
    ;;
  "show -p Result,ConditionResult,ConditionTimestampMonotonic omarchy-mac-powerprofiles-floor.service")
    printf 'Result=%s\nConditionResult=%s\nConditionTimestampMonotonic=%s\n' \
      "${UNIT_RESULT:-success}" "${UNIT_COND_RESULT:-no}" "${UNIT_COND_TS:-0}"
    exit 0
    ;;
  "start --no-block omarchy-mac-powerprofiles-floor.service") exit "${START_RC:-0}" ;;
  *) exit 0 ;;
esac
STUB
printf '#!/bin/bash\nexit "${CHROOT_RC:-1}"\n' >"$work/live-enable-bin/systemd-detect-virt"
printf '#!/bin/bash\nexit "${BOOTED_RC:-0}"\n' >"$work/live-enable-bin/systemd-notify"
chmod +x "$work/live-enable-bin/"*

# Exercise the pacman hook's own Exec= shell guard with stubs.
hook_exec=$(sed -n 's/^Exec = \/usr\/bin\/sh -c //p' "$enable_hook")
hook_command=${hook_exec#\'}
hook_command=${hook_command%\'}
hook_log="$work/hook-exec.log"
cat >"$work/stub-enable-helper" <<'SH'
#!/bin/bash
echo "ran" >>"$HOOK_LOG"
exit "${HELPER_RC:-0}"
SH
chmod 755 "$work/stub-enable-helper"
hook_command=${hook_command//\/usr\/lib\/omarchy-mac\/powerprofiles-floor-enable/$work/stub-enable-helper}
: >"$hook_log"
CHROOT_RC=0 BOOTED_RC=0 HOOK_LOG="$hook_log" PATH="$work/live-enable-bin:$PATH" /usr/bin/sh -c "$hook_command"
[[ ! -s $hook_log ]] || fail 'enable hook skips the helper inside a chroot' "$(cat "$hook_log")"
: >"$hook_log"
CHROOT_RC=1 BOOTED_RC=1 HOOK_LOG="$hook_log" PATH="$work/live-enable-bin:$PATH" /usr/bin/sh -c "$hook_command"
[[ ! -s $hook_log ]] || fail 'enable hook skips the helper on an unbooted root' "$(cat "$hook_log")"
: >"$hook_log"
CHROOT_RC=1 BOOTED_RC=0 HOOK_LOG="$hook_log" PATH="$work/live-enable-bin:$PATH" /usr/bin/sh -c "$hook_command"
[[ $(<"$hook_log") == "ran" ]] || fail 'enable hook invokes the helper on a booted non-chroot root' "$(cat "$hook_log")"
: >"$hook_log"
CHROOT_RC=1 BOOTED_RC=0 HELPER_RC=1 HOOK_LOG="$hook_log" PATH="$work/live-enable-bin:$PATH" /usr/bin/sh -c "$hook_command" ||
  fail 'enable hook never fails the pacman transaction when the helper fails'
pass 'enable hook Exec= skips chroot/unbooted roots and never fails the transaction'

if (( EUID != 0 )); then
  run_live_enable() {
    OMARCHY_MAC_ROOT="$live_enable_root" OMARCHY_MAC_RUN_SYSTEMD="${RUN_SYSTEMD:-$work/live-enable-run}" \
      ENABLE_CALLS="$enable_calls" PATH="$work/live-enable-bin:$PATH" "$live_enable_helper" "$@" 2>&1
  }

  # Missing omarchy-powerprofiles-floor defers without marker or live start.
  : >"$enable_calls"
  output=$(run_live_enable)
  [[ ! -L $live_enable_wants && ! -e $live_enable_wants && ! -e $live_enable_marker && ! -s $enable_calls &&
    $output == *"Deferring the CPU frequency floor"* ]] ||
    fail 'enable helper defers when omarchy-powerprofiles-floor is missing' "$output | $(cat "$enable_calls")"

  # Older runtime without smallest-core defers without marker or live start.
  cat >"$live_enable_root/usr/bin/omarchy-powerprofiles-floor" <<'SH'
#!/bin/bash
exit 1
SH
  chmod 755 "$live_enable_root/usr/bin/omarchy-powerprofiles-floor"
  : >"$enable_calls"
  output=$(run_live_enable)
  [[ ! -L $live_enable_wants && ! -e $live_enable_wants && ! -e $live_enable_marker && ! -s $enable_calls &&
    $output == *"cannot follow the efficiency cores"* ]] ||
    fail 'enable helper defers when runtime lacks smallest-core support' "$output | $(cat "$enable_calls")"

  # Pre-existing enablement (e.g. image apply_presets before smallest-core) records
  # the marker without starting so a later disable sticks after runtime upgrade.
  mkdir -p "${live_enable_wants%/*}"
  ln -s "/usr/lib/systemd/system/$unit" "$live_enable_wants"
  : >"$enable_calls"
  UNIT_RESULT=exec-condition UNIT_COND_RESULT=no UNIT_COND_TS=12345 run_live_enable >/dev/null
  [[ $(readlink "$live_enable_wants") == "/usr/lib/systemd/system/$unit" && -f $live_enable_marker && ! -s $enable_calls ]] ||
    fail 'pre-existing enablement records marker without starting before smallest-core' "$(cat "$enable_calls")"
  systemctl --root="$live_enable_root" disable "$unit" >/dev/null 2>&1
  cat >"$live_enable_root/usr/bin/omarchy-powerprofiles-floor" <<'SH'
#!/bin/bash
[[ ${1:-} == "supports" && ${2:-} == "smallest-core" ]]
SH
  chmod 755 "$live_enable_root/usr/bin/omarchy-powerprofiles-floor"
  : >"$enable_calls"
  run_live_enable >/dev/null
  [[ ! -L $live_enable_wants && ! -e $live_enable_wants && -f $live_enable_marker && ! -s $enable_calls ]] ||
    fail 'disable after pre-existing image enablement sticks once smallest-core arrives' "$(cat "$enable_calls")"
  rm -f "$live_enable_marker"

  # Capable runtime on non-Apple Silicon is skipped completely.
  : >"$enable_calls"
  PLATFORM=x86_64 run_live_enable >/dev/null
  [[ ! -L $live_enable_wants && ! -e $live_enable_wants && ! -e $live_enable_marker && ! -s $enable_calls ]] ||
    fail 'enable helper skips non-Apple Silicon hosts' "$(cat "$enable_calls")"

  # Once capable on Apple Silicon, enable helper presets, stamps marker, reloads, and starts.
  : >"$enable_calls"
  run_live_enable >/dev/null
  [[ $(readlink "$live_enable_wants") == "/usr/lib/systemd/system/$unit" && -f $live_enable_marker ]] &&
    grep -Fxq 'daemon-reload' "$enable_calls" &&
    grep -Fxq "start --no-block $unit" "$enable_calls" ||
    fail 'enable helper enables, writes marker, reloads, and starts on booted Apple Silicon' "$(cat "$enable_calls")"

  # Repeat runs are idempotent and never restart an active or stopped unit once marked.
  : >"$enable_calls"
  UNIT_ACTIVE_STATE=active run_live_enable >/dev/null
  [[ $(readlink "$live_enable_wants") == "/usr/lib/systemd/system/$unit" && -f $live_enable_marker ]] &&
    ! grep -Eq '^(show -p Result|daemon-reload|start )' "$enable_calls" ||
    fail 'repeat enable helper runs do not reload or start an active unit once marked' "$(cat "$enable_calls")"
  : >"$enable_calls"
  UNIT_RESULT=success UNIT_COND_RESULT=yes UNIT_COND_TS=12345 run_live_enable >/dev/null
  ! grep -Eq '^(daemon-reload|start )' "$enable_calls" ||
    fail 'repeat enable helper runs do not restart an admin-stopped unit once marked' "$(cat "$enable_calls")"

  # Explicit admin disable survives repeat hook runs and remove/reinstall cycles.
  systemctl --root="$live_enable_root" disable "$unit" >/dev/null 2>&1
  : >"$enable_calls"
  UNIT_RESULT=exec-condition UNIT_COND_RESULT=no UNIT_COND_TS=12345 run_live_enable >/dev/null
  [[ ! -L $live_enable_wants && ! -e $live_enable_wants && -f $live_enable_marker && ! -s $enable_calls ]] ||
    fail 'explicit disable survives enable helper rerun' "$(cat "$enable_calls")"
  PATH="$work/live-enable-bin:$PATH" "$live_enable_root/usr/lib/omarchy-mac/powerprofiles-floor-remove" "$live_enable_root"
  "$ROOT"/install "$live_enable_root"
  : >"$enable_calls"
  run_live_enable >/dev/null
  [[ ! -L $live_enable_wants && ! -e $live_enable_wants && -f $live_enable_marker && ! -s $enable_calls ]] ||
    fail 'explicit disable survives remove, reinstall, and enable helper' "$(cat "$enable_calls")"

  # Persistent and runtime masks stay masked without marker or live start.
  rm -f "$live_enable_marker"
  ln -s /dev/null "$live_enable_root/etc/systemd/system/$unit"
  : >"$enable_calls"
  run_live_enable >/dev/null
  [[ $(readlink "$live_enable_root/etc/systemd/system/$unit") == /dev/null &&
    ! -L $live_enable_wants && ! -e $live_enable_wants && ! -e $live_enable_marker && ! -s $enable_calls ]] ||
    fail 'persistent mask stays masked without marker or live start' "$(cat "$enable_calls")"
  rm -f "$live_enable_root/etc/systemd/system/$unit"
  mkdir -p "$live_enable_root/run/systemd/system"
  ln -s /dev/null "$live_enable_root/run/systemd/system/$unit"
  : >"$enable_calls"
  run_live_enable >/dev/null
  [[ $(readlink "$live_enable_root/run/systemd/system/$unit") == /dev/null &&
    ! -L $live_enable_wants && ! -e $live_enable_wants && ! -e $live_enable_marker && ! -s $enable_calls ]] ||
    fail 'runtime mask stays masked without marker or live start' "$(cat "$enable_calls")"
  rm -f "$live_enable_root/run/systemd/system/$unit"

  # Earlier-sorting, same-name disable, and ignore presets keep unit disabled without live start.
  mkdir -p "$live_enable_root/etc/systemd/system-preset"
  echo "disable $unit" >"$live_enable_root/etc/systemd/system-preset/10-local.preset"
  : >"$enable_calls"
  run_live_enable >/dev/null
  [[ ! -L $live_enable_wants && ! -e $live_enable_wants && -f $live_enable_marker && ! -s $enable_calls ]] ||
    fail 'earlier-sorting admin disable preset keeps unit disabled and skips live start' "$(cat "$enable_calls")"
  rm -f "$live_enable_root/etc/systemd/system-preset/10-local.preset" "$live_enable_marker"
  echo "disable $unit" >"$live_enable_root/etc/systemd/system-preset/80-omarchy-mac-powerprofiles-floor.preset"
  : >"$enable_calls"
  run_live_enable >/dev/null
  [[ ! -L $live_enable_wants && ! -e $live_enable_wants && -f $live_enable_marker && ! -s $enable_calls ]] ||
    fail 'same-name admin disable preset keeps unit disabled and skips live start' "$(cat "$enable_calls")"
  rm -f "$live_enable_root/etc/systemd/system-preset/80-omarchy-mac-powerprofiles-floor.preset" "$live_enable_marker"
  echo "ignore $unit" >"$live_enable_root/etc/systemd/system-preset/10-local.preset"
  : >"$enable_calls"
  run_live_enable >/dev/null
  [[ ! -L $live_enable_wants && ! -e $live_enable_wants && -f $live_enable_marker && ! -s $enable_calls ]] ||
    fail 'admin ignore preset leaves disabled unit disabled and skips live start' "$(cat "$enable_calls")"
  rm -f "$live_enable_root/etc/systemd/system-preset/10-local.preset" "$live_enable_marker"

  # Already-enabled unit with a local disable preset is disabled and marked without starting.
  echo "disable $unit" >"$live_enable_root/etc/systemd/system-preset/10-local.preset"
  mkdir -p "${live_enable_wants%/*}"
  ln -s "/usr/lib/systemd/system/$unit" "$live_enable_wants"
  : >"$enable_calls"
  run_live_enable >/dev/null
  [[ ! -L $live_enable_wants && ! -e $live_enable_wants && -f $live_enable_marker && ! -s $enable_calls ]] ||
    fail 'already-enabled unit with local disable preset is disabled and marked without starting' "$(cat "$enable_calls")"
  rm -f "$live_enable_root/etc/systemd/system-preset/10-local.preset" "$live_enable_marker"

  # Already-enabled inactive unit (including with an ignore preset) is marked, not started.
  echo "ignore $unit" >"$live_enable_root/etc/systemd/system-preset/10-local.preset"
  mkdir -p "${live_enable_wants%/*}"
  ln -s "/usr/lib/systemd/system/$unit" "$live_enable_wants"
  : >"$enable_calls"
  run_live_enable >/dev/null
  [[ $(readlink "$live_enable_wants") == "/usr/lib/systemd/system/$unit" && -f $live_enable_marker ]] &&
    ! grep -Eq '^(daemon-reload|start )' "$enable_calls" ||
    fail 'already-enabled inactive unit with ignore preset is marked without starting' "$(cat "$enable_calls")"
  rm -f "$live_enable_root/etc/systemd/system-preset/10-local.preset" "$live_enable_marker"

  # Admin-stopped unit (ran earlier, ConditionResult=yes) is marked without restarting.
  : >"$enable_calls"
  UNIT_RESULT=success UNIT_COND_RESULT=yes UNIT_COND_TS=12345 run_live_enable >/dev/null
  [[ $(readlink "$live_enable_wants") == "/usr/lib/systemd/system/$unit" && -f $live_enable_marker ]] &&
    ! grep -Eq '^(daemon-reload|start )' "$enable_calls" ||
    fail 'admin-stopped unit is marked without restarting' "$(cat "$enable_calls")"

  # Pre-enabled unit whose boot skipped via ExecCondition= starts once smallest-core arrives.
  rm -f "$live_enable_marker"
  : >"$enable_calls"
  UNIT_RESULT=exec-condition UNIT_COND_RESULT=yes UNIT_COND_TS=12345 run_live_enable >/dev/null
  [[ $(readlink "$live_enable_wants") == "/usr/lib/systemd/system/$unit" && -f $live_enable_marker ]] &&
    grep -Fxq 'daemon-reload' "$enable_calls" &&
    grep -Fxq "start --no-block $unit" "$enable_calls" ||
    fail 'pre-enabled unit skipped by ExecCondition= starts after upgrade' "$(cat "$enable_calls")"

  # Already-marked enabled unit whose boot skipped via ConditionPathExists= starts once supported.
  : >"$enable_calls"
  UNIT_RESULT=success UNIT_COND_RESULT=no UNIT_COND_TS=12345 run_live_enable >/dev/null
  grep -Fxq 'daemon-reload' "$enable_calls" &&
    grep -Fxq "start --no-block $unit" "$enable_calls" ||
    fail 'already-marked unit skipped by ConditionPathExists= starts once supported' "$(cat "$enable_calls")"
  rm -f "$live_enable_wants" "$live_enable_marker"

  # Non-inactive units (active, activating, failed) are preset and marked without starting.
  for active_state in active activating failed; do
    rm -f "$live_enable_wants" "$live_enable_marker"
    : >"$enable_calls"
    UNIT_ACTIVE_STATE="$active_state" run_live_enable >/dev/null
    [[ $(readlink "$live_enable_wants") == "/usr/lib/systemd/system/$unit" && -f $live_enable_marker ]] &&
      ! grep -Eq '^(daemon-reload|start )' "$enable_calls" ||
      fail "non-inactive ($active_state) unit is not started by enable helper" "$(cat "$enable_calls")"
  done

  # Failed live start warns without failing the helper.
  rm -f "$live_enable_wants" "$live_enable_marker"
  : >"$enable_calls"
  output=$(START_RC=1 run_live_enable) || fail 'failed live start does not fail enable helper'
  [[ $(readlink "$live_enable_wants") == "/usr/lib/systemd/system/$unit" && -f $live_enable_marker &&
    $output == *"CPU frequency floor did not start"* ]] ||
    fail 'failed live start reports a warning and keeps preset/marker' "$output"

  # Unexpected marker types and marker write/publish failures never leave half-enabled state.
  rm -f "$live_enable_wants" "$live_enable_marker"
  mkdir -p "$live_enable_marker"
  : >"$enable_calls"
  output=$(run_live_enable)
  [[ -d $live_enable_marker && ! -e $live_enable_marker/null &&
    ! -L $live_enable_wants && ! -e $live_enable_wants && ! -s $enable_calls &&
    $output == *"preserving unexpected"* ]] ||
    fail 'directory at marker path is rejected without creating null or enabling' "$output"
  rmdir "$live_enable_marker"
  ln -s "$work/unused-marker-target" "$live_enable_marker"
  : >"$enable_calls"
  output=$(run_live_enable)
  [[ -L $live_enable_marker && ! -L $live_enable_wants && ! -e $live_enable_wants && ! -s $enable_calls &&
    $output == *"preserving unexpected"* ]] ||
    fail 'symlink at marker path is rejected without enabling' "$output"
  rm -f "$live_enable_marker"
  chmod 555 "$live_enable_root/var/lib/omarchy-mac"
  : >"$enable_calls"
  output=$(run_live_enable)
  chmod 755 "$live_enable_root/var/lib/omarchy-mac"
  [[ ! -L $live_enable_wants && ! -e $live_enable_wants && ! -e $live_enable_marker && ! -s $enable_calls &&
    $output == *"marker could not be prepared"* ]] ||
    fail 'unwritable marker directory aborts before presetting' "$output"
  mkdir -p "$work/fail-mv-bin"
  printf '#!/bin/bash\nexit 1\n' >"$work/fail-mv-bin/mv"
  chmod 755 "$work/fail-mv-bin/mv"
  : >"$enable_calls"
  output=$(OMARCHY_MAC_ROOT="$live_enable_root" OMARCHY_MAC_RUN_SYSTEMD="$work/live-enable-run" \
    ENABLE_CALLS="$enable_calls" PATH="$work/fail-mv-bin:$work/live-enable-bin:$PATH" "$live_enable_helper" 2>&1)
  [[ ! -L $live_enable_wants && ! -e $live_enable_wants && ! -e $live_enable_marker && ! -s $enable_calls &&
    $output == *"marker could not be saved"* ]] ||
    fail 'failed marker publication rolls back newly created enablement and skips start' "$output"
  [[ -z $(find "$live_enable_root/var/lib/omarchy-mac" -mindepth 1) ]] ||
    fail 'failed marker publication leaves no temporary marker files'

  # Chroot, unbooted root, missing /run/systemd/system, and explicit ROOT arg skip live start.
  rm -f "$live_enable_wants" "$live_enable_marker"
  : >"$enable_calls"
  CHROOT_RC=0 run_live_enable >/dev/null
  [[ $(readlink "$live_enable_wants") == "/usr/lib/systemd/system/$unit" && -f $live_enable_marker && ! -s $enable_calls ]] ||
    fail 'enable helper skips live start in a chroot' "$(cat "$enable_calls")"
  rm -f "$live_enable_wants" "$live_enable_marker"
  : >"$enable_calls"
  BOOTED_RC=1 run_live_enable >/dev/null
  [[ $(readlink "$live_enable_wants") == "/usr/lib/systemd/system/$unit" && -f $live_enable_marker && ! -s $enable_calls ]] ||
    fail 'enable helper skips live start on an unbooted root' "$(cat "$enable_calls")"
  rm -f "$live_enable_wants" "$live_enable_marker"
  : >"$enable_calls"
  RUN_SYSTEMD="$work/missing-run" run_live_enable >/dev/null
  [[ $(readlink "$live_enable_wants") == "/usr/lib/systemd/system/$unit" && -f $live_enable_marker && ! -s $enable_calls ]] ||
    fail 'enable helper skips live start when /run/systemd/system is absent' "$(cat "$enable_calls")"
  rm -f "$live_enable_wants" "$live_enable_marker"
  : >"$enable_calls"
  run_live_enable "$live_enable_root" >/dev/null
  [[ $(readlink "$live_enable_wants") == "/usr/lib/systemd/system/$unit" && -f $live_enable_marker && ! -s $enable_calls ]] ||
    fail 'enable helper skips live start when called with explicit ROOT argument' "$(cat "$enable_calls")"
  pass 'enable helper handles deferral, atomic marker, live start, overrides, and chroot/unbooted guards'
else
  pass 'live enable helper cases skipped as root'
fi

other="$work/other"
"$ROOT"/install "$other"
install -Dm755 /dev/null "$other/usr/bin/omarchy-powerprofiles-floor"
PLATFORM=aarch64-qualcomm PATH="$work/bin:$PATH" "$other/usr/bin/omarchy-mac-setup-system" "$other" >/dev/null 2>&1
[[ ! -e $other/etc/systemd/system/graphical.target.wants/$unit && ! -e $other/var/lib/omarchy-mac/powerprofiles-floor-configured ]] ||
  fail 'another platform gets no Apple floor'
pass 'another platform gets no Apple floor'

# verify warns about a setting systemd ignores but still exits 0, so any output
# fails, unless a trivial probe pointing at a staged executable fails too (as in
# emulated containers where RESOLVE_IN_ROOT returns EINVAL).
stub_systemd_boot_targets "$other"
printf '#!/bin/bash\nexit 0\n' >"$other/usr/bin/omarchy-hw-apple-silicon"
printf '#!/bin/bash\nexit 0\n' >"$other/usr/bin/omarchy-powerprofiles-floor"
printf '#!/bin/sh\nexit 0\n' >"$other/usr/bin/sh"
chmod 755 "$other/usr/bin/omarchy-hw-apple-silicon" "$other/usr/bin/omarchy-powerprofiles-floor" "$other/usr/bin/sh"
printf '[Service]\nExecStart=/usr/bin/omarchy-hw-apple-silicon\n' >"$other/usr/lib/systemd/system/probe.service"
if verify=$(systemd-analyze --root="$other" verify --man=no "/usr/lib/systemd/system/$unit" 2>&1) && [[ -z $verify ]]; then
  pass 'systemd accepts the floor unit without warnings'
elif probe=$(systemd-analyze --root="$other" verify --man=no /usr/lib/systemd/system/probe.service 2>&1) && [[ -z $probe ]]; then
  fail 'systemd accepts the floor unit without warnings' "$verify"
else
  pass 'systemd-analyze cannot verify units here; floor unit verification not run'
fi
