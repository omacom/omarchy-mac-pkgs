---
title: What is on the disk
description: The packages on an installed Mac, how Mac-only code stays on Macs, and how to override a Mac default.
section: How it is built
---

An installed Mac is an upstream Omarchy installation plus two Mac packages and the Apple boot chain. The file layout is upstream's, described in the Omarchy repository's [file-layout.md](https://github.com/omacom/omarchy/blob/quattro/docs/file-layout.md).

## Packages

| Package | Contents |
| --- | --- |
| `omarchy-settings` | `/etc/skel`, `/etc` drop-ins, boot loader and snapper configuration, the Plymouth theme and the login screen (SDDM's theme, or greetd's since omacom/omarchy#20404), branding. One aarch64 build that picks the Apple profile at runtime. |
| `omarchy` | The `omarchy-*` commands, install scripts, migrations, themes and the Quickshell desktop |
| `omarchy-mac` | Microphone mapping, Wi-Fi resume recovery, the iwd Wi-Fi backend for NetworkManager, the notch setting, the Electron software GL wrappers (when the runtime has their helpers), browser decode flags |
| `omarchy-mac-boot` | Initramfs fragments, vendor firmware hooks, first-boot and encryption units, Limine and U-Boot deployment, boot verification |
| `linux-aurora` | The kernel and the device trees. `linux-aurora-headers` adds the headers when a DKMS module needs them. |
| `m1n1-aurora`, `uboot-asahi` | The boot stages between Apple's firmware and Limine |
| `limine`, `limine-mkinitcpio-hook`, `limine-snapper-sync` | The boot loader, unified kernel images and snapshot entries |
| `omarchy-keyring` | The pacman keys for `[omarchy]`, upstream's package unchanged |

Package lists are composed from a base, an architecture and a platform. Only the Apple profile adds the Asahi repositories and the Apple packages.

## Mac code stays on Macs

One detector, `omarchy-hw-platform`, answers `aarch64-apple`, `aarch64` or `x86`; a Snapdragon laptop is `aarch64`. It reads the device-tree identity, falls back to what the kernel reports, and fails rather than guess when the evidence contradicts itself. Every Mac-only step asks it, through its Apple predicate, and Mac services check again when they start, so nothing Apple-specific runs on x86 or on another ARM machine such as a Snapdragon laptop.

A pacman hook in `omarchy-settings` refuses a transaction that would install a package tagged for another platform. Image builds declare their target platform in a manifest rather than reading the build machine, and live system changes ignore environment overrides.

## Overriding a Mac default

`omarchy-mac` installs its static defaults where each tool keeps vendor configuration: `/usr/lib/NetworkManager/conf.d`, `/usr/lib/systemd`, `/usr/lib/udev/rules.d` and `/usr/share/wireplumber/wireplumber.conf.d`. A file of the same name under `/etc`, or in your own configuration, takes precedence, and updates never rewrite it. Services you mask stay masked. For kernel-dependent modprobe options (`/etc/modprobe.d/asahi-notch.conf` on kernels whose `appledrm` exposes `show_notch`, and `/etc/modprobe.d/omarchy-mac-touchid.conf` for `apple_sep` parameters the installed kernel declares), `omarchy-mac` manages only its own generated files and leaves administrator edits and symlinks alone. On Linux 7.3+ kernels without `appledrm`'s `show_notch` parameter, `94-omarchy-mac-notch.rules` sets `/sys/class/drm/card*-eDP-*/notch` to `shown` where the driver exposes it; masking `/etc/udev/rules.d/94-omarchy-mac-notch.rules` (or keeping an opt-out in `/etc/modprobe.d/asahi-notch.conf`) stops `omarchy-mac` from writing `shown`. Opt-outs placed in other `modprobe.d` files or on the kernel command line (`appledrm.show_notch=0`) are not read on 7.3+ kernels without `show_notch`, so mask `/etc/udev/rules.d/94-omarchy-mac-notch.rules` (or use `/etc/modprobe.d/asahi-notch.conf`) there instead.

### SSD trim and Btrfs discard

Trimming tells an SSD which blocks are free. If `fstrim.timer` is enabled, the Mac schedules a trim shortly after boot and once a day instead of once a week. When `/etc/fstab` has entries, the stock service trims only eligible mounted filesystems listed there. A drive mounted from the file manager without an entry is skipped. To restore the weekly schedule, link `/etc/systemd/system/fstrim.timer.d/10-omarchy-mac.conf` to `/dev/null` and reboot. To stop scheduled trims now and on future boots, run `sudo systemctl disable --now fstrim.timer`. A trim already running can finish.

Btrfs also tells the drive about freed blocks in the background. At boot, the Mac removes the rate and size limits on these discards for mounted Btrfs filesystems backed entirely by Apple NVMe drives. To keep the kernel defaults, run `sudo systemctl mask omarchy-mac-btrfs-discard.service` and reboot. On an encrypted volume, both kinds of discard need the encrypted mapping to pass them through.

## Things not to do

- Do not replace a package from `[omarchy]` with an AUR build of the same software. It moves the Mac outside the qualified set and can block later updates.
- Do not reboot during or after a failed package transaction or a failed boot verification. Keep the output and `/var/log/pacman.log`, and [report it]({{page:hardware}}#reporting-a-problem).
- Do not hand-edit the Limine configuration or the files on the EFI system partition. The next boot verification will refuse the update.
- Do not install another kernel alongside `linux-aurora`. It is the only kernel the boot chain is qualified with.
