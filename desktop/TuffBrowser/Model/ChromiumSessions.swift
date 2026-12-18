import Foundation

// A Chromium browser's open tabs and tab groups, read from its session file
// (`<profile>/Sessions/Session_<time>`, or `Current Session` / `Last Session` before Chrome 100).
//
// The file is "SNSS" and a version, then a log of commands, each a little-endian UInt16 size (the
// id byte and the contents), a UInt8 id and the contents. Chromium replays the log to restore a
// session, and so does this: tabs join windows, move, navigate, get pinned, grouped or closed.
// Contents are either a C struct (laid out with its padding) or a `base::Pickle` (a UInt32
// payload size, then fields each padded to 4 bytes; strings are an Int32 length and the bytes,
// UTF-16 strings an Int32 count of code units). Reference: Chromium's
// components/sessions/core/session_service_commands.cc and command_storage_backend.cc.

/// A tab group, as a folder to be.
struct ImportedTabGroup {
    var title: String
    /// One of `Folder.colorOptions`' names (Chrome's colours, in the same order).
    var color: String?
    var collapsed: Bool
    var tabs: [ImportedTab]
}

/// Another browser's open tabs: pinned, in groups, and the rest, each in window and tab order.
struct ImportedOpenTabs {
    var pinned: [ImportedTab] = []
    var groups: [ImportedTabGroup] = []
    var tabs: [ImportedTab] = []

    var count: Int { pinned.count + tabs.count + groups.reduce(0) { $0 + $1.tabs.count } }
    var isEmpty: Bool { count == 0 }
}

enum ChromiumSession {
    /// Chromium's tab group colours by number.
    static let colors = ["grey", "blue", "red", "yellow", "green", "pink", "purple", "cyan", "orange"]

    private struct Token: Hashable { var high: UInt64; var low: UInt64 }

    private struct TabState {
        var window: Int32?
        var visualIndex = 0
        var navigations: [Int32: (url: String, title: String)] = [:]
        var selectedNavigation: Int32?
        var pinned = false
        var group: Token?
    }

    private struct WindowState {
        var type: Int32 = 0
        var order: Int
    }

