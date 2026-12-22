import Observation
import QuartzCore
import SwiftUI

// MARK: - Horizontal layout chrome

/// The top of the window in the horizontal layout: a row of tabs (with the traffic lights at
/// its start), then a toolbar with back / forward, the address and the window's buttons.
struct HorizontalChrome: View {
    @Environment(BrowserState.self) private var state

    var body: some View {
        VStack(spacing: 0) {
            TabStrip()
                .frame(height: BrowserWindowController.tabStripHeight)
            HorizontalToolbar()
                .frame(height: BrowserWindowController.toolbarHeight)
            if state.bookmarksBarShowing {
                BookmarksBar()
                    .frame(height: BrowserWindowController.bookmarksBarHeight)
                    .transition(.opacity)
            }
        }
        .background(WindowDragArea())
    }
}

/// Tabs across the top: favourites and pinned tabs as icon-only tiles, then the space's tabs,
/// each a separate rounded rectangle that shares out the width left.
struct TabStrip: View {
    @Environment(BrowserState.self) private var state
    @Environment(AppSettings.self) private var settings

    static let height: CGFloat = 30
    static let gap: CGFloat = 5
    static let compactGap: CGFloat = 2
    static let minWidth: CGFloat = 96
    static let shrinkMinWidth: CGFloat = 26
    static let maxWidth: CGFloat = 220

    /// Gap between items in the horizontal strip: normal `gap` in scroll mode, tightening down
    /// to `compactGap` in shrink mode once tabs narrow below 64pt.
    static func itemGap(fittedAtDefaultGap fitted: CGFloat, overflow: HorizontalTabOverflow) -> CGFloat {
        guard overflow == .shrink, fitted < 64 else { return gap }
        let t = max(0, min(1, (fitted - 32) / 32))
        return (compactGap + t * (gap - compactGap)).rounded()
    }

    /// Computes tab width, spacing, content width, and overflow state for a row of regular tabs.
    static func regularLayout(
        count: Int,
        viewportWidth: CGFloat,
        overflow: HorizontalTabOverflow
    ) -> (tabWidth: CGFloat, gap: CGFloat, contentWidth: CGFloat, overflows: Bool) {
        guard count > 0 else { return (maxWidth, gap, 0, false) }
        let floorWidth = overflow == .scroll ? minWidth : shrinkMinWidth
        let fittedDefault = (viewportWidth - gap * CGFloat(count - 1)) / CGFloat(count)
        let spacing = itemGap(fittedAtDefaultGap: fittedDefault, overflow: overflow)
        let fitted = (viewportWidth - spacing * CGFloat(count - 1)) / CGFloat(count)
        let width = min(maxWidth, max(floorWidth, fitted.rounded(.down)))
        let contentWidth = width * CGFloat(count) + spacing * CGFloat(count - 1)
        return (width, spacing, contentWidth, contentWidth > viewportWidth + 0.5)
    }

    var body: some View {
        let space = state.spaces.isEmpty ? nil : state.currentSpace
        // Worked out once and handed down, as the sidebar does (see `SpacePage`).
        let selectedID = space?.selectedTabID
        let favorites = state.favorites
        let sidewaysFolders = settings.tabs.horizontalFolderStyle == .sideways
        let overflowMode = settings.tabs.horizontalTabOverflow
        let unified = settings.tabs.unifiedTabArea
        HStack(spacing: Self.gap) {
            // Room for the traffic lights, which the window controller centres in this row.
            Color.clear.frame(width: state.isFullscreen ? 2 : 70, height: 1)

            if let space {
                ForEach(favorites) { tab in
                    CompactStripTab(tab: tab, section: .favorites, selected: tab.id == selectedID, space: space)
                }
                if unified {
                    if !favorites.isEmpty {
                        StripSectionDivider()
                    }
                    UnifiedStripTabs(
                        space: space,
                        selectedID: selectedID,
                        sidewaysFolders: sidewaysFolders,
                        overflowMode: overflowMode
                    )
                } else if sidewaysFolders {
                    if !favorites.isEmpty {
                        StripSectionDivider()
                    }
                    SidewaysStripTabs(space: space, selectedID: selectedID, overflowMode: overflowMode)
                } else {
                    if !favorites.isEmpty && !space.pinnedItems.isEmpty {
                        StripSectionDivider()
                    }
                    ForEach(space.pinnedItems) { item in
                        switch item {
                        case .tab(let tab):
                            CompactStripTab(tab: tab, section: .pinned, selected: tab.id == selectedID, space: space)
                        case .folder(let folder):
                            StripFolder(folder: folder, space: space, selectedID: selectedID)
                        }
                    }
                    if !favorites.isEmpty || !space.pinnedItems.isEmpty {
                        StripSectionDivider()
                    }
                    RegularStripTabs(space: space, selectedID: selectedID, overflowMode: overflowMode)
                }
            }
        }
        .padding(.leading, 8)
        .padding(.trailing, 8)
        .padding(.top, 4)
        .frame(maxHeight: .infinity)
        .animation(Motion.snappy, value: space?.tabs.map(\.id))
        .animation(Motion.snappy, value: space?.tabItems.map(\.id))
        .animation(Motion.snappy, value: space?.pinnedItems.map(\.id))
        .animation(Motion.snappy, value: space?.folders.map(\.isOpen))
        .animation(Motion.snappy, value: space?.folders.flatMap { $0.items.map(\.id) })
        .animation(Motion.snappy, value: favorites.map(\.id))
        .animation(Motion.snappy, value: sidewaysFolders)
        .animation(Motion.snappy, value: overflowMode)
        .animation(Motion.snappy, value: unified)
    }
}

/// Horizontal strip in unified tab area mode: folders and regular tabs share one ordered list
/// (like Chrome's tab strip with tab groups), with no separate pinned section or inner divider.
private struct UnifiedStripTabs: View {
    @Environment(BrowserState.self) private var state
    let space: Space
    let selectedID: UUID?
    let sidewaysFolders: Bool
    let overflowMode: HorizontalTabOverflow

    var body: some View {
        GeometryReader { geo in
            let items = space.tabItems.filter { item in
                switch item {
                case .tab(let tab): !tab.isHidden
                case .folder: true
                }
            }
            let plusSlot = TabStrip.height + TabStrip.gap
            let viewportWidth = max(0, geo.size.width - plusSlot)
            let layout = measure(viewportWidth: viewportWidth, items: items)

            HStack(spacing: 0) {
                TabStripScrollView(
                    viewportWidth: viewportWidth,
                    contentWidth: layout.contentWidth,
                    height: geo.size.height,
                    selectedRange: layout.selectedRange,
                    revealKey: selectedID,
                    spaceID: space.id
                ) {
                    HStack(spacing: layout.outerGap) {
                        ForEach(items) { item in
                            switch item {
                            case .tab(let tab):
                                StripTab(tab: tab, section: .tabs, selected: tab.id == selectedID, space: space, tabWidth: layout.tabWidth)
                                    .frame(width: layout.tabWidth)
                                    .id(tab.id)
                            case .folder(let folder):
                                if sidewaysFolders {
                                    SidewaysStripFolder(
                                        folder: folder,
                                        section: .tabs,
                                        space: space,
                                        selectedID: selectedID,
                                        tabWidth: layout.tabWidth,
                                        innerGap: layout.innerGap
                                    )
                                    .id(folder.id)
                                } else {
                                    StripFolder(
                                        folder: folder,
                                        section: .tabs,
                                        space: space,
                                        selectedID: selectedID
                                    )
                                    .id(folder.id)
                                }
                            }
                        }
                    }
                    .frame(height: geo.size.height)
                }

                if layout.contentWidth > 0 {
                    Color.clear.frame(width: TabStrip.gap, height: 1)
                }

                NewStripTabButton()
                    .onDrop(of: tabDropTypes, delegate: TabDropDelegate(target: nil, section: .tabs, space: space, state: state))

                // The rest of the row drops a tab or folder at the end of the unified list.
                if !layout.overflows {
                    Color.clear
                        .frame(maxWidth: .infinity)
                        .frame(height: TabStrip.height)
                        .contentShape(Rectangle())
                        .onDrop(of: tabDropTypes, delegate: TabDropDelegate(target: nil, section: .tabs, space: space, state: state))
                        .allowsHitTesting(state.draggingTab != nil || state.draggingFolder != nil)
                }
            }
            .frame(height: geo.size.height)
        }
    }

    private func measure(
        viewportWidth: CGFloat,
        items: [TabItem]
    ) -> (tabWidth: CGFloat, outerGap: CGFloat, innerGap: CGFloat, contentWidth: CGFloat, overflows: Bool, selectedRange: ClosedRange<CGFloat>?) {
        var fixedItemsWidth: CGFloat = 0
        var looseTabCount = 0
        var openFolderTabCount = 0
        var innerGapCount = 0

        for item in items {
            switch item {
            case .tab:
                looseTabCount += 1
            case .folder(let folder):
                if sidewaysFolders {
                    let measured = SidewaysStripFolder.measureTree(folder, renamingID: state.renamingFolderID)
                    fixedItemsWidth += measured.fixedWidth
                    openFolderTabCount += measured.openTabCount
                    innerGapCount += measured.innerGapCount
                } else {
                    let renaming = state.renamingFolderID == folder.id
                    let showing = folder.allTabs.contains { $0.id == selectedID }
                    fixedItemsWidth += StripFolder.measuredWidth(for: folder, renaming: renaming, showingSelected: showing)
                }
            }
        }

        let flexCount = looseTabCount + openFolderTabCount
        let outerGapCount = CGFloat(max(0, items.count - 1))
        let floorWidth = overflowMode == .scroll ? TabStrip.minWidth : TabStrip.shrinkMinWidth

        let outerGap: CGFloat
        let innerGap: CGFloat
        let tabWidth: CGFloat
        if flexCount > 0 {
            let defaultFixed = fixedItemsWidth + TabStrip.gap * outerGapCount + SidewaysStripFolder.innerGap * CGFloat(innerGapCount)
            let fittedDefault = (viewportWidth - defaultFixed) / CGFloat(flexCount)
            outerGap = TabStrip.itemGap(fittedAtDefaultGap: fittedDefault, overflow: overflowMode)
            innerGap = overflowMode == .shrink ? max(TabStrip.compactGap, min(SidewaysStripFolder.innerGap, outerGap)) : SidewaysStripFolder.innerGap
            let totalFixed = fixedItemsWidth + outerGap * outerGapCount + innerGap * CGFloat(innerGapCount)
            let fitted = (viewportWidth - totalFixed) / CGFloat(flexCount)
            tabWidth = min(TabStrip.maxWidth, max(floorWidth, fitted.rounded(.down)))
        } else {
            outerGap = TabStrip.gap
            innerGap = SidewaysStripFolder.innerGap
            tabWidth = TabStrip.maxWidth
        }

        var cursor: CGFloat = 0
        var selectedRange: ClosedRange<CGFloat>?
        var added = false
        func advanceGap() {
            if added { cursor += outerGap }
            added = true
        }

        for item in items {
            advanceGap()
            switch item {
            case .tab(let tab):
                if tab.id == selectedID { selectedRange = cursor...(cursor + tabWidth) }
                cursor += tabWidth
            case .folder(let folder):
                let start = cursor
                if sidewaysFolders {
                    let walked = SidewaysStripFolder.walkTree(
                        folder, start: cursor, tabWidth: tabWidth, innerGap: innerGap,
                        selectedID: selectedID, renamingID: state.renamingFolderID
                    )
                    cursor = walked.end
                    if let hit = walked.selectedRange { selectedRange = hit }
                } else {
                    let renaming = state.renamingFolderID == folder.id
                    let showing = folder.allTabs.contains { $0.id == selectedID }
                    let width = StripFolder.measuredWidth(for: folder, renaming: renaming, showingSelected: showing)
                    cursor += width
                    if showing { selectedRange = start...cursor }
                }
            }
        }

        return (tabWidth, outerGap, innerGap, cursor, cursor > viewportWidth + 0.5, selectedRange)
    }
}

