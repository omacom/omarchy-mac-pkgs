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

stage=$work/fresh
config=$stage/etc/tiny-dfr/config.toml
tool=$stage/usr/bin/omarchy-mac-touchbar-brightness
mkdir -p "$stage/usr/share/tiny-dfr"
printf 'AdaptiveBrightness = true\nActiveBrightness = 128\n' >"$stage/usr/share/tiny-dfr/config.toml"
export PATH="$stage/usr/bin:$PATH" SUDO_LOG=$work/sudo.log PLATFORM_PATH=$work/platform.path BOARD=j293 PLATFORM=aarch64-apple
cat >"$stage/usr/bin/omarchy-hw-platform" <<'STUB'
#!/bin/bash
echo "$PATH" >"$PLATFORM_PATH"
echo "$PLATFORM"
STUB
stub_apple_predicate "$stage/usr/bin"
cat >"$stage/usr/bin/omarchy-hw-match-device-tree" <<'STUB'
#!/bin/bash
for model in "$@"; do
  if [[ $model == "apple,$BOARD" ]]; then exit 0; fi
done
exit 1
STUB
cat >"$stage/usr/bin/sudo" <<'STUB'
#!/bin/bash
echo "$@" >>"$SUDO_LOG"
export FIXTURE_UID=0
exec "$@"
STUB
chmod +x "$stage/usr/bin/"{sudo,omarchy-hw-platform,omarchy-hw-match-device-tree}
sed -i -e "s|\"/usr/bin|\"$stage/usr/bin|g" \
  -e "s|/usr/share/tiny-dfr/|$stage/usr/share/tiny-dfr/|g" \
  -e "s|/etc/tiny-dfr/|$stage/etc/tiny-dfr/|g" \
  -e 's/os.geteuid()/int(os.environ.get("FIXTURE_UID", "1000"))/' "$tool"

[[ $("$tool") == *"50% maximum"* && ! -e $SUDO_LOG ]] || fail 'status reads the merged tiny-dfr defaults without sudo'
for invalid in 0% 101% +5%- -5 2.5% N% +N% N%- abc; do
  if "$tool" "$invalid" >/dev/null 2>&1; then fail "rejects $invalid"; fi
done
for uid in 1000 0; do
  if FIXTURE_UID=$uid PLATFORM=x86 "$tool" 40% >/dev/null 2>&1; then fail 'requires Apple Silicon'; fi
  if FIXTURE_UID=$uid BOARD=j313 "$tool" 40% >/dev/null 2>&1; then fail 'a MacBook Air lacks a Touch Bar'; fi
done
[[ ! -e $SUDO_LOG ]] || fail 'unsupported requests do not ask for sudo'
cmp -s "$config" "$work/expected-edited" || fail 'unsupported requests leave settings alone'
pass 'brightness checks the platform, model and requested level before asking for permission'

cat >>"$config" <<'TOML'
AdaptiveBrightness = true # follow the display
MediaLayerKeys = [
  { Text = "ActiveBrightness = 70", Action = "F1" }
]
TOML
chmod 640 "$config"
"$tool" 40% >/dev/null
[[ $(<"$PLATFORM_PATH") == "$stage/usr/bin" ]] || fail 'the platform check after sudo uses only the installed commands'
[[ $(<"$SUDO_LOG") == "$tool 40%" && $(stat -c %a "$config") == 640 ]] || fail 'writes through sudo and keeps file permissions'
[[ $("$tool" status) == *"fixed at 40%"* ]] || fail 'saved fixed brightness is reported'
{
  echo 'ActiveBrightness = 102'
  cat "$work/expected-edited"
  printf '%s\n' 'AdaptiveBrightness = false # follow the display' 'MediaLayerKeys = [' '  { Text = "ActiveBrightness = 70", Action = "F1" }' ']'
} >"$work/expected-fixed"
cmp -s "$config" "$work/expected-fixed" || fail 'setting fixed brightness preserves the custom layout and comments'
[[ $("$tool" +5%) == *"fixed at 45%"* && $("$tool" 90%-) == *"fixed at 1%"* ]] || fail 'relative steps keep the Touch Bar visible'
BOARD=j493
[[ $("$tool" auto) == *"1% maximum"* && $("$tool" +100%) == *"100% maximum"* ]] || fail 'automatic mode steps the maximum through 100 percent'
grep -Fxq 'ActiveBrightness = 255' "$config" || fail '100 percent is the maximum tiny-dfr level'
pass 'fixed and automatic Touch Bar levels preserve layout, comments and permissions'

for adaptive in true false; do
  for raw in 0 1 2; do
    printf 'AdaptiveBrightness = %s\nActiveBrightness = %s # custom level\n' "$adaptive" "$raw" >"$config"
    cp "$config" "$work/expected-low"
    "$tool" 1%- >/dev/null
    cmp -s "$config" "$work/expected-low" || fail "dimming must not raise a custom level of $raw (adaptive=$adaptive)"
  done
done
pass 'a downward step leaves custom levels below one percent alone'

for bad in 'ActiveBrightness = 800' 'ActiveBrightness = true' 'AdaptiveBrightness = "true"' 'broken = ['; do
  echo "$bad" >"$config"
  if "$tool" 50% >/dev/null 2>&1; then fail "rejects $bad"; fi
  [[ $(<"$config") == "$bad" ]] || fail 'invalid tiny-dfr settings stay unchanged'
done
ln -sf "$work/expected-fixed" "$config"
if "$tool" 20% >/dev/null 2>&1; then fail 'refuses a symlink'; fi
[[ -L $config ]] || fail 'leaves a symlink alone'
grep -Fxq 'ActiveBrightness = 102' "$work/expected-fixed" || fail 'a symlink target stays untouched'
pass 'malformed and linked administrator configurations stay untouched'
