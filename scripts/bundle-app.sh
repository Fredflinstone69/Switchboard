#!/usr/bin/env bash
set -euo pipefail

# Builds Switchboard.app + bundled SwitchboardHelper 100% natively using Swift 6.4+ CLT
# (no Xcode.app or Mac App Store required).

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CONFIG="${1:-release}" # pass "debug" or "release"
DIST_DIR="${ROOT_DIR}/dist"
APP_BUNDLE="${DIST_DIR}/Switchboard.app"

echo "==> Building SwitchboardApp and SwitchboardHelper (${CONFIG})..."
cd "${ROOT_DIR}"
swift build -c "${CONFIG}" --product SwitchboardApp --product SwitchboardHelper

BIN_DIR="$(swift build -c "${CONFIG}" --show-bin-path)"
APP_BIN="${BIN_DIR}/SwitchboardApp"
HELPER_BIN="${BIN_DIR}/SwitchboardHelper"

if [[ ! -x "${APP_BIN}" || ! -x "${HELPER_BIN}" ]]; then
    echo "ERROR: Expected built binaries at ${APP_BIN} and ${HELPER_BIN}" >&2
    exit 1
fi

echo "==> Assembling ${APP_BUNDLE}..."
rm -rf "${APP_BUNDLE}"
mkdir -p \
    "${APP_BUNDLE}/Contents/MacOS" \
    "${APP_BUNDLE}/Contents/Resources" \
    "${APP_BUNDLE}/Contents/Library/LaunchAgents"

cp -f "${APP_BIN}" "${APP_BUNDLE}/Contents/MacOS/Switchboard"
cp -f "${HELPER_BIN}" "${APP_BUNDLE}/Contents/MacOS/SwitchboardHelper"
chmod 755 "${APP_BUNDLE}/Contents/MacOS/Switchboard" "${APP_BUNDLE}/Contents/MacOS/SwitchboardHelper"

# Replace Xcode $(EXECUTABLE_NAME) placeholder for standalone CLT bundling
sed 's/$(EXECUTABLE_NAME)/Switchboard/g' \
    "${ROOT_DIR}/Resources/SwitchboardApp/Info.plist" \
    > "${APP_BUNDLE}/Contents/Info.plist"

cp -f \
    "${ROOT_DIR}/Resources/SwitchboardHelper/com.switchboard.helper.plist" \
    "${APP_BUNDLE}/Contents/Library/LaunchAgents/com.switchboard.helper.plist"

# Ad-hoc sign helper and app bundle with non-sandboxed entitlements
if command -v codesign >/dev/null 2>&1; then
    echo "==> Ad-hoc signing SwitchboardHelper and Switchboard.app..."
    codesign --force --sign - \
        --identifier com.switchboard.helper \
        --entitlements "${ROOT_DIR}/Resources/SwitchboardHelper/SwitchboardHelper.entitlements" \
        "${APP_BUNDLE}/Contents/MacOS/SwitchboardHelper"
    codesign --force --sign - \
        --identifier com.switchboard.app \
        --entitlements "${ROOT_DIR}/Resources/SwitchboardApp/SwitchboardApp.entitlements" \
        "${APP_BUNDLE}"
fi

echo "==> Built bundle: ${APP_BUNDLE}"
echo "    Next: run scripts/install-launchagent.sh to register com.switchboard.helper XPC LaunchAgent."
