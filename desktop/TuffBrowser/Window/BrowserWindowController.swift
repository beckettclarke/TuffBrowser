import AppKit
import Observation
import SwiftUI
import WebKit

final class BrowserWindow: NSWindow {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }

    /// The test copy's window, out of sight, passes for the one in front.
    override var isKeyWindow: Bool { TestCopy.isHidden || super.isKeyWindow }

    /// Called after AppKit may have laid out the title bar again (see `layoutTrafficLights`).
    var titlebarChanged: (() -> Void)?

    // Setting the title (each time the tab's title changes) re-lays out the title bar, which
    // puts the traffic lights' container back to AppKit's own height.
    override var title: String {
        didSet { if title != oldValue { titlebarChanged?() } }
    }

    /// A key nobody took ends up here, and AppKit beeps. A page hands back every key it doesn't
    /// `preventDefault` (a game steering with WASD beeped on each press), and a window with
    /// nothing focused (a new tab with the address bar closed) has no one to take it. Browsers
    /// don't beep for either.
    override func noResponder(for eventSelector: Selector) {
        if eventSelector == #selector(NSResponder.keyDown(with:)) { return }
        super.noResponder(for: eventSelector)
    }
}

/// Owns a browser window: transparent chrome, background blur, traffic-light
/// placement, and the event monitors that drive space swiping and sidebar peeking.
final class BrowserWindowController: NSObject, @unchecked Sendable {
    let window: BrowserWindow
    let state: BrowserState
    private let boundsDebouncer = Debouncer(delay: 0.3)
    private let settings = AppSettings.shared
    private var hostingView: NSHostingView<AnyView>!
    private var monitors: [Any] = []
    private var appearanceObservation: NSKeyValueObservation?
    private let surface = WindowSurface()
    /// Called once the window has closed (an Incognito window lets go of its state then).
    var onClose: (() -> Void)?
    /// The style the last theme pass applied, to notice a switch to Seamless.
    private var lastStyle: BackgroundStyle?

    /// Height of the sidebar's top control row; the traffic lights are centred in it.
    static let topBarHeight: CGFloat = 40
    /// Height of the tab strip in the horizontal layout; the traffic lights are centred in it.
    static let tabStripHeight: CGFloat = 40
    /// Height of the toolbar (back / forward, address) under the tab strip.
    static let toolbarHeight: CGFloat = 40
    /// Height of the bookmarks bar under the toolbar, when it is showing.
    static let bookmarksBarHeight: CGFloat = 30
    /// Gap between the window edge and the sidebar when it floats over the page (peeking).
    static let floatingSidebarMargin: CGFloat = 6
    /// Leading inset of the close button when the sidebar is docked.
    private static let trafficLightInset: CGFloat = 13

    // Swipe tracking
    private enum Axis { case undecided, horizontal, vertical }
    private var axis: Axis = .undecided
    private var tracking = false
    private var accumulated = CGPoint.zero
    private var lastDeltaX: CGFloat = 0
    private var swallowMomentum = false
    private var layingOutTrafficLights = false
    private var trafficLightsVisible = true

