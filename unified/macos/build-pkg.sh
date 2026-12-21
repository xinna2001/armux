#!/usr/bin/env bash
set -euo pipefail

# Native Apple Silicon (arm64) builder for PocketHUD.app + PocketHUD-1.1.0-macos-arm64.pkg

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
VERSION="${POCKETHUD_VERSION:-1.3.0}"
OUT_PKG="${1:?Usage: build-pkg.sh <output-path/PocketHUD-1.3.0-macos-arm64.pkg>}"
EASYTIER_TAG="${EASYTIER_TAG:-v2.6.4}"

BH2_URL="https://existential.audio/downloads/BlackHole2ch-0.7.1.pkg"
BH2_SHA256="57b540f27a3e29c37e310e01bee0fdfab76733087e47f997ef9dccf851400dcf"
BH16_URL="https://existential.audio/downloads/BlackHole16ch-0.7.1.pkg"
BH16_SHA256="57254e2f76cd40db7f3f715238b1a2cb2bd08819d38abf4087f2944f71a3641a"

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

APP_BUNDLE="${WORK}/pkgroot/Applications/PocketHUD.app"
mkdir -p \
  "${APP_BUNDLE}/Contents/MacOS" \
  "${APP_BUNDLE}/Contents/Resources/bin" \
  "${WORK}/pkgroot/Library/Audio/Plug-Ins/HAL" \
  "${WORK}/dl"

echo "[1/7] Compiling native CoreAudio real-time mic bridge (pockethud-mic-bridge)..."
clang -O2 -Wall -Wextra -std=c11 \
  -target arm64-apple-macos13.0 \
  -framework CoreAudio -framework AudioToolbox -framework CoreFoundation \
  "${SCRIPT_DIR}/MicBridge/pockethud_mic_bridge.c" \
  -o "${APP_BUNDLE}/Contents/MacOS/pockethud-mic-bridge"
chmod 755 "${APP_BUNDLE}/Contents/MacOS/pockethud-mic-bridge"
"${APP_BUNDLE}/Contents/MacOS/pockethud-mic-bridge" --self-test

echo "[2/7] Compiling native Swift minimalist app & AutoPair broker (PocketHUD.app)..."
cp "${SCRIPT_DIR}/PocketHUDApp/Info.plist" "${APP_BUNDLE}/Contents/Info.plist"
/usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString ${VERSION}" "${APP_BUNDLE}/Contents/Info.plist" || true
swiftc -O \
  -target arm64-apple-macos13.0 \
  -framework Cocoa -framework CoreGraphics -framework Foundation -framework CryptoKit -framework Network -framework Security -framework ApplicationServices \
  "${SCRIPT_DIR}/PocketHUDApp/main.swift" \
  -o "${APP_BUNDLE}/Contents/MacOS/PocketHUD"
chmod 755 "${APP_BUNDLE}/Contents/MacOS/PocketHUD"
"${APP_BUNDLE}/Contents/MacOS/PocketHUD" --self-test

echo "[3/7] Generating native macOS AppIcon.icns..."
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
        CGColor(red: 0.04, green: 0.09, blue: 0.18, alpha: 1.0),
        CGColor(red: 0.05, green: 0.35, blue: 0.55, alpha: 1.0)
    ] as CFArray
    let grad = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: colors, locations: [0.0, 1.0])!
    ctx.drawLinearGradient(grad, start: CGPoint(x: 0, y: CGFloat(sz)), end: CGPoint(x: CGFloat(sz), y: 0), options: [])

    ctx.setStrokeColor(CGColor(red: 0.22, green: 0.74, blue: 0.97, alpha: 1.0))
    ctx.setLineWidth(max(2.0, CGFloat(sz) * 0.07))
    let visorRect = CGRect(x: CGFloat(sz) * 0.18, y: CGFloat(sz) * 0.36, width: CGFloat(sz) * 0.64, height: CGFloat(sz) * 0.28)
    let visorPath = CGPath(roundedRect: visorRect, cornerWidth: CGFloat(sz) * 0.12, cornerHeight: CGFloat(sz) * 0.12, transform: nil)
    ctx.addPath(visorPath)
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

