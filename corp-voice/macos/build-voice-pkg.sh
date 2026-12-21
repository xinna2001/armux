#!/usr/bin/env bash
set -euo pipefail

# Builder for PocketHUD-Voice-1.1.2-macos-arm64.pkg (ByteDance Corporate Compliant Pure-Voice Edition)
# Zero EasyTier, Zero Sunshine, Zero screen capture, Zero root LaunchDaemons.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
VERSION="${POCKETHUD_VOICE_VERSION:-1.3.0}"
OUT_PKG="${1:?Usage: build-voice-pkg.sh <output-path/PocketHUD-Voice-1.3.0-macos-arm64.pkg>}"

BH2_URL="https://existential.audio/downloads/BlackHole2ch-0.7.1.pkg"
BH2_SHA256="57b540f27a3e29c37e310e01bee0fdfab76733087e47f997ef9dccf851400dcf"
BH16_URL="https://existential.audio/downloads/BlackHole16ch-0.7.1.pkg"
BH16_SHA256="57254e2f76cd40db7f3f715238b1a2cb2bd08819d38abf4087f2944f71a3641a"

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

APP_BUNDLE="${WORK}/pkgroot/Applications/PocketHUD-Voice.app"
mkdir -p \
  "${APP_BUNDLE}/Contents/MacOS" \
  "${APP_BUNDLE}/Contents/Resources" \
  "${WORK}/pkgroot/Library/Audio/Plug-Ins/HAL" \
  "${WORK}/dl"

echo "[1/5] Compiling native C11 CoreAudio full-duplex intranet bridge (pockethud-voice-bridge)..."
clang -O2 -Wall -Wextra -std=c11 \
  -target arm64-apple-macos13.0 \
  -framework CoreAudio -framework AudioToolbox -framework CoreFoundation -framework ApplicationServices \
  "${SCRIPT_DIR}/VoiceBridge/pockethud_voice_bridge.c" \
  -lpthread -lm \
  -o "${APP_BUNDLE}/Contents/MacOS/pockethud-voice-bridge"
chmod 755 "${APP_BUNDLE}/Contents/MacOS/pockethud-voice-bridge"
"${APP_BUNDLE}/Contents/MacOS/pockethud-voice-bridge" --self-test

echo "[2/5] Compiling native Swift minimalist app (PocketHUD-Voice.app)..."
cp "${SCRIPT_DIR}/PocketHUDVoiceApp/Info.plist" "${APP_BUNDLE}/Contents/Info.plist"
/usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString ${VERSION}" "${APP_BUNDLE}/Contents/Info.plist" || true
swiftc -O \
  -target arm64-apple-macos13.0 \
  -framework Cocoa -framework Foundation -framework CryptoKit -framework Network -framework Security -framework ApplicationServices -framework CoreGraphics \
  "${SCRIPT_DIR}/PocketHUDVoiceApp/main.swift" \
  -o "${APP_BUNDLE}/Contents/MacOS/PocketHUDVoice"
chmod 755 "${APP_BUNDLE}/Contents/MacOS/PocketHUDVoice"
"${APP_BUNDLE}/Contents/MacOS/PocketHUDVoice" --self-test

echo "[3/5] Generating emerald corporate edition AppIcon.icns..."
ICONSET="${WORK}/AppIcon.iconset"
mkdir -p "${ICONSET}"
cat > "${WORK}/gen_icon.swift" <<'SWIFT'
import AppKit
import CoreGraphics

let outDir = CommandLine.arguments[1]
let sizes = [16, 32, 64, 128, 256, 512, 1024]

