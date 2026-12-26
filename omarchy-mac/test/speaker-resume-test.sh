#!/bin/bash
set -euo pipefail
source "$(dirname "$0")/base-test.sh"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
"$ROOT/install" "$work/stage"
units=$work/stage/usr/lib/systemd/system
unit=omarchy-mac-speaker-resume.service

[[ -f $units/$unit ]] || fail 'the package installs the speaker resume unit'
for target in suspend hibernate hybrid-sleep suspend-then-hibernate; do
  [[ $(readlink "$units/$target.target.wants/$unit") == "../$unit" ]] ||
    fail "the package runs the unit after $target"
done
pass 'the package runs the speaker resume unit after every sleep target'

for line in 'Type=oneshot' 'ExecCondition=/usr/bin/omarchy-hw-apple-silicon' \
  'ExecStart=/usr/bin/systemctl try-restart speakersafetyd.service' \
  'After=suspend.target hibernate.target hybrid-sleep.target suspend-then-hibernate.target'; do
  grep -Fxq "$line" "$units/$unit" || fail "missing unit directive: $line"
done
# A plain restart would start a speakersafetyd that its profile gate skipped or the owner stopped.
! grep -Eq '^ExecStart=.* (restart|start) speakersafetyd' "$units/$unit" ||
  fail 'the unit never starts a stopped speakersafetyd'
! grep -q '^\[Install\]' "$units/$unit" || fail 'the package links alone enable the unit, with nothing to disable by accident'
pass 'the unit only restarts a running speakersafetyd, and only on a Mac'

if command -v systemd-analyze >/dev/null; then
  stub_systemd_boot_targets "$work/stage"
  for target in suspend hibernate hybrid-sleep suspend-then-hibernate; do
    printf '[Unit]\nDescription=Fixture %s\n' "$target" >"$units/$target.target"
  done
  for command in omarchy-hw-apple-silicon sleep systemctl; do
    printf '#!/bin/sh\nexit 0\n' >"$work/stage/usr/bin/$command"
    chmod +x "$work/stage/usr/bin/$command"
  done
  if verify=$(systemd-analyze --root="$work/stage" verify --man=no "/usr/lib/systemd/system/$unit" 2>&1) && [[ -z $verify ]]; then
    pass 'systemd-analyze verified the staged unit'
  else
    fail 'systemd-analyze rejects the staged unit' "$verify"
  fi
fi
