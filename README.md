# Native Browser

A lightweight macOS browser shell with Swift/AppKit chrome and Chromium rendering through CEF.

## Build Without CEF

```bash
./scripts/test.sh
./scripts/build.sh
open Build/NativeBrowser.app
```

This runs the native window and toolbar with the empty browser host.

## Build With CEF

```bash
./scripts/bootstrap-cef.sh
./scripts/build.sh --with-cef
open Build/NativeBrowser.app
```

The first CEF setup downloads a large archive into `Vendor/CEF/`, then builds the CEF wrapper library locally.

## MVP Checks

- The app opens a native macOS window.
- The toolbar uses a transparent titlebar area and native material background.
- The default page is `https://www.apple.com`.
- Typing `https://example.com` navigates to that URL.
- Typing `swift cef browser` navigates to DuckDuckGo search.
- Back, Forward, Reload, and Stop update from CEF state.
- A bad domain shows a readable native error message.
