import AppKit
import SwiftUI

/// Back or Forward in the toolbar. A click goes one page; holding it down (or a right click)
/// lists the pages that way, nearest first, as in Firefox, in the strip's dropdown card
/// (`HistoryStripMenu`). Choosing one goes straight there; ⌘-choosing opens it in a new tab.
struct HistoryNavButton: View {
    @Environment(StripDropdownController.self) private var dropdown
    let forward: Bool
    let tab: Tab?

    @State private var hovering = false
    @State private var pressed = false

    var body: some View {
        let enabled = forward ? tab?.canGoForward ?? false : tab?.canGoBack ?? false
        let name = forward ? "Forward" : "Back"
        let menuID = StripDropdownController.ID.history(forward: forward)
        let showingMenu = dropdown.open == menuID
        // Drawn like `IconButton`; the AppKit view on top takes the clicks, since a SwiftUI
        // Button can't tell a click from a hold.
        Image(systemName: forward ? "arrow.right" : "arrow.left")
            .font(.system(size: 13, weight: .semibold))
            .foregroundStyle(.primary.opacity(enabled ? (hovering || showingMenu ? 0.95 : 0.62) : 0.25))
            .frame(width: 28, height: 28)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(.primary.opacity((hovering || showingMenu) && enabled ? 0.1 : 0))
            )
            .scaleEffect(pressed ? 0.92 : 1)
            .animation(.spring(response: 0.22, dampingFraction: 0.6), value: pressed)
            .animation(.easeOut(duration: 0.15), value: hovering)
            .accessibilityHidden(true)
            .overlay(
                HoldForMenuArea(
                    name: name,
                    help: MenuShortcuts.help(name, forward ? #selector(AppDelegate.goForward(_:)) : #selector(AppDelegate.goBack(_:))) + "\nHold down to see history",
                    enabled: enabled,
                    onClick: {
                        if dropdown.open != nil { dropdown.open = nil }
                        forward ? tab?.goForward() : tab?.goBack()
                    },
                    showMenu: {
                        guard let tab, !tab.historySteps(forward: forward).isEmpty else { return }
                        dropdown.open = menuID
                    },
                    onHover: { hovering = $0 },
                    onPress: { pressed = $0 },
                    onDrag: { dropdown.dragPoint = $0 }
                )
            )
            .anchorPreference(key: StripDropdownAnchorKey.self, value: .bounds) { [menuID: $0] }
            .onDisappear { if dropdown.open == menuID { dropdown.open = nil } }
            .onChange(of: tab?.id) { if dropdown.open == menuID { dropdown.open = nil } }
    }
}

/// The pages Back / Forward would go through, as rows of the strip's dropdown card.
struct HistoryStripMenu: View {
    @Environment(BrowserState.self) private var state
    @Environment(StripDropdownController.self) private var dropdown
    let tab: Tab
    let forward: Bool

    /// As many pages as Firefox lists.
    static let limit = 15

    var body: some View {
        let steps = tab.historySteps(forward: forward).prefix(Self.limit)
        ForEach(Array(steps.enumerated()), id: \.offset) { _, step in
            HistoryStepRow(step: step, tab: tab, incognito: state.isPrivate) {
                let newTab = NSApp.currentEvent?.modifierFlags.contains(.command) ?? false
                closeThen {
                    if newTab, let browser = tab.browser {
                        browser.newTab(url: step.url)
                    } else {
                        tab.go(to: step)
                    }
                }
            }
        }
        if !state.isPrivate {
            StripMenuDivider()
            DragHighlight { lit in
                StripMenuRow(title: "Show All History", symbol: "clock.arrow.circlepath", shortcut: MenuShortcuts.keys(#selector(AppDelegate.showHistory(_:))), highlighted: lit) {
                    closeThen { state.showHistory() }
                }
            }
        }
    }

    private func closeThen(_ action: @escaping () -> Void) {
        dropdown.open = nil
        DispatchQueue.main.async(execute: action)
    }

    /// The page's title, or its site when it has none.
    static func title(_ step: Tab.HistoryStep) -> String {
        step.title.trimmed.isEmpty ? step.url.displayHost : step.title.trimmed
    }
}

/// One page in `HistoryStripMenu`, with its site's icon: from the cache, else the tab's own when
/// the page is on the site the tab shows now, else fetched (a globe until it comes, and in
/// Incognito, which saves nothing to disk).
private struct HistoryStepRow: View {
    let step: Tab.HistoryStep
    let tab: Tab
    let incognito: Bool
    let action: () -> Void
    @State private var icon: NSImage?

    var body: some View {
        DragHighlight { lit in
            StripMenuRow(title: HistoryStripMenu.title(step), symbol: "globe", image: icon, highlighted: lit, action: action)
        }
        .help(step.url.absoluteString)
        .onAppear(perform: loadIcon)
    }

    private func loadIcon() {
        let url = step.url
        if let page = InternalPage.icon(for: url) { icon = page; return }
        if let cached = FaviconStore.shared.cachedIcon(for: url) { icon = cached; return }
        if let favicon = tab.favicon, let site = FaviconStore.siteKey(for: url), site == tab.faviconHost {
            icon = favicon
            return
        }
        guard !incognito, ["http", "https"].contains(url.scheme?.lowercased() ?? ""),
              let host = url.host(percentEncoded: false) else { return }
        FaviconStore.shared.icon(forHost: host) { image in
            DispatchQueue.main.async { if let image { icon = image } }
        }
    }
}

/// A row lit while a held press is dragged over it (`StripDropdownController.dragPoint`).
private struct DragHighlight<Content: View>: View {
    @Environment(StripDropdownController.self) private var dropdown
    @ViewBuilder let content: (Bool) -> Content
    @State private var frame: CGRect = .zero

