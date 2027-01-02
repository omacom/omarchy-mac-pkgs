#!/bin/bash
set -euo pipefail
source "$(dirname "$0")/base-test.sh"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

stage=$work/stage
"$ROOT/install" "$stage"

conf=$stage/usr/share/wireplumber/wireplumber.conf.d/asahi-audio-no-suspend.conf
[[ -f $conf && ! -L $conf ]] || fail 'stages the WirePlumber audio suspend policy'

irq=$stage/usr/share/wireplumber/wireplumber.conf.d/omarchy-mac-speaker-irq.conf
[[ -f $irq && ! -L $irq ]] || fail 'stages the WirePlumber speaker period-interrupt policy'
[[ $(stat -c %a "$irq" 2>/dev/null || stat -f %Lp "$irq") == "644" ]] ||
  fail 'omarchy-mac-speaker-irq.conf does not have mode 644'

python3 - "$conf" "$irq" <<'PY'
import re
import sys
from pathlib import Path

# Minimal strict SPA-JSON tokenizer and parser for WirePlumber conf files.
TOKEN_RE = re.compile(
    r"""
    \s+
    | \#[^\n]*
    | (?P<lbrace>\{)
    | (?P<rbrace>\})
    | (?P<lbrack>\[)
    | (?P<rbrack>\])
    | (?P<eq>[=:])
    | (?P<comma>,)
    | (?P<string>"(?:\\.|[^"\\])*")
    | (?P<bare>[^\s#\{\}\[\]=:,]+)
    """,
    re.VERBOSE,
)

def peek():
    return tokens[idx] if idx < len(tokens) else (None, None)

def take(expected=None):
    global idx
    kind, val = peek()
    if expected and kind != expected:
        raise AssertionError(f"expected {expected}, got {kind} ({val!r}) at token {idx}")
    idx += 1
    return kind, val

def parse_value():
    kind, val = peek()
    if kind == "lbrace":
        return parse_object()
    if kind == "lbrack":
        return parse_array()
    if kind == "string":
        take("string")
        return bytes(val[1:-1], "utf-8").decode("unicode_escape")
    if kind == "bare":
        take("bare")
        if val == "true":
            return True
        if val == "false":
            return False
        if re.fullmatch(r"-?[0-9]+", val):
            return int(val)
        return val
    raise AssertionError(f"unexpected value token {kind} ({val!r})")

def parse_array():
    take("lbrack")
    items = []
    while True:
        while peek()[0] == "comma":
            take("comma")
        if peek()[0] == "rbrack":
            take("rbrack")
            return items
        items.append(parse_value())

def parse_object(top_level=False):
    if not top_level:
        take("lbrace")
    obj = {}
    while True:
        while peek()[0] == "comma":
            take("comma")
        kind, val = peek()
        if top_level and kind is None:
            return obj
        if not top_level and kind == "rbrace":
            take("rbrace")
            return obj
        if kind == "string":
            take("string")
            key = bytes(val[1:-1], "utf-8").decode("unicode_escape")
        elif kind == "bare":
            take("bare")
            key = val
        else:
            raise AssertionError(f"expected key, got {kind} ({val!r})")
        take("eq")
        obj[key] = parse_value()

def read_rules(path):
    global tokens, idx
    text = path.read_text(encoding="utf-8")
    tokens = []
    pos = 0
    while pos < len(text):
        m = TOKEN_RE.match(text, pos)
        if not m:
            raise AssertionError(f"unexpected SPA-JSON syntax at offset {pos}: {text[pos:pos+30]!r}")
        pos = m.end()
        if m.lastgroup:
            tokens.append((m.lastgroup, m.group(m.lastgroup)))

    idx = 0

    doc = parse_object(top_level=True)
    assert idx == len(tokens), "trailing tokens in SPA-JSON"
    return doc.get("monitor.alsa.rules")

def eval_rules(rule_list, initial_props):
    props = dict(initial_props)
    for rule in rule_list:
        matches = rule.get("matches", [])
        matched = False
        for clause in matches:
            ok = True
            for k, pat in clause.items():
                val = props.get(k)
                if val is None:
                    ok = False
                    break
                sval = str(val)
                spat = str(pat)
                if spat.startswith("~"):
                    # WirePlumber's ~ matcher uses unanchored regex search.
                    if re.search(spat[1:], sval) is None:
                        ok = False
                        break
                elif sval != spat:
                    ok = False
                    break
            if ok:
                matched = True
                break
        if matched:
            upd = rule.get("actions", {}).get("update-props", {})
            props.update(upd)
    return props

rules = read_rules(Path(sys.argv[1]))
assert isinstance(rules, list) and len(rules) >= 2, f"expected >=2 monitor.alsa.rules, got {rules!r}"

