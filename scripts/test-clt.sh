#!/usr/bin/env bash
set -euo pipefail

# Compiles and runs all 5 Switchboard Swift Testing unit test suites natively on Swift 6.4+ CLT.

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
OUT_DIR="${ROOT_DIR}/build/clt/debug"
TEST_DIR="${ROOT_DIR}/build/clt/tests"
SDK_PATH="$(xcrun --show-sdk-path)"
DEV_DIR="$(xcode-select -p)"
TESTING_FW_DIR="${DEV_DIR}/Library/Developer/Frameworks"
TESTING_PLUGIN_DIR="${DEV_DIR}/usr/lib/swift/host/plugins/testing"
TARGET_TRIPLE="arm64-apple-macosx15.0"

# Build debug libraries with @testable visibility unless --skip-build is passed
if [[ "${1:-}" != "--skip-build" ]]; then
    "${ROOT_DIR}/scripts/build-clt.sh" debug
fi

mkdir -p "${TEST_DIR}"

# Generate tiny Swift Testing runner entrypoint
RUNNER_SRC="${TEST_DIR}/TestRunnerMain.swift"
cat > "${RUNNER_SRC}" <<'EOF'
import Darwin
import Testing

@main
struct CLTTestRunner {
    static func main() async {
        let exitCode: CInt = await __swiftPMEntryPoint()
        exit(exitCode)
    }
}
EOF

run_suite() {
    local name="$1"
    shift
    local libs="$1"
    shift
    local bin="${TEST_DIR}/${name}Runner"

    echo ""
    echo "============================================================"
    echo "==> Compiling & Running ${name}"
    echo "============================================================"

    # shellcheck disable=SC2086
    swiftc \
        -swift-version 6 \
        -parse-as-library \
        -target "${TARGET_TRIPLE}" \
        -sdk "${SDK_PATH}" \
        -I "${OUT_DIR}" \
        -L "${OUT_DIR}" \
        -F "${TESTING_FW_DIR}" \
        -I "${TESTING_FW_DIR}" \
        -L "${TESTING_FW_DIR}" \
        -plugin-path "${TESTING_PLUGIN_DIR}" \
        -framework Testing \
        -Xlinker -rpath -Xlinker "${OUT_DIR}" \
        -Xlinker -rpath -Xlinker "${TESTING_FW_DIR}" \
        -Xlinker -rpath -Xlinker "${DEV_DIR}/Library/Developer/usr/lib" \
        ${libs} \
        -o "${bin}" \
        "$@" \
        "${RUNNER_SRC}"

    (cd "${ROOT_DIR}" && "${bin}")
}

run_suite "SwitchboardCoreTests" \
    "-lSwitchboardCore" \
    "${ROOT_DIR}"/Tests/SwitchboardCoreTests/*.swift

run_suite "SwitchboardAdaptersTests" \
    "-lSwitchboardCore -lSwitchboardAdapters" \
    "${ROOT_DIR}"/Tests/SwitchboardAdaptersTests/*.swift

run_suite "SwitchboardVaultTests" \
    "-lSwitchboardCore -lSwitchboardVault" \
    "${ROOT_DIR}"/Tests/SwitchboardVaultTests/*.swift

run_suite "SwitchboardRouterTests" \
    "-lSwitchboardCore -lSwitchboardRouter" \
    "${ROOT_DIR}"/Tests/SwitchboardRouterTests/*.swift

run_suite "SwitchboardUITests" \
    "-lSwitchboardCore -lSwitchboardUI" \
    "${ROOT_DIR}"/Tests/SwitchboardUITests/*.swift

echo ""
echo "============================================================"
echo "==> ALL 5 TEST SUITES PASSED!"
echo "============================================================"
