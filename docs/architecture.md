# Architecture

This document is the contributor architecture map for `omacom/omarchy-mac-pkgs` and its interfaces with the rest of the Apple Silicon Omarchy stack. User-facing documentation lives in [`mac-manual/`](../mac-manual/), and per-package implementation details live in [`omarchy-mac/README.md`](../omarchy-mac/README.md) and [`omarchy-mac-boot/README.md`](../omarchy-mac-boot/README.md).

## End-to-end Apple Silicon pin chain

Every downstream artefact pins its upstream inputs by exact commit SHA or SHA-256 digest, never by moving branch:

```text
aurora-silicon/{linux,mesa,aura} (upstream-first PRs)
  └── omacom/{linux-aurora,mesa,m1n1} (integration/aurora-7.3 + carry.toml -> versioned carry release branches)
        └── omacom/omarchy-pkgs (master: PKGBUILDs pin exact SHAs; edge -> rc -> stable on pkgs.omarchy.org)
              ▲                          ▲
              │                          │
omacom/omarchy (quattro)     omacom/omarchy-mac-pkgs (main: omarchy-mac, omarchy-mac-boot)
omacom/libva-v4l2_request (avd-fixes -> libva-v4l2_request-avd)
              │
              ▼
omacom/omarchy-mac-installer (main: image-builder + Swift Installer + Recovery + signed catalogs)
  └── omacom/homebrew-mac (main: Casks/omarchy.rb tracks catalog-stable.signed.json)

Qualification: omacom/omarchy-maclab (labd, oobd, lab-builder, lab test) + omacom/macvdmtool
```

See [`CONTRIBUTING.md`](../CONTRIBUTING.md) for the full 11-repository ownership table.

## Board-support source-of-truth precedence

Board eligibility is intentionally split by responsibility:

1. **Installer channel gate**: `scripts/supported-models.json` in [omacom/omarchy-mac-installer](https://github.com/omacom/omarchy-mac-installer) decides which boards each public signed catalog admits (`edge`, `rc`, `stable`); `developer`-only boards never enter public catalogs and require sealed developer builds.
2. **Hardware facts & qualification verdicts**: `catalogue/` and published hardware reports in [omacom/omarchy-maclab](https://github.com/omacom/omarchy-maclab) (`https://lab.omarchy-mac.org`) record board capabilities, test runs, and qualification verdicts.
3. **User documentation**: [`mac-manual/content/12-hardware.md`](../mac-manual/content/12-hardware.md) summarizes user-visible Mac support.

## Package split & contract

Each top-level package directory (`omarchy-mac/`, `omarchy-mac-boot/`) meets the package contract in [`README.md`](../README.md) (`.github/scripts/check-scope` checks top-level repository scope and the presence of executable `install` and `test/all` plus `README.md` and `LICENSE`):

- `install DESTDIR`: stages files into an absolute root without enabling or starting services.
- `test/all`: runs isolated tests against a temporary staged root and stubs (never reading host `/usr/share/omarchy-platform`, installed `omarchy-*` binaries, `/sys`, or running services).
- `README.md` and `LICENSE`.
- Zero cross-package or direct runtime-source reads; package-local tests that need the runtime (such as `omarchy-mac-boot/test/mac-update-takeover-test.sh`) consume `OMARCHY_TEST_RUNTIME` and skip when unset, while cross-package and full runtime integration suites live in `test/integration/` using the runtime commit pinned in `test/integration/runtime`.

| Package | Owns | Release cadence & gate |
| --- | --- | --- |
| `omarchy-mac` | Runtime hardware defaults & services: `/usr/share/omarchy-platform/*`, PipeWire/WirePlumber mic/jack/speaker rules, `tiny-dfr`, `mpv` VA-API defaults, Touch ID services & PAM hooks, notch policy/modprobe, Wi-Fi resume/iwd profiles, battery charge limits, GPU/display helpers, Electron/Steam launchers. | Semver in `omarchy-mac/version`; runtime fixes ship without waiting on boot qualification. |
| `omarchy-mac-boot` | Persistent boot chain & lifecycle: mkinitcpio drop-ins & vendor firmware hooks, Aurora Stage 2 / m1n1 / U-Boot / Limine deployment (`bin/omarchy-mac-*`), in-place LUKS encryption & provisioning, `update-verify`, `update-takeover`, factory reset, and snapshot restore checks. | UTC commit date; every boot-critical change requires cold-boot evidence on real Apple Silicon hardware before release. |

## Platform-root contracts (`/usr/share/omarchy-platform/`)

`omarchy-mac` populates `/usr/share/omarchy-platform/` so `omacom/omarchy` stays platform-neutral:

| File | Consumer & format |
| --- | --- |
| `audio.json` | JSON object with `hidden` (regex list of raw/internal PipeWire nodes to hide) and `replaced` (array of `{ "node", "by" }` virtual-mic substitutions). |
| `display-cutouts.json` | JSON object `{ "panels": [{ "connector", "width", "height", "top", "cutoutWidth"? }] }` describing notched Retina panel geometry. |
| `displays.conf` | Line-oriented directives (`backlight-skip`, `backlight-prefer`, `ddc-require-connector-ddc`) steering panel backlight selection and skipping DCP SMBus DDC probes. |
| `fingerprint-readers` | Line-oriented status probe pairs (`<path> <state>`, e.g. `/run/omarchy-mac/touchid ready` and `/run/omarchy-mac/touchid available`) read by `omarchy-hw-fingerprint`. |
| `key-names` | Line-oriented `<keysym> <label>` pairs mapping Apple function keys for UI hints (e.g. `XF86MonBrightnessUp F2`). |
| `keymaps` | Line-oriented `<setup's console keymap> <Mac console keymap> <XKB layout> <XKB variant>` rows (e.g. `uk apple-uk gb mac`), read by Omarchy's setup form so a layout picked there becomes the Mac one. The `apple-*` console keymaps ship in `/usr/share/kbd/keymaps/i386/`. |

## Lifecycle dispatch & hook invariants

- **Dispatch entrypoints**: `omarchy-lifecycle-dispatch` in `omacom/omarchy` dispatches package entrypoints under `omarchy-mac/entrypoints/` (`setup-system`, `setup-user`, `enable-fingerprint`, `disable-fingerprint`, `post-install`, `pre-remove`) and `omarchy-mac-boot/entrypoints/` (`setup-boot`, `luks-slots`, `provision-{prepare,commit,verify}`, `reset-{prepare,commit,verify,rollback}`, `update-verify`, `update-takeover`; `omarchy-mac-boot/entrypoints/reset-check` is also shipped as an auxiliary check entrypoint). Changes to entrypoint contracts must add or update coverage in `test/integration/`.
- **Platform gating**: package scripts query `omarchy-hw-platform` (never `uname -m`, `CARCH`, `ConditionArchitecture`, etc.; enforced by `.github/scripts/check-architecture-gates`).
- **udev + pacman hook pairing**: any udev `add` rule that must also apply to devices already present on an upgrading Mac ships a paired libalpm hook under `omarchy-mac/share/libalpm/hooks/` that exits `0` in chroot/unbooted roots and never fails a pacman transaction.
- **Upstream mkinitcpio fixture sync**: `.github/scripts/check-fixture-drift` compares `omarchy-mac-boot/files/etc/mkinitcpio.conf.d/*.conf` against `test/shell.d/fixtures/omarchy-mac-boot-mkinitcpio` in `omacom/omarchy` and warns on drift.

## Tooling & manual layout

- `tools/release/`: `mac-release` (pins `omarchy-mac` / `omarchy-mac-boot` in `omacom/omarchy-pkgs`), `mac-aurora-pin`, and `candidate-set` (GPG-signed test candidate manifests). See [`agents/skills/package-releases.md`](../agents/skills/package-releases.md).
- `tools/acceptance/`: KVM VM acceptance runners (`asahi-fresh/run` and `mac-image/run`) plus offline stubbed runner tests (`tools/acceptance/test/asahi-fresh-run-test.sh` and `tools/acceptance/test/mac-image-run-test.sh`).
- `tools/hardware/`: on-device `mac-check`, `remote-check`, and `evidence-verify` (enforces text-only <= 64 KiB records and immutable SHA-256-pinned URLs in `tools/hardware/evidence/artifacts.tsv`).
- `tools/package-resolution/mac-only`: glob allowlist of Apple Silicon-only package names verified by `.github/workflows/package-resolution.yml` so non-Apple platforms never pull Mac-only packages into their closures.
- `mac-manual/`: static manual site generated by `mac-manual/build.py` and `mac-manual/diagrams/gen.py` (`.github/workflows/mac-manual.yml`).
