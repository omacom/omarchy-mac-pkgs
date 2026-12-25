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
