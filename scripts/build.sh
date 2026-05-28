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

# Signing identity. Default to Stev Wang's Developer ID — the one that lets
# Touch ID / iCloud-Passkey platform authenticators actually work under
# WebAuthn. Ad-hoc signing makes Chromium probe the keychain, get a "not
# trusted" response, and fall back to "no platform authenticator available".
# Override with CODESIGN_IDENTITY=- for fast ad-hoc rebuilds (e.g. CI).
CODESIGN_IDENTITY="${CODESIGN_IDENTITY:-Developer ID Application: Stev Wang (UK68KKX58X)}"

# Hardened runtime is required under Developer ID for entitlements (JIT,
# library-validation override) to actually take effect. With hardened
# runtime off, codesign accepts the entitlements file but the kernel
# ignores it at exec time. Skip it for ad-hoc — hardened-runtime + ad-hoc
# has known edge cases around library validation.
CODESIGN_OPTS=()
if [[ "$CODESIGN_IDENTITY" != "-" ]]; then
  CODESIGN_OPTS+=(--options runtime)
fi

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
  # CEF ships the framework binary linker-signed only (no
  # _CodeSignature/CodeResources directory). When the outer app is signed
  # with Hardened Runtime + a real dev cert, codesign fails to seal the
  # bundle with: "code has no resources but signature indicates they must
  # be present". Re-sign the framework with our identity here so it gets
  # a proper resource manifest. The framework also bundles several nested
  # Mach-O dylibs in Libraries/ (libEGL, libGLESv2, libcef_sandbox,
  # libvk_swiftshader) — codesign of the framework bundle doesn't recurse
  # into them, so re-sign each one explicitly first. Without this, the
  # helpers' disable-library-validation entitlement still lets them load
  # at runtime, but `codesign --verify --deep` reports the framework as
  # unsealed.
  CEF_FRAMEWORK_IN_BUNDLE="$FRAMEWORKS_DIR/Chromium Embedded Framework.framework"
  for lib in "$CEF_FRAMEWORK_IN_BUNDLE/Libraries/"*.dylib; do
    codesign --force --sign "$CODESIGN_IDENTITY" "${CODESIGN_OPTS[@]}" \
      --timestamp=none \
      "$lib"
  done
  codesign --force --sign "$CODESIGN_IDENTITY" "${CODESIGN_OPTS[@]}" \
    --timestamp=none \
    "$CEF_FRAMEWORK_IN_BUNDLE"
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
  # and dlopen the embedded Chromium framework. Developer ID + hardened
  # runtime is required for the entitlements to actually apply (kernel
  # ignores them otherwise).
  codesign --force --sign "$CODESIGN_IDENTITY" "${CODESIGN_OPTS[@]}" \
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
    codesign --force --sign "$CODESIGN_IDENTITY" "${CODESIGN_OPTS[@]}" \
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
    -framework CoreLocation \
    -F"$FRAMEWORKS_DIR" \
    -Xlinker -rpath \
    -Xlinker @executable_path/../Frameworks \
    -Xlinker -lc++ \
    -import-objc-header "$ROOT_DIR/Sources/NativeBrowser/Chromium/CEFBridge.h" \
    "$ROOT_DIR/Sources/NativeBrowser/Core/"*.swift \
    "$ROOT_DIR/Sources/NativeBrowser/History/"*.swift \
    "$ROOT_DIR/Sources/NativeBrowser/Bookmarks/"*.swift \
    "$ROOT_DIR/Sources/NativeBrowser/ReadLater/"*.swift \
    "$ROOT_DIR/Sources/NativeBrowser/Weather/"*.swift \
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
    -framework CoreLocation \
    "$ROOT_DIR/Sources/NativeBrowser/Core/"*.swift \
    "$ROOT_DIR/Sources/NativeBrowser/History/"*.swift \
    "$ROOT_DIR/Sources/NativeBrowser/Bookmarks/"*.swift \
    "$ROOT_DIR/Sources/NativeBrowser/ReadLater/"*.swift \
    "$ROOT_DIR/Sources/NativeBrowser/Weather/"*.swift \
    "$ROOT_DIR/Sources/NativeBrowser/Chromium/BrowserHosting.swift" \
    "$ROOT_DIR/Sources/NativeBrowser/Chromium/EmptyBrowserHost.swift" \
    "$ROOT_DIR/Sources/NativeBrowser/UI/"*.swift \
    "$ROOT_DIR/Sources/NativeBrowser/App/"*.swift \
    -o "$MACOS_DIR/NativeBrowser"
fi

# Sign the main bundle with a real Apple Development cert (team
# KZEMH6439V — Jinxin Wang's dev identity in keychain). Reasons:
#   1. LaunchServices keys default-browser registration on bundle ID +
#      code-signing identifier. Without any signature, the identifier
#      can shift between rebuilds and "Default browser" settings get
#      silently dropped. Pinning --identifier locks it to our bundle ID.
#   2. NSWorkspace.setDefaultApplication(...) is rejected by macOS for
#      completely unsigned apps on recent releases.
#   3. Keychain entries (passwords, OSCrypt cookie keys) are bound to a
#      stable code-signing identifier. Without one, Chromium would prompt
#      for keychain access on every rebuild.
#   4. WeatherKit (used by the newtab weather chip) refuses to serve any
#      app signed ad-hoc — it validates that the entitlement was issued
#      under a real Apple Developer team. Hence switching from --sign -
#      to the dev cert. If the cert ever leaves the keychain (e.g. you
#      moved Macs) regenerate via Xcode → Settings → Accounts → Manage
#      Certificates or override SIGNING_IDENTITY in your environment.
# Helpers stay ad-hoc inside the --with-cef block; mixing identities is
# fine because the helpers are nested *apps* (not dylibs) and the kernel
# doesn't enforce team match across nested app bundles. The main app's
# disable-library-validation entitlement covers dlopen of the unsigned
# Chromium framework.
#
# Entitlements (App.entitlements):
#   * com.apple.developer.weatherkit — gates WeatherKit calls
#   * JIT / unsigned-executable-memory / disable-library-validation —
#     same reasoning as the helpers (Chromium's browser process touches
#     these paths too, just less often than the renderer).
#   * network.client — outbound HTTP(S), obviously.
# Touch ID for WebAuthn passkeys requires NSFaceIDUsageDescription in
# Info.plist; CoreLocation prompt requires NSLocationWhenInUseUsageDescription;
# both already in place.
#
# --options runtime turns on Hardened Runtime. Required by macOS for any
# entitlement that interacts with Apple's signed services (WeatherKit's
# entitlement is one of them — without hardened runtime the check fails
# even with the entitlement present). The JIT-related entitlements are
# specifically designed to relax hardened-runtime restrictions, so the
# combination is consistent.
# Variable may already be set inside the --with-cef block (for the CEF
# framework re-sign step). Re-resolve here so non-CEF builds also pick it up.
SIGNING_IDENTITY="${SIGNING_IDENTITY:-Apple Development: Jinxin Wang (KZEMH6439V)}"
codesign --force --sign "$SIGNING_IDENTITY" \
  --entitlements "$ROOT_DIR/Resources/App.entitlements" \
  --identifier dev.steve.nativebrowser \
  --options runtime \
  --timestamp=none \
  "$APP_DIR"

echo "$APP_DIR"
