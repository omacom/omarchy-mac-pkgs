-- SPDX-License-Identifier: MIT
-- Skip the libcamera monitor unless PipeWire's libcamera SPA plugin is installed.

local function hasSpaLibrary (library)
  if not library or library == "" then
    return false
  end
  if not library:match ("%.so$") then
    library = library .. ".so"
  end
  if library:sub (1, 1) == "/" then
    return GLib.access (library, "r")
  end
  local search_path = os.getenv ("SPA_PLUGIN_DIR")
  if not search_path or search_path == "" then
    search_path = "/usr/lib/spa-0.2"
  end
  for directory in search_path:gmatch ("[^:]+") do
    if GLib.access (directory .. "/" .. library, "r") then
      return true
    end
  end
  return false
end

-- PipeWire can match the wildcard before a later exact mapping.
local spa_libs = Conf.get_section_as_properties ("context.spa-libs") or {}
local wildcard = spa_libs ["api.libcamera.*"]
if not wildcard or wildcard == "" then
  wildcard = "libcamera/libspa-libcamera"
end
if not hasSpaLibrary (wildcard) and not hasSpaLibrary (spa_libs ["api.libcamera.enum.manager"]) then
  return
end

-- Adapted from WirePlumber 0.5.21 monitors/libcamera/enumerate-device.lua
-- Copyright © 2023 Collabora Ltd. (Ashok Sidipotu)
mutils = require ("monitor-utils")
log = Log.open_topic ("s-monitors-libcamera")

config = {}
config.seat_monitoring = Core.test_feature ("monitor.camera.seat-monitoring")
config.properties = Conf.get_section_as_properties ("monitor.libcamera.properties")

local source = nil
local logind_plugin = nil
local monitor = nil

local function createCamDevice (parent, id, _type, factory, properties)
  source = source or Plugin.find ("standard-event-source")

  local event = source:call ("create-event", "create-libcamera-device", parent, nil)
  event:set_data ("device-properties", properties)
  event:set_data ("factory", factory)
  event:set_data ("device-sub-id", id)

  EventDispatcher.push_event (event)
end

local function createMonitor ()
  local device = SpaDevice ("api.libcamera.enum.manager", config.properties)
  if device == nil then
    log:notice ("PipeWire's libcamera SPA plugin is missing or broken. " ..
        "Some camera types may not be supported.")
    return nil
  end

  device:connect ("create-object", createCamDevice)
  device:activate (Feature.SpaDevice.ENABLED)
  return device
end

if config.seat_monitoring then
  logind_plugin = Plugin.find ("logind")
end

if logind_plugin then
  local function startStopMonitor (seat_state)
    log:info (logind_plugin, "Seat state changed: " .. seat_state)
    if seat_state == "active" then
      monitor = createMonitor ()
    elseif monitor then
      monitor:deactivate (Feature.SpaDevice.ENABLED)
      monitor = nil
      mutils:clear_cam_data ("libcamera")
    end
  end

  logind_plugin:connect ("state-changed", function (_plugin, state)
    startStopMonitor (state)
  end)
  startStopMonitor (logind_plugin:call ("get-state"))
else
  monitor = createMonitor ()
end
