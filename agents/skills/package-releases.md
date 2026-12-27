# Package releases and promotions

Follow this procedure when releasing `omarchy-mac`, `omarchy-mac-boot`, or adding new Apple Silicon package dependencies.

## Versioning & tags

- **`omarchy-mac`**: semver stored in `omarchy-mac/version`. Regular PRs never edit `omarchy-mac/version` (enforced by `.github/scripts/check-version-bump`). Bump it in a dedicated PR from branch `release/omarchy-mac-<new-version>` that touches only `omarchy-mac/version`, then tag `omarchy-mac-v<new-version>` (tags never move).
- **`omarchy-mac-boot`**: versioned by the UTC date (`YYYYMMDD`) of the pinned commit in `omacom/omarchy-pkgs`; nothing to bump here. Tag `omarchy-mac-boot-v<YYYYMMDD>` (tags never move).

## Release & channel flow

1. Check the package tests and package resolution on `main`, plus the manual build when its paths changed. Collect cold-boot evidence from real Apple Silicon Macs before releasing boot-critical changes.
2. Preview the pin with `tools/release/mac-release --dry-run [--package NAME]... <full-main-commit-sha>` using Bash 5 (on macOS, `/opt/homebrew/bin/bash`). The default set includes the kernel and bootloaders and can move both Mac recipe pins. For a runtime-only release, pass `--package omarchy-mac` on every invocation. Check the planned changes to `_commit`, `pkgver`, `pkgrel` and source checksums, then repeat without `--dry-run` to open the pin PR in `omacom/omarchy-pkgs`. Stop there and use the promotion workflow below once the packages reach edge.
3. Once merged into `omacom/omarchy-pkgs`, CI publishes signed `aarch64` packages to `edge`.
4. Channel promotions (`edge -> rc -> stable`) run in `omacom/omarchy-pkgs` via `.github/workflows/promote.yml` (taking `direction`, `packages`, and `dry_run` inputs) after VM acceptance evidence and any required boot-hardware qualification are green. A blank `packages` input promotes every eligible package (including boot builds); for scoped releases, always list the exact qualified packages explicitly in `packages`. Note that `tools/release/mac-release`'s legacy `--to` advance step predates `promote.yml` and references the retired `bin/repo` helper.

## Dependency & invitation ordering

- **Mandatory runtime dependencies** go in `pkgbuilds/omarchy-mac/PKGBUILD` (`depends`) in `omacom/omarchy-pkgs`, so fresh installs include them offline and upgrades pick them up via `pacman -Syu`. Any scoped promotion of `omarchy-mac` via `promote.yml` must explicitly list every newly added dependency alongside `omarchy-mac` in its `packages` input.
- **Optional removable defaults** go in `install/omarchy-aarch64-apple.packages` in `omacom/omarchy`. Promote any newly added package to target channels before an `omarchy` release carrying it ships there so image builds and upgrades resolve cleanly.
- **Apple-only package registration**: register any new Apple Silicon-only package name or glob in `tools/package-resolution/mac-only` so `.github/workflows/package-resolution.yml` keeps non-Apple closures clean.
- **Invitation ship order**: never release an invitation trigger (such as a new `omarchy-mac/share/omarchy-platform/fingerprint-readers` entry) until every package and runtime path the prompt leads to is already published to the channels Macs update from.

## Candidate test sets

`tools/release/candidate-set` signs and verifies test-only package manifests with a dedicated candidate-signing key (never trusted by Omarchy keyrings); see `tools/release/candidates/README.md` and `tools/release/test/candidate-set`.
