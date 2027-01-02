---
title: Hardware support
description: Which Macs are supported, what works, the known limitations and how to report a problem.
section: Reference
---

Hardware support is the Asahi Linux project's work, plus what the Aurora kernel adds. Nothing below claims more than has been exercised; installs with a recorded receipt are listed under [Qualified installs](#qualified-installs).

## Supported Macs

A Mac is admitted by its device-tree identifier, never by its marketing name, because one marketing name can cover boards with different hardware. The identifier is what the installer catalog lists and what releases are qualified against. Read yours with:

```bash
cat /proc/device-tree/model
tr '\0' '\n' < /proc/device-tree/compatible
```

In macOS, `sysctl hw.model` shows the model identifier, such as `MacBookPro18,3`.

The signed catalogs on edge, rc and stable each admit the same 35 boards, and the installer refuses any other Mac before touching the disk:

| Chip | Boards |
| --- | --- |
| M1 | `apple,j274`, `apple,j293`, `apple,j313`, `apple,j456`, `apple,j457`, `apple,j314s`, `apple,j314c`, `apple,j316s`, `apple,j316c`, `apple,j375c`, `apple,j375d` |
| M2 | `apple,j413`, `apple,j415`, `apple,j473`, `apple,j493`, `apple,j414s`, `apple,j414c`, `apple,j416s`, `apple,j416c`, `apple,j474s`, `apple,j475c`, `apple,j475d`, `apple,j180d` |
| M3 | `apple,j433`, `apple,j434`, `apple,j504`, `apple,j613`, `apple,j615`, `apple,j514s`, `apple,j514c`, `apple,j514m`, `apple,j516s`, `apple,j516c`, `apple,j516m` |
| MacBook Neo | `apple,j700` |

