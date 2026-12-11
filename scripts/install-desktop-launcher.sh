#!/usr/bin/env bash
set -euo pipefail

# Builds and installs the native double-clickable macOS auto-launcher app:
#   /Users/gregorylaborde/Desktop/Launch Switchboard.app (or $1 if overridden)
#
# No Terminal window opens on double-click. The bundle includes a generated
# squircle AppIcon.icns, LSUIElement=true, ad-hoc code signing, and a robust
# launcher script that ensures Ollama, LM Studio, SwitchboardHelper (:4000),
# and Switchboard.app are all up and ready.

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
LAUNCHER_APP="${1:-${HOME}/Desktop/Launch Switchboard.app}"
TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/switchboard-launcher.XXXXXX")"

cleanup() {
    rm -rf "${TMP_DIR}"
}
trap cleanup EXIT

echo "==> Generating Switchboard squircle AppIcon.icns..."
ICON_SWIFT="${TMP_DIR}/generate_icon.swift"
ICONSET_DIR="${TMP_DIR}/AppIcon.iconset"
mkdir -p "${ICONSET_DIR}"

cat > "${ICON_SWIFT}" <<'SWIFT_EOF'
import Foundation
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers

func drawSwitchboardIcon(size: Int) -> CGImage? {
    let colorSpace = CGColorSpaceCreateDeviceRGB()
    let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue
    guard let ctx = CGContext(
        data: nil,
        width: size,
        height: size,
        bitsPerComponent: 8,
        bytesPerRow: 0,
        space: colorSpace,
        bitmapInfo: bitmapInfo
    ) else {
        return nil
    }

    let s = CGFloat(size)
    ctx.setAllowsAntialiasing(true)
    ctx.setShouldAntialias(true)
    ctx.interpolationQuality = .high

    // Clear transparent canvas
    ctx.clear(CGRect(x: 0, y: 0, width: s, height: s))

    // macOS icon grid inset (~9.5% margin)
    let inset = s * 0.095
    let cardRect = CGRect(x: inset, y: inset, width: s - 2 * inset, height: s - 2 * inset)
    let cornerRadius = cardRect.width * 0.225

    // Helper for rounded rect path
    let cardPath = CGPath(
        roundedRect: cardRect,
        cornerWidth: cornerRadius,
        cornerHeight: cornerRadius,
        transform: nil
    )

    // Soft outer drop shadow
    ctx.saveGState()
    ctx.setShadow(
        offset: CGSize(width: 0, height: -s * 0.022),
        blur: s * 0.055,
        color: CGColor(red: 0.02, green: 0.04, blue: 0.12, alpha: 0.48)
    )
    ctx.addPath(cardPath)
    ctx.setFillColor(CGColor(red: 0.07, green: 0.09, blue: 0.19, alpha: 1.0))
    ctx.fillPath()
    ctx.restoreGState()

    // Clip to squircle card
    ctx.saveGState()
    ctx.addPath(cardPath)
    ctx.clip()

    // Rich dark slate -> deep indigo diagonal gradient
    let bgColors = [
        CGColor(red: 0.055, green: 0.082, blue: 0.175, alpha: 1.0), // #0E152D
        CGColor(red: 0.115, green: 0.110, blue: 0.295, alpha: 1.0), // #1D1C4B
        CGColor(red: 0.190, green: 0.165, blue: 0.445, alpha: 1.0), // #302A71
    ] as CFArray
    let bgLocations: [CGFloat] = [0.0, 0.55, 1.0]
    if let bgGradient = CGGradient(colorsSpace: colorSpace, colors: bgColors, locations: bgLocations) {
        ctx.drawLinearGradient(
            bgGradient,
            start: CGPoint(x: cardRect.minX, y: cardRect.maxY),
            end: CGPoint(x: cardRect.maxX, y: cardRect.minY),
            options: [.drawsBeforeStartLocation, .drawsAfterEndLocation]
        )
    }

    // Subtle ambient indigo/cyan radial glow behind the switchboard core
    let glowColors = [
        CGColor(red: 0.28, green: 0.52, blue: 0.98, alpha: 0.34),
        CGColor(red: 0.38, green: 0.35, blue: 0.96, alpha: 0.14),
        CGColor(red: 0.10, green: 0.12, blue: 0.30, alpha: 0.0),
    ] as CFArray
    let glowLocations: [CGFloat] = [0.0, 0.45, 1.0]
    if let glowGradient = CGGradient(colorsSpace: colorSpace, colors: glowColors, locations: glowLocations) {
        let center = CGPoint(x: s * 0.50, y: s * 0.52)
        ctx.drawRadialGradient(
            glowGradient,
            startCenter: center,
            startRadius: 0,
            endCenter: center,
            endRadius: cardRect.width * 0.52,
            options: []
        )
    }

    // Subtle top specular sheen
    let sheenColors = [
        CGColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 0.12),
        CGColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 0.0),
    ] as CFArray
    if let sheenGrad = CGGradient(colorsSpace: colorSpace, colors: sheenColors, locations: [0.0, 1.0]) {
        ctx.drawLinearGradient(
            sheenGrad,
            start: CGPoint(x: s * 0.5, y: cardRect.maxY),
            end: CGPoint(x: s * 0.5, y: cardRect.minY + cardRect.height * 0.45),
            options: []
        )
    }

    // --- Switchboard Routing Emblem ---
    // 2 input ports on the left -> central smart-router hub -> 3 destination nodes on the right
    let leftX = s * 0.255
    let midX = s * 0.495
    let rightX = s * 0.745

    let inTop = CGPoint(x: leftX, y: s * 0.645)
    let inBot = CGPoint(x: leftX, y: s * 0.355)
    let hub = CGPoint(x: midX, y: s * 0.500)
    let outTop = CGPoint(x: rightX, y: s * 0.715)
    let outMid = CGPoint(x: rightX, y: s * 0.500)
    let outBot = CGPoint(x: rightX, y: s * 0.285)

    func strokeRoute(from a: CGPoint, to b: CGPoint, color: CGColor, width: CGFloat, glow: CGColor? = nil) {
        let path = CGMutablePath()
        let dx = (b.x - a.x) * 0.52
        path.move(to: a)
        path.addCurve(
            to: b,
            control1: CGPoint(x: a.x + dx, y: a.y),
            control2: CGPoint(x: b.x - dx, y: b.y)
        )
        ctx.saveGState()
        if let glowColor = glow {
            ctx.setShadow(offset: .zero, blur: s * 0.025, color: glowColor)
        }
        ctx.addPath(path)
        ctx.setStrokeColor(color)
        ctx.setLineWidth(width)
        ctx.setLineCap(.round)
        ctx.strokePath()
        ctx.restoreGState()
    }

    let baseStroke = max(1.4, s * 0.030)
    let activeStroke = max(1.8, s * 0.038)

    let dimTrace = CGColor(red: 0.58, green: 0.66, blue: 0.98, alpha: 0.36)
    let cyanTrace = CGColor(red: 0.22, green: 0.78, blue: 0.99, alpha: 0.96)
    let violetTrace = CGColor(red: 0.55, green: 0.53, blue: 1.00, alpha: 0.88)
    let emeraldTrace = CGColor(red: 0.20, green: 0.85, blue: 0.64, alpha: 0.95)

    // Secondary passive traces
    strokeRoute(from: inBot, to: hub, color: dimTrace, width: baseStroke)
    strokeRoute(from: hub, to: outBot, color: dimTrace, width: baseStroke)

    // Active illuminated traces
    strokeRoute(
        from: inTop,
        to: hub,
        color: cyanTrace,
        width: activeStroke,
        glow: CGColor(red: 0.22, green: 0.78, blue: 0.99, alpha: 0.65)
    )
    strokeRoute(
        from: hub,
        to: outTop,
        color: emeraldTrace,
        width: activeStroke,
        glow: CGColor(red: 0.20, green: 0.85, blue: 0.64, alpha: 0.60)
    )
    strokeRoute(
        from: hub,
        to: outMid,
        color: violetTrace,
        width: baseStroke * 1.05,
        glow: CGColor(red: 0.55, green: 0.53, blue: 1.00, alpha: 0.50)
    )

    // Node drawing helper
    func drawNode(center: CGPoint, radius: CGFloat, fill: CGColor, ring: CGColor, glow: CGColor? = nil) {
        ctx.saveGState()
        if let g = glow {
            ctx.setShadow(offset: .zero, blur: s * 0.028, color: g)
        }
        let outerRect = CGRect(x: center.x - radius, y: center.y - radius, width: radius * 2, height: radius * 2)
        ctx.setFillColor(fill)
        ctx.fillEllipse(in: outerRect)
        ctx.restoreGState()

        ctx.saveGState()
        ctx.setStrokeColor(ring)
        ctx.setLineWidth(max(1.0, s * 0.014))
        ctx.strokeEllipse(in: outerRect)
        ctx.restoreGState()
    }

    let nodeR = max(1.5, s * 0.048)
    let darkNodeBg = CGColor(red: 0.11, green: 0.14, blue: 0.28, alpha: 1.0)
    let softRing = CGColor(red: 0.65, green: 0.74, blue: 1.00, alpha: 0.65)

    // Input nodes
    drawNode(
        center: inTop,
        radius: nodeR,
        fill: cyanTrace,
        ring: CGColor(red: 0.85, green: 0.96, blue: 1.0, alpha: 0.95),
        glow: CGColor(red: 0.22, green: 0.78, blue: 0.99, alpha: 0.70)
    )
    drawNode(center: inBot, radius: nodeR * 0.92, fill: darkNodeBg, ring: softRing)

    // Output nodes
    drawNode(
        center: outTop,
        radius: nodeR,
        fill: emeraldTrace,
        ring: CGColor(red: 0.85, green: 1.0, blue: 0.94, alpha: 0.95),
        glow: CGColor(red: 0.20, green: 0.85, blue: 0.64, alpha: 0.70)
    )
    drawNode(
        center: outMid,
        radius: nodeR * 0.95,
        fill: violetTrace,
        ring: CGColor(red: 0.90, green: 0.90, blue: 1.0, alpha: 0.90),
        glow: CGColor(red: 0.55, green: 0.53, blue: 1.00, alpha: 0.60)
    )
    drawNode(center: outBot, radius: nodeR * 0.92, fill: darkNodeBg, ring: softRing)

    // Central Switchboard Hub (sleek rounded diamond / pill core)
    let hubR = max(2.4, s * 0.092)
    let hubOuter = CGRect(x: hub.x - hubR, y: hub.y - hubR, width: hubR * 2, height: hubR * 2)
    ctx.saveGState()
    ctx.setShadow(
        offset: .zero,
        blur: s * 0.045,
        color: CGColor(red: 0.30, green: 0.68, blue: 1.0, alpha: 0.75)
    )
    let hubPath = CGPath(roundedRect: hubOuter, cornerWidth: hubR * 0.62, cornerHeight: hubR * 0.62, transform: nil)
    ctx.addPath(hubPath)
    ctx.setFillColor(CGColor(red: 0.14, green: 0.18, blue: 0.38, alpha: 1.0))
    ctx.fillPath()
    ctx.restoreGState()

    // Hub inner gradient core
    ctx.saveGState()
    ctx.addPath(hubPath)
    ctx.clip()
    let hubGradColors = [
        CGColor(red: 0.25, green: 0.82, blue: 1.00, alpha: 1.0),
        CGColor(red: 0.44, green: 0.42, blue: 0.98, alpha: 1.0),
    ] as CFArray
    if let hubGrad = CGGradient(colorsSpace: colorSpace, colors: hubGradColors, locations: [0.0, 1.0]) {
        ctx.drawLinearGradient(
            hubGrad,
            start: CGPoint(x: hubOuter.minX, y: hubOuter.maxY),
            end: CGPoint(x: hubOuter.maxX, y: hubOuter.minY),
            options: []
        )
    }
    ctx.restoreGState()

    // Crisp white inner hub ring + center dot
    ctx.saveGState()
    ctx.addPath(hubPath)
    ctx.setStrokeColor(CGColor(red: 0.92, green: 0.96, blue: 1.0, alpha: 0.92))
    ctx.setLineWidth(max(1.2, s * 0.016))
    ctx.strokePath()
    let innerDotR = hubR * 0.34
    ctx.setFillColor(CGColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 0.96))
    ctx.fillEllipse(in: CGRect(x: hub.x - innerDotR, y: hub.y - innerDotR, width: innerDotR * 2, height: innerDotR * 2))
    ctx.restoreGState()

    // Crisp subtle glass border on squircle
    ctx.restoreGState() // pop clip
    ctx.saveGState()
    ctx.addPath(cardPath)
    ctx.setStrokeColor(CGColor(red: 0.62, green: 0.72, blue: 1.0, alpha: 0.30))
    ctx.setLineWidth(max(1.0, s * 0.010))
    ctx.strokePath()
    ctx.restoreGState()

    return ctx.makeImage()
}

