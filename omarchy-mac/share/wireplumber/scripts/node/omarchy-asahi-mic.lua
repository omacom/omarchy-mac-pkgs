-- SPDX-License-Identifier: MIT
-- Host Apple Silicon's stereo mic loopback in WirePlumber, keeping the mono
-- DSP hidden from clients unless default metadata requests fallback exposure.

cutils = require ("common-utils")
lutils = require ("linking-utils")
log = Log.open_topic ("s-omarchy-mic")

local MAPPING = "omarchy_asahi_mic"
local CAPTURE = "input." .. MAPPING
local OWNER_PROP = "omarchy.asahi-mic.owner"
local MASTER_PROP = "omarchy.asahi-mic.master"
local GEN_PROP = "omarchy.asahi-mic.generation"
local DSP_KEY = "omarchy.asahi-mic.dsp"
local EXPOSE_KEY = "omarchy.asahi-mic.expose"
local DEFAULT_SOURCE_KEY = "default.audio.source"
local UNITY = 1.0
local UNITY_EPS = 1e-6

local clients_om = ObjectManager {
  Interest { type = "client" },
}

-- Current admitted DSP node and all live trusted DSP nodes (by local id)
local dsp = nil
local active_dsps = {}
-- Current loopback LocalModule and its admitted capture stream endpoint
local loopback = nil
local generation = 0
local reload_attempts = 0
local cap = nil -- { id = bound_id, obj = local_id }
-- Extra right-channel link created for legacy capture_AUX0 DSP graphs
local extra_link = nil
local extra_link_key = nil
local extra_link_attempts = 0
local MAX_EXTRA_LINK_ATTEMPTS = 3
-- Whether clients currently have access to the DSP node
local exposed = false
-- Explicit default-permissions from select-access config rules (by client local id)
local client_default_perms = {}
-- Last JSON published to DSP_KEY, to avoid redundant metadata churn
local last_published = nil
-- Nodes waiting for their owner client to appear in clients_om
local waiting_dsp = {}
local waiting_cap = {}
-- Tracked links and ports (by local object id) for state changes and cleanup
local watched_links = {}
local purging = {}
local port_nodes = {}
local link_nodes = {}

local function clientById (id)
  return id and clients_om:lookup {
    Constraint { "bound-id", "=", id, type = "gobject" },
  } or nil
end

local function ownPid ()
  local ok, own = pcall (Core.get_own_bound_id)
  if not ok or type (own) ~= "number" then
    return nil
  end
  local client = clientById (own)
  local props = client and client.properties
  local pid = props and props ["pipewire.sec.pid"]
  return (pid ~= nil and pid ~= "") and pid or nil
end

local function isTrustedClient (client)
  local props = client and client.properties
  if not props then
    return false
  end
  if props ["wireplumber.daemon"] == "true" then
    return true
  end
  local pid = ownPid ()
  return pid ~= nil and props ["pipewire.sec.pid"] == pid
end

-- Whether a node's owner (client.id) is WirePlumber's own process: "trusted",
-- "untrusted", or "unknown" while clients_om has not seen the client yet.
local function ownerStatus (client_id)
  local id = tonumber (client_id)
  if not id then
    return "untrusted"
  end
  local client = clientById (id)
  local props = client and client.properties
  if not props then
    return "unknown"
  end
  if props ["wireplumber.daemon"] == "true" then
    return "trusted"
  end
  local pid = ownPid ()
  if not pid then
    return "unknown"
  end
  return props ["pipewire.sec.pid"] == pid and "trusted" or "untrusted"
end

local function isDspProps (props)
  local name = props and props ["node.name"]
  return type (name) == "string"
      and name:match ("^effect_output%.j%d+%-mic$") ~= nil
      and props ["media.class"] == "Audio/Source"
end

local function isOwnCaptureProps (props)
  return props ~= nil
      and props ["node.name"] == CAPTURE
      and props [OWNER_PROP] == "wireplumber"
      and tonumber (props [GEN_PROP]) == generation
end

local function isTaggedCaptureItem (si)
  local node = si and si:get_associated_proxy ("node")
  local props = node and node.properties
  return props ~= nil and props [OWNER_PROP] == "wireplumber"
      and props ["node.name"] == CAPTURE
end

