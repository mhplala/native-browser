# Swift CEF Browser MVP Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Build a single-window macOS browser shell with Swift/AppKit chrome and Chromium rendering through CEF.

**Architecture:** Start with a script-built native `.app` that uses a `BrowserHosting` protocol and an empty browser host, then swap in a CEF-backed host through a thin Objective-C++ bridge. Keep URL/search normalization, toolbar state, native window layout, CEF lifecycle, and CEF bundle assembly in separate files.

**Tech Stack:** Swift 6.3, AppKit, Objective-C++, clang++, CEF automated binary distribution, shell scripts, jq, curl, shasum.

---

## References

- CEF binary distributions include the framework, headers, wrapper source, and sample applications: <https://chromiumembedded.github.io/cef/general_usage.html>
- CEF macOS bundles require the CEF framework under `Contents/Frameworks` and a helper `.app` for subprocesses: <https://chromiumembedded.github.io/cef/general_usage.html#macos>
- Apple `NSWindow.titlebarAppearsTransparent` works with a full-size content view: <https://developer.apple.com/documentation/appkit/nswindow/titlebarappearstransparent>
- Apple `NSVisualEffectView` provides AppKit material backgrounds for native translucent chrome: <https://developer.apple.com/documentation/AppKit/NSVisualEffectView>

## File Structure

- Create `Sources/NativeBrowser/Core/URLNormalizer.swift`: URL and search text normalization.
- Create `Sources/NativeBrowser/Core/BrowserState.swift`: Swift value state shared by UI and browser hosts.
- Create `Sources/NativeBrowser/Chromium/BrowserHosting.swift`: Swift protocol boundary between UI and Chromium.
- Create `Sources/NativeBrowser/Chromium/EmptyBrowserHost.swift`: native empty host used before CEF is linked.
- Create `Sources/NativeBrowser/Chromium/ChromiumBrowserHost.swift`: Swift wrapper around the Objective-C++ CEF bridge.
- Create `Sources/NativeBrowser/Chromium/CEFBridge.h`: Swift-importable Objective-C interface.
- Create `Sources/NativeBrowser/Chromium/CEFBridge.mm`: Objective-C++ implementation of CEF lifecycle and browser callbacks.
- Create `Sources/NativeBrowser/Chromium/CEFHelperMain.mm`: helper executable entry point for CEF subprocesses.
- Create `Sources/NativeBrowser/App/Main.swift`: AppKit process entry.
- Create `Sources/NativeBrowser/App/BrowserAppDelegate.swift`: app lifecycle and CEF startup/shutdown.
- Create `Sources/NativeBrowser/UI/BrowserWindowController.swift`: native window and layout.
- Create `Sources/NativeBrowser/UI/BrowserToolbarView.swift`: toolbar controls and address field.
- Create `Resources/Info.plist`: main app bundle metadata.
- Create `Resources/HelperInfo.plist`: helper app bundle metadata.
- Create `Tests/NativeBrowserTests/URLNormalizerTests.swift`: command-line Swift tests.
- Create `Tests/NativeBrowserTests/BrowserStateTests.swift`: command-line Swift tests for state mapping.
- Create `scripts/test.sh`: compile and run Swift tests.
- Create `scripts/build.sh`: build the `.app` without requiring full Xcode.
- Create `scripts/run.sh`: build and open the app.
- Create `scripts/bootstrap-cef.sh`: download and verify the selected CEF binary.
- Create `scripts/build-cef-wrapper.sh`: build `libcef_dll_wrapper.a`.
- Create `docs/cef.md`: CEF version, bundle layout, and local setup notes.
- Modify `.gitignore`: keep downloaded CEF and build outputs out of git.

## Task 1: URL Normalization Core

**Files:**
- Create: `Sources/NativeBrowser/Core/URLNormalizer.swift`
- Create: `Tests/NativeBrowserTests/URLNormalizerTests.swift`
- Create: `scripts/test.sh`

- [ ] **Step 1: Write the failing URL normalizer test**

Create `Tests/NativeBrowserTests/URLNormalizerTests.swift`:

```swift
import Foundation

@discardableResult
func expectEqual(_ actual: String?, _ expected: String?, _ message: String) -> Bool {
    if actual == expected {
        return true
    }

    fputs("FAIL: \(message)\n  expected: \(expected ?? "nil")\n  actual:   \(actual ?? "nil")\n", stderr)
    return false
}

@main
struct URLNormalizerTests {
    static func main() {
        var passed = true

        passed = expectEqual(URLNormalizer.normalize("https://example.com/path"), "https://example.com/path", "keeps https URL") && passed
        passed = expectEqual(URLNormalizer.normalize("http://localhost:3000"), "http://localhost:3000", "keeps localhost URL with scheme") && passed
        passed = expectEqual(URLNormalizer.normalize("example.com"), "https://example.com", "adds https to bare domain") && passed
        passed = expectEqual(URLNormalizer.normalize("localhost:3000"), "http://localhost:3000", "adds http to localhost") && passed
        passed = expectEqual(URLNormalizer.normalize("127.0.0.1:8080"), "http://127.0.0.1:8080", "adds http to IPv4 host") && passed
        passed = expectEqual(URLNormalizer.normalize("swift cef browser"), "https://duckduckgo.com/?q=swift%20cef%20browser", "turns text into search URL") && passed
        passed = expectEqual(URLNormalizer.normalize("  "), nil, "rejects blank input") && passed

        if !passed {
            exit(1)
        }

        print("URLNormalizerTests passed")
    }
}
```

Create `scripts/test.sh`:

```bash
#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
BUILD_DIR="$ROOT_DIR/Build/tests"

mkdir -p "$BUILD_DIR"

swiftc \
  "$ROOT_DIR/Sources/NativeBrowser/Core/URLNormalizer.swift" \
  "$ROOT_DIR/Tests/NativeBrowserTests/URLNormalizerTests.swift" \
  -o "$BUILD_DIR/URLNormalizerTests"

"$BUILD_DIR/URLNormalizerTests"
```

Run:

```bash
chmod +x scripts/test.sh
./scripts/test.sh
```

Expected: FAIL because `Sources/NativeBrowser/Core/URLNormalizer.swift` does not exist.

- [ ] **Step 2: Implement URL normalization**

Create `Sources/NativeBrowser/Core/URLNormalizer.swift`:

