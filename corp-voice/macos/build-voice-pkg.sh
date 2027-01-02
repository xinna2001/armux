#!/usr/bin/env bash
set -euo pipefail

# Builder for ARMux-Safe-1.8.6-macos-arm64.pkg (ByteDance Corporate Compliant Edition)
# Zero P2P tunnels, Zero third-party screen capture SDKs, Zero root LaunchDaemons.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
DEFAULT_VER="1.8.6"
if [[ -z "${POCKETHUD_VOICE_VERSION:-}" && -f "${SCRIPT_DIR}/../../VERSION" ]]; then
  FILE_VER="$(tr -d '[:space:]' < "${SCRIPT_DIR}/../../VERSION")"
  if [[ -n "${FILE_VER}" ]]; then
    DEFAULT_VER="${FILE_VER}"
  fi
fi
VERSION="${POCKETHUD_VOICE_VERSION:-${DEFAULT_VER}}"
DEFAULT_BUILD_NUM="10806900"
VERSION_TOOL="${SCRIPT_DIR}/../../scripts/compute_build_version.py"
if [[ -f "${VERSION_TOOL}" ]]; then
  MARKETING_VER="$(python3 "${VERSION_TOOL}" "${VERSION}" --field marketing_version)"
  DISPLAY_VER="$(python3 "${VERSION_TOOL}" "${VERSION}" --field display_version)"
  COMPUTED_BUILD_NUM="$(python3 "${VERSION_TOOL}" "${VERSION}" --field build_number 2>/dev/null || echo "${DEFAULT_BUILD_NUM}")"
else
  MARKETING_VER="1.8.6"
  DISPLAY_VER="${VERSION}"
  COMPUTED_BUILD_NUM="${DEFAULT_BUILD_NUM}"
fi
if [[ "${MARKETING_VER}" == "1.7.4" && ( "${COMPUTED_BUILD_NUM}" == "107049" || "${COMPUTED_BUILD_NUM}" == "10704902" || "${COMPUTED_BUILD_NUM}" == "10704903" || "${COMPUTED_BUILD_NUM}" == "10704904" || "${COMPUTED_BUILD_NUM}" == "10704905" || "${COMPUTED_BUILD_NUM}" == "10704906" ) && -z "${POCKETHUD_BUILD_NUMBER:-}" ]]; then
  COMPUTED_BUILD_NUM="10704907"
fi
if [[ "${MARKETING_VER}" == "1.8.0" && ( "${COMPUTED_BUILD_NUM}" == "10800900" || "${COMPUTED_BUILD_NUM}" == "10800902" ) && -z "${POCKETHUD_BUILD_NUMBER:-}" ]]; then
  COMPUTED_BUILD_NUM="10800903"
fi
BUILD_NUM="${POCKETHUD_BUILD_NUMBER:-${COMPUTED_BUILD_NUM:-${DEFAULT_BUILD_NUM}}}"
OUT_PKG="${1:?Usage: build-voice-pkg.sh <output-path/ARMux-Safe-1.8.6-macos-arm64.pkg> [optional-app-zip] [optional-embed-ios-ipa]}"
OUT_APP_ZIP="${2:-}"
EMBED_IOS_IPA="${3:-}"

BH2_URL="https://existential.audio/downloads/BlackHole2ch-0.7.1.pkg"
BH2_MIRROR_URL="https://github.com/ExistentialAudio/BlackHole/releases/download/v0.6.1/BlackHole2ch-0.6.1.pkg"
BH2_SHA256="57b540f27a3e29c37e310e01bee0fdfab76733087e47f997ef9dccf851400dcf"
BH16_URL="https://existential.audio/downloads/BlackHole16ch-0.7.1.pkg"
BH16_SHA256="57254e2f76cd40db7f3f715238b1a2cb2bd08819d38abf4087f2944f71a3641a"

WORK="$(mktemp -d)"
TEMP_SIGN_KEYCHAIN=""
ORIG_USER_KEYCHAINS=()
cleanup_pkg_work() {
  if [[ -n "${TEMP_SIGN_KEYCHAIN}" ]]; then
    if [[ "${#ORIG_USER_KEYCHAINS[@]}" -gt 0 ]]; then
      security list-keychain -d user -s "${ORIG_USER_KEYCHAINS[@]}" >/dev/null 2>&1 || true
    fi
    security delete-keychain "${TEMP_SIGN_KEYCHAIN}" >/dev/null 2>&1 || true
  fi
  rm -rf "${WORK}"
}
trap 'cleanup_pkg_work' EXIT

