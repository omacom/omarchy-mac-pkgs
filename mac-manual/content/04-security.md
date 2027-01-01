---
title: Encryption and passwords
description: Disk encryption on a Mac, the first-boot re-key, password changes, a forgotten password and resetting a Mac.
section: Using it
---

Encryption on a Mac is chosen in the installer and carried out on the Mac's first boot. The result is the same LUKS root an x86 Omarchy install has, unlocked with your own password. [Security](https://omarchy.org/manual/security/) in the Omarchy manual covers the rest.

## Turning it on

Choose encryption in the installer. The image is written unencrypted, with a temporary install key for the first boot. On that boot, from the initramfs and before the root is mounted, the root file system is converted to LUKS in place: it is shrunk, re-encrypted and its boot entries and initramfs are rebuilt to unlock it. The conversion keeps a recovery journal on the boot partition, so an interrupted conversion can be picked up again.

The first boot encrypts unless the installer recorded that you said no. The installer leaves that choice on the EFI system partition, and if it is missing the first boot encrypts. A no is kept on the boot partition, so it holds through a factory reset. Only the first boot of a freshly written image converts, so a Mac that is already installed is never touched.

## First boot: your password

Owner provisioning then asks for your name and password, as on x86. On an encrypted Mac it also makes your password the disk password and removes the temporary install key, so no key from the image can unlock your disk. As on x86, that one password unlocks the disk and logs in your account and root; there is no separate recovery key.

The next boot unlocks the disk with your password. At the prompt the built-in keyboard and trackpad work, because their drivers are loaded early in the initramfs. A Bluetooth keyboard does not, just as on x86: use the built-in keyboard or a wired one. By default, a wrong password simply prompts again without a three-attempt lockout; if disk unlock exits with an error (for example under an owner-configured retry limit), the splash stops its progress bar and shows an error message on the splash and console instead of hanging silently.

## Changing passwords

Change passwords under _Update > Password_ in the Omarchy menu, as on x86. On a Mac your disk password and your login password start out the same, but each changes on its own: _Drive Encryption_ changes only the disk password, and _User_ only the login password. A disk password change is recorded step by step, so an interruption resumes rather than leaving the disk half changed. If you no longer know your password, see the next section.

## If you forget your password

As on x86, no other key opens the disk: without the password its data cannot be read. Reinstall with the installer app to use the Mac again.

A Mac set up before Omarchy dropped the recovery passphrase keeps it as a second password for the disk. It still unlocks the disk at the prompt, and a password change leaves it as it is, but it no longer offers to set a new password.

## Turning on Touch ID

Touch ID on Linux is experimental and can be unstable. It shares the Secure Enclave with macOS, so back up any data on your macOS partition before you turn it on. Fingerprint setup under _Setup > Security > Fingerprint_ asks first, and saying no leaves Touch ID off. The choice applies to every user on the Mac and needs an administrator.

Turning it on loads the Secure Enclave driver and creates a key store for Linux, or uses the one an earlier setup created. In normal use the enclave advances its anti-replay state, which only moves forward. Linux and macOS share that state: it is one file in the Mac's iBoot System Container, and both systems update it.

If a bug ever writes that shared state wrongly, the enclave stops accepting it and macOS can lose data:

- With FileVault on, macOS can't unlock its disk and won't start, and the startup picker may not open. Getting the Mac back takes a DFU restore, which erases it.
- With FileVault off, macOS resets its keychain and Touch ID fingerprints and shows a warning.

On the M1 MacBook Air and the 14-inch and 16-inch 2021 MacBook Pro with M1 Max, setup requires a kernel that guards the shared records during first setup. At every boot, setup checks the driver and looks for the installation’s identity before permitting writes. If the driver was already running when you agreed, restart your Mac and open fingerprint setup again. If setup asks for a compatible kernel, install one with those features and restart. An upgrade replaces the package’s old writable defaults and keeps your own driver settings. If you turned on Touch ID manually on an M1 Max, your old settings alone cannot authorize a new driver. With an incompatible kernel, the boot service skips Touch ID and keeps your manual guard pins. On other M1 models, the service leaves manual options in place and skips loading the driver even if you previously turned it on. A separate USB fingerprint reader can still be used when the built-in driver is absent or confirms read-only storage.

Fingerprint setup and fingerprint sign-in pause if the running M1 driver cannot confirm safe storage. This also affects an attached USB reader because the fingerprint service checks every reader when it starts. Use your password while the driver starts, or restart with a compatible kernel if setup still reports the problem.