local function isOwnCaptureItem (si)
  local node = si and si:get_associated_proxy ("node")
  if not node then
    return false
  end
  local props = node.properties
  return cap ~= nil
      and node ["bound-id"] == cap.id
      and isOwnCaptureProps (props)
      and ownerStatus (props ["client.id"]) == "trusted"
end

local function description (props)
  local label = tostring ((props and (props ["media.name"] or props ["node.description"])) or "")
  if label:find ("MacBook", 1, true) then
    return "MacBook Microphone"
  end
  return "Built-in Microphone"
end

local function scheduleRescan (context)
  local source = Plugin.find ("standard-event-source")
  if source then
    source:call ("schedule-rescan", context)
  end
end

local function shouldExpose ()
  if not dsp or not loopback then
    return true
  end
  local md = cutils.get_default_metadata_object ()
  if not md then
    return false
  end
  local v = md:find (0, EXPOSE_KEY)
  return v == "true" or v == "1"
end

local function clientEffectiveAccess (client)
  local props = client and client.properties
  if not props then
    return nil
  end
  local effective = props ["pipewire.access.effective"]
  if effective ~= nil and effective ~= "" then
    return effective
  end
  local access
  if type (cutils.get_client_access) == "function" then
    access = cutils.get_client_access (props)
  else
    access = props ["pipewire.access"]
    local client_access = props ["pipewire.client.access"]
    local is_flatpak = props ["pipewire.sec.flatpak"] == "true" or props ["pipewire.sec.flatpak"] == true
    if is_flatpak then
      client_access = "flatpak"
    end
    if client_access ~= nil and (access == "unrestricted" or access == "default")
        and client_access ~= "unrestricted" then
      access = client_access
    end
  end
  if access == "flatpak" and props ["media.category"] == "Manager" then
    return "flatpak-manager"
  end
  return access
end

local function restorePerm (client, resolved_access)
  local configured = client and client_default_perms [client.id]
  if configured ~= nil then
    return configured
  end
  local access = (resolved_access ~= nil and resolved_access ~= "") and resolved_access
      or clientEffectiveAccess (client)
  if access == "unrestricted" or access == "default" or access == "flatpak-manager" then
    return "all"
  end
  if access == "restricted" or access == "flatpak" then
    return "rx"
  end
  -- Absent, portal, or custom config access: never elevate blindly.
  return nil
end

local function isEntryExposed (entry)
  return exposed and dsp ~= nil and entry == dsp
end

local function findActiveDspById (node_id)
  if not node_id then
    return nil
  end
  for _, entry in pairs (active_dsps) do
    if entry.id == node_id then
      return entry
    end
  end
  return nil
end

local function isHiddenDspId (node_id)
  local entry = findActiveDspById (node_id)
  return entry ~= nil and not isEntryExposed (entry)
end

local function isHiddenDefaultCandidate (props)
  local nid = tonumber (props ["object.id"] or props ["node.id"])
  if nid then
    return isHiddenDspId (nid)
  end
  local name = props ["node.name"]
  if not name then
    return false
  end
  if dsp and exposed and dsp.name == name then
    return false
  end
  for _, entry in pairs (active_dsps) do
    if entry.name == name and not isEntryExposed (entry) then
      return true
    end
  end
  return false
end

local function syncClientEntryPermissions (client, entry, resolved_access, reconcile_select)
  if isTrustedClient (client) then
    if entry.hidden [client.id] or entry.touched [client.id] then
      client:update_permissions { [entry.id] = "all" }
      entry.hidden [client.id] = nil
      entry.touched [client.id] = nil
    end
  elseif not isEntryExposed (entry) then
    client:update_permissions { [entry.id] = "-" }
    entry.hidden [client.id] = true
    entry.touched [client.id] = true
  elseif entry.hidden [client.id] or (reconcile_select and entry.touched [client.id]) then
    local perm = restorePerm (client, resolved_access)
    if perm then
      client:update_permissions { [entry.id] = perm }
      entry.hidden [client.id] = nil
    elseif reconcile_select then
      client:update_permissions { [entry.id] = "-" }
      entry.hidden [client.id] = true
    end
  end
end

local function syncPermissions ()
  if next (active_dsps) == nil then
    return
  end
  for client in clients_om:iterate () do
    for _, entry in pairs (active_dsps) do
      syncClientEntryPermissions (client, entry, nil, false)
    end
  end
