# Changelog

All notable changes to **Ktan Launcher** are documented here. The format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and this project
adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html) where
applicable.

Published by **Ktan Labs** · Modified build of the open-source NCLR project ·
Powered by Horizon · Licence: LGPL-3.0.

## [1.9.0] - 2026-12-07

### Added
- **First-launch guide.** A three-step onboarding runs once on a fresh install:
  what the launcher is, the touch-controller choice (touchpad or keypad), and a
  readiness page that reports the selected version and whether the resource tree
  exists, with a button that starts preparation there. Skipping is always
  available, and **重新显示首次启动引导** in Settings brings it back.
- **Control layout profiles.** `Documents/touchpad-profiles/` now holds several
  named touch layouts, indexed by `Documents/touchpad-profiles.json`. Switching
  first saves the layout in use and then copies the chosen file over
  `Documents/touchpad.json`, so a failed switch leaves the previous layout
  untouched. Profiles can be created, duplicated, renamed and deleted (the
  active one is protected); the touch page shows the active profile and opens
  the manager.
- **Download queue panel.** Resource preparation and Modrinth installs report
  into one queue (`Documents/download-queue.json`, last 40 entries) that shows
  title, file, state, percentage and time, and clears finished entries on
  request. Entries still running when the app exited are marked interrupted at
  the next launch instead of looking active.
- **System status panel.** Read-only snapshot refreshed every second: resident
  and virtual memory from `task_info`, process uptime, free/total storage,
  thermal state and Low Power Mode, the selected version with the active
  controller and resource readiness, and the size of the startup log.
- **Lobby dashboard.** The home page opens with a brand row naming the build and
  a quick-action card (scan & repair, download queue, system status, layout
  profiles) instead of one maintenance button.

### Changed
- The Settings diagnostics card now also opens the download queue and system
  status panels.
- `NCLRVersionName` reports `V1.9.0` (it still said `V1.0.0`), so the About card
  and the brand row show the installed version.

## [1.8.0] - 2026-12-07

### Added
- **Modrinth catalogue** for resource packs and shaders. The pack pages now
  offer **Modrinth 目录**, which searches `api.modrinth.com/v2/search` with the
  selected Minecraft version and the page's project type as facets, shows the
  project icon, author, downloads and categories, and installs the newest
  version tagged for that game version into `Documents/resourcepacks` or
  `Documents/shaderpacks`. A project with no file for the selected version is
  refused with the versions it does offer rather than installed with the wrong
  pack format. Every request sends the User-Agent Modrinth requires, search is
  debounced and cancellable, downloads show byte progress, only `https` download
  URLs are accepted, and a file is moved into place only after its **sha512**
  matches the hash the API publishes. Installed files are tracked in
  `Documents/<directory>.modrinth.json`, so they can be listed as installed and
  removed after a confirmation prompt. Nothing is scraped from HTML.
- **File maintenance with a backup step.** The home page's repair entry now
  opens quick scan / deep scan / rebuild instead of deleting the prepared
  resource tree. Scans report file count, size, empty files, missing readiness
  marker and (deep) broken metadata JSON. Rebuild moves the prepared tree to a
  timestamped `backup-*` folder first; worlds, mods, shaders and resource packs
  are outside that tree and are never touched.
- **Crash analyzer.** Settings → 崩溃分析 reads `Documents/ktan-startup.log`
  and explains the last run instead of only listing raw lines: the installed
  build marker, every `FATAL signal` with its signal translated into words
  (SIGSEGV, SIGABRT, …), the record time, uncaught exceptions, and the likely
  cause with an action (memory pressure, unprepared resource tree, Metal
  swapchain failure, host/LiveContainer stack limits, touch-overlay churn).
  The last 40 log lines are shown in monospace and the whole report can be
  copied for a bug report. It is local only: nothing is uploaded and the log is
  never modified or deleted.
- **New brand mark.** The 2026 pixel-art logo is wired into the icon pipeline
  (`assets/brand/logo-pixel-2026.png`, `scripts/make-brand-assets.py`), so every
  AppIcon size and the in-app mark are generated from it.

