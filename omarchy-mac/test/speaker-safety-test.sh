#!/bin/bash
set -euo pipefail
source "$(dirname "$0")/base-test.sh"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

"$ROOT"/install "$work/root"
helper="$work/root/usr/lib/omarchy-mac/speaker-safety-profile"
dropin="$work/root/usr/lib/systemd/system/speakersafetyd.service.d/50-omarchy-mac-profile.conf"
grep -qx 'ExecCondition=/usr/lib/omarchy-mac/speaker-safety-profile' "$dropin" ||
  fail 'the package gates speakersafetyd on its profile'
[[ -x $helper ]] || fail 'the profile gate is executable'
pass 'the package ships the speakersafetyd profile gate'

# speakersafetyd reads apple/j614.conf for apple,j614c, and apple/j123.conf for apple,j123ab.
mkdir -p "$work/bin" "$work/tree" "$work/profiles/apple"
printf '#!/bin/bash\necho "${PLATFORM:-aarch64-apple}"\n' >"$work/bin/omarchy-hw-platform"
stub_apple_predicate "$work/bin"
chmod +x "$work/bin/"*
touch "$work/profiles/apple/j616.conf" "$work/profiles/apple/j180.conf" "$work/profiles/apple/j123.conf"
gate() {
  OMARCHY_MAC_SPEAKER_TREE=$work/tree OMARCHY_MAC_SPEAKER_PROFILES=$work/profiles PATH="$work/bin:$PATH" "$helper"
}
mac() {
  printf '%s\0apple,arm-platform\0' "$1" >"$work/tree/compatible"
  gate
}
mac apple,j616c || fail 'a Mac with a profile runs speakersafetyd'
mac apple,j180d || fail 'the letter suffix is dropped as the daemon drops it'
mac apple,j123ab || fail 'a suffix of several letters is dropped as well'
! mac apple,j614c || fail 'a Mac without a profile skips speakersafetyd'
! mac apple,j700 || fail 'a Mac without a suffix or a profile skips speakersafetyd'
! mac apple || fail 'a compatible without a model skips speakersafetyd'
! PLATFORM=aarch64 mac apple,j616c || fail 'a machine that is not a Mac skips speakersafetyd'
rm "$work/tree/compatible"
! gate || fail 'a Mac the daemon cannot name skips speakersafetyd'
pass 'speakersafetyd runs only where it has a profile, found as the daemon finds it'

if command -v systemd-analyze >/dev/null; then
  stub_systemd_boot_targets "$work/root"
  mkdir -p "$work/root/usr/bin"
  printf '#!/bin/sh\nexit 0\n' >"$work/root/usr/bin/speakersafetyd"
  chmod +x "$work/root/usr/bin/speakersafetyd"
  printf '[Service]\nExecStart=/usr/bin/speakersafetyd\n[Install]\nWantedBy=multi-user.target\n' \
    >"$work/root/usr/lib/systemd/system/speakersafetyd.service"
  systemd-analyze --root="$work/root" verify --man=no /usr/lib/systemd/system/speakersafetyd.service 2>"$work/verify" ||
    fail 'systemd accepts speakersafetyd with the profile gate' "$(cat "$work/verify")"
  systemd-analyze --root="$work/root" cat-config systemd/system/speakersafetyd.service 2>/dev/null |
    grep -qx 'ExecCondition=/usr/lib/omarchy-mac/speaker-safety-profile' ||
    fail 'systemd reads the profile gate into speakersafetyd'
  systemd-analyze --root="$work/root" cat-config systemd/system/speakersafetyd.service 2>/dev/null |
    grep -qx 'ExecStartPre=+-/usr/lib/omarchy-mac/select-speaker-interface' ||
    fail 'systemd reads the speaker interface selector into speakersafetyd'
  pass 'systemd accepts speakersafetyd with the profile gate and interface selector'
fi

# Before speakersafetyd takes ELEM_LOCK on aurora-silicon/linux#3479+ kernels,
# select-speaker-interface writes "Speaker Volume Unlock" to "Speaker Protection Interface"
# on built-in macaudio cards as root, and leaves older kernels or v2 leases alone.
iface_dropin="$work/root/usr/lib/systemd/system/speakersafetyd.service.d/45-omarchy-mac-speaker-interface.conf"
iface_helper="$work/root/usr/lib/omarchy-mac/select-speaker-interface"
grep -qx 'ExecStartPre=+-/usr/lib/omarchy-mac/select-speaker-interface' "$iface_dropin" ||
  fail 'the package runs select-speaker-interface as root before speakersafetyd starts'
[[ -x $iface_helper ]] || fail 'select-speaker-interface is executable'

if (( EUID == 0 )); then
  pass 'select-speaker-interface fixture roots are ignored as root; behaviour cases skipped'
  exit 0
fi

mkdir -p "$work/audio/sys/bus/platform/devices/sound/sound/card1" \
  "$work/audio/sys/bus/platform/devices/sound/sound/card3" \
  "$work/audio/dev/snd"
