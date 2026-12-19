import AppKit
import UniformTypeIdentifiers

/// Bookmarks as an HTML file in the Netscape bookmark format, which every browser reads and
/// writes: `<DT><H3>` folders over `<DL>` lists, `<DT><A HREF ADD_DATE>` pages, `<HR>` separators,
/// and the bookmarks bar marked `PERSONAL_TOOLBAR_FOLDER="true"`.
enum BookmarksHTML {
    /// What a file held: its top-level items, with the bar's folder among them.
    struct Parsed {
        /// The file's `<H1>` ("Bookmarks", or Firefox's "Bookmarks Menu").
        var heading = ""
        var items: [Bookmark] = []
        /// The folder marked as the bookmarks bar, if any.
        var barID: UUID?
        var pageCount = 0
    }

    /// What importing a file into a profile's bookmarks would make.
    struct Plan {
        var list: [Bookmark]
        /// Pages added.
        var added: Int
        /// Pages in the file the profile already had (or that the file has twice).
        var skipped: Int
        /// The folder the pages go in, or nil when they become the profile's bookmarks as they are.
        var folder: String?
    }

    /// The name Chrome and Edge give the bar's folder in an export.
    static let barTitle = "Bookmarks bar"
    /// A top-level folder by one of these names is the bar when none is marked as it.
    static let barNames: Set<String> = [
        "favorites", "favourites", "favorites bar", "favourites bar", "bookmarks bar", "bookmarks toolbar",
    ]

    // MARK: Writing

    /// The file for a profile's bookmarks: Tuff's bar (everything, folders and all) as the bar's folder.
    static func export(_ list: [Bookmark], now: Date = Date()) -> String {
        var out = """
        <!DOCTYPE NETSCAPE-Bookmark-file-1>
        <!-- This is an automatically generated file.
             It will be read and overwritten.
             DO NOT EDIT! -->
        <META HTTP-EQUIV="Content-Type" CONTENT="text/html; charset=UTF-8">
        <TITLE>Bookmarks</TITLE>
        <H1>Bookmarks</H1>
        <DL><p>

        """
        let stamp = seconds(now)
        out += "    <DT><H3 ADD_DATE=\"\(stamp)\" LAST_MODIFIED=\"\(stamp)\" PERSONAL_TOOLBAR_FOLDER=\"true\">\(barTitle)</H3>\n"
        out += "    <DL><p>\n"
        write(list, depth: 2, into: &out)
        out += "    </DL><p>\n"
        out += "</DL><p>\n"
        return out
    }

    private static func write(_ items: [Bookmark], depth: Int, into out: inout String) {
        let pad = String(repeating: "    ", count: depth)
        for item in items {
            if item.isSeparator {
                out += "\(pad)<HR>\n"
            } else if item.isFolder {
                var attrs = ""
                if let added = item.dateAdded { attrs += " ADD_DATE=\"\(seconds(added))\"" }
                if let changed = item.dateGroupModified { attrs += " LAST_MODIFIED=\"\(seconds(changed))\"" }
                out += "\(pad)<DT><H3\(attrs)>\(escape(item.title))</H3>\n"
                out += "\(pad)<DL><p>\n"
                write(item.children, depth: depth + 1, into: &out)
                out += "\(pad)</DL><p>\n"
            } else if let url = item.url {
                let date = item.dateAdded.map { " ADD_DATE=\"\(seconds($0))\"" } ?? ""
                out += "\(pad)<DT><A HREF=\"\(escape(url.absoluteString, quotes: true))\"\(date)>\(escape(item.title))</A>\n"
            }
        }
    }

    private static func seconds(_ date: Date) -> Int64 { Int64(date.timeIntervalSince1970.rounded(.down)) }

    private static func escape(_ text: String, quotes: Bool = false) -> String {
        var out = ""
        out.reserveCapacity(text.utf8.count)
        for ch in text.unicodeScalars {
            switch ch {
            case "&": out += "&amp;"
            case "<": out += "&lt;"
            case ">": out += "&gt;"
            case "\"" where quotes: out += "&quot;"
            default: out.unicodeScalars.append(ch)
            }
        }
        return out
    }