/// Horizontal strip in Chrome tab-group mode: loose pinned tabs, sideways-expanding folders,
/// and regular tabs share the flexible width and scroll or shrink when the strip fills up.
private struct SidewaysStripTabs: View {
    @Environment(BrowserState.self) private var state
    let space: Space
    let selectedID: UUID?
    let overflowMode: HorizontalTabOverflow

    var body: some View {
        GeometryReader { geo in
            let pinnedItems = space.pinnedItems
            let regularTabs = space.tabs.filter { !$0.isHidden }
            let hasDivider = !pinnedItems.isEmpty && !regularTabs.isEmpty
            let plusSlot = TabStrip.height + TabStrip.gap
            let viewportWidth = max(0, geo.size.width - plusSlot)
            let layout = measure(
                viewportWidth: viewportWidth,
                pinnedItems: pinnedItems,
                regularTabs: regularTabs,
                hasDivider: hasDivider
            )

            HStack(spacing: 0) {
                TabStripScrollView(
                    viewportWidth: viewportWidth,
                    contentWidth: layout.contentWidth,
                    height: geo.size.height,
                    selectedRange: layout.selectedRange,
                    revealKey: selectedID,
                    spaceID: space.id
                ) {
                    HStack(spacing: layout.outerGap) {
                        ForEach(pinnedItems) { item in
                            switch item {
                            case .tab(let tab):
                                CompactStripTab(tab: tab, section: .pinned, selected: tab.id == selectedID, space: space)
                                    .id(tab.id)
                            case .folder(let folder):
                                SidewaysStripFolder(
                                    folder: folder,
                                    space: space,
                                    selectedID: selectedID,
                                    tabWidth: layout.tabWidth,
                                    innerGap: layout.innerGap
                                )
                                .id(folder.id)
                            }
                        }
                        if hasDivider {
                            StripSectionDivider()
                        }
                        ForEach(regularTabs) { tab in
                            StripTab(tab: tab, selected: tab.id == selectedID, space: space, tabWidth: layout.tabWidth)
                                .frame(width: layout.tabWidth)
                                .id(tab.id)
                        }
                    }
                    .frame(height: geo.size.height)
                }

                if layout.contentWidth > 0 {
                    Color.clear.frame(width: TabStrip.gap, height: 1)
                }

                NewStripTabButton()
                    .onDrop(of: tabDropTypes, delegate: TabDropDelegate(target: nil, section: .tabs, space: space, state: state))

                // The rest of the row drops a tab at the end of the regular tab list.
                if !layout.overflows {
                    Color.clear
                        .frame(maxWidth: .infinity)
                        .frame(height: TabStrip.height)
                        .contentShape(Rectangle())
                        .onDrop(of: tabDropTypes, delegate: TabDropDelegate(target: nil, section: .tabs, space: space, state: state))
                        .allowsHitTesting(state.draggingTab != nil)
                }
            }
            .frame(height: geo.size.height)
        }
    }

    private func measure(
        viewportWidth: CGFloat,
        pinnedItems: [PinnedItem],
        regularTabs: [Tab],
        hasDivider: Bool
    ) -> (tabWidth: CGFloat, outerGap: CGFloat, innerGap: CGFloat, contentWidth: CGFloat, overflows: Bool, selectedRange: ClosedRange<CGFloat>?) {
        let outerCount = pinnedItems.count + (hasDivider ? 1 : 0) + regularTabs.count
        var fixedItemsWidth: CGFloat = hasDivider ? 5.5 : 0
        var openFolderTabCount = 0
        var innerGapCount = 0

        for item in pinnedItems {
            switch item {
            case .tab:
                fixedItemsWidth += 36
            case .folder(let folder):
                let measured = SidewaysStripFolder.measureTree(folder, renamingID: state.renamingFolderID)
                fixedItemsWidth += measured.fixedWidth
                openFolderTabCount += measured.openTabCount
                innerGapCount += measured.innerGapCount
            }
        }

        let flexCount = regularTabs.count + openFolderTabCount
        let outerGapCount = CGFloat(max(0, outerCount - 1))
        let floorWidth = overflowMode == .scroll ? TabStrip.minWidth : TabStrip.shrinkMinWidth

        let outerGap: CGFloat
        let innerGap: CGFloat
        let tabWidth: CGFloat
        if flexCount > 0 {
            let defaultFixed = fixedItemsWidth + TabStrip.gap * outerGapCount + SidewaysStripFolder.innerGap * CGFloat(innerGapCount)
            let fittedDefault = (viewportWidth - defaultFixed) / CGFloat(flexCount)
            outerGap = TabStrip.itemGap(fittedAtDefaultGap: fittedDefault, overflow: overflowMode)
            innerGap = overflowMode == .shrink ? max(TabStrip.compactGap, min(SidewaysStripFolder.innerGap, outerGap)) : SidewaysStripFolder.innerGap
            let totalFixed = fixedItemsWidth + outerGap * outerGapCount + innerGap * CGFloat(innerGapCount)
            let fitted = (viewportWidth - totalFixed) / CGFloat(flexCount)
            tabWidth = min(TabStrip.maxWidth, max(floorWidth, fitted.rounded(.down)))
        } else {
            outerGap = TabStrip.gap
            innerGap = SidewaysStripFolder.innerGap
            tabWidth = TabStrip.maxWidth
        }

        var cursor: CGFloat = 0
        var selectedRange: ClosedRange<CGFloat>?
        var added = false
        func advanceGap() {
            if added { cursor += outerGap }
            added = true
        }

        for item in pinnedItems {
            advanceGap()
            switch item {
            case .tab(let tab):
                if tab.id == selectedID { selectedRange = cursor...(cursor + 36) }
                cursor += 36
            case .folder(let folder):
                let walked = SidewaysStripFolder.walkTree(
                    folder, start: cursor, tabWidth: tabWidth, innerGap: innerGap,
                    selectedID: selectedID, renamingID: state.renamingFolderID
                )
                cursor = walked.end
                if let hit = walked.selectedRange { selectedRange = hit }
            }
        }
        if hasDivider {
            advanceGap()
            cursor += 5.5
        }
        for tab in regularTabs {
            advanceGap()
            if tab.id == selectedID { selectedRange = cursor...(cursor + tabWidth) }
            cursor += tabWidth
        }

        return (tabWidth, outerGap, innerGap, cursor, cursor > viewportWidth + 0.5, selectedRange)
    }
}

/// The space's regular tabs and the new-tab button. In scroll mode, tabs share the width down to
/// `minWidth` and scroll past that; in shrink mode, tabs keep narrowing down to icon-only tiles.
private struct RegularStripTabs: View {
    @Environment(BrowserState.self) private var state
    let space: Space
    let selectedID: UUID?
    let overflowMode: HorizontalTabOverflow

    var body: some View {
        GeometryReader { geo in
            let tabs = space.tabs.filter { !$0.isHidden }
            let plusSlot = TabStrip.height + TabStrip.gap
            let viewportWidth = max(0, geo.size.width - plusSlot)
            let layout = TabStrip.regularLayout(count: tabs.count, viewportWidth: viewportWidth, overflow: overflowMode)
            let selectedRange: ClosedRange<CGFloat>? = tabs.firstIndex(where: { $0.id == selectedID }).map { index in
                let start = CGFloat(index) * (layout.tabWidth + layout.gap)
                return start...(start + layout.tabWidth)
            }

            HStack(spacing: 0) {
                TabStripScrollView(
                    viewportWidth: viewportWidth,
                    contentWidth: layout.contentWidth,
                    height: geo.size.height,
                    selectedRange: selectedRange,
                    revealKey: selectedID,
                    spaceID: space.id
                ) {
                    HStack(spacing: layout.gap) {
                        ForEach(tabs) { tab in
                            StripTab(tab: tab, selected: tab.id == selectedID, space: space, tabWidth: layout.tabWidth)
                                .frame(width: layout.tabWidth)
                                .id(tab.id)
                        }
                    }
                    .frame(height: geo.size.height)
                }

                if !tabs.isEmpty {
                    Color.clear.frame(width: TabStrip.gap, height: 1)
                }

                NewStripTabButton()
                    .onDrop(of: tabDropTypes, delegate: TabDropDelegate(target: nil, section: .tabs, space: space, state: state))

                // The rest of the row drops a tab at the end of the list.
                if !layout.overflows {
                    Color.clear
                        .frame(maxWidth: .infinity)
                        .frame(height: TabStrip.height)
                        .contentShape(Rectangle())
                        .onDrop(of: tabDropTypes, delegate: TabDropDelegate(target: nil, section: .tabs, space: space, state: state))
                        .allowsHitTesting(state.draggingTab != nil)
                }
            }
            .frame(height: geo.size.height)
        }
    }
}

/// Horizontal scroll container for the tab strip. Keeps a single `ScrollView` mounted across
/// overflow transitions, converts vertical/diagonal scroll gestures and mouse wheel ticks into
/// smooth horizontal scrolling across the full strip height, shows edge fades where tabs extend
/// off-screen, and reveals the selected tab only when it is out of view.
private struct TabStripScrollView<Content: View>: View {
    @Environment(BrowserState.self) private var state
    @Environment(AppSettings.self) private var settings
    @Environment(StripDropdownController.self) private var dropdown
    @Environment(TabHoverPreviewController.self) private var hoverPreview

    let viewportWidth: CGFloat
    let contentWidth: CGFloat
    let height: CGFloat
    let selectedRange: ClosedRange<CGFloat>?
    let revealKey: UUID?
    let spaceID: UUID
    @ViewBuilder let content: () -> Content

    @State private var controller = TabStripScrollController()

    private var overflows: Bool { contentWidth > viewportWidth + 0.5 }
    private var visibleWidth: CGFloat { overflows ? viewportWidth : min(viewportWidth, contentWidth) }

    var body: some View {
        // Edge fades are applied directly as a `CAGradientLayer` mask on the backing
        // `NSScrollView` (in `TabStripScrollController`) rather than SwiftUI's `.mask`,
        // because `.mask` on a `ScrollView` routes hit-testing to `NSHostingView` and
        // breaks `.onDrag` for tabs inside the strip.
        ScrollView(.horizontal) {
            content()
                .background(TabStripScrollAttach(controller: controller))
        }
        .scrollIndicators(.never)
        .scrollDisabled(!overflows)
        .frame(width: max(0, visibleWidth), height: height)
        .background(
            TabStripScrollCatcher(
                controller: controller,
                canHandle: { [weak state, weak dropdown] in
                    guard let state else { return false }
                    return state.commandBar == nil
                        && state.prompt == nil
                        && state.pageContextMenu == nil
                        && state.screenshot == nil
                        && dropdown?.open == nil
                }
            )
        )
        .onAppear {
            configureController()
            if let range = selectedRange {
                controller.reveal(range, animated: false)
            }
        }
        .onChange(of: contentWidth) { _, _ in
            controller.updateMetrics(contentWidth: contentWidth, viewportWidth: viewportWidth, animationsEnabled: settings.animationsEnabled)
        }
        .onChange(of: viewportWidth) { _, _ in
            controller.updateMetrics(contentWidth: contentWidth, viewportWidth: viewportWidth, animationsEnabled: settings.animationsEnabled)
        }
        .onChange(of: revealKey) { _, _ in
            guard let range = selectedRange else { return }
            controller.reveal(range, animated: true)
        }
        .onChange(of: spaceID) { _, _ in
            guard let range = selectedRange else { return }
            controller.reveal(range, animated: false)
        }
        .onChange(of: settings.animationsEnabled) { _, enabled in
            controller.animationsEnabled = enabled
        }
    }

