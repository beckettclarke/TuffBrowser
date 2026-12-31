import AppKit
import Observation
import WebKit

/// One browser tab. The web view is created lazily and can be dropped again ("sleeping")
/// to give memory back while the tab stays in the sidebar.
@Observable
final class Tab: NSObject, Identifiable {
    let id: UUID
    var url: URL? { didSet { if url != oldValue { updateAwayFromHome() } } }
    var title: String = ""
    /// A file being dragged over the tab lists, shown where it would land (`FileDrop.swift`).
    /// It has no web view and nothing outside the window knows of it until it is dropped.
    var isDropPreview = false
    /// A name the user gave the tab in the sidebar; shown instead of the page's title.
    var customTitle: String?
    var favicon: NSImage?
    /// The site `favicon` came from, so moving within a site can keep it on show (`didCommit`).
    @ObservationIgnored var faviconHost: String?
    /// The URL of the current favicon (surfaced to extensions as `tab.favIconUrl`).
    @ObservationIgnored var faviconURL: URL?
    /// Counts icon lookups, so one that finishes late can't replace a newer icon (a page that
    /// redraws its icon, `LiveFavicon`) or land on the next page.
    @ObservationIgnored var faviconRequest = 0
    var isLoading = false
    var canGoBack = false
    var canGoForward = false
    var isPlayingAudio = false
    var isMuted = false
    /// Muted by a per-site content setting (`contentSettings.sound`), separate from the user's mute toggle.
    @ObservationIgnored private var siteMuted = false
    /// One of the page's videos is showing in a picture-in-picture window.
    var isInPictureInPicture = false
    /// The page is using the camera / microphone (shown on the tab, with a click to stop).
    /// Muted capture (`.muted`) still counts: the page holds the device.
    var cameraInUse = false
    var microphoneInUse = false
    /// WebKit's own microphone state; `microphoneInUse` also counts Tuff's speech recognition (`PageSpeech`).
    @ObservationIgnored private var webMicrophoneInUse = false
    /// Pop-ups the page tried to open that the pop-up blocker stopped (see `PopupBlocker`).
    /// Cleared when the page changes.
    var blockedPopups: [URL] = []
    /// Requests the ad blocker stopped on the page showing, as WebKit reports them (`Tab+Web`).
    /// Only the shield in the page menu reads it; it changes at most four times a second.
    private(set) var blockedRequests = 0
    @ObservationIgnored private var blockedTally = 0
    @ObservationIgnored private var blockedTallyScheduled = false
    /// The addresses counted on this page (hashed).
    @ObservationIgnored private var blockedURLs: Set<Int> = []
    #if DEBUG
    /// Main-thread time spent on WebKit's blocked-load reports, for `blockedcount` in a debug script.
    static var blockReportTime: CFTimeInterval = 0
    static var blockReports = 0
    #endif
    /// When WebKit last asked this tab's page for a new window (`createWebViewWith`): a
    /// `window.open` that returned null just after it wasn't refused (`noopener` returns null).
    @ObservationIgnored var lastWindowRequest: Date?
    /// The page is full screen (a video, the Fullscreen API).
    var isFullScreen = false
    /// False once an https page has loaded something over plain http (mixed content).
    var hasOnlySecureContent = true
    /// Mirrors `webView != nil` so views can react to wake / sleep.
    var isAwake = false
    /// The web view hasn't drawn a page yet (just opened, woken or reloaded after a crash): the card
    /// shows the loading backdrop (`Theme.loadingBackdrop`) instead of WebKit's blank white.
    /// Cleared by `pageDidPaint()`.
    var awaitingFirstPaint = false
    /// A camera, microphone, location or notification request waiting for an answer (shown as a card over the page).
    var permissionRequest: PermissionRequest?
    /// Saved logins offered under the sign-in field that has the keyboard (`PasswordAutofill`).
    var passwordSuggestions: PasswordSuggestions?
    var contactSuggestions: ContactSuggestions?
    /// Saved payment cards offered under the card field that has the keyboard (`CardAutofill`).
    var cardSuggestions: CardSuggestions?
    /// The page is being shown in another language (`PageTranslation`).
    var translation: PageTranslation?
    /// The link under the mouse, shown at the bottom of the page (see `LinkPreview`).
    var hoveredLink: URL?
    /// The colour across the top of the page (its `theme-color`, or what its header is painted
    /// with). The Seamless background fills the window with it. Only kept up while Seamless is on.
    var headerColor: NSColor?
    /// Set while the tab shows a PDF: Tuff's own viewer (`PDFViewer`) covers the page.
    var pdf: PDFViewer?
    /// Set while the tab is in reader mode: the article, shown over the page (see `Reader`).
    var reader: Reader?
    /// On-device page summary and Q&A panel (`PageAssistant.swift`).
    var pageAssistant: PageAssistant?
    /// Thumbnail snapshot captured as the tab leaves screen for horizontal tab hover previews.
    var previewImage: NSImage?
    /// Opened by ⌘T with the New Tab page on (`TabSettings.newTabPage`): it shows Tuff's mark
    /// until something is loaded in it.
    var isNewTabPage = false
    /// Hidden from the tab strip by an extension (`tabs.hide`, Firefox).
    var isHidden = false
    var showsNewTabPage: Bool { isNewTabPage && url == nil }

