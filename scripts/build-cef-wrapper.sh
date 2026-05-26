#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CEF_ROOT="$ROOT_DIR/Vendor/CEF/current"
CEF_WRAPPER_SRC="$CEF_ROOT/libcef_dll"
BUILD_DIR="$ROOT_DIR/Build/cef-wrapper"
OBJ_DIR="$BUILD_DIR/objects"
LIB_PATH="$BUILD_DIR/libcef_dll_wrapper.a"

if [[ ! -d "$CEF_ROOT" ]]; then
  echo "CEF is missing. Run ./scripts/bootstrap-cef.sh first." >&2
  exit 1
fi

if [[ ! -d "$CEF_WRAPPER_SRC" ]]; then
  echo "CEF wrapper sources not found at $CEF_WRAPPER_SRC" >&2
  exit 1
fi

rm -rf "$BUILD_DIR"
mkdir -p "$OBJ_DIR"

OBJECTS=()

while IFS= read -r source; do
  object_hash="$(printf "%s" "$source" | shasum -a 1 | awk '{print $1}')"
  object="$OBJ_DIR/$object_hash.o"
  clang++ \
    -x objective-c++ \
    -std=c++20 \
    -stdlib=libc++ \
    -DNDEBUG \
    -DWRAPPING_CEF_SHARED \
    -Wno-undefined-var-template \
    -I"$CEF_ROOT" \
    -I"$CEF_ROOT/include" \
    -c "$source" \
    -o "$object"
  OBJECTS+=("$object")
done < <(find "$CEF_WRAPPER_SRC" \( -name "*.cc" -o -name "*.mm" \) | sort)

if [[ "${#OBJECTS[@]}" == "0" ]]; then
  echo "No CEF wrapper sources found in $CEF_WRAPPER_SRC" >&2
  exit 1
fi

libtool -static -o "$LIB_PATH" "${OBJECTS[@]}"
echo "$LIB_PATH"
