#!/usr/bin/env bash
set -euo pipefail

# Compiles all 7 Switchboard targets natively using Swift 6.4+ Command Line Tools (swiftc),
# requiring ZERO Xcode.app or SwiftPM manifest dependency.
# Produces relocatable @rpath dylibs and SwitchboardApp + SwitchboardHelper binaries in build/clt/.

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CONFIG="${1:-debug}" # "debug" or "release"
OUT_DIR="${ROOT_DIR}/build/clt/${CONFIG}"
SDK_PATH="$(xcrun --show-sdk-path)"
TARGET_TRIPLE="arm64-apple-macosx15.0"

OPT_FLAGS=("-Onone" "-g" "-enable-testing")
if [[ "${CONFIG}" == "release" ]]; then
    OPT_FLAGS=("-O")
fi

COMMON_FLAGS=(
    -swift-version 6
    -enable-upcoming-feature ExistentialAny
    -target "${TARGET_TRIPLE}"
    -sdk "${SDK_PATH}"
    "${OPT_FLAGS[@]}"
)

mkdir -p "${OUT_DIR}"

echo "==> [CLT ${CONFIG}] Building SwitchboardCore (SQLite3 backend)..."
swiftc "${COMMON_FLAGS[@]}" \
    -emit-module -emit-library \
    -module-name SwitchboardCore \
    -lsqlite3 \
    -Xlinker -install_name -Xlinker @rpath/libSwitchboardCore.dylib \
    -o "${OUT_DIR}/libSwitchboardCore.dylib" \
    -emit-module-path "${OUT_DIR}/SwitchboardCore.swiftmodule" \
    "${ROOT_DIR}"/Sources/SwitchboardCore/Utilities/*.swift \
    "${ROOT_DIR}"/Sources/SwitchboardCore/Models/*.swift \
    "${ROOT_DIR}"/Sources/SwitchboardCore/Protocols/*.swift \
    "${ROOT_DIR}"/Sources/SwitchboardCore/Database/*.swift

echo "==> [CLT ${CONFIG}] Building SwitchboardAdapters..."
swiftc "${COMMON_FLAGS[@]}" \
    -emit-module -emit-library \
    -module-name SwitchboardAdapters \
    -I "${OUT_DIR}" -L "${OUT_DIR}" -lSwitchboardCore \
    -framework IOKit -framework Metal \
    -Xlinker -install_name -Xlinker @rpath/libSwitchboardAdapters.dylib \
    -Xlinker -rpath -Xlinker @loader_path \
    -o "${OUT_DIR}/libSwitchboardAdapters.dylib" \
    -emit-module-path "${OUT_DIR}/SwitchboardAdapters.swiftmodule" \
    "${ROOT_DIR}"/Sources/SwitchboardAdapters/*.swift \
    "${ROOT_DIR}"/Sources/SwitchboardAdapters/Adapters/*.swift

echo "==> [CLT ${CONFIG}] Building SwitchboardVault..."
swiftc "${COMMON_FLAGS[@]}" \
    -emit-module -emit-library \
    -module-name SwitchboardVault \
    -I "${OUT_DIR}" -L "${OUT_DIR}" -lSwitchboardCore \
    -Xlinker -install_name -Xlinker @rpath/libSwitchboardVault.dylib \
    -Xlinker -rpath -Xlinker @loader_path \
    -o "${OUT_DIR}/libSwitchboardVault.dylib" \
    -emit-module-path "${OUT_DIR}/SwitchboardVault.swiftmodule" \
    "${ROOT_DIR}"/Sources/SwitchboardVault/*.swift

echo "==> [CLT ${CONFIG}] Building SwitchboardRouter (Network.framework HTTP/1.1 + SSE)..."
swiftc "${COMMON_FLAGS[@]}" \
    -emit-module -emit-library \
    -module-name SwitchboardRouter \
    -I "${OUT_DIR}" -L "${OUT_DIR}" -lSwitchboardCore \
    -framework IOKit -framework Metal -framework Network \
    -Xlinker -install_name -Xlinker @rpath/libSwitchboardRouter.dylib \
    -Xlinker -rpath -Xlinker @loader_path \
    -o "${OUT_DIR}/libSwitchboardRouter.dylib" \
    -emit-module-path "${OUT_DIR}/SwitchboardRouter.swiftmodule" \
    "${ROOT_DIR}"/Sources/SwitchboardRouter/*.swift

echo "==> [CLT ${CONFIG}] Building SwitchboardUI..."
swiftc "${COMMON_FLAGS[@]}" \
    -emit-module -emit-library \
    -module-name SwitchboardUI \
    -I "${OUT_DIR}" -L "${OUT_DIR}" -lSwitchboardCore \
    -Xlinker -install_name -Xlinker @rpath/libSwitchboardUI.dylib \
    -Xlinker -rpath -Xlinker @loader_path \
    -o "${OUT_DIR}/libSwitchboardUI.dylib" \
    -emit-module-path "${OUT_DIR}/SwitchboardUI.swiftmodule" \
    "${ROOT_DIR}"/Sources/SwitchboardUI/SwitchboardUI.swift \
    "${ROOT_DIR}"/Sources/SwitchboardUI/State/*.swift \
    "${ROOT_DIR}"/Sources/SwitchboardUI/Helpers/*.swift \
    "${ROOT_DIR}"/Sources/SwitchboardUI/Views/*.swift

echo "==> [CLT ${CONFIG}] Building SwitchboardHelper executable..."
swiftc "${COMMON_FLAGS[@]}" \
    -parse-as-library \
    -I "${OUT_DIR}" -L "${OUT_DIR}" \
    -lSwitchboardCore -lSwitchboardAdapters -lSwitchboardVault -lSwitchboardRouter \
    -Xlinker -rpath -Xlinker @executable_path \
    -Xlinker -rpath -Xlinker @executable_path/../Frameworks \
    -o "${OUT_DIR}/SwitchboardHelper" \
    "${ROOT_DIR}"/Sources/SwitchboardHelper/*.swift

echo "==> [CLT ${CONFIG}] Building SwitchboardApp executable..."
swiftc "${COMMON_FLAGS[@]}" \
    -parse-as-library \
    -I "${OUT_DIR}" -L "${OUT_DIR}" \
    -lSwitchboardCore -lSwitchboardUI \
    -Xlinker -rpath -Xlinker @executable_path \
    -Xlinker -rpath -Xlinker @executable_path/../Frameworks \
    -o "${OUT_DIR}/SwitchboardApp" \
    "${ROOT_DIR}"/Sources/SwitchboardApp/*.swift

echo "==> [CLT ${CONFIG}] Build succeeded: ${OUT_DIR}"
