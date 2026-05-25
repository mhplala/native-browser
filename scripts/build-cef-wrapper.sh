#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CEF_ROOT="$ROOT_DIR/Vendor/CEF/current"
BUILD_DIR="$ROOT_DIR/Build/cef-wrapper"
OBJ_DIR="$BUILD_DIR/objects"
LIB_PATH="$BUILD_DIR/libcef_dll_wrapper.a"

if [[ ! -d "$CEF_ROOT" ]]; then
  echo "CEF is missing. Run ./scripts/bootstrap-cef.sh first." >&2
  exit 1
fi

rm -rf "$BUILD_DIR"
mkdir -p "$OBJ_DIR"

OBJECTS=()

while IFS= read -r source; do
  object_hash="$(printf "%s" "$source" | shasum -a 1 | awk '{print $1}')"
  object="$OBJ_DIR/$object_hash.o"
  clang++ \
    -std=c++17 \
    -stdlib=libc++ \
    -DNDEBUG \
    -DWRAPPING_CEF_SHARED \
    -DUSING_CHROMIUM_INCLUDES=1 \
    -I"$CEF_ROOT" \
    -I"$CEF_ROOT/include" \
    -c "$source" \
    -o "$object"
  OBJECTS+=("$object")
done < <(find "$CEF_ROOT/libcef_dll" -name "*.cc" | sort)

libtool -static -o "$LIB_PATH" "${OBJECTS[@]}"
echo "$LIB_PATH"