    // MARK: Reading

    /// Reads a bookmarks file from Chrome, Firefox, Safari, Edge or the like. Forgiving, as the
    /// browsers are: close tags may be missing, a folder may have no list. Icons are skipped.
    /// Nil when the file holds no bookmarks or folders at all.
    static func parse(_ data: Data) -> Parsed? {
        let bytes = [UInt8](data)
        // Tags are ASCII; text is UTF-8, or Windows Latin-1 in old files that aren't.
        let utf8 = String(data: data, encoding: .utf8) != nil
        var parser = Parser(bytes: bytes, utf8: utf8)
        return parser.run()
    }

    private final class Node {
        var bookmark: Bookmark
        var children: [Node] = []
        init(_ bookmark: Bookmark) { self.bookmark = bookmark }

        func build() -> Bookmark {
            var b = bookmark
            b.children = children.map { $0.build() }
            return b
        }
    }

    private struct Parser {
        let bytes: [UInt8]
        let utf8: Bool
        var i = 0

        init(bytes: [UInt8], utf8: Bool) {
            self.bytes = bytes
            self.utf8 = utf8
        }

        mutating func run() -> Parsed? {
            let root = Node(Bookmark(title: "", url: nil))
            var stack: [Node] = []
            var pending: Node?
            var result = Parsed()
            var barNode: Node?
            var sawAnything = false
            func current() -> Node { stack.last ?? root }

            while i < bytes.count {
                guard bytes[i] == UInt8(ascii: "<") else { i += 1; continue }
                if i + 1 < bytes.count, bytes[i + 1] == UInt8(ascii: "!") {
                    skipDeclaration()
                    continue
                }
                guard let tag = readTag() else { i += 1; continue }
                switch tag.name {
                case "dt":
                    // A new entry: a folder named before it had no list of its own.
                    pending = nil
                case "hr":
                    pending = nil
                    current().children.append(Node(Bookmark(title: "", url: nil, separator: true)))
                case "h3":
                    let title = readText(until: "h3")
                    var folder = Bookmark(title: title, url: nil)
                    folder.dateAdded = date(tag.attrs["add_date"])
                    folder.dateGroupModified = date(tag.attrs["last_modified"])
                    let node = Node(folder)
                    current().children.append(node)
                    pending = node
                    sawAnything = true
                    if barNode == nil, tag.attrs["personal_toolbar_folder"]?.lowercased() == "true" { barNode = node }
                case "a":
                    pending = nil
                    sawAnything = true
                    let title = readText(until: "a")
                    guard let href = tag.attrs["href"], let url = BookmarksHTML.url(from: href) else { break }
                    var page = Bookmark(title: title, url: url)
                    page.dateAdded = date(tag.attrs["add_date"])
                    current().children.append(Node(page))
                    result.pageCount += 1
                case "dl":
                    // A list belongs to the folder just named; one with no folder (the file's
                    // outer list, or a stray one) keeps adding to where it is.
                    stack.append(pending ?? current())
                    pending = nil
                case "/dl":
                    pending = nil
                    if !stack.isEmpty { stack.removeLast() }
                case "h1":
                    result.heading = readText(until: "h1")
                case "dd":
                    // A description: not kept.
                    _ = readText(until: "dd")
                default:
                    break
                }
            }
            guard sawAnything else { return nil }
            result.items = root.children.map { $0.build() }
            // Safari marks no folder: its bar is the top-level Favourites.
            result.barID = barNode?.bookmark.id ?? result.items.first(where: {
                $0.isFolder && BookmarksHTML.barNames.contains($0.title.trimmed.lowercased())
            })?.id
            return result
        }

