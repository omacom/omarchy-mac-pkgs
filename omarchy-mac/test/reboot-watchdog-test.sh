#!/bin/bash
set -euo pipefail
source "$(dirname "$0")/base-test.sh"

stage=$(mktemp -d)
trap 'rm -rf "$stage"' EXIT
"$ROOT/install" "$stage"

name=20-omarchy-mac-reboot-watchdog.conf
vendor="$stage/usr/lib/systemd/system.conf.d/$name"
override="$stage/etc/systemd/system.conf.d/$name"

[[ -f $vendor && ! -L $vendor && $(stat -c '%a' "$vendor") == "644" ]] ||
  fail "$name must ship as a regular file with mode 0644"

expected_body=$'[Manager]\nRebootWatchdogSec=2min\nKExecWatchdogSec=2min'
[[ $(grep -Ev '^[[:space:]]*(#|$)' "$vendor") == "$expected_body" ]] ||
  fail "$name must set only RebootWatchdogSec=2min and KExecWatchdogSec=2min"
pass 'the staged reboot watchdog drop-in sets only RebootWatchdogSec and KExecWatchdogSec to 2min'

effective_key() {
  local key=$1
  systemd-analyze cat-config --root="$stage" systemd/system.conf |
    awk -F= -v k="$key" '/^\[/ { section = $0 } section == "[Manager]" && $1 == k { value = $2 } END { print value }'
}

# 1. Fresh install loads RebootWatchdogSec=2min and KExecWatchdogSec=2min without touching RuntimeWatchdogSec.
[[ $(effective_key RebootWatchdogSec) == "2min" ]] ||
  fail 'systemd missed RebootWatchdogSec=2min' "$(effective_key RebootWatchdogSec)"
[[ $(effective_key KExecWatchdogSec) == "2min" ]] ||
  fail 'systemd missed KExecWatchdogSec=2min' "$(effective_key KExecWatchdogSec)"
[[ -z $(effective_key RuntimeWatchdogSec) ]] ||
  fail 'drop-in must not set RuntimeWatchdogSec' "$(effective_key RuntimeWatchdogSec)"
pass 'systemd loads RebootWatchdogSec=2min and KExecWatchdogSec=2min on a fresh install'

# 2. Coexists with Omarchy's 10-faster-shutdown.conf and yields to higher-sorting /etc drop-ins.
mkdir -p "$stage/etc/systemd/system.conf.d"
printf '[Manager]\nDefaultTimeoutStopSec=5s\n' >"$stage/etc/systemd/system.conf.d/10-faster-shutdown.conf"
[[ $(effective_key DefaultTimeoutStopSec) == "5s" && $(effective_key RebootWatchdogSec) == "2min" ]] ||
  fail '10-faster-shutdown.conf and 20-omarchy-mac-reboot-watchdog.conf must coexist'
printf '[Manager]\nRebootWatchdogSec=off\n' >"$stage/etc/systemd/system.conf.d/50-local-watchdog.conf"
[[ $(effective_key RebootWatchdogSec) == "off" && $(effective_key KExecWatchdogSec) == "2min" ]] ||
  fail 'higher-sorting administrator drop-in must override RebootWatchdogSec'
rm -f "$stage/etc/systemd/system.conf.d/50-local-watchdog.conf"
pass 'coexists with 10-faster-shutdown.conf and yields to higher-sorting /etc drop-ins'

# 3. Same-name administrator override and /dev/null mask suppress the vendor drop-in.
printf '# Custom reboot watchdog policy\n[Manager]\nRebootWatchdogSec=90s\n' >"$override"
[[ $(effective_key RebootWatchdogSec) == "90s" && -z $(effective_key KExecWatchdogSec) ]] ||
  fail 'same-name administrator override must shadow the vendor drop-in'
pass 'a same-name administrator file shadows the vendor drop-in'

ln -sfn /dev/null "$override"
[[ -z $(effective_key RebootWatchdogSec) && -z $(effective_key KExecWatchdogSec) ]] ||
  fail 'mask must suppress both RebootWatchdogSec and KExecWatchdogSec'
pass 'a /dev/null mask suppresses the vendor drop-in'
