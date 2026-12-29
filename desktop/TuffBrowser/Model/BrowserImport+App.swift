import AppKit
import SwiftUI

// What importing needs of the Mac app: finding the browsers' apps, and adding what `BrowserImporter.read` read to spaces,
// favourites and cookies. The reading itself (Import/) also runs in tuff-core on Windows.

extension BrowserSource {
    var appURL: URL? {
        bundleIDs.lazy.compactMap { NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0) }.first
    }

    var isInstalled: Bool { appURL != nil }

    var icon: NSImage {
        if let appURL { return NSWorkspace.shared.icon(forFile: appURL.path) }
        return bundledIcon ?? NSImage(systemSymbolName: "globe", accessibilityDescription: name) ?? NSImage()
    }

    /// The copy of its app icon Tuff ships (`Browser-<family>` in Assets.xcassets), so it shows
    /// when the browser isn't installed. Sidekick has none: it was discontinued.
    var bundledIcon: NSImage? { NSImage(named: "Browser-\(familyID)") }
}

extension ImportedCookie {
    var httpCookie: HTTPCookie? {
        guard !name.isEmpty, !domain.isEmpty else { return nil }
        var props: [HTTPCookiePropertyKey: Any] = [
            .name: name,
            .value: value,
            .domain: domain,
            .path: path.isEmpty ? "/" : path,
        ]
        if let expires { props[.expires] = expires } else { props[.discard] = "TRUE" }
        if isSecure { props[.secure] = "TRUE" }
        if isHTTPOnly { props[HTTPCookiePropertyKey("HttpOnly")] = "TRUE" }
        if let sameSite { props[.sameSitePolicy] = sameSite == .lax ? HTTPCookieStringPolicy.sameSiteLax : .sameSiteStrict }
        return HTTPCookie(properties: props)
    }
}

extension BrowserImporter {
    /// Where an import goes, decided when it starts: reading can take a while (and wait on a
    /// Keychain or Primary Password prompt), and switching profile or space meanwhile mustn't
    /// send what was read somewhere else.
    struct Target {
        let profile: Profile
        /// Passwords and autofill go where the Passwords settings and the page autofill look
        /// (an Incognito window's are the main window's profile's).
        let vaultProfileID: UUID
        /// Where open tabs go; nil when the profile has no space in the window (the import makes one).
        let space: Space?

        @MainActor init(_ state: BrowserState, profile chosenProfile: Profile? = nil) {
            let resolved = chosenProfile ?? state.currentProfile
            profile = resolved
            vaultProfileID = chosenProfile?.id ?? state.bookmarksProfileID ?? resolved.id
            // Never another profile's space: its tabs would open signed in as someone else.
            space = state.currentSpace.profileID == resolved.id
                ? state.currentSpace
                : state.spaces.first { $0.profileID == resolved.id }
        }

        @MainActor func isAvailable(in state: BrowserState) -> Bool {
            guard BrowserState.all.contains(where: { $0 === state }),
                  state.profiles.contains(where: { $0 === profile }) else { return false }
            return vaultProfileID == profile.id || BrowserState.shared.profiles.contains { $0.id == vaultProfileID }
        }
    }

    static let destinationGone = "Import stopped because the destination profile or window is no longer available. Choose a destination and try again."

