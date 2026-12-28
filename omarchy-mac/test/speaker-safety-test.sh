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
for model in j616 j180 j123; do
  printf '[Globals]\nvisense_pcm = 2\n' >"$work/profiles/apple/$model.conf"
done
helper_run="$helper"
if (( EUID == 0 )); then
  helper_run="$work/speaker-safety-profile"
  sed -e "s|^usr_root=/usr$|usr_root=$work/profile-usr|" "$helper" >"$helper_run"
  chmod +x "$helper_run"
fi
gate() {
  OMARCHY_MAC_SPEAKER_TREE=$work/tree OMARCHY_MAC_SPEAKER_PROFILES=$work/profiles \
    OMARCHY_USR_ROOT=$work/profile-usr PATH="$work/bin:$PATH" "$helper_run"
}
mac() {
  printf '%s\0apple,arm-platform\0' "$1" >"$work/tree/compatible"
  gate
}
mkdir -p "$work/profile-usr/libexec/speakerguardd"
mac apple,j616c || fail 'a Mac with a profile runs speakersafetyd'
mac apple,j180d || fail 'the letter suffix is dropped as the daemon drops it'
mac apple,j123ab || fail 'a suffix of several letters is dropped as well'
! mac apple,j614c || fail 'a Mac without a profile skips speakersafetyd'
! mac apple,j700 || fail 'a Mac without a suffix or a profile skips speakersafetyd'
! mac apple || fail 'a compatible without a model skips speakersafetyd'
! PLATFORM=aarch64 mac apple,j616c || fail 'a machine that is not a Mac skips speakersafetyd'
printf '#!/bin/sh\nexit 0\n' >"$work/profile-usr/libexec/speakerguardd/speakerguardd-gate"
chmod +x "$work/profile-usr/libexec/speakerguardd/speakerguardd-gate"
! mac apple,j616c || fail 'a Mac with speakerguardd v2 installed skips speakersafetyd'
rm "$work/profile-usr/libexec/speakerguardd/speakerguardd-gate"
rm "$work/tree/compatible"
! gate || fail 'a Mac the daemon cannot name skips speakersafetyd'
pass 'speakersafetyd runs only where it has a profile and speakerguardd v2 is absent'

# Incomplete profiles (e.g. M1 iMac j456/j457 lacking [Globals]/visense_pcm) skip cleanly
# with one clear stderr line instead of letting speakersafetyd 3.0.0 crash-loop.
for imac in j456 j457; do
  cat >"$work/profiles/apple/$imac.conf" <<'EOF'
# SPDX-License-Identifier: GPL-2.0-only
# Copyright The Asahi Linux Contributors

[Globals]
# NO VISENSE! TODO
t_ambient = 50.0
t_hysteresis = 5.0
t_window = 20.0
channels = 8
period = 4096
link_gains = True
uclamp_max = 64

[Controls]
# vsense =
EOF
  if mac "apple,$imac" 2>"$work/err"; then
    fail "$imac profile without visense_pcm skips speakersafetyd"
  fi
  grep -q 'missing \[Globals\]/visense_pcm' "$work/err" ||
    fail "$imac reports missing [Globals]/visense_pcm on stderr" "$(cat "$work/err")"
  grep -q 'locked' "$work/err" ||
    fail "$imac notes speakers remain locked on stderr" "$(cat "$work/err")"
  [[ $(wc -l <"$work/err") -eq 1 ]] ||
    fail "$imac logs a single stderr line" "$(cat "$work/err")"
done