    private func configureController() {
        controller.onScrollBegan = { [weak hoverPreview] in
            hoverPreview?.dismiss()
        }
        controller.updateMetrics(contentWidth: contentWidth, viewportWidth: viewportWidth, animationsEnabled: settings.animationsEnabled)
    }
}

/// Drives the `NSScrollView` backing SwiftUI's horizontal tab strip `ScrollView`.
@MainActor
final class TabStripScrollController {
    private static let fadeWidth: CGFloat = 14

    weak var scrollView: NSScrollView?
    var contentWidth: CGFloat = 0
    var viewportWidth: CGFloat = 0
    var animationsEnabled: Bool = true
    var onFadeChange: ((Bool, Bool) -> Void)?
    var onScrollBegan: (() -> Void)?

    private var fadeLeft = false
    private var fadeRight = false
    private var boundsObserver: NSObjectProtocol?
    private var frameObserver: NSObjectProtocol?
    private let fadeMaskLayer = CAGradientLayer()
    private var lastMaskState: (left: Bool, right: Bool, bounds: CGRect)?

    private enum GestureAxis { case horizontal, vertical }
    private var gestureAxis: GestureAxis?
    private var gestureAccumulated: CGPoint = .zero

    private var targetX: CGFloat?
    private var animTimer: Timer?
    private var pendingReveal: (range: ClosedRange<CGFloat>, animated: Bool)?

    var canScroll: Bool { maxOffset > 0.5 }

    var maxOffset: CGFloat {
        let docWidth = max(contentWidth, scrollView?.documentView?.bounds.width ?? 0)
        let visWidth = scrollView.map { $0.contentView.bounds.width } ?? viewportWidth
        let effectiveViewport = visWidth > 1 ? visWidth : viewportWidth
        return max(0, docWidth - effectiveViewport)
    }

    var currentX: CGFloat {
        scrollView?.contentView.bounds.origin.x ?? 0
    }

    deinit {
        animTimer?.invalidate()
        if let boundsObserver { NotificationCenter.default.removeObserver(boundsObserver) }
        if let frameObserver { NotificationCenter.default.removeObserver(frameObserver) }
    }

    func attach(scrollView: NSScrollView) {
        guard self.scrollView !== scrollView else { return }
        if let boundsObserver {
            NotificationCenter.default.removeObserver(boundsObserver)
            self.boundsObserver = nil
        }
        if let frameObserver {
            NotificationCenter.default.removeObserver(frameObserver)
            self.frameObserver = nil
        }
        self.scrollView = scrollView
        lastMaskState = nil
        scrollView.usesPredominantAxisScrolling = false
        scrollView.verticalScrollElasticity = .none
        scrollView.horizontalScrollElasticity = .none
        scrollView.contentView.postsBoundsChangedNotifications = true
        scrollView.postsFrameChangedNotifications = true
        boundsObserver = NotificationCenter.default.addObserver(
            forName: NSView.boundsDidChangeNotification,
            object: scrollView.contentView,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.syncFades() }
        }
        frameObserver = NotificationCenter.default.addObserver(
            forName: NSView.frameDidChangeNotification,
            object: scrollView,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.updateFadeMask() }
        }
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.clampOrigin()
            if let pending = self.pendingReveal {
                self.pendingReveal = nil
                self.performReveal(pending.range, animated: pending.animated)
            }
        }
    }

    func updateMetrics(contentWidth: CGFloat, viewportWidth: CGFloat, animationsEnabled: Bool) {
        self.contentWidth = contentWidth
        self.viewportWidth = viewportWidth
        self.animationsEnabled = animationsEnabled
        DispatchQueue.main.async { [weak self] in
            self?.clampOrigin()
        }
    }

    func reveal(_ range: ClosedRange<CGFloat>, animated: Bool) {
        guard scrollView != nil else {
            pendingReveal = (range, animated)
            return
        }
        // Defer one turn so SwiftUI commits the updated documentView width before we scroll.
        DispatchQueue.main.async { [weak self] in
            self?.performReveal(range, animated: animated)
        }
    }

    private func performReveal(_ range: ClosedRange<CGFloat>, animated: Bool) {
        guard maxOffset > 0.5 else {
            stopAnimation()
            setOriginX(0)
            return
        }
        let current = targetX ?? currentX
        let visWidth = scrollView.map { $0.contentView.bounds.width } ?? viewportWidth
        let effectiveViewport = visWidth > 1 ? visWidth : viewportWidth
        let pad: CGFloat = 12
        let destination: CGFloat
        if range.lowerBound < current {
            destination = max(0, range.lowerBound - pad)
        } else if range.upperBound > current + effectiveViewport {
            destination = min(maxOffset, range.upperBound - effectiveViewport + pad)
        } else {
            return
        }
        if animated && animationsEnabled {
            animateTo(destination)
        } else {
            stopAnimation()
            setOriginX(destination)
        }
    }

    /// Consumes a scroll-wheel event over the tab strip, mapping horizontal, vertical, and
    /// diagonal trackpad gestures as well as discrete mouse wheel notches to horizontal scroll.
    func handleScroll(_ event: NSEvent) -> Bool {
        guard scrollView != nil, maxOffset > 0.5 else { return false }

        if event.hasPreciseScrollingDeltas {
            if event.phase == .mayBegin || event.phase == .began {
                stopAnimation()
                gestureAxis = nil
                gestureAccumulated = .zero
                if event.phase == .mayBegin { return true }
            }
            if event.phase == .ended || event.phase == .cancelled {
                // Keep `gestureAxis` locked for any momentum events that follow.
                return true
            }
            if event.momentumPhase == .ended || event.momentumPhase == .cancelled {
                gestureAxis = nil
                gestureAccumulated = .zero
                return true
            }

            let dx = event.scrollingDeltaX
            let dy = event.scrollingDeltaY
            if dx == 0 && dy == 0 { return true }

            let delta: CGFloat
            if event.phase == [] && event.momentumPhase == [] {
                stopAnimation()
                delta = abs(dx) >= abs(dy) ? dx : dy
            } else {
                if event.phase == .changed { stopAnimation() }
                if gestureAxis == nil {
                    gestureAccumulated.x += dx
                    gestureAccumulated.y += dy
                    if max(abs(gestureAccumulated.x), abs(gestureAccumulated.y)) >= 2 {
                        gestureAxis = abs(gestureAccumulated.x) >= abs(gestureAccumulated.y) ? .horizontal : .vertical
                    }
                }
                if let axis = gestureAxis {
                    delta = axis == .horizontal ? dx : dy
                } else {
                    delta = abs(dx) >= abs(dy) ? dx : dy
                }
            }

            if abs(delta) > 0.01 {
                onScrollBegan?()
                setOriginX(currentX - delta)
            }
            return true
        }

        // Discrete mouse wheel (or tilt wheel): accumulate notches and ease smoothly.
        let dx = event.scrollingDeltaX
        let dy = event.scrollingDeltaY
        let raw = abs(dx) >= abs(dy) ? dx : dy
        guard raw != 0 else { return true }

        onScrollBegan?()
        let base = targetX ?? currentX
        let destination = max(0, min(maxOffset, base - raw * 40))
        if animationsEnabled {
            animateTo(destination)
        } else {
            stopAnimation()
            setOriginX(destination)
        }
        return true
    }

    private func clampOrigin() {
        let limit = maxOffset
        if limit <= 0.5 {
            stopAnimation()
            setOriginX(0)
        } else {
            if let target = targetX, target > limit {
                targetX = limit
            }
            if currentX > limit {
                setOriginX(limit)
            } else {
                syncFades()
            }
        }
    }

    private func setOriginX(_ x: CGFloat) {
        guard let scrollView else { return }
        let clamped = max(0, min(x, maxOffset))
        let clip = scrollView.contentView
        if abs(clip.bounds.origin.x - clamped) > 0.01 {
            clip.setBoundsOrigin(NSPoint(x: clamped, y: clip.bounds.origin.y))
            scrollView.reflectScrolledClipView(clip)
        }
        syncFades(for: clamped)
    }

    private func syncFades(for x: CGFloat? = nil) {
        let limit = maxOffset
        let originX = x ?? currentX
        let left = limit > 0.5 && originX > 1
        let right = limit > 0.5 && originX < limit - 1
        if left != fadeLeft || right != fadeRight {
            fadeLeft = left
            fadeRight = right
            onFadeChange?(left, right)
        }
        updateFadeMask()
    }

    private func updateFadeMask() {
        guard let scrollView else { return }
        let bounds = scrollView.bounds
        let needsMask = (fadeLeft || fadeRight) && bounds.width > 1
        if let last = lastMaskState,
           last.left == fadeLeft, last.right == fadeRight, last.bounds == bounds,
           (scrollView.layer?.mask === fadeMaskLayer) == needsMask {
            return
        }
        lastMaskState = (fadeLeft, fadeRight, bounds)

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }

        guard needsMask else {
            if scrollView.layer?.mask === fadeMaskLayer {
                scrollView.layer?.mask = nil
            }
            return
        }

        scrollView.wantsLayer = true
        let width = bounds.width
        let edge = min(0.45, Double(Self.fadeWidth / width))
        let clear = NSColor.clear.cgColor
        let solid = NSColor.black.cgColor
        fadeMaskLayer.frame = bounds
        fadeMaskLayer.startPoint = CGPoint(x: 0, y: 0.5)
        fadeMaskLayer.endPoint = CGPoint(x: 1, y: 0.5)
        if fadeLeft && fadeRight {
            fadeMaskLayer.colors = [clear, solid, solid, clear]
            fadeMaskLayer.locations = [0, NSNumber(value: edge), NSNumber(value: 1 - edge), 1]
        } else if fadeLeft {
            fadeMaskLayer.colors = [clear, solid]
            fadeMaskLayer.locations = [0, NSNumber(value: edge)]
        } else {
            fadeMaskLayer.colors = [solid, clear]
            fadeMaskLayer.locations = [NSNumber(value: 1 - edge), 1]
        }
        if scrollView.layer?.mask !== fadeMaskLayer {
            scrollView.layer?.mask = fadeMaskLayer
        }
    }

    private func animateTo(_ destination: CGFloat) {
        targetX = max(0, min(destination, maxOffset))
        guard animTimer == nil else { return }
        let timer = Timer(timeInterval: 1.0 / 120.0, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.stepAnimation() }
        }
        RunLoop.main.add(timer, forMode: .common)
        animTimer = timer
    }

    private func stepAnimation() {
        guard let target = targetX else {
            stopAnimation()
            return
        }
        let clampedTarget = max(0, min(target, maxOffset))
        let current = currentX
        let diff = clampedTarget - current
        if abs(diff) < 0.5 {
            setOriginX(clampedTarget)
            stopAnimation()
        } else {
            setOriginX(current + diff * 0.24)
        }
    }

    private func stopAnimation() {
        animTimer?.invalidate()
        animTimer = nil
        targetX = nil
    }
}

/// Finds the `NSScrollView` backing SwiftUI's `ScrollView(.horizontal)` and attaches the controller.
private struct TabStripScrollAttach: NSViewRepresentable {
    let controller: TabStripScrollController

    final class FinderView: NSView {
        weak var controller: TabStripScrollController?

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToSuperview() {
            super.viewDidMoveToSuperview()
            attachIfFound()
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            attachIfFound()
        }

        func attachIfFound() {
            guard let scrollView = enclosingScrollView else { return }
            MainActor.assumeIsolated {
                controller?.attach(scrollView: scrollView)
            }
        }
    }

    func makeNSView(context: Context) -> FinderView {
        let view = FinderView()
        view.controller = controller
        return view
    }

    func updateNSView(_ view: FinderView, context: Context) {
        view.controller = controller
        view.attachIfFound()
    }
}