    /// Adds what was read to the browser: history to `HistoryStore`, bookmarks to `BookmarkStore`,
    /// spaces as spaces on the target's profile (the current one if none is given), favourites
    /// to its favourites grid.
    @MainActor
    static func apply(_ bundle: ImportBundle, to state: BrowserState, target: Target) -> ImportSummary? {
        // Validate before changing any store. Never substitute the active profile.
        guard target.isAvailable(in: state) else { return nil }
        var summary = ImportSummary()
        let profile = target.profile
        if let history = bundle.history, !history.isEmpty {
            summary.pages = HistoryStore.shared.merge(history, profileID: profile.id)
        }
        let vaultProfile = target.vaultProfileID
        if let logins = bundle.logins, !logins.isEmpty {
            summary.passwords = PasswordStore.shared.importLogins(logins)
        }
        if let autofill = bundle.autofill {
            summary.addresses = AutofillStore.shared.importAddresses(autofill.addresses, profile: vaultProfile)
            summary.cards = AutofillStore.shared.importCards(autofill.cards, profile: vaultProfile)
        }

        var newTabs: [Tab] = []
        var newSpaces: [Space] = []
        var usedColors = Set(state.spaces.map(\.colorHex))
        var usedIcons = Set(state.spaces.map(\.icon))

        /// A pinned tab keeps the page as its home; a loose one has none.
        func makeTab(_ t: ImportedTab, pinned: Bool) -> Tab {
            let tab = Tab(url: t.url, title: t.title, homeURL: pinned ? t.url : nil)
            newTabs.append(tab)
            return tab
        }
        func makeTab(_ t: ImportedTab) -> Tab { makeTab(t, pinned: true) }
        func makeSpace(name: String, icon preferred: String?, color: String?) -> Space {
            let color = color ?? Space.palette.first { !usedColors.contains($0) } ?? Space.palette[(state.spaces.count + newSpaces.count) % Space.palette.count]
            usedColors.insert(color)
            let icon = preferred ?? Space.icons.first { !usedIcons.contains($0) } ?? "sparkles"
            usedIcons.insert(icon)
            let space = Space(name: name, icon: icon, colorHex: color, profileID: profile.id)
            newSpaces.append(space)
            return space
        }
        func uniqueName(_ name: String) -> String {
            let taken = Set(state.spaces.map(\.name) + newSpaces.map(\.name))
            guard taken.contains(name) else { return name }
            var n = 2
            while taken.contains("\(name) \(n)") { n += 1 }
            return "\(name) \(n)"
        }

        // Bookmarks go into Tuff's bookmarks: the bar's onto the bar, each other collection
        // ("Other Bookmarks", "Bookmarks Menu") a folder at its end, as the Firefox sync does.
        if let bookmarks = bundle.bookmarks, bookmarks.count > 0 {
            let store = BookmarkStore.shared
            let merged = merge(bookmarks, into: store.items(for: profile.id))
            if merged.added > 0 { store.replaceAll(merged.list, profile: profile.id) }
            summary.bookmarks = merged.added
        }

        if let layout = bundle.layout {
            func makeFolder(_ imported: ImportedFolder) -> Folder {
                let folder = Folder(name: imported.name, isOpen: true)
                folder.items = imported.items.map { item in
                    switch item {
                    case .tab(let t): .tab(makeTab(t))
                    case .folder(let sub): .folder(makeFolder(sub))
                    }
                }
                return folder
            }
            for imported in layout.spaces {
                let space = makeSpace(name: uniqueName(imported.name), icon: nil, color: imported.colorHex)
                space.pinnedItems = imported.pinned.map { item in
                    switch item {
                    case .tab(let t): .tab(makeTab(t))
                    case .folder(let f): .folder(makeFolder(f))
                    }
                }
                space.applyUnifiedTabArea(AppSettings.shared.tabs.unifiedTabArea)
                summary.spaces += 1
                summary.pinnedTabs += space.allPinned.count
            }
            for fav in layout.favorites where !profile.favorites.contains(where: { $0.url.map { Tab.samePage($0, fav.url) } ?? false }) {
                profile.favorites.append(makeTab(fav))
                summary.favorites += 1
            }
        }

        if let open = bundle.openTabs, !open.isEmpty {
            // The space the import started in, or (if it has gone since) one on the same profile.
            let space = state.spaces.first { $0 === target.space && $0.profileID == profile.id }
                ?? state.spaces.first { $0.profileID == profile.id }
                ?? newSpaces.first
                ?? makeSpace(name: uniqueName(profile.name), icon: nil, color: nil)
            let added = addOpenTabs(open, to: space, newTabsAtTop: AppSettings.shared.tabs.newTabPosition == .top, make: makeTab(_:pinned:))
            summary.openTabs = added.tabs
            summary.tabGroups = added.groups
        }

        if !newSpaces.isEmpty {
            withAnimation(Motion.smooth) { state.spaces.append(contentsOf: newSpaces) }
        }
        if !newTabs.isEmpty { state.adopt(newTabs) }
        return summary
    }

