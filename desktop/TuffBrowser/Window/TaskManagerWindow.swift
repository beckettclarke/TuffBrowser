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
            contentRect: NSRect(x: 0, y: 0, width: 760, height: 520),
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
        window.minSize = NSSize(width: 600, height: 380)
        window.delegate = self

        let root = TaskManagerView(model: model)
            .environment(settings)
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
            for tab in browser.allTabs where tab.isAwake {
                guard let webView = tab.webView else { continue }
                let pid = ProcessMemory.webContentPID(of: webView)
                if networkPID == nil { networkPID = ProcessMemory.networkProcessPID(of: webView) }
                if gpuPID == nil { gpuPID = ProcessMemory.gpuProcessPID(of: webView) }

                let host = (webView.url ?? tab.url)?.host(percentEncoded: false)
                    ?? (webView.url ?? tab.url)?.absoluteString ?? ""
                let spaceName = browser.isPrivate ? "Incognito" : browser.space(containing: tab)?.name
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
            guard let pair = liveTabs[tabID] else { return }
            pair.browser.select(pair.tab)
            pair.browser.window?.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
        case .extensionProcess:
            AppDelegate.shared?.showSettings(tab: .extensions)
        default:
            break
        }
    }

    func unloadOrRestart(_ entry: TaskEntry) {
        switch entry.kind {
        case .tab(let tabID, _):
            guard let pair = liveTabs[tabID] else { return }
            pair.tab.sleep()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in self?.refresh() }
        case .extensionProcess(let extID):
            ExtensionManager.shared.reload(id: extID)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.7) { [weak self] in self?.refresh() }
        default:
            break
        }
    }

    func closeTab(_ entry: TaskEntry) {
        guard case .tab(let tabID, _) = entry.kind, let pair = liveTabs[tabID] else { return }
        pair.browser.close(pair.tab)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in self?.refresh() }
    }

    func unloadAllBackgroundTabs() {
        let states = AppDelegate.shared?.allBrowserStates ?? [BrowserState.shared]
        for browser in states {
            for tab in browser.allTabs where tab.isAwake && !browser.isOnScreen(tab) && !tab.isBusy {
                tab.sleep()
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in self?.refresh() }
    }
}

// MARK: - View

private struct TaskManagerView: View {
    @Bindable var model: TaskManagerModel

