import AppKit
import Foundation

@MainActor
final class FakeBrowserHost: BrowserHosting {
    let view: NSView = NSView()
    var currentState: BrowserState = .initial
    var stateDidChange: (@MainActor (BrowserState) -> Void)?
    var faviconDidUpdate: (@MainActor (NSImage?, String) -> Void)?
    var openInNewTab: (@MainActor (String) -> Void)?
    var loadedURL: String?
    var closeCalled = false
    func load(_ input: String) { loadedURL = input }
    func goBack() {}
    func goForward() {}
    func reload() {}
    func stopLoading() {}
    func close() { closeCalled = true }
}

@MainActor
func runTests() {
    // Test 1: init creates one tab at app://newtab
    do {
        var createdURL: String?
        let m = TabManager { url in createdURL = url; return FakeBrowserHost() }
        assert(m.tabs.count == 1, "Expected 1 tab, got \(m.tabs.count)")
        assert(createdURL == "app://newtab", "Expected app://newtab, got \(createdURL ?? "nil")")
        assert(m.activeIndex == 0)
        print("✓ init creates one tab at app://newtab")
    }

    // Test 2: createTab adds a tab and makes it active
    do {
        let m = TabManager { _ in FakeBrowserHost() }
        let id = m.createTab(url: "https://example.com")
        assert(m.tabs.count == 2, "Expected 2 tabs")
        assert(m.activeTab.id == id, "New tab should be active")
        assert(m.activeIndex == 1)
        print("✓ createTab adds tab and activates it")
    }

    // Test 3: activateTab switches active index
    do {
        let m = TabManager { _ in FakeBrowserHost() }
        let firstID = m.tabs[0].id
        m.createTab(url: "https://b.com")
        assert(m.activeIndex == 1)
        m.activateTab(id: firstID)
        assert(m.activeIndex == 0, "Should switch back to first tab")
        print("✓ activateTab switches active tab")
    }

    // Test 4: closeTab removes tab, adjusts active index
    do {
        let m = TabManager { _ in FakeBrowserHost() }
        let _ = m.createTab(url: "https://b.com")
        let toClose = m.tabs[0].id
        m.activateTab(id: m.tabs[1].id)
        m.closeTab(id: toClose)
        assert(m.tabs.count == 1, "Should have 1 tab after close")
        assert(m.activeIndex == 0)
        print("✓ closeTab removes tab and adjusts index")
    }

    // Test 5: closeTab on last tab is a no-op
    do {
        let m = TabManager { _ in FakeBrowserHost() }
        let id = m.tabs[0].id
        m.closeTab(id: id)
        assert(m.tabs.count == 1, "Last tab must not be removed")
        print("✓ closeTab on last tab is no-op")
    }

    // Test 6: closeTab calls close() on the removed host
    do {
        let host0 = FakeBrowserHost()
        let host1 = FakeBrowserHost()
        var hosts: [FakeBrowserHost] = [host0, host1]
        var i = 0
        let m = TabManager { _ in let h = hosts[i]; i += 1; return h }
        m.createTab(url: "https://b.com")
        m.closeTab(id: m.tabs[0].id)
        assert(host0.closeCalled, "close() should be called on removed host")
        print("✓ closeTab calls close() on host")
    }

    // Test 7: updateState updates the tab's BrowserState
    do {
        let m = TabManager { _ in FakeBrowserHost() }
        let id = m.tabs[0].id
        var newState = BrowserState.initial
        newState.title = "Hello"
        m.updateState(newState, for: id)
        assert(m.tabs[0].state.title == "Hello")
        print("✓ updateState updates tab state")
    }

    // Test 8: onTabsChanged fires on createTab and closeTab
    do {
        let m = TabManager { _ in FakeBrowserHost() }
        var callCount = 0
        m.onTabsChanged = { callCount += 1 }
        m.createTab(url: "https://x.com")
        m.closeTab(id: m.tabs[0].id)
        assert(callCount == 2, "onTabsChanged should fire twice, got \(callCount)")
        print("✓ onTabsChanged fires on createTab and closeTab")
    }

    // Test 9: onActiveTabChanged fires when active tab changes
    do {
        let m = TabManager { _ in FakeBrowserHost() }
        let firstID = m.tabs[0].id
        var callCount = 0
        m.onActiveTabChanged = { callCount += 1 }
        m.createTab(url: "https://x.com")
        m.activateTab(id: firstID)
        assert(callCount == 2, "Expected 2 active-change events, got \(callCount)")
        print("✓ onActiveTabChanged fires on create and switch")
    }

    print("TabManagerTests passed")
}

@main
struct TabManagerTestsRunner {
    static func main() {
        MainActor.assumeIsolated { runTests() }
    }
}
