import AppKit

@MainActor
final class BrowserWindowController: NSWindowController, NSToolbarDelegate {

    // MARK: - Dependencies
    private let tabManager: TabManager
    private let bookmarksStore: BookmarksStore?
    private let readLaterStore: ReadLaterStore?

    // MARK: - Static toolbar item identifiers
    private enum Item {
        static let back      = NSToolbarItem.Identifier("back")
        static let forward   = NSToolbarItem.Identifier("forward")
        static let reload    = NSToolbarItem.Identifier("reload")
        static let address   = NSToolbarItem.Identifier("address")
        // Stub entry points (no backend yet — placeholder alerts).
        static let bookmark  = NSToolbarItem.Identifier("bookmark")
        static let readLater = NSToolbarItem.Identifier("readLater")
        static let newTab    = NSToolbarItem.Identifier("newtab")
        static let menu      = NSToolbarItem.Identifier("menu")
        static let summarize = NSToolbarItem.Identifier("summarize")
    }
    // v2 — bumped 2026-06-01 so macOS forgets the cached toolbar layout
    // and re-reads our toolbarDefaultItemIdentifiers (added Item.summarize).
    // Bump again if we add more default items or change the order.
    private let toolbarIdentifier = NSToolbar.Identifier("NativeBrowserMainToolbar.v3")

    // MARK: - Cached toolbar item references
    private var backItem: NSToolbarItem?
    private var forwardItem: NSToolbarItem?
    private var reloadItem: NSToolbarItem?
    private var bookmarkItem: NSToolbarItem?
    private var addressItem: AddressToolbarItem!

    // MARK: - Last-applied chrome state (anti-flicker)
    //
    // CEF pushes state callbacks (load progress, title, favicon, address)
    // many times per second during a navigation. `apply(_:)` used to
    // unconditionally re-assign every toolbar item's image / isEnabled
    // / title on each call — NSToolbarItem triggers a redraw on image
    // assignment regardless of whether the new image is "the same"
    // glyph as the old one, producing a visible flicker on the
    // back/forward/reload/bookmark icons during page loads.
    // We dedupe by remembering what we last wrote and only assigning
    // when something actually changed. Strings + Bool only — easy
    // Equatable compares, no risk of false-positive caching.
    private var lastTitle: String?
    private var lastBackEnabled: Bool?
    private var lastForwardEnabled: Bool?
    private var lastReloadSymbol: String?
    private var lastBookmarkEnabled: Bool?
    private var lastBookmarkSymbol: String?

    // MARK: - View management
    /// Maps tab ID → BrowserContainerView so we can show/hide on tab switch.
    private var tabViews: [UUID: NSView] = [:]
    /// Thin progress bar flush under the toolbar — driven by active tab state.
    private var progressBar: TopProgressBar!

    // MARK: - Misc
    private var keyMonitor: Any?

    // MARK: - Init

