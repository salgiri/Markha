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
    <key>KeepAlive</key>
    <true/>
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
