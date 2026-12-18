import AppKit
import Observation
import SwiftUI

enum BackgroundStyle: String, Codable, CaseIterable, Identifiable {
    case glass, vibrancy, solid, seamless
    var id: String { rawValue }
    var label: String {
        switch self {
        case .glass: "Glass"
        case .vibrancy: "Vibrancy"
        case .solid: "Solid"
        case .seamless: "Seamless"
        }
    }

    /// What the style does, in a sentence (Settings shows it under the choices).
    var summary: String {
        switch self {
        case .glass: "See-through: the desktop shows blurred behind the tint."
        case .vibrancy: "The system’s frosted material, lightly tinted."
        case .solid: "A flat, opaque colour. Nothing shows through."
        case .seamless: "The window takes on the colour of the page’s header, so the tabs and the page run together, as in Safari."
        }
    }

    /// The window is filled with one flat colour (no blur shows through).
    var isOpaqueFill: Bool { self == .solid || self == .seamless }
}

/// Where a window's tabs go.
enum TabLayout: String, Codable, CaseIterable, Identifiable {
    case vertical, horizontal
    var id: String { rawValue }
    var label: String { self == .vertical ? "Vertical" : "Horizontal" }
    var symbol: String { self == .vertical ? "sidebar.left" : "rectangle.topthird.inset.filled" }
}

/// Which edge of the window the vertical sidebar sits on.
enum SidebarSide: String, Codable, CaseIterable, Identifiable {
    case left, right
    var id: String { rawValue }
    var label: String { self == .left ? "Left" : "Right" }
    var symbol: String { self == .left ? "sidebar.left" : "sidebar.right" }
}

/// How folders open in the horizontal tab strip: downwards as a dropdown menu, or sideways
/// inline in the strip like Chrome tab groups.
enum HorizontalFolderStyle: String, Codable, CaseIterable, Identifiable {
    case dropdown, sideways
    var id: String { rawValue }
    var label: String { self == .dropdown ? "Dropdown" : "Sideways" }
    var symbol: String { self == .dropdown ? "chevron.down.square" : "rectangle.leadinghalf.inset.filled" }
}

/// What happens when the horizontal tab strip fills up: keep tabs at a readable width and
/// scroll sideways, or keep shrinking them so all stay visible (like Chrome).
enum HorizontalTabOverflow: String, Codable, CaseIterable, Identifiable {
    case scroll, shrink
    var id: String { rawValue }
    var label: String { self == .scroll ? "Scroll" : "Shrink" }
}

enum AppearanceMode: String, Codable, CaseIterable, Identifiable {
    case auto, light, dark
    var id: String { rawValue }
    var label: String {
        switch self {
        case .auto: "Match Tint"
        case .light: "Light"
        case .dark: "Dark"
        }
    }
}

enum SearchEngine: String, Codable, CaseIterable, Identifiable {
    case google, duckduckgo, bing, brave, ecosia, kagi, startpage, perplexity, custom
    var id: String { rawValue }

    var label: String {
        switch self {
        case .google: "Google"
        case .duckduckgo: "DuckDuckGo"
        case .bing: "Bing"
        case .brave: "Brave Search"
        case .ecosia: "Ecosia"
        case .kagi: "Kagi"
        case .startpage: "Startpage"
        case .perplexity: "Perplexity"
        case .custom: "Custom…"
        }
    }

    /// The engine's logo (Resources/Assets.xcassets); nil for a custom engine.
    var logo: NSImage? { self == .custom ? nil : NSImage(named: "SearchEngine-\(rawValue)") }

    /// The logo is a bare mark rather than an icon with its own background.
    var logoIsBareMark: Bool { self == .google || self == .bing || self == .brave }

    /// A search URL template from the user, with `%s` where the query goes.
    static func isValidTemplate(_ template: String) -> Bool {
        let t = template.trimmed
        guard t.contains("%s"), let url = URL(string: t.replacingOccurrences(of: "%s", with: "q")) else { return false }
        return url.scheme == "https" || url.scheme == "http"
    }

    private static func encode(_ q: String) -> String {
        var allowed = CharacterSet.urlQueryAllowed
        allowed.remove(charactersIn: "&+=?#")
        return q.addingPercentEncoding(withAllowedCharacters: allowed) ?? q
    }

    func searchURL(for query: String) -> URL {
        let q = Self.encode(query)
        let s: String
        switch self {
        case .google: s = "https://www.google.com/search?q=\(q)"
        case .duckduckgo: s = "https://duckduckgo.com/?q=\(q)"
        case .bing: s = "https://www.bing.com/search?q=\(q)"
        case .brave: s = "https://search.brave.com/search?q=\(q)"
        case .ecosia: s = "https://www.ecosia.org/search?q=\(q)"
        case .kagi: s = "https://kagi.com/search?q=\(q)"
        case .startpage: s = "https://www.startpage.com/do/search?q=\(q)"
        case .perplexity: s = "https://www.perplexity.ai/search?q=\(q)"
        case .custom:
            let template = AppSettings.shared.search.customTemplate.trimmed
            guard Self.isValidTemplate(template),
                  let url = URL(string: template.replacingOccurrences(of: "%s", with: q)) else {
                return SearchEngine.google.searchURL(for: query)
            }
            return url
        }
        return URL(string: s)!
    }

