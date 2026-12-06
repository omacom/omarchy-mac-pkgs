#!/bin/bash
set -euo pipefail
source "$(dirname "$0")/base-test.sh"

stage=$(mktemp -d)
trap 'rm -rf "$stage"' EXIT

"$ROOT/install" "$stage"

env_conf="$stage/usr/lib/environment.d/90-omarchy-mac-vaapi.conf"
[[ -f $env_conf ]] || fail 'missing /usr/lib/environment.d/90-omarchy-mac-vaapi.conf'
[[ $(stat -c '%a' "$env_conf") == "644" ]] ||
  fail 'environment.d drop-in must have mode 0644' "$(stat -c '%a' "$env_conf")"

grep -qx 'GST_VA_ALL_DRIVERS=1' "$env_conf" || fail 'missing GST_VA_ALL_DRIVERS=1'
if grep -Eq '^[[:space:]]*[^#].*LIBVA_DRIVER_NAME' "$env_conf"; then
  fail 'must not force LIBVA_DRIVER_NAME globally'
fi

# Non-comment, non-blank lines must be plain KEY=VALUE assignments.
bad_lines=$(grep -Ev '^[[:space:]]*(#|$)|^[A-Z_][A-Z0-9_]*=[^[:space:]]*$' "$env_conf" || true)
[[ -z $bad_lines ]] || fail 'unexpected syntax in 90-omarchy-mac-vaapi.conf' "$bad_lines"
pass 'environment.d drop-in stages with mode 0644, sets GST_VA_ALL_DRIVERS=1, and leaves LIBVA_DRIVER_NAME unset'

last_env=$(printf '%s\n%s\n' '10-omarchy-fcitx.conf' '90-omarchy-mac-vaapi.conf' | LC_ALL=C sort | tail -n1)
[[ $last_env == "90-omarchy-mac-vaapi.conf" ]] || fail "environment.d sort order wrong: $last_env"
pass 'drop-in filename sorts after 10-omarchy-fcitx.conf'

# Verify real systemd environment.d loading, administrator override, and /dev/null masking.
rendered=$(systemd-analyze cat-config --root="$stage" environment.d)
grep -qx 'GST_VA_ALL_DRIVERS=1' <<<"$rendered" ||
  fail 'systemd-analyze cat-config did not load GST_VA_ALL_DRIVERS=1' "$rendered"
pass 'systemd loads GST_VA_ALL_DRIVERS=1 from the staged vendor drop-in'

mkdir -p "$stage/etc/environment.d"
printf 'GST_VA_ALL_DRIVERS=0\n' >"$stage/etc/environment.d/90-omarchy-mac-vaapi.conf"
rendered=$(systemd-analyze cat-config --root="$stage" environment.d)
grep -qx 'GST_VA_ALL_DRIVERS=0' <<<"$rendered" ||
  fail 'administrator override in /etc/environment.d did not take effect' "$rendered"
if grep -qx 'GST_VA_ALL_DRIVERS=1' <<<"$rendered"; then
  fail 'same-name /etc/environment.d override must shadow vendor drop-in' "$rendered"
fi
pass 'same-name /etc/environment.d override shadows the vendor drop-in'

ln -sfn /dev/null "$stage/etc/environment.d/90-omarchy-mac-vaapi.conf"
rendered=$(systemd-analyze cat-config --root="$stage" environment.d)
if grep -q 'GST_VA_ALL_DRIVERS' <<<"$rendered"; then
  fail '/dev/null mask in /etc/environment.d must suppress the vendor drop-in' "$rendered"
fi
pass '/dev/null mask in /etc/environment.d suppresses the vendor drop-in'
