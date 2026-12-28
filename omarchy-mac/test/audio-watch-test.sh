#!/bin/bash
set -euo pipefail
source "$(dirname "$0")/base-test.sh"

manifest=$ROOT/audio-watch/Cargo.toml
if grep -A1 -F '[dependencies]' "$manifest" | grep -q =; then
  fail 'audio-watch builds from the standard library alone'
fi
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
cargo test --quiet --locked --manifest-path "$manifest" --target-dir "$work/target" >"$work/log" 2>&1 || fail 'audio-watch restarts audio only when it has to' "$(cat "$work/log")"
pass 'audio-watch restarts audio only when it has to'
