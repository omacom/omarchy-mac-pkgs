#!/bin/bash

set -euo pipefail

source "$(dirname -- "${BASH_SOURCE[0]}")/runtime-test.sh"

# The runtime's fingerprint setup and removal edit sudo's and polkit's stacks
# around omarchy-mac's Touch ID re-arm block: each keeps the other's lines, and
# turning Touch ID off leaves what the runtime alone would.
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

"$MAC/install" "$tmp/pkg" >/dev/null
mkdir -p "$tmp/pam.d" "$tmp/alone" "$tmp/stub" "$tmp/etc"
printf '#!/bin/sh\nexit 0\n' >"$tmp/stub/omarchy-hw-apple-silicon"
printf '#!/bin/bash\nexec "$@"\n' >"$tmp/stub/sudo"
chmod +x "$tmp/stub/"*
touch "$tmp/pam_aurora_touchid.so"
printf '#%%PAM-1.0\nauth\t\tinclude\t\tsystem-auth\naccount\t\tinclude\t\tsystem-auth\nsession\t\tinclude\t\tsystem-auth\n' >"$tmp/pam.d/sudo"
cp "$tmp/pam.d/sudo" "$tmp/alone/sudo"

sync() {
  PATH="$tmp/stub:$PATH" OMARCHY_MAC_TOUCHID_AGREED=$tmp/etc/touchid-on OMARCHY_MAC_PAMD=$tmp/pam.d \
    OMARCHY_MAC_TOUCHID_PAM_MODULE=$tmp/pam_aurora_touchid.so OMARCHY_MAC_TOUCHID_PAM_LOCK=$tmp/run/touchid-pam.lock \
    "$tmp/pkg/usr/lib/omarchy-mac/touchid-pam"
}
# The runtime's own PAM edits, pointed at a fixture directory $1: the script
# fingerprint setup runs once a print is enrolled, and removal's PAM function.
runtime_setup() {
  local script
  script=$(sed "s|/etc/pam.d/|$1/|g" "$ROOT/bin/omarchy-apply-fingerprint-pam")
  PATH="$tmp/stub:$PATH" bash -c "$script" >/dev/null
}
runtime_remove() {
  PATH="$tmp/stub:$PATH" bash -c "$(sed -n '/^remove_pam_config() {/,/^}/p' "$ROOT/bin/omarchy-security-fingerprint" |
    sed "s|/etc/pam.d/|$1/|g"); remove_pam_config" >/dev/null
}
block() {
  grep -A2 -E '^auth[[:space:]]+include[[:space:]]+system-auth' "$1" | tail -n 2
}
without_block() {
  grep -Fxv -e '-auth      optional                    pam_aurora_touchid.so' \
    -e '# omarchy-mac: a password here re-arms Touch ID; turning Touch ID off removes this' "$1"
}

# enable-fingerprint runs before the runtime writes its fingerprint lines, and
# the boot sync reaches the polkit stack the runtime creates after enrolling.
for setup in omarchy-security-fingerprint omarchy-setup-security-fingerprint-enroll; do
  grep -Eq '(^|[[:space:]])omarchy-apply-fingerprint-pam([[:space:]]|$)' "$ROOT/bin/$setup" ||
    fail "the runtime's $setup applies its PAM edits with omarchy-apply-fingerprint-pam"
done
touch "$tmp/etc/touchid-on"
sync
runtime_setup "$tmp/pam.d"
sync
runtime_setup "$tmp/alone"
for service in sudo polkit-1; do
  [[ $(block "$tmp/pam.d/$service") == *pam_aurora_touchid.so ]] ||
    fail "$service carries the re-arm straight after its system-auth include" "$(<"$tmp/pam.d/$service")"
  diff <(without_block "$tmp/pam.d/$service") "$tmp/alone/$service" >/dev/null ||
    fail "$service keeps every line the runtime's setup wrote" "$(<"$tmp/pam.d/$service")"
done
grep -n pam_fprintd "$tmp/pam.d/sudo" | cut -d: -f1 | {
  read -r fingerprint
  (( fingerprint < $(grep -n pam_aurora_touchid "$tmp/pam.d/sudo" | cut -d: -f1) ))
} || fail 'a fingerprint still ends sudo before the re-arm'
pass "the runtime's fingerprint setup and the re-arm block keep each other's lines"

runtime_remove "$tmp/pam.d"
runtime_remove "$tmp/alone"
rm "$tmp/etc/touchid-on"
sync
for service in sudo polkit-1; do
  cmp -s "$tmp/pam.d/$service" "$tmp/alone/$service" ||
    fail "removing the fingerprint and turning Touch ID off leave $service as the runtime alone would" "$(<"$tmp/pam.d/$service")"
done
pass "the runtime's fingerprint removal and turning Touch ID off leave what the runtime alone would"

# The runtime's omarchy-login and greetd-greeter wrappers pass greetd's placement check.
cp "$ROOT/etc/pam.d/omarchy-login" "$ROOT/etc/pam.d/greetd-greeter" "$tmp/pam.d/"
printf '#%%PAM-1.0\nauth       required     pam_securetty.so\nauth       requisite    pam_nologin.so\nauth       include      system-local-login\naccount    include      system-local-login\nsession    include      system-local-login\n' >"$tmp/pam.d/greetd"
touch "$tmp/etc/touchid-on"
sync
grep -Fq -- '-auth      optional                    pam_aurora_touchid.so' "$tmp/pam.d/greetd" ||
  fail "greetd receives the re-arm block alongside the runtime's omarchy-login and greetd-greeter wrappers" "$(<"$tmp/pam.d/greetd")"
pass "the runtime's greetd wrappers stay compatible with greetd's re-arm block"