The M3 boards and the MacBook Neo are admitted like every other board; `scripts/supported-models.json` in omarchy-mac-installer still lists them as untested, pending per-board receipts ([omarchy-mac-installer#90](https://github.com/omacom/omarchy-mac-installer/pull/90)). The M3 Ultra Mac Studio (`apple,j575d`) and every M4 or later Mac are not admitted.

## Qualified installs

Only installs with a recorded receipt are listed.

| Date | Mac | What was installed | Covered |
| --- | --- | --- | --- |
| 2026-11-20 | MacBook Pro 16" M2 Max, `apple,j416c` | stable image `omarchy-mac-4.5.0-r2-2026.11.05-08c81abcef4f`, engine `v0.9.2-omarchy.20261106.0f73bea79639` | Full install through Recovery to first boot ([receipt](https://github.com/omacom/omarchy-mac-installer/issues/213#issuecomment-7027033146)) |

M3 Macs and the MacBook Neo have been tested, but they are listed here only once a receipt is recorded; the M3 MacBook Air record is [omarchy-mac-installer#90](https://github.com/omacom/omarchy-mac-installer/pull/90). On some MacBook Neos the install stops at "Writing boot files" because the light sensor calibration is misread ([omarchy-mac-installer#214](https://github.com/omacom/omarchy-mac-installer/issues/214)).

## Reference machines

| Machine | Role |
| --- | --- |
| MacBook Pro 14" 2021, M1 Pro, `apple,j314s` | Regression testing; VM acceptance host |
| MacBook Pro 16" 2023, M2 Max, `apple,j416c` | Multi-display work: five displays through HDMI and USB4. End-to-end installs for installer changes; VM acceptance host |

Boot-critical changes need a cold boot on a test Mac, never only a warm reboot, before a release proceeds. The checklist covers platform identity, desktop and graphics, networking, audio, power and suspend, updates and snapshots.

## What works

This is the status on the reference Macs. <span class="status ok">works</span> is expected to work on every admitted Mac; <span class="status wip">in progress</span> and <span class="status wip">known issue</span> are tracked.

| Area | Status | Notes |
| --- | --- | --- |
| Apple GPU | <span class="status ok">works</span> | Mesa `vulkan-asahi`, hardware acceleration. A desktop on `llvmpipe` means something is wrong; run `omarchy-mac-gpu-check` to see why it fell back to CPU rendering and get a copyable report snippet. When a session starts on `llvmpipe` or `softpipe`, Omarchy also shows one desktop notice per boot pointing to `omarchy-mac-gpu-check`. GTK4 apps default to OpenGL (`GSK_RENDERER=gl`) via `/usr/lib/systemd/user-environment-generators/60-omarchy-mac-gsk-renderer` to avoid a GTK4 Vulkan swapchain crash under memory pressure; to choose another renderer, name it (such as `GSK_RENDERER=vulkan`, GTK's own first choice on Wayland, which still falls back if Vulkan fails) in `~/.config/environment.d/` or `~/.config/uwsm/env`, or mask `/etc/systemd/user-environment-generators/60-omarchy-mac-gsk-renderer` to `/dev/null` system-wide to turn the default off entirely (effective on the next login). |
| Internal display, brightness | <span class="status ok">works</span> | The panel includes the strip beside the notch (via `appledrm`'s `show_notch` parameter on older kernels, or `/sys/class/drm/card*-eDP-*/notch` where the driver exposes runtime notch control on Linux 7.3+ kernels). On Macs whose light sensor reports a colour temperature (CT720 and VD6286 on `aop-sensors-als`; CT817 reports illuminance only), the white point can follow the room light, as True Tone does: create `~/.local/state/omarchy/toggles/white-point-auto-on` and run `systemctl --user start omarchy-display-white-point-auto`. External displays shift too. Below 6000 K the night light indicator shows on. The first press of the night light toggle returns the screen to native white, which stays until night light is seen on at one of the loop's checks (every 30 s while a display is on; sensor and night-light polling pause while all displays are off and resume within 3 s of wake once the sensor is present and a current or previous usable reading exists, taking the first new reading at full weight and reapplying the room's white point if night light turned on and off while dark) or the room's light changes enough to move the white point. Delete the file to turn it off. |
| Keyboard, backlight, trackpad | <span class="status ok">works</span> | Drivers loaded early, so they work at the passphrase prompt. The backlight follows the ambient light sensor. On the 13-inch M1 MacBook Pro (`MacBookPro17,1`, validated in [omacom/omarchy-mac-pkgs#95](https://github.com/omacom/omarchy-mac-pkgs/issues/95)) and expected on the 13-inch M2 MacBook Pro (`Mac14,7`), `tiny-dfr` (when installed) drives the Touch Bar with media keys first and adaptive brightness. See [Keyboard and trackpad]({{page:keyboard}}). |
| Wi-Fi, Bluetooth | <span class="status ok">works</span> | NetworkManager with the iwd backend. Wi-Fi on BCM4378, BCM4387 and BCM4388 chips recovers after resume. If you turn Wi-Fi off while the Mac reconnects, the recovery service leaves the driver alone. On Broadcom Macs, iwd has OWE (Enhanced Open) turned off, so a guest network that offers both OWE and open access joins without Wi-Fi encryption, and an OWE-only network does not join. Wi-Fi 6E Macs join on 2.4 and 5 GHz: a 6 GHz join passes no traffic with the current firmware. On the MacBook Neo's MT7932, NetworkManager rather than iwd reconnects, so a connect the firmware rejects is retried. |
| Speakers, microphone, headphones | <span class="status ok">works</span> | Asahi's DSP chain with `speakersafetyd` protecting the speakers. On a Mac that neither `speakersafetyd` nor `speakerguardd` has a usable profile for yet, such as the M1 iMacs (`apple,j456`, `apple,j457`) and the M3 iMacs (`apple,j433`, `apple,j434`), `speakersafetyd` is skipped at boot instead of failing, and the speakers stay off. The MacBook Neo's speakers are protected by `speakerguardd` instead. On kernels that expose `macaudio`'s `Speaker Protection Interface` switch, `omarchy-mac` selects `Speaker Volume Unlock` before legacy `speakersafetyd` or `speakerguardd` 0.1 starts (when the legacy daemon is selected) so the daemon can lock the speaker volumes. Plugging into the 3.5 mm headphone jack automatically selects the headphone output at runtime, leaving startup state and manual output changes while plugged in alone; after an upgrade it takes effect on the next login or WirePlumber restart (`systemctl --user restart wireplumber`), and you can opt out with a drop-in under `/etc/wireplumber/wireplumber.conf.d/` or `~/.config/wireplumber/wireplumber.conf.d/` (shadowing `asahi-jack-autoswitch.conf` or setting `custom.asahi-jack-autoswitch = disabled` in `wireplumber.profiles.main`). WirePlumber hosts the microphone array's stereo loopback inside the session manager and hides the underlying mono DSP node from apps so only one built-in microphone appears in PulseAudio and PipeWire device lists (exposing the mono DSP again only if the silent-mapping fallback needs it); saved volume and mute persist across restarts without forcing the default back onto a muted stereo source, and a headset microphone takes priority when plugged in. When the audio service reconnects, Omarchy checks for the built-in microphone again after one second in case it appeared during reconnection. If the microphone is still missing 30 s after the session starts, or when an update changes its DSP chain or activates the WirePlumber loopback, one restart of the audio session is attempted to bring it back without a reboot. A closed lid switches the built-in microphones off, so that restart, and the notice that the microphone is unavailable, wait until the lid is open again. |
| Suspend and resume | <span class="status ok">works</span> | Open the lid or press the power button to wake the Mac. A key press or trackpad click does not wake it: the kernel drivers for the built-in keyboard and trackpad do not register as a wakeup source on M1 or M2 MacBooks. Closed in a bag, it stays asleep. On battery, a MacBook you leave open also suspends by itself. See [Suspend when left alone on battery](#suspend-when-left-alone-on-battery). |
| Deep sleep on M1 Pro MacBooks | <span class="status wip">known issue</span> | Entering deep sleep can restart the Mac, so these Macs use suspend-to-idle. See [M1 Pro MacBooks: suspend-to-idle](#m1-pro-macbooks-suspend-to-idle). |
| Battery, lid, power profiles | <span class="status ok">works</span> | On an Omarchy runtime that supports it, the power profile also sets a CPU frequency floor for your programs (none in power-saver, the efficiency cores' capacity in balanced, and maximum in performance), so short bursts of work ramp up quickly instead of waiting for `schedutil` to catch up. It is turned on automatically by setup and on package upgrades once both `omarchy-mac` and the runtime support it. Once the one-time setup has run, `sudo systemctl disable --now omarchy-mac-powerprofiles-floor` turns it off for good; to opt out before that or ahead of upgrading to a runtime that supports it, run `sudo systemctl mask --now omarchy-mac-powerprofiles-floor`. |
| External displays | <span class="status ok">works</span> | HDMI on models that have it, USB4 and DisplayPort alt-mode through the Aurora kernel. Five displays on the M2 Max. A third and fourth display rely on an aquamarine fix carried until Hyprland releases it. |
| Variable refresh rate, camera (ISP), always-on processor | <span class="status ok">works</span> | Aurora kernel. Because Apple Silicon and USB UVC cameras use V4L2 (`monitor.v4l2`), WirePlumber skips its `libcamera` monitor when `pipewire-libcamera` is not installed and activates it on the next login or WirePlumber restart after installation. To opt out, shadow `asahi-libcamera.conf` under `/etc/wireplumber/wireplumber.conf.d/` or `~/.config/wireplumber/wireplumber.conf.d/`. |
| Hardware video decode | <span class="status wip">in progress</span> | VA-API decoding of H.264, HEVC Main and Main10, and VP9 8 and 10-bit, tested on a 13" M1 MacBook Pro; 8-bit H.264, HEVC and VP9 also on a 16" M2 Max with the Aurora kernel. mpv uses it by default for H.264, HEVC and VP9, at about a quarter of the CPU of software decoding at 1080p, drawing with `vo=gpu-next` over OpenGL (`gpu-api=opengl`) with Wayland colorspace hints enabled; `hwdec=no` in `~/.config/mpv/mpv.conf` turns hardware decode off and `vo=gpu` restores the legacy OpenGL renderer. To change the system default and keep your choice across upgrades, edit `/etc/mpv/mpv.conf` rather than deleting it, since a deleted copy comes back at the next boot. An unedited copy of an earlier released default is the one exception: `omarchy-mac`'s pacman hook (on install or upgrade on a booted system) and `omarchy-mac-setup-system` replace it automatically with the current default while leaving edited copies and symlinks alone. With `gst-plugin-va` installed, GStreamer can use the Mac's `v4l2_request` driver. To restore GStreamer's driver filter, link `~/.config/environment.d/90-omarchy-mac-vaapi.conf` to `/dev/null` and log out and back in. Browser acceleration is still open. No hardware encoding. |
| Screen recording | <span class="status ok">works</span> | Encoded on the CPU through `wf-recorder`, because the Apple GPU has no supported hardware video encoder |
| Widevine DRM in browsers | <span class="status ok">works</span> | When the package is available from the Asahi repositories |
| Steam | <span class="status ok">works</span> | Optional, native 4K-page Steam (`user4k=on`) with Aurora FEX and x86 Aurora Mesa on channels carrying `omarchy-steam-fex` 1.0.0-5 or newer. Aurora Macs now boot with `user4k=on` by default. An existing install picks it up with `sudo omarchy-lifecycle-dispatch setup-boot` and a reboot, not from a package upgrade alone. To opt out, put `user4k=off` in `/etc/default/grub`, run `sudo omarchy-mac-boot-update` and reboot. Steam then runs only through the legacy `muvm` path, which needs `muvm`, `FEXBash` and the legacy launcher installed; they aren't by default. Legacy `muvm` GPU passthrough is deprecated on Aurora 7.3+ kernels and is not pulled in by default. Macs upgraded from `[asahi-alarm]` that still hold Asahi's `steam 20241231-4` shim should switch to Omarchy's native client with `sudo pacman -S omarchy/steam`. |
| Fullscreen window on a very wide display | <span class="status wip">known issue</span> | Hyprland paints only a band of a fullscreen window on a 5120×1440 output next to a scaled internal display. Upstream Hyprland issue. |
| Fourth external display after HDMI unplug | <span class="status wip">known issue</span> | A stale DisplayPort link on the M2 Max after unplugging HDMI; replug or reboot |
| Text console between Plymouth and the greeter | <span class="status wip">known issue</span> | Cosmetic, a few seconds |

### Built-in microphone on the four-port M1 iMac

On the 2021 four-port M1 iMac (`apple,j456`), run `omarchy-audio-asahi-mic-map --status` in your desktop session. It checks for the raw three-channel array, a processed Asahi microphone source and Omarchy's stereo mapping. WirePlumber can report a processed source even when it hides that source from apps.

The current audio package has no microphone processing profile for this iMac. Seeing the raw array alone doesn't mean dictation will work. The command reads metadata without recording sound or changing audio settings. It can't tell which input an app uses or whether it receives sound.

## What Asahi supports on your chip

Everything below the desktop is the Asahi Linux project's work, and the authoritative, current list of what each Apple chip supports is theirs:

- [M1 feature support](https://asahilinux.org/docs/platform/feature-support/m1/)
- [M2 feature support](https://asahilinux.org/docs/platform/feature-support/m2/)
- [Overview across chips](https://asahilinux.org/docs/platform/feature-support/overview/)

### Suspend when left alone on battery

By default, a MacBook on battery suspends about 15 minutes after its last input. Omarchy only locks an idle machine and cannot hibernate a Mac, so without this it would stay on behind the lock screen until the battery is empty, and then shut down.

To wake it, press the power button: on M1 and M2 MacBooks a key press or trackpad click does nothing. If the lid is closed, opening it wakes the Mac.

This is the same sleep as closing the lid, so on many models it is [deep sleep](#read-only-secure-enclave-startup). If the Mac fails to wake from deep sleep, it restarts and unsaved work is lost, so save your work before you leave it on battery. Two things to disconnect first:

- A monitor you have switched off. It can look unplugged and then does not keep the Mac awake, and on some models deep sleep with a display attached can fail to wake.
- A Thunderbolt dock on a MacBook with the base M4 chip. It can crash the Mac on wake, and a dock that brings neither power nor a monitor does not keep the Mac awake.

These keep the Mac awake, and the count starts over when the last of them ends:

- the charger
- an external monitor, and one you unplug still counts until you next use the unlocked Mac or it sleeps, because a blanked monitor can look unplugged
- _Stay awake_ (`Command + Ctrl + I`)
- a video, or any app that plays sound or uses the microphone, so also music and calls
- a program that asks the system not to sleep, as an Omarchy update does
- working in a text console (`Ctrl + Alt + Fn + F3`)

A download, copying to a USB drive, a build in a terminal, someone working over SSH or a program that uses JACK for sound does not keep it awake. Turn on _Stay awake_ for those (over SSH, run `omarchy toggle idle stay-awake`, and `omarchy toggle idle allow-idle` when you are done), or start the program with `systemd-inhibit --what=idle <command>`.

The Mac suspends about 8 minutes after Omarchy counts it as idle. Omarchy does that after the shorter of the `screensaver` and `lock` times in `~/.config/omarchy/shell.json`, leaving out one set to `0`. When it locks, it closes the screensaver and that wait starts over, which is how the default times add up to about 15 minutes. With no screensaver to close, for example because the Mac was already locked, it takes about 10 minutes.

If you change those times, the suspend moves with them. With both set to `0` the Mac never suspends by itself, and with either between 1 and 59 seconds a brief touch can go unnoticed.

The first time you log in with this on, a notice says so, and stays until you close it. With _Do not disturb_ on, or behind a fullscreen window, it goes to the notification history instead.

A Mac whose display runs without its own driver, on the picture the boot loader set up, never suspends by itself, because its built-in display then looks like an external monitor.

To turn this off, run `omarchy toggle idle-suspend-off on`; `omarchy toggle idle-suspend-off off` turns it back on. It is also off while _Suspend_ is hidden from the system menu with `omarchy toggle suspend`. Both apply at once, and closing the lid still suspends.

This works in the full desktop, once you are logged in. A Mac left at the login screen stays on, and so does one running Tiny (`omarchy system tiny on`): only its display turns off, because Tiny runs without the Omarchy shell, which this asks whether you are away.

### Read-only Secure Enclave startup

On some MacBooks the kernel can select `deep` but fall back to suspend-to-idle because the Secure Enclave did not prepare for sleep. On the M1 MacBook Air the built-in microphone can also record silence until the enclave starts. With Touch ID off, Omarchy can [start the enclave read-only]({{page:security}}#read-only-secure-enclave-startup) for both.

**Deep sleep is on by default on the models marked in the table below,** with the OS firmware, system firmware and kernel listed there. It uses much less battery with the lid closed. On the other models in the table it is off until you turn it on.

**What the risk is:** deep sleep on Linux is new. A Mac that fails to wake restarts, and unsaved work is lost. After that it uses light sleep, as described below, so it doesn't happen at every lid close. Deep sleep also starts the Secure Enclave, whose records Linux and macOS share. Omarchy checks at startup that writing to them is disabled, but if a bug ever damaged them, macOS could lose data. **Back up macOS**, and turn deep sleep off if you can't.

If you turned deep sleep on earlier by creating `/etc/omarchy-mac/sep-deep-sleep`, removing that file no longer turns it off on the models marked **On by default** below. Use `omarchy-mac-deep-sleep off`.

| Mac | OS firmware | System firmware | Kernel, `uname -r` | Deep sleep |
| --- | --- | --- | --- | --- |
| 2020 M1 MacBook Air (`apple,j313`) | 13.5 | 27.0 or newer | 7.3.0-24 or newer | **On by default** |
| 2020 M1 MacBook Air (`apple,j313`) | 13.5 | 27.0 or newer | 7.3.0-22 or 7.3.0-23 | Off until you turn it on |
| 2020 M1 MacBook Air (`apple,j313`) | 13.5 | Older or unknown | 7.3.0-22 or newer | Off until you turn it on |
| 13-inch M1 MacBook Pro (`apple,j293`) | 13.5 | 27.0 or newer | 7.3.0-22 or 7.3.0-23 (opt-in); 7.3.0-24 or newer (default) | **On by default** from 7.3.0-24; off until you turn it on on 7.3.0-22 or 7.3.0-23 |
| 14-inch 8-core M1 Pro (`apple,j314s`) | 13.5 | Any | 7.3.0-22 or newer | Off until you turn it on |
| 15-inch M2 MacBook Air (`apple,j415`) | 13.5 | Any | 7.3.0-23 (opt-in); 7.3.0-24 or newer (default) | **On by default** from 7.3.0-24 when the live device tree carries the MagSafe charger fix (light sleep if MagSafe is connected when it sleeps, deep on battery); off until you turn it on on 7.3.0-23 or without that fix |
| 13-inch M2 MacBook Air (`apple,j413`) | 13.5 | Any | 7.3.0-23 (opt-in); 7.3.0-24 or newer (default) | **On by default** from 7.3.0-24 when the live device tree carries the MagSafe charger fix (rests on the 15-inch M2 Air and Aurora's own runs; expected light sleep if MagSafe is connected when it sleeps, deep on battery); off until you turn it on on 7.3.0-23 or without that fix |
| 14-inch M1 Max (`apple,j314c`) | 13.5 | Any | 7.3.0-23 or newer | **On by default** |
| 16-inch M1 Max (`apple,j316c`) | 13.5 | Any | 7.3.0-24 or newer | **On by default** from 7.3.0-24 (rests on the 14-inch M1 Max) |
| 14-inch and 16-inch M2 Pro (`apple,j414s`, `apple,j416s`) | 13.5 | Any | 7.3.0-23 or newer | **On by default** |
| 14-inch M2 Max (`apple,j414c`) | 13.5 | Any | 7.3.0-23 or newer | **On by default** |
| 16-inch M2 Max (`apple,j416c`) | 13.5 | Any | 7.3.0-24 or newer | **On by default** from 7.3.0-24 (rests on the 14-inch M2 Max and 16-inch M2 Pro) |
| 13-inch and 15-inch M3 MacBook Air (`apple,j613`, `apple,j615`) | 27.2 | Any | 7.3.0-22 or newer | Off until you turn it on |
| 14-inch 16-core M3 Max (`apple,j514c`) | 27.2 | Any | 7.3.0-24 or newer | Off until you turn it on (when the live device tree offers deep sleep on J514c) |
| 16-inch M3 Pro and 16-core M3 Max (`apple,j516s`, `apple,j516c`) | 27.2 | Any | 7.3.0-22 or newer | Off until you turn it on |
| 14-inch and 16-inch M4 Pro (`apple,j614s`, `apple,j616s`) | 26.6.2 or 27.2 | Any | 7.3.0-24 or newer | **On by default** from 7.3.0-24 (both tested on 27.2, no opt-in below 7.3.0-24). On 27.2, a 14-inch running NixOS [sometimes woke immediately with a Bluetooth trackpad connected](https://github.com/aurora-silicon/linux/issues/8782). |
| 14-inch M4 MacBook Pro (`apple,j604`) | 26.6.2 or 27.2 | Any | 7.3.0-22 or newer (26.6.2); 7.3.0-24 or newer (27.2) | **On by default** |
| 13-inch and 15-inch M4 MacBook Air (`apple,j713`, `apple,j715`) | 26.6.2 (default from 7.3.0-24); 27.2 (opt-in from 7.3.0-24) | Any | 7.3.0-22 or 7.3.0-23 (opt-in on 26.6.2); 7.3.0-24 or newer (default on 26.6.2, opt-in on 27.2) | **On by default** on 26.6.2 from 7.3.0-24 (15-inch rests on 13-inch; avoid plugging or unplugging USB-C in the second it falls asleep, [aurora-silicon/linux#7477](https://github.com/aurora-silicon/linux/issues/7477)); off until you turn it on on 27.2 (from 7.3.0-24) or on 7.3.0-22 or 7.3.0-23 on 26.6.2 |
| 14-inch M4 Max (`apple,j614c`) | 26.6.2 (opt-in); 27.2 (default from 7.3.0-24) | Any | 7.3.0-22 or newer (opt-in on 26.6.2); 7.3.0-22 or 7.3.0-23 (opt-in on 27.2); 7.3.0-24 or newer (default on 27.2) | **On by default** on 27.2 from 7.3.0-24 (rests on the 16-inch M4 Max); off until you turn it on on 26.6.2 or on 7.3.0-22 or 7.3.0-23 |
| 16-inch M4 Max (`apple,j616c`) | 26.6.2 (opt-in); 27.2 (default from 7.3.0-24) | Any | 7.3.0-22 or newer (opt-in on 26.6.2); 7.3.0-22 or 7.3.0-23 (opt-in on 27.2); 7.3.0-24 or newer (default on 27.2) | **On by default** on 27.2 from 7.3.0-24; off until you turn it on on 26.6.2 or on 7.3.0-22 or 7.3.0-23 |
| 15-inch M5 MacBook Air (`apple,j815`) | 27.2 | Any | 7.3.0-22 or 7.3.0-23 (opt-in); 7.3.0-24 or newer (default) | **On by default** from 7.3.0-24 when the live device tree carries the MagSafe charger fix (expected light sleep if MagSafe is connected when it sleeps, deep on battery); off until you turn it on on 7.3.0-22 or 7.3.0-23 or without that fix |
| 13-inch M5 MacBook Air (`apple,j813`) | 27.2 | Any | 7.3.0-22 or 7.3.0-23 (opt-in); 7.3.0-24 or newer (default) | **On by default** from 7.3.0-24 when the live device tree carries the MagSafe charger fix (rests on 15-inch M5 Air; expected light sleep if MagSafe is connected when it sleeps, deep on battery); off until you turn it on on 7.3.0-22 or 7.3.0-23 or without that fix |
| MacBook Neo (`apple,j700`) | Any | Any | Any | Off until you turn it on |

A Mac that would sleep deeply by default keeps its own sleep mode if its OS firmware, system firmware or kernel isn't the one in the table, or if you use another Secure Enclave loader or your own `apple_sep` settings. On a Mac whose OS firmware, system firmware and kernel do qualify for default deep sleep, if `/etc/omarchy-mac/m1-microphone` is also present, a conflicting loader or custom `apple_sep` setting makes startup fail and leaves `s2idle` selected instead. On a 2020 M1 MacBook Air that does not qualify for default deep sleep (for example with older system firmware or an earlier kernel) and has only `/etc/omarchy-mac/m1-microphone` set, with deep sleep neither turned on nor turned off, a conflicting loader configuration or custom `apple_sep` setting fails startup without changing the sleep mode unless another loader has already loaded the driver. On any other Mac, OS firmware or kernel, asking for deep sleep loads nothing and selects suspend-to-idle, and the service's journal says why:

- **Not yet:** the 13-inch M2 MacBook Pro, and the M2 MacBook Airs on other OS firmware, which have not been tested enough; and the 14-inch M3, 14-inch M3 Pro and 14-core M3 Max models, whose kernel support is unfinished.
- **Never:** 10-core M1 Pro models, which have restarted entering deep sleep, and desktop Macs.

On an M4 MacBook Air or 14-inch MacBook Pro with the base M4 chip (T8132) running linux-aurora 7.3, disconnect Thunderbolt docks before sleep. A dock can crash the Mac on wake from [light sleep](https://github.com/aurora-silicon/linux/pull/6660) or [deep sleep](https://github.com/aurora-silicon/linux/pull/6749).

**External displays:** with a USB-C display attached, an M2 MacBook Air on kernel 7.3.0-23 or newer sleeps lightly instead, because deep sleep there has ended in a restart instead of a wake ([aurora-silicon/linux#7130](https://github.com/aurora-silicon/linux/issues/7130)). A display that is switched off but still plugged in can look unplugged, and then the Mac sleeps deeply. On an older kernel, unplug the display first. On the 2020 M1 MacBook Air, 13-inch M1 MacBook Pro, M1 Pro, M1 Max, M2 Pro, M2 Max, 14-inch 16-core M3 Max and 15-inch M5 MacBook Air deep sleep has been tested only with the built-in display (and no 13-inch M5 MacBook Air has been tested on Omarchy yet), so unplug external displays before the Mac sleeps.

**MagSafe charger:** on the M5 MacBook Airs (`apple,j815`, `apple,j813`) and the M2 MacBook Airs on 13.5 OS firmware (`apple,j415`, `apple,j413`), from 7.3.0-24 (when the device tree carries the MagSafe charger fix) deep sleep uses light sleep if MagSafe is already connected when the Mac falls asleep and deep sleep on battery (measured on the 15-inch M2 Air; expected on the other three); a MagSafe charger plugged in after deep sleep has started drops out and can wake the Mac. Without that fix, turning deep sleep on drops the MagSafe charger at full charge and wakes the Mac (repeatedly on the M5 Airs until it stays awake, and after a few seconds on the M2 Airs). If you already opted in, run `omarchy-mac-deep-sleep on` again to check for the charger warning. Neither the 13-inch M5 Air nor the 13-inch M2 Air has been tested on Omarchy yet (each rests on its 15-inch sibling, plus Aurora's own runs for the 13-inch M2 Air).

With an SD card mounted in the built-in slot, the Mac sleeps lightly instead, because deep sleep has disconnected a mounted card on an M4 Max and lost writes that were still pending. Omarchy mounts a card in the slot by itself when you log in, so a card left there means light sleep every time. Eject the card to sleep deeply again. From linux-aurora 7.3.0-22, the kernel chooses light sleep if deep sleep would disconnect a USB disk in use; from 7.3.0-23 it does the same for disks on internal PCIe links, such as the built-in SD card reader. On earlier kernels, eject the disk before the Mac sleeps.

With Touch ID on, its driver makes deep sleep available without this option, and the table does not apply. The 15-inch and 13-inch M2 MacBook Airs are exceptions: on 13.5 OS firmware they stay off until you turn deep sleep on in the same way on 7.3.0-23, and turn on by default from 7.3.0-24 once the device tree carries the MagSafe charger fix. So do the 14-inch and 16-inch M1 Max (where deep sleep is on by default from 7.3.0-23 and 7.3.0-24 respectively). The 13-inch M2 MacBook Pro stays in suspend-to-idle for now. M2 MacBook Airs on 27.x OS firmware already sleep deeply by default with Touch ID on, and keep doing so. These models use suspend-to-idle until `uname -r` shows 7.3.0-22 or newer, even if you set `mem_sleep_default=deep`, because older kernels have a known fault in their deep sleep: the 13-inch and 15-inch M4 MacBook Air and 14-inch M4 MacBook Pro can lose the keyboard and trackpad, and the M2 MacBook Airs, 13-inch M2 MacBook Pro, 14-inch and 16-inch M2 Pro and 14-inch and 16-inch M2 Max can restart if the charger changes while they fall asleep. The 15-inch and 13-inch M5 MacBook Air (`apple,j815`, `apple,j813`) use suspend-to-idle with Touch ID on until `uname -r` shows 7.3.0-24 or newer and the device tree carries the MagSafe charger fix (even with `mem_sleep_default=deep`), because without that fix the MagSafe charger can drop out in deep sleep and wake the Mac repeatedly. The 2020 M1 MacBook Air (`apple,j313`) and 13-inch M1 MacBook Pro (`apple,j293`) use suspend-to-idle with Touch ID on when their system firmware is older than 27.0 or unknown (even with `mem_sleep_default=deep`), because deep sleep can fail to wake before 27.0 ([aurora-silicon/linux#8329](https://github.com/aurora-silicon/linux/issues/8329)). The 14-inch and 16-inch M4 Pro (`apple,j614s`, `apple,j616s`) use suspend-to-idle with Touch ID on until `uname -r` shows 7.3.0-24 or newer (even with `mem_sleep_default=deep`), because older kernels can lose the keyboard and trackpad after a deep sleep ([aurora-silicon/linux#7901](https://github.com/aurora-silicon/linux/pull/7901)). Touch ID itself is not affected, and other Macs with Touch ID keep their sleep mode. On a kernel Omarchy can't identify as its own `linux-aurora`, the version checks for known faults leave Touch ID owners' sleep mode alone. The model restrictions still apply to the M2 Airs outside 27.x, the 13-inch M2 MacBook Pro and the 14-inch and 16-inch M1 Max. They use light sleep even if you created the opt-in file, unless you explicitly selected `mem_sleep_default=deep`. Without Touch ID, deep sleep stays unavailable on Macs that require a minimum kernel. To choose suspend-to-idle yourself, add `mem_sleep_default=s2idle` to the kernel command line. When Omarchy checks whether you opted in to deep sleep, it reads [the last nonempty value before `--`](#m1-pro-macbooks-suspend-to-idle). On Macs that keep the kernel's choice, a typo such as `s2dle` leaves an earlier `deep` in effect.

The microphone option is for the M1 MacBook Air only, with any OS firmware and kernel.

Check the board with `tr '\0' '\n' < /proc/device-tree/compatible` and the OS firmware with `tr -d '\0' < /proc/device-tree/chosen/asahi,os-fw-version`. For the system firmware build, run `tr -d '\0' < /proc/device-tree/chosen/aurora,iboot1-version`. If that file is missing or unreadable, run `tr -d '\0' < /proc/device-tree/chosen/asahi,iboot1-version` instead. System firmware 27.0 starts at `mBoot-20457.1.29`. The separate `asahi,system-fw-version` property can read `unknown` on macOS releases newer than the boot loader's table. Older kernels can restart an M1 MacBook if the charger changes while it falls asleep, or leave an M4 MacBook's keyboard and trackpad dead after waking. Sleep also needs a kernel that offers `deep` in `/sys/power/mem_sleep` and a boot loader that supplies `/chosen/aurora,s2r-mailbox`. It leaves `mem_sleep_default=s2idle` on the kernel command line alone.

On a 13-inch M1 MacBook Pro (J293) with system firmware older than 27.0 or unknown, an earlier opt-in can leave deep sleep active after an upgrade even though `omarchy-mac-deep-sleep status` reports it unavailable. Run `omarchy-mac-deep-sleep off` before the Mac next sleeps, or restart it, to apply the new firmware check.

Where deep sleep is off until you turn it on, run `omarchy-mac-deep-sleep on` and restart. On an M2 MacBook Air with Touch ID on, if you selected deep sleep by hand in `/sys/power/mem_sleep`, run `omarchy-mac-deep-sleep on` to keep it after a restart. For the microphone, create its file and restart:

```bash
sudo install -d /etc/omarchy-mac
sudo touch /etc/omarchy-mac/m1-microphone
```

Both options share one driver. On the Air, a microphone-only load (with deep sleep turned off, or on older system firmware or another OS firmware or kernel) keeps the Mac in suspend-to-idle (`s2idle`). If you choose both options on an Air whose firmware or kernel is not in the table, Omarchy selects `s2idle` even if a conflicting loader prevents microphone startup. Deep sleep can also bring the microphone to life. The service restores `deep` only after it verifies that the enclave key store is open and xART writes are disabled. If anything prevents that, the Mac uses `s2idle` until you fix the cause and restart. Any Mac that uses deep sleep, with or without these options or Touch ID, also changes to `s2idle` until the next restart after three failed sleeps in a row, unless you set `MemorySleepMode=deep` in systemd. To try deep sleep again sooner, run `echo deep | sudo tee /sys/power/mem_sleep`. A custom `MemorySleepMode=` in systemd can override that choice when you suspend.

Check the startup result with `journalctl -b -u omarchy-mac-sep-readonly`. After opening the lid, run `journalctl -b -k -g 'PM: suspend entry|PM: suspend exit|SEP has no prepared|no SEP has a sleep request|back from sleep, boot object|t6041-sleep.*wake source'`. Pair each `suspend entry` with the next `suspend exit`. If a `deep` attempt ends early, look for a new `suspend entry (s2idle)`. The Mac may have slept lightly until you opened the lid. To check for deep sleep throughout, look for a `suspend entry (deep)` and matching exit that span the time the lid was closed. Between them, look for an increase in `boot object resumes` (on M4 Max, look for a `wake source` from `t6041-sleep` instead). If the Secure Enclave refused the request or the resume message is missing, deep sleep is unconfirmed. The selected mode and the entry line only tell you what was requested. The Secure Enclave's `diag/sleeps` counter includes aborted attempts.

For a summary, run `omarchy-mac-deep-sleep last` after opening the lid. It checks the latest suspend in this boot’s kernel journal. Compare the start and end times with the time you closed and opened the lid. If the Mac wakes briefly from deep sleep, the command reports the next attempt separately, including any fallback to light sleep (`s2idle`). A missing resume message alone leaves that retry unconfirmed. On `linux-aurora` 7.3.0-24, the command checks for an increase in the sleep controller’s resume count on every supported model except M4 Max, where it checks for the controller’s wake source. Without a matching suspend entry and exit, deep sleep remains unconfirmed.

If verification fails after the driver loads, or another tool reloads the driver, restarting the service can leave the Mac in `s2idle` with a warning. Check the log, disable any competing loader and restart the Mac before trying again. If the service failed before it loaded the driver, `sudo systemctl restart omarchy-mac-sep-readonly` is enough once the cause is fixed.

**If the Mac restarted instead of waking**, or its battery ran empty in a deep sleep, it uses suspend-to-idle from then on. A notification says so at the next login, and `omarchy-mac-deep-sleep status` shows it later. On supported Macs, run `omarchy-mac-deep-sleep on` and restart to try again. If another tool started the Secure Enclave on an unsupported Mac, `on` leaves the protection in place. A new kernel release allows another try on any Mac. A rebuild of the same release doesn't. `MemorySleepMode=deep` in systemd overrides this.

**To turn deep sleep off**, whatever turned it on, run `omarchy-mac-deep-sleep off`. It takes effect at once. On supported Macs, `omarchy-mac-deep-sleep on` requests deep sleep for the next restart. A kernel can list `deep` but keep `s2idle` selected. If Omarchy can't select `deep`, the command says why. Check `omarchy-mac-deep-sleep status` after restarting.

If another tool started the Secure Enclave, `on` refuses and leaves the off switch in place. A Mac that sleeps deeply by default can still undo the switch if neither `/etc/omarchy-mac/sep-deep-sleep` nor `/etc/omarchy-mac/m1-microphone` asks Omarchy to start the driver too. To hand control back to the other tool, remove `/etc/omarchy-mac/no-deep-sleep` and any such opt-in files, then restart.

The off switch is the file `/etc/omarchy-mac/no-deep-sleep`. It wins over the options here, Touch ID, `mem_sleep_default=deep` and `MemorySleepMode=deep`. If you create the file by hand instead, it applies from the next sleep that systemd starts, which includes closing the lid. Tools that put the Mac to sleep in another way, such as `rtcwake`, use the mode already selected, and the SD card check doesn't cover them.

To undo the microphone option (which `omarchy-mac-deep-sleep off` leaves enabled), remove its file with `sudo rm /etc/omarchy-mac/m1-microphone` and restart.

### M1 Pro MacBooks: suspend-to-idle

On the 14-inch and 16-inch M1 Pro MacBook Pro (`apple,j314s` and `apple,j316s`), entering deep sleep can restart the Mac and lose unsaved work. Omarchy puts these Macs to sleep with suspend-to-idle (`s2idle`) instead. It sets this at every boot, and when `omarchy-mac` is installed or updated. The Mac sleeps and wakes the same way, but uses more battery while asleep. This M1 Pro policy leaves other Macs alone.

Check the mode in use with `cat /sys/power/mem_sleep`. The brackets mark the current one. Writing `deep` there by hand lasts only until the next restart or `omarchy-mac` update, both of which choose suspend-to-idle again unless you opt in as below.

To keep the kernel's deep sleep anyway, create the opt-in file and restart. This file alone gives no permission to load the Secure Enclave driver. The 8-core 14-inch model with 13.5 OS firmware needs only the file for [read-only startup](#read-only-secure-enclave-startup), not this one. Successful tests used the built-in display only. Disconnect external displays before the Mac sleeps. The 10-core model can restart even with the driver running.

```bash
sudo install -d /etc/omarchy-mac
sudo touch /etc/omarchy-mac/m1-pro-deep-sleep
```

`mem_sleep_default=deep` on the kernel command line opts in the same way. Omarchy uses the last nonempty value of `mem_sleep_default` or `mem-sleep-default` before `--`. Arguments after `--` go to the init process. With Touch ID on, the 8-core 14-inch model needs one of these two for deep sleep; `omarchy-mac-deep-sleep off` and `on` then turn it off and back on, without creating either. The opt-in takes effect only if the Secure Enclave driver is bound when Omarchy checks at boot or after an update (`ls /sys/bus/platform/drivers/apple_sep/` lists a `.sep` device). Without the driver, older kernels could restart the Mac on entering deep sleep. From linux-aurora 7.3.0-22 the kernel falls back to suspend-to-idle in that case. Omarchy also selects suspend-to-idle when the driver is missing and says so in `journalctl -b -u omarchy-mac-m1-pro-sleep`. The boot check runs after both driver startup services, so a driver you load by hand later in the boot does not count. A 10-core M1 Pro (`nproc` prints 10) booting the macOS 13.5 stub has restarted on deep sleep even with the driver bound. On other stubs, a 10-core M1 Pro has passed only with no display on. `tr -d '\0' < /proc/device-tree/chosen/asahi,os-fw-version` prints the stub's version. After an opt-in, that journal also shows a warning for each of these cases that applies. To go back to suspend-to-idle, remove the file, and `mem_sleep_default=deep` from the kernel command line if you added it, then restart.

A `MemorySleepMode=` you set in `/etc/systemd/sleep.conf.d` still applies when the Mac goes to sleep, without these warnings.

### M3 MacBook Air

On an M3 MacBook Air, 13-inch or 15-inch, m1n1 hands the built-in display and the GPU to Linux on every boot, as on M1 and M2 Macs, once `pacman -Q m1n1-aurora` reports 1.6.1.aurora21-1 or newer. Nothing in `/etc/m1n1.conf` is needed for that: m1n1 applies these defaults itself.

```
chosen.asahi,t8122-dcp=1
chosen.asahi,t8122-gpu=1
chosen.asahi,t8122-gpu-power-standin=1
chosen.asahi,t8122-gpu-fuse-leakage=1
```

The first line is the display, and the others start the GPU with its power settings. m1n1 starts the GPU only on the macOS GPU firmware it knows, and leaves it off otherwise. Hardware graphics also need the Aurora kernel and Mesa that use it: until both are installed the desktop renders in software, which is slow. An M3 Pro MacBook Pro, 14-inch or 16-inch, gets its built-in display and GPU the same way, from the defaults `chosen.asahi,t6030-dcp=1` and `chosen.asahi,t6030-gpu=1`.

To keep the GPU off, add `chosen.asahi,t8122-gpu=0` to `/etc/m1n1.conf` (`chosen.asahi,t6030-gpu=0` on an M3 Pro); to keep the display with m1n1 too, add `chosen.asahi,t8122-dcp=0` (`chosen.asahi,t6030-dcp=0`). `chosen.asahi,m3-defaults=0` turns all of these defaults off. Then run `sudo update-m1n1` and reboot. Omarchy never changes a line you set. With an older `m1n1-aurora`, 1.6.1.aurora20-4 or newer, Omarchy still adds the four lines above to `/etc/m1n1.conf` at install and at the first update that finds them missing, and adds no GPU lines while the display line is 0 or any `chosen.asahi,t8122-gpu` line of your own is there. Once `m1n1-aurora` 1.6.1.aurora21-1 is installed it removes the lines it added, and keeps any you wrote.

USB-C and DisplayPort external displays stay off on an M3 Air for now, since the display handoff covers only the built-in one. With an older `m1n1-aurora`, 1.6.1.aurora20-3 included, the display line black-screens the Mac at boot. If that happens, remove it from `/etc/m1n1.conf` and run `sudo update-m1n1` again from a shell on this install that doesn't need the display, such as SSH if you set it up beforehand.

Anything marked work in progress there, Thunderbolt device support among them, is work in progress here too. The Aurora kernel adds the display, camera and USB4 work described above.

### M4 Macs (edge testers)

The installer does not admit M4 Macs. On an M4 MacBook (`apple,t8132`), the Aurora kernel hands the built-in display to Linux only with two kernel options, and the GPU starts only once that display is there:

```
apple_dart.j713_dcp=1 apple_dart.j713_display=1
```

This applies to the M4 laptops: the MacBook Pro 14" and the MacBook Air 13" and 15". On the M4 Mac mini and iMac, Aurora's device tree leaves the built-in display path disabled, so the options change nothing there.

When the running kernel has these options, Omarchy adds both to `GRUB_CMDLINE_LINUX` in `/etc/default/grub` at install, which feeds Limine and GRUB alike. A kernel without them gets nothing. To keep the display with the boot loader, set `apple_dart.j713_dcp=0` in `/etc/default/grub` and run `sudo omarchy-mac-boot-update`; Omarchy then adds neither option and never changes the one you set.

On the 14-inch M4 MacBook Pro (`apple,j604`), Touch ID is offered through the experimental consent flow once both the booted device tree and the running kernel's `t8132-j604.dtb` mark its R3 sensor (`apple,mesa-r3-fingerprint`), carving `apple/mesacal-j604.bin` from the iBoot System Container without a sealed sensor root key.

### M5 Macs (edge testers)

On an M5 Mac (`apple,t8142`, including J813, J815 and J704), Omarchy adds `arm64.nomte` to disable the ARM64 Memory Tagging Extension (MTE) until it has been tested on that chip. On an existing install, run `sudo omarchy-lifecycle-dispatch setup-boot` on the Mac and reboot. This saves the flag in `/etc/default/grub` for both boot loaders, including GRUB recovery entries. Limine also picks it up on the next UKI rebuild on the running Mac, and offline repairs, including rerunning setup in a chroot, keep an `arm64.nomte` flag already recorded in `/etc/default/limine`. The first kernel on a fresh image boots before setup runs. M5 Pro and Max Macs (`apple,t6050`) and M1–M4 Macs get no extra flag.

On an M5 Mac (`apple,t8142` or `apple,t6050`) whose boot loader handed the internal display controller over, `omarchy-mac` ships a systemd user-environment generator (`/usr/lib/systemd/user-environment-generators/60-omarchy-mac-m5-display`) that sets `AQ_DRM_DEVICES=/dev/dri/by-path/platform-display-subsystem-card`, `AQ_NO_MODIFIERS=1`, and `MESA_LOADER_DRIVER_OVERRIDE=zink` for graphical user sessions so Hyprland scans out on the `apple-drm` display card and renders OpenGL over Vulkan through Zink. Without a display handoff (such as `simpledrm`), or on M1–M4 Macs, the generator emits nothing.

Any of those variables already set in `~/.config/environment.d/` (including set to an empty value) takes precedence over the generator. To disable the generator across upgrades, link `/etc/systemd/user-environment-generators/60-omarchy-mac-m5-display` to `/dev/null`. Changes take effect on the next login; running sessions keep their current environment. To undo a custom override or mask, remove it and log back in.

### Experimental J514C login

The 14-inch M3 Max J514C is admitted but untested. On a J514C/T6031 install whose boot loader handed the native display and GPU over, the login manager waits for them before opening the login screen, for up to 30 seconds plus at most 10 seconds for device events to settle. If either device stays unavailable, login still proceeds for diagnosis. This wait runs automatically and needs no enable parameter; it changes no graphics driver setting.

### M5 Pro MacBook Pro 16-inch (bring-up)

The installer does not admit the 16-inch MacBook Pro with the M5 Pro (`apple,j716s`, `Mac17,8`, SoC T6050). The audio, display, backlight and Wi-Fi notes below come from one owner's bring-up outside Omarchy, without `omarchy-mac` or `omarchy-mac-boot`.

The speaker no-suspend rule keeps the jack and speakers on `AppleJ716` open and leaves the separate microphone card alone. The microphone card is `AppleJ716Mic` from aurora12, `AppleJ716HPAI` on earlier kernels and `AppleJ716AOP` on the bring-up driver. The microphone mapper counts it as the array when asahi-audio's rules name it.

The 16-inch notch entry is its panel's size (3456×2234) and applies while the kernel names the panel's connector eDP, which depends on the device tree. The passphrase-prompt backlight rule matches its `kbd_backlight` LED, which is bound to `leds_pwm` there as the rule requires (the rule itself has not run there). Wi-Fi resume recovery stays off on its N1.

On a J716s already running Omarchy, `omarchy-mac` offers experimental Touch ID setup with the owner's consent. A [separate J716s test](https://github.com/omacom/omarchy-mac-pkgs/pull/375) reported enrollment, matching, restored enrollment after a restart and lock-screen unlock. Setup rebuilds missing `apple/mesacal-j716s.bin` and `apple/msrk-j716s.bin` files from this Mac's `00006050` factory records. When the installer leaves those records out, `linux-aurora` 7.3.0-12 or newer reads them directly.

## Reporting a problem

Open an issue on [omacom/omarchy-mac-pkgs](https://github.com/omacom/omarchy-mac-pkgs/issues), or on [omacom/omarchy-mac-installer](https://github.com/omacom/omarchy-mac-installer/issues) for the macOS installer app. For a desktop stuck on software rendering (`llvmpipe` or `softpipe`), include the output of `omarchy-mac-gpu-check` (or `sudo omarchy-mac-gpu-check` if kernel logs require root). If it reports that the Apple GPU is waiting for a device dependency, save the report and the current kernel log (`journalctl -b -k`, or `sudo journalctl -b -k` if access is restricted) before rebooting.

On an installed Mac, run `omarchy-mac-info` and review the output before you paste it into the issue. It shows the model, board, chip, platform, channel, firmware, running kernel and installed package versions. Keep the full board code, including any trailing letters. They distinguish models such as `apple,j316s` (M1 Pro) and `apple,j316c` (M1 Max).

The report shows which versions of both boot stages the Mac used at startup. The running kernel can differ from the installed one until you restart.

The report lists custom repositories as `other`, needs no administrator access and stays on your Mac. Use `omarchy-mac-info --json` for the same details in JSON.

If your package predates the command, collect the details with these commands and remove any private repository names before sharing them.

```bash
uname -r
cat /proc/device-tree/model
tr '\0' '\n' </proc/device-tree/compatible
omarchy-hw-platform
pacman -Q omarchy omarchy-settings omarchy-mac omarchy-mac-boot linux-aurora m1n1-aurora uboot-asahi
pacman-conf --repo-list
```

For an update that stopped, add the update output and `/var/log/pacman.log`. For an installer that stopped, add the app's log folder under `~/Library/Logs/`.

Never post passwords, Wi-Fi credentials, private keys or complete connection profiles.
