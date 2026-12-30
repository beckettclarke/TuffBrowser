import AppKit
import Observation
import SwiftUI
import VisionKit

/// Tuff's own image viewer for one tab, in place of WebKit's bare image page.
///
/// Images come in exactly as PDFs do (`Tab+PDF`, `DocumentFormat.image`): the response streams
/// to a temporary file, a placeholder page holds the address, Back and Forward reuse the file.
/// `PDFViewer` owns this for an image, and keeps doing the loading, history and saving it does for
/// every document; this does the rest.
///
/// Kept cheap: the file is read by ImageIO, a small copy (for the backdrop, colours and the tab's
/// icon) comes first and the full picture is decoded off the main thread; animation frames are
/// decoded one at a time as they come up, and stop when the tab isn't on screen. Live Text only
/// analyses the picture when it is turned on.
@Observable
final class ImageViewer {
    enum Tool: Equatable { case none, picker, liveText }
    enum ZoomMode: Equatable { case fit, fill, custom }
    enum Dropdown: Hashable { case zoom, save, more }
    enum LiveTextState: Equatable { case off, analyzing, ready, nothingFound, failed }

    @ObservationIgnored weak var owner: PDFViewer?
    @ObservationIgnored let canvas = ImageCanvasView()

    private(set) var document: ImageDocument?
    var info: ImageInfo? { document?.info }
    /// The blurred backdrop, once made.
    private(set) var backdrop: NSImage?
    private(set) var appearance: ImageAppearance?
    /// A small copy, for the minimap.
    private(set) var preview: NSImage?
    private(set) var favicon: NSImage?
    /// The picture is shown scaled down (it is bigger than `ImageDocument`'s limits).
    private(set) var reduced = false
    /// The full picture has decoded: until then `shown` is the 320 px thumbnail, so Markup waits.
    private(set) var fullReady = false

    private(set) var orientation = ImageOrientation()
    private(set) var zoomMode: ZoomMode = .fit
    /// Screen points per image pixel.
    private(set) var scale: CGFloat = 1
    /// What "fit" comes to at the current size.
    private(set) var fitScale: CGFloat = 1
    /// The part on show, in 0–1 of the picture, while it is zoomed past fitting; nil otherwise.
    private(set) var viewport: CGRect?

    private(set) var tool: Tool = .none
    private(set) var liveText: LiveTextState = .off
    var dropdown: Dropdown? {
        didSet { if dropdown != nil { showChrome() } }
    }
    var inspectorVisible: Bool {
        didSet { UserDefaults.standard.set(inspectorVisible, forKey: Self.inspectorKey) }
    }
    var transparencyGrid: Bool {
        didSet {
            UserDefaults.standard.set(transparencyGrid, forKey: Self.gridKey)
            canvas.refreshDecor()
        }
    }
    /// The colour under the pointer, while picking.
    private(set) var sample: PixelSample?

    /// The floating controls are up: they fade after the pointer rests for a moment.
    private(set) var chromeVisible = true
    /// The pointer is over the controls: they stay.
    var chromeHeld = false {
        didSet { if chromeHeld { showChrome() } else { scheduleChromeHide() } }
    }

    // Animation
    private(set) var playing = false
    private(set) var frameIndex = 0
    private(set) var speed: Double = 1

    @ObservationIgnored private var base: CGImage?
    /// What is on screen: `base` turned and flipped.
    @ObservationIgnored private(set) var shown: CGImage?
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var playToken = 0
    @ObservationIgnored private var suspended = false
    @ObservationIgnored private var lastPointerMove = Date.distantPast
    @ObservationIgnored private var hideScheduled = false
    @ObservationIgnored private let frameQueue = DispatchQueue(label: "tuff.image.frames", qos: .userInitiated)
    @ObservationIgnored private let frames: NSCache<NSNumber, CGImage> = {
        let cache = NSCache<NSNumber, CGImage>()
        cache.totalCostLimit = 96 * 1024 * 1024
        return cache
    }()
    @ObservationIgnored private var analysisTask: Task<Void, Never>?
    /// The picture is being made ready to print.
    @ObservationIgnored private var printing = false
    /// Callbacks waiting for `fullReady` (so extension captures get the full picture, not the 320 px preview).
    @ObservationIgnored private var fullReadyWaiters: [() -> Void] = []

    private static let inspectorKey = "image.inspectorVisible"
    private static let gridKey = "image.transparencyGrid"
    static let zoomSteps: [CGFloat] = [0.02, 0.05, 0.1, 0.25, 0.33, 0.5, 0.67, 0.75, 1, 1.25, 1.5, 2, 3, 4, 6, 8, 12, 16, 24, 32]
    static let speeds: [Double] = [0.5, 1, 1.5, 2]

    static var liveTextSupported: Bool { ImageAnalyzer.isSupported }

    init(owner: PDFViewer) {
        self.owner = owner
        let defaults = UserDefaults.standard
        inspectorVisible = defaults.bool(forKey: Self.inspectorKey)
        transparencyGrid = defaults.bool(forKey: Self.gridKey)
        canvas.viewer = self
    }