    /// Replays a session file. Nil when it isn't one (or is a version Tuff can't read: Chromium
    /// can encrypt them, though it doesn't by default).
    static func parse(_ data: Data) -> ImportedOpenTabs? {
        let b = [UInt8](data)
        guard b.count >= 8, b[0...3] == [0x53, 0x4E, 0x53, 0x53] else { return nil }
        let version = le32(b, 4) ?? 0
        guard version == 1 || version == 3 else { return nil }

        var tabs: [Int32: TabState] = [:]
        var windows: [Int32: WindowState] = [:]
        var groupInfo: [Token: (title: String, color: Int, collapsed: Bool)] = [:]
        func window(_ id: Int32) {
            if windows[id] == nil { windows[id] = WindowState(order: windows.count) }
        }

        var i = 8
        while i + 3 <= b.count {
            let size = Int(b[i]) | Int(b[i + 1]) << 8
            guard size >= 1, i + 2 + size <= b.count else { break }
            let id = b[i + 2]
            let body = Array(b[(i + 3)..<(i + 2 + size)])
            i += 2 + size
            switch id {
            case 0: // SetTabWindow: window id, tab id
                guard let w = int32(body, 0), let t = int32(body, 4) else { continue }
                tabs[t, default: TabState()].window = w
                window(w)
            case 2: // SetTabIndexInWindow: tab id, index
                guard let t = int32(body, 0), let index = int32(body, 4) else { continue }
                tabs[t, default: TabState()].visualIndex = Int(index)
            case 5: // TabNavigationPathPrunedFromBack: tab id, count kept
                guard let t = int32(body, 0), let keep = int32(body, 4) else { continue }
                if var tab = tabs[t] {
                    tab.navigations = tab.navigations.filter { $0.key < keep }
                    tabs[t] = tab
                }
            case 11: // TabNavigationPathPrunedFromFront: tab id, count removed
                guard let t = int32(body, 0), let count = int32(body, 4), count > 0 else { continue }
                prune(&tabs, t, from: 0, count: count)
            case 24: // TabNavigationPathPruned: tab id, index, count
                guard let t = int32(body, 0), let index = int32(body, 4), let count = int32(body, 8), index >= 0, count > 0 else { continue }
                prune(&tabs, t, from: index, count: count)
            case 6: // UpdateTabNavigation (pickle): tab id, then the entry: index, url, title, …
                var p = Pickle(body)
                guard let t = p.int32(), let index = p.int32(), let url = p.string(), let title = p.string16() else { continue }
                tabs[t, default: TabState()].navigations[index] = (url, title)
            case 7: // SetSelectedNavigationIndex: tab id, index
                guard let t = int32(body, 0), let index = int32(body, 4) else { continue }
                tabs[t, default: TabState()].selectedNavigation = index
            case 9: // SetWindowType: window id, type (0 is a normal window)
                guard let w = int32(body, 0), let type = int32(body, 4) else { continue }
                window(w)
                windows[w]?.type = type
            case 12: // SetPinnedState: tab id, bool
                guard let t = int32(body, 0), body.count >= 5 else { continue }
                tabs[t, default: TabState()].pinned = body[4] != 0
            case 16: // TabClosed: tab id, time
                if let t = int32(body, 0) { tabs[t] = nil }
            case 17: // WindowClosed: window id, time
                if let w = int32(body, 0) {
                    windows[w] = nil
                    tabs = tabs.filter { $0.value.window != w }
                }
            case 25: // SetTabGroup: tab id, padding, token (high, low), has group
                guard let t = int32(body, 0), let high = uint64(body, 8), let low = uint64(body, 16), body.count >= 25 else { continue }
                tabs[t, default: TabState()].group = body[24] != 0 ? Token(high: high, low: low) : nil
            case 27: // SetTabGroupMetadata2 (pickle): token, title, colour, collapsed
                var p = Pickle(body)
                guard let high = p.uint64(), let low = p.uint64(), let title = p.string16() else { continue }
                let color = p.uint32().map(Int.init) ?? 0
                let collapsed = p.bool() ?? false
                groupInfo[Token(high: high, low: low)] = (title, color, collapsed)
            default:
                continue
            }
        }

        // Normal windows in the order they appeared, each one's tabs in their order.
        var result = ImportedOpenTabs()
        var groupIndex: [Token: Int] = [:]
        let normal = windows.filter { $0.value.type == 0 }.sorted { $0.value.order < $1.value.order }
        for (windowID, _) in normal {
            let own = tabs.filter { $0.value.window == windowID }.sorted {
                ($0.value.visualIndex, $0.key) < ($1.value.visualIndex, $1.key)
            }
            for (_, tab) in own {
                guard let entry = current(tab), let url = URL(string: entry.url),
                      let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" || scheme == "file" else { continue }
                let imported = ImportedTab(title: entry.title, url: url)
                if tab.pinned {
                    result.pinned.append(imported)
                } else if let group = tab.group {
                    if let index = groupIndex[group] {
                        result.groups[index].tabs.append(imported)
                    } else {
                        let info = groupInfo[group]
                        groupIndex[group] = result.groups.count
                        result.groups.append(ImportedTabGroup(
                            title: info?.title ?? "", color: info.map { colors.indices.contains($0.color) ? colors[$0.color] : "grey" },
                            collapsed: info?.collapsed ?? false, tabs: [imported]))
                    }
                } else {
                    result.tabs.append(imported)
                }
            }
        }
        return result
    }

    /// The page a tab shows: its selected navigation, or its last one.
    private static func current(_ tab: TabState) -> (url: String, title: String)? {
        if let selected = tab.selectedNavigation, let entry = tab.navigations[selected] { return entry }
        return tab.navigations.max { $0.key < $1.key }?.value
    }

    /// Removes navigations [index, index + count) and moves later ones down, as Chromium does.
    private static func prune(_ tabs: inout [Int32: TabState], _ t: Int32, from index: Int32, count: Int32) {
        guard var tab = tabs[t] else { return }
        var kept: [Int32: (url: String, title: String)] = [:]
        for (i, entry) in tab.navigations {
            if i < index { kept[i] = entry } else if i >= index + count { kept[i - count] = entry }
        }
        tab.navigations = kept
        if let selected = tab.selectedNavigation {
            if selected >= index + count { tab.selectedNavigation = selected - count }
            else if selected >= index { tab.selectedNavigation = max(0, index - 1) }
        }
        tabs[t] = tab
    }

    private static func le32(_ b: [UInt8], _ o: Int) -> UInt32? {
        o + 4 <= b.count ? UInt32(b[o]) | UInt32(b[o + 1]) << 8 | UInt32(b[o + 2]) << 16 | UInt32(b[o + 3]) << 24 : nil
    }
    private static func int32(_ b: [UInt8], _ o: Int) -> Int32? { le32(b, o).map { Int32(bitPattern: $0) } }
    private static func uint64(_ b: [UInt8], _ o: Int) -> UInt64? {
        guard let lo = le32(b, o), let hi = le32(b, o + 4) else { return nil }
        return UInt64(hi) << 32 | UInt64(lo)
    }

    /// Reads a `base::Pickle`: its payload follows a 4-byte size, every field padded to 4 bytes.
    struct Pickle {
        private let b: [UInt8]
        private var at = 4
        private let end: Int

