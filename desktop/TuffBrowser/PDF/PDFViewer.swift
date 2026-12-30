import AppKit
import Observation
import PDFKit
import Quartz
import QuickLookThumbnailing
import SwiftUI
import UniformTypeIdentifiers
import WebKit

/// Tuff's own PDF viewer for one tab, used in place of WebKit's.
///
/// Built to stay cheap on very large documents (800+ pages):
/// - The page's network response is turned into a `WKDownload` that streams straight to a
///   temporary file, so the bytes are fetched once and never held in memory. WebKit never builds
///   its own PDF viewer for the page (which would keep a second full copy in the web process).
/// - `PDFDocument(url:)` reads that file lazily; PDFKit only decodes and draws the pages that
///   are on screen.
/// - Thumbnails are drawn off the main thread, only for rows that scroll into view, into a
///   size-capped cache (`PDFThumbnailCache`).
/// - Search runs incrementally (`beginFindString`), and the outline only expands what is opened.
/// - Download / export copy from the file already on disk; nothing is fetched again.
///
/// The tab still navigates normally: once the file is in, a tiny placeholder page is committed at
/// the PDF's address (`Tab.commitPDFPage`), so history, the address bar and Back all behave.
///
/// Office documents (`DocumentFormat`, anything but a PDF) come in the same way and are shown by
/// Quick Look (`quickLook`) under a smaller toolbar; the PDF-only features stay off for them.
@Observable
final class PDFViewer: NSObject {
    enum Phase: Equatable { case downloading, ready, locked, failed(String) }
    enum ZoomMode: Equatable { case auto, pageFit, pageWidth, custom }
    enum ScrollMode: String, CaseIterable { case page, vertical, horizontal }
    enum Spreads: String, CaseIterable { case none, odd, even }
    /// `markup`: a text selection made becomes a highlight (or underline, or strikethrough), and
    /// a click on one takes it off (`PDFMarkup.swift`). `note`: a click puts a note there (`PDFNotes.swift`).
    enum Tool { case select, hand, markup, note }
    enum SidebarPane { case pages, outline }
    enum Dropdown: Hashable { case zoom, more, markup, signature }

    /// The PDF's address as the tab shows it (a `#page=` fragment included).
    let url: URL
    let format: DocumentFormat
    var filename: String
    var phase: Phase = .downloading {
        didSet {
            if (oldValue == .downloading) != (phase == .downloading) { tab?.updateLoading() }
        }
    }
    var receivedBytes: Int64 = 0
    var expectedBytes: Int64 = -1
    private(set) var document: PDFDocument?
    /// The document's own title, when it has one.
    private(set) var documentTitle: String?
    var pageIndex = 0
    var pageCount = 0
    var scale: CGFloat = 1
    var zoomMode: ZoomMode = .auto
    var scrollMode: ScrollMode = .vertical
    var spreads: Spreads = .none
    var tool: Tool = .select
    var sidebarVisible: Bool {
        didSet { UserDefaults.standard.set(sidebarVisible, forKey: Self.sidebarKey) }
    }
    var sidebarPane: SidebarPane = .pages
    var dropdown: Dropdown?
    /// Pages picked in the sidebar (⌘ / ⇧-click) for exporting.
    var selectedPages: Set<Int> = []
    /// Bumped when pages are rotated, so thumbnails redraw.
    var rotationGeneration = 0
    var hasOutline = false

    // Markup (`PDFMarkup.swift`)
    var markupStyle: MarkupStyle {
        didSet { UserDefaults.standard.set(markupStyle.rawValue, forKey: Self.markupStyleKey) }
    }
    var markupColor: MarkupColor {
        didSet { UserDefaults.standard.set(markupColor.rawValue, forKey: Self.markupColorKey) }
    }
    /// Marks made (and not undone) since the PDF opened, against `savedEdits`: unsaved while they differ.
    var edits = 0
    @ObservationIgnored var savedEdits = 0
    /// Undo for marks, the viewer's own so ⌘Z in one PDF never reaches into another tab's.
    @ObservationIgnored let marks = UndoManager()
    /// The user has been told a signed PDF's signature won't match once marked, and went on.
    @ObservationIgnored var markingAllowed = false
    /// Save / Don't Save is on screen for this PDF (a second ⌘W doesn't ask again).
    @ObservationIgnored var askingToKeep = false
    /// Bumped when the saved signature is deleted, so the signature menu shows it gone.
    var signatureGeneration = 0

    // Find
    private(set) var findQuery = ""
    private(set) var matchCount = 0
    private(set) var matchIndex: Int?
    private(set) var searching = false

    @ObservationIgnored let view = TuffPDFView()
    /// Shows an office document; nil for a PDF.
    @ObservationIgnored let quickLook: TuffQuickLookView?
    /// Shows a picture (`DocumentFormat.image`); nil otherwise.
    @ObservationIgnored private(set) var image: ImageViewer?
    @ObservationIgnored weak var tab: Tab?
    /// The file the document is read from (a temporary download, or a local file).
    @ObservationIgnored private(set) var fileURL: URL?
    @ObservationIgnored let thumbnails = PDFThumbnailCache()
    @ObservationIgnored private var download: WKDownload?
    @ObservationIgnored private var destination: URL?
    @ObservationIgnored private var progressObservation: NSKeyValueObservation?
    @ObservationIgnored private var observers: [NSObjectProtocol] = []
    @ObservationIgnored private var matches: [PDFSelection] = []
    @ObservationIgnored private var highlightWork: DispatchWorkItem?
    @ObservationIgnored private var applyingZoom = false
    @ObservationIgnored private var presentation: PDFPresentation?
    /// Where to go once the document is open (`#page=N`, or the page a reload was on).
    @ObservationIgnored private var initialPage: Int?
    /// Called with the downloaded file, or nil when the download failed.
    @ObservationIgnored var onDownloaded: ((URL?) -> Void)?
    /// The PDF is a form (it has an AcroForm), so what's typed into it may need keeping.
    @ObservationIgnored private var isForm = false
    /// The form's values from just before the user first reached for a field, to tell whether
    /// anything was filled in (`formChanged`). Nil until then.
    @ObservationIgnored var formSnapshot: [String]?
    /// The password that unlocked the document, to protect a filled-in copy with it again.
    @ObservationIgnored private var password: String?
    @ObservationIgnored var writing = false

    private static let sidebarKey = "pdf.sidebarVisible"
    private static let markupStyleKey = "pdf.markupStyle"
    private static let markupColorKey = "pdf.markupColor"

    init(url: URL, filename: String?, format: DocumentFormat = .pdf, tab: Tab?) {
        self.url = url
        self.format = format
        self.filename = Self.cleanFilename(filename, url: url, format: format)
        self.tab = tab
        if format.isPDF || format.isImage {
            quickLook = nil
        } else {
            let preview = TuffQuickLookView(frame: .zero, style: .normal)
            // The view moves between windows with its tab; it is closed with the viewer (`close`).
            preview?.shouldCloseWithWindow = false
            preview?.autostarts = false
            quickLook = preview
        }
        let defaults = UserDefaults.standard
        sidebarVisible = defaults.object(forKey: Self.sidebarKey) as? Bool ?? false
        markupStyle = defaults.string(forKey: Self.markupStyleKey).flatMap(MarkupStyle.init) ?? .highlight
        markupColor = defaults.string(forKey: Self.markupColorKey).flatMap(MarkupColor.init) ?? .yellow
        marks.groupsByEvent = false
        initialPage = Self.pageFragment(url)
        super.init()
        if format.isImage { image = ImageViewer(owner: self) }
        view.viewer = self
        view.delegate = self
        quickLook?.viewer = self
    }

    var isReady: Bool { phase == .ready }
    /// A PDF is showing: the PDF-only commands (zoom, find, print) apply.
    var isPDFReady: Bool { isReady && format.isPDF }
    /// The view that shows the document and takes the keyboard.
    var contentView: NSView { image?.canvas ?? quickLook ?? view }
    /// The tab's icon while it shows this: a picture's own thumbnail, or the format's symbol.
    var favicon: NSImage { image?.favicon ?? format.favicon }

    /// What the tab and window title show.
    var displayTitle: String { image?.title(for: filename) ?? documentTitle ?? filename }

    /// Captures what the viewer is showing (an image, PDF page, or office document preview) in the
    /// same top-down viewport coordinates as `WKWebView.takeSnapshot`. Used by extensions and tab
    /// previews so they see the document instead of the blank placeholder page behind the viewer.
    func snapshot(
        viewport: CGSize,
        rect: CGRect? = nil,
        scale: CGFloat = 2,
        snapshotWidth: CGFloat? = nil,
        wholeContent: Bool = false,
        completion: @escaping (NSImage?) -> Void
    ) {
        guard isReady else { completion(nil); return }
        if let image {
            image.snapshot(
                viewport: viewport, rect: rect, scale: scale,
                snapshotWidth: snapshotWidth, wholeImage: wholeContent, completion: completion
            )
            return
        }
        if isPDFReady, let document {
            completion(snapshotPDF(document: document, viewport: viewport, rect: rect, scale: scale, snapshotWidth: snapshotWidth))
            return
        }
        if quickLook != nil, let fileURL {
            snapshotOffice(file: fileURL, viewport: viewport, rect: rect, scale: scale, snapshotWidth: snapshotWidth, completion: completion)
            return
        }
        completion(nil)
    }