end

local function clearExtraLink (reset_attempts)
  if extra_link then
    pcall (function () extra_link:request_destroy () end)
    extra_link = nil
  end
  if reset_attempts then
    extra_link_key = nil
    extra_link_attempts = 0
  end
end

local function unlinkDirect (source_entry, in_id, link)
  if purging [link.id] then
    return
  end
  purging [link.id] = true
  log:info (string.format (
      "removing direct link from %s to node %s while the DSP is hidden",
      source_entry and source_entry.name or "dsp", tostring (in_id)))
  local si_om = cutils.get_object_manager ("session-item")
  local out_si = source_entry and si_om and si_om:lookup {
    type = "SiLinkable",
    Constraint { "node.id", "=", tostring (source_entry.id) },
  }
  local in_si = si_om and si_om:lookup {
    type = "SiLinkable",
    Constraint { "node.id", "=", tostring (in_id) },
  }
  local silink = out_si and in_si and lutils.lookupLink (in_si.id, out_si.id)
  if silink then
    local flags = lutils:get_flags (in_si.id)
    if flags and flags.peer_id == out_si.id then
      flags.peer_id = nil
    end
    silink:remove ()
  else
    link:request_destroy ()
  end
  scheduleRescan ("linking")
end

-- Remove any link out of a hidden DSP into a stream other than our loopback.
local function purgeDirectLinks ()
  if next (active_dsps) == nil then
    return
  end
  local link_om = cutils.get_object_manager ("link")
  if not link_om then
    return
  end
  for l in link_om:iterate () do
    local p = l and l.properties
    local out_id = p and tonumber (p ["link.output.node"])
    local source_entry = findActiveDspById (out_id)
    if source_entry and not isEntryExposed (source_entry) then
      local in_id = tonumber (p ["link.input.node"])
      if not (source_entry == dsp and cap and in_id == cap.id) then
        unlinkDirect (source_entry, in_id, l)
      end
    end
  end
end

local evaluateLinks

local function watchLink (l)
  if watched_links [l.id] then
    return
  end
  watched_links [l.id] = true
  l:connect ("state-changed", function ()
    evaluateLinks ()
  end)
end

local function dspOutputPort ()
  if not dsp then
    return nil, nil
  end
  local port_om = cutils.get_object_manager ("port")
  if not port_om then
    return nil, nil
  end
  local found_id, found_name = nil, nil
  local count = 0
  for port in port_om:iterate () do
    local p = port and port.properties
    if p and tonumber (p ["node.id"]) == dsp.id then
      local port_name = p ["port.name"]
      if port_name == "capture_MONO" or port_name == "capture_AUX0" then
        count = count + 1
        found_id = port ["bound-id"]
        found_name = port_name
      end
    end
  end
  if count ~= 1 then
    return nil, nil
  end
  return found_id, found_name
end

local function captureInputPorts ()
  if not cap then
    return nil
  end
  local port_om = cutils.get_object_manager ("port")
  if not port_om then
    return nil
  end
  local ports = {}
  local counts = {}
  for port in port_om:iterate () do
    local p = port and port.properties
    if p and tonumber (p ["node.id"]) == cap.id then
      local port_name = p ["port.name"]
      if port_name == "input_MONO" or port_name == "input_FL" or port_name == "input_FR" then
        counts [port_name] = (counts [port_name] or 0) + 1
        ports [port_name] = port ["bound-id"]
      end
    end
  end
  if counts ["input_MONO"] == 1 and not counts ["input_FL"] and not counts ["input_FR"] then
    return { mono = ports ["input_MONO"], required = { ports ["input_MONO"] } }
  end
  if not counts ["input_MONO"] and counts ["input_FL"] == 1 and counts ["input_FR"] == 1 then
    return { fl = ports ["input_FL"], fr = ports ["input_FR"],
             required = { ports ["input_FL"], ports ["input_FR"] } }
  end
  return nil
end

local function publishDsp (is_linked)
  local md = cutils.get_default_metadata_object ()
  if not md then
    return
  end
  if not dsp then
    if last_published ~= "" then
      md:set (0, DSP_KEY, nil, nil)
      last_published = ""
    end
    return
  end
  local payload = Json.Object {
    ["name"] = dsp.name,
    ["exposed"] = exposed,
    ["loopback"] = loopback ~= nil,
    ["linked"] = is_linked == true,
    ["generation"] = generation,
  }:to_string ()
  if payload ~= last_published then
    md:set (0, DSP_KEY, "Spa:String:JSON", payload)
    last_published = payload
  end
