#!/bin/bash
set -euo pipefail
source "$(dirname "$0")/base-test.sh"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
mkdir -p "$work/bin"
printf '#!/bin/bash\necho aarch64-apple\n' >"$work/bin/omarchy-hw-platform"
stub_apple_predicate "$work/bin"
printf '#!/bin/bash\necho "14e4:${WIFI_ID:-4433}"\n' >"$work/bin/lspci"
chmod +x "$work/bin/"*

# The moon key is Do Not Disturb on a Mac; logind must not suspend on it.
"$ROOT"/install "$work/root"
dropin="$work/root/usr/lib/systemd/logind.conf.d/20-omarchy-mac-sleep-key.conf"
grep -qx 'HandleSuspendKey=ignore' "$dropin" && grep -qx 'HandleSuspendKeyLongPress=ignore' "$dropin" ||
  fail 'the vendor logind drop-in stops the moon key suspending'
pass 'the package ships a logind drop-in that ignores the sleep key'

# speakersafetyd is enabled by this package's preset alone, applied once.
root="$work/speakers"
"$ROOT"/install "$root"
setup="$root/usr/bin/omarchy-mac-setup-system"
wants="$root/etc/systemd/system/multi-user.target.wants/speakersafetyd.service"
marker="$root/var/lib/omarchy-mac/speaker-safety-configured"
mkdir -p "$root/usr/lib/systemd/system"
# Arch disables every unit no preset names.
echo 'disable *' >"$root/usr/lib/systemd/system-preset/99-default.preset"
speakers() { PATH="$work/bin:$PATH" "$setup" "$root" >/dev/null 2>&1; }
speakers
[[ ! -e $wants && ! -e $marker ]] || fail 'setup waits for speakersafetyd to be installed'
printf '[Service]\nExecStart=/usr/bin/speakersafetyd\n[Install]\nWantedBy=multi-user.target\n' >"$root/usr/lib/systemd/system/speakersafetyd.service"
speakers
[[ $(readlink "$wants") == /usr/lib/systemd/system/speakersafetyd.service && -f $marker ]] || fail 'the package preset enables speakersafetyd'
systemctl --root="$root" disable speakersafetyd.service >/dev/null 2>&1
speakers
[[ ! -e $wants ]] || fail 'an explicit disable after setup survives'
pass 'the package preset enables speakersafetyd once it is installed, and disables survive'

rm "$marker"
ln -s /dev/null "$root/etc/systemd/system/speakersafetyd.service"
speakers || fail 'a masked speakersafetyd does not fail setup'
[[ $(readlink "$root/etc/systemd/system/speakersafetyd.service") == /dev/null && ! -e $wants && ! -e $marker ]] ||
  fail 'a masked speakersafetyd stays masked'
rm "$root/etc/systemd/system/speakersafetyd.service"
mkdir -p "$root/etc/systemd/system-preset"
echo 'disable speakersafetyd.service' >"$root/etc/systemd/system-preset/10-local.preset"
speakers
[[ ! -e $wants ]] || fail 'an administrator preset outranks the package preset'
pass 'masks and administrator presets keep speakersafetyd disabled'

# fstrim.timer is enabled by this package's preset once, respecting owner choices.
fstrim_root="$work/fstrim"
"$ROOT"/install "$fstrim_root"
fstrim_setup="$fstrim_root/usr/bin/omarchy-mac-setup-system"
fstrim_wants="$fstrim_root/etc/systemd/system/timers.target.wants/fstrim.timer"
fstrim_marker="$fstrim_root/var/lib/omarchy-mac/fstrim-configured"
mkdir -p "$fstrim_root/usr/lib/systemd/system"
echo 'disable *' >"$fstrim_root/usr/lib/systemd/system-preset/99-default.preset"
fstrim_run() { PATH="$work/bin:$PATH" "$fstrim_setup" "$fstrim_root" >/dev/null 2>&1; }
fstrim_run
[[ ! -e $fstrim_wants && ! -e $fstrim_marker ]] || fail 'setup waits for fstrim.timer to be installed'
printf '[Timer]\nOnCalendar=weekly\n[Install]\nWantedBy=timers.target\n' >"$fstrim_root/usr/lib/systemd/system/fstrim.timer"
fstrim_run
[[ $(readlink "$fstrim_wants") == /usr/lib/systemd/system/fstrim.timer && -f $fstrim_marker ]] ||
  fail 'the package preset enables fstrim.timer'

