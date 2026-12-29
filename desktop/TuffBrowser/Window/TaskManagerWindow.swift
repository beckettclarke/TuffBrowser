import AppKit
import Observation
import SwiftUI
import WebKit

// MARK: - Window

/// Chrome-style Browser Task Manager showing live memory and CPU usage for Tuff itself,
/// WebKit helper processes, extensions, and every awake tab.
final class TaskManagerWindowController: NSObject, NSWindowDelegate, @unchecked Sendable {
    private(set) static weak var current: TaskManagerWindowController?

    let window: NSWindow
    private let state: BrowserState
    private let settings = AppSettings.shared
    private let model = TaskManagerModel()
    private var hostingView: NSHostingView<AnyView>!
    private let surface = WindowSurface()

    init(state: BrowserState) {
        self.state = state
        window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 820, height: 580),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered, defer: false
        )
        super.init()
        window.title = "Task Manager"
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.titlebarSeparatorStyle = .none
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = true
        window.isReleasedWhenClosed = false
        window.tabbingMode = .disallowed
        window.minSize = NSSize(width: 640, height: 400)
        window.delegate = self

        let root = TaskManagerView(model: model)
            .environment(settings)
            .environment(state)
        hostingView = NSHostingView(rootView: AnyView(root))
        hostingView.sizingOptions = []
        hostingView.safeAreaRegions = []
        window.contentView = hostingView
        window.center()
        window.setFrameAutosaveName("TuffTaskManagerWindow")
        Self.current = self
        observe()
    }

    func show() {
        window.makeKeyAndOrderFront(nil)
        applyTheme()
        model.start()
    }

    func windowWillClose(_ notification: Notification) {
        model.stop()
    }

    func windowDidMiniaturize(_ notification: Notification) {
        model.stop()
    }

    func windowDidDeminiaturize(_ notification: Notification) {
        updatePollingForVisibility()
    }

    func windowDidChangeOcclusionState(_ notification: Notification) {
        updatePollingForVisibility()
    }

    private func updatePollingForVisibility() {
        if window.isVisible && !window.isMiniaturized && window.occlusionState.contains(.visible) {
            model.start()
        } else {
            model.stop()
        }
    }

    private func observe() {
        withObservationTracking {
            _ = settings.theme
            _ = state.currentSpaceIndex
            _ = state.spaces.map(\.colorHex)
        } onChange: { [weak self] in
            DispatchQueue.main.async {
                self?.applyTheme()
                self?.observe()
            }
        }
    }

    private func applyTheme() {
        let theme = settings.theme
        surface.apply(theme, tint: state.baseTint, to: window)
        let dark = settings.chromeScheme(for: state.baseTint) == .dark
        let appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        if hostingView.appearance?.name != appearance?.name { hostingView.appearance = appearance }
        window.appearance = appearance
        if !window.isOpaque { window.invalidateShadow() }
    }
}

// MARK: - Data Model

enum TaskCategory: String, CaseIterable, Identifiable {
    case all = "All"
    case tabs = "Tabs"
    case extensions = "Extensions"
    case browser = "Browser"

    var id: String { rawValue }
}

enum TaskSortColumn: String {
    case name
    case memory
    case cpu
    case pid
}

struct TaskEntry: Identifiable {
    enum Kind {
        case browser
        case networking
        case gpu
        case tab(tabID: UUID, isPrivate: Bool)
        case extensionProcess(extensionID: String)
        case webContent
    }

    let id: String
    let kind: Kind
    let title: String
    let subtitle: String
    let icon: NSImage?
    let symbol: String
    let pid: pid_t?
    let memoryBytes: UInt64
    let cpuPercent: Double
    let isSharedProcess: Bool
    let isSleeping: Bool

    var category: TaskCategory {
        switch kind {
        case .tab: return .tabs
        case .extensionProcess: return .extensions
        case .browser, .networking, .gpu, .webContent: return .browser
        }
    }
}

@Observable
final class TaskManagerModel: @unchecked Sendable {
    var entries: [TaskEntry] = []
    var totalMemoryBytes: UInt64 = 0
    var uniqueProcessCount: Int = 0
    var selectedID: String?
    var filter: TaskCategory = .all
    var search: String = ""
    var sortColumn: TaskSortColumn = .memory
    var sortAscending: Bool = false

    @ObservationIgnored private let queue = DispatchQueue(label: "tuff.task-manager", qos: .utility)
    @ObservationIgnored private var timer: Timer?
    @ObservationIgnored private var refreshing = false
    @ObservationIgnored private var previousCPU: [pid_t: (cpuNs: UInt64, timestampNs: UInt64)] = [:]
    @ObservationIgnored private var liveTabs: [UUID: (browser: BrowserState, tab: Tab)] = [:]

    var systemMemoryBytes: UInt64 { ProcessInfo.processInfo.physicalMemory }