printf 'AppleJ514\n' >"$work/audio/sys/bus/platform/devices/sound/sound/card1/id"
: >"$work/audio/dev/snd/controlC1"
# Second ready card with whitespace in its ID.
printf 'Apple J514 Aux\n' >"$work/audio/sys/bus/platform/devices/sound/sound/card3/id"
: >"$work/audio/dev/snd/controlC3"
# A card without its control device yet must be skipped.
mkdir -p "$work/audio/sys/bus/platform/devices/sound/sound/card2"
printf 'AppleHDMI\n' >"$work/audio/sys/bus/platform/devices/sound/sound/card2/id"

cat >"$work/bin/amixer" <<'STUB'
#!/bin/bash
{
  printf '%s' "$1"
  for arg in "${@:2}"; do
    printf '|%s' "$arg"
  done
  printf '\n'
} >>"$AMIXER_LOG"
if [[ ${3:-} == "cget" ]]; then
  if (( ${AMIXER_CGET_RC:-0} != 0 )); then
    exit "$AMIXER_CGET_RC"
  fi
  printf "numid=47,iface=MIXER,name='Speaker Protection Interface'\n  : values=%s\n" "${AMIXER_VAL:-0}"
  exit 0
fi
exit "${AMIXER_CSET_RC:-0}"
STUB
chmod +x "$work/bin/amixer"

# Two ready cards (including whitespace ID) both get cget + cset; card2 without controlC2 is skipped.
AMIXER_LOG="$work/amixer.log" PATH="$work/bin:$PATH" \
  OMARCHY_SYS_ROOT="$work/audio/sys" OMARCHY_DEV_ROOT="$work/audio/dev" \
  "$iface_helper" || fail 'select-speaker-interface exits 0 on success'
grep -Fxq -- '-D|hw:1|cget|name=Speaker Protection Interface' "$work/amixer.log" ||
  fail 'select-speaker-interface reads card1 interface state' "$(cat "$work/amixer.log")"
grep -Fxq -- '-D|hw:1|cset|name=Speaker Protection Interface|Speaker Volume Unlock' "$work/amixer.log" ||
  fail 'select-speaker-interface selects Speaker Volume Unlock on card1' "$(cat "$work/amixer.log")"
grep -Fxq -- '-D|hw:3|cset|name=Speaker Protection Interface|Speaker Volume Unlock' "$work/amixer.log" ||
  fail 'select-speaker-interface selects Speaker Volume Unlock on second ready card with whitespace ID' "$(cat "$work/amixer.log")"
! grep -Fq -- 'hw:2' "$work/amixer.log" ||
  fail 'select-speaker-interface skips cards whose control device is missing' "$(cat "$work/amixer.log")"

# Active v2 lease (values=1 -> "Speaker Protection") must NOT be evicted.
: >"$work/amixer.log"
AMIXER_VAL=1 AMIXER_LOG="$work/amixer.log" PATH="$work/bin:$PATH" \
  OMARCHY_SYS_ROOT="$work/audio/sys" OMARCHY_DEV_ROOT="$work/audio/dev" \
  "$iface_helper" || fail 'select-speaker-interface exits 0 when v2 lease is active'
grep -Fq -- '|cget|' "$work/amixer.log" || fail 'v2 case checked current interface value'
! grep -Fq -- '|cset|' "$work/amixer.log" || fail 'select-speaker-interface must not evict an active v2 lease' "$(cat "$work/amixer.log")"

# Older kernels lack "Speaker Protection Interface": cget fails, cset is skipped, helper exits 0.
: >"$work/amixer.log"
AMIXER_CGET_RC=1 AMIXER_LOG="$work/amixer.log" PATH="$work/bin:$PATH" \
  OMARCHY_SYS_ROOT="$work/audio/sys" OMARCHY_DEV_ROOT="$work/audio/dev" \
  "$iface_helper" || fail 'select-speaker-interface ignores missing control on older kernels'
grep -Fq -- '|cget|' "$work/amixer.log" || fail 'old-kernel case queried amixer cget'
! grep -Fq -- '|cset|' "$work/amixer.log" || fail 'old-kernel case skipped amixer cset' "$(cat "$work/amixer.log")"

# Missing amixer exits 0 cleanly.
OMARCHY_AMIXER="$work/bin/no-such-amixer" PATH="$work/bin:$PATH" \
  OMARCHY_SYS_ROOT="$work/audio/sys" OMARCHY_DEV_ROOT="$work/audio/dev" \
  "$iface_helper" || fail 'select-speaker-interface exits 0 when amixer is absent'

# Non-Apple platforms do nothing.
: >"$work/amixer.log"
PLATFORM=aarch64 AMIXER_LOG="$work/amixer.log" PATH="$work/bin:$PATH" \
  OMARCHY_SYS_ROOT="$work/audio/sys" OMARCHY_DEV_ROOT="$work/audio/dev" \
  "$iface_helper" || fail 'select-speaker-interface exits 0 off Apple Silicon'
[[ ! -s $work/amixer.log ]] || fail 'select-speaker-interface does not invoke amixer off Apple Silicon'
pass 'select-speaker-interface selects Speaker Volume Unlock for built-in macaudio cards'
