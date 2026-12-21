#!/usr/bin/env bash
set -euo pipefail

# Native Apple Silicon (arm64) builder for ARMux.app + ARMux-1.6.0-macos-arm64.pkg

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
VERSION="${POCKETHUD_VERSION:-1.6.0}"
OUT_PKG="${1:?Usage: build-pkg.sh <output-path/ARMux-1.6.0-macos-arm64.pkg>}"
EASYTIER_TAG="${EASYTIER_TAG:-v2.6.4}"

BH2_URL="https://existential.audio/downloads/BlackHole2ch-0.7.1.pkg"
BH2_SHA256="57b540f27a3e29c37e310e01bee0fdfab76733087e47f997ef9dccf851400dcf"
BH16_URL="https://existential.audio/downloads/BlackHole16ch-0.7.1.pkg"
BH16_SHA256="57254e2f76cd40db7f3f715238b1a2cb2bd08819d38abf4087f2944f71a3641a"

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

APP_BUNDLE="${WORK}/pkgroot/Applications/ARMux.app"
mkdir -p \
  "${APP_BUNDLE}/Contents/MacOS" \
  "${APP_BUNDLE}/Contents/Resources/bin" \
  "${APP_BUNDLE}/Contents/Resources/zh-Hans.lproj" \
  "${APP_BUNDLE}/Contents/Resources/zh_CN.lproj" \
  "${APP_BUNDLE}/Contents/Resources/en.lproj" \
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

echo "[2/7] Compiling native Swift minimalist app & AutoPair broker (ARMux.app)..."
cp "${SCRIPT_DIR}/PocketHUDApp/Info.plist" "${APP_BUNDLE}/Contents/Info.plist"
/usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString ${VERSION}" "${APP_BUNDLE}/Contents/Info.plist" || true
for lproj in "zh-Hans.lproj" "zh_CN.lproj" "en.lproj"; do
  cat > "${APP_BUNDLE}/Contents/Resources/${lproj}/InfoPlist.strings" <<'STRINGS'
"CFBundleDisplayName" = "ARMux";
"CFBundleName" = "ARMux";
STRINGS
done

swiftc -O \
  -target arm64-apple-macos13.0 \
  -framework Cocoa -framework CoreGraphics -framework Foundation -framework CryptoKit -framework Network -framework Security -framework ApplicationServices \
  "${SCRIPT_DIR}/PocketHUDApp/main.swift" \
  -o "${APP_BUNDLE}/Contents/MacOS/ARMux"
chmod 755 "${APP_BUNDLE}/Contents/MacOS/ARMux"
"${APP_BUNDLE}/Contents/MacOS/ARMux" --self-test

echo "[3/7] Generating spatial AR visor AppIcon.icns..."
ICONSET="${WORK}/AppIcon.iconset"
mkdir -p "${ICONSET}"
swift "${SCRIPT_DIR}/../../scripts/gen_armux_icon.swift" personal macos-iconset "${ICONSET}"
cp "${ICONSET}/icon_32x32.png" "${ICONSET}/icon_16x16@2x.png"
cp "${ICONSET}/icon_64x64.png" "${ICONSET}/icon_32x32@2x.png"
cp "${ICONSET}/icon_256x256.png" "${ICONSET}/icon_128x128@2x.png"
cp "${ICONSET}/icon_512x512.png" "${ICONSET}/icon_256x256@2x.png"
cp "${ICONSET}/icon_1024x1024.png" "${ICONSET}/icon_512x512@2x.png"
rm -f "${ICONSET}/icon_64x64.png" "${ICONSET}/icon_1024x1024.png"
iconutil -c icns "${ICONSET}" -o "${APP_BUNDLE}/Contents/Resources/AppIcon.icns"

echo "[4/7] Bundling EasyTier ${EASYTIER_TAG} (easytier-core & easytier-cli) & validating multi-node TOML..."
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

HOME="${WORK}/sun_home" "${WORK}/pkgroot/Applications/Sunshine.app/Contents/MacOS/sunshine" --creds pockethud "PhudVerify2026!"

codesign --force --sign - "${APP_BUNDLE}/Contents/Resources/bin/easytier-core"
codesign --force --sign - "${APP_BUNDLE}/Contents/Resources/bin/easytier-cli"
codesign --force --sign - "${APP_BUNDLE}/Contents/MacOS/pockethud-mic-bridge"
codesign --force --deep --sign - "${APP_BUNDLE}"
codesign --verify --deep "${APP_BUNDLE}"

echo "[7/7] Building non-relocatable Apple Installer package (ARMux-${VERSION}-macos-arm64.pkg)..."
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

COMP_PKG="${WORK}/ARMux-component.pkg"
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
<html lang="zh-CN">
<head>
<meta charset="UTF-8">
<meta http-equiv="Content-Type" content="text/html; charset=utf-8">
</head>
<body style="font-family: -apple-system, BlinkMacSystemFont, 'PingFang SC', sans-serif; padding: 14px; line-height: 1.55;">
<h2>🕶️ 欢迎安装 ARMux 个人版 v${VERSION}</h2>
<p>专为个人家里 Mac 打造的 120帧跨网高刷 AR 头显桌面与 AI 实时语音套件：</p>
<ul>
  <li><b>ARMux.app</b>（极简连接码面板 + 多节点跨网直连 + 免 PIN 码自动认证 + Apple ARD 远程破锁屏 + CoreAudio 实时语音桥接）</li>
  <li><b>Sunshine.app</b>（1080p 60~120fps 高刷桌面与系统声音超低延迟串流服务端）</li>
  <li><b>BlackHole 2ch &amp; BlackHole 16ch</b>（进出音物理隔离双虚拟声卡，零回声）</li>
</ul>
<p>安装完成后打开 <b>ARMux</b>，复制连接链接发给手机粘贴，点击「立即连接」即可直达电脑桌面。</p>
</body>
</html>
HTML

DIST_XML="${WORK}/Distribution.xml"
cat > "${DIST_XML}" <<XML
<?xml version="1.0" encoding="utf-8"?>
<installer-gui-script minSpecVersion="2">
    <title>ARMux v${VERSION}</title>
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
    <pkg-ref id="com.pockethud.macos.installer" version="${VERSION}" onConclusion="none">ARMux-component.pkg</pkg-ref>
</installer-gui-script>
XML

mkdir -p "$(dirname "${OUT_PKG}")"
productbuild \
  --distribution "${DIST_XML}" \
  --resources "${RES_DIR}" \
  --package-path "${WORK}" \
  "${OUT_PKG}"

echo "[ARMux] Verifying generated .pkg payload:"
pkgutil --payload-files "${OUT_PKG}" | grep -E "^\./Applications/(ARMux|Sunshine)\.app$|^\./Library/Audio/Plug-Ins/HAL/BlackHole(2|16)ch\.driver$"
ls -lh "${OUT_PKG}"