    init(state: BrowserState) {
        self.state = state
        let frame = NSRect(x: 0, y: 0, width: 1320, height: 860)
        window = BrowserWindow(
            contentRect: frame,
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered, defer: false
        )
        super.init()
        #if DEBUG
        LaunchClock.mark("nsWindow")
        #endif

        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = true
        window.minSize = NSSize(width: 560, height: 420)
        window.tabbingMode = .disallowed
        window.acceptsMouseMovedEvents = true
        window.isReleasedWhenClosed = false
        window.collectionBehavior.insert(.fullScreenPrimary)
        window.delegate = self
        window.title = "Tuff"

        let root = RootView()
            .environment(state)
            .environment(settings)
            .environment(ExtensionManager.shared)
            .environment(DownloadManager.shared)
        hostingView = NSHostingView(rootView: AnyView(root))
        hostingView.sizingOptions = []
        hostingView.safeAreaRegions = []
        #if DEBUG
        LaunchClock.mark("hostingView")
        #endif
        window.contentView = hostingView
        #if DEBUG
        LaunchClock.mark("contentView")
        #endif

        if state !== BrowserState.shared {
            // Over the browser window in front, a step down and to the right of it.
            let front = BrowserState.all.compactMap(\.window).filter(\.isVisible)
                .min { ($0.orderedIndex) < ($1.orderedIndex) }
            if let front {
                var frame = front.frame.offsetBy(dx: 28, dy: -28)
                if let visible = (front.screen ?? NSScreen.main)?.visibleFrame {
                    if frame.maxX > visible.maxX { frame.origin.x = visible.minX + 28 }
                    if frame.minY < visible.minY { frame.origin.y = visible.maxY - frame.height - 28 }
                }
                window.setFrame(frame, display: false)
            } else {
                window.center()
            }
            if state.isPrivate { window.title = "Incognito" }
        } else if let app = WebAppMode.current {
            window.setContentSize(NSSize(width: 1180, height: 820))
            window.center()
            window.setFrameAutosaveName("TuffWebAppWindow")
            window.title = app.name
        } else {
            window.center()
            window.setFrameAutosaveName("TuffBrowserWindow")
        }
        state.window = window

        // AppKit puts the traffic lights back whenever it re-lays out the title bar (title
        // changes, key state, resizes…). Watch for that and re-centre them.
        // The buttons can stay put inside their container while AppKit resizes the container
        // itself (back to its own title bar height), so watch both.
        if let close = window.standardWindowButton(.closeButton) {
            for view in [close, close.superview, close.superview?.superview].compactMap({ $0 }) {
                view.postsFrameChangedNotifications = true
                NotificationCenter.default.addObserver(
                    self, selector: #selector(trafficLightsMoved), name: NSView.frameDidChangeNotification, object: view
                )
            }
        }
        window.titlebarChanged = { [weak self] in self?.trafficLightsMoved() }

        installMonitors()
        observeModel()
        #if DEBUG
        LaunchClock.mark("observing")
        #endif
        applyTheme()
        #if DEBUG
        LaunchClock.mark("themed")
        #endif

        appearanceObservation = NSApp.observe(\.effectiveAppearance) { [weak self] _, _ in
            DispatchQueue.main.async { self?.applyWebAppearance() }
        }
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
        monitors.forEach { NSEvent.removeMonitor($0) }
    }

    func show() {
        if TestCopy.isHidden { TestCopy.place(window) } else { window.makeKeyAndOrderFront(nil) }
        layoutTrafficLights()
        state.updateWindowTitle()
        state.focusWebView()
    }

    // MARK: Theme

    /// Re-applies window-level effects whenever something they depend on changes.
    private func observeModel() {
        observeTheme()
        observeTrafficLightLayout()
    }

    private func observeTheme() {
        withObservationTracking {
            _ = settings.theme
            _ = state.currentSpaceIndex
            _ = state.spaces.map(\.colorHex)
            _ = state.extensionTint
            if state.theme.style == .seamless { _ = state.selectedTab?.headerColor }
        } onChange: { [weak self] in
            DispatchQueue.main.async {
                self?.applyTheme()
                self?.observeTheme()
            }
        }
    }

    private func observeTrafficLightLayout() {
        withObservationTracking {
            _ = state.tabLayout
            _ = state.sidebarVisible
            _ = state.sidebarPeeking
            _ = state.isFullscreen
            _ = settings.tabs.sidebarSide
            _ = settings.general.sidebarWidth
        } onChange: { [weak self] in
            DispatchQueue.main.async {
                self?.layoutTrafficLights()
                self?.observeTrafficLightLayout()
            }
        }
    }

    private func applyTheme() {
        let theme = state.theme
        if theme.style == .seamless, lastStyle != .seamless {
            // Just switched to Seamless: the colours weren't being worked out until now.
            for tab in state.allTabs where tab.isAwake { tab.refreshHeaderColor() }
        }
        lastStyle = theme.style
        // The settled tint doesn't read `pagerPosition`, so this never runs per swipe frame.
        let tint = state.settledTint
        surface.apply(theme, tint: tint, to: window)

        let dark = settings.chromeScheme(for: tint) == .dark
        let appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        if hostingView.appearance?.name != appearance?.name { hostingView.appearance = appearance }
        applyWebAppearance()
        // An opaque window's shadow is its frame's; only a see-through one is shaped by its
        // contents and has to be worked out again (which the window server does by reading
        // the window back).
        if !window.isOpaque { window.invalidateShadow() }
    }

