-- Use zero-copy vo=dmabuf-wayland (with native vo=gpu-next fallback in the VO
-- list) for Apple Video Decoder codecs, and switch to vo=gpu-next +
-- hwdec=vaapi-copy for static images, album art, unsupported codecs, hwdec=no,
-- or runtime dmabuf-wayland / hardware-decode failures (preserving the
-- playlist, track selection, and Wayland HDR colorspace hints).
local DSO_VO = "dmabuf-wayland,gpu-next"
local FALLBACK_VO = "gpu-next"
local DSO_HWDEC = "vaapi"
local FALLBACK_HWDEC = "vaapi-copy"

if mp.get_property("vo") ~= DSO_VO then
    return
end

local avd_codecs = { h264 = true, hevc = true, vp9 = true }
local fallback_paths = {}

-- Only manage hwdec when mpv starts with our default hwdec=vaapi; stop
-- managing it if the user overrides hwdec at startup or runtime (e.g. Ctrl+h).
local manage_hwdec = (mp.get_property("hwdec") == DSO_HWDEC)
local last_set_hwdec = manage_hwdec and DSO_HWDEC or nil

-- Session-wide DSO capability memory: if dmabuf-wayland fails before ever
-- succeeding in this mpv session (for example, a compositor that does not
-- advertise YUV dmabuf formats or a host without a working VA-API driver),
-- stay on gpu-next for subsequent playlist entries so each file does not
-- reopen a failing dmabuf-wayland window.
local session_dso_worked = false
local dso_unavailable = false

-- Per-file playback state.
local active_dso_path = nil
local active_playlist_pos = nil
local expected_vid = nil
local saved_vid_opt = nil
local restored_vid = false
local file_is_loaded = false
local dso_confirmed = false

local function set_managed_hwdec(target)
    if not manage_hwdec then
        return
    end
    local current = mp.get_property("hwdec")
    if current ~= last_set_hwdec then
        manage_hwdec = false
        return
    end
    if current ~= target then
        mp.set_property("hwdec", target)
        last_set_hwdec = target
    end
end

local function select_dso_mode()
    set_managed_hwdec(DSO_HWDEC)
    if mp.get_property("vo") ~= DSO_VO then
        mp.msg.info("auto-dso: selecting vo=" .. DSO_VO)
        mp.set_property("vo", DSO_VO)
    end
end

local function select_fallback_mode()
    set_managed_hwdec(FALLBACK_HWDEC)
    if mp.get_property("vo") ~= FALLBACK_VO then
        mp.msg.info("auto-dso: selecting vo=" .. FALLBACK_VO)
        mp.set_property("vo", FALLBACK_VO)
    end
end

local function is_hwdec_active(val)
    return type(val) == "string" and val ~= "" and val ~= "no"
end

local function is_dso_track(track)
    if track == nil or track.type ~= "video" or track.image or track.albumart then
        return false
    end
    local codec = (track.codec or ""):lower()
    return avd_codecs[codec] == true
end

local function resolve_video_track(tracks, vid_opt)
    if vid_opt == "no" or vid_opt == false then
        return nil
    end

    local vid_num = tonumber(vid_opt)
    if vid_num ~= nil then
        for _, track in ipairs(tracks) do
            if track.type == "video" and track.id == vid_num then
                return track
            end
        end
        return nil
    end

    -- vid is "auto" (or unset): use mpv's selected track when already chosen.
    for _, track in ipairs(tracks) do
        if track.type == "video" and track.selected then
            return track
        end
    end

    -- In on_preloaded, mpv has not selected tracks yet (selected == false for
    -- all tracks). Mirror mpv's default selection: prefer non-albumart video
    -- tracks (default flag first, then first non-albumart), falling back to
    -- albumart only when no other video track exists.
    local default_video = nil
    local first_video = nil
    local first_albumart = nil
    for _, track in ipairs(tracks) do
        if track.type == "video" then
            if track.albumart then
                if not first_albumart then
                    first_albumart = track
                end
            else
                if not first_video then
                    first_video = track
                end
                if track.default and not default_video then
                    default_video = track
                end
            end
        end
    end

    return default_video or first_video or first_albumart
end

local function fallback_live(reason, restore_vid, remember_session)
    local path = active_dso_path or mp.get_property("path")
    if path and path ~= "" then
        fallback_paths[path] = true
    end
    if remember_session and not session_dso_worked then
        dso_unavailable = true
    end
    active_dso_path = nil
    dso_confirmed = false
    mp.msg.warn("auto-dso: " .. reason .. "; falling back to vo=" .. FALLBACK_VO)
    select_fallback_mode()
    if restore_vid and expected_vid ~= nil then
        local cur_vid = mp.get_property("vid")
        if cur_vid == "no" or cur_vid == false or cur_vid == nil then
            restored_vid = true
            mp.set_property("vid", tostring(expected_vid))
        end
    end
end

local function choose_vo()
    local path = mp.get_property("path") or ""
    active_dso_path = nil
    active_playlist_pos = mp.get_property_number("playlist-pos")
    expected_vid = nil
    saved_vid_opt = mp.get_property("vid")
    restored_vid = false
    file_is_loaded = false
    dso_confirmed = false

    if dso_unavailable or fallback_paths[path] or mp.get_property("hwdec") == "no" then
        select_fallback_mode()
        return
    end

    local tracks = mp.get_property_native("track-list") or {}
    local track = resolve_video_track(tracks, saved_vid_opt)
    if is_dso_track(track) then
        active_dso_path = path
        expected_vid = track.id
        select_dso_mode()
    else
        select_fallback_mode()
    end