```swift
import Foundation

enum URLNormalizer {
    private static let searchableSchemes: Set<String> = ["http", "https"]

    static func normalize(_ input: String) -> String? {
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return nil
        }

        if let explicitURL = explicitWebURL(from: trimmed) {
            return explicitURL
        }

        if looksLikeLocalAddress(trimmed) {
            return "http://\(trimmed)"
        }

        if looksLikeDomain(trimmed) {
            return "https://\(trimmed)"
        }

        var allowed = CharacterSet.urlQueryAllowed
        allowed.remove(charactersIn: ";/?:@&=+$,#")
        let encodedQuery = trimmed.addingPercentEncoding(withAllowedCharacters: allowed) ?? trimmed
        return "https://duckduckgo.com/?q=\(encodedQuery)"
    }

    private static func explicitWebURL(from text: String) -> String? {
        guard
            let url = URL(string: text),
            let scheme = url.scheme?.lowercased(),
            searchableSchemes.contains(scheme),
            url.host != nil
        else {
            return nil
        }

        return text
    }

    private static func looksLikeLocalAddress(_ text: String) -> Bool {
        if text.hasPrefix("localhost:") || text == "localhost" {
            return true
        }

        let host = text.split(separator: ":").first.map(String.init) ?? text
        let parts = host.split(separator: ".")
        guard parts.count == 4 else {
            return false
        }

        return parts.allSatisfy { part in
            guard let value = Int(part), value >= 0, value <= 255 else {
                return false
            }
            return String(part) == "\(value)"
        }
    }

    private static func looksLikeDomain(_ text: String) -> Bool {
        guard !text.contains(where: { $0.isWhitespace }) else {
            return false
        }

        let host = text.split(separator: "/").first.map(String.init) ?? text
        guard host.contains("."), !host.hasPrefix("."), !host.hasSuffix(".") else {
            return false
        }

        return host.allSatisfy { character in
            character.isLetter || character.isNumber || character == "." || character == "-" || character == ":"
        }
    }
}
```

- [ ] **Step 3: Run URL tests**

Run:

```bash
./scripts/test.sh
```

Expected: PASS with `URLNormalizerTests passed`.

- [ ] **Step 4: Commit URL normalization**

Run:

```bash
git add Sources/NativeBrowser/Core/URLNormalizer.swift Tests/NativeBrowserTests/URLNormalizerTests.swift scripts/test.sh
git commit -m "Add URL normalization core"
```

## Task 2: Native App Shell With Empty Browser Host

**Files:**
- Create: `Sources/NativeBrowser/Core/BrowserState.swift`
- Create: `Sources/NativeBrowser/Chromium/BrowserHosting.swift`
- Create: `Sources/NativeBrowser/Chromium/EmptyBrowserHost.swift`
- Create: `Sources/NativeBrowser/App/Main.swift`
- Create: `Sources/NativeBrowser/App/BrowserAppDelegate.swift`
- Create: `Sources/NativeBrowser/UI/BrowserWindowController.swift`
- Create: `Sources/NativeBrowser/UI/BrowserToolbarView.swift`
- Create: `Resources/Info.plist`
- Create: `scripts/build.sh`
- Create: `scripts/run.sh`

- [ ] **Step 1: Write shared browser state**

Create `Sources/NativeBrowser/Core/BrowserState.swift`:

```swift
import Foundation

struct BrowserState: Equatable {
    var title: String
    var displayURL: String
    var isLoading: Bool
    var canGoBack: Bool
    var canGoForward: Bool
    var errorMessage: String?

    static let initial = BrowserState(
        title: "Native Browser",
        displayURL: "",
        isLoading: false,
        canGoBack: false,
        canGoForward: false,
        errorMessage: nil
    )
}
```

- [ ] **Step 2: Create the Swift browser host boundary**

Create `Sources/NativeBrowser/Chromium/BrowserHosting.swift`:

```swift
import AppKit

protocol BrowserHosting: AnyObject {
    var view: NSView { get }
    var stateDidChange: ((BrowserState) -> Void)? { get set }

    func load(_ input: String)
    func goBack()
    func goForward()
    func reload()
    func stopLoading()
    func close()
}
```

Create `Sources/NativeBrowser/Chromium/EmptyBrowserHost.swift`:

```swift
import AppKit

final class EmptyBrowserHost: BrowserHosting {
    let view: NSView
    var stateDidChange: ((BrowserState) -> Void)?

    private let titleLabel = NSTextField(labelWithString: "Chromium will appear here after CEF is connected.")
    private var state = BrowserState.initial {
        didSet {
            stateDidChange?(state)
        }
    }

    init(initialURL: String) {
        let container = NSView()
        container.wantsLayer = true
        container.layer?.backgroundColor = NSColor.windowBackgroundColor.cgColor

        titleLabel.font = NSFont.systemFont(ofSize: 15, weight: .medium)
        titleLabel.textColor = .secondaryLabelColor
        titleLabel.alignment = .center
        titleLabel.translatesAutoresizingMaskIntoConstraints = false

        container.addSubview(titleLabel)
        NSLayoutConstraint.activate([
            titleLabel.centerXAnchor.constraint(equalTo: container.centerXAnchor),
            titleLabel.centerYAnchor.constraint(equalTo: container.centerYAnchor)
        ])

        view = container
        load(initialURL)
    }

    func load(_ input: String) {
        guard let normalizedURL = URLNormalizer.normalize(input) else {
            state.errorMessage = "Enter a URL or search term."
            return
        }

        titleLabel.stringValue = "CEF not connected yet\n\(normalizedURL)"
        state = BrowserState(
            title: "Native Browser",
            displayURL: normalizedURL,
            isLoading: false,
            canGoBack: false,
            canGoForward: false,
            errorMessage: nil
        )
    }

    func goBack() {}
    func goForward() {}
    func reload() {
        load(state.displayURL)
    }
    func stopLoading() {}
    func close() {}
}
```

- [ ] **Step 3: Build the AppKit entry and app delegate**

Create `Sources/NativeBrowser/App/Main.swift`:

```swift
import AppKit

let application = NSApplication.shared
let delegate = BrowserAppDelegate()

application.delegate = delegate
application.setActivationPolicy(.regular)
application.run()
```

Create `Sources/NativeBrowser/App/BrowserAppDelegate.swift`:

```swift
import AppKit

final class BrowserAppDelegate: NSObject, NSApplicationDelegate {
    private var windowController: BrowserWindowController?

    func applicationDidFinishLaunching(_ notification: Notification) {
        let browserHost = EmptyBrowserHost(initialURL: "https://www.apple.com")
        let controller = BrowserWindowController(browserHost: browserHost)
        windowController = controller
        controller.showWindow(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        true
    }

    func applicationWillTerminate(_ notification: Notification) {
        windowController?.close()
    }
}
```

- [ ] **Step 4: Build the native browser window**

Create `Sources/NativeBrowser/UI/BrowserWindowController.swift`:

