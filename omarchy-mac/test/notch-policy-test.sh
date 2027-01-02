#!/bin/bash
set -euo pipefail
source "$(dirname "$0")/base-test.sh"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

stage="$work/stage"
"$ROOT/install" "$stage"

helper="$stage/usr/lib/omarchy-mac/notch-policy-apply"
rule="$stage/usr/lib/udev/rules.d/94-omarchy-mac-notch.rules"
hook="$stage/usr/share/libalpm/hooks/92-omarchy-mac-notch-policy.hook"

[[ -x $helper ]] || fail 'notch-policy-apply is staged executable'
[[ -f $rule ]] || fail 'notch udev rule is staged'
[[ -f $hook ]] || fail 'notch policy pacman hook is staged'
grep -Fxq 'ACTION=="add", SUBSYSTEM=="drm", KERNEL=="card[0-9]*-eDP-[0-9]*", RUN+="/usr/lib/omarchy-mac/notch-policy-apply %k"' "$rule" ||
  fail 'udev rule runs notch-policy-apply on eDP connector add only'
if command -v udevadm >/dev/null && udevadm verify --help >/dev/null 2>&1; then
  udevadm verify --resolve-names=never "$rule" >/dev/null || fail 'notch udev rule verifies'
fi
grep -Fxq 'Operation = Install' "$hook" &&
  grep -Fxq 'Operation = Upgrade' "$hook" &&
  grep -Fxq 'Target = omarchy-mac' "$hook" ||
  fail 'pacman hook targets omarchy-mac install and upgrade'
grep -Fq 'systemd-detect-virt --quiet --chroot || ! systemd-notify --booted || /usr/lib/omarchy-mac/notch-policy-apply --if-unapplied || true' "$hook" ||
  fail 'pacman hook skips chroot/unbooted root, passes --if-unapplied, and never fails transaction'
pass 'stages notch-policy-apply, its udev rule, and its pacman hook'

mkdir -p "$work/bin" "$work/etc/modprobe.d" "$work/etc/udev/rules.d" \
  "$work/proc/device-tree/soc/dcp@1" "$work/run" \
  "$work/sys/class/drm/card1-eDP-1" \
  "$work/sys/class/drm/card1-DP-1" \
  "$work/sys/class/drm/card1-eDP-1a"
cat >"$work/bin/omarchy-hw-platform" <<'STUB'
#!/bin/bash
echo "${PLATFORM:-aarch64-apple}"
STUB
stub_apple_predicate "$work/bin"
chmod +x "$work/bin/"*

helper_run="$helper"
if (( EUID == 0 )); then
  helper_run="$work/notch-policy-apply"
  sed -e "s|^etc_root=/etc$|etc_root=$work/etc|" \
    -e "s|^proc_root=/proc$|proc_root=$work/proc|" \
    -e "s|^run_root=/run$|run_root=$work/run|" \
    -e "s|^sys_root=/sys$|sys_root=$work/sys|" "$helper" >"$helper_run"
  chmod +x "$helper_run"
fi

run_policy() {
  OMARCHY_ETC_ROOT="$work/etc" OMARCHY_PROC_ROOT="$work/proc" \
    OMARCHY_RUN_ROOT="$work/run" OMARCHY_SYS_ROOT="$work/sys" \
    OMARCHY_NOTCH_WAIT_ATTEMPTS="${WAIT_ATTEMPTS:-5}" OMARCHY_NOTCH_WAIT_STEP="${WAIT_STEP:-0.02}" \
    PATH="$work/bin:$PATH" "$helper_run" "$@"
}

edp="$work/sys/class/drm/card1-eDP-1/notch"
dp="$work/sys/class/drm/card1-DP-1/notch"
bad_edp="$work/sys/class/drm/card1-eDP-1a/notch"

# Udev add invocation writes shown to the named eDP connector only.
printf 'hidden\n' >"$edp"
printf 'hidden\n' >"$dp"
run_policy card1-eDP-1
[[ $(<"$edp") == "shown" ]] || fail 'udev invocation writes shown to card1-eDP-1'
[[ $(<"$dp") == "hidden" ]] || fail 'udev invocation leaves external DP connector untouched'