    /// Puts another browser's open tabs in a space: each tab group becomes a folder in the pinned
    /// section, pinned tabs stay pinned, and the rest join the space's tab list. A page already in
    /// the space isn't added again, and a group whose folder (its name and colour, or its name
    /// with no colour yet) is there already adds to it, so importing twice changes nothing. Returns how many tabs and groups were added.
    @MainActor
    static func addOpenTabs(_ open: ImportedOpenTabs, to space: Space, newTabsAtTop: Bool, make: (ImportedTab, Bool) -> Tab) -> (tabs: Int, groups: Int) {
        var present = space.allPinned.compactMap(\.url) + space.tabs.compactMap(\.url)
        func isNew(_ tab: ImportedTab) -> Bool {
            guard !present.contains(where: { Tab.samePage($0, tab.url) }) else { return false }
            present.append(tab.url)
            return true
        }
        var tabs = 0, groups = 0
        var pinnedItems: [PinnedItem] = []
        for tab in open.pinned where isNew(tab) {
            pinnedItems.append(.tab(make(tab, true)))
            tabs += 1
        }
        for group in open.groups {
            let fresh = group.tabs.filter(isNew)
            guard !fresh.isEmpty else { continue }
            let name = group.title.trimmed.isEmpty ? "Tab Group" : group.title.trimmed
            let made = fresh.map { make($0, true) }
            // Groups are told apart by colour as well as name: a red Work doesn't go into a blue one.
            let named = space.folders.filter { $0.name.caseInsensitiveCompare(name) == .orderedSame }
            if let folder = named.first(where: { $0.color == group.color }) ?? named.first(where: { $0.color == nil || group.color == nil }) {
                if folder.color == nil { folder.color = group.color }
                folder.items.append(contentsOf: made.map(PinnedItem.tab))
            } else {
                let folder = Folder(name: name, isOpen: !group.collapsed, color: group.color)
                folder.tabs = made
                pinnedItems.append(.folder(folder))
                groups += 1
            }
            tabs += made.count
        }
        var loose: [Tab] = []
        for tab in open.tabs where isNew(tab) {
            loose.append(make(tab, false))
        }
        tabs += loose.count
        withAnimation(Motion.smooth) {
            if AppSettings.shared.tabs.unifiedTabArea {
                let imported = pinnedItems + loose.map(TabItem.tab)
                if newTabsAtTop {
                    space.tabItems.insert(contentsOf: imported, at: 0)
                } else {
                    space.tabItems.append(contentsOf: imported)
                }
            } else {
                space.pinnedItems.append(contentsOf: pinnedItems)
                let looseItems = loose.map(TabItem.tab)
                if newTabsAtTop {
                    space.tabItems.insert(contentsOf: looseItems, at: 0)
                } else {
                    space.tabItems.append(contentsOf: looseItems)
                }
            }
        }
        return (tabs, groups)
    }

    /// Reads the chosen kinds (off the main thread), adds them to `state` and says how it went:
    /// what Settings › Import and the welcome screen's Import step run. A Firefox profile with a
    /// Primary Password is asked for it on a card over `host`.
    @MainActor
    static func run(_ source: BrowserSource, profile: BrowserProfile, kinds: Set<ImportKind>, into state: BrowserState,
                    target chosenTarget: Target? = nil, host: Prompt.Host = .browser) async -> ImportOutcome {
        let target = chosenTarget ?? Target(state)
        let bundle = await readUnlocking(source, profile: profile, kinds: kinds, state: state, host: host)
        return await finish(bundle, source: source, chosen: kinds, into: state, target: target)
    }

    /// Imports several of a browser's profiles at once, each into a Tuff profile of its own (so their
    /// sign-ins stay apart) with a space of its own. A Tuff profile that already has the name is used,
    /// so importing again adds to it. `all` is every profile the browser has, `chosen` those to import;
    /// `progress` hears each one's name and number as its turn comes.
    @MainActor
    static func run(_ source: BrowserSource, profiles chosen: [BrowserProfile], of all: [BrowserProfile], kinds: Set<ImportKind>,
                    into window: BrowserState, host: Prompt.Host = .browser, keys: ChromiumKeyCache = ChromiumKeyCache(),
                    progress: (String, Int) -> Void = { _, _ in }) async -> ImportOutcome {
        // Profiles made in an Incognito window would go when it closes.
        let state = window.isPrivate ? BrowserState.shared : window
        let wanted = kinds.intersection(source.kinds)
        let names = destinationNames(for: all)
        var total = ImportSummary()
        var imported: [String] = []
        var reasons: [String] = []
        var denied = Set<ImportKind>()
        var needsAccess = false
        for (index, from) in chosen.enumerated() {
            let name = names[from.id] ?? from.name
            progress(name, index + 1)
            let bundle = await readUnlocking(source, profile: from, kinds: wanted, state: state, host: host, keys: keys, among: name)
            let problems = problems(in: bundle, source: source, chosen: wanted)
            reasons += problems.reasons.map { "\(name) · \($0)" }
            denied.formUnion(problems.denied)
            needsAccess = needsAccess || bundle.needsAccess
            // Nothing could be read: don't leave an empty profile behind.
            guard wanted.contains(where: { bundle.problems[$0] == nil }) else { continue }
            guard BrowserState.all.contains(where: { $0 === state }) else {
                reasons.append(destinationGone)
                break
            }
            let profile = state.profiles.first { $0.name.trimmed.caseInsensitiveCompare(name) == .orderedSame }
                ?? state.addProfile(name: name)
            // Arc's and Zen's own spaces do when they have any.
            if !state.spaces.contains(where: { $0.profileID == profile.id }), bundle.layout?.spaces.isEmpty ?? true {
                state.addSpace(name: name, profileID: profile.id, select: false)
            }
            let target = Target(state, profile: profile)
            guard let added = apply(bundle, to: state, target: target) else {
                reasons.append("\(name) · \(destinationGone)")
                continue
            }
            total += added
            imported.append(name)
            if let cookies = bundle.cookies, !cookies.isEmpty {
                if let count = await applyCookies(cookies, to: target, in: state) {
                    total.cookies += count
                } else {
                    reasons.append("\(name) · \(destinationGone)")
                }
            }
        }
        if !denied.isEmpty { reasons.append(deniedReason(denied, source: source)) }
        guard !imported.isEmpty else {
            return needsAccess ? .failed(accessHelp(source), needsAccess: true) : .failed(reasons.joined(separator: " "), needsAccess: false)
        }
        let places = ListFormatter.localizedString(byJoining: imported.map { "“\($0)”" })
        let into = imported.count == 1 ? "It’s in the \(places) profile." : "They’re in the \(places) profiles, each with its own space."
        return .done(([total.text, into] + reasons).joined(separator: " ") + openNote(source))
    }