    var filteredEntries: [TaskEntry] {
        let q = search.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let matching = entries.filter { entry in
            if filter != .all && entry.category != filter { return false }
            if q.isEmpty { return true }
            return entry.title.lowercased().contains(q)
                || entry.subtitle.lowercased().contains(q)
                || (entry.pid.map { String($0).contains(q) } ?? false)
        }
        return matching.sorted { a, b in
            let ordered: Bool
            switch sortColumn {
            case .name:
                ordered = a.title.localizedCaseInsensitiveCompare(b.title) == .orderedAscending
            case .memory:
                if a.memoryBytes != b.memoryBytes { ordered = a.memoryBytes < b.memoryBytes }
                else { ordered = a.title.localizedCaseInsensitiveCompare(b.title) == .orderedAscending }
            case .cpu:
                if abs(a.cpuPercent - b.cpuPercent) > 0.05 { ordered = a.cpuPercent < b.cpuPercent }
                else { ordered = a.memoryBytes < b.memoryBytes }
            case .pid:
                ordered = (a.pid ?? 0) < (b.pid ?? 0)
            }
            return sortAscending ? ordered : !ordered
        }
    }

    var selectedEntry: TaskEntry? {
        guard let selectedID else { return nil }
        return entries.first { $0.id == selectedID }
    }

    func toggleSort(_ column: TaskSortColumn) {
        if sortColumn == column {
            sortAscending.toggle()
        } else {
            sortColumn = column
            sortAscending = (column == .name)
        }
    }