    /// The page a pinned / favourite tab was pinned on: where it returns to when it is
    /// "closed", or when its icon is clicked after browsing away (see `isAwayFromHome`).
    var homeURL: URL? {
        didSet {
            if homeURL != oldValue {
                homeLandingURL = nil
                updateAwayFromHome()
            }
        }
    }
    /// Where loading `homeURL` last ended up, when the site redirected it (a sign-in hop, an
    /// added `/edit`…). Counts as being home, so a redirect alone doesn't look like browsing away.
    var homeLandingURL: URL? { didSet { updateAwayFromHome() } }
    /// The navigation in flight was started by loading `homeURL`.
    @ObservationIgnored var loadingHome = false
    /// Avoids re-stripping a URL we already redirected to cleanly during the current navigation.
    @ObservationIgnored var lastCleanedNavigationURL: URL?
    @ObservationIgnored private(set) var webView: TuffWebView?
    @ObservationIgnored var lastActive = Date()
    @ObservationIgnored weak var browser: BrowserState?
    @ObservationIgnored private var observations: [NSKeyValueObservation] = []
    @ObservationIgnored private var savedInteractionState: Data?
    @ObservationIgnored private var cachedSessionState: Data?
    @ObservationIgnored private var sessionStateOnDisk = false
    @ObservationIgnored private var sessionStateNeedsWrite = false
    @ObservationIgnored private var sessionStateVersion = 0
    @ObservationIgnored private var sessionStateDirty = true {
        didSet {
            if sessionStateDirty {
                sessionStateNeedsWrite = true
                sessionStateVersion += 1
            }
        }
    }
    /// History of the web view the tab left when it crossed into or out of an extension page
    /// (see `moveToNewWebView`). WebKit can't carry history across that boundary, so Back at the
    /// start of the new view's history puts this back instead.
    @ObservationIgnored private var historyBeforeMove: (state: Any, url: URL?, skipCurrent: Bool)?
    @ObservationIgnored private var observingAudio = false
    @ObservationIgnored var pageZoom = CGFloat(AppSettings.shared.advanced.defaultZoom)
    /// Showing an extension page whose extension was not loaded yet when the tab woke up.
    @ObservationIgnored private(set) var awaitingExtension = false
    /// The extension whose configuration the web view was built from; nil for ordinary web
    /// content. WebKit confines such a web view to that extension's own pages, and keeps
    /// extension pages out of ordinary web views — see `needsNewWebView(for:)`.
    @ObservationIgnored private(set) weak var hostExtension: WKWebExtensionContext?
    /// The video in PiP went there when the tab was switched away from, so it comes back when
    /// the tab is shown again (one put there by hand stays out).
    @ObservationIgnored var enteredPictureInPictureAutomatically = false
    /// The frame holding the video in PiP, and the last subframe that played a video.
    @ObservationIgnored var pictureInPictureFrame: WKFrameInfo?
    @ObservationIgnored var mediaFrame: WKFrameInfo?
    /// The tab that opened this one (a link opened in a new tab, `window.open`, or
    /// `tabs.create({openerTabId})`). Surfaced to extensions as `openerTabId`. Weak, so it goes
    /// nil on its own if the opener is closed.
    @ObservationIgnored weak var openerTab: Tab?
    /// The tab to activate when this tab closes (`tabs.moveInSuccession`, Firefox). Weak so it
    /// clears automatically when the successor is gone.
    @ObservationIgnored weak var successorTab: Tab?
    @ObservationIgnored var readerModeRequested = false
    /// The address last reported to extensions for a same-document navigation (or the page's
    /// committed address), so WebKit's duplicate reports aren't sent twice.
    @ObservationIgnored var lastSameDocumentURL: URL?
    /// The URL of a navigation that has started but not committed yet; what extensions read as
    /// `pendingUrl` on a tab. Cleared when the load commits, fails, or the web view goes away.
    @ObservationIgnored var pendingURL: URL?
    /// Guards the one-shot recovery when WebKit delivers an empty main-frame response (cold
    /// Service Worker + redirect edge case) so it can never loop.
    @ObservationIgnored var emptyResponseRetriedURL: URL?
    /// Downloaded PDFs this tab has shown, by address (`PDFViewer.key`), so Back, Forward and
    /// waking reopen them without fetching again. Deleted when the tab closes.
    @ObservationIgnored var pdfFiles: [String: URL] = [:]
    /// The viewer is up but its placeholder page hasn't committed yet (still downloading).
    @ObservationIgnored var pdfAwaitingCommit = false
    /// The viewer stands in for the history entry the web view is on without a page committed
    /// for it (a restored session, or Back / Forward to a PDF; see `commitPDFPage`).
    @ObservationIgnored var pdfWithoutPage = false
    /// The viewer, not the web view, says what the address is (still downloading, or
    /// `pdfWithoutPage`).
    var pdfHoldsAddress: Bool { pdfAwaitingCommit || pdfWithoutPage }
    /// The PDF whose placeholder page is being committed (`commitPDFPage`).
    @ObservationIgnored var committingPDF: String?
    /// A real response arrived for the main frame since the last commit (so a commit isn't a
    /// page coming back from the back / forward cache).
    @ObservationIgnored var mainResponseSeen = false
    /// How the last main-frame navigation started (a Reload fetches a PDF again).
    @ObservationIgnored var lastMainNavigationType: WKNavigationType = .other
    /// Active rendered file kind (`.markdown`, `.json`, `.text`, `.mail`), if this tab is showing one.
    @ObservationIgnored var renderedFileKind: RenderedFileKind?
    /// True while the tab is displaying a rendered Markdown document.
    var showingMarkdown: Bool { renderedFileKind == .markdown }
    /// True while the tab is displaying a rendered Markdown, JSON, plain-text or email document.
    var showingRenderedFile: Bool { renderedFileKind != nil }
    /// URL key (`Tab.markdownKey`) and kind being committed via `loadSimulatedRequest`.
    @ObservationIgnored var committingRenderedFile: (key: String, kind: RenderedFileKind)?
    /// URL keys this tab has rendered as Markdown/JSON/text, so back/forward cache restores recognize them.
    @ObservationIgnored var renderedFileKeys: [String: RenderedFileKind] = [:]
    /// The emails this tab's pages show, by URL key: one in the back / forward list may come back.
    @ObservationIgnored var mails: [String: MailFile] = [:]
    /// The email on show, if that is what this tab's page is (`Tab+Mail`).
    var mail: MailFile? { renderedFileKind == .mail ? webView?.url.flatMap { mails[Self.markdownKey($0)] } : nil }
    /// The video on Tuff's own page, if that is what this tab shows (`Tab+Video`).
    @ObservationIgnored var video: VideoSource?
    /// Every video this tab's pages play, by URL key: one in the back / forward list may come back.
    @ObservationIgnored var videos: [String: VideoSource] = [:]
    /// URL key of the video page being committed.
    @ObservationIgnored var committingVideo: String?
    /// The video whose history entry is waiting for its page (`refillVideo`).
    @ObservationIgnored var refillingVideo: URL?
    /// In-flight remote rendered text-file download (`Tab+Markdown`).
    @ObservationIgnored var markdownDownload: MarkdownDownload?
    /// Bumped whenever a rendered-file load starts or is cancelled, ignoring stale async completions.
    @ObservationIgnored var markdownGeneration = 0
    /// Reloading a remote rendered file updates the DOM in place when possible.
    @ObservationIgnored var markdownReloadInPlace = false
    /// Page dialogs (`alert`, sign-in…) asked for while the tab was in the background, waiting
    /// to be shown when it comes to the front. Resumed with false if the page goes away first.
    @ObservationIgnored var dialogWaiters: [CheckedContinuation<Bool, Never>] = []
    /// `alert` / `confirm` / `prompt` cards the current page has shown, and whether the user
    /// asked for no more of them. Both reset when the page changes.
    @ObservationIgnored var pageDialogCount = 0
    @ObservationIgnored var pageDialogsBlocked = false
    /// The content process crashed while the tab was in the background; it reloads when shown.
    @ObservationIgnored var crashedWhileHidden = false
    /// When the content process last crashed, to stop reloading a page that keeps crashing.
    @ObservationIgnored var recentCrashes: [Date] = []
    /// A close waiting on the page's `beforeunload` (see `requestClose`), and whether its
    /// "Leave this page?" card is up.
    @ObservationIgnored var pendingClose: (() -> Void)?
    /// Receives find-in-page results (`Tab.find`); WebKit holds its find delegate weakly.
    @ObservationIgnored var findReporter: FindReporter?
    /// The certificate problem the tab's error page is about (see `CertificateErrorHandler`).
    @ObservationIgnored var certificateFailure: CertificateFailure?
    /// The http address being tried over https with no automatic fallback ("Always use secure
    /// connections"); if that fails, `HTTPSUpgrade.warningPage` goes up for it.
    @ObservationIgnored var httpsUpgradeURL: URL?
    /// The http address the "doesn't support a secure connection" page is up for (see
    /// `HTTPSWarningHandler`).
    @ObservationIgnored var httpsWarningURL: URL?
    @ObservationIgnored var beforeUnloadShowing = false
    /// The navigation WebKit was just let start, if `LeaveCheck` can find out where it leads
    /// should the page object to being left.
    @ObservationIgnored var leavingRequest: URLRequest?
    @ObservationIgnored var leaveCheck: LeaveCheck?
    /// Where the user has just agreed to leave the page for: it isn't asked about again.
    @ObservationIgnored var leaveAgreed: URL?
    /// A sign-in the page sent, to offer for saving once the page moves on (`captured`).
    @ObservationIgnored var pendingLogin: CapturedLogin?
    @ObservationIgnored var pendingLoginShowing = false
    /// Pages this tab goes to in `source` are translated too, until Show Original.
    @ObservationIgnored var keepTranslating: (source: Locale.Language, target: Locale.Language, engine: PageTranslation.Engine, site: String?)?
    /// A Google translation in progress (one on this Mac runs in `TranslationHost`).
    @ObservationIgnored var translationRun: Task<Void, Never>?
    /// Told when the translated page adds text (`PageTranslator`).
    @ObservationIgnored var translationMore: AsyncStream<Void>.Continuation?
    /// Counts the pages this tab has committed, so a translation that waited (detection, the
    /// card) can tell the page it was asked for has gone.
    @ObservationIgnored var translationPageGeneration = 0
    /// A Translate Page is working out the language or waiting on the card.
    @ObservationIgnored var translationStarting = false
    /// The address an error page of Tuff's is being put up for (`showErrorPage`), until it commits.
    @ObservationIgnored var errorPageURL: URL?
    /// The page on show is one of Tuff's error pages (can't connect, bad certificate, crashed):
    /// it stays out of History, and its title doesn't replace the real page's there.
    @ObservationIgnored var showingErrorPage = false
    /// A `tuff://` page Tuff itself is opening in this tab (see `start(_:in:)`).
    @ObservationIgnored var internalPageLoad: URL?
    /// The "Open in another app?" card is up (see `openInOtherApp`).
    @ObservationIgnored var externalAppPromptShowing = false

