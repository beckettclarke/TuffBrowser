import WebKit

/// Tells extensions of a page that changes its address without loading another, as single-page sites do, and of tabs
/// pages open. WebKit's `webNavigation` has neither, nor a public way to hear of the first: it's worked out from the
/// web view's address changing while no other page is on its way.
@MainActor
final class ExtensionNavigation {
    weak var tab: WebTab?
    /// Another page is loading; an address that shows now is that one's.
    private var goesElsewhere = false
    /// The address extensions know of.
    private var told: URL?
    private var item: WKBackForwardListItem?
    private var itemsAhead: [WKBackForwardListItem] = []
    private var check: Task<Void, Never>?

    func started() { goesElsewhere = true }
    func failed() { goesElsewhere = false }

    func committed(_ view: WKWebView) {
        goesElsewhere = false
        check?.cancel()
        remember(view)
    }

    /// The web view's address changed, or it stopped loading.
    func changed(_ view: WKWebView) {
        check?.cancel()
        guard told != nil, !goesElsewhere, view.url != told else { return }
        guard view.isLoading else { return tell(view) }
        // The address of a page asked for shows before its load starts; that of a site still loading can change too.
        check = Task { [weak self, weak view] in
            try? await Task.sleep(for: .milliseconds(300))
            guard !Task.isCancelled, let self, let view, !self.goesElsewhere, view.url != self.told else { return }
            self.tell(view)
        }
    }

    private func remember(_ view: WKWebView) {
        told = view.url
        item = view.backForwardList.currentItem
        itemsAhead = view.backForwardList.forwardList
    }

    private func tell(_ view: WKWebView) {
        let previous = told, list = view.backForwardList
        let moved = list.forwardList.contains { $0 === item } || itemsAhead.contains { $0 === list.currentItem }
        remember(view)
        guard let tab, let url = view.url, !ExtensionManager.isExtensionPage(url) else { return }
        func page(_ url: URL?) -> Substring? { url?.absoluteString.prefix { $0 != "#" } }
        ExtensionEventPush.shared.emit(page(previous) == page(url) ? "webNavigation.onReferenceFragmentUpdated" : "webNavigation.onHistoryStateUpdated", details: [
            "url": url.absoluteString, "frameId": 0, "parentFrameId": -1, "processId": -1, "timeStamp": Date().timeIntervalSince1970 * 1000,
            "transitionType": "link", "transitionQualifiers": moved ? ["forward_back"] : [String](),
        ], tabs: ["tabId": tab.extensionTab], allowed: { $0.hasPermission(.webNavigation) })
    }

    static func opened(_ tab: WebTab, by opener: WebTab, for action: WKNavigationAction) {
        ExtensionTabGroups.shared.opened(tab, by: opener)
        guard let url = action.request.url else { return }
        ExtensionEventPush.shared.emit("webNavigation.onCreatedNavigationTarget", details: [
            "url": url.absoluteString, "sourceFrameId": action.sourceFrame.isMainFrame ? 0 : -1, "sourceProcessId": -1, "timeStamp": Date().timeIntervalSince1970 * 1000,
        ], tabs: ["sourceTabId": opener.extensionTab, "tabId": tab.extensionTab], allowed: { $0.hasPermission(.webNavigation) })
    }
}
