# Notices

## Third‑party software

Markha runs **[rclone](https://rclone.org)** (MIT License, © 2012 Nick Craig-Wood) as a
separate process; it is never linked. v1 uses an rclone the user installed. v2 ships a pinned,
checksum-verified rclone inside the app (`scripts/fetch-rclone-macos.sh`), with rclone's full
licence text beside it as `rclone-COPYING`.

## Trademarks & brand logos

The following are trademarks of their respective owners and are **not** affiliated
with, or endorsing, this project. Their names and logos appear only to identify
the cloud services Markha can connect to (nominative use):

- Google Drive™ — Google LLC
- Mail.ru® — VK / Mail.ru Group
- Yandex Disk™ — Yandex
- Dropbox® — Dropbox, Inc.
- OneDrive® — Microsoft Corporation
- Box® — Box, Inc.

Brand marks live in `app/Sources/Markha/Resources/Providers/` and
`app/provider-logos-source/`. If you redistribute Markha, review each provider's
brand guidelines; if you prefer, delete those assets — the app falls back to
neutral SF Symbol icons automatically.
