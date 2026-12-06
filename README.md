# Markha

Markha keeps a folder on your Mac and a folder in your cloud the same, both ways. Change a file on
the Mac and it goes up; change it in the cloud and it comes down. It lives in the menu bar, handles
several cloud accounts at once, and tells you in plain words when something needs you.

"Markha" means "cloud" in Chechen.

**Status: early.** Markha has been syncing a large Mail.ru Cloud since mid-2026. The other clouds
are supported by the sync engine underneath, but nobody has tested them in Markha with a real account
yet. Back up anything you can't lose before you point Markha at it.

## Clouds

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

## Install

You need macOS 26 or later, on an Apple Silicon or an Intel Mac.

1. Download `Markha-<version>.dmg` from [Releases](https://github.com/salgiri/Markha/releases), open it,
   and drag Markha into Applications.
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

## Using it

- **Add a cloud:** sign in and choose a folder on your Mac; the cloud syncs into it. If the folder
  already holds files they're merged with the cloud: nothing is deleted, and where both sides have the
  same file the newer copy wins. This first sync compares everything, so it takes a while on a big
  cloud.
- **Each cloud's state** shows in the sidebar in words and colour: green when it's up to date or
  syncing, orange when files are held out or a full check is due, red when syncing has stopped, grey
  when paused.
- **Syncing** happens when files change on your Mac and on a timer you choose (changes made in the
  cloud arrive with the timer).
- **Files the cloud refuses** (a name it won't accept, a copy that keeps failing) are held out and
  listed with the reason, so one bad file never stops the rest. Fix it and press **Retry**.
- **When the cloud can't be reached**, Markha tries again after 5, 15 and 45 minutes, then every two
  hours, and tells you. **Sync now** tries at once.
- **Pause** for an hour, until tomorrow, or until you resume. Double-click a cloud to rename it.

## Your data

- **Passwords and sign-in tokens stay with rclone**, the open-source sync engine Markha runs, in its
  own `~/.config/rclone/rclone.conf`. Markha keeps no copy. A password reaches rclone through a
  private channel, never on a command line, and is checked with the cloud before anything is saved.
- **Markha's settings** are in `~/.config/markha/`.
- **The log** is `~/Library/Logs/Markha/markha.log` (Settings, Log, Show in Finder). It records what
  each sync did and why, including file and folder names. Passwords and tokens are scrubbed from it.
  Read it before you attach it anywhere.
- **If your Mac folder disappears** (say, an unplugged drive), Markha stops instead of treating it as
  "you deleted everything".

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