    var isReady: Bool { owner?.isReady ?? false }
    var tab: Tab? { owner?.tab }
    var filename: String { owner?.filename ?? "Image" }
    var url: URL? { owner?.url }
    var isAnimated: Bool { document?.isAnimated ?? false }
    var frameCount: Int { isAnimated ? document?.frameDelays.count ?? 1 : 1 }

    /// The tab's title: "photo.jpg (4032×3024)", as Chrome and Firefox put it.
    func title(for filename: String) -> String {
        guard let info else { return filename }
        return "\(filename) (\(info.pixelWidth)×\(info.pixelHeight))"
    }

    /// The size the picture takes up at 100%, the way it is turned.
    var orientedSize: CGSize {
        guard let info else { return .zero }
        let w = CGFloat(info.pixelWidth), h = CGFloat(info.pixelHeight)
        return orientation.quarterTurns % 2 == 1 ? CGSize(width: h, height: w) : CGSize(width: w, height: h)
    }

    // MARK: Loading

    /// Opens the image in `file`, all of it off the main thread (a 48 MP PNG takes a second
    /// for its thumbnail alone). `completion` gets false when ImageIO can't read it, and isn't
    /// called if another picture is opened or the viewer closes first.
    func load(file: URL, completion: @escaping (Bool) -> Void) {
        close()
        let gen = generation
        frameQueue.async { [weak self] in
            guard let document = ImageDocument(file: file) else {
                DispatchQueue.main.async {
                    guard let self, self.generation == gen else { return }
                    self.flushFullReadyWaiters()
                    completion(false)
                }
                return
            }
            // A small copy first, so there is something on screen (and an icon for the tab)
            // while the full picture decodes.
            let thumbnail = document.thumbnail(side: 320)
            DispatchQueue.main.async {
                guard let self, self.generation == gen else { return }
                self.document = document
                self.reduced = ImageDocument.displayScale(width: document.info.pixelWidth, height: document.info.pixelHeight) < 1
                self.frameIndex = 0
                if let thumbnail {
                    self.preview = NSImage(cgImage: thumbnail, size: NSSize(width: thumbnail.width, height: thumbnail.height))
                    self.favicon = Self.favicon(from: thumbnail)
                    self.base = thumbnail
                    self.shown = thumbnail
                }
                self.canvas.show(image: thumbnail, size: self.orientedSize, refit: true)
                completion(true)
            }

            let full = document.displayImage()
            var appearance = (thumbnail ?? full).map(ImageAnalysisMath.appearance(of:)) ?? .neutral
            let blurred = (thumbnail ?? full).flatMap(ImageBackdrop.blurred)
            appearance.backdropLuminance = blurred.flatMap(ImageAnalysisMath.averageLuminance(of:))
            DispatchQueue.main.async {
                guard let self, self.generation == gen else { return }
                withAnimation(.easeOut(duration: 0.35)) {
                    self.appearance = appearance
                    self.backdrop = blurred.map { NSImage(cgImage: $0, size: NSSize(width: $0.width, height: $0.height)) }
                }
                if let full {
                    self.base = full
                    if document.isAnimated { self.frames.setObject(full, forKey: 0, cost: Self.cost(full)) }
                    self.redraw()
                }
                self.fullReady = true
                self.flushFullReadyWaiters()
                if document.isAnimated { self.play() }
            }
        }
    }

    /// Runs `body` once the full-size image has decoded (at once if it already has, or if no
    /// image is loading). Also flushes if the viewer closes or reloads.
    func whenFullReady(_ body: @escaping () -> Void) {
        if fullReady || document == nil {
            body()
            return
        }
        fullReadyWaiters.append(body)
    }

    private func flushFullReadyWaiters() {
        guard !fullReadyWaiters.isEmpty else { return }
        let waiters = fullReadyWaiters
        fullReadyWaiters = []
        for waiter in waiters { waiter() }
    }