# A failed preset warns and leaves no marker so the next setup run tries again.
rm -f "$fstrim_wants" "$fstrim_marker"
printf '#!/bin/bash\nfor arg in "$@"; do [[ $arg == "preset" ]] && exit 1; done\nexec /usr/bin/systemctl "$@"\n' >"$work/bin/systemctl"
chmod +x "$work/bin/systemctl"
PATH="$work/bin:$PATH" "$fstrim_setup" "$fstrim_root" >/dev/null 2>"$work/fstrim-err" ||
  fail 'a failed fstrim.timer preset does not abort setup'
[[ ! -e $fstrim_marker ]] || fail 'a failed fstrim.timer preset records no marker'
grep -Fq 'weekly TRIM (fstrim.timer) could not be enabled' "$work/fstrim-err" ||
  fail 'a failed fstrim.timer preset warns on stderr' "$(cat "$work/fstrim-err")"
rm "$work/bin/systemctl"
fstrim_run
[[ $(readlink "$fstrim_wants") == /usr/lib/systemd/system/fstrim.timer && -f $fstrim_marker ]] ||
  fail 'a rerun after a failed fstrim.timer preset enables it'
pass 'a failed fstrim.timer preset warns without aborting setup and retries on the next run'

systemctl --root="$fstrim_root" disable fstrim.timer >/dev/null 2>&1
fstrim_run
[[ ! -e $fstrim_wants ]] || fail 'an explicit fstrim.timer disable after setup survives'
pass 'the package preset enables fstrim.timer once it is installed, and disables survive'

rm "$fstrim_marker"
ln -s /dev/null "$fstrim_root/etc/systemd/system/fstrim.timer"
fstrim_run || fail 'a masked fstrim.timer does not fail setup'
[[ $(readlink "$fstrim_root/etc/systemd/system/fstrim.timer") == /dev/null && ! -e $fstrim_wants && ! -e $fstrim_marker ]] ||
  fail 'a masked fstrim.timer stays masked'
rm "$fstrim_root/etc/systemd/system/fstrim.timer"
mkdir -p "$fstrim_root/etc/systemd/system-preset"
echo 'disable fstrim.timer' >"$fstrim_root/etc/systemd/system-preset/10-local.preset"
fstrim_run
[[ ! -e $fstrim_wants ]] || fail 'an administrator preset outranks the fstrim package preset'
pass 'masks and administrator presets keep fstrim.timer disabled'

# A fresh BCM4388 Mac gets the vendor unit enabled for every sleep target.
"$ROOT"/install "$work/fresh"
WIFI_ID=4434 PATH="$work/bin:$PATH" "$work/fresh/usr/bin/omarchy-mac-setup-system" "$work/fresh"
for target in suspend hibernate hybrid-sleep suspend-then-hibernate; do
  link="$work/fresh/etc/systemd/system/$target.target.wants/omarchy-wifi-resume-fix.service"
  [[ $(readlink "$link") == "/usr/lib/systemd/system/omarchy-wifi-resume-fix.service" ]] || fail 'BCM4388 enables the vendor unit'
done
[[ ! -e $work/fresh/etc/systemd/system/omarchy-wifi-resume-fix.service ]] || fail 'fresh setup writes no /etc unit'
pass 'real systemctl enables recovery on a fresh BCM4388 Mac'

