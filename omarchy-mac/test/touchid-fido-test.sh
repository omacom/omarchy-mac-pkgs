#!/bin/bash
set -euo pipefail
source "$(dirname "$0")/base-test.sh"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

# The drop-in gates aurora-fido.service on the owner's Touch ID agreement and
# /dev/sep-key, and orders it after the Secure Enclave loader and activation.
"$ROOT/install" "$work/root"
units=$work/root/usr/lib/systemd/system
dropin=$units/aurora-fido.service.d/50-omarchy-mac-touchid.conf
[[ -f $dropin ]] || fail 'the aurora-fido drop-in is staged'
grep -Fxq 'ConditionPathExists=/etc/omarchy-mac/touchid-on' "$dropin" &&
  grep -Fxq 'ConditionPathExists=/dev/sep-key' "$dropin" ||
  fail "the drop-in gates aurora-fido on the owner's record and /dev/sep-key"
grep -Fxq 'Wants=omarchy-mac-touchid-wait.service omarchy-mac-touchid-activate.service' "$dropin" &&
  grep -Fxq 'After=omarchy-mac-touchid-load.service omarchy-mac-touchid-wait.service omarchy-mac-touchid-activate.service' "$dropin" ||
  fail 'the drop-in orders aurora-fido after Touch ID load, wait, and activation'
pass 'the aurora-fido drop-in is staged with the right conditions and ordering'

