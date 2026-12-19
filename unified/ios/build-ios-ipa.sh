#!/usr/bin/env bash
set -euo pipefail

# Native iOS ARM64 builder for PocketHUD-1.2.0-ios-arm64.ipa (Personal Cross-Network Companion)
# Compiles directly with Apple iPhoneOS SDK swiftc + ad-hoc codesign

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
VERSION="${POCKETHUD_VERSION:-1.2.0}"
OUT_IPA="${1:?Usage: build-ios-ipa.sh <output-path/PocketHUD-1.2.0-ios-arm64.ipa>}"

SDK_PATH="$(xcrun --sdk iphoneos --show-sdk-path)"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

APP_DIR="${WORK}/Payload/PocketHUDiOS.app"
mkdir -p "${APP_DIR}"

cp "${SCRIPT_DIR}/PocketHUDiOS/Info.plist" "${APP_DIR}/Info.plist"
/usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString ${VERSION}" "${APP_DIR}/Info.plist" || true
echo -n "APPL????" > "${APP_DIR}/PkgInfo"

echo "[1/2] Compiling native Personal Edition iOS arm64 binary..."
xcrun --sdk iphoneos swiftc -O \
  -sdk "${SDK_PATH}" \
  -target arm64-apple-ios16.0 \
  -parse-as-library \
  -framework UIKit -framework SwiftUI -framework AVFoundation -framework CryptoKit \
  "${SCRIPT_DIR}/PocketHUDiOS/AppMain.swift" \
  -o "${APP_DIR}/PocketHUDiOS"

chmod 755 "${APP_DIR}/PocketHUDiOS"
codesign --force --sign - "${APP_DIR}"

echo "[2/2] Packaging IPA archive (${OUT_IPA})..."
mkdir -p "$(dirname "${OUT_IPA}")"
OUT_ABS="$(cd "$(dirname "${OUT_IPA}")" && pwd)/$(basename "${OUT_IPA}")"
pushd "${WORK}" >/dev/null
zip -qr "${OUT_ABS}" Payload
popd >/dev/null

ls -lh "${OUT_ABS}"
