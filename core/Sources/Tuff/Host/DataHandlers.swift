import Foundation

// History, bookmarks, passwords, addresses and cards, as the app asks for them.

extension CoreHandlers {
    // MARK: History

    static let history: [String: CoreServer.Handler] = [
        "history.record": { p in
            HistoryStore.shared.record(url: try p.url("url"), title: p.text("title"), profileID: try p.uuid("profile"))
            return nil
        },
        "history.title": { p in
            HistoryStore.shared.updateTitle(url: try p.url("url"), title: p.text("title"), profileID: try p.uuid("profile"))
            return nil
        },
        "history.browse": { p in
            let filter = HistoryStore.Filter(query: p.text("query"), host: p["host"] as? String, start: p.date("start"), end: p.date("end"))
            let page = HistoryStore.shared.browse(filter, offset: p.int("offset", or: 0), limit: p.int("limit", or: 100), profileID: try p.uuid("profile"))
            return ["items": page.items.map(entry), "total": page.total]
        },
        "history.overview": { p in
            var ranges: [String: (start: Date, end: Date)] = [:]
            for range in p.objects("ranges") {
                guard let name = range["name"] as? String, let start = range["start"] as? Double, let end = range["end"] as? Double else { continue }
                ranges[name] = (Date(timeIntervalSince1970: start), Date(timeIntervalSince1970: end))
            }
            let found = HistoryStore.shared.overview(ranges: ranges, siteLimit: p.int("sites", or: 12), profileID: try p.uuid("profile"))
            return ["total": found.total, "counts": found.counts,
                    "sites": found.sites.map { ["host": $0.host, "pages": $0.pages, "visits": $0.visits] as [String: Any] }]
        },
        "history.topSites": { p in HistoryStore.shared.topSites(limit: p.int("limit", or: 12), profileID: try p.uuid("profile")) },
        "history.delete": { p in
            HistoryStore.shared.delete(p.strings("urls").compactMap(URL.init(string:)), profileID: try p.uuid("profile"))
            return nil
        },
        "history.deleteVisit": { p in
            HistoryStore.shared.deleteVisit(url: try p.url("url"), at: p.double("time") ?? 0, profileID: try p.uuid("profile"))
            return nil
        },
        "history.deleteHost": { p in HistoryStore.shared.deleteHost(try p.string("host"), profileID: try p.uuid("profile")) },
        "history.deleteRange": { p in
            // Milliseconds, as Chrome's API has it.
            HistoryStore.shared.deleteRange(startTime: (p.double("start") ?? 0) * 1000, endTime: (p.double("end") ?? Date().timeIntervalSince1970) * 1000,
                                            profileID: p.optionalUUID("profile"))
            return nil
        },
        "history.clear": { p in
            if let profile = p.optionalUUID("profile") { HistoryStore.shared.clear(profileID: profile) } else { HistoryStore.shared.clear(synchronously: p.bool("now")) }
            return nil
        },
    ]

    private static func entry(_ e: HistoryEntry) -> [String: Any] {
        ["url": e.url.absoluteString, "title": e.title, "host": e.url.displayHost, "time": e.lastVisit.timeIntervalSince1970, "visits": e.visits]
    }

    // MARK: Bookmarks

    static let bookmarks: [String: CoreServer.Handler] = [
        "bookmarks.list": { p in BookmarkStore.shared.items(for: try p.uuid("profile")).map(bookmark) },
        "bookmarks.find": { p in BookmarkStore.shared.bookmark(for: try p.url("url"), profile: try p.uuid("profile")).map(bookmark) },
        "bookmarks.search": { p in
            BookmarkStore.shared.search(p.text("query"), limit: p.int("limit", or: 100), profile: try p.uuid("profile")).map(bookmark)
        },
        "bookmarks.add": { p in
            bookmark(BookmarkStore.shared.add(url: try p.url("url"), title: p.text("title"), profile: try p.uuid("profile"),
                                              into: p.optionalUUID("folder"), at: p["index"] == nil ? nil : p.int("index", or: 0)))
        },
        "bookmarks.addFolder": { p in
            bookmark(BookmarkStore.shared.addFolder(named: p.text("name", or: "New Folder"), profile: try p.uuid("profile"),
                                                    into: p.optionalUUID("folder"), at: p["index"] == nil ? nil : p.int("index", or: 0)))
        },
        "bookmarks.update": { p in
            BookmarkStore.shared.update(try p.uuid("id"), title: p.text("title"), url: (p["url"] as? String).flatMap(URL.init(string:)), profile: try p.uuid("profile"))
            return nil
        },
        "bookmarks.remove": { p in BookmarkStore.shared.remove(try p.uuid("id"), profile: try p.uuid("profile")); return nil },
        "bookmarks.move": { p in
            BookmarkStore.shared.move(try p.uuid("id"), into: p.optionalUUID("folder"), at: p["index"] == nil ? nil : p.int("index", or: 0), profile: try p.uuid("profile"))
            return nil
        },
        "bookmarks.setShared": { p in
            BookmarkStore.shared.setShared(p.bool("on"), profiles: p.strings("profiles").compactMap(UUID.init(uuidString:)))
            return nil
        },
        "bookmarks.isShared": { _ in BookmarkStore.shared.isShared },
        "bookmarks.export": { p in
            let list = BookmarkStore.shared.items(for: try p.uuid("profile"))
            let count = list.reduce(0) { $0 + ($1.isFolder ? $1.pages.count : ($1.url == nil ? 0 : 1)) }
            return ["html": BookmarksHTML.export(list), "count": count] as [String: Any]
        },
    ]