    /// Renders what the viewer shows (without its floating controls) into an `NSImage` matching
    /// `WKWebView.takeSnapshot` coordinates (top-down points in `viewport`). Works for background
    /// tabs whose canvas isn't mounted in a window.
    func snapshot(
        viewport: CGSize,
        rect: CGRect? = nil,
        scale: CGFloat = 2,
        snapshotWidth: CGFloat? = nil,
        wholeImage: Bool = false,
        completion: @escaping (NSImage?) -> Void
    ) {
        whenFullReady { [weak self] in
            guard let self, let shown = self.shown else { completion(nil); return }
            let imageSize = self.orientedSize.width > 0 && self.orientedSize.height > 0
                ? self.orientedSize
                : CGSize(width: shown.width, height: shown.height)
            let viewSize: CGSize
            if viewport.width >= 1, viewport.height >= 1 {
                viewSize = viewport
            } else if self.canvas.bounds.width >= 1, self.canvas.bounds.height >= 1 {
                viewSize = self.canvas.bounds.size
            } else {
                let fit = min(1, 1200 / max(1, imageSize.width), 800 / max(1, imageSize.height))
                viewSize = CGSize(width: max(1, (imageSize.width * fit).rounded()), height: max(1, (imageSize.height * fit).rounded()))
            }

            let imageRect: CGRect
            if !wholeImage, self.zoomMode != .fit, let laidOut = self.canvas.imageFrameInTopDown(),
               abs(self.canvas.bounds.width - viewSize.width) <= 2, abs(self.canvas.bounds.height - viewSize.height) <= 2 {
                imageRect = laidOut
            } else {
                let margin = min(28, min(viewSize.width, viewSize.height) * 0.1)
                let room = CGSize(width: max(1, viewSize.width - margin * 2), height: max(1, viewSize.height - margin * 2))
                let fit = min(1, room.width / max(1, imageSize.width), room.height / max(1, imageSize.height))
                let w = imageSize.width * fit, h = imageSize.height * fit
                imageRect = CGRect(x: (viewSize.width - w) / 2, y: (viewSize.height - h) / 2, width: w, height: h)
            }

            let captureRect: CGRect
            if let rect, !rect.isNull, !rect.isEmpty {
                captureRect = rect
            } else {
                captureRect = CGRect(origin: .zero, size: viewSize)
            }

            let pointSize: CGSize
            if let snapshotWidth, snapshotWidth > 0, captureRect.width > 0 {
                pointSize = CGSize(width: snapshotWidth, height: max(1, (snapshotWidth * captureRect.height / captureRect.width).rounded()))
            } else {
                pointSize = captureRect.size
            }
            let maxPixels: CGFloat = 60_000_000
            let maxSide: CGFloat = 16_384
            var pixelScale = max(1, scale)
            let area = pointSize.width * pointSize.height
            if area * pixelScale * pixelScale > maxPixels { pixelScale = (maxPixels / max(1, area)).squareRoot() }
            let longest = max(pointSize.width, pointSize.height)
            if longest * pixelScale > maxSide { pixelScale = maxSide / max(1, longest) }
            let pixelWidth = max(1, Int((pointSize.width * pixelScale).rounded()))
            let pixelHeight = max(1, Int((pointSize.height * pixelScale).rounded()))

            guard let context = CGContext(
                data: nil, width: pixelWidth, height: pixelHeight, bitsPerComponent: 8, bytesPerRow: 0,
                space: CGColorSpace(name: CGColorSpace.sRGB)!,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) else { completion(nil); return }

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

            let appAppearance = self.tab?.browser?.window?.effectiveAppearance ?? NSApp?.effectiveAppearance
            let dark = appAppearance?.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            let tint = self.tab?.browser?.currentTint ?? NSColor(white: dark ? 0.14 : 0.88, alpha: 1)
            let palette = PDFPalette(tint: tint, dark: dark)
            context.setFillColor(palette.canvas.cgColor)
            context.fill(CGRect(x: 0, y: 0, width: pixelWidth, height: pixelHeight))

            if let backdropImage = self.backdrop?.cgImage(forProposedRect: nil, context: nil, hints: nil),
               let appearance = self.appearance {
                let viewBounds = toBottomUp(CGRect(origin: .zero, size: viewSize))
                let bw = CGFloat(backdropImage.width), bh = CGFloat(backdropImage.height)
                if bw > 0, bh > 0 {
                    let fill = max(viewBounds.width / bw, viewBounds.height / bh)
                    let dw = bw * fill, dh = bh * fill
                    context.interpolationQuality = .high
                    context.draw(backdropImage, in: CGRect(x: viewBounds.midX - dw / 2, y: viewBounds.midY - dh / 2, width: dw, height: dh))
                    let tone = BackdropTone.make(
                        averageLuminance: appearance.backdropLuminance ?? appearance.averageLuminance,
                        edgeLuminance: appearance.edgeLuminance, dark: dark
                    )
                    context.setFillColor(CGColor(gray: tone.towardsWhite ? 1 : 0, alpha: tone.amount))
                    context.fill(viewBounds)
                }
            }

            let destRect = toBottomUp(imageRect)
            if self.transparencyGrid, self.info?.hasAlpha == true {
                Self.drawTransparencyGrid(in: destRect, squarePoints: 8, scale: min(sx, sy), context: context)
            }
            let pointsPerPixel = imageRect.width / max(1, CGFloat(shown.width))
            context.interpolationQuality = pointsPerPixel >= 3.99 ? .none : .high
            context.draw(shown, in: destRect)

            guard let cgImage = context.makeImage() else { completion(nil); return }
            completion(NSImage(cgImage: cgImage, size: pointSize))
        }
    }

    private static func drawTransparencyGrid(in rect: CGRect, squarePoints: CGFloat, scale: CGFloat, context: CGContext) {
        let step = max(4, (squarePoints * scale).rounded())
        context.saveGState()
        context.clip(to: rect)
        context.setFillColor(CGColor(gray: 0.78, alpha: 1))
        context.fill(rect)
        context.setFillColor(CGColor(gray: 0.62, alpha: 1))
        let cols = Int(ceil(rect.width / step))
        let rows = Int(ceil(rect.height / step))
        for row in 0..<rows {
            for col in 0..<cols where (row + col) % 2 == 0 {
                context.fill(CGRect(x: rect.minX + CGFloat(col) * step, y: rect.minY + CGFloat(row) * step, width: step, height: step))
            }
        }
        context.restoreGState()
    }

