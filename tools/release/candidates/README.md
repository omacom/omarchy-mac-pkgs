# Test candidate sets

A candidate set is the exact package set an Apple Silicon test image is built from: `omarchy-mac` and `omarchy-mac-boot` from `omacom/omarchy-mac-pkgs`, paired with `omarchy` and `omarchy-settings` from `omacom/omarchy` plus the kernel, Aura/m1n1, U-Boot, and Limine hook from their test lanes. Each set has a directory here whose `manifest.json` sets `schema` to `1` and `candidate_only` to `true`. It records every package's source, version, filename, and SHA-256, the set digest (`set_sha256`, computed as in `mac-release`: the sorted `name version filename sha256` lines), and — when staged remotely — `.location.repository` and `.location.release` naming the access-restricted draft release that holds the set's files.

Sets are for test images only, never for installed systems. Historical September 2026 `quattro-upstream` test sets (`apple-test-*`) were pruned from the active tree and remain in git history.

## Signing and verifying

Use Homebrew Bash on macOS for both commands. Both need `jq` and `gpg`, and remote sets also need `gh`.

```bash
/opt/homebrew/bin/bash tools/release/candidate-set sign tools/release/candidates/<set>/manifest.json [DIR]
```

`sign` checks the packages against the manifest, creates the test lane key on first use by default in `~/.local/share/omarchy/candidate-signing`, signs each package and the `signing.json` receipt binding the manifest and set digest, then verifies the set and checks that a tampered copy fails. No Omarchy keyring trusts this key.

- Without `DIR`, both commands download from the draft release named by `.location.repository` and `.location.release`. `sign` uploads the signatures, receipt and public key and copies the receipt beside the manifest.
- With `DIR`, both commands use local files even if the manifest names a release. `sign` leaves the receipt in `DIR`. Copy it beside the manifest if the two directories differ.

Commit `signing.json` beside the manifest so consumers can get the expected fingerprint from the reviewed receipt.

```bash
/opt/homebrew/bin/bash tools/release/candidate-set verify tools/release/candidates/<set>/manifest.json <fingerprint> [DIR]
```

`verify` trusts only the fingerprint it is given, never the key beside the files, and fails on any changed package, receipt, or manifest, a missing signature, or a signature by another key. `tools/release/test/candidate-set` covers these cases with a disposable key.
