import AppKit
import SwiftUI
import VisionKit

/// Where the picture is drawn: a magnifying scroll view (pinch, ⌘-scroll, double-click to zoom;
/// drag to pan) holding the picture as one layer, with its outline, shadow and transparency grid
/// drawn behind it at screen size. The canvas belongs to its `ImageViewer`, so switching tabs
/// and back keeps the zoom and scroll position.
final class ImageCanvasView: NSView {
    weak var viewer: ImageViewer?

    private let decor = ImageDecorView()
    private let scrollView = ImageScrollView()
    private let clip = CenteringClipView()
    private let content = ImageContentView()
    private var overlay: ImageAnalysisOverlayView?
    private var imageSize: CGSize = .zero
    /// The width in pixels of the image handed over (smaller than `imageSize` when scaled down).
    private var imagePixelWidth: CGFloat = 0
    private var lastSize: CGSize = .zero
    private var applyingZoom = false
    private var trackingArea: NSTrackingArea?
    private var dragStart: (point: NSPoint, origin: NSPoint)?
    private var pendingRefit = false

    /// Room left around a fitted picture.
    private static let margin: CGFloat = 28

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.masksToBounds = true

        decor.frame = bounds
        decor.autoresizingMask = [.width, .height]
        addSubview(decor)

        clip.drawsBackground = false
        clip.postsBoundsChangedNotifications = true
        scrollView.contentView = clip
        scrollView.drawsBackground = false
        scrollView.hasHorizontalScroller = true
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.scrollerStyle = .overlay
        scrollView.allowsMagnification = true
        scrollView.minMagnification = 0.01
        scrollView.maxMagnification = 64
        scrollView.horizontalScrollElasticity = .allowed
        scrollView.verticalScrollElasticity = .allowed
        scrollView.frame = bounds
        scrollView.autoresizingMask = [.width, .height]
        scrollView.canvas = self
        scrollView.documentView = content
        content.canvas = self
        addSubview(scrollView)

        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(viewChanged), name: NSView.boundsDidChangeNotification, object: clip)
        center.addObserver(self, selector: #selector(magnifyEnded), name: NSScrollView.didEndLiveMagnifyNotification, object: scrollView)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    deinit { NotificationCenter.default.removeObserver(self) }

    /// On screen in a visible window: an animation only advances then.
    var isShowing: Bool {
        guard let window, window.isVisible, window.occlusionState.contains(.visible) else { return false }
        return !isHiddenOrHasHiddenAncestor
    }

    // MARK: Showing a picture

    /// Shows `image` as a picture `size` points across at 100% (its true pixel size, even when the
    /// image handed over is a scaled-down copy). `refit`: fit it to the view again.
    func show(image: CGImage?, size: CGSize, refit: Bool) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        content.layer?.contents = image
        imagePixelWidth = CGFloat(image?.width ?? 0)
        if size != imageSize {
            imageSize = size
            content.frame = CGRect(origin: .zero, size: size)
            overlay?.frame = content.bounds
        }
        CATransaction.commit()
        updateFilters()
        if refit {
            if bounds.width > 0 { zoomToMode() } else { pendingRefit = true }
        }
        refreshDecor()
    }

    private func zoomToMode() {
        switch viewer?.zoomMode ?? .fit {
        case .fill: zoomToFill()
        case .fit, .custom: zoomToFit()
        }
    }

    /// The available room, inside the margins.
    private var room: CGSize {
        CGSize(width: max(1, scrollView.bounds.width - Self.margin * 2), height: max(1, scrollView.bounds.height - Self.margin * 2))
    }

    /// The zoom at which the whole picture fits, never past 100%.
    var fitScale: CGFloat {
        guard imageSize.width > 0, imageSize.height > 0 else { return 1 }
        return min(1, room.width / imageSize.width, room.height / imageSize.height)
    }

    private var fillScale: CGFloat {
        guard imageSize.width > 0, imageSize.height > 0 else { return 1 }
        return max(scrollView.bounds.width / imageSize.width, scrollView.bounds.height / imageSize.height)
    }

    func zoomToFit() { setMagnification(fitScale, around: nil) }

    func zoomToFill() { setMagnification(fillScale, around: nil) }

    /// Zooms to `scale`, keeping `point` (in the picture's points) where it is, or the middle of
    /// the view when nil.
    func zoom(to scale: CGFloat, around point: CGPoint?) { setMagnification(scale, around: point) }

    private func setMagnification(_ scale: CGFloat, around point: CGPoint?) {
        guard imageSize.width > 0 else { return }
        applyingZoom = true
        let clamped = max(scrollView.minMagnification, min(scale, scrollView.maxMagnification))
        let anchor = point ?? CGPoint(x: clip.bounds.midX, y: clip.bounds.midY)
        scrollView.setMagnification(clamped, centeredAt: anchor)
        if point == nil {
            // Centred on the middle of what was on show, or of the picture when it all fits.
            let visible = clip.bounds.size
            var origin = CGPoint(x: anchor.x - visible.width / 2, y: anchor.y - visible.height / 2)
            if visible.width >= imageSize.width { origin.x = (imageSize.width - visible.width) / 2 }
            if visible.height >= imageSize.height { origin.y = (imageSize.height - visible.height) / 2 }
            clip.setBoundsOrigin(clip.constrainBoundsRect(CGRect(origin: origin, size: visible)).origin)
            scrollView.reflectScrolledClipView(clip)
        }
        applyingZoom = false
        updateFilters()
        report(userChange: false)
        refreshDecor()
    }

    /// Centres the view on a point given in 0–1 of the picture (the minimap).
    func center(onNormalized point: CGPoint) {
        let visible = clip.bounds.size
        let target = CGPoint(x: point.x * imageSize.width - visible.width / 2, y: point.y * imageSize.height - visible.height / 2)
        clip.setBoundsOrigin(clip.constrainBoundsRect(CGRect(origin: target, size: visible)).origin)
        scrollView.reflectScrolledClipView(clip)
    }

    @objc private func viewChanged() {
        refreshDecor()
        report(userChange: false)
        updateFilters()
    }

    @objc private func magnifyEnded() {
        report(userChange: true)
    }

    private func report(userChange: Bool) {
        guard let viewer, !applyingZoom else { return }
        let scale = scrollView.magnification
        let visible = clip.bounds
        var viewport: CGRect?
        if imageSize.width > 0, visible.width < imageSize.width - 1 || visible.height < imageSize.height - 1 {
            viewport = CGRect(
                x: max(0, visible.minX / imageSize.width), y: max(0, visible.minY / imageSize.height),
                width: min(1, visible.width / imageSize.width), height: min(1, visible.height / imageSize.height)
            )
        }
        viewer.canvasDidZoom(scale: scale, fit: fitScale, viewport: viewport, userChange: userChange)
    }

    /// Pixels show as sharp squares from 400% (pixel art, a close look); below that they are
    /// smoothed, and mipmapped when shrunk.
    private func updateFilters() {
        guard let layer = content.layer, imagePixelWidth > 0, imageSize.width > 0 else { return }
        let pointsPerImagePixel = scrollView.magnification * imageSize.width / imagePixelWidth
        let filter: CALayerContentsFilter = pointsPerImagePixel >= 3.99 ? .nearest : .linear
        if layer.magnificationFilter != filter { layer.magnificationFilter = filter }
    }

    /// Where the picture sits in `canvas`, in top-down points (matching `WKSnapshotConfiguration.rect`),
    /// or nil before the canvas has been laid out.
    func imageFrameInTopDown() -> CGRect? {
        guard bounds.width >= 1, bounds.height >= 1, imageSize.width > 0, imageSize.height > 0 else { return nil }
        let rect = content.convert(content.bounds, to: self)
        return CGRect(x: rect.minX, y: bounds.height - rect.maxY, width: rect.width, height: rect.height)
    }

    // MARK: Outline, shadow, grid

    /// Places the outline, shadow and transparency grid around where the picture is now.
    func refreshDecor() {
        guard imageSize.width > 0, content.layer?.contents != nil else {
            decor.update(rect: nil, grid: false, dark: isDark)
            return
        }
        let rect = content.convert(content.bounds, to: decor)
        let grid = (viewer?.transparencyGrid ?? false) && (viewer?.info?.hasAlpha ?? false)
        decor.update(rect: rect, grid: grid, dark: isDark)
    }

    private var isDark: Bool { effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refreshDecor()
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        // A resize by autoresizing doesn't always lay the view out again.
        needsLayout = true
    }

    override func layout() {
        super.layout()
        guard bounds.size != lastSize else { return }
        lastSize = bounds.size
        scrollView.frame = bounds
        decor.frame = bounds
        if pendingRefit || viewer?.zoomMode != .custom {
            pendingRefit = false
            zoomToMode()
        } else {
            report(userChange: false)
            refreshDecor()
        }
    }

    // MARK: Live Text

    func showLiveText(_ analysis: ImageAnalysis) {
        let overlay = self.overlay ?? {
            let view = ImageAnalysisOverlayView()
            view.delegate = content
            view.frame = content.bounds
            view.autoresizingMask = [.width, .height]
            content.addSubview(view)
            self.overlay = view
            return view
        }()
        overlay.analysis = analysis
        overlay.preferredInteractionTypes = .automatic
        overlay.selectableItemsHighlighted = true
        overlay.isHidden = false
    }

    func clearLiveText() {
        overlay?.analysis = nil
        overlay?.isHidden = true
    }

    /// The Live Text selection, if any.
    var selectedLiveText: String? {
        guard let overlay, !overlay.isHidden, overlay.hasActiveTextSelection else { return nil }
        return overlay.selectedText.nilIfEmpty
    }

    func toolChanged() {
        window?.invalidateCursorRects(for: self)
        resetCursor()
    }

    // MARK: Pointer

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea { removeTrackingArea(trackingArea) }
        let area = NSTrackingArea(
            rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect, .cursorUpdate],
            owner: self, userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
    }

    override func mouseMoved(with event: NSEvent) {
        viewer?.pointerMoved()
        if viewer?.tool == .picker {
            viewer?.pick(at: content.convert(event.locationInWindow, from: nil))
        }
        resetCursor()
    }

    override func mouseEntered(with event: NSEvent) {
        viewer?.pointerMoved()
    }

    override func mouseExited(with event: NSEvent) {
        viewer?.pointerLeft()
        viewer?.pick(at: nil)
    }

    override func cursorUpdate(with event: NSEvent) { resetCursor() }

    private var pannable: Bool {
        let visible = clip.bounds.size
        return visible.width < imageSize.width - 0.5 || visible.height < imageSize.height - 0.5
    }

    private func resetCursor() {
        if viewer?.tool == .picker {
            NSCursor.crosshair.set()
        } else if dragStart != nil {
            NSCursor.closedHand.set()
        } else if pannable {
            NSCursor.openHand.set()
        } else {
            NSCursor.arrow.set()
        }
    }

    /// From the picture: a press starts a pan (or picks a colour); a double-click zooms.
    func pressed(_ event: NSEvent) {
        if let tab = viewer?.tab { tab.browser?.pageWasClicked(tab) }
        window?.makeFirstResponder(self)
        if viewer?.tool == .picker {
            viewer?.copySample()
            return
        }
        if event.clickCount == 2 {
            viewer?.toggleZoom(at: content.convert(event.locationInWindow, from: nil))
            return
        }
        guard pannable else { return }
        dragStart = (event.locationInWindow, clip.bounds.origin)
        NSCursor.closedHand.set()
    }

    func dragged(_ event: NSEvent) {
        guard let start = dragStart else { return }
        let magnification = scrollView.magnification
        let dx = (event.locationInWindow.x - start.point.x) / magnification
        let dy = (event.locationInWindow.y - start.point.y) / magnification
        // The picture's view is flipped: y grows downwards.
        let origin = NSPoint(x: start.origin.x - dx, y: start.origin.y + dy)
        clip.setBoundsOrigin(clip.constrainBoundsRect(CGRect(origin: origin, size: clip.bounds.size)).origin)
        scrollView.reflectScrolledClipView(clip)
        viewer?.pointerMoved()
    }

    func released(_ event: NSEvent) {
        dragStart = nil
        resetCursor()
    }

    override func mouseDown(with event: NSEvent) { pressed(event) }
    override func mouseDragged(with event: NSEvent) { dragged(event) }
    override func mouseUp(with event: NSEvent) { released(event) }

    /// ⌘- or ⌥-scroll zooms around the pointer.
    func zoomScroll(_ event: NSEvent) {
        let delta = event.hasPreciseScrollingDeltas ? event.scrollingDeltaY : event.scrollingDeltaY * 8
        guard delta != 0 else { return }
        let factor = exp(delta * 0.01)
        let point = content.convert(event.locationInWindow, from: nil)
        scrollView.setMagnification(max(0.01, min(64, scrollView.magnification * factor)), centeredAt: point)
        report(userChange: true)
        viewer?.pointerMoved()
    }

    func smartMagnify(_ event: NSEvent) {
        viewer?.toggleZoom(at: content.convert(event.locationInWindow, from: nil))
    }

    // MARK: Keyboard

    override var acceptsFirstResponder: Bool { true }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        viewer?.canvasVisibilityChanged(visible: window != nil)
        updateFilters()
        if window != nil, viewer?.isReady == true { viewer?.focus() }
    }

    override func keyDown(with event: NSEvent) {
        if viewer?.handleKey(event) == true { return }
        // Arrow keys and Page Up / Down move a zoomed-in picture.
        let step: CGFloat = 60 / max(scrollView.magnification, 0.01)
        let page = clip.bounds.height * 0.9
        var delta: CGPoint?
        switch event.keyCode {
        case 123: delta = CGPoint(x: -step, y: 0)
        case 124: delta = CGPoint(x: step, y: 0)
        case 125: delta = CGPoint(x: 0, y: step)
        case 126: delta = CGPoint(x: 0, y: -step)
        case 121: delta = CGPoint(x: 0, y: page)
        case 116: delta = CGPoint(x: 0, y: -page)
        default: break
        }
        if let delta, pannable {
            let origin = CGPoint(x: clip.bounds.minX + delta.x, y: clip.bounds.minY + delta.y)
            clip.setBoundsOrigin(clip.constrainBoundsRect(CGRect(origin: origin, size: clip.bounds.size)).origin)
            scrollView.reflectScrolledClipView(clip)
            return
        }
        super.keyDown(with: event)
    }

    /// ⌘C: the Live Text selection when there is one, else the picture.
    @objc func copy(_ sender: Any?) {
        if let text = selectedLiveText {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(text, forType: .string)
            return
        }
        viewer?.copyImage()
    }
}