```swift
import AppKit

final class BrowserWindowController: NSWindowController {
    private let browserHost: BrowserHosting
    private let toolbarView = BrowserToolbarView()
    private let toolbarBackground = NSVisualEffectView()
    private let browserContainer = NSView()

    init(browserHost: BrowserHosting) {
        self.browserHost = browserHost

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1180, height: 760),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.minSize = NSSize(width: 760, height: 480)
        window.title = "Native Browser"
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.isMovableByWindowBackground = false

        super.init(window: window)
        configureContent()
        bindBrowser()
    }

    required init?(coder: NSCoder) {
        nil
    }

    override func close() {
        browserHost.close()
        super.close()
    }

    private func configureContent() {
        guard let contentView = window?.contentView else {
            return
        }

        let rootView = NSView()
        rootView.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(rootView)

        toolbarBackground.material = .headerView
        toolbarBackground.blendingMode = .withinWindow
        toolbarBackground.state = .active
        toolbarBackground.translatesAutoresizingMaskIntoConstraints = false

        toolbarView.translatesAutoresizingMaskIntoConstraints = false
        browserContainer.translatesAutoresizingMaskIntoConstraints = false
        browserHost.view.translatesAutoresizingMaskIntoConstraints = false

        rootView.addSubview(browserContainer)
        rootView.addSubview(toolbarBackground)
        toolbarBackground.addSubview(toolbarView)
        browserContainer.addSubview(browserHost.view)

        NSLayoutConstraint.activate([
            rootView.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
            rootView.trailingAnchor.constraint(equalTo: contentView.trailingAnchor),
            rootView.topAnchor.constraint(equalTo: contentView.topAnchor),
            rootView.bottomAnchor.constraint(equalTo: contentView.bottomAnchor),

            toolbarBackground.leadingAnchor.constraint(equalTo: rootView.leadingAnchor),
            toolbarBackground.trailingAnchor.constraint(equalTo: rootView.trailingAnchor),
            toolbarBackground.topAnchor.constraint(equalTo: rootView.topAnchor),
            toolbarBackground.heightAnchor.constraint(equalToConstant: 66),

            toolbarView.leadingAnchor.constraint(equalTo: toolbarBackground.leadingAnchor, constant: 84),
            toolbarView.trailingAnchor.constraint(equalTo: toolbarBackground.trailingAnchor, constant: -12),
            toolbarView.bottomAnchor.constraint(equalTo: toolbarBackground.bottomAnchor, constant: -8),
            toolbarView.heightAnchor.constraint(equalToConstant: 34),

            browserContainer.leadingAnchor.constraint(equalTo: rootView.leadingAnchor),
            browserContainer.trailingAnchor.constraint(equalTo: rootView.trailingAnchor),
            browserContainer.topAnchor.constraint(equalTo: toolbarBackground.bottomAnchor),
            browserContainer.bottomAnchor.constraint(equalTo: rootView.bottomAnchor),

            browserHost.view.leadingAnchor.constraint(equalTo: browserContainer.leadingAnchor),
            browserHost.view.trailingAnchor.constraint(equalTo: browserContainer.trailingAnchor),
            browserHost.view.topAnchor.constraint(equalTo: browserContainer.topAnchor),
            browserHost.view.bottomAnchor.constraint(equalTo: browserContainer.bottomAnchor)
        ])
    }

    private func bindBrowser() {
        toolbarView.onNavigate = { [weak self] input in
            self?.browserHost.load(input)
        }
        toolbarView.onBack = { [weak self] in
            self?.browserHost.goBack()
        }
        toolbarView.onForward = { [weak self] in
            self?.browserHost.goForward()
        }
        toolbarView.onReloadOrStop = { [weak self] isLoading in
            if isLoading {
                self?.browserHost.stopLoading()
            } else {
                self?.browserHost.reload()
            }
        }

        browserHost.stateDidChange = { [weak self] state in
            DispatchQueue.main.async {
                self?.apply(state)
            }
        }
        toolbarView.apply(.initial)
    }

    private func apply(_ state: BrowserState) {
        window?.title = state.title.isEmpty ? "Native Browser" : state.title
        toolbarView.apply(state)
    }
}
```

- [ ] **Step 5: Build the toolbar view**

Create `Sources/NativeBrowser/UI/BrowserToolbarView.swift`:

```swift
import AppKit

final class BrowserToolbarView: NSView {
    var onNavigate: ((String) -> Void)?
    var onBack: (() -> Void)?
    var onForward: (() -> Void)?
    var onReloadOrStop: ((Bool) -> Void)?

    private let backButton = BrowserToolbarView.makeSymbolButton("chevron.left", description: "Back")
    private let forwardButton = BrowserToolbarView.makeSymbolButton("chevron.right", description: "Forward")
    private let reloadButton = BrowserToolbarView.makeSymbolButton("arrow.clockwise", description: "Reload")
    private let addressField = NSSearchField()
    private let progressBar = NSProgressIndicator()
    private var isLoading = false

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        configure()
    }

    required init?(coder: NSCoder) {
        nil
    }

    func apply(_ state: BrowserState) {
        isLoading = state.isLoading
        backButton.isEnabled = state.canGoBack
        forwardButton.isEnabled = state.canGoForward
        addressField.stringValue = state.displayURL
        progressBar.isHidden = !state.isLoading
        reloadButton.image = NSImage(
            systemSymbolName: state.isLoading ? "xmark" : "arrow.clockwise",
            accessibilityDescription: state.isLoading ? "Stop" : "Reload"
        )
    }

    private func configure() {
        translatesAutoresizingMaskIntoConstraints = false

        backButton.target = self
        backButton.action = #selector(backPressed)
        forwardButton.target = self
        forwardButton.action = #selector(forwardPressed)
        reloadButton.target = self
        reloadButton.action = #selector(reloadPressed)

        addressField.target = self
        addressField.action = #selector(addressSubmitted)
        addressField.focusRingType = .none
        addressField.bezelStyle = .roundedBezel
        addressField.sendsSearchStringImmediately = false
        addressField.translatesAutoresizingMaskIntoConstraints = false

        progressBar.isIndeterminate = true
        progressBar.style = .bar
        progressBar.controlSize = .mini
        progressBar.isHidden = true
        progressBar.translatesAutoresizingMaskIntoConstraints = false

        [backButton, forwardButton, reloadButton, addressField, progressBar].forEach(addSubview)

        NSLayoutConstraint.activate([
            backButton.leadingAnchor.constraint(equalTo: leadingAnchor),
            backButton.centerYAnchor.constraint(equalTo: centerYAnchor),
            backButton.widthAnchor.constraint(equalToConstant: 28),
            backButton.heightAnchor.constraint(equalToConstant: 28),

            forwardButton.leadingAnchor.constraint(equalTo: backButton.trailingAnchor, constant: 2),
            forwardButton.centerYAnchor.constraint(equalTo: centerYAnchor),
            forwardButton.widthAnchor.constraint(equalToConstant: 28),
            forwardButton.heightAnchor.constraint(equalToConstant: 28),

            reloadButton.leadingAnchor.constraint(equalTo: forwardButton.trailingAnchor, constant: 6),
            reloadButton.centerYAnchor.constraint(equalTo: centerYAnchor),
            reloadButton.widthAnchor.constraint(equalToConstant: 28),
            reloadButton.heightAnchor.constraint(equalToConstant: 28),

            addressField.leadingAnchor.constraint(equalTo: reloadButton.trailingAnchor, constant: 10),
            addressField.trailingAnchor.constraint(equalTo: trailingAnchor),
            addressField.centerYAnchor.constraint(equalTo: centerYAnchor),
            addressField.heightAnchor.constraint(equalToConstant: 30),

            progressBar.leadingAnchor.constraint(equalTo: addressField.leadingAnchor, constant: 8),
            progressBar.trailingAnchor.constraint(equalTo: addressField.trailingAnchor, constant: -8),
            progressBar.bottomAnchor.constraint(equalTo: addressField.bottomAnchor, constant: -2),
            progressBar.heightAnchor.constraint(equalToConstant: 2)
        ])
    }

    @objc private func addressSubmitted() {
        onNavigate?(addressField.stringValue)
    }

    @objc private func backPressed() {
        onBack?()
    }

    @objc private func forwardPressed() {
        onForward?()
    }

    @objc private func reloadPressed() {
        onReloadOrStop?(isLoading)
    }

    private static func makeSymbolButton(_ symbolName: String, description: String) -> NSButton {
        let image = NSImage(systemSymbolName: symbolName, accessibilityDescription: description) ?? NSImage()
        let button = NSButton(image: image, target: nil, action: nil)
        button.isBordered = false
        button.bezelStyle = .texturedRounded
        button.translatesAutoresizingMaskIntoConstraints = false
        button.contentTintColor = .labelColor
        return button
    }
}
```

