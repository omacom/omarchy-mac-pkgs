#!/bin/bash
set -euo pipefail
source "$(dirname -- "${BASH_SOURCE[0]}")/runtime-test.sh"

# omarchy-mac-boot's Plymouth handoff writes the two files the runtime reads
# after its own boot splash: the adopt file that turns on AQ_SPLASH_ADOPT for
# the login screen and the desktop, and the bar's value for the startup cover.

handoff=$BOOT/files/usr/lib/omarchy/mac-boot/plymouth-handoff
constant() {
  python3 -I -B -c 'import importlib.machinery as m, importlib.util as u, sys
loader = m.SourceFileLoader("handoff", sys.argv[1])
module = u.module_from_spec(u.spec_from_loader(loader.name, loader))
loader.exec_module(module)
print(getattr(module, sys.argv[2]))' "$handoff" "$1"
}
adopt=$(constant ADOPT)
progress=$(constant PROGRESS)

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

env_d=$OMARCHY_TEST_RUNTIME/default/uwsm/env.d/10-omarchy
greeter=$OMARCHY_TEST_RUNTIME/default/splash/greeter
[[ -f $env_d && -f $greeter ]] || fail "the runtime ships the desktop session's environment and the login screen"
grep -Fq "[[ -e $adopt ]]" "$greeter" || fail "the login screen adopts the frame while $adopt exists"
# The desktop session's environment, with the adopt file at a fixture path.
sed -e "s|$adopt|$tmp/adopt|g" -e "s|/run/omarchy-provision-owner|$tmp/no-provisioning|g" "$env_d" >"$tmp/env"
session_adopts() { HOME=$tmp/home sh -c '. "$1" >/dev/null 2>&1; echo "${AQ_SPLASH_ADOPT:-}"' sh "$tmp/env"; }
[[ -z $(session_adopts) ]] || fail "without the adopt file the desktop session sets a mode as usual"
: >"$tmp/adopt"
[[ $(session_adopts) == 1 ]] || fail "with the handoff's adopt file the desktop session adopts the frame"
pass "the login screen and the desktop adopt Plymouth's frame while the handoff's adopt file exists"

cover=$OMARCHY_TEST_RUNTIME/shell/startup-cover.qml
pam=$OMARCHY_TEST_RUNTIME/etc/pam.d/greetd-greeter
grep -Fq "path: \"$progress\"" "$cover" || fail "the startup cover reads the bar's value from $progress"
grep -Fq 'splashBar !== "none"' "$cover" || fail "the startup cover shows no bar for none"
grep -Fq "Number(splashBar)" "$cover" || fail "the startup cover reads the value as a fraction"
grep -Eq "rm -f $progress( |\$)" "$pam" || fail "a login from the login screen drops the bar's value"
pass "the startup cover carries on the bar from the handoff's value, which the login screen drops"