    private func snapshotPDF(document: PDFDocument, viewport: CGSize, rect: CGRect?, scale: CGFloat, snapshotWidth: CGFloat?) -> NSImage? {
        let viewSize: CGSize
        if viewport.width >= 1, viewport.height >= 1 {
            viewSize = viewport
        } else if view.bounds.width >= 1, view.bounds.height >= 1 {
            viewSize = view.bounds.size
        } else {
            viewSize = CGSize(width: 1000, height: 800)
        }
        let captureRect = (rect.flatMap { !$0.isNull && !$0.isEmpty ? $0 : nil }) ?? CGRect(origin: .zero, size: viewSize)
        let pointSize: CGSize
        if let snapshotWidth, snapshotWidth > 0, captureRect.width > 0 {
            pointSize = CGSize(width: snapshotWidth, height: max(1, (snapshotWidth * captureRect.height / captureRect.width).rounded()))
        } else {
            pointSize = captureRect.size
        }
        let pixelScale = Self.clampedSnapshotScale(scale, for: pointSize)
        let pixelWidth = max(1, Int((pointSize.width * pixelScale).rounded()))
        let pixelHeight = max(1, Int((pointSize.height * pixelScale).rounded()))

        guard let context = CGContext(
            data: nil, width: pixelWidth, height: pixelHeight, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }

        let sx = CGFloat(pixelWidth) / max(1, captureRect.width)
        let sy = CGFloat(pixelHeight) / max(1, captureRect.height)
        let toBottomUp = { (r: CGRect) in
            CGRect(
                x: (r.minX - captureRect.minX) * sx,
                y: CGFloat(pixelHeight) - (r.maxY - captureRect.minY) * sy,
                width: r.width * sx,
                height: r.height * sy
            )
        }

        let appAppearance = tab?.browser?.window?.effectiveAppearance ?? NSApp?.effectiveAppearance
        let dark = appAppearance?.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let tint = tab?.browser?.currentTint ?? NSColor(white: dark ? 0.14 : 0.88, alpha: 1)
        context.setFillColor(PDFPalette(tint: tint, dark: dark).canvas.cgColor)
        context.fill(CGRect(x: 0, y: 0, width: pixelWidth, height: pixelHeight))

        let drawPage = { (page: PDFPage, topDownRect: CGRect) in
            let dest = toBottomUp(topDownRect)
            let box = page.bounds(for: .cropBox)
            let rotated = page.rotation % 180 != 0 ? CGSize(width: box.height, height: box.width) : box.size
            guard dest.width > 0, dest.height > 0, rotated.width > 0, rotated.height > 0 else { return }
            context.saveGState()
            context.setFillColor(CGColor(gray: 1, alpha: 1))
            context.fill(dest)
            context.clip(to: dest)
            context.translateBy(x: dest.minX, y: dest.minY)
            context.scaleBy(x: dest.width / rotated.width, y: dest.height / rotated.height)
            page.draw(with: .cropBox, to: context)
            context.restoreGState()
        }

        let visible = view.bounds.width >= 1 && view.bounds.height >= 1 ? view.visiblePages : []
        if !visible.isEmpty {
            let offsetX = (viewSize.width - view.bounds.width) / 2
            let offsetY = (viewSize.height - view.bounds.height) / 2
            for page in visible {
                let rectInView = view.convert(page.bounds(for: .cropBox), from: page)
                let topDown = CGRect(
                    x: rectInView.minX + offsetX,
                    y: (view.bounds.height - rectInView.maxY) + offsetY,
                    width: rectInView.width,
                    height: rectInView.height
                )
                drawPage(page, topDown)
            }
        } else if let page = document.page(at: min(max(0, pageIndex), max(0, document.pageCount - 1))) {
            let box = page.bounds(for: .cropBox)
            let rotated = page.rotation % 180 != 0 ? CGSize(width: box.height, height: box.width) : box.size
            if rotated.width > 0, rotated.height > 0 {
                let margin = min(20, min(viewSize.width, viewSize.height) * 0.08)
                let room = CGSize(width: max(1, viewSize.width - margin * 2), height: max(1, viewSize.height - margin * 2))
                let fit = min(room.width / rotated.width, room.height / rotated.height)
                let w = rotated.width * fit, h = rotated.height * fit
                drawPage(page, CGRect(x: (viewSize.width - w) / 2, y: (viewSize.height - h) / 2, width: w, height: h))
            }
        }

        guard let cgImage = context.makeImage() else { return nil }
        return NSImage(cgImage: cgImage, size: pointSize)
    }

    private func snapshotOffice(
        file: URL, viewport: CGSize, rect: CGRect?, scale: CGFloat, snapshotWidth: CGFloat?,
        completion: @escaping (NSImage?) -> Void
    ) {
        let viewSize = viewport.width >= 1 && viewport.height >= 1 ? viewport : CGSize(width: 1000, height: 800)
        let captureRect = (rect.flatMap { !$0.isNull && !$0.isEmpty ? $0 : nil }) ?? CGRect(origin: .zero, size: viewSize)
        let pointSize: CGSize
        if let snapshotWidth, snapshotWidth > 0, captureRect.width > 0 {
            pointSize = CGSize(width: snapshotWidth, height: max(1, (snapshotWidth * captureRect.height / captureRect.width).rounded()))
        } else {
            pointSize = captureRect.size
        }
        let pixelScale = Self.clampedSnapshotScale(scale, for: pointSize)
        let request = QLThumbnailGenerator.Request(
            fileAt: file, size: viewSize, scale: pixelScale, representationTypes: .thumbnail
        )
        let appAppearance = tab?.browser?.window?.effectiveAppearance ?? NSApp?.effectiveAppearance
        let dark = appAppearance?.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let tint = tab?.browser?.currentTint ?? NSColor(white: dark ? 0.14 : 0.88, alpha: 1)
        let background = PDFPalette(tint: tint, dark: dark).canvas.cgColor
        QLThumbnailGenerator.shared.generateBestRepresentation(for: request) { representation, _ in
            guard let cgImage = representation?.cgImage else {
                DispatchQueue.main.async { completion(nil) }
                return
            }
            let pixelWidth = max(1, Int((pointSize.width * pixelScale).rounded()))
            let pixelHeight = max(1, Int((pointSize.height * pixelScale).rounded()))
            guard let context = CGContext(
                data: nil, width: pixelWidth, height: pixelHeight, bitsPerComponent: 8, bytesPerRow: 0,
                space: CGColorSpace(name: CGColorSpace.sRGB)!,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) else {
                DispatchQueue.main.async { completion(nil) }
                return
            }
            context.setFillColor(background)
            context.fill(CGRect(x: 0, y: 0, width: pixelWidth, height: pixelHeight))
            let sx = CGFloat(pixelWidth) / max(1, captureRect.width)
            let sy = CGFloat(pixelHeight) / max(1, captureRect.height)
            let margin = min(20, min(viewSize.width, viewSize.height) * 0.08)
            let room = CGSize(width: max(1, viewSize.width - margin * 2), height: max(1, viewSize.height - margin * 2))
            let iw = CGFloat(cgImage.width), ih = CGFloat(cgImage.height)
            let fit = min(room.width / max(1, iw), room.height / max(1, ih))
            let w = iw * fit, h = ih * fit
            let topDown = CGRect(x: (viewSize.width - w) / 2, y: (viewSize.height - h) / 2, width: w, height: h)
            let dest = CGRect(
                x: (topDown.minX - captureRect.minX) * sx,
                y: CGFloat(pixelHeight) - (topDown.maxY - captureRect.minY) * sy,
                width: topDown.width * sx,
                height: topDown.height * sy
            )
            context.interpolationQuality = .high
            context.draw(cgImage, in: dest)
            let rendered = context.makeImage().map { NSImage(cgImage: $0, size: pointSize) }
            DispatchQueue.main.async { completion(rendered) }
        }
    }

    private static func clampedSnapshotScale(_ scale: CGFloat, for pointSize: CGSize) -> CGFloat {
        let maxPixels: CGFloat = 60_000_000
        let maxSide: CGFloat = 16_384
        var pixelScale = max(1, scale)
        let area = pointSize.width * pointSize.height
        if area * pixelScale * pixelScale > maxPixels { pixelScale = (maxPixels / max(1, area)).squareRoot() }
        let longest = max(pointSize.width, pointSize.height)
        if longest * pixelScale > maxSide { pixelScale = maxSide / max(1, longest) }
        return pixelScale
    }

    // MARK: Telling PDFs apart

