#!/bin/bash
set -euo pipefail
source "$(dirname "$0")/base-test.sh"
root=$(mktemp -d)
trap 'rm -rf "$root"' EXIT
"$ROOT/install" "$root"
python3 - "$root" <<'PY'
import json
from pathlib import Path
import subprocess
import sys

root = Path(sys.argv[1])
command = root / 'usr/bin/omarchy-audio-asahi-mic-map'
command.write_text(command.read_text().replace('/proc/device-tree/model', str(root / 'model')))
compatible = root / 'compatible'
compatible.write_bytes(b'apple,j456\0apple,t8103\0apple,arm-platform\0')

# The only commands in PATH are the three read-only queries.
platform = 'omarchy-hw-apple-silicon'
active = 'systemctl --user is-active --quiet pipewire.service'
for name, body in [(platform, 'exit "$APPLE"'), ('systemctl', 'exit "$INACTIVE"'),
                   ('pw-dump', 'printf "%s" "$GRAPH"')]:
    stub = root / name
    stub.write_text('#!/bin/bash\necho "' + name + '" "$@" >> calls\n' + body + '\n')
    stub.chmod(0o755)

def status(graph, *flags, apple=0, inactive=0, code=0):
    calls = root / 'calls'
    calls.write_text('')
    env = dict(PATH=str(root), HOME=str(root), XDG_RUNTIME_DIR=str(root / 'runtime'),
               APPLE=str(apple), INACTIVE=str(inactive), GRAPH=json.dumps(graph))
    result = subprocess.run([command, '--status', *flags], cwd=root, env=env,
                            capture_output=True, text=True, timeout=5)
    assert result.returncode == code, result
    expected = [] if flags else [platform]
    if not flags and not apple and compatible.exists() and b'apple,j456\0' in compatible.read_bytes():
        expected.append(active)
        if not inactive:
            expected.append('pw-dump')
    assert calls.read_text().splitlines() == expected, result
    assert not (root / 'runtime').exists() and not (root / '.local').exists()
    assert 'private' not in result.stdout + result.stderr
    if code:
        assert result.stderr and not result.stdout and 'Traceback' not in result.stderr
    else:
        assert 'No audio' in result.stdout and not result.stderr
    return result.stdout

def source(name, **props):
    return {'type': 'PipeWire:Interface:Node', 'info': {'props': {
        'media.class': 'Audio/Source', 'node.name': name, 'node.description': 'private', **props}}}

raw = {'alsa.id': 'AppleJ456HPAI', 'audio.channels': 3}
for name in ('alsa_input.platform-audio.1.auto.multichannel-input', 'alsa_input.platform-audio.2.auto.multichannel-input'):
    report = status([source(name, **raw)])
    assert 'Raw three-channel array: visible' in report
    assert 'Asahi processed source: not visible' in report and 'Omarchy mapping: not visible' in report
numeric = source('private', **{**raw, 'api.alsa.path': 'hw:0,0'})
assert status([numeric]) == report
# PipeWire's multichannel-input profile omits the default PCM number.
default_pcm = {**raw, 'api.alsa.path': 'hw:2', 'alsa.device': '0'}
assert status([source('alsa_input.platform-audio.2.auto.multichannel-input', **default_pcm)]) == report
renamed = source('alsa_input.platform-sound.RawMics', **{'api.alsa.path': 'hw:AppleJ456Mic,0', 'audio.channels': '3'})
assert 'Raw three-channel array: visible' in status([renamed])
assert 'Raw three-channel array: ambiguous' in status([source('old', **raw), renamed])

dsp = 'effect_output.j456-mic'
mapping = {'omarchy.asahi-mic.owner': 'wireplumber', 'omarchy.asahi-mic.master': dsp, 'omarchy.asahi-mic.generation': '2'}
mapped = source('omarchy_asahi_mic', **mapping)
state = {'type': 'PipeWire:Interface:Metadata', 'props': {'metadata.name': 'default'}, 'metadata': [
    {'subject': 0, 'key': 'omarchy.asahi-mic.dsp', 'value': json.dumps({'name': dsp, 'generation': 2, 'loopback': True})}]}
assert 'Asahi processed source: visible' in status([source(dsp)])
hidden = status([state, mapped])
assert 'Asahi processed source: reported by WirePlumber' in hidden and 'Omarchy mapping: visible' in hidden
stale = source('omarchy_asahi_mic', **{**mapping, 'omarchy.asahi-mic.generation': '1'})
assert 'Omarchy mapping: not visible' in status([state, stale])

other = 'effect_output.j313-mic'
other_state = json.loads(json.dumps(state).replace(dsp, other))
assert 'Omarchy mapping: not visible' in status([other_state, mapped])
assert 'Omarchy mapping: not visible' in status([mapped])
unrelated = [source('imac_microphone'), source(other), source('omarchy_asahi_mic'),
             source('omarchy_asahi_mic', **{**mapping, 'omarchy.asahi-mic.master': other}),
             source('alsa_input.platform-sound.RawMics', **{'audio.channels': 3}),
             source('private', **{'api.alsa.path': 'hw:0,0', 'audio.channels': 3}),
             source('private', **{'api.alsa.path': 'hw:2', 'audio.channels': 3}), other_state]
for override in ({'alsa.id': 'AppleJ457HPAI'}, {'alsa.device': '1'}, {'api.alsa.pcm.id': 'lpai'}):
    unrelated.append(source('private', **{**default_pcm, **override}))
for override in ({'alsa.id': 'AppleJ457HPAI'}, {'audio.channels': 2}, {'media.class': 'Audio/Sink'},
                 {'api.alsa.path': 'hw:AppleJ456Mic,1'}, {'alsa.device': 1}, {'api.alsa.pcm.id': 'lpai'},
                 {'api.alsa.path': 'hw:0,1'}, {'api.alsa.path': 'hw:AppleJ457HPAI,0'}):
    unrelated.append(source('private', **{**raw, **override}))
assert status(unrelated) == status([]) and status([]).count('not visible') == 3
status([], '--watch', code=2)
status([], '--save-state', code=2)
status([], apple=1, code=1)
status([], inactive=1, code=1)
status({'error': 'private'}, code=1)
status([None], code=1)
compatible.write_bytes(b'apple,j457\0apple,t8103\0')
status([], code=1)
compatible.unlink()
status([], code=1)
PY
pass 'J456 microphone status distinguishes raw, processed and mapped sources without changing audio'