APP_BUNDLE="${WORK}/pkgroot/Applications/ARMux-Safe.app"
mkdir -p \
  "${APP_BUNDLE}/Contents/MacOS" \
  "${APP_BUNDLE}/Contents/Resources/zh-Hans.lproj" \
  "${APP_BUNDLE}/Contents/Resources/zh_CN.lproj" \
  "${APP_BUNDLE}/Contents/Resources/en.lproj" \
  "${WORK}/pkgroot/Library/Audio/Plug-Ins/HAL" \
  "${WORK}/dl"

echo "[1/5] Compiling native C11 CoreAudio full-duplex intranet bridge (pockethud-voice-bridge v${DISPLAY_VER})..."
clang -O2 -Wall -Wextra -std=c11 \
  -DPHUD_BRIDGE_VERSION=\"${DISPLAY_VER}\" \
  -target arm64-apple-macos13.0 \
  -framework CoreAudio -framework AudioToolbox -framework CoreFoundation -framework ApplicationServices -framework AppKit -framework Carbon \
  "${SCRIPT_DIR}/VoiceBridge/pockethud_voice_bridge.c" \
  "${SCRIPT_DIR}/VoiceBridge/FrontmostApplication.m" \
  "${SCRIPT_DIR}/../common/phud_rfb_ard.c" \
  -lpthread -lm -lz \
  -o "${APP_BUNDLE}/Contents/MacOS/pockethud-voice-bridge"
chmod 755 "${APP_BUNDLE}/Contents/MacOS/pockethud-voice-bridge"
if [[ "$(uname -m)" == "arm64" ]]; then
  "${APP_BUNDLE}/Contents/MacOS/pockethud-voice-bridge" --self-test
else
  clang -O2 -Wall -Wextra -std=c11 \
    -DPHUD_BRIDGE_VERSION=\"${DISPLAY_VER}\" \
    -target x86_64-apple-macos13.0 \
    -framework CoreAudio -framework AudioToolbox -framework CoreFoundation -framework ApplicationServices -framework AppKit -framework Carbon \
    "${SCRIPT_DIR}/VoiceBridge/pockethud_voice_bridge.c" \
    "${SCRIPT_DIR}/VoiceBridge/FrontmostApplication.m" \
    "${SCRIPT_DIR}/../common/phud_rfb_ard.c" \
    -lpthread -lm -lz \
    -o "${WORK}/bridge-selftest-x86_64"
  "${WORK}/bridge-selftest-x86_64" --self-test
fi

echo "[2/5] Compiling native Swift minimalist app (ARMux-Safe.app ${MARKETING_VER} / build ${BUILD_NUM})..."
cp "${SCRIPT_DIR}/PocketHUDVoiceApp/Info.plist" "${APP_BUNDLE}/Contents/Info.plist"
/usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString ${MARKETING_VER}" "${APP_BUNDLE}/Contents/Info.plist" || true
/usr/libexec/PlistBuddy -c "Set :CFBundleVersion ${BUILD_NUM}" "${APP_BUNDLE}/Contents/Info.plist" || true
/usr/libexec/PlistBuddy -c "Delete :ARMuxDisplayVersion" "${APP_BUNDLE}/Contents/Info.plist" >/dev/null 2>&1 || true
/usr/libexec/PlistBuddy -c "Add :ARMuxDisplayVersion string ${DISPLAY_VER}" "${APP_BUNDLE}/Contents/Info.plist" || true
for lproj in "zh-Hans.lproj" "zh_CN.lproj" "en.lproj"; do
  cat > "${APP_BUNDLE}/Contents/Resources/${lproj}/InfoPlist.strings" <<'STRINGS'
"CFBundleDisplayName" = "ARMux";
"CFBundleName" = "ARMux";
STRINGS
done