# Already-shown connector is left untouched without rewriting.
touch -t 202001010000 "$edp"
before_mtime=$(stat -c '%Y' "$edp" 2>/dev/null || stat -f '%m' "$edp")
run_policy card1-eDP-1
after_mtime=$(stat -c '%Y' "$edp" 2>/dev/null || stat -f '%m' "$edp")
[[ $before_mtime == "$after_mtime" && $(<"$edp") == "shown" ]] ||
  fail 'already-shown connector is not rewritten'
pass 'udev invocation writes shown once and leaves external connectors alone'

# No-argument invocation (pacman hook / live setup) scans valid eDP connectors only.
printf 'hidden\n' >"$edp"
printf 'hidden\n' >"$dp"
printf 'hidden\n' >"$bad_edp"
run_policy
[[ $(<"$edp") == "shown" ]] || fail 'scan invocation writes shown to card1-eDP-1'
[[ $(<"$dp") == "hidden" ]] || fail 'scan invocation ignores DP connectors'
[[ $(<"$bad_edp") == "hidden" ]] || fail 'scan invocation ignores non-numeric eDP suffixes'
pass 'pacman-hook scan applies shown to built-in eDP connectors only'

# --if-unapplied applies once per boot and preserves subsequent runtime hidden toggles.
rm -rf "$work/run/omarchy-mac"
printf 'hidden\n' >"$edp"
run_policy --if-unapplied
[[ $(<"$edp") == "shown" && -e $work/run/omarchy-mac/notch-policy-applied ]] ||
  fail '--if-unapplied applies shown on first run and records the boot stamp'
printf 'hidden\n' >"$edp"
run_policy --if-unapplied
[[ $(<"$edp") == "hidden" ]] ||
  fail '--if-unapplied preserves a runtime hidden toggle after policy was already applied'
rm -rf "$work/run/omarchy-mac"
printf 'shown\n' >"$edp"
run_policy card1-eDP-1
printf 'hidden\n' >"$edp"
run_policy --if-unapplied
[[ $(<"$edp") == "hidden" ]] ||
  fail 'udev boot application records the boot stamp so later --if-unapplied preserves hidden'
pass '--if-unapplied applies once per boot and preserves runtime hidden toggles'

# Platform gate, invalid connector arguments, and argument count validation.
printf 'hidden\n' >"$edp"
PLATFORM=x86 run_policy card1-eDP-1
PLATFORM=x86 run_policy
[[ $(<"$edp") == "hidden" ]] || fail 'non-Apple platform leaves notch untouched'

for bad in 'card1-DP-1' 'card1' '../etc' 'card1-eDP-1a'; do
  run_policy "$bad"
done
[[ $(<"$edp") == "hidden" ]] || fail 'invalid connector arguments are ignored cleanly'

if run_policy card1-eDP-1 extra 2>/dev/null; then
  fail 'extra arguments exit non-zero'
fi
pass 'platform gate and argument validation work cleanly'

# Administrator opt-outs via /etc/udev/rules.d and /etc/modprobe.d are respected.
printf 'hidden\n' >"$edp"
ln -s /dev/null "$work/etc/udev/rules.d/94-omarchy-mac-notch.rules"
run_policy
[[ $(<"$edp") == "hidden" ]] || fail 'masked udev rule blocks scan invocation'
rm "$work/etc/udev/rules.d/94-omarchy-mac-notch.rules"

printf 'hidden\n' >"$edp"
ln -s /dev/null "$work/etc/modprobe.d/asahi-notch.conf"
run_policy card1-eDP-1
run_policy
[[ $(<"$edp") == "hidden" ]] || fail '/dev/null modprobe mask opts out of shown policy'
rm "$work/etc/modprobe.d/asahi-notch.conf"

printf 'hidden\n' >"$edp"
rel_null=$(python3 -c 'import os, sys; print(os.path.relpath("/dev/null", sys.argv[1]))' "$work/etc/modprobe.d")
ln -s "$rel_null" "$work/etc/modprobe.d/asahi-notch.conf"
run_policy card1-eDP-1
[[ $(<"$edp") == "hidden" ]] || fail 'relative /dev/null modprobe mask opts out of shown policy'
rm "$work/etc/modprobe.d/asahi-notch.conf"

