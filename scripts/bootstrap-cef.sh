#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
VENDOR_DIR="$ROOT_DIR/Vendor/CEF"
DOWNLOAD_DIR="$VENDOR_DIR/downloads"
INDEX_FILE="$VENDOR_DIR/index.json"
INDEX_URL="https://cef-builds.spotifycdn.com/index.json"
PLATFORM="${CEF_PLATFORM:-macosarm64}"
CHANNEL="${CEF_CHANNEL:-stable}"
BUILD_TYPE="${CEF_BUILD_TYPE:-standard}"

require_tool() {
  if ! command -v "$1" >/dev/null 2>&1; then
    echo "Missing required tool: $1" >&2
    exit 1
  fi
}

# --- Local source-built mode ---------------------------------------------
# CEF_BUILD_TYPE=local skips the spotifycdn download and links Vendor/CEF/current
# directly at a binary_distrib produced by `scripts/build-cef-codecs.sh`.
#
# Default lookup path:
#   ~/chromium_git/chromium/src/cef/binary_distrib/cef_binary_*_macosarm64_minimal
# Override with: CEF_LOCAL_DISTRIB=/path/to/cef_binary_..._minimal
if [[ "$BUILD_TYPE" == "local" ]]; then
  if [[ -n "${CEF_LOCAL_DISTRIB:-}" ]]; then
    DISTRIB_DIR="$CEF_LOCAL_DISTRIB"
  else
    BUILD_ROOT="${CEF_BUILD_ROOT:-$HOME/chromium_git}"
    DISTRIB_PARENT="$BUILD_ROOT/chromium/src/cef/binary_distrib"
    # Pick the most recently modified matching distrib (newest build wins).
    DISTRIB_DIR="$(ls -dt "$DISTRIB_PARENT"/cef_binary_*_${PLATFORM}_minimal 2>/dev/null | head -n 1 || true)"
  fi

  if [[ -z "${DISTRIB_DIR:-}" || ! -d "$DISTRIB_DIR" ]]; then
    echo "CEF local distribution not found." >&2
    echo "  Looked for: ${CEF_LOCAL_DISTRIB:-$BUILD_ROOT/chromium/src/cef/binary_distrib/cef_binary_*_${PLATFORM}_minimal}" >&2
    echo "  Run scripts/build-cef-codecs.sh first, or set CEF_LOCAL_DISTRIB." >&2
    exit 1
  fi

  EXTRACTED_ROOT="$(basename "$DISTRIB_DIR")"
  # Mirror the same structure the CDN path uses: Vendor/CEF/<distrib-name> + Vendor/CEF/current symlink.
  if [[ -e "$VENDOR_DIR/$EXTRACTED_ROOT" && ! -L "$VENDOR_DIR/$EXTRACTED_ROOT" ]]; then
    rm -rf "$VENDOR_DIR/$EXTRACTED_ROOT"
  fi
  ln -sfn "$DISTRIB_DIR" "$VENDOR_DIR/$EXTRACTED_ROOT"
  if [[ -e "$VENDOR_DIR/current" && ! -L "$VENDOR_DIR/current" ]]; then
    rm -rf "$VENDOR_DIR/current"
  fi
  ln -sfn "$EXTRACTED_ROOT" "$VENDOR_DIR/current"

  cat > "$VENDOR_DIR/VERSION" <<VERSION
file=(local source build)
sha1=(local)
platform=$PLATFORM
channel=local
type=local
root=$EXTRACTED_ROOT
distrib=$DISTRIB_DIR
VERSION

  echo "CEF local distribution wired up:"
  echo "  source:  $DISTRIB_DIR"
  echo "  current: $VENDOR_DIR/current"
  exit 0
fi

require_tool curl
require_tool jq
require_tool shasum
require_tool tar

mkdir -p "$DOWNLOAD_DIR"

curl -fsSL "$INDEX_URL" -o "$INDEX_FILE"

BUILD_INFO="$(
  jq -c --arg platform "$PLATFORM" --arg channel "$CHANNEL" --arg type "$BUILD_TYPE" '
    [
      .[$platform].versions[]
      | select(.channel == $channel)
      | . as $version
      | .files[]
      | select(.type == $type)
      | {
          name,
          sha1,
          chromium_version: $version.chromium_version,
          cef_version: $version.cef_version
        }
    ]
    | sort_by([
        (.chromium_version | split(".") | map(tonumber)),
        (.cef_version | split("+")[0] | split(".") | map(tonumber)),
        .name
      ])
    | last // empty
  ' "$INDEX_FILE"
)"

if [[ -n "$BUILD_INFO" ]]; then
  FILE_NAME="$(jq -r '.name // empty' <<<"$BUILD_INFO")"
  SHA1="$(jq -r '.sha1 // empty' <<<"$BUILD_INFO")"
else
  FILE_NAME=""
  SHA1=""
fi

if [[ -z "$FILE_NAME" || "$FILE_NAME" == "null" || -z "$SHA1" || "$SHA1" == "null" ]]; then
  echo "Could not resolve a CEF build for platform=$PLATFORM channel=$CHANNEL type=$BUILD_TYPE" >&2
  exit 1
fi

ARCHIVE="$DOWNLOAD_DIR/$FILE_NAME"
URL="https://cef-builds.spotifycdn.com/$FILE_NAME"

echo "CEF build: $FILE_NAME"
echo "CEF sha1:  $SHA1"
echo "CEF url:   $URL"

if [[ "${CEF_DRY_RUN:-0}" == "1" ]]; then
  exit 0
fi

if [[ ! -f "$ARCHIVE" ]]; then
  curl -fL "$URL" -o "$ARCHIVE"
fi

ACTUAL_SHA1="$(shasum -a 1 "$ARCHIVE" | awk '{print $1}')"
if [[ "$ACTUAL_SHA1" != "$SHA1" ]]; then
  echo "CEF archive checksum mismatch" >&2
  echo "expected: $SHA1" >&2
  echo "actual:   $ACTUAL_SHA1" >&2
  exit 1
fi

EXTRACTED_ROOT="$(tar -tjf "$ARCHIVE" | head -n 1 | cut -d / -f 1)"
rm -rf "$VENDOR_DIR/$EXTRACTED_ROOT"
tar -xjf "$ARCHIVE" -C "$VENDOR_DIR"
if [[ -e "$VENDOR_DIR/current" && ! -L "$VENDOR_DIR/current" ]]; then
  rm -rf "$VENDOR_DIR/current"
fi
ln -sfn "$EXTRACTED_ROOT" "$VENDOR_DIR/current"

cat > "$VENDOR_DIR/VERSION" <<VERSION
file=$FILE_NAME
sha1=$SHA1
platform=$PLATFORM
channel=$CHANNEL
type=$BUILD_TYPE
root=$EXTRACTED_ROOT
VERSION

echo "$VENDOR_DIR/current"