# J415 (Mac14,15 / apple,j415) and J604 (Mac16,1 / apple,j604) speaker sinks
# (PCM 1) must restore the 5-second idle suspend timeout.
for path in ("hw:AppleJ415,1", "hw:AppleJ604,1"):
    out = eval_rules(
        rules,
        {
            "api.alsa.path": path,
            "media.class": "Audio/Sink",
            "node.name": "alsa_output.platform-sound.HiFi__Speaker__sink",
        },
    )
    assert out.get("session.suspend-timeout-seconds") == 5, (
        f"{path} expected suspend timeout 5, got {out!r}"
    )

# Exact path match must not match unrelated strings containing hw:AppleJ415,1 or hw:AppleJ604,1.
for bad_path in ("xhw:AppleJ415,1x", "xhw:AppleJ604,1x"):
    out = eval_rules(rules, {"api.alsa.path": bad_path, "media.class": "Audio/Sink"})
    assert out.get("session.suspend-timeout-seconds") != 5, (
        f"substring match {bad_path} must not get timeout 5, got {out!r}"
    )

# Non-verified Apple Silicon speaker and shared-card jack sinks (including J415
# headphones on PCM 0) must keep session.suspend-timeout-seconds = 0.
for path in (
    "hw:AppleJ293,1",
    "hw:AppleJ314,0",
    "hw:AppleJ314,1",
    "hw:AppleJ413,0",
    "hw:AppleJ415,0",
    "hw:AppleJ416,1",
    "hw:AppleJ614,1",
    "hw:AppleJ616,1",
    "hw:AppleJ700,1",
    "hw:AppleJ713,1",
):
    out = eval_rules(rules, {"api.alsa.path": path, "media.class": "Audio/Sink"})
    assert out.get("session.suspend-timeout-seconds") == 0, (
        f"non-J415/J604 {path} expected suspend timeout 0, got {out!r}"
    )

# Separate sound-jack card sinks (M4 MacBooks) stay open with a UCM profile
# (hw:AppleJack,0) and on ACP's fallback profiles (card index paths like hw:2).
for path, name in (
    ("hw:AppleJack,0", "alsa_output.platform-sound-jack.HiFi__Headphones__sink"),
    ("hw:2", "alsa_output.platform-sound-jack.stereo-fallback"),
    ("hw:3", "alsa_output.platform-sound-jack.analog-stereo"),
):
    out = eval_rules(
        rules,
        {"api.alsa.path": path, "media.class": "Audio/Sink", "node.name": name},
    )
    assert out.get("session.suspend-timeout-seconds") == 0, (
        f"sound-jack sink {path} ({name}) expected suspend timeout 0, got {out!r}"
    )

# Capture nodes (exercising the media.class = "Audio/Sink" guard on all rules)
# and unrelated sinks with lookalike names must remain untouched.
for path, mclass, name in (
    ("hw:AppleJ415,1", "Audio/Source", "alsa_input.platform-sound.HiFi__Mic__source"),
    ("hw:AppleJ604,1", "Audio/Source", "alsa_input.platform-sound.HiFi__Mic__source"),
    ("hw:AppleJ416,1", "Audio/Source", "alsa_input.platform-sound.HiFi__Mic__source"),
    ("hw:AppleJ314,0", "Audio/Source", "alsa_input.platform-sound.HiFi__Mic__source"),
    ("hw:AppleJ604,2", "Audio/Source", "alsa_input.platform-sound.HiFi__Mic__source"),
    ("hw:AppleJ604HPAI,0", "Audio/Source", "alsa_input.platform-sound-hpai.HiFi__Mic__source"),
    ("hw:AppleJ416HPAI,0", "Audio/Source", "alsa_input.platform-sound-hpai.HiFi__Mic__source"),
    ("hw:AppleJ713HPAI,0", "Audio/Source", "alsa_input.platform-sound-hpai.HiFi__Mic__source"),
    ("hw:AppleJ604Mic,0", "Audio/Source", "alsa_input.platform-sound-mic.HiFi__Mic__source"),
    ("hw:AppleJ604Mic,0", "Audio/Sink", None),
    ("hw:AppleJ416Mic,0", "Audio/Source", "alsa_input.platform-sound-mic.HiFi__Mic__source"),
    ("hw:AppleJ700Mic,0", "Audio/Source", "alsa_input.platform-sound-mic.HiFi__Mic__source"),
    ("hw:AppleJack,0", "Audio/Source", "alsa_input.platform-sound-jack.HiFi__Headset__source"),
    ("hw:2", "Audio/Source", "alsa_input.platform-sound-jack.mono-fallback"),
    ("hw:AppleJack,1", "Audio/Sink", "alsa_output.platform-sound-jack2.HiFi__Headphones__sink"),
    ("hw:2", "Audio/Sink", "alsa_output.platform-sound-jacket.stereo-fallback"),
    ("hw:1", "Audio/Sink", "my-alsa_output.platform-sound-jack.stereo-fallback"),
    ("hw:2", "Audio/Sink", "alsa_outputXplatform-sound-jackXstereo-fallback"),
    ("hw:PCH,0", "Audio/Sink", "alsa_output.pci-0000_00_1f.3.analog-stereo"),
    ("hw:AppleJack,0", "Audio/Sink", None),
):
    props = {"api.alsa.path": path, "media.class": mclass}
    if name is not None:
        props["node.name"] = name
    out = eval_rules(rules, props)
    assert "session.suspend-timeout-seconds" not in out, (
        f"unrelated node {path} ({mclass}, {name}) should be untouched, got {out!r}"
    )