    func start() {
        refresh()
        guard timer == nil else { return }
        let t = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: true) { [weak self] _ in
            self?.refresh()
        }
        t.tolerance = 0.25
        timer = t
    }

    func stop() {
        timer?.invalidate()
        timer = nil
        previousCPU.removeAll()
        liveTabs.removeAll()
    }

    private struct TabSnapshot: Sendable {
        let id: UUID
        let title: String
        let subtitle: String
        let isPrivate: Bool
        let pid: pid_t?
    }

    private struct ExtensionSnapshot: Sendable {
        let id: String
        let name: String
        let subtitle: String
        let displayNames: Set<String>
        let knownPID: pid_t?
    }

    private struct SidePanelSnapshot: Sendable {
        let extensionID: String
        let title: String
        let pid: pid_t?
    }

    func refresh() {
        guard !refreshing else { return }
        refreshing = true

        let states = AppDelegate.shared?.allBrowserStates ?? [BrowserState.shared]
        var tabSnapshots: [TabSnapshot] = []
        var tabIcons: [UUID: NSImage] = [:]
        var nextLiveTabs: [UUID: (browser: BrowserState, tab: Tab)] = [:]
        var networkPID: pid_t?
        var gpuPID: pid_t?

        for browser in states {
            var candidates = browser.allTabs
            if let peek = browser.peekTab, !candidates.contains(where: { $0.id == peek.id }) {
                candidates.append(peek)
            }
            for tab in candidates where tab.isAwake {
                guard let webView = tab.webView else { continue }
                let pid = ProcessMemory.webContentPID(of: webView)
                if networkPID == nil { networkPID = ProcessMemory.networkProcessPID(of: webView) }
                if gpuPID == nil { gpuPID = ProcessMemory.gpuProcessPID(of: webView) }

                let host = (webView.url ?? tab.url)?.host(percentEncoded: false)
                    ?? (webView.url ?? tab.url)?.absoluteString ?? ""
                let spaceName: String?
                if browser.peekTab?.id == tab.id {
                    spaceName = "Peek"
                } else {
                    spaceName = browser.isPrivate ? "Incognito" : browser.space(containing: tab)?.name
                }
                let subtitle: String
                if let spaceName, !spaceName.isEmpty, !host.isEmpty {
                    subtitle = "\(host) · \(spaceName)"
                } else {
                    subtitle = host.isEmpty ? (spaceName ?? "") : host
                }
                tabSnapshots.append(TabSnapshot(
                    id: tab.id,
                    title: tab.displayTitle,
                    subtitle: subtitle,
                    isPrivate: browser.isPrivate,
                    pid: pid
                ))
                if let icon = tab.favicon { tabIcons[tab.id] = icon }
                nextLiveTabs[tab.id] = (browser, tab)
            }
        }
        liveTabs = nextLiveTabs

        var sidePanelSnapshot: SidePanelSnapshot?
        var sidePanelIcon: NSImage?
        if let panelHost = SidePanelManager.shared.host ?? SidePanelManager.shared.kept.first {
            let panelPID = ProcessMemory.webContentPID(of: panelHost.webView)
            if networkPID == nil { networkPID = ProcessMemory.networkProcessPID(of: panelHost.webView) }
            if gpuPID == nil { gpuPID = ProcessMemory.gpuProcessPID(of: panelHost.webView) }
            sidePanelSnapshot = SidePanelSnapshot(
                extensionID: panelHost.extensionID,
                title: SidePanelManager.shared.title(for: panelHost.extensionID),
                pid: panelPID
            )
            sidePanelIcon = SidePanelManager.shared.icon(for: panelHost.extensionID)
        }

        let extManager = ExtensionManager.shared
        var extSnapshots: [ExtensionSnapshot] = []
        var extIcons: [String: NSImage] = [:]
        for record in extManager.records where record.enabled {
            guard let context = extManager.contexts[record.id] else { continue }
            let mv = (context.webExtension.manifest["manifest_version"] as? Int).map { "MV\($0)" } ?? "Extension"
            let names = ProcessMemory.displayNames(for: context, fallbackName: record.name)
            let knownPID = ProcessMemory.backgroundWebProcessPID(of: context)
            extSnapshots.append(ExtensionSnapshot(
                id: record.id,
                name: record.name,
                subtitle: "Extension · \(mv)",
                displayNames: names,
                knownPID: knownPID
            ))
            if let icon = extManager.icon(for: record) { extIcons[record.id] = icon }
        }

        let appPID = getpid()
        let markers = ProcessMemory.ownershipMarkers()
        let prevCPU = previousCPU

        queue.async { [weak self] in
            let nowNs = DispatchTime.now().uptimeNanoseconds
            var nextCPU: [pid_t: (cpuNs: UInt64, timestampNs: UInt64)] = [:]
            var samples: [pid_t: ProcessMemory.Sample] = [:]

            func sampleFor(_ pid: pid_t) -> ProcessMemory.Sample? {
                if let cached = samples[pid] { return cached }
                guard let s = ProcessMemory.sample(pid: pid) else { return nil }
                samples[pid] = s
                nextCPU[pid] = (s.cpuTimeNs, nowNs)
                return s
            }

            func cpuFor(_ pid: pid_t?) -> Double {
                guard let pid, let current = samples[pid], let prior = prevCPU[pid],
                      nowNs > prior.timestampNs, current.cpuTimeNs >= prior.cpuNs else { return 0 }
                let dt = Double(nowNs - prior.timestampNs)
                guard dt > 0 else { return 0 }
                let dc = Double(current.cpuTimeNs - prior.cpuNs)
                return min(max((dc / dt) * 100.0, 0), 1600)
            }

            // 1. Browser main process
            _ = sampleFor(appPID)

            // 2. WebKit Networking & GPU helpers (use PID from an awake WKWebView, else scan owned helpers)
            var resolvedNetworkPID = networkPID
            if resolvedNetworkPID == nil {
                resolvedNetworkPID = ProcessMemory.runningProcessPIDs(pathSuffix: "/com.apple.WebKit.Networking")
                    .first { ProcessMemory.processMapsPath(pid: $0, containing: markers) }
            }
            if let pid = resolvedNetworkPID { _ = sampleFor(pid) }

            var resolvedGPUPID = gpuPID
            if resolvedGPUPID == nil {
                resolvedGPUPID = ProcessMemory.runningProcessPIDs(pathSuffix: "/com.apple.WebKit.GPU")
                    .first { ProcessMemory.processMapsPath(pid: $0, containing: markers) }
            }
            if let pid = resolvedGPUPID { _ = sampleFor(pid) }

            // 3. Awake tabs
            var tabPIDCounts: [pid_t: Int] = [:]
            var claimedPIDs = Set<pid_t>([appPID])
            if let pid = resolvedNetworkPID { claimedPIDs.insert(pid) }
            if let pid = resolvedGPUPID { claimedPIDs.insert(pid) }

            for tab in tabSnapshots {
                if let pid = tab.pid {
                    tabPIDCounts[pid, default: 0] += 1
                    claimedPIDs.insert(pid)
                    _ = sampleFor(pid)
                }
            }

            // 4. Extensions (match MV2 via knownPID, MV3 via localizedName + ownership markers)
            var extPIDByID: [String: pid_t] = [:]
            var nameToExtIDs: [String: [String]] = [:]
            for ext in extSnapshots {
                if let pid = ext.knownPID {
                    extPIDByID[ext.id] = pid
                    claimedPIDs.insert(pid)
                    _ = sampleFor(pid)
                }
                for name in ext.displayNames {
                    nameToExtIDs[name, default: []].append(ext.id)
                }
            }

            var sidePanelDistinctPID: pid_t?
            if let panel = sidePanelSnapshot, let pid = panel.pid, !claimedPIDs.contains(pid) {
                sidePanelDistinctPID = pid
                claimedPIDs.insert(pid)
                _ = sampleFor(pid)
            }

            var extraWebContent: [(pid: pid_t, name: String)] = []
            for pid in ProcessMemory.runningWebContentPIDs() where !claimedPIDs.contains(pid) {
                guard let app = NSRunningApplication(processIdentifier: pid),
                      let localizedName = app.localizedName else { continue }
                if let ids = nameToExtIDs[localizedName], ids.count == 1, let extID = ids.first,
                   extPIDByID[extID] == nil,
                   ProcessMemory.processMapsPath(pid: pid, containing: markers) {
                    extPIDByID[extID] = pid
                    claimedPIDs.insert(pid)
                    _ = sampleFor(pid)
                } else if localizedName.hasPrefix("Tuff "),
                          ProcessMemory.processMapsPath(pid: pid, containing: markers) {
                    claimedPIDs.insert(pid)
                    _ = sampleFor(pid)
                    extraWebContent.append((pid, localizedName))
                }
            }

            // Build rows + total unique-PID memory
            var totalBytes: UInt64 = 0
            for pid in claimedPIDs {
                if let s = samples[pid] { totalBytes &+= s.footprintBytes }
            }
            let uniqueCount = samples.count

            DispatchQueue.main.async {
                guard let self else { return }
                self.refreshing = false
                self.previousCPU = nextCPU

                var rows: [TaskEntry] = []
                let appSample = samples[appPID]
                rows.append(TaskEntry(
                    id: "browser",
                    kind: .browser,
                    title: "Tuff Browser",
                    subtitle: "Main process",
                    icon: NSApp.applicationIconImage,
                    symbol: "macwindow",
                    pid: appPID,
                    memoryBytes: appSample?.footprintBytes ?? 0,
                    cpuPercent: cpuFor(appPID),
                    isSharedProcess: false,
                    isSleeping: false
                ))

                if let pid = resolvedNetworkPID, let s = samples[pid] {
                    rows.append(TaskEntry(
                        id: "networking:\(pid)",
                        kind: .networking,
                        title: "Networking",
                        subtitle: "WebKit network & cache",
                        icon: nil,
                        symbol: "network",
                        pid: pid,
                        memoryBytes: s.footprintBytes,
                        cpuPercent: cpuFor(pid),
                        isSharedProcess: false,
                        isSleeping: false
                    ))
                }

                if let pid = resolvedGPUPID, let s = samples[pid] {
                    rows.append(TaskEntry(
                        id: "gpu:\(pid)",
                        kind: .gpu,
                        title: "Graphics & Media",
                        subtitle: "WebKit GPU & media decoding",
                        icon: nil,
                        symbol: "sparkles.tv",
                        pid: pid,
                        memoryBytes: s.footprintBytes,
                        cpuPercent: cpuFor(pid),
                        isSharedProcess: false,
                        isSleeping: false
                    ))
                }

                for ext in extSnapshots {
                    let pid = extPIDByID[ext.id]
                    let s = pid.flatMap { samples[$0] }
                    rows.append(TaskEntry(
                        id: "ext:\(ext.id)",
                        kind: .extensionProcess(extensionID: ext.id),
                        title: ext.name,
                        subtitle: pid == nil ? "\(ext.subtitle) · Idle" : ext.subtitle,
                        icon: extIcons[ext.id],
                        symbol: "puzzlepiece.extension",
                        pid: pid,
                        memoryBytes: s?.footprintBytes ?? 0,
                        cpuPercent: cpuFor(pid),
                        isSharedProcess: false,
                        isSleeping: pid == nil
                    ))
                }

                if let panel = sidePanelSnapshot, let pid = sidePanelDistinctPID, let s = samples[pid] {
                    rows.append(TaskEntry(
                        id: "sidepanel:\(panel.extensionID)",
                        kind: .extensionProcess(extensionID: panel.extensionID),
                        title: panel.title,
                        subtitle: "Extension · Side Panel",
                        icon: sidePanelIcon ?? extIcons[panel.extensionID],
                        symbol: "sidebar.right",
                        pid: pid,
                        memoryBytes: s.footprintBytes,
                        cpuPercent: cpuFor(pid),
                        isSharedProcess: false,
                        isSleeping: false
                    ))
                }

                for tab in tabSnapshots {
                    let s = tab.pid.flatMap { samples[$0] }
                    let shared = (tab.pid.flatMap { tabPIDCounts[$0] } ?? 0) > 1
                    rows.append(TaskEntry(
                        id: "tab:\(tab.id.uuidString)",
                        kind: .tab(tabID: tab.id, isPrivate: tab.isPrivate),
                        title: tab.title,
                        subtitle: tab.subtitle,
                        icon: tabIcons[tab.id],
                        symbol: tab.isPrivate ? "eye.slash" : "globe",
                        pid: tab.pid,
                        memoryBytes: s?.footprintBytes ?? 0,
                        cpuPercent: cpuFor(tab.pid),
                        isSharedProcess: shared,
                        isSleeping: false
                    ))
                }

                for extra in extraWebContent {
                    let s = samples[extra.pid]
                    rows.append(TaskEntry(
                        id: "extra:\(extra.pid)",
                        kind: .webContent,
                        title: extra.name,
                        subtitle: "Auxiliary WebKit process",
                        icon: nil,
                        symbol: "cpu",
                        pid: extra.pid,
                        memoryBytes: s?.footprintBytes ?? 0,
                        cpuPercent: cpuFor(extra.pid),
                        isSharedProcess: false,
                        isSleeping: false
                    ))
                }

                self.entries = rows
                self.totalMemoryBytes = totalBytes
                self.uniqueProcessCount = uniqueCount
                if let sel = self.selectedID, !rows.contains(where: { $0.id == sel }) {
                    self.selectedID = nil
                }
            }
        }
    }

    // MARK: Actions

    func activate(_ entry: TaskEntry) {
        switch entry.kind {
        case .tab(let tabID, _):
            // The page may have moved or closed since the last sample.
            guard let tab = liveTabs[tabID]?.tab, let browser = tab.browser,
                  browser.peekTab === tab || browser.section(of: tab) != nil else { return }
            browser.select(tab)
            browser.window?.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
        case .extensionProcess:
            AppDelegate.shared?.showSettings(tab: .extensions)
        default:
            break
        }
    }

    func canUnload(_ entry: TaskEntry) -> Bool {
        guard case .tab(let id, _) = entry.kind, let pair = liveTabs[id],
              pair.tab.browser === pair.browser, pair.tab.isAwake else { return false }
        return !pair.browser.isOnScreen(pair.tab)
    }

    func unloadOrRestart(_ entry: TaskEntry) {
        switch entry.kind {
        case .tab(let tabID, _):
            guard canUnload(entry), let pair = liveTabs[tabID] else { return }
            pair.browser.unload(pair.tab)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in self?.refresh() }
        case .extensionProcess(let extID):
            ExtensionManager.shared.reload(id: extID)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.7) { [weak self] in self?.refresh() }
        default:
            break
        }
    }

    func closeTab(_ entry: TaskEntry) {
        guard case .tab(let tabID, _) = entry.kind, let tab = liveTabs[tabID]?.tab, let browser = tab.browser else { return }
        if browser.peekTab === tab { browser.closePeek() } else { browser.close(tab) }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in self?.refresh() }
    }

    func unloadAllBackgroundTabs() {
        let states = AppDelegate.shared?.allBrowserStates ?? [BrowserState.shared]
        for browser in states {
            for tab in browser.allTabs where tab.isAwake && !browser.isOnScreen(tab) && !tab.isBusy {
                // WebKit's saved page state loses text typed into forms.
                tab.checkUnsavedInput { [weak browser, weak tab, weak view = tab.webView] unsaved in
                    guard unsaved == .none, let browser, let tab, let view, tab.webView === view,
                          tab.browser === browser, !browser.isOnScreen(tab), !tab.isBusy,
                          tab.pdf?.hasUnsavedChanges != true else { return }
                    tab.sleep()
                }
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in self?.refresh() }
    }
}

