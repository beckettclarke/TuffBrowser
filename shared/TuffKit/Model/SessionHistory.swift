import Foundation

/// WebKit back/forward interaction states, one file per open or recently closed tab.
enum SessionHistory {
    private static let folder = Paths.appSupport.appendingPathComponent("SessionHistory", isDirectory: true)

    static func file(for id: UUID) -> URL {
        folder.appendingPathComponent(id.uuidString).appendingPathExtension("bin")
    }

    static func read(_ id: UUID) -> Data? {
        try? Data(contentsOf: file(for: id))
    }

    static func write(_ data: Data, for id: UUID) throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try data.write(to: file(for: id), options: .atomic)
    }

    static func sweep(keeping ids: Set<UUID>) {
        let files = FileManager.default
        guard let names = try? files.contentsOfDirectory(atPath: folder.path) else { return }
        let live = Set(ids.map { $0.uuidString + ".bin" })
        for name in names where name.hasSuffix(".bin") && !live.contains(name) {
            try? files.removeItem(at: folder.appendingPathComponent(name))
        }
    }
}