end

local function isMappingDefault ()
  local md = cutils.get_default_metadata_object ()
  if not md then
    return false
  end
  local raw = md:find (0, DEFAULT_SOURCE_KEY)
  if type (raw) ~= "string" or raw == "" then
    return false
  end
  local ok, parsed = pcall (function ()
    local json = Json.Raw (raw)
    if json and json:is_object () then
      return json:parse ()
    end
    return nil
  end)
  return ok and type (parsed) == "table" and parsed ["name"] == MAPPING
end

local function dspChannelProps (node)
  if not node or type (node.iterate_params) ~= "function" then
    return nil, nil, nil
  end
  local ok, iter = pcall (function () return node:iterate_params ("Props") end)
  if not ok or not iter then
    return nil, nil, nil
  end
  for p in iter do
    local props = cutils.parseParam (p, "Props")
    if props and type (props.channelVolumes) == "table" and #props.channelVolumes > 0 then
      local vols = {}
      for _, v in ipairs (props.channelVolumes) do
        if type (v) ~= "number" or v ~= v or v < 0 then
          return nil, nil, nil
        end
        table.insert (vols, v)
      end
      return vols, props.mute, props.volume
    end
  end
  return nil, nil, nil
end

-- Hold a non-zero, unmuted hidden DSP at unity while omarchy_asahi_mic is the
-- default source, leaving DSP mute and all-zero or muted states untouched.
local function normalizeDspVolume ()
  if not dsp or not dsp.node or not loopback or not dsp.linked
      or isEntryExposed (dsp) or not isMappingDefault () then
    return
  end
  local vols, mute, volume = dspChannelProps (dsp.node)
  if not vols or mute ~= false or (volume ~= nil and volume <= 0) then
    return
  end
  local any_nonzero = false
  local all_unity = true
  for _, v in ipairs (vols) do
    if v > 0 then
      any_nonzero = true
    end
    if math.abs (v - UNITY) > UNITY_EPS then
      all_unity = false
    end
  end
  if not any_nonzero or all_unity then
    return
  end
  local pod = { "Spa:Float" }
  for _ = 1, #vols do
    table.insert (pod, UNITY)
  end
  local ok, err = pcall (function ()
    dsp.node:set_param ("Props", Pod.Object {
      "Spa:Pod:Object:Param:Props", "Props",
      channelVolumes = Pod.Array (pod),
    })
  end)
  if not ok then
    log:warning ("failed to normalize DSP volume for " .. dsp.name .. ": " .. tostring (err))
  end
end

evaluateLinks = function ()
  if not dsp then
    publishDsp (false)
    return
  end
  purgeDirectLinks ()
  if not loopback or not cap then
    dsp.linked = false
    publishDsp (false)
    return
  end
  local out_port, out_name = dspOutputPort ()
  local in_ports = captureInputPorts ()
  if not out_port or not in_ports then
    dsp.linked = false
    publishDsp (false)
    return
  end
  local link_om = cutils.get_object_manager ("link")
  if not link_om then
    dsp.linked = false
    publishDsp (false)
    return
  end
  local ready_in = {}
  local saw_error = false
  for l in link_om:iterate () do
    local p = l and l.properties
    if p and tonumber (p ["link.output.port"]) == out_port and
        tonumber (p ["link.input.node"]) == cap.id then
      watchLink (l)
      local in_port = tonumber (p ["link.input.port"])
      local link_state = l ["state"]
      if link_state == "active" or link_state == "paused" then
        ready_in [in_port] = true
      elseif link_state == "error" then
        saw_error = true
        l:request_destroy ()
      end
    end
  end
  if saw_error then
    clearExtraLink ()
    scheduleRescan ("linking")
  end
  -- When capture negotiates FL/FR ports, WirePlumber links only FL; link FR as
  -- well so both channels carry signal (legacy AUX0 and stereo-negotiated MONO).
  if in_ports.fl and in_ports.fr then
    local key = string.format ("%d:%d:%d:%d", dsp.id, out_port, cap.id, in_ports.fr)
    if ready_in [in_ports.fr] then
      extra_link_attempts = 0
    elseif extra_link_key ~= key then
      clearExtraLink (true)
    end
    if not ready_in [in_ports.fr] and not extra_link and extra_link_attempts < MAX_EXTRA_LINK_ATTEMPTS then
      extra_link_attempts = extra_link_attempts + 1
      extra_link_key = key
      local ok, created_link = pcall (Link, "link-factory", {
        ["link.output.node"] = tostring (dsp.id),
        ["link.output.port"] = tostring (out_port),
        ["link.input.node"] = tostring (cap.id),
        ["link.input.port"] = tostring (in_ports.fr),
        ["object.linger"] = true,
      })
      if ok and created_link then
        extra_link = created_link
        created_link:activate (Feature.Proxy.BOUND, function (obj, err)
          if err then
            log:info ("failed to activate extra right-channel link: " .. tostring (err))
            if extra_link == obj then
              extra_link = nil
            end
            evaluateLinks ()
          end
        end)
      end
    end
  end
  local all_linked = true
  for _, port_id in ipairs (in_ports.required) do
    if not ready_in [port_id] then
      all_linked = false
      break
    end
  end
  dsp.linked = all_linked
  if all_linked then
    reload_attempts = 0
  end
  publishDsp (all_linked)
  if all_linked then
    normalizeDspVolume ()
  end