/// Intercepts scroll-wheel events over the horizontal tab strip (including gaps and top padding)
/// and routes them through `TabStripScrollController`.
private struct TabStripScrollCatcher: NSViewRepresentable {
    let controller: TabStripScrollController
    let canHandle: () -> Bool

    func makeNSView(context: Context) -> CatcherView {
        let view = CatcherView()
        view.controller = controller
        view.canHandle = canHandle
        return view
    }

    func updateNSView(_ view: CatcherView, context: Context) {
        view.controller = controller
        view.canHandle = canHandle
    }

    final class CatcherView: NSView {
        weak var controller: TabStripScrollController?
        var canHandle: (() -> Bool)?
        private var monitor: Any?
        private var trackingGesture = false

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if window == nil {
                removeMonitor()
            } else if monitor == nil {
                monitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] event in
                    self?.process(event) ?? event
                }
            }
        }

        deinit {
            removeMonitor()
        }

        private func removeMonitor() {
            if let monitor {
                NSEvent.removeMonitor(monitor)
                self.monitor = nil
            }
            trackingGesture = false
        }

        private func isOverStrip(_ event: NSEvent) -> Bool {
            let point = convert(event.locationInWindow, from: nil)
            // Cover the full 40pt tab strip height (including top padding above tabs and gaps).
            let topPad: CGFloat = 8
            let bottomPad: CGFloat = 2
            let expanded = CGRect(
                x: bounds.minX,
                y: isFlipped ? bounds.minY - topPad : bounds.minY - bottomPad,
                width: bounds.width,
                height: bounds.height + topPad + bottomPad
            )
            return expanded.contains(point)
        }

        private func process(_ event: NSEvent) -> NSEvent? {
            guard event.window === window, let controller, controller.canScroll else {
                trackingGesture = false
                return event
            }
            guard canHandle?() ?? true else {
                trackingGesture = false
                return event
            }

            let isPhased = event.phase != [] || event.momentumPhase != []
            if isPhased {
                if event.phase == .mayBegin || event.phase == .began {
                    trackingGesture = isOverStrip(event)
                }
                guard trackingGesture else { return event }
                let handled = MainActor.assumeIsolated { controller.handleScroll(event) }
                if event.momentumPhase == .ended || event.momentumPhase == .cancelled {
                    trackingGesture = false
                }
                return handled ? nil : event
            }

            // Discrete mouse wheel or non-phased precise scroll.
            trackingGesture = false
            guard isOverStrip(event) else { return event }
            let handled = MainActor.assumeIsolated { controller.handleScroll(event) }
            return handled ? nil : event
        }
    }
}

private struct StripSectionDivider: View {
    var body: some View {
        Capsule()
            .fill(.primary.opacity(0.14))
            .frame(width: 1.5, height: 16)
            .padding(.horizontal, 2)
    }
}

/// The look shared by every tile in the strip: a rounded rectangle standing on its own, filled
/// faintly at rest, more on hover, and raised when it is the tab on screen.
private struct StripTile: ViewModifier {
    let selected: Bool
    let hovering: Bool
    var groupTint: Color? = nil

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: 9, style: .continuous)
        let borderColor: Color = if selected, let groupTint {
            groupTint.opacity(0.55)
        } else {
            .primary.opacity(selected ? 0.08 : 0)
        }
        content
            .frame(height: TabStrip.height)
            .background {
                let fill = shape.fill(.primary.opacity(selected ? 0.17 : (hovering ? 0.10 : 0.05)))
                if selected { fill.shadow(color: .black.opacity(0.14), radius: 2.5, y: 1) } else { fill }
            }
            .overlay(shape.strokeBorder(borderColor, lineWidth: selected && groupTint != nil ? 1 : 0.5))
            .contentShape(shape)
    }
}

/// A regular tab (or a tab inside an expanded sideways folder): icon, title, and a close/unload
/// button on hover (or always on the tab on screen for regular tabs).
struct StripTab: View {
    @Environment(BrowserState.self) private var state
    @Environment(TabHoverPreviewController.self) private var hoverPreview
    @Environment(\.accent) private var accent
    let tab: Tab
    var section: TabSection = .tabs
    let selected: Bool
    let space: Space
    var folder: Folder? = nil
    var groupTint: Color? = nil
    var tabWidth: CGFloat = TabStrip.maxWidth
    @State private var hovering = false

    var body: some View {
        let renaming = state.renamingTabID == tab.id
        let iconOnly = tabWidth < 56 && !renaming
        let tight = tabWidth < 80
        let showClose = section == .tabs
            ? (hovering || selected || (AppSettings.shared.tabs.alwaysShowCloseButton && tabWidth >= 68))
            : hovering
        let multiSelected = state.multiSelectedTabIDs.contains(tab.id) && !selected
        let buttonSide: CGFloat = tight ? 16 : 18
        // A pinned tab that has left its page: hovered, its icon becomes the way back.
        let offerReturn = hovering && section != .tabs && tab.isAwayFromHome

        Group {
            if iconOnly {
                iconOnlyBody(buttonSide: buttonSide)
            } else {
                HStack(spacing: tight ? 5 : 7) {
                    // The icon and title don't take clicks, so a press on them lands on the tile. The
                    // strip is in the title bar, and AppKit drags the window from any view there that
                    // doesn't claim the click itself, so grabbing a tab by its title moved the window.
                    if offerReturn {
                        ReturnHomeButton(size: tight ? 14 : 15) { state.returnHome(tab) }
                    } else {
                        TabIcon(tab: tab, size: tight ? 14 : 15)
                            .opacity(tab.isAwake || selected ? 1 : 0.7)
                            .allowsHitTesting(false)
                    }

                    if renaming {
                        InlineRenameField(
                            initial: tab.displayTitle, placeholder: tab.pageTitle, size: 12.5,
                            commit: { state.rename(tab, to: $0) },
                            cancel: { state.renamingTabID = nil }
                        )
                    } else if !showClose || tabWidth >= 68 {
                        Text(tab.displayTitle)
                            .font(.system(size: 12.5, weight: .medium))
                            .foregroundStyle(.primary.opacity(selected ? 0.95 : (tab.isAwake ? 0.75 : 0.55)))
                            .lineLimit(1)
                            .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
                            .truncationMode(.tail)
                            .allowsHitTesting(false)
                    } else {
                        Spacer(minLength: 0)
                    }

                    if (tab.cameraInUse || tab.microphoneInUse), !tight || selected {
                        CaptureIndicator(tab: tab, size: buttonSide)
                    }

                    if (tab.isPlayingAudio || tab.isMuted), !tight || selected {
                        Button {
                            tab.setMuted(!tab.isMuted)
                        } label: {
                            Image(systemName: tab.isMuted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                                .font(.system(size: 9.5, weight: .semibold))
                                .foregroundStyle(.primary.opacity(0.65))
                                .symbolEffect(.variableColor.iterative, isActive: tab.isPlayingAudio && !tab.isMuted)
                                .frame(width: buttonSide, height: buttonSide)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(SquishButtonStyle())
                        .help(tab.isMuted ? "Unmute" : "Mute")
                        .transition(.scale.combined(with: .opacity))
                    }

                    if showClose, !renaming {
                        closeButton(size: buttonSide)
                    }
                }
                .padding(.leading, tight ? 7 : 10)
                .padding(.trailing, showClose ? (tight ? 4 : 6) : (tight ? 7 : 10))
            }
        }
        .modifier(StripTile(selected: selected, hovering: hovering, groupTint: groupTint))
        .overlay(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .strokeBorder(multiSelected ? accent.opacity(0.6) : .clear, lineWidth: 1)
                .allowsHitTesting(false)
        )
        .onTapGesture {
            hoverPreview.dismiss()
            guard !renaming else { return }
            let flags = NSApp.currentEvent?.modifierFlags ?? []
            if !flags.intersection([.command, .shift]).isEmpty {
                state.handleTabClick(tab, modifiers: flags)
            } else if (NSApp.currentEvent?.clickCount ?? 1) >= 2 {
                state.renamingTabID = tab.id
            } else {
                state.select(tab)
            }
        }
        .anchorPreference(key: TabHoverPreviewAnchorKey.self, value: .bounds) { [tab.id: $0] }
        .onHover { over in
            hovering = over
            if over { tab.preloadSessionStateIfNeeded() }
            if over, !selected, !renaming {
                hoverPreview.enter(tab)
            } else if over {
                hoverPreview.dismiss()
            } else {
                hoverPreview.exit(tab)
            }
        }
        .onDisappear {
            hoverPreview.exit(tab)
        }
        .onMiddleClick {
            hoverPreview.dismiss()
            state.close(tab)
        }
        .animation(Motion.quick, value: hovering)
        .animation(Motion.quick, value: selected)
        .animation(Motion.snappy, value: tab.isPlayingAudio)
        .help(tab.displayTitle)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text(tab.accessibilityDescription))
        .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
        .accessibilityAction { state.select(tab) }
        .tuffContextMenu { SidebarMenus.tab(tab, section: section, state: state) }
        .preventWindowDrag()
        .onDrag {
            hoverPreview.dismiss()
            state.beginSidebarDrag(tab: tab)
            return NSItemProvider(object: tab.id.uuidString as NSString)
        }
        .modifier(TabDropTarget(tab: tab, section: section, space: space, folder: folder, axis: .horizontal, cornerRadius: 9))
        .transition(.scale(scale: 0.85, anchor: .leading).combined(with: .opacity))
    }

    @ViewBuilder
    private func iconOnlyBody(buttonSide: CGFloat) -> some View {
        let iconSize: CGFloat = tabWidth < 34 ? 14 : 15
        if selected, tabWidth >= 46 {
            HStack(spacing: 2) {
                if hovering, section != .tabs, tab.isAwayFromHome {
                    ReturnHomeButton(size: 14) { state.returnHome(tab) }
                } else {
                    TabIcon(tab: tab, size: 14)
                        .allowsHitTesting(false)
                }
                Spacer(minLength: 0)
                closeButton(size: buttonSide)
            }
            .padding(.horizontal, 5)
        } else if selected, hovering {
            closeButton(size: 18)
                .frame(maxWidth: .infinity)
        } else {
            ZStack {
                TabIcon(tab: tab, size: iconSize)
                    .opacity(tab.isAwake || selected ? 1 : 0.7)
                    .allowsHitTesting(false)
                if tab.cameraInUse || tab.microphoneInUse {
                    Circle()
                        .fill(tab.captureMuted ? Color.primary.opacity(0.55) : Color.red)
                        .frame(width: 5.5, height: 5.5)
                        .offset(x: 6, y: -6)
                        .allowsHitTesting(false)
                } else if tab.isPlayingAudio || tab.isMuted {
                    Image(systemName: tab.isMuted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                        .font(.system(size: 7, weight: .bold))
                        .foregroundStyle(.primary.opacity(0.8))
                        .offset(x: 6, y: 6)
                        .allowsHitTesting(false)
                }
            }
            .frame(maxWidth: .infinity)
        }
    }

    private func closeButton(size: CGFloat) -> some View {
        Button {
            state.close(tab)
        } label: {
            Image(systemName: section == .tabs ? "xmark" : "minus")
                .font(.system(size: 8.5, weight: .bold))
                .foregroundStyle(.primary.opacity(0.65))
                .frame(width: size, height: size)
                .background(RoundedRectangle(cornerRadius: 5, style: .continuous).fill(.primary.opacity(hovering ? 0.1 : 0)))
                .contentShape(Rectangle())
        }
        .buttonStyle(SquishButtonStyle())
        .help(section == .tabs ? MenuShortcuts.help("Close Tab", #selector(AppDelegate.closeTab(_:))) : "Unload Tab")
        .transition(.opacity)
    }
}

/// Hover preview card for a tab in the horizontal strip: thumbnail, title, host, and sleep state.
private struct TabHoverPreviewCard: View {
    let tab: Tab

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ZStack {
                if let image = tab.previewImage {
                    Image(nsImage: image)
                        .resizable()
                        .aspectRatio(contentMode: .fill)
                        .frame(width: 224, height: 132)
                        .clipped()
                } else {
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(.primary.opacity(0.06))
                        .frame(width: 224, height: 96)
                        .overlay {
                            VStack(spacing: 6) {
                                TabIcon(tab: tab, size: 22)
                                Text(tab.isAwake ? "No preview yet" : "Sleeping tab")
                                    .font(.system(size: 11))
                                    .foregroundStyle(.primary.opacity(0.45))
                            }
                        }
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous).strokeBorder(.primary.opacity(0.1), lineWidth: 0.5))

            VStack(alignment: .leading, spacing: 3) {
                Text(tab.displayTitle)
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(.primary.opacity(0.92))
                    .lineLimit(2)
                if let host = tab.url?.displayHost, !host.isEmpty {
                    Text(host)
                        .font(.system(size: 11))
                        .foregroundStyle(.primary.opacity(0.55))
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                HStack(spacing: 6) {
                    if !tab.isAwake {
                        Label("Sleeping", systemImage: "moon.zzz.fill")
                            .font(.system(size: 10.5, weight: .medium))
                            .foregroundStyle(.secondary)
                    } else if tab.isPlayingAudio {
                        Label(tab.isMuted ? "Muted" : "Playing audio", systemImage: tab.isMuted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                            .font(.system(size: 10.5, weight: .medium))
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
        .padding(10)
        .frame(width: 244)
    }
}

/// Drives the fade-only tab hover preview card in the horizontal strip (replacing `NSPopover`,
/// whose system pop/scale transition is distracting while scanning tabs).
@Observable
final class TabHoverPreviewController {
    var tab: Tab?
    private var pendingTabID: UUID?
    private var showTask: Task<Void, Never>?
    private var hideTask: Task<Void, Never>?

    func enter(_ tab: Tab) {
        hideTask?.cancel()
        hideTask = nil
        pendingTabID = tab.id
        showTask?.cancel()
        if self.tab != nil {
            self.tab = tab
            return
        }
        let targetID = tab.id
        showTask = Task { @MainActor [weak self, weak tab] in
            try? await Task.sleep(for: .milliseconds(400))
            guard let self, let tab, !Task.isCancelled, self.pendingTabID == targetID else { return }
            self.tab = tab
        }
    }

    func exit(_ tab: Tab) {
        if pendingTabID == tab.id {
            pendingTabID = nil
            showTask?.cancel()
            showTask = nil
        }
        guard self.tab?.id == tab.id else { return }
        hideTask?.cancel()
        let targetID = tab.id
        hideTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(90))
            guard let self, !Task.isCancelled, self.tab?.id == targetID else { return }
            self.tab = nil
        }
    }

    func dismiss() {
        pendingTabID = nil
        showTask?.cancel()
        showTask = nil
        hideTask?.cancel()
        hideTask = nil
        tab = nil
    }
}

struct TabHoverPreviewAnchorKey: PreferenceKey {
    static var defaultValue: [UUID: Anchor<CGRect>] = [:]

    static func reduce(value: inout [UUID: Anchor<CGRect>], nextValue: () -> [UUID: Anchor<CGRect>]) {
        value.merge(nextValue()) { $1 }
    }
}

struct TabHoverPreviewLayer: View {
    @Environment(BrowserState.self) private var state
    @Environment(AppSettings.self) private var settings
    let controller: TabHoverPreviewController
    let dropdownOpen: Bool
    let anchors: [UUID: Anchor<CGRect>]

    private static let cardWidth: CGFloat = 244

    var body: some View {
        let selectedID = state.spaces.isEmpty ? nil : state.currentSpace.selectedTabID
        let activeTab: Tab? = {
            guard let tab = controller.tab,
                  !dropdownOpen,
                  state.draggingTab == nil,
                  state.commandBar == nil,
                  state.prompt == nil,
                  state.renamingTabID != tab.id,
                  selectedID != tab.id,
                  anchors[tab.id] != nil
            else { return nil }
            return tab
        }()

        GeometryReader { geo in
            if let tab = activeTab, let anchor = anchors[tab.id] {
                let rect = geo[anchor]
                let x = max(8, min(rect.midX - Self.cardWidth / 2, geo.size.width - Self.cardWidth - 8))
                let top = rect.maxY + 6
                let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)
                TabHoverPreviewCard(tab: tab)
                    .background(shape.fill(.regularMaterial))
                    .overlay(shape.strokeBorder(.primary.opacity(0.14), lineWidth: 0.5))
                    .clipShape(shape)
                    .modifier(CardShadow(cornerRadius: 12, opacity: 0.32, radius: 16, y: 6, hollow: true))
                    .offset(x: x, y: top)
                    .transition(.opacity)
            }
        }
        .allowsHitTesting(false)
        .animation(settings.animationsEnabled ? Motion.quick : nil, value: activeTab?.id)
        .onChange(of: selectedID) { _, _ in controller.dismiss() }
        .onChange(of: state.draggingTab != nil) { _, dragging in if dragging { controller.dismiss() } }
        .onChange(of: dropdownOpen) { _, open in if open { controller.dismiss() } }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)) { _ in
            controller.dismiss()
        }
        .onDisappear { controller.dismiss() }
    }
}

/// The arrow that stands in for a pinned tab's icon once it has left its page.
private struct ReturnHomeGlyph: View {
    let size: CGFloat
    var highlighted = false

    var body: some View {
        Image(systemName: "arrow.uturn.backward")
            .font(.system(size: size * 0.62, weight: .bold))
            .foregroundStyle(.primary.opacity(0.8))
            .frame(width: size + 5, height: size + 5)
            .background(
                RoundedRectangle(cornerRadius: 5, style: .continuous)
                    .fill(.primary.opacity(highlighted ? 0.12 : 0))
            )
            // Takes the icon's place without moving the title.
            .frame(width: size, height: size)
            .transition(.opacity)
    }
}

/// `ReturnHomeGlyph` as a button of its own, for tiles where the rest of the tile selects the tab.
private struct ReturnHomeButton: View {
    let size: CGFloat
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            ReturnHomeGlyph(size: size, highlighted: hovering)
                .contentShape(Rectangle())
        }
        .buttonStyle(SquishButtonStyle())
        .onHover { hovering = $0 }
        .help("Back to Pinned Page")
    }
}

/// A favourite or pinned tab: just its icon, in a square tile.
struct CompactStripTab: View {
    @Environment(BrowserState.self) private var state
    @Environment(\.accent) private var accent
    let tab: Tab
    let section: TabSection
    let selected: Bool
    let space: Space
    var folder: Folder?
    @State private var hovering = false

