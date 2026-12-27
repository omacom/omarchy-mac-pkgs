#!/bin/bash
set -euo pipefail
source "$(dirname "$0")/base-test.sh"
unset PLATFORM
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
"$ROOT/install" "$work/stage"
notice=$work/stage/usr/lib/omarchy-mac/deep-sleep-notice
unit=omarchy-mac-deep-sleep-notice.service
units=$work/stage/usr/lib/systemd/user
[[ -x $notice ]] || fail 'the notice is installed executable'
[[ $(readlink "$units/graphical-session.target.wants/$unit") == "../$unit" ]] || fail 'a vendor link starts the notice at login'
grep -qx 'ExecStart=/usr/lib/omarchy-mac/deep-sleep-notice' "$units/$unit" || fail 'the user unit runs the notice'
grep -qx 'ConditionPathExists=/var/lib/omarchy-mac/deep-sleep-started' "$units/$unit" || fail 'a login without a note of a deep sleep starts nothing'
if command -v systemd-analyze >/dev/null 2>&1; then
  verify_root=$work/verify-root
  stub_systemd_boot_targets "$verify_root"
  mkdir -p "$verify_root/usr/lib/systemd/system/graphical-session.target.wants" "$verify_root/usr/lib/omarchy-mac" "$verify_root/usr/bin"
  cp "$units/$unit" "$verify_root/usr/lib/systemd/system/$unit"
  ln -sfn "../$unit" "$verify_root/usr/lib/systemd/system/graphical-session.target.wants/$unit"
  printf '[Unit]\nDescription=Graphical Session\nDefaultDependencies=no\n' >"$verify_root/usr/lib/systemd/system/graphical-session.target"
  printf '[Service]\nExecStart=/usr/lib/omarchy-mac/deep-sleep-notice\n' >"$verify_root/usr/lib/systemd/system/probe.service"
  cp "$notice" "$verify_root/usr/lib/omarchy-mac/deep-sleep-notice"
  printf '#!/bin/bash\nexit 0\n' >"$verify_root/usr/bin/omarchy-hw-apple-silicon"
  chmod +x "$verify_root/usr/bin/omarchy-hw-apple-silicon"
  if verify_out=$(systemd-analyze --root="$verify_root" verify --man=no "/usr/lib/systemd/system/$unit" 2>&1) && [[ -z $verify_out ]]; then
    pass 'the notice about deep sleep runs at login, only on a Mac with a note of one, and systemd-analyze verified the staged unit'
  elif probe_out=$(systemd-analyze --root="$verify_root" verify --man=no /usr/lib/systemd/system/probe.service 2>&1) && [[ -z $probe_out ]]; then
    fail "systemd-analyze verifies staged $unit" "$verify_out"
  else
    pass 'the notice about deep sleep runs at login, only on a Mac with a note of one'
  fi
else
  pass 'the notice about deep sleep runs at login, only on a Mac with a note of one'
fi