An interrupted first setup can leave a key store whose creation the Secure Enclave never confirmed. If setup reports `unsupported:recovery`, use your password and leave the keybag and guard list in place. Contact Omarchy Mac support with the setup message and your kernel version from `uname -r`. If `journalctl -b -u omarchy-mac-touchid-load` shows a load error, include it. Keep the keybag, guard list and calibration files private. A confirmed refusal can be retried automatically on the next guarded load if no shared record was pinned. Existing fingerprints and their key store are kept.

On a MacBook Neo, a 14- or 16-inch MacBook Pro with M4 Pro, a 16-inch MacBook Pro with M4 Max, a 13-inch MacBook Air with M4, or an M5 MacBook Air or MacBook Pro, setup also reads the sensor's key and calibration. The Neo can use the calibration installed with its firmware. Setup rebuilds missing keys and M4 or M5 calibration from the installer's factory records into files only root can read. On newer installs without these records, `linux-aurora` 7.3.0-12 or later reads them directly from this Mac's iBoot System Container in memory, including a missing Neo calibration. If setup asks you to update, run `omarchy update`, restart, then reopen _Setup > Security > Fingerprint_. The first-run invitation only appears once. Turning Touch ID off deletes any files setup rebuilt, and turning it on again rebuilds them where needed.

After five fingerprints that don't match, Touch ID locks, and it stays locked after a restart, as on macOS. Your password at the login screen, a console login, a `sudo` prompt or an administrator dialog unlocks it again. The lock screen's password doesn't yet, so use one of those once if Touch ID keeps refusing your finger.

Turning Touch ID off later removes your fingerprints and the package's authorization to write. The key store stays. A kernel that uses the Secure Enclave for the M1 microphones can still load its driver read-only.

### Checking Touch ID

Run `omarchy-mac-touchid-check` in a terminal to see what Omarchy recorded this boot and why it may have skipped setup. You can run it without administrator privileges. It leaves the reader alone and never asks for a fingerprint. Add `--json` for a structured report.

On an M1 Mac, `unsupported:m1-family` means Omarchy did not offer setup. Guarded setup needs a driver that supports xART guard pins and a Mac package that supports your model. The report shows whether the driver file declares `xart_guard_pins` and, separately, what the running driver reports. A `ready` record by itself does not confirm a successful match.

If you see `unsupported:kernel`, Omarchy could not confirm that the kernel and driver support guarded setup. The status `unsupported:restart` records that a restart was needed. With `unsupported:recovery`, Omarchy could not confirm that it was safe to retry setup.

A `blocked` status can occur before the reader tries a match. Check the live `matching` entry to see whether the driver reports trouble saving a match.

## Read-only Secure Enclave startup

You can separately [start the Secure Enclave for sleep or the microphone]({{page:hardware}}#read-only-secure-enclave-startup) on some MacBooks. On the default models listed there, Omarchy does this automatically for [deep sleep]({{page:hardware}}#read-only-secure-enclave-startup); `omarchy-mac-deep-sleep off` switches to light sleep and stops starting the enclave for deep sleep from the next boot (on a 2020 M1 MacBook Air, `/etc/omarchy-mac/m1-microphone` still starts the enclave read-only for the microphone until you remove that file). It checks at startup that writes to the shared anti-replay records (xART), the trusted key service and the FileVault interface are disabled. It gives no permission to set up Touch ID. Back up macOS first.

Avoid combining this option with other Secure Enclave tools. If another tool has already loaded the driver, Omarchy refuses read-only startup because it cannot verify which protections that tool requested. Disable any other loader and restart the Mac. A tool that completes the driver setup later can enable writes after the startup checks have passed.

Where Touch ID is available, turning it on takes precedence. If the driver has already started read-only, setup saves your choice and asks you to restart. Set up your fingerprint again after the restart. If you turn Touch ID off later, any read-only option you kept takes effect again at the next boot.

On the 2020 M1 MacBook Air, you can ask for both Touch ID and the microphone. If the driver lacks guarded setup or your administrator requires read-only operation, the boot service can still start the driver read-only for the microphone. This requires a driver with the read-only controls. Use your password while Touch ID is unavailable.

## Resetting the Mac for a new owner

_Setup > Reset Computer_ hands a Mac to its next owner, as described in [Security](https://omarchy.org/manual/security/). It works on Macs installed with the installer app. On a Mac it also re-keys the encryption for the next owner, resets the Limine menu and checks the boot files before it activates the clean system. If a check fails, it rolls back and leaves the current system in place.

A clean system expects the kernel it was installed with. When the kernel on the boot partition has moved on since, the reset refuses rather than activating a root that kernel cannot boot.
