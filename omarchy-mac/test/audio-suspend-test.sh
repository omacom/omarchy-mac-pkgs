#!/bin/bash
set -euo pipefail
source "$(dirname "$0")/base-test.sh"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

stage=$work/stage
"$ROOT/install" "$stage"

conf=$stage/usr/share/wireplumber/wireplumber.conf.d/asahi-audio-no-suspend.conf
[[ -f $conf && ! -L $conf ]] || fail 'stages the WirePlumber audio suspend policy'

python3 - "$conf" <<'PY'
import re
import sys
from pathlib import Path

text = Path(sys.argv[1]).read_text(encoding="utf-8")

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
assert isinstance(rules, list) and len(rules) >= 2, f"expected >=2 monitor.alsa.rules, got {rules!r}"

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

# J313 (M1 Air / apple,j313) and J604 (Mac16,1 / apple,j604) speaker sinks
# (PCM 1) must restore the 5-second idle suspend timeout.
for path in ("hw:AppleJ313,1", "hw:AppleJ604,1"):
    out = eval_rules(rules, {"api.alsa.path": path, "media.class": "Audio/Sink"})
    assert out.get("session.suspend-timeout-seconds") == 5, (
        f"{path} expected suspend timeout 5, got {out!r}"
    )

# Exact path match must not match unrelated strings containing exception paths.
for path in ("xhw:AppleJ313,1x", "xhw:AppleJ604,1x"):
    out = eval_rules(rules, {"api.alsa.path": path, "media.class": "Audio/Sink"})
    assert out.get("session.suspend-timeout-seconds") != 5, (
        f"substring match {path} must not get timeout 5, got {out!r}"
    )

# Other Apple Silicon sinks (including J313 headphones on PCM 0) must keep
# session.suspend-timeout-seconds = 0.
for path in (
    "hw:AppleJ293,1",
    "hw:AppleJ313,0",
    "hw:AppleJ314,0",
    "hw:AppleJ314,1",
    "hw:AppleJ416,1",
    "hw:AppleJ614,1",
    "hw:AppleJ616,1",
    "hw:AppleJ700,1",
    "hw:AppleJ713,1",
):
    out = eval_rules(rules, {"api.alsa.path": path, "media.class": "Audio/Sink"})
    assert out.get("session.suspend-timeout-seconds") == 0, (
        f"non-exception {path} expected suspend timeout 0, got {out!r}"
    )

# Capture nodes (including Audio/Source on PCM 1 paths, exercising the
# media.class = "Audio/Sink" guard on both rules) and separate jack cards must
# remain untouched.
for path, mclass in (
    ("hw:AppleJ313,1", "Audio/Source"),
    ("hw:AppleJ604,1", "Audio/Source"),
    ("hw:AppleJ416,1", "Audio/Source"),
    ("hw:AppleJ604,2", "Audio/Source"),
    ("hw:AppleJ604HPAI,0", "Audio/Source"),
    ("hw:AppleJ416HPAI,0", "Audio/Source"),
    ("hw:AppleJack,0", "Audio/Sink"),
):
    out = eval_rules(rules, {"api.alsa.path": path, "media.class": mclass})
    assert "session.suspend-timeout-seconds" not in out, (
        f"unrelated node {path} ({mclass}) should be untouched, got {out!r}"
    )

# Sanity check that rule ordering is actively enforced (reversing would yield 0).
for path in ("hw:AppleJ313,1", "hw:AppleJ604,1"):
    rev_out = eval_rules(list(reversed(rules)), {"api.alsa.path": path, "media.class": "Audio/Sink"})
    assert rev_out.get("session.suspend-timeout-seconds") == 0, (
        f"reversed rules sanity check failed for {path}: {rev_out!r}"
    )
PY
pass 'restores 5-second idle audio suspend on J313 and J604 while keeping 0 on other AppleJ Macs'
