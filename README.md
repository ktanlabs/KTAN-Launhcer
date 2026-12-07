<div align="center">

# 🚀 Ktan Launcher

**An iOS launcher for Minecraft: Java Edition**

Published by **Ktan Labs** · Modified build of the open-source **NCLR** project · Powered by **Horizon**

[![License: LGPL-3.0](https://img.shields.io/badge/License-LGPL--3.0-blue.svg)](LICENSE)
[![Platform](https://img.shields.io/badge/Platform-iOS%2015%2B-lightgrey.svg)](#requirements)
[![Arch](https://img.shields.io/badge/Arch-arm64-orange.svg)](#requirements)
[![CI](https://github.com/ErenKeten/NCLR-en/actions/workflows/ios-build.yml/badge.svg)](.github/workflows/ios-build.yml)
[![LGPL-3.0](https://img.shields.io/badge/LGPL--3.0-section%205%20compliant-green.svg)](NOTICE)

> **This repository is a modified version of NCLR, not the upstream project.**
> Ktan Labs is not the maintainer of NCLR. Content originating from NCLR and Horizon
> keeps its original copyright and licence; Ktan Labs' changes are listed in [`NOTICE`](NOTICE).

</div>

---

## 📑 Table of Contents

- [Overview](#overview)
- [Features](#features)
- [Requirements](#requirements)
- [Install](#install)
- [Build from source](#build-from-source)
- [Startup diagnostics](#startup-diagnostics)
- [Signing](#signing)
- [WASM mod memory](#wasm-mod-memory)
- [Minecraft assets policy](#minecraft-assets-policy)
- [Project layout](#project-layout)
- [Development & contributions](#development--contributions)
- [Licence & attribution](#licence--attribution)
- [Credits](#credits)

---

## Overview

Ktan Launcher is an iOS launcher for **Minecraft: Java Edition**, published by **Ktan Labs**.
It is a modified build of the open-source **NCLR** project, which in turn builds on
**Horizon**, an independent Minecraft client written in Rust and wgpu.

The launcher UI, iOS platform adaptation, touch and keyboard mapping, resource-export
integration and on-device resource assembly come from NCLR. This repository adds
**branding, release engineering, startup diagnostics and signing flows** on top.

Internal identifiers (`NCLR` class/file prefixes, the `nclr` URL scheme, `NCLR*`
preference keys) keep their upstream names on purpose — renaming them would make the
diff against upstream unreadable for reviewers.

---

## Features

| Category | Highlights |
|---|---|
| **Platform** | iOS / iPadOS 15+, arm64, landscape |
| **Languages** | Follows system, English, Turkish — switchable in Settings → Language |
| **Accounts** | Microsoft & official Minecraft account login |
| **Versions** | Mojang official version manifest + on-device resource preparation |
| **Content** | Versions, mods, shaders and resource packs management; PlayHorizon and Modrinth catalogues (version-filtered, sha256/sha512-verified installs) |
| **Touch** | Editable touch layout, button sizes & positions, tap-to-act / hold-to-mine aiming, contextual shield and offhand buttons, automatic system keyboard, independent multi-finger input, multiple named layout profiles with atomic switching |
| **Input** | Tap & toggle trigger modes, gyroscope view with sensitivity and axis inversion, external keyboard & mouse |
| **Networking** | LAN and server multiplayer |
| **Rendering** | Metal rendering, high-refresh-rate display |
| **Mods** | TouchController touch mod (`touch_controller.hmod`), WASM mod memory cap (256–4096 MB) |
| **Diagnostics** | Crash reports, startup log, engine log (`Documents/`); crash analyzer (signals, exceptions, likely cause); quick/deep resource scan and backup-before-rebuild repair; download queue and read-only system status (memory, uptime, storage, thermal state) |

---

## Requirements

- iOS or iPadOS **15.0** or later
- **arm64** device
- Your own signing certificate or a valid sideloading environment to install the app
- A Microsoft account with **Minecraft: Java Edition** access for online features

---

## Install

Ktan Launcher ships as an **unsigned** development build (`KtanLauncher-unsigned.ipa`).
The app must be re-signed by the user with their own Apple developer certificate or a
sideloading tool. Hosts such as **LiveContainer** require the unsigned package; signing,
device authorization and installation are the user's responsibility.

The package contains **only launcher code** — no Minecraft game files. On first version
preparation the app downloads the required files from the selected source.

To sign directly for your own device at build time, see [Signing](#signing).

---

## Build from source

Build environment: **macOS, Xcode, Rust 1.100 toolchain** and the iOS compile targets.

```bash
# 1. Add targets
rustup target add aarch64-apple-ios wasm32-unknown-unknown

# 2. Prepare Horizon
HORIZON_DIR="$PWD/.local/horizon" bash scripts/prepare-horizon.sh

# 3. Build (empty resource bundle)
RESOURCE_DIR="" \
SHIP_BUNDLE="" \
bash ios/build.sh
```

For a release, use the unified build script. It checks the new entry point, builds and
verifies the symbols inside the IPA, and writes a manifest with commit hash, workspace
changes and SHA-256.

```bash
HORIZON_DIR="$PWD/.local/horizon" PROFILE=fast bash scripts/build-launcher.sh
```

Artifacts land in `dist/` together with a `.manifest.json`. You can run the source check
alone with `bash scripts/check-launcher-source.sh`, and re-verify an existing IPA with
`bash scripts/verify-launcher-ipa.sh dist/<file>.ipa`.

**Default build parameters**

| Variable | Default |
|---|---|
| `APP_NAME` | `KtanLauncher` |
| `DISPLAY_NAME` | `Ktan Launcher` |
| `BUNDLE_ID` | `dev.ktanlabs.ktanlauncher` |
| `IPA_NAME` | `KtanLauncher-unsigned.ipa` |

All of them can be overridden with environment variables.

---

## Startup diagnostics

The launcher records diagnostics under `Documents/` (openable in the **Files** app):

| File | Contents |
|---|---|
| `Documents/nclr-startup.log` | Startup stages, host environment and signal info |
| `Documents/engine.log` | Every engine log line (unbuffered) |
| `Documents/crash-reports/` | Crash reports |

Notes:

- The `env:` line records the bundle actually running, the main-thread stack size and
  device memory. When launched by a host (LiveContainer and similar), the host decides
  the Info.plist, main-thread stack and memory budget — the app's own `-stack_size` does
  **not** apply. If the main thread has less than 8 MB of stack, the engine is run on a
  freshly allocated 136 MB stack (thread identity stays `main`, which UIKit requires),
  so a host-imposed 1 MB stack no longer overflows.
- Signal handling runs on a **dedicated signal stack** and writes only with `open`/`write`,
  so a crash or stack overflow is recorded (signal number, fault address, PC/LR) instead
  of vanishing silently.
- Every engine log line is copied to stderr and therefore to `engine.log` without buffering,
  so the last step is visible even when the process is killed by the system.

---

## Signing

Unsigned builds are the default because LiveContainer and sideloading tools re-sign the
app themselves. To sign for your own device at build time:

```bash
CODESIGN_IDENTITY="Apple Distribution: Your Name (TEAMID)" \
PROVISIONING_PROFILE="/path/to/profile.mobileprovision" \
HORIZON_DIR="$PWD/.local/horizon" PROFILE=fast bash scripts/build-launcher.sh
```

CI also supports signing. Set these repository secrets and the workflow produces an
additional `KtanLauncher-signed` artifact:

- `SIGNING_CERTIFICATE_P12` (base64)
- `SIGNING_CERTIFICATE_PASSWORD`
- `PROVISIONING_PROFILE_BASE64`

---

## WASM mod memory

The Horizon runtime allocates one shared linear memory per wasm dependency group.
Previously that memory had no cap (`maximum = None`), so wasmtime reserved the full
**4 GiB** wasm32 address space — on iOS/LiveContainer this squeezed the process budget
and crashed or hung any mod load.

Now `wasm.memory_cap_mib` in `horizon-mods.txt` is a hard cap:

- Default **1024 MB**. Adjustable in **Settings → WASM mod memory** (256–4096 MB,
  256 MB steps), written to the same `wasm.memory_cap_mib` line.
- A mod's `wasm_memory_mib` declared in `horizon-mod.toml` above the cap is clamped
  down to the cap instead of rejecting the whole group.
- Lowering helps iOS memory pressure; raising only relaxes the cap, it does not
  pre-allocate memory. Changes take effect on the next game launch.

---

## Minecraft assets policy

This repository **does not** redistribute any Mojang or Microsoft proprietary Minecraft
assets, and neither do its CI artifacts.

- `.gitignore` excludes `*.jar`, `.local/`, `horizon-client/`, `assets/objects/`, `*.ipa`
- CI builds use empty `SHIP_BUNDLE` and `RESOURCE_DIR`
- The released IPA does not contain the `horizon-client/26.3` resource tree
- The released IPA does not contain `ship.hzr3`
- PR/Issue attachments and build caches must not contain Mojang proprietary assets

**How game files are obtained.** When launching, the launcher follows the Mojang official
version manifest and downloads from the official source by default (64 concurrent
downloads). Switch to the BMCLAPI mirror or change concurrency in
**Settings → Resource download**; if the mirror is missing files, times out or fails
validation, it falls back to the official source automatically. Files are downloaded and
verified on-device and stay local for reuse. Keep Ktan Launcher in the foreground during
first-time resource preparation.

This project does not operate a Minecraft file mirror, cloud drive, torrent, proxy pool
or resource distribution API, and does not resell, re-host or share downloaded game
content. Online login, ownership verification and Minecraft service access are handled
by Microsoft and Mojang's official services; the launcher does not bypass account
verification, ownership checks, payment flows or DRM.

**On-device resource export chain.** The project includes a Rust resource-export and
on-device assembly chain ported and integrated by the author. It lets an iPhone generate
the data tables Horizon needs from the player's own `client.jar`, with no pre-generated
`ship.hzr3` and no desktop preparation tool:

1. Fetch the current version's `client.jar` and resource index from the Mojang manifest
2. `hzr-export` reads the JAR bytecode and Minecraft data files on-device
3. Generates 38 data tables (blocks, items, commands, collisions, entities, rendering,
   structures, creative mode, …)
4. `hzr-device` assembles them into a local resource directory
5. Produces `horizon-resources.json` and a ready marker
6. All raw files and generated results stay on the current device only

---

## TouchController touch mod

`mods/touch-controller/` is a port of the [TouchController](https://github.com/TouchController/TouchController)
core touch operations as an `.hmod` (LGPL-3.0-or-later). Details, options and known
limitations are in [`docs/touch-controller.md`](docs/touch-controller.md).

---

## Project layout

```
.
├── ios/                 iOS shell, build scripts, plists, localization
├── crates/              Rust crates (engine glue, mods, …)
├── port/                Ported dependencies (winit, …)
├── mods/                Bundled mods (touch-controller, …)
├── patches/             Patches applied to Horizon
├── scripts/             Build, check and verify scripts
├── docs/                Documentation
├── .github/workflows/   CI (ktan-launcher-build)
├── NOTICE               Modified-work notice (LGPL-3.0 §5)
└── LICENSE              LGPL-3.0
```

---

## Development & contributions

Before submitting, make sure changes only touch project source, scripts, tests and docs.
The following are **not** accepted:

- Minecraft client or server JARs
- Official resource indexes and objects
- Official textures, sounds, music, language files and fonts
- `ship.hzr3` or other bundles generated from official files
- Mojang, Microsoft or third-party account tokens
- Code that bypasses login, ownership verification or payment flows

When touching third-party mods, shaders, resource packs or libraries, follow their
respective licences.

---

## Licence & attribution

Ktan Launcher is distributed under the **GNU Lesser General Public License v3.0**,
the licence NCLR uses. See [`LICENSE`](LICENSE).

Because this is a modified version, LGPL-3.0 section 5 applies:

- original copyright notices are kept; [`NOTICE`](NOTICE) names the upstream project,
  its authors (**ZRXMAXLNX** and **Kexin**) and the engine (**Horizon**);
- [`NOTICE`](NOTICE) lists what Ktan Labs changed, so nobody mistakes this build for
  the upstream one;
- the full source of this build is this repository, published under the same licence;
- branding changed, but the code did not become proprietary — every right the LGPL
  grants over this work stays in place.

Third-party components keep their own licences and notices.

Minecraft, Mojang and Xbox are trademarks or registered trademarks of their respective
owners. This project claims no rights over those names, trademarks or game content.

---

## Credits

- **Horizon** project and all its contributors
- **NCLR** authors — **ZRXMAXLNX** and **Kexin**
- **winit** and the Rust community
- **Ktan Labs**

---

<div align="center">
<sub>Ktan Launcher is not affiliated with Mojang Studios or Microsoft.</sub>
</div>