- [ ] **Step 6: Add app bundle metadata and scripts**

Create `Resources/Info.plist`:

```xml
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleDevelopmentRegion</key>
  <string>en</string>
  <key>CFBundleExecutable</key>
  <string>NativeBrowser</string>
  <key>CFBundleIdentifier</key>
  <string>dev.steve.nativebrowser</string>
  <key>CFBundleInfoDictionaryVersion</key>
  <string>6.0</string>
  <key>CFBundleName</key>
  <string>Native Browser</string>
  <key>CFBundlePackageType</key>
  <string>APPL</string>
  <key>CFBundleShortVersionString</key>
  <string>0.1.0</string>
  <key>CFBundleVersion</key>
  <string>1</string>
  <key>LSMinimumSystemVersion</key>
  <string>15.0</string>
  <key>NSHighResolutionCapable</key>
  <true/>
</dict>
</plist>
```

Create `scripts/build.sh`:

```bash
#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
APP_DIR="$ROOT_DIR/Build/NativeBrowser.app"
CONTENTS_DIR="$APP_DIR/Contents"
MACOS_DIR="$CONTENTS_DIR/MacOS"
RESOURCES_DIR="$CONTENTS_DIR/Resources"

rm -rf "$APP_DIR"
mkdir -p "$MACOS_DIR" "$RESOURCES_DIR"

cp "$ROOT_DIR/Resources/Info.plist" "$CONTENTS_DIR/Info.plist"
printf "APPL????" > "$CONTENTS_DIR/PkgInfo"

swiftc \
  -framework AppKit \
  "$ROOT_DIR/Sources/NativeBrowser/Core/"*.swift \
  "$ROOT_DIR/Sources/NativeBrowser/Chromium/BrowserHosting.swift" \
  "$ROOT_DIR/Sources/NativeBrowser/Chromium/EmptyBrowserHost.swift" \
  "$ROOT_DIR/Sources/NativeBrowser/UI/"*.swift \
  "$ROOT_DIR/Sources/NativeBrowser/App/"*.swift \
  -o "$MACOS_DIR/NativeBrowser"

echo "$APP_DIR"
```

Create `scripts/run.sh`:

```bash
#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
APP_DIR="$("$ROOT_DIR/scripts/build.sh")"

open "$APP_DIR"
```

Run:

```bash
chmod +x scripts/build.sh scripts/run.sh
./scripts/build.sh
```

Expected: PASS and print `/Users/steve/Dev/浏览器/Build/NativeBrowser.app`.

- [ ] **Step 7: Commit native shell**

Run:

```bash
git add Sources Resources scripts/build.sh scripts/run.sh
git commit -m "Add native browser app shell"
```

## Task 3: Browser State Tests

**Files:**
- Create: `Tests/NativeBrowserTests/BrowserStateTests.swift`
- Modify: `scripts/test.sh`

- [ ] **Step 1: Add browser state tests**

Create `Tests/NativeBrowserTests/BrowserStateTests.swift`:

```swift
import Foundation

@main
struct BrowserStateTests {
    static func main() {
        let initial = BrowserState.initial

        guard initial.title == "Native Browser" else {
            fputs("FAIL: initial title\n", stderr)
            exit(1)
        }

        guard initial.displayURL.isEmpty else {
            fputs("FAIL: initial display URL should be empty\n", stderr)
            exit(1)
        }

        guard initial.isLoading == false && initial.canGoBack == false && initial.canGoForward == false else {
            fputs("FAIL: initial navigation flags\n", stderr)
            exit(1)
        }

        guard initial.errorMessage == nil else {
            fputs("FAIL: initial error should be nil\n", stderr)
            exit(1)
        }

        print("BrowserStateTests passed")
    }
}
```

Modify `scripts/test.sh`:

```bash
#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
BUILD_DIR="$ROOT_DIR/Build/tests"

mkdir -p "$BUILD_DIR"

swiftc \
  "$ROOT_DIR/Sources/NativeBrowser/Core/URLNormalizer.swift" \
  "$ROOT_DIR/Tests/NativeBrowserTests/URLNormalizerTests.swift" \
  -o "$BUILD_DIR/URLNormalizerTests"
"$BUILD_DIR/URLNormalizerTests"

swiftc \
  "$ROOT_DIR/Sources/NativeBrowser/Core/BrowserState.swift" \
  "$ROOT_DIR/Tests/NativeBrowserTests/BrowserStateTests.swift" \
  -o "$BUILD_DIR/BrowserStateTests"
"$BUILD_DIR/BrowserStateTests"
```

- [ ] **Step 2: Run tests and build**

Run:

```bash
./scripts/test.sh
./scripts/build.sh
```

Expected: both tests pass and the app bundle is rebuilt.

- [ ] **Step 3: Commit state tests**

Run:

```bash
git add Tests/NativeBrowserTests/BrowserStateTests.swift scripts/test.sh
git commit -m "Add browser state tests"
```

## Task 4: CEF Bootstrap Script And Documentation

**Files:**
- Create: `scripts/bootstrap-cef.sh`
- Create: `docs/cef.md`
- Modify: `.gitignore`

- [ ] **Step 1: Add the CEF bootstrap script**

Create `scripts/bootstrap-cef.sh`:

```bash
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
    .[$platform].versions[]
    | select(.channel == $channel)
    | .files[]
    | select(.type == $type)
    | .name
  ' "$INDEX_FILE" | head -n 1
)"

SHA1="$(
  jq -r --arg platform "$PLATFORM" --arg channel "$CHANNEL" --arg type "$BUILD_TYPE" --arg name "$FILE_NAME" '
    .[$platform].versions[]
    | select(.channel == $channel)
    | .files[]
    | select(.type == $type and .name == $name)
    | .sha1
  ' "$INDEX_FILE" | head -n 1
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
```

Run:

```bash
chmod +x scripts/bootstrap-cef.sh
CEF_DRY_RUN=1 ./scripts/bootstrap-cef.sh
```

Expected: PASS and print a CEF macOS arm64 archive name, SHA1, and URL without downloading the archive.

- [ ] **Step 2: Document CEF setup**

Create `docs/cef.md`:

```markdown
# CEF Setup

This project embeds Chromium through CEF.

Run:

```bash
./scripts/bootstrap-cef.sh
```

The script downloads the latest stable macOS arm64 standard CEF archive from the CEF automated builds index, verifies its SHA1, extracts it into `Vendor/CEF/`, and points `Vendor/CEF/current` at the active distribution.

On May 25, 2026 the index resolved the current macOS arm64 standard build to:

```text
cef_binary_144.0.26+g8b05ce5+chromium-144.0.7559.252_macosarm64.tar.bz2
```

Large CEF files stay outside git. The app bundle copies these runtime pieces during `scripts/build.sh --with-cef`:

- `Chromium Embedded Framework.framework` to `NativeBrowser.app/Contents/Frameworks/`
- `NativeBrowser Helper.app` to `NativeBrowser.app/Contents/Frameworks/`
- CEF resources that are already inside the framework bundle

The helper app is required on macOS because CEF runs renderer and GPU work in separate subprocesses.
```

- [ ] **Step 3: Keep vendor outputs ignored**

Modify `.gitignore` so it contains:

```gitignore
.DS_Store
.superpowers/
DerivedData/
Build/
Vendor/CEF/
*.xcuserdata/
*.xcuserstate
```

- [ ] **Step 4: Commit CEF bootstrap**

Run:

```bash
git add .gitignore scripts/bootstrap-cef.sh docs/cef.md
git commit -m "Add CEF bootstrap script"
```

## Task 5: CEF Wrapper Build And Bridge Surface

**Files:**
- Create: `Resources/HelperInfo.plist`
- Create: `Sources/NativeBrowser/Chromium/CEFBridge.h`
- Create: `Sources/NativeBrowser/Chromium/CEFHelperMain.mm`
- Create: `scripts/build-cef-wrapper.sh`
- Modify: `scripts/build.sh`

- [ ] **Step 1: Add helper bundle metadata**

Create `Resources/HelperInfo.plist`:

```xml
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleDevelopmentRegion</key>
  <string>en</string>
  <key>CFBundleExecutable</key>
  <string>NativeBrowser Helper</string>
  <key>CFBundleIdentifier</key>
  <string>dev.steve.nativebrowser.helper</string>
  <key>CFBundleInfoDictionaryVersion</key>
  <string>6.0</string>
  <key>CFBundleName</key>
  <string>NativeBrowser Helper</string>
  <key>CFBundlePackageType</key>
  <string>APPL</string>
  <key>CFBundleShortVersionString</key>
  <string>0.1.0</string>
  <key>CFBundleVersion</key>
  <string>1</string>
  <key>LSBackgroundOnly</key>
  <true/>
  <key>LSMinimumSystemVersion</key>
  <string>15.0</string>
</dict>
</plist>
```

- [ ] **Step 2: Add the Swift-importable CEF bridge header**

Create `Sources/NativeBrowser/Chromium/CEFBridge.h`:

```objc
#import <Cocoa/Cocoa.h>

NS_ASSUME_NONNULL_BEGIN

@protocol CEFBrowserBridgeDelegate <NSObject>
- (void)browserBridgeDidCreateBrowser;
- (void)browserBridgeDidChangeTitle:(NSString *)title;
- (void)browserBridgeDidChangeURL:(NSString *)url;
- (void)browserBridgeDidChangeLoading:(BOOL)isLoading canGoBack:(BOOL)canGoBack canGoForward:(BOOL)canGoForward;
- (void)browserBridgeDidFailWithMessage:(NSString *)message failingURL:(NSString *)url;
@end

@interface CEFApplicationBridge : NSObject
+ (BOOL)isVendorPrepared;
+ (BOOL)start;
+ (NSString *)lastErrorMessage;
+ (void)doMessageLoopWork;
+ (void)shutdown;
@end

@interface CEFBrowserBridge : NSObject
@property (nonatomic, readonly) NSView *view;
@property (nonatomic, weak, nullable) id<CEFBrowserBridgeDelegate> delegate;

- (instancetype)initWithInitialURL:(NSString *)initialURL;
- (void)loadURL:(NSString *)url;
- (void)goBack;
- (void)goForward;
- (void)reload;
- (void)stopLoading;
- (void)close;
@end

NS_ASSUME_NONNULL_END
```

- [ ] **Step 3: Add the helper entry point**

Create `Sources/NativeBrowser/Chromium/CEFHelperMain.mm`:

```objc
#include "include/cef_app.h"
#include "include/wrapper/cef_library_loader.h"

int main(int argc, char* argv[]) {
    CefScopedLibraryLoader library_loader;
    if (!library_loader.LoadInHelper()) {
        return 1;
    }

    CefMainArgs main_args(argc, argv);
    return CefExecuteProcess(main_args, nullptr, nullptr);
}
```

- [ ] **Step 4: Add wrapper build script**

Create `scripts/build-cef-wrapper.sh`:

```bash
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
```

Run:

```bash
chmod +x scripts/build-cef-wrapper.sh
./scripts/bootstrap-cef.sh
./scripts/build-cef-wrapper.sh
```

Expected: PASS and print `/Users/steve/Dev/浏览器/Build/cef-wrapper/libcef_dll_wrapper.a`.

- [ ] **Step 5: Extend the build script for CEF helper builds**

Modify `scripts/build.sh`:

```bash
#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
APP_DIR="$ROOT_DIR/Build/NativeBrowser.app"
CONTENTS_DIR="$APP_DIR/Contents"
MACOS_DIR="$CONTENTS_DIR/MacOS"
RESOURCES_DIR="$CONTENTS_DIR/Resources"
FRAMEWORKS_DIR="$CONTENTS_DIR/Frameworks"
WITH_CEF=0

if [[ "${1:-}" == "--with-cef" ]]; then
  WITH_CEF=1
fi

rm -rf "$APP_DIR"
mkdir -p "$MACOS_DIR" "$RESOURCES_DIR" "$FRAMEWORKS_DIR"

cp "$ROOT_DIR/Resources/Info.plist" "$CONTENTS_DIR/Info.plist"
printf "APPL????" > "$CONTENTS_DIR/PkgInfo"

if [[ "$WITH_CEF" == "1" ]]; then
  CEF_ROOT="$ROOT_DIR/Vendor/CEF/current"
  CEF_WRAPPER="$("$ROOT_DIR/scripts/build-cef-wrapper.sh")"
  CEF_FRAMEWORK="$CEF_ROOT/Release/Chromium Embedded Framework.framework"
  HELPER_APP="$FRAMEWORKS_DIR/NativeBrowser Helper.app"
  HELPER_CONTENTS="$HELPER_APP/Contents"
  HELPER_MACOS="$HELPER_CONTENTS/MacOS"

  if [[ ! -d "$CEF_FRAMEWORK" ]]; then
    echo "CEF framework not found at $CEF_FRAMEWORK" >&2
    exit 1
  fi

  cp -R "$CEF_FRAMEWORK" "$FRAMEWORKS_DIR/"
  mkdir -p "$HELPER_MACOS"
  cp "$ROOT_DIR/Resources/HelperInfo.plist" "$HELPER_CONTENTS/Info.plist"
  printf "APPL????" > "$HELPER_CONTENTS/PkgInfo"

  clang++ \
    -std=c++17 \
    -stdlib=libc++ \
    -ObjC++ \
    -I"$CEF_ROOT" \
    -I"$CEF_ROOT/include" \
    "$ROOT_DIR/Sources/NativeBrowser/Chromium/CEFHelperMain.mm" \
    "$CEF_WRAPPER" \
    -framework Cocoa \
    -F"$FRAMEWORKS_DIR" \
    -o "$HELPER_MACOS/NativeBrowser Helper"

  swiftc \
    -framework AppKit \
    -import-objc-header "$ROOT_DIR/Sources/NativeBrowser/Chromium/CEFBridge.h" \
    "$ROOT_DIR/Sources/NativeBrowser/Core/"*.swift \
    "$ROOT_DIR/Sources/NativeBrowser/Chromium/BrowserHosting.swift" \
    "$ROOT_DIR/Sources/NativeBrowser/Chromium/ChromiumBrowserHost.swift" \
    "$ROOT_DIR/Sources/NativeBrowser/UI/"*.swift \
    "$ROOT_DIR/Sources/NativeBrowser/App/"*.swift \
    -o "$MACOS_DIR/NativeBrowser"
else
  swiftc \
    -framework AppKit \
    "$ROOT_DIR/Sources/NativeBrowser/Core/"*.swift \
    "$ROOT_DIR/Sources/NativeBrowser/Chromium/BrowserHosting.swift" \
    "$ROOT_DIR/Sources/NativeBrowser/Chromium/EmptyBrowserHost.swift" \
    "$ROOT_DIR/Sources/NativeBrowser/UI/"*.swift \
    "$ROOT_DIR/Sources/NativeBrowser/App/"*.swift \
    -o "$MACOS_DIR/NativeBrowser"
fi

echo "$APP_DIR"
```