end

local function unloadLoopback ()
  clearExtraLink (true)
  if dsp then
    dsp.linked = false
  end
  if loopback then
    loopback:unload ()
    loopback = nil
  end
  cap = nil
  waiting_cap = {}
end

local function loadLoopback (entry)
  unloadLoopback ()
  generation = generation + 1
  local generation_text = tostring (generation)
  local dsp_name = entry.name
  local target_obj = (entry.serial ~= nil and entry.serial ~= "") and tostring (entry.serial) or dsp_name
  local desc = entry.desc or "Built-in Microphone"
  local args = Json.Object {
    ["node.description"] = desc,
    ["audio.channels"] = 2,
    ["audio.position"] = Json.Array { "FL", "FR" },
    ["capture.props"] = Json.Object {
      ["node.name"] = CAPTURE,
      ["node.description"] = desc,
      ["media.name"] = desc .. " input",
      ["media.class"] = "Stream/Input/Audio/Internal",
      ["node.passive"] = true,
      ["node.dont-fallback"] = true,
      ["node.dont-move"] = true,
      ["node.linger"] = true,
      ["state.restore-props"] = false,
      ["state.restore-target"] = false,
      ["target.object"] = target_obj,
      [OWNER_PROP] = "wireplumber",
      [MASTER_PROP] = dsp_name,
      [GEN_PROP] = generation_text,
    },
    ["playback.props"] = Json.Object {
      ["node.name"] = MAPPING,
      ["node.description"] = desc,
      ["media.name"] = desc .. " output",
      ["media.class"] = "Audio/Source",
      ["device.icon-name"] = "audio-microphone",
      ["priority.session"] = 2005,
      ["node.virtual"] = true,
      ["state.restore-props"] = false,
      [OWNER_PROP] = "wireplumber",
      [MASTER_PROP] = dsp_name,
      [GEN_PROP] = generation_text,
    },
  }
  local ok, mod = pcall (LocalModule, "libpipewire-module-loopback", args:get_data (), {})
  if ok and mod then
    loopback = mod
    log:info ("loaded stereo loopback for " .. dsp_name .. " (generation " .. generation_text .. ")")
  else
    log:warning ("failed to load stereo loopback for " .. dsp_name .. ": " .. tostring (mod))
    loopback = nil
  end
end

local function updateExpose ()
  local want_expose = shouldExpose ()
  if want_expose ~= exposed then
    exposed = want_expose
    syncPermissions ()
    purgeDirectLinks ()
    scheduleRescan ("default-nodes")
  else
    syncPermissions ()
    purgeDirectLinks ()
  end
  evaluateLinks ()
end

local function activateDsp (entry)
  unloadLoopback ()
  reload_attempts = 0
  dsp = entry
  loadLoopback (dsp)
  exposed = shouldExpose ()
  syncPermissions ()
  purgeDirectLinks ()
  evaluateLinks ()
  scheduleRescan ("default-nodes")
end