    /// Lets go of the picture and everything made from it.
    func close() {
        generation += 1
        stopPlayback()
        analysisTask?.cancel()
        analysisTask = nil
        canvas.clearLiveText()
        frames.removeAllObjects()
        document = nil
        fullReady = false
        base = nil
        shown = nil
        backdrop = nil
        appearance = nil
        preview = nil
        sample = nil
        viewport = nil
        orientation = ImageOrientation()
        zoomMode = .fit
        if tool != .none { tool = .none }
        liveText = .off
        flushFullReadyWaiters()
    }

    private static func favicon(from image: CGImage) -> NSImage {
        let side: CGFloat = 32
        let icon = NSImage(size: NSSize(width: side, height: side), flipped: false) { rect in
            let w = CGFloat(image.width), h = CGFloat(image.height)
            let s = min(rect.width / w, rect.height / h)
            let target = CGRect(x: (rect.width - w * s) / 2, y: (rect.height - h * s) / 2, width: w * s, height: h * s)
            NSBezierPath(roundedRect: target, xRadius: 5, yRadius: 5).addClip()
            NSGraphicsContext.current?.cgContext.interpolationQuality = .high
            NSGraphicsContext.current?.cgContext.draw(image, in: target)
            return true
        }
        return icon
    }

    private static func cost(_ image: CGImage) -> Int { image.bytesPerRow * image.height }

    /// Puts `base`, turned and flipped, on screen.
    private func redraw(refit: Bool = false) {
        guard let base else { return }
        let orientation = self.orientation
        if orientation.isIdentity {
            shown = base
            canvas.show(image: base, size: orientedSize, refit: refit)
            return
        }
        let gen = generation
        frameQueue.async { [weak self] in
            let turned = orientation.apply(to: base)
            DispatchQueue.main.async {
                guard let self, self.generation == gen, self.orientation == orientation else { return }
                self.shown = turned
                self.canvas.show(image: turned, size: self.orientedSize, refit: refit)
            }
        }
    }

    // MARK: Zoom

    func setZoom(_ mode: ZoomMode, scale value: CGFloat? = nil) {
        zoomMode = mode
        switch mode {
        case .fit: canvas.zoomToFit()
        case .fill: canvas.zoomToFill()
        case .custom: canvas.zoom(to: value ?? scale, around: nil)
        }
        showChrome()
    }

    func zoomIn() {
        let next = Self.zoomSteps.first { $0 > scale * 1.01 } ?? Self.zoomSteps.last!
        setZoom(.custom, scale: next)
    }

    func zoomOut() {
        let next = Self.zoomSteps.last { $0 < scale * 0.99 } ?? Self.zoomSteps.first!
        setZoom(.custom, scale: next)
    }

    /// Double-click: from fitting to 100% (or twice the fit, for a small picture) at the point
    /// clicked, and back.
    func toggleZoom(at point: CGPoint?) {
        if abs(scale - fitScale) < 0.01 || zoomMode == .fit {
            zoomMode = .custom
            canvas.zoom(to: fitScale >= 0.99 ? min(32, max(2, fitScale * 2)) : 1, around: point)
        } else {
            setZoom(.fit)
        }
    }

    var zoomLabel: String { "\(Int((scale * 100).rounded()))%" }

    /// From the canvas, as the zoom changes (a pinch, a resize, a command).
    func canvasDidZoom(scale: CGFloat, fit: CGFloat, viewport: CGRect?, userChange: Bool) {
        if abs(self.scale - scale) > 0.0005 { self.scale = scale }
        if abs(fitScale - fit) > 0.0005 { fitScale = fit }
        if self.viewport != viewport { self.viewport = viewport }
        if userChange, zoomMode != .custom { zoomMode = .custom }
    }

    /// The minimap was clicked or dragged: centre the view on that part of the picture.
    func pan(toNormalized point: CGPoint) { canvas.center(onNormalized: point) }

    // MARK: Turning

    func rotate(clockwise: Bool) {
        orientation.rotate(clockwise: clockwise)
        orientationChanged()
    }

    func flip(horizontal: Bool) {
        orientation.flip(horizontal: horizontal)
        orientationChanged()
    }

    func resetOrientation() {
        guard !orientation.isIdentity else { return }
        orientation = ImageOrientation()
        orientationChanged()
    }

    private func orientationChanged() {
        frames.removeAllObjects()
        zoomMode = zoomMode == .fill ? .fill : .fit
        if liveText != .off { analyzeForLiveText() }
        guard isAnimated, let document else {
            redraw(refit: true)
            return
        }
        // A cached frame on show may not be `base`: decode the one on show again, off the main thread.
        let index = frameIndex, gen = generation
        frameQueue.async { [weak self] in
            let raw = document.frame(index)
            DispatchQueue.main.async {
                guard let self, self.generation == gen else { return }
                if let raw, self.frameIndex == index { self.base = raw }
                self.redraw(refit: true)
            }
        }
    }

