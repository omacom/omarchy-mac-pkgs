#!/bin/bash
# speakersafetyd's drop-in selects "Speaker Volume Unlock" as root before every start, on each
# card that has "Speaker Protection Interface" (aurora-silicon/linux#3479) and on no other card.
set -euo pipefail
source "$(dirname "$0")/base-test.sh"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
"$ROOT/install" "$work/root"
dropin=$work/root/usr/lib/systemd/system/speakersafetyd.service.d/60-omarchy-mac-volume-unlock.conf
select=$work/root/usr/lib/omarchy-mac/select-speaker-volume-unlock

[[ -x $select ]] || fail 'the selection helper is staged executable'
[[ $(grep -v '^#' "$dropin") == $'[Service]\nExecStartPre=-+/usr/lib/omarchy-mac/select-speaker-volume-unlock' ]] ||
  fail 'speakersafetyd runs the helper as root, before it starts, without failing on it'
pass 'the drop-in runs the helper as root before speakersafetyd'

# amixer stub: CARDS lists the cards that have the control; FAIL_SET makes every write fail.
mkdir -p "$work/bin"
cat >"$work/bin/amixer" <<'STUB'
#!/bin/bash
echo "$*" >>"$CALLS"
[[ $1 == -q && $2 == -c ]] || exit 2
case " $CARDS " in *" $3 "*) ;; *) exit 1 ;; esac
[[ $4 == cget ]] && exit 0
[[ $4 == cset && $5 == 'name=Speaker Protection Interface' && $6 == 'Speaker Volume Unlock' ]] || exit 2
[[ -z ${FAIL_SET:-} ]]
STUB
chmod +x "$work/bin/amixer"
printf '#!/bin/bash\necho aarch64-apple\n' >"$work/bin/omarchy-hw-platform"
stub_apple_predicate "$work/bin"
chmod +x "$work/bin/omarchy-hw-platform"

# The fixture tree: OMARCHY_ASOUND_ROOT for a non-root run, and a copy pointed at it for a run as
# root, where the helper ignores the variable.
sed "s|^asound=/proc/asound$|asound=$work/asound|" "$select" >"$work/select"
chmod +x "$work/select"
grep -qx "asound=$work/asound" "$work/select" || fail 'the helper reads /proc/asound as root'
run() {
  : >"$work/calls"
  env PATH="$work/bin:$PATH" CALLS="$work/calls" OMARCHY_ASOUND_ROOT="$work/asound" "$@" "$work/select" 2>"$work/err"
}

mkdir -p "$work/asound/card0" "$work/asound/card1" "$work/asound/card2"
CARDS="1" run env || fail 'the helper succeeds'
[[ $(grep -c cset "$work/calls") == 1 ]] && grep -Fxq -- "-q -c 1 cset name=Speaker Protection Interface Speaker Volume Unlock" "$work/calls" ||
  fail 'only the card with the control is selected' "$(cat "$work/calls")"
pass 'the card with the control is selected, the others are left alone'

CARDS="" run env || fail 'the helper succeeds without the control'
! grep -q cset "$work/calls" || fail 'a kernel without the control gets no write'
pass 'a kernel without the control sees no write'

CARDS="0 2" run env FAIL_SET=1 || fail 'a refused write does not fail the start'
[[ $(grep -c cset "$work/calls") == 2 ]] || fail 'every card with the control is tried'
grep -q 'could not select Speaker Volume Unlock on card 0' "$work/err" || fail 'a refused write is reported'
pass 'a refused write is reported and speakersafetyd still starts'

printf '#!/bin/bash\necho aarch64\n' >"$work/bin/omarchy-hw-platform"
CARDS="1" run env || fail 'the helper succeeds off Apple Silicon'
[[ ! -s $work/calls ]] || fail 'off Apple Silicon nothing is written'
pass 'off Apple Silicon the helper writes nothing'
printf '#!/bin/bash\necho aarch64-apple\n' >"$work/bin/omarchy-hw-platform"

rm -rf "$work/asound"
CARDS="1" run env || fail 'the helper succeeds without any sound card'
[[ ! -s $work/calls ]] || fail 'no card, no amixer call'
pass 'no sound card, nothing to do'

if command -v systemd-analyze >/dev/null; then
  stub_systemd_boot_targets "$work/root"
  mkdir -p "$work/root/usr/bin"
  printf '#!/bin/sh\nexit 0\n' >"$work/root/usr/bin/speakersafetyd"
  chmod +x "$work/root/usr/bin/speakersafetyd"
  printf '[Service]\nExecStart=/usr/bin/speakersafetyd\n[Install]\nWantedBy=multi-user.target\n' \
    >"$work/root/usr/lib/systemd/system/speakersafetyd.service"
  systemd-analyze --root="$work/root" verify --man=no /usr/lib/systemd/system/speakersafetyd.service 2>"$work/verify" ||
    fail 'systemd accepts speakersafetyd with the selection drop-in' "$(cat "$work/verify")"
  pre=$(systemd-analyze --root="$work/root" cat-config systemd/system/speakersafetyd.service 2>/dev/null |
    grep '^ExecStartPre=')
  [[ $pre == $'ExecStartPre=-/usr/lib/omarchy-mac/wait-for-macaudio\nExecStartPre=-+/usr/lib/omarchy-mac/select-speaker-volume-unlock' ]] ||
    fail 'the selection runs after the wait for the sound card' "$pre"
  pass 'systemd accepts the drop-in and selects only after the wait for the sound card'
fi