        init(_ bytes: [UInt8]) {
            b = bytes
            let size = ChromiumSession.le32(bytes, 0).map(Int.init) ?? 0
            end = min(bytes.count, 4 + size)
        }

        private mutating func take(_ n: Int) -> ArraySlice<UInt8>? {
            guard n >= 0, at + n <= end else { return nil }
            defer { at += (n + 3) & ~3 }
            return b[at..<at + n]
        }

        mutating func uint32() -> UInt32? { take(4).map { s in s.reversed().reduce(0) { $0 << 8 | UInt32($1) } } }
        mutating func int32() -> Int32? { uint32().map { Int32(bitPattern: $0) } }
        mutating func uint64() -> UInt64? { take(8).map { s in s.reversed().reduce(0) { $0 << 8 | UInt64($1) } } }
        mutating func bool() -> Bool? { take(1).map { $0.first != 0 } }

        mutating func string() -> String? {
            guard let length = int32(), length >= 0, let bytes = take(Int(length)) else { return nil }
            return String(decoding: bytes, as: UTF8.self)
        }

        mutating func string16() -> String? {
            guard let length = int32(), length >= 0, let bytes = take(Int(length) * 2) else { return nil }
            let units = stride(from: bytes.startIndex, to: bytes.endIndex, by: 2).map { UInt16(bytes[$0]) | UInt16(bytes[$0 + 1]) << 8 }
            return String(decoding: units, as: UTF16.self)
        }
    }

    // MARK: Writing (tests)

    /// Builds a session file from commands, for tests: (id, contents).
    static func file(_ commands: [(UInt8, [UInt8])]) -> Data {
        var out: [UInt8] = Array("SNSS".utf8) + [3, 0, 0, 0]
        for (id, body) in commands {
            let size = body.count + 1
            out += [UInt8(size & 0xFF), UInt8(size >> 8), id] + body
        }
        return Data(out)
    }

    /// A pickle's bytes, for tests.
    struct PickleWriter {
        private(set) var payload: [UInt8] = []
        private mutating func pad() { while payload.count % 4 != 0 { payload.append(0) } }
        mutating func int32(_ v: Int32) { uint32(UInt32(bitPattern: v)) }
        mutating func uint32(_ v: UInt32) { payload += (0..<4).map { UInt8(v >> (8 * $0) & 0xFF) } }
        mutating func uint64(_ v: UInt64) { payload += (0..<8).map { UInt8(v >> (8 * UInt64($0)) & 0xFF) } }
        mutating func bool(_ v: Bool) { payload.append(v ? 1 : 0); pad() }
        mutating func string(_ s: String) { let u = Array(s.utf8); int32(Int32(u.count)); payload += u; pad() }
        mutating func string16(_ s: String) {
            let u = Array(s.utf16)
            int32(Int32(u.count))
            for unit in u { payload += [UInt8(unit & 0xFF), UInt8(unit >> 8)] }
            pad()
        }
        var bytes: [UInt8] { [UInt8(payload.count & 0xFF), UInt8(payload.count >> 8 & 0xFF), UInt8(payload.count >> 16 & 0xFF), UInt8(payload.count >> 24)] + payload }
    }
}

extension BrowserImporter {
    /// The tabs open in a Chromium profile now (its session file is kept up to date while it runs),
    /// or when it was last closed.
    static func chromiumOpenTabs(_ profile: URL) throws -> ImportedOpenTabs {
        let fm = FileManager.default
        var files: [URL] = []
        let sessions = profile.appending(path: "Sessions", directoryHint: .isDirectory)
        do {
            files = try fm.contentsOfDirectory(at: sessions, includingPropertiesForKeys: [.contentModificationDateKey])
                .filter { $0.lastPathComponent.hasPrefix("Session_") }
        } catch {
            if case .noAccess = ImportProblem(error) { throw error }
        }
        files += ["Current Session", "Last Session"].map { profile.appending(path: $0) }.filter { fm.fileExists(atPath: $0.path) }
        guard !files.isEmpty else { throw ImportProblem.missing }
        func modified(_ url: URL) -> Date { (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast }
        // The newest file with tabs in it (one Chrome has only just started can be empty).
        var readAny = false
        for file in files.sorted(by: { modified($0) > modified($1) }) {
            guard let data = try? Data(contentsOf: file), data.count < 200 << 20 else { continue }
            guard let open = ChromiumSession.parse(data) else { continue }
            readAny = true
            if !open.isEmpty { return open }
        }
        if !readAny { throw ImportProblem.unreadable("Tuff can’t read this version of its session file.") }
        return ImportedOpenTabs()
    }
}
