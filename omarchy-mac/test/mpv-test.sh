#!/bin/bash
set -euo pipefail
source "$(dirname "$0")/base-test.sh"
work=$(mktemp -d)
xvfb_pid=""
cleanup() {
  [[ -n $xvfb_pid ]] && kill "$xvfb_pid" 2>/dev/null || true
  rm -rf "$work"
}
trap cleanup EXIT

# pacman's systemd hook runs this after installing or upgrading the package.
tmpfiles() { systemd-tmpfiles --create --root="$1" || fail "systemd-tmpfiles applies the package rules in $1"; }
setting() { sed -n "s/^$2=//p" "$1/etc/mpv/mpv.conf"; }

"$ROOT"/install "$work/fresh"
tmpfiles "$work/fresh"
cmp -s "$work/fresh/etc/mpv/mpv.conf" "$work/fresh/usr/share/omarchy-mac/mpv/mpv.conf" ||
  fail 'a fresh install gets the vendor mpv default'
[[ -f $work/fresh/usr/share/omarchy-mac/mpv/auto-dso.lua && ! -L $work/fresh/usr/share/omarchy-mac/mpv/auto-dso.lua ]] ||
  fail 'stages the auto-dso Lua fallback script'
[[ $(stat -c %a "$work/fresh/usr/share/omarchy-mac/mpv/auto-dso.lua") == "644" ]] ||
  fail 'stages auto-dso.lua with mode 644'
[[ $(setting "$work/fresh" hwdec) == "vaapi" ]] ||
  fail 'mpv uses zero-copy VA-API decoding on AVD' "$(setting "$work/fresh" hwdec)"
[[ $(setting "$work/fresh" hwdec-codecs) == "h264,hevc,vp9" ]] ||
  fail 'mpv asks AVD for H.264, HEVC and VP9' "$(setting "$work/fresh" hwdec-codecs)"
[[ $(setting "$work/fresh" vo) == "dmabuf-wayland,gpu-next" && $(setting "$work/fresh" gpu-api) == "opengl" ]] ||
  fail 'mpv defaults to dmabuf-wayland,gpu-next with OpenGL fallback' "$(setting "$work/fresh" vo)"
[[ $(setting "$work/fresh" target-colorspace-hint) == "yes" && $(setting "$work/fresh" target-colorspace-hint-mode) == "source" ]] ||
  fail 'mpv sends source colorspace hints for Wayland HDR'
[[ $(setting "$work/fresh" gpu-sw) == "yes" ]] ||
  fail 'mpv draws in software on a Mac whose GPU has no driver yet' "$(setting "$work/fresh" gpu-sw)"
[[ $(setting "$work/fresh" scripts-append) == "/usr/share/omarchy-mac/mpv/auto-dso.lua" ]] ||
  fail 'mpv appends the staged auto-dso.lua fallback script' "$(setting "$work/fresh" scripts-append)"
pass 'a fresh install decodes H.264, HEVC and VP9 on AVD in mpv with zero-copy dmabuf-wayland,gpu-next, auto-dso.lua fallback, Wayland colorspace hints and software fallback'

# An upgraded Mac already has /etc/mpv from mpv-mpris.
"$ROOT"/install "$work/upgrade"
mkdir -p "$work/upgrade/etc/mpv/scripts"
ln -s /usr/lib/mpv-mpris/mpris.so "$work/upgrade/etc/mpv/scripts/mpris.so"
tmpfiles "$work/upgrade"
[[ $(setting "$work/upgrade" hwdec) == "vaapi" ]] || fail 'an upgrade adds the mpv default'
[[ -L $work/upgrade/etc/mpv/scripts/mpris.so ]] || fail 'an upgrade leaves mpv scripts alone'
pass 'an upgraded install gets the mpv default beside its scripts'

"$ROOT"/install "$work/admin"
mkdir -p "$work/admin/etc/mpv"
printf 'hwdec=no\nprofile=high-quality\n' >"$work/admin/etc/mpv/mpv.conf"
tmpfiles "$work/admin"
[[ $(<"$work/admin/etc/mpv/mpv.conf") == $'hwdec=no\nprofile=high-quality' ]] ||
  fail 'an administrator mpv.conf stays' "$(<"$work/admin/etc/mpv/mpv.conf")"
printf 'hwdec=no\n' >"$work/fresh/etc/mpv/mpv.conf"
tmpfiles "$work/fresh"
[[ $(setting "$work/fresh" hwdec) == "no" ]] || fail 'a later edit survives the next upgrade'
pass 'an administrator mpv.conf, or a later edit, is never overwritten'

