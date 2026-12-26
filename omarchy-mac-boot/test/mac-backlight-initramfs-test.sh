#!/bin/bash
set -euo pipefail
source "$(dirname "$0")/base-test.sh"

# The initrd restores the brightness Omarchy saves to the ESP
# (omacom/omarchy#21585) as the backlight appears: same device, the exact
# level on the same scale, else the share of it, never below 1%.
initcpio=$ROOT/files/usr/lib/omarchy/initcpio
script=$initcpio/omarchy-mac-backlight
unit=$initcpio/omarchy-mac-backlight@.service
rules=$initcpio/omarchy-mac-backlight.rules
hook=$ROOT/files/usr/lib/initcpio/install/omarchy-mac-encrypt
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

[[ -x $script && -f $unit && -f $rules ]] || fail 'the restore script, unit and rule are in the package files tree'

sysfs=$work/sys/class/backlight
stub_credential=$work/extra/omarchy-backlight.cred
pid1_credential=$work/run/credentials/@encrypted/omarchy-backlight
# A panel whose firmware lit it at max, and a second backlight that must stay as it is.
panel() {
  mkdir -p "$sysfs/apple-panel-bl" "$sysfs/other_bl" "${stub_credential%/*}" "${pid1_credential%/*}"
  printf '500\n' >"$sysfs/apple-panel-bl/brightness"
  printf '%s\n' "${1:-500}" >"$sysfs/apple-panel-bl/max_brightness"
  printf '100\n' >"$sysfs/other_bl/brightness"
  printf '100\n' >"$sysfs/other_bl/max_brightness"
  rm -f "$stub_credential" "$pid1_credential"
}
restore() {
  OMARCHY_MAC_BACKLIGHT_SYSFS=$sysfs OMARCHY_MAC_BACKLIGHT_CREDENTIALS="$stub_credential $pid1_credential" \
    bash "$script" "$1" >"$work/out" 2>&1 || fail "the restore always exits 0 ($1)" "$(cat "$work/out")"
}
level() { cat "$sysfs/$1/brightness"; }

panel
printf 'device=apple-panel-bl\nbrightness=15\nmax=500\npercent=3\n' >"$stub_credential"
restore apple-panel-bl
restore other_bl
[[ $(level apple-panel-bl) == 15 && $(level other_bl) == 100 ]] ||
  fail 'the saved level reaches its own panel only' "$(level apple-panel-bl) $(level other_bl)"
pass 'the exact saved level is restored on the matching backlight only'

panel 1000
printf 'device=apple-panel-bl\nbrightness=15\nmax=500\npercent=20\n' >"$stub_credential"
restore apple-panel-bl
[[ $(level apple-panel-bl) == 200 ]] || fail 'another scale takes the saved share' "$(level apple-panel-bl)"
pass 'a backlight whose max changed gets the saved percentage of its own scale'

panel
printf 'device=apple-panel-bl\nbrightness=0\nmax=500\npercent=0\n' >"$stub_credential"
restore apple-panel-bl
[[ $(level apple-panel-bl) == 5 ]] || fail 'a saved 0 becomes 1%' "$(level apple-panel-bl)"
panel 50
printf 'device=apple-panel-bl\nbrightness=0\nmax=50\npercent=0\n' >"$stub_credential"
restore apple-panel-bl
[[ $(level apple-panel-bl) == 1 ]] || fail 'a saved 0 on a short scale becomes 1' "$(level apple-panel-bl)"
panel
printf 'device=apple-panel-bl\nmax=400\npercent=250\n' >"$stub_credential"
restore apple-panel-bl
[[ $(level apple-panel-bl) == 500 ]] || fail 'a share above 100% stops at max' "$(level apple-panel-bl)"
pass 'the restored level stays between 1% (at least 1) and max'

panel
printf 'device=apple-panel-bl\nbrightness=015\nmax=0500\n' >"$stub_credential"
restore apple-panel-bl
[[ $(level apple-panel-bl) == 15 ]] || fail 'leading zeros are decimal, not octal' "$(level apple-panel-bl)"
panel
printf 'brightness=15\nmax=500\n' >"$stub_credential"
restore apple-panel-bl
[[ $(level apple-panel-bl) == 15 ]] || fail 'a file naming no device applies to the backlight that appeared' "$(level apple-panel-bl)"
panel
printf 'device=apple-panel-bl\nbrightness=20\nmax=500\n' >"$pid1_credential"
restore apple-panel-bl
[[ $(level apple-panel-bl) == 20 ]] || fail "PID 1's untrusted copy is read when the stub's is absent" "$(level apple-panel-bl)"
grep -Fxq 'omarchy-mac-backlight: apple-panel-bl at 20/500, saved on the ESP' "$work/out" ||
  fail 'the restore says what it set' "$(cat "$work/out")"