    /// The address without its fragment: the key for a PDF's cached file.
    static func key(_ url: URL) -> String {
        guard var parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return url.absoluteString }
        parts.fragment = nil
        return parts.string ?? url.absoluteString
    }

    static func cleanFilename(_ suggested: String?, url: URL, format: DocumentFormat) -> String {
        var name = suggested?.trimmed ?? ""
        if name.isEmpty || name == "Unknown" {
            name = url.lastPathComponent.removingPercentEncoding ?? url.lastPathComponent
        }
        if name.isEmpty || name == "/" { name = url.host ?? "document" }
        // Copies are written under this name (Open in Preview, a changed form, saving marks):
        // `…/..%2F..%2Fx.pdf` decodes to `../../x.pdf`, which would put them outside Tuff's folder.
        name = DownloadManager.cleanFilename(name)
        if !format.names(name) { name += "." + format.ext }
        return name
    }

    /// `#page=12` (as Firefox and Chrome understand it), zero-based.
    private static func pageFragment(_ url: URL) -> Int? {
        guard let fragment = url.fragment else { return nil }
        for part in fragment.split(separator: "&") {
            let pair = part.split(separator: "=", maxSplits: 1)
            if pair.count == 2, pair[0].lowercased() == "page", let n = Int(pair[1]), n > 0 { return n - 1 }
        }
        return nil
    }

    // MARK: Loading

    /// Takes over the download WebKit made of the page's response.
    func attach(_ download: WKDownload) {
        self.download = download
        download.delegate = self
        phase = .downloading
        progressObservation = download.progress.observe(\.completedUnitCount, options: [.new]) { [weak self] progress, _ in
            let received = progress.completedUnitCount
            let total = progress.totalUnitCount
            DispatchQueue.main.async {
                guard let self else { return }
                self.receivedBytes = received
                self.expectedBytes = total
            }
        }
    }

    /// Stops a download still in flight.
    func cancelDownload() {
        progressObservation = nil
        download?.cancel { _ in }
        download = nil
    }

    /// Fetches the PDF again (Reload) without touching the tab's history, then swaps it in on
    /// the same page.
    func reload(using webView: WKWebView) {
        guard phase != .downloading else { return }
        initialPage = pageIndex
        if url.isFileURL, let fileURL {
            quickLook?.previewItem = nil
            open(file: fileURL)
            return
        }
        receivedBytes = 0
        expectedBytes = -1
        withAnimation(Motion.quick) { phase = .downloading }
        webView.startDownload(using: URLRequest(url: url)) { [weak self] download in
            self?.attach(download)
        }
    }

    /// Opens the document from a file. PDFKit reads it lazily: only what is drawn is decoded.
    /// `ready` runs once it is open (or has failed): at once for a PDF, later for a picture,
    /// which is read off the main thread.
    func open(file: URL, then ready: (() -> Void)? = nil) {
        progressObservation = nil
        download = nil
        endFind()
        fileURL = file
        appName = Self.appName(toOpen: file, format: format)
        if let image {
            // Reading a big picture takes a moment: the tab shows it loading until the first
            // copy is on screen.
            if phase != .downloading { phase = .downloading }
            image.load(file: file) { [weak self] readable in
                guard let self else { return }
                defer { ready?() }
                guard readable else {
                    withAnimation(Motion.quick) { self.phase = .failed("This file isn’t a picture Tuff can read.") }
                    return
                }
                withAnimation(Motion.quick) { self.phase = .ready }
                self.focus()
            }
            return
        }
        defer { ready?() }
        if let quickLook {
            // Quick Look draws it out of process (as Finder's preview does), page by page as it scrolls.
            quickLook.previewItem = file as NSURL
            withAnimation(Motion.quick) { phase = .ready }
            focus()
            return
        }
        guard let document = PDFDocument(url: file) else {
            withAnimation(Motion.quick) { phase = .failed("This file isn’t a PDF Tuff can read.") }
            return
        }
        // Opened again after saving: the password that opened it still does.
        if document.isLocked, let password, document.unlock(withPassword: password) {
            present(document)
            return
        }
        if document.isLocked {
            self.document = document
            withAnimation(Motion.quick) { phase = .locked }
            unlock()
            return
        }
        present(document)
    }

    private func present(_ document: PDFDocument) {
        let keepPage = initialPage
        self.document = document
        thumbnails.reset()
        pageCount = document.pageCount
        if let title = (document.documentAttributes?[PDFDocumentAttribute.titleAttribute] as? String)?.trimmed, !title.isEmpty {
            documentTitle = title
        }
        hasOutline = (document.outlineRoot?.numberOfChildren ?? 0) > 0
        isForm = document.documentRef?.catalog.map { catalog in
            var form: CGPDFDictionaryRef?
            return CGPDFDictionaryGetDictionary(catalog, "AcroForm", &form)
        } ?? false
        formSnapshot = nil
        marks.removeAllActions()
        edits = 0
        savedEdits = 0
        if !hasOutline, sidebarPane == .outline { sidebarPane = .pages }
        selectedPages = []

        view.document = document
        view.displaysPageBreaks = true
        view.pageBreakMargins = NSEdgeInsets(top: 6, left: 8, bottom: 10, right: 8)
        view.handTool = tool == .hand
        applyLayout()
        observe(document)
        view.sharpenAnnotationsSoon()
        if let page = keepPage.flatMap({ document.page(at: min($0, max(0, document.pageCount - 1))) }) {
            view.go(to: page)
        }
        initialPage = nil
        pageIndex = view.currentPage.map { document.index(for: $0) } ?? 0
        withAnimation(Motion.quick) { phase = .ready }
        focus()
    }

    /// Asks for the password of a locked PDF, as many times as it takes or until cancelled.
    func unlock() {
        guard let document, document.isLocked else { return }
        Task { @MainActor [weak self] in
            var failed = false
            while let self, document.isLocked {
                let prompt = Prompt(
                    symbol: "lock.fill",
                    title: "“\(self.filename)” is locked",
                    message: failed ? "That password didn’t work. Try again." : "Enter the password to open this PDF.",
                    confirmTitle: "Unlock",
                    fields: [Prompt.Field(placeholder: "Password", secure: true)]
                )
                let result = await self.ask(prompt)
                guard result.confirmed else { return }
                if self.unlock(withPassword: result.fields.first ?? "") { return }
                failed = true
            }
        }
    }

    /// Opens a locked PDF with `password`; false if it's the wrong one.
    func unlock(withPassword password: String) -> Bool {
        guard let document, document.isLocked, document.unlock(withPassword: password) else { return false }
        self.password = password
        present(document)
        return true
    }

    /// Lets go of everything: called when the tab moves on, sleeps or closes.
    func close() {
        cancelDownload()
        endFind()
        presentation?.close()
        presentation = nil
        observers.forEach(NotificationCenter.default.removeObserver)
        observers = []
        view.delegate = nil
        view.document = nil
        view.removeFromSuperview()
        quickLook?.close()
        quickLook?.removeFromSuperview()
        image?.close()
        image?.canvas.removeFromSuperview()
        document = nil
        marks.removeAllActions()
        thumbnails.reset()
    }

    private func observe(_ document: PDFDocument) {
        observers.forEach(NotificationCenter.default.removeObserver)
        let center = NotificationCenter.default
        observers = [
            center.addObserver(forName: .PDFViewPageChanged, object: view, queue: .main) { [weak self] _ in
                guard let self, let document = self.document, let page = self.view.currentPage else { return }
                let index = document.index(for: page)
                if index != self.pageIndex { self.pageIndex = index }
            },
            center.addObserver(forName: .PDFViewScaleChanged, object: view, queue: .main) { [weak self] _ in
                guard let self else { return }
                self.scale = self.view.scaleFactor
                self.view.sharpenAnnotationsSoon()
                // A pinch takes the zoom out of whichever fitting mode it was in.
                if !self.applyingZoom, !self.view.autoScales, self.zoomMode != .custom { self.zoomMode = .custom }
            },
            center.addObserver(forName: .PDFViewVisiblePagesChanged, object: view, queue: .main) { [weak self] _ in
                self?.view.sharpenAnnotationsSoon()
            },
            center.addObserver(forName: .PDFDocumentDidFindMatch, object: document, queue: .main) { [weak self] note in
                guard let self, let selection = note.userInfo?["PDFDocumentFoundSelection"] as? PDFSelection else { return }
                self.addMatch(selection)
            },
            center.addObserver(forName: .PDFDocumentDidEndFind, object: document, queue: .main) { [weak self] _ in
                guard let self else { return }
                self.searching = false
                self.refreshHighlights(now: true)
            },
        ]
    }

    func focus() {
        guard let browser = tab?.browser, browser.selectedTab === tab else { return }
        browser.focusWebView()
    }

    // MARK: Pages

    func go(to index: Int) {
        guard let document, let page = document.page(at: max(0, min(index, document.pageCount - 1))) else { return }
        view.go(to: page)
        pageIndex = document.index(for: page)
    }

    func nextPage() { view.canGoToNextPage ? view.goToNextPage(nil) : () }
    func previousPage() { view.canGoToPreviousPage ? view.goToPreviousPage(nil) : () }
    func firstPage() { go(to: 0) }
    func lastPage() { go(to: pageCount - 1) }

    // MARK: Layout

    func setScrollMode(_ mode: ScrollMode) {
        scrollMode = mode
        applyLayout()
    }

    func setSpreads(_ value: Spreads) {
        spreads = value
        applyLayout()
    }

    func setTool(_ value: Tool) {
        tool = value
        if value != .select { view.clearSelection() }
        view.handTool = value == .hand
        view.window?.invalidateCursorRects(for: view)
    }

    private func applyLayout() {
        let page = view.currentPage
        let paired = spreads != .none
        switch scrollMode {
        case .page: view.displayMode = paired ? .twoUp : .singlePage
        case .vertical, .horizontal: view.displayMode = paired ? .twoUpContinuous : .singlePageContinuous
        }
        view.displayDirection = scrollMode == .horizontal ? .horizontal : .vertical
        view.displaysAsBook = spreads == .even
        view.layoutDocumentView()
        if let page { view.go(to: page) }
        applyZoom()
    }

    // MARK: Zoom

    static let zoomSteps: [CGFloat] = [0.1, 0.25, 0.33, 0.5, 0.67, 0.75, 0.8, 0.9, 1, 1.1, 1.25, 1.5, 1.75, 2, 2.5, 3, 4, 5, 6.4]

    func setZoom(_ mode: ZoomMode, scale value: CGFloat? = nil) {
        zoomMode = mode
        if let value { view.autoScales = false; setScale(value) } else { applyZoom() }
    }

    func zoomIn() {
        guard format.isPDF else { return }
        let next = Self.zoomSteps.first { $0 > view.scaleFactor * 1.01 } ?? Self.zoomSteps.last!
        setZoom(.custom, scale: next)
    }

    func zoomOut() {
        guard format.isPDF else { return }
        let next = Self.zoomSteps.last { $0 < view.scaleFactor * 0.99 } ?? Self.zoomSteps.first!
        setZoom(.custom, scale: next)
    }

    /// Re-fits the page after the view or the layout changed size.
    func applyZoom() {
        switch zoomMode {
        case .auto:
            applyingZoom = true
            view.autoScales = true
            applyingZoom = false
            scale = view.scaleFactor
        case .pageFit, .pageWidth:
            view.autoScales = false
            setScale(fitScale(width: zoomMode == .pageWidth))
        case .custom:
            break
        }
    }

    private func setScale(_ value: CGFloat) {
        let clamped = max(0.1, min(value, 6.4))
        guard abs(view.scaleFactor - clamped) > 0.0005 else { scale = view.scaleFactor; return }
        applyingZoom = true
        view.scaleFactor = clamped
        applyingZoom = false
        scale = view.scaleFactor
    }

    private func fitScale(width: Bool) -> CGFloat {
        guard let page = view.currentPage ?? document?.page(at: 0) else { return 1 }
        var size = page.bounds(for: view.displayBox).size
        if page.rotation % 180 != 0 { size = CGSize(width: size.height, height: size.width) }
        guard size.width > 0, size.height > 0 else { return 1 }
        let across: CGFloat = spreads == .none ? 1 : 2
        let margins = view.pageBreakMargins
        let available = view.bounds.size
        let horizontal = (available.width - (margins.left + margins.right) * across - 18) / (size.width * across)
        let vertical = (available.height - margins.top - margins.bottom - 4) / size.height
        return width ? horizontal : min(horizontal, vertical)
    }

    /// The zoom as the toolbar shows it.
    var zoomLabel: String { "\(Int((scale * 100).rounded()))%" }

    // MARK: Rotation

    func rotate(clockwise: Bool) {
        guard let document else { return }
        let current = view.currentPage
        let delta = clockwise ? 90 : -90
        for i in 0..<document.pageCount {
            guard let page = document.page(at: i) else { continue }
            page.rotation = ((page.rotation + delta) % 360 + 360) % 360
        }
        view.layoutDocumentView()
        if let current { view.go(to: current) }
        thumbnails.reset()
        rotationGeneration += 1
        applyZoom()
    }

    // MARK: Find

    func find(_ query: String) {
        guard let document else { return }
        if document.isFinding { document.cancelFindString() }
        matches = []
        matchCount = 0
        matchIndex = nil
        highlightWork?.cancel()
        view.highlightedSelections = nil
        findQuery = query
        guard !query.trimmed.isEmpty else {
            searching = false
            view.clearSelection()
            return
        }
        searching = true
        // Incremental: matches arrive page by page (`addMatch`) without blocking the window.
        document.beginFindString(query, withOptions: [.caseInsensitive, .diacriticInsensitive])
    }

    private func addMatch(_ selection: PDFSelection) {
        selection.color = Self.matchColor
        matches.append(selection)
        matchCount = matches.count
        // Jumps to the first match on or after the page being read; if there is none, the
        // search's end settles on the first match overall (`refreshHighlights`).
        if matchIndex == nil, let page = selection.pages.first, let document, document.index(for: page) >= pageIndex {
            show(match: matches.count - 1)
        }
        refreshHighlights(now: false)
    }

    /// Highlights every match. Batched: a common word in a long document can match thousands of
    /// times, and redrawing the page for each one would stall.
    private func refreshHighlights(now: Bool) {
        highlightWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            if self.matchIndex == nil, !self.searching, !self.matches.isEmpty { self.show(match: 0) }
            // Past a few thousand highlights PDFKit spends more time than they are worth.
            self.view.highlightedSelections = Array(self.matches.prefix(4000))
        }
        highlightWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + (now ? 0 : 0.25), execute: work)
    }

    func nextMatch(forward: Bool) {
        guard !matches.isEmpty else { return }
        let count = matches.count
        let next = matchIndex.map { (($0 + (forward ? 1 : -1)) % count + count) % count } ?? 0
        show(match: next)
    }

    private static let matchColor = NSColor.systemYellow.withAlphaComponent(0.55)
    private static let currentMatchColor = NSColor.systemOrange.withAlphaComponent(0.8)

    private func show(match index: Int) {
        guard matches.indices.contains(index) else { return }
        if let old = matchIndex, matches.indices.contains(old) { matches[old].color = Self.matchColor }
        matchIndex = index
        let selection = matches[index]
        selection.color = Self.currentMatchColor
        if !searching { view.highlightedSelections = Array(matches.prefix(4000)) }
        // Scrolled to with room above it, so the find bar over the top of the page doesn't
        // cover it.
        if let page = selection.pages.first {
            let bounds = selection.bounds(for: page)
            view.go(to: CGRect(x: bounds.minX, y: bounds.minY, width: bounds.width, height: bounds.height + 110), on: page)
        } else {
            view.go(to: selection)
        }
    }

    func endFind() {
        if let document, document.isFinding { document.cancelFindString() }
        highlightWork?.cancel()
        matches = []
        matchCount = 0
        matchIndex = nil
        searching = false
        findQuery = ""
        view.highlightedSelections = nil
        view.clearSelection()
    }

    // MARK: Actions

    func print() {
        guard let document, let window = view.window else { return }
        let info = (NSPrintInfo.shared.copy() as? NSPrintInfo) ?? NSPrintInfo.shared
        info.jobDisposition = .spool
        guard let operation = document.printOperation(for: info, scalingMode: .pageScaleToFit, autoRotate: true) else { return }
        operation.jobTitle = displayTitle
        operation.runModal(for: window, delegate: nil, didRun: nil, contextInfo: nil)
    }

    #if DEBUG
    /// Prints to a PDF file with no panel, as Print… would print (`pdf printto` in a debug script).
    func print(toPDF file: URL) {
        guard let document else { return }
        let info = (NSPrintInfo.shared.copy() as? NSPrintInfo) ?? NSPrintInfo.shared
        info.jobDisposition = .save
        info.dictionary()[NSPrintInfo.AttributeKey.jobSavingURL] = file
        guard let operation = document.printOperation(for: info, scalingMode: .pageScaleToFit, autoRotate: true) else { return }
        operation.showsPrintPanel = false
        operation.showsProgressPanel = false
        operation.run()
    }
    #endif

    /// Saves the PDF to the downloads folder: copied from the file already on disk, or, with a
    /// form filled in or marks made, the document as it is now. For a PDF from the web that copy
    /// is where its changes are kept (`saveChanges`); a file on this Mac keeps its own.
    func saveCopy() {
        guard fileURL != nil else { return }
        if !url.isFileURL, hasUnsavedChanges { saveChanges(); return }
        withCurrentFile { [weak self] file, written in
            guard let self else { return }
            DownloadManager.shared.addLocalCopy(of: file, filename: self.filename, sourceURL: self.url, isPrivate: self.tab?.browser?.isPrivate ?? false)
            if written { PDFFiles.remove([file.deletingLastPathComponent()]) }
        }
    }

    /// Opens the document again from `file` (just saved over), on the page it was on.
    func reopen(_ file: URL) {
        initialPage = pageIndex
        open(file: file)
    }

    // MARK: Filled-in forms

    /// Called before the PDF view handles a click or a key: the first time the user might touch
    /// a form field, the form's values are noted, to compare with later.
    func willInteract() {
        guard isForm, formSnapshot == nil, let document, !document.isLocked else { return }
        formSnapshot = Self.formValues(of: document)
    }

    /// Something has been typed into or picked in the form since it opened (also while a field
    /// is still being typed in). Saving, sharing and opening elsewhere then write the document
    /// as it is; otherwise they copy the file exactly as it came (a signed PDF stays signed).
    var formChanged: Bool {
        guard let formSnapshot, let document else { return false }
        if view.isEditingField { return true }
        return Self.formValues(of: document) != formSnapshot
    }

    /// What PDFKit reports a permission as once it has written it (the PDF file format can't
    /// say every one on its own: filling in forms comes with changing the document, say).
    /// Measured on macOS 26; `PDFFormTests` checks it still holds.
    static let writtenPermission: [UInt: UInt] = [1: 3, 2: 3, 4: 204, 8: 12, 16: 48, 32: 32, 64: 196, 128: 132]

    /// The permissions to write so a copy grants no more than `original` (PDFKit's
    /// `accessPermissions`): each one whose written form stays within it.
    static func permissionsToWrite(keeping original: UInt) -> UInt {
        writtenPermission.reduce(0) { result, entry in
            original & entry.key != 0 && entry.value & ~original == 0 ? result | entry.key : result
        }
    }

    /// Every form field's value, page by page.
    static func formValues(of document: PDFDocument) -> [String] {
        (0..<document.pageCount).flatMap { index -> [String] in
            (document.page(at: index)?.annotations ?? []).filter { $0.type == "Widget" }.map {
                "\($0.fieldName ?? "")=\($0.widgetStringValue ?? "")|\($0.buttonWidgetState.rawValue)"
            }
        }
    }

    /// The file to hand on (`body` runs on the main thread): the one on disk, or, with the form
    /// filled in or marks made (`hasUnsavedChanges`), the document written to a new file under
    /// the PDF's name (`written`), off the main thread. A protected PDF stays protected: its
    /// password (the one that opened it) and its restrictions go with it.
    func withCurrentFile(_ body: @escaping (_ file: URL, _ written: Bool) -> Void) {
        guard let fileURL else { return }
        guard format.isPDF, hasUnsavedChanges, document != nil else { body(fileURL, false); return }
        let destination = PDFFiles.directory.appendingPathComponent(UUID().uuidString, isDirectory: true)
            .appendingPathComponent(filename.lowercased().hasSuffix(".pdf") ? filename : filename + ".pdf")
        writeDocument(to: destination) { ok in
            if ok { body(destination, true) }
        }
    }

    /// Writes the document as it is now to `destination` off the main thread; `done` gets whether
    /// it worked, on the main thread. `temporary`: a copy of Tuff's own (its folder is made 0700,
    /// and the file is kept like a download, `PDFFiles.secure`).
    func writeDocument(to destination: URL, temporary: Bool = true, _ done: @escaping (Bool) -> Void) {
        guard let document, !writing else { done(false); return }
        // Typing still in a field goes into the document first.
        if view.isEditingField { view.window?.makeFirstResponder(view) }
        var options: [PDFDocumentWriteOption: Any] = [:]
        if document.isEncrypted {
            // The password the user typed opens the copy; nobody gets the owner's rights unless
            // they unlocked it with the owner's password.
            if let password, !password.isEmpty { options[.userPasswordOption] = password }
            options[.ownerPasswordOption] = document.permissionsStatus == .owner ? (password ?? "") : UUID().uuidString
            options[.accessPermissionsOption] = NSNumber(value: Self.permissionsToWrite(keeping: document.accessPermissions.rawValue))
        }
        let source = url
        writing = true
        // Pages are drawn off the main thread already (thumbnails); writing reads them the same way.
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            if temporary {
                try? FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            }
            let ok = document.write(to: destination, withOptions: options)
            if ok, temporary { PDFFiles.secure(destination, source: source) }
            DispatchQueue.main.async {
                guard let self else { return }
                self.writing = false
                if !ok {
                    self.tab?.browser?.show(Toast(symbol: "exclamationmark.triangle.fill", text: "Couldn’t save the changes"))
                }
                done(ok)
            }
        }
    }

    func copyLinkToPage() {
        guard var parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return }
        parts.fragment = "page=\(pageIndex + 1)"
        guard let link = parts.string else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(link, forType: .string)
        tab?.browser?.show(Toast(symbol: "link", text: "Copied link to page \(pageIndex + 1)"))
    }

    /// The app that opens this kind of file (Preview for a PDF), for "Open in …".
    private(set) var appName: String?

    private static func appName(toOpen file: URL, format: DocumentFormat) -> String? {
        let app = format.isPDF
            ? NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.Preview")
            : NSWorkspace.shared.urlForApplication(toOpen: file)
        guard let app, app.lastPathComponent != Bundle.main.bundleURL.lastPathComponent else { return nil }
        return FileManager.default.displayName(atPath: app.path).replacingOccurrences(of: ".app", with: "")
    }

    /// The file under its own name (a copy, for a download, which is kept under a random one), for
    /// handing to another app: Preview's title bar, a share sheet.
    func namedCopy() -> URL? {
        guard let fileURL else { return nil }
        guard !url.isFileURL else { return fileURL }
        let named = PDFFiles.directory.appendingPathComponent(UUID().uuidString, isDirectory: true)
            .appendingPathComponent(filename)
        try? FileManager.default.createDirectory(at: named.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard (try? FileManager.default.copyItem(at: fileURL, to: named)) != nil else { return fileURL }
        PDFFiles.secure(named, source: url)
        return named
    }

    /// Opens the file in Preview (a PDF) or the app that opens its kind (Pages, Word, Keynote…).
    /// A filled-in form goes as it is now.
    func openInApp() {
        if format.isPDF, hasUnsavedChanges {
            withCurrentFile { [weak self] file, _ in self?.open(inApp: file) }
            return
        }
        guard let target = namedCopy() else { return }
        open(inApp: target)
    }

    private func open(inApp target: URL) {
        let app = format.isPDF
            ? NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.Preview")
            : NSWorkspace.shared.urlForApplication(toOpen: target)
        if let app {
            NSWorkspace.shared.open([target], withApplicationAt: app, configuration: NSWorkspace.OpenConfiguration())
        } else {
            NSWorkspace.shared.open(target)
        }
    }

    func startPresentation() {
        guard let document else { return }
        presentation?.close()
        let show = PDFPresentation(document: document, page: pageIndex) { [weak self] last in
            self?.presentation = nil
            self?.go(to: last)
            self?.focus()
        }
        presentation = show
        show.begin()
    }

    /// Saves some pages as a new PDF: the ones picked in the sidebar, or the current one, with a
    /// card to change the range first.
    func exportPages() {
        guard let document else { return }
        let picked = selectedPages.count > 1 ? selectedPages : [pageIndex]
        Task { @MainActor [weak self] in
            guard let self else { return }
            var text = PageRanges.format(picked)
            var problem: String?
            while true {
                let prompt = Prompt(
                    symbol: "doc.on.doc.fill",
                    title: "Export Pages",
                    subtitle: self.filename,
                    message: problem ?? "Save these pages as a new PDF. Use commas and ranges, like 1–3, 7, 10–.",
                    confirmTitle: "Export…",
                    fields: [Prompt.Field(placeholder: "Pages, e.g. 1-3, 7", text: text)]
                )
                let result = await self.ask(prompt)
                guard result.confirmed else { return }
                text = result.fields.first ?? ""
                if let pages = PageRanges.parse(text, count: document.pageCount), !pages.isEmpty {
                    self.writePages(pages)
                    return
                }
                problem = "“\(text)” isn’t a page range in this \(document.pageCount)-page PDF. Try something like 1–3, 7."
            }
        }
    }

    private func writePages(_ pages: [Int]) {
        guard let document, let window = view.window else { return }
        let base = (filename as NSString).deletingPathExtension
        let label = pages.count == 1 ? "page \(pages[0] + 1)" : "pages \(PageRanges.format(Set(pages)))"
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.pdf]
        panel.canCreateDirectories = true
        panel.nameFieldStringValue = "\(base) (\(label.replacingOccurrences(of: "–", with: "-"))).pdf"
        panel.beginSheetModal(for: window) { [weak self] response in
            guard response == .OK, let destination = panel.url else { return }
            // Copies of the pages make a document of their own, so writing it can happen off the
            // main thread without touching the one on screen.
            let output = PDFDocument()
            for (i, index) in pages.enumerated() {
                if let copy = document.page(at: index)?.copy() as? PDFPage { output.insert(copy, at: i) }
            }
            DispatchQueue.global(qos: .userInitiated).async {
                let ok = output.write(to: destination)
                DispatchQueue.main.async {
                    let text = ok ? "Exported \(pages.count == 1 ? "1 page" : "\(pages.count) pages")" : "Couldn’t save the pages"
                    self?.tab?.browser?.show(Toast(symbol: ok ? "checkmark.circle.fill" : "exclamationmark.triangle.fill", text: text))
                }
            }
        }
    }

    func showProperties() {
        guard let document else { return }
        let attributes = document.documentAttributes ?? [:]
        func text(_ key: PDFDocumentAttribute) -> String? {
            (attributes[key] as? String)?.trimmed.nilIfEmpty
        }
        let dates = DateFormatter()
        dates.dateStyle = .medium
        dates.timeStyle = .short
        var items: [Prompt.Item] = []
        if let v = text(.authorAttribute) { items.append(.init(symbol: "person", text: "Author: \(v)")) }
        if let v = text(.subjectAttribute) { items.append(.init(symbol: "text.alignleft", text: "Subject: \(v)")) }
        if let v = attributes[PDFDocumentAttribute.creationDateAttribute] as? Date {
            items.append(.init(symbol: "calendar", text: "Created \(dates.string(from: v))"))
        }
        if let v = attributes[PDFDocumentAttribute.modificationDateAttribute] as? Date {
            items.append(.init(symbol: "pencil", text: "Modified \(dates.string(from: v))"))
        }
        items.append(.init(symbol: "doc.on.doc", text: "\(document.pageCount) \(document.pageCount == 1 ? "page" : "pages")"))
        if let page = document.page(at: pageIndex) {
            items.append(.init(symbol: "ruler", text: "Page size: " + Self.describeSize(page.bounds(for: .mediaBox).size)))
        }
        if let fileURL, let size = (try? fileURL.resourceValues(forKeys: [.fileSizeKey]))?.fileSize {
            items.append(.init(symbol: "internaldrive", text: ByteCountFormatter.string(fromByteCount: Int64(size), countStyle: .file)))
        }
        let maker = [text(.creatorAttribute), text(.producerAttribute)].compactMap { $0 }
        if !maker.isEmpty { items.append(.init(symbol: "hammer", text: "Made with " + maker.joined(separator: ", "))) }
        items.append(.init(symbol: "number", text: "PDF \(document.majorVersion).\(document.minorVersion)"
            + (document.isEncrypted ? " · encrypted" : "")))

        let prompt = Prompt(
            symbol: "doc.richtext.fill",
            symbolColor: .systemRed,
            title: documentTitle ?? filename,
            subtitle: documentTitle == nil ? nil : filename,
            itemsHeading: "Document",
            items: items,
            confirmTitle: "Done",
            cancelTitle: nil
        )
        Task { @MainActor [weak self] in _ = await self?.ask(prompt) }
    }

    private static func describeSize(_ size: CGSize) -> String {
        let w = size.width / 72, h = size.height / 72
        let named: [(String, CGFloat, CGFloat)] = [
            ("Letter", 8.5, 11), ("Legal", 8.5, 14), ("Tabloid", 11, 17),
            ("A3", 11.69, 16.54), ("A4", 8.27, 11.69), ("A5", 5.83, 8.27),
        ]
        let name = named.first { abs($0.1 - min(w, h)) < 0.05 && abs($0.2 - max(w, h)) < 0.05 }?.0
        let inches = String(format: "%g × %g in", (w * 100).rounded() / 100, (h * 100).rounded() / 100)
        let mm = String(format: "%.0f × %.0f mm", w * 25.4, h * 25.4)
        return "\(inches) (\(mm))" + (name.map { " · \($0)" } ?? "")
    }

    @MainActor
    func ask(_ prompt: Prompt) async -> PromptResult {
        var prompt = prompt
        prompt.browser = tab?.browser
        let result = await PromptPresenter.ask(prompt)
        focus()
        return result
    }

    /// A link in the PDF was clicked: opens it in the tab, or a new one with ⌘.
    fileprivate func open(link: URL) {
        // Only web and mail addresses: a PDF must not reach `javascript:` in the page behind it,
        // local files, or other apps' URL schemes.
        guard ViewerLinks.opensInTab(link), let tab, let browser = tab.browser else { return }
        let flags = NSApp.currentEvent?.modifierFlags ?? []
        if flags.contains(.command) {
            let foreground = flags.contains(.shift) != AppSettings.shared.tabs.foregroundLinks
            browser.newTab(url: link, select: foreground, after: tab)
        } else {
            tab.load(link)
        }
    }

    fileprivate func hover(link: URL?) {
        guard let tab, tab.hoveredLink != link else { return }
        tab.hoveredLink = link
    }
}