    private static let audioKeyPath = "_isPlayingAudio"

    @ObservationIgnored private var sessionStatePreloading = false

    private static let sessionPreloadQueue = DispatchQueue(label: "tuff.session-history.preload", qos: .userInitiated)

    /// `sessionState` is back / forward history from an earlier tab; `sessionStateStored` says
    /// its history is already in `SessionHistory/<id>.bin` and should be loaded only when used.
    init(
        id: UUID = UUID(), url: URL?, title: String = "", homeURL: URL? = nil,
        sessionState: Data? = nil, sessionStateStored: Bool = false, deferFaviconHydration: Bool = false
    ) {
        self.id = id
        self.url = url
        self.title = title
        self.homeURL = homeURL
        self.savedInteractionState = sessionState
        self.cachedSessionState = sessionState
        self.sessionStateOnDisk = sessionStateStored && sessionState == nil
        self.sessionStateNeedsWrite = sessionState != nil
        self.sessionStateDirty = false
        super.init()
        updateAwayFromHome()
        if let url {
            favicon = InternalPage.icon(for: url)
                ?? (url.isFileURL ? RenderedFileKind.of(localURL: url)?.favicon : nil)
                ?? (VideoFormat.extensions.contains(url.pathExtension.lowercased()) && url.isFileURL ? VideoFormat.favicon : nil)
                ?? FaviconStore.shared.cachedIcon(for: url)
            faviconHost = FaviconStore.siteKey(for: url)
            if favicon == nil, !deferFaviconHydration { hydrateCachedFavicon(for: url) }
        }
    }

    func applyBatchedFavicon(_ image: NSImage, for url: URL) {
        guard self.url == url, favicon == nil else { return }
        favicon = image
        faviconHost = FaviconStore.siteKey(for: url)
    }

    func updateFaviconURL(_ newURL: URL?) {
        let usable = FaviconStore.usableFavIconURL(newURL)
        guard usable != faviconURL else { return }
        faviconURL = usable
        if let usable {
            ExtensionManager.shared.didChangeFavicon(self, url: usable.absoluteString)
        }
    }

    /// Reads this sleeping tab's `SessionHistory/<id>.bin` off the main thread so switching to it
    /// won't stall `wake()` with a synchronous disk read.
    func preloadSessionStateIfNeeded() {
        guard !isAwake, sessionStateOnDisk, savedInteractionState == nil, !sessionStatePreloading else { return }
        sessionStatePreloading = true
        let tabID = id
        let version = sessionStateVersion
        Self.sessionPreloadQueue.async { [weak self] in
            let data = SessionHistory.read(tabID)
            DispatchQueue.main.async {
                guard let self else { return }
                self.sessionStatePreloading = false
                guard !self.isAwake, self.savedInteractionState == nil,
                      self.sessionStateOnDisk, self.sessionStateVersion == version else { return }
                if let data {
                    self.savedInteractionState = data
                    self.cachedSessionState = data
                } else {
                    self.sessionStateOnDisk = false
                }
            }
        }
    }

    func hydrateCachedFavicon(for url: URL) {
        let request = faviconRequest
        FaviconStore.shared.cachedIconAsync(for: url) { [weak self] image in
            guard let self, let image, self.faviconRequest == request, self.url == url else { return }
            self.favicon = image
            self.faviconHost = FaviconStore.siteKey(for: url)
        }
    }

    /// What the address pill shows: an extension's name for its own pages, else the URL's host.
    var isExtensionPage: Bool { ExtensionManager.isExtensionPage(url) }

    /// The page came over a connection that isn't encrypted: plain http (apart from this Mac's
    /// own servers), or an https page that pulled in http content.
    var isNotSecure: Bool {
        guard let url, let scheme = url.scheme?.lowercased() else { return false }
        if scheme == "http" { return !url.isLoopback }
        if scheme == "https" { return isAwake && !hasOnlySecureContent }
        return false
    }

    /// The tab's back / forward history (with scroll positions), in a form that can be saved
    /// and handed back to `init(sessionState:)`. Nil when there is nothing to keep.
    var sessionState: Data? {
        if sessionStateDirty {
            sessionStateDirty = false
            if let webView, !awaitingExtension, webView.backForwardList.currentItem != nil {
                cachedSessionState = webView.interactionState as? Data
            } else {
                cachedSessionState = savedInteractionState
            }
        }
        if cachedSessionState == nil {
            if let savedInteractionState {
                cachedSessionState = savedInteractionState
            } else if sessionStateOnDisk {
                cachedSessionState = SessionHistory.read(id)
            }
        }
        return cachedSessionState
    }

    struct SessionStateSave {
        var data: Data?
        var stored: Bool
        var version: Int
    }

    func sessionStateForSave() -> SessionStateSave {
        if sessionStateDirty { _ = sessionState }
        let data = cachedSessionState ?? savedInteractionState
        return SessionStateSave(
            data: sessionStateNeedsWrite ? data : nil,
            stored: data != nil || (sessionStateOnDisk && !sessionStateNeedsWrite),
            version: sessionStateVersion
        )
    }

    func didPersistSessionState(_ saved: SessionStateSave) {
        guard saved.version == sessionStateVersion else { return }
        sessionStateNeedsWrite = false
        sessionStateOnDisk = saved.stored
        if !isAwake {
            savedInteractionState = nil
            cachedSessionState = nil
        }
    }

    func sessionHistoryFilesRemoved() {
        sessionStateOnDisk = false
        if cachedSessionState != nil || savedInteractionState != nil { sessionStateNeedsWrite = true }
    }

    private func clearSavedInteractionState() {
        savedInteractionState = nil
        cachedSessionState = nil
        sessionStateOnDisk = false
    }

    /// A saved WebKit session would reopen the old page in place of the synced one.
    func applySyncedPage(_ url: URL, title: String) {
        guard !isAwake else { return }
        if self.url != url {
            clearSavedInteractionState()
            historyBeforeMove = nil
            sessionStateDirty = true
            previewImage = nil
            self.url = url
        }
        self.title = title
    }

    func markSessionStateDirty() { sessionStateDirty = true }

    func refreshSessionState() {
        guard webView != nil else { return }
        sessionStateDirty = true
        _ = sessionState
    }

    /// What the sidebar, command bar and window title show: the user's name for the tab, if
    /// it has one, else the page's.
    var displayTitle: String { customTitle ?? pageTitle }

    /// A pinned tab that has been browsed away from the page it was pinned on. Recomputed only
    /// when its URL inputs change, rather than in every row render.
    private(set) var isAwayFromHome = false

    private func updateAwayFromHome() {
        let away: Bool
        if let homeURL, let url {
            away = !Self.samePage(url, homeURL) && (homeLandingURL == nil || !Self.samePage(url, homeLandingURL!))
        } else {
            away = false
        }
        if isAwayFromHome != away { isAwayFromHome = away }
    }

    /// Two addresses for the same page: ignores the #fragment, a trailing slash, "www." and
    /// http vs https.
    static func samePage(_ a: URL, _ b: URL) -> Bool { a.isSamePage(as: b) }

    /// Takes a pinned tab back to the page it was pinned on.
    func returnHome() {
        guard let homeURL else { return }
        load(homeURL)
    }

    /// The page's own title (falling back to its host); what extensions see.
    var pageTitle: String {
        if !title.isEmpty { return title }
        if let url { return url.displayHost }
        return "New Tab"
    }

    // MARK: Lifecycle