    /// OpenSearch-style suggestion endpoint: returns `[query, [suggestions…]]`.
    func suggestURL(for query: String) -> URL? {
        let q = Self.encode(query)
        switch self {
        case .google: return URL(string: "https://suggestqueries.google.com/complete/search?client=firefox&q=\(q)")
        case .duckduckgo: return URL(string: "https://duckduckgo.com/ac/?type=list&q=\(q)")
        case .bing: return URL(string: "https://api.bing.com/osjson.aspx?query=\(q)")
        case .brave: return URL(string: "https://search.brave.com/api/suggest?q=\(q)")
        case .ecosia: return URL(string: "https://ac.ecosia.org/autocomplete?type=list&q=\(q)")
        case .kagi: return URL(string: "https://kagi.com/api/autosuggest?q=\(q)")
        case .startpage: return URL(string: "https://www.startpage.com/suggestions?q=\(q)&format=opensearch")
        case .perplexity, .custom: return nil
        }
    }
}

enum NewTabPosition: String, Codable, CaseIterable, Identifiable {
    case top, bottom
    var id: String { rawValue }
    var label: String { self == .top ? "Top" : "Bottom" }
}

enum AfterCloseSelection: String, Codable, CaseIterable, Identifiable {
    case below, above, recent
    var id: String { rawValue }
    var label: String {
        switch self {
        case .below: "Tab below"
        case .above: "Tab above"
        case .recent: "Last used tab"
        }
    }
}

enum AutoplayPolicy: String, Codable, CaseIterable, Identifiable {
    case allow, muted, never
    var id: String { rawValue }
    var label: String {
        switch self {
        case .allow: "Allow"
        case .muted: "Muted only"
        case .never: "Never"
        }
    }
}

enum UserAgentMode: String, Codable, CaseIterable, Identifiable {
    case safari, chrome, firefox, custom
    var id: String { rawValue }
    var label: String {
        switch self {
        case .safari: "Safari"
        case .chrome: "Chrome"
        case .firefox: "Firefox"
        case .custom: "Custom"
        }
    }
}

/// Behaviour of the app and window.
struct BehaviorSettings: Codable, Equatable {
    var confirmQuit = false
    /// Float the collapsed sidebar over the page when the pointer touches the window's left edge.
    var peekSidebarOnEdge = true
    /// Right-clicking a page shows the standard macOS menu; off (the default), Tuff's own card
    /// (`PageContextMenu`).
    var nativeContextMenu = false
}

struct TabSettings: Codable, Equatable {
    /// Tabs down a sidebar (Arc-style) or across the top of the window, for regular windows.
    var layout: TabLayout = .vertical
    /// The same choice for Incognito windows.
    var incognitoLayout: TabLayout = .vertical
    /// Which edge of the window holds the vertical sidebar.
    var sidebarSide: SidebarSide = .left
    var newTabPosition: NewTabPosition = .top
    var afterClose: AfterCloseSelection = .below
    /// ⌘-click opens links in the foreground (⇧ flips it either way).
    var foregroundLinks = false
    /// Close regular tabs that haven't been looked at for this many hours. 0 = never.
    var closeIdleAfterHours = 0
    var alwaysShowCloseButton = false
    var compactRows = false
    /// Pop a video that is playing with sound into picture in picture when its tab is left.
    var autoPictureInPicture = true
    /// The bookmarks bar under the address bar (horizontal layout only; ⇧⌘B).
    var showBookmarksBar = false
    /// How folders open in the horizontal tab strip (dropdown menu vs sideways tab groups).
    var horizontalFolderStyle: HorizontalFolderStyle = .dropdown
    /// What happens when the horizontal tab strip fills up (scroll sideways vs keep shrinking).
    var horizontalTabOverflow: HorizontalTabOverflow = .scroll
    /// Disable the separate pinned tabs section: favourites stay at the top, and folders mix
    /// freely with regular tabs in one unified tab area (both in the sidebar and horizontal strip).
    var unifiedTabArea = false
    /// ⌘T opens an empty tab (Tuff's mark on it) whose address is typed in the address bar,
    /// rather than the command bar alone. Kept per layout: on where the address bar sits over
    /// the page (horizontal), off where ⌘T's floating bar is the address bar (vertical).
    var newTabPageHorizontal = true
    var newTabPageVertical = false

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = Self()
        layout = try c.decodeIfPresent(TabLayout.self, forKey: .layout) ?? d.layout
        incognitoLayout = try c.decodeIfPresent(TabLayout.self, forKey: .incognitoLayout) ?? d.incognitoLayout
        sidebarSide = try c.decodeIfPresent(SidebarSide.self, forKey: .sidebarSide) ?? d.sidebarSide
        newTabPosition = try c.decodeIfPresent(NewTabPosition.self, forKey: .newTabPosition) ?? d.newTabPosition
        afterClose = try c.decodeIfPresent(AfterCloseSelection.self, forKey: .afterClose) ?? d.afterClose
        foregroundLinks = try c.decodeIfPresent(Bool.self, forKey: .foregroundLinks) ?? d.foregroundLinks
        closeIdleAfterHours = try c.decodeIfPresent(Int.self, forKey: .closeIdleAfterHours) ?? d.closeIdleAfterHours
        alwaysShowCloseButton = try c.decodeIfPresent(Bool.self, forKey: .alwaysShowCloseButton) ?? d.alwaysShowCloseButton
        compactRows = try c.decodeIfPresent(Bool.self, forKey: .compactRows) ?? d.compactRows
        autoPictureInPicture = try c.decodeIfPresent(Bool.self, forKey: .autoPictureInPicture) ?? d.autoPictureInPicture
        showBookmarksBar = try c.decodeIfPresent(Bool.self, forKey: .showBookmarksBar) ?? d.showBookmarksBar
        horizontalFolderStyle = (try? c.decodeIfPresent(HorizontalFolderStyle.self, forKey: .horizontalFolderStyle)) ?? d.horizontalFolderStyle
        horizontalTabOverflow = (try? c.decodeIfPresent(HorizontalTabOverflow.self, forKey: .horizontalTabOverflow)) ?? d.horizontalTabOverflow
        unifiedTabArea = try c.decodeIfPresent(Bool.self, forKey: .unifiedTabArea) ?? d.unifiedTabArea
        newTabPageHorizontal = try c.decodeIfPresent(Bool.self, forKey: .newTabPageHorizontal) ?? d.newTabPageHorizontal
        newTabPageVertical = try c.decodeIfPresent(Bool.self, forKey: .newTabPageVertical) ?? d.newTabPageVertical
    }

    func newTabPage(for layout: TabLayout) -> Bool {
        layout == .horizontal ? newTabPageHorizontal : newTabPageVertical
    }
}