// MARK: - View

/// Drawn like the Settings window: the space tint behind, the table on an inset card, Tuff's own
/// controls (`TuffSegmented`-style filter, `TuffButtonStyle`) instead of stock AppKit ones.
private struct TaskManagerView: View {
    @Bindable var model: TaskManagerModel
    @Environment(BrowserState.self) private var state
    @Environment(AppSettings.self) private var settings

    var body: some View {
        let tint = state.baseTint
        let theme = settings.theme
        let inset = CGFloat(max(6, theme.cardInset))
        let shape = RoundedRectangle(cornerRadius: CGFloat(theme.cardRadius), style: .continuous)

        VStack(spacing: 0) {
            TaskManagerHeader(model: model)
                .frame(height: 46)

            VStack(spacing: 0) {
                toolbar
                columnHeader
                hairline
                TaskList(model: model)
                hairline
                footer
            }
            .background(
                ZStack {
                    Color(nsColor: tint).opacity(theme.style.isOpaqueFill ? 0 : 0.5)
                    Rectangle().fill(.primary.opacity(0.035))
                }
            )
            .clipShape(shape)
            .overlay(shape.strokeBorder(.primary.opacity(0.08), lineWidth: 0.5).allowsHitTesting(false))
            .modifier(CardShadow(cornerRadius: CGFloat(theme.cardRadius), opacity: 0.18, radius: 7, y: 2, hollow: true))
            .padding([.horizontal, .bottom], inset)
        }
        .frame(minWidth: 640, minHeight: 400)
        .background(WindowBackground(tint: Color(nsColor: tint)))
        .environment(\.accent, Color(nsColor: tint.derivedAccent))
        .ignoresSafeArea()
    }

