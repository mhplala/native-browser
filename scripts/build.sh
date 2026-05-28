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
cp "$ROOT_DIR/Resources/newtab.html" "$RESOURCES_DIR/newtab.html"
cp "$ROOT_DIR/Resources/newtab.css"  "$RESOURCES_DIR/newtab.css"
printf "APPL????" > "$CONTENTS_DIR/PkgInfo"

if [[ "$WITH_CEF" == "1" ]]; then
  CEF_ROOT="$ROOT_DIR/Vendor/CEF/current"
  CEF_FRAMEWORK="$CEF_ROOT/Release/Chromium Embedded Framework.framework"
  HELPER_APP="$FRAMEWORKS_DIR/NativeBrowser Helper.app"
  HELPER_CONTENTS="$HELPER_APP/Contents"
  HELPER_MACOS="$HELPER_CONTENTS/MacOS"
  CHROMIUM_HOST="$ROOT_DIR/Sources/NativeBrowser/Chromium/ChromiumBrowserHost.swift"
  CEF_BRIDGE_SRC="$ROOT_DIR/Sources/NativeBrowser/Chromium/CEFBridge.mm"
  CEF_CLIENT_SRC="$ROOT_DIR/Sources/NativeBrowser/Chromium/NativeBrowserClient.mm"
  CEF_BRIDGE_BUILD_DIR="$ROOT_DIR/Build/cef-bridge"
  CEF_BRIDGE_OBJ="$CEF_BRIDGE_BUILD_DIR/CEFBridge.o"
  CEF_CLIENT_OBJ="$CEF_BRIDGE_BUILD_DIR/NativeBrowserClient.o"

  if [[ ! -d "$CEF_FRAMEWORK" ]]; then
    echo "CEF framework not found at $CEF_FRAMEWORK" >&2
    exit 1
  fi

  if [[ ! -f "$CHROMIUM_HOST" ]]; then
    echo "CEF host source not found at $CHROMIUM_HOST. Task 6 adds this file." >&2
    exit 1
  fi

  if [[ ! -f "$CEF_BRIDGE_SRC" ]]; then
    echo "CEF bridge source not found at $CEF_BRIDGE_SRC. Task 6 adds this file." >&2
    exit 1
  fi

  CEF_WRAPPER="$("$ROOT_DIR/scripts/build-cef-wrapper.sh")"

  cp -R "$CEF_FRAMEWORK" "$FRAMEWORKS_DIR/"
  mkdir -p "$CEF_BRIDGE_BUILD_DIR"
  mkdir -p "$HELPER_MACOS"
  cp "$ROOT_DIR/Resources/HelperInfo.plist" "$HELPER_CONTENTS/Info.plist"
  printf "APPL????" > "$HELPER_CONTENTS/PkgInfo"

  clang++ \
    -std=c++20 \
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

  install_name_tool \
    -change \
    "@executable_path/../Frameworks/Chromium Embedded Framework.framework/Chromium Embedded Framework" \
    "@executable_path/../../../Chromium Embedded Framework.framework/Chromium Embedded Framework" \
    "$HELPER_MACOS/NativeBrowser Helper"

  # Sign the helper with JIT/library-validation entitlements so the macOS
  # kernel will let the renderer subprocess allocate V8 executable pages
  # and dlopen the unsigned Chromium framework.
  codesign --force --sign - \
    --entitlements "$ROOT_DIR/Resources/Helper.entitlements" \
    --timestamp=none \
    "$HELPER_APP"

  # CEF 148 on macOS requires four helper variants — Renderer, GPU, Plugin,
  # Alerts — distinguished by bundle name suffix. Without (Renderer), the
  # browser process fails to spawn the renderer subprocess with
  # TS_LAUNCH_FAILED / launch_result=1003 and pages load as ERR_ABORTED.
  # The helper executable is identical across variants; we just clone the
  # bundle with a different name + identifier per cefclient's layout.
  for VARIANT_SPEC in \
      "Renderer:renderer" \
      "GPU:gpu" \
      "Plugin:plugin" \
      "Alerts:alerts"; do
    VARIANT_NAME="${VARIANT_SPEC%%:*}"
    VARIANT_ID_SUFFIX="${VARIANT_SPEC##*:}"
    VARIANT_APP="$FRAMEWORKS_DIR/NativeBrowser Helper (${VARIANT_NAME}).app"
    VARIANT_CONTENTS="$VARIANT_APP/Contents"
    VARIANT_MACOS="$VARIANT_CONTENTS/MacOS"
    VARIANT_EXEC="NativeBrowser Helper (${VARIANT_NAME})"
    mkdir -p "$VARIANT_MACOS"
    # Clone the helper binary under the variant-specific name. Hardlinking
    # would also work, but a copy is simpler to sign independently.
    cp "$HELPER_MACOS/NativeBrowser Helper" "$VARIANT_MACOS/$VARIANT_EXEC"
    # Variant Info.plist: copy the template, then surgically rewrite the
    # three bundle-identity keys with PlistBuddy. Using PlistBuddy instead
    # of sed because the template + this rewrite live in different files
    # and would otherwise drift any time someone adds a key whose value
    # happens to be the literal string "NativeBrowser Helper".
    cp "$ROOT_DIR/Resources/HelperInfo.plist" "$VARIANT_CONTENTS/Info.plist"
    /usr/libexec/PlistBuddy \
      -c "Set :CFBundleDisplayName ${VARIANT_EXEC}" \
      -c "Set :CFBundleExecutable ${VARIANT_EXEC}" \
      -c "Set :CFBundleName ${VARIANT_EXEC}" \
      -c "Set :CFBundleIdentifier dev.steve.nativebrowser.helper.${VARIANT_ID_SUFFIX}" \
      "$VARIANT_CONTENTS/Info.plist"
    printf "APPL????" > "$VARIANT_CONTENTS/PkgInfo"
    codesign --force --sign - \
      --entitlements "$ROOT_DIR/Resources/Helper.entitlements" \
      --timestamp=none \
      "$VARIANT_APP"
  done

  clang++ \
    -x objective-c++ \
    -std=c++20 \
    -stdlib=libc++ \
    -fobjc-arc \
    -DNDEBUG \
    -DWRAPPING_CEF_SHARED \
    -Wno-undefined-var-template \
    -I"$CEF_ROOT" \
    -I"$CEF_ROOT/include" \
    -I"$ROOT_DIR/Sources/NativeBrowser/Chromium" \
    -c "$CEF_BRIDGE_SRC" \
    -o "$CEF_BRIDGE_OBJ"

  CEF_SCHEME_SRC="$ROOT_DIR/Sources/NativeBrowser/Chromium/AppSchemeHandler.mm"
  CEF_SCHEME_OBJ="$CEF_BRIDGE_BUILD_DIR/AppSchemeHandler.o"
  clang++ \
    -x objective-c++ \
    -std=c++20 \
    -stdlib=libc++ \
    -fobjc-arc \
    -DNDEBUG \
    -DWRAPPING_CEF_SHARED \
    -Wno-undefined-var-template \
    -I"$CEF_ROOT" \
    -I"$CEF_ROOT/include" \
    -I"$ROOT_DIR/Sources/NativeBrowser/Chromium" \
    -c "$CEF_SCHEME_SRC" \
    -o "$CEF_SCHEME_OBJ"

  clang++ \
    -x objective-c++ \
    -std=c++20 \
    -stdlib=libc++ \
    -fobjc-arc \
    -DNDEBUG \
    -DWRAPPING_CEF_SHARED \
    -Wno-undefined-var-template \
    -I"$CEF_ROOT" \
    -I"$CEF_ROOT/include" \
    -I"$ROOT_DIR/Sources/NativeBrowser/Chromium" \
    -c "$CEF_CLIENT_SRC" \
    -o "$CEF_CLIENT_OBJ"

  swiftc \
    -swift-version 6 \
    -target "$SWIFT_TARGET" \
    -D CEF_ENABLED \
    -framework AppKit \
    -framework Cocoa \
    -framework "Chromium Embedded Framework" \
    -F"$FRAMEWORKS_DIR" \
    -Xlinker -rpath \
    -Xlinker @executable_path/../Frameworks \
    -Xlinker -lc++ \
    -import-objc-header "$ROOT_DIR/Sources/NativeBrowser/Chromium/CEFBridge.h" \
    "$ROOT_DIR/Sources/NativeBrowser/Core/"*.swift \
    "$ROOT_DIR/Sources/NativeBrowser/History/"*.swift \
    "$ROOT_DIR/Sources/NativeBrowser/Bookmarks/"*.swift \
    "$ROOT_DIR/Sources/NativeBrowser/ReadLater/"*.swift \
    "$ROOT_DIR/Sources/NativeBrowser/Chromium/BrowserHosting.swift" \
    "$ROOT_DIR/Sources/NativeBrowser/Chromium/EmptyBrowserHost.swift" \
    "$ROOT_DIR/Sources/NativeBrowser/Chromium/BrowserContainerView.swift" \
    "$CHROMIUM_HOST" \
    "$ROOT_DIR/Sources/NativeBrowser/UI/"*.swift \
    "$ROOT_DIR/Sources/NativeBrowser/App/"*.swift \
    "$CEF_BRIDGE_OBJ" \
    "$CEF_CLIENT_OBJ" \
    "$CEF_SCHEME_OBJ" \
    "$CEF_WRAPPER" \
    -o "$MACOS_DIR/NativeBrowser"
else
  swiftc \
    -swift-version 6 \
    -target "$SWIFT_TARGET" \
    -framework AppKit \
    "$ROOT_DIR/Sources/NativeBrowser/Core/"*.swift \
    "$ROOT_DIR/Sources/NativeBrowser/History/"*.swift \
    "$ROOT_DIR/Sources/NativeBrowser/Bookmarks/"*.swift \
    "$ROOT_DIR/Sources/NativeBrowser/ReadLater/"*.swift \
    "$ROOT_DIR/Sources/NativeBrowser/Chromium/BrowserHosting.swift" \
    "$ROOT_DIR/Sources/NativeBrowser/Chromium/EmptyBrowserHost.swift" \
    "$ROOT_DIR/Sources/NativeBrowser/UI/"*.swift \
    "$ROOT_DIR/Sources/NativeBrowser/App/"*.swift \
    -o "$MACOS_DIR/NativeBrowser"
fi

echo "$APP_DIR"