// MARK: - Download

extension PDFViewer: WKDownloadDelegate {
    func download(
        _ download: WKDownload, decideDestinationUsing response: URLResponse, suggestedFilename: String,
        completionHandler: @escaping (URL?) -> Void
    ) {
        if let name = response.suggestedFilename, filename.hasPrefix("document") {
            filename = Self.cleanFilename(name, url: url, format: format)
        }
        if response.expectedContentLength > 0 { expectedBytes = response.expectedContentLength }
        // Quick Look picks how to draw a file by its extension: `.doc` and `.docx` differ.
        let ext = (filename as NSString).pathExtension.lowercased()
        let file = PDFFiles.newFile(extension: format.names(filename) ? ext : format.ext)
        destination = file
        completionHandler(file)
    }

    func downloadDidFinish(_ download: WKDownload) {
        progressObservation = nil
        guard self.download === download else { return }
        self.download = nil
        guard let file = destination, FileManager.default.fileExists(atPath: file.path) else {
            fail("The \(format.isPDF ? "PDF" : "file") couldn’t be saved for viewing.")
            return
        }
        PDFFiles.secure(file, source: url)
        // A picture's page commits once it is read, so its title has the picture's size.
        open(file: file) { [weak self] in self?.onDownloaded?(file) }
    }

