import AppIntents

// What Tuff can be told to do from Shortcuts, Siri, Spotlight, the Action button, widgets and Control Center. Each opens
// Tuff, which then does it (`Browser.receive`).

struct NewTabIntent: AppIntent {
    static let title: LocalizedStringResource = "New Tab"
    static let description = IntentDescription("Opens Tuff, ready to type a search or an address.")
    static let supportedModes: IntentModes = .foreground

    @MainActor
    func perform() async throws -> some IntentResult {
        Arrivals.send(.newTab)
        return .result()
    }
}

struct NewIncognitoTabIntent: AppIntent {
    static let title: LocalizedStringResource = "New Incognito Tab"
    static let description = IntentDescription("Opens Tuff’s private tabs, ready to type a search or an address.")
    static let supportedModes: IntentModes = .foreground

    @MainActor
    func perform() async throws -> some IntentResult {
        Arrivals.send(.incognito)
        return .result()
    }
}

struct VoiceSearchIntent: AppIntent {
    static let title: LocalizedStringResource = "Search by Voice"
    static let description = IntentDescription("Opens Tuff and listens for what to search for.")
    static let supportedModes: IntentModes = .foreground

    @MainActor
    func perform() async throws -> some IntentResult {
        Arrivals.send(.voice)
        return .result()
    }
}

struct SearchIntent: AppIntent {
    static let title: LocalizedStringResource = "Search in Tuff"
    static let description = IntentDescription("Searches with Tuff’s search engine. Bangs such as “!yt” work too.")
    static let supportedModes: IntentModes = .foreground

    @Parameter(title: "Search", requestValueDialog: "What do you want to search for?")
    var text: String

    static var parameterSummary: some ParameterSummary { Summary("Search for \(\.$text)") }

    @MainActor
    func perform() async throws -> some IntentResult {
        Arrivals.send(.search(text))
        return .result()
    }
}

struct OpenPageIntent: AppIntent {
    static let title: LocalizedStringResource = "Open Page in Tuff"
    static let description = IntentDescription("Opens a web page in a new tab.")
    static let supportedModes: IntentModes = .foreground

    @Parameter(title: "Address")
    var url: URL

    static var parameterSummary: some ParameterSummary { Summary("Open \(\.$url)") }

    @MainActor
    func perform() async throws -> some IntentResult {
        guard let arrival = Arrival(link: url) else { throw Problem.notAPage }
        Arrivals.send(arrival)
        return .result()
    }

    private enum Problem: Error, CustomLocalizedStringResourceConvertible {
        case notAPage
        var localizedStringResource: LocalizedStringResource { "Tuff can only open web pages." }
    }
}
