#!/bin/bash
set -euo pipefail
source "$(dirname "$0")/base-test.sh"

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

stage=$work/stage
"$ROOT/install" "$stage"

conf=$stage/usr/share/wireplumber/wireplumber.conf.d/omarchy-mac-speaker-irq.conf
[[ -f $conf && ! -L $conf ]] || fail 'stages the WirePlumber speaker period-interrupt policy'
[[ $(stat -c %a "$conf" 2>/dev/null || stat -f %Lp "$conf") == "644" ]] ||
  fail 'omarchy-mac-speaker-irq.conf does not have mode 644'

python3 - "$conf" <<'PY'
import re
import sys
from pathlib import Path

conf_path = Path(sys.argv[1])
assert conf_path.name > "99-asahi.conf", (
    f"{conf_path.name} must sort after 99-asahi.conf"
)

text = conf_path.read_text(encoding="utf-8")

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

doc = parse_object(top_level=True)
assert idx == len(tokens), "trailing tokens in SPA-JSON"
rules = doc.get("monitor.alsa.rules")
assert isinstance(rules, list) and len(rules) == 1, f"expected 1 monitor.alsa.rules entry, got {rules!r}"

def eval_rules(rule_list, initial_props):
    props = dict(initial_props)
    for rule in rule_list:
        matched = False
        for clause in rule.get("matches", []):
            ok = True
            for k, pat in clause.items():
                val = props.get(k)
                if val is None:
                    ok = False
                    break
                sval = str(val)
                spat = str(pat)
                if spat.startswith("~"):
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
            props.update(rule.get("actions", {}).get("update-props", {}))
    return props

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
pass 'enables ALSA period interrupts on qualified AppleJ313 speaker and headphone playback PCMs only'