struct SearchSettings: Codable, Equatable {
    var customTemplate = ""
    var historySuggestions = true
    var openTabSuggestions = true
    var bookmarkSuggestions = true
}

/// Optional extras ("mods") that change how Tuff behaves. Settings → Mods.
struct ModSettings: Codable, Equatable {
    /// DuckDuckGo-style `!bangs` in the command bar: `!yt cats` searches YouTube.
    var bangs = true
    /// Strip `utm_*`, `fbclid`, `gclid` and other tracking parameters from clicked links.
    var stripTrackingParams = true
    /// Hide cookie-consent banners via uBO's cookie/annoyances list (off by default).
    var hideCookieBanners = false
    /// The sidebar's media card (`MediaMiniPlayer`) for whatever's playing.
    var mediaPlayer = true
    /// Its three bouncing bars while it plays.
    var mediaPlayerVisualizer = true
    /// Its progress line along the bottom.
    var mediaPlayerProgress = true
    /// Keep it for music while you're on the tab playing it (never for a video on screen).
    var mediaPlayerOnItsTab = true
    /// Colour its background with a mesh gradient of the cover's key colours.
    var mediaPlayerTint = true
    /// Float it over the bottom of the tab list as frosted glass, so tabs show through as they scroll.
    /// Off by default: the blur redraws while the list moves under it.
    var mediaPlayerGlass = false

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = Self()
        bangs = try c.decodeIfPresent(Bool.self, forKey: .bangs) ?? d.bangs
        stripTrackingParams = try c.decodeIfPresent(Bool.self, forKey: .stripTrackingParams) ?? d.stripTrackingParams
        hideCookieBanners = try c.decodeIfPresent(Bool.self, forKey: .hideCookieBanners) ?? d.hideCookieBanners
        mediaPlayer = try c.decodeIfPresent(Bool.self, forKey: .mediaPlayer) ?? d.mediaPlayer
        mediaPlayerVisualizer = try c.decodeIfPresent(Bool.self, forKey: .mediaPlayerVisualizer) ?? d.mediaPlayerVisualizer
        mediaPlayerProgress = try c.decodeIfPresent(Bool.self, forKey: .mediaPlayerProgress) ?? d.mediaPlayerProgress
        mediaPlayerOnItsTab = try c.decodeIfPresent(Bool.self, forKey: .mediaPlayerOnItsTab) ?? d.mediaPlayerOnItsTab
        mediaPlayerTint = try c.decodeIfPresent(Bool.self, forKey: .mediaPlayerTint) ?? d.mediaPlayerTint
        mediaPlayerGlass = try c.decodeIfPresent(Bool.self, forKey: .mediaPlayerGlass) ?? d.mediaPlayerGlass
    }
}

