"""WirePlumber conf parsing and rule evaluation shared by the audio tests.

A minimal strict SPA-JSON parser plus a model of how WirePlumber applies
`monitor.alsa.rules`: every rule whose `matches` clause equals (or, with a
leading `~`, regex-searches) the node's properties updates them in order.
"""
import re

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


def parse(text):
    """Parse a WirePlumber conf file into a dict; raises on any stray token."""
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
        nonlocal idx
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
    return doc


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
            props.update(rule.get("actions", {}).get("update-props", {}))
    return props
