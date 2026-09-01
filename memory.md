# Markha — rolling state

## Sitrep (2026-09-01)

Two Markha instances had been running since 13 Aug (Finder launch + LaunchAgent launch; the agent
execs the binary directly, so LaunchServices never deduplicated). They deleted each other's live
bisync locks and destroyed the baseline: no valid `.lst` files, every run a full `--resync` over
~100k objects ending `exit 7`, since 9 Aug.

Root cause of the "files don't upload" complaint, proven against the live remote: Mail.ru rejects
NFD names, and `PathSanitizer.renameToNFC` had never actually renamed anything — Foundation writes
paths back in decomposed form, so `FileManager.moveItem` reported success while leaving the NFD name
in place. Three local entries wedged every run for three weeks.

A 78-agent audit (24 confirmed defects) plus a follow-up review workflow drove a large fix
changeset — single-instance flock guard, POSIX-rename NFC repair with verification, failure taxonomy
with cool-off and scheduled retry, honest status reporting, atomic config with an unreadable/absent
distinction, credential redaction, and ~10 smaller fixes. `swift build` clean; 17 out-of-tree
assertions green.

**Still open and needing the user:** nothing is deployed. Both old instances are still running the
old binary. `app/scripts/recover-baseline.sh` does the supervised migration (stop instances → move
the broken bisync state aside → rebuild + reinstall → dry-run re-baseline → confirm → real one).
Mail.ru access tokens are sitting in `~/Library/Logs/Markha/launchd.err.log` (14 distinct) and
`markha.log` (3) — the user should rotate the Mail.ru app password, and the old log content still
needs scrubbing.

## Decisions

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

## Lessons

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
- `rclone config create` takes the obscured secret on argv (same-user visible on macOS). Worth
  writing rclone.conf directly instead?

## Next up

1. Run `app/scripts/recover-baseline.sh mailru2` with the user watching.
2. Confirm exactly one instance, and that the 3 previously-poisoned files upload.
3. Rotate the Mail.ru app password; scrub the old logs.