# Parser edge cases: rejected inputs (matching speakersafetyd's case-sensitive Ini::new_cs + usize parse_int).
printf '[Globals]\n# visense_pcm = 2\n' >"$work/profiles/apple/j901.conf"
printf '[Globals]\n; visense_pcm = 2\n' >"$work/profiles/apple/j902.conf"
printf '[Controls]\nvisense_pcm = 2\n[Globals]\nt_ambient = 50.0\n' >"$work/profiles/apple/j903.conf"
printf 'visense_pcm = 2\n[Globals]\nt_ambient = 50.0\n' >"$work/profiles/apple/j904.conf"
printf '[Globals]\nvisense_pcm =   \n' >"$work/profiles/apple/j905.conf"
printf '[Globals]\nvisense_pcm =\n' >"$work/profiles/apple/j906.conf"
: >"$work/profiles/apple/j907.conf"
printf '[GLOBALS]\nVISENSE_PCM = 2\n' >"$work/profiles/apple/j908.conf"
printf '[Globals]\nvisense_pcm = # TODO\n' >"$work/profiles/apple/j909.conf"
printf '[Globals]\nvisense_pcm = two\n' >"$work/profiles/apple/j910.conf"
printf '[Globals]\nvisense_pcm = 2\nvisense_pcm =\n' >"$work/profiles/apple/j911.conf"
printf '[Globals]\nvisense_pcm = 2\nvisense_pcm\n' >"$work/profiles/apple/j918.conf"
for bad in j901 j902 j903 j904 j905 j906 j907 j908 j909 j910 j911 j918; do
  if mac "apple,$bad" 2>"$work/err"; then
    fail "incomplete or invalid profile $bad skips speakersafetyd"
  fi
  grep -q 'missing \[Globals\]/visense_pcm' "$work/err" ||
    fail "$bad logs missing [Globals]/visense_pcm" "$(cat "$work/err")"
done

if (( EUID != 0 )); then
  printf '[Globals]\nvisense_pcm = 2\n' >"$work/profiles/apple/j919.conf"
  chmod 000 "$work/profiles/apple/j919.conf"
  if mac "apple,j919" 2>"$work/err"; then
    chmod 644 "$work/profiles/apple/j919.conf"
    fail "unreadable profile skips speakersafetyd"
  fi
  chmod 644 "$work/profiles/apple/j919.conf"
  grep -q 'unreadable profile' "$work/err" ||
    fail "unreadable profile reports unreadable on stderr" "$(cat "$work/err")"
fi

# Parser edge cases: accepted inputs.
printf '[Globals]\nvisense_pcm : 2\n' >"$work/profiles/apple/j912.conf"
printf '[Globals]\r\nvisense_pcm = 2\r\n' >"$work/profiles/apple/j913.conf"
printf '[Globals]\nvisense_pcm = 2' >"$work/profiles/apple/j914.conf"
printf '[Controls]\nvsense = VSENSE Switch\n  [ Globals ]  \n  visense_pcm  =  2  \n' >"$work/profiles/apple/j915.conf"
printf '[Globals] ; main\nvisense_pcm = 2 # PCM 2\n' >"$work/profiles/apple/j916.conf"
printf '[Globals]\nvisense_pcm =\nvisense_pcm = 2\n' >"$work/profiles/apple/j917.conf"
for good in j912 j913 j914 j915 j916 j917; do
  mac "apple,$good" 2>"$work/err" ||
    fail "valid profile $good passes speaker-safety-profile" "$(cat "$work/err")"
  [[ ! -s $work/err ]] || fail "valid profile $good logs no stderr" "$(cat "$work/err")"
done
pass 'speaker-safety-profile requires a valid [Globals]/visense_pcm integer and handles INI edge cases'

