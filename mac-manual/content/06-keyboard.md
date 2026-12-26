---
title: Keyboard and trackpad
description: Command as Super, the top row, screenshots without a Print Screen key, the trackpad and the keyboard backlight.
section: Using it
---

On an Apple keyboard, Command is Omarchy's `Super` key, so every binding in [Hotkeys](https://omarchy.org/manual/hotkeys/) works with Command wherever it says Super.

The top row behaves as it does in macOS: press a key on its own for its media function, or hold `Fn` to send F1 to F12.

External keyboards that are not Apple keyboards but use the same driver, such as Keychron boards, keep F1 to F12 first. On MacBooks with a physical function row, to put F1 to F12 first on the built-in keyboard too, write `options hid_apple fnmode=2` to `/etc/modprobe.d/hid_apple.conf` and rebuild the boot image the keyboard driver loads from: run `sudo omarchy-mac-boot-update` on a Mac that boots Limine, or `sudo mkinitcpio -P` on an older Mac that still boots GRUB. The setting takes effect at the next boot. Updates keep a setting you made. On Touch Bar models, set `MediaLayerDefault = false` in `/etc/tiny-dfr/config.toml` instead.

## Touch Bar

On the 13-inch M1 and M2 MacBook Pros with a Touch Bar, `tiny-dfr` (when installed) drives the bar and keeps its display and touch digitizer isolated from the desktop (`seat-touchbar`). By default, `omarchy-mac` installs `/etc/tiny-dfr/config.toml` with `MediaLayerDefault = true` and `AdaptiveBrightness = true`, so the bar shows brightness, volume and media controls directly (hold `Fn` for F1 to F12) and tracks the built-in display's brightness. Edit `/etc/tiny-dfr/config.toml` to customize the layout or set `MediaLayerDefault = false` for F1 to F12 first; `tiny-dfr` reloads edits to an existing config automatically, and updates keep your file. If `tiny-dfr` was already running before `/etc/tiny-dfr/config.toml` was first created on an upgrade, run `sudo systemctl restart tiny-dfr` or reboot so it loads the new file. On Macs without a Touch Bar, `tiny-dfr` stays inactive.

## Screenshots and recording

Apple keyboards have no Print Screen key, so Omarchy's `Print` bindings have no key on the built-in keyboard yet. Take screenshots and recordings from the Capture menu, `Command + Ctrl + C`; everything else in [Screenshots & recording](https://omarchy.org/manual/screenshots-recording/) applies as written. Giving the built-in keyboard a Print key is tracked in [omacom/omarchy-mac#683](https://github.com/omacom/omarchy-mac/issues/683).

## Keyboard backlight

On Macs with an ambient light sensor, the keyboard backlight follows the room: lit in the dark, off in bright light. Apple Silicon keyboards with a physical function row have no backlight keys; `Ctrl` plus the display brightness keys sets the keyboard backlight by hand (on Touch Bar models running `tiny-dfr`, the default media layer also includes keyboard backlight down and up buttons), and a level set by hand holds until the light in the room changes a lot. In the dark the keys go to the last level you set by hand, or to a quarter of full until you have set one, and a level already lit when you log in is kept.

To turn the automatic keyboard light off, create `~/.local/state/omarchy/toggles/keyboard-light-auto-off`; it stops within a few seconds. Delete the file and run `systemctl --user start omarchy-brightness-keyboard-auto` (or log in again) to turn it back on.

## Trackpad

The trackpad follows Omarchy's defaults, as on any other machine. Change scrolling, tap-to-click and gestures in `~/.config/hypr/input.lua`, as [Keyboard, mouse, trackpad](https://omarchy.org/manual/keyboard-mouse-trackpad/) describes. For example, to scroll naturally and click only by pressing the trackpad:

```lua
hl.config({ input = { touchpad = { natural_scroll = true, tap_to_click = false } } })
```

To swipe sideways with three fingers between workspaces, as in macOS, uncomment the `hl.gesture` line for it in that file.