    /// Reads a profile off the main thread, asking for a Firefox Primary Password when it has one.
    /// `among` is the profile's name when it's one of several, for the card to say.
    @MainActor
    private static func readUnlocking(_ source: BrowserSource, profile: BrowserProfile, kinds: Set<ImportKind>, state: BrowserState,
                                      host: Prompt.Host, keys: ChromiumKeyCache = ChromiumKeyCache(), among name: String? = nil) async -> ImportBundle {
        var bundle = await Task.detached(priority: .userInitiated) {
            read(source, profile: profile, kinds: kinds, keys: keys, ownSpacesOnly: name != nil)
        }.value
        var wrong = false
        while case .locked? = bundle.problems[.passwords] {
            guard let password = await askPrimaryPassword(source, profile: name, host: host, browser: state, wrong: wrong) else { break }
            let again = await Task.detached(priority: .userInitiated) {
                read(source, profile: profile, kinds: [.passwords], primaryPassword: password)
            }.value
            bundle.logins = again.logins
            bundle.problems[.passwords] = again.problems[.passwords]
            wrong = true
        }
        return bundle
    }

    /// Imports a file another browser exported (Safari's ZIP, a CSV, HTML or JSON).
    @MainActor
    static func runExport(_ file: URL, into state: BrowserState, target chosenTarget: Target? = nil) async -> ImportOutcome {
        let target = chosenTarget ?? Target(state)
        let read = await Task.detached(priority: .userInitiated) { () -> Result<ImportBundle, ImportProblem> in
            do { return .success(try readExport(file)) } catch { return .failure(ImportProblem(error)) }
        }.value
        switch read {
        case .failure(.noAccess):
            return .failed("macOS kept Tuff out of “\(file.lastPathComponent)”.", needsAccess: false)
        case .failure(.unreadable(let why)):
            return .failed(why, needsAccess: false)
        case .failure:
            return .failed("Couldn’t read “\(file.lastPathComponent)”.", needsAccess: false)
        case .success(let bundle):
            let found = bundle.history != nil || bundle.bookmarks != nil || bundle.logins != nil || bundle.autofill != nil || bundle.cookies != nil
            guard found else {
                return .failed("“\(file.lastPathComponent)” has nothing Tuff can import. Choose Safari’s export (a ZIP), a passwords CSV, or a bookmarks HTML file.", needsAccess: false)
            }
            return await finish(bundle, source: nil, chosen: [], into: state, target: target)
        }
    }

    @MainActor
    private static func finish(_ bundle: ImportBundle, source: BrowserSource?, chosen: Set<ImportKind>, into state: BrowserState, target: Target) async -> ImportOutcome {
        guard var summary = apply(bundle, to: state, target: target) else {
            return .failed(destinationGone, needsAccess: false)
        }
        if let cookies = bundle.cookies, !cookies.isEmpty {
            guard let added = await applyCookies(cookies, to: target, in: state) else {
                return .failed(destinationGone, needsAccess: false)
            }
            summary.cookies = added
        }
        guard let source else { return .done(summary.text) }
        return outcome(of: bundle, summary: summary, source: source, chosen: chosen)
    }

