<div align="center">

# ☁️ Markha

**A native, Liquid Glass multi‑cloud sync manager for macOS.**

Markha keeps your clouds mirrored to folders on your Mac — Mail.ru, Google Drive,
Yandex Disk, Dropbox, OneDrive, Box — from one calm menu‑bar app.
*“Markha” means “cloud” in Chechen.*

</div>

---

> **Status:** early, functional, and genuinely useful — but young. Built for
> macOS 26 (Tahoe) and its Liquid Glass design language.

## Why

Native, good‑looking sync clients for **Mail.ru Cloud** and **Yandex Disk** on
macOS basically don't exist, and juggling several accounts (even from the same
provider) is painful. Markha wraps the excellent [`rclone`](https://rclone.org)
`bisync` engine in a proper Mac app: add a cloud, pick a local folder, and it
keeps them in two‑way sync — with live status, per‑cloud controls, and Apple's
Liquid Glass throughout.

## Features

- **Multiple clouds, fully independent** — run as many accounts as you like, even
  several from the same provider; give each its own name.
- **Adaptive add‑cloud flow** — Mail.ru signs in with an app‑password; Google
  Drive / Yandex / Dropbox / OneDrive / Box use a secure **browser OAuth** flow.
  *(Your password is never seen or stored by Markha — see [Security](#security).)*
- **Liquid Glass UI** — a real macOS 26 window (sidebar + detail), glass status
  pills and controls, a slide‑up add‑cloud panel, and menu‑bar status at a glance.
- **Resilient two‑way sync** — automatic recovery from transient provider
  throttling, NFD‑filename normalization (a Mail.ru gotcha), stale‑lock cleanup,
  bounded auto‑`--resync`, and quarantine of un‑syncable names so one bad file
  never wedges the whole mirror.
- **Per‑cloud settings** — sync interval, excluded folders/names, bandwidth limit.
- **Menu‑bar first** — live per‑account status, pause / pause‑for, timed pauses
  that survive restarts, and notifications on problems.

## Requirements

- **macOS 26 (Tahoe) or later** — the UI uses Liquid Glass APIs.
- **[rclone](https://rclone.org)** — `brew install rclone`.
- **Swift 6.3+ toolchain** (Xcode Command Line Tools are enough — no full Xcode).

## Build & run

```sh
brew install rclone
git clone <this-repo> Markha && cd Markha/app

# build the .app bundle (ad-hoc signed)
./scripts/build.sh

# run it once…
open build/Markha.app
# …or install it as a login-item agent (auto-starts, restarts on crash):
./scripts/install-launchagent.sh
```

Left‑click the menu‑bar cloud to open the window; **Add Cloud** to connect one.

> The app is **ad‑hoc signed**, not notarized. On first launch macOS Gatekeeper
> may warn — right‑click the app → **Open**. Proper distribution needs an Apple
> Developer ID (see [Roadmap](#roadmap)).

## How it works

Each “cloud” is a profile that maps an rclone remote ↔ a local folder. Markha
runs one `rclone bisync` loop per profile (subprocess), triggered by a periodic
timer and by FSEvents on the local folder. State lives in
`~/.config/markha/config.json`; logs in `~/Library/Logs/Markha/`. rclone stores
remote credentials in its own `~/.config/rclone/rclone.conf`.

## Security

- Markha **never stores your cloud credentials.** Password auth is handed to
  rclone in‑flight; OAuth tokens are captured from `rclone authorize` and written
  only by rclone into its config. Markha keeps no second copy.
- rclone shells are invoked with argument arrays (never a shell string), so
  remote names / paths / secrets can't be shell‑injected.

## Auth support, honestly

| Provider | Sign‑in |
|---|---|
| Mail.ru | email + **app‑password** (needs 2FA enabled; use the *broadest‑scope* app password) |
| Google Drive · Yandex · Dropbox · OneDrive · Box | **browser OAuth** — login/password isn't possible; these providers only allow OAuth for third‑party apps |

## Roadmap

- Fallback styling for macOS < 26 (material instead of glass) to widen reach.
- Developer ID signing + notarization for friction‑free distribution + richer
  notifications.
- Storage/quota readout, activity feed, selective sync, `--backup-dir` safety net,
  more providers (S3, WebDAV, pCloud, …).

## Credits & trademarks

Built on [`rclone`](https://rclone.org) (MIT). Provider names and logos are
trademarks of their respective owners and are used only to identify the services
Markha can connect to. See [`NOTICE.md`](NOTICE.md).

## License

[MIT](LICENSE).