if command -v systemd-analyze >/dev/null && systemd-analyze condition --help >/dev/null 2>&1; then
  conditions=$(grep '^ConditionPathExists=' "$dropin")
  agreed=$work/condition/touchid-on
  sep_key=$work/condition/sep-key
  mkdir -p "$work/condition"
  check_condition() {
    local list=${conditions//\/etc\/omarchy-mac\/touchid-on/$agreed}
    list=${list//\/dev\/sep-key/$sep_key}
    mapfile -t list <<<"$list"
    systemd-analyze condition "${list[@]}" >/dev/null 2>&1
  }
  touch "$agreed"
  ! check_condition || fail 'without /dev/sep-key the condition skips aurora-fido'
  touch "$sep_key"
  check_condition || fail 'with both touchid-on and /dev/sep-key the condition passes'
  rm "$agreed"
  ! check_condition || fail 'without touchid-on the condition skips aurora-fido'
  pass 'the aurora-fido drop-in conditions require both touchid-on and /dev/sep-key'
fi

if command -v systemd-analyze >/dev/null 2>&1; then
  stub_systemd_boot_targets "$work/root"
  mkdir -p "$work/root/usr/bin" "$work/root/usr/lib/aurora-fido"
  for command in omarchy-hw-apple-silicon modprobe udevadm sh; do
    printf '#!/bin/sh\nexit 0\n' >"$work/root/usr/bin/$command"
    chmod +x "$work/root/usr/bin/$command"
  done
  printf '#!/bin/sh\nexit 0\n' >"$work/root/usr/lib/aurora-fido/aurora-fidod"
  chmod +x "$work/root/usr/lib/aurora-fido/aurora-fidod"
  cat >"$units/aurora-fido.service" <<'EOF'
[Unit]
Description=Touch ID security key (FIDO2/U2F)

[Service]
Type=simple
ExecStart=/usr/lib/aurora-fido/aurora-fidod

[Install]
WantedBy=multi-user.target
EOF
  # verify warns about an ignored setting while exiting 0, so any output fails,
  # unless a trivial unit fails too (older systemd or emulated containers).
  printf '[Service]\nExecStart=/usr/bin/omarchy-hw-apple-silicon\n' >"$units/probe.service"
  if verify=$(systemd-analyze --root="$work/root" verify --man=no /usr/lib/systemd/system/aurora-fido.service 2>&1) && [[ -z $verify ]]; then
    pass 'systemd accepts aurora-fido.service with the drop-in without warnings'
  elif probe=$(systemd-analyze --root="$work/root" verify --man=no /usr/lib/systemd/system/probe.service 2>&1) && [[ -z $probe ]]; then
    fail 'systemd accepts aurora-fido.service with the drop-in without warnings' "$verify"
  else
    pass 'systemd-analyze cannot verify units here; drop-in verification not run'
  fi
fi

# Exercise disable-fingerprint stop paths against fixture stubs.
fixture=$work/fixture
mkdir -p "$fixture/bin" "$fixture/etc" "$fixture/run" "$fixture/systemd" "$fixture/firmware/updates/apple"
printf '#!/bin/sh\nexit 0\n' >"$fixture/bin/omarchy-hw-apple-silicon"
printf '#!/bin/sh\nexit 1\n' >"$fixture/bin/options-stub"
cat >"$fixture/bin/pam-stub" <<STUB
#!/bin/sh
echo pam >>"$fixture/pam-calls"
[ ! -e "$fixture/pam-fails" ]
STUB
cat >"$fixture/bin/systemctl" <<STUB
#!/bin/sh
echo "\$@" >>"$fixture/systemctl-calls"
if [ "\$1" = show ]; then
  if [ -e "$fixture/systemctl-show-fails" ]; then
    exit 1
  elif [ "\$2" = "--property=ActiveState" ]; then
    if [ -e "$fixture/fido-active" ]; then
      printf 'active\n'
    else
      printf 'inactive\n'
    fi
    exit 0
  elif [ -e "$fixture/fido-not-found" ]; then
    printf 'not-found\n'
    exit 0
  else
    printf 'loaded\n'
    exit 0
  fi
fi
if [ "\$1" = stop ] && [ -e "$fixture/stop-fails" ]; then
  exit 1
fi
exit 0
STUB
chmod +x "$fixture/bin/"*

entry=$work/disable-fingerprint
sed -e "s|/run/omarchy-mac/touchid|$fixture/run/touchid|g" \
  -e "s|/etc/omarchy-mac/touchid-on|$fixture/etc/touchid-on|g" \
  -e "s|/usr/lib/omarchy-mac/touchid-options|$fixture/bin/options-stub|g" \
  -e "s|/usr/lib/omarchy-mac/touchid-pam|$fixture/bin/pam-stub|g" \
  -e "s|/etc/modprobe.d/omarchy-mac-touchid.conf|$fixture/etc/modprobe.conf|g" \
  -e "s|/usr/lib/firmware/updates/|$fixture/firmware/updates/|g" \
  -e "s|flock -w 300|flock -w 0|" "$ROOT/entrypoints/disable-fingerprint" >"$entry"
chmod +x "$entry"

reset_calls() {
  : >"$fixture/systemctl-calls"
  : >"$fixture/pam-calls"
  rm -f "$fixture/pam-fails" "$fixture/stop-fails" "$fixture/fido-not-found" "$fixture/fido-active" "$fixture/systemctl-show-fails" "$fixture/err"
}

# Normal path: loaded unit is stopped and touchid-pam runs.
reset_calls
touch "$fixture/etc/touchid-on"
PATH="$fixture/bin:$PATH" OMARCHY_MAC_SYSTEMD_RUN=$fixture/systemd "$entry" >/dev/null 2>"$fixture/err" ||
  fail 'disable-fingerprint succeeds when stopping aurora-fido.service'
grep -Fxq 'stop aurora-fido.service' "$fixture/systemctl-calls" &&
  [[ $(<"$fixture/pam-calls") == "pam" && ! -s $fixture/err ]] ||
  fail 'disable-fingerprint stops aurora-fido.service quietly and runs touchid-pam' "$(cat "$fixture/systemctl-calls" "$fixture/err")"

# Absent package: LoadState=not-found and ActiveState=inactive skips stop quietly.
reset_calls
touch "$fixture/etc/touchid-on" "$fixture/fido-not-found"
PATH="$fixture/bin:$PATH" OMARCHY_MAC_SYSTEMD_RUN=$fixture/systemd "$entry" >/dev/null 2>"$fixture/err" ||
  fail 'disable-fingerprint succeeds when aurora-fido is not installed'
! grep -q '^stop ' "$fixture/systemctl-calls" &&
  [[ $(<"$fixture/pam-calls") == "pam" && ! -s $fixture/err ]] ||
  fail 'a Mac without aurora-fido skips stop and stays quiet' "$(cat "$fixture/systemctl-calls" "$fixture/err")"

# Package removed while service is still active: LoadState=not-found with ActiveState=active still stops it.
reset_calls
touch "$fixture/etc/touchid-on" "$fixture/fido-not-found" "$fixture/fido-active"
PATH="$fixture/bin:$PATH" OMARCHY_MAC_SYSTEMD_RUN=$fixture/systemd "$entry" >/dev/null 2>"$fixture/err" ||
  fail 'disable-fingerprint succeeds when stopping a running uninstalled aurora-fido.service'
grep -Fxq 'stop aurora-fido.service' "$fixture/systemctl-calls" &&
  [[ $(<"$fixture/pam-calls") == "pam" && ! -s $fixture/err ]] ||
  fail 'a running aurora-fido.service is still stopped even when its unit file is gone' "$(cat "$fixture/systemctl-calls" "$fixture/err")"

# Failed stop: still runs touchid-pam, warns on stderr, and exits non-zero.
reset_calls
touch "$fixture/etc/touchid-on" "$fixture/stop-fails"
if PATH="$fixture/bin:$PATH" OMARCHY_MAC_SYSTEMD_RUN=$fixture/systemd "$entry" >/dev/null 2>"$fixture/err"; then
  fail 'a failed systemctl stop must return non-zero'
fi
[[ $(<"$fixture/pam-calls") == "pam" ]] && grep -q 'aurora-fido.service' "$fixture/err" ||
  fail 'a failed stop still runs touchid-pam and warns on stderr' "$(cat "$fixture/pam-calls" "$fixture/err")"

# Unreachable systemd (show and stop both fail): still runs touchid-pam, warns, exits non-zero.
reset_calls
touch "$fixture/etc/touchid-on" "$fixture/systemctl-show-fails" "$fixture/stop-fails"
if PATH="$fixture/bin:$PATH" OMARCHY_MAC_SYSTEMD_RUN=$fixture/systemd "$entry" >/dev/null 2>"$fixture/err"; then
  fail 'an unreachable systemd must return non-zero'
fi
[[ $(<"$fixture/pam-calls") == "pam" ]] && grep -q 'aurora-fido.service' "$fixture/err" ||
  fail 'an unreachable systemd still runs touchid-pam and warns on stderr' "$(cat "$fixture/pam-calls" "$fixture/err")"

# PAM failure: aurora-fido.service was already stopped once touchid-on was removed.
reset_calls
touch "$fixture/etc/touchid-on" "$fixture/pam-fails"
if PATH="$fixture/bin:$PATH" OMARCHY_MAC_SYSTEMD_RUN=$fixture/systemd "$entry" >/dev/null 2>"$fixture/err"; then
  fail 'disable-fingerprint returns non-zero when touchid-pam fails'
fi
grep -Fxq 'stop aurora-fido.service' "$fixture/systemctl-calls" ||
  fail 'aurora-fido.service is stopped even when touchid-pam fails' "$(cat "$fixture/systemctl-calls")"

# Another file fails to remove after touchid-on is gone: aurora-fido.service still stops.
reset_calls
touch "$fixture/etc/touchid-on"
mkdir -p "$fixture/firmware/updates/apple/msrk-j700.bin/in-the-way"
if PATH="$fixture/bin:$PATH" OMARCHY_MAC_SYSTEMD_RUN=$fixture/systemd "$entry" >/dev/null 2>"$fixture/err"; then
  fail 'disable-fingerprint returns non-zero when a rebuilt file cannot be removed'
fi
[[ ! -e $fixture/etc/touchid-on ]] && grep -Fxq 'stop aurora-fido.service' "$fixture/systemctl-calls" ||
  fail 'aurora-fido.service is stopped once touchid-on is removed, even when another file fails to remove' "$(cat "$fixture/systemctl-calls")"
rm -rf "$fixture/firmware/updates/apple/msrk-j700.bin"

# touchid-on itself cannot be removed: aurora-fido.service is not stopped.
reset_calls
mkdir -p "$fixture/etc/touchid-on/in-the-way"
if PATH="$fixture/bin:$PATH" OMARCHY_MAC_SYSTEMD_RUN=$fixture/systemd "$entry" >/dev/null 2>"$fixture/err"; then
  fail 'disable-fingerprint returns non-zero when touchid-on cannot be removed'
fi
[[ ! -s $fixture/systemctl-calls ]] ||
  fail 'aurora-fido.service is left alone when touchid-on could not be removed' "$(cat "$fixture/systemctl-calls")"
rm -rf "$fixture/etc/touchid-on"

# No systemd runtime directory: skips systemctl cleanly.
reset_calls
touch "$fixture/etc/touchid-on"
PATH="$fixture/bin:$PATH" OMARCHY_MAC_SYSTEMD_RUN=$fixture/no-systemd "$entry" >/dev/null 2>"$fixture/err" ||
  fail 'disable-fingerprint succeeds without a running systemd'
[[ ! -s $fixture/systemctl-calls && ! -s $fixture/err ]] ||
  fail 'disable-fingerprint skips systemctl when systemd is not running' "$(cat "$fixture/systemctl-calls" "$fixture/err")"
pass 'disable-fingerprint stops aurora-fido on removal, handles failures, and stays quiet without the unit'