end

local function check_runtime_state()
    if active_dso_path == nil then
        return
    end

    local current_vo = mp.get_property("current-vo")
    local cur_vid = mp.get_property("vid")
    local hwdec_cur = mp.get_property("hwdec-current")
    local vo_configured = mp.get_property_bool("vo-configured", false)
    local video_params = mp.get_property_native("video-params")

    -- Native VO-list fallback (vo=dmabuf-wayland,gpu-next -> gpu-next): only
    -- switch managed hwdec to vaapi-copy once playback is configured and
    -- actually using zero-copy vaapi (avoids a mid-startup decoder reinit race
    -- when mpv already fell back to software decoding).
    if current_vo == FALLBACK_VO then
        if vo_configured then
            if not session_dso_worked then
                dso_unavailable = true
            end
            active_dso_path = nil
            dso_confirmed = false
            if hwdec_cur == DSO_HWDEC then
                set_managed_hwdec(FALLBACK_HWDEC)
            end
        end
        return
    end

    -- Video track was dropped while expecting DSO (e.g. dmabuf-wayland
    -- rejected software frames or failed format/upload negotiation on a file
    -- with audio). Re-enable the video track immediately on vo=gpu-next.
    if (cur_vid == "no" or cur_vid == false) and expected_vid ~= nil and not dso_confirmed then
        if file_is_loaded or (not vo_configured and current_vo ~= nil) then
            fallback_live("video track dropped under dmabuf-wayland", true, true)
            return
        end
    end

    if current_vo == "dmabuf-wayland" then
        -- If the user switched tracks mid-playback to a non-DSO track, move to
        -- vo=gpu-next live via UPDATE_VO without marking DSO unavailable.
        if file_is_loaded and cur_vid ~= nil and cur_vid ~= "no" and cur_vid ~= false then
            local tracks = mp.get_property_native("track-list") or {}
            local track = resolve_video_track(tracks, cur_vid)
            if track ~= nil and not is_dso_track(track) then
                fallback_live("selected track unsupported by dmabuf-wayland", false, false)
                return
            end
        end

        -- Hardware decode failed and fell back to software (hwdec-current is
        -- explicitly "" or "no"), or VO configured with a non-hardware decoder.
        -- When mpv reuses dmabuf-wayland for the next file in a playlist,
        -- vo-configured can already be true at file-loaded while hwdec-current
        -- is still nil until the first decoded frame; wait when hwdec_cur is nil.
        if hwdec_cur == "no" or hwdec_cur == "" then
            fallback_live("hardware decode inactive under dmabuf-wayland", false, true)
            return
        end
        if vo_configured then
            if is_hwdec_active(hwdec_cur) then
                dso_confirmed = true
                session_dso_worked = true
            elseif hwdec_cur ~= nil then
                fallback_live("dmabuf-wayland configured without hardware decode", false, true)
                return
            end
        elseif video_params ~= nil and hwdec_cur ~= nil and not is_hwdec_active(hwdec_cur) then
            fallback_live("software frames under dmabuf-wayland", false, true)
            return
        end
    elseif file_is_loaded and current_vo == nil and expected_vid ~= nil then
        -- Neither dmabuf-wayland nor gpu-next initialized at file-loaded.
        fallback_live("video output failed to initialize", true, true)
    end
end

mp.add_hook("on_preloaded", 50, choose_vo)

mp.register_event("file-loaded", function()
    file_is_loaded = true
    check_runtime_state()
end)

mp.observe_property("current-vo", "string", check_runtime_state)
mp.observe_property("vo-configured", "bool", check_runtime_state)
mp.observe_property("hwdec-current", "string", check_runtime_state)
mp.observe_property("video-params", "native", check_runtime_state)
mp.observe_property("vid", "string", check_runtime_state)

mp.register_event("end-file", function(event)
    local retry_path = active_dso_path
    local retry_pos = active_playlist_pos
    local had_restored_vid = restored_vid
    local orig_vid = saved_vid_opt

    active_dso_path = nil
    active_playlist_pos = nil
    expected_vid = nil
    saved_vid_opt = nil
    restored_vid = false
    file_is_loaded = false
    dso_confirmed = false

    if had_restored_vid and orig_vid ~= nil then
        mp.set_property("vid", orig_vid)
    end

    if event.reason == "error" and retry_path and retry_path ~= "" and not fallback_paths[retry_path] then
        local current_vo = mp.get_property("current-vo")
        local configured_vo = mp.get_property("vo")
        if current_vo == "dmabuf-wayland" or configured_vo == DSO_VO then
            fallback_paths[retry_path] = true
            if not session_dso_worked then
                dso_unavailable = true
            end
            mp.msg.warn("auto-dso: dmabuf-wayland failed; retrying playlist entry once with vo=" .. FALLBACK_VO)
            select_fallback_mode()
            if retry_pos ~= nil and retry_pos >= 0 then
                mp.commandv("playlist-play-index", tostring(retry_pos))
            else
                mp.commandv("loadfile", retry_path, "insert-next-play")
            end
        end
    end
end)
