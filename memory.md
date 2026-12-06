# Markha — rolling state

## Sitrep (2026-12-05, evening)

**v2 is live since 2026-12-05 14:15Z** (`/Applications/Markha.app`, login item). v1 stopped cleanly
while idle; its LaunchAgent plist is parked with a backup of `~/.config/markha` and the bisync workdir
in `~/Library/Application Support/Markha-v1-backup-2026-12-05/`. `markha-cli check` said "take over
without a re-check"; v2 opened on v1's state (Up to date). **Rollback:** quit v2, turn off its login
item, rebuild v1 (`app/scripts/build.sh`; its old build was deleted 2026-12-05 at the owner's request,
only `/Applications/Markha.app` stays), move the plist back to `~/Library/LaunchAgents/`,
`launchctl bootstrap gui/$UID <plist>`.
Owner still has to allow Markha in System Settings › Notifications (stored refusal, see Lessons).

v2 on branch `feat/v2`, uncommitted. Shared Rust core + native UI per platform. Owner: no paid Apple
account for now (public GitHub, ad-hoc signed), native controls approved, Markha is for other people
too, v1 may be switched out whenever needed. Done in `core/`: sync engine, per-cloud runner actor,
engine manager, folder watcher, instance lock shared with v1, `connect/` (sign-in, password change),
`markha-cli check|sync-once`, `markha-ffi` (UniFFI 0.33). Pinned rclone 1.74.2 bundled. 59 tests
green. **First live run (2026-12-05 13:14–13:20Z)** synced the real cloud via `markha-cli sync-once`;
v1 restarted cleanly on v2's state.

**Mac app (`apps/macos/`, provisional design: owner's references not in yet):** menu bar icon +
popover, main window (sidebar of clouds, status / held-out files / settings panes, add-a-cloud flow),
app settings, login item, native notifications, Quit waits for rclone. Reviewed on demo data
(`MARKHA_SANDBOX`) in every state; never run against the live cloud while v1 runs (the lock refuses).
Not yet: x86_64 build of the core, design pass. Notebook:
`tasks/2026-12-05-markha-v2-rewrite-proposal/`.

Raw Mail.ru tokens from before the September fix still sit in `launchd.err.log` and `mailrusync.log`.

## Decisions

- **2026-12-05 — connecting a cloud: check first, save second.** A password is checked against the
  provider on an on-the-fly remote (`:mailru:` + `RCLONE_MAILRU_*` env) before `config create`, so a
  refusal leaves nothing behind; a new password replaces the old only once accepted. Browser
  sign-in is one `rclone config create` process (rclone runs the browser flow, the token never hits
  argv; cancel writes nothing). Plain passwords reach rclone only on stdin; the obscured form on argv
  is accepted (same-user readable, as is rclone.conf). Options go as `key=value`.
- **2026-12-05 — rclone pinned at 1.74.2** for the Mac app, both architectures checked against
  SHA-256 pins that rclone.org and GitHub agree on, joined with `lipo`.
- **2026-12-05 — public GitHub release, no paid Apple Developer account for now.** Ad-hoc signed,
  not notarized; everything must work without a Developer ID. Native controls approved as an
  exception to the design rules (`docs/design.md`). Audience: other people too, not just the owner.

- **2026-12-05 — v2 = shared Rust core + native UI per platform** (SwiftUI on macOS, WinUI 3 on
  Windows), bridged with UniFFI. Owner wants both platforms and delegated the choice. Rust earns its
  place by sharing the tricky logic, not by speed (rclone does the transfers).
- **2026-12-05 — one rclone process per run with `--use-json-log`, not a long-running `rclone rcd`.**
  Per-file errors carry `object` and stats lines carry `core/stats`, which is all v1 scraped text for;
  a process per run keeps clouds isolated and needs no port, auth or socket (same on Windows).
- **2026-12-05 — v2 never recreates a missing local folder after the first sync.** An unplugged drive
  would otherwise read as "the user deleted everything".

- **2026-09-01 — single instance via `flock`, first-come-first-served.** Kernel-released on any
  death, so a SIGKILL cannot leave a lock that blocks every future launch. The loser posts a
  DistributedNotification so the incumbent shows its window, then `exit(0)` — which requires
  `KeepAlive:{SuccessfulExit:false}` in the LaunchAgent, or launchd respawns the loser forever.
- **2026-09-01 — automatic sync triggers are rate-limited, user actions are not.** A failure
  schedules its own retry at 5/15/45/120 min; timers and the file watcher are dropped inside that
  window. A full `--resync` costs the better part of an hour on this remote.
- **2026-09-01 — `--resync-mode newer` for every re-baseline.** rclone's default is "path1 wins",
  which after a long outage silently overwrites newer remote files with stale local ones.
- **2026-09-01 — never delete a bisync lock whose PID is alive.** The old `force: true` sweep is
  what let two instances corrupt one session.

- 2026-12-05: the owner's logo (`logo/`) is the brand mark: app icon (v1's blue) and menu bar,
  attention variant for problems. Spec in `docs/design.md` › Brand mark.