    private var memoryRatio: Double {
        guard model.systemMemoryBytes > 0 else { return 0 }
        return min(Double(model.totalMemoryBytes) / Double(model.systemMemoryBytes), 1.0)
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider().opacity(0.25)
            columnHeader
            Divider().opacity(0.2)
            rowsList
            Divider().opacity(0.25)
            footer
        }
        .frame(minWidth: 600, minHeight: 380)
    }

    private var header: some View {
        VStack(spacing: 10) {
            HStack(spacing: 12) {
                // Leave room for traffic lights on the left.
                Spacer().frame(width: 68)
                Text("Task Manager")
                    .font(.system(size: 14, weight: .semibold))
                Spacer()
                HStack(spacing: 8) {
                    Text("\(Self.formatBytes(model.totalMemoryBytes)) of \(Self.formatSystemRAM(model.systemMemoryBytes))")
                        .font(.system(size: 12, weight: .medium).monospacedDigit())
                        .foregroundStyle(memoryRatio > 0.65 ? .orange : .secondary)
                    Text("·")
                        .foregroundStyle(.tertiary)
                    Text("\(model.uniqueProcessCount) processes")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.top, 10)
            .padding(.horizontal, 16)

            // Memory bar + category filters + search
            HStack(spacing: 10) {
                HStack(spacing: 4) {
                    ForEach(TaskCategory.allCases) { cat in
                        Button {
                            model.filter = cat
                        } label: {
                            Text(cat.rawValue)
                                .font(.system(size: 11.5, weight: model.filter == cat ? .semibold : .regular))
                                .padding(.horizontal, 9)
                                .padding(.vertical, 4)
                                .background(
                                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                                        .fill(model.filter == cat ? Color.primary.opacity(0.14) : Color.clear)
                                )
                        }
                        .buttonStyle(.plain)
                    }
                }

                Spacer()

                HStack(spacing: 5) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                    TextField("Filter tasks…", text: $model.search)
                        .textFieldStyle(.plain)
                        .font(.system(size: 12))
                        .frame(width: 150)
                    if !model.search.isEmpty {
                        Button {
                            model.search = ""
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(Color.primary.opacity(0.07))
                )
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 10)
        }
    }

    private var columnHeader: some View {
        HStack(spacing: 8) {
            sortButton("Task", column: .name, alignment: .leading)
                .frame(maxWidth: .infinity, alignment: .leading)
            sortButton("Memory", column: .memory, alignment: .trailing)
                .frame(width: 96, alignment: .trailing)
            sortButton("CPU", column: .cpu, alignment: .trailing)
                .frame(width: 66, alignment: .trailing)
            sortButton("PID", column: .pid, alignment: .trailing)
                .frame(width: 62, alignment: .trailing)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 6)
        .background(Color.primary.opacity(0.03))
    }

    private func sortButton(_ title: String, column: TaskSortColumn, alignment: Alignment) -> some View {
        Button {
            model.toggleSort(column)
        } label: {
            HStack(spacing: 3) {
                if alignment == .trailing, model.sortColumn == column {
                    Image(systemName: model.sortAscending ? "chevron.up" : "chevron.down")
                        .font(.system(size: 9, weight: .semibold))
                }
                Text(title)
                    .font(.system(size: 11, weight: .semibold))
                if alignment == .leading, model.sortColumn == column {
                    Image(systemName: model.sortAscending ? "chevron.up" : "chevron.down")
                        .font(.system(size: 9, weight: .semibold))
                }
            }
            .foregroundStyle(model.sortColumn == column ? .primary : .secondary)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private var rowsList: some View {
        ScrollView {
            LazyVStack(spacing: 2) {
                let items = model.filteredEntries
                if items.isEmpty {
                    Text("No matching tasks")
                        .font(.system(size: 13))
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 40)
                } else {
                    ForEach(items) { entry in
                        TaskRowView(
                            entry: entry,
                            selected: model.selectedID == entry.id,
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
    }

    private var footer: some View {
        HStack(spacing: 10) {
            Button {
                model.unloadAllBackgroundTabs()
            } label: {
                Label("Unload Background Tabs", systemImage: "moon.zzz")
                    .font(.system(size: 12, weight: .medium))
            }
            .buttonStyle(.bordered)
            .controlSize(.small)

            Spacer()

            if let entry = model.selectedEntry {
                switch entry.kind {
                case .tab:
                    Button("Switch to Tab") {
                        model.activate(entry)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)

                    Button("Unload Tab") {
                        model.unloadOrRestart(entry)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)

                    Button("Close Tab") {
                        model.closeTab(entry)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                case .extensionProcess:
                    Button("Restart Extension") {
                        model.unloadOrRestart(entry)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                default:
                    EmptyView()
                }
            } else {
                Text("Double-click a tab to jump to it")
                    .font(.system(size: 11.5))
                    .foregroundStyle(.tertiary)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }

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

private struct TaskRowView: View {
    let entry: TaskEntry
    let selected: Bool
    let onSelect: () -> Void
    let onActivate: () -> Void
    let onUnloadOrRestart: () -> Void
    let onClose: () -> Void

    private var memoryColor: Color {
        let mib = entry.memoryBytes / (1024 * 1024)
        if mib >= 1024 { return .red }
        if mib >= 512 { return .orange }
        return .primary
    }

    var body: some View {
        HStack(spacing: 8) {
            Group {
                if let icon = entry.icon {
                    Image(nsImage: icon)
                        .resizable()
                        .interpolation(.high)
                        .scaledToFit()
                } else {
                    Image(systemName: entry.symbol)
                        .font(.system(size: 13))
                        .foregroundStyle(.secondary)
                }
            }
            .frame(width: 18, height: 18)
            .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))

            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 5) {
                    Text(entry.title)
                        .font(.system(size: 12.5, weight: .medium))
                        .lineLimit(1)
                        .truncationMode(.tail)
                    if entry.isSharedProcess {
                        badge("Shared")
                    }
                    if case .tab(_, let isPrivate) = entry.kind, isPrivate {
                        badge("Incognito")
                    }
                }
                if !entry.subtitle.isEmpty {
                    Text(entry.subtitle)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            Text(entry.isSleeping ? "Idle" : TaskManagerView.formatBytes(entry.memoryBytes))
                .font(.system(size: 12, weight: entry.memoryBytes >= 512 * 1024 * 1024 ? .semibold : .regular).monospacedDigit())
                .foregroundStyle(entry.isSleeping ? AnyShapeStyle(.tertiary) : AnyShapeStyle(memoryColor))
                .frame(width: 96, alignment: .trailing)

            Text(entry.isSleeping ? "—" : String(format: "%.1f%%", entry.cpuPercent))
                .font(.system(size: 12).monospacedDigit())
                .foregroundStyle(entry.cpuPercent >= 25 ? .orange : .secondary)
                .frame(width: 66, alignment: .trailing)

            Text(entry.pid.map(String.init) ?? "—")
                .font(.system(size: 11.5).monospacedDigit())
                .foregroundStyle(.secondary)
                .frame(width: 62, alignment: .trailing)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(selected ? Color.accentColor.opacity(0.22) : Color.clear)
        )
        .contentShape(Rectangle())
        .onTapGesture(count: 2) {
            onSelect()
            onActivate()
        }
        .onTapGesture {
            onSelect()
        }
        .contextMenu {
            switch entry.kind {
            case .tab:
                Button("Switch to Tab") { onActivate() }
                Button("Unload to Save Memory") { onUnloadOrRestart() }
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

    private func badge(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 9.5, weight: .medium))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 5)
            .padding(.vertical, 1)
            .background(Capsule().fill(Color.primary.opacity(0.08)))
    }
}
