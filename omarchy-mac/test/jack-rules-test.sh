#!/bin/bash
set -euo pipefail
source "$(dirname "$0")/base-test.sh"
stage=$(mktemp -d); trap 'rm -rf "$stage"' EXIT
"$ROOT/install" "$stage"
rules=$stage/usr/share/wireplumber/wireplumber.conf.d/asahi-audio-no-suspend.conf
[[ -f $rules ]] || fail 'the no-suspend rule ships'

# The headphone jack is device 0 of the speaker card on M1 to M3 (hw:AppleJ314)
# and a card of its own on the M4 MacBooks ("sound-jack"). Its ALSA path is
# hw:AppleJack,0 when a UCM profile names the card, and the card index (hw:2)
# when none does, as on a J614s with a UCM package that has no J614 profile.
python3 - "$rules" <<'PY' || fail 'the outputs that stay open'
import re
import sys
text = re.sub(r'#[^\n]*', '', open(sys.argv[1]).read())
matches = re.search(r'matches = \[(.*?)\]\s*actions = \{\s*update-props = \{\s*session\.suspend-timeout-seconds = 0\s*\}', text, re.S)
objects = [dict(re.findall(r'(\S+) = "([^"]*)"', block)) for block in re.findall(r'\{([^{}]*)\}', matches.group(1))]
# The other rule is the J604 speakers' five-second exception, which leaves the jack alone.
assert text.count('update-props') == 2 and objects and all(objects), text
assert re.findall(r'session\.suspend-timeout-seconds = (\d+)', text) == ['0', '5'], text
def matched(pattern, value):
    # WirePlumber treats "~" as an unanchored regular expression search.
    return re.search(pattern[1:], value) is not None if pattern.startswith('~') else pattern == value
def held(media_class, path, name='alsa_output.platform-sound.HiFi__Speaker__sink'):
    node = {'api.alsa.path': path, 'media.class': media_class, 'node.name': name}
    return any(all(matched(pattern, node.get(key, '')) for key, pattern in match.items()) for match in objects)
# Speakers and the jack on the speaker card stay open.
for path in ('hw:AppleJ293,1', 'hw:AppleJ314,0', 'hw:AppleJ413,0', 'hw:AppleJ616,1', 'hw:AppleJ713,1'):
    assert held('Audio/Sink', path), path
# A jack card's outputs stay open with a UCM profile and on ACP's fallback profiles.
for path, name in (('hw:AppleJack,0', 'alsa_output.platform-sound-jack.HiFi__Headphones__sink'),
                   ('hw:2', 'alsa_output.platform-sound-jack.stereo-fallback'),
                   ('hw:3', 'alsa_output.platform-sound-jack.analog-stereo')):
    assert held('Audio/Sink', path, name), (path, name)
# Capture still suspends, and nothing else is held open, however close its name.
for media_class, path, name in (('Audio/Source', 'hw:AppleJ314,0', 'alsa_input.platform-sound.HiFi__Mic__source'),
                                ('Audio/Source', 'hw:AppleJack,0', 'alsa_input.platform-sound-jack.HiFi__Headset__source'),
                                ('Audio/Source', 'hw:2', 'alsa_input.platform-sound-jack.mono-fallback'),
                                ('Audio/Source', 'hw:AppleJ713HPAI,0', 'alsa_input.platform-sound-hpai.HiFi__Mic__source'),
                                ('Audio/Sink', 'hw:AppleJack,1', 'alsa_output.platform-sound-jack2.HiFi__Headphones__sink'),
                                ('Audio/Sink', 'hw:2', 'alsa_output.platform-sound-jacket.stereo-fallback'),
                                ('Audio/Sink', 'hw:1', 'my-alsa_output.platform-sound-jack.stereo-fallback'),
                                ('Audio/Sink', 'hw:PCH,0', 'alsa_output.pci-0000_00_1f.3.analog-stereo')):
    assert not held(media_class, path, name), (media_class, path, name)
PY
pass 'the headphone jack stays open on the speaker card and on a card of its own, with or without UCM, and capture still suspends'
