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

# Provisioning profile handling. If `embedded.provisionprofile` exists at
# the project root, we're in "Touch ID mode": embed the profile, sign with
# the Apple Development cert it authorizes, and inject the
# keychain-access-groups entitlement so WebAuthn's platform authenticator
# (Touch ID + iCloud Passkeys) becomes available. Otherwise sign with our
# Developer ID Application cert (distribution-ready, no Touch ID — AMFI
# rejects keychain-access-groups without a matching profile).
#
# Regenerate the profile via the NativeBrowser.xcodeproj Xcode shell:
# open it, Cmd+B once, then copy from
#   ~/Library/Developer/Xcode/UserData/Provisioning Profiles/<uuid>.provisionprofile
# to ./embedded.provisionprofile.
PROFILE_SRC="$ROOT_DIR/embedded.provisionprofile"
if [[ -f "$PROFILE_SRC" ]]; then
  EMBED_PROFILE=1
  # SHA-1 of the Apple Development cert under team UK68KKX58X (OU field).
  # Use SHA-1 instead of "Apple Development: Jinxin Wang (KZEMH6439V)"
  # because *three* certs in the keychain share that CN — the personal-
  # team / KZEMH6439V variants, and this UK68KKX58X one — and codesign's
  # substring match would otherwise pick whichever it finds first.
  CODESIGN_IDENTITY_DEFAULT="3B630D8E0B1E02CF3D675B712B97C287E9295066"
else
  EMBED_PROFILE=0
  CODESIGN_IDENTITY_DEFAULT="Developer ID Application: Stev Wang (UK68KKX58X)"
fi

# Signing identity. Defaults derived above based on whether a profile is
# present. Override with CODESIGN_IDENTITY=- for fast ad-hoc rebuilds (CI).
CODESIGN_IDENTITY="${CODESIGN_IDENTITY:-$CODESIGN_IDENTITY_DEFAULT}"

# Hardened runtime is required under any real identity for entitlements
# (JIT, library-validation override) to actually take effect. With it off,
# codesign accepts the entitlements file but the kernel ignores them at
# exec time. Skip it for ad-hoc — hardened runtime + ad-hoc has edge cases.
#
# Stored as a plain string (not a bash array) so we can use unquoted
# expansion at the codesign call sites. Bash 3.2 (still macOS's /bin/bash)
# errors out under `set -u` when expanding "${arr[@]}" on an empty array
# — so the old `CODESIGN_OPTS=()` path broke `CODESIGN_IDENTITY=- ./build.sh`
# at the first codesign line. Single-token values (`--options runtime`)
# split safely under unquoted expansion; if we ever need flags with spaces
# *inside* a single token we'll switch to the `${arr[@]+"${arr[@]}"}` form.
CODESIGN_OPTS=""
if [[ "$CODESIGN_IDENTITY" != "-" ]]; then
  CODESIGN_OPTS="--options runtime"
fi

# Timestamp policy. Apple's notarization service rejects any signature
# without a secure (RFC 3161) timestamp from Apple's TSA. For dev builds
# the TSA round-trip is ~1s × ~10 codesign calls = noticeable latency, so
# default off for ad-hoc and on for real identities. Override either way
# with TIMESTAMP=none / TIMESTAMP=secure.
if [[ "${TIMESTAMP:-}" == "none" ]]; then
  CODESIGN_TS="--timestamp=none"
elif [[ "${TIMESTAMP:-}" == "secure" ]]; then
  CODESIGN_TS="--timestamp"
elif [[ "$CODESIGN_IDENTITY" == "-" ]]; then
  CODESIGN_TS="--timestamp=none"   # ad-hoc never gets a TSA reply anyway
else
  CODESIGN_TS="--timestamp"        # notarization-ready by default
fi

rm -rf "$APP_DIR"
mkdir -p "$MACOS_DIR" "$RESOURCES_DIR" "$FRAMEWORKS_DIR"

cp "$ROOT_DIR/Resources/Info.plist" "$CONTENTS_DIR/Info.plist"
cp "$ROOT_DIR/Resources/newtab.html" "$RESOURCES_DIR/newtab.html"
cp "$ROOT_DIR/Resources/newtab.css"  "$RESOURCES_DIR/newtab.css"
# App icon — referenced from Info.plist by CFBundleIconFile=AppIcon.
# LaunchServices indexes the icon on first registration; if it doesn't
# show up after a rebuild, `touch $APP_DIR` or relog to refresh the cache.
cp "$ROOT_DIR/Resources/AppIcon.icns" "$RESOURCES_DIR/AppIcon.icns"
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
    codesign --force --sign "$CODESIGN_IDENTITY" $CODESIGN_OPTS \
      $CODESIGN_TS \
      "$lib"
  done
  codesign --force --sign "$CODESIGN_IDENTITY" $CODESIGN_OPTS \
    $CODESIGN_TS \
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
  codesign --force --sign "$CODESIGN_IDENTITY" $CODESIGN_OPTS \
    --entitlements "$ROOT_DIR/Resources/Helper.entitlements" \
    $CODESIGN_TS \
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
    codesign --force --sign "$CODESIGN_IDENTITY" $CODESIGN_OPTS \
      --entitlements "$ROOT_DIR/Resources/Helper.entitlements" \
      $CODESIGN_TS \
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
    "$ROOT_DIR/Sources/NativeBrowser/AI/"*.swift \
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
    "$ROOT_DIR/Sources/NativeBrowser/AI/"*.swift \
    "$ROOT_DIR/Sources/NativeBrowser/Chromium/BrowserHosting.swift" \
    "$ROOT_DIR/Sources/NativeBrowser/Chromium/EmptyBrowserHost.swift" \
    "$ROOT_DIR/Sources/NativeBrowser/UI/"*.swift \
    "$ROOT_DIR/Sources/NativeBrowser/App/"*.swift \
    -o "$MACOS_DIR/NativeBrowser"