for content in \
  'options appledrm show_notch=0' \
  'options appledrm show_notch="0"' \
  'options appledrm show_notch="0 "' \
  "options appledrm show_notch='0'" \
  'options appledrm show_notch=1 show_notch="0"' \
  'options appledrm show_notch=1 show_notch="0 "' \
  'options appledrm show_notch=1 "show_notch=0"' \
  'options appledrm show_notch=1 "show_notch=0 "' \
  'options appledrm show_notch=1 show-notch=0' \
  'options appledrm show_notch=1 show-notch="0 "' \
  'options appledrm show_notch=1 show-notch=disabled' \
  'options appledrm show_notch=1 show_notch=\0' \
  'options appledrm show_notch=1 dyndbg="format foo#bar +p" show-notch=0' \
  'options appledrm show_notch=1 # show_notch=0' \
  "options appledrm show_notch=1 # owner's preference show_notch=0" \
  'options appledrm show_notch=0 # trailing text' \
  'options appledrm show-notch=off' \
  'options appledrm show_notch=N' \
  'options appledrm show_notch=false' \
  'options appledrm show_notch="false "' \
  'options appledrm show_notch=off' \
  'options appledrm show_notch=1 show_notch=0' \
  $'options appledrm show_notch=1 \\\n  show_notch=0' \
  $'options appledrm show_notch=0\n# example ending with backslash \\\noptions appledrm show_notch=1' \
  $'options appledrm show_notch=1\n# comment ending with two backslashes \\\\\noptions appledrm show_notch=0' \
  '# empty administrator shadow'; do
  printf 'hidden\n' >"$edp"
  printf '%s\n' "$content" >"$work/etc/modprobe.d/asahi-notch.conf"
  run_policy card1-eDP-1
  [[ $(<"$edp") == "hidden" ]] || fail "modprobe opt-out respected: $content"
done

for content in \
  'options appledrm show_notch=1' \
  'options appledrm show_notch="1"' \
  'options appledrm show_notch="1 "' \
  'options appledrm show-notch=1' \
  'options appledrm show-notch=enabled' \
  'options appledrm show_notch' \
  'options appledrm show-notch' \
  'options appledrm show_notch=0 show_notch=1' \
  'options appledrm show-notch=0 show-notch="1 "' \
  $'options appledrm show_notch=0 \\\n  show_notch=1' \
  $'# custom comment\noptions appledrm hdmi_audio=0 show_notch=Y'; do
  printf 'hidden\n' >"$edp"
  printf '%s\n' "$content" >"$work/etc/modprobe.d/asahi-notch.conf"
  run_policy card1-eDP-1
  [[ $(<"$edp") == "shown" ]] || fail "modprobe enable still applies shown: $content"
done
rm -f "$work/etc/modprobe.d/asahi-notch.conf"
pass 'administrator udev masks and modprobe opt-outs (including multiline) are preserved'

# Deterministic late_register wait tests using a stubbed sleep binary.
sleep_calls="$work/sleep-calls"
cat >"$work/bin/sleep" <<'STUB'
#!/bin/bash
printf '%s\n' "$1" >>"$SLEEP_CALLS"
count=$(wc -l <"$SLEEP_CALLS")
if [[ -n ${CREATE_NOTCH_ON_CALL:-} ]] && (( count == CREATE_NOTCH_ON_CALL )); then
  printf 'hidden\n' >"$CREATE_NOTCH_FILE"
fi
STUB
chmod +x "$work/bin/sleep"

# Positive case: notched 7.3+ panel creates notch on second wait step and gets shown.
rm -f "$edp"
: >"$sleep_calls"
printf '\0\0\0\100' >"$work/proc/device-tree/soc/dcp@1/apple,notch-height"
SLEEP_CALLS="$sleep_calls" CREATE_NOTCH_ON_CALL=2 CREATE_NOTCH_FILE="$edp" \
  run_policy card1-eDP-1
[[ $(<"$edp") == "shown" ]] || fail 'bounded wait catches late-registered notch attribute'
(( $(wc -l <"$sleep_calls") == 2 )) ||
  fail 'bounded wait stops as soon as notch attribute appears' "$(wc -l <"$sleep_calls")"