Run:

```bash
./scripts/build.sh
```

Expected: PASS for the empty-host build path.

- [ ] **Step 6: Commit CEF build surface**

Run:

```bash
git add Resources/HelperInfo.plist Sources/NativeBrowser/Chromium/CEFBridge.h Sources/NativeBrowser/Chromium/CEFHelperMain.mm scripts/build-cef-wrapper.sh scripts/build.sh
git commit -m "Add CEF bridge build surface"
```

## Task 6: CEF Browser Bridge Implementation

**Files:**
- Create: `Sources/NativeBrowser/Chromium/CEFBridge.mm`
- Create: `Sources/NativeBrowser/Chromium/ChromiumBrowserHost.swift`
- Modify: `Sources/NativeBrowser/App/BrowserAppDelegate.swift`
- Modify: `scripts/build.sh`

- [ ] **Step 1: Add the Objective-C++ CEF bridge**

Create `Sources/NativeBrowser/Chromium/CEFBridge.mm`:

```objc
#import "CEFBridge.h"

#include "include/cef_app.h"
#include "include/cef_browser.h"
#include "include/cef_client.h"
#include "include/cef_command_line.h"
#include "include/cef_frame.h"
#include "include/cef_load_handler.h"
#include "include/wrapper/cef_helpers.h"
#include "include/wrapper/cef_library_loader.h"

#include <algorithm>
#include <string>

namespace {

class NativeClient final : public CefClient,
                           public CefLifeSpanHandler,
                           public CefLoadHandler,
                           public CefDisplayHandler {
public:
    explicit NativeClient(CEFBrowserBridge *owner) : owner_(owner) {}

    CefRefPtr<CefLifeSpanHandler> GetLifeSpanHandler() override { return this; }
    CefRefPtr<CefLoadHandler> GetLoadHandler() override { return this; }
    CefRefPtr<CefDisplayHandler> GetDisplayHandler() override { return this; }

    void OnAfterCreated(CefRefPtr<CefBrowser> browser) override {
        CEF_REQUIRE_UI_THREAD();
        browser_ = browser;
        CEFBrowserBridge *owner = owner_;
        dispatch_async(dispatch_get_main_queue(), ^{
            [owner.delegate browserBridgeDidCreateBrowser];
        });
    }

    void OnBeforeClose(CefRefPtr<CefBrowser> browser) override {
        CEF_REQUIRE_UI_THREAD();
        browser_ = nullptr;
    }

    void OnTitleChange(CefRefPtr<CefBrowser> browser, const CefString& title) override {
        NSString *titleString = [NSString stringWithUTF8String:title.ToString().c_str()];
        CEFBrowserBridge *owner = owner_;
        dispatch_async(dispatch_get_main_queue(), ^{
            [owner.delegate browserBridgeDidChangeTitle:titleString ?: @""];
        });
    }

    void OnAddressChange(CefRefPtr<CefBrowser> browser, CefRefPtr<CefFrame> frame, const CefString& url) override {
        if (!frame->IsMain()) {
            return;
        }

        NSString *urlString = [NSString stringWithUTF8String:url.ToString().c_str()];
        CEFBrowserBridge *owner = owner_;
        dispatch_async(dispatch_get_main_queue(), ^{
            [owner.delegate browserBridgeDidChangeURL:urlString ?: @""];
        });
    }

    void OnLoadingStateChange(CefRefPtr<CefBrowser> browser, bool isLoading, bool canGoBack, bool canGoForward) override {
        CEFBrowserBridge *owner = owner_;
        dispatch_async(dispatch_get_main_queue(), ^{
            [owner.delegate browserBridgeDidChangeLoading:isLoading canGoBack:canGoBack canGoForward:canGoForward];
        });
    }

    void OnLoadError(CefRefPtr<CefBrowser> browser,
                     CefRefPtr<CefFrame> frame,
                     ErrorCode errorCode,
                     const CefString& errorText,
                     const CefString& failedUrl) override {
        if (!frame->IsMain() || errorCode == ERR_ABORTED) {
            return;
        }

        NSString *message = [NSString stringWithUTF8String:errorText.ToString().c_str()];
        NSString *url = [NSString stringWithUTF8String:failedUrl.ToString().c_str()];
        CEFBrowserBridge *owner = owner_;
        dispatch_async(dispatch_get_main_queue(), ^{
            [owner.delegate browserBridgeDidFailWithMessage:message ?: @"Page failed to load." failingURL:url ?: @""];
        });
    }

    CefRefPtr<CefBrowser> browser() const { return browser_; }

private:
    __weak CEFBrowserBridge *owner_;
    CefRefPtr<CefBrowser> browser_;

    IMPLEMENT_REFCOUNTING(NativeClient);
};

static CefScopedLibraryLoader *libraryLoader = nullptr;
static bool cefInitialized = false;
static NSString *lastErrorMessage = @"";

NSString *helperExecutablePath() {
    NSString *frameworksPath = [[NSBundle mainBundle] privateFrameworksPath];
    return [frameworksPath stringByAppendingPathComponent:@"NativeBrowser Helper.app/Contents/MacOS/NativeBrowser Helper"];
}

}  // namespace

@implementation CEFApplicationBridge

+ (BOOL)isVendorPrepared {
    NSString *frameworkPath = [[[NSBundle mainBundle] privateFrameworksPath] stringByAppendingPathComponent:@"Chromium Embedded Framework.framework"];
    return [[NSFileManager defaultManager] fileExistsAtPath:frameworkPath];
}

+ (BOOL)start {
    if (cefInitialized) {
        return YES;
    }

    libraryLoader = new CefScopedLibraryLoader();
    if (!libraryLoader->LoadInMain()) {
        lastErrorMessage = @"Failed to load Chromium Embedded Framework.framework.";
        return NO;
    }

    int argc = 0;
    char **argv = nullptr;
    CefMainArgs mainArgs(argc, argv);
    CefSettings settings;
    settings.no_sandbox = true;
    settings.external_message_pump = true;
    CefString(&settings.browser_subprocess_path).FromString(std::string([helperExecutablePath() UTF8String]));
    CefString(&settings.cache_path).FromString(std::string([NSTemporaryDirectory() stringByAppendingPathComponent:@"NativeBrowserCEFCache"].UTF8String));
    CefString(&settings.log_file).FromString(std::string([NSTemporaryDirectory() stringByAppendingPathComponent:@"NativeBrowserCEF.log"].UTF8String));

    if (!CefInitialize(mainArgs, settings, nullptr, nullptr)) {
        lastErrorMessage = @"CEF initialization failed.";
        return NO;
    }

    cefInitialized = true;
    return YES;
}

+ (NSString *)lastErrorMessage {
    return lastErrorMessage;
}

+ (void)doMessageLoopWork {
    if (cefInitialized) {
        CefDoMessageLoopWork();
    }
}

+ (void)shutdown {
    if (cefInitialized) {
        CefShutdown();
        cefInitialized = false;
    }

    delete libraryLoader;
    libraryLoader = nullptr;
}

@end

@implementation CEFBrowserBridge {
    NSView *_view;
    CefRefPtr<NativeClient> _client;
}

- (instancetype)initWithInitialURL:(NSString *)initialURL {
    self = [super init];
    if (!self) {
        return nil;
    }

    _view = [[NSView alloc] initWithFrame:NSZeroRect];
    _view.wantsLayer = YES;
    _view.layer.backgroundColor = NSColor.windowBackgroundColor.CGColor;
    _client = new NativeClient(self);

    dispatch_async(dispatch_get_main_queue(), ^{
        [self createBrowserWithURL:initialURL];
    });

    return self;
}

- (NSView *)view {
    return _view;
}

- (void)createBrowserWithURL:(NSString *)url {
    CefWindowInfo windowInfo;
    CefRect bounds(0, 0, std::max(1, (int)_view.bounds.size.width), std::max(1, (int)_view.bounds.size.height));
    windowInfo.SetAsChild((__bridge CefWindowHandle)_view, bounds);

    CefBrowserSettings browserSettings;
    CefBrowserHost::CreateBrowser(
        windowInfo,
        _client.get(),
        std::string([url UTF8String]),
        browserSettings,
        nullptr,
        nullptr
    );
}

- (void)loadURL:(NSString *)url {
    CefRefPtr<CefBrowser> browser = _client->browser();
    if (browser) {
        browser->GetMainFrame()->LoadURL(std::string([url UTF8String]));
    }
}

- (void)goBack {
    CefRefPtr<CefBrowser> browser = _client->browser();
    if (browser && browser->CanGoBack()) {
        browser->GoBack();
    }
}

- (void)goForward {
    CefRefPtr<CefBrowser> browser = _client->browser();
    if (browser && browser->CanGoForward()) {
        browser->GoForward();
    }
}

- (void)reload {
    CefRefPtr<CefBrowser> browser = _client->browser();
    if (browser) {
        browser->Reload();
    }
}

- (void)stopLoading {
    CefRefPtr<CefBrowser> browser = _client->browser();
    if (browser) {
        browser->StopLoad();
    }
}

- (void)close {
    CefRefPtr<CefBrowser> browser = _client->browser();
    if (browser) {
        browser->GetHost()->CloseBrowser(false);
    }
}

@end
```