for sz in sizes {
    let rep = NSBitmapImageRep(
        bitmapDataPlanes: nil,
        pixelsWide: sz,
        pixelsHigh: sz,
        bitsPerSample: 8,
        samplesPerPixel: 4,
        hasAlpha: true,
        isPlanar: false,
        colorSpaceName: .deviceRGB,
        bytesPerRow: 0,
        bitsPerPixel: 0
    )!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    let ctx = NSGraphicsContext.current!.cgContext
    let rect = CGRect(x: 0, y: 0, width: sz, height: sz)
    let radius = CGFloat(sz) * 0.22
    let path = CGPath(roundedRect: rect.insetBy(dx: CGFloat(sz) * 0.04, dy: CGFloat(sz) * 0.04),
                      cornerWidth: radius, cornerHeight: radius, transform: nil)
    ctx.addPath(path)
    ctx.clip()

    let colors = [
        CGColor(red: 0.04, green: 0.12, blue: 0.16, alpha: 1.0),
        CGColor(red: 0.04, green: 0.42, blue: 0.34, alpha: 1.0)
    ] as CFArray
    let grad = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: colors, locations: [0.0, 1.0])!
    ctx.drawLinearGradient(grad, start: CGPoint(x: 0, y: CGFloat(sz)), end: CGPoint(x: CGFloat(sz), y: 0), options: [])

    ctx.setStrokeColor(CGColor(red: 0.29, green: 0.87, blue: 0.50, alpha: 1.0))
    ctx.setLineWidth(max(2.0, CGFloat(sz) * 0.075))
    let micRect = CGRect(x: CGFloat(sz) * 0.34, y: CGFloat(sz) * 0.34, width: CGFloat(sz) * 0.32, height: CGFloat(sz) * 0.42)
    let micPath = CGPath(roundedRect: micRect, cornerWidth: CGFloat(sz) * 0.16, cornerHeight: CGFloat(sz) * 0.16, transform: nil)
    ctx.addPath(micPath)
    ctx.strokePath()

    NSGraphicsContext.restoreGraphicsState()
    let png = rep.representation(using: .png, properties: [:])!
    try! png.write(to: URL(fileURLWithPath: "\(outDir)/icon_\(sz)x\(sz).png"))
}
SWIFT
swift "${WORK}/gen_icon.swift" "${ICONSET}"
cp "${ICONSET}/icon_32x32.png" "${ICONSET}/icon_16x16@2x.png"
cp "${ICONSET}/icon_64x64.png" "${ICONSET}/icon_32x32@2x.png"
cp "${ICONSET}/icon_256x256.png" "${ICONSET}/icon_128x128@2x.png"
cp "${ICONSET}/icon_512x512.png" "${ICONSET}/icon_256x256@2x.png"
cp "${ICONSET}/icon_1024x1024.png" "${ICONSET}/icon_512x512@2x.png"
rm -f "${ICONSET}/icon_64x64.png" "${ICONSET}/icon_1024x1024.png"
iconutil -c icns "${ICONSET}" -o "${APP_BUNDLE}/Contents/Resources/AppIcon.icns"

echo "[4/5] Staging Apple-notarized BlackHole 2ch + BlackHole 16ch drivers..."
curl -fsSL -L "${BH2_URL}" -o "${WORK}/dl/BlackHole2ch.pkg"
echo "${BH2_SHA256}  ${WORK}/dl/BlackHole2ch.pkg" | shasum -a 256 -c -
pkgutil --expand-full "${WORK}/dl/BlackHole2ch.pkg" "${WORK}/bh2_exp"
BH2_DRV="$(find "${WORK}/bh2_exp" -type d -name "BlackHole2ch.driver" | head -n 1)"
codesign --verify --deep --strict "${BH2_DRV}"
ditto "${BH2_DRV}" "${WORK}/pkgroot/Library/Audio/Plug-Ins/HAL/BlackHole2ch.driver"

curl -fsSL -L "${BH16_URL}" -o "${WORK}/dl/BlackHole16ch.pkg"
echo "${BH16_SHA256}  ${WORK}/dl/BlackHole16ch.pkg" | shasum -a 256 -c -
pkgutil --expand-full "${WORK}/dl/BlackHole16ch.pkg" "${WORK}/bh16_exp"
BH16_DRV="$(find "${WORK}/bh16_exp" -type d -name "BlackHole16ch.driver" | head -n 1)"
codesign --verify --deep --strict "${BH16_DRV}"
ditto "${BH16_DRV}" "${WORK}/pkgroot/Library/Audio/Plug-Ins/HAL/BlackHole16ch.driver"

codesign --force --sign - "${APP_BUNDLE}/Contents/MacOS/pockethud-voice-bridge"
codesign --force --deep --sign - "${APP_BUNDLE}"
codesign --verify --deep "${APP_BUNDLE}"

