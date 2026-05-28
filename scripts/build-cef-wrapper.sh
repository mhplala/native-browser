#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CEF_ROOT="$ROOT_DIR/Vendor/CEF/current"
CEF_WRAPPER_SRC="$CEF_ROOT/libcef_dll"

# Final artifact location (build.sh consumers expect the .a here).
BUILD_DIR="$ROOT_DIR/Build/cef-wrapper"
LIB_PATH="$BUILD_DIR/libcef_dll_wrapper.a"

# Compile objects under a private mktemp staging dir, not inside
# Build/cef-wrapper/objects/. The in-tree location occasionally drops
# clang's transient .o.tmp files between create and rename:
#   Rename failed: …<hash>-<rand>.o.tmp -> …<hash>.o: No such file or directory
# Reproduced consistently across clean builds — root cause is something
# (Spotlight's mdworker, an Endpoint Security extension, or a Time Machine
# scan) opening/quarantining the .tmp inside Build/. Side benefits of
# moving out of the tree:
#   1. Concurrent invocations of this script no longer trample each other
#      via the shared `rm -rf "$BUILD_DIR"` (mktemp gives each run its own
#      isolated dir).
#   2. The 200+ MB of objects don't bloat Spotlight indexes / Time Machine
#      backups under ~/Dev.
# Final libcef_dll_wrapper.a is still copied back to $BUILD_DIR so build.sh
# consumers see the same path.
STAGING_DIR="$(mktemp -d -t cef-wrapper-build.XXXXXX)"
OBJ_DIR="$STAGING_DIR/objects"
STAGING_LIB="$STAGING_DIR/libcef_dll_wrapper.a"
trap 'rm -rf "$STAGING_DIR"' EXIT

if [[ ! -d "$CEF_ROOT" ]]; then
  echo "CEF is missing. Run ./scripts/bootstrap-cef.sh first." >&2
  exit 1
fi

if [[ ! -d "$CEF_WRAPPER_SRC" ]]; then
  echo "CEF wrapper sources not found at $CEF_WRAPPER_SRC" >&2
  exit 1
fi

mkdir -p "$OBJ_DIR" "$BUILD_DIR"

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

libtool -static -o "$STAGING_LIB" "${OBJECTS[@]}"
# Atomic install: stage the .a in STAGING_DIR, then move into $BUILD_DIR.
# Either the new .a is fully present, or the old one — consumers never
# see a half-written file. Cross-fs move falls back to copy+unlink, still
# atomic from the destination's POV.
mv "$STAGING_LIB" "$LIB_PATH"

echo "$LIB_PATH"