- [ ] **Step 2: Add the Swift CEF host**

Create `Sources/NativeBrowser/Chromium/ChromiumBrowserHost.swift`:

```swift
import AppKit

final class ChromiumBrowserHost: NSObject, BrowserHosting, CEFBrowserBridgeDelegate {
    let view: NSView
    var stateDidChange: ((BrowserState) -> Void)?

    private let bridge: CEFBrowserBridge
    private var state = BrowserState(
        title: "Native Browser",
        displayURL: "https://www.apple.com",
        isLoading: true,
        canGoBack: false,
        canGoForward: false,
        errorMessage: nil
    ) {
        didSet {
            stateDidChange?(state)
        }
    }

    init(initialURL: String) {
        bridge = CEFBrowserBridge(initialURL: initialURL)
        view = bridge.view
        super.init()
        bridge.delegate = self
    }

    func load(_ input: String) {
        guard let normalizedURL = URLNormalizer.normalize(input) else {
            state.errorMessage = "Enter a URL or search term."
            stateDidChange?(state)
            return
        }

        state.displayURL = normalizedURL
        state.isLoading = true
        state.errorMessage = nil
        bridge.loadURL(normalizedURL)
    }

    func goBack() {
        bridge.goBack()
    }

    func goForward() {
        bridge.goForward()
    }

    func reload() {
        bridge.reload()
    }

    func stopLoading() {
        bridge.stopLoading()
    }

    func close() {
        bridge.close()
    }

    func browserBridgeDidCreateBrowser() {
        stateDidChange?(state)
    }

    func browserBridgeDidChangeTitle(_ title: String) {
        state.title = title.isEmpty ? "Native Browser" : title
    }

    func browserBridgeDidChangeURL(_ url: String) {
        state.displayURL = url
    }

    func browserBridgeDidChangeLoading(_ isLoading: Bool, canGoBack: Bool, canGoForward: Bool) {
        state.isLoading = isLoading
        state.canGoBack = canGoBack
        state.canGoForward = canGoForward
        state.errorMessage = nil
    }

    func browserBridgeDidFail(withMessage message: String, failingURL url: String) {
        state.isLoading = false
        state.displayURL = url
        state.errorMessage = message
    }
}
```

- [ ] **Step 3: Initialize CEF in the app delegate**

Modify `Sources/NativeBrowser/App/BrowserAppDelegate.swift`:

```swift
import AppKit

final class BrowserAppDelegate: NSObject, NSApplicationDelegate {
    private var windowController: BrowserWindowController?
    private var cefPumpTimer: Timer?

    func applicationDidFinishLaunching(_ notification: Notification) {
        let browserHost: BrowserHosting

        #if CEF_ENABLED
        do {
            if CEFApplicationBridge.start() {
                startCEFPump()
                browserHost = ChromiumBrowserHost(initialURL: "https://www.apple.com")
            } else {
                let message = CEFApplicationBridge.lastErrorMessage()
                throw NSError(domain: "NativeBrowser.CEF", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
            }
        } catch {
            NSAlert(error: error).runModal()
            browserHost = EmptyBrowserHost(initialURL: "https://www.apple.com")
        }
        #else
        browserHost = EmptyBrowserHost(initialURL: "https://www.apple.com")
        #endif

        let controller = BrowserWindowController(browserHost: browserHost)
        windowController = controller
        controller.showWindow(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        true
    }

    func applicationWillTerminate(_ notification: Notification) {
        cefPumpTimer?.invalidate()
        windowController?.close()
        #if CEF_ENABLED
        CEFApplicationBridge.shutdown()
        #endif
    }

    private func startCEFPump() {
        cefPumpTimer = Timer.scheduledTimer(withTimeInterval: 0.01, repeats: true) { _ in
            CEFApplicationBridge.doMessageLoopWork()
        }
    }
}
```

