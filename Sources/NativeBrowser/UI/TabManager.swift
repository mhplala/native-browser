import AppKit

struct TabItem: Identifiable {
    let id: UUID
    let browserHost: any BrowserHosting
    var state: BrowserState
    var favicon: NSImage?
    var faviconURL: String?
}

@MainActor
final class TabManager {
    private(set) var tabs: [TabItem] = []
    private(set) var activeIndex: Int = 0

    var activeTab: TabItem { tabs[activeIndex] }

    var onTabsChanged: (() -> Void)?
    var onActiveTabChanged: (() -> Void)?
    var onTabStateChanged: ((UUID) -> Void)?

    private let factory: @MainActor (String) -> any BrowserHosting

    init(browserHostFactory: @MainActor @escaping (String) -> any BrowserHosting) {
        self.factory = browserHostFactory
        createTab(url: "app://newtab")
    }

    @discardableResult
    func createTab(url: String = "app://newtab") -> UUID {
        let host = factory(url)
        let item = TabItem(id: UUID(), browserHost: host, state: host.currentState)
        let id = item.id
        host.stateDidChange = { [weak self] state in
            self?.updateState(state, for: id)
        }
        // Wire favicon updates (ChromiumBrowserHost only; EmptyBrowserHost is a no-op)
        (host as? ChromiumBrowserHost)?.faviconDidUpdate = { [weak self] image, url in
            self?.updateFavicon(image, url: url, for: id)
        }
        // Route popup/target="_blank" to a new tab
        (host as? ChromiumBrowserHost)?.openInNewTab = { [weak self] url in
            self?.createTab(url: url)
        }
        tabs.append(item)
        activateInternal(index: tabs.count - 1)
        onTabsChanged?()
        return id
    }

    func activateTab(id: UUID) {
        guard let idx = tabs.firstIndex(where: { $0.id == id }) else { return }
        activateInternal(index: idx)
    }

    func closeTab(id: UUID) {
        guard tabs.count > 1,
              let idx = tabs.firstIndex(where: { $0.id == id }) else { return }
        tabs[idx].browserHost.close()
        tabs.remove(at: idx)
        if activeIndex >= tabs.count { activeIndex = tabs.count - 1 }
        onTabsChanged?()
        onActiveTabChanged?()
    }

    func updateState(_ state: BrowserState, for id: UUID) {
        guard let idx = tabs.firstIndex(where: { $0.id == id }) else { return }
        tabs[idx].state = state
        onTabStateChanged?(id)
    }

    func updateFavicon(_ image: NSImage?, url: String, for id: UUID) {
        guard let idx = tabs.firstIndex(where: { $0.id == id }) else { return }
        tabs[idx].favicon = image
        tabs[idx].faviconURL = url
        onTabStateChanged?(id)
    }

    private func activateInternal(index: Int) {
        let changed = activeIndex != index
        activeIndex = index
        if changed { onActiveTabChanged?() }
    }
}
