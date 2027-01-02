#!/bin/bash
set -euo pipefail
source "$(dirname "$0")/base-test.sh"

stage=$(mktemp -d)
trap 'rm -rf "$stage"' EXIT
"$ROOT/install" "$stage"

conf=$stage/usr/share/wireplumber/wireplumber.conf.d/asahi-jack-autoswitch.conf
script=$stage/usr/share/wireplumber/scripts/device/asahi-jack-autoswitch.lua
[[ -f $conf && ! -L $conf ]] || fail 'the jack auto-switch WirePlumber config is staged'
[[ -f $script && ! -L $script ]] || fail 'the jack auto-switch Lua script is staged'
grep -Fq 'custom.asahi-jack-policy = required' "$conf" || fail 'the main profile loads the jack policy'
grep -Fq 'type = virtual, provides = custom.asahi-jack-policy' "$conf" || fail 'the jack policy is a virtual target'
grep -Fq 'wants = [ custom.asahi-jack-autoswitch ]' "$conf" || fail 'the jack policy requests the optional hook'
grep -Fq 'custom.asahi-jack-autoswitch = optional' "$conf" || fail 'the jack auto-switch hook stays optional'
grep -q 'requires = \[ metadata.default \]' "$conf" || fail 'the jack auto-switch component requires metadata.default'

luac -p "$script"

lua - "$script" <<'LUA'
local script_path = arg[1]
local hooks = {}
local metadata_sets = {}
local active_nodes = {}

package.preload["common-utils"] = function()
  return {
    parseParam = function(p, _kind) return p end,
    arrayContains = function(arr, val)
      for _, v in ipairs(arr) do
        if v == val then return true end
      end
      return false
    end,
  }
end

Log = {
  open_topic = function(_topic)
    return { info = function() end, debug = function() end }
  end,
}

Constraint = function(t) return t end
EventInterest = function(t) return t end
Json = {
  Object = function(t)
    return {
      to_string = function()
        return string.format('{"name":"%s"}', t.name)
      end,
    }
  end,
}

SimpleEventHook = function(spec)
  return {
    register = function()
      hooks[spec.name] = spec.execute
    end,
  }
end

local fake_metadata = {
  set = function(_self, subject, key, typ, val)
    table.insert(metadata_sets, { subject = subject, key = key, typ = typ, val = val })
  end,
}

local fake_source = {
  call = function(_self, method, arg1)
    assert(method == "get-object-manager")
    if arg1 == "metadata" then
      return { lookup = function() return fake_metadata end }
    elseif arg1 == "node" then
      return {
        iterate = function(_om, constraints)
          local want_dev = nil
          for _, c in ipairs(constraints) do
            if c[1] == "device.id" then want_dev = tonumber(c[3]) end
          end
          local i = 0
          return function()
            while true do
              i = i + 1
              local n = active_nodes[i]
              if not n then return nil end
              if not want_dev or tonumber(n.properties["device.id"]) == want_dev then
                return n
              end
            end
          end
        end,
      }
    end
  end,
}

local function make_device(obj_id, bound_id, autoswitch, routes)
  return {
    id = obj_id,
    ["bound-id"] = bound_id,
    properties = { ["asahi.jack.autoswitch"] = autoswitch },
    iterate_params = function(_self, _kind)
      local i = 0
      return function()
        i = i + 1
        return routes[i]
      end
    end,
  }
end

local function make_event(subject)
  return {
    get_source = function() return fake_source end,
    get_subject = function() return subject end,
  }
end

local function make_si(bound_id, cpd, node_name)
  return {
    get_associated_proxy = function(_self, kind)
      assert(kind == "node")
      return {
        properties = {
          ["device.id"] = tostring(bound_id),
          ["card.profile.device"] = tostring(cpd),
          ["node.name"] = node_name,
        },
      }
    end,
  }
end

assert(loadfile(script_path))()

