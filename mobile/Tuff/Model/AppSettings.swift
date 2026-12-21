import Foundation
import Observation

/// The iPhone app's settings, kept in the user defaults as one JSON value. A setting the stored
/// value lacks (an older Tuff wrote it) takes its default.
@Observable
final class AppSettings {
    static let shared = AppSettings()

    var searchEngine: SearchEngine = .google { didSet { save() } }
    /// A custom engine's search address, `%s` where the query goes.
    var customSearchTemplate = "" { didSet { save() } }
    /// Ask the search engine for suggestions while typing (never for addresses: `SearchSuggestions`).
    var searchSuggestions = true { didSet { save() } }
    /// `!yt cats` searches YouTube (DuckDuckGo's bangs, resolved here, not at DuckDuckGo).
    var bangs = true { didSet { save() } }
    var saveHistory = true { didSet { save() } }
    /// The profile history and data belong to. One for now; profiles (mobile/PLAN.md step 3) keep
    /// this one as the first.
    private(set) var profileID = UUID()

    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private var loading = false
    static let defaultsKey = "tuff.settings"

    private struct Stored: Codable {
        var searchEngine: SearchEngine?
        var customSearchTemplate: String?
        var searchSuggestions: Bool?
        var bangs: Bool?
        var saveHistory: Bool?
        var profileID: UUID?
    }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        loading = true
        if let data = defaults.data(forKey: Self.defaultsKey),
           let stored = try? JSONDecoder().decode(Stored.self, from: data) {
            searchEngine = stored.searchEngine ?? searchEngine
            customSearchTemplate = stored.customSearchTemplate ?? customSearchTemplate
            searchSuggestions = stored.searchSuggestions ?? searchSuggestions
            bangs = stored.bangs ?? bangs
            saveHistory = stored.saveHistory ?? saveHistory
            profileID = stored.profileID ?? profileID
        }
        loading = false
        save()
    }

    private func save() {
        guard !loading else { return }
        let stored = Stored(searchEngine: searchEngine, customSearchTemplate: customSearchTemplate,
                            searchSuggestions: searchSuggestions, bangs: bangs, saveHistory: saveHistory,
                            profileID: profileID)
        if let data = try? JSONEncoder().encode(stored) { defaults.set(data, forKey: Self.defaultsKey) }
    }

    func searchURL(for query: String) -> URL {
        searchEngine.searchURL(for: query, customTemplate: customSearchTemplate)
    }
}