pass 'the credential is read as #21585 writes it, from either copy, leading zeros and all'

# The inverse: without a usable file the firmware's level is left alone.
untouched() {
  restore apple-panel-bl
  [[ $(level apple-panel-bl) == 500 ]] || fail "$1" "$(level apple-panel-bl)"
}
panel
untouched 'no credential, no change'
printf 'device=apple-panel-bl\nbrightness=abc\nmax=500\npercent=1x\n' >"$stub_credential"
untouched 'values that are not numbers are ignored'
printf 'device=apple-panel-bl\nbrightness=15\nmax=0000000500\npercent=12345678901\n' >"$stub_credential"
untouched 'numbers longer than nine digits are ignored'
printf 'device=apple-panel-bl\n%0600d\nbrightness=15\nmax=500\n' 0 >"$stub_credential"
untouched 'only the first 512 bytes are read'
{ head -c 600 /dev/zero; printf 'device=apple-panel-bl\nbrightness=15\nmax=500\n'; } >"$stub_credential"
untouched 'NUL padding does not reach past the first 512 bytes'
printf 'device=apple-panel-bl\nbrightness=15\nmax=500\n' >"$stub_credential"
printf 'zero\n' >"$sysfs/apple-panel-bl/max_brightness"
untouched 'a backlight with an unreadable max is left alone'
restore ../other_bl
restore ''
[[ $(level other_bl) == 100 ]] || fail 'a name with a slash is refused'
pass 'without a usable credential or backlight nothing changes'

# The encrypt install hook, on every systemd Mac line, carries all three into
# the initrd; the rule and unit get the paths udev and systemd read there.
bash -c '
  add_module() { :; }
  add_all_modules() { :; }
  add_binary() { :; }
  add_symlink() { :; }
  add_file() { printf "%s|%s|%s\n" "$1" "${2:-}" "${3:-}"; }
  BUILDROOT=$2
  source "$1"
  build
' _ "$hook" "$work/buildroot" >"$work/added" || fail 'the encrypt install hook builds'
for expected in \
  '/usr/lib/omarchy/initcpio/omarchy-mac-backlight||' \
  '/usr/lib/omarchy/initcpio/omarchy-mac-backlight@.service|/usr/lib/systemd/system/omarchy-mac-backlight@.service|644' \
  '/usr/lib/omarchy/initcpio/omarchy-mac-backlight.rules|/usr/lib/udev/rules.d/90-omarchy-mac-backlight.rules|644'; do
  grep -Fxq "$expected" "$work/added" || fail "the initrd gets ${expected%%|*}" "$(cat "$work/added")"
done
grep -q '^ExecStart=/usr/lib/omarchy/initcpio/omarchy-mac-backlight %i$' "$unit" ||
  fail 'the unit runs the script the hook adds, with the raw instance name'
grep -q '^ACTION=="add", SUBSYSTEM=="backlight", .*SYSTEMD_WANTS}+="omarchy-mac-backlight@$kernel.service"$' "$rules" ||
  fail 'the rule starts the unit for each backlight that appears'
pass 'the encrypt install hook puts the script, unit and rule into the initrd'

if command -v udevadm >/dev/null; then
  udevadm verify --no-summary "$rules" || fail 'the backlight rule parses'
  pass 'the backlight rule parses'
fi

if command -v systemd-analyze >/dev/null; then
  initrd=$work/initrd
  install -Dm755 "$script" "$initrd/usr/lib/omarchy/initcpio/omarchy-mac-backlight"
  install -Dm644 "$unit" "$initrd/usr/lib/systemd/system/omarchy-mac-backlight@.service"
  if systemd-analyze --root="$initrd" --man=no verify omarchy-mac-backlight@apple-panel-bl.service >"$work/verify" 2>&1; then
    pass 'systemd-analyze verify accepts the restore unit'
  else
    fail 'systemd-analyze verify accepts the restore unit' "$(cat "$work/verify")"
  fi
fi