local function admitDsp (node)
  local props = node and node.properties
  if not props then
    if node then
      waiting_dsp [node.id] = nil
    end
    return
  end
  local status = ownerStatus (props ["client.id"])
  if status == "unknown" then
    waiting_dsp [node.id] = node
    return
  end
  waiting_dsp [node.id] = nil
  if status ~= "trusted" then
    log:warning (node, "ignoring untrusted DSP microphone candidate " .. tostring (props ["node.name"]))
    return
  end
  local entry = active_dsps [node.id] or {
    id = node ["bound-id"],
    obj = node.id,
    node = node,
    name = props ["node.name"],
    serial = props ["object.serial"],
    desc = description (props),
    linked = false,
    hidden = {},
    touched = {},
  }
  entry.node = node
  if entry.serial == nil then
    entry.serial = props ["object.serial"]
  end
  active_dsps [node.id] = entry
  activateDsp (entry)
end

local function admitCapture (node)
  local props = node and node.properties
  if not props then
    if node then
      waiting_cap [node.id] = nil
    end
    return
  end
  if not isOwnCaptureProps (props) then
    return
  end
  local status = ownerStatus (props ["client.id"])
  if status == "unknown" then
    waiting_cap [node.id] = node
    return
  end
  waiting_cap [node.id] = nil
  if status ~= "trusted" then
    return
  end
  cap = { id = node ["bound-id"], obj = node.id }
  scheduleRescan ("linking")
  evaluateLinks ()
end

local function admitWaiting ()
  local pending_dsp = {}
  for obj, node in pairs (waiting_dsp) do
    table.insert (pending_dsp, { obj = obj, node = node })
  end
  for _, item in ipairs (pending_dsp) do
    if waiting_dsp [item.obj] then
      admitDsp (item.node)
    end
  end
  local pending_cap = {}
  for obj, node in pairs (waiting_cap) do
    table.insert (pending_cap, { obj = obj, node = node })
  end
  for _, item in ipairs (pending_cap) do
    if waiting_cap [item.obj] then
      admitCapture (item.node)
    end
  end
end

clients_om:connect ("object-added", function (_, client)
  if next (active_dsps) ~= nil then
    if isTrustedClient (client) then
      syncPermissions ()
    else
      for _, entry in pairs (active_dsps) do
        if not isEntryExposed (entry) then
          client:update_permissions { [entry.id] = "-" }
          entry.hidden [client.id] = true
          entry.touched [client.id] = true
        end
      end
    end
  end
  admitWaiting ()
end)
clients_om:connect ("object-removed", function (_, client)
  for _, entry in pairs (active_dsps) do
    entry.hidden [client.id] = nil
    entry.touched [client.id] = nil
  end
  client_default_perms [client.id] = nil
end)
clients_om:activate ()

-- Re-enforce DSP hiding or reconcile provisional exposure once select-access
-- resolves effective access or configured default permissions for a client.
SimpleEventHook {
  name = "client/omarchy-asahi-mic-access",
  after = "client/apply-access",
  interests = {
    EventInterest {
      Constraint { "event.type", "=", "select-access" },
    },
  },
  execute = function (event)
    local client = event:get_subject ()
    if not client then
      return
    end
    local default_perms = event:get_data ("default-permissions")
    if default_perms ~= nil then
      client_default_perms [client.id] = default_perms
    end
    if next (active_dsps) ~= nil and not isTrustedClient (client) then
      local effective = event:get_data ("effective-access")
      for _, entry in pairs (active_dsps) do
        syncClientEntryPermissions (client, entry, effective, true)
      end
    end
  end
}:register ()

SimpleEventHook {
  name = "node/omarchy-asahi-mic-node-added",
  interests = {
    EventInterest {
      Constraint { "event.type", "=", "node-added" },
      Constraint { "media.class", "=", "Audio/Source" },
    },
    EventInterest {
      Constraint { "event.type", "=", "node-added" },
      Constraint { OWNER_PROP, "=", "wireplumber" },
    },
  },
  execute = function (event)
    local node = event:get_subject ()
    local props = node and node.properties
    if not props then
      return
    end
    if isDspProps (props) then
      admitDsp (node)
    elseif isOwnCaptureProps (props) then
      admitCapture (node)
    end
  end
}:register ()

