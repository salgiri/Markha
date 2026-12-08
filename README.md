<p align="center">
  <img src="docs/images/icon.png" width="128" height="128" alt="Markha's icon: a cloud with an M drawn through it">
</p>

<h1 align="center">Markha</h1>

<p align="center">
  Keeps folders on your Mac and in your clouds the same, both ways, from the menu bar.<br>
  Mail.ru Cloud, Google Drive, Dropbox, OneDrive and Box, as many accounts as you like.
</p>

<p align="center">
  <a href="https://github.com/salgiri/Markha/releases/latest"><b>Download for macOS 26</b></a>
  &nbsp;&nbsp;&nbsp;
  <a href="#install">How to install</a>
</p>

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/images/hero-dark.png">
  <img src="docs/images/hero-light.png" alt="Markha's window. The sidebar lists four clouds: Family photos syncing, Old laptop backup paused, University with one file held out, and Work up to date. Work's page shows its last sync: two files updated, three added, one deleted.">
</picture>

Change a file on your Mac and it goes up to the cloud; change it in the cloud and it comes down.
Markha runs quietly in the menu bar and tells you in plain words when something needs you.
"Markha" means "cloud" in Chechen.

**Status: early.** Markha has been syncing a large Mail.ru Cloud since mid-2026. The other clouds
are supported by the sync engine underneath, but nobody has tested them in Markha with a real account
yet. Back up anything you can't lose before you point Markha at it.

## What it does

### Every cloud's state, in words and colour

Green when a cloud is up to date or syncing, orange when files are held out or a full check is due,
red when syncing has stopped, grey when paused. Each cloud shows what its last sync added, updated
and deleted. Syncs start when files change on your Mac and on a timer you choose; changes made in
the cloud arrive with the timer. Double-click a cloud to rename it.

### Syncing you can follow

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/images/syncing-dark.png">
  <img src="docs/images/syncing-light.png" alt="Family photos syncing: 8 of 60 files, 2.1 MB/s, about 2 minutes left, with a progress bar and the three photos being copied right now.">
</picture>

How many files are left, how fast they move and about how long it takes, with the files being
copied right now. Set a speed limit per cloud if a big upload would slow everything else down.
Pause for an hour, until tomorrow, or until you resume.

### One refused file never stops the rest

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/images/skipped-dark.png">
  <img src="docs/images/skipped-light.png" alt="University's Skipped page: one file, Thesis/Глава 2. Обзор литературы.docx, held out because the cloud doesn't accept its name, with Show in Finder and Retry.">
</picture>