    private var hairline: some View {
        Rectangle().fill(.primary.opacity(0.07)).frame(height: 0.5)
    }

    // MARK: Toolbar

    private var toolbar: some View {
        HStack(spacing: 10) {
            CategoryPicker(selection: $model.filter, counts: categoryCounts)
            Spacer(minLength: 8)
            SearchField(text: $model.search)
        }
        .padding(.horizontal, 12)
        .padding(.top, 12)
        .padding(.bottom, 8)
    }

    private var categoryCounts: [TaskCategory: Int] {
        var counts: [TaskCategory: Int] = [.all: model.entries.count]
        for entry in model.entries { counts[entry.category, default: 0] += 1 }
        return counts
    }

    // MARK: Columns

    private var columnHeader: some View {
        HStack(spacing: 0) {
            sortButton("Task", column: .name, alignment: .leading)
                .frame(maxWidth: .infinity, alignment: .leading)
            sortButton("Memory", column: .memory, alignment: .trailing)
                .frame(width: TaskColumns.memory, alignment: .trailing)
            sortButton("CPU", column: .cpu, alignment: .trailing)
                .frame(width: TaskColumns.cpu, alignment: .trailing)
            sortButton("PID", column: .pid, alignment: .trailing)
                .frame(width: TaskColumns.pid, alignment: .trailing)
        }
        .padding(.leading, TaskColumns.leading)
        .padding(.trailing, TaskColumns.trailing)
        .frame(height: 26)
    }

    private func sortButton(_ title: String, column: TaskSortColumn, alignment: Alignment) -> some View {
        let active = model.sortColumn == column
        return Button {
            withAnimation(Motion.snappy) { model.toggleSort(column) }
        } label: {
            HStack(spacing: 3) {
                Text(title)
                Image(systemName: model.sortAscending ? "chevron.up" : "chevron.down")
                    .font(.system(size: 8, weight: .bold))
                    .opacity(active ? 1 : 0)
            }
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(.primary.opacity(active ? 0.8 : 0.42))
            .contentShape(Rectangle())
        }
        .buttonStyle(SquishButtonStyle(scale: 0.96))
    }

    // MARK: Footer