SimpleEventHook {
  name = "node/omarchy-asahi-mic-node-removed",
  interests = {
    EventInterest {
      Constraint { "event.type", "=", "node-removed" },
    },
  },
  execute = function (event)
    local obj = event:get_subject ().id
    waiting_dsp [obj] = nil
    waiting_cap [obj] = nil
    active_dsps [obj] = nil
    if dsp and dsp.obj == obj then
      local _, remaining = next (active_dsps)
      if remaining then
        activateDsp (remaining)
      else
        dsp = nil
        reload_attempts = 0
        unloadLoopback ()
        exposed = false
        local md = cutils.get_default_metadata_object ()
        if md then
          md:set (0, EXPOSE_KEY, nil, nil)
        end
        last_published = nil
        publishDsp (false)
        scheduleRescan ("default-nodes")
      end
    elseif cap and cap.obj == obj then
      cap = nil
      clearExtraLink (true)
      if dsp and loopback then
        if reload_attempts < 1 then
          reload_attempts = reload_attempts + 1
          log:warning ("capture stream removed unexpectedly for " .. dsp.name .. "; reloading loopback")
          loadLoopback (dsp)
        else
          log:warning ("capture stream removed again for " .. dsp.name .. "; unloading loopback and exposing DSP")
          unloadLoopback ()
        end
        updateExpose ()
      else
        evaluateLinks ()
      end
    end
  end
}:register ()

SimpleEventHook {
  name = "node/omarchy-asahi-mic-ports",
  interests = {
    EventInterest {
      Constraint { "event.type", "c", "port-added", "port-removed" },
    },
  },
  execute = function (event)
    local port = event:get_subject ()
    local event_props = event:get_properties ()
    local node_id
    if event_props ["event.type"] == "port-removed" then
      node_id = port_nodes [port.id] or tonumber (event_props ["node.id"])
      port_nodes [port.id] = nil
    else
      local p = port and port.properties
      node_id = tonumber ((p and p ["node.id"]) or event_props ["node.id"])
      if node_id then
        port_nodes [port.id] = node_id
      end
    end
    if dsp and (node_id == dsp.id or (cap and node_id == cap.id)) then
      evaluateLinks ()
    end
  end
}:register ()

SimpleEventHook {
  name = "node/omarchy-asahi-mic-links",
  interests = {
    EventInterest {
      Constraint { "event.type", "c", "link-added", "link-removed" },
    },
  },
  execute = function (event)
    local link = event:get_subject ()
    local event_props = event:get_properties ()
    local out_id, in_id
    if event_props ["event.type"] == "link-removed" then
      local record = link_nodes [link.id]
      if record then
        out_id, in_id = record.out_id, record.in_id
      else
        out_id = tonumber (event_props ["link.output.node"])
        in_id = tonumber (event_props ["link.input.node"])
      end
      link_nodes [link.id] = nil
      watched_links [link.id] = nil
      purging [link.id] = nil
      if extra_link and extra_link.id == link.id then
        extra_link = nil
      end
    else
      local p = link and link.properties
      out_id = tonumber ((p and p ["link.output.node"]) or event_props ["link.output.node"])
      in_id = tonumber ((p and p ["link.input.node"]) or event_props ["link.input.node"])
      if out_id or in_id then
        link_nodes [link.id] = { out_id = out_id, in_id = in_id }
      end
    end
    if isHiddenDspId (out_id) then
      purgeDirectLinks ()
    end
    if dsp and (out_id == dsp.id or (cap and in_id == cap.id)) then
      evaluateLinks ()
    end
  end
}:register ()

SimpleEventHook {
  name = "node/omarchy-asahi-mic-props",
  after = "node/store-stream-props",
  interests = {
    EventInterest {
      Constraint { "event.type", "=", "node-params-changed" },
      Constraint { "event.subject.param-id", "=", "Props" },
      Constraint { "media.class", "=", "Audio/Source" },
    },
  },
  execute = function (event)
    local node = event:get_subject ()
    if dsp and node and node.id == dsp.obj then
      normalizeDspVolume ()
    end
  end
}:register ()