# Inverse: older kernel with show_notch parameter performs zero wait calls.
rm -f "$edp"
: >"$sleep_calls"
mkdir -p "$work/sys/module/appledrm/parameters"
printf 'Y\n' >"$work/sys/module/appledrm/parameters/show_notch"
SLEEP_CALLS="$sleep_calls" run_policy card1-eDP-1
(( $(wc -l <"$sleep_calls") == 0 )) ||
  fail 'older kernel with show_notch parameter performs zero wait calls' "$(wc -l <"$sleep_calls")"
rm -rf "$work/sys/module"

# Inverse: non-notched Mac without apple,notch-height performs zero wait calls.
rm -f "$work/proc/device-tree/soc/dcp@1/apple,notch-height"
: >"$sleep_calls"
SLEEP_CALLS="$sleep_calls" run_policy card1-eDP-1
(( $(wc -l <"$sleep_calls") == 0 )) ||
  fail 'non-notched Mac performs zero wait calls' "$(wc -l <"$sleep_calls")"

# Positive: /aliases/dcp resolves root /dcp@* (M4 Pro/Max) outside /soc/dcp*.
mkdir -p "$work/proc/device-tree/aliases" "$work/proc/device-tree/dcp@402e00000"
printf '/dcp@402e00000\0' >"$work/proc/device-tree/aliases/dcp"
printf '\0\0\0\100' >"$work/proc/device-tree/dcp@402e00000/apple,notch-height"
rm -f "$edp"
: >"$sleep_calls"
SLEEP_CALLS="$sleep_calls" CREATE_NOTCH_ON_CALL=2 CREATE_NOTCH_FILE="$edp" \
  run_policy card1-eDP-1
[[ $(<"$edp") == "shown" ]] || fail '/aliases/dcp root /dcp@* triggers bounded wait and applies shown'
(( $(wc -l <"$sleep_calls") == 2 )) ||
  fail '/aliases/dcp root /dcp@* stops waiting once notch appears' "$(wc -l <"$sleep_calls")"

# Positive: /aliases/dcp resolves /soc@*/dcp@* (16-inch M5 Max) outside /soc/dcp*.
mkdir -p "$work/proc/device-tree/soc@200000000/dcp@48ae00000"
printf '/soc@200000000/dcp@48ae00000\0' >"$work/proc/device-tree/aliases/dcp"
printf '\0\0\0\100' >"$work/proc/device-tree/soc@200000000/dcp@48ae00000/apple,notch-height"
rm -f "$edp"
: >"$sleep_calls"
SLEEP_CALLS="$sleep_calls" CREATE_NOTCH_ON_CALL=2 CREATE_NOTCH_FILE="$edp" \
  run_policy card1-eDP-1
[[ $(<"$edp") == "shown" ]] || fail '/aliases/dcp /soc@*/dcp@* triggers bounded wait and applies shown'
(( $(wc -l <"$sleep_calls") == 2 )) ||
  fail '/aliases/dcp /soc@*/dcp@* stops waiting once notch appears' "$(wc -l <"$sleep_calls")"

# Inverse: malformed relative /aliases/dcp without leading / performs zero wait calls.
printf 'dcp@402e00000\0' >"$work/proc/device-tree/aliases/dcp"
rm -f "$edp"
: >"$sleep_calls"
SLEEP_CALLS="$sleep_calls" run_policy card1-eDP-1
(( $(wc -l <"$sleep_calls") == 0 )) ||
  fail 'relative /aliases/dcp performs zero wait calls' "$(wc -l <"$sleep_calls")"

# Inverse: non-notched /aliases/dcp without apple,notch-height performs zero wait calls.
rm -f "$work/proc/device-tree/dcp@402e00000/apple,notch-height"
printf '/dcp@402e00000\0' >"$work/proc/device-tree/aliases/dcp"
rm -f "$edp"
: >"$sleep_calls"
SLEEP_CALLS="$sleep_calls" run_policy card1-eDP-1
(( $(wc -l <"$sleep_calls") == 0 )) ||
  fail 'non-notched /aliases/dcp performs zero wait calls' "$(wc -l <"$sleep_calls")"

