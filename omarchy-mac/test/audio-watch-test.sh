#!/bin/bash
set -euo pipefail
source "$(dirname "$0")/base-test.sh"

manifest=$ROOT/audio-watch/Cargo.toml
if grep -A1 -F '[dependencies]' "$manifest" | grep -q =; then
  fail 'audio-watch builds from the standard library alone'
fi
if ! command -v cargo >/dev/null; then
  printf 'ok - audio-watch keeps the rules of the watchdog # SKIP cargo is not installed\n'
  exit 0
fi

# A copy, so that a test leaves no build behind for install to stage.
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
mkdir "$work/audio-watch"
cp -r "$ROOT/install" "$ROOT/bin" "$ROOT/lib" "$ROOT/entrypoints" "$ROOT/vendor" "$ROOT/share" "$ROOT/LICENSE" "$ROOT/version" "$work/"
cp -r "$ROOT/audio-watch/Cargo.toml" "$ROOT/audio-watch/Cargo.lock" "$ROOT/audio-watch/src" "$work/audio-watch/"
cargo test --quiet --locked --manifest-path "$work/audio-watch/Cargo.toml" >"$work/log" 2>&1 || fail 'audio-watch keeps the rules of the watchdog' "$(cat "$work/log")"
pass 'audio-watch keeps the rules of the watchdog'

"$work/install" "$work/without"
[[ ! -e $work/without/usr/lib/omarchy-mac/audio-watch ]] || fail 'install stages no audio-watch that was not built'
cargo build --quiet --release --locked --manifest-path "$work/audio-watch/Cargo.toml"
"$work/install" "$work/with"
[[ -x $work/with/usr/lib/omarchy-mac/audio-watch ]] || fail 'install stages the audio-watch that was built'
pass 'install stages audio-watch only where it was built'
