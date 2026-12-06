#!/bin/sh
# Regenerates the README screenshots (docs/images/<scene>-light.png and -dark.png) from the real app
# in demo mode: four clouds on rclone alias remotes over local folders, real syncs, no account data.
# Usage: scripts/screenshots-macos.sh   (about three minutes; a Markha in /Applications may keep running)
#
# How the shots stay clean: a fake home (CFFIXED_USER_HOME) so paths read ~/Clouds/...; alias remotes
# so "In the cloud" names a real service; RCLONE_DISABLE=copy so local-to-local copies report like a
# real cloud's; an English locale; ditto to restore the sandbox (macOS rsync drops sub-second mtimes,
# which makes every file look changed on both sides); a second `open` so the window is captured active.
set -eu
root="$(cd "$(dirname "$0")/.." && pwd)"
app="$root/apps/macos/build/app.noindex/Markha.app"
exe="$app/Contents/MacOS/Markha"
work="$root/apps/macos/build/shots"
B="$work/sandbox"; H="$B/home"; C="$B/Cloud"
images="$root/docs/images"

"$root/scripts/build-macos-app.sh" debug >/dev/null
rm -rf "$work"; mkdir -p "$work" "$B/config/profiles/university"
cat > "$work/winid.swift" <<'SWIFT'
import CoreGraphics
let pid = Int32(CommandLine.arguments[1])!
let list = CGWindowListCopyWindowInfo([.optionAll], kCGNullWindowID) as? [[String: Any]] ?? []
for w in list where (w[kCGWindowOwnerPID as String] as? Int32) == pid && (w[kCGWindowLayer as String] as? Int) == 0 {
    let b = w[kCGWindowBounds as String] as? [String: Any] ?? [:]
    if (b["Width"] as? Double) == 880 { print(w[kCGWindowNumber as String] ?? ""); break }
}
SWIFT
swiftc -O "$work/winid.swift" -o "$work/winid" 2>/dev/null

stop() { # Markha takes SIGTERM as Quit: a running sync stops cleanly first (up to ~6 s).
  pkill -TERM -f "$exe" 2>/dev/null || true
  i=0; while pgrep -f "$exe" >/dev/null; do
    i=$((i + 1)); [ $i -lt 40 ] || { pkill -KILL -f "$exe"; sleep 1; break; }; sleep 0.5
  done
}
launch() { # extra open(1) arguments
  open -n --env RCLONE_DISABLE=copy --env MARKHA_SANDBOX="$B" --env CFFIXED_USER_HOME="$H" "$@"
}
mk() { mkdir -p "$(dirname "$1")"; head -c "${2:-20000}" /dev/urandom > "$1"; }
wait_for_syncs() { # count
  i=0; while [ "$(grep -c 'sync ok' "$B/logs/markha.log" 2>/dev/null || true)" != "$1" ]; do
    i=$((i + 1)); [ $i -lt 90 ] || { echo "demo syncs did not finish" >&2; exit 1; }; sleep 2
  done
}

# 1. The clouds and their files, the same on both sides.
for side in "$H/Clouds/Work" "$C/mailru"; do
  mk "$side/Contracts/Lease agreement 2026.pdf"; mk "$side/Invoices/2026-11 Invoice 114.pdf"
  mk "$side/Reports/Q4 plan.xlsx"; mk "$side/Notes/Team meeting 2026-12-04.md" 3000
  mk "$side/Drafts/Old proposal.docx"; mk "$side/Presentations/Client pitch.key" 400000
done
for side in "$H/Clouds/Family photos" "$C/gdrive/Photos"; do
  for n in 4402 4403 4410 4417; do mk "$side/2026/November/IMG_$n.HEIC" 300000; done
done
for side in "$H/Clouds/University" "$C/mailru-uni"; do
  mk "$side/Thesis/Chapter 1. Introduction.docx"; mk "$side/Lectures/Statistics 03.pdf"
done
mk "$H/Clouds/University/Thesis/Глава 2. Обзор литературы.docx"
for side in "$H/Clouds/Old laptop" "$C/dropbox/Backups/MacBook 2019"; do mk "$side/Documents/CV 2024.pdf"; done
for r in mailru gdrive mailru-uni dropbox; do printf '[%s-demo]\ntype = alias\nremote = %s/%s\n\n' "$r" "$C" "$r"; done \
  > "$B/rclone.conf"