    private var footer: some View {
        HStack(spacing: 8) {
            Button {
                model.unloadAllBackgroundTabs()
            } label: {
                Label("Unload Background Tabs", systemImage: "moon.zzz")
            }
            .buttonStyle(TuffButtonStyle())
            .help("Unload idle background tabs without unsaved input. They reload when you open them.")

            Spacer(minLength: 8)

            if let entry = model.selectedEntry {
                switch entry.kind {
                case .tab:
                    Button("Close Tab") { model.closeTab(entry) }
                        .buttonStyle(TuffButtonStyle())
                    Button("Switch to Tab") { model.activate(entry) }
                        .buttonStyle(TuffButtonStyle())
                    Button("Unload Tab") { model.unloadOrRestart(entry) }
                        .buttonStyle(TuffButtonStyle(kind: .prominent))
                        .disabled(!model.canUnload(entry))
                case .extensionProcess:
                    Button("Manage…") { model.activate(entry) }
                        .buttonStyle(TuffButtonStyle())
                    Button("Restart Extension") { model.unloadOrRestart(entry) }
                        .buttonStyle(TuffButtonStyle(kind: .prominent))
                default:
                    hint("Tuff needs this process to run")
                }
            } else {
                hint("Double-click a tab to switch to it")
            }
        }
        .padding(.horizontal, 10)
        .frame(height: 46)
    }

    private func hint(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 11.5))
            .foregroundStyle(.primary.opacity(0.4))
            .lineLimit(1)
            .padding(.trailing, 4)
    }

    // MARK: Formatting

    static func formatBytes(_ bytes: UInt64) -> String {
        let mib = Double(bytes) / (1024 * 1024)
        if mib >= 1024 {
            return String(format: "%.2f GB", mib / 1024)
        }
        if mib >= 100 {
            return String(format: "%.0f MB", mib)
        }
        if mib >= 1 {
            return String(format: "%.1f MB", mib)
        }
        if bytes == 0 { return "0 MB" }
        return String(format: "%.0f KB", Double(bytes) / 1024)
    }

    static func formatSystemRAM(_ bytes: UInt64) -> String {
        let gib = Int(round(Double(bytes) / (1024 * 1024 * 1024)))
        return "\(gib) GB"
    }
}

/// Column widths shared by the header and the rows so they line up.
private enum TaskColumns {
    static let memory: CGFloat = 104
    static let cpu: CGFloat = 64
    static let pid: CGFloat = 64
    /// Card edge to the icon / "Task" label, and to the PID column's right edge.
    static let leading: CGFloat = 20
    static let trailing: CGFloat = 22
}

// MARK: - Header

/// The title beside the traffic lights, and how much of the Mac's memory Tuff is using, split by kind.
private struct TaskManagerHeader: View {
    let model: TaskManagerModel
    @Environment(\.accent) private var accent

    private struct Share {
        let category: TaskCategory
        let bytes: UInt64
        let color: Color
    }

    /// Memory per kind, counting a process shared by several tabs once.
    private var shares: [Share] {
        var byCategory: [TaskCategory: [pid_t: UInt64]] = [:]
        for entry in model.entries {
            guard let pid = entry.pid else { continue }
            byCategory[entry.category, default: [:]][pid] = entry.memoryBytes
        }
        func sum(_ c: TaskCategory) -> UInt64 { byCategory[c]?.values.reduce(0, &+) ?? 0 }
        return [
            Share(category: .tabs, bytes: sum(.tabs), color: accent),
            Share(category: .extensions, bytes: sum(.extensions), color: accent.opacity(0.5)),
            Share(category: .browser, bytes: sum(.browser), color: .primary.opacity(0.4)),
        ]
    }

    private var totalCPU: Double {
        var seen = Set<pid_t>()
        var total = 0.0
        for entry in model.entries {
            guard let pid = entry.pid, seen.insert(pid).inserted else { continue }
            total += entry.cpuPercent
        }
        return total
    }

    var body: some View {
        let system = max(model.systemMemoryBytes, 1)
        let ratio = min(Double(model.totalMemoryBytes) / Double(system), 1)
        let shares = shares

        HStack(spacing: 14) {
            Text("Task Manager")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.primary.opacity(0.85))
                .lineLimit(1)
                .fixedSize()

            Spacer(minLength: 12)

            HStack(spacing: 10) {
                gauge(shares: shares, system: system)
                    .frame(width: 120, height: 6)
                (Text(TaskManagerView.formatBytes(model.totalMemoryBytes))
                    .foregroundStyle(ratio > 0.65 ? AnyShapeStyle(Color.orange) : AnyShapeStyle(.primary.opacity(0.85)))
                    + Text(" of \(TaskManagerView.formatSystemRAM(model.systemMemoryBytes))")
                    .foregroundStyle(.primary.opacity(0.45)))
                    .font(.system(size: 12, weight: .medium).monospacedDigit())
                    .fixedSize()
            }
            .help(shares.map { "\($0.category.rawValue): \(TaskManagerView.formatBytes($0.bytes))" }.joined(separator: "\n"))

            stat(String(format: "%.1f%%", totalCPU), label: "CPU")
            stat("\(model.uniqueProcessCount)", label: model.uniqueProcessCount == 1 ? "process" : "processes")
        }
        .padding(.leading, 84)
        .padding(.trailing, 18)
    }

    private func stat(_ value: String, label: String) -> some View {
        (Text(value).foregroundStyle(.primary.opacity(0.85))
            + Text(" \(label)").foregroundStyle(.primary.opacity(0.45)))
            .font(.system(size: 12, weight: .medium).monospacedDigit())
            .lineLimit(1)
            .fixedSize()
    }

    /// A track the size of the Mac's memory, filled by tabs, extensions and the browser in turn.
    private func gauge(shares: [Share], system: UInt64) -> some View {
        GeometryReader { geo in
            HStack(spacing: 1) {
                ForEach(shares, id: \.category) { share in
                    let width = geo.size.width * CGFloat(Double(share.bytes) / Double(system))
                    if width >= 0.5 {
                        Rectangle().fill(share.color).frame(width: max(width, 2))
                    }
                }
                Spacer(minLength: 0)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.primary.opacity(0.1))
            .clipShape(Capsule())
        }
    }
}

