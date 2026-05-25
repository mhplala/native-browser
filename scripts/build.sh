#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
APP_DIR="$ROOT_DIR/Build/NativeBrowser.app"
CONTENTS_DIR="$APP_DIR/Contents"
MACOS_DIR="$CONTENTS_DIR/MacOS"
RESOURCES_DIR="$CONTENTS_DIR/Resources"
FRAMEWORKS_DIR="$CONTENTS_DIR/Frameworks"
SWIFT_TARGET="$(uname -m)-apple-macosx15.0"
WITH_CEF=0

if [[ "${1:-}" == "--with-cef" ]]; then
  WITH_CEF=1
fi

export MACOSX_DEPLOYMENT_TARGET=15.0

rm -rf "$APP_DIR"
mkdir -p "$MACOS_DIR" "$RESOURCES_DIR" "$FRAMEWORKS_DIR"

cp "$ROOT_DIR/Resources/Info.plist" "$CONTENTS_DIR/Info.plist"
printf "APPL????" > "$CONTENTS_DIR/PkgInfo"

if [[ "$WITH_CEF" == "1" ]]; then
  CEF_ROOT="$ROOT_DIR/Vendor/CEF/current"
  CEF_FRAMEWORK="$CEF_ROOT/Release/Chromium Embedded Framework.framework"
  HELPER_APP="$FRAMEWORKS_DIR/NativeBrowser Helper.app"
  HELPER_CONTENTS="$HELPER_APP/Contents"
  HELPER_MACOS="$HELPER_CONTENTS/MacOS"
  CHROMIUM_HOST="$ROOT_DIR/Sources/NativeBrowser/Chromium/ChromiumBrowserHost.swift"

  if [[ ! -d "$CEF_FRAMEWORK" ]]; then
    echo "CEF framework not found at $CEF_FRAMEWORK" >&2
    exit 1
  fi

  if [[ ! -f "$CHROMIUM_HOST" ]]; then
    echo "CEF host source not found at $CHROMIUM_HOST. Task 6 adds this file." >&2
    exit 1
  fi

  CEF_WRAPPER="$("$ROOT_DIR/scripts/build-cef-wrapper.sh")"

  cp -R "$CEF_FRAMEWORK" "$FRAMEWORKS_DIR/"
  mkdir -p "$HELPER_MACOS"
  cp "$ROOT_DIR/Resources/HelperInfo.plist" "$HELPER_CONTENTS/Info.plist"
  printf "APPL????" > "$HELPER_CONTENTS/PkgInfo"

  clang++ \
    -std=c++17 \
    -stdlib=libc++ \
    -ObjC++ \
    -I"$CEF_ROOT" \
    -I"$CEF_ROOT/include" \
    "$ROOT_DIR/Sources/NativeBrowser/Chromium/CEFHelperMain.mm" \
    "$CEF_WRAPPER" \
    -framework Cocoa \
    -framework "Chromium Embedded Framework" \
    -F"$FRAMEWORKS_DIR" \
    -Wl,-rpath,@executable_path/../../../ \
    -o "$HELPER_MACOS/NativeBrowser Helper"

  swiftc \
    -swift-version 6 \
    -target "$SWIFT_TARGET" \
    -framework AppKit \
    -import-objc-header "$ROOT_DIR/Sources/NativeBrowser/Chromium/CEFBridge.h" \
    "$ROOT_DIR/Sources/NativeBrowser/Core/"*.swift \
    "$ROOT_DIR/Sources/NativeBrowser/Chromium/BrowserHosting.swift" \
    "$CHROMIUM_HOST" \
    "$ROOT_DIR/Sources/NativeBrowser/UI/"*.swift \
    "$ROOT_DIR/Sources/NativeBrowser/App/"*.swift \
    -o "$MACOS_DIR/NativeBrowser"
else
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
fi

echo "$APP_DIR"
