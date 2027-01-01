---
title: Boot chain
description: From Apple firmware to the Omarchy root, and what omarchy-mac-boot adds to the initramfs.
section: How it is built
---

An Apple Silicon Mac has no UEFI of its own. Everything up to U-Boot is Apple's firmware and the Asahi Linux project's boot stages. Omarchy's part starts at the boot loader, Limine, the same boot loader x86 Omarchy uses.

{{diagram:boot-chain}}

## Stages

| Stage | Package | What it does |
| --- | --- | --- |
| iBoot | Apple firmware | Enforces the boot policy set in recoveryOS and starts the chosen boot object |
| m1n1 | `m1n1-aurora` | Asahi's m1n1 built for the Aurora kernel, with the Omarchy boot logo. Stage 1 is the boot object iBoot starts; stage 2 initialises the hardware Apple's firmware leaves alone and passes the device tree on. An M4 or later boots a confined stage 2, `m1n1/boot-ctxr.bin`. |
| U-Boot | `uboot-asahi` | The UEFI implementation on Apple Silicon, built with a silent console: no banner, no logo, no boot delay. Loads the boot loader from the EFI system partition. |
| Boot loader | Limine | Loaded from the EFI system partition. Lists one entry per kernel and per snapshot. |
| Kernel and initramfs | `linux-aurora`, `omarchy-mac-boot` | A systemd initramfs built by mkinitcpio, carrying the vendor firmware and the Apple input drivers, bundled with the kernel as a unified kernel image |
| Root | Omarchy | A btrfs root on the `@` subvolume, with snapper snapshots and, optionally, LUKS |

## Limine

- U-Boot loads Limine from `EFI/BOOT/BOOTAA64.EFI` on the EFI system partition.
- `limine-mkinitcpio-hook` builds a unified kernel image on every kernel or initramfs change and keeps it on the EFI system partition, where U-Boot can reach it.
- `limine-snapper-sync` lists snapper snapshots in the boot menu, and `omarchy-snapshot restore` restores one. See [Snapshots and recovery]({{page:snapshots}}).
- The menu the user sees is Limine's, the same as on x86 Omarchy.
- The kernel command line starts with the `root=UUID=` line `omarchy-mac-limine-cmdline` derives from `/etc/default/grub` into `/etc/default/limine`, and the drop-ins in `/etc/limine-entry-tool.d/` add theirs. That file keeps one `KERNEL_CMDLINE[default]` line, the Mac's: at the next boot entry rebuild, any other line there that names no `root=` moves to the drop-in `90-owner-cmdline.conf`, a line set with `=` becoming `+=`, so it keeps working. Words that choose or unlock the root filesystem (`rootflags=`, `rootfstype=`, `cryptdevice=`, and every `rd.luks` and `luks` word, such as `rd.luks.options=`, which would replace the root's `tries=0`), quoted or not, are left out of the moved line, since they belong in `/etc/default/grub`; a line where single quotes or backslashes hide one stays out whole. A line that names `root=` is taken as an older Mac line and replaced, so words added to the Mac's own line are lost without a notice; the words a second such line or a left-out word loses are printed. Activating Limine again (`setup-boot`) writes the file afresh and moves nothing, so a drop-in of your own is the safer place to start. Drop-in words reach Limine's entries only; GRUB, the fallback, boots without them. Both carry Omarchy's quiet boot words (`loglevel=0`, `systemd.show_status=false`). For verbose boot messages, add a drop-in whose name sorts before `omarchy-defaults.conf`, since a later word wins and later drop-ins' words come first: `echo 'KERNEL_CMDLINE[default]+=" loglevel=7 systemd.show_status=true"' | sudo tee /etc/limine-entry-tool.d/00-boot-logs.conf`, then `sudo omarchy-mac-boot-update`. The splash still covers them; press Esc at it to see them.

GRUB stays only as a recovery fallback while older Macs are moved over. New installs never boot through it.

## The kernel