        /// `<!DOCTYPE …>` or `<!-- … -->`.
        mutating func skipDeclaration() {
            if i + 3 < bytes.count, bytes[i + 2] == UInt8(ascii: "-"), bytes[i + 3] == UInt8(ascii: "-") {
                var j = i + 4
                while j + 2 < bytes.count {
                    if bytes[j] == UInt8(ascii: "-"), bytes[j + 1] == UInt8(ascii: "-"), bytes[j + 2] == UInt8(ascii: ">") {
                        i = j + 3
                        return
                    }
                    j += 1
                }
                i = bytes.count
                return
            }
            while i < bytes.count, bytes[i] != UInt8(ascii: ">") { i += 1 }
            i += 1
        }

        struct Tag {
            var name: String
            var attrs: [String: String]
        }

        /// The tag at `i` (which is `<`), leaving `i` after its `>`. Only the attributes a
        /// bookmark uses are kept: an icon can be tens of kilobytes.
        mutating func readTag() -> Tag? {
            var j = i + 1
            var name = ""
            if j < bytes.count, bytes[j] == UInt8(ascii: "/") { name = "/"; j += 1 }
            let nameStart = j
            while j < bytes.count, isNameByte(bytes[j]) { j += 1 }
            guard j > nameStart else { return nil }
            name += lowercased(nameStart, j)
            var attrs: [String: String] = [:]
            while j < bytes.count {
                let b = bytes[j]
                if b == UInt8(ascii: ">") { j += 1; break }
                if !isNameByte(b) { j += 1; continue }
                let attrStart = j
                while j < bytes.count, isNameByte(bytes[j]) { j += 1 }
                let attrName = lowercased(attrStart, j)
                while j < bytes.count, isSpace(bytes[j]) { j += 1 }
                guard j < bytes.count, bytes[j] == UInt8(ascii: "=") else { continue }
                j += 1
                while j < bytes.count, isSpace(bytes[j]) { j += 1 }
                guard j < bytes.count else { break }
                let valueStart: Int
                let valueEnd: Int
                if bytes[j] == UInt8(ascii: "\"") || bytes[j] == UInt8(ascii: "'") {
                    let quote = bytes[j]
                    valueStart = j + 1
                    j = valueStart
                    while j < bytes.count, bytes[j] != quote { j += 1 }
                    valueEnd = j
                    j += 1
                } else {
                    valueStart = j
                    while j < bytes.count, !isSpace(bytes[j]), bytes[j] != UInt8(ascii: ">") { j += 1 }
                    valueEnd = j
                }
                switch attrName {
                case "href", "add_date", "last_modified", "personal_toolbar_folder":
                    attrs[attrName] = decodeEntities(string(valueStart, min(valueEnd, bytes.count)))
                default:
                    break
                }
            }
            i = j
            return Tag(name: name, attrs: attrs)
        }

        /// The text up to the next tag, entities decoded and spaces collapsed; skips the close
        /// tag `</name>` when it comes next (it may be missing).
        mutating func readText(until name: String) -> String {
            let start = i
            while i < bytes.count, bytes[i] != UInt8(ascii: "<") { i += 1 }
            let text = decodeEntities(string(start, i))
                .split(whereSeparator: { $0.isWhitespace })
                .joined(separator: " ")
            let close = Array("</\(name)".utf8)
            if i + close.count <= bytes.count, zip(close, bytes[i..<(i + close.count)]).allSatisfy({ $0 == ($1 | (($1 >= 65 && $1 <= 90) ? 0x20 : 0)) }) {
                var j = i + close.count
                while j < bytes.count, bytes[j] != UInt8(ascii: ">") { j += 1 }
                i = j + 1
            }
            return text
        }

        func string(_ start: Int, _ end: Int) -> String {
            guard start < end else { return "" }
            let slice = bytes[start..<end]
            if utf8 { return String(decoding: slice, as: UTF8.self) }
            return String(data: Data(slice), encoding: .windowsCP1252) ?? String(decoding: slice, as: UTF8.self)
        }

        func lowercased(_ start: Int, _ end: Int) -> String {
            String(decoding: bytes[start..<end].map { $0 >= 65 && $0 <= 90 ? $0 + 32 : $0 }, as: UTF8.self)
        }

