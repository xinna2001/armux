#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
work="$(mktemp -d)"
trap 'rm -r "$work"' EXIT
cc -Wall -Wextra -Werror -std=c11 tests/eye/dictation.c -o "$work/press"
"$work/press"
if [[ "$(uname -s)" != Darwin ]]; then exit 0; fi
ios=corp-voice/ios/PocketHUDVoiceiOS
plutil -lint "$ios/Info.plist"
swiftc -frontend -parse -target arm64-apple-ios16.0 "$ios/"*.swift
swiftc -O -target "$(uname -m)-apple-macos13.0" "$ios"/Eye*.swift "$ios/HoldDictation.swift" tests/eye/main.swift -o "$work/media"
"$work/media"
if sdk="$(xcrun --sdk iphoneos --show-sdk-path 2>/dev/null)"; then
    xcrun --sdk iphoneos swiftc -typecheck -target arm64-apple-ios16.0 -sdk "$sdk" -parse-as-library \
        -import-objc-header "$ios/ObjCExceptionCatcher.h" "$ios/"*.swift
else
    echo 'SKIP iPhoneOS typecheck (SDK unavailable)'
fi
