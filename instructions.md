# Markha — project rules

## Stack (locked)

- **Swift 6 / SwiftPM**, `swift-tools-version:5.9`, platform `macOS 26`.
- **AppKit shell** (`AppDelegate`, `MenuBarController`, window controllers) +
  **SwiftUI** for the window content (`Sources/Markha/UI/`).
- **rclone `bisync`** is the sync engine — Markha never reimplements sync, it
  drives and supervises the process.
- No third-party dependencies. Keep it that way unless there's a strong reason.

## Layout

| Path | Holds |
|---|---|
| `app/Sources/Markha/` | app + engine sources |
| `app/Sources/Markha/UI/` | SwiftUI views, `Theme` is the single source of status → words/symbol/color |
| `app/scripts/build.sh` | builds + ad-hoc-signs `app/build/Markha.app` (signing is required for notifications) |
| `app/scripts/install-launchagent.sh` | installs the KeepAlive LaunchAgent |
| `~/.config/markha/` | `config.json` (all profiles) + `profiles/<id>/{filters.txt,skipped.json}` |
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