# Sanity check that rule ordering is actively enforced (reversing would yield 0 on J415/J604).
for path in ("hw:AppleJ415,1", "hw:AppleJ604,1"):
    rev_out = eval_rules(list(reversed(rules)), {"api.alsa.path": path, "media.class": "Audio/Sink"})
    assert rev_out.get("session.suspend-timeout-seconds") == 0, (
        f"reversed rules sanity check failed on {path}: {rev_out!r}"
    )

irq = Path(sys.argv[2])
assert irq.name > "99-asahi.conf", f"{irq.name} must sort after 99-asahi.conf"
rules = read_rules(irq)
assert isinstance(rules, list) and len(rules) == 1, f"expected 1 monitor.alsa.rules entry, got {rules!r}"

# Qualified M1 MacBook Air (AppleJ313) speaker (PCM 1) and headphone (PCM 0) playback.
for path in ("hw:AppleJ313,1", "hw:AppleJ313,0"):
    out = eval_rules(rules, {"api.alsa.path": path, "api.alsa.pcm.stream": "playback"})
    assert out.get("api.alsa.disable-tsched") is True, (
        f"qualified {path} playback expected disable-tsched=True, got {out!r}"
    )

# Capture streams, unqualified Apple boards, separate sound-jack/mic cards, DisplayPort/HDMI,
# and non-Apple/lookalike paths stay untouched.
for props in (
    {"api.alsa.path": "hw:AppleJ313,0", "api.alsa.pcm.stream": "capture"},
    {"api.alsa.path": "hw:AppleJ313,1", "api.alsa.pcm.stream": "capture"},
    {"api.alsa.path": "hw:AppleJ313,1"},
    {"api.alsa.path": "hw:AppleJ313,0"},
    {"api.alsa.path": "hw:AppleJ313Mic,0", "api.alsa.pcm.stream": "capture"},
    {"api.alsa.path": "hw:AppleJ313HPAI,0", "api.alsa.pcm.stream": "capture"},
    {"api.alsa.path": "hw:AppleJ314,1", "api.alsa.pcm.stream": "playback"},
    {"api.alsa.path": "hw:AppleJ415,1", "api.alsa.pcm.stream": "playback"},
    {"api.alsa.path": "hw:AppleJ604,1", "api.alsa.pcm.stream": "playback"},
    {"api.alsa.path": "hw:AppleJ616,1", "api.alsa.pcm.stream": "playback"},
    {"api.alsa.path": "hw:AppleJ616,0", "api.alsa.pcm.stream": "playback"},
    {"api.alsa.path": "hw:AppleJack,0", "api.alsa.pcm.stream": "playback"},
    {"api.alsa.path": "hw:AppleJ700,1", "api.alsa.pcm.stream": "playback"},
    {"api.alsa.path": "hw:AppleJ813,0", "api.alsa.pcm.stream": "playback"},
    {"api.alsa.path": "hw:DisplayPort,0", "api.alsa.pcm.stream": "playback"},
    {"api.alsa.path": "hw:USBC,0", "api.alsa.pcm.stream": "playback"},
    {"api.alsa.path": "hw:PCH,0", "api.alsa.pcm.stream": "playback"},
    {"api.alsa.path": "xhw:AppleJ313,1", "api.alsa.pcm.stream": "playback"},
    {"api.alsa.path": "hw:AppleJ313,10", "api.alsa.pcm.stream": "playback"},
):
    out = eval_rules(rules, props)
    assert "api.alsa.disable-tsched" not in out, (
        f"unrelated, capture, or unqualified node {props!r} must stay untouched, got {out!r}"
    )
PY
pass 'keeps Apple Silicon speaker and sound-jack sinks open while restoring 5s idle suspend on J415 and J604 speakers'
pass 'enables ALSA period interrupts on qualified AppleJ313 speaker and headphone playback PCMs only'
