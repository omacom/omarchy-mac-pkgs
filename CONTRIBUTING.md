# Contributing

Read [AGENTS.md](AGENTS.md) for repository invariants and test rules, and [docs/architecture.md](docs/architecture.md) for the package split, platform-root schemas, and cross-repository pin chain.

## Where a change belongs

This table is the canonical repository ownership map across the Apple Silicon Omarchy stack.

| Your change | Where it goes |
| --- | --- |
| Mac settings, services, and boot support that stay installed and run again at updates (`omarchy-mac`, `omarchy-mac-boot`) | Here, in [omacom/omarchy-mac-pkgs](https://github.com/omacom/omarchy-mac-pkgs), against `main` |
| A new Mac-only package | Here: open an issue first, then a pull request that meets the package contract |
| The Mac manual (`mac-manual/`) | Here, in the same pull request as the behaviour it describes |
| Release, acceptance, or package-resolution tooling (`tools/`) | Here, in `tools/` |
| The desktop, shell, bindings, platform detector, or shared helpers | [omacom/omarchy](https://github.com/omacom/omarchy) (`quattro`). Apple Silicon desktop work goes there too, now that [#14431](https://github.com/omacom/omarchy/pull/14431) has merged it. |
| Package recipes, `omarchy-mac` runtime dependencies, signing, and channel publication (`edge`/`rc`/`stable`) | [omacom/omarchy-pkgs](https://github.com/omacom/omarchy-pkgs) (`master`) |
| The macOS Installer app, Recovery app, pinned Asahi engine, signed channel catalogs, or Linux image builder | [omacom/omarchy-mac-installer](https://github.com/omacom/omarchy-mac-installer) (`main`) |
| Homebrew Cask tap (`brew install omacom/mac/omarchy`) | [omacom/homebrew-mac](https://github.com/omacom/homebrew-mac) (`main`) — syncs automatically from the signed stable catalog |
| Apple Silicon Linux kernel, Mesa (AGX/Honeykrisp), or Aura/m1n1 bootloader | Upstream first to `aurora-silicon/{linux,mesa,aura}`, then carried on `integration/aurora-7.3` in [omacom/linux-aurora](https://github.com/omacom/linux-aurora), [omacom/mesa](https://github.com/omacom/mesa), or [omacom/m1n1](https://github.com/omacom/m1n1) |
| VA-API Apple Video Decoder (AVD) stateless decode driver (`libva-v4l2_request-avd`) | [omacom/libva-v4l2_request](https://github.com/omacom/libva-v4l2_request) (`avd-fixes`) |
| Hardware qualification lab, `lab test` suite, feature catalogue, or hardware test reports | [omacom/omarchy-maclab](https://github.com/omacom/omarchy-maclab) (`main`) / [lab.omarchy-mac.org](https://lab.omarchy-mac.org) |
| Apple Silicon USB-C VDM reset binary driven by lab `oobd` | [omacom/macvdmtool](https://github.com/omacom/macvdmtool) (`main`) |

The line people most often get wrong is between `omarchy-mac-boot` and the installer. If it is on an installed Mac and runs again when the Mac updates, it belongs in `omarchy-mac-boot`. If it runs once to produce the system, it belongs in the installer.

## Package or upstream?

Omarchy keeps no Mac code of its own. It knows which platform it runs on and gives a platform fixed places to plug in; the Mac packages fill those places. So ask of every change: **does it only mean something on an Apple Silicon Mac?** If so, it belongs in a package here. If Omarchy needs a new place for a platform to plug in, or the fix helps other machines too, it belongs upstream in [omacom/omarchy](https://github.com/omacom/omarchy).

**Upstream, in omacom/omarchy:**

- Platform detection: `omarchy-hw-platform`, which names an Apple Silicon Mac `aarch64-apple`, and the `omarchy-hw-aarch64-apple` predicate. The packages here call it by its old name, `omarchy-hw-apple-silicon`, which every runtime they support ships.
- The places a platform plugs in: the lifecycle dispatch operations (`setup-boot`, `setup-system`, `setup-user`, provisioning, reset, `update-verify`, `update-takeover`, the app install hooks), the platform root `/usr/share/omarchy-platform` and what Omarchy reads from it, the mkinitcpio HOOKS baseline, and the pacman platform guard.
- The default package lists, including `install/omarchy-aarch64-apple.packages`, for removable, owner-optional defaults (such as `aurora-bless`, `avd-fw`, `libva-v4l2_request-avd`, `widevine`, and `wf-recorder`). Because the `omarchy` package is pinned per release, changes to this list reach `rc` and `stable` only with an `omarchy` release; promote any newly added package to a channel before a release carrying it ships there so image builds resolve cleanly and an upgrade migration's channel check does not wait (`exit 75`).
- Skipping a PC or Intel Mac quirk that misfires on Apple Silicon, behind `omarchy-hw-aarch64-apple`.
- Fixes found during Mac work that help every machine, such as the battery, LUKS, and keyboard-layout fixes in [#14431](https://github.com/omacom/omarchy/pull/14431).

**Here, in the packages:**

- `omarchy-mac`: the files in the platform root (key names, the notch cutouts, display and audio hints, fingerprint reader probes), the Mac's services (the Wi-Fi backend and resume recovery, microphone mapping, speaker safety), its setup and app hooks, battery charge limits, and the hardware video decode default.
- `omarchy-mac-boot`: the Mac's lifecycle entrypoints and boot chain: the initramfs drop-ins and vendor firmware, in-place encryption, first boot, Limine and U-Boot, update verification, update takeover, factory reset, and snapshot restore checks. Moving an existing Mac onto these packages is a standalone migration, not part of either package.

**In omacom/omarchy-pkgs (`pkgbuilds/omarchy-mac/PKGBUILD`):**

- Runtime `depends` of `omarchy-mac`: packages a Mac cannot work without, so fresh installs get them offline and no owner can remove them (such as `mesa-aurora`, `vulkan-aurora`, `aurora-touchid-rearm`, `tiny-dfr`, and the speaker stack). Macs pick up new dependencies on upgrade through `pacman -Syu` with no `omacom/omarchy` migration. Channel promotions go through `omacom/omarchy-pkgs`'s Promote channel workflow (`.github/workflows/promote.yml`): a scoped `omarchy-mac` promotion must explicitly list any new dependencies in its `packages` input (for example, when an `omarchy-mac` release adds a dependency such as `tiny-dfr`, a scoped promotion must list both). Register any new Apple Silicon-only package in `tools/package-resolution/mac-only` here as well.

**Some examples:**

| Change | Where |
| --- | --- |
| The built-in keyboard lacks a key Omarchy binds | `omarchy-mac`, as a udev hwdb remap for the built-in keyboard only |
| A bind or gesture behaves wrongly | Upstream, the same on every machine (the Apple SMC lid switch is the one Apple bind core keeps) |
| Wi-Fi drops after resume on one Broadcom chip | `omarchy-mac` |
| A package a Mac cannot work without (driver, speaker stack, hardware daemon) | [omacom/omarchy-pkgs](https://github.com/omacom/omarchy-pkgs), in `omarchy-mac`'s `depends` (`pkgbuilds/omarchy-mac/PKGBUILD`), listed alongside `omarchy-mac` in any scoped promotion via `promote.yml` (plus `tools/package-resolution/mac-only` here if it is a new Mac-only package) |
| A removable, optional default for every Mac | Upstream, in `install/omarchy-aarch64-apple.packages` |
| A PC-only quirk also fires on Macs | Upstream, skipped behind `omarchy-hw-aarch64-apple` |
| Encrypted first boot fails on every machine, Macs included | Upstream |
| The Mac's boot chain needs checking after an update | `omarchy-mac-boot`, in its `update-verify` entrypoint |
| The Mac needs to act at a moment Omarchy has no hook for | Both: see below |

**A change that needs both.** First propose the new plug-in point upstream, doing nothing on a platform that doesn't implement it. Then implement it in the package here, with an integration test in `test/integration/` that runs the package against the runtime. Ship the package with or before the Omarchy that uses the new point. If you change one of `omarchy-mac-boot`'s mkinitcpio drop-ins, also update the copies upstream keeps as test fixtures; CI warns when they drift.

## Pull requests

- Open them against `main`. Each needs an approval from someone other than its author, resolved review threads, and passing CI.
- Keep a pull request to one change. A change to what the runtime reads from a package (the platform root, lifecycle entrypoints, setup commands) comes with an integration test in `test/integration/`.
- Boot-critical changes need cold-boot evidence from a test Mac before they are released.
- A change that makes the runtime show the owner a one-time prompt, such as the fingerprint-setup offer, is released only after everything that prompt leads to is published to the repositories Macs update from.
- Anything Apple-specific must stay behind the platform detector. A change to installed systems handles the systems it finds, in the package's own setup; moving Macs from the earlier projects is the standalone migration's job.
- Include no AI attribution in commits, PR titles/descriptions, issues, code, or docs.

### Hardware qualification

- For a hardware bug or hardware enablement, record the failure before changing code, packages or device trees. Include command output, relevant `/sys` or `/proc/device-tree` state, kernel or unit journal lines, the exact kernel and firmware and any extra patches or overlays.
- Map and run the affected scenarios before opening the pull request. List untested cases under **Not yet** with matching runtime guards and `mac-manual/` notes.
- Turn recurring cases into deterministic tests in the owning repository, such as staged package tests here. Use `lab test` in `omacom/omarchy-maclab` for automated hardware checks and guided checks that need a person to connect USB devices, SD cards or displays or use Touch ID.

When qualifying deep sleep on a board, cover the following where applicable, observing the [hardware manual's precautions](mac-manual/content/12-hardware.md).

- Exercise `sep-readonly` with Touch ID off when adding a `sleep_models` row. Also test with Touch ID on where supported and check the deep sleep `off` switch.
- Test on battery and on external power at 100% charge, including MagSafe. Expect light sleep where a guard requires it, such as with MagSafe already connected on a Mac with the charger fix or with a mounted SD card in the built-in slot.
- Cover short and scheduled RTC wakes, USB hotplug during sleep (dark wake), attached displays and mounted removable storage. Until you test external displays, add the board to `display_advice()` and the manual's external displays note.
- Verify one uninterrupted deep sleep. Check the kernel journal for a single deep suspend entry and exit at least 30 minutes apart with no dark wake. Check `omarchy-mac-deep-sleep last` before the next cycle for a resume count increase of exactly one or, on M4 Max, confirmation that the controller recorded a wake source.
- Once you verify the lid trigger, automate equivalent cycles. Choose a wake-capable RTC from `/sys/class/rtc/rtc*/wakealarm`. If it is `rtc1`, for example, use `sudo rtcwake -d /dev/rtc1 -m no -s 2100 && systemctl suspend` so the Mac suspends through systemd only after the alarm arms. This schedules a wake in 35 minutes, within the one-hour limit on some Apple PMUs. Use shorter delays for quick repeats. Reserve `pm_test` for debugging suspend stages. Its test modes skip actual deep sleep.

## Issues

Bugs go to [the issue tracker](https://github.com/omacom/omarchy-mac-pkgs/issues), labelled `package:omarchy-mac`, `package:omarchy-mac-boot`, or `desktop`. Installer bugs go to [omacom/omarchy-mac-installer](https://github.com/omacom/omarchy-mac-installer/issues).

## Releases

See [`agents/skills/package-releases.md`](agents/skills/package-releases.md) for the full release and promotion procedure. Summary:

- `omarchy-mac` uses semver in its `version` file. Pull requests do not change it: a release bumps it in a pull request of its own, from a branch named `release/omarchy-mac-<the new version>` that changes nothing else, and CI fails any other pull request that touches the file.
- `omarchy-mac-boot` is versioned by the UTC date of the commit its recipe pins; there is nothing to bump.
- A release is tagged per package, `omarchy-mac-v1.2.3` or `omarchy-mac-boot-v20261010`, and tags are never moved.
- Recipes in `omacom/omarchy-pkgs` pin full commit SHAs. `tools/release/mac-release` opens the pull request that moves them.
