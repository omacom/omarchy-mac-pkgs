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
    return false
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
      local name = node.properties ["node.name"]
      if name then
        return name
      end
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

  local plugged = nil
  local pending = pending_switch [bound_id]
  local pending_still_available = false

  for p in device:iterate_params ("EnumRoute") do
    local route = cutils.parseParam (p, "EnumRoute")
    if route and route.direction == "Output" then
      local key = route.name or tostring (route.index)
      local prev = prev_map [key]
      local curr = route.available
      prev_map [key] = curr

      if curr == "yes" then
        if pending and key == pending.key then
          pending_still_available = true
        end
        if allow_switch and prev == "no" and route.devices and #route.devices > 0 then
          plugged = { key = key, devices = route.devices }
        end
      end
    end
  end

  if pending and not pending_still_available then
    pending_switch [bound_id] = nil
  end

  if plugged ~= nil then
    local sink_name = findDeviceSink (source, bound_id, plugged.devices)
    if sink_name then
      pending_switch [bound_id] = nil
      setDefaultSink (source, sink_name)
    else
      pending_switch [bound_id] = plugged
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
    local pending = bound_id and pending_switch [bound_id]
    if not pending or not matchesRouteDevice (node, pending.devices) then
      return
    end
    local sink_name = node.properties ["node.name"]
    if not sink_name then
      return
    end
    pending_switch [bound_id] = nil
    setDefaultSink (event:get_source (), sink_name)
  end
}:register ()