    /// The chrome follows the tint, but web pages should follow the system's light / dark setting.
    private func applyWebAppearance() {
        let system = NSApp.effectiveAppearance
        for tab in state.allTabs {
            // This runs on every sidebar toggle and space switch; setting an appearance, even
            // the same one, makes the web view re-resolve its colours.
            guard let view = tab.webView, view.appearance?.name != system.name else { continue }
            view.appearance = system
        }
    }

    // MARK: Traffic lights

    /// Centres the close / minimise / zoom buttons in the sidebar's top row, and hides them
    /// along with the sidebar.
    func layoutTrafficLights() {
        let buttons = [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton].compactMap {
            window.standardWindowButton($0)
        }
        guard buttons.count == 3, let titlebar = buttons[0].superview, let container = titlebar.superview else { return }

        let webApp = WebAppMode.isActive
        let horizontal = state.tabLayout == .horizontal && !webApp
        let visible = webApp || horizontal || state.sidebarVisible || state.sidebarPeeking
        trafficLightsVisible = visible
        // Faded out isn't enough: AppKit still gives clicks to a view at alpha 0, so the page under
        // the buttons couldn't be clicked there and the window closed or zoomed instead.
        if visible { buttons.forEach { $0.isHidden = false } }
        let alpha: CGFloat = visible ? 1 : 0
        if container.alphaValue != alpha {
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.15
                container.animator().alphaValue = alpha
            } completionHandler: { [weak self] in
                // The sidebar may have come back during the fade.
                guard let self, !self.trafficLightsVisible else { return }
                buttons.forEach { $0.isHidden = true }
            }
        } else if !visible {
            buttons.forEach { $0.isHidden = true }
        }
        guard !window.styleMask.contains(.fullScreen) else { return }

        // A floating sidebar is inset from the window edges, so its top row (and the buttons
        // centred in it) sits `margin` lower and further right than the docked one.
        let margin = state.sidebarVisible || horizontal || webApp ? 0 : Self.floatingSidebarMargin
        let height = webApp ? WebAppTitleBar.height : (horizontal ? Self.tabStripHeight : Self.topBarHeight)
        var frame = container.frame
        frame.size.height = height + margin
        frame.origin.y = window.frame.height - frame.size.height
        if container.frame != frame { container.frame = frame }
        // The buttons are placed inside this view, so it has to fill the container: left at
        // AppKit's own height it puts them at a different distance from the top.
        if titlebar.frame != container.bounds { titlebar.frame = container.bounds }