struct PrivacySettings: Codable, Equatable {
    var saveHistory = true
    var clearHistoryOnQuit = false
    var javaScript = true
    /// Pages can open new tabs / windows only in response to a click or key press.
    var blockPopups = true
    /// WebKit's cross-site tracking prevention: third-party cookies are blocked unless a site
    /// asks for them and you allow it (`SiteSettings`, Storage Access).
    var blockCrossSiteCookies = true
    /// Try https for every site, falling back to http quietly (`HTTPSUpgrade`).
    var upgradeToHTTPS = true
    /// Try https for every site, and show a warning page instead of falling back to http.
    var httpsOnly = false
    /// Offer to save passwords, and suggest saved ones in sign-in forms (`PasswordAutofill`).
    var passwords = true
    /// Offer contact details (name, email, phone, address) from the addresses saved in Tuff and
    /// the macOS Me card (`ContactAutofill`).
    var contactAutofill = false
    /// Include the Me card from Contacts (asks for Contacts access when turned on).
    var contactsMeCard = true
    /// When a page's language isn't on this Mac: ask, download it, or use Google Translate.
    var translationFallback: TranslationFallback = .ask
    var fraudWarnings = true
    var autoplay: AutoplayPolicy = .allow
    var rememberMediaPermissions = true
    /// Refuse location requests without asking. A site you've set to Allow still gets it.
    var blockLocationRequests = false
    /// Tuff's built-in ad and tracker blocker (`ContentBlocker`).
    var blockAds = true
    /// Sites (and their subdomains) the blocker leaves alone.
    var adBlockAllowlist: [String] = []
    /// Regional filter lists switched on (`ContentBlocker.regionalLists` ids). None by default.
    var regionalFilterLists: [String] = []
    /// Global Privacy Control: `Sec-GPC: 1` and `navigator.globalPrivacyControl` (`GlobalPrivacyControl`).
    var globalPrivacyControl = false
    /// Send anonymous usage counts (`Analytics`).
    var shareUsageStats = true
    /// The microphones speech recognition listens with, first connected one wins (`PageSpeech`,
    /// `Microphones.preferred`). Empty means the Mac's input.
    var speechMicrophones: [SpeechMicrophone] = []
}

extension PrivacySettings {
    // Settings saved before a field existed still load, with that field at its default.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = PrivacySettings()
        saveHistory = try c.decodeIfPresent(Bool.self, forKey: .saveHistory) ?? d.saveHistory
        clearHistoryOnQuit = try c.decodeIfPresent(Bool.self, forKey: .clearHistoryOnQuit) ?? d.clearHistoryOnQuit
        javaScript = try c.decodeIfPresent(Bool.self, forKey: .javaScript) ?? d.javaScript
        blockPopups = try c.decodeIfPresent(Bool.self, forKey: .blockPopups) ?? d.blockPopups
        blockCrossSiteCookies = try c.decodeIfPresent(Bool.self, forKey: .blockCrossSiteCookies) ?? d.blockCrossSiteCookies
        upgradeToHTTPS = try c.decodeIfPresent(Bool.self, forKey: .upgradeToHTTPS) ?? d.upgradeToHTTPS
        httpsOnly = try c.decodeIfPresent(Bool.self, forKey: .httpsOnly) ?? d.httpsOnly
        passwords = try c.decodeIfPresent(Bool.self, forKey: .passwords) ?? d.passwords
        contactAutofill = try c.decodeIfPresent(Bool.self, forKey: .contactAutofill) ?? d.contactAutofill
        contactsMeCard = try c.decodeIfPresent(Bool.self, forKey: .contactsMeCard) ?? d.contactsMeCard
        translationFallback = try c.decodeIfPresent(TranslationFallback.self, forKey: .translationFallback) ?? d.translationFallback
        fraudWarnings = try c.decodeIfPresent(Bool.self, forKey: .fraudWarnings) ?? d.fraudWarnings
        autoplay = try c.decodeIfPresent(AutoplayPolicy.self, forKey: .autoplay) ?? d.autoplay
        rememberMediaPermissions = try c.decodeIfPresent(Bool.self, forKey: .rememberMediaPermissions) ?? d.rememberMediaPermissions
        blockLocationRequests = try c.decodeIfPresent(Bool.self, forKey: .blockLocationRequests) ?? d.blockLocationRequests
        blockAds = try c.decodeIfPresent(Bool.self, forKey: .blockAds) ?? d.blockAds
        adBlockAllowlist = try c.decodeIfPresent([String].self, forKey: .adBlockAllowlist) ?? d.adBlockAllowlist
        regionalFilterLists = try c.decodeIfPresent([String].self, forKey: .regionalFilterLists) ?? d.regionalFilterLists
        globalPrivacyControl = try c.decodeIfPresent(Bool.self, forKey: .globalPrivacyControl) ?? d.globalPrivacyControl
        shareUsageStats = try c.decodeIfPresent(Bool.self, forKey: .shareUsageStats) ?? d.shareUsageStats
        speechMicrophones = try c.decodeIfPresent([SpeechMicrophone].self, forKey: .speechMicrophones) ?? d.speechMicrophones
    }
}

struct DownloadSettings: Codable, Equatable {
    /// Empty means ~/Downloads.
    var folderPath = ""
    var askWhereToSave = false
    var showPanelOnStart = true
    var openSafeFiles = false

    var folder: URL {
        if !folderPath.isEmpty { return URL(fileURLWithPath: folderPath, isDirectory: true) }
        return FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask)[0]
    }
}