# A shutdown must not have to stop a unit that a sleep target starts: systemd
# then drops the shutdown if that start is still running after the wake.
by_sleep=()
units="$work/fresh/usr/lib/systemd/system"
for unit in "$units"/*.service; do
  name=${unit##*/}
  settings=$(cat "$unit" "$unit".d/*.conf 2>/dev/null || true)
  grep -Eq '^(WantedBy|RequiredBy|UpheldBy)=.*(suspend|hibernate|sleep)' <<<"$settings" ||
    find "$units" -name "$name" | grep -Eq '(suspend|hibernate|sleep)[^/]*/[^/]+$' || continue
  by_sleep+=("$name")
  [[ $(sed -n 's/^DefaultDependencies=//p' <<<"$settings" | tail -n 1) == "no" ]] || fail "$name must not get the default conflict with shutdown.target"
  # Each of these can stop it with another unit, such as NetworkManager.
  tied=$(grep -E '^(Conflicts|Requires|RequiresMountsFor|Requisite|BindsTo|PartOf|StopPropagatedFrom)=' <<<"$settings") &&
    fail "$name must not be stopped with another unit" "$tied"
done
[[ ${by_sleep[*]} == "omarchy-wifi-resume-fix.service" ]] || fail 'expected only the Wi-Fi recovery to be started by a sleep' "${by_sleep[*]}"
pass 'a shutdown right after a wake is not dropped for the Wi-Fi recovery'

# speakersafetyd waits for snd-soc-macaudio's ALSA control device before starting.
dropin="$work/root/usr/lib/systemd/system/speakersafetyd.service.d/40-omarchy-mac-wait-for-macaudio.conf"
wait_bin="$work/root/usr/lib/omarchy-mac/wait-for-macaudio"
grep -qx 'ExecStartPre=-/usr/lib/omarchy-mac/wait-for-macaudio' "$dropin" ||
  fail 'the speakersafetyd drop-in runs wait-for-macaudio before start'
[[ -x $wait_bin ]] || fail 'wait-for-macaudio is installed executable'
cp "$wait_bin" "$work/wait-for-macaudio"
sed -i "s|^proc=/proc$|proc=$work/audio/proc|;s|^sys=/sys$|sys=$work/audio/sys|;s|^dev=/dev$|dev=$work/audio/dev|" "$work/wait-for-macaudio"
mkdir -p "$work/audio/proc/device-tree/sound" "$work/audio/sys/bus/platform/devices/sound/sound" "$work/audio/dev/snd"
# Without a card yet, the helper actively waits (does not return early before ALSA probes).
wait_rc=0
PATH="$work/bin:$PATH" OMARCHY_PROC_ROOT="$work/audio/proc" OMARCHY_SYS_ROOT="$work/audio/sys" \
  OMARCHY_DEV_ROOT="$work/audio/dev" timeout 0.25 "$work/wait-for-macaudio" || wait_rc=$?
(( wait_rc == 124 )) || fail 'wait-for-macaudio waits while macaudio card is absent' "rc=$wait_rc"
# Without a control device yet (card sysfs exists, /dev/snd/controlC1 missing), it still waits.
mkdir -p "$work/audio/sys/bus/platform/devices/sound/sound/card1"
echo AppleJ416 >"$work/audio/sys/bus/platform/devices/sound/sound/card1/id"
wait_rc=0
PATH="$work/bin:$PATH" OMARCHY_PROC_ROOT="$work/audio/proc" OMARCHY_SYS_ROOT="$work/audio/sys" \
  OMARCHY_DEV_ROOT="$work/audio/dev" timeout 0.25 "$work/wait-for-macaudio" || wait_rc=$?
(( wait_rc == 124 )) || fail 'wait-for-macaudio waits until /dev/snd/controlC1 appears' "rc=$wait_rc"
# Once both card1 and /dev/snd/controlC1 exist, wait returns immediately.
: >"$work/audio/dev/snd/controlC1"
PATH="$work/bin:$PATH" OMARCHY_PROC_ROOT="$work/audio/proc" OMARCHY_SYS_ROOT="$work/audio/sys" \
  OMARCHY_DEV_ROOT="$work/audio/dev" timeout 2 "$work/wait-for-macaudio" ||
  fail 'wait-for-macaudio returns cleanly once macaudio card and control device exist'
# On a machine with no platform sound node, it exits 0 immediately without waiting.
rm -rf "$work/audio/proc/device-tree/sound" "$work/audio/sys/bus/platform/devices/sound"
PATH="$work/bin:$PATH" OMARCHY_PROC_ROOT="$work/audio/proc" OMARCHY_SYS_ROOT="$work/audio/sys" \
  OMARCHY_DEV_ROOT="$work/audio/dev" timeout 2 "$work/wait-for-macaudio" ||
  fail 'wait-for-macaudio skips immediately without a platform sound node'
pass 'speakersafetyd drop-in waits cleanly for snd-soc-macaudio'