profile() { # id name provider remote path folder interval excluded-folders
  printf '{"id": "%s", "name": "%s", "provider": "%s", "remoteName": "%s-demo", "remotePath": "%s",
   "localPath": "%s/Clouds/%s", "syncIntervalSeconds": %s, "paused": false, "pauseUntilEpoch": 0,
   "lastSyncEpoch": 0, "bwlimitKBps": 0, "debounceSeconds": 5, "excludeFolders": [%s],
   "excludeNames": [".DS_Store"]}' "$1" "$2" "$3" "$4" "$5" "$H" "$6" "$7" "$8"
}
{
  echo '{"profiles": ['
  profile work "Work" mailru mailru "" "Work" 3600 '"Archive"'; echo ,
  profile photos "Family photos" gdrive gdrive "Photos" "Family photos" 21600 ''; echo ,
  profile university "University" mailru mailru-uni "" "University" 3600 ''; echo ,
  profile laptop "Old laptop backup" dropbox dropbox "Backups/MacBook 2019" "Old laptop" 86400 ''
  echo ']}'
} > "$B/config/config.json"
now=$(date +%s)
cat > "$B/config/profiles/university/skipped.json" <<JSON
[{"path": "Thesis/Глава 2. Обзор литературы.docx", "reason": "invalidName", "detail": "Failed to copy: invalid name",
  "excluded": true, "firstSeenEpoch": $((now - 90000)), "lastSeenEpoch": $((now - 3000))}]
JSON

# 2. A first run gives every cloud its baseline.
stop; launch "$app"; wait_for_syncs 4; stop

# 3. What the screenshots show: changes on both sides of Work, 60 photos arriving slowly, a pause.
mk "$H/Clouds/Work/Invoices/2026-12 Invoice 121.pdf"; mk "$H/Clouds/Work/Reports/Q4 forecast.xlsx" 35000
mk "$H/Clouds/Work/Notes/Team meeting 2026-12-04.md" 4200; rm "$H/Clouds/Work/Drafts/Old proposal.docx"
mk "$C/mailru/Scans/Receipt 2026-12-05.jpg" 180000; mk "$C/mailru/Reports/Q4 plan.xlsx" 26000
n=0; while [ $n -lt 60 ]; do n=$((n + 1)); mk "$C/gdrive/Photos/2026/December/IMG_$((4500 + n)).HEIC" 4000000; done
python3 - "$B/config/config.json" <<'PY'
import json, sys, time
path = sys.argv[1]; config = json.load(open(path))
for p in config["profiles"]:
    if p["id"] in ("work", "photos", "university"): p["lastSyncEpoch"] = time.time() - 2 * 86400
    if p["id"] == "photos": p["bwlimitKBps"] = 2048
    if p["id"] == "laptop": p["paused"] = True
json.dump(config, open(path, "w"), indent=2)
PY
rm -rf "$B/logs"; ditto "$B" "$work/base"

# 4. Each scene from a fresh copy, in light and in dark.
shoot() { # name cloud pane seconds appearance
  stop; rm -rf "$B"; ditto "$work/base" "$B"
  set -- "$@" --args -AppleLanguages "(en)" -AppleLocale en_US
  [ "$5" = light ] && set -- "$@" -NSRequiresAquaSystemAppearance YES
  name=$1 cloud=$2 pane=$3 seconds=$4 look=$5; shift 5
  launch --env MARKHA_DEMO_CLOUD="$cloud" --env MARKHA_DEMO_PANE="$pane" "$app" "$@"
  sleep "$seconds"; open "$app"; sleep 2.5
  wid=$("$work/winid" "$(pgrep -f "$exe")")
  screencapture -x -l "$wid" "$images/$name-$look.png"
  [ "$(sips -g pixelWidth "$images/$name-$look.png" | awk '/pixelWidth/ {print $2}')" -gt 1900 ] \
    || echo "warning: $name-$look was captured inactive; run again" >&2
  echo "$images/$name-$look.png"
}
mkdir -p "$images"
for look in light dark; do
  shoot hero work status 8 $look
  shoot syncing photos status 22 $look
  shoot skipped university skipped 7 $look
  shoot settings work settings 7 $look
  shoot add "" add 8 $look
done
stop