struct AdvancedSettings: Codable, Equatable {
    var defaultZoom: Double = 1
    var textOnlyZoom = false
    var minimumFontSize: Double = 0
    var userAgent: UserAgentMode = .safari
    var customUserAgent = ""
    var swipeNavigation = true
    var linkPreviews = true
    var webInspector = true

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = Self()
        defaultZoom = try c.decodeIfPresent(Double.self, forKey: .defaultZoom) ?? d.defaultZoom
        textOnlyZoom = try c.decodeIfPresent(Bool.self, forKey: .textOnlyZoom) ?? d.textOnlyZoom
        minimumFontSize = try c.decodeIfPresent(Double.self, forKey: .minimumFontSize) ?? d.minimumFontSize
        userAgent = try c.decodeIfPresent(UserAgentMode.self, forKey: .userAgent) ?? d.userAgent
        customUserAgent = try c.decodeIfPresent(String.self, forKey: .customUserAgent) ?? d.customUserAgent
        swipeNavigation = try c.decodeIfPresent(Bool.self, forKey: .swipeNavigation) ?? d.swipeNavigation
        linkPreviews = try c.decodeIfPresent(Bool.self, forKey: .linkPreviews) ?? d.linkPreviews
        webInspector = try c.decodeIfPresent(Bool.self, forKey: .webInspector) ?? d.webInspector
    }

    static var chromeUserAgent: String {
        let major = chromeMajorVersion()
        return "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/\(major).0.0.0 Safari/537.36"
    }

    /// What Edge on a Mac sends. Only Edge Add-ons gets it (`SiteSettings.resolvedUserAgent`).
    static var edgeUserAgent: String {
        "\(chromeUserAgent) Edg/\(chromeMajorVersion()).0.0.0"
    }

    static var firefoxUserAgent: String {
        let major = currentMajorVersion(known: 144, releasedOn: (2025, 10, 14))
        return "Mozilla/5.0 (Macintosh; Intel Mac OS X 10.15; rv:\(major).0) Gecko/20100101 Firefox/\(major).0"
    }

    /// Chrome's major version on a date, for its user agent and what Tuff tells the Chrome Web
    /// Store. Chrome shipped every four weeks up to 153 (8 Sep 2026) and every two weeks since
    /// (154 on 22 Sep). A version counts from a week after its release day: rollouts take days
    /// and a release can slip, and a version that doesn't exist yet looks odder to sites than
    /// one a week behind.
    static func chromeMajorVersion(now: Date = Date()) -> Int {
        let calendar = Calendar(identifier: .gregorian)
        guard let twoWeekly = calendar.date(from: DateComponents(year: 2026, month: 9, day: 8)), now >= twoWeekly else {
            return currentMajorVersion(known: 142, releasedOn: (2025, 10, 28), now: now)
        }
        let days = calendar.dateComponents([.day], from: twoWeekly, to: now).day ?? 0
        return 153 + max(0, days - 7) / 14
    }

    /// Firefox ships a new major version every four weeks (and Chrome did until September
    /// 2026). Counting on from a known release keeps the user agents current; a fixed version a
    /// year old gets "please update your browser" banners and old-browser fallbacks from sites.
    static func currentMajorVersion(known: Int, releasedOn date: (year: Int, month: Int, day: Int), now: Date = Date()) -> Int {
        let calendar = Calendar(identifier: .gregorian)
        guard let released = calendar.date(from: DateComponents(year: date.year, month: date.month, day: date.day)),
              let days = calendar.dateComponents([.day], from: released, to: now).day, days > 0 else { return known }
        return known + days / 28
    }

    /// nil = WebKit's own (Safari) user agent.
    var resolvedUserAgent: String? {
        switch userAgent {
        case .safari: nil
        case .chrome: Self.chromeUserAgent
        case .firefox: Self.firefoxUserAgent
        case .custom: customUserAgent.trimmed.isEmpty ? nil : customUserAgent.trimmed
        }
    }
}

/// What a page's card shows before the page has drawn anything (a tab just opened or woken),
/// in place of WebKit's blank white.
enum LoadingBackdrop: String, Codable, CaseIterable, Identifiable {
    /// WebKit's own empty page, as before: white, or dark grey in dark mode.
    case blank
    /// The window shows through, as on the New Tab page.
    case clear
    /// A colour the user picks (`Theme.loadingColorHex`).
    case color
    /// Tuff's mark, as on the New Tab page, with a glowing stretch of light running round its edge.
    case logoGlow
    /// Tuff's mark with a wide band of colour sweeping through it, like a skeleton loader.
    case logoShimmer
    /// Tuff's mark filling from the bottom as the page loads.
    case logoFill
    /// Tuff's mark slowly brightening and dimming.
    case logoBreathe
    var id: String { rawValue }
    var label: String {
        switch self {
        case .blank: "Blank"
        case .clear: "Transparent"
        case .color: "Colour"
        case .logoGlow: "Glow"
        case .logoShimmer: "Shimmer"
        case .logoFill: "Fill"
        case .logoBreathe: "Breathe"
        }
    }
    var showsLogo: Bool { self == .logoGlow || self == .logoShimmer || self == .logoFill || self == .logoBreathe }
}

