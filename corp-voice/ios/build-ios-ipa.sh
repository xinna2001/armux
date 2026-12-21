#!/usr/bin/env bash
set -euo pipefail

# Native iOS ARM64 builder for PocketHUD-Voice-1.2.0-ios-unsigned.ipa
# Compiles directly with Apple iPhoneOS SDK swiftc + ad-hoc codesign (zero external Pod/SPM dependencies!)

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
VERSION="${POCKETHUD_VOICE_VERSION:-1.3.0}"
OUT_IPA="${1:?Usage: build-ios-ipa.sh <output-path/PocketHUD-Voice-1.3.0-ios-unsigned.ipa>}"

SDK_PATH="$(xcrun --sdk iphoneos --show-sdk-path)"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

APP_DIR="${WORK}/Payload/PocketHUDVoiceiOS.app"
mkdir -p "${APP_DIR}"

cp "${SCRIPT_DIR}/PocketHUDVoiceiOS/Info.plist" "${APP_DIR}/Info.plist"
/usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString ${VERSION}" "${APP_DIR}/Info.plist" || true
echo -n "APPL????" > "${APP_DIR}/PkgInfo"

echo "[1/2] Compiling native SwiftUI + AVAudioEngine iOS arm64 binary..."
xcrun --sdk iphoneos swiftc -O \
  -sdk "${SDK_PATH}" \
  -target arm64-apple-ios16.0 \
  -parse-as-library \
  -framework UIKit -framework SwiftUI -framework AVFoundation -framework Network -framework CryptoKit \
  "${SCRIPT_DIR}/PocketHUDVoiceiOS/AppMain.swift" \
  -o "${APP_DIR}/PocketHUDVoiceiOS"

chmod 755 "${APP_DIR}/PocketHUDVoiceiOS"
codesign --force --sign - "${APP_DIR}"

echo "[2/2] Packaging IPA archive (${OUT_IPA})..."
mkdir -p "$(dirname "${OUT_IPA}")"
OUT_ABS="$(cd "$(dirname "${OUT_IPA}")" && pwd)/$(basename "${OUT_IPA}")"
pushd "${WORK}" >/dev/null
zip -qr "${OUT_ABS}" Payload
popd >/dev/null

ls -lh "${OUT_ABS}"
