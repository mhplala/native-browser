#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
BUILD_DIR="$ROOT_DIR/Build/tests"

mkdir -p "$BUILD_DIR"

swiftc \
  -swift-version 6 \
  "$ROOT_DIR/Sources/NativeBrowser/Core/URLNormalizer.swift" \
  "$ROOT_DIR/Tests/NativeBrowserTests/URLNormalizerTests.swift" \
  -o "$BUILD_DIR/URLNormalizerTests"

"$BUILD_DIR/URLNormalizerTests"
