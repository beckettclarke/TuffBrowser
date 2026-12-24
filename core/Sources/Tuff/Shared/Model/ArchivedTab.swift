import Foundation

/// A tab that was closed for being left unviewed: kept for 30 days, so nothing that closes is lost.
/// Desktop lists them in History (tuff://history › Archived Tabs) and finds them from the command bar;
/// the iPhone app lists them from its tab view.
struct ArchivedTab: Codable, Identifiable {
    var id: UUID
    var url: URL
    var title: String
    /// The space it was in, so restoring puts it back there.
    var spaceID: UUID
    var archivedAt: Date
    var profileID: UUID?

    static let keptFor: TimeInterval = 30 * 24 * 3600
    /// Plenty for 30 days, and a bound on what the session file carries.
    static let limit = 2000

    /// Drops what is older than 30 days, and the oldest past the limit.
    static func pruned(_ list: [ArchivedTab], now: Date = Date()) -> [ArchivedTab] {
        let cutoff = now.addingTimeInterval(-keptFor)
        return Array(list.filter { $0.archivedAt >= cutoff }.suffix(limit))
    }
}