# omarchy-mac 0.2.2 and earlier copied a default without gpu-sw, which tmpfiles
# keeps. omarchy-mac-setup-system replaces that copy only while it is untouched.
mkdir -p "$work/bin"
cat >"$work/bin/omarchy-hw-platform" <<'STUB'
#!/bin/bash
echo "${PLATFORM:-aarch64-apple}"
STUB
stub_apple_predicate "$work/bin"
printf '#!/bin/bash\necho "Broadcom [14e4:4433]"\n' >"$work/bin/lspci"
printf '#!/bin/bash\nexit 0\n' >"$work/bin/systemctl"
chmod +x "$work/bin/"*
export PATH="$work/bin:$PATH"
cat >"$work/released.conf" <<'CONF'
# Omarchy on Apple Silicon: mpv decodes H.264, HEVC and VP9 on the Apple Video
# Decoder and draws with the OpenGL renderer.
#
# vaapi-copy returns each decoded frame to memory, bit for bit what software
# decoding gives. Zero-copy (hwdec=vaapi) turns green through gpu-next, whose
# Vulkan import on Asahi reads the colour plane from the wrong offset, and it
# keeps frames the VA driver invalidates when its decoder closes. OpenGL draws
# the copied frames for about a third of the CPU gpu-next needs here.
#
# systemd-tmpfiles copies this file from /usr/share/omarchy-mac/mpv/mpv.conf when
# /etc/mpv/mpv.conf is missing, and never overwrites it. Your own
# ~/.config/mpv/mpv.conf is read after it and wins: hwdec=no decodes in software,
# vo=gpu-next with gpu-api=auto restores mpv's default renderer.
hwdec=vaapi-copy
hwdec-codecs=h264,hevc,vp9
vo=gpu
gpu-api=opengl
CONF
setup() { "$1/usr/bin/omarchy-mac-setup-system" "$1" >"$work/out" 2>"$work/err" || fail "setup runs in $1" "$(<"$work/err")"; }
released() {
  "$ROOT"/install "$1"
  mkdir -p "$1/etc/mpv/scripts"
  ln -s /usr/lib/mpv-mpris/mpris.so "$1/etc/mpv/scripts/mpris.so"
  install -m644 "$work/released.conf" "$1/etc/mpv/mpv.conf"
}

released "$work/old"
chmod 640 "$work/old/etc/mpv/mpv.conf"
tmpfiles "$work/old"
cmp -s "$work/old/etc/mpv/mpv.conf" "$work/released.conf" || fail 'tmpfiles alone keeps the 0.2.2 copy'
setup "$work/old"
cmp -s "$work/old/etc/mpv/mpv.conf" "$work/old/usr/share/omarchy-mac/mpv/mpv.conf" ||
  fail 'setup replaces an untouched 0.2.2 mpv default'
[[ $(setting "$work/old" gpu-sw) == "yes" ]] || fail 'the replaced default draws in software without a GPU driver'
[[ $(stat -c %a "$work/old/etc/mpv/mpv.conf") == 640 ]] || fail 'the replaced default keeps its mode'
[[ -L $work/old/etc/mpv/scripts/mpris.so ]] || fail 'the replacement leaves mpv scripts alone'
[[ -z $(find "$work/old/etc/mpv" -name '.mpv.conf.*') ]] || fail 'no temporary file is left'
grep -q "Updated $work/old/etc/mpv/mpv.conf" "$work/out" || fail 'the replacement is reported'
cp "$work/old/etc/mpv/mpv.conf" "$work/expected"
setup "$work/old"
cmp -s "$work/old/etc/mpv/mpv.conf" "$work/expected" && ! grep -q 'mpv.conf' "$work/out" ||
  fail 'a second setup run changes and reports nothing' "$(<"$work/out")"
pass 'an untouched 0.2.2 mpv default takes gpu-sw at setup, once'

released "$work/edited"
sed -i 's/^hwdec=vaapi-copy$/hwdec=no/' "$work/edited/etc/mpv/mpv.conf"
cp "$work/edited/etc/mpv/mpv.conf" "$work/expected"
setup "$work/edited"
cmp -s "$work/edited/etc/mpv/mpv.conf" "$work/expected" || fail 'an edited 0.2.2 default stays'
cp "$work/released.conf" "$work/edited/etc/mpv/mpv.conf"
printf '\n' >>"$work/edited/etc/mpv/mpv.conf"
cp "$work/edited/etc/mpv/mpv.conf" "$work/expected"
setup "$work/edited"
cmp -s "$work/edited/etc/mpv/mpv.conf" "$work/expected" || fail 'a 0.2.2 default with one byte added stays'
released "$work/link"
mv "$work/link/etc/mpv/mpv.conf" "$work/link-target"
ln -s "$work/link-target" "$work/link/etc/mpv/mpv.conf"
setup "$work/link"
[[ -L $work/link/etc/mpv/mpv.conf ]] && cmp -s "$work/link-target" "$work/released.conf" ||
  fail 'a link to the 0.2.2 default, and its target, stay'
released "$work/other"
PLATFORM=x86 setup "$work/other"
cmp -s "$work/other/etc/mpv/mpv.conf" "$work/released.conf" || fail 'a machine that is not a Mac is untouched'
rm -r "$work/other/etc/mpv"
setup "$work/other"
[[ ! -e $work/other/etc/mpv ]] || fail 'setup creates no mpv.conf where none exists'
pass 'an edited or linked mpv default, another machine and a missing one are left to tmpfiles and the administrator'

