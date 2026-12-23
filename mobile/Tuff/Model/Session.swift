import Foundation

/// The open tabs, as saved between launches in `session.json`. Each tab's back / forward list is
/// in a file of its own (`SessionHistory`).
struct SessionFile: Codable, Equatable {
    struct TabRecord: Codable, Equatable {
        var id: UUID
        var url: URL?
        var title: String
        var lastActive: Date
        /// `WebTab.topColor` as "RRGGBB", so the strip under the status bar is right at launch.
        var topColor: String?
        var space: UUID?
        /// The pinned tab or favourite it's the open tab of.
        var saved: UUID?
        /// `WebTab.savedLanding`.
        var landing: URL?
        /// `WebTab.ownProfileID`.
        var profile: UUID?
    }

    var tabs: [TabRecord]
    /// The showing tab, and the space it's in.
    var selected: UUID?
    var space: UUID?
    /// The tab each other space was left on.
    var selections: [UUID: UUID]?
    var splits: [TabSplit]?
    /// Saved by a phone that keeps its own tabs out of the spaces (`Browser.hasOwnTabs`).
    var hasOwnTabs: Bool?

    static let url = Paths.appSupport.appendingPathComponent("session.json")

    static func load(from file: URL = url) -> SessionFile? {
        DataFile.load(SessionFile.self, from: file).value
    }

    func save(to file: URL = url) {
        guard let data = try? JSONEncoder().encode(self) else { return }
        DataFile.write(data, to: file, item: .tabs)
    }
}