There is one kernel, `linux-aurora`, built in omarchy-pkgs from a pinned commit of [aurora-silicon/linux](https://github.com/aurora-silicon/linux). It provides `linux-asahi`, so nothing above the kernel cares about the name, and it does not provide `linux`, so it never replaces another aarch64 machine's kernel. Kernel tooling finds kernels by their package base, not by what they provide.

## Initramfs

The initramfs is systemd-based. Omarchy sets the platform's baseline of mkinitcpio hooks, and `omarchy-mac-boot` adds Apple fragments on top, in order, rather than overwriting it. The fragments only apply on an Apple Silicon Mac:

- `MODULES` entries for the Apple keyboard and trackpad drivers and `dwc3-apple`, whose USB role switch the Type-C controller needs to bring up keyboards and displays on Type-C ports before the passphrase prompt, added only when the target kernel really has them as modules, so a kernel that builds a driver in does not break a later `mkinitcpio -P`;
- `apple_pmp`, the power management coprocessor's driver, on the same terms, so an encrypted root does not wait 20 seconds for it before the passphrase prompt;
- the display gate's Type-C, crossbar and DisplayPort drivers, on the same terms, so an external display works on a first boot or after a slow passphrase;
- `pwm-apple` and a udev rule, so the keyboard backlight is on at the passphrase prompt;
- a vendor firmware service that copies Apple firmware onto the root, and a second copy before `cryptsetup-pre.target` on encrypted Macs, so Wi-Fi and input work at the passphrase prompt;
- a Plymouth drop-in, so the passphrase prompt is graphical;
- the `kmod-static-nodes` ordering fix that btrfs roots need on Apple hardware.

## Encryption

The conversion service runs in the initramfs before `cryptsetup-pre.target`, `systemd-cryptsetup@*.service` and `sysroot.mount`, so any conversion, crash recovery or temporary-key open runs before `sd-encrypt` unlocks the root or prompts for a passphrase. It shrinks the file system, re-encrypts it in place, grows the LUKS volume and btrfs file system to fill the partition and drops `x-systemd.growfs` from `/etc/fstab` (so later boots do not run `systemd-growfs` against the keyring-backed LUKS2 volume), then regenerates the boot entries and the initramfs with `sd-encrypt`. Upgrading `omarchy-mac-boot` on an encrypted Mac installed earlier drops `x-systemd.growfs` from `/` in `/etc/fstab` as well, leaving unencrypted installs and pending first boots alone. Encrypted roots default to unlimited disk passphrase attempts (`tries=0`, keeping any owner-configured `tries=` or initramfs crypttab entry via `/etc/crypttab.initramfs` or `/etc/crypttab` `x-initrd.attach`) so wrong passphrases re-prompt instead of stalling; if `systemd-cryptsetup@root.service` still exits with an error, `omarchy-mac-unlock-failed.service` stops the boot progress bar and writes a restart/details message to the splash and console. The splash shows its progress on the Omarchy theme's bar with one status line under it, and first-boot setup carries the same bar on to the end. The Mac's initramfs copy of the theme carries an addendum for this, which the installed theme leaves alone; on every Mac boot it also centres Plymouth's status messages under the bar instead of the top-left corner (moving them above the logo when a short display leaves too little room below the bar), sizes the font for the narrowest active display (stepping up for Retina panels), wraps long diagnostics onto centred lines so they stay readable, and re-renders when displays arrive or change size. The next boot unlocks the volume with the owner's password. The unit converts only a fresh image, whose `/var/lib/omarchy/mac-first-boot` holds both the first-boot marker `pending` and the image's `deferred-steps` file; an installed Mac that gains the unit through an update has neither and is left alone. On a fresh image it converts unless `/boot/efi/omarchy/install.conf` sets `encrypt=0`, and a missing file means encrypt. The decline is recorded as `phase=declined` in `/boot/omarchy/encrypt.state`, so it outlives that file and a factory reset. Every image gives its ESP and Boot partition the same UUIDs, so on a Mac with a second install the unit reads `install.conf`, the journal and the temporary key only from the install the Mac booted: the ESP the device tree names (`asahi,efi-system-partition`), the Boot partition that starts right after it on the same disk and the root after that, with the Boot partition mounted read-only without replaying its journal until the command line and the journal's partition agree with that root, then mounted read-write, which replays only its own journal. With the ESP named it never falls back to another install's Boot partition, and it waits up to 30 seconds for that ESP to appear. When it cannot tell which install booted, for example two installs and no ESP in the device tree, that ESP's PARTUUID on two partitions, or image partitions present but not the named ESP, it stops without mounting or writing either install. The first-boot command line names the Boot partition holding the temporary key by its PARTUUID (`rd.luks.key=…:PARTUUID=<Boot>`) rather than the shared UUID, after the same proof; provisioning's restore after a failed rebuild and the factory reset use that rule for `/boot`, and the reset refuses before changing anything when it cannot prove `/boot`. [Encryption and passwords]({{page:security}}) covers what the owner sees.

After an interrupted conversion, the initramfs authenticates the saved key, preserves the pre-repair LUKS2 header on Boot, and runs cryptsetup's crash recovery before resuming. If conversion finished before its journal could advance, it authenticates the completed volume and finishes the boot setup without starting another conversion. The pre-repair header is forensic evidence only: it must never be restored automatically after encrypted data has moved. It and any interrupted temporary copies are shredded and removed after the completed-conversion state is safely recorded, before owner setup replaces the temporary key. A retry removes a stale staging name before creating its replacement.

Conversion stages, command exit status and non-progress diagnostics are retained in the bounded, root-only `/boot/omarchy/encrypt.log`. Logging failures never interrupt conversion. An unexpected hardware reset may leave only the last completed stage; the log does not prove what caused that reset.

## Boot verification

After an update that touches the boot path, `omarchy-mac-boot` checks the kernel, the initramfs hooks, the device trees, the m1n1 payload and the Limine entries against what the installed packages say they should be. A mismatch stops the update before it offers a reboot. Hand-editing any of those files makes the next check fail, which is the point.

On a Mac with stock `update-m1n1`, Omarchy builds stage 2 with just your Mac's device tree when it finds a single match and no overlay targets it. On T8132 Macs, stage 1 can run out of space loading all the trees. If the first upgrade leaves the old image in place, the boot check asks you to rebuild it before rebooting. Run the commands it prints to refresh `boot.bin` and, where present, `boot-ctxr.bin`, then run `omarchy update` again.

On a Mac whose `update-m1n1` is Aurora's, which builds m1n1 stage 2 with its `bootchain.py`, the check asks `bootchain.py` for the image it would build and compares that with the ESP: `m1n1/boot-ctxr.bin` on an M4 or later, whose aura stage 1 is a Mach-O object, else `m1n1/boot.bin`. Aurora tries a changed stage 2 once before it replaces the working one. An update that leaves such a trial armed, of exactly the image the check expects, passes, and so does the trial's own boot until it is committed. A trial that fell back, is stale or was left behind without its marker is reported, and `M1N1_UPDATE_DISABLED` in `/etc/default/update-m1n1` fails the check there, since it also stops Aurora committing or rolling back a trial.