# omarchy-mac 0.2.3-1 (60d03b7), 0.2.3-2..0.2.12 (vo=gpu), and 1a50a22
# (vo=gpu-next) copied earlier defaults; setup and mpv-default-sync replace
# them while untouched and leave edits alone.
for release in 0.2.3-1 0.2.12 1a50a22; do
  fixture="$ROOT/test/mpv-$release.conf"
  released "$work/v$release"
  install -m644 "$fixture" "$work/v$release/etc/mpv/mpv.conf"
  setup "$work/v$release"
  cmp -s "$work/v$release/etc/mpv/mpv.conf" "$work/v$release/usr/share/omarchy-mac/mpv/mpv.conf" ||
    fail "setup replaces an untouched $release mpv default"
  [[ $(setting "$work/v$release" vo) == "dmabuf-wayland,gpu-next" && $(setting "$work/v$release" hwdec) == "vaapi" ]] ||
    fail "the replaced $release default enables dmabuf-wayland,gpu-next and vaapi"
  released "$work/v${release}e"
  install -m644 "$fixture" "$work/v${release}e/etc/mpv/mpv.conf"
  printf 'vo=gpu\n' >>"$work/v${release}e/etc/mpv/mpv.conf"
  cp "$work/v${release}e/etc/mpv/mpv.conf" "$work/expected"
  setup "$work/v${release}e"
  cmp -s "$work/v${release}e/etc/mpv/mpv.conf" "$work/expected" || fail "an edited $release default stays"
done
pass 'untouched 0.2.3-1, 0.2.12 and 1a50a22 mpv defaults take dmabuf-wayland,gpu-next at setup; edited ones stay'

# Pacman hook and direct mpv-default-sync helper: staged properly, gated on
# Apple Silicon, and chroot/unbooted-root safe.
hook="$work/fresh/usr/share/libalpm/hooks/92-omarchy-mac-mpv-default.hook"
helper="$work/fresh/usr/lib/omarchy-mac/mpv-default-sync"
[[ -f $hook && ! -L $hook ]] || fail 'stages the mpv default sync pacman hook'
[[ -x $helper && $(stat -c %a "$helper") == "755" ]] || fail 'stages the mpv default sync helper executable'
grep -Fxq 'Target = omarchy-mac' "$hook" || fail 'hook triggers on omarchy-mac'
grep -Fxq 'When = PostTransaction' "$hook" || fail 'hook runs PostTransaction'
grep -Fq 'systemd-detect-virt --quiet --chroot' "$hook" || fail 'hook skips chroots'
grep -Fq '! systemd-notify --booted' "$hook" || fail 'hook skips unbooted roots'
grep -Fq '/usr/lib/omarchy-mac/mpv-default-sync' "$hook" || fail 'hook invokes mpv-default-sync'
for release in 0.2.12 1a50a22; do
  released "$work/hook-sync-$release"
  install -m644 "$ROOT/test/mpv-$release.conf" "$work/hook-sync-$release/etc/mpv/mpv.conf"
  PLATFORM=x86 "$work/hook-sync-$release/usr/lib/omarchy-mac/mpv-default-sync" "$work/hook-sync-$release"
  cmp -s "$work/hook-sync-$release/etc/mpv/mpv.conf" "$ROOT/test/mpv-$release.conf" ||
    fail "mpv-default-sync does nothing off Apple Silicon for $release"
  "$work/hook-sync-$release/usr/lib/omarchy-mac/mpv-default-sync" "$work/hook-sync-$release" >/dev/null
  cmp -s "$work/hook-sync-$release/etc/mpv/mpv.conf" "$work/hook-sync-$release/usr/share/omarchy-mac/mpv/mpv.conf" ||
    fail "mpv-default-sync replaces an untouched $release mpv default on Apple Silicon"
done
pass 'pacman hook and mpv-default-sync update untouched defaults on Apple Silicon only'

# auto-dso.lua syntax and behavioral checks under a mocked mpv Lua runtime.
script="$work/fresh/usr/share/omarchy-mac/mpv/auto-dso.lua"
luac -p "$script" || fail 'auto-dso.lua compiles cleanly with luac'
lua - "$script" <<'LUA' || fail 'auto-dso.lua switches vo/hwdec cleanly across codecs, track selection, album art, overrides and runtime fallbacks'
local script_path = arg[1]

