#!/usr/bin/env bash
# ─────────────────────────────────────────────────────────────────────────
#  release.sh — Build a notarized, stapled, distributable DMG of NativeBrowser
# ─────────────────────────────────────────────────────────────────────────
#
# Flow:
#   1. Bump version in Resources/Info.plist (patch by default)
#   2. Stash embedded.provisionprofile if present (release uses Developer ID,
#      not the dev-only Apple Development cert keyed to a single Mac's UDID)
#   3. Clean build with the long-lived Developer ID cert + secure TSA timestamps
#   4. Zip the .app and submit to Apple's notary service via xcrun notarytool
#      (uses the `siku` keychain profile by default — see CLAUDE.md for the
#      `xcrun notarytool store-credentials` one-time setup)
#   5. Staple the returned ticket directly onto the .app (offline-safe)
#   6. Wrap the stapled .app + an /Applications symlink into a UDZO DMG
#   7. Print path, size, and SHA-256
#
# Trap restores embedded.provisionprofile on any exit path, including
# Ctrl-C and unhandled errors.
#
# Usage examples:
#   ./scripts/release.sh                       # bump patch, full pipeline
#   ./scripts/release.sh --minor               # 0.1.5 → 0.2.0
#   ./scripts/release.sh --version 1.0.0       # set explicitly
#   ./scripts/release.sh --no-bump             # keep current version
#   ./scripts/release.sh --skip-notarize       # local build only (Gatekeeper
#                                              # will warn the friend; needs
#                                              # right-click → Open)
#   CODESIGN_IDENTITY=- ./scripts/release.sh   # ad-hoc, dev only

set -euo pipefail

# ─── arg parsing ─────────────────────────────────────────────────────────
BUMP="patch"
EXPLICIT_VERSION=""
SKIP_NOTARIZE=0
KEYCHAIN_PROFILE="siku"

usage() {
  sed -n '2,30p' "$0"
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --patch)             BUMP="patch"; shift ;;
    --minor)             BUMP="minor"; shift ;;
    --major)             BUMP="major"; shift ;;
    --version)           EXPLICIT_VERSION="$2"; BUMP=""; shift 2 ;;
    --no-bump)           BUMP=""; shift ;;
    --skip-notarize)     SKIP_NOTARIZE=1; shift ;;
    --keychain-profile)  KEYCHAIN_PROFILE="$2"; shift 2 ;;
    --help|-h)           usage; exit 0 ;;
    *)                   echo "Unknown arg: $1" >&2; usage; exit 1 ;;
  esac
done

# ─── paths + config ──────────────────────────────────────────────────────
ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
INFO_PLIST="$ROOT_DIR/Resources/Info.plist"
APP_DIR="$ROOT_DIR/Build/NativeBrowser.app"
BUILD_DIR="$ROOT_DIR/Build"
PROFILE="$ROOT_DIR/embedded.provisionprofile"
PROFILE_BACKUP="$ROOT_DIR/embedded.provisionprofile.release-backup"

# Default release signing identity. Pinned to SHA-1 because there are TWO
# Developer ID Application certs in the keychain with identical Common
# Names — codesign's substring match would otherwise pick whichever it
# saw first, sometimes the short-lived renewal cert, sometimes the
# long-lived one. SHA-1 disambiguates.
# Override with: CODESIGN_IDENTITY=... ./scripts/release.sh
export CODESIGN_IDENTITY="${CODESIGN_IDENTITY:-9E96E6F329CAC93BD47EBD01100ABD51C32A4D1B}"

command -v xcrun >/dev/null    || { echo "❌ xcrun not in PATH"; exit 1; }
command -v hdiutil >/dev/null  || { echo "❌ hdiutil not in PATH"; exit 1; }
[[ -f "$INFO_PLIST" ]]         || { echo "❌ Info.plist missing: $INFO_PLIST"; exit 1; }

# ─── restore-profile trap ────────────────────────────────────────────────
# Set early so any later failure still puts the profile back. A prior run
# may have been killed before its own restore — pick up the leftover too.
restore_profile() {
  if [[ -f "$PROFILE_BACKUP" && ! -f "$PROFILE" ]]; then
    mv "$PROFILE_BACKUP" "$PROFILE"
    echo "↩ restored embedded.provisionprofile"
  fi
}
trap restore_profile EXIT
# If a previous run died mid-way, the backup is still here. Restore now so
# we start from a known state, then stash again below.
if [[ -f "$PROFILE_BACKUP" && ! -f "$PROFILE" ]]; then
  echo "(found leftover profile backup from prior run — restoring it first)"
  mv "$PROFILE_BACKUP" "$PROFILE"
fi

# ─── version bump ────────────────────────────────────────────────────────
CURRENT_VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$INFO_PLIST")"
echo "Current version: $CURRENT_VERSION"

bump_version() {
  local v="$1" mode="$2"
  local major minor patch
  IFS=. read -r major minor patch <<<"$v"
  : "${major:=0}" "${minor:=0}" "${patch:=0}"
  case "$mode" in
    patch) patch=$((patch + 1)) ;;
    minor) minor=$((minor + 1)); patch=0 ;;
    major) major=$((major + 1)); minor=0; patch=0 ;;
    *)     echo "Unknown bump mode: $mode" >&2; return 1 ;;
  esac
  echo "$major.$minor.$patch"
}

if [[ -n "$EXPLICIT_VERSION" ]]; then
  NEW_VERSION="$EXPLICIT_VERSION"
elif [[ -z "$BUMP" ]]; then
  NEW_VERSION="$CURRENT_VERSION"
else
  NEW_VERSION="$(bump_version "$CURRENT_VERSION" "$BUMP")"
fi

