import Foundation

// Importing from other browsers. The core reads their files and keeps what it has the stores for (history, bookmarks,
// passwords, addresses and cards); tabs, spaces and cookies go back to the app, which has those.

extension CoreHandlers {
    static let imports: [String: CoreServer.Handler] = [
        "import.sources": { _ in
            await Task.detached {
                BrowserImporter.detect().map { source in
                    ["id": source.id, "name": source.name, "family": source.familyID,
                     "kinds": source.kinds.map { ["id": $0.rawValue, "title": $0.title(for: source)] },
                     "profiles": BrowserImporter.profiles(for: source).map { ["id": $0.id, "name": $0.name] }] as [String: Any]
                }
            }.value
        },
        "import.run": { p in
            let id = try p.string("source"), folder = try p.string("from")
            let kinds = Set(p.strings("kinds").compactMap(ImportKind.init(rawValue:))), password = p["primaryPassword"] as? String
            let profile = try p.uuid("profile")
            guard let source = BrowserImporter.known.first(where: { $0.id == id }) else { throw CoreError("Tuff doesn’t know “\(id)”") }
            let bundle = await Task.detached(priority: .userInitiated) { () -> ImportBundle? in
                guard let from = BrowserImporter.profiles(for: source).first(where: { $0.id == folder }) else { return nil }
                return BrowserImporter.read(source, profile: from, kinds: kinds, primaryPassword: password)
            }.value
            guard let bundle else { throw CoreError("That profile of \(source.name) isn’t there any more") }
            return keep(bundle, of: source, for: profile)
        },
        "import.file": { p in
            let file = URL(fileURLWithPath: try p.string("path")), profile = try p.uuid("profile")
            let read = await Task.detached(priority: .userInitiated) { () -> Result<ImportBundle, ImportProblem> in
                do { return .success(try BrowserImporter.readExport(file)) } catch { return .failure(ImportProblem(error)) }
            }.value
            switch read {
            case .success(let bundle): return keep(bundle, of: nil, for: profile)
            case .failure(.unreadable(let why)): throw CoreError(why)
            case .failure: throw CoreError("Couldn’t read “\(file.lastPathComponent)”")
            }
        },
        // The app counts what it adds itself, and asks for the sentence that tells the user.
        "import.summary": { p in
            var s = ImportSummary()
            s.pages = p.int("pages", or: 0); s.bookmarks = p.int("bookmarks", or: 0); s.passwords = p.int("passwords", or: 0)
            s.cookies = p.int("cookies", or: 0); s.addresses = p.int("addresses", or: 0); s.cards = p.int("cards", or: 0)
            s.openTabs = p.int("openTabs", or: 0); s.tabGroups = p.int("tabGroups", or: 0); s.spaces = p.int("spaces", or: 0)
            s.pinnedTabs = p.int("pinnedTabs", or: 0); s.favorites = p.int("favorites", or: 0)
            return ["text": s.text, "isEmpty": s.isEmpty]
        },
    ]

    private static func keep(_ bundle: ImportBundle, of source: BrowserSource?, for profile: UUID) -> [String: Any] {
        var counts: [String: Int] = [:]
        if let history = bundle.history, !history.isEmpty { counts["pages"] = HistoryStore.shared.merge(history, profileID: profile) }
        if let logins = bundle.logins, !logins.isEmpty { counts["passwords"] = PasswordStore.shared.importLogins(logins) }
        if let autofill = bundle.autofill {
            counts["addresses"] = AutofillStore.shared.importAddresses(autofill.addresses, profile: profile)
            counts["cards"] = AutofillStore.shared.importCards(autofill.cards, profile: profile)
        }
        if let bookmarks = bundle.bookmarks, bookmarks.count > 0 {
            let store = BookmarkStore.shared
            let merged = BrowserImporter.merge(bookmarks, into: store.items(for: profile))
            if merged.added > 0 { store.replaceAll(merged.list, profile: profile) }
            counts["bookmarks"] = merged.added
        }
        var answer: [String: Any] = ["counts": counts]
        if let cookies = bundle.cookies {
            answer["cookies"] = cookies.map { c in
                ["name": c.name, "value": c.value, "domain": c.domain, "path": c.path.isEmpty ? "/" : c.path, "expires": json(c.expires?.timeIntervalSince1970),
                 "secure": c.isSecure, "httpOnly": c.isHTTPOnly,
                 "sameSite": c.sameSite == .sameSiteStrict ? "strict" : c.sameSite == .sameSiteLax ? "lax" : ""] as [String: Any]
            }
        }
        if let open = bundle.openTabs {
            answer["open"] = ["pinned": open.pinned.map(tab), "tabs": open.tabs.map(tab), "groups": open.groups.map {
                ["name": $0.title, "color": json($0.color), "isOpen": !$0.collapsed, "tabs": $0.tabs.map(tab)] as [String: Any]
            }]
        }
        if let layout = bundle.layout {
            answer["layout"] = ["favorites": layout.favorites.map(tab), "spaces": layout.spaces.map {
                ["name": $0.name, "color": json($0.colorHex), "pinned": $0.pinned.map(pinned)] as [String: Any]
            }]
        }
        if case .locked? = bundle.problems[.passwords] { answer["locked"] = true }
        answer["problems"] = ImportKind.allCases.compactMap { kind -> String? in
            guard let problem = bundle.problems[kind], let source else { return nil }
            let title = kind.title(for: source)
            return switch problem {
            case .missing: "\(title): \(source.name) hasn’t saved any yet in this profile."
            case .unreadable(let why): "\(title): \(why)"
            // Windows lets only one program at a time open some of a running browser's files.
            case .noAccess: "\(title): \(source.name) has them open. Close it completely, then import them again."
            case .locked: nil
            case .keychainDenied: "\(title): Windows wouldn’t open \(source.name)’s key."
            }
        }
        return answer
    }

    private static func tab(_ t: ImportedTab) -> [String: Any] { ["title": t.title, "url": t.url.absoluteString] }

    private static func pinned(_ item: ImportedPinned) -> [String: Any] {
        switch item {
        case .tab(let t): tab(t)
        case .folder(let f): ["name": f.name, "items": f.items.map(pinned)]
        }
    }
}