        let spacing = buttons[1].frame.minX - buttons[0].frame.minX
        let buttonHeight = buttons[0].frame.height
        let onRight = !horizontal && !webApp && settings.tabs.sidebarSide == .right
        let inset: CGFloat = if onRight {
            window.frame.width - sidebarWidth - margin + Self.trafficLightInset
        } else {
            Self.trafficLightInset + margin
        }
        for (i, button) in buttons.enumerated() {
            let origin = NSPoint(x: inset + CGFloat(i) * spacing, y: ((height - buttonHeight) / 2).rounded())
            if button.frame.origin != origin { button.setFrameOrigin(origin) }
        }
    }

    @objc private func trafficLightsMoved() {
        guard !layingOutTrafficLights else { return }
        layingOutTrafficLights = true
        layoutTrafficLights()
        layingOutTrafficLights = false
    }

    // MARK: Event monitors

    private func installMonitors() {
        // The handlers return nil to swallow an event. Written as `self?.handle($0) ?? $0`, that
        // nil was replaced by the event itself, so nothing was ever swallowed: a reserved
        // shortcut ran twice (⌘W closed two tabs), Esc closing the find bar also reached the page,
        // and a tab swipe's scrolling still went to the page.
        if let m = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel, handler: { [weak self] event in
            guard let self else { return event }
            return self.handleScroll(event)
        }) {
            monitors.append(m)
        }
        if let m = NSEvent.addLocalMonitorForEvents(matching: [.mouseMoved, .leftMouseDragged], handler: { [weak self] event in
            self?.handleMouseMoved(event)
            return event
        }) {
            monitors.append(m)
        }
        if let m = NSEvent.addLocalMonitorForEvents(matching: .keyDown, handler: { [weak self] event in
            guard let self else { return event }
            return self.handleKeyDown(event)
        }) {
            monitors.append(m)
        }
    }

    private var sidebarWidth: CGFloat { CGFloat(settings.general.sidebarWidth) }

    private func isOverSidebar(_ event: NSEvent) -> Bool {
        guard event.window === window, state.tabLayout == .vertical, state.sidebarVisible || state.sidebarPeeking else { return false }
        if settings.tabs.sidebarSide == .right {
            return event.locationInWindow.x >= window.frame.width - sidebarWidth
        }
        return event.locationInWindow.x <= sidebarWidth
    }

    /// The sidebar's bottom bar (Downloads, the space icons, +), which sits on the window's bottom
    /// edge, or `floatingSidebarMargin` above it when the sidebar floats over the page.
    private func isOverBottomBar(_ event: NSEvent) -> Bool {
        let margin = state.sidebarVisible ? 0 : Self.floatingSidebarMargin
        return event.locationInWindow.y <= BottomBar.height + margin
    }

    /// Two-finger horizontal swipes over the sidebar page between spaces, tracking the fingers.
    private func handleScroll(_ event: NSEvent) -> NSEvent? {
        if swallowMomentum {
            if event.momentumPhase == .ended || event.momentumPhase == .cancelled {
                swallowMomentum = false
                return nil
            }
            if event.momentumPhase != [] { return nil }
            swallowMomentum = false
        }

        if event.phase == .began || event.phase == .mayBegin {
            axis = .undecided
            accumulated = .zero
            lastDeltaX = 0
            // Not over the bottom bar: its row of space icons scrolls sideways itself.
            tracking = isOverSidebar(event) && !isOverBottomBar(event) && state.commandBar == nil && state.spaces.count > 0
        }
        guard tracking else { return event }

        if event.phase == .began || event.phase == .changed {
            if axis == .undecided {
                accumulated.x += event.scrollingDeltaX
                accumulated.y += event.scrollingDeltaY
                if max(abs(accumulated.x), abs(accumulated.y)) > 3 {
                    axis = abs(accumulated.x) > abs(accumulated.y) * 1.2 ? .horizontal : .vertical
                    if axis == .horizontal {
                        state.updateSwipe(deltaX: accumulated.x, width: sidebarWidth)
                        return nil
                    }
                }
                return event
            }
            if axis == .horizontal {
                lastDeltaX = event.scrollingDeltaX
                state.updateSwipe(deltaX: event.scrollingDeltaX, width: sidebarWidth)
                return nil
            }
            return event
        }

        if event.phase == .ended || event.phase == .cancelled {
            tracking = false
            if axis == .horizontal {
                axis = .undecided
                swallowMomentum = true
                state.endSwipe(velocityX: lastDeltaX)
                return nil
            }
        }
        return event
    }

    /// With the sidebar collapsed, touching the window's sidebar edge floats it over the page.
    private func handleMouseMoved(_ event: NSEvent) {
        guard !WebAppMode.isActive, state.tabLayout == .vertical, !state.sidebarVisible, event.window === window,
              state.commandBar == nil else { return }
        let x = event.locationInWindow.x
        let onRight = settings.tabs.sidebarSide == .right
        let edgeDistance = onRight ? (window.frame.width - x) : x
        if !state.sidebarPeeking, edgeDistance <= 5, settings.behavior.peekSidebarOnEdge {
            state.setPeeking(true)
        } else if state.sidebarPeeking, edgeDistance > sidebarWidth + 28, state.editingSpaceID == nil, state.editingFolderIconID == nil, !state.downloadsVisible {
            state.setPeeking(false)
        }
    }

    private func handleKeyDown(_ event: NSEvent) -> NSEvent? {
        guard event.window === window else { return event }
        if !ExtensionDebugger.isSynthetic(event), let webView = window.firstResponder as? TuffWebView {
            webView.lastUserInteractionAt = ProcessInfo.processInfo.systemUptime
        }
        // A game holding the pointer: Esc is WebKit's way to give the cursor back, so it goes
        // to the page before it closes Find or a Peek card.
        if event.keyCode == 53, let locked = PointerLock.lockedWebView, window.firstResponder === locked {
            return event
        }
        // Peek: Esc closes the card, ⌘↩ keeps it as a tab, ⇧⌘↩ puts it in split view.
        if state.peekTab != nil, state.commandBar == nil, state.prompt == nil, state.pageContextMenu == nil {
            let keys = event.modifierFlags.intersection([.command, .shift, .option, .control])
            if event.keyCode == 53, keys.isEmpty {
                state.closePeek()
                return nil
            }
            if event.keyCode == 36 || event.keyCode == 76, keys == .command || keys == [.command, .shift] {
                state.openPeekAsTab(split: keys.contains(.shift))
                return nil
            }
        }
        if event.keyCode == 53, state.commandBar == nil, state.prompt == nil, state.pageContextMenu == nil { // Esc
            if state.findVisible {
                state.closeFind()
                return nil
            }
            if !state.multiSelectedTabIDs.isEmpty {
                state.multiSelectedTabIDs.removeAll()
                return nil
            }
        }
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        // The saved-password / card / contact autofill lists under a form field take ↓ ↑ Return Esc from the page.
        if window.firstResponder is WKWebView, flags.intersection([.command, .control, .option]).isEmpty,
           let tab = state.selectedTab,
           tab.handlePasswordSuggestionKey(event) || tab.handleCardSuggestionKey(event) || tab.handleContactSuggestionKey(event) {
            return nil
        }
        // Browser shortcuts a page must not take (Chrome reserves the same ones). Left to the
        // menu, a key reaches it only after the focused page has seen it and handed it back,
        // which is slow on a busy page and never happens if the page swallows it: ⌘T opened the
        // command bar late (typing went into the page's text field meanwhile) or not at all, and
        // a web terminal could keep ⌘W from closing its tab.
        if window.firstResponder is WKWebView, Self.isReserved(event, flags: flags),
           NSApp.mainMenu?.performKeyEquivalent(with: event) == true {
            return nil
        }
        if !flags.intersection([.command, .control, .option]).isEmpty, ExtensionManager.shared.handleKeyEvent(event) {
            return nil
        }
        return event
    }

    /// New Tab, Open Location, Close Tab, Reopen Closed Tab, Quit, New Incognito Window / Space /
    /// Folder and Next / Previous Tab, on whatever keys they have (⌘T, ⌘L, ⌘W… unless the user
    /// changed them: `MenuShortcuts.reservedIDs`). Shortcuts web apps commonly use for
    /// themselves (⌘S, ⌘F, ⌘[ / ⌘], ⌘1–9, ⌥⌘ arrows) still go to the page first.
    private static func isReserved(_ event: NSEvent, flags: NSEvent.ModifierFlags) -> Bool {
        let modifiers = flags.intersection([.command, .control, .option, .shift])
        guard !modifiers.intersection([.command, .control, .option]).isEmpty else { return false }
        return MenuShortcuts.isReserved(event, modifiers: modifiers)
    }
}