func savePNG(_ image: CGImage, to url: URL) throws {
    guard let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else {
        throw NSError(domain: "IconGen", code: 1, userInfo: [NSLocalizedDescriptionKey: "Failed to create PNG destination"])
    }
    CGImageDestinationAddImage(dest, image, nil)
    if !CGImageDestinationFinalize(dest) {
        throw NSError(domain: "IconGen", code: 2, userInfo: [NSLocalizedDescriptionKey: "Failed to finalize PNG"])
    }
}

guard CommandLine.arguments.count == 2 else {
    fputs("Usage: generate_icon.swift <iconset_dir>\n", stderr)
    exit(1)
}

let outDir = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
let specs: [(String, Int)] = [
    ("icon_16x16.png", 16),
    ("icon_16x16@2x.png", 32),
    ("icon_32x32.png", 32),
    ("icon_32x32@2x.png", 64),
    ("icon_128x128.png", 128),
    ("icon_128x128@2x.png", 256),
    ("icon_256x256.png", 256),
    ("icon_256x256@2x.png", 512),
    ("icon_512x512.png", 512),
    ("icon_512x512@2x.png", 1024),
]

for (filename, pixels) in specs {
    guard let image = drawSwitchboardIcon(size: pixels) else {
        fputs("Failed to render \(filename)\n", stderr)
        exit(1)
    }
    try savePNG(image, to: outDir.appendingPathComponent(filename))
}
SWIFT_EOF