local function load_script(initial_props)
  local props = {}
  for k, v in pairs(initial_props) do props[k] = v end
  local hooks = {}
  local events = {}
  local observers = {}
  local commands = {}

  _G.mp = {
    msg = { info = function() end, warn = function() end },
    get_property = function(name) return props[name] end,
    get_property_native = function(name) return props[name] end,
    get_property_number = function(name) return tonumber(props[name]) end,
    get_property_bool = function(name, def)
      if props[name] == nil then return def end
      return props[name] == true or props[name] == "yes"
    end,
    set_property = function(name, value)
      props[name] = value
      if observers[name] then
        observers[name](name, value)
      end
    end,
    add_hook = function(name, _, fn) hooks[name] = fn end,
    register_event = function(name, fn) events[name] = fn end,
    observe_property = function(name, _, fn) observers[name] = fn end,
    commandv = function(...) commands[#commands + 1] = { ... } end,
  }

  assert(loadfile(script_path))()
  return props, hooks, events, observers, commands
end

-- Respect explicit user VO overrides at startup (gpu-next, gpu, or bare dmabuf-wayland).
for _, user_vo in ipairs({ "gpu-next", "gpu", "dmabuf-wayland" }) do
  local _, hooks_ov, events_ov, observers_ov = load_script({ vo = user_vo, hwdec = "vaapi" })
  assert(hooks_ov["on_preloaded"] == nil, "explicit vo=" .. user_vo .. " skips hook registration")
  assert(events_ov["end-file"] == nil, "explicit vo=" .. user_vo .. " skips event registration")
  assert(observers_ov["vid"] == nil, "explicit vo=" .. user_vo .. " skips property observation")
end

-- Default dmabuf-wayland,gpu-next behavior with realistic on_preloaded track-list
-- (selected = false for all tracks).
local props, hooks, events, observers, commands = load_script({
  vo = "dmabuf-wayland,gpu-next",
  hwdec = "vaapi",
  vid = "auto",
  ["playlist-pos"] = 0,
})
assert(hooks["on_preloaded"] ~= nil and events["file-loaded"] ~= nil and events["end-file"] ~= nil,
  "registers hook, file-loaded, and end-file handlers")

for _, codec in ipairs({ "h264", "HEVC", "vp9" }) do
  props.path = "/tmp/" .. codec .. ".mp4"
  props.vid = "auto"
  props["track-list"] = { { id = 1, type = "video", selected = false, default = true, codec = codec } }
  hooks["on_preloaded"]()
  assert(props.vo == "dmabuf-wayland,gpu-next" and props.hwdec == "vaapi",
    "selects dmabuf-wayland,gpu-next and vaapi for " .. codec)
end

-- AV1 is deferred until FFmpeg carries mid-stream resolution-change renegotiation.
props.path = "/tmp/av1.mp4"
props.vid = "auto"
props["track-list"] = { { id = 1, type = "video", selected = false, default = true, codec = "av1" } }
hooks["on_preloaded"]()
assert(props.vo == "gpu-next" and props.hwdec == "vaapi-copy",
  "keeps av1 on gpu-next + vaapi-copy")

-- Static image falls back to vo=gpu-next + vaapi-copy, then a subsequent AVD clip restores dmabuf-wayland,gpu-next + vaapi.
props.path = "/tmp/photo.png"
props.vid = "auto"
props["track-list"] = { { id = 1, type = "video", selected = false, image = true, codec = "png" } }
hooks["on_preloaded"]()
assert(props.vo == "gpu-next" and props.hwdec == "vaapi-copy", "selects vo=gpu-next and vaapi-copy for static image")

props.path = "/tmp/next.mkv"
props["track-list"] = {
  { id = 1, type = "video", selected = false, albumart = true, codec = "mjpeg" },
  { id = 2, type = "video", selected = false, codec = "hevc" },
}
hooks["on_preloaded"]()
assert(props.vo == "dmabuf-wayland,gpu-next" and props.hwdec == "vaapi",
  "skips album art and restores dmabuf-wayland,gpu-next + vaapi for hevc")

-- Album-art mutation checks: even when albumart uses an AVD codec (h264), it
-- must NOT select dmabuf-wayland (dropping the albumart check fails both cases).
props.path = "/tmp/song-h264-cover.flac"
props["track-list"] = {
  { id = 1, type = "audio", selected = false, codec = "flac" },
  { id = 1, type = "video", selected = false, albumart = true, codec = "h264" },
}
hooks["on_preloaded"]()
assert(props.vo == "gpu-next" and props.hwdec == "vaapi-copy",
  "selects vo=gpu-next for audio with albumart even when albumart codec is h264")

props.path = "/tmp/cover-plus-mpeg2.mkv"
props["track-list"] = {
  { id = 1, type = "video", selected = false, albumart = true, codec = "h264" },
  { id = 2, type = "video", selected = false, codec = "mpeg2video" },
}
hooks["on_preloaded"]()
assert(props.vo == "gpu-next" and props.hwdec == "vaapi-copy",
  "skips h264 albumart and follows non-albumart mpeg2video track to vo=gpu-next")

-- Explicit --vid=2 track selection when all tracks report selected=false in on_preloaded.
props.path = "/tmp/dual-mpeg2-h264.mkv"
props.vid = "2"
props["track-list"] = {
  { id = 1, type = "video", selected = false, default = true, codec = "mpeg2video" },
  { id = 2, type = "video", selected = false, default = false, codec = "h264" },
}
hooks["on_preloaded"]()
assert(props.vo == "dmabuf-wayland,gpu-next" and props.hwdec == "vaapi",
  "honors --vid=2 selecting h264 track 2 over default mpeg2video track 1")

props.path = "/tmp/dual-h264-mpeg2.mkv"
props.vid = "2"
props["track-list"] = {
  { id = 1, type = "video", selected = false, default = true, codec = "h264" },
  { id = 2, type = "video", selected = false, default = false, codec = "mpeg2video" },
}
hooks["on_preloaded"]()
assert(props.vo == "gpu-next" and props.hwdec == "vaapi-copy",
  "honors --vid=2 selecting mpeg2video track 2 over default h264 track 1")

-- Default flag honored when vid=auto and selected=false.
props.path = "/tmp/default-track2.mkv"
props.vid = "auto"
props["track-list"] = {
  { id = 1, type = "video", selected = false, default = false, codec = "mpeg2video" },
  { id = 2, type = "video", selected = false, default = true, codec = "h264" },
}
hooks["on_preloaded"]()
assert(props.vo == "dmabuf-wayland,gpu-next", "honors default=true video track when vid=auto")

-- Second file in the same window (mpv a.mp4 b.mp4): vo-configured stays true
-- at file-loaded while hwdec-current is still nil until the first decoded frame.
-- Must stay on dmabuf-wayland,gpu-next while nil, confirm on "vaapi", and still
-- fall back if a later file decodes in software ("no") without disabling DSO
-- for a third healthy file.
do
  local p, h, e, o, c = load_script({
    vo = "dmabuf-wayland,gpu-next",
    hwdec = "vaapi",
    vid = "auto",
    ["playlist-pos"] = 0,
  })
  p.path = "/tmp/a.mp4"
  p["current-vo"] = "dmabuf-wayland"
  p["vo-configured"] = false
  p["hwdec-current"] = nil
  p["track-list"] = { { id = 1, type = "video", selected = false, default = true, codec = "h264" } }
  h["on_preloaded"]()
  p.vid = "1"
  e["file-loaded"]()
  p["hwdec-current"] = "vaapi"
  p["vo-configured"] = true
  o["vo-configured"]("vo-configured", true)
  assert(p.vo == "dmabuf-wayland,gpu-next", "file 1 stays on dmabuf-wayland,gpu-next")
  e["end-file"]({ reason = "eof" })

  -- File 2 arrives with vo-configured still true and hwdec-current nil.
  p.path = "/tmp/b.mp4"
  p["playlist-pos"] = 1
  p["vo-configured"] = true
  p["hwdec-current"] = nil
  h["on_preloaded"]()
  assert(p.vo == "dmabuf-wayland,gpu-next", "file 2 selects dmabuf-wayland,gpu-next")
  e["file-loaded"]()
  assert(p.vo == "dmabuf-wayland,gpu-next" and p.hwdec == "vaapi",
    "file 2 keeps dmabuf-wayland,gpu-next when vo-configured=true and hwdec-current=nil")
  p["hwdec-current"] = "vaapi"
  o["hwdec-current"]("hwdec-current", "vaapi")
  assert(p.vo == "dmabuf-wayland,gpu-next", "file 2 confirms vaapi on first decoded frame")
  e["end-file"]({ reason = "eof" })

  -- File 3 decodes in software (e.g. yuv444p): falls back once hwdec-current becomes "no".
  p.path = "/tmp/c-444.mp4"
  p["playlist-pos"] = 2
  p["vo-configured"] = true
  p["hwdec-current"] = nil
  h["on_preloaded"]()
  e["file-loaded"]()
  assert(p.vo == "dmabuf-wayland,gpu-next", "waits while hwdec-current is nil")
  p["hwdec-current"] = "no"
  o["hwdec-current"]("hwdec-current", "no")
  assert(p.vo == "gpu-next" and p.hwdec == "vaapi-copy",
    "software file 3 falls back to gpu-next + vaapi-copy once hwdec-current reports no")
  e["end-file"]({ reason = "eof" })

  -- File 4 still gets dmabuf-wayland,gpu-next because DSO already succeeded earlier in this session.
  p.path = "/tmp/d.mp4"
  p["playlist-pos"] = 3
  h["on_preloaded"]()
  assert(p.vo == "dmabuf-wayland,gpu-next" and p.hwdec == "vaapi",
    "file 4 restores dmabuf-wayland,gpu-next after per-file fallback in a DSO-capable session")
  assert(#c == 0, "multi-file playlist stays in-place with zero reload commands")
end

-- Runtime fallback on a file WITH audio where dmabuf-wayland drops video (vid -> no)
-- and audio would otherwise play to EOF: switches to vo=gpu-next + vaapi-copy in place,
-- restores vid=1 without touching the playlist, restores vid=auto on end-file, and
-- remembers session refusal so file 2 stays on gpu-next without reopening dmabuf-wayland.
do
  local p, h, e, _, c = load_script({
    vo = "dmabuf-wayland,gpu-next",
    hwdec = "vaapi",
    vid = "auto",
    ["playlist-pos"] = 0,
  })
  p.path = "/tmp/with-audio-drop.mp4"
  p["current-vo"] = "dmabuf-wayland"
  p["vo-configured"] = false
  p["hwdec-current"] = nil
  p["track-list"] = {
    { id = 1, type = "video", selected = false, default = true, codec = "h264" },
    { id = 1, type = "audio", selected = false, default = true, codec = "aac" },
  }
  h["on_preloaded"]()
  assert(p.vo == "dmabuf-wayland,gpu-next", "initially attempts dmabuf-wayland,gpu-next")
  p.vid = "no"
  e["file-loaded"]()
  assert(p.vo == "gpu-next" and p.hwdec == "vaapi-copy",
    "falls back live to vo=gpu-next + vaapi-copy when video track drops with audio")
  assert(p.vid == "1", "restores dropped video track vid=1 for vo=gpu-next")
  assert(#c == 0, "does not reload or touch playlist when recovering dropped video live")
  e["end-file"]({ reason = "eof" })
  assert(p.vid == "auto", "restores original vid=auto at end-file after vid recovery")

  -- Second file in the same session remembers the refusal and stays on gpu-next.
  p.path = "/tmp/second-after-refusal.mp4"
  p["playlist-pos"] = 1
  h["on_preloaded"]()
  assert(p.vo == "gpu-next" and p.hwdec == "vaapi-copy",
    "second file keeps vo=gpu-next after initial session-wide dmabuf-wayland refusal")
end

-- Runtime fallback when dmabuf-wayland falls back to software decoding (hwdec-current == "no").
do
  local p, h, e, o, c = load_script({
    vo = "dmabuf-wayland,gpu-next",
    hwdec = "vaapi",
    vid = "auto",
    ["playlist-pos"] = 0,
  })
  p.path = "/tmp/sw-fallback.mp4"
  p["current-vo"] = "dmabuf-wayland"
  p["vo-configured"] = false
  p["hwdec-current"] = nil
  p["track-list"] = { { id = 1, type = "video", selected = false, default = true, codec = "h264" } }
  h["on_preloaded"]()
  assert(p.vo == "dmabuf-wayland,gpu-next", "initially selects dmabuf-wayland,gpu-next")
  p.vid = "1"
  e["file-loaded"]()
  p["hwdec-current"] = "no"
  o["hwdec-current"]("hwdec-current", "no")
  assert(p.vo == "gpu-next" and p.hwdec == "vaapi-copy",
    "falls back live to vo=gpu-next + vaapi-copy when hwdec-current reports software decoding")
  assert(#c == 0, "live hwdec-current fallback touches no playlist commands")
  e["end-file"]({ reason = "eof" })
end

-- Healthy dmabuf-wayland playback stays on dmabuf-wayland and does not fight manual vid=no,
-- but switches to vo=gpu-next if user switches to an unsupported track mid-playback
-- (without marking DSO unavailable for subsequent files).
do
  local p, h, e, o = load_script({
    vo = "dmabuf-wayland,gpu-next",
    hwdec = "vaapi",
    vid = "auto",
    ["playlist-pos"] = 0,
  })
  p.path = "/tmp/healthy.mkv"
  p["current-vo"] = "dmabuf-wayland"
  p["vo-configured"] = false
  p["hwdec-current"] = nil
  p["track-list"] = {
    { id = 1, type = "video", selected = false, default = true, codec = "h264" },
    { id = 2, type = "video", selected = false, default = false, codec = "mpeg2video" },
  }
  h["on_preloaded"]()
  p.vid = "1"
  e["file-loaded"]()
  p["hwdec-current"] = "vaapi"
  p["vo-configured"] = true
  o["vo-configured"]("vo-configured", true)
  assert(p.vo == "dmabuf-wayland,gpu-next", "stays on dmabuf-wayland,gpu-next when vaapi is active")
  p.vid = "no"
  o["vid"]("vid", "no")
  assert(p.vid == "no" and p.vo == "dmabuf-wayland,gpu-next",
    "does not fight user disabling video once DSO is confirmed")
  p.vid = "2"
  o["vid"]("vid", "2")
  assert(p.vo == "gpu-next" and p.hwdec == "vaapi-copy",
    "switches live to vo=gpu-next when user switches to unsupported track 2")
  e["end-file"]({ reason = "eof" })
end

-- Native VO-list fallback (current-vo == gpu-next) switches managed hwdec to vaapi-copy
-- once vo-configured is true and hwdec-current is vaapi.
do
  local p, h, e, o = load_script({
    vo = "dmabuf-wayland,gpu-next",
    hwdec = "vaapi",
    vid = "auto",
    ["playlist-pos"] = 0,
  })
  p.path = "/tmp/native-gpu-next.mp4"
  p["current-vo"] = "gpu-next"
  p["vo-configured"] = false
  p["hwdec-current"] = "vaapi"
  p["track-list"] = { { id = 1, type = "video", selected = false, default = true, codec = "h264" } }
  h["on_preloaded"]()
  assert(p.vo == "dmabuf-wayland,gpu-next" and p.hwdec == "vaapi", "preloads with vaapi")
  e["file-loaded"]()
  assert(p.hwdec == "vaapi", "waits for vo-configured before switching hwdec on native gpu-next fallback")
  p["vo-configured"] = true
  o["vo-configured"]("vo-configured", true)
  assert(p.hwdec == "vaapi-copy", "switches managed hwdec to vaapi-copy once vo=gpu-next is configured with vaapi")
  e["end-file"]({ reason = "eof" })
end

-- Last-resort end-file reason=error retries via playlist-play-index (preserving playlist), once only.
do
  local p, h, e, _, c = load_script({
    vo = "dmabuf-wayland,gpu-next",
    hwdec = "vaapi",
    vid = "auto",
    ["playlist-pos"] = 2,
  })
  p.path = "/tmp/broken-silent.mp4"
  p["current-vo"] = "dmabuf-wayland"
  p["vo-configured"] = false
  p["hwdec-current"] = nil
  p["track-list"] = { { id = 1, type = "video", selected = false, default = true, codec = "h264" } }
  h["on_preloaded"]()
  e["end-file"]({ reason = "error" })
  assert(p.vo == "gpu-next" and p.hwdec == "vaapi-copy", "switches to vo=gpu-next + vaapi-copy on end-file error")
  assert(#c == 1 and c[1][1] == "playlist-play-index" and c[1][2] == "2",
    "replays failing playlist entry in place without replacing the playlist")
  h["on_preloaded"]()
  assert(p.vo == "gpu-next", "keeps vo=gpu-next for remembered failing path")
  e["end-file"]({ reason = "error" })
  assert(#c == 1, "does not retry a second time")
end

-- hwdec=no at startup opts out of dmabuf-wayland and is never overwritten.
local props_sw, hooks_sw = load_script({ vo = "dmabuf-wayland,gpu-next", hwdec = "no", vid = "auto", ["playlist-pos"] = 0 })
props_sw.path = "/tmp/sw.mp4"
props_sw["track-list"] = { { id = 1, type = "video", selected = false, default = true, codec = "h264" } }
hooks_sw["on_preloaded"]()
assert(props_sw.vo == "gpu-next" and props_sw.hwdec == "no", "selects vo=gpu-next and preserves hwdec=no")
LUA
pass 'auto-dso.lua selects dmabuf-wayland,gpu-next for AVD codecs and falls back cleanly without breaking track selection or playlists'

# Real headless mpv integration test (when mpv and ffmpeg are available):
# unset WAYLAND_DISPLAY and use --ao=null so dmabuf-wayland cannot start and
# playback must reach vo=gpu with video active and preserve multi-file playlists
# and --vid=2 track selection.
if command -v mpv >/dev/null 2>&1 && command -v ffmpeg >/dev/null 2>&1; then
  real_display="${DISPLAY:-}"
  if [[ -z $real_display ]] && command -v Xvfb >/dev/null 2>&1; then
    for disp_num in 97 98 99 101 102; do
      if [[ ! -e /tmp/.X${disp_num}-lock ]]; then
        Xvfb ":${disp_num}" -screen 0 320x240x24 >/dev/null 2>&1 &
        xvfb_pid=$!
        sleep 0.3
        if kill -0 "$xvfb_pid" 2>/dev/null; then
          real_display=":${disp_num}"
          break
        fi
        xvfb_pid=""
      fi
    done
  fi

  if [[ -n $real_display ]]; then
    ffmpeg -v error -f lavfi -i color=c=red:s=64x64:d=0.3:r=10 -c:v libx264 -pix_fmt yuv420p "$work/v.mp4"
    ffmpeg -v error -f lavfi -i color=c=blue:s=64x64:d=0.3:r=10 -f lavfi -i anullsrc=r=44100:cl=mono -t 0.3 \
      -c:v libx264 -pix_fmt yuv420p -c:a aac "$work/av1.mp4"
    ffmpeg -v error -f lavfi -i color=c=green:s=64x64:d=0.3:r=10 -f lavfi -i anullsrc=r=44100:cl=mono -t 0.3 \
      -c:v libx264 -pix_fmt yuv420p -c:a aac "$work/av2.mp4"
    ffmpeg -v error \
      -f lavfi -i color=c=green:s=64x64:d=0.3:r=10 \
      -f lavfi -i color=c=yellow:s=64x64:d=0.3:r=10 \
      -f lavfi -i anullsrc=r=44100:cl=mono -t 0.3 \
      -map 0:v -map 1:v -map 2:a \
      -c:v:0 mpeg2video -c:v:1 libx264 -pix_fmt yuv420p -c:a aac \
      "$work/mpeg2-then-h264.mkv"
    ffmpeg -v error \
      -f lavfi -i color=c=yellow:s=64x64:d=0.3:r=10 \
      -f lavfi -i color=c=green:s=64x64:d=0.3:r=10 \
      -f lavfi -i anullsrc=r=44100:cl=mono -t 0.3 \
      -map 0:v -map 1:v -map 2:a \
      -c:v:0 libx264 -c:v:1 mpeg2video -pix_fmt yuv420p -c:a aac \
      "$work/h264-then-mpeg2.mkv"

    sed "s|^scripts-append=.*|scripts-append=$script|" \
      "$work/fresh/usr/share/omarchy-mac/mpv/mpv.conf" >"$work/real-mpv.conf"

    cat >"$work/probe.lua" <<'LUA'
mp.add_hook("on_preloaded", 90, function()
  mp.msg.info(string.format("PROBE_PRELOAD pos=%s/%s vo=%s hwdec=%s vid=%s path=%s",
    tostring(mp.get_property_number("playlist-pos")),
    tostring(mp.get_property_number("playlist-count")),
    tostring(mp.get_property("vo")),
    tostring(mp.get_property("hwdec")),
    tostring(mp.get_property("vid")),
    tostring(mp.get_property("path"))))
end)
mp.observe_property("vo-configured", "bool", function(_, v)
  if v then
    mp.msg.info(string.format("PROBE_CONFIGURED current-vo=%s vid=%s hwdec=%s path=%s",
      tostring(mp.get_property("current-vo")),
      tostring(mp.get_property("vid")),
      tostring(mp.get_property("hwdec")),
      tostring(mp.get_property("path"))))
  end
end)
mp.register_event("end-file", function(e)
  mp.msg.info(string.format("PROBE_END reason=%s current-vo=%s path=%s",
    tostring(e.reason),
    tostring(mp.get_property("current-vo")),
    tostring(mp.get_property("path"))))
end)
LUA

    run_real_mpv() {
      local log=$1; shift
      env -u WAYLAND_DISPLAY DISPLAY="$real_display" \
        mpv --no-config --include="$work/real-mpv.conf" --ao=null --script="$work/probe.lua" \
        "$@" >"$log" 2>&1 || fail "real mpv run exited nonzero" "$(cat "$log")"
    }

    # 1. H.264+AAC clip with WAYLAND_DISPLAY unset reaches vo=gpu-next with video active.
    run_real_mpv "$work/real-av.log" "$work/av1.mp4"
    grep -Fq "PROBE_CONFIGURED current-vo=gpu-next vid=1" "$work/real-av.log" ||
      fail 'real mpv H.264+AAC headless run reaches vo=gpu-next with vid=1 active' "$(cat "$work/real-av.log")"
    grep -Fq "PROBE_END reason=eof current-vo=gpu-next" "$work/real-av.log" ||
      fail 'real mpv H.264+AAC headless run finishes cleanly at eof on vo=gpu-next' "$(cat "$work/real-av.log")"

    # 2. 3-file playlist preserves all 3 entries in order with vo=gpu-next active.
    run_real_mpv "$work/real-pl.log" "$work/v.mp4" "$work/av1.mp4" "$work/av2.mp4"
    grep -Fq "PROBE_PRELOAD pos=0/3 " "$work/real-pl.log" &&
      grep -Fq "PROBE_PRELOAD pos=1/3 " "$work/real-pl.log" &&
      grep -Fq "PROBE_PRELOAD pos=2/3 " "$work/real-pl.log" ||
      fail 'real mpv preserves all 3 files in the playlist in order' "$(cat "$work/real-pl.log")"
    (( $(grep -Fc "PROBE_END reason=eof current-vo=gpu-next" "$work/real-pl.log") == 3 )) ||
      fail 'all 3 playlist files finish at eof on vo=gpu-next' "$(cat "$work/real-pl.log")"

    # 3. --vid=2 selects track 2 in on_preloaded (both directions).
    run_real_mpv "$work/real-vid2-dso.log" --vid=2 "$work/mpeg2-then-h264.mkv"
    grep -Fq "PROBE_PRELOAD pos=0/1 vo=dmabuf-wayland,gpu-next hwdec=vaapi vid=2" "$work/real-vid2-dso.log" ||
      fail 'real mpv --vid=2 selects dmabuf-wayland,gpu-next for h264 track 2' "$(cat "$work/real-vid2-dso.log")"
    grep -Fq "PROBE_CONFIGURED current-vo=gpu-next vid=2" "$work/real-vid2-dso.log" ||
      fail 'real mpv --vid=2 falls back to vo=gpu-next with vid=2 active' "$(cat "$work/real-vid2-dso.log")"

    run_real_mpv "$work/real-vid2-gpu.log" --vid=2 "$work/h264-then-mpeg2.mkv"
    grep -Fq "PROBE_PRELOAD pos=0/1 vo=gpu-next hwdec=vaapi-copy vid=2" "$work/real-vid2-gpu.log" ||
      fail 'real mpv --vid=2 selects vo=gpu-next + vaapi-copy directly for mpeg2video track 2' "$(cat "$work/real-vid2-gpu.log")"
    grep -Fq "PROBE_CONFIGURED current-vo=gpu-next vid=2 hwdec=vaapi-copy" "$work/real-vid2-gpu.log" ||
      fail 'real mpv --vid=2 plays mpeg2video track 2 on vo=gpu-next with vaapi-copy' "$(cat "$work/real-vid2-gpu.log")"

    pass 'real headless mpv verifies H.264+AAC fallback to vo=gpu-next, 3-file playlist preservation and --vid=2 track selection'
  fi
fi