    func download(_ download: WKDownload, didFailWithError error: Error, resumeData: Data?) {
        progressObservation = nil
        guard self.download === download else { return }
        self.download = nil
        let ns = error as NSError
        if ns.domain == NSURLErrorDomain, ns.code == NSURLErrorCancelled { return }
        fail(error.localizedDescription)
    }

    private func fail(_ message: String) {
        onDownloaded?(nil)
        withAnimation(Motion.quick) { phase = .failed(message) }
    }
}

// MARK: - PDF view delegate

extension PDFViewer: PDFViewDelegate {
    func pdfViewWillClick(onLink sender: PDFView, with url: URL) {
        open(link: url)
    }

    func pdfViewParentViewController(for sender: PDFView) -> NSViewController? { nil }
}

// MARK: - Temporary files

/// Where downloaded PDFs are kept while their tabs might show them again.
///
/// The same thing every browser's HTTP disk cache does with a PDF, kept tight: the folder is the
/// user's alone (0700) inside their per-user temporary directory, files get random names and
/// 0600, carry the quarantine flag of a web download, and are never executed. Cleared at launch
/// (whatever a previous run left) and as tabs close.
enum PDFFiles {
    static let directory: URL = {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("TuffPDF", isDirectory: true)
        try? FileManager.default.removeItem(at: url)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        return url
    }()

