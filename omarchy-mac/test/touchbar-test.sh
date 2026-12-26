#!/bin/bash
set -euo pipefail
source "$(dirname "$0")/base-test.sh"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

tmpfiles() { systemd-tmpfiles --create --root="$1" || fail "systemd-tmpfiles applies the package rules in $1"; }

"$ROOT"/install "$work/fresh"
[[ ! -e $work/fresh/etc/tiny-dfr/config.toml ]] ||
  fail 'staging ships the tiny-dfr default under /usr/share, never directly into /etc'
tmpfiles "$work/fresh"
cmp -s "$work/fresh/etc/tiny-dfr/config.toml" "$work/fresh/usr/share/omarchy-mac/tiny-dfr/config.toml" ||
  fail 'a fresh install gets the vendor tiny-dfr default'
python3 - "$work/fresh/etc/tiny-dfr/config.toml" <<'PY' || fail 'tiny-dfr default is valid TOML with media layer and adaptive brightness enabled'
import sys, tomllib
with open(sys.argv[1], "rb") as handle:
    config = tomllib.load(handle)
assert config.get("MediaLayerDefault") is True, config
assert config.get("AdaptiveBrightness") is True, config
PY
pass 'a fresh install ships the tiny-dfr default with media keys first and adaptive brightness enabled'

mkdir -p "$work/admin/etc/tiny-dfr"
printf 'MediaLayerDefault = false\nShowButtonOutlines = false\n' >"$work/admin/etc/tiny-dfr/config.toml"
cp "$work/admin/etc/tiny-dfr/config.toml" "$work/expected-admin"
"$ROOT"/install "$work/admin"
tmpfiles "$work/admin"
cmp -s "$work/admin/etc/tiny-dfr/config.toml" "$work/expected-admin" ||
  fail 'staging and tmpfiles never overwrite a pre-existing administrator tiny-dfr config'

printf 'MediaLayerDefault = false\n' >"$work/fresh/etc/tiny-dfr/config.toml"
cp "$work/fresh/etc/tiny-dfr/config.toml" "$work/expected-edited"
"$ROOT"/install "$work/fresh"
tmpfiles "$work/fresh"
cmp -s "$work/fresh/etc/tiny-dfr/config.toml" "$work/expected-edited" ||
  fail 'a later edit to tiny-dfr config survives package upgrade and tmpfiles'
pass 'a pre-existing administrator tiny-dfr config, or a later edit, is never overwritten'
