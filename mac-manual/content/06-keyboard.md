---
title: Keyboard and trackpad
description: Command as Super, the top row, keyboard layouts, screenshots without a Print Screen key, the trackpad and the keyboard backlight.
section: Using it
---

On an Apple keyboard, Command is Omarchy's `Super` key, so every binding in [Hotkeys](https://omarchy.org/manual/hotkeys/) works with Command wherever it says Super. Option is Omarchy's `Alt`; once the keybindings menu reads modifier names from the platform, it labels Option `OPT`.

The top row behaves as it does in macOS: press a key on its own for its media function, or hold `Fn` to send F1 to F12.

External keyboards that are not Apple keyboards but use the same driver, such as Keychron boards, keep F1 to F12 first. On MacBooks with a physical function row, to put F1 to F12 first on the built-in keyboard too, write `options hid_apple fnmode=2` to `/etc/modprobe.d/hid_apple.conf` and rebuild the boot image the keyboard driver loads from: run `sudo omarchy-mac-boot-update` on a Mac that boots Limine, or `sudo mkinitcpio -P` on an older Mac that still boots GRUB. The setting takes effect at the next boot. Updates keep a setting you made. On Touch Bar models, set `MediaLayerDefault = false` in `/etc/tiny-dfr/config.toml` instead.

## Keyboard layout

Pick your keyboard's language in Omarchy's setup. English (UK), Dutch, French, German, Danish, Icelandic, Portuguese and both Swiss layouts are the Mac versions on a Mac, so on a UK keyboard `Shift+2` types `@` and `Option+3` types `#`. The right Option key types symbols; the left one stays Alt. The Dutch layout has no `€` key: on the desktop, press `Shift+Caps Lock`, then `=`, then `e`. Setup has no such shortcut, so a password you choose there cannot contain `€`. With the UK layout, Enter on a numeric keypad acts as Option too, so use Return.

If you type on a PC keyboard, or set up your Mac before these layouts were added, switch under Setup > Keyboard > Layouts, which lists both versions: `gb` is the PC one and `gb:mac` the Mac one. That changes the desktop. The disk password prompt and the login screen keep the layout chosen in setup.

The Mac layouts need support in both the `omarchy` and `omarchy-mac` packages. Until `omarchy update` has brought in versions of both that have it, setup gives you the PC layout, and Layouts offers a Mac one only while you are already using it.

## Touch Bar

On the 13-inch M1 and M2 MacBook Pros with a Touch Bar, `tiny-dfr` (when installed) drives the bar and keeps its display and touch digitizer isolated from the desktop (`seat-touchbar`). By default, `omarchy-mac` installs `/etc/tiny-dfr/config.toml` with `MediaLayerDefault = true` and `AdaptiveBrightness = true`, so the bar shows brightness, volume and media controls directly (hold `Fn` for F1 to F12) and tracks the built-in display's brightness. Edit `/etc/tiny-dfr/config.toml` to customize the layout or set `MediaLayerDefault = false` for F1 to F12 first; `tiny-dfr` reloads edits to an existing config automatically, and updates keep your file. If `tiny-dfr` was already running before `/etc/tiny-dfr/config.toml` was first created on an upgrade, run `sudo systemctl restart tiny-dfr` or reboot so it loads the new file. On Macs without a Touch Bar, `tiny-dfr` stays inactive.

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