    /// Owner-only, and marked as downloaded from `source` (Gatekeeper's quarantine), so if it is
    /// opened elsewhere (Open in Preview) macOS treats it like any other web download.
    static func secure(_ file: URL, source: URL) {
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        guard !source.isFileURL else { return }
        var values = URLResourceValues()
        values.quarantineProperties = [
            kLSQuarantineTypeKey as String: kLSQuarantineTypeWebDownload as String,
            kLSQuarantineAgentNameKey as String: "Tuff",
            kLSQuarantineDataURLKey as String: source,
        ]
        var target = file
        try? target.setResourceValues(values)
    }

    static func newFile(extension ext: String = "pdf") -> URL {
        directory.appendingPathComponent(UUID().uuidString).appendingPathExtension(ext)
    }

    static func remove(_ urls: some Sequence<URL>) {
        let dir = directory.standardizedFileURL.path
        DispatchQueue.global(qos: .utility).async {
            for url in urls where url.standardizedFileURL.path.hasPrefix(dir) {
                try? FileManager.default.removeItem(at: url)
            }
        }
    }
}

// MARK: - Page ranges

enum PageRanges {
    /// "1-3, 7, 10-" → zero-based page indices, in order and without repeats. Nil if any part
    /// isn't a page in a document of `count` pages.
    static func parse(_ text: String, count: Int) -> [Int]? {
        let normalized = text.replacingOccurrences(of: "–", with: "-").replacingOccurrences(of: "—", with: "-").lowercased()
        if normalized.trimmed == "all" { return Array(0..<count) }
        var result: [Int] = []
        var seen = Set<Int>()
        for part in normalized.split(whereSeparator: { $0 == "," || $0 == ";" }) {
            let piece = part.trimmingCharacters(in: .whitespaces)
            if piece.isEmpty { continue }
            let bounds = piece.split(separator: "-", omittingEmptySubsequences: false).map { $0.trimmingCharacters(in: .whitespaces) }
            let lower: Int, upper: Int
            switch bounds.count {
            case 1:
                guard let n = Int(bounds[0]) else { return nil }
                lower = n; upper = n
            case 2:
                guard let a = bounds[0].isEmpty ? 1 : Int(bounds[0]),
                      let b = bounds[1].isEmpty ? count : Int(bounds[1]) else { return nil }
                lower = a; upper = b
            default:
                return nil
            }
            guard lower >= 1, upper <= count, lower <= upper else { return nil }
            for n in lower...upper where seen.insert(n - 1).inserted { result.append(n - 1) }
        }
        return result.isEmpty ? nil : result
    }

    /// Zero-based indices → "1–3, 7".
    static func format(_ pages: Set<Int>) -> String {
        let sorted = pages.sorted()
        var parts: [String] = []
        var i = 0
        while i < sorted.count {
            var j = i
            while j + 1 < sorted.count, sorted[j + 1] == sorted[j] + 1 { j += 1 }
            parts.append(i == j ? "\(sorted[i] + 1)" : "\(sorted[i] + 1)–\(sorted[j] + 1)")
            i = j + 1
        }
        return parts.joined(separator: ", ")
    }
}

// MARK: - Thumbnails

/// Page thumbnails, drawn on a background queue only when asked for (rows scrolled into view)
/// and kept in a cache with a memory ceiling, so an 800-page document costs no more than the
/// handful of rows on screen.
final class PDFThumbnailCache: @unchecked Sendable {
    private let cache: NSCache<NSNumber, NSImage> = {
        let cache = NSCache<NSNumber, NSImage>()
        cache.totalCostLimit = 32 * 1024 * 1024
        cache.countLimit = 160
        return cache
    }()
    private let queue = DispatchQueue(label: "tuff.pdf.thumbnails", qos: .userInitiated)
    private var generation = 0

    func reset() {
        generation += 1
        cache.removeAllObjects()
    }

    func cached(_ index: Int) -> NSImage? { cache.object(forKey: NSNumber(value: index)) }