extension BrowserWindowController: NSWindowDelegate {
    func windowDidResize(_ notification: Notification) {
        layoutTrafficLights()
        boundsChanged()
    }
    func windowDidMove(_ notification: Notification) { boundsChanged() }

    /// `windows.onBoundsChanged` (WebKit has no such event), sent once the window settles.
    private func boundsChanged() {
        guard !state.isPrivate else { return }
        if state !== BrowserState.shared { state.scheduleSave(sidebar: false) }
        boundsDebouncer.schedule { ExtensionEventPush.shared.emitWindowEvent("windows.onBoundsChanged") }
    }
    func windowDidBecomeKey(_ notification: Notification) { layoutTrafficLights() }
    func windowDidBecomeMain(_ notification: Notification) {
        layoutTrafficLights()
        state.ext?.controller.didFocusWindow(ExtensionManager.shared.windowAdapter(for: state))
    }

    /// An additional window's tabs go with it, so PDFs with changes ask to keep them first.
    func windowShouldClose(_ sender: NSWindow) -> Bool {
        guard onClose != nil, state.allTabs.contains(where: { $0.pdf?.hasUnsavedChanges == true }) else { return true }
        Task { @MainActor [weak self] in
            guard let self, await self.state.keepPDFChanges(in: self.state.allTabs, before: "close the window") else { return }
            self.window.close()
        }
        return false
    }