extension ImageCanvasView: NSMenuItemValidation {
    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        if menuItem.action == #selector(copy(_:)) { return viewer?.isReady == true }
        return true
    }
}

// MARK: - Pieces

/// The scroll view's document: the picture, as a layer, flipped so its y grows downwards like the
/// picture's own pixels.
final class ImageContentView: NSView, ImageAnalysisOverlayViewDelegate {
    weak var canvas: ImageCanvasView?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layerContentsRedrawPolicy = .never
        layer?.contentsGravity = .resize
        layer?.minificationFilter = .trilinear
        layer?.magnificationFilter = .linear
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var isFlipped: Bool { true }
    override var wantsUpdateLayer: Bool { true }
    override func updateLayer() {}

    override func mouseDown(with event: NSEvent) { canvas?.pressed(event) }
    override func mouseDragged(with event: NSEvent) { canvas?.dragged(event) }
    override func mouseUp(with event: NSEvent) { canvas?.released(event) }

    // The overlay covers exactly this view, and the picture fills it.
    func contentsRect(for overlayView: ImageAnalysisOverlayView) -> CGRect { CGRect(x: 0, y: 0, width: 1, height: 1) }
}

/// Keeps a picture smaller than the view in its middle.
final class CenteringClipView: NSClipView {
    override func constrainBoundsRect(_ proposedBounds: NSRect) -> NSRect {
        var rect = super.constrainBoundsRect(proposedBounds)
        guard let document = documentView else { return rect }
        let size = document.frame.size
        if rect.width > size.width { rect.origin.x = (size.width - rect.width) / 2 }
        if rect.height > size.height { rect.origin.y = (size.height - rect.height) / 2 }
        return rect
    }
}