    /// Draws page `index` `width` points wide. `isWanted` is checked before drawing, so rows
    /// that scrolled past while queued are skipped.
    func thumbnail(of page: PDFPage, index: Int, width: CGFloat, scale: CGFloat, isWanted: @escaping () -> Bool) async -> NSImage? {
        if let image = cached(index) { return image }
        let generation = self.generation
        nonisolated(unsafe) let page = page
        return await withCheckedContinuation { continuation in
            queue.async { [weak self] in
                guard let self, isWanted() else { continuation.resume(returning: nil); return }
                var size = page.bounds(for: .cropBox).size
                if page.rotation % 180 != 0 { size = CGSize(width: size.height, height: size.width) }
                let aspect = size.width > 0 ? size.height / size.width : 1.3
                let pixels = CGSize(width: width * scale, height: (width * aspect * scale).rounded())
                let image = page.thumbnail(of: pixels, for: .cropBox)
                image.size = CGSize(width: width, height: width * aspect)
                if generation == self.generation {
                    self.cache.setObject(image, forKey: NSNumber(value: index), cost: Int(pixels.width * pixels.height * 4))
                }
                continuation.resume(returning: image)
            }
        }
    }
}

// MARK: - The PDFKit view

/// `PDFView` with a hand tool, link hover reporting, and re-fitting when it is resized.
final class TuffPDFView: PDFView {
    weak var viewer: PDFViewer?
    var handTool = false {
        didSet { if handTool != oldValue { window?.invalidateCursorRects(for: self) } }
    }
    private var dragStart: (point: NSPoint, origin: NSPoint)?
    private var lastSize: CGSize = .zero
    /// Where a press began with the markup tool on, and the mark it was on (a click there takes it off).
    private var markPress: (point: NSPoint, mark: PDFAnnotation?)?
    /// The text selected when the right-click menu opened (PDFKit may let go of it meanwhile).
    private var menuSelection: PDFSelection?
    /// A signature being dragged: moved, or resized from its lower-right corner.
    private var stampDrag: (stamp: PDFAnnotation, page: PDFPage, start: CGPoint, original: CGRect, resizing: Bool)?
    /// How close to a signature's lower-right corner (in view points) a drag resizes it.
    private static let resizeHandle: CGFloat = 12

    /// The signature under `point` (view space), and whether the point is on its resize corner.
    private func stamp(at point: NSPoint) -> (PDFAnnotation, PDFPage, Bool)? {
        guard let viewer, let stamp = viewer.signature(atViewPoint: point), let page = stamp.page,
              // A signed PDF's own stamps stay put until the user has agreed to change it.
              viewer.markingAllowed || !viewer.isSigned else { return nil }
        let onPage = convert(point, to: page)
        let handle = Self.resizeHandle / max(scaleFactor, 0.01)
        let corner = onPage.x > stamp.bounds.maxX - handle && onPage.y < stamp.bounds.minY + handle
        return (stamp, page, corner)
    }