// MARK: - Toolbar controls

/// `TuffSegmented`, with how many tasks each choice holds.
private struct CategoryPicker: View {
    @Binding var selection: TaskCategory
    let counts: [TaskCategory: Int]
    @Namespace private var pill

    var body: some View {
        HStack(spacing: 2) {
            ForEach(TaskCategory.allCases) { option in
                let selected = option == selection
                Button {
                    withAnimation(Motion.snappy) { selection = option }
                } label: {
                    HStack(spacing: 5) {
                        Text(option.rawValue)
                            .font(.system(size: 12, weight: selected ? .semibold : .medium))
                            .foregroundStyle(.primary.opacity(selected ? 0.95 : 0.55))
                        Text("\(counts[option] ?? 0)")
                            .font(.system(size: 10.5, weight: .semibold).monospacedDigit())
                            .foregroundStyle(.primary.opacity(selected ? 0.6 : 0.35))
                    }
                    .padding(.horizontal, 10)
                    .frame(height: 24)
                    .background {
                        if selected {
                            RoundedRectangle(cornerRadius: 7, style: .continuous)
                                .fill(.primary.opacity(0.16))
                                .shadow(color: .black.opacity(0.12), radius: 2, y: 1)
                                .matchedGeometryEffect(id: "pill", in: pill)
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(SquishButtonStyle(scale: 0.95))
            }
        }
        .padding(3)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(.primary.opacity(0.07)))
        .fixedSize()
    }
}

private struct SearchField: View {
    @Binding var text: String
    @FocusState private var focused: Bool
    @Environment(\.accent) private var accent

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.primary.opacity(0.4))
            TextField("Filter", text: $text)
                .textFieldStyle(.plain)
                .font(.system(size: 12.5))
                .focused($focused)
                .onExitCommand { text = "" }
            if !text.isEmpty {
                Button { text = "" } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.primary.opacity(0.4))
                }
                .buttonStyle(SquishButtonStyle())
            }
        }
        .padding(.horizontal, 9)
        .frame(width: 190, height: 30)
        .background(RoundedRectangle(cornerRadius: 9, style: .continuous).fill(.primary.opacity(focused ? 0.11 : 0.07)))
        .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).strokeBorder(accent.opacity(focused ? 0.8 : 0), lineWidth: 1.5))
        .animation(Motion.quick, value: focused)
    }
}

// MARK: - List

private struct TaskList: View {
    let model: TaskManagerModel