local JACK_SINK = "alsa_output.platform-sound-jack.HiFi__Headphones__sink"
local SHARED_JACK_SINK = "alsa_output.platform-sound.HiFi__Headphones__sink"
local SPA_ID_INVALID = 0xffffffff

-- 1. Startup with jack unplugged: no switch.
hooks["device/asahi-jack-autoswitch-init"](make_event(make_device(1, 56, "true", {
  { index = 0, name = "[Out] Headphones", direction = "Output", available = "no", devices = { 0 } },
  { index = 1, name = "[In] Headset", direction = "Input", available = "no", devices = { 1 } },
})))
assert(#metadata_sets == 0)

-- 2. Startup with jack already plugged in: no switch.
hooks["device/asahi-jack-autoswitch-init"](make_event(make_device(2, 57, "true", {
  { index = 0, name = "[Out] Headphones", direction = "Output", available = "yes", devices = { 0 } },
})))
assert(#metadata_sets == 0)

-- 3. Input-only route change does not switch sink.
hooks["device/asahi-jack-autoswitch-route"](make_event(make_device(1, 56, "true", {
  { index = 0, name = "[Out] Headphones", direction = "Output", available = "no", devices = { 0 } },
  { index = 1, name = "[In] Headset", direction = "Input", available = "yes", devices = { 1 } },
})))
assert(#metadata_sets == 0)

-- 4. Plug-in when profile was "off" waits for matching session-item-added.
hooks["device/asahi-jack-autoswitch-route"](make_event(make_device(1, 56, "true", {
  { index = 0, name = "[Out] Headphones", direction = "Output", available = "yes", devices = { 0 } },
  { index = 1, name = "[In] Headset", direction = "Input", available = "no", devices = { 1 } },
})))
hooks["device/asahi-jack-autoswitch-route"](make_event(make_device(1, 56, "true", {
  { index = 0, name = "[Out] Headphones", direction = "Output", available = "yes", devices = { 0 } },
  { index = 1, name = "[In] Headset", direction = "Input", available = "yes", devices = { 1 } },
})))
assert(#metadata_sets == 0)
hooks["device/asahi-jack-autoswitch-sink"](make_event(make_si(56, 0, JACK_SINK)))
assert(#metadata_sets == 1 and metadata_sets[1].val == '{"name":"' .. JACK_SINK .. '"}')

-- 5. Repeated EnumRoute or sink events while plugged in do not re-promote.
hooks["device/asahi-jack-autoswitch-sink"](make_event(make_si(56, 0, JACK_SINK)))
hooks["device/asahi-jack-autoswitch-route"](make_event(make_device(1, 56, "true", {
  { index = 0, name = "[Out] Headphones", direction = "Output", available = "yes", devices = { 0 } },
  { index = 1, name = "[In] Headset", direction = "Input", available = "no", devices = { 1 } },
})))
assert(#metadata_sets == 1)

-- 6. Shared speaker/jack card (M1/M2/M3) promotes only the route's device, not RawSpeakers.
hooks["device/asahi-jack-autoswitch-init"](make_event(make_device(3, 60, "true", {
  { index = 0, name = "[Out] Speaker", direction = "Output", available = "unknown", devices = { 1 } },
  { index = 1, name = "[Out] Headphones", direction = "Output", available = "no", devices = { 0 } },
})))
active_nodes = {
  { properties = { ["device.id"] = "60", ["card.profile.device"] = "1", ["node.name"] = "alsa_output.platform-sound.RawSpeakers" } },
  { properties = { ["device.id"] = "60", ["card.profile.device"] = "0", ["node.name"] = SHARED_JACK_SINK } },
}
hooks["device/asahi-jack-autoswitch-route"](make_event(make_device(3, 60, "true", {
  { index = 0, name = "[Out] Speaker", direction = "Output", available = "unknown", devices = { 1 } },
  { index = 1, name = "[Out] Headphones", direction = "Output", available = "yes", devices = { 0 } },
})))
assert(#metadata_sets == 2 and metadata_sets[2].val == '{"name":"' .. SHARED_JACK_SINK .. '"}')

-- 7. Unplug before session-item-added cancels pending switch.
active_nodes = {}
hooks["device/asahi-jack-autoswitch-route"](make_event(make_device(1, 56, "true", {
  { index = 0, name = "[Out] Headphones", direction = "Output", available = "no", devices = { 0 } },
})))
hooks["device/asahi-jack-autoswitch-route"](make_event(make_device(1, 56, "true", {
  { index = 0, name = "[Out] Headphones", direction = "Output", available = "yes", devices = { 0 } },
})))
hooks["device/asahi-jack-autoswitch-route"](make_event(make_device(1, 56, "true", {
  { index = 0, name = "[Out] Headphones", direction = "Output", available = "no", devices = { 0 } },
})))
hooks["device/asahi-jack-autoswitch-sink"](make_event(make_si(56, 0, JACK_SINK)))
assert(#metadata_sets == 2)

-- 8. External default.configured.audio.sink change disarms stale pending switch.
hooks["device/asahi-jack-autoswitch-route"](make_event(make_device(1, 56, "true", {
  { index = 0, name = "[Out] Headphones", direction = "Output", available = "yes", devices = { 0 } },
})))
hooks["device/asahi-jack-autoswitch-metadata"](make_event(nil))
hooks["device/asahi-jack-autoswitch-sink"](make_event(make_si(56, 0, JACK_SINK)))
assert(#metadata_sets == 2)

-- 9. Device without asahi.jack.autoswitch is ignored.
hooks["device/asahi-jack-autoswitch-init"](make_event(make_device(4, 99, nil, {
  { index = 0, name = "[Out] Headphones", direction = "Output", available = "no", devices = { 0 } },
})))
hooks["device/asahi-jack-autoswitch-route"](make_event(make_device(4, 99, nil, {
  { index = 0, name = "[Out] Headphones", direction = "Output", available = "yes", devices = { 0 } },
})))
hooks["device/asahi-jack-autoswitch-sink"](make_event(make_si(99, 0, "other-sink")))
assert(#metadata_sets == 2)

-- 10. Device removal cleans up via device.id even with SPA_ID_INVALID bound-id.
hooks["device/asahi-jack-autoswitch-route"](make_event(make_device(1, 56, "true", {
  { index = 0, name = "[Out] Headphones", direction = "Output", available = "no", devices = { 0 } },
})))
hooks["device/asahi-jack-autoswitch-route"](make_event(make_device(1, 56, "true", {
  { index = 0, name = "[Out] Headphones", direction = "Output", available = "yes", devices = { 0 } },
})))
hooks["device/asahi-jack-autoswitch-removed"](make_event(make_device(1, SPA_ID_INVALID, "true", {})))
hooks["device/asahi-jack-autoswitch-sink"](make_event(make_si(56, 0, "unrelated-recycled-sink")))
assert(#metadata_sets == 2)
hooks["device/asahi-jack-autoswitch-route"](make_event(make_device(5, 56, "true", {
  { index = 0, name = "[Out] Headphones", direction = "Output", available = "yes", devices = { 0 } },
})))
assert(#metadata_sets == 2)

-- 11. Routes with nil or empty devices never arm or match RawSpeakers on a shared card.
active_nodes = {
  { properties = { ["device.id"] = "61", ["card.profile.device"] = "1", ["node.name"] = "alsa_output.platform-sound.RawSpeakers" } },
}
hooks["device/asahi-jack-autoswitch-init"](make_event(make_device(6, 61, "true", {
  { index = 0, name = "[Out] Speaker", direction = "Output", available = "yes", devices = { 1 } },
  { index = 1, name = "[Out] Headphones", direction = "Output", available = "no", devices = {} },
  { index = 2, name = "[Out] LineOut", direction = "Output", available = "no", devices = nil },
})))
hooks["device/asahi-jack-autoswitch-route"](make_event(make_device(6, 61, "true", {
  { index = 0, name = "[Out] Speaker", direction = "Output", available = "yes", devices = { 1 } },
  { index = 1, name = "[Out] Headphones", direction = "Output", available = "yes", devices = {} },
  { index = 2, name = "[Out] LineOut", direction = "Output", available = "yes", devices = nil },
})))
hooks["device/asahi-jack-autoswitch-sink"](make_event(make_si(61, 1, "alsa_output.platform-sound.RawSpeakers")))
assert(#metadata_sets == 2)

-- 12. Multi-route card cancels pending switch when the pending route unplugs while another output stays "yes".
active_nodes = {}
hooks["device/asahi-jack-autoswitch-init"](make_event(make_device(7, 62, "true", {
  { index = 0, name = "[Out] Speaker", direction = "Output", available = "yes", devices = { 1 } },
  { index = 1, name = "[Out] Headphones", direction = "Output", available = "no", devices = { 0 } },
})))
hooks["device/asahi-jack-autoswitch-route"](make_event(make_device(7, 62, "true", {
  { index = 0, name = "[Out] Speaker", direction = "Output", available = "yes", devices = { 1 } },
  { index = 1, name = "[Out] Headphones", direction = "Output", available = "yes", devices = { 0 } },
})))
hooks["device/asahi-jack-autoswitch-route"](make_event(make_device(7, 62, "true", {
  { index = 0, name = "[Out] Speaker", direction = "Output", available = "yes", devices = { 1 } },
  { index = 1, name = "[Out] Headphones", direction = "Output", available = "no", devices = { 0 } },
})))
hooks["device/asahi-jack-autoswitch-sink"](make_event(make_si(62, 0, SHARED_JACK_SINK)))
assert(#metadata_sets == 2)

-- 13. A nameless matching node does not short-circuit findDeviceSink or disarm pending switch.
active_nodes = {
  { properties = { ["device.id"] = "62", ["card.profile.device"] = "0" } },
  { properties = { ["device.id"] = "62", ["card.profile.device"] = "0", ["node.name"] = SHARED_JACK_SINK } },
}
hooks["device/asahi-jack-autoswitch-route"](make_event(make_device(7, 62, "true", {
  { index = 0, name = "[Out] Speaker", direction = "Output", available = "yes", devices = { 1 } },
  { index = 1, name = "[Out] Headphones", direction = "Output", available = "yes", devices = { 0 } },
})))
assert(#metadata_sets == 3 and metadata_sets[3].val == '{"name":"' .. SHARED_JACK_SINK .. '"}')

active_nodes = {}
hooks["device/asahi-jack-autoswitch-route"](make_event(make_device(7, 62, "true", {
  { index = 0, name = "[Out] Speaker", direction = "Output", available = "yes", devices = { 1 } },
  { index = 1, name = "[Out] Headphones", direction = "Output", available = "no", devices = { 0 } },
})))
hooks["device/asahi-jack-autoswitch-route"](make_event(make_device(7, 62, "true", {
  { index = 0, name = "[Out] Speaker", direction = "Output", available = "yes", devices = { 1 } },
  { index = 1, name = "[Out] Headphones", direction = "Output", available = "yes", devices = { 0 } },
})))
hooks["device/asahi-jack-autoswitch-sink"](make_event(make_si(62, 0, nil)))
assert(#metadata_sets == 3)
hooks["device/asahi-jack-autoswitch-sink"](make_event(make_si(62, 0, SHARED_JACK_SINK)))
assert(#metadata_sets == 4 and metadata_sets[4].val == '{"name":"' .. SHARED_JACK_SINK .. '"}')
LUA

pass 'the jack auto-switch WirePlumber hook promotes newly plugged-in headphone sinks'
