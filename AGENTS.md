# Omarchy Mac packages

This repository holds the Apple Silicon add-on packages for Omarchy, the tooling that releases and qualifies them, and the Mac manual. It does not hold the desktop.

## Start here (disclosed references)

- [`docs/architecture.md`](docs/architecture.md) — Apple Silicon repository pin chain, `omarchy-mac` vs `omarchy-mac-boot` split, `/usr/share/omarchy-platform/` schemas, lifecycle entrypoints, and board-support precedence.
- [`CONTRIBUTING.md`](CONTRIBUTING.md) — canonical cross-repository Apple Silicon ownership map and PR rules; send changes that belong elsewhere to their owning repository.
- [`agents/skills/package-releases.md`](agents/skills/package-releases.md) — release bumps, tagging, `tools/release/mac-release`, `tools/package-resolution/mac-only`, and scoped `omarchy-pkgs` promotion rules.
- [`README.md`](README.md) — package contract and quick-start test commands.

## Layout

- `omarchy-mac/`, `omarchy-mac-boot/`: one directory per package, each meeting the package contract in `README.md`.
- `test/integration/`: tests that stage more than one package, or a package against the Omarchy runtime.
- `tools/`: release, acceptance, hardware, and package-resolution tooling.
- `mac-manual/`: the user manual for Omarchy on a Mac.
- `docs/`, `agents/` (including `agents/skills/`), `.greptile/`: contributor architecture, release runbooks, and review rules.

`.github/scripts/check-scope` rejects files outside these directories, the root documents, and `.github/`.

## Rules

- A package never reads another package's tree, and never reads the runtime's source. Tests that need the runtime take a checkout from `OMARCHY_TEST_RUNTIME` and skip without one; a check that stages two packages belongs in `test/integration/`.
- Decide platforms through `omarchy-hw-platform`, never the CPU architecture (enforced by `.github/scripts/check-architecture-gates`).
- Run the suite of every package you change, and `test/integration/all` with `OMARCHY_TEST_RUNTIME` set when a change touches what the runtime reads.
- `omarchy-mac-boot` covers what stays installed and runs again at updates. What runs once to install a Mac belongs in `omacom/omarchy-mac-installer`.
- Change `mac-manual/content/` in the same commit as the user-visible behaviour it describes.
- A udev `add` action that must reach a device already present also gets a pacman hook that does that work on install and upgrade, since on the upgrade that installs the rule no `add` comes. The hook exits 0 in a chroot or an unbooted root, and never fails the transaction. An `add` that should only run when the device appears, such as one tied to the boot splash, does not.
- An invitation is a prompt the runtime shows the owner once, such as the post-update offer to set up a newly found fingerprint reader via `omarchy-hw-fingerprint`. A change that makes one appear, such as a new `fingerprint-readers` entry, ships only after every package and runtime path the invitation leads to is published to the repositories Macs update from.
- Never touch `omarchy-mac/version` outside a dedicated `release/omarchy-mac-<version>` release bump PR (enforced by `.github/scripts/check-version-bump`).

## Tests

- A test passes or fails the same on every machine. It never reads the host's `/usr/share/omarchy-platform`, installed `omarchy-*` commands, `/sys`, or running services: stage into a temporary root, point copies at fixtures, and stub external dependencies, keeping the real commands under test. Where the container can verify units, run `systemd-analyze verify` with `--root` at the staged tree. A pass on a Mac with Omarchy installed says nothing about CI.
- When a change adds a detection path or a fallback, test the inverse too: the new path never hides what the old one found.
- A test that needs something the runtime gained at a later commit moves `test/integration/runtime` to a commit that has it; it does not skip because the current pin lacks it.
- Before calling a change tested, check that CI ran it: a skipped test, or a job that failed before reaching the tests, is not a pass.
- For hardware qualification on a Mac, record the unpatched failing baseline first (including exact kernel, firmware, and any extra carried patches or overlays on the test machine) and run a scenario matrix covering the actual configuration path changed (for example, `sep-readonly` with Touch ID off when adding a `sleep_models` row, full-charge external power as well as battery, scheduled RTC and 30-minute uninterrupted sleep verifying a single resume-count increment, and `display_advice()` / `mac-manual/` coverage whenever external-display sleep remains untested).
- Treat per-feature scenario mapping as a bridge to repeatable tests rather than the end state: codify discovered cases into staged package suites or `omacom/omarchy-maclab` (`lab test` automated and guided manual hardware scenarios for USB, Touch ID, and displays), and once a physical trigger such as lid open/close is proven equivalent to the programmatic suspend/wake path, drive iterations with fast, unattended primitives (`rtcwake` with `systemctl suspend`, timers, or `pm_test`).

## Style

- Bash scripts start with `#!/bin/bash`, indent two spaces, use `[[ ]]` for string and file tests and `(( ))` for numeric ones. In `[[ ]]`, leave variables unquoted on the left-hand side and quote string literals; quote right-hand variables in exact `==`/`!=` comparisons so Bash matches metacharacters literally.
- Prefer a full `if`/`else` over relying on `exit` in one branch.
- Use full English names, and keep comments to three lines or fewer; longer reasoning goes in the commit message.
- In Markdown, write full lines without hard wrapping.
- Commits are atomic and their messages say what changed. Omit Co-Authored-By trailers, "Generated with" banners, and model names from commits, PR titles/descriptions, issues, code, and docs.
