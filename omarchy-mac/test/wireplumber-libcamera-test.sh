#!/bin/bash
set -euo pipefail
source "$(dirname "$0")/base-test.sh"

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
stage=$work/stage
"$ROOT/install" "$stage"

conf=$stage/usr/share/wireplumber/wireplumber.conf.d/asahi-libcamera.conf
script=$stage/usr/share/wireplumber/scripts/monitors/asahi-libcamera.lua
[[ -f $conf && ! -L $conf ]] || fail 'the libcamera WirePlumber config drop-in is staged'
[[ -f $script && ! -L $script ]] || fail 'the libcamera WirePlumber Lua script is staged'

python3 - "$conf" <<'PY'
import re
import sys
from pathlib import Path

text = Path(sys.argv[1]).read_text(encoding="utf-8")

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
    match = TOKEN_RE.match(text, pos)
    if not match:
        raise AssertionError(f"unexpected SPA-JSON syntax at offset {pos}: {text[pos:pos+30]!r}")
    pos = match.end()
    if match.lastgroup:
        tokens.append((match.lastgroup, match.group(match.lastgroup)))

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
        return ("string", bytes(val[1:-1], "utf-8").decode("unicode_escape"))
    if kind == "bare":
        take("bare")
        return ("bare", val)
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
assert "wireplumber.profiles" not in doc, "must not hard-disable monitor.libcamera in wireplumber.profiles"
rules_kind = doc.get("wireplumber.components.rules")
assert isinstance(rules_kind, list) and len(rules_kind) == 1, f"expected 1 component rule, got {rules_kind!r}"
rule = rules_kind[0]
matches = rule["matches"]
assert len(matches) == 1
assert matches[0]["provides"][1] == "monitor.libcamera"
assert matches[0]["name"][1] == "monitors/libcamera/enumerate-device.lua"
override_name = rule["actions"]["override"]["name"]
# WirePlumber's component-rule loader reads override component names raw without stripping quotes.
assert override_name == ("bare", "monitors/asahi-libcamera.lua"), (
    f"override name must be bare monitors/asahi-libcamera.lua, got {override_name!r}"
)
PY

luac -p "$script"

lua - "$script" "$work" <<'LUA'
local script_path = arg[1]
local work_dir = arg[2]

local spa_calls = {}
local notices = {}
local pushed_events = {}
local cleared_apis = {}
local existing_files = {}
local env_vars = {}
local seat_monitoring = false
local spa_libs_section = { ["api.libcamera.*"] = "libcamera/libspa-libcamera" }
local libcamera_props = { ["some.prop"] = "val" }
local spa_device_broken = false
local current_seat_state = "active"
local seat_state_cb = nil
local created_devices = {}

package.preload["monitor-utils"] = function()
  return {
    clear_cam_data = function(_self, api)
      table.insert(cleared_apis, api)
    end,
  }
end

os.getenv = function(key)
  return env_vars[key]
end

GLib = {
  access = function(path, mode)
    assert(mode == "r", "expected GLib.access mode 'r', got " .. tostring(mode))
    return existing_files[path] == true
  end,
}

Conf = {
  get_section_as_properties = function(section)
    if section == "context.spa-libs" then
      return spa_libs_section
    elseif section == "monitor.libcamera.properties" then
      return libcamera_props
    end
    return {}
  end,
}

Core = {
  test_feature = function(feat)
    if feat == "monitor.camera.seat-monitoring" then
      return seat_monitoring
    end
    return false
  end,
}

Log = {
  open_topic = function(_topic)
    return {
      notice = function(_self, msg) table.insert(notices, msg) end,
      info = function() end,
    }
  end,
}

Feature = {
  SpaDevice = { ENABLED = 1 },
}

EventDispatcher = {
  push_event = function(e)
    table.insert(pushed_events, e)
  end,
}

Plugin = {
  find = function(name)
    if name == "standard-event-source" then
      return {
        call = function(_self, method, ev_type, parent, _arg)
          assert(method == "create-event")
          local ev = { ev_type = ev_type, parent = parent, data = {} }
          function ev:set_data(k, v) self.data[k] = v end
          return ev
        end,
      }
    elseif name == "logind" then
      return {
        connect = function(_self, sig, cb)
          assert(sig == "state-changed")
          seat_state_cb = cb
        end,
        call = function(_self, method)
          assert(method == "get-state")
          return current_seat_state
        end,
      }
    end
    return nil
  end,
}

