#!/usr/bin/env bash
set -euo pipefail

APP_BIN="${HOME}/Documents/Projects/Markha/app/build/Markha.app/Contents/MacOS/Markha"
PLIST="${HOME}/Library/LaunchAgents/app.markha.Markha.plist"
LOG_DIR="${HOME}/Library/Logs/Markha"

if [[ ! -x "${APP_BIN}" ]]; then
    echo "App bundle not found at ${APP_BIN}. Run scripts/build.sh first."
    exit 1
fi

mkdir -p "${LOG_DIR}"

# Stop any Markha that is already running. With the single-instance lock in
# place, loading the agent while another copy holds the lock makes the agent
# exit(0) immediately — and KeepAlive:{SuccessfulExit:false} then correctly
# leaves it stopped, so the install would appear to succeed and do nothing.
if pgrep -x Markha >/dev/null 2>&1; then
    echo "Stopping running Markha instance(s) first..."
    pkill -x Markha 2>/dev/null || true
    for _ in 1 2 3 4 5 6 7 8 9 10; do
        pgrep -x Markha >/dev/null 2>&1 || break
        sleep 1
    done
    pgrep -x Markha >/dev/null 2>&1 && pkill -9 -x Markha 2>/dev/null || true
fi

cat > "${PLIST}" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key>
    <string>app.markha.Markha</string>
    <key>ProgramArguments</key>
    <array>
        <string>${APP_BIN}</string>
    </array>
    <key>RunAtLoad</key>
    <true/>
    <!-- Restart on a crash, but respect a deliberate exit(0): the
         single-instance guard exits cleanly when another Markha already
         holds the lock, and unconditional KeepAlive would respawn it
         every ThrottleInterval forever. -->
    <key>KeepAlive</key>
    <dict>
        <key>SuccessfulExit</key>
        <false/>
    </dict>
    <key>ThrottleInterval</key>
    <integer>30</integer>
    <key>ExitTimeOut</key>
    <integer>20</integer>
    <key>ProcessType</key>
    <string>Interactive</string>
    <key>StandardOutPath</key>
    <string>${LOG_DIR}/launchd.out.log</string>
    <key>StandardErrorPath</key>
    <string>${LOG_DIR}/launchd.err.log</string>
</dict>
</plist>
EOF

launchctl unload "${PLIST}" 2>/dev/null || true
launchctl load "${PLIST}"

echo ">> LaunchAgent loaded: ${PLIST}"
echo ">> To stop:   launchctl unload ${PLIST}"
echo ">> To remove: launchctl unload ${PLIST} && rm ${PLIST}"
