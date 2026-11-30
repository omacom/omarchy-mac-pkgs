-- SPDX-License-Identifier: MIT
--
-- Promote a Mac's 3.5 mm headphone sink to default.configured.audio.sink when
-- its output route transitions from unavailable ("no") to available ("yes").

cutils = require ("common-utils")
log = Log.open_topic ("s-device")

local last_avail = {}
local pending_switch = {}
local bound_id_by_obj = {}

local function setDefaultSink (source, node_name)
  if not node_name then
    return
  end
  local metadata_om = source:call ("get-object-manager", "metadata")
  local metadata = metadata_om:lookup {
    Constraint { "metadata.name", "=", "default" },
  }
  if not metadata then
    return
  end
  log:info ("promoting newly plugged-in jack sink to default: " .. node_name)
  metadata:set (0, "default.configured.audio.sink", "Spa:String:JSON",
      Json.Object { ["name"] = node_name }:to_string ())
end

local function matchesRouteDevice (node, devices)
  if not devices or #devices == 0 then
    return true
  end
  local cpd = tonumber (node.properties ["card.profile.device"])
  if cpd == nil then
    return false
  end
  return cutils.arrayContains (devices, cpd)
end

local function findDeviceSink (source, bound_id, devices)
  local node_om = source:call ("get-object-manager", "node")
  for node in node_om:iterate {
    Constraint { "media.class", "=", "Audio/Sink", type = "pw-global" },
    Constraint { "device.id", "=", bound_id, type = "pw-global" },
  } do
    if matchesRouteDevice (node, devices) then
      return node.properties ["node.name"]
    end
  end
  return nil
end

local function handleDeviceRoutes (source, device, allow_switch)
  if device.properties ["asahi.jack.autoswitch"] ~= "true" then
    return
  end

  local bound_id = tonumber (device ["bound-id"])
  if not bound_id then
    return
  end
  if device.id ~= nil then
    bound_id_by_obj [device.id] = bound_id
  end

  local prev_map = last_avail [bound_id]
  if not prev_map then
    prev_map = {}
    last_avail [bound_id] = prev_map
  end

  local plugged_devices = nil
  local any_available = false

  for p in device:iterate_params ("EnumRoute") do
    local route = cutils.parseParam (p, "EnumRoute")
    if route and route.direction == "Output" then
      local key = route.name or tostring (route.index)
      local prev = prev_map [key]
      local curr = route.available
      prev_map [key] = curr

      if curr == "yes" then
        any_available = true
        if allow_switch and prev == "no" then
          plugged_devices = route.devices or {}
        end
      end
    end
  end

  if not any_available then
    pending_switch [bound_id] = nil
    return
  end

  if plugged_devices ~= nil then
    local sink_name = findDeviceSink (source, bound_id, plugged_devices)
    if sink_name then
      pending_switch [bound_id] = nil
      setDefaultSink (source, sink_name)
    else
      pending_switch [bound_id] = plugged_devices
    end
  end
end

SimpleEventHook {
  name = "device/asahi-jack-autoswitch-init",
  interests = {
    EventInterest {
      Constraint { "event.type", "=", "device-added" },
    },
  },
  execute = function (event)
    handleDeviceRoutes (event:get_source (), event:get_subject (), false)
  end
}:register ()

SimpleEventHook {
  name = "device/asahi-jack-autoswitch-route",
  interests = {
    EventInterest {
      Constraint { "event.type", "=", "device-params-changed" },
      Constraint { "event.subject.param-id", "=", "EnumRoute" },
    },
  },
  execute = function (event)
    handleDeviceRoutes (event:get_source (), event:get_subject (), true)
  end
}:register ()

SimpleEventHook {
  name = "device/asahi-jack-autoswitch-removed",
  interests = {
    EventInterest {
      Constraint { "event.type", "=", "device-removed" },
    },
  },
  execute = function (event)
    local device = event:get_subject ()
    local obj_id = device.id
    if obj_id == nil then
      return
    end
    local bound_id = bound_id_by_obj [obj_id]
    bound_id_by_obj [obj_id] = nil
    if bound_id then
      last_avail [bound_id] = nil
      pending_switch [bound_id] = nil
    end
  end
}:register ()

SimpleEventHook {
  name = "device/asahi-jack-autoswitch-metadata",
  interests = {
    EventInterest {
      Constraint { "event.type", "=", "metadata-changed" },
      Constraint { "metadata.name", "=", "default" },
      Constraint { "event.subject.key", "=", "default.configured.audio.sink" },
    },
  },
  execute = function (_event)
    -- Disarm any stale pending switch if another sink is selected manually.
    pending_switch = {}
  end
}:register ()

SimpleEventHook {
  name = "device/asahi-jack-autoswitch-sink",
  interests = {
    EventInterest {
      Constraint { "event.type", "=", "session-item-added" },
      Constraint { "event.session-item.interface", "=", "linkable" },
      Constraint { "media.class", "=", "Audio/Sink" },
    },
  },
  execute = function (event)
    local si = event:get_subject ()
    local node = si:get_associated_proxy ("node")
    if not node then
      return
    end
    local bound_id = tonumber (node.properties ["device.id"])
    local devices = bound_id and pending_switch [bound_id]
    if not devices or not matchesRouteDevice (node, devices) then
      return
    end
    pending_switch [bound_id] = nil
    setDefaultSink (event:get_source (), node.properties ["node.name"])
  end
}:register ()