echo "[4/7] Bundling EasyTier ${EASYTIER_TAG} (easytier-core & easytier-cli) & validating v1.1.0 multi-node TOML..."
curl -fsSL -L "https://github.com/EasyTier/EasyTier/releases/download/${EASYTIER_TAG}/easytier-macos-aarch64-${EASYTIER_TAG}.zip" \
  -o "${WORK}/dl/easytier.zip"
unzip -q "${WORK}/dl/easytier.zip" -d "${WORK}/dl/et"
ET_CORE_FOUND="$(find "${WORK}/dl/et" -type f -name "easytier-core" | head -n 1)"
ET_CLI_FOUND="$(find "${WORK}/dl/et" -type f -name "easytier-cli" | head -n 1)"
cp "${ET_CORE_FOUND}" "${APP_BUNDLE}/Contents/Resources/bin/easytier-core"
cp "${ET_CLI_FOUND}" "${APP_BUNDLE}/Contents/Resources/bin/easytier-cli"
chmod 755 "${APP_BUNDLE}/Contents/Resources/bin/easytier-core" "${APP_BUNDLE}/Contents/Resources/bin/easytier-cli"

cat > "${WORK}/validate_et.toml" <<'TOML'
instance_name = "pockethud_mac"
hostname = "pockethud-mac"
ipv4 = "10.144.144.1/24"
dhcp = false
listeners = ["tcp://0.0.0.0:11010", "udp://0.0.0.0:11010", "tcp://[::]:11012", "udp://[::]:11012"]

[network_identity]
network_name = "pockethud_test01"
network_secret = "SECRET12"

[[peer]]
uri = "tcp://183.230.36.171:11010"

[[peer]]
uri = "tcp://easytier.weiai.org.cn:11010"

[[peer]]
uri = "wss://eo.w0m.top"

[[peer]]
uri = "https://et.chinokou.cn"

[flags]
mtu = 1200
enable_encryption = true
enable_ipv6 = true
latency_first = false
enable_kcp_proxy = true
enable_quic_proxy = true
multi_thread = true
TOML
"${APP_BUNDLE}/Contents/Resources/bin/easytier-core" --check-config -c "${WORK}/validate_et.toml"

echo "[5/7] Downloading & staging Apple-notarized BlackHole 2ch + BlackHole 16ch drivers..."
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

echo "[6/7] Downloading & bundling official Sunshine-macOS-arm64 & verifying headless --creds..."
SUNSHINE_DMG_URL="${SUNSHINE_DMG_URL:-https://github.com/SunshineStream/Sunshine/releases/download/v2026.914.233613/Sunshine-macOS-arm64.dmg}"
curl -fsSL -L "${SUNSHINE_DMG_URL}" -o "${WORK}/dl/Sunshine-macOS-arm64.dmg"
MOUNT_DIR="${WORK}/sunshine_mnt"
mkdir -p "${MOUNT_DIR}"
hdiutil attach "${WORK}/dl/Sunshine-macOS-arm64.dmg" -nobrowse -readonly -mountpoint "${MOUNT_DIR}"
SUN_APP="$(find "${MOUNT_DIR}" -maxdepth 3 -type d -name "Sunshine.app" | head -n 1)"
if [[ -z "${SUN_APP}" ]]; then
  ls -la "${MOUNT_DIR}" || true
  hdiutil detach "${MOUNT_DIR}" || true
  echo "[ERROR] Sunshine.app not found inside Sunshine-macOS-arm64.dmg" >&2
  exit 1
fi
ditto "${SUN_APP}" "${WORK}/pkgroot/Applications/Sunshine.app"
hdiutil detach "${MOUNT_DIR}" || hdiutil detach -force "${MOUNT_DIR}" || true

