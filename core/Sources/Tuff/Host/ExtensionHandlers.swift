import Foundation

// `chrome.bookmarks` for the browser's extensions, by the Mac's own `ExtensionBookmarks`. What that asks of the Mac app around it is
// here: whose bookmarks an extension sees, and where changes go.

enum ExtensionEventHost {
    /// Set for each call, and to the profile in front between them, whose changes extensions hear of.
    static var bookmarksProfileID: UUID?
}

final class ExtensionEventPush {
    static let shared = ExtensionEventPush()
    /// Whether an extension listens for bookmarks at all. The app knows which.
    var isOn = false
    func isListening(to events: Set<String>) -> Bool { isOn }
    func emit(_ event: String, args: [Any]) { CoreEvents.send("extension.event", ["name": event, "args": args, "profile": ExtensionEventHost.bookmarksProfileID?.uuidString ?? ""]) }
}

extension CoreHandlers {
    static let extensions: [String: CoreServer.Handler] = [
        "extension.watch": { p in
            ExtensionEventHost.bookmarksProfileID = try p.uuid("profile")
            ExtensionEventPush.shared.isOn = p.bool("on")
            _ = ExtensionBookmarks.shared
            return nil
        },
        "extension.bookmarks": { p in
            let front = ExtensionEventHost.bookmarksProfileID
            ExtensionEventHost.bookmarksProfileID = try p.uuid("profile")
            defer { if let front { ExtensionEventHost.bookmarksProfileID = front } }
            let bookmarks = ExtensionBookmarks.shared
            let args = p["args"] as? [Any] ?? []
            func text(_ i: Int) throws -> String {
                guard args.indices.contains(i), let text = args[i] as? String else { throw ExtensionBookmarks.Failure("A bookmark’s id is required.") }
                return text
            }
            func object(_ i: Int) -> [String: Any] { args.indices.contains(i) ? args[i] as? [String: Any] ?? [:] : [:] }
            switch try p.string("call") {
            case "get": return try bookmarks.get(args.first as? [String] ?? [try text(0)])
            case "getChildren": return try bookmarks.getChildren(try text(0))
            case "getRecent": return try bookmarks.getRecent(args.first as? Int ?? 1)
            case "getTree": return try bookmarks.getTree()
            case "getSubTree": return try bookmarks.getSubTree(try text(0))
            case "search": return try bookmarks.search(args.first)
            case "create": return try bookmarks.create(object(0))
            case "update": return try bookmarks.update(try text(0), changes: object(1))
            case "move": return try bookmarks.move(try text(0), destination: object(1))
            case "remove": try bookmarks.remove(try text(0), recursive: false); return nil
            case "removeTree": try bookmarks.remove(try text(0), recursive: true); return nil
            case let other: throw ExtensionBookmarks.Failure("There’s no bookmarks.\(other).")
            }
        },
    ]
}