        func isNameByte(_ b: UInt8) -> Bool {
            (b >= 97 && b <= 122) || (b >= 65 && b <= 90) || (b >= 48 && b <= 57) || b == UInt8(ascii: "_") || b == UInt8(ascii: "-")
        }

        func isSpace(_ b: UInt8) -> Bool { b == 32 || b == 9 || b == 10 || b == 13 || b == 12 }

        /// ADD_DATE is seconds since 1970; some tools write milliseconds or microseconds.
        func date(_ text: String?) -> Date? {
            guard let text, var value = Double(text.trimmingCharacters(in: .whitespaces)), value > 0 else { return nil }
            if value > 1e14 { value /= 1e6 } else if value > 1e11 { value /= 1e3 }
            return Date(timeIntervalSince1970: value)
        }
    }

    /// `&amp;`, `&lt;`, `&#39;`, `&#x2014;` and the other entities bookmark files use.
    static func decodeEntities(_ text: String) -> String {
        guard text.contains("&") else { return text }
        let named: [String: String] = [
            "amp": "&", "lt": "<", "gt": ">", "quot": "\"", "apos": "'", "nbsp": "\u{00A0}",
            "ndash": "–", "mdash": "—", "hellip": "…", "laquo": "«", "raquo": "»", "copy": "©",
            "reg": "®", "trade": "™", "lsquo": "‘", "rsquo": "’", "ldquo": "“", "rdquo": "”", "middot": "·",
        ]
        var out = ""
        var rest = Substring(text)
        while let amp = rest.firstIndex(of: "&") {
            out += rest[..<amp]
            let after = rest[rest.index(after: amp)...]
            guard let semi = after.prefix(12).firstIndex(of: ";") else {
                out += "&"
                rest = after
                continue
            }
            let name = after[..<semi]
            var replacement: String?
            if name.hasPrefix("#x") || name.hasPrefix("#X") {
                replacement = UInt32(name.dropFirst(2), radix: 16).flatMap(Unicode.Scalar.init).map { String(Character($0)) }
            } else if name.hasPrefix("#") {
                replacement = UInt32(name.dropFirst()).flatMap(Unicode.Scalar.init).map { String(Character($0)) }
            } else {
                replacement = named[name.lowercased()]
            }
            if let replacement {
                out += replacement
                rest = after[after.index(after: semi)...]
            } else {
                out += "&"
                rest = after
            }
        }
        out += rest
        return out
    }

    /// Schemes that name a browser's own pages or queries, not something Tuff can open.
    private static let foreignSchemes: Set<String> = [
        "place", "chrome", "edge", "brave", "vivaldi", "opera", "arc", "about", "resource", "moz-icon",
    ]

    /// The address a bookmark keeps. `javascript:` bookmarklets stay as they are; other schemes
    /// with an address are kept (as sync keeps them), except browsers' own pages and extensions'.
    static func url(from href: String) -> URL? {
        let text = href.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, let url = URL(string: text), let scheme = url.scheme?.lowercased() else { return nil }
        guard !foreignSchemes.contains(scheme), Bookmark.canSave(url) else { return nil }
        return url
    }

    // MARK: Importing