- [ ] **Step 4: Compile and link the bridge in CEF builds**

Modify the `WITH_CEF=1` Swift build section in `scripts/build.sh` so it first compiles `CEFBridge.mm`:

```bash
  BRIDGE_OBJ="$ROOT_DIR/Build/CEFBridge.o"
  clang++ \
    -std=c++17 \
    -stdlib=libc++ \
    -ObjC++ \
    -DCEF_ENABLED=1 \
    -I"$CEF_ROOT" \
    -I"$CEF_ROOT/include" \
    -c "$ROOT_DIR/Sources/NativeBrowser/Chromium/CEFBridge.mm" \
    -o "$BRIDGE_OBJ"

  swiftc \
    -D CEF_ENABLED \
    -framework AppKit \
    -framework Cocoa \
    -import-objc-header "$ROOT_DIR/Sources/NativeBrowser/Chromium/CEFBridge.h" \
    "$ROOT_DIR/Sources/NativeBrowser/Core/"*.swift \
    "$ROOT_DIR/Sources/NativeBrowser/Chromium/BrowserHosting.swift" \
    "$ROOT_DIR/Sources/NativeBrowser/Chromium/ChromiumBrowserHost.swift" \
    "$ROOT_DIR/Sources/NativeBrowser/UI/"*.swift \
    "$ROOT_DIR/Sources/NativeBrowser/App/"*.swift \
    "$BRIDGE_OBJ" \
    "$CEF_WRAPPER" \
    -Xlinker -rpath \
    -Xlinker "@executable_path/../Frameworks" \
    -o "$MACOS_DIR/NativeBrowser"
```

Run:

```bash
./scripts/build.sh --with-cef
```

Expected: PASS and create `Build/NativeBrowser.app` with `Chromium Embedded Framework.framework` and `NativeBrowser Helper.app` inside `Contents/Frameworks`.

- [ ] **Step 5: Commit CEF bridge**

Run:

```bash
git add Sources/NativeBrowser/Chromium/CEFBridge.mm Sources/NativeBrowser/Chromium/ChromiumBrowserHost.swift Sources/NativeBrowser/App/BrowserAppDelegate.swift scripts/build.sh
git commit -m "Embed Chromium through CEF bridge"
```

## Task 7: Error Display And MVP Verification

**Files:**
- Modify: `Sources/NativeBrowser/UI/BrowserWindowController.swift`
- Modify: `Sources/NativeBrowser/UI/BrowserToolbarView.swift`
- Modify: `README.md`

- [ ] **Step 1: Show browser load errors in the native container**

Modify `BrowserWindowController` by adding:

```swift
private let errorLabel = NSTextField(labelWithString: "")
```

Inside `configureContent()`, after adding `browserHost.view`, add:

```swift
errorLabel.font = NSFont.systemFont(ofSize: 14, weight: .medium)
errorLabel.textColor = .secondaryLabelColor
errorLabel.alignment = .center
errorLabel.isHidden = true
errorLabel.translatesAutoresizingMaskIntoConstraints = false
browserContainer.addSubview(errorLabel)
```

Add these constraints:

```swift
errorLabel.centerXAnchor.constraint(equalTo: browserContainer.centerXAnchor),
errorLabel.centerYAnchor.constraint(equalTo: browserContainer.centerYAnchor),
errorLabel.leadingAnchor.constraint(greaterThanOrEqualTo: browserContainer.leadingAnchor, constant: 40),
errorLabel.trailingAnchor.constraint(lessThanOrEqualTo: browserContainer.trailingAnchor, constant: -40)
```

Modify `apply(_:)`:

```swift
private func apply(_ state: BrowserState) {
    window?.title = state.title.isEmpty ? "Native Browser" : state.title
    toolbarView.apply(state)

    if let errorMessage = state.errorMessage, !errorMessage.isEmpty {
        errorLabel.stringValue = errorMessage
        errorLabel.isHidden = false
    } else {
        errorLabel.stringValue = ""
        errorLabel.isHidden = true
    }
}
```

- [ ] **Step 2: Keep toolbar progress animation active**

Modify `BrowserToolbarView.apply(_:)`:

```swift
func apply(_ state: BrowserState) {
    isLoading = state.isLoading
    backButton.isEnabled = state.canGoBack
    forwardButton.isEnabled = state.canGoForward
    addressField.stringValue = state.displayURL
    progressBar.isHidden = !state.isLoading

    if state.isLoading {
        progressBar.startAnimation(nil)
    } else {
        progressBar.stopAnimation(nil)
    }

    reloadButton.image = NSImage(
        systemSymbolName: state.isLoading ? "xmark" : "arrow.clockwise",
        accessibilityDescription: state.isLoading ? "Stop" : "Reload"
    )
}
```

- [ ] **Step 3: Add README run instructions**

Create `README.md`:

```markdown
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

The first CEF build downloads a large archive into `Vendor/CEF/`, then builds the CEF wrapper library locally.

## MVP Checks

- The app opens a native macOS window.
- The toolbar uses a transparent titlebar area and native material background.
- The default page is `https://www.apple.com`.
- Typing `https://example.com` navigates to that URL.
- Typing `swift cef browser` navigates to DuckDuckGo search.
- Back, Forward, Reload, and Stop update from CEF state.
- A bad domain shows a readable native error message.
```

- [ ] **Step 4: Run verification**

Run:

```bash
./scripts/test.sh
./scripts/build.sh
./scripts/build.sh --with-cef
```

Expected:

- Tests pass.
- Empty-host app builds.
- CEF app builds.
- `Build/NativeBrowser.app/Contents/Frameworks/Chromium Embedded Framework.framework` exists.
- `Build/NativeBrowser.app/Contents/Frameworks/NativeBrowser Helper.app` exists.

- [ ] **Step 5: Manual app verification**

Run:

```bash
open Build/NativeBrowser.app
```

Verify:

- The app opens one window.
- The default page loads.
- Address field navigation works with `https://example.com`.
- Search text works with `swift cef browser`.
- Back and Forward become enabled after navigation history exists.
- Reload starts a loading state.
- A bad domain displays a readable error.

- [ ] **Step 6: Commit polish and docs**

Run:

```bash
git add README.md Sources/NativeBrowser/UI/BrowserWindowController.swift Sources/NativeBrowser/UI/BrowserToolbarView.swift
git commit -m "Add browser MVP verification polish"
```

## Final Verification

Run:

```bash
git status --short
./scripts/test.sh
./scripts/build.sh
./scripts/build.sh --with-cef
```

Expected:

- `git status --short` is empty.
- `URLNormalizerTests passed`.
- `BrowserStateTests passed`.
- Empty-host `.app` builds.
- CEF `.app` builds.
