#if os(Windows)
import Foundation

/// The torrent client, for the Windows app's downloads page (the Mac's DownloadsPage.swift and TorrentBridge.swift call it directly). The app
/// runs it in a process of its own, `tuff-core --torrents`: started when someone uses torrents, and apart from their passwords.
extension CoreHandlers {
    private static var session: TorrentSession { .shared }

    /// Torrents waiting for the add sheet, oldest first.
    private static var waiting: [(token: String, source: TorrentSource)] = []

    private static func ask<Value>(_ body: (@escaping (Value) -> Void) -> Void) async -> Value {
        await withCheckedContinuation { done in body { done.resume(returning: $0) } }
    }

    private static func folder(_ path: String) -> URL { URL(fileURLWithPath: path, isDirectory: true) }
    private static func check(_ error: String?) throws -> Any? { if let error { throw CoreError(error) }; return true }

    static let torrents: [String: CoreServer.Handler] = [
        /// Where torrents are kept and saved, the settings the app keeps for them, and whether they're on.
        "torrents.start": { p in
            session.onSettingsChanged = { CoreEvents.send("torrents.settings", ["settings": $0]) }
            session.onFinished = { CoreEvents.send("torrents.finished", ["name": $0, "path": $1]) }
            session.configure(directory: Paths.appSupport.appendingPathComponent("Torrents", isDirectory: true), savePath: folder(try p.string("folder")),
                              settings: p["settings"] as? [String: Any] ?? [:], enabled: p.bool("enabled"))
            return true
        },
        "torrents.enable": { p in session.setEnabled(p.bool("on")); return true },
        "torrents.folder": { p in session.setDefaultSavePath(folder(try p.string("path"))); return true },
        /// Before a backup.
        "torrents.save": { _ in session.flushSync(); return true },
        "torrents.woke": { _ in session.networkChanged(); return true },

        /// Everything the page shows, with one torrent's details when it's open there.
        "torrents.state": { p in
            let snap = session.snapshot()
            var out: [String: Any] = ["torrents": snap.torrents, "global": snap.global, "events": snap.events, "pending": sheets(p.text("folder"))]
            let id = p.text("detail")
            if !id.isEmpty, let detail: [String: Any] = await ask({ session.detail(id, files: p["files"] as? String, done: $0) }) { out["detail"] = detail }
            return out
        },
        "torrents.settings": { _ in await ask { session.currentSettings($0) } as [String: Any] },
        "torrents.set": { p in
            session.updateSettings(p["values"] as? [String: Any] ?? [:])
            // The engine only says when web requests should use a proxy, not when they no longer should.
            let settings: [String: Any] = await ask { session.currentSettings($0) }
            let isOn = (settings["proxyType"] as? NSNumber)?.intValue ?? 0 != 0 && settings["proxyTrackers"] as? Bool == true && settings["proxyHost"] as? String != ""
            if !isOn { WebProxy.use(nil) }
            return true
        },

        /// A magnet link, or a .torrent file's or address's contents, waits for the add sheet.
        "torrents.offer": { p in
            let source: TorrentSource
            if let magnet = p["magnet"] as? String {
                source = try .load(magnet: magnet)
            } else if let file = p["file"] as? String {
                source = try .load(torrent: Data(contentsOf: URL(fileURLWithPath: file)))
            } else {
                let url = try p.url("url")
                let result: Result<TorrentSource, Error> = await ask { session.fetchTorrent(url, done: $0) }
                source = try result.get()
            }
            waiting.append((UUID().uuidString, source))
            return source.name
        },
        "torrents.answer": { p in
            guard let at = waiting.firstIndex(where: { $0.token == p.text("token") }) else { throw CoreError("It’s gone") }
            let source = waiting.remove(at: at).source
            guard p.bool("add") else { return true }
            var priorities: [Int]?
            if let info = source.info, let picked = p["files"] as? [NSNumber] {
                let on = Set(picked.map(\.intValue))
                priorities = info.files.indices.map { info.files[$0].isPad ? 0 : (on.contains($0) ? 1 : 0) }
            }
            let path = p["path"] as? String
            let result: Result<String, Error> = await ask {
                session.add(source, savePath: path.flatMap { $0.isEmpty ? nil : folder($0) }, paused: p.bool("paused"), sequential: p.bool("sequential"), priorities: priorities, done: $0)
            }
            let id = try result.get()
            if p.bool("firstLast") { session.perform(.firstLast, on: [id], value: true) }
            return true
        },

        "torrents.act": { p in
            guard let action = TorrentSession.Action(rawValue: p.text("action")) else { throw CoreError("Unknown action") }
            session.perform(action, on: p.strings("ids"), value: p.bool("value"))
            return true
        },
        "torrents.limits": { p in session.setLimits(p.text("id"), download: (p["down"] as? NSNumber)?.intValue, upload: (p["up"] as? NSNumber)?.intValue); return true },
        "torrents.files": { p in
            var changes: [Int: Int] = [:]
            for (key, value) in p["changes"] as? [String: NSNumber] ?? [:] { if let i = Int(key) { changes[i] = value.intValue } }
            session.setFilePriorities(p.text("id"), changes)
            return true
        },
        "torrents.stream": { p in session.stream(p.text("id"), file: p.int("file", or: 0)); return true },
        "torrents.addTrackers": { p in session.addTrackers(p.text("id"), lines(p.text("text"))); return true },
        "torrents.removeTracker": { p in session.removeTracker(p.text("id"), p.text("url")); return true },
        "torrents.addPeer": { p in session.addPeer(p.text("id"), p.text("addr")); return true },
        "torrents.move": { p in
            let path = folder(try p.string("path"))
            return try check(await ask { session.move(p.text("id"), to: path, done: $0) })
        },
        "torrents.rename": { p in try check(await ask { session.rename(p.text("id"), file: (p["file"] as? NSNumber)?.intValue, to: p.text("name"), done: $0) }) },
        /// Where a torrent or one of its files is.
        "torrents.path": { p in
            let url: URL? = await ask { session.contentURL(for: p.text("id"), fileIndex: (p["file"] as? NSNumber)?.intValue, done: $0) }
            return url?.path
        },
        "torrents.export": { p in
            let data: Data? = await ask { done in session.torrentFile(p.text("id")) { data, _ in done(data) } }
            guard let data else { throw CoreError("The torrent’s details haven’t arrived yet") }
            if let path = p["path"] as? String { try data.write(to: URL(fileURLWithPath: path), options: .atomic) }
            return true
        },

        /// Makes a .torrent from a file or folder and saves it at `to`.
        "torrents.create": { p in
            let source = URL(fileURLWithPath: try p.string("path"))
            let to = URL(fileURLWithPath: try p.string("to"))
            var maker = TorrentCreator(path: source)
            maker.format = TorrentCreator.Format(rawValue: p.int("format", or: 3)) ?? .hybrid
            maker.pieceLength = p.int("pieceLength", or: 0)
            maker.isPrivate = p.bool("private")
            maker.comment = p.text("comment")
            maker.source = p.text("source")
            // Blank lines separate tracker tiers.
            maker.trackers = p.text("trackers").replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n\n").map { lines($0).filter(TorrentSource.isTracker) }.filter { !$0.isEmpty }
            maker.webSeeds = lines(p.text("webSeeds")).filter { $0.hasPrefix("http") }
            let ready = maker
            let made: Result<Data, Error> = await ask { done in
                DispatchQueue.global(qos: .userInitiated).async { done(Result { try ready.create(progress: { _ in }, cancelled: { false }) }) }
            }
            let data = try made.get()
            try data.write(to: to, options: .atomic)
            guard p.bool("seed"), let loaded = try? TorrentSource.load(torrent: data) else { return true }
            let added: Result<String, Error> = await ask { session.add(loaded, savePath: source.deletingLastPathComponent(), done: $0) }
            if case .success(let id) = added { session.perform(.seed, on: [id]) }
            return true
        },
    ]

    private static func lines(_ text: String) -> [String] {
        text.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }

    /// The Mac's `TorrentBridge.pendingSheets`.
    private static func sheets(_ path: String) -> [[String: Any]] {
        waiting.map { token, s in
            var d: [String: Any] = ["token": token, "name": s.name, "hash": s.infoHash.tHex, "magnet": s.info == nil, "path": path, "trackers": s.trackers.flatMap { $0 }.count]
            if let info = s.info {
                d["size"] = info.totalLength
                d["version"] = info.hasV1 && info.hasV2 ? "Hybrid" : info.hasV2 ? "v2" : "v1"
                d["private"] = info.isPrivate
                if let comment = info.comment { d["comment"] = comment }
                d["files"] = info.files.enumerated().compactMap { i, f -> [String: Any]? in
                    f.isPad ? nil : ["i": i, "path": f.path.joined(separator: "/"), "size": f.length, "on": s.selectOnly.map { $0.contains(i) } ?? true]
                }
            }
            return d
        }
    }
}
#endif
