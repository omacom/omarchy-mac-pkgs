---
title: Keyboard and trackpad
description: Command as Super, the top row, screenshots without a Print Screen key, the trackpad and the keyboard backlight.
section: Using it
---

On an Apple keyboard, Command is Omarchy's `Super` key, so every binding in [Hotkeys](https://omarchy.org/manual/hotkeys/) works with Command wherever it says Super. Option is Omarchy's `Alt`; once the keybindings menu reads modifier names from the platform, it labels Option `OPT`.

On a MacBook, the `Delete` key sends `Backspace`. Press `Fn + Delete` for forward delete, for example to erase the character after the cursor or delete a selected message in [Thunderbird](https://support.mozilla.org/en-US/kb/keyboard-shortcuts-thunderbird).

The top row behaves as it does in macOS: press a key on its own for its media function, or hold `Fn` to send F1 to F12.

External keyboards that are not Apple keyboards but use the same driver, such as Keychron boards, keep F1 to F12 first. On MacBooks with a physical function row, to put F1 to F12 first on the built-in keyboard too, write `options hid_apple fnmode=2` to `/etc/modprobe.d/hid_apple.conf` and rebuild the boot image the keyboard driver loads from: run `sudo omarchy-mac-boot-update` on a Mac that boots Limine, or `sudo mkinitcpio -P` on an older Mac that still boots GRUB. The setting takes effect at the next boot. Updates keep a setting you made. On Touch Bar models, set `MediaLayerDefault = false` in `/etc/tiny-dfr/config.toml` instead.

## Touch Bar

On the 13-inch M1 and M2 MacBook Pros with a Touch Bar, `tiny-dfr` (when installed) drives the bar and keeps its display and touch digitizer isolated from the desktop (`seat-touchbar`). By default, `omarchy-mac` installs `/etc/tiny-dfr/config.toml` with `MediaLayerDefault = true` and `AdaptiveBrightness = true`, so the bar shows brightness, volume and media controls directly (hold `Fn` for F1 to F12) and tracks the built-in display's brightness. Edit `/etc/tiny-dfr/config.toml` to customize the layout or set `MediaLayerDefault = false` for F1 to F12 first; `tiny-dfr` reloads edits to an existing config automatically, and updates keep your file. If `tiny-dfr` was already running before `/etc/tiny-dfr/config.toml` was first created on an upgrade, run `sudo systemctl restart tiny-dfr` or reboot so it loads the new file. On Macs without a Touch Bar, `tiny-dfr` stays inactive.

Run `omarchy-mac-touchbar-brightness` to see the saved setting. To keep the Touch Bar at a fixed brightness while you adjust the screen, run `omarchy-mac-touchbar-brightness 40%`. Choose any whole percentage from 1% to 100%. Use `+5%` or `5%-` in place of `40%` to raise or lower it by five percentage points. Dimming stops at 1% and leaves any lower level you set by hand in `/etc/tiny-dfr/config.toml` unchanged.

`omarchy-mac-touchbar-brightness auto` makes the bar follow the screen again, with the current setting as its maximum. In this mode, the same steps adjust that maximum. Changes use `sudo` and apply to everyone on the Mac. Your button layout and the keyboard backlight stay as they were.

## Screenshots and recording

Apple keyboards have no Print Screen key, so Omarchy's `Print` bindings have no key on the built-in keyboard yet. Take screenshots and recordings from the Capture menu, `Command + Ctrl + C`; everything else in [Screenshots & recording](https://omarchy.org/manual/screenshots-recording/) applies as written. Giving the built-in keyboard a Print key is tracked in [omacom/omarchy-mac#683](https://github.com/omacom/omarchy-mac/issues/683).

## Keyboard backlight

On Macs with an ambient light sensor, the keyboard backlight follows the room: lit in the dark, off in bright light. Apple Silicon keyboards with a physical function row have no backlight keys, so Omarchy's keyboard backlight bindings have no key on those built-in keyboards yet; [omacom/omarchy-mac#683](https://github.com/omacom/omarchy-mac/issues/683) tracks giving them some. On Touch Bar models running `tiny-dfr`, the default media layer includes keyboard backlight down and up buttons.

## Trackpad

The trackpad follows Omarchy's defaults, as on any other machine. Change scrolling, tap-to-click and gestures in `~/.config/hypr/input.lua`, as [Keyboard, mouse, trackpad](https://omarchy.org/manual/keyboard-mouse-trackpad/) describes. For example, to scroll naturally and click only by pressing the trackpad:

```lua
hl.config({ input = { touchpad = { natural_scroll = true, tap_to_click = false } } })
```

To swipe sideways with three fingers between workspaces, as in macOS, uncomment the `hl.gesture` line for it in that file.
