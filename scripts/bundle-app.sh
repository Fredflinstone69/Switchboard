#!/usr/bin/env bash
set -euo pipefail

# Builds and bundles Switchboard.app + SwitchboardHelper 100% natively on macOS using Swift 6.4+ CLT
# (no Xcode.app or Mac App Store required).
# Prefers `swift build` if SwiftPM is healthy; otherwise builds directly via `scripts/build-clt.sh`.

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CONFIG="${1:-release}" # "debug" or "release"
BUILD_DIR="${ROOT_DIR}/build"
APP_BUNDLE="${BUILD_DIR}/Switchboard.app"

USE_SWIFTPM=0
if (cd "${ROOT_DIR}" && swift package dump-package >/dev/null 2>&1); then
    USE_SWIFTPM=1
fi

if [[ "${USE_SWIFTPM}" -eq 1 ]]; then
    echo "==> Building SwitchboardApp and SwitchboardHelper via SwiftPM (${CONFIG})..."
    (cd "${ROOT_DIR}" && swift build -c "${CONFIG}" --product SwitchboardApp --product SwitchboardHelper)
    BIN_DIR="$(cd "${ROOT_DIR}" && swift build -c "${CONFIG}" --show-bin-path)"
    DYLIB_DIR=""
else
    echo "==> SwiftPM manifest compilation unavailable on host CLT; building directly via scripts/build-clt.sh (${CONFIG})..."
    "${ROOT_DIR}/scripts/build-clt.sh" "${CONFIG}"
    BIN_DIR="${ROOT_DIR}/build/clt/${CONFIG}"
    DYLIB_DIR="${BIN_DIR}"
fi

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
    "${APP_BUNDLE}/Contents/Frameworks" \
    "${APP_BUNDLE}/Contents/Resources" \
    "${APP_BUNDLE}/Contents/Library/LaunchAgents"

cp -f "${APP_BIN}" "${APP_BUNDLE}/Contents/MacOS/Switchboard"
cp -f "${HELPER_BIN}" "${APP_BUNDLE}/Contents/MacOS/SwitchboardHelper"
chmod 755 "${APP_BUNDLE}/Contents/MacOS/Switchboard" "${APP_BUNDLE}/Contents/MacOS/SwitchboardHelper"

if [[ -n "${DYLIB_DIR}" ]]; then
    cp -f "${DYLIB_DIR}"/libSwitchboard*.dylib "${APP_BUNDLE}/Contents/Frameworks/"
    chmod 755 "${APP_BUNDLE}/Contents/Frameworks/"libSwitchboard*.dylib
fi

# Replace Xcode $(EXECUTABLE_NAME) placeholder for standalone bundle
sed 's/$(EXECUTABLE_NAME)/Switchboard/g' \
    "${ROOT_DIR}/Resources/SwitchboardApp/Info.plist" \
    > "${APP_BUNDLE}/Contents/Info.plist"

cp -f \
    "${ROOT_DIR}/Resources/SwitchboardHelper/com.switchboard.helper.plist" \
    "${APP_BUNDLE}/Contents/Library/LaunchAgents/com.switchboard.helper.plist"

# Ad-hoc sign frameworks, helper, and app bundle with non-sandboxed entitlements
if command -v codesign >/dev/null 2>&1; then
    echo "==> Ad-hoc signing Frameworks, SwitchboardHelper, and Switchboard.app..."
    for dylib in "${APP_BUNDLE}/Contents/Frameworks/"libSwitchboard*.dylib; do
        if [[ -f "${dylib}" ]]; then
            codesign --force --sign - "${dylib}"
        fi
    done
    codesign --force --sign - \
        --identifier com.switchboard.helper \
        --entitlements "${ROOT_DIR}/Resources/SwitchboardHelper/SwitchboardHelper.entitlements" \
        "${APP_BUNDLE}/Contents/MacOS/SwitchboardHelper"
    codesign --force --sign - \
        --identifier com.switchboard.app \
        --entitlements "${ROOT_DIR}/Resources/SwitchboardApp/SwitchboardApp.entitlements" \
        "${APP_BUNDLE}"
fi

echo "==> Built runnable bundle: ${APP_BUNDLE}"
echo "    App binary:    ${APP_BUNDLE}/Contents/MacOS/Switchboard"
echo "    Helper binary: ${APP_BUNDLE}/Contents/MacOS/SwitchboardHelper"
echo "    Next: run scripts/install-launchagent.sh to register ~/Library/LaunchAgents/com.switchboard.helper.plist"