if command -v systemd-analyze >/dev/null; then
  stub_systemd_boot_targets "$work/root"
  mkdir -p "$work/root/usr/bin"
  printf '#!/bin/sh\nexit 0\n' >"$work/root/usr/bin/speakersafetyd"
  printf '#!/bin/sh\nexit 0\n' >"$work/root/usr/bin/speakerguardd"
  chmod +x "$work/root/usr/bin/speakersafetyd" "$work/root/usr/bin/speakerguardd"
  printf '[Service]\nExecStart=/usr/bin/speakersafetyd\n[Install]\nWantedBy=multi-user.target\n' \
    >"$work/root/usr/lib/systemd/system/speakersafetyd.service"
  printf '[Service]\nExecStart=/usr/bin/speakerguardd\n[Install]\nWantedBy=multi-user.target\n' \
    >"$work/root/usr/lib/systemd/system/speakerguardd.service"
  systemd-analyze --root="$work/root" verify --man=no /usr/lib/systemd/system/speakersafetyd.service 2>"$work/verify" ||
    fail 'systemd accepts speakersafetyd with the profile gate and interface drop-ins' "$(cat "$work/verify")"
  systemd-analyze --root="$work/root" verify --man=no /usr/lib/systemd/system/speakerguardd.service 2>"$work/verify" ||
    fail 'systemd accepts speakerguardd with the wait and interface drop-ins' "$(cat "$work/verify")"
  cat_safety=$(systemd-analyze --root="$work/root" cat-config systemd/system/speakersafetyd.service 2>/dev/null)
  grep -qx 'ExecCondition=/usr/lib/omarchy-mac/speaker-safety-profile' <<<"$cat_safety" ||
    fail 'systemd reads the profile gate into speakersafetyd'
  safety_pre=$(grep '^ExecStartPre=' <<<"$cat_safety")
  [[ $safety_pre == $'ExecStartPre=-/usr/lib/omarchy-mac/wait-for-macaudio\nExecStartPre=-+/usr/lib/omarchy-mac/speaker-protection-select' ]] ||
    fail 'speakersafetyd waits for macaudio before selecting the speaker interface' "$safety_pre"
  guard_pre=$(systemd-analyze --root="$work/root" cat-config systemd/system/speakerguardd.service 2>/dev/null | grep '^ExecStartPre=')
  [[ $guard_pre == $'ExecStartPre=-/usr/lib/omarchy-mac/wait-for-macaudio\nExecStartPre=-+/usr/lib/omarchy-mac/speaker-protection-select' ]] ||
    fail 'speakerguardd waits for macaudio before selecting the speaker interface' "$guard_pre"
  pass 'systemd accepts speakersafetyd and speakerguardd drop-ins in order'
fi

# Speaker Protection Interface bridge for kernels requiring CAP_SYS_ADMIN opt-in.
selector="$work/root/usr/lib/omarchy-mac/speaker-protection-select"
safety_iface_dropin="$work/root/usr/lib/systemd/system/speakersafetyd.service.d/60-omarchy-mac-speaker-interface.conf"
guard_wait_dropin="$work/root/usr/lib/systemd/system/speakerguardd.service.d/40-omarchy-mac-wait-for-macaudio.conf"
guard_iface_dropin="$work/root/usr/lib/systemd/system/speakerguardd.service.d/60-omarchy-mac-speaker-interface.conf"
[[ -x $selector ]] || fail 'speaker-protection-select is executable'
grep -qx 'ExecStartPre=-+/usr/lib/omarchy-mac/speaker-protection-select' "$safety_iface_dropin" ||
  fail 'speakersafetyd runs speaker-protection-select privileged'
grep -qx 'ExecStartPre=-/usr/lib/omarchy-mac/wait-for-macaudio' "$guard_wait_dropin" ||
  fail 'speakerguardd waits for macaudio before interface selection'
grep -qx 'ExecStartPre=-+/usr/lib/omarchy-mac/speaker-protection-select' "$guard_iface_dropin" ||
  fail 'speakerguardd runs speaker-protection-select privileged'
pass 'the package ships speaker-protection-select and both daemon drop-ins'

mkdir -p "$work/audio/sys/bus/platform/devices/sound/sound/card1" \
  "$work/audio/sys/class/sound/card0" \
  "$work/audio/dev/snd" \
  "$work/audio/usr/libexec/speakerguardd" \
  "$work/audio/usr/libexec/speakerguardd-v2"
printf 'AppleJ616\n' >"$work/audio/sys/bus/platform/devices/sound/sound/card1/id"
printf 'USB-Audio\n' >"$work/audio/sys/class/sound/card0/id"
: >"$work/audio/dev/snd/controlC0"
: >"$work/audio/dev/snd/controlC1"

calls="$work/amixer-calls"
cat >"$work/bin/amixer" <<'STUB'
#!/bin/bash
printf '%s | argc=%d' "${LC_ALL:-}" "$#" >>"$AMIXER_CALLS"
for arg in "$@"; do
  printf ' | <%s>' "$arg" >>"$AMIXER_CALLS"