    var body: some View {
        // The tab on screen, pinned and away from its page: hovered, a click takes it back
        // (clicking it otherwise does nothing, since it is already showing).
        let offerReturn = selected && section != .tabs && tab.isAwayFromHome
        ZStack {
            if offerReturn, hovering {
                ReturnHomeGlyph(size: 15, highlighted: true)
            } else {
                TabIcon(tab: tab, size: 15)
                    .opacity(tab.isAwake || selected ? 1 : 0.7)
            }
        }
        .allowsHitTesting(false)
        .frame(width: 36)
        .modifier(StripTile(selected: selected, hovering: hovering))
        .onTapGesture { offerReturn ? state.returnHome(tab) : state.select(tab) }
        .onHover { hovering = $0 }
        .animation(Motion.quick, value: hovering)
        .animation(Motion.quick, value: selected)
        .help(offerReturn ? "Back to Pinned Page" : tab.displayTitle)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text(tab.accessibilityDescription))
        .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
        .accessibilityAction { state.select(tab) }
        .tuffContextMenu { SidebarMenus.tab(tab, section: section, state: state) }
        .preventWindowDrag()
        .onDrag {
            state.beginSidebarDrag(tab: tab)
            return NSItemProvider(object: tab.id.uuidString as NSString)
        }
        .modifier(TabDropTarget(tab: tab, section: section, space: space, folder: folder, axis: .horizontal, cornerRadius: 9))
        .transition(.scale(scale: 0.7).combined(with: .opacity))
    }
}

/// A folder of tabs: a tile that opens a menu of its tabs. The tab on screen, if it is in
/// the folder, shows beside it so the page showing is never missing from the strip.
struct StripFolder: View {
    @Environment(BrowserState.self) private var state
    @Environment(StripDropdownController.self) private var dropdown
    @Environment(\.accent) private var accent
    let folder: Folder
    var section: TabSection = .pinned
    let space: Space
    let selectedID: UUID?
    @State private var hovering = false

    static func measuredWidth(for folder: Folder, renaming: Bool, showingSelected: Bool) -> CGFloat {
        let header: CGFloat
        if renaming {
            header = 10 + 14 + 6 + 90 + 10
        } else {
            let font = NSFont.systemFont(ofSize: 12, weight: .semibold)
            let text = min(90, ceil((folder.name as NSString).size(withAttributes: [.font: font]).width))
            header = 10 + 14 + 6 + text + 6 + 10 + 10
        }
        return showingSelected ? header + TabStrip.gap + 36 : header
    }

    var body: some View {
        let renaming = state.renamingFolderID == folder.id
        let editing = state.editingFolderIconID.flatMap { folder.folder(withID: $0) } != nil
        let editingIcon = Binding<Bool>(
            get: { state.editingFolderIconID.flatMap { folder.folder(withID: $0) } != nil },
            set: { if !$0 { state.editingFolderIconID = nil } }
        )
        let dropTargeted = state.folderDropTargetID == folder.id
        let showing = folder.allTabs.first { $0.id == selectedID }
        let menuID = StripDropdownController.ID.folder(folder.id)
        let showingMenu = dropdown.open == menuID
        HStack(spacing: TabStrip.gap) {
            HStack(spacing: 6) {
                FolderIcon(isOpen: showingMenu, size: 14, tint: folder.tintColor, icon: folder.icon)
                    .allowsHitTesting(false)
                if renaming {
                    InlineRenameField(
                        initial: folder.name, placeholder: "Folder name", size: 12, weight: .semibold,
                        commit: { state.rename(folder, to: $0) },
                        cancel: { state.renamingFolderID = nil }
                    )
                    .frame(width: 90)
                } else {
                    Text(folder.name)
                        .font(.system(size: 12, weight: .semibold))
                        .lineLimit(1)
                        .frame(maxWidth: 90, alignment: .leading)
                        .allowsHitTesting(false)
                    Image(systemName: "chevron.down")
                        .font(.system(size: 8, weight: .bold))
                        .foregroundStyle(.primary.opacity(0.5))
                        .allowsHitTesting(false)
                }
            }
            .foregroundStyle(.primary.opacity(0.75))
            .padding(.horizontal, 10)
            .modifier(StripTile(selected: false, hovering: hovering || showingMenu || editing))
            .overlay(
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .strokeBorder(accent.opacity(dropTargeted ? 0.85 : 0), lineWidth: 1.5)
                    .allowsHitTesting(false)
            )
            .animation(Motion.quick, value: dropTargeted)
            .fixedSize()
            .onTapGesture {
                guard !renaming else { return }
                if (NSApp.currentEvent?.clickCount ?? 1) >= 2 {
                    if dropdown.open == menuID { dropdown.open = nil }
                    state.renamingFolderID = folder.id
                } else {
                    dropdown.toggle(menuID)
                }
            }
            .anchorPreference(key: StripDropdownAnchorKey.self, value: .bounds) { [menuID: $0] }
            .popover(isPresented: editingIcon, arrowEdge: .bottom) {
                if let targetID = state.editingFolderIconID, let target = folder.folder(withID: targetID) {
                    FolderIconPicker(folder: target)
                }
            }
            .onHover { hovering = $0 }
            .help(folder.name)
            .tuffContextMenu { SidebarMenus.folder(folder, in: space, state: state) }
            .preventWindowDrag()
            .onDrag {
                state.beginSidebarDrag(folder: folder)
                return NSItemProvider(object: folder.id.uuidString as NSString)
            }
            .onDrop(of: tabDropTypes, delegate: FolderDropDelegate(folder: folder, space: space, state: state, springOpen: false))
            .onDisappear { if dropdown.open == menuID { dropdown.open = nil } }

            if let showing {
                CompactStripTab(tab: showing, section: section, selected: true, space: space, folder: space.folder(containing: showing) ?? folder)
            }
        }
    }
}

