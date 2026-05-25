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

require_tool curl
require_tool jq
require_tool shasum
require_tool tar

mkdir -p "$DOWNLOAD_DIR"

curl -fsSL "$INDEX_URL" -o "$INDEX_FILE"

FILE_NAME="$(
  jq -r --arg platform "$PLATFORM" --arg channel "$CHANNEL" --arg type "$BUILD_TYPE" '
    first(
      .[$platform].versions[]
      | select(.channel == $channel)
      | .files[]
      | select(.type == $type)
      | .name
    )
  ' "$INDEX_FILE"
)"

SHA1="$(
  jq -r --arg platform "$PLATFORM" --arg channel "$CHANNEL" --arg type "$BUILD_TYPE" --arg name "$FILE_NAME" '
    first(
      .[$platform].versions[]
      | select(.channel == $channel)
      | .files[]
      | select(.type == $type and .name == $name)
      | .sha1
    )
  ' "$INDEX_FILE"
)"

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