    @MainActor
    private static func askPrimaryPassword(_ source: BrowserSource, profile: String?, host: Prompt.Host, browser: BrowserState, wrong: Bool) async -> String? {
        let owner = profile.map { "\(source.name) profile “\($0)”" } ?? source.name
        var prompt = Prompt(
            host: host,
            icon: source.appURL != nil ? source.icon : nil,
            symbol: "lock.fill",
            title: wrong ? "That isn’t \(owner)’s Primary Password" : "\(owner) has a Primary Password",
            message: wrong
                ? "Try again, or skip passwords: everything else is imported either way."
                : "Enter it to import your saved passwords. Tuff uses it only to read them, and doesn’t keep it.",
            confirmTitle: "Unlock"
        )
        prompt.cancelTitle = "Skip Passwords"
        prompt.fields = [Prompt.Field(placeholder: "Primary Password", secure: true)]
        if host == .browser { prompt.browser = browser }
        let result = await PromptPresenter.ask(prompt)
        guard result.confirmed, let password = result.fields.first, !password.isEmpty else { return nil }
        return password
    }

    static func outcome(of bundle: ImportBundle, summary: ImportSummary, source: BrowserSource, chosen: Set<ImportKind>) -> ImportOutcome {
        if bundle.needsAccess, summary.isEmpty { return .failed(accessHelp(source), needsAccess: true) }
        var (reasons, denied) = problems(in: bundle, source: source, chosen: chosen)
        if !denied.isEmpty { reasons.append(deniedReason(denied, source: source)) }
        if !reasons.isEmpty, summary.isEmpty {
            return .failed(reasons.joined(separator: " "), needsAccess: false)
        }
        return .done(([summary.text] + reasons).joined(separator: " ") + openNote(source))
    }

    private static func accessHelp(_ source: BrowserSource) -> String {
        source.engine == .safari
            ? "Turn on Tuff in System Settings › Privacy & Security › Full Disk Access, then try again."
            : "macOS kept Tuff out of \(source.name)’s data. Allow it when asked, or turn on Tuff under Full Disk Access, then try again."
    }

    /// Why each chosen kind that couldn't be read wasn't, and those missing only for want of the Keychain key.
    private static func problems(in bundle: ImportBundle, source: BrowserSource, chosen: Set<ImportKind>) -> (reasons: [String], denied: Set<ImportKind>) {
        let ordered = ImportKind.allCases.filter { chosen.contains($0) && bundle.problems[$0] != nil }
        // A refused Keychain key is one problem however many kinds needed it.
        let denied = ordered.filter { if case .keychainDenied? = bundle.problems[$0] { true } else { false } }
        let reasons: [String] = ordered.compactMap { kind -> String? in
            switch bundle.problems[kind] {
            case .missing: "\(kind.title): \(source.name) hasn’t saved any yet in this profile."
            case .unreadable(let why): "\(kind.title): \(why)"
            case .noAccess: "\(kind.title): no access."
            case .locked: "Passwords skipped: \(source.name)’s Primary Password wasn’t entered."
            case .keychainDenied, nil: nil
            }
        }
        return (reasons, Set(denied))
    }

    private static func deniedReason(_ kinds: Set<ImportKind>, source: BrowserSource) -> String {
        let names = ListFormatter.localizedString(byJoining: ImportKind.allCases.filter(kinds.contains).map { $0.title.lowercased() })
        return "No \(names): macOS didn’t hand over \(source.name)’s key. Import again and choose Allow when macOS asks for your login password."
    }

    private static func openNote(_ source: BrowserSource) -> String {
        guard source.engine != .safari, let id = source.bundleIDs.first,
              !NSRunningApplication.runningApplications(withBundleIdentifier: id).isEmpty else { return "" }
        return " \(source.name) is open, so changes from the last few seconds may be missing."
    }

    /// System Settings › Privacy & Security › Full Disk Access, which Safari's data needs.
    static func openFullDiskAccess() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles") {
            NSWorkspace.shared.open(url)
        }
    }

    /// WebKit yields on each write. Stop if the destination goes away between cookies.
    @MainActor
    static func applyCookies(_ cookies: [ImportedCookie], to target: Target, in state: BrowserState) async -> Int? {
        guard target.isAvailable(in: state) else { return nil }
        let store = target.profile.dataStore.httpCookieStore
        var added = 0
        for item in cookies {
            guard let cookie = item.httpCookie else { continue }
            await store.setCookie(cookie)
            guard target.isAvailable(in: state) else { return nil }
            added += 1
        }
        return added
    }
}