When the cloud refuses a file (a name it won't accept, a copy that keeps failing), Markha holds that
file out, says why, and syncs everything else. Fix it and press **Retry**. When the cloud can't be
reached at all, Markha tries again after 5, 15 and 45 minutes, then every two hours, and tells you;
**Sync now** tries at once.

### Adding a cloud

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/images/add-dark.png">
  <img src="docs/images/add-light.png" alt="Add a cloud: a list of services, each with how you sign in. Google Drive, Dropbox, OneDrive and Box through your browser; Mail.ru Cloud with your email and an app password.">
</picture>

Pick the service, sign in, choose a folder on your Mac. If the folder already holds files they're
merged with the cloud: nothing is deleted, and where both sides have the same file the newer copy
wins. The first sync compares everything, so it takes a while on a big cloud.

| Cloud | How you sign in |
|---|---|
| Mail.ru Cloud | Your email and an app password (Mail.ru account settings, Security, App passwords) |
| Google Drive | In your browser |
| Dropbox | In your browser |
| OneDrive | In your browser |
| Box | In your browser |

Yandex Disk is not on the list. Two-way sync with it fails too often in
[rclone's own tests](https://rclone.org/bisync/#supported-backends), and Markha only offers clouds that
sync reliably both ways.

### Settings for each cloud

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/images/settings-dark.png">
  <img src="docs/images/settings-light.png" alt="Work's settings: name, folder on this Mac, how often to sync, speed limit, folders left out of sync, and names left out everywhere.">
</picture>

Its name and folder, how often it syncs, a speed limit, top-level folders to leave out, and file names
to leave out everywhere (like `.DS_Store`).

## Install

You need macOS 26 or later, on an Apple Silicon or an Intel Mac.

1. Download `Markha-<version>.dmg` from [Releases](https://github.com/salgiri/Markha/releases/latest),
   open it, and drag Markha into Applications.
2. Open Markha. macOS says it can't verify the app, because Markha is not notarized by Apple (that
   needs a paid developer account). Click **Done**.
3. Open **System Settings › Privacy & Security**, scroll down to the message about Markha, click
   **Open Anyway**, and confirm.

You only do this once. If you prefer Terminal, this does the same:

```sh
xattr -dr com.apple.quarantine /Applications/Markha.app
```

On first launch Markha asks to send notifications; allow them to hear when a cloud stops syncing.
It also adds itself to your login items, because clouds sync only while Markha is open. You can turn
that off in Markha's Settings.

### Updating

When a new version is out, Markha says so in its menu and in Settings, and once in a notification.
Download it, choose **Quit Markha**, and drag the new one into Applications in place of the old.
Your clouds and settings stay. macOS asks you to confirm the new copy once, as on first install.
Markha can't update itself: that also needs the paid developer account.

## Your data

- **Passwords and sign-in tokens stay with rclone**, the open-source sync engine Markha runs, in its
  own `~/.config/rclone/rclone.conf`. Markha keeps no copy. A password reaches rclone through a
  private channel, never on a command line, and is checked with the cloud before anything is saved.
- **Markha's settings** are in `~/.config/markha/`.
- **The log** is `~/Library/Logs/Markha/markha.log` (Settings, Log, Show in Finder). It records what
  each sync did and why, including file and folder names. Passwords and tokens are scrubbed from it.
  Read it before you attach it anywhere.
- **Checking for new versions:** once a day Markha asks GitHub for its latest release. The request
  carries Markha's version number, nothing about your files or clouds. Turn it off in Settings.
- **If your Mac folder disappears** (say, an unplugged drive), Markha stops instead of treating it as
  "you deleted everything".
- **Files you delete stay deleted.** Now and then Markha has to compare both sides in full (after
  some cloud errors, or when you change what's excluded). A full check copies back anything one side
  is missing, so it would restore files you deleted on your Mac since the last sync. Markha notes
  those first; whatever comes back unchanged goes to the Trash again and is then deleted in the cloud,
  and a notification says how many. A file someone changed in the cloud meanwhile is kept.

## Something wrong?

[Open an issue](https://github.com/salgiri/Markha/issues/new) with what you expected, what happened,
and the relevant part of the log. Settings has a **Report a problem** button that opens the same page.

## Uninstall

Choose **Quit Markha** in its menu, then move it from Applications to the Trash. To remove its settings too,
delete `~/.config/markha` and `~/Library/Logs/Markha`. Your files on the Mac and in the cloud stay
where they are.

## Build it yourself

You need macOS 26, Xcode 26 or later, and Rust from [rustup](https://rustup.rs) with the Intel target:

```sh
rustup target add x86_64-apple-darwin
git clone https://github.com/salgiri/Markha.git && cd Markha
scripts/build-macos-app.sh            # apps/macos/build/app.noindex/Markha.app
cp -R apps/macos/build/app.noindex/Markha.app /Applications/
```

The build downloads rclone (a pinned version, checked against its SHA-256) and puts it inside the
app. `scripts/package-macos.sh` makes the release disk image, and `scripts/check.sh` runs every check
(file-size guard, formatting, lints, tests, an end-to-end test against rclone in a throwaway folder,
the app build). Run it before you send a change.

### How it's put together

| Folder | What's there |
|---|---|
| `core/` | The engine, in Rust: one supervisor per cloud, the rclone runs, name repair, held-out files, when to notify. Shared by every platform. |
| `apps/macos/` | The Mac app in SwiftUI, on top of the engine (bridged with UniFFI). |
| `scripts/` | Build, check and packaging scripts. |
| `logo/` | The source of every icon. |
| `app/` | The first Markha (Swift only), kept until the new one has settled in. |

Markha never does the copying itself. Each sync is one run of
[`rclone bisync`](https://rclone.org/bisync/) with structured output, which Markha reads to decide
what happens next. A Windows version on the same engine is planned.

## Credits and license

Markha is [MIT-licensed](LICENSE). It ships [rclone](https://rclone.org) (MIT) inside the app, with
rclone's license beside it. Cloud names are trademarks of their owners, used only to say which
services Markha connects to; see [NOTICE.md](NOTICE.md).