swiftc -O \
  -target arm64-apple-macos13.0 \
  -framework AVFoundation -framework Cocoa -framework Foundation -framework CryptoKit -framework Network -framework Security -framework ApplicationServices -framework CoreGraphics -framework ScreenCaptureKit -framework VideoToolbox -framework CoreMedia -framework CoreVideo \
  -lz \
  "${SCRIPT_DIR}/PocketHUDVoiceApp/main.swift" \
  -o "${APP_BUNDLE}/Contents/MacOS/ARMuxSafe"
chmod 755 "${APP_BUNDLE}/Contents/MacOS/ARMuxSafe"
if [[ "$(uname -m)" == "arm64" ]]; then
  "${APP_BUNDLE}/Contents/MacOS/ARMuxSafe" --self-test
else
  swiftc -O \
    -target x86_64-apple-macos13.0 \
    -framework AVFoundation -framework Cocoa -framework Foundation -framework CryptoKit -framework Network -framework Security -framework ApplicationServices -framework CoreGraphics -framework ScreenCaptureKit -framework VideoToolbox -framework CoreMedia -framework CoreVideo \
    -lz \
    "${SCRIPT_DIR}/PocketHUDVoiceApp/main.swift" \
    -o "${WORK}/app-selftest-x86_64"
  "${WORK}/app-selftest-x86_64" --self-test
fi

echo "[3/5] Generating converged spatial A+Wing AppIcon.icns..."
ICONSET="${WORK}/AppIcon.iconset"
mkdir -p "${ICONSET}"
swift "${SCRIPT_DIR}/../../scripts/gen_armux_icon.swift" safe macos-iconset "${ICONSET}"
cp "${ICONSET}/icon_32x32.png" "${ICONSET}/icon_16x16@2x.png"
cp "${ICONSET}/icon_64x64.png" "${ICONSET}/icon_32x32@2x.png"
cp "${ICONSET}/icon_256x256.png" "${ICONSET}/icon_128x128@2x.png"
cp "${ICONSET}/icon_512x512.png" "${ICONSET}/icon_256x256@2x.png"
cp "${ICONSET}/icon_1024x1024.png" "${ICONSET}/icon_512x512@2x.png"
rm -f "${ICONSET}/icon_64x64.png" "${ICONSET}/icon_1024x1024.png"
iconutil -c icns "${ICONSET}" -o "${APP_BUNDLE}/Contents/Resources/AppIcon.icns"

if [[ -n "${EMBED_IOS_IPA}" && -s "${EMBED_IOS_IPA}" ]]; then
  echo "[3.5/5] Embedding iOS IPA for intranet/Feilian OTA (${EMBED_IOS_IPA})..."
  cp "${EMBED_IOS_IPA}" "${APP_BUNDLE}/Contents/Resources/ARMux-Safe-ios-latest.ipa"
  chmod 644 "${APP_BUNDLE}/Contents/Resources/ARMux-Safe-ios-latest.ipa"
fi

echo "[4/5] Staging Apple-notarized BlackHole 2ch + BlackHole 16ch drivers..."
curl --retry 6 --retry-all-errors --retry-delay 3 -fsSL -L "${BH2_URL}" -o "${WORK}/dl/BlackHole2ch.pkg"
echo "${BH2_SHA256}  ${WORK}/dl/BlackHole2ch.pkg" | shasum -a 256 -c -
pkgutil --expand-full "${WORK}/dl/BlackHole2ch.pkg" "${WORK}/bh2_exp"
BH2_DRV="$(find "${WORK}/bh2_exp" -type d -name "BlackHole2ch.driver" | head -n 1)"
codesign --verify --deep --strict "${BH2_DRV}"
ditto "${BH2_DRV}" "${WORK}/pkgroot/Library/Audio/Plug-Ins/HAL/BlackHole2ch.driver"

curl --retry 6 --retry-all-errors --retry-delay 3 -fsSL -L "${BH16_URL}" -o "${WORK}/dl/BlackHole16ch.pkg"
echo "${BH16_SHA256}  ${WORK}/dl/BlackHole16ch.pkg" | shasum -a 256 -c -
pkgutil --expand-full "${WORK}/dl/BlackHole16ch.pkg" "${WORK}/bh16_exp"
BH16_DRV="$(find "${WORK}/bh16_exp" -type d -name "BlackHole16ch.driver" | head -n 1)"
codesign --verify --deep --strict "${BH16_DRV}"
ditto "${BH16_DRV}" "${WORK}/pkgroot/Library/Audio/Plug-Ins/HAL/BlackHole16ch.driver"