    /// Where a file's bookmarks would go in `existing`. A profile with no bookmarks takes them as
    /// they are: the file's bar on Tuff's bar, its other folders after. Otherwise they go in one
    /// new folder, `folderName`. A page the profile already has, or that the file repeats, isn't
    /// added, and a folder with nothing new isn't made, so importing the same file twice adds nothing.
    static func plan(_ parsed: Parsed, into existing: [Bookmark], folderName: String, now: Date = Date()) -> Plan {
        var seen = Set<String>()
        func collect(_ items: [Bookmark]) {
            for item in items {
                if let url = item.url { seen.insert(Bookmark.matchKey(url)) }
                collect(item.children)
            }
        }
        collect(existing)

        let incoming: [Bookmark]
        var folder: String?
        if existing.isEmpty {
            if let barID = parsed.barID, let bar = parsed.items.first(where: { $0.id == barID }) {
                var rest = parsed.items.filter { $0.id != barID }
                let loose = rest.filter { !$0.isFolder }
                rest.removeAll { !$0.isFolder }
                if !loose.contains(where: { !$0.isSeparator }) {
                    incoming = bar.children + rest
                } else {
                    let heading = parsed.heading.trimmed
                    let name = heading.isEmpty || heading.caseInsensitiveCompare("Bookmarks") == .orderedSame ? "Other Bookmarks" : heading
                    incoming = bar.children + [Bookmark(title: name, url: nil, children: loose, dateAdded: now, dateGroupModified: now)] + rest
                }
            } else {
                incoming = parsed.items
            }
        } else {
            folder = folderName
            incoming = [Bookmark(title: folderName, url: nil, children: parsed.items, dateAdded: now, dateGroupModified: now)]
        }

        var skipped = 0
        /// Adds `items` to `target`; `fresh` when `target` was made by this import (only then do
        /// separators and empty folders come along).
        func add(_ items: [Bookmark], into target: inout [Bookmark], fresh: Bool) -> Int {
            var added = 0
            for item in items {
                if item.isSeparator {
                    if fresh { target.append(Bookmark(title: "", url: nil, dateAdded: item.dateAdded, separator: true)) }
                    continue
                }
                if let url = item.url {
                    guard seen.insert(Bookmark.matchKey(url)).inserted else {
                        skipped += 1
                        continue
                    }
                    target.append(Bookmark(title: item.title, url: url, dateAdded: item.dateAdded ?? now))
                    added += 1
                    continue
                }
                let name = item.title.trimmed
                if let index = target.firstIndex(where: { $0.isFolder && $0.title.trimmed.caseInsensitiveCompare(name) == .orderedSame }) {
                    let count = add(item.children, into: &target[index].children, fresh: false)
                    if count > 0 { target[index].dateGroupModified = now }
                    added += count
                } else {
                    var made = Bookmark(title: item.title, url: nil, dateAdded: item.dateAdded ?? now, dateGroupModified: item.dateGroupModified ?? now)
                    let count = add(item.children, into: &made.children, fresh: true)
                    // An empty folder in the file comes along to a profile that had nothing.
                    if count > 0 || (fresh && existing.isEmpty && item.children.isEmpty) {
                        target.append(made)
                        added += count
                    }
                }
            }
            return added
        }
        var list = existing
        let added = add(incoming, into: &list, fresh: existing.isEmpty)
        return Plan(list: list, added: added, skipped: skipped, folder: folder)
    }
}

// MARK: - Window actions

