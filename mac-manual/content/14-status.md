---
title: Status
description: What the first release of the Apple Silicon stack ships, and what is deliberately left out of it.
section: Reference
---

Omarchy 4.5 is the first release of this stack: its Mac packages are on the `stable` channel, and the installer's stable catalog is published. The packages are built here, in omacom/omarchy-mac-pkgs, for official Omarchy, which took in the generic Mac changes through [omacom/omarchy#14431](https://github.com/omacom/omarchy/pull/14431), following [the convergence spec](https://github.com/omacom/omarchy-mac/blob/quattro-upstream/docs/apple-silicon-convergence.md).

## In the first release

- M1 and M2 Macs. The catalogs also admit M3 Macs, except the M3 Ultra Mac Studio, and the MacBook Neo. See [Hardware support]({{page:hardware}}).
- Touch ID, experimental and off until you turn it on, on MacBooks with an M2, M2 Pro or M2 Max, the M3 MacBook Air and the MacBook Neo. The first release left out M1 Macs because their Secure Enclave blocked fingerprint matching.

## Touch ID on M1 Macs

With a kernel that protects the shared records during setup, you can also turn on Touch ID on the M1 MacBook Air and the 14-inch and 16-inch MacBook Pro with M1 Max. The 13-inch M1 MacBook Pro and M1 Pro models still lack support. See [Turning on Touch ID]({{page:security}}#turning-on-touch-id).

## Still to come

The move for existing Macs is switched on once it has been accepted for each kind of install. [Moving an existing Mac]({{page:migrate}}) says where it stands.

## Not in the first release

- M4 and M5 Macs and Secure Enclave disk encryption. Each is separate work.
- MLX, which is not supported. An optional `omarchy-mac-ml` package exists, but it is not part of the release.
- Encrypting an unencrypted Mac in place while moving it from an earlier install. It may come later as an opt-in.
- The Asahi kernel as a supported choice. Every Mac runs Aurora.
- A portable installer that runs without installing a privileged helper.
- Moving the installer's signing identity and catalog hosting to Omarchy's own. That is a later configuration change.

Known hardware issues are listed under [Hardware support]({{page:hardware}}).
