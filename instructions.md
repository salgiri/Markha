# Markha — project rules

Two generations live in this repo. **v2 is where new work goes** (branch `feat/v2`); v1 (`app/`) keeps
syncing the owner's real cloud until v2 takes over, and only gets fixes.

## v2 stack (locked 2026-12-05, owner delegated the choice)

- **Shared Rust core** `core/crates/markha-core` (Rust 2024 edition, tokio): profiles, per-cloud runner
  actor, rclone supervision, name repair, skipped files, notification policy. Everything except the UI.
- **Native UI per platform** on top of the core: SwiftUI on macOS 26 (`apps/macos/`, planned), WinUI 3 /
  C# on Windows (`apps/windows/`, later). Bindings through UniFFI (Swift built in; C# via NordSecurity's
  third-party `uniffi-bindgen-cs`).
- **rclone `bisync`** stays the sync engine: one rclone process per run, `--use-json-log`, structured
  output parsed in `rclone/log.rs`. Never scrape free text. rclone gets bundled with the app (pinned
  version) instead of relying on Homebrew.
- **Dependencies:** a small, vetted set (serde, tokio, unicode-normalization, chrono, thiserror,
  tracing, libc). Adding one needs a reason in the commit message.
- `unsafe` is denied crate-wide; the only exceptions live in `src/sys.rs` with SAFETY comments.

## Distribution (owner, 2026-12-05)

- **Public and open source on GitHub**, for other people as well as the owner.
- **No paid Apple Developer account for now** (maybe later). Builds are ad-hoc signed and not
  notarized, so everything must work without a Developer ID: notifications, login item, the bundled
  rclone. README explains the first-launch Gatekeeper step. Notarization is a later add-on, never a
  dependency.
- Design decisions and approved exceptions live in `docs/design.md`.

## v2 rules

- **Pre-flight before every commit:** `scripts/check.sh` (500-line guard, `cargo fmt --check`, clippy
  with `-D warnings`, tests). Size exceptions only via `.guardrails/size-exceptions.txt`, owner-approved.
- **Tests never touch the real setup.** Every path comes from `Env`; tests use `Env::sandbox`. The real
  `~/.config/markha` and the live bisync workdir are read only by `markha-cli check`.
- **Never run v2 against the live cloud while v1 runs.** Two writers on one bisync session is how the
  baseline was destroyed in August 2026. The engine enforces it: it takes v1's own instance lock
  (`~/Library/Application Support/Markha/instance.lock`, `flock`) and refuses to start while v1
  holds it. Cut-over = stop v1 first, then `markha-cli check`.
- **Generated bindings are never edited or committed.** `scripts/build-core-macos.sh` rebuilds the core
  and `apps/macos/Generated/`; `scripts/check.sh` also runs `scripts/smoke-macos.sh` (Swift → core →
  rclone in a sandbox).
- **Credentials stay with rclone.** Markha stores none; a password reaches rclone on stdin, never in
  plain text on a command line, and is checked with the provider before anything is saved.
- **Runner state is owned by the actor.** The UI sends `Command`s and reads `Snapshot`s; no shared locks.
- Every v1 rule below about filters byte-stability, NFC detection, explainable state and bounded
  recovery applies to v2 unchanged.

## v1 stack (legacy, frozen)

- **Swift 6 / SwiftPM**, `swift-tools-version:5.9`, platform `macOS 26`.
- **AppKit shell** (`AppDelegate`, `MenuBarController`, window controllers) +
  **SwiftUI** for the window content (`Sources/Markha/UI/`).
- **rclone `bisync`** is the sync engine — Markha never reimplements sync, it
  drives and supervises the process.
- No third-party dependencies. Keep it that way unless there's a strong reason.

## Layout

v2:

| Path | Holds |
|---|---|
| `core/crates/markha-core/` | the engine: runner actor per cloud, `engine/` manager, watcher, instance lock, `connect/` (providers, sign-in, password change), `deletions/` (files deleted here survive a full re-check: noted before, trashed again after) |
| `core/crates/markha-cli/` | `check` (read-only look at the live setup), `sync-once` (one supervised sync, no window) |
| `core/crates/markha-ffi/` | UniFFI bridge the native apps link (`MarkhaEngine` + `EngineObserver`) |
| `apps/macos/` | Mac app (SwiftPM, macOS 26): `Sources/Markha/` views + `EngineStore`, `Resources/` Info.plist + icon; `Generated/`, `.build/`, `build/` are build output, `Smoke/` the Swift end-to-end check |
| `scripts/` | `check.sh` pre-flight, `guard.sh` size limit, `build-core-macos.sh`, `smoke-macos.sh`, `fetch-rclone-macos.sh`, `build-macos-app.sh [release\|debug]` → `apps/macos/build/app.noindex/Markha.app` (hidden from Spotlight; install by copying to `/Applications`; release = universal arm64 + x86_64, debug = this Mac only), `package-macos.sh` → `dist/Markha-<version>.dmg` + `.sha256` for a GitHub release, `make-icons-macos.sh` (logo → app and menu bar icons) |
| `scripts/screenshots-macos.sh` | regenerates the README screenshots (`docs/images/<scene>-light/-dark.png`) from the real app in demo mode; run it after any visible UI change |
| `apps/macos/Sources/Markha/Updates.swift` | the daily new-version check (GitHub `releases/latest`); the core's `update.rs` reads the answer. Demo copies check too but never notify or write the real preferences; `MARKHA_DEMO_NEWER=2.1.0` fakes a newer release |
| `.github/workflows/check.yml` | CI: `check.sh` on `macos-26` for every push and PR, pinned rclone on `PATH` |
| `~/Library/Logs/Markha/markha.log` | v2's log (`markha-core/src/logfile.rs`): info+, redacted, 0600, rotates at 5 MB to `markha.1.log`; started by `start_log` before the engine |
| `logo/` | the owner's logo, the source of every icon: `logotype.svg` (the mark), `attention.svg` (the mark with "!", for problems) |

Demo mode: `MARKHA_SANDBOX=<folder>` runs the app on a sandboxed config/state instead of `~/.config/markha`;
only then `MARKHA_DEMO_PANE` (`skipped`, `settings`, `add`, `rename`, `appsettings`) and `MARKHA_DEMO_CLOUD=<id>` pick the opening screen.
A demo run logs to `<sandbox>/logs/markha.log`.

v1:

| Path | Holds |
|---|---|
| `app/Sources/Markha/` | app + engine sources |
| `app/Sources/Markha/UI/` | SwiftUI views, `Theme` is the single source of status → words/symbol/color |
| `app/scripts/build.sh` | builds + ad-hoc-signs `app/build/Markha.app` (signing is required for notifications) |
| `app/scripts/install-launchagent.sh` | installs the KeepAlive LaunchAgent |
| `~/.config/markha/` | `config.json` (all profiles) + `profiles/<id>/{filters.txt,skipped.json,deleted-here.json}` (the last is only there between a re-check's start and its success) |
| `~/Library/Logs/Markha/markha.log` | rotating app log |

## Rules

- **Everything in English** — code, comments, docs, commits, UI strings.
- **Persisted models decode resiliently.** Every `Codable` the app writes to disk
  uses `decodeIfPresent` with a fallback per field, so adding a field never wipes
  a user's profile. Follow the pattern in `Config.init(from:)`.
- **The filters file must stay byte-stable** when nothing has actually changed —
  bisync stores its hash and demands a `--resync` when it moves. Any change to
  how `writeFiltersFile()` orders or formats lines is a breaking change.
- **Never call `Bundle.module`.** SwiftPM's generated accessor falls back to an absolute
  `.build/...` path from the build machine; under a TCC-protected folder that `open()` blocks the
  calling thread forever (and its `fatalError` path becomes a launchd respawn loop). Use
  `AppResources.url(forResource:withExtension:)`.
- **Never compare `String`s to detect Unicode normalization.** Swift string
  equality folds canonical equivalents (NFD == NFC), which silently disables such
  checks. Use `PathSanitizer.isDecomposed(_:)` (scalar comparison).
- **State must be explainable.** Surfacing a count is not enough — persist the
  reason next to the fact so the UI can say *which* file and *why*
  (see `SkippedFile`).
- **View models rebuild on every status tick.** Anything `vmList()` touches must
  be cheap or cached (`SkipStore` caches by mtime).
- **Engine mutations are lock-guarded.** `SyncEngine` runs on its own queue; the
  menu reads from the main thread. Keep new state behind `stateLock`, and keep
  `ProfileRunner` config access behind `configLock`.
- **Auto-recovery is always bounded.** Every retry path has a counter and a
  visible terminal state; never loop indefinitely.
- Build check before calling anything done: `cd app && swift build`, then
  `./scripts/build.sh` for a runnable bundle.
- Restarting the running app (`launchctl kickstart -k gui/$UID/app.markha.Markha`)
  interrupts an in-flight sync — ask first.