    /// Creates the web view if needed and starts loading. Pass a configuration only for
    /// `window.open` popups, where WebKit requires us to use the one it hands over. `request`:
    /// what to load instead of a plain GET of `url` (its method, body and headers).
    @discardableResult
    func wake(configuration: WKWebViewConfiguration? = nil, opener: Tab? = nil, loading request: URLRequest? = nil) -> TuffWebView {
        if let webView { return webView }
        // Extension pages (options, onboarding…) only load in a web view built from that
        // extension's own configuration.
        let owner = configuration == nil ? ExtensionManager.shared.context(forPage: url) : nil
        let extensionConfiguration = (owner?.webViewConfiguration).map { ExtensionManager.extensionPageConfiguration($0) }
        extensionConfiguration.map(ExtensionCookieAccess.prepareExtensionPages)
        // Web pages use the cookies of the profile the tab belongs to.
        let store = browser?.dataStore(for: self) ?? DataStores.website
        #if DEBUG
        LaunchClock.mark("dataStore")
        #endif
        // A pop-up of a web page gets scripts and rule lists of its own, so that the blocker
        // setting them up for its site leaves its opener's alone.
        let ownUserContent = configuration != nil && opener != nil && opener?.hostExtension == nil
        if ownUserContent, let configuration { WebEngine.giveOwnUserContent(to: configuration) }
        let view = WebEngine.makeWebView(configuration: configuration ?? extensionConfiguration, dataStore: store)
        #if DEBUG
        LaunchClock.mark("webView")
        #endif

        // Any other popup's configuration is its opener's, scripts included, so the blocker
        // takes none away for either's sake.
        if let configuration, !ownUserContent { ContentBlocker.shared.share(configuration.userContentController) }
        hostExtension = configuration == nil ? owner : opener?.hostExtension
        view.tab = self
        view.navigationDelegate = self
        view.uiDelegate = self
        pageZoom = CGFloat(SiteZoom.shared.zoom(for: url, incognito: browser?.isPrivate ?? false))
        Self.applyZoomToWebView(pageZoom, to: view)
        view.customUserAgent = SiteSettings.shared.resolvedUserAgent(for: url, incognito: browser?.isPrivate ?? false)
        siteMuted = !SiteSettings.shared.soundAllowed(for: url, incognito: browser?.isPrivate ?? false)
        if isMuted || siteMuted { Self.applyMute(true, to: view) }
        webView = view
        if hostExtension == nil, browser === BrowserState.shared, browser?.isPrivate == false { ExtensionTabRules.shared.webViewMade(view, for: self) }
        observe(view)
        isAwake = true
        watchFirstPaint(view)

        if configuration == nil {
            if ExtensionManager.isExtensionPage(url), extensionConfiguration == nil {
                // The extension that owns this page has not finished loading (typical right
                // after launch). Loading now would fail; `rebuildForExtension()` is called
                // once it is ready.
                awaitingExtension = true
            } else if let state = savedInteractionState ?? (sessionStateOnDisk ? SessionHistory.read(id) : nil), !InternalPage.isInternal(url) {
                view.interactionState = state
                clearSavedInteractionState()
                sessionStateDirty = true
                // History that WebKit couldn't read back (from an older version, say) leaves
                // the view empty; fall back to the page itself.
                if view.backForwardList.currentItem == nil, let url { start(URLRequest(url: url), in: view) }
            } else if let url {
                // Tuff's own pages (tuff://history) are built fresh each time rather than put
                // back from saved history: a restored copy could come back blank.
                clearSavedInteractionState()
                loadingHome = homeURL.map { Self.samePage(url, $0) } ?? false
                start(request ?? URLRequest(url: url), in: view)
            }
        }
        return view
    }

    /// Recreates the web view with the owning extension's configuration, now that it exists.
    func rebuildForExtension() {
        guard isAwake else { return }
        // History waiting for the extension (restored at launch) is put back now.
        if !awaitingExtension { clearSavedInteractionState() }
        awaitingExtension = false
        tearDownWebView()
        wake()
        emitTabReplaced()
    }

    /// Whether `url` belongs in a different kind of web view than the current one.
    ///
    /// A web view built from an extension's configuration can only show that extension's
    /// pages: WebKit silently drops a navigation from one to a website, so a "Sign in" button
    /// on an extension's onboarding page that sends the tab to the vendor's site does nothing.
    /// The reverse holds too. Crossing that boundary takes a fresh web view.
    func needsNewWebView(for url: URL) -> Bool {
        guard webView != nil else { return false }
        if ExtensionManager.isExtensionPage(url) {
            // Not loaded (nil) is left to fail where it is, as before.
            guard let owner = ExtensionManager.shared.context(forPage: url) else { return false }
            return owner !== hostExtension
        }
        guard hostExtension != nil, let scheme = url.scheme?.lowercased() else { return false }
        return ["http", "https", "file", InternalPage.scheme].contains(scheme)
    }

    /// Continues a navigation in a new web view of the right kind. The old view's history can't
    /// come along, so it is kept aside for Back (`goBack`). `byExtension`: an extension sent the
    /// tab here (tabs.update).
    func moveToNewWebView(loading request: URLRequest, byExtension: Bool = false) {
        guard let url = request.url else { return }
        if let old = webView, !awaitingExtension, old.backForwardList.currentItem != nil {
            // An extension that sends a loading tab elsewhere is replacing that load. Stop it
            // first: saved history includes a load still in progress, and putting it back would
            // start the load again (and uBlock Origin would block it again).
            let wasLoading = old.isLoading
            let committed = old.url == old.backForwardList.currentItem?.url
            if byExtension, wasLoading { old.stopLoading() }
            // Leaving a one-page extension view (uBlock Origin's "page blocked" screen after
            // "Proceed") keeps what was there before it, so Back skips the screen.
            let throwaway = hostExtension != nil && !old.canGoBack && historyBeforeMove != nil
            if !throwaway, let state = old.interactionState {
                // If the replaced load had already reached the history (WebKit can't block it, so
                // uBlock Origin's "page blocked" often comes after the page committed), Back skips
                // it, as if it had never happened.
                let superseded = byExtension && wasLoading && old.canGoBack && committed
                // The history's current page, not `old.url`: that can be an address still
                // being navigated to (the page that got blocked, say).
                historyBeforeMove = (state, old.backForwardList.currentItem?.url ?? self.url, superseded)
            }
        }
        self.url = url
        pendingURL = url
        title = ""
        awaitingExtension = false
        clearSavedInteractionState()
        tearDownWebView()
        // The new view sends exactly the original request (method, body, headers), once.
        let view = wake(loading: request)
        canGoBack = view.canGoBack || historyBeforeMove != nil
        browser?.tabDidChange(self, properties: .URL)
        emitTabReplaced()
    }

    /// Notifies extensions listening to `webNavigation.onTabReplaced` when a tab's backing web view is swapped.
    private func emitTabReplaced() {
        let details: [String: Any] = ["timeStamp": Date().timeIntervalSince1970 * 1000]
        ExtensionEventPush.shared.emit(
            "webNavigation.onTabReplaced",
            details: details,
            tabs: ["tabId": self, "replacedTabId": self],
            allowed: { $0.hasPermission(.webNavigation) }
        )
    }

    /// After the tab moved to a profile with other cookies: a web page showing now is
    /// reloaded under that profile's store (back / forward history does not carry over).
    func moveToDataStore(_ store: WKWebsiteDataStore) {
        if let view = webView, hostExtension != nil || view.configuration.websiteDataStore === store { return }
        clearSavedInteractionState()
        historyBeforeMove = nil
        // A sleeping tab must start fresh too, even if a save or preload is still pending.
        guard webView != nil else {
            sessionStateDirty = true
            previewImage = nil
            return
        }
        tearDownWebView()
        wake()
        emitTabReplaced()
    }

    /// Drops the web view but keeps the tab. `resetToHome` is used when "closing" a pinned tab.
    func sleep(resetToHome: Bool = false) {
        let oldURL = url
        defer {
            // Extensions (tabs.onUpdated) see a pinned tab go back to its page.
            if resetToHome, url != oldURL {
                faviconURL = nil
                browser?.tabDidChange(self, properties: [.URL, .title])
            }
        }
        guard let view = webView else {
            if resetToHome, let homeURL {
                if url != homeURL { title = "" }
                url = homeURL
                clearSavedInteractionState()
                sessionStateDirty = true
                historyBeforeMove = nil
            }
            return
        }
        if resetToHome {
            clearSavedInteractionState()
            historyBeforeMove = nil
            if let homeURL {
                url = homeURL
                title = ""
            }
        } else {
            let state = view.interactionState as? Data
            savedInteractionState = state
            cachedSessionState = state
            sessionStateNeedsWrite = true
            sessionStateVersion += 1
            sessionStateDirty = false
        }
        tearDownWebView()
    }