struct Theme: Codable, Equatable {
    var style: BackgroundStyle = .glass
    /// Window tint when "space colours" is off.
    var tintHex: String = "#0E1A1C"
    /// 0 = fully see-through, 1 = opaque tint.
    var tintOpacity: Double = 0.74
    /// Background blur radius in points (Glass style).
    var blurRadius: Double = 36
    /// Film grain strength, 0…1.
    var grain: Double = 0.22
    /// Corner radius of the web page card.
    var cardRadius: Double = 12
    /// Gap between the window edge and the web page card.
    var cardInset: Double = 8
    var appearance: AppearanceMode = .auto
    /// Each space tints the window with its own colour.
    var useSpaceColors: Bool = true
    /// A soft top-to-bottom sheen over the tint.
    var sheen: Double = 0.5
    /// Incognito windows use the Seamless background whatever `style` the others have.
    var incognitoSeamless: Bool = false
    /// What a page shows before it has drawn anything.
    var loadingBackdrop: LoadingBackdrop = .clear
    /// The colour for `LoadingBackdrop.color`.
    var loadingColorHex: String = "#1E2124"
    /// How a page already on screen shows it is loading.
    var loadingIndicator: LoadingIndicator = .bar

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = Theme()
        style = try c.decodeIfPresent(BackgroundStyle.self, forKey: .style) ?? d.style
        tintHex = try c.decodeIfPresent(String.self, forKey: .tintHex) ?? d.tintHex
        tintOpacity = try c.decodeIfPresent(Double.self, forKey: .tintOpacity) ?? d.tintOpacity
        blurRadius = try c.decodeIfPresent(Double.self, forKey: .blurRadius) ?? d.blurRadius
        grain = try c.decodeIfPresent(Double.self, forKey: .grain) ?? d.grain
        cardRadius = try c.decodeIfPresent(Double.self, forKey: .cardRadius) ?? d.cardRadius
        cardInset = try c.decodeIfPresent(Double.self, forKey: .cardInset) ?? d.cardInset
        appearance = try c.decodeIfPresent(AppearanceMode.self, forKey: .appearance) ?? d.appearance
        useSpaceColors = try c.decodeIfPresent(Bool.self, forKey: .useSpaceColors) ?? d.useSpaceColors
        sheen = try c.decodeIfPresent(Double.self, forKey: .sheen) ?? d.sheen
        incognitoSeamless = try c.decodeIfPresent(Bool.self, forKey: .incognitoSeamless) ?? d.incognitoSeamless
        loadingBackdrop = (try? c.decodeIfPresent(LoadingBackdrop.self, forKey: .loadingBackdrop)) ?? d.loadingBackdrop
        loadingColorHex = try c.decodeIfPresent(String.self, forKey: .loadingColorHex) ?? d.loadingColorHex
        loadingIndicator = (try? c.decodeIfPresent(LoadingIndicator.self, forKey: .loadingIndicator)) ?? d.loadingIndicator
    }

    /// The theme as a window of this kind shows it.
    func forWindow(incognito: Bool) -> Theme {
        guard incognito, incognitoSeamless else { return self }
        var theme = self
        theme.style = .seamless
        return theme
    }
}

/// How long the app's animations take (`Motion`).
enum AnimationSpeed: String, Codable, CaseIterable, Identifiable {
    case relaxed, normal, snappy
    var id: String { rawValue }
    var label: String {
        switch self {
        case .relaxed: "Relaxed"
        case .normal: "Normal"
        case .snappy: "Snappy"
        }
    }
    var durationScale: Double {
        switch self {
        case .relaxed: 1.4
        case .normal: 1
        case .snappy: 0.7
        }
    }
}

/// How far the app's springs overshoot before they settle (`Motion`).
enum AnimationBounce: String, Codable, CaseIterable, Identifiable {
    case smooth, normal, bouncy
    var id: String { rawValue }
    var label: String {
        switch self {
        case .smooth: "Smooth"
        case .normal: "Normal"
        case .bouncy: "Bouncy"
        }
    }
    /// A spring's damping for this bounce, from the damping it has normally.
    func damping(_ normal: Double) -> Double {
        switch self {
        case .smooth: 1
        case .normal: normal
        case .bouncy: normal - 0.24
        }
    }
}

struct GeneralSettings: Codable, Equatable {
    var searchEngine: SearchEngine = .google
    var searchSuggestions: Bool = true
    /// Unload background tabs after this many minutes. 0 disables tab sleeping.
    var sleepAfterMinutes: Int = 30
    var sidebarWidth: Double = 256
    /// Width of an extension's side panel, right of the page.
    var sidePanelWidth: Double = 360
    var restoreSession: Bool = true
    var reduceMotion: Bool = false
    var animationSpeed: AnimationSpeed = .normal
    var animationBounce: AnimationBounce = .normal
    /// Install newer versions of store extensions on the periodic check (`ExtensionUpdates`).
    /// "Check for Update" in an extension's menu works either way.
    var autoUpdateExtensions: Bool = true

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = GeneralSettings()
        searchEngine = try c.decodeIfPresent(SearchEngine.self, forKey: .searchEngine) ?? d.searchEngine
        searchSuggestions = try c.decodeIfPresent(Bool.self, forKey: .searchSuggestions) ?? d.searchSuggestions
        sleepAfterMinutes = try c.decodeIfPresent(Int.self, forKey: .sleepAfterMinutes) ?? d.sleepAfterMinutes
        sidebarWidth = try c.decodeIfPresent(Double.self, forKey: .sidebarWidth) ?? d.sidebarWidth
        sidePanelWidth = try c.decodeIfPresent(Double.self, forKey: .sidePanelWidth) ?? d.sidePanelWidth
        restoreSession = try c.decodeIfPresent(Bool.self, forKey: .restoreSession) ?? d.restoreSession
        reduceMotion = try c.decodeIfPresent(Bool.self, forKey: .reduceMotion) ?? d.reduceMotion
        animationSpeed = (try? c.decodeIfPresent(AnimationSpeed.self, forKey: .animationSpeed)) ?? d.animationSpeed
        animationBounce = (try? c.decodeIfPresent(AnimationBounce.self, forKey: .animationBounce)) ?? d.animationBounce
        autoUpdateExtensions = try c.decodeIfPresent(Bool.self, forKey: .autoUpdateExtensions) ?? d.autoUpdateExtensions
    }
}