rm -rf "$work/proc/device-tree/aliases" "$work/proc/device-tree/dcp@402e00000" \
  "$work/proc/device-tree/soc@200000000"
rm -f "$work/bin/sleep"
pass 'bounded late-register wait is deterministic and skips older kernels and non-notched Macs'

# omarchy-mac-setup-system only runs notch-policy-apply on a booted, non-chroot live root.
setup_stage="$work/setup-stage"
"$ROOT/install" "$setup_stage"
mkdir -p "$work/setup-live" "$work/setup-bin" "$setup_stage/usr/lib/systemd/system"
touch "$setup_stage/usr/lib/systemd/system/speakersafetyd.service"
policy_calls="$work/policy-calls"
cat >"$setup_stage/usr/lib/omarchy-mac/notch-policy-apply" <<'STUB'
#!/bin/bash
printf '%s\n' "called $*" >>"$POLICY_CALLS"
STUB
chmod +x "$setup_stage/usr/lib/omarchy-mac/notch-policy-apply"
# Stub unrelated setup helpers and binaries so the live guard test stays hermetic.
for unrelated in mpv-default-sync notch-modprobe-sync wifi-iwd-profiles electron-launchers steam-launcher; do
  printf '#!/bin/bash\nexit 0\n' >"$setup_stage/usr/lib/omarchy-mac/$unrelated"
  chmod +x "$setup_stage/usr/lib/omarchy-mac/$unrelated"
done
sed -e "s|\$root/|$setup_stage/|g" -e "s|\${root:-/}|$setup_stage|g" \
  -e "s|-d /run/systemd/system|-d $work/setup-live|" \
  "$setup_stage/usr/bin/omarchy-mac-setup-system" >"$work/setup-live-cmd"
chmod +x "$work/setup-live-cmd"
cp "$work/bin/omarchy-hw-platform" "$work/bin/omarchy-hw-apple-silicon" "$work/setup-bin/"
printf '#!/bin/bash\nexit 0\n' >"$work/setup-bin/systemctl"
printf '#!/bin/bash\nexit 0\n' >"$work/setup-bin/NetworkManager"
printf '#!/bin/bash\nexit 0\n' >"$work/setup-bin/modprobe"
printf '#!/bin/bash\nexit 0\n' >"$work/setup-bin/lspci"
printf '#!/bin/bash\nexit 1\n' >"$work/setup-bin/pacman"
cat >"$work/setup-bin/systemd-detect-virt" <<'STUB'
#!/bin/bash
exit "${IN_CHROOT:-1}"
STUB
cat >"$work/setup-bin/systemd-notify" <<'STUB'
#!/bin/bash
exit "${IS_BOOTED:-0}"
STUB
chmod +x "$work/setup-bin/"*

# Chroot with shared /run/systemd/system: skipped.
: >"$policy_calls"
POLICY_CALLS="$policy_calls" IN_CHROOT=0 IS_BOOTED=0 PATH="$work/setup-bin:$PATH" "$work/setup-live-cmd" >/dev/null 2>&1
[[ ! -s $policy_calls ]] || fail 'live setup skips notch-policy-apply inside a chroot'

# Unbooted root: skipped.
: >"$policy_calls"
POLICY_CALLS="$policy_calls" IN_CHROOT=1 IS_BOOTED=1 PATH="$work/setup-bin:$PATH" "$work/setup-live-cmd" >/dev/null 2>&1
[[ ! -s $policy_calls ]] || fail 'live setup skips notch-policy-apply on an unbooted root'

# Booted non-chroot live root: invoked with --if-unapplied.
: >"$policy_calls"
POLICY_CALLS="$policy_calls" IN_CHROOT=1 IS_BOOTED=0 PATH="$work/setup-bin:$PATH" "$work/setup-live-cmd" >/dev/null 2>&1
[[ $(<"$policy_calls") == "called --if-unapplied" ]] || fail 'live setup runs notch-policy-apply --if-unapplied on a booted non-chroot root' "$(cat "$policy_calls")"
pass 'omarchy-mac-setup-system gates notch-policy-apply against chroot and unbooted roots'