swift "${ICON_SWIFT}" "${ICONSET_DIR}"
ICNS_PATH="${TMP_DIR}/AppIcon.icns"
iconutil -c icns "${ICONSET_DIR}" -o "${ICNS_PATH}"

echo "==> Assembling ${LAUNCHER_APP}..."
rm -rf "${LAUNCHER_APP}"
mkdir -p \
    "${LAUNCHER_APP}/Contents/MacOS" \
    "${LAUNCHER_APP}/Contents/Resources"

printf 'APPL????' > "${LAUNCHER_APP}/Contents/PkgInfo"
cp -f "${ICNS_PATH}" "${LAUNCHER_APP}/Contents/Resources/AppIcon.icns"

cat > "${LAUNCHER_APP}/Contents/Info.plist" <<'PLIST_EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>en</string>
    <key>CFBundleDisplayName</key>
    <string>Launch Switchboard</string>
    <key>CFBundleExecutable</key>
    <string>launch-switchboard</string>
    <key>CFBundleIconFile</key>
    <string>AppIcon</string>
    <key>CFBundleIdentifier</key>
    <string>com.switchboard.launcher</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>Launch Switchboard</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>1.0.0</string>
    <key>CFBundleVersion</key>
    <string>1</string>
    <key>LSMinimumSystemVersion</key>
    <string>14.0</string>
    <key>LSUIElement</key>
    <true/>
    <key>NSHighResolutionCapable</key>
    <true/>