SimpleEventHook {
  name = "metadata/omarchy-asahi-mic-metadata",
  interests = {
    EventInterest {
      Constraint { "event.type", "=", "metadata-added" },
      Constraint { "metadata.name", "=", "default" },
    },
    EventInterest {
      Constraint { "event.type", "=", "metadata-changed" },
      Constraint { "metadata.name", "=", "default" },
      Constraint { "event.subject.key", "=", EXPOSE_KEY },
    },
    EventInterest {
      Constraint { "event.type", "=", "metadata-changed" },
      Constraint { "metadata.name", "=", "default" },
      Constraint { "event.subject.key", "=", DEFAULT_SOURCE_KEY },
    },
  },
  execute = function (event)
    local props = event and event:get_properties ()
    if props and props ["event.subject.key"] == DEFAULT_SOURCE_KEY then
      normalizeDspVolume ()
      return
    end
    last_published = nil
    updateExpose ()
  end
}:register ()

-- Never offer a hidden DSP microphone as default audio source.
SimpleEventHook {
  name = "default-nodes/omarchy-skip-hidden-dsp",
  before = { "default-nodes/find-selected-default-node",
             "default-nodes/find-stored-default-node",
             "default-nodes/find-best-default-node" },
  interests = {
    EventInterest {
      Constraint { "event.type", "=", "select-default-node" },
    },
  },
  execute = function (event)
    if event:get_properties () ["default-node.type"] ~= "audio.source"
        or next (active_dsps) == nil then
      return
    end
    local available = event:get_data ("available-nodes")
    available = available and available:parse ()
    if not available then
      return
    end
    local kept = {}
    local skipped = false
    for _, props in ipairs (available) do
      if isHiddenDefaultCandidate (props) then
        skipped = true
      else
        table.insert (kept, Json.Object (props))
      end
    end
    if skipped then
      event:set_data ("available-nodes", Json.Array (kept))
    end
  end
}:register ()

-- While the DSP is hidden, turn away stored or explicit client stream targets
-- pointing at the DSP so streams route through omarchy_asahi_mic instead of
-- bypassing its mute/volume.
SimpleEventHook {
  name = "linking/omarchy-asahi-mic-defined-target",
  after = "linking/find-defined-target",
  before = { "linking/find-audio-group-target",
             "linking/find-filter-target",
             "linking/find-media-role-target",
             "linking/find-media-role-sink-target",
             "linking/find-default-target",
             "linking/find-best-target",
             "linking/get-filter-from-target",
             "linking/prepare-link" },
  interests = {
    EventInterest {
      Constraint { "event.type", "=", "select-target" },
    },
  },
  execute = function (event)
    local _, _, si, _, si_flags, target = lutils:unwrap_select_target_event (event)
    if isOwnCaptureItem (si) then
      if target and (not dsp or tonumber (target.properties ["node.id"]) ~= dsp.id) then
        event:set_data ("target", nil)
        event:stop_processing ()
      end
      return
    end
    if isTaggedCaptureItem (si) then
      -- Not yet admitted (or stale generation): never link elsewhere; wait for
      -- admitCapture() to reschedule linking.
      event:set_data ("target", nil)
      event:stop_processing ()
      return
    end
    local target_id = target and target.properties and tonumber (target.properties ["node.id"])
    if not isHiddenDspId (target_id) then
      return
    end
    si_flags.has_defined_target = false
    si_flags.has_node_defined_target = false
    event:set_data ("target", nil)
  end
}:register ()

SimpleEventHook {
  name = "linking/omarchy-asahi-mic-target",
  after = { "linking/find-defined-target",
            "linking/omarchy-asahi-mic-defined-target",
            "linking/find-audio-group-target",
            "linking/find-filter-target",
            "linking/find-media-role-target",
            "linking/find-media-role-sink-target",
            "linking/find-default-target",
            "linking/find-best-target",
            "linking/get-filter-from-target" },
  before = "linking/prepare-link",
  interests = {
    EventInterest {
      Constraint { "event.type", "=", "select-target" },
    },
  },
  execute = function (event)
    local _, _, si, _, _, target = lutils:unwrap_select_target_event (event)
    if isOwnCaptureItem (si) then
      if target and (not dsp or tonumber (target.properties ["node.id"]) ~= dsp.id) then
        event:set_data ("target", nil)
      end
      return
    end
    if isTaggedCaptureItem (si) then
      event:set_data ("target", nil)
      return
    end
    local target_id = target and target.properties and tonumber (target.properties ["node.id"])
    if not isHiddenDspId (target_id) then
      return
    end
    event:set_data ("target", nil)
  end
}:register ()