SpaDevice = function(factory, props)
  table.insert(spa_calls, { factory = factory, props = props })
  if spa_device_broken then
    return nil
  end
  local dev = { activated = false, deactivated = false, callbacks = {} }
  function dev:connect(sig, cb) self.callbacks[sig] = cb end
  function dev:activate(feat)
    assert(feat == Feature.SpaDevice.ENABLED)
    self.activated = true
  end
  function dev:deactivate(feat)
    assert(feat == Feature.SpaDevice.ENABLED)
    self.deactivated = true
  end
  table.insert(created_devices, dev)
  return dev
end

local function reset()
  spa_calls = {}
  notices = {}
  pushed_events = {}
  cleared_apis = {}
  existing_files = {}
  env_vars = {}
  seat_monitoring = false
  spa_libs_section = { ["api.libcamera.*"] = "libcamera/libspa-libcamera" }
  spa_device_broken = false
  current_seat_state = "active"
  seat_state_cb = nil
  created_devices = {}
end

-- 1. Default Apple Silicon without pipewire-libcamera: skips SpaDevice silently.
reset()
assert(loadfile(script_path))()
assert(#spa_calls == 0, "SpaDevice must not be called when libspa-libcamera.so is absent")
assert(#notices == 0, "no missing-plugin notice when pipewire-libcamera is absent")

-- 2. Default path with pipewire-libcamera installed: creates and activates monitor, forwards events.
reset()
existing_files["/usr/lib/spa-0.2/libcamera/libspa-libcamera.so"] = true
assert(loadfile(script_path))()
assert(#spa_calls == 1 and spa_calls[1].factory == "api.libcamera.enum.manager")
assert(spa_calls[1].props == libcamera_props)
assert(#created_devices == 1 and created_devices[1].activated == true)
created_devices[1].callbacks["create-object"]("parent-dev", 7, "type", "api.libcamera.source", { cam = "ext" })
assert(#pushed_events == 1 and pushed_events[1].ev_type == "create-libcamera-device")
assert(pushed_events[1].data["device-sub-id"] == 7 and pushed_events[1].data["factory"] == "api.libcamera.source")

-- 3. Multi-directory SPA_PLUGIN_DIR finds plugin in later directory.
reset()
env_vars["SPA_PLUGIN_DIR"] = work_dir .. "/spa-first:" .. work_dir .. "/spa-second"
existing_files[work_dir .. "/spa-second/libcamera/libspa-libcamera.so"] = true
assert(loadfile(script_path))()
assert(#spa_calls == 1)

-- 4. Custom context.spa-libs exact override and explicit .so / absolute path.
reset()
spa_libs_section = {
  ["api.libcamera.enum.manager"] = "/opt/custom/libspa-custom-cam.so",
  ["api.libcamera.*"] = "libcamera/libspa-libcamera",
}
existing_files["/opt/custom/libspa-custom-cam.so"] = true
assert(loadfile(script_path))()
assert(#spa_calls == 1)

-- PipeWire can still use the wildcard when the exact mapping is missing.
reset()
spa_libs_section["api.libcamera.enum.manager"] = "custom/missing"
existing_files["/usr/lib/spa-0.2/libcamera/libspa-libcamera.so"] = true
assert(loadfile(script_path))()
assert(#spa_calls == 1, "a missing exact mapping must not hide a working wildcard")

-- 5. Seat monitoring activates on active seat and deactivates + clears cam_data on inactive seat.
reset()
seat_monitoring = true
current_seat_state = "inactive"
existing_files["/usr/lib/spa-0.2/libcamera/libspa-libcamera.so"] = true
assert(loadfile(script_path))()
assert(#spa_calls == 0, "inactive seat at startup does not create monitor")
assert(seat_state_cb ~= nil)
seat_state_cb("logind", "active")
assert(#spa_calls == 1 and created_devices[1].activated == true)
seat_state_cb("logind", "inactive")
assert(created_devices[1].deactivated == true)
assert(#cleared_apis == 1 and cleared_apis[1] == "libcamera")

-- 6. Broken installed plugin still emits upstream notice rather than failing silently.
reset()
existing_files["/usr/lib/spa-0.2/libcamera/libspa-libcamera.so"] = true
spa_device_broken = true
assert(loadfile(script_path))()
assert(#spa_calls == 1 and #notices == 1)
assert(notices[1]:find("libcamera SPA plugin is missing or broken", 1, true) ~= nil)
LUA

pass 'WirePlumber skips libcamera probing without pipewire-libcamera and activates cleanly when installed'
