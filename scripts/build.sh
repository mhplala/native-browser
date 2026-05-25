#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
APP_DIR="$ROOT_DIR/Build/NativeBrowser.app"
CONTENTS_DIR="$APP_DIR/Contents"
MACOS_DIR="$CONTENTS_DIR/MacOS"
RESOURCES_DIR="$CONTENTS_DIR/Resources"
SWIFT_TARGET="$(uname -m)-apple-macosx15.0"

export MACOSX_DEPLOYMENT_TARGET=15.0

rm -rf "$APP_DIR"
mkdir -p "$MACOS_DIR" "$RESOURCES_DIR"

cp "$ROOT_DIR/Resources/Info.plist" "$CONTENTS_DIR/Info.plist"
printf "APPL????" > "$CONTENTS_DIR/PkgInfo"

swiftc \
  -swift-version 6 \
  -target "$SWIFT_TARGET" \
  -framework AppKit \
  "$ROOT_DIR/Sources/NativeBrowser/Core/"*.swift \
  "$ROOT_DIR/Sources/NativeBrowser/Chromium/BrowserHosting.swift" \
  "$ROOT_DIR/Sources/NativeBrowser/Chromium/EmptyBrowserHost.swift" \
  "$ROOT_DIR/Sources/NativeBrowser/UI/"*.swift \
  "$ROOT_DIR/Sources/NativeBrowser/App/"*.swift \
  -o "$MACOS_DIR/NativeBrowser"

echo "$APP_DIR"