if [[ "$NEW_VERSION" != "$CURRENT_VERSION" ]]; then
  echo "Bumping version: $CURRENT_VERSION → $NEW_VERSION"
  /usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString $NEW_VERSION" "$INFO_PLIST"
  # Keep CFBundleVersion in sync. Apple's docs treat this as a monotonic
  # build counter, but for human-facing releases keeping it == short
  # version is fine and avoids the bookkeeping.
  /usr/libexec/PlistBuddy -c "Set :CFBundleVersion $NEW_VERSION"            "$INFO_PLIST"
else
  echo "Version unchanged: $NEW_VERSION"
fi

DMG_NAME="NativeBrowser-${NEW_VERSION}.dmg"
DMG_PATH="$BUILD_DIR/$DMG_NAME"

# ─── stash dev provisioning profile so build.sh picks Developer ID ───────
if [[ -f "$PROFILE" ]]; then
  echo "Stashing embedded.provisionprofile (Apple Development is dev-only — release uses Developer ID)…"
  mv "$PROFILE" "$PROFILE_BACKUP"
fi

# ─── clean build ─────────────────────────────────────────────────────────
echo "Cleaning previous build artifacts…"
rm -rf "$APP_DIR" "$BUILD_DIR/cef-bridge" "$BUILD_DIR/cef-wrapper"
rm -f  "$BUILD_DIR"/NativeBrowser-*.dmg

echo "Building NativeBrowser ${NEW_VERSION} (this hits Apple's TSA per signature — ~30-60s overhead)…"
"$ROOT_DIR/scripts/build.sh" --with-cef

codesign --verify --deep --strict "$APP_DIR"
echo "✅ codesign --verify --deep --strict passed"

# ─── notarization (skippable for fast iteration) ─────────────────────────
if [[ "$SKIP_NOTARIZE" == "1" ]]; then
  echo "Skipping notarization (--skip-notarize). Friend will hit Gatekeeper warning."
  STAGING="$(mktemp -d -t nb-dmg.XXXXXX)"
  cp -R "$APP_DIR" "$STAGING/"
  ln -s /Applications "$STAGING/Applications"
  hdiutil create -volname "NativeBrowser" -srcfolder "$STAGING" \
    -ov -format UDZO "$DMG_PATH" >/dev/null
  rm -rf "$STAGING"
else
  # ditto is the canonical macOS app zipper — preserves symlinks, xattrs,
  # bundle structure, and is what Apple's docs use for notarytool uploads.
  ZIP_PATH="$(mktemp -t NativeBrowser-XXXXXX).zip"
  echo "Zipping .app for notarization upload…"
  /usr/bin/ditto -c -k --keepParent "$APP_DIR" "$ZIP_PATH"

  echo "Submitting to Apple notary service (keychain-profile=$KEYCHAIN_PROFILE)…"
  echo "  Typical processing time: 2-8 minutes."
  SUBMIT_LOG="$(mktemp)"
  # --wait blocks until processing is complete; pipe through tee so the
  # "Current status: In Progress..." dots appear live.
  xcrun notarytool submit "$ZIP_PATH" \
        --keychain-profile "$KEYCHAIN_PROFILE" \
        --wait | tee "$SUBMIT_LOG"
  rm -f "$ZIP_PATH"

  STATUS="$(awk '/^[[:space:]]*status:/ {s=$2} END{print s}' "$SUBMIT_LOG")"
  SUBMISSION_ID="$(awk '/^[[:space:]]*id:/ {if(!id) id=$2} END{print id}' "$SUBMIT_LOG")"
  rm -f "$SUBMIT_LOG"

  if [[ "$STATUS" != "Accepted" ]]; then
    echo "❌ Notarization status=$STATUS (id=$SUBMISSION_ID)"
    echo "   Fetch error details with:"
    echo "     xcrun notarytool log $SUBMISSION_ID --keychain-profile $KEYCHAIN_PROFILE"
    exit 1
  fi
  echo "✅ Notarization Accepted (id=$SUBMISSION_ID)"

  echo "Stapling ticket to .app (so Gatekeeper validates offline)…"
  xcrun stapler staple "$APP_DIR"
  xcrun stapler validate "$APP_DIR"

  echo "Wrapping stapled .app into final DMG…"
  STAGING="$(mktemp -d -t nb-dmg.XXXXXX)"
  cp -R "$APP_DIR" "$STAGING/"
  ln -s /Applications "$STAGING/Applications"
  hdiutil create -volname "NativeBrowser" -srcfolder "$STAGING" \
    -ov -format UDZO "$DMG_PATH" >/dev/null
  rm -rf "$STAGING"

  # Final sanity check: mount the DMG, ask Gatekeeper about the .app inside.
  MOUNT_OUT="$(hdiutil attach "$DMG_PATH" -nobrowse -noautoopen)"
  MOUNT_POINT="$(printf '%s' "$MOUNT_OUT" | awk -F'\t' '/Volumes/ {print $NF; exit}')"
  if [[ -n "$MOUNT_POINT" && -d "$MOUNT_POINT/NativeBrowser.app" ]]; then
    SPCTL_OUT="$(spctl --assess --type execute --verbose "$MOUNT_POINT/NativeBrowser.app" 2>&1 || true)"
    echo "$SPCTL_OUT" | head -3
    hdiutil detach "$MOUNT_POINT" -quiet || true
  fi
fi

# ─── summary ─────────────────────────────────────────────────────────────
SIZE="$(du -h "$DMG_PATH" | cut -f1)"
SHA="$(shasum -a 256 "$DMG_PATH" | awk '{print $1}')"

cat <<EOF

──────────────────────────────────────────────────────────────────────
✅ Release ready
   Version : $NEW_VERSION
   Path    : $DMG_PATH
   Size    : $SIZE
   SHA-256 : $SHA
──────────────────────────────────────────────────────────────────────

EOF
