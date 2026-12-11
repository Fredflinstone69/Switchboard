#!/usr/bin/env bash
set -euo pipefail

# Installs and loads the user LaunchAgent ~/Library/LaunchAgents/com.switchboard.helper.plist
# declaring MachServices = { "com.switchboard.helper": true } so Switchboard.app connects
# over native NSXPCConnection without requiring Xcode.app or SMAppService code-signing.

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
APP_BUNDLE="${1:-${ROOT_DIR}/build/Switchboard.app}"
HELPER_BIN="${APP_BUNDLE}/Contents/MacOS/SwitchboardHelper"
LAUNCH_AGENTS_DIR="${HOME}/Library/LaunchAgents"
PLIST_PATH="${LAUNCH_AGENTS_DIR}/com.switchboard.helper.plist"
LOGS_DIR="${HOME}/Library/Application Support/Switchboard/Logs"
UID_NUM="$(id -u)"

if [[ ! -x "${HELPER_BIN}" ]]; then
    echo "ERROR: SwitchboardHelper not found at ${HELPER_BIN}." >&2
    echo "Run scripts/bundle-app.sh first (or pass path to Switchboard.app)." >&2
    exit 1
fi

mkdir -p "${LAUNCH_AGENTS_DIR}" "${LOGS_DIR}"

cat > "${PLIST_PATH}" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key>
    <string>com.switchboard.helper</string>
    <key>ProgramArguments</key>
    <array>
        <string>${HELPER_BIN}</string>
    </array>
    <key>MachServices</key>
    <dict>
        <key>com.switchboard.helper</key>
        <true/>
    </dict>
    <key>RunAtLoad</key>
    <true/>
    <key>KeepAlive</key>
    <dict>
        <key>SuccessfulExit</key>
        <false/>
    </dict>
    <key>ProcessType</key>
    <string>Background</string>
    <key>StandardOutPath</key>
    <string>${LOGS_DIR}/helper.stdout.log</string>
    <key>StandardErrorPath</key>
    <string>${LOGS_DIR}/helper.stderr.log</string>
</dict>
</plist>
EOF

echo "==> Reloading LaunchAgent com.switchboard.helper..."
launchctl bootout "gui/${UID_NUM}/com.switchboard.helper" 2>/dev/null || true
launchctl bootstrap "gui/${UID_NUM}" "${PLIST_PATH}"
launchctl enable "gui/${UID_NUM}/com.switchboard.helper"
launchctl kickstart -k "gui/${UID_NUM}/com.switchboard.helper"

echo "==> Registered and started com.switchboard.helper (MachService: com.switchboard.helper)"
echo "    Plist: ${PLIST_PATH}"
echo "    Logs:  ${LOGS_DIR}/helper.std{out,err}.log"
