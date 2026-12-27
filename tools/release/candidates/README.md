# Test candidate sets

A candidate set is the exact package set an Apple Silicon test image is built from: `omarchy-mac` and `omarchy-mac-boot` from `omacom/omarchy-mac-pkgs`, paired with `omarchy` and `omarchy-settings` from `omacom/omarchy` plus the kernel, Aura/m1n1, U-Boot, and Limine hook from their test lanes. Each set has a directory here whose `manifest.json` records every package's source, version, filename, and SHA-256, the set digest (`set_sha256`, computed as in `mac-release`: the sorted `name version filename sha256` lines), and — when staged remotely — `.location.repository` and `.location.release` naming the access-restricted draft release that holds the set's files.

Sets are for test images only, never for installed systems. Historical September 2026 `quattro-upstream` test sets (`apple-test-*`) were pruned from the active tree and remain in git history.

## Signing and verifying

Sets are signed by the candidate test lane key, which no Omarchy keyring trusts. The owner signs a set with one command from a checkout of this repository (macOS needs Homebrew `bash`, `jq`, `gpg`, and `gh`):

```bash
/opt/homebrew/bin/bash tools/release/candidate-set sign tools/release/candidates/<set>/manifest.json [DIR]
```

Without `DIR`, `sign` reads `.location.repository` and `.location.release` from `manifest.json`, downloads the staged packages from that draft release, checks them against the manifest, creates the key on first use in `~/.local/share/omarchy/candidate-signing` (apart from personal keyrings), writes a detached signature per package and a signed `signing.json` receipt binding the manifest and set digest, verifies the result including a tampered copy, uploads the signatures, receipt, and public key back to the release, and copies `signing.json` beside the manifest. Pass `DIR` to sign a local package directory when `manifest.json` has no `.location`. Commit `signing.json`: its fingerprint is what consumers trust.

```bash
tools/release/candidate-set verify tools/release/candidates/<set>/manifest.json <fingerprint> [DIR]
```

`verify` trusts only the fingerprint it is given, never the key beside the files, and fails on any changed package, receipt, or manifest, a missing signature, or a signature by another key. `tools/release/test/candidate-set` covers these cases with a disposable key.