/// A folder in horizontal sideways mode (Chrome tab groups): a coloured group pill that expands
/// its tabs (and nested subfolders) inline beside it, tied together with a continuous coloured
/// bar along the bottom.
struct SidewaysStripFolder: View {
    static let innerGap: CGFloat = 4
    private static let pillHeight: CGFloat = 24
    private static let maxLabelWidth: CGFloat = 100

    @Environment(BrowserState.self) private var state
    @Environment(\.accent) private var accent
    let folder: Folder
    var section: TabSection = .pinned
    let space: Space
    let selectedID: UUID?
    let tabWidth: CGFloat
    var innerGap: CGFloat = Self.innerGap
    var depth: Int = 0
    @State private var hovering = false
    @State private var headerSize: CGSize = .zero
    /// Timestamp of a single click that toggled the folder, so a second click of a double-click
    /// restores its open/closed state while starting the rename.
    @State private var firstClickTime: TimeInterval = 0

    static func headerWidth(for folder: Folder, renaming: Bool) -> CGFloat {
        if renaming { return 110 }
        let font = NSFont.systemFont(ofSize: 12, weight: .semibold)
        let text = min(maxLabelWidth, ceil((folder.name as NSString).size(withAttributes: [.font: font]).width))
        let icon: CGFloat = (folder.tintColor == nil || folder.icon != nil) ? 18 : 0
        let count: CGFloat = (!folder.isOpen && !folder.allTabs.isEmpty) ? 18 : 0
        return text + icon + count + 18
    }

    static func measureTree(_ folder: Folder, renamingID: UUID?) -> (fixedWidth: CGFloat, openTabCount: Int, innerGapCount: Int) {
        var fixed = headerWidth(for: folder, renaming: renamingID == folder.id)
        var openTabs = 0
        var gaps = 0
        if folder.isOpen {
            for item in folder.items {
                switch item {
                case .tab(let tab) where !tab.isHidden:
                    gaps += 1
                    openTabs += 1
                case .folder(let sub):
                    gaps += 1
                    let child = measureTree(sub, renamingID: renamingID)
                    fixed += child.fixedWidth
                    openTabs += child.openTabCount
                    gaps += child.innerGapCount
                default:
                    break
                }
            }
        }
        return (fixed, openTabs, gaps)
    }

    static func walkTree(
        _ folder: Folder, start: CGFloat, tabWidth: CGFloat, innerGap: CGFloat,
        selectedID: UUID?, renamingID: UUID?
    ) -> (end: CGFloat, selectedRange: ClosedRange<CGFloat>?) {
        var cursor = start + headerWidth(for: folder, renaming: renamingID == folder.id)
        var selectedRange: ClosedRange<CGFloat>?
        if folder.isOpen {
            for item in folder.items {
                switch item {
                case .tab(let tab) where !tab.isHidden:
                    cursor += innerGap
                    if tab.id == selectedID { selectedRange = cursor...(cursor + tabWidth) }
                    cursor += tabWidth
                case .folder(let sub):
                    cursor += innerGap
                    let walked = walkTree(
                        sub, start: cursor, tabWidth: tabWidth, innerGap: innerGap,
                        selectedID: selectedID, renamingID: renamingID
                    )
                    cursor = walked.end
                    if let hit = walked.selectedRange { selectedRange = hit }
                default:
                    break
                }
            }
        } else if folder.allTabs.contains(where: { $0.id == selectedID }) {
            selectedRange = start...cursor
        }
        return (cursor, selectedRange)
    }

    var body: some View {
        let visibleItems = folder.items.filter { item in
            switch item {
            case .tab(let tab): !tab.isHidden
            case .folder: true
            }
        }
        let tint = folder.tintColor
        let groupLineColor: Color = tint ?? .primary.opacity(0.32)
        HStack(spacing: innerGap) {
            headerPill(tint: tint)
            if folder.isOpen {
                ForEach(visibleItems) { item in
                    switch item {
                    case .tab(let tab):
                        StripTab(
                            tab: tab,
                            section: section,
                            selected: tab.id == selectedID,
                            space: space,
                            folder: folder,
                            groupTint: tint,
                            tabWidth: tabWidth
                        )
                        .frame(width: tabWidth)
                        .id(tab.id)
                    case .folder(let sub):
                        SidewaysStripFolder(
                            folder: sub,
                            section: section,
                            space: space,
                            selectedID: selectedID,
                            tabWidth: tabWidth,
                            innerGap: innerGap,
                            depth: depth + 1
                        )
                        .id(sub.id)
                    }
                }
            }
        }
        .overlay(alignment: .bottom) {
            if folder.isOpen, !visibleItems.isEmpty {
                Capsule()
                    .fill(groupLineColor)
                    .frame(height: depth == 0 ? 2.5 : 2)
                    .offset(y: depth == 0 ? 3 : 0.5)
                    .allowsHitTesting(false)
                    .transition(.opacity.combined(with: .scale(scale: 0.4, anchor: .leading)))
            }
        }
    }

    private func headerPill(tint: Color?) -> some View {
        let renaming = state.renamingFolderID == folder.id
        let editing = state.editingFolderIconID == folder.id
        let editingIcon = Binding<Bool>(
            get: { state.editingFolderIconID == folder.id },
            set: { state.editingFolderIconID = $0 ? folder.id : nil }
        )
        let lit = hovering || editing
        let dropTargeted = state.folderDropTargetID == folder.id
        let collapsed = !folder.isOpen
        let totalTabs = folder.allTabs.count
        let containsSelected = folder.allTabs.contains { $0.id == selectedID }
        let isLightTint = tint.map { NSColor($0).luminance > 0.60 } ?? false
        let foreground: Color = tint != nil ? (isLightTint ? Color.black.opacity(0.84) : .white) : .primary.opacity(0.88)
        let shape = RoundedRectangle(cornerRadius: 7.5, style: .continuous)

        return HStack(spacing: 5) {
            if (tint == nil || folder.icon != nil), !renaming {
                let glyph = FolderIcon(isOpen: folder.isOpen, size: 13, icon: folder.icon)
                    .allowsHitTesting(false)
                if tint != nil {
                    glyph.environment(\.colorScheme, isLightTint ? .light : .dark)
                } else {
                    glyph
                }
            }
            if renaming {
                InlineRenameField(
                    initial: folder.name, placeholder: "Folder name", size: 12, weight: .semibold,
                    commit: { state.rename(folder, to: $0) },
                    cancel: { state.renamingFolderID = nil }
                )
                .frame(width: 90)
            } else {
                Text(folder.name)
                    .font(.system(size: 12, weight: .semibold))
                    .lineLimit(1)
                    .frame(maxWidth: Self.maxLabelWidth, alignment: .leading)
                    .allowsHitTesting(false)
                if collapsed, totalTabs > 0 {
                    Text("\(totalTabs)")
                        .font(.system(size: 10.5, weight: .semibold, design: .rounded))
                        .opacity(0.72)
                        .allowsHitTesting(false)
                }
            }
        }
        .foregroundStyle(foreground)
        .padding(.horizontal, 9)
        .frame(height: Self.pillHeight)
        .background {
            if let tint {
                shape.fill(tint.opacity(lit ? 1 : 0.88))
            } else {
                shape.fill(.primary.opacity(lit ? 0.18 : (collapsed && containsSelected ? 0.18 : 0.12)))
            }
        }
        .overlay {
            if dropTargeted {
                shape.strokeBorder(accent.opacity(0.9), lineWidth: 1.5)
                    .allowsHitTesting(false)
            } else if collapsed, containsSelected {
                shape.strokeBorder(
                    tint != nil ? (isLightTint ? Color.black.opacity(0.35) : Color.white.opacity(0.65)) : .primary.opacity(0.35),
                    lineWidth: tint != nil ? 1.5 : 1
                )
                .allowsHitTesting(false)
            } else if tint == nil {
                shape.strokeBorder(.primary.opacity(0.1), lineWidth: 0.5)
                    .allowsHitTesting(false)
            }
        }
        .contentShape(shape)
        .fixedSize()
        .frame(height: TabStrip.height)
        .contentShape(Rectangle())
        .onGeometryChange(for: CGSize.self) { $0.size } action: { headerSize = $0 }
        .onTapGesture {
            guard !renaming else { return }
            let now = NSApp.currentEvent?.timestamp ?? ProcessInfo.processInfo.systemUptime
            if (NSApp.currentEvent?.clickCount ?? 1) >= 2 {
                if now - firstClickTime <= NSEvent.doubleClickInterval {
                    firstClickTime = 0
                    state.toggle(folder)
                }
                state.renamingFolderID = folder.id
            } else {
                firstClickTime = now
                state.toggle(folder)
            }
        }
        .onHover { hovering = $0 }
        .animation(Motion.quick, value: hovering)
        .animation(Motion.quick, value: dropTargeted)
        .help(folder.isOpen ? "Collapse \(folder.name)" : "Expand \(folder.name)")
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text(folder.name))
        .accessibilityAddTraits(.isButton)
        .accessibilityAction { state.toggle(folder) }
        .popover(isPresented: editingIcon, arrowEdge: .bottom) {
            FolderIconPicker(folder: folder)
        }
        .tuffContextMenu { SidebarMenus.folder(folder, in: space, state: state) }
        .preventWindowDrag()
        .onDrag {
            state.beginSidebarDrag(folder: folder)
            return NSItemProvider(object: folder.id.uuidString as NSString)
        }
        .onDrop(of: tabDropTypes, delegate: FolderDropDelegate(folder: folder, space: space, state: state, springOpen: true, axis: .horizontal, size: headerSize))
    }
}

private struct FolderStripMenu: View {
    @Environment(BrowserState.self) private var state
    @Environment(StripDropdownController.self) private var dropdown
    let folder: Folder

