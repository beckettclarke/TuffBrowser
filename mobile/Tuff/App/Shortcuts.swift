import AppIntents
import UIKit
import WidgetKit

/// The shortcuts there from the start, for Siri, Spotlight and the Action button.
struct TuffShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(intent: NewTabIntent(), phrases: ["New tab in \(.applicationName)", "Search with \(.applicationName)"],
                    shortTitle: "New Tab", systemImageName: "plus")
        AppShortcut(intent: NewIncognitoTabIntent(), phrases: ["New incognito tab in \(.applicationName)", "Go incognito in \(.applicationName)"],
                    shortTitle: "Incognito", systemImageName: "sunglasses")
        AppShortcut(intent: VoiceSearchIntent(), phrases: ["Search by voice in \(.applicationName)"],
                    shortTitle: "Search by Voice", systemImageName: "mic")
        AppShortcut(intent: SearchIntent(), phrases: ["Search in \(.applicationName)"],
                    shortTitle: "Search", systemImageName: "magnifyingglass")
    }
}

extension Browser {
    /// Does what was asked for from outside Tuff.
    func receive(_ arrival: Arrival) {
        showsSettings = false
        showsArchive = false
        siteInfoTab = nil
        editedSpace = nil
        switch arrival {
        case .open(let url):
            // From another app: not a private matter, and it may have to be found again.
            setIncognito(false)
            showPage(url)
        case .search(let text):
            setIncognito(false)
            search(for: text)
        case .newTab: openPanel()
        case .incognito:
            setIncognito(true)
            openPanel()
        case .voice:
            voiceAsked = true
            openPanel()
        }
    }

    private func openPanel() {
        if showsTabs { searchFromTabs() } else { openSearch() }
    }
}

/// Keeps the widgets' favourites as the showing space has them.
@MainActor
enum WidgetSites {
    private static var last: [WidgetSite]?

    static func update(_ browser: Browser) {
        // Runs on the Mac aren't signed for the Keychain, and have no widgets.
        guard !browser.isIncognito, !ProcessInfo.processInfo.isiOSAppOnMac else { return }
        let sites = browser.profile.favourites.prefix(WidgetSite.limit).map { site in
            WidgetSite(title: site.displayTitle, url: site.url, icon: Favicons.shared.icon(for: site.url)?.pngData())
        }
        if last == nil { last = WidgetSite.load() }
        guard sites != last, WidgetSite.save(sites) else { return }
        last = sites
        WidgetCenter.shared.reloadTimelines(ofKind: "favourites")
    }
}