</dict>
</plist>
PLIST_EOF

LAUNCHER_BIN="${LAUNCHER_APP}/Contents/MacOS/launch-switchboard"
cat > "${LAUNCHER_BIN}" <<LAUNCHER_EOF
#!/usr/bin/env bash
set -euo pipefail

export PATH="/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin:\${HOME}/.lmstudio/bin:\${PATH:-}"

ROOT_DIR="${ROOT_DIR}"
APP_BUNDLE="\${ROOT_DIR}/build/Switchboard.app"
BUNDLE_SCRIPT="\${ROOT_DIR}/scripts/bundle-app.sh"
INSTALL_AGENT_SCRIPT="\${ROOT_DIR}/scripts/install-launchagent.sh"
LOG_DIR="\${HOME}/Library/Application Support/Switchboard/Logs"
LOG_FILE="\${LOG_DIR}/launcher.log"
UID_NUM="\$(id -u)"

mkdir -p "\${LOG_DIR}"

log() {
    printf '[%s] %s\n' "\$(date '+%Y-%m-%d %H:%M:%S')" "\$*" >> "\${LOG_FILE}"
}

notify_ready() {
    osascript -e 'display notification "Router live at http://127.0.0.1:4000" with title "Switchboard Ready"' >> "\${LOG_FILE}" 2>&1 || true
}