done
printf '\n' >>"$AMIXER_CALLS"
if (( $# == 4 )) && [[ $1 == "-c" && $3 == "cget" && $4 == "name=Speaker Protection Interface" ]]; then
  case "${AMIXER_MODE:-dual}" in
    dual)
      printf "numid=1,iface=MIXER,name='Speaker Protection Interface'\n"
      printf "  ; type=ENUMERATED,access=rw------,values=1,items=2\n"
      printf "  ; Item #0 'Speaker Volume Unlock'\n"
      printf "  ; Item #1 'Speaker Protection'\n"
      printf "  : values=0\n"
      exit 0
      ;;
    v2-active)
      printf "numid=1,iface=MIXER,name='Speaker Protection Interface'\n"
      printf "  ; type=ENUMERATED,access=rw------,values=1,items=2\n"
      printf "  ; Item #0 'Speaker Volume Unlock'\n"
      printf "  ; Item #1 'Speaker Protection'\n"
      printf "  : values=1\n"
      exit 0
      ;;
    malformed)
      printf "numid=1,iface=MIXER,name='Speaker Protection Interface'\n"
      exit 0
      ;;
    legacy)
      echo "amixer: Cannot find the given element from control hw:$2" >&2
      exit 1
      ;;
    probe-error)
      echo "amixer: Control hw:$2 open error: Device or resource busy" >&2
      exit 1
      ;;
  esac
elif (( $# == 6 )) && [[ $1 == "-c" && $3 == "-q" && $4 == "cset" &&
  $5 == "name=Speaker Protection Interface" && $6 == "Speaker Volume Unlock" ]]; then
  if [[ ${AMIXER_SET_FAIL:-0} == "1" ]]; then
    echo "amixer: Control hw:$2 element write error: Operation not permitted" >&2
    exit 1
  fi
  exit 0
fi
echo "amixer stub: unexpected argv ($#): $*" >&2
exit 2
STUB
chmod +x "$work/bin/amixer"

selector_run="$selector"
if (( EUID == 0 )); then
  selector_run="$work/speaker-protection-select"
  sed -e "s|^sys_root=/sys$|sys_root=$work/audio/sys|" \
    -e "s|^dev_root=/dev$|dev_root=$work/audio/dev|" \
    -e "s|^usr_root=/usr$|usr_root=$work/audio/usr|" "$selector" >"$selector_run"
  chmod +x "$selector_run"
fi

run_selector() {
  AMIXER_CALLS="$calls" OMARCHY_SYS_ROOT="$work/audio/sys" OMARCHY_DEV_ROOT="$work/audio/dev" \
    OMARCHY_USR_ROOT="$work/audio/usr" PATH="$work/bin:$PATH" "$selector_run" "$@"
}

# Kernel exposing Speaker Protection Interface: writes Speaker Volume Unlock when
# item 0 is active (cold-bind default), with exact argument quoting, and ignores card0.
: >"$calls"
AMIXER_MODE=dual run_selector 2>"$work/err" || fail 'dual-interface card selects Speaker Volume Unlock' "$(cat "$work/err")"
[[ ! -s $work/err ]] || fail 'dual-interface selection logs no error' "$(cat "$work/err")"
grep -Fxq 'C | argc=4 | <-c> | <1> | <cget> | <name=Speaker Protection Interface>' "$calls" ||
  fail 'probes macaudio card 1 with exact argv and LC_ALL=C' "$(cat "$calls")"
grep -Fxq 'C | argc=6 | <-c> | <1> | <-q> | <cset> | <name=Speaker Protection Interface> | <Speaker Volume Unlock>' "$calls" ||
  fail 'selects Speaker Volume Unlock on macaudio card 1 with exact argv' "$(cat "$calls")"
! grep -q -- '<0>' "$calls" || fail 'never touches non-macaudio card 0' "$(cat "$calls")"
pass 'selects Speaker Volume Unlock on built-in macaudio card only'

