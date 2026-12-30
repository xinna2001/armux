#!/usr/bin/env bash
set -euo pipefail

# Native iOS ARM64 builder for ARMUX-Safe-1.8.5 (Hardware H.264 + Dual-Screen AR HUD + Full-Duplex Voice + Verified Speed-Probed SideStore OTA)

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
COMMON_DIR="${SCRIPT_DIR}/../common"
VERSION_TOOL="${SCRIPT_DIR}/../../scripts/compute_build_version.py"
VERSION="${POCKETHUD_VOICE_VERSION:-1.8.5}"
MARKETING_VER="$(python3 "${VERSION_TOOL}" "${VERSION}" --field marketing_version 2>/dev/null || echo "1.8.5")"
DISPLAY_VER="$(python3 "${VERSION_TOOL}" "${VERSION}" --field display_version 2>/dev/null || echo "${VERSION}")"
COMPUTED_BUILD_NUM="$(python3 "${VERSION_TOOL}" "${VERSION}" --field build_number 2>/dev/null || echo "10805900")"
if [[ "${VERSION}" == "1.8.0" && ( "${COMPUTED_BUILD_NUM}" == "10800900" || "${COMPUTED_BUILD_NUM}" == "10800902" ) ]]; then
  COMPUTED_BUILD_NUM="10800903"
fi
if [[ "${VERSION}" == "1.7.4" && ( "${COMPUTED_BUILD_NUM}" == "107049" || "${COMPUTED_BUILD_NUM}" == "10704902" || "${COMPUTED_BUILD_NUM}" == "10704903" || "${COMPUTED_BUILD_NUM}" == "10704904" || "${COMPUTED_BUILD_NUM}" == "10704905" || "${COMPUTED_BUILD_NUM}" == "10704906" ) ]]; then
  COMPUTED_BUILD_NUM="10704907"
fi
BUILD_NUM="${POCKETHUD_VOICE_BUILD_NUMBER:-${POCKETHUD_BUILD_NUMBER:-${COMPUTED_BUILD_NUM}}}"
OUT_IPA="${1:?Usage: build-ios-ipa.sh <output-path/ARMux-Safe-1.8.5-ios-arm64.ipa>}"

SDK_PATH="$(xcrun --sdk iphoneos --show-sdk-path)"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

APP_DIR="${WORK}/Payload/PocketHUDVoiceiOS.app"
mkdir -p "${APP_DIR}"

cp "${SCRIPT_DIR}/PocketHUDVoiceiOS/Info.plist" "${APP_DIR}/Info.plist"
/usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString ${MARKETING_VER}" "${APP_DIR}/Info.plist" || true
/usr/libexec/PlistBuddy -c "Set :CFBundleVersion ${BUILD_NUM}" "${APP_DIR}/Info.plist" || true
/usr/libexec/PlistBuddy -c "Set :ARMuxDisplayVersion ${DISPLAY_VER}" "${APP_DIR}/Info.plist" 2>/dev/null || \
  /usr/libexec/PlistBuddy -c "Add :ARMuxDisplayVersion string ${DISPLAY_VER}" "${APP_DIR}/Info.plist" || true
echo -n "APPL????" > "${APP_DIR}/PkgInfo"
swift "${SCRIPT_DIR}/../../scripts/gen_armux_icon.swift" safe ios-appdir "${APP_DIR}"

echo "[1/4] Compiling C11 Apple ARD Type-30 + ZRLE/Zlib VNC engine (arm64-apple-ios16.0)..."
xcrun --sdk iphoneos clang -O2 -std=c11 -Wall -Wextra \
  -isysroot "${SDK_PATH}" \
  -target arm64-apple-ios16.0 \
  -c "${COMMON_DIR}/phud_rfb_ard.c" \
  -o "${WORK}/phud_rfb_ard.o"

echo "[2/4] Compiling Objective-C exception safety bridge (arm64-apple-ios16.0)..."
xcrun --sdk iphoneos clang -O2 -fobjc-arc -Wall -Wextra \
  -isysroot "${SDK_PATH}" \
  -target arm64-apple-ios16.0 \
  -I "${COMMON_DIR}" \
  -I "${SCRIPT_DIR}/PocketHUDVoiceiOS" \
  -c "${SCRIPT_DIR}/PocketHUDVoiceiOS/ObjCExceptionCatcher.m" \
  -o "${WORK}/ObjCExceptionCatcher.o"

echo "[3/4] Compiling native SwiftUI Dual-Screen ExternalDisplay + AVAudioEngine iOS arm64 binary..."
xcrun --sdk iphoneos swiftc -O \
  -sdk "${SDK_PATH}" \
  -target arm64-apple-ios16.0 \
  -parse-as-library \
  -import-objc-header "${SCRIPT_DIR}/PocketHUDVoiceiOS/ObjCExceptionCatcher.h" \
  -framework Speech -framework Photos -framework Accelerate -framework CoreText -framework CoreImage -framework CoreVideo -framework UIKit -framework SwiftUI -framework AVFoundation -framework Network -framework CryptoKit -framework Security -framework CoreGraphics -framework CoreMedia -framework VideoToolbox -framework QuartzCore \
  "${SCRIPT_DIR}/PocketHUDVoiceiOS/"*.swift \
  "${WORK}/phud_rfb_ard.o" \
  "${WORK}/ObjCExceptionCatcher.o" \
  -lz \
  -o "${APP_DIR}/PocketHUDVoiceiOS"

chmod 755 "${APP_DIR}/PocketHUDVoiceiOS"
codesign --force --sign - "${APP_DIR}"

echo "[4/4] Packaging IPA archive (${OUT_IPA})..."
mkdir -p "$(dirname "${OUT_IPA}")"
OUT_ABS="$(cd "$(dirname "${OUT_IPA}")" && pwd)/$(basename "${OUT_IPA}")"
pushd "${WORK}" >/dev/null
zip -qr "${OUT_ABS}" Payload
popd >/dev/null

ls -lh "${OUT_ABS}"