/// Zooms on ⌘- / ⌥-scroll and two-finger double-tap; scrolls (pans) otherwise.
final class ImageScrollView: NSScrollView {
    weak var canvas: ImageCanvasView?

    override func scrollWheel(with event: NSEvent) {
        if !event.modifierFlags.intersection([.command, .option]).isEmpty {
            canvas?.zoomScroll(event)
            return
        }
        canvas?.viewer?.pointerMoved()
        super.scrollWheel(with: event)
    }

    override func smartMagnify(with event: NSEvent) { canvas?.smartMagnify(event) }

    override func mouseDown(with event: NSEvent) { canvas?.pressed(event) }
    override func mouseDragged(with event: NSEvent) { canvas?.dragged(event) }
    override func mouseUp(with event: NSEvent) { canvas?.released(event) }
}

/// Behind the scroll view, at screen size: the picture's soft shadow (cut out where the picture
/// is, so a see-through picture doesn't show it), a hairline around it so its edge always shows,
/// and the transparency grid.
final class ImageDecorView: NSView {
    private let shadowLayer = CALayer()
    private let shadowMask = CAShapeLayer()
    private let grid = CALayer()
    private let ring = CAShapeLayer()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.masksToBounds = false
        shadowLayer.shadowOpacity = 1
        shadowLayer.shadowRadius = 22
        shadowLayer.shadowOffset = CGSize(width: 0, height: -8)
        shadowMask.fillRule = .evenOdd
        shadowLayer.mask = shadowMask
        ring.fillColor = nil
        ring.lineWidth = 1
        grid.backgroundColor = Self.checkerColor
        for sub in [shadowLayer, grid, ring] { layer?.addSublayer(sub) }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func update(rect: CGRect?, grid showGrid: Bool, dark: Bool) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        guard let rect, rect.width > 0, rect.height > 0 else {
            shadowLayer.isHidden = true
            grid.isHidden = true
            ring.isHidden = true
            return
        }
        shadowLayer.isHidden = false
        ring.isHidden = false
        shadowLayer.frame = bounds
        shadowLayer.shadowColor = NSColor.black.withAlphaComponent(dark ? 0.55 : 0.28).cgColor
        shadowLayer.shadowPath = CGPath(rect: rect, transform: nil)
        let reach: CGFloat = 80
        let mask = CGMutablePath()
        mask.addRect(bounds.insetBy(dx: -reach, dy: -reach))
        mask.addRect(rect)
        shadowMask.frame = shadowLayer.bounds
        shadowMask.path = mask