    var body: some View {
        FolderStripMenuItems(folder: folder, depth: 0, closeThen: closeThen)
        if folder.isEmpty {
            StripMenuRow(title: "Empty folder", symbol: "folder", disabled: true) {}
        }
        StripMenuDivider()
        HStack(spacing: 6) {
            Button {
                state.setColor(nil, for: folder)
            } label: {
                Image(systemName: "circle.slash")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.primary.opacity(folder.color == nil ? 0.9 : 0.45))
                    .frame(width: 16, height: 16)
            }
            .buttonStyle(.plain)
            .help("Default color")
            ForEach(Folder.colorOptions) { option in
                Button {
                    state.setColor(option.name, for: folder)
                } label: {
                    Circle()
                        .fill(option.color)
                        .frame(width: 12, height: 12)
                        .overlay {
                            if folder.color == option.name {
                                Circle().strokeBorder(.white, lineWidth: 1.5)
                            }
                        }
                }
                .buttonStyle(.plain)
                .help(option.label)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        StripMenuDivider()
        StripMenuRow(title: "New Subfolder", symbol: "folder.badge.plus") {
            closeThen {
                guard let space = state.space(containing: folder) else { return }
                let sub = state.addFolder(in: space, into: folder, interactive: false)
                Task { @MainActor in
                    var prompt = Prompt(symbol: "folder.fill", title: "New Subfolder", confirmTitle: "Create", fields: [Prompt.Field(placeholder: "Folder name", text: sub.name)])
                    prompt.browser = state
                    let result = await PromptPresenter.ask(prompt)
                    if result.confirmed, let name = result.fields.first {
                        state.rename(sub, to: name)
                    } else {
                        state.delete(sub)
                    }
                }
            }
        }
        StripMenuRow(title: "Change Icon…", symbol: folder.icon ?? "sparkles") {
            closeThen { state.editingFolderIconID = folder.id }
        }
        StripMenuRow(title: "Rename…", symbol: "pencil") {
            closeThen {
                Task { @MainActor in
                    var prompt = Prompt(symbol: folder.icon ?? "folder.fill", title: "Rename Folder", confirmTitle: "Rename", fields: [Prompt.Field(placeholder: "Folder name", text: folder.name)])
                    prompt.browser = state
                    let result = await PromptPresenter.ask(prompt)
                    if result.confirmed, let name = result.fields.first { state.rename(folder, to: name) }
                }
            }
        }
        StripMenuRow(title: "Delete Folder", symbol: "trash", destructive: true) {
            closeThen { state.delete(folder) }
        }
    }

    private func closeThen(_ action: @escaping () -> Void) {
        dropdown.open = nil
        DispatchQueue.main.async(execute: action)
    }
}

private struct FolderStripMenuItems: View {
    @Environment(BrowserState.self) private var state
    let folder: Folder
    let depth: Int
    let closeThen: (@escaping () -> Void) -> Void

    var body: some View {
        let indent = CGFloat(min(depth, 4)) * 14
        ForEach(folder.items) { item in
            switch item {
            case .tab(let tab):
                StripMenuRow(
                    title: tab.displayTitle,
                    symbol: tab.favicon == nil ? (tab.url == nil ? "plus.square.dashed" : "globe") : nil,
                    image: tab.favicon,
                    checked: tab.id == state.currentSpace.selectedTabID
                ) {
                    closeThen { state.select(tab) }
                }
                .padding(.leading, indent)
            case .folder(let sub):
                FolderStripSubfolderRow(folder: sub, indent: indent)
                if sub.isOpen {
                    if sub.isEmpty {
                        StripMenuRow(title: "Empty folder", symbol: "folder", disabled: true) {}
                            .padding(.leading, CGFloat(min(depth + 1, 4)) * 14)
                    } else {
                        FolderStripMenuItems(folder: sub, depth: depth + 1, closeThen: closeThen)
                    }
                }
            }
        }
    }
}

private struct FolderStripSubfolderRow: View {
    @Environment(BrowserState.self) private var state
    let folder: Folder
    let indent: CGFloat
    @State private var hovering = false

