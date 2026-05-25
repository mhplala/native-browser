# Swift + CEF Browser MVP Design

## Summary

Build a lightweight macOS browser shell with a native Swift/AppKit interface and Chromium rendering through CEF. The first release is a single-window, single-tab app that feels close to Safari on modern macOS: calm, native, translucent where appropriate, and focused on browsing rather than chrome.

This is not a full Safari clone. The goal is a small, working foundation that can load pages with Chromium while keeping the outer application experience macOS-native.

## Goals

- Create a macOS desktop app using Swift and AppKit.
- Embed Chromium using Chromium Embedded Framework (CEF).
- Provide the core browser controls: address entry, navigation, back, forward, reload, and stop loading.
- Use a native titlebar and toolbar treatment with AppKit materials.
- Keep the first version to one window and one tab.
- Make CEF setup repeatable through scripts instead of committing large vendor binaries.

## Non-Goals

- Multiple tabs.
- Downloads UI.
- History, bookmarks, profiles, sync, extensions, or password management.
- Code signing, notarization, packaging as a DMG, or distribution.
- Direct Chromium source modification.
- Pixel-perfect copying of Safari assets or private system UI.

## Architecture

The app uses a native macOS shell around an embedded Chromium view.

### BrowserApp

Owns application startup, app delegate behavior, menu setup, and shutdown. It initializes CEF before creating browser windows and shuts CEF down during app termination.

### BrowserWindowController

Owns the main `NSWindow`, window lifecycle, title synchronization, content layout, and titlebar configuration. It configures a transparent titlebar and places the toolbar inside the titlebar/content area.

### BrowserToolbarView

Owns visible browser controls:

- Back button.
- Forward button.
- Reload/stop button.
- Address/search field.
- Loading progress indicator.

The toolbar exposes user intent through callbacks such as `navigate(to:)`, `goBack()`, `goForward()`, and `reloadOrStop()`. It does not call CEF directly.

### ChromiumBrowserHost

Owns CEF integration and presents the embedded browser view to Swift/AppKit. It exposes a small Swift-facing API:

- `load(_ urlOrSearchText: String)`.
- `goBack()`.
- `goForward()`.
- `reload()`.
- `stopLoading()`.
- observable navigation state: current URL, page title, loading state, can go back, can go forward, and load errors.

Because CEF is C++, this module uses a thin Objective-C++ bridge rather than exposing C++ directly to Swift.

### Objective-C++ CEF Bridge

Owns the direct CEF calls, CEF client handlers, and conversion between CEF callbacks and Swift-friendly delegate events. This is intentionally thin so the rest of the app remains Swift-first.

## Data Flow

1. User enters a URL or search text in the toolbar.
2. `BrowserToolbarView` emits a navigation action.
3. `BrowserWindowController` passes the action to `ChromiumBrowserHost`.
4. `ChromiumBrowserHost` normalizes the input:
   - valid URLs load directly;
   - plain text becomes a search URL.
5. CEF loads the page in the embedded Chromium view.
6. CEF events flow back through the bridge to `ChromiumBrowserHost`.
7. `BrowserWindowController` updates toolbar state and window title.

## Visual Design

The first version should feel like a native macOS browser, not a web app:

- A transparent titlebar with full-size content view.
- A compact toolbar backed by `NSVisualEffectView`.
- Subtle material/glass treatment limited to navigation controls.
- Content area flush with the window and free of decorative cards.
- Icon-first toolbar controls using standard macOS visual language.
- A centered or stretchable address field depending on available width.
- A thin loading indicator attached to the address/toolbar area.

The design should avoid heavy gradients, large hero-style UI, and marketing-page composition. The browser content is the primary surface.

## First-Version Behavior

On launch, the app opens one window and loads `https://www.apple.com` as the default page.

The user can:

- Type `https://example.com` and press Return to navigate.
- Type search text and press Return to search.
- Use Back and Forward when history exists.
- Reload a loaded page.
- Stop a loading page.
- See page title updates in the window title.
- See a readable error state when navigation fails.

## Error Handling

Errors should be understandable without exposing raw CEF internals.

- Invalid or empty address input stays in the field and does not navigate.
- Network and load failures show a simple error page or native overlay with retry.
- Missing CEF binaries should fail early with a clear setup message.
- CEF initialization failure should show an app-level alert and exit cleanly.
- Bridge callbacks must avoid retaining window controllers after the window closes.

## Build And Setup

The repository should contain the Swift/AppKit project, bridge sources, and setup scripts. Large CEF binaries should not be committed.

Planned scripts:

- `scripts/bootstrap-cef.sh`: download or unpack the selected CEF macOS distribution into `Vendor/CEF/`.
- `scripts/run.sh`: run the app in Debug when possible, or print the Xcode scheme command.

The project should document which CEF version is expected and how the framework and helper app bundles are arranged inside the macOS app bundle.

## Testing And Verification

Initial verification focuses on behavior that proves the foundation works:

- App launches into a native macOS window.
- CEF initializes and renders a real web page.
- Address entry navigates to `https://example.com`.
- Search text becomes a search URL.
- Back, Forward, Reload, and Stop reflect current browser state.
- Page title changes update the window title.
- A bad domain produces a readable failure state.
- The app can be rebuilt on another machine after running the bootstrap script.

Automated testing can start with Swift unit tests for URL/search normalization and state mapping. UI and CEF behavior can be verified manually at first because CEF embedding is the highest integration risk.

## Risks

- CEF packaging on macOS is exacting: helper apps, frameworks, resources, and runtime paths must be placed correctly.
- Swift cannot directly use C++ CEF APIs cleanly, so the Objective-C++ bridge must stay small and disciplined.
- Matching Safari-like polish can expand scope quickly; the MVP keeps visual fidelity focused on the toolbar and window treatment.
- macOS 26 visual details may evolve, so the design should rely on stable AppKit materials and native controls where possible.

## Implementation Phases

### Phase 1: Project Skeleton

Create the Swift/AppKit app, main window controller, toolbar view, and empty browser container.

### Phase 2: CEF Bootstrap

Add the vendor setup script, wire CEF framework paths, and prove CEF can initialize inside the app bundle.

### Phase 3: Browser Embedding

Create the CEF browser view, load a default URL, and bridge navigation state back to Swift.

### Phase 4: Toolbar Navigation

Connect address entry, back, forward, reload, stop, title updates, loading state, and errors.

### Phase 5: Polish And Verification

Tune macOS titlebar/material behavior, verify the MVP flows, and document local setup.