mkdir "$work/bin"
stub_apple_predicate "$work/bin"
printf '#!/bin/bash\necho "${PLATFORM:-aarch64-apple}"\n' >"$work/bin/omarchy-hw-platform"
printf '#!/bin/bash\n[[ ! -e "%s/not-ready" ]]\n' "$work" >"$work/bin/omarchy-notification-wait"
printf '#!/bin/bash\n[[ ! -e "%s/refused" ]] || exit 1\nprintf "%%s|" "$@" >>"%s/sent"\necho >>"%s/sent"\n' "$work" "$work" "$work" >"$work/bin/omarchy-notification-send"
cat >"$work/bin/modprobe" <<'STUB'
#!/bin/bash
[[ $* == "-c" ]] || exit 1
root=${0%/*}/../root
[[ ! -f $root/config ]] || cat "$root/config"
STUB
chmod +x "$work/bin/"*
export PATH="$work/bin:$PATH" HOME=$work/home XDG_STATE_HOME=$work/state
export OMARCHY_MAC_SEP_ROOT=$work/root OMARCHY_MAC_SEP_HELPER=$work/stage/usr/lib/omarchy-mac/sep-readonly
root=$OMARCHY_MAC_SEP_ROOT
started=$root/var/lib/omarchy-mac/deep-sleep-started
# A 14-inch M4 that started again after "$1" ("BOOT KERNEL") was left behind.
mac() {
  rm -rf "$root" "$work/state" "$work/not-ready" "$work/refused"
  : >"$work/sent"
  mkdir -p "$root/proc/device-tree/chosen" "$root/proc/sys/kernel/random" "$root/usr/lib/modules/7.3.0-23-1-ARCH" \
    "$root/sys/power" "$root/sys/devices/system/cpu" "$root/etc/omarchy-mac" "${started%/*}"
  printf 'apple,j604\0apple,t8132\0' >"$root/proc/device-tree/compatible"
  printf '26.6.2\0' >"$root/proc/device-tree/chosen/asahi,os-fw-version"
  touch "$root/proc/device-tree/chosen/aurora,s2r-mailbox" "$root/proc/cmdline"
  echo 0-9 >"$root/sys/devices/system/cpu/present"
  echo 7.3.0-23-1-ARCH >"$root/proc/sys/kernel/osrelease"
  echo linux-aurora >"$root/usr/lib/modules/7.3.0-23-1-ARCH/pkgbase"
  echo now >"$root/proc/sys/kernel/random/boot_id"
  echo '[s2idle] deep' >"$root/sys/power/mem_sleep"
  # As the helper and the hook note it when they select light sleep for that.
  mkdir -p "$root/run/omarchy-mac"
  touch "$root/run/omarchy-mac/sep-held-deep"
  echo "$1" >"$started"
}
sent() { grep -c . "$work/sent" || true; }

for touch_id in no yes; do
  mac 'first 7.3.0-23-1-ARCH'
  [[ $touch_id == "no" ]] || touch "$root/etc/omarchy-mac/touchid-on"
  "$notice" || fail 'the notice must exit cleanly'
  [[ $(sent) == 1 ]] && grep -q 'Deep sleep is off|This Mac restarted or ran out of power while asleep.*omarchy-mac-deep-sleep on' "$work/sent" ||
    fail "the owner must be told that deep sleep is off, and how to try again (Touch ID: $touch_id)" "$(cat "$work/sent")"
  "$notice"
  # Also after another restart, or a rebuild of the same kernel.
  echo later >"$root/proc/sys/kernel/random/boot_id"
  "$notice"
  [[ $(sent) == 1 ]] || fail "one restart in deep sleep means one notice (Touch ID: $touch_id)" "$(cat "$work/sent")"
  echo 'second 7.3.0-23-1-ARCH' >"$started"
  "$notice"
  [[ $(sent) == 2 ]] || fail "the next one means another (Touch ID: $touch_id)" "$(cat "$work/sent")"
done
mac 'first 7.3.0-23-1-ARCH'
printf 'apple,j713\0apple,t8132\0' >"$root/proc/device-tree/compatible"
printf '27.2\0' >"$root/proc/device-tree/chosen/asahi,os-fw-version"
"$notice"
"$notice"
[[ $(sent) == 1 ]] && grep -q 'kernel release' "$work/sent" && ! grep -q 'omarchy-mac-deep-sleep on' "$work/sent" ||
  fail 'unsupported firmware still needs one notice without a command that would fail' "$(cat "$work/sent")"
# A light-sleep setting in sleep.conf or on the command line must not hide a failed wake.
for override in systemd command-line; do
  for touch_id in no yes; do
    mac 'first 7.3.0-23-1-ARCH'
    [[ $touch_id == "no" ]] || touch "$root/etc/omarchy-mac/touchid-on"
    if [[ $override == "systemd" ]]; then
      mkdir -p "$root/etc/systemd"
      printf '[Sleep]\nMemorySleepMode=s2idle\n' >"$root/etc/systemd/sleep.conf"
      match='MemorySleepMode=s2idle'
    else
      echo 'mem_sleep_default=s2idle' >"$root/proc/cmdline"
      match='mem_sleep_default=s2idle'
    fi
    "$notice" || fail "failed wake with $override light-sleep setting must exit cleanly (Touch ID: $touch_id)"
    "$notice"
    [[ $(sent) == 1 ]] && grep -q "Deep sleep is off|This Mac restarted or ran out of power while asleep.*$match" "$work/sent" &&
      ! grep -q 'omarchy-mac-deep-sleep on' "$work/sent" ||
      fail "failed wake must still notify once when $override light sleep takes precedence (Touch ID: $touch_id)" "$(cat "$work/sent")"
    echo 'second 7.3.0-23-1-ARCH' >"$started"
    "$notice"
    [[ $(sent) == 2 ]] || fail "a second failed wake must notify again under $override light sleep (Touch ID: $touch_id)" "$(cat "$work/sent")"
  done
  for quiet_override in turned-off this-start other-kernel; do
    mac 'first 7.3.0-23-1-ARCH'
    if [[ $override == "systemd" ]]; then
      mkdir -p "$root/etc/systemd"
      printf '[Sleep]\nMemorySleepMode=s2idle\n' >"$root/etc/systemd/sleep.conf"
    else
      echo 'mem_sleep_default=s2idle' >"$root/proc/cmdline"
    fi
    case $quiet_override in
      turned-off) touch "$root/etc/omarchy-mac/no-deep-sleep" ;;
      this-start) echo 'now 7.3.0-23-1-ARCH' >"$started" ;;
      other-kernel) echo 'first 7.3.0-22-1-ARCH' >"$started" ;;
    esac
    "$notice" || fail "quiet $quiet_override under $override light sleep must exit cleanly"
    [[ $(sent) == 0 && ! -e $work/state ]] ||
      fail "no notice for $quiet_override under $override light sleep" "$(cat "$work/sent")"
  done
done
for quiet in no-note empty turned-off this-start other-kernel own-setting other-platform; do
  mac 'first 7.3.0-23-1-ARCH'
  case $quiet in
    no-note) rm "$started" ;;
    empty) : >"$started" ;;
    turned-off) touch "$root/etc/omarchy-mac/no-deep-sleep" ;;
    this-start) echo 'now 7.3.0-23-1-ARCH' >"$started" ;;
    other-kernel) echo 'first 7.3.0-22-1-ARCH' >"$started" ;;
    own-setting) mkdir -p "$root/etc/systemd"; printf '[Sleep]\nMemorySleepMode=deep\n' >"$root/etc/systemd/sleep.conf" ;;
  esac
  if [[ $quiet == "other-platform" ]]; then export PLATFORM=x86; else unset PLATFORM; fi
  "$notice" || fail "nothing to say must not fail ($quiet)"
  [[ $(sent) == 0 && ! -e $work/state ]] || fail "there must be no notice ($quiet)" "$(cat "$work/sent")"
done
unset PLATFORM
# One that could not be shown waits for the next login.
for trouble in not-ready refused; do
  mac 'first 7.3.0-23-1-ARCH'
  touch "$work/$trouble"
  "$notice" 2>/dev/null || [[ $trouble == "refused" ]] || fail 'a slow desktop must not fail the unit'
  rm "$work/$trouble"
  "$notice"
  [[ $(sent) == 1 ]] || fail "a notice that was not shown must come at the next login ($trouble)" "$(cat "$work/sent")"
done
# Existing private state directory permissions must be preserved.
mac 'first 7.3.0-23-1-ARCH'
mkdir -p "$work/state/omarchy"
chmod 0700 "$work/state/omarchy"
"$notice" || fail 'notice with private state dir must exit cleanly'
[[ $(stat -c %a "$work/state/omarchy") == 700 ]] ||
  fail 'notice must preserve existing state directory mode' "$(stat -c %a "$work/state/omarchy")"
pass 'the owner is told once for each restart in deep sleep, and only while that keeps it off'
