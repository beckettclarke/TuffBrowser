/// Plain-language names for manifest permissions (as chrome://extensions words them).
enum ExtensionPermissionText {
    private enum PlatformWords {
        #if os(iOS)
        static let apps = "Apps on iOS can’t talk to extensions, so this does nothing here."
        static let menus = "Add items to its button’s menu."
        #else
        static let apps = "Talk to apps on your Mac."
        static let menus = "Add items to the right-click menu."
        #endif
    }

    static func info(_ name: String) -> (title: String, detail: String?, symbol: String?) {
        switch name {
        case "activeTab": ("Active tab", "Work on the page you click it on.", "rectangle.dashed")
        case "tabs": ("Tabs", "See the addresses and titles of your open tabs.", "square.on.square")
        case "history": ("History", "Read and change your browsing history.", "clock")
        case "bookmarks": ("Bookmarks", "Read and change your bookmarks.", "star")
        case "cookies": ("Cookies", "Read and change cookies.", "circle.hexagongrid")
        case "storage", "unlimitedStorage": ("Storage", "Keep its own data.", "externaldrive")
        case "downloads": ("Downloads", "Start, see and manage downloads.", "arrow.down.circle")
        case "notifications": ("Notifications", "Show notifications.", "bell")
        case "clipboardRead": ("Read the clipboard", nil, "doc.on.clipboard")
        case "clipboardWrite": ("Write to the clipboard", nil, "doc.on.clipboard")
        case "contextMenus", "menus": ("Context menus", PlatformWords.menus, "contextualmenu.and.cursorarrow")
        case "webRequest", "webRequestBlocking": ("Network requests", "See, and block or change, requests pages make.", "network")
        case "declarativeNetRequest", "declarativeNetRequestWithHostAccess", "declarativeNetRequestFeedback":
            ("Block content", "Block or change requests pages make.", "hand.raised")
        case "webNavigation": ("Page navigation", "See pages as they load.", "arrow.triangle.turn.up.right.diamond")
        case "scripting", "userScripts": ("Run scripts", "Add scripts to the pages it can access.", "curlybraces")
        case "alarms": ("Alarms", "Wake itself up on a schedule.", "alarm")
        case "idle": ("Idle state", "See when you are away.", "moon")
        case "management": ("Manage extensions", "See and change other extensions.", "puzzlepiece.extension")
        case "identity": ("Sign-in", "Sign you in to accounts.", "person.crop.circle")
        case "nativeMessaging": ("Native apps", PlatformWords.apps, "app.connected.to.app.below.fill")
        case "proxy": ("Proxy", "Change how Tuff connects.", "network.badge.shield.half.filled")
        case "privacy": ("Privacy settings", "Change Tuff’s privacy settings.", "lock.shield")
        case "contentSettings": ("Site settings", "Change per-site settings.", "gearshape")
        case "sidePanel": ("Side panel", "Show a panel beside pages.", "sidebar.right")
        case "offscreen": ("Background pages", "Run hidden pages.", "rectangle.dashed")
        case "tts", "ttsEngine": ("Speech", "Read text aloud.", "speaker.wave.2")
        case "topSites": ("Top sites", "See your most visited sites.", "chart.bar")
        case "sessions": ("Recently closed", "See recently closed tabs.", "arrow.uturn.backward")
        case "search": ("Search", "Search using your search engines.", "magnifyingglass")
        case "tabGroups": ("Tab groups", "See and change tab groups.", "square.stack")
        case "webAuthenticationProxy": ("Passkeys", "Handle passkey requests.", "key")
        case "debugger": ("Debugger", "Inspect and control pages.", "ladybug")
        case "fontSettings": ("Fonts", "See and change the fonts pages use.", "textformat")
        case "browsingData": ("Browsing data", "Clear your history, cookies and cache.", "trash")
        case "pageCapture", "tabCapture", "desktopCapture": ("Capture", "Save or record what a page shows.", "camera")
        case "declarativeContent": ("Page conditions", "Show its button on certain pages only.", "eye")
        case "readingList": ("Reading list", "Read and change your reading list.", "eyeglasses")
        case "dns": ("DNS", "Look up the addresses of sites.", "network")
        case "geolocation": ("Location", "Know where you are.", "location")
        default: (name, nil, "checkmark.shield")
        }
    }
}
