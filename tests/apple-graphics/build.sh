#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
sdk="${1:-iphonesimulator}"
case "$sdk" in
    iphonesimulator) dest='generic/platform=iOS Simulator' ;;
    iphoneos) dest='generic/platform=iOS' ;;
    *) echo 'Expected iphonesimulator or iphoneos' >&2; exit 2 ;;
esac
xcodegen generate
xcodebuild -project FrameLab.xcodeproj -scheme FrameLab -configuration Release \
    -sdk "$sdk" -destination "$dest" -derivedDataPath "$PWD/build" \
    ARCHS=arm64 CODE_SIGNING_ALLOWED=NO build