@Observable
final class AppSettings {
    static let shared = AppSettings()

    var theme: Theme { didSet { if theme != oldValue { persist(Self.themeKey) } } }
    var general: GeneralSettings {
        didSet {
            guard general != oldValue else { return }
            persist(Self.generalKey)
            Motion.apply(general)
        }
    }
    var behavior: BehaviorSettings { didSet { if behavior != oldValue { persist(Self.behaviorKey) } } }
    var tabs: TabSettings {
        didSet {
            guard tabs != oldValue else { return }
            persist(Self.tabsKey)
            if tabs.unifiedTabArea != oldValue.unifiedTabArea {
                BrowserState.unifiedTabAreaDidChange(tabs.unifiedTabArea)
            }
        }
    }
    var search: SearchSettings { didSet { if search != oldValue { persist(Self.searchKey) } } }
    var privacy: PrivacySettings {
        didSet {
            guard privacy != oldValue else { return }
            persist(Self.privacyKey)
            let webChanged = privacy.javaScript != oldValue.javaScript
                || privacy.blockPopups != oldValue.blockPopups
                || privacy.blockCrossSiteCookies != oldValue.blockCrossSiteCookies
                || privacy.upgradeToHTTPS != oldValue.upgradeToHTTPS
                || privacy.httpsOnly != oldValue.httpsOnly
                || privacy.passwords != oldValue.passwords
                || privacy.fraudWarnings != oldValue.fraudWarnings
                || privacy.autoplay != oldValue.autoplay
                || privacy.rememberMediaPermissions != oldValue.rememberMediaPermissions
                || privacy.blockLocationRequests != oldValue.blockLocationRequests
            if webChanged {
                for tab in BrowserState.all.flatMap(\.allTabs) {
                    if let view = tab.webView { WebEngine.applyLiveSettings(to: view) }
                }
            }
            if privacy.blockAds != oldValue.blockAds || privacy.adBlockAllowlist != oldValue.adBlockAllowlist
                || privacy.regionalFilterLists != oldValue.regionalFilterLists {
                ContentBlocker.shared.settingsChanged()
            }
            if privacy.globalPrivacyControl != oldValue.globalPrivacyControl { GlobalPrivacyControl.settingChanged() }
            if !privacy.shareUsageStats { Analytics.forgetID() }
        }
    }
    var downloads: DownloadSettings { didSet { if downloads != oldValue { persist(Self.downloadsKey) } } }
    var advanced: AdvancedSettings { didSet { if advanced != oldValue { persist(Self.advancedKey); webSettingsChanged() } } }
    /// Keyboard shortcuts the user changed (Settings → Shortcuts); the menu bar carries them.
    var shortcuts: ShortcutSettings {
        didSet {
            guard shortcuts != oldValue else { return }
            persist(Self.shortcutsKey)
            MenuShortcuts.apply(shortcuts.overrides)
        }
    }
    var mods: ModSettings {
        didSet {
            guard mods != oldValue else { return }
            persist(Self.modsKey)
            if mods.hideCookieBanners != oldValue.hideCookieBanners {
                ContentBlocker.shared.settingsChanged()
            }
        }
    }

    /// Groups changed since the last write. Dragging a slider or the sidebar's edge changes a
    /// setting on every mouse event; they are written once, when the changes stop coming.
    @ObservationIgnored private var unsaved: Set<String> = []
    @ObservationIgnored private let saver = Debouncer(delay: 0.3)

    private static let themeKey = "tuff.theme"
    private static let generalKey = "tuff.general"
    private static let behaviorKey = "tuff.behavior"
    private static let tabsKey = "tuff.tabs"
    private static let searchKey = "tuff.search"
    private static let privacyKey = "tuff.privacy"
    private static let downloadsKey = "tuff.downloads"
    private static let advancedKey = "tuff.advanced"
    private static let modsKey = "tuff.mods"
    private static let shortcutsKey = "tuff.shortcuts"

    private init() {
        let defaults = UserDefaults.standard
        if let data = defaults.data(forKey: Self.themeKey), let t = try? JSONDecoder().decode(Theme.self, from: data) {
            theme = t
        } else {
            theme = Theme()
        }
        if let data = defaults.data(forKey: Self.generalKey), let g = try? JSONDecoder().decode(GeneralSettings.self, from: data) {
            general = g
        } else {
            general = GeneralSettings()
        }
        behavior = Self.load(Self.behaviorKey, BehaviorSettings())
        tabs = Self.load(Self.tabsKey, TabSettings())
        search = Self.load(Self.searchKey, SearchSettings())
        privacy = Self.load(Self.privacyKey, PrivacySettings())
        downloads = Self.load(Self.downloadsKey, DownloadSettings())
        advanced = Self.load(Self.advancedKey, AdvancedSettings())
        mods = Self.load(Self.modsKey, ModSettings())
        shortcuts = Self.load(Self.shortcutsKey, ShortcutSettings())
        Motion.apply(general)
    }