    // MARK: Tools

    func setTool(_ new: Tool) {
        let tool = self.tool == new ? .none : new
        if tool == .liveText, !Self.liveTextSupported { return }
        self.tool = tool
        sample = nil
        if tool == .liveText {
            if playing { pause() }
            analyzeForLiveText()
        } else {
            analysisTask?.cancel()
            canvas.clearLiveText()
            liveText = .off
        }
        canvas.toolChanged()
        showChrome()
    }

    private func analyzeForLiveText() {
        analysisTask?.cancel()
        guard let shown else { return }
        liveText = .analyzing
        let gen = generation
        analysisTask = Task { @MainActor [weak self] in
            let analyzer = ImageAnalyzer()
            let configuration = ImageAnalyzer.Configuration([.text, .machineReadableCode, .visualLookUp])
            do {
                let analysis = try await analyzer.analyze(shown, orientation: .up, configuration: configuration)
                guard let self, !Task.isCancelled, self.generation == gen, self.tool == .liveText else { return }
                self.canvas.showLiveText(analysis)
                self.liveText = analysis.hasResults(for: [.text, .machineReadableCode, .visualLookUp]) ? .ready : .nothingFound
            } catch {
                guard let self, !Task.isCancelled, self.generation == gen else { return }
                self.liveText = .failed
            }
        }
        // The analysis runs in a system service that can stall (seen when Vision's models
        // aren't available): say so rather than spin forever. A late answer still shows.
        DispatchQueue.main.asyncAfter(deadline: .now() + 20) { [weak self] in
            guard let self, self.generation == gen, self.tool == .liveText, self.liveText == .analyzing else { return }
            self.liveText = .failed
        }
    }

    /// From the canvas, as the pointer moves over the picture with the picker on.
    func pick(at point: CGPoint?) {
        guard tool == .picker, let point, let shown else {
            if sample != nil { sample = nil }
            return
        }
        let size = orientedSize
        guard size.width > 0, point.x >= 0, point.y >= 0, point.x < size.width, point.y < size.height else {
            if sample != nil { sample = nil }
            return
        }
        let sx = Int(point.x * CGFloat(shown.width) / size.width)
        let sy = Int(point.y * CGFloat(shown.height) / size.height)
        guard let c = PixelSample.read(shown, x: min(sx, shown.width - 1), y: min(sy, shown.height - 1)) else { return }
        let new = PixelSample(x: Int(point.x), y: Int(point.y), red: c.r, green: c.g, blue: c.b, alpha: c.a)
        if new != sample { sample = new }
    }

    func copySample() {
        guard let sample else { return }
        copyText(sample.hex, toast: "Copied \(sample.hex)", symbol: "eyedropper")
    }

    func copyText(_ text: String, toast: String, symbol: String = "doc.on.doc") {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        tab?.browser?.show(Toast(symbol: symbol, text: toast))
    }

    // MARK: The floating controls

    /// The pointer moved over the viewer: bring the controls up, and fade them once it rests.
    func pointerMoved() { showChrome() }

    /// Brings the controls up for a couple of seconds (or longer, while the pointer moves).
    func showChrome() {
        lastPointerMove = max(lastPointerMove, Date())
        if !chromeVisible { withAnimation(.easeOut(duration: 0.18)) { chromeVisible = true } }
        scheduleChromeHide()
    }

    /// The pointer left the viewer.
    func pointerLeft() {
        lastPointerMove = Date().addingTimeInterval(-1.4)
        scheduleChromeHide()
    }

    private func scheduleChromeHide() {
        guard !hideScheduled else { return }
        hideScheduled = true
        let wait = max(0.1, 2 - Date().timeIntervalSince(lastPointerMove))
        DispatchQueue.main.asyncAfter(deadline: .now() + wait) { [weak self] in
            guard let self else { return }
            self.hideScheduled = false
            guard self.chromeVisible else { return }
            if self.chromeHeld || self.dropdown != nil || !self.isReady { return }
            if Date().timeIntervalSince(self.lastPointerMove) < 1.95 {
                self.scheduleChromeHide()
                return
            }
            withAnimation(.easeOut(duration: 0.35)) { self.chromeVisible = false }
        }
    }

    // MARK: Animation

    func play() {
        guard isAnimated else { return }
        if tool == .liveText { setTool(.none) }
        playing = true
        suspended = false
        playToken += 1
        scheduleNextFrame(playToken)
    }

    func pause() {
        playing = false
        playToken += 1
    }

    func togglePlayback() { playing ? pause() : play() }

    private func stopPlayback() {
        playing = false
        suspended = false
        playToken += 1
    }

    func setSpeed(_ value: Double) {
        speed = value
        if playing { play() }
    }

    func cycleSpeed() {
        let i = Self.speeds.firstIndex(of: speed) ?? 1
        setSpeed(Self.speeds[(i + 1) % Self.speeds.count])
    }

    func step(forward: Bool) {
        guard isAnimated else { return }
        pause()
        showFrame((frameIndex + (forward ? 1 : frameCount - 1)) % frameCount)
    }