fi

# Embed the provisioning profile + inject keychain-access-groups when in
# Touch ID mode. AMFI gates `keychain-access-groups` as a restricted
# entitlement, so the binary's signed entitlements MUST be backed by an
# embedded profile that declares the same groups (or a covering wildcard).
# Our profile carries `UK68KKX58X.*`, which covers the .webauthn group
# Chromium's TouchIdAuthenticator looks for.
APP_ENTITLEMENTS_BUILD="$ROOT_DIR/Build/App.entitlements"
mkdir -p "$ROOT_DIR/Build"
cp "$ROOT_DIR/Resources/App.entitlements" "$APP_ENTITLEMENTS_BUILD"
if [[ "$EMBED_PROFILE" == "1" ]]; then
  cp "$PROFILE_SRC" "$CONTENTS_DIR/embedded.provisionprofile"
  # Chromium 148 hardcodes TWO keychain access groups for WebAuthn — CEF
  # doesn't expose either as configurable, so any embedder app has to
  # match the literal suffixes verbatim:
  #
  #   `org.chromium.Chromium.webauthn`      → discoverable credentials
  #                                           (resident keys); the basic
  #                                           passkey storage slot.
  #                                           touch_id_context.mm:89 logs
  #                                           "entitlement missing or
  #                                           incorrect" if absent.
  #   `org.chromium.Chromium.webauthn-uvk`  → user-verifying keys —
  #                                           passkeys *bound* to Touch ID
  #                                           biometric verification.
  #                                           WITHOUT this one declared
  #                                           Touch ID is silently
  #                                           filtered out of the picker
  #                                           (no log message, the user
  #                                           just sees only USB + QR
  #                                           options on webauthn.io).
  #
  # Both must be prefixed with our team ID; AMFI ignores any group whose
  # prefix doesn't match the signing team.
  /usr/libexec/PlistBuddy \
    -c "Add :keychain-access-groups array" \
    -c "Add :keychain-access-groups:0 string UK68KKX58X.org.chromium.Chromium.webauthn" \
    -c "Add :keychain-access-groups:1 string UK68KKX58X.org.chromium.Chromium.webauthn-uvk" \
    "$APP_ENTITLEMENTS_BUILD" >/dev/null
fi

# Sign the main bundle. Identity + opts selected at the top of this file
# based on whether a provisioning profile is present.
#
# Why we sign at all:
#   1. LaunchServices keys default-browser registration on bundle ID +
#      code-signing identifier. Unsigned → identifier drifts → "Default
#      browser" settings silently dropped. --identifier pins it.
#   2. NSWorkspace.setDefaultApplication(...) is rejected by macOS for
#      completely unsigned apps on recent releases.
#   3. Keychain entries (passwords, OSCrypt cookie keys) are bound to a
#      stable code-signing identifier — without one, Chromium re-prompts
#      every rebuild.
#   4. WebAuthn platform authenticator (Touch ID + iCloud Passkeys) only
#      works under a real Apple-issued signing identity + matching
#      provisioning profile. Ad-hoc or Developer ID without profile →
#      Chromium reports "no platform authenticator" and the Touch ID
#      prompt never fires.
# Helpers got the same identity in the --with-cef block above.
#
# Entitlements (Build/App.entitlements — generated from Resources/App.entitlements):
#   * JIT / unsigned-executable-memory / disable-library-validation —
#     same reasoning as the helpers (browser process touches these too).
#   * network.client — outbound HTTP(S).
#   * keychain-access-groups — injected only when in Touch ID mode (see
#     above); requires a backing provisioning profile or AMFI rejects.
# NSFaceIDUsageDescription is in Info.plist (required for Touch ID prompt).
codesign --force --sign "$CODESIGN_IDENTITY" $CODESIGN_OPTS \
  --entitlements "$APP_ENTITLEMENTS_BUILD" \
  --identifier dev.steve.nativebrowser \
  $CODESIGN_TS \
  "$APP_DIR"

if [[ "$EMBED_PROFILE" == "1" ]]; then
  echo "$APP_DIR (Touch ID mode — provisioning profile embedded)"
else
  echo "$APP_DIR"
fi