# Verify Sunshine --creds headless provisioning works cleanly on macOS arm64
HOME="${WORK}/sun_home" "${WORK}/pkgroot/Applications/Sunshine.app/Contents/MacOS/sunshine" --creds pockethud "PhudVerify2026!"

# Ad-hoc sign PocketHUD.app cleanly
codesign --force --sign - "${APP_BUNDLE}/Contents/Resources/bin/easytier-core"
codesign --force --sign - "${APP_BUNDLE}/Contents/Resources/bin/easytier-cli"
codesign --force --sign - "${APP_BUNDLE}/Contents/MacOS/pockethud-mic-bridge"
codesign --force --deep --sign - "${APP_BUNDLE}"
codesign --verify --deep "${APP_BUNDLE}"

echo "[7/7] Building non-relocatable Apple Installer package (PocketHUD-${VERSION}-macos-arm64.pkg)..."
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

COMP_PKG="${WORK}/PocketHUD-component.pkg"
pkgbuild \
  --root "${WORK}/pkgroot" \
  --component-plist "${COMP_PLIST}" \
  --scripts "${SCRIPTS_STAGE}" \
  --identifier "com.pockethud.macos.installer" \
  --version "${VERSION}" \
  --install-location "/" \
  "${COMP_PKG}"

RES_DIR="${WORK}/resources"
mkdir -p "${RES_DIR}"
cat > "${RES_DIR}/welcome.html" <<HTML
<!DOCTYPE html>
<html><body style="font-family: -apple-system, BlinkMacSystemFont, sans-serif; padding: 12px;">
<h2>🕶️ 欢迎安装 PocketHUD v${VERSION}（极简一键直连版）</h2>
<p>本安装包为您一键部署免配置跨网桌面投显与双向零回声语音：</p>
<ul>
  <li><b>PocketHUD.app</b>（极简连接码面板 + 多节点跨网直连 + 免 PIN 码自动认证 + CoreAudio 实时语音桥接）</li>
  <li><b>Sunshine.app</b>（1080p 高刷桌面与系统声音低延迟串流服务端）</li>
  <li><b>BlackHole 2ch &amp; BlackHole 16ch</b>（进出音物理隔离双虚拟声卡，零回声）</li>
</ul>
<p>安装完成后打开 <b>PocketHUD</b>，复制连接链接发给手机粘贴，手机点一下「立即连接」即可直达电脑桌面。</p>
</body></html>
HTML

DIST_XML="${WORK}/Distribution.xml"
cat > "${DIST_XML}" <<XML
<?xml version="1.0" encoding="utf-8"?>
<installer-gui-script minSpecVersion="2">
    <title>PocketHUD v${VERSION}</title>
    <options customize="never" require-scripts="true" hostArchitectures="arm64"/>
    <domains enable_anywhere="false" enable_currentUserHome="false" enable_localSystem="true"/>
    <welcome file="welcome.html" mime-type="text/html"/>
    <choices-outline>
        <line choice="default">
            <line choice="com.pockethud.macos.installer"/>
        </line>
    </choices-outline>
    <choice id="default"/>
    <choice id="com.pockethud.macos.installer" visible="false">
        <pkg-ref id="com.pockethud.macos.installer"/>
    </choice>
    <pkg-ref id="com.pockethud.macos.installer" version="${VERSION}" onConclusion="none">PocketHUD-component.pkg</pkg-ref>
</installer-gui-script>
XML

mkdir -p "$(dirname "${OUT_PKG}")"
productbuild \
  --distribution "${DIST_XML}" \
  --resources "${RES_DIR}" \
  --package-path "${WORK}" \
  "${OUT_PKG}"

echo "[PocketHUD] Verifying generated .pkg payload:"
pkgutil --payload-files "${OUT_PKG}" | grep -E "^\./Applications/(PocketHUD|Sunshine)\.app$|^\./Library/Audio/Plug-Ins/HAL/BlackHole(2|16)ch\.driver$"
ls -lh "${OUT_PKG}"