    func seek(to index: Int) {
        guard isAnimated else { return }
        if playing { pause() }
        showFrame(max(0, min(index, frameCount - 1)))
    }

    /// The canvas came back on screen: an animation that stopped for it carries on.
    func canvasVisibilityChanged(visible: Bool) {
        if visible, suspended, playing {
            suspended = false
            playToken += 1
            scheduleNextFrame(playToken)
        }
    }

    private func scheduleNextFrame(_ token: Int) {
        guard let document, document.frameDelays.indices.contains(frameIndex) else { return }
        let delay = document.frameDelays[frameIndex] / speed
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, self.playing, token == self.playToken else { return }
            // Nothing decodes while the tab is out of sight.
            guard self.canvas.isShowing else {
                self.suspended = true
                return
            }
            self.showFrame((self.frameIndex + 1) % self.frameCount) { [weak self] in
                guard let self, self.playing, token == self.playToken else { return }
                self.scheduleNextFrame(token)
            }
        }
    }

    private func showFrame(_ index: Int, then: (() -> Void)? = nil) {
        guard let document else { return }
        let gen = generation
        let orientation = self.orientation
        let size = orientedSize
        if let cached = frames.object(forKey: NSNumber(value: index)) {
            present(frame: cached, index: index, raw: nil, size: size)
            then?()
            return
        }
        frameQueue.async { [weak self] in
            guard let raw = document.frame(index) else { return }
            let turned = orientation.isIdentity ? raw : (orientation.apply(to: raw) ?? raw)
            DispatchQueue.main.async {
                guard let self, self.generation == gen, self.orientation == orientation else { return }
                self.frames.setObject(turned, forKey: NSNumber(value: index), cost: Self.cost(turned))
                self.present(frame: turned, index: index, raw: raw, size: size)
                then?()
            }
        }
    }

    private func present(frame: CGImage, index: Int, raw: CGImage?, size: CGSize) {
        if let raw { base = raw }
        shown = frame
        frameIndex = index
        canvas.show(image: frame, size: size, refit: false)
    }

    // MARK: Actions

    /// What "as shown" means for a copy or a download: the current frame (the still image, for a
    /// still), turned and flipped. Made from the file at its true size, not from what is on screen.
    private var shownPNGRecipe: (data: Data, index: Int, animated: Bool, orientation: ImageOrientation)? {
        guard let document, let data = document.data() else { return nil }
        let animated = document.isAnimated
        return (data, animated ? frameIndex : document.stillIndex, animated, orientation)
    }

    func copyImage() {
        guard let document else { return }
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        // The file itself when the picture is as it came (an animation stays one), plus a PNG
        // of what is on screen for apps that don't read the format. The PNG is only made if an
        // app asks for it, from the file's bytes, so it still works once the tab has closed.
        let item = NSPasteboardItem()
        var types: [NSPasteboard.PasteboardType] = []
        if orientation.isIdentity, let type = document.info.typeIdentifier, let data = document.data() {
            let type = NSPasteboard.PasteboardType(type)
            item.setData(data, forType: type)
            types.append(type)
        }
        if !types.contains(.png), let recipe = shownPNGRecipe {
            let provider = ImagePNGProvider(data: recipe.data, index: recipe.index, animated: recipe.animated, orientation: recipe.orientation)
            item.setDataProvider(provider, forTypes: [.png])
            ImagePNGProvider.current = provider
        }
        pasteboard.writeObjects([item])
        tab?.browser?.show(Toast(symbol: "photo.on.rectangle", text: "Copied image"))
    }

    /// ⌘P: prints the picture as it is on screen (this frame, turned and flipped) fitted to the
    /// page, the page turned to suit it. The picture is decoded off the main thread at the size
    /// the printer can use, and AppKit draws the pages on a thread of its own.
    /// `toPDF` (debug scripts) saves the pages to that file without the print panel.
    func print(toPDF file: URL? = nil) {
        guard !printing, let recipe = shownPNGRecipe, let window = tab?.browser?.window ?? canvas.window else { return }
        let info = (NSPrintInfo.shared.copy() as? NSPrintInfo) ?? NSPrintInfo()
        if let file {
            info.jobDisposition = .save
            info.dictionary()[NSPrintInfo.AttributeKey.jobSavingURL] = file
        }
        let layout = ImagePrintLayout(imageSize: orientedSize, printInfo: info)
        layout.apply(to: info)
        printing = true
        let title = filename
        let browser = tab?.browser
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let image = ImageDocument.printImage(
                from: recipe.data, index: recipe.index, animated: recipe.animated,
                orientation: recipe.orientation, maxPixels: layout.pixelSize
            )
            DispatchQueue.main.async {
                self?.printing = false
                guard let image else {
                    browser?.show(Toast(symbol: "exclamationmark.triangle.fill", text: "Couldn’t print the image"))
                    return
                }
                let view = ImagePrintView(image: image, size: layout.pointSize)
                let operation = NSPrintOperation(view: view, printInfo: info)
                operation.jobTitle = title
                operation.canSpawnSeparateThread = true
                if file != nil {
                    operation.showsPrintPanel = false
                    operation.showsProgressPanel = false
                }
                operation.runModal(for: window, delegate: nil, didRun: nil, contextInfo: nil)
            }
        }
    }

    /// Can be printed now (⌘P's menu item).
    var canPrint: Bool { document != nil && !printing }

    func copyAddress() {
        guard let url else { return }
        copyText(url.isFileURL ? url.path : url.absoluteString, toast: "Copied image address", symbol: "link")
    }

    /// Saves the file as it is.
    func save() { owner?.saveCopy() }

    /// Saves the file in another format (the right-click menu's conversions).
    func save(as format: ImageFormat) {
        guard let document else { return }
        let name = ((filename as NSString).deletingPathExtension) + "." + format.fileExtension
        let source = document.source
        let data = document.data()
        let sourceURL = url
        let isPrivate = tab?.browser?.isPrivate ?? false
        let browser = tab?.browser
        DispatchQueue.global(qos: .userInitiated).async {
            let encoded = ImageConversion.encode(source, data: data, as: format)
            DispatchQueue.main.async {
                guard let encoded else {
                    browser?.show(Toast(symbol: "exclamationmark.triangle.fill", text: "Couldn’t convert the image"))
                    return
                }
                Self.saveData(encoded, named: name, sourceURL: sourceURL, isPrivate: isPrivate)
            }
        }
    }

    /// Saves the frame on screen as a PNG, at the picture's true size.
    func saveFrame() {
        guard let recipe = shownPNGRecipe else { return }
        let base = (filename as NSString).deletingPathExtension
        let name = isAnimated ? "\(base) – frame \(frameIndex + 1).png" : "\(base).png"
        let sourceURL = url
        let isPrivate = tab?.browser?.isPrivate ?? false
        let browser = tab?.browser
        DispatchQueue.global(qos: .userInitiated).async {
            let png = ImageDocument.png(from: recipe.data, index: recipe.index, animated: recipe.animated, orientation: recipe.orientation)
            DispatchQueue.main.async {
                guard let png else {
                    browser?.show(Toast(symbol: "exclamationmark.triangle.fill", text: "Couldn’t save the image"))
                    return
                }
                Self.saveData(png, named: name, sourceURL: sourceURL, isPrivate: isPrivate)
            }
        }
    }

    private static func saveData(_ data: Data, named name: String, sourceURL: URL?, isPrivate: Bool) {
        let temporary = PDFFiles.newFile(extension: (name as NSString).pathExtension)
        guard (try? data.write(to: temporary)) != nil else { return }
        DownloadManager.shared.addLocalCopy(of: temporary, filename: name, sourceURL: sourceURL, isPrivate: isPrivate)
        PDFFiles.remove([temporary])
    }

    func openInApp() { owner?.openInApp() }

    var appName: String? { owner?.appName }

    func showInFinder() {
        guard let url, url.isFileURL else { return }
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    func share() {
        guard let file = owner?.namedCopy() else { return }
        let picker = NSSharingServicePicker(items: [file])
        let bounds = canvas.bounds
        let anchor = NSRect(x: bounds.midX - 1, y: bounds.maxY - 58, width: 2, height: 2)
        picker.show(relativeTo: anchor, of: canvas, preferredEdge: .minY)
    }

    /// Looks the picture up with Google Lens in a new tab. Lens is handed the image's address
    /// (never the file), and only when asked; an Incognito window checks first.
    func searchWithGoogleLens() {
        guard let url, let lens = ReverseImageSearch.googleLens(for: url), let tab, let browser = tab.browser else { return }
        guard browser.isPrivate else {
            browser.newTab(url: lens, select: true, after: tab)
            return
        }
        Task { @MainActor [weak tab, weak browser] in
            var prompt = Prompt(
                symbol: "magnifyingglass",
                title: "Search with Google Lens?",
                message: "Google will be sent this image’s address and can fetch the image. This window is Incognito, so Tuff asks first.",
                confirmTitle: "Search"
            )
            prompt.browser = browser
            guard await PromptPresenter.present(prompt), let tab, let browser else { return }
            browser.newTab(url: lens, select: true, after: tab)
        }
    }

    var canSearchByImage: Bool { url.flatMap(ReverseImageSearch.googleLens(for:)) != nil }

    /// Opens the picture as it is shown in the markup editor (draw, crop, then copy or save).
    /// Waits for the full picture (`fullReady`); one bigger than the display limits is edited as
    /// the scaled-down copy on screen, and the user is told its size.
    func markup() {
        guard fullReady, let shown, let browser = tab?.browser else { return }
        if playing { pause() }
        let w = CGFloat(shown.width), h = CGFloat(shown.height)
        if reduced {
            browser.show(Toast(symbol: "info.circle", text: "Markup uses a \(shown.width) × \(shown.height) copy of this big picture"))
        }
        // Strokes are sized in points: a big photo gets a point size that fits the editor, so a
        // "medium" pen is as thick on it as on a screenshot.
        let pixelScale = max(1, max(w, h) / 1400)
        let session = ScreenshotSession(
            image: shown, pointSize: CGSize(width: w / pixelScale, height: h / pixelScale),
            mode: .visible, title: filename, accent: browser.currentTint.derivedAccent
        )
        session.markupName = filename
        withAnimation(Motion.snappy) { browser.screenshot = session }
    }

    func focus() { owner?.focus() }

    // MARK: Keys

    /// Single-key shortcuts while the picture has the keyboard. True when the key was used.
    func handleKey(_ event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection([.command, .control, .option])
        guard flags.isEmpty, isReady else { return false }
        if event.keyCode == 53 {
            // Esc: a menu, then a tool.
            if dropdown != nil { dropdown = nil; return true }
            if tool != .none { setTool(.none); return true }
            return false
        }
        if event.keyCode == 49, isAnimated { togglePlayback(); return true }
        guard let key = event.charactersIgnoringModifiers else { return false }
        let shift = event.modifierFlags.contains(.shift)
        switch key {
        case "0": setZoom(.fit)
        case "1": setZoom(.custom, scale: 1)
        case "2": setZoom(.custom, scale: 2)
        case "+", "=": zoomIn()
        case "-", "_": zoomOut()
        case "r", "R": rotate(clockwise: !shift)
        case "f": flip(horizontal: true)
        case "F": flip(horizontal: false)
        case "i", "I": inspectorVisible.toggle()
        case "c", "C": setTool(.picker)
        case "t", "T": if Self.liveTextSupported { setTool(.liveText) } else { return false }
        case "m", "M": markup()
        case "g", "G": if info?.hasAlpha == true { transparencyGrid.toggle() } else { return false }
        case ",", "<": if isAnimated { step(forward: false) } else { return false }
        case ".", ">": if isAnimated { step(forward: true) } else { return false }
        default: return false
        }
        return true
    }
}

