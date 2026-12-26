#!/bin/bash
set -euo pipefail
source "$(dirname "$0")/base-test.sh"

stage=$(mktemp -d)
trap 'rm -rf "$stage"' EXIT
"$ROOT/install" "$stage"

name=90-omarchy-mac-vaapi.conf
vendor="$stage/usr/lib/environment.d/$name"
override="$stage/etc/environment.d/$name"
[[ -f $vendor && $(stat -c '%a' "$vendor") == "644" ]] || fail "$name must ship with mode 0644"
[[ $(grep -Ev '^[[:space:]]*(#|$)' "$vendor") == "GST_VA_ALL_DRIVERS=1" ]] ||
  fail "$name must set only GST_VA_ALL_DRIVERS=1"
pass 'the staged VA drop-in sets only GST_VA_ALL_DRIVERS and leaves driver selection to libva'

rendered=$(systemd-analyze cat-config --root="$stage" environment.d)
grep -qx 'GST_VA_ALL_DRIVERS=1' <<<"$rendered" || fail 'systemd missed the VA default' "$rendered"
pass 'systemd loads the VA default on a fresh install'

mkdir -p "$stage/etc/environment.d"
echo 'INPUT_METHOD=fcitx' >"$stage/etc/environment.d/10-omarchy-fcitx.conf"
rendered=$(systemd-analyze cat-config --root="$stage" environment.d)
[[ $rendered == *'INPUT_METHOD=fcitx'*'GST_VA_ALL_DRIVERS=1'* ]] ||
  fail 'the VA default must load after the input method' "$rendered"
pass 'systemd lists the VA default after 10-omarchy-fcitx.conf'

# GStreamer tests for presence, so an opt-out must leave the variable unset.
echo '# Use the default GStreamer driver filter' >"$override"
rendered=$(systemd-analyze cat-config --root="$stage" environment.d)
[[ $rendered == *"Use the default GStreamer driver filter"* && $rendered != *GST_VA_ALL_DRIVERS* ]] ||
  fail 'same-name override must shadow the VA default' "$rendered"
pass 'a same-name administrator file shadows the vendor drop-in'

ln -sfn /dev/null "$override"
rendered=$(systemd-analyze cat-config --root="$stage" environment.d)
[[ $rendered != *GST_VA_ALL_DRIVERS* ]] || fail 'mask must suppress the VA default' "$rendered"
pass 'a /dev/null mask suppresses the vendor drop-in'