    /// Called when the tab is closed for good.
    func tearDown() {
        clearSavedInteractionState()
        historyBeforeMove = nil
        tearDownWebView()
        PDFFiles.remove(pdfFiles.values)
        pdfFiles = [:]
    }

    /// Doing something that unloading or closing it in the background would cut short:
    /// playing sound, loading, in picture in picture, using the camera or microphone (a call
    /// with its sound off), connected to a serial port or HID device, or waiting on the user (a permission card, a page dialog, "Leave
    /// this page?").
    var isBusy: Bool {
        if isPlayingAudio || isLoading || isInPictureInPicture || permissionRequest != nil
            || !dialogWaiters.isEmpty || beforeUnloadShowing || pendingClose != nil
            || ExtensionDebugger.shared.isDebugging(self) { return true }
        if let webView, webView.cameraCaptureState != .none || webView.microphoneCaptureState != .none
            || SpeechSessions.shared.isListening(in: webView) || PageDevices.isConnected(webView) { return true }
        return false
    }

    /// What a page has typed into it and not sent yet. `fields` is text in ordinary form fields
    /// (inputs and text areas), which sleeping would lose: WebKit's saved state doesn't keep it.
    /// `editor` is only a changed rich-text editor (`[contenteditable]`): web apps like Google
    /// Docs keep theirs changed forever and save it themselves, so those tabs may still be slept
    /// after a long while.
    enum UnsavedInput: Int, Comparable {
        case none = 0, editor = 1, fields = 2
        static func < (a: Self, b: Self) -> Bool { a.rawValue < b.rawValue }
    }

    /// Whether the page has text typed into it that hasn't been sent, in any frame (cross-origin
    /// ones too). Read in a world of Tuff's own, so the page can't change the answer. A page that
    /// never answers (hung) never calls back, so it isn't unloaded behind the user's back either.
    func checkUnsavedInput(_ completion: @escaping (UnsavedInput) -> Void) {
        // A PDF form filled in or marked up here is kept like text typed into a page's fields.
        if pdf?.hasUnsavedChanges == true { completion(.fields); return }
        guard let webView, !awaitingExtension else { completion(.none); return }
        Self.checkUnsavedInput(in: webView) { [weak self, weak webView, weak browser] result in
            // An old window's idle check must never unload a page now showing in another window.
            guard let self, let webView, self.webView === webView, self.browser === browser else { return }
            completion(result)
        }
    }

    static func checkUnsavedInput(in webView: WKWebView, _ completion: @escaping (UnsavedInput) -> Void) {
        func ask(_ frame: WKFrameInfo?, _ done: @escaping (UnsavedInput) -> Void) {
            webView.evaluateJavaScript(unsavedInputScript, in: frame, in: WebEngine.scriptWorld) { result in
                if case .success(let value) = result, let n = value as? Int { done(UnsavedInput(rawValue: n) ?? .none) }
                else { done(.none) }
            }
        }
        webView.allFrames { frames in
            let frames: [WKFrameInfo?] = frames ?? [nil]
            var worst = UnsavedInput.none
            var left = frames.count
            for frame in frames {
                ask(frame) { found in
                    worst = max(worst, found)
                    left -= 1
                    if left == 0 { completion(worst) }
                }
            }
        }
    }

    private static let unsavedInputTrackingScript = ExtensionContentScripts.makeScript(
        source: contentEditableTrackingSource, time: .atDocumentStart, mainFrameOnly: false,
        include: WebEngine.webAndFileURLPatterns, exclude: [], world: WebEngine.scriptWorld
    )

    static func installUnsavedInputTracking(into controller: WKUserContentController) {
        controller.addUserScript(unsavedInputTrackingScript)
    }

    private static let contentEditableTrackingSource = """
    (() => {
      const initial = new WeakMap(), dirty = new WeakSet();
      const fastTextOf = (el) => ((el.textContent || '').replace(/[\\u200B-\\u200D\\uFEFF]/g, '').trim());
      const visibleTextOf = (el) => ((el.innerText || el.textContent || '').replace(/[\\u200B-\\u200D\\uFEFF]/g, '').trim());
      // Runs in every frame, on each keystroke and focus change. `isContentEditable` can bring style up to date,
      // so it is only asked inside a [contenteditable] (the only kind `unsavedInputScript` looks
      // at); text fields, the usual target, leave at once. Never read `innerText` while typing:
      // it forces a synchronous layout/reflow on every keystroke.
      const editor = (target) => {
        if (!(target instanceof Element) || target instanceof HTMLInputElement || target instanceof HTMLTextAreaElement) return null;
        if (document.designMode === 'on') return document.body;
        if (!target.closest('[contenteditable]')) return null;
        let el = target;
        while (el && !el.isContentEditable) el = el.parentElement;
        return el && el.isContentEditable ? el : null;
      };
      const remember = (event) => {
        const el = editor(event.target);
        if (el && !initial.has(el)) initial.set(el, fastTextOf(el));
      };
      document.addEventListener('focusin', remember, true);
      document.addEventListener('beforeinput', remember, true);
      document.addEventListener('input', (event) => {
        const el = editor(event.target);
        if (el) dirty.add(el);
      }, true);
      Object.defineProperty(window, '__tuffContentEditableDirty', {
        value: (el) => {
          if (!dirty.has(el)) return false;
          const current = fastTextOf(el);
          // Empty editors (e.g., a chat composer after pressing Enter) have no unsaved text even if
          // frameworks like Slate/ProseMirror leave empty wrapper markup that differs from initial HTML.
          if (current.length === 0 || (initial.has(el) && current === initial.get(el))) return false;
          return visibleTextOf(el).length > 0;
        }
      });
    })()
    """

    static let unsavedInputScript = """
    (() => {
      const skip = new Set(['hidden', 'submit', 'button', 'reset', 'image', 'file', 'checkbox', 'radio', 'range', 'color', 'search']);
      for (const el of document.querySelectorAll('textarea, input')) {
        if (skip.has((el.type || '').toLowerCase()) || el.disabled || el.readOnly) continue;
        const role = (el.getAttribute('role') || '').toLowerCase();
        if (role === 'searchbox' || role === 'combobox' || el.closest('[role="search"]')) continue;
        if (el.value && el.value.trim().length > 0 && el.value !== el.defaultValue) return 2;
      }
      for (const el of document.querySelectorAll('[contenteditable]')) {
        if (el.isContentEditable && window.__tuffContentEditableDirty && window.__tuffContentEditableDirty(el)) return 1;
      }
      // A frame in design mode (older rich-text editors) is one editor.
      if (document.designMode === 'on' && document.body && window.__tuffContentEditableDirty
          && window.__tuffContentEditableDirty(document.body)) return 1;
      return 0;
    })()
    """

    /// Answers the pending permission request.
    func resolvePermission(granted: Bool?, remember: Bool = false) {
        guard let request = permissionRequest else { return }
        permissionRequest = nil
        request.respond(granted, remember)
    }

    /// Asks the page whether it can close, then runs `close`. WebKit runs the page's
    /// `beforeunload` handlers (`_tryClose`); a page with unsaved changes shows the "Leave this
    /// page?" card, and `close` runs only if the user leaves. A page that doesn't answer quickly
    /// (a busy or hung process) is closed anyway.
    func requestClose(then close: @escaping () -> Void) {
        guard pendingClose == nil else { return }
        let selector = NSSelectorFromString("_tryClose")
        guard let webView, !awaitingExtension, webView.responds(to: selector),
              let imp = webView.method(for: selector) else { close(); return }
        pendingClose = close
        typealias Fn = @convention(c) (AnyObject, Selector) -> Bool
        if unsafeBitCast(imp, to: Fn.self)(webView, selector) {
            finishClose()
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
            guard let self, self.pendingClose != nil, !self.beforeUnloadShowing else { return }
            self.finishClose()
        }
    }

    /// The page agreed to close (`webViewDidClose`), or didn't answer in time.
    func finishClose() {
        let close = pendingClose
        pendingClose = nil
        close?()
    }