- 2026-12-05: Yandex Disk is off the "add a cloud" list (owner: keep only clouds that sync like
  Mail.ru). rclone's bisync tests fail on `yandex` almost entirely; Google Drive, OneDrive and Box
  are fully supported, Dropbox only flags accented-name normalization. Re-add Yandex after a real
  two-way sync passes. None of the five is tested in Markha with a real account yet.

## Lessons

- **A file is recorded as a one-off failure first and held out a moment later.** v1's `addSkipped`
  counted only brand-new paths as fresh, so name recovery saw "no progress" and gave up instead of
  re-checking with the file excluded. v2's `skipped::merge` counts a promotion as a change.
- **An engine called from a foreign thread needs its own runtime handle.** `tokio::spawn` from a Swift
  thread panics "no reactor running"; `Engine` keeps the `Handle` it started on and spawns through it.
- **std `File::try_lock` is `flock` on macOS**, the same lock v1 takes with `flock(LOCK_EX|LOCK_NB)`,
  so v1 and v2 exclude each other without any v1 change. Verified against the live v1.
- **An obscured password can start with `-`.** v1 passed `pass <obscured>` as two arguments, so about
  one password in 64 would be taken for a flag. v2 passes `pass=<obscured>`.
- **v2 writes whole-number decimals as `5.0` where v1 wrote `5`** (`debounceSeconds`,
  `pauseUntilEpoch`). Harmless because v1 decodes both as `Double`; any field v1 reads as `Int` must
  stay an integer in v2's types.
- **An ad-hoc signed app does get the notification prompt** when launched through LaunchServices
  (`open`, Finder, login item); verified with a bare probe app, menu-bar-only too. v1's note blaming
  ad-hoc signing was really about v1 being exec'd by launchd. On the owner's Mac the id
  `app.markha.Markha` has a stored refusal (any binary under that id gets "Notifications are not
  allowed for this application" and banners show "as none"); fresh Macs are unaffected. Fix there:
  System Settings › Notifications › Markha, or reset the id's notification state.
- **zsh's `log` builtin shadows `/usr/bin/log`**; call it by full path. LaunchServices does not index
  apps under `/private/tmp`, so notification tests need the app in `~/Applications` or similar.
- **Syncing status does not mean rclone has started.** The pre-run repair and filters write come
  first; a pause in that window cancels before launch (correct), so tests must wait for the process.

- **Swift `String` equality folds canonical equivalents** (`nfd == nfc` is `true`), so normalization
  cannot be detected with `==`. Compare `unicodeScalars`.
- **Foundation converts paths to the file-system representation in DECOMPOSED form.** So
  `FileManager.moveItem`/`URL` cannot *write* an NFC name at all — it silently writes NFD and
  returns success. Use `rename(2)` with explicit UTF-8 bytes, and verify with `readdir`.
- Mail.ru accepts a combining mark that has no precomposed form (`q̇`) as long as the name is NFC.
  The rejection is about decomposition, not about the mark. Measured by probe upload: it also
  accepts `:`, trailing dots, and leading/trailing spaces — so the usual Windows-style "bad name"
  rules do NOT apply here and must not be used to flag files.
- **`FileHandle(forWritingTo:)` is not `O_APPEND`.** Two processes writing one log overwrite each
  other's bytes, and a cached handle keeps writing into an already-rotated inode.
- Grep for HTTP status codes with digit boundaries — `507` matched `Listed 83507` and sent an entire
  line of analysis chasing a quota problem that did not exist.
- A saturated retry counter can be the only thing preventing a worse failure mode; check what a
  reset would unleash before shipping it.

## Open questions

- Should a profile that fails N times in a row stop retrying entirely and wait for the user, rather
  than settling at a 2-hour cool-off?

## Next up

1. Watch v2's live syncs a few more days (2026-12-06: scheduled runs at 04:15Z and 11:44Z were clean,
   no `-err` listings); then delete the v1 backup folder and v1's raw-token logs.
2. Owner's design references → `docs/design.md` → design pass on the Mac app.
3. Owner rotates the Mail.ru app password through v2's change-password; scrub raw tokens from the
   two old logs.
4. Test Google Drive, Dropbox, OneDrive, Box sign-in + sync with real accounts (needs the owner).
5. Universal core (x86_64 target), README for v2 (Gatekeeper step; no Yandex), then the Windows app.
