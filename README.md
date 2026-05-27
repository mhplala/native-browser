# Native Browser

A lightweight macOS browser shell with Swift/AppKit chrome and Chromium
rendering through CEF 148 in off-screen-rendering (OSR) mode.

## Architecture

OSR: CEF runs headless and paints into a host-provided BGRA buffer; the
Swift `OSRRenderingView` blits each buffer to a `CALayer` and forwards
NSEvents back into CEF via `CefBrowserHost::SendXxx`. A multi-helper
bundle layout (Helper / Helper (Renderer) / Helper (GPU) / Helper
(Plugin) / Helper (Alerts)) is required for CEF 148 to spawn the renderer
subprocess on macOS. See
`docs/superpowers/specs/2026-05-26-cef-osr-migration-design.md` for the
design rationale.

## Build Without CEF

```bash
./scripts/test.sh
./scripts/build.sh
open Build/NativeBrowser.app
```

Native window and toolbar with an empty browser host — no rendering.

## Build With CEF

```bash
./scripts/bootstrap-cef.sh
./scripts/build.sh --with-cef
open Build/NativeBrowser.app
```

The first CEF bootstrap downloads ~700 MB into `Vendor/CEF/` and builds
the CEF wrapper library locally.

## What works (MVP)

- Apple.com (and arbitrary URLs from the address bar) render correctly,
  HiDPI-sharp on Retina
- Mouse clicks navigate links and focus form fields
- Trackpad scroll scrolls the page
- Keyboard input (ASCII, arrows, return, delete, modifiers)
- Window resize reflows the page
- Back / Forward / Reload / Stop buttons
- A bad domain shows a readable native error message

## Deferred (out of MVP scope)

- IME / Chinese / Japanese input methods
- Clipboard (Cmd+C / Cmd+V interop with NSPasteboard)
- Drag-and-drop
- Right-click context menu
- `target="_blank"` / `window.open` popups
- Pinch / two-finger zoom gestures
- Touch Bar
- Accelerated paint (IOSurface / `OnAcceleratedPaint`) — current path is
  software paint capped near 60Hz
- Spellcheck, PDF viewer