    /// Called whenever the tab comes to the front: shows the dialogs its page asked for while it
    /// was in the background, and reloads a page whose process crashed meanwhile.
    func didBecomeVisible() {
        if crashedWhileHidden {
            crashedWhileHidden = false
            webView?.reload()
        }
        let waiters = dialogWaiters
        dialogWaiters.removeAll()
        waiters.forEach { $0.resume(returning: true) }
    }

    /// One more request blocked on this page.
    func countBlockedRequest(_ url: URL) {
        // Each list that blocks a load reports it, and a script's preload is a second
        // load of the same address: count each address once per page.
        if blockedURLs.count >= 4096 { blockedURLs.removeAll(keepingCapacity: true) }
        guard blockedURLs.insert(url.absoluteString.hashValue).inserted else { return }
        blockedTally += 1
        guard !blockedTallyScheduled else { return }
        blockedTallyScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
            guard let self else { return }
            self.blockedTallyScheduled = false
            if self.blockedRequests != self.blockedTally { self.blockedRequests = self.blockedTally }
        }
    }

    /// A new page: nothing blocked on it yet.
    func resetBlockedRequests() {
        blockedTally = 0
        blockedURLs.removeAll()
        if blockedRequests != 0 { blockedRequests = 0 }
    }

    private func tearDownWebView() {
        resetBlockedRequests()
        if savedInteractionState == nil {
            cachedSessionState = nil
            sessionStateDirty = true
        }
        resolvePermission(granted: nil)
        if let webView { SpeechSessions.shared.stopAll(in: webView) }
        // Dialogs still waiting for the tab to be shown are answered "Cancel".
        let waiters = dialogWaiters
        dialogWaiters.removeAll()
        waiters.forEach { $0.resume(returning: false) }
        pageDialogCount = 0
        pageDialogsBlocked = false
        crashedWhileHidden = false
        closePDF()
        cancelPendingMarkdown()
        renderedFileKind = nil
        committingRenderedFile = nil
        mails.removeAll()
        forgetVideos()
        closeReader(focus: false)
        if isFullScreen { FullScreenBanner.shared.hide(for: self) }
        cameraInUse = false
        microphoneInUse = false
        isFullScreen = false
        guard let view = webView else { return }
        cancelLeaveCheck()
        leavingRequest = nil
        leaveAgreed = nil
        observations.removeAll()
        if observingAudio {
            view.removeObserver(self, forKeyPath: Self.audioKeyPath)
            observingAudio = false
        }
        ExtensionDebugger.shared.webViewWillTearDown(view)
        ExtensionExternalMessaging.shared.pageGone(view)
        ExtensionContentScripts.shared.pageGone(view)
        ExtensionMenus.shared.pageGone(view)
        WebNotifications.pageGone(view)
        PageDevices.pageGone(view)
        view.removeFromSuperview()
        WebEngine.closeWebView(view)
        webView = nil
        pageAssistant = nil
        previewImage = nil
        isAwake = false
        awaitingFirstPaint = false
        isLoading = false
        isPlayingAudio = false
        isInPictureInPicture = false
        PictureInPicturePanel.shared.detachTab(self)
        hasOnlySecureContent = true
        enteredPictureInPictureAutomatically = false
        pictureInPictureFrame = nil
        mediaFrame = nil
        hoveredLink = nil
        pendingURL = nil
        emptyResponseRetriedURL = nil
        headerColor = nil
        canGoBack = false
        canGoForward = false
    }

    /// Captures a lightweight thumbnail of the page as it leaves the screen for horizontal tab
    /// hover previews. No-op for sleeping tabs or tiny/offscreen views.
    func capturePreviewSnapshot() {
        guard isAwake, let webView, webView.bounds.width >= 40, webView.bounds.height >= 40 else { return }
        let config = WKSnapshotConfiguration()
        config.snapshotWidth = 240
        captureSnapshot(configuration: config) { [weak self] image, _ in
            guard let self, let image else { return }
            self.previewImage = image
        }
    }

    private func observe(_ view: TuffWebView) {
        observations = [
            view.observe(\.title, options: [.new]) { [weak self] view, _ in
                guard let self else { return }
                let t = view.title ?? ""
                if !t.isEmpty, t != self.title {
                    self.title = t
                    self.browser?.tabDidChange(self, properties: .title)
                    if let u = self.url, let scheme = u.scheme, scheme == "http" || scheme == "https" {
                        // Incognito pages stay out of History, and extensions never hear of them.
                        if self.browser?.isPrivate == false, !self.showingErrorPage {
                            HistoryStore.shared.updateTitle(url: u, title: t, profileID: self.browser?.profile(containing: self)?.id)
                            ExtensionEventPush.shared.emit("history.onTitleChanged", args: [["url": u.absoluteString, "title": t]])
                        }
                    }
                }
            },
            view.observe(\.url, options: [.new]) { [weak self] view, _ in
                guard let self, let u = view.url else { return }
                // A PDF still downloading keeps its own address showing; the web view is
                // back on the page the link was on until the PDF's page commits.
                if self.pdfHoldsAddress { return }
                if u != self.url {
                    self.url = u
                    self.browser?.tabDidChange(self, properties: .URL)
                    // A single-page app changes its address without finishing a load.
                    if !view.isLoading { self.refreshHeaderColor(after: 0.4) }
                    ExtensionStoreBridge.addressChanged(in: view)
                }
            },
            view.observe(\.themeColor, options: [.new]) { [weak self] _, _ in
                self?.refreshHeaderColor()
            },
            view.observe(\.isLoading, options: [.new]) { [weak self] view, _ in
                self?.updateLoading(view)
            },
            view.observe(\.canGoBack, options: [.new]) { [weak self] view, _ in
                guard let self else { return }
                self.canGoBack = view.canGoBack || self.historyBeforeMove != nil
            },
            view.observe(\.canGoForward, options: [.new]) { [weak self] view, _ in
                self?.canGoForward = view.canGoForward
            },
            view.observe(\.hasOnlySecureContent, options: [.initial, .new]) { [weak self] view, _ in
                self?.hasOnlySecureContent = view.hasOnlySecureContent
            },
            view.observe(\.cameraCaptureState, options: [.initial, .new]) { [weak self] view, _ in
                let inUse = view.cameraCaptureState != .none
                DispatchQueue.main.async { if self?.cameraInUse != inUse { self?.cameraInUse = inUse } }
            },
            view.observe(\.microphoneCaptureState, options: [.initial, .new]) { [weak self] view, _ in
                let inUse = view.microphoneCaptureState != .none
                DispatchQueue.main.async {
                    self?.webMicrophoneInUse = inUse
                    self?.speechStateChanged()
                }
            },
            view.observe(\.fullscreenState, options: [.new]) { [weak self] view, _ in
                let state = view.fullscreenState
                DispatchQueue.main.async { self?.fullscreenStateChanged(state, in: view) }
            },
        ]
        if view.responds(to: NSSelectorFromString(Self.audioKeyPath)) {
            view.addObserver(self, forKeyPath: Self.audioKeyPath, options: [.new], context: nil)
            observingAudio = true
        }
    }

    /// The microphone indicator: WebKit's capture, or Tuff's speech recognition listening here.
    func speechStateChanged() {
        let inUse = webMicrophoneInUse || (webView.map { SpeechSessions.shared.isListening(in: $0) } ?? false)
        if microphoneInUse != inUse { microphoneInUse = inUse }
    }

    /// Shows "{site} is full screen" once the page has the screen, and takes it down when the
    /// page leaves (or the tab goes away while full screen).
    private func fullscreenStateChanged(_ state: WKWebView.FullscreenState, in view: WKWebView) {
        let full = state == .inFullscreen || state == .enteringFullscreen
        if isFullScreen != full { isFullScreen = full }
        switch state {
        case .inFullscreen:
            let site = (url ?? view.url).map { $0.displayHost } ?? "This page"
            FullScreenBanner.shared.show(for: self, site: site.isEmpty ? "This page" : site, on: view.window?.screen)
        case .exitingFullscreen, .notInFullscreen:
            FullScreenBanner.shared.hide(for: self)
        default:
            break
        }
    }

    /// What VoiceOver reads for the tab's row or tile: its name and anything going on in it.
    var accessibilityDescription: String {
        var parts = [displayTitle.isEmpty ? (url?.displayHost ?? "New Tab") : displayTitle]
        if cameraInUse || microphoneInUse { parts.append(cameraInUse ? "using camera" : "using microphone") }
        if isMuted { parts.append("muted") } else if isPlayingAudio { parts.append("playing audio") }
        if !isAwake { parts.append("unloaded") }
        return parts.joined(separator: ", ")
    }

    /// Stops the page's camera and microphone (the indicator's click). The page sees its
    /// tracks end, as when the user stops sharing in Chrome or Safari.
    func stopCapture() {
        guard let webView else { return }
        SpeechSessions.shared.stopAll(in: webView)
        if webView.cameraCaptureState != .none { webView.setCameraCaptureState(.none, completionHandler: nil) }
        if webView.microphoneCaptureState != .none { webView.setMicrophoneCaptureState(.none, completionHandler: nil) }
    }

    /// Pauses or resumes the camera and microphone without ending them (WebKit's `.muted`).
    func setCaptureMuted(_ muted: Bool) {
        guard let webView else { return }
        let state: WKMediaCaptureState = muted ? .muted : .active
        SpeechSessions.shared.setMuted(muted, in: webView)
        if webView.cameraCaptureState != .none { webView.setCameraCaptureState(state, completionHandler: nil) }
        if webView.microphoneCaptureState != .none { webView.setMicrophoneCaptureState(state, completionHandler: nil) }
    }

    var captureMuted: Bool {
        guard let webView else { return false }
        let states = [webView.cameraCaptureState, webView.microphoneCaptureState].filter { $0 != .none }
        let speech = SpeechSessions.shared.isListening(in: webView)
        if states.isEmpty { return speech && SpeechSessions.shared.isMuted(in: webView) }
        return states.allSatisfy { $0 == .muted } && (!speech || SpeechSessions.shared.isMuted(in: webView))
    }

    /// Loading is the web view's, or finding out where a link leads (`LeaveCheck`).
    func updateLoading(_ view: WKWebView? = nil) {
        let loading = (view ?? webView)?.isLoading ?? false || leaveCheck != nil || pdf?.phase == .downloading
        guard isLoading != loading else { return }
        isLoading = loading
        browser?.tabDidChange(self, properties: .loading)
    }

    func cancelLeaveCheck() {
        guard let check = leaveCheck else { return }
        leaveCheck = nil
        check.cancel()
        updateLoading()
    }

    override func observeValue(
        forKeyPath keyPath: String?, of object: Any?, change: [NSKeyValueChangeKey: Any]?, context: UnsafeMutableRawPointer?
    ) {
        guard keyPath == Self.audioKeyPath else { return }
        let playing = (change?[.newKey] as? Bool) ?? false
        DispatchQueue.main.async { [weak self] in
            guard let self, self.isPlayingAudio != playing else { return }
            self.isPlayingAudio = playing
            self.browser?.tabDidChange(self, properties: .playingAudio)
        }
    }

    // MARK: Navigation

    func load(_ url: URL, byExtension: Bool = false) {
        if needsNewWebView(for: url) {
            moveToNewWebView(loading: URLRequest(url: url), byExtension: byExtension)
            return
        }
        self.url = url
        pendingURL = url
        emptyResponseRetriedURL = nil
        clearSavedInteractionState()
        loadingHome = homeURL.map { Self.samePage(url, $0) } ?? false
        if let webView {
            start(URLRequest(url: url), in: webView)
        } else {
            wake()
        }
    }

    /// Loads a request Tuff itself asked for. Tuff's own pages (`tuff://`) only open this way:
    /// the navigation policy turns away a website that sends a tab or pop-up to one.
    private func start(_ request: URLRequest, in view: WKWebView) {
        internalPageLoad = InternalPage.isInternal(request.url) ? request.url : nil
        view.load(request)
    }

    func reload(fromOrigin: Bool = false) {
        emptyResponseRetriedURL = nil
        guard let webView else { wake(); return }
        // A PDF fetches itself again, without a new history entry (its marks kept or let go first).
        if let pdf {
            guard pdf.hasUnsavedChanges else { pdf.reload(using: webView); return }
            Task { @MainActor [weak self] in
                guard await pdf.askToKeepChanges("reload it"), let self, self.pdf === pdf else { return }
                self.reload(fromOrigin: fromOrigin)
            }
            return
        }
        // A rendered Markdown / JSON / plain-text page re-reads from disk (or origin) and updates in place.
        if showingRenderedFile {
            reloadMarkdown(in: webView)
            return
        }
        if webView.url == nil, let url {
            start(URLRequest(url: url), in: webView)
        } else if fromOrigin {
            webView.reloadFromOrigin()
        } else {
            webView.reload()
        }
    }

    func stop() {
        if let pdf, pdf.phase == .downloading {
            pdf.cancelDownload()
            if pdfAwaitingCommit { dropPendingPDF() } else { pdf.phase = .failed("Loading was stopped.") }
            return
        }
        cancelPendingMarkdown()
        if leaveCheck != nil {
            cancelLeaveCheck()
            pendingURL = nil
        }
        webView?.stopLoading()
    }

    func goBack() {
        // Back while a PDF is still coming in: stay on the page the link was on.
        if pdfAwaitingCommit {
            dropPendingPDF()
            return
        }
        if let webView, webView.canGoBack {
            // Skips an extra entry for the same PDF (one restored with the session has two).
            if let pdf, let back = webView.backForwardList.backItem, PDFViewer.key(back.url) == PDFViewer.key(pdf.url),
               let earlier = webView.backForwardList.backList.last(where: { PDFViewer.key($0.url) != PDFViewer.key(pdf.url) }) {
                webView.go(to: earlier)
                return
            }
            webView.goBack()
            return
        }
        // At the start of this web view's history: back to the one the tab came from.
        returnToHistoryBeforeMove()
    }

    /// Puts back the web view (and history) the tab had before `moveToNewWebView`.
    private func returnToHistoryBeforeMove() {
        guard let previous = historyBeforeMove else { return }
        historyBeforeMove = nil
        if let url = previous.url { self.url = url }
        title = ""
        awaitingExtension = false
        let state = previous.state as? Data
        savedInteractionState = state
        cachedSessionState = state
        sessionStateOnDisk = false
        sessionStateNeedsWrite = true
        sessionStateVersion += 1
        sessionStateDirty = false
        tearDownWebView()
        let view = wake()
        if previous.skipCurrent, view.canGoBack { view.goBack() }
        browser?.tabDidChange(self, properties: .URL)
    }

    func goForward() {
        guard let webView else { return }
        if let pdf, let next = webView.backForwardList.forwardItem, PDFViewer.key(next.url) == PDFViewer.key(pdf.url),
           let later = webView.backForwardList.forwardList.first(where: { PDFViewer.key($0.url) != PDFViewer.key(pdf.url) }) {
            webView.go(to: later)
            return
        }
        webView.goForward()
    }

    /// One page in the menu Back / Forward show when held down.
    struct HistoryStep {
        let title: String
        let url: URL
        /// Nil for the page the tab had before it moved to a new web view (`historyBeforeMove`).
        fileprivate let item: WKBackForwardListItem?
    }

    /// The pages Back (or Forward) goes through, nearest first. Extra entries for the PDF on show
    /// are left out, as `goBack` / `goForward` skip them.
    func historySteps(forward: Bool) -> [HistoryStep] {
        if pdfAwaitingCommit { return [] }
        var steps: [HistoryStep] = []
        if let list = webView?.backForwardList {
            let items = forward ? list.forwardList : list.backList.reversed()
            let pdfKey = pdf.map { PDFViewer.key($0.url) }
            for item in items where pdfKey == nil || PDFViewer.key(item.url) != pdfKey {
                steps.append(HistoryStep(title: item.title ?? "", url: item.url, item: item))
            }
        }
        if !forward, let previous = historyBeforeMove, let url = previous.url {
            steps.append(HistoryStep(title: "", url: url, item: nil))
        }
        return steps
    }

    /// Goes straight to a page from `historySteps`.
    func go(to step: HistoryStep) {
        if let item = step.item {
            webView?.go(to: item)
        } else {
            returnToHistoryBeforeMove()
        }
    }

    /// The page zoom levels ⌘+ / ⌘- step through, as in Safari and Chrome.
    static let zoomSteps: [CGFloat] = [0.3, 0.5, 0.67, 0.75, 0.8, 0.9, 1, 1.1, 1.25, 1.5, 1.75, 2, 2.5, 3, 4]

    /// The next zoom level up or down from `zoom`. A level between steps (set by an extension,
    /// or saved by an older Tuff that multiplied by 1.1) goes to the nearest step that way.
    static func zoomStep(from zoom: CGFloat, up: Bool) -> CGFloat {
        if up { return zoomSteps.first { $0 > zoom + 0.005 } ?? zoomSteps[zoomSteps.count - 1] }
        return zoomSteps.last { $0 < zoom - 0.005 } ?? zoomSteps[0]
    }

    /// How `tabs.setZoomSettings` configures zoom for this tab.
    enum ZoomMode: String { case automatic, manual, disabled }
    enum ZoomScope: String { case perOrigin = "per-origin", perTab = "per-tab" }

    @ObservationIgnored var zoomMode: ZoomMode = .automatic
    @ObservationIgnored var zoomScope: ZoomScope = .perOrigin

    var zoomSettingsDictionary: [String: Any] {
        [
            "mode": zoomMode.rawValue,
            "scope": zoomScope.rawValue,
            "defaultZoomFactor": SiteZoom.defaultZoom,
        ]
    }

    func setZoomSettings(mode: String?, scope: String?) throws {
        let nextMode: ZoomMode
        if let mode {
            guard let parsed = ZoomMode(rawValue: mode) else {
                throw NSError(domain: "Tuff.Tabs", code: 1, userInfo: [NSLocalizedDescriptionKey: "Invalid zoom mode '\(mode)'."])
            }
            nextMode = parsed
        } else {
            nextMode = .automatic
        }
        let nextScope: ZoomScope
        if let scope {
            guard let parsed = ZoomScope(rawValue: scope) else {
                throw NSError(domain: "Tuff.Tabs", code: 1, userInfo: [NSLocalizedDescriptionKey: "Invalid zoom scope '\(scope)'."])
            }
            nextScope = parsed
        } else {
            nextScope = nextMode == .manual ? .perTab : .perOrigin
        }
        if nextMode == .manual && nextScope == .perOrigin {
            throw NSError(domain: "Tuff.Tabs", code: 1, userInfo: [NSLocalizedDescriptionKey: "Manual zoom mode requires per-tab scope."])
        }
        zoomMode = nextMode
        zoomScope = nextScope
        if nextMode == .disabled {
            applyZoom(CGFloat(SiteZoom.defaultZoom))
        } else if nextMode == .automatic && nextScope == .perOrigin {
            applySiteZoom()
        }
    }

    /// Zooms the page and remembers it for the site (or keeps it per-tab when `zoomScope == .perTab`).
    func setZoom(_ zoom: CGFloat) {
        if zoomMode == .disabled {
            applyZoom(CGFloat(SiteZoom.defaultZoom))
            return
        }
        let level = max(0.3, min(4, zoom))
        applyZoom(level)
        guard zoomMode == .automatic, zoomScope == .perOrigin else { return }
        let incognito = browser?.isPrivate ?? false
        SiteZoom.shared.set(Double(level), for: url, incognito: incognito)
        guard let key = SiteZoom.key(for: url) else { return }
        for state in BrowserState.all where state.isPrivate == incognito {
            for tab in state.allTabs where tab !== self && tab.zoomMode == .automatic && tab.zoomScope == .perOrigin && SiteZoom.key(for: tab.url) == key {
                tab.applyZoom(level)
            }
        }
    }

    /// Puts the page at its site's remembered zoom. Called on every committed navigation:
    /// a new site has its own level, and WebKit can drop the zoom when a load moves the page
    /// to a new web process.
    func applySiteZoom() {
        switch zoomMode {
        case .disabled:
            applyZoom(CGFloat(SiteZoom.defaultZoom))
        case .manual:
            if let webView, webView.pageZoom != pageZoom { webView.pageZoom = pageZoom }
        case .automatic:
            if zoomScope == .perTab {
                if let webView, webView.pageZoom != pageZoom { webView.pageZoom = pageZoom }
            } else {
                applyZoom(CGFloat(SiteZoom.shared.zoom(for: url, incognito: browser?.isPrivate ?? false)))
            }
        }
    }

    private func applyZoom(_ level: CGFloat) {
        let old = pageZoom
        let changed = level != pageZoom
        pageZoom = level
        if let webView { Self.applyZoomToWebView(level, to: webView) }
        guard changed else { return }
        browser?.tabDidChange(self, properties: .zoomFactor)
        // WebKit has no tabs.onZoomChange; Tuff sends it with the tab's zoom settings.
        ExtensionEventPush.shared.emit("tabs.onZoomChange", details: [
            "oldZoomFactor": Double(old), "newZoomFactor": Double(level),
            "zoomSettings": zoomSettingsDictionary,
        ], tabs: ["tabId": self])
    }

    /// Applies either full-page zoom (`pageZoom`) or WebKit's text-only zoom (`_setTextZoomFactor:`)
    /// according to `AppSettings.shared.advanced.textOnlyZoom`.
    static func applyZoomToWebView(_ level: CGFloat, to webView: WKWebView) {
        let textOnly = AppSettings.shared.advanced.textOnlyZoom
        let textZoomSel = NSSelectorFromString("_setTextZoomFactor:")
        if textOnly, webView.responds(to: textZoomSel), let imp = webView.method(for: textZoomSel) {
            if webView.pageZoom != 1 { webView.pageZoom = 1 }
            typealias Fn = @convention(c) (AnyObject, Selector, Double) -> Void
            unsafeBitCast(imp, to: Fn.self)(webView, textZoomSel, Double(level))
        } else {
            if webView.responds(to: textZoomSel), let imp = webView.method(for: textZoomSel) {
                typealias Fn = @convention(c) (AnyObject, Selector, Double) -> Void
                unsafeBitCast(imp, to: Fn.self)(webView, textZoomSel, 1.0)
            }
            if webView.pageZoom != level { webView.pageZoom = level }
        }
    }

    /// Mutes or unmutes the tab. A sleeping tab remembers it and is muted again when it wakes.
    func setMuted(_ muted: Bool) {
        guard muted != isMuted else { return }
        isMuted = muted
        if let webView { Self.applyMute(isMuted || siteMuted, to: webView) }
        browser?.tabDidChange(self, properties: .muted)
    }

    /// Re-evaluates the per-site sound setting (`contentSettings.sound`) for this tab's current page.
    func applySiteSound() {
        let shouldMute = !SiteSettings.shared.soundAllowed(for: url, incognito: browser?.isPrivate ?? false)
        guard shouldMute != siteMuted else { return }
        siteMuted = shouldMute
        if let webView { Self.applyMute(isMuted || siteMuted, to: webView) }
    }

    /// WebKit has no public per-page mute; `_setPageMuted:` takes a bitmask (1 = audio). The
    /// page keeps it across navigations, but a new web view (waking, a profile or extension-page
    /// move) starts unmuted.
    fileprivate static func applyMute(_ muted: Bool, to webView: WKWebView) {
        let selector = NSSelectorFromString("_setPageMuted:")
        guard webView.responds(to: selector), let imp = webView.method(for: selector) else { return }
        typealias Fn = @convention(c) (AnyObject, Selector, Int) -> Void
        unsafeBitCast(imp, to: Fn.self)(webView, selector, muted ? 1 : 0)
    }

    func showInspector() {
        guard let webView else { return }
        let getter = NSSelectorFromString("_inspector")
        guard webView.responds(to: getter),
              let inspector = webView.perform(getter)?.takeUnretainedValue() as? NSObject else { return }
        let show = NSSelectorFromString("show")
        if inspector.responds(to: show) { inspector.perform(show) }
    }
}
