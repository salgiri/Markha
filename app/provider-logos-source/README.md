# Provider logos

Drop cloud-service brand logos here. Once they're in, tell me and I'll wire them
into the app (Package.swift resource bundle + `ProviderIcon` loading). Until then
the app falls back to SF Symbols + brand color, so nothing breaks if a logo is missing.

## Filenames (exact — lowercase, no spaces)

| Service       | File            | Optional dark variant |
|---------------|-----------------|-----------------------|
| Google Drive  | `gdrive.pdf`    | `gdrive-dark.pdf`     |
| Mail.ru       | `mailru.pdf`    | `mailru-dark.pdf`     |
| Yandex Disk   | `yandex.pdf`    | `yandex-dark.pdf`     |
| Dropbox       | `dropbox.pdf`   | `dropbox-dark.pdf`    |
| OneDrive      | `onedrive.pdf`  | `onedrive-dark.pdf`   |
| Box           | `box.pdf`       | `box-dark.pdf`        |

`-dark` variants are optional — used automatically in dark mode when present.

## Format

- **PDF preferred** (vector, resolution-independent — looks crisp at any size).
- **PNG also fine**: square, transparent background, **512×512** (or 256×256). Same
  base names but `.png` (e.g. `gdrive.png`).
- Just the logo mark on a transparent background — Markha draws the rounded chip
  behind it. No baked-in background or padding needed.

## Note

These are third-party brand marks. Use official brand assets from each service's
brand/press page; they're shown unmodified (never recolored).