### Fixed
- **Touch bridge overlay lifecycle (dead touch screen class):** when a rebuild
  needed a new overlay window (a changed window scene, LiveContainer/host
  churn), the previous overlay was dropped from the property but stayed visible
  above the game. A clear window with no recognizer still consumes hit-tests,
  so every later tap went into an invisible window and the game ignored touch
  while rendering normally. Replaced overlays are now hidden, made
  non-interactive, detached from the scene and kept in a bounded list; `stop`
  retires the current overlay as well.
- **Repair no longer deletes without consent:** the old handler removed the
  prepared tree immediately, and it built the path from the selected version
  while the preparer always writes `Documents/horizon-client/26.3`, so on any
  other version it either missed the tree or deleted the wrong folder. Launch,
  the preparer and maintenance now share one constant for that path, and nothing
  is deleted: a rebuild moves the tree to a timestamped backup first.

### Changed
- Build marker reads `launcher-v13`; the launcher version is `1.8.0`.

### Verified in this environment
- `scripts/check-launcher-source.sh` passes (Objective-C block/method structure
  and the touchpad/touch-bridge asset checks).
- The icon pipeline regenerates all nine icon sizes and the in-app mark.

### Not verified in this environment
- The IPA was **not** built (this machine has no macOS/Xcode or iOS SDK) and
  nothing was installed or tested on a device.
- The new Objective-C was **not** compiled; only the structural source check
  above plus an Objective-C grammar parse were run (the parse reports the same
  four pre-existing grammar-level errors before and after the change).
- The crash analyzer was not opened on a device; its analysis was checked only
  by reading the code.
- Modrinth was verified at the API level (search and project-version responses
  inspected) but the in-app flow was not exercised.

## [1.7.0] - 2026-12-06

### Fixed
- **LiveContainer touch death:** the watchdog re-discovered the key window every
  second and tore the touch bridge down whenever that window changed, which
  cancelled every in-flight finger and could leave the bridge on a window
  that never received touches. The bridge now stays pinned to the live Winit
  window it was installed on and is only rebuilt when that window actually
  disappears.
- **Touch bridge stability:** `ensureTouchBridge` prefers the already-installed
  Winit window over a freshly reported key window, so transient key-window
  changes (IME, system UI, scene churn) no longer reset touch state.

- **Touch regression (aiming mode):** the touch bridge pruned tracked fingers
  against a single event's `allTouches`, which only contains that event's
  fingers, so every multi-touch (and even sequential) press cancelled the
  others and the UI looked dead. The pruning helper is removed; cancellation
  is now kept only on genuine app state changes (background, scene change).
- **Orphan touch filtering (winit):** the `DROPPED_TOUCHES` filter keyed on
  `UITouch` pointer addresses, which UIKit reuses, and could drop later,
  unrelated touches. Orphan lifts are now handled in the engine through the
  `contact_count` guard, so walking and flying can be pressed together.
- **Aim-mode tap semantics:** a short tap now attacks unless the held item
  places or uses on a surface (blocks, buckets, food, boats, spawn eggs, bone
  meal, flint and steel, …). Tapping a block with a sword or pickaxe no longer
  right-clicks into nothing. Placement and use are preserved for the items that
  need them.
- **Automatic keyboard:** a text field that takes focus shows the system
  keyboard by itself; tapping anywhere outside the field (or the surface)
  clears the focus and dismisses the keyboard. The touch bridge stays up while
  the keyboard is shown so those taps reach the game.

### Diagnostics
- **Touch/IME tracing:** `ktan-startup.log` now records every touch-bridge
  ensure/rebuild/remove decision, key-window restoration, IME begin/end with
  the window it attached to, and `makeKeyWindow` calls from `touchesBegan`,
  so a device log can settle whether touch death comes from bridge rebuilds
  or from the IME keyboard window.
- **Dialog focus:** in a dialog with several inputs, only the tapped field owns
  the keyboard; a dialog full of inputs no longer opens with the keyboard
  covering it.