/// Makes the PNG of a copied picture when an app asks for it (`ImageViewer.copyImage`), from the
/// file's bytes, so it works after the tab has closed and costs nothing if no one pastes.
final class ImagePNGProvider: NSObject, NSPasteboardItemDataProvider {
    /// The pasteboard item doesn't keep its provider: this does, until the pasteboard changes.
    static var current: ImagePNGProvider?

    private let data: Data
    private let index: Int
    private let animated: Bool
    private let orientation: ImageOrientation

    init(data: Data, index: Int, animated: Bool, orientation: ImageOrientation) {
        self.data = data
        self.index = index
        self.animated = animated
        self.orientation = orientation
    }

    func pasteboard(_ pasteboard: NSPasteboard?, item: NSPasteboardItem, provideDataForType type: NSPasteboard.PasteboardType) {
        guard let png = ImageDocument.png(from: data, index: index, animated: animated, orientation: orientation) else { return }
        item.setData(png, forType: type)
    }

    func pasteboardFinishedWithDataProvider(_ pasteboard: NSPasteboard) {
        if Self.current === self { Self.current = nil }
    }
}

// MARK: - Printing

/// Where a picture goes on the printed page: fitted to the printable area, the paper turned to
/// suit its shape, and how many pixels that takes (no more than the picture has, nor than
/// 300 per inch, which is what photo printing uses).
struct ImagePrintLayout: Equatable {
    var landscape: Bool
    /// The picture's size on paper, in points.
    var pointSize: CGSize
    /// The pixels to print it with.
    var pixelSize: CGSize

