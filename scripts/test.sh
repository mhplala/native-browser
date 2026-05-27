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

# OSRInputTranslationTests covers NSEvent.modifierFlags → CEF EVENTFLAG_*
# translation. OSRRenderingView references CEFBrowserBridge via an @objc
# weak property and objc_msgSend call sites; the real bridge translation
# unit pulls in the full CEF SDK, so the test links against a tiny stub
# (CEFBrowserBridgeStub.m) that provides an empty CEFBrowserBridge
# implementation matching the public surface in CEFBridge.h.
CEF_BRIDGE_HEADER="$ROOT_DIR/Sources/NativeBrowser/Chromium/CEFBridge.h"
CEF_BRIDGE_STUB_OBJ="$BUILD_DIR/CEFBrowserBridgeStub.o"
clang \
  -fobjc-arc \
  -c "$ROOT_DIR/Tests/NativeBrowserTests/CEFBrowserBridgeStub.m" \
  -o "$CEF_BRIDGE_STUB_OBJ"

swiftc \
  -swift-version 6 \
  -framework AppKit \
  -import-objc-header "$CEF_BRIDGE_HEADER" \
  "$ROOT_DIR/Sources/NativeBrowser/Chromium/OSRRenderingView.swift" \
  "$ROOT_DIR/Tests/NativeBrowserTests/OSRInputTranslationTests.swift" \
  "$CEF_BRIDGE_STUB_OBJ" \
  -o "$BUILD_DIR/OSRInputTranslationTests"
"$BUILD_DIR/OSRInputTranslationTests"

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
