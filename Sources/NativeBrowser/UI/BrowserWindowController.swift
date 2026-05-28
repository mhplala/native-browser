import AppKit

@MainActor
final class BrowserWindowController: NSWindowController, NSToolbarDelegate {

    // MARK: - Dependencies
    private let tabManager: TabManager

    // MARK: - Static toolbar item identifiers
    private enum Item {
        static let back      = NSToolbarItem.Identifier("back")
        static let forward   = NSToolbarItem.Identifier("forward")
        static let reload    = NSToolbarItem.Identifier("reload")
        static let address   = NSToolbarItem.Identifier("address")
        // Stub entry points for the newtab features (no backend yet — these
        // just announce themselves so the visual landing pad is in place).
        static let bookmark  = NSToolbarItem.Identifier("bookmark")
        static let readLater = NSToolbarItem.Identifier("readLater")
        static let notes     = NSToolbarItem.Identifier("notes")
        static let weather   = NSToolbarItem.Identifier("weather")
        static let feed      = NSToolbarItem.Identifier("feed")
        static let newTab    = NSToolbarItem.Identifier("newtab")
        static let menu      = NSToolbarItem.Identifier("menu")
    }
    private let toolbarIdentifier = NSToolbar.Identifier("NativeBrowserMainToolbar")

    // MARK: - Cached toolbar item references
    private var backItem: NSToolbarItem?
    private var forwardItem: NSToolbarItem?
    private var reloadItem: NSToolbarItem?
    private var addressItem: AddressToolbarItem!

    // MARK: - View management
    /// Maps tab ID → BrowserContainerView so we can show/hide on tab switch.
    private var tabViews: [UUID: NSView] = [:]

    // MARK: - Misc
    private var keyMonitor: Any?

    // MARK: - Init

    init(tabManager: TabManager) {
        self.tabManager = tabManager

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
        window.onNewTab = { [weak self] in
            self?.tabManager.createTab(url: "app://newtab")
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
    }

    required init?(coder: NSCoder) { nil }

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
    }

    // Default layout:
    //   [←][→][↻]  flex  [address]  flex  [★][📑][✏️][☀][📰][+][⋯]
    // At runtime reconcileToolbar inserts pills to the left of address / active-pill.
    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [Item.back, Item.forward, Item.reload,
         .flexibleSpace,
         Item.address,
         .flexibleSpace,
         Item.bookmark, Item.readLater, Item.notes, Item.weather, Item.feed,
         Item.newTab, Item.menu]
    }

    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        var ids: [NSToolbarItem.Identifier] = [
            .flexibleSpace,
            Item.back, Item.forward, Item.reload,
            Item.address,
            Item.bookmark, Item.readLater, Item.notes, Item.weather, Item.feed,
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
        case Item.bookmark:
            return makeNativeItem(id: itemIdentifier, symbol: "star",
                                  label: "收藏", action: #selector(openBookmarks))
        case Item.readLater:
            return makeNativeItem(id: itemIdentifier, symbol: "bookmark",
                                  label: "稍后阅读", action: #selector(openReadLater))
        case Item.notes:
            return makeNativeItem(id: itemIdentifier, symbol: "square.and.pencil",
                                  label: "笔记", action: #selector(openNotes))
        case Item.weather:
            return makeNativeItem(id: itemIdentifier, symbol: "sun.max",
                                  label: "天气", action: #selector(openWeather))
        case Item.feed:
            return makeNativeItem(id: itemIdentifier, symbol: "newspaper",
                                  label: "今日精选", action: #selector(openFeed))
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
        menu.addItem(withTitle: "About NativeBrowser", action: #selector(showAbout), keyEquivalent: "")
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
        guard let contentView = window?.contentView else { return }
        // Deliberately do NOT set contentView.wantsLayer here. Forcing a
        // backing layer on the contentView made a grey band visible just
        // below the toolbar in some macOS Tahoe configurations (the layer's
        // own backing painted through before CEF's child surface mounted).
        for tab in tabManager.tabs {
            addTabView(tab.browserHost.view, id: tab.id,
                       isActive: tab.id == tabManager.activeTab.id)
        }
    }

    private func addTabView(_ view: NSView, id: UUID, isActive: Bool) {
        guard let window, let contentView = window.contentView else { return }
        view.translatesAutoresizingMaskIntoConstraints = false
        view.isHidden = !isActive
        contentView.addSubview(view)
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

    /// Index of the flexible space that sits immediately before Item.newTab.
    /// Falls back to the position of Item.newTab itself if no flex space precedes it.
    private func rightFlexIndex(in toolbar: NSToolbar) -> Int {
        guard let newTabIdx = toolbar.items.firstIndex(where: { $0.itemIdentifier == Item.newTab })
        else { return toolbar.items.count }
        if newTabIdx > 0, toolbar.items[newTabIdx - 1].itemIdentifier == .flexibleSpace {
            return newTabIdx - 1
        }
        return newTabIdx
    }

    private func pillIdentifier(for tabID: UUID) -> NSToolbarItem.Identifier {
        NSToolbarItem.Identifier("tab-\(tabID.uuidString)")
    }

    private func apply(_ state: BrowserState) {
        window?.title = state.title.isEmpty ? "Native Browser" : state.title
        backItem?.isEnabled = state.canGoBack
        forwardItem?.isEnabled = state.canGoForward
        let symbol = state.isLoading ? "xmark" : "arrow.clockwise"
        reloadItem?.image = NSImage(systemSymbolName: symbol, accessibilityDescription: "Reload")
        if addressItem?.currentEditor() == nil {
            addressItem?.stringValue = addressBarText(for: state)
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

    // MARK: - Feature stubs
    // Each toolbar entry-point currently throws up a placeholder alert.
    // Backend lands later — when it does, swap the body of each action
    // (add the current page to bookmarks, open the manage panel, etc.).

    @objc private func openBookmarks() {
        comingSoon(feature: "收藏", note: "未来支持: ⌘D 加当前页, 工具栏图标切换状态, newtab 网格管理")
    }
    @objc private func openReadLater() {
        comingSoon(feature: "稍后阅读", note: "未来支持: ⌘⇧D 保存当前页, newtab 队列展示已读/未读")
    }
    @objc private func openNotes() {
        comingSoon(feature: "笔记", note: "未来支持: 快速记录灵感, 全部笔记在 app://notes")
    }
    @objc private func openWeather() {
        comingSoon(feature: "天气", note: "未来支持: 设置城市后, newtab 头部显示实时天气")
    }
    @objc private func openFeed() {
        comingSoon(feature: "今日精选", note: "未来支持: 添加 RSS / Unsplash 来源, newtab 卡片展示")
    }

    private func comingSoon(feature: String, note: String) {
        let a = NSAlert()
        a.messageText = "\(feature) — 即将到来"
        a.informativeText = note
        a.alertStyle = .informational
        a.runModal()
    }

    @objc private func showAbout() {
        let a = NSAlert()
        a.messageText = "NativeBrowser"
        a.informativeText = "Chromium via CEF in child-window mode. Swift/AppKit chrome."
        a.alertStyle = .informational
        a.runModal()
    }
}
