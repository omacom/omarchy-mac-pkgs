-- Hide the mono DSP microphone from clients while omarchy_asahi_mic is the
-- microphone apps use. export-dsp=1 on metadata omarchy.asahi-mic shows it
-- again, for a silent mapping that must not stay the default input.

log = Log.open_topic ("s-node")

local DSP = "^effect_output%.j%d+-mic$"
local MAPPING = "omarchy_asahi_mic"
local ALLOWED = {
  ["pw-loopback"] = true,
  ["pw-dump"] = true,
  ["pw-cli"] = true,
  ["pw-link"] = true,
}

-- Shown until the mapper publishes export-dsp=0. The flag lives in this
-- process, so a WirePlumber restart must not hide a DSP that is still the
-- default: Pulse would drop that default onto the headset jack.
local export_dsp = true

clients_om = ObjectManager {
  Interest { type = "client" }
}

nodes_om = ObjectManager {
  Interest { type = "node" }
}

local function node_name (node)
  return node.properties ["node.name"]
end

local function is_dsp (node)
  local name = node_name (node)
  return name ~= nil and string.match (name, DSP) ~= nil
end

local function mapping_present ()
  for node in nodes_om:iterate () do
    if node_name (node) == MAPPING then
      return true
    end
  end
  return false
end

local function permitted (client)
  local props = client.properties
  if props ["wireplumber.daemon"] then
    return true
  end
  local app = props ["application.name"]
  if app ~= nil and (string.sub (app, 1, 11) == "WirePlumber" or ALLOWED [app]) then
    return true
  end
  return false
end

local function apply_one (client, node)
  if permitted (client) then
    return
  end
  local id = node ["bound-id"]
  if id == nil then
    return
  end
  local mode = "-"
  if export_dsp or not mapping_present () then
    mode = "rwxm-"
  end
  client:update_permissions { [id] = mode }
end

local function apply_dsp ()
  for node in nodes_om:iterate () do
    if is_dsp (node) then
      for client in clients_om:iterate () do
        apply_one (client, node)
      end
    end
  end
end

nodes_om:connect ("object-added", function (_, node)
  local name = node_name (node)
  if name == MAPPING or is_dsp (node) then
    apply_dsp ()
  end
end)

nodes_om:connect ("object-removed", function (_, node)
  local name = node_name (node)
  if name == nil or name == MAPPING then
    apply_dsp ()
  end
end)

clients_om:connect ("object-added", function (_, client)
  for node in nodes_om:iterate () do
    if is_dsp (node) then
      apply_one (client, node)
    end
  end
end)

metadata = ImplMetadata ("omarchy.asahi-mic")
metadata:activate (Features.ALL, function (m, e)
  if e then
    log:warning ("omarchy.asahi-mic metadata failed: " .. tostring (e))
    return
  end
  m:connect ("changed", function (_, subject, key, type, value)
    if key == "export-dsp" then
      export_dsp = value == "1"
      apply_dsp ()
    end
  end)
end)

clients_om:activate ()
nodes_om:activate ()
