# Package releases and promotions

Follow this procedure when releasing `omarchy-mac`, `omarchy-mac-boot`, or adding new Apple Silicon package dependencies.

## Versioning & tags

- **`omarchy-mac`**: semver stored in `omarchy-mac/version`. Regular PRs never edit `omarchy-mac/version` (enforced by `.github/scripts/check-version-bump`). Bump it in a dedicated PR from branch `release/omarchy-mac-<new-version>` that touches only `omarchy-mac/version`, then tag `omarchy-mac-v<new-version>` (tags never move).
- **`omarchy-mac-boot`**: versioned by the UTC date (`YYYYMMDD`) of the pinned commit in `omacom/omarchy-pkgs`; nothing to bump here. Tag `omarchy-mac-boot-v<YYYYMMDD>` (tags never move).

## Release & channel flow

1. Ensure CI passes on `main` (`.github/workflows/tests.yml` and `.github/workflows/mac-manual.yml`). For boot-critical `omarchy-mac-boot` changes, collect cold-boot evidence from real Apple Silicon Macs before promotion (runtime-only `omarchy-mac` moves do not require boot-hardware evidence).
2. Run `tools/release/mac-release [--dry-run] [--package NAME]... <OMARCHY_MAC_PKGS_COMMIT>` (requires Bash 4+; on macOS use `/opt/homebrew/bin/bash`) to open the pin PR in `omacom/omarchy-pkgs` moving `_commit`, `pkgver`, `pkgrel`, and source checksums. Without `--package`, `mac-release` moves both `omarchy-mac` and `omarchy-mac-boot`; pass `--package omarchy-mac` for runtime-only releases so `omarchy-mac-boot` is not moved without boot qualification.
3. Once merged into `omacom/omarchy-pkgs`, CI publishes signed `aarch64` packages to `edge`.
4. Channel promotions (`edge -> rc -> stable`) run in `omacom/omarchy-pkgs` via `.github/workflows/promote.yml` (taking `direction`, `packages`, and `dry_run` inputs) after VM acceptance evidence and any required boot-hardware qualification are green. A blank `packages` input promotes every eligible package (including boot builds); for scoped releases, always list the exact qualified packages explicitly in `packages`. Note that `tools/release/mac-release`'s legacy `--to` advance step predates `promote.yml` and references the retired `bin/repo` helper.

## Dependency & invitation ordering

- **Mandatory runtime dependencies** go in `pkgbuilds/omarchy-mac/PKGBUILD` (`depends`) in `omacom/omarchy-pkgs`, so fresh installs include them offline and upgrades pick them up via `pacman -Syu`. Any scoped promotion of `omarchy-mac` via `promote.yml` must explicitly list every newly added dependency alongside `omarchy-mac` in its `packages` input.
- **Optional removable defaults** go in `install/omarchy-aarch64-apple.packages` in `omacom/omarchy`. Promote any newly added package to target channels before an `omarchy` release carrying it ships there so image builds and upgrades resolve cleanly.
- **Apple-only package registration**: register any new Apple Silicon-only package name or glob in `tools/package-resolution/mac-only` so `.github/workflows/package-resolution.yml` keeps non-Apple closures clean.
- **Invitation ship order**: never release an invitation trigger (such as a new `omarchy-mac/share/omarchy-platform/fingerprint-readers` entry) until every package and runtime path the prompt leads to is already published to the channels Macs update from.

## Candidate test sets

`tools/release/candidate-set` signs and verifies test-only package manifests with a dedicated candidate-signing key (never trusted by Omarchy keyrings); see `tools/release/candidates/README.md` and `tools/release/test/candidate-set`.