    var body: some View {
        let totalTabs = folder.allTabs.count
        Button {
            state.toggle(folder)
        } label: {
            HStack(spacing: 8) {
                FolderIcon(isOpen: folder.isOpen, size: 13, tint: folder.tintColor, icon: folder.icon)
                Text(folder.name)
                    .font(.system(size: 12.5, weight: .semibold))
                    .lineLimit(1)
                    .truncationMode(.tail)
                Spacer(minLength: 4)
                if !folder.isOpen, totalTabs > 0 {
                    Text("\(totalTabs)")
                        .font(.system(size: 10.5, weight: .semibold, design: .rounded))
                        .foregroundStyle(.primary.opacity(0.45))
                }
                Image(systemName: folder.isOpen ? "chevron.down" : "chevron.right")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(.primary.opacity(0.45))
            }
            .foregroundStyle(.primary.opacity(0.88))
            .padding(.horizontal, 9)
            .frame(height: 28)
            .background(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(.primary.opacity(hovering ? 0.08 : 0))
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .padding(.leading, indent)
        .onHover { hovering = $0 }
        .animation(Motion.quick, value: hovering)
    }
}

/// A popover list in the strip's style (folders, spaces, the bookmarks bar's folders).
struct StripPopoverMenu<Content: View>: View {
    let width: CGFloat
    let maxHeight: CGFloat
    let content: Content
    @State private var contentHeight: CGFloat = 0

    init(width: CGFloat, maxHeight: CGFloat = 360, @ViewBuilder content: () -> Content) {
        self.width = width
        self.maxHeight = maxHeight
        self.content = content()
    }

    var body: some View {
        ScrollView(.vertical) {
            VStack(spacing: 2) { content }
                .padding(5)
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { contentHeight = $0 }
        }
        .scrollIndicators(.never)
        .frame(width: width)
        .frame(height: min(max(contentHeight, 1), maxHeight))
    }
}

struct StripMenuRow: View {
    @Environment(\.accent) private var accent
    let title: String
    var symbol: String?
    var image: NSImage?
    var folder = false
    var shortcut: String?
    var checked = false
    var disabled = false
    var destructive = false
    /// A chevron at the end, for a row that opens a list of its own.
    var disclosure = false
    /// Drawn as hovered (a held press dragged over it).
    var highlighted = false
    let action: () -> Void
    @State private var hovering = false

    private var lit: Bool { hovering || highlighted }

    var body: some View {
        Button(action: action) {
            HStack(spacing: 9) {
                Group {
                    if let image {
                        Image(nsImage: image)
                            .resizable()
                            .interpolation(.high)
                            .clipShape(RoundedRectangle(cornerRadius: 3, style: .continuous))
                    } else if folder {
                        FolderIcon(isOpen: false, size: 15)
                    } else if let symbol {
                        Image(systemName: symbol)
                            .font(.system(size: 13, weight: .medium))
                    } else {
                        Color.clear
                    }
                }
                .foregroundStyle(destructive ? Color.red : (checked ? accent : .primary.opacity(0.75)))
                .frame(width: 18, height: 18)

                Text(title)
                    .font(.system(size: 13, weight: checked ? .semibold : .regular))
                    .lineLimit(1)
                    .truncationMode(.tail)
                Spacer(minLength: 8)
                if let shortcut {
                    Text(shortcut)
                        .font(.system(size: 11.5, weight: .medium, design: .rounded))
                        .foregroundStyle(.secondary)
                }
                if checked {
                    Image(systemName: "checkmark")
                        .font(.system(size: 11, weight: .bold))
                        .foregroundStyle(accent)
                }
                if disclosure {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(.secondary)
                }
            }
            .foregroundStyle(destructive ? Color.red : .primary)
            .padding(.horizontal, 9)
            .frame(height: 30)
            .background(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(checked ? accent.opacity(lit ? 0.24 : 0.16) : .primary.opacity(lit && !disabled ? 0.09 : 0))
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .opacity(disabled ? 0.38 : 1)
        .onHover { hovering = $0 }
        .animation(Motion.quick, value: hovering)
    }
}

struct StripMenuDivider: View {
    var body: some View {
        Rectangle()
            .fill(.primary.opacity(0.1))
            .frame(height: 0.5)
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
    }
}

private struct NewStripTabButton: View {
    @Environment(BrowserState.self) private var state
    @State private var hovering = false

    var body: some View {
        Button {
            state.openNewTab()
        } label: {
            Image(systemName: "plus")
                .font(.system(size: 12.5, weight: .semibold))
                .foregroundStyle(.primary.opacity(hovering ? 0.85 : 0.55))
                .frame(width: TabStrip.height, height: TabStrip.height)
                .background(RoundedRectangle(cornerRadius: 9, style: .continuous).fill(.primary.opacity(hovering ? 0.1 : 0)))
                .contentShape(Rectangle())
        }
        .buttonStyle(SquishButtonStyle())
        .onHover { hovering = $0 }
        .animation(Motion.quick, value: hovering)
        .help(MenuShortcuts.help("New Tab", #selector(AppDelegate.newTab(_:))))
    }
}

// MARK: - Toolbar

struct HorizontalToolbar: View {
    @Environment(BrowserState.self) private var state

    var body: some View {
        @Bindable var state = state
        let tab = state.selectedTab
        HStack(spacing: 2) {
            HistoryNavButton(forward: false, tab: tab)
            HistoryNavButton(forward: true, tab: tab)
            IconButton(
                symbol: (tab?.isLoading ?? false) ? "xmark" : "arrow.clockwise", size: 13, weight: .semibold,
                help: (tab?.isLoading ?? false) ? "Stop" : "Reload", disabled: tab == nil
            ) {
                if tab?.isLoading ?? false { tab?.stop() } else { tab?.reload() }
            }
            .contentTransition(.symbolEffect(.replace))

            URLPill(height: 30)
                // The command bar opens right on top of it (`DockedCommandBar`).
                .opacity(state.commandBar == nil ? 1 : 0)
                .background(GeometryReader { geo in
                    Color.clear.preference(key: URLPillFrameKey.self, value: geo.frame(in: .named(RootView.space)))
                })
                .frame(maxWidth: .infinity)
                .padding(.horizontal, 6)

            if state.isPrivate {
                IncognitoBadge()
                    .padding(.trailing, 4)
            }
            ToolbarExtensions()

            DownloadsButton()
                .popover(isPresented: $state.downloadsVisible, arrowEdge: .bottom) {
                    DownloadsPopover()
                }

            if !state.isPrivate, state.spaces.count > 1 {
                SpaceMenuButton()
            }

            // The page menu's page actions, then New Tab, Settings and the rest.
            IconButton(symbol: "ellipsis", size: 14, weight: .semibold, help: "Page Menu, New Tab, Settings…") {
                state.toolbarMenuVisible.toggle()
            }
            .popover(isPresented: $state.toolbarMenuVisible, arrowEdge: .bottom) {
                PageMenu(kind: .toolbar)
            }
        }
        .padding(.horizontal, 8)
    }
}

/// The space on screen, as a button that switches to another.
private struct SpaceMenuButton: View {
    @Environment(BrowserState.self) private var state
    @Environment(StripDropdownController.self) private var dropdown
    @State private var hovering = false

    var body: some View {
        let current = state.currentSpace
        let menuID = StripDropdownController.ID.spaces
        let showingMenu = dropdown.open == menuID
        Button {
            dropdown.toggle(menuID)
        } label: {
            HStack(spacing: 5) {
                Image(systemName: current.icon)
                    .font(.system(size: 11.5, weight: .semibold))
                Text(current.name)
                    .font(.system(size: 12, weight: .semibold))
                    .lineLimit(1)
            }
            .foregroundStyle(.primary.opacity(hovering || showingMenu ? 0.9 : 0.62))
            .padding(.horizontal, 9)
            .frame(height: 28)
            .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(.primary.opacity(hovering || showingMenu ? 0.1 : 0)))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .fixedSize()
        .background(SpaceScrollCatcher { [weak state] offset in
            state?.switchSpace(by: offset)
        })
        .anchorPreference(key: StripDropdownAnchorKey.self, value: .bounds) { [menuID: $0] }
        .onHover { hovering = $0 }
        .help(MenuShortcuts.help("Switch Space", numbered: #selector(AppDelegate.selectSpaceByNumber(_:))) + " · Scroll left/right")
        .accessibilityHint("Scroll left or right to switch spaces")
        .onDisappear { if dropdown.open == menuID { dropdown.open = nil } }
    }
}

private struct SpaceStripMenu: View {
    @Environment(BrowserState.self) private var state
    @Environment(StripDropdownController.self) private var dropdown

    var body: some View {
        ForEach(Array(state.spaces.enumerated()), id: \.element.id) { index, space in
            StripMenuRow(
                title: space.name,
                symbol: space.icon,
                shortcut: index < 9 ? MenuShortcuts.keys(#selector(AppDelegate.selectSpaceByNumber(_:)), tag: index + 1) : nil,
                checked: index == state.currentSpaceIndex
            ) {
                closeThen { state.switchSpace(to: index) }
            }
        }
        StripMenuDivider()
        StripMenuRow(title: "New Space", symbol: "plus") {
            closeThen { state.addSpace() }
        }
    }

    private func closeThen(_ action: @escaping () -> Void) {
        dropdown.open = nil
        DispatchQueue.main.async(execute: action)
    }
}

@Observable
final class StripDropdownController {
    enum ID: Hashable {
        case spaces
        case folder(UUID)
        /// The pages Back (or Forward) goes through, shown when it's held (`HistoryNavButton`).
        case history(forward: Bool)
    }

    var open: ID? {
        didSet { if open == nil { dragPoint = nil } }
    }
    /// Where a press that opened the list (holding Back) is being dragged, in window points from
    /// the top left: rows under it highlight, since hover isn't tracked during a drag.
    var dragPoint: CGPoint?

    func toggle(_ id: ID) {
        open = open == id ? nil : id
    }
}

struct StripDropdownAnchorKey: PreferenceKey {
    static var defaultValue: [StripDropdownController.ID: Anchor<CGRect>] = [:]

    static func reduce(value: inout [StripDropdownController.ID: Anchor<CGRect>], nextValue: () -> [StripDropdownController.ID: Anchor<CGRect>]) {
        value.merge(nextValue()) { $1 }
    }
}

struct StripDropdownLayer: View {
    @Environment(BrowserState.self) private var state
    @Environment(AppSettings.self) private var settings
    let controller: StripDropdownController
    let anchors: [StripDropdownController.ID: Anchor<CGRect>]
    @State private var cardFrame: CGRect = .zero

    var body: some View {
        GeometryReader { geo in
            if let open = controller.open, let anchor = anchors[open] {
                let button = geo[anchor]
                let width: CGFloat = switch open {
                case .spaces: 232
                case .folder: 260
                case .history: 300
                }
                // History lists hang from the button's left edge, like a menu; the others are centred.
                let left = if case .history = open { button.minX } else { button.midX - width / 2 }
                let x = max(8, min(left, geo.size.width - width - 8))
                let top = button.maxY + 6
                let maxHeight = max(120, min(360, geo.size.height - top - 10))
                ZStack(alignment: .topLeading) {
                    Color.black.opacity(0.001)
                        .contentShape(Rectangle())
                        .onTapGesture { controller.open = nil }
                    menu(open, width: width, maxHeight: maxHeight)
                        .offset(x: x, y: top)
                        .onGeometryChange(for: CGSize.self) { $0.size } action: { cardFrame = CGRect(origin: CGPoint(x: x, y: top), size: $0) }
                        .transition(.scale(scale: 0.96, anchor: .top).combined(with: .opacity))
                        .id(open)
                }
                .background(StripDropdownDismissal(cardFrame: cardFrame, buttonFrame: button) {
                    controller.open = nil
                })
                .onExitCommand { controller.open = nil }
            }
        }
        .animation(settings.animationsEnabled ? Motion.snappy : nil, value: controller.open)
        .onDisappear { controller.open = nil }
    }

    @ViewBuilder
    private func menu(_ id: StripDropdownController.ID, width: CGFloat, maxHeight: CGFloat) -> some View {
        switch id {
        case .spaces:
            card(width: width, maxHeight: maxHeight) { SpaceStripMenu() }
        case .folder(let id):
            if let folder = state.spaces.flatMap({ $0.folders }).first(where: { $0.id == id }) {
                card(width: width, maxHeight: maxHeight) { FolderStripMenu(folder: folder) }
            }
        case .history(let forward):
            if let tab = state.selectedTab {
                card(width: width, maxHeight: maxHeight) { HistoryStripMenu(tab: tab, forward: forward) }
            }
        }
    }

    private func card<Content: View>(width: CGFloat, maxHeight: CGFloat, @ViewBuilder content: () -> Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)
        return StripPopoverMenu(width: width, maxHeight: maxHeight, content: content)
            .background(shape.fill(.regularMaterial))
            .overlay(shape.strokeBorder(.primary.opacity(0.14), lineWidth: 0.5))
            .clipShape(shape)
            .modifier(CardShadow(cornerRadius: 12, opacity: 0.32, radius: 16, y: 6, hollow: true))
    }
}

private struct StripDropdownDismissal: NSViewRepresentable {
    let cardFrame: CGRect
    let buttonFrame: CGRect
    let close: () -> Void

    func makeNSView(context: Context) -> StripDropdownDismissalView {
        let view = StripDropdownDismissalView()
        view.update(cardFrame: cardFrame, buttonFrame: buttonFrame, close: close)
        return view
    }

    func updateNSView(_ view: StripDropdownDismissalView, context: Context) {
        view.update(cardFrame: cardFrame, buttonFrame: buttonFrame, close: close)
    }
}

private final class StripDropdownDismissalView: NSView {
    private var cardFrame: CGRect = .zero
    private var buttonFrame: CGRect = .zero
    private var close: (() -> Void)?
    private var monitor: Any?

    func update(cardFrame: CGRect, buttonFrame: CGRect, close: @escaping () -> Void) {
        self.cardFrame = cardFrame
        self.buttonFrame = buttonFrame
        self.close = close
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil {
            if let monitor {
                NSEvent.removeMonitor(monitor)
                self.monitor = nil
            }
        } else if monitor == nil {
            monitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .keyDown]) { [weak self] event in
                guard let self, event.window === self.window else { return event }
                if event.type == .keyDown {
                    guard event.keyCode == 53 else { return event }
                    close?()
                    return nil
                }
                let location = convert(event.locationInWindow, from: nil)
                let point = CGPoint(x: location.x, y: bounds.height - location.y)
                guard !cardFrame.contains(point), !buttonFrame.contains(point) else { return event }
                close?()
                return nil
            }
        }
    }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    deinit {
        if let monitor { NSEvent.removeMonitor(monitor) }
    }
}

private struct SpaceScrollCatcher: NSViewRepresentable {
    let onSwitch: (Int) -> Void

    func makeNSView(context: Context) -> SpaceScrollView {
        let view = SpaceScrollView()
        view.onSwitch = onSwitch
        return view
    }

    func updateNSView(_ view: SpaceScrollView, context: Context) {
        view.onSwitch = onSwitch
    }
}

private final class SpaceScrollView: NSView {
    var onSwitch: ((Int) -> Void)?
    private var monitor: Any?
    private var accumulated: CGFloat = 0
    private var switched = false
    private var lastDiscreteScroll: TimeInterval = 0
    private var lastDiscreteSwitch: TimeInterval = -.infinity

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil {
            if let monitor {
                NSEvent.removeMonitor(monitor)
                self.monitor = nil
            }
        } else if monitor == nil {
            monitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] event in
                guard let self, event.window === self.window else { return event }
                let point = convert(event.locationInWindow, from: nil)
                guard bounds.contains(point) else { return event }
                consume(event)
                return nil
            }
        }
    }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    deinit {
        if let monitor { NSEvent.removeMonitor(monitor) }
    }

    private func consume(_ event: NSEvent) {
        guard event.momentumPhase == [] else { return }
        if event.phase == .began || event.phase == .mayBegin {
            accumulated = 0
            switched = false
        }
        if event.phase == .ended || event.phase == .cancelled {
            accumulated = 0
            switched = false
            return
        }

        let delta = event.scrollingDeltaX
        guard abs(delta) > 0, abs(delta) >= abs(event.scrollingDeltaY) else { return }
        if event.phase == [] {
            let now = event.timestamp
            if now - lastDiscreteScroll > 0.18 { accumulated = 0 }
            lastDiscreteScroll = now
            accumulated += delta
            let threshold: CGFloat = event.hasPreciseScrollingDeltas ? 18 : 1
            if abs(accumulated) >= threshold, now - lastDiscreteSwitch > 0.3 {
                onSwitch?(accumulated < 0 ? 1 : -1)
                accumulated = 0
                lastDiscreteSwitch = now
            }
        } else if !switched {
            accumulated += delta
            if abs(accumulated) >= 24 {
                switched = true
                onSwitch?(accumulated < 0 ? 1 : -1)
            }
        }
    }
}

/// The pinned extensions, then the button that opens the rest (and the way to add more), on
/// one lighter bar they share. Incognito windows show no pinned extensions.
private struct ToolbarExtensions: View {
    @Environment(BrowserState.self) private var state
    @Environment(ExtensionManager.self) private var extensions

    var body: some View {
        @Bindable var state = state
        let _ = extensions.revision
        let _ = SidePanelManager.shared.revision
        let pinned = state.isPrivate ? [] : extensions.actions(for: state.selectedTab).filter(\.pinned)
        let showsMenu = state.selectedTab != nil && (!state.isPrivate || extensions.hasIncognitoExtensions)
        if !pinned.isEmpty || showsMenu {
            HStack(spacing: 2) {
                if !pinned.isEmpty {
                    ExtensionActionRow(actions: pinned, spacing: 2, maxSlots: 8, grouped: true)
                }
                if showsMenu {
                    IconButton(symbol: "puzzlepiece.extension", size: 13, weight: .semibold, help: "Extensions") {
                        state.pageMenuVisible.toggle()
                    }
                    .background(AnchorView { PageMenu.extensionsAnchor = $0 })
                    .popover(isPresented: $state.pageMenuVisible, arrowEdge: .bottom) {
                        PageMenu(kind: .extensions)
                    }
                }
            }
            .padding(1)
            // A bar only around more than one button: the menu button alone looks like its neighbours.
            .background(
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .fill(.primary.opacity(pinned.isEmpty ? 0 : 0.06))
            )
            .padding(.trailing, 4)
        }
    }
}

/// Says the window is Incognito.
struct IncognitoBadge: View {
    var body: some View {
        HStack(spacing: 5) {
            Image(systemName: "eyeglasses")
                .font(.system(size: 12, weight: .semibold))
            Text("Incognito")
                .font(.system(size: 11.5, weight: .semibold))
        }
        .foregroundStyle(.primary.opacity(0.75))
        .padding(.horizontal, 9)
        .frame(height: 24)
        .background(Capsule().fill(.primary.opacity(0.1)))
        .help("Pages you see in this window aren’t saved to history, and cookies and site data are forgotten when it closes.")
    }
}

/// The camera / microphone in-use indicator on a tab (sidebar rows and horizontal tabs). Red
/// while the page is capturing, grey while paused; its menu pauses, resumes or stops it.
struct CaptureIndicator: View {
    @Environment(BrowserState.self) private var state
    let tab: Tab
    var size: CGFloat = 20
    @State private var anchor = MenuAnchorBox()

    var body: some View {
        let muted = tab.captureMuted
        let symbol = tab.cameraInUse ? (muted ? "video.slash.fill" : "video.fill") : (muted ? "mic.slash.fill" : "mic.fill")
        let what = tab.cameraInUse && tab.microphoneInUse ? "camera and microphone" : (tab.cameraInUse ? "camera" : "microphone")
        Button {
            if let view = anchor.view {
                PageContextMenu.present(
                    TuffMenuItem.menu(SidebarMenus.capture(tab: tab)),
                    from: view, placement: .below, in: state
                )
            }
        } label: {
            Image(systemName: symbol)
                .font(.system(size: size * 0.5, weight: .semibold))
                .foregroundStyle(muted ? AnyShapeStyle(.primary.opacity(0.55)) : AnyShapeStyle(Color.red))
                .frame(width: size, height: size)
                .contentShape(Rectangle())
        }
        .buttonStyle(SquishButtonStyle())
        .menuAnchor(anchor)
        .fixedSize()
        .help(muted ? "This page’s \(what) is paused" : "This page is using your \(what)")
        .accessibilityLabel(muted ? "\(what.capitalizedFirst) paused" : "Using \(what)")
        .transition(.scale.combined(with: .opacity))
    }
}

extension String {
    /// "camera and microphone" → "Camera and microphone".
    var capitalizedFirst: String { prefix(1).uppercased() + dropFirst() }
}