        // Two hairlines, dark inside light, so the edge shows on any backdrop and any picture.
        ring.frame = bounds
        ring.path = CGPath(rect: rect.insetBy(dx: -0.5, dy: -0.5), transform: nil)
        ring.strokeColor = (dark ? NSColor.white.withAlphaComponent(0.16) : NSColor.black.withAlphaComponent(0.14)).cgColor

        grid.isHidden = !showGrid
        if showGrid { grid.frame = rect }
    }

    /// A grey checkerboard, 8-point squares.
    private static let checkerColor: CGColor = {
        let side: CGFloat = 16
        let image = NSImage(size: NSSize(width: side, height: side), flipped: false) { rect in
            NSColor(white: 0.78, alpha: 1).setFill()
            rect.fill()
            NSColor(white: 0.62, alpha: 1).setFill()
            NSRect(x: 0, y: 0, width: side / 2, height: side / 2).fill()
            NSRect(x: side / 2, y: side / 2, width: side / 2, height: side / 2).fill()
            return true
        }
        return NSColor(patternImage: image).cgColor
    }()
}

/// Hosts a viewer's canvas.
struct ImageCanvasHost: NSViewRepresentable {
    let viewer: ImageViewer

    func makeNSView(context: Context) -> NSView {
        let host = NSView()
        host.wantsLayer = true
        return host
    }

    func updateNSView(_ host: NSView, context: Context) {
        let view = viewer.canvas
        guard view.superview !== host else { return }
        host.subviews.forEach { $0.removeFromSuperview() }
        view.frame = host.bounds
        view.autoresizingMask = [.width, .height]
        host.addSubview(view)
        viewer.focus()
    }
}