    var body: some View {
        content(dropdown.dragPoint.map { frame.contains($0) } ?? false)
            .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { frame = $0 }
    }
}

/// An area that runs `onClick` on a click and `showMenu` when held down, right-clicked or
/// Control-clicked (`NSButton` has no hold-for-menu either).
private struct HoldForMenuArea: NSViewRepresentable {
    let name: String
    let help: String
    let enabled: Bool
    let onClick: () -> Void
    let showMenu: () -> Void
    let onHover: (Bool) -> Void
    let onPress: (Bool) -> Void
    let onDrag: (CGPoint?) -> Void

    func makeNSView(context: Context) -> HoldForMenuView { HoldForMenuView() }

    func updateNSView(_ view: HoldForMenuView, context: Context) {
        view.isEnabled = enabled
        view.onClick = onClick
        view.showMenu = showMenu
        view.onHover = onHover
        view.onPress = onPress
        view.onDrag = onDrag
        view.toolTip = help
        view.setAccessibilityLabel(name)
        view.setAccessibilityEnabled(enabled)
    }
}

final class HoldForMenuView: NSView {
    /// How long a press lasts before it's a hold, close to Safari's and Firefox's.
    static let holdDelay: TimeInterval = 0.45

    var isEnabled = true
    var onClick: () -> Void = {}
    var showMenu: () -> Void = {}
    var onHover: (Bool) -> Void = { _ in }
    var onPress: (Bool) -> Void = { _ in }
    /// Where a press held past the delay is dragged, in window points from the top left; nil
    /// when it ends.
    var onDrag: (CGPoint?) -> Void = { _ in }

    override init(frame: NSRect) {
        super.init(frame: frame)
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        for area in trackingAreas { removeTrackingArea(area) }
        addTrackingArea(NSTrackingArea(
            rect: .zero, options: [.mouseEnteredAndExited, .activeInActiveApp, .inVisibleRect], owner: self))
    }

    override func mouseEntered(with event: NSEvent) {
        hovered = true
        onHover(true)
        pinWindow()
    }

    override func mouseExited(with event: NSEvent) {
        hovered = false
        onHover(false)
        unpinWindow()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil {
            hovered = false
            tracking = false
            onHover(false)
            unpinWindow()
        }
    }

    // The button sits in the title bar, where the window server drags the window as soon as a
    // press moves, before the app sees the drag. So the window is made unmovable while the
    // pointer is over the button or a press from it is being tracked (holding and sliding
    // onto the history list), and put back as it was after.

    private var hovered = false
    private var tracking = false
    private let moveLockToken = NSObject()
    private weak var pinnedWindow: NSWindow?

    private func pinWindow() {
        guard let window else { return }
        if let existing = pinnedWindow, existing !== window {
            WindowMoveLock.shared.release(token: moveLockToken, for: existing)
        }
        pinnedWindow = window
        WindowMoveLock.shared.acquire(token: moveLockToken, for: window)
    }

    private func unpinWindow() {
        guard let pinnedWindow, !(tracking && window != nil), !hovered else { return }
        self.pinnedWindow = nil
        WindowMoveLock.shared.release(token: moveLockToken, for: pinnedWindow)
    }

    override func mouseDown(with event: NSEvent) {
        guard isEnabled else { return }
        if event.modifierFlags.contains(.control) {
            showMenu()
            return
        }
        tracking = true
        pinWindow()
        defer {
            tracking = false
            if let window {
                hovered = bounds.contains(convert(window.mouseLocationOutsideOfEventStream, from: nil))
                onHover(hovered)
            }
            unpinWindow()
        }
        onPress(true)
        let deadline = Date(timeIntervalSinceNow: Self.holdDelay)
        while let window {
            guard let next = window.nextEvent(
                matching: [.leftMouseUp, .leftMouseDragged], until: deadline, inMode: .eventTracking, dequeue: true
            ) else {
                // Still held: show the pages, and let the press slide onto one.
                onPress(false)
                showMenu()
                trackOntoMenu()
                return
            }
            let inside = bounds.contains(convert(next.locationInWindow, from: nil))
            if next.type == .leftMouseUp {
                onPress(false)
                if inside { onClick() }
                return
            }
            onPress(inside)
        }
        onPress(false)
    }

    /// After a hold, as in a menu: releasing over a row picks it. The release becomes a click
    /// there, posted through the event queue so the dropdown's click-outside monitor sees it
    /// (it closes the list rather than click whatever else is under the pointer). Releasing on
    /// the button itself leaves the list open.
    private func trackOntoMenu() {
        guard let window else { return }
        defer { onDrag(nil) }
        while let next = window.nextEvent(matching: [.leftMouseUp, .leftMouseDragged], until: .distantFuture, inMode: .eventTracking, dequeue: true) {
            let point = next.locationInWindow
            if next.type == .leftMouseDragged {
                let height = window.contentView?.bounds.height ?? 0
                onDrag(CGPoint(x: point.x, y: height - point.y))
                continue
            }
            guard !bounds.contains(convert(point, from: nil)) else { return }
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                if let click = NSEvent.mouseEvent(
                    with: type, location: point, modifierFlags: next.modifierFlags,
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                    context: nil, eventNumber: 0, clickCount: 1, pressure: type == .leftMouseDown ? 1 : 0
                ) {
                    NSApp.postEvent(click, atStart: false)
                }
            }
            return
        }
    }

    override func rightMouseDown(with event: NSEvent) {
        guard isEnabled else { return }
        showMenu()
    }

    override func accessibilityPerformPress() -> Bool {
        guard isEnabled else { return false }
        onClick()
        return true
    }

    override func accessibilityPerformShowMenu() -> Bool {
        guard isEnabled else { return false }
        showMenu()
        return true
    }

}