    static let pixelsPerInch: CGFloat = 300

    init(imageSize: CGSize, printInfo: NSPrintInfo) {
        landscape = imageSize.width > imageSize.height
        var paper = printInfo.paperSize
        // `paperSize` follows the orientation; work it out for the one we're about to set.
        if (paper.width > paper.height) != landscape { paper = CGSize(width: paper.height, height: paper.width) }
        let area = CGSize(
            width: max(1, paper.width - printInfo.leftMargin - printInfo.rightMargin),
            height: max(1, paper.height - printInfo.topMargin - printInfo.bottomMargin)
        )
        let w = max(1, imageSize.width), h = max(1, imageSize.height)
        let fit = min(area.width / w, area.height / h)
        pointSize = CGSize(width: (w * fit).rounded(.down), height: (h * fit).rounded(.down))
        let pixels = min(1, fit * Self.pixelsPerInch / 72)
        pixelSize = CGSize(width: max(1, (w * pixels).rounded()), height: max(1, (h * pixels).rounded()))
    }

    func apply(to info: NSPrintInfo) {
        info.orientation = landscape ? .landscape : .portrait
        info.horizontalPagination = .fit
        info.verticalPagination = .fit
        info.isHorizontallyCentered = true
        info.isVerticallyCentered = true
    }
}

/// The page a picture prints on: the picture filling the view.
final class ImagePrintView: NSView {
    private let image: CGImage

    init(image: CGImage, size: CGSize) {
        self.image = image
        super.init(frame: CGRect(origin: .zero, size: size))
    }

    required init?(coder: NSCoder) { nil }

    override func draw(_ dirtyRect: NSRect) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        context.interpolationQuality = .high
        context.draw(image, in: bounds)
    }
}