alert_error() {
    local msg="\$1"
    log "ERROR: \${msg}"
    osascript - "\${msg}" <<'APPLESCRIPT' >> "\${LOG_FILE}" 2>&1 || true
on run argv
    set errMsg to item 1 of argv
    display alert "Switchboard Launch Failed" message errMsg as critical
end run
APPLESCRIPT
}

# Portable command timeout (macOS has no GNU timeout by default; avoids orphan sleep fds in subshells)
run_with_timeout() {
    local seconds="\$1"
    shift
    /usr/bin/perl -e 'alarm shift; exec @ARGV' "\${seconds}" "\$@"
}

health_http_code() {
    local code
    code="\$(curl -sS --connect-timeout 1 --max-time 2 -o /dev/null -w "%{http_code}" "http://127.0.0.1:4000/health" 2>/dev/null || true)"
    printf '%s' "\${code:-000}"
}

log "=== Launch Switchboard started ==="

# 1. Ensure Switchboard.app bundle exists
if [[ ! -d "\${APP_BUNDLE}" || ! -x "\${APP_BUNDLE}/Contents/MacOS/Switchboard" || ! -x "\${APP_BUNDLE}/Contents/MacOS/SwitchboardHelper" ]]; then
    log "Switchboard.app missing or incomplete at \${APP_BUNDLE}; building via scripts/bundle-app.sh release..."
    if ! "\${BUNDLE_SCRIPT}" release >> "\${LOG_FILE}" 2>&1; then
        alert_error "Failed to build Switchboard.app. Check \${LOG_FILE} for details."
        exit 1
    fi
    log "Switchboard.app built successfully."
else
    log "Switchboard.app found at \${APP_BUNDLE}."
fi

# 2. Ensure Ollama is running if installed
if curl -fsS --connect-timeout 1 --max-time 2 "http://127.0.0.1:11434/api/version" >/dev/null 2>&1; then
    log "Ollama already reachable at http://127.0.0.1:11434."
elif [[ -d "/Applications/Ollama.app" ]]; then
    log "Starting Ollama in background..."
    if open -gja "/Applications/Ollama.app" >> "\${LOG_FILE}" 2>&1; then
        for _ in 1 2 3 4 5 6 7 8 9 10; do
            if curl -fsS --connect-timeout 1 --max-time 2 "http://127.0.0.1:11434/api/version" >/dev/null 2>&1; then
                log "Ollama became reachable at http://127.0.0.1:11434."
                break
            fi
            sleep 0.5
        done
    else
        log "WARN: Could not launch /Applications/Ollama.app (continuing)."
    fi
else
    log "Ollama not installed at /Applications/Ollama.app (skipping)."
