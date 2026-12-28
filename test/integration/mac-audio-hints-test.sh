#!/bin/bash
set -euo pipefail
source "$(dirname -- "${BASH_SOURCE[0]}")/runtime-test.sh"

require_command node

# Check the staged hints through the audio panel's own parser and filter.
stage=$(mktemp -d)
trap 'rm -rf "$stage"' EXIT
"$MAC/install" "$stage" >/dev/null

node - "$OMARCHY_TEST_RUNTIME/shell/Commons/AudioNodesModel.js" "$stage/usr/share/omarchy-platform/audio.json" <<'JS'
const assert = require('node:assert/strict')
const fs = require('node:fs')
const model = require(process.argv[2])
const hints = model.parsePlatformAudio(fs.readFileSync(process.argv[3], 'utf8'))
const devices = ['sgv2.voicing.j714s', 'sgv2.spatial.j714s', 'sgv2.mic.j714s']
const internals = [
  'sgv2.voicing.j714s.out', 'sgv2.spatial.j714s.out', 'sgv2.protect.j714s.out', 'sgv2.mic.j714s.in',
  'sgv2.speaker.j714s', 'sgv2.sense.j714s', 'sgv2.hold.j714s', 'sgv2.mic.raw.j714s'
]
const other = ['alsa_output.usb-headset', 'sgv2.voicing.j714s.out.monitor']
const names = [...devices, ...internals, ...other]
assert.deepEqual(names.filter(name => !model.platformHidesNode(name, hints, names)), [...devices, ...other])
JS
pass "the audio panel hides speakerguardd-v2 internals and keeps its speakers and microphone"