echo "[5/5] Building Apple Installer package (PocketHUD-Voice-${VERSION}-macos-arm64.pkg)..."
SCRIPTS_STAGE="${WORK}/scripts"
mkdir -p "${SCRIPTS_STAGE}"
cp "${SCRIPT_DIR}/pkg-scripts/preinstall" "${SCRIPTS_STAGE}/preinstall"
cp "${SCRIPT_DIR}/pkg-scripts/postinstall" "${SCRIPTS_STAGE}/postinstall"
chmod 755 "${SCRIPTS_STAGE}/preinstall" "${SCRIPTS_STAGE}/postinstall"

COMP_PLIST="${WORK}/components.plist"
pkgbuild --analyze --root "${WORK}/pkgroot" "${COMP_PLIST}"
python3 - "${COMP_PLIST}" <<'PY'
import plistlib, sys
p = sys.argv[1]
with open(p, "rb") as f:
    items = plistlib.load(f)
for item in items:
    item["BundleIsRelocatable"] = False
    item["BundleHasStrictIdentifier"] = False
    item["BundleOverwriteAction"] = "upgrade"
with open(p, "wb") as f:
    plistlib.dump(items, f)
PY

COMP_PKG="${WORK}/PocketHUD-Voice-component.pkg"
pkgbuild \
  --root "${WORK}/pkgroot" \
  --component-plist "${COMP_PLIST}" \
  --scripts "${SCRIPTS_STAGE}" \
  --identifier "com.pockethud.voice.macos.installer" \
  --version "${VERSION}" \
  --install-location "/" \
  "${COMP_PKG}"

RES_DIR="${WORK}/resources"
mkdir -p "${RES_DIR}"
cat > "${RES_DIR}/welcome.html" <<HTML
<!DOCTYPE html>
<html><body style="font-family: -apple-system, BlinkMacSystemFont, sans-serif; padding: 12px;">
<h2>🎙️ 欢迎安装 PocketHUD-Voice v${VERSION}（飞连内网合规双工语音版）</h2>
<p>专为办公 Mac 配合「飞书会议头显看屏」打造：</p>
<ul>
  <li><b>零屏幕录制、零外网连接、零第三方远控</b>：仅走公司官方飞连（Seal）内网传输双向语音。</li>
  <li><b>PocketHUD-Voice.app</b> + <b>BlackHole 2ch &amp; 16ch</b>：自动隔离进出声道，工位电脑静音零回声，支持手机揣兜盲按唤醒。</li>
</ul>
</body></html>
HTML

DIST_XML="${WORK}/Distribution.xml"
cat > "${DIST_XML}" <<XML
<?xml version="1.0" encoding="utf-8"?>
<installer-gui-script minSpecVersion="2">
    <title>PocketHUD-Voice v${VERSION}</title>
    <options customize="never" require-scripts="true" hostArchitectures="arm64"/>
    <domains enable_anywhere="false" enable_currentUserHome="false" enable_localSystem="true"/>
    <welcome file="welcome.html" mime-type="text/html"/>
    <choices-outline>
        <line choice="default">
            <line choice="com.pockethud.voice.macos.installer"/>
        </line>
    </choices-outline>
    <choice id="default"/>
    <choice id="com.pockethud.voice.macos.installer" visible="false">
        <pkg-ref id="com.pockethud.voice.macos.installer"/>
    </choice>
    <pkg-ref id="com.pockethud.voice.macos.installer" version="${VERSION}" onConclusion="none">PocketHUD-Voice-component.pkg</pkg-ref>
</installer-gui-script>
XML

mkdir -p "$(dirname "${OUT_PKG}")"
productbuild \
  --distribution "${DIST_XML}" \
  --resources "${RES_DIR}" \
  --package-path "${WORK}" \
  "${OUT_PKG}"

pkgutil --payload-files "${OUT_PKG}" | grep -E "^\./Applications/PocketHUD-Voice\.app$|^\./Library/Audio/Plug-Ins/HAL/BlackHole(2|16)ch\.driver$"
ls -lh "${OUT_PKG}"