fi

# 3. Ensure LM Studio local API server is running if lms CLI is installed
LMS_BIN="\${HOME}/.lmstudio/bin/lms"
if [[ -x "\${LMS_BIN}" ]]; then
    LMS_STATUS="\$(run_with_timeout 4 "\${LMS_BIN}" server status --json 2>/dev/null || true)"
    if [[ "\${LMS_STATUS}" =~ \"running\"[[:space:]]*:[[:space:]]*true ]]; then
        log "LM Studio server already running (\${LMS_STATUS})."
    elif [[ "\${LMS_STATUS}" =~ \"running\"[[:space:]]*:[[:space:]]*false ]]; then
        log "LM Studio server stopped (\${LMS_STATUS}); starting via lms server start..."
        if run_with_timeout 10 "\${LMS_BIN}" server start >> "\${LOG_FILE}" 2>&1; then
            log "LM Studio server started."
        else
            log "WARN: lms server start did not complete cleanly (non-fatal; continuing)."
        fi
    else
        log "WARN: Unexpected lms server status output: '\${LMS_STATUS:-<empty>}' (continuing)."
    fi
else
    log "LM Studio CLI not installed at \${LMS_BIN} (skipping)."
fi

# 4. Ensure SwitchboardHelper LaunchAgent is loaded and :4000/health returns HTTP 200
AGENT_LOADED=0
if launchctl print "gui/\${UID_NUM}/com.switchboard.helper" >/dev/null 2>&1; then
    AGENT_LOADED=1
fi
HEALTH_CODE="\$(health_http_code)"

if [[ "\${AGENT_LOADED}" -ne 1 || "\${HEALTH_CODE}" != "200" ]]; then
    log "SwitchboardHelper needs install/restart (loaded=\${AGENT_LOADED}, health=\${HEALTH_CODE}); running scripts/install-launchagent.sh..."
    if ! "\${INSTALL_AGENT_SCRIPT}" "\${APP_BUNDLE}" >> "\${LOG_FILE}" 2>&1; then
        alert_error "Failed to install/start SwitchboardHelper LaunchAgent. Check \${LOG_FILE}."
        exit 1
    fi

    HEALTH_READY=0
    for _ in \$(seq 1 20); do
        HEALTH_CODE="\$(health_http_code)"
        if [[ "\${HEALTH_CODE}" == "200" ]]; then
            HEALTH_READY=1
            break
        fi
        sleep 0.5
    done

    if [[ "\${HEALTH_READY}" -ne 1 ]]; then
        alert_error "SwitchboardHelper did not become healthy at http://127.0.0.1:4000/health within 10s (last HTTP \${HEALTH_CODE}). Check \${LOG_FILE}."
        exit 1
    fi
    log "SwitchboardHelper LaunchAgent is running and http://127.0.0.1:4000/health returned 200."
else
    log "SwitchboardHelper LaunchAgent already loaded and http://127.0.0.1:4000/health returned 200."
fi

# 5. Launch / foreground Switchboard.app
log "Opening \${APP_BUNDLE}..."
if ! open "\${APP_BUNDLE}" >> "\${LOG_FILE}" 2>&1; then
    alert_error "Failed to open Switchboard.app at \${APP_BUNDLE}. Check \${LOG_FILE}."
    exit 1
fi

# 6. Notify user
notify_ready
log "=== Launch Switchboard finished cleanly ==="
LAUNCHER_EOF

chmod 755 "${LAUNCHER_BIN}"

echo "==> Clearing quarantine attributes and ad-hoc signing ${LAUNCHER_APP}..."
xattr -cr "${LAUNCHER_APP}" 2>/dev/null || true
codesign --force --deep --sign - "${LAUNCHER_APP}"

# Refresh Finder icon cache for the bundle
touch "${LAUNCHER_APP}"

echo "==> Verifying code signature..."
codesign --verify --deep --strict "${LAUNCHER_APP}"

echo "==> Installed desktop launcher: ${LAUNCHER_APP}"