SIGN_IDENTITY="${POCKETHUD_CODESIGN_IDENTITY:--}"
SIGN_EXTRA_ARGS=()
if [[ "${SIGN_IDENTITY}" == "-" && -n "${MAC_CSC_LINK:-}" && -n "${MAC_CSC_KEY_PASSWORD:-}" ]]; then
  echo "[4.5/5] Importing persistent macOS code-signing identity (MAC_CSC_LINK) for TCC-preserving upgrades..."
  TEMP_SIGN_KEYCHAIN="${WORK}/armux-signing.keychain-db"
  TEMP_P12="${WORK}/armux-signing.p12"
  KC_PASS="$(openssl rand -hex 32)"
  if [[ -f "${MAC_CSC_LINK}" ]]; then
    cp "${MAC_CSC_LINK}" "${TEMP_P12}"
  else
    printf '%s' "${MAC_CSC_LINK#*base64,}" | tr -d '[:space:]' | /usr/bin/base64 -D > "${TEMP_P12}"
  fi
  test -s "${TEMP_P12}"
  while IFS= read -r kc_entry; do
    kc_entry="${kc_entry#"${kc_entry%%[![:space:]]*}"}"
    kc_entry="${kc_entry#\"}"
    kc_entry="${kc_entry%\"}"
    [[ -n "${kc_entry}" ]] && ORIG_USER_KEYCHAINS+=("${kc_entry}")
  done < <(security list-keychain -d user)
  security create-keychain -p "${KC_PASS}" "${TEMP_SIGN_KEYCHAIN}"
  security set-keychain-settings -lut 21600 "${TEMP_SIGN_KEYCHAIN}"
  security unlock-keychain -p "${KC_PASS}" "${TEMP_SIGN_KEYCHAIN}"
  security list-keychain -d user -s "${TEMP_SIGN_KEYCHAIN}"
  security import "${TEMP_P12}" -k "${TEMP_SIGN_KEYCHAIN}" -P "${MAC_CSC_KEY_PASSWORD}" -T /usr/bin/codesign -T /usr/bin/security
  security set-key-partition-list -S apple-tool:,apple:,codesign: -s -k "${KC_PASS}" "${TEMP_SIGN_KEYCHAIN}" >/dev/null
  rm -f "${TEMP_P12}"
  FOUND_ID="$(security find-identity -v -p codesigning "${TEMP_SIGN_KEYCHAIN}" | awk '/"Developer ID Application:/ { print $2; exit }')"
  if [[ -z "${FOUND_ID}" ]]; then
    FOUND_ID="$(security find-identity -v -p codesigning "${TEMP_SIGN_KEYCHAIN}" | awk '/^[[:space:]]*[0-9]+\)/ { print $2; exit }')"
  fi
  if [[ -z "${FOUND_ID}" ]]; then
    echo "Error: MAC_CSC_LINK provided, but no valid codesigning identity found in imported PKCS#12!" >&2
    exit 1
  fi
  SIGN_IDENTITY="${FOUND_ID}"
  SIGN_EXTRA_ARGS=(--keychain "${TEMP_SIGN_KEYCHAIN}" --options runtime --timestamp)
fi

if [[ "${#SIGN_EXTRA_ARGS[@]}" -gt 0 ]]; then
  codesign --force --sign "${SIGN_IDENTITY}" "${SIGN_EXTRA_ARGS[@]}" --identifier "com.pockethud.voice.bridge" "${APP_BUNDLE}/Contents/MacOS/pockethud-voice-bridge"
  codesign --force --sign "${SIGN_IDENTITY}" "${SIGN_EXTRA_ARGS[@]}" "${APP_BUNDLE}"
else
  codesign --force --sign "${SIGN_IDENTITY}" --identifier "com.pockethud.voice.bridge" "${APP_BUNDLE}/Contents/MacOS/pockethud-voice-bridge"
  codesign --force --deep --sign "${SIGN_IDENTITY}" "${APP_BUNDLE}"
