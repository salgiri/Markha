#!/usr/bin/env bash
#
# One-shot recovery for a Markha install whose rclone bisync baseline was
# destroyed (the state left behind by two app instances running concurrently).
#
# It is deliberately step-by-step and asks before anything irreversible: after a
# long outage both sides of the mirror have diverged, and a careless --resync
# would let one side silently overwrite the other.
#
# Usage:  app/scripts/recover-baseline.sh [profile-id]
set -euo pipefail

PROFILE="${1:-}"
CONFIG_DIR="${HOME}/.config/markha"
WORKDIR="${HOME}/Library/Caches/rclone/bisync"
PLIST="${HOME}/Library/LaunchAgents/app.markha.Markha.plist"
RCLONE="$(command -v rclone || echo /opt/homebrew/bin/rclone)"

step() { printf '\n\033[1m==> %s\033[0m\n' "$1"; }
ask()  { read -r -p "    $1 [y/N] " a; [[ "$a" == "y" || "$a" == "Y" ]]; }

if [[ -z "$PROFILE" ]]; then
    echo "Profiles found in ${CONFIG_DIR}/profiles:"
    ls -1 "${CONFIG_DIR}/profiles" 2>/dev/null || echo "  (none)"
    echo
    echo "Usage: $0 <profile-id>"
    exit 1
fi

LOCAL_PATH=$(python3 -c "
import json,sys
cfg=json.load(open('${CONFIG_DIR}/config.json'))
for p in cfg.get('profiles',[]):
    if p['id']=='${PROFILE}': print(p['localPath']); break
")
REMOTE=$(python3 -c "
import json
cfg=json.load(open('${CONFIG_DIR}/config.json'))
for p in cfg.get('profiles',[]):
    if p['id']=='${PROFILE}': print(p['remoteName']+':'+p.get('remotePath','/')); break
")
FILTERS="${CONFIG_DIR}/profiles/${PROFILE}/filters.txt"

[[ -n "$LOCAL_PATH" && -n "$REMOTE" ]] || { echo "Profile '${PROFILE}' not found in config.json"; exit 1; }

echo "Profile : ${PROFILE}"
echo "Local   : ${LOCAL_PATH}"
echo "Remote  : ${REMOTE}"
echo "Filters : ${FILTERS}"

step "1/5  Stop every running Markha"
if [[ -f "$PLIST" ]]; then
    launchctl unload "$PLIST" 2>/dev/null || true
    echo "    LaunchAgent unloaded"
fi
pkill -x Markha 2>/dev/null || true
sleep 2
if pgrep -x Markha >/dev/null; then
    echo "    still running; sending SIGKILL"
    pkill -9 -x Markha 2>/dev/null || true
fi
echo "    Markha instances running: $(pgrep -x Markha | wc -l | tr -d ' ')"
pkill -f "rclone bisync ${LOCAL_PATH}" 2>/dev/null || true

step "2/5  Set the destroyed bisync state aside (moved, never deleted)"
if [[ -d "$WORKDIR" ]]; then
    STAMP=$(date +%Y%m%d-%H%M%S)
    mv "$WORKDIR" "${WORKDIR}.broken-${STAMP}"
    mkdir -p "$WORKDIR"
    echo "    old state kept at ${WORKDIR}.broken-${STAMP}"
else
    echo "    nothing to move"
fi

step "3/5  Rebuild and reinstall the app"
"$(dirname "$0")/build.sh"
"$(dirname "$0")/install-launchagent.sh" || true
# install-launchagent.sh loads the agent; stop it again so it cannot race the
# supervised resync below.
launchctl unload "$PLIST" 2>/dev/null || true

step "4/5  DRY RUN — see what the re-baseline would do, change nothing"
echo "    (this re-lists both sides and can take a while on a large remote)"
"$RCLONE" bisync "$LOCAL_PATH" "$REMOTE" \
    --filters-file "$FILTERS" \
    --resync --resync-mode newer --dry-run \
    --create-empty-src-dirs --tpslimit 12 --transfers 4 --checkers 8 \
    --log-level INFO 2>&1 | sed 's/access_token=[^&"]*/access_token=REDACTED/g' | tail -40

echo
echo "    Review the lines above. '--resync-mode newer' keeps whichever copy is"
echo "    newer on each side, so nothing older overwrites something newer."
if ! ask "Run the real re-baseline now?"; then
    echo "    Stopped. Re-run this script when you are ready."
    exit 0
fi

step "5/5  Real re-baseline"
"$RCLONE" bisync "$LOCAL_PATH" "$REMOTE" \
    --filters-file "$FILTERS" \
    --resync --resync-mode newer \
    --create-empty-src-dirs --tpslimit 12 --transfers 4 --checkers 8 \
    --log-level INFO 2>&1 | sed 's/access_token=[^&"]*/access_token=REDACTED/g' | tail -20

echo
echo "Baseline rebuilt. Starting Markha again:"
launchctl load "$PLIST"
sleep 2
echo "Markha instances running: $(pgrep -x Markha | wc -l | tr -d ' ')  (expected: 1)"