    func windowWillClose(_ notification: Notification) {
        guard onClose != nil else { return }
        DispatchQueue.main.async { [weak self] in
            self?.onClose?()
            self?.onClose = nil
        }
    }

    func windowWillEnterFullScreen(_ notification: Notification) { state.isFullscreen = true }
    func windowDidExitFullScreen(_ notification: Notification) {
        state.isFullscreen = false
        layoutTrafficLights()
    }

    func windowDidEndLiveResize(_ notification: Notification) { layoutTrafficLights() }
}

/// Decides whether a themed window is see-through, and applies the theme's background blur.
///
/// A transparent window (`isOpaque = false`) is expensive: the window server has to blend the
/// whole window over what is behind it on every frame any part of it redraws, which more than
/// doubles GPU time (25% -> 59% on M1) and cuts ~3.3 points off Speedometer 3.1 even on M5 Pro.
/// Vibrancy (`NSVisualEffectView`) and Glass (`GlassBackdrop`, a `windowServerAware`
/// `CABackdropLayer`) both composite behind-window blur inside an *opaque* window, so windows
/// stay opaque unless `GlassBackdrop` is unavailable and Glass falls back to `WindowBlur`.
final class WindowSurface {
    private var pending: DispatchWorkItem?
    private var applied = false

    func apply(_ theme: Theme, tint: NSColor, to window: NSWindow) {
        let isGlass = theme.style == .glass
        let legacyClear = isGlass && !GlassBackdrop.isAvailable
        WindowBlur.setRadius(legacyClear ? theme.blurRadius : 0, for: window)
        // Glass via `CABackdropLayer` still needs a clear window background so `NSThemeFrame`
        // doesn't paint a solid fill below the backdrop layer, while `window.isOpaque` stays true.
        let background: NSColor = isGlass ? .clear : tint
        if window.backgroundColor != background { window.backgroundColor = background }

        pending?.cancel()
        pending = nil
        guard window.isOpaque == legacyClear else { applied = true; return }
        if legacyClear || !applied {
            window.isOpaque = !legacyClear
        } else {
            // Leaving legacy clear Glass: the new background fades in, and until it has, parts
            // of the window are still see-through. Stay clear until it is fully there.
            let item = DispatchWorkItem { [weak window] in window?.isOpaque = true }
            pending = item
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.8, execute: item)
        }
        applied = true
    }
}

/// Adjustable blur of whatever is behind the window.
///
/// AppKit only exposes fixed "materials"; the window server has had a per-window blur radius
/// for a long time (terminals use it), so we look it up at runtime and fall back gracefully.
enum WindowBlur {
    private typealias ConnectionFn = @convention(c) () -> Int32
    private typealias SetBlurFn = @convention(c) (Int32, Int32, Int32) -> Int32

    private static let handle = dlopen(nil, RTLD_NOW)
    private static let connection: ConnectionFn? = {
        guard let symbol = dlsym(handle, "CGSMainConnectionID") else { return nil }
        return unsafeBitCast(symbol, to: ConnectionFn.self)
    }()

    private static let setBlur: SetBlurFn? = {
        guard let symbol = dlsym(handle, "CGSSetWindowBackgroundBlurRadius") else { return nil }
        return unsafeBitCast(symbol, to: SetBlurFn.self)
    }()

    static var isAvailable: Bool { connection != nil && setBlur != nil }

    static func setRadius(_ radius: Double, for window: NSWindow) {
        guard let connection, let setBlur, window.windowNumber > 0 else { return }
        _ = setBlur(connection(), Int32(window.windowNumber), Int32(max(0, min(100, radius.rounded()))))
    }
}
