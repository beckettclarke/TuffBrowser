import Foundation
import Observation

/// The iPhone app's settings, kept in the user defaults as one JSON value. Each is read and set by its name on this
/// (`settings.bangs`); what they are is in `Values`.
@Observable
@dynamicMemberLookup
final class AppSettings {
    static let shared = AppSettings()

    /// A setting the stored value lacks (an older Tuff wrote it) takes its default, here.
    struct Values: Codable, Equatable {
        /// The welcome screen has been through.
        var welcomed = false
        var searchEngine: SearchEngine = .google
        /// A custom engine's search address, `%s` where the query goes.
        var customSearchTemplate = ""
        /// Ask the search engine for suggestions while typing (never for addresses: `SearchSuggestions`).
        var searchSuggestions = true
        /// `!yt cats` searches YouTube (DuckDuckGo's bangs, resolved here, not at DuckDuckGo).
        var bangs = true
        var saveHistory = true
        /// Tabs left unviewed this long go to the archive; 0 for never. Shorter than the desktop's: phones gather
        /// tabs faster.
        var archiveAfterHours = 24
        /// A video playing with sound goes into picture in picture when its tab is left for another.
        var autoPictureInPicture = true
        /// Extensions' side panels go on working once closed (`ExtensionSidePanel`).
        var panelsKeepWorking = true
        /// The first profile, whose cookies and sign-ins are the app's own (`Browser.dataStore`).
        var profileID = UUID()

        var appearance = Appearance.system
        /// `Accent.standard`, `Accent.space` or a colour's hex.
        var accent = Accent.standard
        var barStyle = BarStyle.glass
        var barScrolling = BarScrolling.tuck
        /// The tabs button is on the right and the page menu on the left.
        var barSwapped = false
        /// The user's own buttons, on either side of the bar's +.
        var barLeft: PageAction?
        var barRight: PageAction?
        var swipeAcross = SwipeAcross.tabs
        var swipeUp = SwipeUp.tabs
        /// What holding the bar's own buttons does besides what tapping them does.
        var holdTabs: PageAction?
        var holdPlus: PageAction?
        var holdMenu: PageAction?
        /// Pure black in place of Tuff's near-blacks.
        var trueBlack = false
        /// How much of the space's colour the bars have, of what Tuff gives them itself.
        var tintStrength = 1.0
        /// Of a wide window (an iPad's).
        var tabLayout = TabLayout.sidebar
        var showsSidebar = true
        var sidebarOnRight = false
        /// Under the toolbar, in the horizontal layout.
        var showsBookmarksBar = false
        /// What a page shows before it has drawn anything, and the colour for `LoadingBackdrop.color`.
        var loadingBackdrop = LoadingBackdrop.clear
        var loadingColor = "#1E2124"
        /// What's on the start screen besides Tuff's mark, which is there when there's none of this.
        var startShowsPins = false
        var startShowsClosed = false
        var startShowsDevices = false
        var startBackground = StartBackground.plain
        /// The page menu's.
        var menuTiles = PageAction.standardTiles
        var menuShowsSiteOptions = true
        var menuShowsShortcuts = true
        /// Of sites without one of their own.
        var pageZoom = 1.0
        var haptics = HapticLevel.all

        /// Offer saved passwords in pages, and to save new ones.
        var fillPasswords = true
        /// Ask for Face ID before a saved password is filled in or shown.
        var lockPasswords = true
        /// Offer saved addresses and cards in forms.
        var fillForms = true

        /// How many connections a big download uses at once; 1 leaves it to WebKit.
        var downloadConnections = 8

        /// How to translate from a language that isn't on this device.
        var translationFallback = TranslationFallback.ask

        var blockAds = true
        var blockTrackers = true
        var hideCookieBanners = false
        /// Filter lists for sites in other languages (`ContentBlocker.regionalLists`).
        var regionalLists: [String] = []
        var stripTrackingParameters = true
        /// Try https for every site, falling back to http quietly (`HTTPSUpgrade`).
        var upgradeToHTTPS = true
        /// Try https for every site, and ask before falling back to http.
        var httpsOnly = false
    }

    private(set) var values: Values {
        didSet {
            guard values != oldValue else { return }
            save()
            if self === Self.shared { Self.changed(from: oldValue, to: values) }
        }
    }

    static let archiveChoices = [12, 24, 7 * 24, 30 * 24, 0]

    @ObservationIgnored private let defaults: UserDefaults
    static let defaultsKey = "tuff.settings"

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        values = Self.decode(defaults.data(forKey: Self.defaultsKey))
        // The profile's ID has just been made, the first time.
        save()
    }

    subscript<T>(dynamicMember key: WritableKeyPath<Values, T>) -> T {
        get { values[keyPath: key] }
        set { values[keyPath: key] = newValue }
    }

    private func save() {
        if let data = try? JSONEncoder().encode(values) { defaults.set(data, forKey: Self.defaultsKey) }
    }

    /// The stored settings laid over the defaults, less any that can't be read.
    static func decode(_ data: Data?) -> Values {
        let defaults = Values()
        guard let data, let stored = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let encoded = try? JSONEncoder().encode(defaults),
              let base = (try? JSONSerialization.jsonObject(with: encoded)) as? [String: Any] else { return defaults }
        func values(from object: [String: Any]) -> Values? {
            (try? JSONSerialization.data(withJSONObject: object)).flatMap { try? JSONDecoder().decode(Values.self, from: $0) }
        }
        if let all = values(from: base.merging(stored) { $1 }) { return all }
        var object = base
        for (key, value) in stored {
            let previous = object[key]
            object[key] = value
            if values(from: object) == nil { object[key] = previous }
        }
        return values(from: object) ?? defaults
    }

    /// What has to be told about a change, as nothing on screen looks at it.
    private static func changed(from old: Values, to new: Values) {
        if old.blockAds != new.blockAds || old.blockTrackers != new.blockTrackers
            || old.hideCookieBanners != new.hideCookieBanners || old.regionalLists != new.regionalLists {
            DispatchQueue.main.async { ContentBlocker.shared.settingsChanged() }
        }
        if old.pageZoom != new.pageZoom { DispatchQueue.main.async { Browser.main?.allTabs.forEach { $0.applyZoom() } } }
        if old.panelsKeepWorking != new.panelsKeepWorking { DispatchQueue.main.async { ExtensionSidePanel.shared.settingChanged() } }
    }

    func searchURL(for query: String) -> URL {
        values.searchEngine.searchURL(for: query, customTemplate: values.customSearchTemplate)
    }

    /// What was searched for, when `url` is the results of a search engine: one Tuff knows, or the user's own. Other
    /// sites have a /search page too, but not for the whole web.
    func search(shownBy url: URL) -> String? {
        func site(_ url: URL) -> String {
            let host = url.host()?.lowercased() ?? ""
            return host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
        }
        let host = site(url), engines = SearchEngine.allCases.map { site($0.searchURL(for: "q", customTemplate: values.customSearchTemplate)) }
        // Google has one for each country.
        guard engines.contains(host) || host.hasPrefix("google.") else { return nil }
        return SuggestionList.searchQuery(in: url)
    }
}