    init(tabManager: TabManager,
         bookmarksStore: BookmarksStore? = nil,
         readLaterStore: ReadLaterStore? = nil) {
        self.tabManager = tabManager
        self.bookmarksStore = bookmarksStore
        self.readLaterStore = readLaterStore

        let window = BrowserWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1180, height: 760),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.minSize = NSSize(width: 760, height: 480)
        window.title = "Native Browser"
        if #available(macOS 11.0, *) {
            window.toolbarStyle = .unified
            // Kill the hairline / shadow between toolbar and content.
            // Replaces the deprecated NSToolbar.showsBaselineSeparator path
            // (which macOS 15 ignores).
            window.titlebarSeparatorStyle = .none
        }
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        // Prevent macOS from inserting an automatic tab bar (a second toolbar
        // row underneath ours) when more than one window of the app is open.
        window.tabbingMode = .disallowed
        window.center()

        super.init(window: window)
        // BrowserWindow handles its own NSWindowDelegate (windowShouldClose /
        // windowWillClose). We just feed it the close/new tab closures.
        window.onCloseTab = { [weak self] in
            guard let self else { return }
            self.tabManager.closeTab(id: self.tabManager.activeTab.id)
        }
        window.onReload = { [weak self] in
            self?.reloadOrStop()
        }
        window.onNewTab = { [weak self] in
            self?.tabManager.createTab(url: "app://newtab")
        }
        window.onSummarize = { [weak self] in
            self?.summarizeCurrentPage()
        }
        configureToolbar()
        configureContent()
        bindTabManager()
        // Install the keyboard monitor in init — windowDidLoad() is not
        // reliably called for programmatic NSWindowController (no nib).
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self else { return event }
            return self.handleKeyDown(event)
        }
        wireNewtabMutations()
        // Best-effort passive weather refresh on launch — won't prompt for
        // location if it's not already authorized. First-time auth flow
        // runs through the chip click → /weather/refresh → forceRefresh.
        Task { await WeatherStore.shared.passiveRefreshIfAuthorized() }
    }

    required init?(coder: NSCoder) { nil }

    // Notifications fired from AppSchemeHandler when the newtab page hits a
    // mutation endpoint (delete-bookmark / delete-readlater / toggle-readlater).
    // We add observers in init's tail (via wireNewtabMutations) and route to
    // the matching store. queue: .main keeps callbacks on the main thread.
    @MainActor
    private func wireNewtabMutations() {
        let nc = NotificationCenter.default
        nc.addObserver(forName: .init("NBDeleteBookmark"), object: nil, queue: .main) { [weak self] note in
            guard let url = note.userInfo?["url"] as? String else { return }
            MainActor.assumeIsolated { self?.bookmarksStore?.remove(url: url) }
        }
        nc.addObserver(forName: .init("NBDeleteReadLater"), object: nil, queue: .main) { [weak self] note in
            guard let url = note.userInfo?["url"] as? String else { return }
            MainActor.assumeIsolated { self?.readLaterStore?.remove(url: url) }
        }
        nc.addObserver(forName: .init("NBToggleReadLater"), object: nil, queue: .main) { [weak self] note in
            guard let url = note.userInfo?["url"] as? String,
                  let store = self?.readLaterStore else { return }
            MainActor.assumeIsolated {
                // Find current is_read and flip
                let current = store.all().first(where: { $0.url == url })?.isRead ?? false
                store.setRead(url: url, !current)
            }
        }
        // Weather chip clicked / first-load on newtab → force fetch.
        // WeatherStore writes the snapshot to disk on success, frontend
        // re-fetches /weather.json after a short delay (see weather JS).
        nc.addObserver(forName: .init("NBRefreshWeather"), object: nil, queue: .main) { _ in
            // queue: .main delivers on the main thread, but the closure is
            // typed as a plain `@Sendable () -> Void`, not @MainActor — so
            // jump into a MainActor Task explicitly. (Other observers in
            // this method use MainActor.assumeIsolated for sync work; we
            // can't, because forceRefresh() is async.)
            Task { @MainActor in
                await WeatherStore.shared.forceRefresh()
            }
        }
    }

    override func close() {
        NSLog("BrowserWindowController.close")
        if let m = keyMonitor { NSEvent.removeMonitor(m); keyMonitor = nil }
        for tab in tabManager.tabs { tab.browserHost.close() }
        super.close()
    }

    // Window-close handling lives in BrowserWindow (NSWindowDelegate +
    // close() override) — Chromium can call several close-related APIs
    // that bypass the controller-level delegate.

    // MARK: - Keyboard shortcuts

    private func handleKeyDown(_ event: NSEvent) -> NSEvent? {
        guard event.modifierFlags.contains(.command) else { return event }
        // Plain-Cmd shortcuts only. Skip if any other modifier is held
        // (Shift/Option/Ctrl) so we don't shadow things like ⌘⇧W.
        let other: NSEvent.ModifierFlags = [.shift, .option, .control]
        guard event.modifierFlags.intersection(other).isEmpty else { return event }

        switch event.charactersIgnoringModifiers?.lowercased() {
        case "l":
            expandAddressBar()
            return nil
        case "t":
            tabManager.createTab(url: "app://newtab")
            return nil
        case "w":
            // Always consume — even when only one tab is open, swallow the
            // event so the system's default performClose: doesn't kill the
            // window. (closeTab is a no-op for the last tab by design.)
            tabManager.closeTab(id: tabManager.activeTab.id)
            return nil
        case "r":
            // Reload current tab. reloadOrStop also handles in-flight loads
            // (becomes a stop) — matches what the toolbar ↻ button does.
            reloadOrStop()
            return nil
        default:
            if let chars = event.charactersIgnoringModifiers,
               let digit = chars.first?.wholeNumberValue,
               digit >= 1 && digit <= 9 {
                let idx = digit - 1
                if idx < tabManager.tabs.count {
                    tabManager.activateTab(id: tabManager.tabs[idx].id)
                }
                return nil
            }
            return event
        }
    }

    // MARK: - AI page summarize (Cmd+Shift+S)

    /// Cancels the in-flight summarize Task when the user fires Cmd+Shift+S
    /// again or switches tabs. Without this, a slow LLM stream from a
    /// previously-viewed tab would keep dribbling into the panel.
    private var summarizeTask: Task<Void, Never>?

    /// Menu action target: AI → Summarize Page (Cmd+Shift+S). NSApp's
    /// menu dispatch finds this on the first responder chain. Forwards
    /// to the private flow; `sender` ignored.
    @objc func summarizePage(_ sender: Any?) {
        summarizeCurrentPage()
    }

    /// Triggered by BrowserWindow.onSummarize. Pipeline:
    ///   1. snapshot the active tab (so a mid-flight tab switch can't
    ///      mis-attribute the result)
    ///   2. CefFrame::GetText → page text on main actor
    ///   3. POST to zhiwenai.cc Chat Completions (stream=true)
    ///   4. each SSE chunk → SummaryPanel.appendChunk
    private func summarizeCurrentPage() {
        // Cancel any prior in-flight summarize. AsyncStream's onTermination
        // tears down the underlying URLSession task too.
        summarizeTask?.cancel()

        let tab = tabManager.activeTab
        let host = tab.browserHost as? ChromiumBrowserHost
        guard let host else {
            // Empty/stub host (no CEF). Nothing to summarize.
            NSLog("summarizeCurrentPage: non-Chromium host, ignoring")
            return
        }

        SummaryPanel.shared.showAndReset(anchoredTo: window)

        summarizeTask = Task { [weak self] in
            guard let self else { return }

            // Step 1: extract
            let raw = await host.extractPageText()
            if Task.isCancelled { return }
            guard let text = raw, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                SummaryPanel.shared.setStatus("没拿到页面文字（页面可能还没加载完？）")
                return
            }
            let charCount = text.count
            SummaryPanel.shared.setStatus("正在生成摘要（\(charCount.formatted()) 字）…")

            // Step 2 + 3: stream
            var receivedAny = false
            for await chunk in SummaryService.summarize(pageText: text) {
                if Task.isCancelled { break }
                if !receivedAny {
                    receivedAny = true
                    SummaryPanel.shared.setStatus(nil)
                }
                SummaryPanel.shared.appendChunk(chunk)
            }
            if !receivedAny && !Task.isCancelled {
                SummaryPanel.shared.setStatus("LLM 没返回内容")
            }
        }
    }

    // MARK: - Menu actions (File menu backup path)

    @objc func newTabFromMenu(_ sender: Any?) {
        tabManager.createTab(url: "app://newtab")
    }

    @objc func closeTabFromMenu(_ sender: Any?) {
        tabManager.closeTab(id: tabManager.activeTab.id)
    }

    // MARK: - Toolbar setup

    private func configureToolbar() {
        let toolbar = NSToolbar(identifier: toolbarIdentifier)
        toolbar.delegate = self
        toolbar.displayMode = .iconOnly
        toolbar.allowsUserCustomization = false
        toolbar.showsBaselineSeparator = false
        window?.toolbar = toolbar

        // Force-add the summarize button defensively. NSToolbar can pick
        // up a cached layout (keyed on identifier) from the user defaults
        // database; if anyone built this app before Item.summarize was
        // added, the cached layout silently omits it. Setting toolbar
        // *after* default-items are inserted by AppKit, then immediately
        // inserting our item if missing, makes this robust.
        DispatchQueue.main.async {
            if !toolbar.items.contains(where: { $0.itemIdentifier == Item.summarize }) {
                let insertAt = toolbar.items.firstIndex(where: { $0.itemIdentifier == Item.bookmark })
                    ?? toolbar.items.count
                toolbar.insertItem(withItemIdentifier: Item.summarize, at: insertAt)
                NSLog("toolbar: force-inserted Item.summarize at %d", insertAt)
            }
        }
    }

    // Default layout:
    //   [←][→][↻]  flex  [address]  flex  [★][📑][+][⋯]
    // At runtime reconcileToolbar inserts pills to the left of address / active-pill.
    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [Item.back, Item.forward, Item.reload, Item.summarize,
         .flexibleSpace,
         Item.address,
         .flexibleSpace,
         Item.bookmark, Item.readLater,
         Item.newTab, Item.menu]
    }

    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        var ids: [NSToolbarItem.Identifier] = [
            .flexibleSpace,
            Item.back, Item.forward, Item.reload,
            Item.address,
            Item.summarize,
            Item.bookmark, Item.readLater,
            Item.newTab, Item.menu
        ]
        // All tabs may appear as pills (including active tab when collapsed)
        for tab in tabManager.tabs {
            ids.append(pillIdentifier(for: tab.id))
        }
        return ids
    }

    func toolbar(_ toolbar: NSToolbar,
                 itemForItemIdentifier itemIdentifier: NSToolbarItem.Identifier,
                 willBeInsertedIntoToolbar flag: Bool) -> NSToolbarItem? {
        if itemIdentifier.rawValue.hasPrefix("tab-") {
            let uuidStr = String(itemIdentifier.rawValue.dropFirst(4))
            guard let uuid = UUID(uuidString: uuidStr),
                  let tab = tabManager.tabs.first(where: { $0.id == uuid }) else { return nil }
            let item = TabPillItem(itemIdentifier: itemIdentifier, tab: tab)
            item.onActivate = { [weak self] in
                guard let self else { return }
                if self.tabManager.activeTab.id == uuid {
                    // Active pill: first click focuses the page, second click
                    // (when page already has focus) expands the address bar.
                    self.handleActivePillClick()
                } else {
                    self.tabManager.activateTab(id: uuid)
                }
            }
            item.onClose = { [weak self] in self?.tabManager.closeTab(id: uuid) }
            return item
        }
        switch itemIdentifier {
        case Item.back:
            backItem = makeNativeItem(id: itemIdentifier, symbol: "chevron.backward",
                                      label: "Back", action: #selector(goBack))
            return backItem
        case Item.forward:
            forwardItem = makeNativeItem(id: itemIdentifier, symbol: "chevron.forward",
                                         label: "Forward", action: #selector(goForward))
            return forwardItem
        case Item.reload:
            reloadItem = makeNativeItem(id: itemIdentifier, symbol: "arrow.clockwise",
                                        label: "Reload", action: #selector(reloadOrStop))
            return reloadItem
        case Item.address:
            return makeAddressItem()
        case Item.summarize:
            // ✨ sparkles — same icon Apple uses for Writing Tools / Apple
            // Intelligence in macOS 15. Clicking has the same effect as
            // ⌘⇧S or the AI → Summarize Page menu item.
            NSLog("toolbar: instantiating Item.summarize (sparkles button)")
            return makeNativeItem(id: itemIdentifier, symbol: "sparkles",
                                  label: "AI 摘要", action: #selector(summarizePage(_:)))
        case Item.bookmark:
            bookmarkItem = makeNativeItem(id: itemIdentifier, symbol: "star",
                                          label: "收藏", action: #selector(openBookmarks))
            return bookmarkItem
        case Item.readLater:
            return makeNativeItem(id: itemIdentifier, symbol: "bookmark",
                                  label: "稍后阅读", action: #selector(openReadLater))
        case Item.newTab:
            return makeNativeItem(id: itemIdentifier, symbol: "plus",
                                  label: "New Tab", action: #selector(openNewTab))
        case Item.menu:
            return makeMenuItem()
        default:
            return nil
        }
    }

    // MARK: - Toolbar item factories

    private func makeNativeItem(id: NSToolbarItem.Identifier,
                                symbol: String,
                                label: String,
                                action: Selector) -> NSToolbarItem {
        let item = NSToolbarItem(itemIdentifier: id)
        item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: label)
        item.label = label
        item.toolTip = label
        item.target = self
        item.action = action
        item.isBordered = true
        return item
    }

    private func makeMenuItem() -> NSToolbarItem {
        let menu = NSMenu()
        menu.addItem(withTitle: "设为默认浏览器",
                     action: #selector(setAsDefaultBrowser),
                     keyEquivalent: "")
        menu.addItem(NSMenuItem.separator())
        menu.addItem(withTitle: "About NativeBrowser",
                     action: #selector(showAbout), keyEquivalent: "")
        menu.addItem(NSMenuItem.separator())
        menu.addItem(withTitle: "Quit NativeBrowser",
                     action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        let item = NSMenuToolbarItem(itemIdentifier: Item.menu)
        item.image = NSImage(systemSymbolName: "ellipsis", accessibilityDescription: "Menu")
        item.label = "Menu"
        item.toolTip = "Menu"
        item.menu = menu
        item.showsIndicator = false
        item.isBordered = true
        return item
    }

    private func makeAddressItem() -> NSToolbarItem {
        let item = AddressToolbarItem(itemIdentifier: Item.address)
        item.label = "Address"
        item.toolTip = "输入网址或开始搜索"
        item.onSubmit = { [weak self] text in
            guard let self else { return }
            guard let url = URLNormalizer.normalize(text) else { return }
            let activeTab = self.tabManager.activeTab
            activeTab.browserHost.load(url)
            // Hand focus to the page. Reason #1: ends search-field editing so
            // addressItem.currentEditor() == nil — that's the guard the
            // post-load auto-collapse in handleTabStateChanged(id:) checks.
            // Without this, typing a URL + Enter in a fresh tab never collapses
            // to a pill because the editor sticks around through page load.
            // Reason #2: keys/scroll go to the page, not the chrome.
            self.window?.makeFirstResponder(activeTab.browserHost.view)
        }
        // Suggestions popover intentionally not wired — will be reworked later.
        addressItem = item
        return item
    }

    // MARK: - Content layout

    private func configureContent() {
        guard let window, let contentView = window.contentView else { return }
        // Deliberately do NOT set contentView.wantsLayer here. Forcing a
        // backing layer on the contentView made a grey band visible just
        // below the toolbar in some macOS Tahoe configurations (the layer's
        // own backing painted through before CEF's child surface mounted).
        for tab in tabManager.tabs {
            addTabView(tab.browserHost.view, id: tab.id,
                       isActive: tab.id == tabManager.activeTab.id)
        }
        // Progress bar overlay — added last so it stays on top of tab views.
        progressBar = TopProgressBar(frame: .zero)
        progressBar.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(progressBar)
        let topAnchor: NSLayoutYAxisAnchor =
            (window.contentLayoutGuide as? NSLayoutGuide)?.topAnchor ?? contentView.topAnchor
        NSLayoutConstraint.activate([
            progressBar.topAnchor.constraint(equalTo: topAnchor),
            progressBar.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
            progressBar.trailingAnchor.constraint(equalTo: contentView.trailingAnchor),
            progressBar.heightAnchor.constraint(equalToConstant: 2),
        ])
    }

    private func addTabView(_ view: NSView, id: UUID, isActive: Bool) {
        guard let window, let contentView = window.contentView else { return }
        view.translatesAutoresizingMaskIntoConstraints = false
        view.isHidden = !isActive
        // Insert below the progress bar so it stays on top.
        if let bar = progressBar {
            contentView.addSubview(view, positioned: .below, relativeTo: bar)
        } else {
            contentView.addSubview(view)
        }
        tabViews[id] = view

        // Anchor below the toolbar. BrowserContainerView's layout() override
        // makes sure the CEF child view actually fills our bounds, so this
        // anchor no longer leaves a visible band above the page content.
        let topAnchor: NSLayoutYAxisAnchor =
            (window.contentLayoutGuide as? NSLayoutGuide)?.topAnchor ?? contentView.topAnchor
        NSLayoutConstraint.activate([
            view.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
            view.trailingAnchor.constraint(equalTo: contentView.trailingAnchor),
            view.topAnchor.constraint(equalTo: topAnchor),
            view.bottomAnchor.constraint(equalTo: contentView.bottomAnchor),
        ])
    }

    // MARK: - TabManager binding

    private func bindTabManager() {
        tabManager.onTabsChanged     = { [weak self] in self?.handleTabsChanged() }
        tabManager.onActiveTabChanged = { [weak self] in self?.handleActiveTabChanged() }
        tabManager.onTabStateChanged  = { [weak self] id in self?.handleTabStateChanged(id: id) }
        apply(tabManager.activeTab.state)
    }

    private func handleTabsChanged() {
        let existingIDs = Set(tabViews.keys)
        for tab in tabManager.tabs where !existingIDs.contains(tab.id) {
            addTabView(tab.browserHost.view, id: tab.id,
                       isActive: tab.id == tabManager.activeTab.id)
        }
        let liveIDs = Set(tabManager.tabs.map { $0.id })
        for (id, view) in tabViews where !liveIDs.contains(id) {
            view.removeFromSuperview()
            tabViews.removeValue(forKey: id)
        }
        syncTabViewVisibility()
        reconcileToolbar()
    }

    private func handleActiveTabChanged() {
        syncTabViewVisibility()
        apply(tabManager.activeTab.state)
        reconcileToolbar()
        // Direct focus to the right thing for the now-active tab.
        let activeTab = tabManager.activeTab
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            if activeTab.isAddressExpanded {
                self.addressItem?.focusForEditing()
            } else {
                // Collapsed tab → focus the webview so the page can take keys.
                // This is also what makes the next active-pill click expand the
                // address bar (focus check inside handleActivePillClick).
                self.window?.makeFirstResponder(activeTab.browserHost.view)
            }
        }
    }

    private func handleTabStateChanged(id: UUID) {
        guard let tab = tabManager.tabs.first(where: { $0.id == id }) else { return }
        let toolbar = window?.toolbar

        if id == tabManager.activeTab.id {
            apply(tab.state)

            // Auto-collapse: fire ONLY when a real http/https page finishes loading.
            // Guarding on http/https (not just !app://) prevents false triggers when
            // CEF reports intermediate URLs like "about:blank" during custom-scheme loads.
            let url = tab.state.displayURL
            let isRealWebPage = url.hasPrefix("https://") || url.hasPrefix("http://")
            if tab.wasLoading && !tab.state.isLoading,
               tab.isAddressExpanded,
               addressItem?.currentEditor() == nil,
               isRealWebPage {
                tabManager.setAddressExpanded(false, for: id)
                // setAddressExpanded fires onTabStateChanged again, which will
                // hit the structural-mismatch branch below and call reconcileToolbar.
                return
            }

            // Reconcile only when the toolbar structure is out of sync with the
            // tab's expand state. Avoids thrashing pills on every title/URL update.
            let addressInToolbar = toolbar?.items.contains { $0.itemIdentifier == Item.address } ?? false
            if addressInToolbar != tab.isAddressExpanded {
                reconcileToolbar()
            } else if !tab.isAddressExpanded {
                // Active tab is collapsed; update its pill content in-place.
                let pillID = pillIdentifier(for: id)
                (toolbar?.items.first { $0.itemIdentifier == pillID } as? TabPillItem)?
                    .configure(with: tab)
            }
            // If addressInToolbar == isAddressExpanded == true:
            // apply() already pushed the new URL/title into addressItem; nothing structural to do.

        } else {
            // Inactive tab: update its pill content in-place.
            let pillID = pillIdentifier(for: id)
            (toolbar?.items.first { $0.itemIdentifier == pillID } as? TabPillItem)?
                .configure(with: tab)
        }
    }

    // MARK: - Address bar expand / collapse

    private func expandAddressBar() {
        tabManager.setAddressExpanded(true, for: tabManager.activeTab.id)
        DispatchQueue.main.async { [weak self] in
            self?.addressItem?.focusForEditing()
        }
    }

    /// Active-pill click handler. First click focuses the page; subsequent
    /// click (while page already has focus) expands the address bar.
    private func handleActivePillClick() {
        let webview = tabManager.activeTab.browserHost.view
        if isFocusInside(webview) {
            // Page already focused → second click expands the address bar
            expandAddressBar()
        } else {
            // Hand focus to the page so keys & scroll go there
            window?.makeFirstResponder(webview)
        }
    }

    /// Is the window's first responder this view or one of its descendants?
    /// Walks responder chain because CEF/child views may sit several levels deep.
    private func isFocusInside(_ view: NSView) -> Bool {
        guard let fr = window?.firstResponder as? NSView else { return false }
        var node: NSView? = fr
        while let n = node {
            if n === view { return true }
            node = n.superview
        }
        return false
    }

    // MARK: - Helpers

    private func syncTabViewVisibility() {
        let activeID = tabManager.activeTab.id
        for (id, view) in tabViews { view.isHidden = (id != activeID) }
    }

    /// Reconcile the toolbar so that tabs occupy positions in **creation
    /// order**. The active tab keeps its slot — it just renders differently
    /// (address bar when expanded, active pill when collapsed) instead of
    /// jumping to the end of the row when activated.
    ///
    /// Tabs `[A, B, C]`, active = `B`, expanded:
    ///     `… flex  [A pill] [address bar (B)] [C pill]  flex …`
    /// Tabs `[A, B, C]`, active = `B`, collapsed:
    ///     `… flex  [A pill] [B active pill] [C pill]  flex …`
    private func reconcileToolbar() {
        guard let toolbar = window?.toolbar else { return }

        let activeIdx  = tabManager.activeIndex
        let activeTab  = tabManager.activeTab
        let isExpanded = activeTab.isAddressExpanded
        let allTabs    = tabManager.tabs

        // ── Step 1: remove every dynamic item (pills + address bar) ────────
        // We re-insert them in the right slots below. Removing the address
        // bar is OK because its closures reference tabManager.activeTab,
        // which resolves at tap time, and we re-cache the reference after
        // re-insertion.
        let removable = toolbar.items.enumerated()
            .filter { e in
                e.element.itemIdentifier.rawValue.hasPrefix("tab-") ||
                e.element.itemIdentifier == Item.address
            }
            .map { $0.offset }
            .reversed()
        for i in removable { toolbar.removeItem(at: i) }

        // ── Step 2: insert items at the centre slot (between the two flex
        // spaces), one per tab in creation order. ─────────────────────────
        var insertIdx = rightFlexIndex(in: toolbar)

        for (i, tab) in allTabs.enumerated() {
            if i == activeIdx && isExpanded {
                // Active + expanded: address bar takes this slot
                toolbar.insertItem(withItemIdentifier: Item.address, at: insertIdx)
                if let item = toolbar.items.first(where: { $0.itemIdentifier == Item.address })
                    as? AddressToolbarItem {
                    addressItem = item
                    // NSToolbar may have just created a fresh item via the
                    // delegate — its stringValue starts empty. Re-seed it
                    // from the active tab's state so a tab-switch never
                    // leaves the bar blank. Skip if the field is being
                    // edited (would clobber the user's typed query).
                    if item.currentEditor() == nil {
                        item.stringValue = addressBarText(for: tab.state)
                    }
                }
            } else {
                // Either inactive, or active-collapsed → pill
                insertPill(for: tab, at: insertIdx, in: toolbar)
            }
            insertIdx += 1
        }

        // Keep address bar text in sync for the next expansion when collapsed
        if !isExpanded {
            addressItem?.stringValue = addressBarText(for: activeTab.state)
        }
    }

    /// Text shown in the address bar for a given tab state.
    ///
    /// Internal `app://` pages (newtab, future settings/history pages) show
    /// **nothing** — that lets the placeholder ("输入网址或开始搜索") come
    /// through, which is exactly the Safari/Chrome new-tab UX. The user
    /// shouldn't see `app://newtab/` staring back at them when they expand
    /// the bar to type a URL.
    private func addressBarText(for state: BrowserState) -> String {
        state.displayURL.hasPrefix("app://") ? "" : state.displayURL
    }

    /// Insert a tab pill into the toolbar AND refresh its content + callbacks.
    ///
    /// NSToolbar caches items by identifier — once a pill for a given tab has
    /// been created, removing and re-inserting it will return the same instance
    /// (no second call to the delegate). That cached instance still holds the
    /// title/favicon from when it was first configured, so we must re-apply
    /// current tab data after every insertion to keep pills from showing stale
    /// content (the "tabs 串行" symptom).
    private func insertPill(for tab: TabItem, at idx: Int, in toolbar: NSToolbar) {
        let pillID = pillIdentifier(for: tab.id)
        toolbar.insertItem(withItemIdentifier: pillID, at: idx)
        guard let pill = toolbar.items.first(where: { $0.itemIdentifier == pillID }) as? TabPillItem
        else { return }
        pill.configure(with: tab)
        // Re-bind closures too, in case a cached pill carries stale capture
        // (e.g. self gone, or pointing at the wrong window controller).
        let uuid = tab.id
        pill.onActivate = { [weak self] in
            guard let self else { return }
            if self.tabManager.activeTab.id == uuid {
                self.handleActivePillClick()
            } else {
                self.tabManager.activateTab(id: uuid)
            }
        }
        pill.onClose = { [weak self] in self?.tabManager.closeTab(id: uuid) }
    }

    /// Index of the SECOND flexible space — the one that marks the right
    /// boundary of the centre group (address bar / tab pills). The first
    /// flex sits between the nav buttons and the centre; the second sits
    /// between the centre and the right toolbar group (bookmark, readLater,
    /// newTab, menu). Pills + the address bar live between these two
    /// flexes; inserting at the second flex's position drops them right
    /// where the centre group ends.
    ///
    /// Was previously "flex immediately before Item.newTab", but once we
    /// added bookmark/readLater between the centre flex and newTab, that
    /// heuristic broke and pulled the pills into the right group — visible
    /// as the toolbar collapsing into one merged pill.
    private func rightFlexIndex(in toolbar: NSToolbar) -> Int {
        var seen = 0
        for (i, item) in toolbar.items.enumerated() {
            if item.itemIdentifier == .flexibleSpace {
                seen += 1
                if seen == 2 { return i }
            }
        }
        return toolbar.items.count
    }

    private func pillIdentifier(for tabID: UUID) -> NSToolbarItem.Identifier {
        NSToolbarItem.Identifier("tab-\(tabID.uuidString)")
    }

    private func apply(_ state: BrowserState) {
        // Memoize every chrome write — see lastTitle/etc. doc above.
        // CEF fires state callbacks at ~10-30Hz during page load and even
        // re-assigning the same NSImage instance triggers an NSToolbarItem
        // redraw, which is the flicker source.
        let newTitle = state.title.isEmpty ? "Native Browser" : state.title
        if lastTitle != newTitle {
            window?.title = newTitle
            lastTitle = newTitle
        }
        if lastBackEnabled != state.canGoBack {
            backItem?.isEnabled = state.canGoBack
            lastBackEnabled = state.canGoBack
        }
        if lastForwardEnabled != state.canGoForward {
            forwardItem?.isEnabled = state.canGoForward
            lastForwardEnabled = state.canGoForward
        }
        let reloadSymbol = state.isLoading ? "xmark" : "arrow.clockwise"
        if lastReloadSymbol != reloadSymbol {
            reloadItem?.image = NSImage(systemSymbolName: reloadSymbol,
                                        accessibilityDescription: "Reload")
            lastReloadSymbol = reloadSymbol
        }
        if addressItem?.currentEditor() == nil {
            let text = addressBarText(for: state)
            if addressItem?.stringValue != text {
                addressItem?.stringValue = text
            }
        }
        refreshBookmarkButton()
        updateProgressBar(state)
    }

    /// Drive the top progress bar from the active tab's load state. Skips
    /// app:// pages — those load instantly and a flash would be noise.
    private func updateProgressBar(_ state: BrowserState) {
        guard let bar = progressBar else { return }
        if state.displayURL.hasPrefix("app://") || state.displayURL.isEmpty {
            bar.hide()
            return
        }
        if state.isLoading {
            bar.show()
            if let p = state.loadingProgress { bar.setProgress(p) }
        } else {
            bar.hide()
        }
    }

    // MARK: - Toolbar actions

    @objc private func goBack()       { tabManager.activeTab.browserHost.goBack() }
    @objc private func goForward()    { tabManager.activeTab.browserHost.goForward() }
    @objc private func reloadOrStop() {
        if tabManager.activeTab.state.isLoading {
            tabManager.activeTab.browserHost.stopLoading()
        } else {
            tabManager.activeTab.browserHost.reload()
        }
    }
    @objc private func openNewTab() {
        tabManager.createTab(url: "app://newtab")
    }

    // MARK: - Bookmark / read-later actions

    @objc private func openBookmarks() {
        guard let store = bookmarksStore,
              let (url, title) = currentSavableTarget() else { return }
        let favicon = tabManager.activeTab.faviconURL ?? ""
        if store.contains(url: url) {
            store.remove(url: url)
        } else {
            store.add(url: url, title: title, faviconURL: favicon)
        }
        refreshBookmarkButton()
    }

    @objc private func openReadLater() {
        guard let store = readLaterStore,
              let (url, title) = currentSavableTarget() else { return }
        let favicon = tabManager.activeTab.faviconURL ?? ""
        store.add(url: url, title: title, faviconURL: favicon)
    }

    /// Active tab's URL + title if it's a real navigable URL we'd save —
    /// skips empty state and our own app:// scheme pages.
    private func currentSavableTarget() -> (url: String, title: String)? {
        let tab = tabManager.activeTab
        let url = tab.state.displayURL
        guard !url.isEmpty,
              !url.hasPrefix("app://"),
              !url.hasPrefix("about:") else { return nil }
        let title = tab.state.title.isEmpty ? url : tab.state.title
        return (url, title)
    }

    /// Swap the bookmark button's icon between outline / filled to mirror
    /// whether the active tab's URL is already bookmarked. Disabled when
    /// there's nothing savable (newtab, blank).
    ///
    /// Memoized via lastBookmarkEnabled / lastBookmarkSymbol: this gets
    /// called from `apply(_:)` which itself fires on every CEF state push
    /// (10-30Hz during navigation). Unconditional image re-assignment
    /// here was the most visible source of the toolbar icon flicker.
    private func refreshBookmarkButton() {
        let target = currentSavableTarget()
        let isBookmarked = target.map { bookmarksStore?.contains(url: $0.url) ?? false } ?? false
        let symbol = isBookmarked ? "star.fill" : "star"
        let enabled = target != nil
        if lastBookmarkEnabled != enabled {
            bookmarkItem?.isEnabled = enabled
            lastBookmarkEnabled = enabled
        }
        if lastBookmarkSymbol != symbol {
            bookmarkItem?.image = NSImage(systemSymbolName: symbol,
                                          accessibilityDescription: "收藏")
            lastBookmarkSymbol = symbol
        }
    }

    /// Called by AppDelegate.application(_:open:) when the system or another
    /// app hands us a URL (e.g. user clicked a link in Mail with us set as
    /// default browser).
    ///
    /// Two flows to handle:
    ///   • Cold launch: `applicationDidFinishLaunching` just spawned a fresh
    ///     newtab, and now AppKit calls us with the external URL. Without
    ///     special-casing this we end up with TWO tabs — the empty newtab
    ///     and the real URL. Reuse the newtab in that case so users see
    ///     only the page they actually clicked.
    ///   • Warm app: append a new collapsed tab; don't disturb whatever
    ///     the user is doing in the current tab.
    func openExternalURL(_ url: String) {
        let active = tabManager.activeTab
        let isFreshNewtab = tabManager.tabs.count == 1
            && active.state.displayURL.hasPrefix("app://newtab")
            && !active.state.isLoading
        if isFreshNewtab {
            active.browserHost.load(url)
            // Collapse the address bar so the loading URL replaces the
            // expanded "输入网址或开始搜索" bar — matches the post-load UX.
            tabManager.setAddressExpanded(false, for: active.id)
        } else {
            tabManager.createTab(url: url, expanded: false)
        }
    }

    /// Pop the system "do you want to make NativeBrowser your default
    /// browser?" sheet for both http and https. The user must still confirm
    /// in the OS-level dialog — macOS doesn't let an app silently take the
    /// default. Modern API (replaces the deprecated LSSetDefaultHandler).
    @objc private func setAsDefaultBrowser() {
        let url = Bundle.main.bundleURL
        let ws  = NSWorkspace.shared
        // Set http first; if the user confirms, queue https right after.
        // macOS shows one dialog per scheme — chaining keeps that
        // friction visible but unavoidable per Apple's UX rules.
        ws.setDefaultApplication(at: url, toOpenURLsWithScheme: "http") { [weak self] err1 in
            if let err1 {
                NSLog("[default-browser] http failed: %@", String(describing: err1))
                Task { @MainActor in
                    self?.showDefaultBrowserResult(success: false, error: err1)
                }
                return
            }
            ws.setDefaultApplication(at: url, toOpenURLsWithScheme: "https") { [weak self] err2 in
                Task { @MainActor in
                    self?.showDefaultBrowserResult(success: err2 == nil, error: err2)
                }
            }
        }
    }

    @MainActor
    private func showDefaultBrowserResult(success: Bool, error: Error?) {
        let alert = NSAlert()
        if success {
            alert.messageText = "已设为默认浏览器"
            alert.informativeText = "之后系统打开的链接都会在 NativeBrowser 里打开。"
            alert.alertStyle = .informational
        } else {
            alert.messageText = "设置失败"
            alert.informativeText = error?.localizedDescription
                ?? "macOS 拒绝了请求 — 可能你已在系统弹窗里点了取消, 或当前 App 没有签名。"
            alert.alertStyle = .warning
        }
        alert.runModal()
    }

    @objc private func showAbout() {
        let a = NSAlert()
        a.messageText = "NativeBrowser"
        a.informativeText = "Chromium via CEF in child-window mode. Swift/AppKit chrome."
        a.alertStyle = .informational
        a.runModal()
    }
}