extension BrowserState {
    /// Bookmarks → Import Bookmarks… and Settings › Import: reads an HTML file off the main
    /// thread, says on a card where its bookmarks will go and how many, then adds them. Returns
    /// what happened, or nil when nothing was chosen or the card was cancelled.
    @MainActor
    func importBookmarksFile(host: Prompt.Host = .browser, profileID explicitProfileID: UUID? = nil, file chosen: URL? = nil) async -> String? {
        guard let profileID = explicitProfileID ?? bookmarksProfileID else { return nil }
        let owner = isPrivate ? BrowserState.shared : self
        let profileName = owner.profiles.first { $0.id == profileID }?.name ?? owner.currentProfile.name
        let file: URL
        if let chosen {
            file = chosen
        } else {
            let panel = NSOpenPanel()
            panel.allowedContentTypes = [.html]
            panel.allowsMultipleSelection = false
            panel.message = "Choose a bookmarks file exported from another browser."
            guard panel.runModal() == .OK, let url = panel.url else { return nil }
            file = url
        }

        let store = BookmarkStore.shared
        let snapshot = store.items(for: profileID)
        let folderName = "Imported " + Date().formatted(date: .abbreviated, time: .omitted)
        let work = Task.detached(priority: .userInitiated) { () -> (BookmarksHTML.Parsed, BookmarksHTML.Plan)? in
            guard let data = try? Data(contentsOf: file), let parsed = BookmarksHTML.parse(data) else { return nil }
            return (parsed, BookmarksHTML.plan(parsed, into: snapshot, folderName: folderName))
        }
        let fileName = file.lastPathComponent
        guard let read = await work.value, read.0.pageCount > 0 else {
            var notice = Prompt(
                host: host, symbol: "book.closed", title: "No bookmarks found",
                message: "“\(fileName)” has no bookmarks Tuff can read. Export them from your other browser as an HTML file.",
                confirmTitle: "OK"
            )
            notice.cancelTitle = nil
            notice.browser = self
            _ = await PromptPresenter.present(notice)
            return nil
        }
        let parsed = read.0
        var plan = read.1
        let total = parsed.pageCount
        if plan.added == 0 {
            var notice = Prompt(
                host: host, symbol: "bookmark.fill", symbolColor: .systemBlue, title: "Nothing new to import",
                message: "\(total == 1 ? "The bookmark" : "All \(total.formatted()) bookmarks") in “\(fileName)” \(total == 1 ? "is" : "are") already in “\(profileName)”.",
                confirmTitle: "OK"
            )
            notice.cancelTitle = nil
            notice.browser = self
            _ = await PromptPresenter.present(notice)
            return "No new bookmarks in \(fileName)."
        }
        var message: String
        if let folder = plan.folder {
            message = "They go in a new folder, “\(folder)”, after your other bookmarks in “\(profileName)”, keeping their folders."
        } else {
            message = "“\(profileName)” has no bookmarks yet, so they come in as they are: folders and all, the file’s bookmarks bar on Tuff’s."
        }
        if plan.skipped > 0 {
            message += " \(plan.skipped.formatted()) \(plan.skipped == 1 ? "is" : "are") already bookmarked and won’t be added again."
        }
        var prompt = Prompt(
            host: host, symbol: "bookmark.fill", symbolColor: .systemBlue,
            title: "Import \(plan.added.formatted()) \(plan.added == 1 ? "bookmark" : "bookmarks")?",
            message: message,
            confirmTitle: "Import"
        )
        prompt.subtitle = fileName
        prompt.browser = self
        guard await PromptPresenter.present(prompt) else { return nil }
        guard owner.profiles.contains(where: { $0.id == profileID }) else { return BrowserImporter.destinationGone }
        // Bookmarks changed while the card was up: work it out again on what's there now.
        let now = store.items(for: profileID)
        if now != snapshot { plan = BookmarksHTML.plan(parsed, into: now, folderName: folderName) }
        guard plan.added > 0 else { return "No new bookmarks in \(fileName)." }
        store.replaceAll(plan.list, profile: profileID)
        return "Imported \(plan.added.formatted()) \(plan.added == 1 ? "bookmark" : "bookmarks") into “\(profileName)”."
    }

    /// Bookmarks → Export Bookmarks… and Settings › Import: saves the profile's bookmarks as an
    /// HTML file other browsers can import. Returns what happened, or nil when cancelled.
    @MainActor
    func exportBookmarksFile(profileID explicitProfileID: UUID? = nil, to chosen: URL? = nil) async -> String? {
        guard let profileID = explicitProfileID ?? bookmarksProfileID else { return nil }
        let list = BookmarkStore.shared.items(for: profileID)
        let file: URL
        if let chosen {
            file = chosen
        } else {
            let panel = NSSavePanel()
            panel.allowedContentTypes = [.html]
            panel.nameFieldStringValue = "Tuff Bookmarks.html"
            panel.message = "Other browsers can import this file."
            guard panel.runModal() == .OK, let url = panel.url else { return nil }
            file = url
        }
        let count = list.reduce(0) { $0 + ($1.isFolder ? $1.pages.count : ($1.url == nil ? 0 : 1)) }
        let written = await Task.detached(priority: .userInitiated) {
            (try? Data(BookmarksHTML.export(list).utf8).write(to: file, options: .atomic)) != nil
        }.value
        guard written else { return "Couldn’t save \(file.lastPathComponent)." }
        return "Exported \(count.formatted()) \(count == 1 ? "bookmark" : "bookmarks") to \(file.lastPathComponent)."
    }
}