fi
codesign --verify --deep --strict "${APP_BUNDLE}"
if [[ "${SIGN_IDENTITY}" != "-" ]]; then
  DESIG_REQ="$(codesign -dr - "${APP_BUNDLE}" 2>&1 | sed -n 's/^designated => //p')"
  if [[ -z "${DESIG_REQ}" || "${DESIG_REQ}" == *cdhash* ]]; then
    echo "Error: Persistent signing identity produced cdhash requirement (${DESIG_REQ})!" >&2
    exit 1
  fi
  echo "Verified stable designated requirement: ${DESIG_REQ}"
fi

if [[ -n "${OUT_APP_ZIP}" ]]; then
  mkdir -p "$(dirname "${OUT_APP_ZIP}")"
  ditto -c -k --sequesterRsrc --keepParent "${APP_BUNDLE}" "${OUT_APP_ZIP}"
fi

echo "[5/5] Building Apple Installer package (ARMux-Safe-${DISPLAY_VER}-macos-arm64.pkg)..."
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
    item["BundleOverwriteAction"] = "overwrite"
with open(p, "wb") as f:
    plistlib.dump(items, f)
PY

COMP_PKG="${WORK}/ARMux-Safe-component.pkg"
pkgbuild \
  --root "${WORK}/pkgroot" \
  --component-plist "${COMP_PLIST}" \
  --scripts "${SCRIPTS_STAGE}" \
  --identifier "com.pockethud.voice.macos.installer" \
  --version "${MARKETING_VER}" \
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
<h2 style="display: flex; align-items: center; gap: 8px; margin-top: 4px;">
  <svg width="26" height="26" viewBox="0 0 32 32" fill="none" xmlns="http://www.w3.org/2000/svg" style="vertical-align: -5px; flex-shrink: 0;">
    <rect x="1" y="1" width="30" height="30" rx="7" fill="#0B101C" stroke="#38BDF8" stroke-opacity="0.28"/>
    <path d="M5.2 20.2C9.6 15.6 18.5 13.8 27.2 14.8" stroke="#38BDF8" stroke-width="3.2" stroke-linecap="round"/>
    <path d="M8.8 24.4Q13.9 5.8 16.0 5.8Q17.5 5.8 19.6 12.6" stroke="#F8FAFC" stroke-width="3.4" stroke-linecap="round"/>
    <path d="M21.6 19.6L23.2 24.4" stroke="#CBD5E1" stroke-width="3.4" stroke-linecap="round"/>
  </svg>
  <span>ARMUX-Safe-${DISPLAY_VER}</span>
</h2>
<p>专为办公 Mac + 飞连内网 + AR 头显打造的空间工作站套件（<code>ARMux-Safe.app</code>）：</p>
<ul>
  <li><b>Retina 原生 60fps 硬件 H.264 超清桌面 + 锁屏加密自动解锁</b>：局域网与飞连内网自适应高码率硬件编码直连，锁屏状态支持端到端加密自动破锁并无缝切入超低延迟桌面与触控板操控。</li>
  <li><b>零回声 AI 双向全双工语音</b>：自动配置 BlackHole 2ch / 16ch 双声卡隔离与系统内录，手机蓝牙耳机直接对话电脑端 OpenAI / 豆包语音助手。</li>
  <li><b>0 亮度防窥黑屏与断连自动锁屏</b>：连接期间自动将工位电脑屏幕压至 0 亮度并拦截物理亮度键，断开连接先锁屏再恢复亮屏。</li>
</ul>
</body>
</html>
HTML

DIST_XML="${WORK}/Distribution.xml"
cat > "${DIST_XML}" <<XML
<?xml version="1.0" encoding="utf-8"?>
<installer-gui-script minSpecVersion="2">
    <title>ARMUX-Safe-${DISPLAY_VER}</title>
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
    <pkg-ref id="com.pockethud.voice.macos.installer" version="${MARKETING_VER}" onConclusion="none">ARMux-Safe-component.pkg</pkg-ref>
</installer-gui-script>
XML

mkdir -p "$(dirname "${OUT_PKG}")"
productbuild \
  --distribution "${DIST_XML}" \
  --resources "${RES_DIR}" \
  --package-path "${WORK}" \
  "${OUT_PKG}"

pkgutil --payload-files "${OUT_PKG}" | grep -E "^\./Applications/ARMux-Safe\.app$|^\./Library/Audio/Plug-Ins/HAL/BlackHole(2|16)ch\.driver$"
ls -lh "${OUT_PKG}"