    var body: some View {
        let items = model.filteredEntries
        let largest = items.map(\.memoryBytes).max() ?? 0

        ScrollView {
            LazyVStack(spacing: 1) {
                if items.isEmpty {
                    VStack(spacing: 8) {
                        Image(systemName: model.search.isEmpty ? "tray" : "magnifyingglass")
                            .font(.system(size: 22, weight: .light))
                            .foregroundStyle(.primary.opacity(0.3))
                        Text(model.search.isEmpty ? "Nothing running here" : "No tasks match “\(model.search)”")
                            .font(.system(size: 12.5, weight: .medium))
                            .foregroundStyle(.primary.opacity(0.5))
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 60)
                } else {
                    ForEach(items) { entry in
                        TaskRowView(
                            entry: entry,
                            share: largest > 0 ? Double(entry.memoryBytes) / Double(largest) : 0,
                            selected: model.selectedID == entry.id,
                            canUnload: model.canUnload(entry),
                            onSelect: { model.selectedID = entry.id },
                            onActivate: { model.activate(entry) },
                            onUnloadOrRestart: { model.unloadOrRestart(entry) },
                            onClose: { model.closeTab(entry) }
                        )
                    }
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
        }
        .scrollIndicators(.automatic)
    }
}

private struct TaskRowView: View {
    let entry: TaskEntry
    /// This row's memory against the largest row's, for the bar under the number.
    let share: Double
    let selected: Bool
    let canUnload: Bool
    let onSelect: () -> Void
    let onActivate: () -> Void
    let onUnloadOrRestart: () -> Void
    let onClose: () -> Void

    @Environment(\.accent) private var accent
    @State private var hovering = false

    private var heavy: Bool { entry.memoryBytes >= 512 * 1024 * 1024 }

    private var memoryColor: Color {
        let mib = entry.memoryBytes / (1024 * 1024)
        if mib >= 1024 { return .red }
        if mib >= 512 { return .orange }
        return accent
    }

    var body: some View {
        HStack(spacing: 0) {
            icon
                .padding(.trailing, 10)

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 5) {
                    Text(entry.title)
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(.primary.opacity(entry.isSleeping ? 0.55 : 0.92))
                        .lineLimit(1)
                        .truncationMode(.tail)
                    if case .tab(_, let isPrivate) = entry.kind, isPrivate {
                        badge("Incognito", symbol: "eye.slash")
                    }
                    if entry.isSharedProcess {
                        badge("Shared", symbol: "square.on.square")
                            .help("This tab shares a process with other tabs from the same site, so its memory is counted once.")
                    }
                }
                if !entry.subtitle.isEmpty {
                    Text(entry.subtitle)
                        .font(.system(size: 11.5))
                        .foregroundStyle(.primary.opacity(0.45))
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            actions
                .opacity(hovering || selected ? 1 : 0)
                .padding(.horizontal, 6)

            memoryCell
                .frame(width: TaskColumns.memory, alignment: .trailing)

            Text(entry.isSleeping ? "—" : String(format: "%.1f%%", entry.cpuPercent))
                .font(.system(size: 12.5).monospacedDigit())
                .foregroundStyle(cpuStyle)
                .frame(width: TaskColumns.cpu, alignment: .trailing)

            Text(entry.pid.map(String.init) ?? "—")
                .font(.system(size: 12).monospacedDigit())
                .foregroundStyle(.primary.opacity(0.35))
                .frame(width: TaskColumns.pid, alignment: .trailing)
        }
        .padding(.leading, TaskColumns.leading - 8)
        .padding(.trailing, TaskColumns.trailing - 8)
        .frame(height: 48)
        .background(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .fill(selected ? AnyShapeStyle(accent.opacity(0.2)) : AnyShapeStyle(.primary.opacity(hovering ? 0.05 : 0)))
        )
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
        .animation(Motion.quick, value: hovering)
        .gesture(TapGesture(count: 2).onEnded { onSelect(); onActivate() })
        .simultaneousGesture(TapGesture().onEnded { onSelect() })
        .contextMenu {
            switch entry.kind {
            case .tab:
                Button("Switch to Tab") { onActivate() }
                Button("Unload to Save Memory") { onUnloadOrRestart() }
                    .disabled(!canUnload)
                Divider()
                Button("Close Tab") { onClose() }
            case .extensionProcess:
                Button("Restart Extension") { onUnloadOrRestart() }
                Button("Manage Extensions…") { onActivate() }
            default:
                EmptyView()
            }
        }
    }

    /// Every icon sits on the same soft tile, so favicons, extension icons and symbols line up.
    private var icon: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(.primary.opacity(0.07))
            if let image = entry.icon {
                Image(nsImage: image)
                    .resizable()
                    .interpolation(.high)
                    .scaledToFit()
                    .frame(width: 18, height: 18)
                    .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
            } else {
                Image(systemName: entry.symbol)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(.primary.opacity(0.6))
            }
        }
        .frame(width: 30, height: 30)
        .saturation(entry.isSleeping ? 0 : 1)
        .opacity(entry.isSleeping ? 0.6 : 1)
    }

    @ViewBuilder
    private var actions: some View {
        HStack(spacing: 4) {
            switch entry.kind {
            case .tab:
                if canUnload {
                    RowAction(symbol: "moon.zzz", help: "Unload tab to save memory", action: onUnloadOrRestart)
                }
                RowAction(symbol: "xmark", help: "Close tab", action: onClose)
            case .extensionProcess:
                RowAction(symbol: "arrow.clockwise", help: "Restart extension", action: onUnloadOrRestart)
            default:
                EmptyView()
            }
        }
    }

    private var memoryCell: some View {
        VStack(alignment: .trailing, spacing: 4) {
            Text(entry.isSleeping ? "Idle" : TaskManagerView.formatBytes(entry.memoryBytes))
                .font(.system(size: 12.5, weight: heavy ? .semibold : .medium).monospacedDigit())
                .foregroundStyle(entry.isSleeping
                    ? AnyShapeStyle(.primary.opacity(0.35))
                    : heavy ? AnyShapeStyle(memoryColor) : AnyShapeStyle(.primary.opacity(0.88)))
            Capsule()
                .fill(.primary.opacity(0.08))
                .frame(width: 56, height: 3)
                .overlay(alignment: .leading) {
                    Capsule()
                        .fill(memoryColor.opacity(heavy ? 1 : 0.75))
                        .frame(width: max(entry.isSleeping ? 0 : 3, 56 * share))
                }
        }
    }

    private var cpuStyle: AnyShapeStyle {
        if entry.isSleeping || entry.cpuPercent < 0.05 { return AnyShapeStyle(.primary.opacity(0.35)) }
        if entry.cpuPercent >= 25 { return AnyShapeStyle(Color.orange) }
        return AnyShapeStyle(.primary.opacity(0.75))
    }

    private func badge(_ text: String, symbol: String) -> some View {
        HStack(spacing: 3) {
            Image(systemName: symbol).font(.system(size: 8, weight: .bold))
            Text(text).font(.system(size: 10, weight: .semibold))
        }
        .foregroundStyle(.primary.opacity(0.55))
        .padding(.horizontal, 6)
        .frame(height: 16)
        .background(Capsule().fill(.primary.opacity(0.08)))
        .fixedSize()
    }
}

/// A small round button that shows on a hovered or selected row.
private struct RowAction: View {
    let symbol: String
    let help: String
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(.primary.opacity(hovering ? 0.9 : 0.6))
                .frame(width: 24, height: 24)
                .background(Circle().fill(.primary.opacity(hovering ? 0.15 : 0.08)))
                .contentShape(Circle())
        }
        .buttonStyle(SquishButtonStyle())
        .help(help)
        .onHover { hovering = $0 }
        .animation(Motion.quick, value: hovering)
    }
}
