# Building the macOS VM stack

This stack makes a fresh Omarchy Mac install able to come up as an [omvm](https://github.com/sapoepsilon/omvm) host.

## What is on this branch

The recipes live in [omacom/omarchy-pkgs](https://github.com/omacom/omarchy-pkgs), which pins this repository by full commit SHA; the `pkgbuilds/` paths below are there.

| Path | What |
| --- | --- |
| `omarchy-macos-vm/` | New package: the first-boot hook (`omarchy-macos-vm-setup.service`, per-user `omarchy-macos-vm-user.service`). Meets the package contract (`install`, `test/all`, README, LICENSE, version). |
| `pkgbuilds/linux-aurora/` | Unified `linux-aurora` + `linux-aurora-headers` 7.3 kernel, the omarchy-pkgs recipe at `7.3.0.aurora11-2` (`kernelrelease` `7.3.0-11-2-ARCH`): `omacom/linux-aurora` tag `aurora-7.3.0-11` (branch `carry/aurora-7.3.0-11`) plus the macOS VM branches `feat/kvm-nisv-emulation` and `feat/kvm-apple-pauth` (per-VM capabilities `KVM_CAP_ARM_NISV_LDST` (`0x1000`) and `KVM_CAP_ARM_APPLE_PAUTH` (`0x1001`), placeholder numbers until the KVM maintainers assign them, which QEMU's vmapple machine enables, with no module parameters) and `feat/apple-sep-attestation` (`SEP_BIO_EXPORT_ATTESTATION` (0x11) and `SEP_BIO_SYSTEM_PUBLIC_KEY` (0x12) in `include/uapi/linux/apple-sep.h`, on every Mac the SEP driver binds to). The recipe's `_commit` stays `TODO_PIN_LINUX_AURORA` until the `omacom/linux-aurora` commit carrying all of them is published. `apple_sep` is a module (`CONFIG_APPLE_SEP=m`), not loaded at boot (omvm's `omvm-sep-identity.service` runs `modprobe apple_sep` before it starts), and has no `refkey_attest_acl` or `provision_keybag` parameters: it loads or creates the machine ref-key (`/var/lib/aurora-sep-refkey.bin`, or `aurora-sep-refkey-v2.bin` with `refkey_v2`) when Touch ID activates, and the export returns `ENOKEY` until then. The T6000 AES node and its interrupt are in the 7.3 device tree and the in-tree `apple-sio-aes-crypto` binds it; omvm's helper reserves it for `omvm-uid1-provider`, which this recipe no longer builds or ships (see `omvm-uid1-provider` below). The private bindgen's source archive (`0.73.2`) is a sha256-pinned source too, and `CONFIG_KUNIT` stays unset (`prepare()` checks it). Uses `pkgbase=linux-aurora` and `pkgname=("$pkgbase" "$pkgbase-headers")` with stock `provides`, `conflicts`, `depends`, `_package()`, and `_package-headers()`, and ships no `side-kernels.d` declaration. `7.3.0.aurora11-2` is strictly newer than stock `7.3.0.aurora11-1`, replacing stock `linux-aurora` directly with no separate side-kernel Limine entry or extra reboot needed. |
| `omvm-uid1-provider` | Its own package, from omvm's `packaging/omvm-uid1-provider/PKGBUILD`: builds `omvm-uid1-provider.ko` out of tree against `linux-aurora-headers`, depends on the exact `linux-aurora=<version>` it was built for, and installs it outside `/usr/lib/modules/` at `/usr/lib/omvm-apple-services/omvm-uid1-provider.ko`. Only Apple Services need it: `omarchy-macos-vm apple-services import` and `enable` install it with `omarchy-pkg-add` when it is missing. |
| `pkgbuilds/qemu-vmapple/` | steelbrain/qemu-reims-vgpu `1b41f5f5` + omvm's qemu 0001-0007 and usb 0001, taken from omvm `ebe155f` (`_omvm_commit`), linked to reims-vgpu `1fe0acb6` + metal2vulkan `219f0136` with omvm's patches, in `/usr/lib/qemu-vmapple` for basic tier; plus a second identity/FairPlay QEMU binary built from the same `reims-dist` Rust artifacts with `contrib/apple-services/` patches/overlays and `qemu-ofr2-completion.patch`, installed at `/usr/lib/omvm-apple-services/qemu-system-aarch64` with `rpath` `/usr/lib/qemu-vmapple/lib` and `/usr/lib/omvm-apple-services/qemu-bundle -> /usr/lib/qemu-vmapple/qemu-bundle`. `git am --committer-date-is-author-date` with a fixed committer gives the patched basic heads the same hashes on every build. The three meson wraps configure resolves (keycodemapdb, berkeley-softfloat-3, berkeley-testfloat-3) are sources pinned to the revisions in qemu's `subprojects/*.wrap`, and `--disable-download` fails on any other. reims-vgpu is built with `-C target-cpu=apple-m1`, the M1/M2 floor, which has the LSE and RCpc its inline assembly needs, instead of the build host's `native`. Its crates are built with one codegen unit each (`CARGO_PROFILE_RELEASE_CODEGEN_UNITS=1`). pkgver takes 11.1.50 from qemu's `VERSION` at `1b41f5f5`, and `--with-pkgversion` fixes the version string (`qemu-vmapple 11.1.50.r1b41f5f5-7` / `qemu-vmapple-apple-services 11.1.50.r1b41f5f5-7`). configure disables `vte`, `virglrenderer`, `smartcard`, `usb-redir`, and `sndio` so neither binary links extra libraries. |
| `pkgbuilds/mesa-honeykrisp-vmapple/` | Mesa 26.2.6, pinned to commit `8e87a503` (what tag `mesa-26.2.6` names), built with `--wrap-mode=nodownload` so every dependency comes from the system, + `honeykrisp-vmapple.patch` (aquarat's two 16-bit varying fixes + omvm's interlock patch; `asahi/16-bit-varyings` is the same two fixes on Mesa main, for the MR) + aquarat's `0003-asahi-fail-dma-buf-imports-instead-of-aborting.patch` (apple-macos-arm64-vm-guest `716f082081`: an imported dma-buf that cannot get a VA or be bound returns `VK_ERROR_INVALID_EXTERNAL_HANDLE` instead of aborting QEMU), two ICDs (`headless/`, `wayland/`) in `/usr/lib/mesa-honeykrisp-vmapple`, never in `/usr/share/vulkan/icd.d`. |
| `pkgbuilds/omvm/` | omvm's `packaging/aur/PKGBUILD`, built from omvm commit `ebe155f` (`1:0.1.0.r213.gebe155f`): finds `qemu-vmapple`, `mesa-honeykrisp-vmapple`, and packaged `/usr/lib/omvm-apple-services/` artifacts, validates live kernel/native AES DT in `share/apple-helpers.py`, emits non-QEMU MAC and `vmapple-cfg.mac-wifi0` in `share/libvirt-domain.py`, and tracks `omvm-uid1-provider.ko` in `omvm-gui`. The version is `0.1.0.r213.gebe155f` with epoch 1, which the omvm builds already installed from this repository carry (`1:0.1.0.r205…` and later), so pacman offers it as an upgrade rather than a downgrade. The recipe watches omvm's `main` and moves `_commit` and `pkgver` together, and `prepare()` fails unless the checkout is that commit. |
| Desktop runtime (`omacom/omarchy`) | The `omacom/omarchy` runtime the stack is matched with (`quattro` / `pr/macos-vm-menu`): the Install/Remove > macOS menu rows beside Windows, which run `omarchy-pkg-add omarchy-macos-vm && omarchy-macos-vm install` and `omarchy-macos-vm remove` (Remove shows once `/var/lib/omarchy/macos-vm/done` exists). |
| `pkgbuilds/omarchy-macos-vm/` | The hook package (with `omarchy-macos-vm.install`), built from the `omacom/omarchy-mac-pkgs` commit the recipe pins, which holds every file it installs; `check()` runs `omarchy-macos-vm/test/all`. |
| `omarchy-mac-boot/` | First boot reads `macos_vm=1` from `install.conf` and, in an image that carries `omarchy-macos-vm`, writes `/etc/omarchy/macos-vm.enabled`, with the installer's macOS account from `omarchy/macos-vm-credentials` (then 0600; the ESP file is deleted). |

Because `linux-aurora` itself carries the macOS guest KVM patches and replaces stock `linux-aurora` (`7.3.0.aurora11-2` > `7.3.0.aurora11-1`), there is no second kernel, no side-kernel Limine entry, and no extra reboot into a side kernel. From `linux-aurora` 7.3 its macOS-guest KVM support is two per-VM capabilities that QEMU's vmapple machine enables itself, so there is no kernel command line switch and no restart. The kernel offers `KVM_CAP_ARM_APPLE_PAUTH`, which every macOS guest needs, only when a probe of the CPU's Apple PAuth registers succeeds: M1/M2 tested, M3 untested and may fail, M4 and later not expected to work. On a chip other than M1 or M2 whose kernel offers both capabilities, omvm and `omarchy-macos-vm` warn that macOS VMs are untested there and go on (README, Requirements). The hook's setup only runs `omvm kvm-params undo` to drop an earlier install's `kvm.*` switches (see [README.md](README.md), Host kernel).

GPU stack, benchmarked on a J314c on 2026-12-08 (cold boots, Metal compute/render/onscreen runs and a 25-minute soak per stack): the October pins stay (qemu-reims-vgpu `1b41f5f5`, reims-vgpu `1fe0acb6`, metal2vulkan `219f0136`). aquarat's Mesa patch 0003 is adopted as `mesa-honeykrisp-vmapple` `26.2.6-3`: it measured neutral (within run-to-run noise, confirmed by a back-to-back A/B control), with no crashes, hangs or GPU resets, and it turns an abort into a recoverable import failure. Steelbrain's latest heads are not promoted: upstream's new vmapple memory layout (RAM from 4 GiB with a PCIe window below it) leaves AVPBooter looping in firmware, so the identity boot that SEP/FairPlay need cannot come up (only Ambrosia boots it, bypassing iBoot), and onscreen drawable rate fell 13% with twice the hitches, despite +34% FMA and +40% copy bandwidth. Revisit once upstream has an identity-capable boot path.

## The contract with the installer (item c) and the image (item d)

- Installer: ticked box = a fourth line `macos_vm=1` in `omarchy/install.conf` on the Omarchy ESP (installer commit `c416c0c`). Unticked = the old three-line file.
- First boot (`omarchy-mac-boot`, this branch): `macos_vm=1` writes `/etc/omarchy/macos-vm.enabled` = `{"version":1,"requested_by":"installer"}`. Unknown values are logged and ignored; first boot never fails over them. The encrypt hook in the initramfs already ignores unknown keys.
- The macOS account (installer branch `dev/macos-vm-credentials`): with the box ticked the installer also writes `omarchy/macos-vm-credentials` on the ESP, `macos_vm_user=` and `macos_vm_password=` (defaults: the Omarchy username, `macos`). Not in `install.conf`, which the initramfs reads and first boot keeps 0644 on the root; FAT has no per-file permissions, so the password gets its own short-lived file. First boot validates it (username `^[a-z_][a-z0-9_-]{0,30}$`, password 1-64 printable ASCII without `'`), adds `"guest_user"`/`"guest_password"` to the marker, writes the marker 0600, and deletes the ESP file (also when `macos_vm` is not 1, or the file is invalid, in which case the marker has no account and the defaults apply). `omarchy-macos-vm-credentials` (run by the setup and every boot by the vmxfer service) moves them to the owner's `~/.config/omarchy/macos-vm-credentials` (0600) and drops the password from the marker (0644 again).
- `omarchy-macos-vm-setup.service` starts on that file (see [README.md](README.md)).
- An image that does not bake `omarchy-macos-vm` gets no marker: first boot logs that `macos_vm=1` was dropped and deletes the ESP credentials file, so nothing waits on a request no installed unit reads. Such a Mac gets the VM later from Install › macOS.

What the image (item d) must do to bake a payload with the stack:

1. Bake the unified `linux-aurora` (`+ linux-aurora-headers` if included) from `pkgbuilds/linux-aurora/` directly as the image's Apple Silicon kernel, alongside `omarchy-mac-boot` and `omarchy-mac` and the desktop runtime (`omarchy`, `omarchy-settings`).
2. Install `omarchy-macos-vm` into `@` before the `@factory` seal and apply its preset (`80-omarchy-macos-vm.preset`), the way `--lab-access` writes its overlay. It is harmless without the marker.
3. Put the four VM stack packages (`qemu-vmapple`, `mesa-honeykrisp-vmapple`, `omvm`, `omvm-uid1-provider`) in `/var/lib/omarchy/macos-vm/repo/` in `@` and their signatures in `/var/lib/omarchy/macos-vm/signatures/`, the copy the developer image's verifier checks (see below). The developer image rejects a missing archive. Build the UID1 provider with headers matching the kernel in the image.
4. Such an image carries packages no Omarchy key signed, so the public inspection and `mac-release-guard` refuse it by design. The developer-only signed path below is the only way to build it.

## Build in a clean chroot (aarch64)

Every package is built on an aarch64 Arch Linux ARM host (the runner, an M1 Max) in a clean chroot, never against the host's installed packages. Builds take about 30-60 min (kernel), 25 min (QEMU), 10 min (Mesa).

- **Chroot**: a minimal ALARM root with `base-devel` and the five recipes' make dependencies, from `core`, `extra` and `alarm` only (no `[omarchy]` or `[asahi-alarm]`), `SigLevel = Required DatabaseOptional`, and its own keyring populated with `archlinuxarm` only. pacman runs with `--root`, `--gpgdir` and `--hookdir` inside the root, so the host's keyring and hooks stay out. It gets `rustup`, not `rust`: the kernel's prepare() installs Rust 1.85.0 and 1.99.0, and reims-vgpu's `rust-toolchain.toml` asks for 1.98.1. Record the sync databases' sha256 and the root's `pacman -Q`.
- **Build user**: an unprivileged `builduser` in the chroot. makepkg runs as it through `systemd-nspawn --register=no -D <root> -u builduser`, with the work, repository and log directories bound in under `/build`.
- **Network**: still needed for the rustup toolchains and the crates (`cargo fetch --locked` for reims-vgpu checks them against Cargo.lock).

Per package, inside the chroot as `builduser`:

```bash
cd /build/work/<package>    # its PKGBUILD and local files, copied from omacom/omarchy-pkgs pkgbuilds/<package>
export PKGDEST=/build/repo SRCDEST=/build/work/srcdest-<package> BUILDDIR=/build/work/<package>/build LOGDEST=/build/logs/<package>
export RUSTUP_HOME=/build/work/<package>/home/rustup CARGO_HOME=/build/work/<package>/home/cargo
export PKGEXT=.pkg.tar.zst SOURCE_DATE_EPOCH=<committer time of the package's pinned commit>
makepkg --printsrcinfo > <package>.SRCINFO
makepkg --verifysource --noconfirm
makepkg -C --noconfirm --log      # omvm and omarchy-macos-vm: add -d
```

- `SOURCE_DATE_EPOCH` is fixed per package: the committer time (`git log -1 --format=%ct`) of `_commit` for the kernel, omvm and the hook, of `_qemu_commit` for qemu-vmapple and of `_mesa_commit` for Mesa.
- `-C` starts from an empty `$srcdir`; the kernel's prepare() refuses a leftover build tree. The kernel also reads `OMARCHY_BUILD_JOBS` (default 10).
- `-d` for omvm and the hook: their runtime depends (libvirt, hyprland, the two packages built here) are not in the chroot, and neither compiles anything.
- `PKGEXT` overrides the `.pkg.tar.xz` of the chroot's makepkg.conf.

Then `repo-add /build/repo/omarchy-macos-vm.db.tar.zst /build/repo/*.pkg.tar.zst`. Keep each package's `.SRCINFO`, the sha256 of its SRCDEST files, `rustc -Vv` of every toolchain it used and its logs beside the packages.

### Commits not on the public remotes

Every commit the recipes pin is on a public branch or tagged/bundled: the kernel's `_commit` on `omacom/linux-aurora` (once it replaces the `TODO_PIN_LINUX_AURORA` placeholder), omvm (`ebe155f`, also qemu-vmapple's `_omvm_commit` and `omvm-uid1-provider`'s `_commit`), the desktop runtime, and the hook recipe's `_commit` in `omacom/omarchy-mac-pkgs`. makepkg keeps each git source as a bare clone in `$SRCDEST/<name>`, refuses one whose `remote.origin.url` is not the PKGBUILD's URL, runs `git fetch --all -p` in it, and checks it out through `git clone -s`, which carries only branches and tags. So an unpushed commit goes under a tag, and the fetch refspec is narrowed to branches so the prune cannot drop it. The hook's source name is `omarchy-mac-pkgs`.

```bash
# Example, the hook's 1d52a266 before it was pushed, against the published 8750b164:
git tag pin/1d52a266 1d52a26604ec156e754f95b9e5fbd588e41321cc
git bundle create omarchy-mac-pkgs-1d52a266.bundle 8750b164b076c391ac657aa084beec3e3d8fd84e..pin/1d52a266
# On the builder:
git clone --mirror https://github.com/omacom/omarchy-mac-pkgs.git "$SRCDEST/omarchy-mac-pkgs"   # or a local mirror
G="git -C $SRCDEST/omarchy-mac-pkgs"
$G remote set-url origin https://github.com/omacom/omarchy-mac-pkgs.git
$G config --unset remote.origin.mirror
$G config --replace-all remote.origin.fetch '+refs/heads/*:refs/heads/*'
$G fetch "$PWD/omarchy-mac-pkgs-1d52a266.bundle" 'refs/tags/pin/1d52a266:refs/tags/pin/1d52a266'
$G cat-file -e '1d52a26604ec156e754f95b9e5fbd588e41321cc^{commit}'
```

A shallow clone works as long as it holds the bundle's prerequisite commit, `8750b164`. The other sources can come from local mirrors the same way: clone one into `$SRCDEST/<name>` and set `remote.origin.url` back to the PKGBUILD's URL.

## Hosting the packages

The menu's Install › macOS runs `omarchy-pkg-add omarchy-macos-vm`, so on a Mac whose image did not bake the stack `omarchy-macos-vm`, the stack its setup installs (`qemu-vmapple`, `mesa-honeykrisp-vmapple`, `omvm`) the patched `linux-aurora` + `linux-aurora-headers` (which then replaces stock `linux-aurora` at the next update), and, for Apple Services, the `omvm-uid1-provider` built for that `linux-aurora` must be published to a pacman repository that Mac has configured. Until they are, pacman reports `target not found` and `omarchy-macos-vm install` stops with "omarchy-macos-vm is in no repository this Mac uses".

The packages and their repository database are signed by a developer-only key, never by the Omarchy key: detached signatures (`<archive>.sig`, and `omarchy-macos-vm.db.tar.zst.sig` for the database archive, which is the file the developer image's verifier checks; `repo-add --sign` also links `omarchy-macos-vm.db.sig` to it for pacman) by `FDBEEC154C82FDF0F6E1B2BED912D095848C2F1C`, whose UID reads `Omarchy VM Beta developer signer (DEVELOPER-ONLY, not for public release)`. Its public key is `omarchy-vm-beta-dev-signing.pub.asc`, sha256 `73f24636f1ca86b16be9a306f7061fcb705c6a05798449e3dc86f7e7cbfe4f9a`. Signing keys stay off the build host; packages are signed individually on a developer machine, and the repository database and candidate receipt are signed with the same key once assembled. What else carries a signature: the developer catalog's Ed25519 signature authenticates the image payload's hashes, and the installer app inside the DMG is code-signed with an Apple Development identity. The image and the DMG file are not themselves signed: the DMG helper produces an unsigned DMG next to an unsigned checksum manifest, and the DMG is verified by its SHA-256. There is no Developer ID or notarization. This is not public-channel acceptance: the public inspection and `mac-release-guard` still refuse an image carrying these packages or this key.

- **Local repo on a developer laptop** (for updates): trust the key on that machine explicitly and require signatures from the repository.
  ```
  sudo pacman-key --add omarchy-vm-beta-dev-signing.pub.asc
  sudo pacman-key --lsign-key FDBEEC154C82FDF0F6E1B2BED912D095848C2F1C
  ```
  Then add to `/etc/pacman.conf`:
  ```
  [omarchy-macos-vm]
  SigLevel = Required
  Server = file:///home/<user>/omarchy-macos-vm-repo/$arch
  ```
  and run `sudo pacman -Sy`. pacman's keyring is not scoped to a repository, so the local signature trusts the key wherever pacman checks signatures: do this only on a developer machine, and `sudo pacman-key --delete FDBEEC154C82FDF0F6E1B2BED912D095848C2F1C` takes it back. To update, rebuild, `repo-add` again and have the owner sign the new archives and database.
- **In the payload** (a developer image): omarchy-mac-installer's image-builder, given the developer trust (`build-mac-image --developer-trust DIR --macos-vm`), stages the four VM stack archives (`qemu-vmapple`, `mesa-honeykrisp-vmapple`, `omvm`, `omvm-uid1-provider`) and the database in `/var/lib/omarchy/macos-vm/repo/` in `@` and their signatures in `/var/lib/omarchy/macos-vm/signatures/`, and seals the developer public key, its policy and the signed manifest in `/usr/lib/omarchy/developer-trust/`, never in the image's pacman keyring. The drop-in `/etc/systemd/system/omarchy-macos-vm-setup.service.d/50-omarchy-developer-verify.conf` runs `verify-macos-vm` as `ExecStartPre`: gpgv checks the manifest, every staged archive and the database against the sealed key alone, and a bad, missing or foreign signature fails the unit before the setup's `pacman -U`, with no unsigned fallback. It is tested against signed fixtures, not yet on a booted image.
- **Over the tailnet**: a marker `"repo":"https://.../aarch64"` makes the setup write `/etc/pacman.d/omarchy-macos-vm.conf` with `[omarchy-macos-vm]` and `SigLevel = Required DatabaseOptional TrustedOnly` (`add_repository` in `omarchy-macos-vm-setup`), so every package needs a signature from a key the Mac's pacman keyring already trusts; the setup imports no key, so trust the signer first as for a local repo above, or pacman refuses the packages. `TrustedOnly` is written out so a `TrustAll` in `[options]` is not inherited. A file in the earlier `Optional TrustAll` form that the setup wrote is rewritten the next time the setup runs; any other content at that path is left untouched. The setup does not write a marker's `repo` over it, and installs from local archives or the configured repositories go ahead only if `pacman-conf` shows that pacman does not use the repositories it defines, or requires `Required` and `TrustedOnly` package signatures for them; otherwise, or if `pacman-conf` cannot tell, the setup stops before pacman syncs and asks the owner to check the file. The developer image's verifier refuses a marker that names a `repo`.

## Test

In this repository (any Linux, or an Arch container): `omarchy-mac-boot/test/all` and `omarchy-macos-vm/test/all` (CI runs every package's suite).

On the laptop, with the built packages copied to a directory `$PKGDEST` (`linux-aurora` `7.3.0.aurora11-2` upgrades stock `linux-aurora` in place):

```bash
cd ~/src/omarchy-mac-pkgs
# The boot check from this branch, against the live system (read-only):
sudo OMARCHY_BOOT_CHECK_ALLOW_PENDING_REBOOT=1 bash omarchy-mac-boot/bin/omarchy-apple-silicon-boot-check --boot-chain
# The packages:
sudo pacman -U "$PKGDEST"/{linux-aurora,linux-aurora-headers,qemu-vmapple,mesa-honeykrisp-vmapple,omvm}-*.pkg.tar.zst
/usr/lib/qemu-vmapple/qemu-system-aarch64 --version          # QEMU emulator version 11.1.50 (qemu-vmapple 11.1.50.r1b41f5f5-6)
/usr/lib/qemu-vmapple/qemu-system-aarch64 -device help | grep apple-gfx-pci
/usr/lib/omvm-apple-services/qemu-system-aarch64 -device help | grep apple-fairplay-pci
OMVM_QEMU=/usr/lib/qemu-vmapple/qemu-system-aarch64 /usr/bin/omvm doctor
# The hook, by hand (as first boot would after macos_vm=1):
sudo pacman -U "$PKGDEST"/omarchy-macos-vm-*.pkg.tar.zst
sudo install -d /var/lib/omarchy/macos-vm/repo && sudo cp "$PKGDEST"/{qemu-vmapple,mesa-honeykrisp-vmapple,omvm}-*.pkg.tar.zst /var/lib/omarchy/macos-vm/repo/
echo '{"version":1,"requested_by":"manual"}' | sudo tee /etc/omarchy/macos-vm.enabled   # or: omarchy-macos-vm install
sudo systemctl start omarchy-macos-vm-setup.service; journalctl -u omarchy-macos-vm-setup -b
cat /var/lib/omarchy/macos-vm/done /var/lib/omarchy/macos-vm/next-steps.txt
```

reims-vgpu is linked statically into `qemu-system-aarch64` (about 21,000 reims symbols, no `NEEDED` entry), so `ldd` never lists it, and the `lib/libreims_vgpu.so` the package also ships is not loaded; `apple-gfx-pci` is the display device it backs, which upstream QEMU builds only on macOS hosts. `~/.local/bin/omvm` (the owner's checkout) comes before `/usr/bin/omvm` on `PATH`; call `/usr/bin/omvm` to test the package. On an image baked with unified `linux-aurora`, the host already runs the patched kernel on first boot; if testing on an older host kernel, reboot into the upgraded `linux-aurora` 7.3, then check `omvm kvm-params status` reports both `KVM_CAP_ARM_NISV_LDST` and `KVM_CAP_ARM_APPLE_PAUTH` (see [README.md](README.md)), and `omvm start macos` boots the existing VM on the packaged QEMU. The end-to-end test is a fresh install with the box ticked (items c and d).

## Licence

The kernel's five KVM commits are GPL-2.0. Two are aquarat's: the PAuth one is an independent implementation (aquarat/apple-macos-arm64-vm-guest `15ea5eb`), and steelbrain released his original patches into the public domain on 2026-11-11 (steelbrain#1). The other three (NISV MMIO writeback, its selftest fix, and decodable NISV load/store emulation) are the owner's. Nothing on this branch is unlicensed any more; omvm's `LICENSING.md` and `docs/upstream-drafts.md` still describe the old blocker. Nothing ships Apple software. An image with these packages stays private only because they are not signed by the Omarchy key.