    /// Decodes a settings group, filling fields added since it was saved from `fallback`.
    private static func load<T: Codable>(_ key: String, _ fallback: T) -> T {
        guard let data = UserDefaults.standard.data(forKey: key) else { return fallback }
        return merged(data, over: fallback)
    }

    private static func merged<T: Codable>(_ data: Data, over fallback: T) -> T {
        if let value = try? JSONDecoder().decode(T.self, from: data) { return value }
        guard let baseData = try? JSONEncoder().encode(fallback),
              var base = (try? JSONSerialization.jsonObject(with: baseData)) as? [String: Any],
              let stored = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return fallback }
        base.merge(stored) { _, new in new }
        // Drop stored values that no longer decode (e.g. a removed enum case), one at a time.
        for key in stored.keys {
            if let merged = try? JSONSerialization.data(withJSONObject: base),
               let value = try? JSONDecoder().decode(T.self, from: merged) { return value }
            if let original = (try? JSONSerialization.jsonObject(with: baseData)) as? [String: Any] {
                base[key] = original[key]
            }
        }
        guard let merged = try? JSONSerialization.data(withJSONObject: base) else { return fallback }
        return (try? JSONDecoder().decode(T.self, from: merged)) ?? fallback
    }

    private func persist(_ key: String) {
        #if DEBUG
        // Automated test runs must not rewrite the real preferences.
        if ProcessInfo.processInfo.environment["TUFF_DATA_DIR"] != nil { return }
        #endif
        unsaved.insert(key)
        saver.schedule { [weak self] in self?.saveNow() }
    }

    /// Writes whatever changed since the last write. Also called when the app quits.
    func saveNow() {
        saver.cancel()
        guard !unsaved.isEmpty else { return }
        let defaults = UserDefaults.standard
        func put<T: Encodable>(_ value: T, _ key: String) {
            guard unsaved.contains(key), let data = try? JSONEncoder().encode(value) else { return }
            defaults.set(data, forKey: key)
        }
        put(theme, Self.themeKey)
        put(general, Self.generalKey)
        put(behavior, Self.behaviorKey)
        put(tabs, Self.tabsKey)
        put(search, Self.searchKey)
        put(privacy, Self.privacyKey)
        put(downloads, Self.downloadsKey)
        put(advanced, Self.advancedKey)
        put(mods, Self.modsKey)
        put(shortcuts, Self.shortcutsKey)
        unsaved.removeAll()
    }

    /// Pushes settings that live web views can pick up without being rebuilt.
    private func webSettingsChanged() {
        for tab in BrowserState.all.flatMap(\.allTabs) {
            if let view = tab.webView { WebEngine.applyLiveSettings(to: view) }
        }
        ContentBlocker.shared.settingsChanged()
    }

    /// The loading backdrop and indicator live in `Theme` but on the Animations page, so Reset Theme
    /// leaves them alone.
    func resetTheme() {
        var fresh = Theme()
        fresh.loadingBackdrop = theme.loadingBackdrop
        fresh.loadingColorHex = theme.loadingColorHex
        fresh.loadingIndicator = theme.loadingIndicator
        theme = fresh
    }

    func resetAll() {
        theme = Theme()
        general = GeneralSettings()
        behavior = BehaviorSettings()
        tabs = TabSettings()
        search = SearchSettings()
        privacy = PrivacySettings()
        downloads = DownloadSettings()
        advanced = AdvancedSettings()
        mods = ModSettings()
        shortcuts = ShortcutSettings()
    }

    // MARK: Export / import

    private struct Bundle: Codable {
        var theme: Theme
        var general: GeneralSettings
        var behavior: BehaviorSettings?
        var tabs: TabSettings?
        var search: SearchSettings?
        var privacy: PrivacySettings?
        var downloads: DownloadSettings?
        var advanced: AdvancedSettings?
        var mods: ModSettings?
        var shortcuts: ShortcutSettings?
    }

    func exportData() -> Data? {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try? encoder.encode(Bundle(
            theme: theme, general: general, behavior: behavior, tabs: tabs, search: search,
            privacy: privacy, downloads: downloads, advanced: advanced, mods: mods,
            shortcuts: shortcuts
        ))
    }

    @discardableResult
    func importData(_ data: Data) -> Bool {
        guard let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any], object["theme"] != nil else { return false }
        func part<T: Codable>(_ key: String, _ current: T) -> T {
            guard let value = object[key], let data = try? JSONSerialization.data(withJSONObject: value) else { return current }
            return Self.merged(data, over: current)
        }
        theme = part("theme", theme)
        general = part("general", general)
        behavior = part("behavior", behavior)
        tabs = part("tabs", tabs)
        search = part("search", search)
        privacy = part("privacy", privacy)
        downloads = part("downloads", downloads)
        advanced = part("advanced", advanced)
        mods = part("mods", mods)
        shortcuts = part("shortcuts", shortcuts)
        return true
    }

    /// Colour scheme for the browser chrome given the tint that is currently showing.
    func chromeScheme(for tint: NSColor) -> ColorScheme {
        switch theme.appearance {
        case .light: return .light
        case .dark: return .dark
        case .auto: return tint.luminance < 0.55 ? .dark : .light
        }
    }

    var animationsEnabled: Bool { !general.reduceMotion && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }
}