# Inverse: active v2 lease (item 1) and installed speakerguardd v2 binaries never trigger a write,
# even when item 0 is visible during a cold bind.
: >"$calls"
AMIXER_MODE=v2-active run_selector 2>"$work/err" || fail 'active v2 lease exits cleanly' "$(cat "$work/err")"
grep -q 'Speaker Protection lease is active' "$work/err" ||
  fail 'active v2 lease logs that it left the interface unchanged' "$(cat "$work/err")"
! grep -q '<cset>' "$calls" || fail 'never overwrites an active Speaker Protection lease' "$(cat "$calls")"

for v2_bin in \
  "$work/audio/usr/libexec/speakerguardd/speakerguardd-gate" \
  "$work/audio/usr/libexec/speakerguardd-v2/speakerguardd-provision"; do
  printf '#!/bin/sh\nexit 0\n' >"$v2_bin"
  chmod +x "$v2_bin"
  : >"$calls"
  AMIXER_MODE=dual run_selector 2>"$work/err" ||
    fail "skips cleanly when ${v2_bin##*/} is installed" "$(cat "$work/err")"
  [[ ! -s $calls && ! -s $work/err ]] ||
    fail "does not touch ALSA when ${v2_bin##*/} is installed" "$(cat "$calls")"
  rm "$v2_bin"
done

# Split speakerguardd-v2 layout: honor speakerguardd-v2/speakerguardd-gate legacy.
split_gate="$work/audio/usr/libexec/speakerguardd-v2/speakerguardd-gate"
split_prov="$work/audio/usr/libexec/speakerguardd-v2/speakerguardd-provision"
printf '#!/bin/sh\nexit 0\n' >"$split_prov"
cat >"$split_gate" <<'STUB'
#!/bin/bash
[[ $1 == "legacy" && ${SPLIT_LEGACY:-0} == "1" ]]
STUB
chmod +x "$split_prov" "$split_gate"
: >"$calls"
SPLIT_LEGACY=0 AMIXER_MODE=dual run_selector 2>"$work/err" ||
  fail 'split gate denying legacy exits cleanly' "$(cat "$work/err")"
[[ ! -s $calls && ! -s $work/err ]] ||
  fail 'split gate denying legacy makes no amixer calls' "$(cat "$calls")"
: >"$calls"
SPLIT_LEGACY=1 AMIXER_MODE=dual run_selector 2>"$work/err" ||
  fail 'split gate authorizing legacy selects Speaker Volume Unlock' "$(cat "$work/err")"
grep -q '<cset>' "$calls" ||
  fail 'split gate authorizing legacy still writes Speaker Volume Unlock' "$(cat "$calls")"
rm "$split_gate" "$split_prov"
pass 'preserves active Speaker Protection leases and skips under speakerguardd v2'

# Distribution gate for the older daemons (speakerguardd-legacy-gate) comes first:
# it decides on its own, and the split gate's legacy is not asked. The helper takes
# options only (argparse exits 2 on a stray argument), so the stub refuses any
# argument. The split gate's legacy is upstream's constant no and must not decide.
mkdir -p "$work/audio/usr/lib/speakerguardd-v2"
for helper in \
  "$work/audio/usr/lib/speakerguardd-v2/speakerguardd-legacy-gate" \
  "$work/audio/usr/libexec/speakerguardd-v2/speakerguardd-legacy-gate"; do
  printf '#!/bin/sh\nexit 0\n' >"$split_prov"
  cat >"$helper" <<'STUB'