    private var scrollView: NSScrollView? { documentView?.enclosingScrollView }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        // Shown (a tab switch, a PDF opening): the keyboard comes here, if its tab is on screen.
        if window != nil, viewer?.isReady == true { viewer?.focus() }
    }

    // MARK: Sharp annotations

    /// PDFKit draws each annotation (a note, a mark, a signature) into a layer of its own at one
    /// pixel per point, whatever the zoom and the screen, and blows it up without smoothing: on a
    /// Retina screen a note's words came out with a blurred copy of each stroke beside it, and
    /// worse the further in. The page itself is drawn sharp, in tiles; annotations aren't in them.
    /// So those layers are given the pixels the zoom needs (up to `maxAnnotationPixels` each) and
    /// drawn again, when the zoom, the pages on show or the annotations change: never per frame.
    private static let maxAnnotationPixels: CGFloat = 4_000_000
    private var sharpenWork: DispatchWorkItem?

    /// Once things settle (not on every step of a pinch), and again a moment later: PDFKit makes
    /// the layers as it gets round to drawing the pages (after a document opens, a page shows).
    func sharpenAnnotationsSoon() {
        sharpenWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            self?.sharpenAnnotations()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in self?.sharpenAnnotations() }
        }
        sharpenWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15, execute: work)
    }

    func sharpenAnnotations() {
        guard let window, let root = documentView?.layer else { return }
        let wanted = window.backingScaleFactor * max(scaleFactor, 0.01)
        func visit(_ layer: CALayer) {
            if NSStringFromClass(type(of: layer)).hasSuffix("AnnotationEffect") {
                let area = max(layer.bounds.width * layer.bounds.height, 1)
                let scale = max(1, min(wanted, (Self.maxAnnotationPixels / area).squareRoot()))
                if abs(layer.contentsScale - scale) > 0.01 {
                    layer.contentsScale = scale
                    layer.setNeedsDisplay()
                }
            }
            layer.sublayers?.forEach(visit)
        }
        visit(root)
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        sharpenAnnotationsSoon()
    }

    override func layout() {
        super.layout()
        if bounds.size != lastSize {
            lastSize = bounds.size
            DispatchQueue.main.async { [weak self] in self?.viewer?.applyZoom() }
        }
    }

    /// A form field is being typed in (its editor is inside the view).
    var isEditingField: Bool {
        guard let responder = window?.firstResponder as? NSView else { return false }
        return responder !== self && responder.isDescendant(of: self)
    }

    override func keyDown(with event: NSEvent) {
        viewer?.willInteract()
        super.keyDown(with: event)
    }

    override func mouseDown(with event: NSEvent) {
        viewer?.willInteract()
        if let tab = viewer?.tab { tab.browser?.pageWasClicked(tab) }
        // A click on a note opens it (except with the hand, which moves the page); with the note
        // tool, a click anywhere else on a page puts one there.
        if let viewer, viewer.isPDFReady, !handTool, event.clickCount == 1 {
            let point = convert(event.locationInWindow, from: nil)
            if let (stamp, page, corner) = stamp(at: point) {
                stampDrag = (stamp, page, convert(point, to: page), stamp.bounds, corner)
                (corner ? NSCursor.frameResize(position: .bottomRight, directions: .all) : NSCursor.closedHand).set()
                return
            }
            if let note = viewer.note(atViewPoint: point) {
                viewer.editNote(note)
                return
            }
            if viewer.tool == .note, page(for: point, nearest: false) != nil {
                viewer.placeNote(atViewPoint: point)
                return
            }
        }
        if let viewer, viewer.tool == .markup, event.clickCount == 1 {
            let point = convert(event.locationInWindow, from: nil)
            markPress = (point, viewer.mark(atViewPoint: point))
            super.mouseDown(with: event)
            // PDFKit follows the drag itself and takes the mouse-up with it (then the app's
            // current event); otherwise `mouseUp` finishes.
            if markPress != nil, let up = NSApp.currentEvent, up.type == .leftMouseUp {
                finishMarkPress(at: up.locationInWindow)
            }
            return
        }
        guard handTool, let clip = scrollView?.contentView else { return super.mouseDown(with: event) }
        dragStart = (event.locationInWindow, clip.bounds.origin)
        NSCursor.closedHand.set()
    }

    override func mouseDragged(with event: NSEvent) {
        if let drag = stampDrag {
            let now = convert(convert(event.locationInWindow, from: nil), to: drag.page)
            let dx = now.x - drag.start.x, dy = now.y - drag.start.y
            let box = drag.page.bounds(for: .cropBox)
            var bounds = drag.original
            if drag.resizing {
                // Wider or narrower from the corner, keeping its shape; the top left stays put.
                let width = max(24, min(box.maxX - bounds.minX, drag.original.width + dx))
                let height = width * drag.original.height / max(1, drag.original.width)
                bounds = CGRect(x: bounds.minX, y: drag.original.maxY - height, width: width, height: height)
            } else {
                bounds.origin.x = min(max(box.minX, bounds.minX + dx), box.maxX - bounds.width)
                bounds.origin.y = min(max(box.minY, bounds.minY + dy), box.maxY - bounds.height)
            }
            drag.stamp.bounds = bounds
            annotationsChanged(on: drag.page)
            return
        }
        guard handTool, let start = dragStart, let scroll = scrollView else { return super.mouseDragged(with: event) }
        let clip = scroll.contentView
        let dx = event.locationInWindow.x - start.point.x
        let dy = event.locationInWindow.y - start.point.y
        var origin = NSPoint(x: start.origin.x - dx, y: clip.isFlipped ? start.origin.y + dy : start.origin.y - dy)
        if let doc = scroll.documentView {
            origin.x = max(0, min(origin.x, doc.frame.width - clip.bounds.width))
            origin.y = max(0, min(origin.y, doc.frame.height - clip.bounds.height))
        }
        clip.scroll(to: origin)
        scroll.reflectScrolledClipView(clip)
        NSCursor.closedHand.set()
    }

    override func mouseUp(with event: NSEvent) {
        if let drag = stampDrag {
            stampDrag = nil
            viewer?.setSignatureBounds(drag.stamp, to: drag.stamp.bounds, from: drag.original)
            window?.invalidateCursorRects(for: self)
            return
        }
        if markPress != nil {
            super.mouseUp(with: event)
            finishMarkPress(at: event.locationInWindow)
            return
        }
        guard handTool, dragStart != nil else { return super.mouseUp(with: event) }
        dragStart = nil
        NSCursor.openHand.set()
        // A click without a drag still follows links.
        if let link = link(at: event) { viewer?.open(link: link) }
    }

    override func mouseMoved(with event: NSEvent) {
        viewer?.hover(link: link(at: event))
        if handTool {
            NSCursor.openHand.set()
        } else if let (_, _, corner) = stamp(at: convert(event.locationInWindow, from: nil)) {
            (corner ? NSCursor.frameResize(position: .bottomRight, directions: .all) : NSCursor.openHand).set()
        } else if viewer?.tool == .note {
            NSCursor.crosshair.set()
        } else {
            super.mouseMoved(with: event)
        }
    }

    override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        viewer?.hover(link: nil)
    }

    override func cursorUpdate(with event: NSEvent) {
        if handTool {
            NSCursor.openHand.set()
        } else if viewer?.tool == .note {
            NSCursor.crosshair.set()
        } else {
            super.cursorUpdate(with: event)
        }
    }

    /// The press with the markup tool is over (`windowPoint`, where it ended): a click on a mark
    /// takes it off; text selected becomes a mark.
    private func finishMarkPress(at windowPoint: NSPoint) {
        guard let press = markPress, let viewer else { return }
        markPress = nil
        let end = convert(windowPoint, from: nil)
        let moved = hypot(end.x - press.point.x, end.y - press.point.y) > 3
        if !moved, let mark = press.mark {
            clearSelection()
            viewer.removeMark(mark)
            return
        }
        viewer.markSelection()
    }

    // MARK: Undo for marks

    /// ⌘Z / ⇧⌘Z reach here while the PDF has the keyboard, and only when there's a mark to undo
    /// or redo (otherwise they go on to the window as before).
    @objc func undo(_ sender: Any?) { viewer?.undoMark() }
    @objc func redo(_ sender: Any?) { viewer?.redoMark() }

    override func responds(to selector: Selector!) -> Bool {
        if selector == #selector(undo(_:)) { return viewer?.marks.canUndo ?? false }
        if selector == #selector(redo(_:)) { return viewer?.marks.canRedo ?? false }
        return super.responds(to: selector)
    }

    // MARK: Right-click

    /// PDFKit's menu, with marking the selected text (or taking off the mark clicked) first.
    override func menu(for event: NSEvent) -> NSMenu? {
        let selection = currentSelection.flatMap { ($0.string ?? "").trimmed.isEmpty ? nil : $0.copy() as? PDFSelection }
        menuSelection = selection
        let menu = super.menu(for: event) ?? NSMenu()
        guard let viewer, viewer.isPDFReady else { return menu }
        // PDFKit's own markup items (its style picker, Remove, Add Note) would change the page
        // behind Undo's back and never count as unsaved; Tuff's take their place.
        for item in menu.items.reversed() {
            let action = item.action.map(NSStringFromSelector) ?? ""
            let viewName = item.view.map { String(describing: type(of: $0)) } ?? ""
            if viewName.contains("Markup") || (action.hasPrefix("_") && ["Markup", "Note", "ighlight", "nderline", "trike"].contains { action.contains($0) }) {
                menu.removeItem(item)
            }
        }
        while let first = menu.items.first, first.isSeparatorItem { menu.removeItem(first) }
        for index in stride(from: menu.items.count - 1, to: 0, by: -1)
        where menu.items[index].isSeparatorItem && menu.items[index - 1].isSeparatorItem {
            menu.removeItem(at: index)
        }
        var items: [NSMenuItem] = []
        let point = convert(event.locationInWindow, from: nil)
        if let stamp = viewer.signature(atViewPoint: point) {
            let item = NSMenuItem(title: "Delete Signature", action: #selector(removeMarkItem(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = stamp
            item.image = NSImage(systemSymbolName: "trash", accessibilityDescription: nil)
            items.append(item)
        } else if let note = viewer.note(atViewPoint: point) {
            for (title, action, symbol) in [("Edit Note…", #selector(editNoteItem(_:)), "pencil"), ("Delete Note", #selector(deleteNoteItem(_:)), "trash")] {
                let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
                item.target = self
                item.representedObject = note
                item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
                items.append(item)
            }
        } else if page(for: point, nearest: false) != nil {
            let item = NSMenuItem(title: "Add Note Here…", action: #selector(addNoteItem(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = NSValue(point: point)
            item.image = NSImage(systemSymbolName: "note.text.badge.plus", accessibilityDescription: nil)
            items.append(item)
        }
        if let mark = viewer.mark(atViewPoint: point) {
            let item = NSMenuItem(title: "Remove \(PDFViewer.kindName(mark))", action: #selector(removeMarkItem(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = mark
            item.image = NSImage(systemSymbolName: "eraser", accessibilityDescription: nil)
            items.append(item)
        }
        if selection != nil {
            for style in MarkupStyle.allCases {
                let item = NSMenuItem(title: style.title, action: #selector(markItem(_:)), keyEquivalent: "")
                item.target = self
                item.representedObject = style.rawValue
                let config = NSImage.SymbolConfiguration(paletteColors: [viewer.markupColor.color(for: .underline)])
                item.image = NSImage(systemSymbolName: style.symbol, accessibilityDescription: nil)?.withSymbolConfiguration(config)
                items.append(item)
            }
        }
        guard !items.isEmpty else { return menu }
        if !menu.items.isEmpty { items.append(.separator()) }
        for (index, item) in items.enumerated() { menu.insertItem(item, at: index) }
        return menu
    }

    @objc private func markItem(_ sender: NSMenuItem) {
        guard let style = (sender.representedObject as? String).flatMap(MarkupStyle.init) else { return }
        viewer?.markSelection(menuSelection, style: style)
    }

    @objc private func addNoteItem(_ sender: NSMenuItem) {
        guard let point = (sender.representedObject as? NSValue)?.pointValue else { return }
        viewer?.placeNote(atViewPoint: point)
    }

    @objc private func editNoteItem(_ sender: NSMenuItem) {
        guard let note = sender.representedObject as? PDFAnnotation else { return }
        viewer?.editNote(note)
    }

    @objc private func deleteNoteItem(_ sender: NSMenuItem) {
        guard let note = sender.representedObject as? PDFAnnotation else { return }
        viewer?.whenMarkingAllowed { [weak self] in self?.viewer?.removeNote(note) }
    }

    @objc private func removeMarkItem(_ sender: NSMenuItem) {
        guard let mark = sender.representedObject as? PDFAnnotation else { return }
        viewer?.removeMark(mark)
    }

    /// The web address of the link under the mouse, if there is one.
    private func link(at event: NSEvent) -> URL? {
        let point = convert(event.locationInWindow, from: nil)
        guard let page = page(for: point, nearest: false) else { return nil }
        let onPage = convert(point, to: page)
        guard let annotation = page.annotation(at: onPage) else { return nil }
        if let action = annotation.action as? PDFActionURL { return action.url }
        return annotation.url
    }
}

/// Hosts a viewer's `PDFView`. The view belongs to the viewer, so switching tabs and back keeps
/// its scroll position.
struct PDFCanvas: NSViewRepresentable {
    let viewer: PDFViewer
    let background: NSColor

    func makeNSView(context: Context) -> NSView {
        let host = NSView()
        host.wantsLayer = true
        return host
    }

    func updateNSView(_ host: NSView, context: Context) {
        let view = viewer.view
        if view.backgroundColor != background { view.backgroundColor = background }
        guard view.superview !== host else { return }
        host.subviews.forEach { $0.removeFromSuperview() }
        view.frame = host.bounds
        view.autoresizingMask = [.width, .height]
        host.addSubview(view)
        viewer.focus()
    }
}

extension DownloadManager {
    /// Adds a copy of a file that is already on disk (a PDF the viewer downloaded) to the
    /// downloads folder and the downloads list.
    func addLocalCopy(of file: URL, filename: String, sourceURL: URL?, isPrivate: Bool = false) {
        let destination = Self.uniqueDestination(for: filename)
        let item = DownloadItem(filename: destination.lastPathComponent)
        item.url = sourceURL
        item.isPrivate = isPrivate
        // Extensions (`chrome.downloads`) never see an Incognito window's downloads.
        item.chromeID = isPrivate ? nil : reserveChromeID()
        do {
            try FileManager.default.copyItem(at: file, to: destination)
        } catch {
            item.state = .failed(error.localizedDescription)
            items.insert(item, at: 0)
            return
        }
        let size = (try? destination.resourceValues(forKeys: [.fileSizeKey]).fileSize).flatMap { $0 }.map(Int64.init) ?? 0
        item.destination = destination
        item.fraction = 1
        item.bytesReceived = size
        item.totalBytes = size
        item.finishedAt = Date()
        item.state = .finished
        items.insert(item, at: 0)
        bumpPulse(isPrivate: isPrivate)
        DistributedNotificationCenter.default().post(name: Notification.Name("com.apple.DownloadFileFinished"), object: destination.path)
        let state = Self.window(isPrivate: isPrivate)
        if AppSettings.shared.downloads.showPanelOnStart, state.downloadsButtonShowing {
            state.downloadsVisible = true
        } else {
            state.show(Toast(symbol: "arrow.down.circle.fill", text: "Saved to \(destination.deletingLastPathComponent().lastPathComponent)"))
        }
    }
}

extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}