### Changed
- **Rebrand:** the startup log is now `ktan-startup.log` (was
  `nclr-startup.log`); the build marker reads `ktan build: launcher-v6`.
- **Responsive launcher:** launcher pages stay in a readable, centred column
  (max 780 pt) on tablets; the keymap editor preview follows the window
  height.
- **CI:** the Rust iOS build now uses a build cache and the fast profile
  compiles with fewer, larger codegen units.

### Notes for testers
- Aiming mode no longer draws fixed Attack / Use buttons; a tap acts where the
  crosshair points and a hold keeps mining.
- Shield and swap-hands buttons appear only while they would do something
  (shield equipped and enabled; offhand item present).
- World gestures are always on in the experimental (pixel) control scheme.

## [1.6.0] - Ktan Labs era

### Added
- **LiveContainer compatibility:** the engine runs on a 136 MB stack when the
  main thread stack is under 8 MB, avoiding the stack overflow that killed the
  process under LiveContainer. Stack switch hardened (safer threshold, full
  caller-saved clobber list, abnormal-exit handling, `panic = abort`).
- **Native iOS account management** and multi-account login.
- **English and Turkish localisation** of the launcher.
- **Rebrand to Ktan Launcher / Ktan Labs:** bundle `dev.ktanlabs.ktanlauncher`,
  README in English only, `NOTICE` (LGPL-3.0, section 5) preserved.
- **iOS 17/18 touch bridge** on its own overlay window above the game, with
  opt-in pointer APIs on iPhone so the game dot can replace the system mouse.
- **In-game touch controls:** custom translucent controls, launcher opacity and
  mode, hotbar tap, convenient key picker, editable joystick, fullscreen
  canvas, FPS-style layout editor.
- **Frame pacing:** ProMotion / 120 Hz display link, uncapped presentation,
  forced unlimited FPS.
- **Mod, shader and resource pack pages**, with hmod import and per-mod switches.
- **Startup diagnostics:** build marker line at launch, `engine.log` /
  `ktan-startup.log`, guarded `fprintf` in exception handlers.

### Fixed
- Touch input: keep in-game touches alive across multi-touch; keep sneak and
  descent held independently; keep the attack indicator on the player's setting;
  hide touch controls while an iOS gamepad is connected.
- LiveContainer: touches no longer die after the first few seconds; the shell
  cancels everything on app state changes.
- iOS build: inline asm register-width mismatch, empty `SHIP_BUNDLE`,
  duplicate Cargo patch hunk, winit patch kept out of `Cargo.toml`.
- WASM: reserve no linear-memory address space so several wasm groups load.
- Pointer interactions kept off iPhone touch windows; system-tracked dot pointer
  used on iPad menus.

### Changed
- Launcher UI: monochrome theme, always-visible sidebar navigation, table-based
  nav, safe-area and compact-window adaptation, brand mark centred optically.

## [1.2.0] - NCLR L2

### Added
- Always-visible navigation and iOS uncapped presentation.
- Icon navigation with glyph icon titles; full-width nav rows.
- Sidebar content kept inside the safe area; brand height fixes.

### Fixed
- Compact nav title variable; layer tree helper forward declaration.

## [1.1.0] - NCLR L1.1

### Added
- Fullscreen touch surface and exact touch mapping.
- Editable joystick, fullscreen canvas, smaller original logo.
- Shader and resource pack pages; hmod import into `horizon-mods`.
- 120 Hz display link; ProMotion frame duration.
- Touch keymap and settings expansion.

### Fixed
- Touch: hotbar tap, custom controls, opacity and mode.
- Launcher: compact windows, safe areas, monochrome theme.
- Build: winit patch kept out of `Cargo.toml` hunk.

## [1.0.0] - NCLR L1

### Added
- Initial iOS launcher for Minecraft: Java Edition, built on Horizon.
- Touch input integration in the engine build.
- CI: GitHub Actions (xcode runner), CircleCI and Codemagic macOS builds.
- gh-pages site deployment through Actions.

---

_Ktan Labs · ktanlabs · LGPL-3.0_