#!/bin/bash
(( $# == 0 )) || exit 2
exit "$(( LEGACY_GATE_ALLOWS == 1 ? 0 : 1 ))"
STUB
  cat >"$split_gate" <<'STUB'
#!/bin/bash
[[ $# -eq 1 && $1 == legacy ]] || exit 2
exit 1
STUB
  chmod +x "$split_prov" "$split_gate" "$helper"
  where=${helper#"$work/audio"}
  : >"$calls"
  LEGACY_GATE_ALLOWS=0 AMIXER_MODE=dual run_selector 2>"$work/err" ||
    fail "$where withholding the older daemons exits cleanly" "$(cat "$work/err")"
  [[ ! -s $calls && ! -s $work/err ]] ||
    fail "$where withholding the older daemons makes no amixer calls" "$(cat "$calls")"
  : >"$calls"
  LEGACY_GATE_ALLOWS=1 AMIXER_MODE=dual run_selector 2>"$work/err" ||
    fail "$where allowing the older daemons selects Speaker Volume Unlock" "$(cat "$work/err")"
  grep -Fxq 'C | argc=6 | <-c> | <1> | <-q> | <cset> | <name=Speaker Protection Interface> | <Speaker Volume Unlock>' "$calls" ||
    fail "$where allowing beside a split gate that says no to legacy still writes Speaker Volume Unlock" "$(cat "$calls")"
  rm "$helper" "$split_gate" "$split_prov"
done
pass 'honors speakerguardd-legacy-gate, called without arguments, before the split gate'

# Inverse: kernel or spk_v2_only card without Speaker Protection Interface is a clean no-op.
: >"$calls"
AMIXER_MODE=legacy run_selector 2>"$work/err" || fail 'absent Speaker Protection Interface exits cleanly' "$(cat "$work/err")"
[[ ! -s $work/err ]] || fail 'absent Speaker Protection Interface logs no error' "$(cat "$work/err")"
grep -Fxq 'C | argc=4 | <-c> | <1> | <cget> | <name=Speaker Protection Interface>' "$calls" ||
  fail 'probes Speaker Protection Interface before skipping' "$(cat "$calls")"
! grep -q '<cset>' "$calls" || fail 'does not call cset when Speaker Protection Interface is absent' "$(cat "$calls")"
pass 'skips cleanly when Speaker Protection Interface is absent'

# Non-Apple platform, missing control device, missing amixer, malformed output, and ALSA errors.
: >"$calls"
PLATFORM=x86 AMIXER_MODE=dual run_selector 2>"$work/err" || fail 'non-Apple platform exits cleanly'
[[ ! -s $calls && ! -s $work/err ]] || fail 'non-Apple platform makes no amixer calls' "$(cat "$calls")"

rm "$work/audio/dev/snd/controlC1"
: >"$calls"
AMIXER_MODE=dual run_selector 2>"$work/err" || fail 'missing control device exits cleanly'
[[ ! -s $calls && ! -s $work/err ]] || fail 'missing control device makes no amixer calls' "$(cat "$calls")"
: >"$work/audio/dev/snd/controlC1"

mkdir -p "$work/no-amixer-bin"
cp "$work/bin/omarchy-hw-platform" "$work/bin/omarchy-hw-apple-silicon" "$work/no-amixer-bin/"
OMARCHY_SYS_ROOT="$work/audio/sys" OMARCHY_DEV_ROOT="$work/audio/dev" OMARCHY_USR_ROOT="$work/audio/usr" \
  PATH="$work/no-amixer-bin" "$selector_run" 2>"$work/err" ||
  fail 'missing amixer exits cleanly'
grep -q 'amixer not found' "$work/err" || fail 'missing amixer logs a clear message' "$(cat "$work/err")"

: >"$calls"
if AMIXER_MODE=malformed run_selector 2>"$work/err"; then
  fail 'malformed cget output fails closed without writing'
fi
! grep -q '<cset>' "$calls" || fail 'malformed cget output never calls cset' "$(cat "$calls")"

if AMIXER_MODE=probe-error run_selector 2>"$work/err"; then
  fail 'unexpected amixer probe error exits non-zero'
fi
grep -q 'Device or resource busy' "$work/err" || fail 'probe error reports amixer stderr' "$(cat "$work/err")"

if AMIXER_MODE=dual AMIXER_SET_FAIL=1 run_selector 2>"$work/err"; then
  fail 'amixer cset failure exits non-zero'
fi
grep -q 'Operation not permitted' "$work/err" || fail 'cset failure reports amixer stderr' "$(cat "$work/err")"

if run_selector --unknown 2>/dev/null; then
  fail 'unknown flag exits non-zero'
fi
pass 'handles platform gating, missing control devices, missing amixer, and ALSA errors'
