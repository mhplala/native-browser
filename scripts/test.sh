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

swiftc \
  -swift-version 6 \
  "$ROOT_DIR/Sources/NativeBrowser/Core/BrowserState.swift" \
  "$ROOT_DIR/Tests/NativeBrowserTests/BrowserStateTests.swift" \
  -o "$BUILD_DIR/BrowserStateTests"
"$BUILD_DIR/BrowserStateTests"

# HistoryStoreTests: pure SQLite plumbing, no CEF dependency.
swiftc \
  -swift-version 6 \
  "$ROOT_DIR/Sources/NativeBrowser/History/HistoryStore.swift" \
  "$ROOT_DIR/Tests/NativeBrowserTests/HistoryStoreTests.swift" \
  -o "$BUILD_DIR/HistoryStoreTests"
"$BUILD_DIR/HistoryStoreTests"

# DDGSourceTests: DuckDuckGo autocomplete client, network stubbed.
swiftc \
  -swift-version 6 \
  "$ROOT_DIR/Sources/NativeBrowser/Suggestions/Suggestion.swift" \
  "$ROOT_DIR/Sources/NativeBrowser/Suggestions/DDGSource.swift" \
  "$ROOT_DIR/Tests/NativeBrowserTests/DDGSourceTests.swift" \
  -o "$BUILD_DIR/DDGSourceTests"
"$BUILD_DIR/DDGSourceTests"

# SuggestionsServiceTests: merge + debounce logic, fakes for history+DDG.
swiftc \
  -swift-version 6 \
  "$ROOT_DIR/Sources/NativeBrowser/Suggestions/Suggestion.swift" \
  "$ROOT_DIR/Sources/NativeBrowser/Suggestions/DDGSource.swift" \
  "$ROOT_DIR/Sources/NativeBrowser/Suggestions/HistorySource.swift" \
  "$ROOT_DIR/Sources/NativeBrowser/History/HistoryStore.swift" \
  "$ROOT_DIR/Sources/NativeBrowser/Suggestions/SuggestionsService.swift" \
  "$ROOT_DIR/Tests/NativeBrowserTests/SuggestionsServiceTests.swift" \
  -o "$BUILD_DIR/SuggestionsServiceTests"
"$BUILD_DIR/SuggestionsServiceTests"

# TabManagerTests: tab lifecycle — create/activate/close/state/favicon.
# Uses EmptyBrowserHost stub; no CEF dependency.
swiftc \
  -swift-version 6 \
  -framework AppKit \
  "$ROOT_DIR/Sources/NativeBrowser/Core/BrowserState.swift" \
  "$ROOT_DIR/Sources/NativeBrowser/Core/URLNormalizer.swift" \
  "$ROOT_DIR/Sources/NativeBrowser/Chromium/BrowserHosting.swift" \
  "$ROOT_DIR/Sources/NativeBrowser/Chromium/EmptyBrowserHost.swift" \
  "$ROOT_DIR/Sources/NativeBrowser/UI/TabManager.swift" \
  "$ROOT_DIR/Tests/NativeBrowserTests/TabManagerTests.swift" \
  -o "$BUILD_DIR/TabManagerTests"
"$BUILD_DIR/TabManagerTests"