    private static func bookmark(_ b: Bookmark) -> [String: Any] {
        var out: [String: Any] = ["id": b.id.uuidString, "title": b.displayTitle]
        if let url = b.url { out["url"] = url.absoluteString }
        if b.isSeparator { out["separator"] = true }
        if b.isFolder { out["children"] = b.children.map(bookmark) }
        return out
    }

    // MARK: Passwords

    /// Passwords themselves only leave the core for a page being filled (`passwords.fill`) or when the app has just had the
    /// user prove who they are (`passwords.reveal`).
    static let passwords: [String: CoreServer.Handler] = [
        "passwords.list": { _ in
            ["logins": PasswordStore.shared.logins.map(login), "never": PasswordStore.shared.never,
             "unavailable": PasswordStore.shared.unavailable] as [String: Any]
        },
        /// What fits a field of a page from `origin`, which the app takes from the browser, never from the page.
        "passwords.matches": { p in
            guard let field = PasswordSuggestions.Field(rawValue: p.text("field")),
                  let found = PasswordForms.matches(for: field, origin: try p.string("origin")) else { return nil }
            return ["exact": found.exact.map(login), "related": found.related.map(login), "strong": json(found.strong)] as [String: Any]
        },
        "passwords.fill": { p in
            guard let login = PasswordStore.shared.login(withID: try p.uuid("id")) else { throw CoreError("That login is gone") }
            // Only for a page of the site it was saved for.
            guard PasswordStore.shared.logins(for: try p.string("origin")).contains(where: { $0.id == login.id }) else {
                throw CoreError("That login is for another site")
            }
            PasswordStore.shared.markUsed(login.id)
            return ["username": login.username, "password": login.password,
                    "code": json(login.totpSecret.flatMap { TOTP.generate(from: $0)?.code })] as [String: Any]
        },
        "passwords.reveal": { p in
            guard let login = PasswordStore.shared.login(withID: try p.uuid("id")) else { throw CoreError("That login is gone") }
            return ["password": login.password, "totp": json(login.totpSecret),
                    "code": json(login.totpSecret.flatMap { TOTP.generate(from: $0)?.code })] as [String: Any]
        },
        /// Whether a sign-in the page just sent is worth offering to save, and as what.
        "passwords.offer": { p in
            let origin = try p.string("origin"), username = p.text("username"), password = try p.string("password")
            guard !password.isEmpty, PasswordStore.shared.canWrite, !PasswordStore.shared.isNever(origin) else { return nil }
            let same = PasswordStore.shared.logins(for: origin).first { $0.username == username }
            if same?.password == password { return nil }
            return ["update": same != nil]
        },
        "passwords.save": { p in
            login(PasswordStore.shared.save(origin: try p.string("origin"), username: p.text("username"), password: try p.string("password"),
                                            totpSecret: p["totp"] as? String))
        },
        "passwords.update": { p in
            PasswordStore.shared.update(try p.uuid("id"), username: p.text("username"), password: try p.string("password"), totpSecret: p["totp"] as? String)
            return nil
        },
        "passwords.remove": { p in PasswordStore.shared.remove(try p.uuid("id")); return nil },
        "passwords.never": { p in PasswordStore.shared.neverSave(try p.string("origin")); return nil },
        "passwords.removeNever": { p in PasswordStore.shared.removeNever(try p.string("origin")); return nil },
        "passwords.strong": { _ in PasswordForms.strongPassword() },
        "passwords.importCSV": { p in PasswordStore.shared.importCSV(try p.string("text")) },
        "passwords.exportCSV": { _ in PasswordStore.shared.exportCSV() },
        "passwords.health": { _ in
            let health = PasswordHealth.analyze(PasswordStore.shared.logins)
            var issues: [String: [String]] = [:]
            for (id, found) in health.issuesByLogin { issues[id.uuidString] = found.map(\.label) }
            return ["issues": issues, "weak": health.weakCount, "reused": health.reusedCount, "insecure": health.insecureCount] as [String: Any]
        },
    ]

    private static func login(_ l: SavedLogin) -> [String: Any] {
        ["id": l.id.uuidString, "origin": l.origin, "host": l.displayName, "username": l.username, "hasCode": l.totpSecret != nil,
         "created": l.created.timeIntervalSince1970, "lastUsed": json(l.lastUsed?.timeIntervalSince1970)]
    }
}
