import AppKit
import ObjectiveC
import SwiftUI
import WebKit

/// Custom Theater Scrim Picture in Picture window for macOS.
///
/// WebKit hands page video PiP to Apple's private `PIP.framework` (`PIPViewController`), which
/// delegates window chrome to the out-of-process `PIPAgent` daemon. `PictureInPictureInterceptor`
/// intercepts `PIPViewController`'s presentation and hosts WebKit's own `WebVideoViewContainer`
/// (hardware-decoded video + DRM + captions) inside Tuff's floating `NSPanel`, keeping the video
/// always on top across macOS Spaces and full-screen apps while rendering Tuff's Theater Scrim
/// hover controls, scrubber, timestamps, mute/volume, and playback speed.
///
/// If a future macOS changes `PIPViewController`'s methods, installation is skipped cleanly and
/// WebKit falls back to Apple's default PiP window.
final class PictureInPicturePanel {
    static let shared = PictureInPicturePanel()

    enum TuckEdge: Equatable {
        case left
        case right
    }

    enum ResizeCorner: Equatable {
        case topLeft, topRight, bottomLeft, bottomRight
    }

    static let defaultWidth: CGFloat = 420
    static let minWidth: CGFloat = 220
    static let screenMargin: CGFloat = 16
    static let snapThreshold: CGFloat = 52
    static let tuckPeekWidth: CGFloat = 28

    private static let savedFrameKey = "TuffPiPPanelFrame"

    let model = PictureInPictureModel()

    private var panel: FloatingPiPPanel?
    var window: NSWindow? { panel }
    private var rateWork: DispatchWorkItem?
    private var containerView: PiPContainerView?
    private var overlaySpace = SkyLightOverlaySpace()
    private let originSpring = PiPOriginSpring()
    private var activePIPController: AnyObject?
    private var presentedViewController: NSViewController?
    private weak var attachedTab: Tab?
    private var attachedFrame: WKFrameInfo?
    private var pollTimer: Timer?
    private var returnFallbackWork: DispatchWorkItem?
    private var isClosing = false
    /// Frame before tucking off the screen edge, so clicking the peek handle restores it cleanly.
    private var untuckedFrame: CGRect?
    private var aspectRatio: CGFloat = 16.0 / 9.0

    var isShowing: Bool { activePIPController != nil && panel?.isVisible == true }
    var isPinnedToOverlaySpace: Bool { overlaySpace.isActive }
    var isAnimatingMovement: Bool { originSpring.isRunning }

    /// Installs the `PIPViewController` interceptor once. Returns `true` when active.
    @discardableResult
    static func install() -> Bool {
        PictureInPictureInterceptor.install()
    }

    static var isInterceptorInstalled: Bool {
        PictureInPictureInterceptor.isInstalled
    }

    func isHandling(_ pipController: AnyObject) -> Bool {
        guard let active = activePIPController else { return false }
        return active === pipController
    }

    // MARK: - Tab attachment

    /// Connects the active PiP tab so the panel can display its title/favicon and run JS playback controls.
    func attachTab(_ tab: Tab, frame: WKFrameInfo) {
        attachedTab = tab
        attachedFrame = frame
        syncTabMetadata()
        pollPlaybackState(force: true)
    }

    /// Clears tab state if the tab owning PiP left PiP or closed.
    func detachTab(_ tab: Tab) {
        guard attachedTab === tab else { return }
        attachedTab = nil
        attachedFrame = nil
    }

    private func findFallbackTab(replacementWindow: NSWindow?) -> Tab? {
        guard let states = AppDelegate.shared?.allBrowserStates else { return nil }
        for state in states {
            if let tab = state.allTabs.first(where: \.isInPictureInPicture) {
                return tab
            }
        }
        if let replacementWindow,
           let state = states.first(where: { $0.window === replacementWindow }),
           let tab = state.selectedTab {
            return tab
        }
        return nil
    }

    private func syncTabMetadata() {
        guard let tab = attachedTab else { return }
        let title = tab.displayTitle
        model.title = title.isEmpty ? (tab.url?.displayHost ?? "Picture in Picture") : title
        model.favicon = tab.favicon
    }

    // MARK: - Presentation & dismissal (called from PIPViewController hook)

    func present(
        pipController: AnyObject,
        contentViewController: NSViewController,
        completion: (() -> Void)?
    ) {
        assert(Thread.isMainThread)
        // If another PiP is already open, close it cleanly first.
        if let previous = activePIPController, previous !== pipController {
            teardownSession(notifyDelegateDidClose: true)
        }

        returnFallbackWork?.cancel()
        returnFallbackWork = nil
        isClosing = false
        activePIPController = pipController
        presentedViewController = contentViewController

        let ratio = Self.validAspectRatio(from: PIPRuntime.aspectRatio(of: pipController))
        aspectRatio = ratio

        let replacementWindow = PIPRuntime.replacementWindow(of: pipController)
        let replacementRect = PIPRuntime.replacementRect(of: pipController)

        if attachedTab == nil {
            attachedTab = findFallbackTab(replacementWindow: replacementWindow)
            attachedFrame = attachedTab?.pictureInPictureFrame
        }
        syncTabMetadata()

        model.resetForSession(
            isPlaying: PIPRuntime.isPlaying(pipController),
            isMuted: PIPRuntime.isMuted(pipController)
        )

        let panel = ensurePanel()
        guard let containerView else {
            completion?()
            return
        }

        let videoView = contentViewController.view
        videoView.removeFromSuperview()
        containerView.setVideoView(videoView)

        let screen = replacementWindow?.screen ?? NSScreen.main ?? NSScreen.screens.first
        let targetFrame = initialFrame(aspectRatio: ratio, on: screen)
        model.panelWidth = targetFrame.width
        untuckedFrame = nil

        // Animate smoothly from the inline video rect when available, otherwise pop gently in place.
        let startFrame: CGRect
        if let replacementWindow,
           replacementWindow.isVisible,
           !replacementRect.isEmpty,
           replacementRect.width >= 40,
           replacementRect.height >= 40 {
            startFrame = replacementWindow.convertToScreen(replacementRect)
        } else {
            startFrame = targetFrame.insetBy(dx: targetFrame.width * 0.04, dy: targetFrame.height * 0.04)
        }

        panel.alphaValue = 0
        panel.setFrame(startFrame, display: true)
        panel.orderFrontRegardless()
        overlaySpace.attach(panel)

        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = Motion.duration(0.32)
            ctx.timingFunction = CAMediaTimingFunction(controlPoints: 0.18, 1, 0.3, 1)
            panel.animator().setFrame(targetFrame, display: true)
            panel.animator().alphaValue = 1
        }, completionHandler: { [weak self] in
            completion?()
            self?.startPolling()
            self?.pollPlaybackState(force: true)
        })
    }

    func dismissFromWebKit(
        pipController: AnyObject,
        restoreRect: CGRect?,
        restoreWindow: NSWindow?,
        completion: (() -> Void)?
    ) {
        assert(Thread.isMainThread)
        guard isHandling(pipController) else {
            completion?()
            return
        }
        animateDismissAndFinish(
            restoreRect: restoreRect ?? PIPRuntime.replacementRect(of: pipController),
            restoreWindow: restoreWindow ?? PIPRuntime.replacementWindow(of: pipController),
            completion: completion
        )
    }

    func updateAspectRatio(_ size: CGSize, for pipController: AnyObject) {
        guard isHandling(pipController), let panel else { return }
        let ratio = Self.validAspectRatio(from: size)
        guard abs(ratio - aspectRatio) > 0.01 else { return }
        aspectRatio = ratio
        guard model.tuckedEdge == nil else { return }
        var frame = panel.frame
        let newHeight = max(120, round(frame.width / ratio))
        let deltaH = newHeight - frame.height
        frame.size.height = newHeight
        frame.origin.y -= deltaH / 2
        if let visible = (panel.screen ?? NSScreen.main)?.visibleFrame {
            let clamped = Self.clampedFrame(frame, in: visible, margin: Self.screenMargin)
            panel.setFrame(clamped, display: true, animate: true)
        } else {
            panel.setFrame(frame, display: true, animate: true)
        }
    }

    func updatePlaying(_ playing: Bool, for pipController: AnyObject) {
        guard isHandling(pipController) else { return }
        model.isPlaying = playing
    }

    func updateMuted(_ muted: Bool, for pipController: AnyObject) {
        guard isHandling(pipController) else { return }
        model.isMuted = muted
    }

    // MARK: - User actions from Theater Scrim UI

    func togglePlayPause() {
        let nextPlaying = !model.isPlaying
        model.isPlaying = nextPlaying
        model.showHUD(nextPlaying ? "Playing" : "Paused")
        if let pip = activePIPController, let delegate = PIPRuntime.delegate(of: pip) {
            if nextPlaying {
                PIPRuntime.callDelegateVoid(delegate, selector: "pipActionPlay:", pipController: pip)
            } else {
                PIPRuntime.callDelegateVoid(delegate, selector: "pipActionPause:", pipController: pip)
            }
        } else {
            runControl(.toggle)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) { [weak self] in
            self?.pollPlaybackState()
        }
    }

    func skip(by seconds: Double) {
        let label = seconds < 0 ? "\(Int(seconds))s" : "+\(Int(seconds))s"
        model.showHUD(label)
        if !model.isLive && model.duration > 0 {
            model.currentTime = max(0, min(model.duration, model.currentTime + seconds))
        }
        runControl(.skip, value: seconds)
    }

    func seek(to seconds: Double) {
        let clamped = model.duration > 0 ? max(0, min(model.duration, seconds)) : max(0, seconds)
        model.currentTime = clamped
        runControl(.seek, value: clamped)
    }

    func toggleMute() {
        let nextMuted = !model.isMuted
        model.isMuted = nextMuted
        model.showHUD(nextMuted ? "Muted" : "Sound On")
        runControl(.mute, value: nextMuted)
    }

    func adjustVolume(by delta: Double) {
        let base = model.isMuted ? 0 : model.volume
        let next = min(1, max(0, base + delta))
        model.volume = next
        model.isMuted = next <= 0.001
        let pct = Int(round(next * 100))
        model.showHUD(pct == 0 ? "Muted" : "Volume \(pct)%")
        runControl(.volume, value: next)
    }

    /// While the slider is held the video waits for it to settle (`PlaybackSpeed.settling`).
    func setPlaybackRate(_ rate: Double) {
        let isNew = rate != model.playbackRate
        guard isNew || (rateWork != nil && !model.isHoldingSpeed) else { return }
        model.playbackRate = rate
        rateWork?.cancel()
        rateWork = nil
        guard model.isHoldingSpeed else { return runControl(.rate, value: rate) }
        let work = DispatchWorkItem { [weak self] in
            self?.rateWork = nil
            self?.runControl(.rate, value: rate)
        }
        rateWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + PlaybackSpeed.settling, execute: work)
    }

    /// Close button (`×`): pauses playback and dismisses PiP without pulling the tab to front.
    func closePictureInPicture() {
        guard let pip = activePIPController, !isClosing else { return }
        isClosing = true
        if let delegate = PIPRuntime.delegate(of: pip) {
            PIPRuntime.callDelegateVoid(delegate, selector: "pipActionStop:", pipController: pip)
        } else {
            runControl(.pause)
        }
        animateDismissAndFinish(restoreRect: nil, restoreWindow: nil, completion: nil)
    }

    /// Back to Tab button (`↗`): asks WebKit to return inline (which brings the tab and window up)
    /// and animates back to the video's inline rect.
    func returnToTab() {
        guard let pip = activePIPController, !isClosing else { return }
        if let delegate = PIPRuntime.delegate(of: pip) {
            let shouldCloseNow = PIPRuntime.callDelegateShouldClose(delegate, pipController: pip)
            if shouldCloseNow {
                animateDismissAndFinish(
                    restoreRect: PIPRuntime.replacementRect(of: pip),
                    restoreWindow: PIPRuntime.replacementWindow(of: pip),
                    completion: nil
                )
            } else {
                // WebKit is preparing the inline return synchronously/asynchronously and will call
                // dismissViewController: shortly. Keep a safety net in case it never calls back.
                returnFallbackWork?.cancel()
                let work = DispatchWorkItem { [weak self, weak pip] in
                    guard let self, let pip, self.isHandling(pip), !self.isClosing else { return }
                    self.animateDismissAndFinish(
                        restoreRect: PIPRuntime.replacementRect(of: pip),
                        restoreWindow: PIPRuntime.replacementWindow(of: pip),
                        completion: nil
                    )
                }
                returnFallbackWork = work
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.45, execute: work)
            }
        } else {
            animateDismissAndFinish(restoreRect: nil, restoreWindow: nil, completion: nil)
        }
    }

    func untuck() {
        guard model.tuckedEdge != nil, let panel else { return }
        let target: CGRect
        if let saved = untuckedFrame {
            target = saved
        } else {
            let visible = (panel.screen ?? NSScreen.main)?.visibleFrame ?? CGRect(x: 0, y: 0, width: 1440, height: 900)
            target = Self.clampedFrame(panel.frame, in: visible, margin: Self.screenMargin)
        }
        model.tuckedEdge = nil
        untuckedFrame = nil
        saveFrame(target)
        originSpring.animate(panel, to: target.origin)
    }

    // MARK: - Dismissal internals

    private func animateDismissAndFinish(
        restoreRect: CGRect?,
        restoreWindow: NSWindow?,
        completion: (() -> Void)?
    ) {
        returnFallbackWork?.cancel()
        returnFallbackWork = nil
        originSpring.stop()
        isClosing = true
        stopPolling()

        guard let panel, panel.isVisible else {
            teardownSession(notifyDelegateDidClose: true)
            completion?()
            return
        }

        if model.tuckedEdge == nil {
            saveFrame(panel.frame)
        }

        let targetFrame: CGRect
        if let restoreWindow,
           restoreWindow.isVisible,
           let restoreRect,
           !restoreRect.isEmpty,
           restoreRect.width >= 40,
           restoreRect.height >= 40 {
            targetFrame = restoreWindow.convertToScreen(restoreRect)
        } else {
            targetFrame = panel.frame.insetBy(dx: panel.frame.width * 0.04, dy: panel.frame.height * 0.04)
        }

        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = Motion.duration(0.24)
            ctx.timingFunction = CAMediaTimingFunction(controlPoints: 0.22, 1, 0.36, 1)
            panel.animator().setFrame(targetFrame, display: true)
            panel.animator().alphaValue = 0
        }, completionHandler: { [weak self] in
            self?.teardownSession(notifyDelegateDidClose: true)
            completion?()
        })
    }

    private func teardownSession(notifyDelegateDidClose: Bool) {
        stopPolling()
        originSpring.stop()
        returnFallbackWork?.cancel()
        returnFallbackWork = nil

        let pip = activePIPController
        let delegate = pip.flatMap(PIPRuntime.delegate(of:))

        presentedViewController?.view.removeFromSuperview()
        containerView?.cancelTwoFingerDrag()
        containerView?.clearVideoView()
        overlaySpace.detach()
        panel?.orderOut(nil)
        panel?.alphaValue = 1

        activePIPController = nil
        presentedViewController = nil
        attachedTab = nil
        attachedFrame = nil
        untuckedFrame = nil
        model.tuckedEdge = nil
        model.isHovering = false
        model.isScrubbing = false
        isClosing = false

        if notifyDelegateDidClose, let pip, let delegate {
            PIPRuntime.callDelegateVoid(delegate, selector: "pipDidClose:", pipController: pip)
        }
    }

    // MARK: - Playback polling & JS bridge

    private func startPolling() {
        stopPolling()
        let timer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            self?.pollPlaybackState()
        }
        RunLoop.main.add(timer, forMode: .common)
        pollTimer = timer
    }

    private func stopPolling() {
        pollTimer?.invalidate()
        pollTimer = nil
    }

    func refreshPlaybackState() {
        pollPlaybackState(force: true)
    }

    private func pollPlaybackState(force: Bool = false) {
        guard isShowing, !originSpring.isRunning else { return }
        if attachedTab == nil {
            attachedTab = findFallbackTab(replacementWindow: activePIPController.flatMap(PIPRuntime.replacementWindow(of:)))
            attachedFrame = attachedTab?.pictureInPictureFrame
        }
        syncTabMetadata()
        // Only poll periodically while playing or hovering so an idle paused PiP costs nothing.
        guard force || model.isPlaying || model.isHovering || model.isScrubbing else { return }
        runControl(.state)
    }

    private func runControl(_ action: PictureInPictureScript.ControlAction, value: Any? = nil) {
        guard let tab = attachedTab, let webView = tab.webView else { return }
        let frame = attachedFrame ?? tab.pictureInPictureFrame
        PictureInPicture.control(action, value: value, in: webView, frame: frame) { [weak self] snapshot in
            guard let self, let snapshot else { return }
            self.apply(snapshot)
        }
    }

    private func apply(_ snapshot: PictureInPictureScript.PlaybackSnapshot) {
        model.isLive = snapshot.isLive
        model.duration = snapshot.duration
        if !model.isScrubbing {
            model.currentTime = snapshot.currentTime
        }
        model.isPlaying = !snapshot.paused
        model.isMuted = snapshot.muted
        model.volume = snapshot.volume
        // An answer from before the last move of the slider would pull it back.
        if !model.isHoldingSpeed { model.playbackRate = snapshot.playbackRate }
    }

    // MARK: - Panel construction & geometry

    private func ensurePanel() -> FloatingPiPPanel {
        if let panel { return panel }
        let p = FloatingPiPPanel()
        let container = PiPContainerView(panel: p, controller: self)
        p.contentView = container
        self.panel = p
        self.containerView = container
        return p
    }

    func cancelMovementAnimation() {
        originSpring.stop()
    }

    func finishDrag(currentFrame: CGRect, freePlace: Bool) {
        guard let panel else { return }
        let screen = Self.screenContaining(frame: currentFrame) ?? panel.screen ?? NSScreen.main
        guard let visible = screen?.visibleFrame else { return }

        if freePlace {
            model.tuckedEdge = nil
            untuckedFrame = nil
            let clamped = Self.clampedFrame(currentFrame, in: visible, margin: 0)
            saveFrame(clamped)
            if clamped != currentFrame {
                originSpring.animate(panel, to: clamped.origin)
            }
            return
        }

        let result = Self.snappedFrame(
            for: currentFrame,
            in: visible,
            margin: Self.screenMargin,
            snapThreshold: Self.snapThreshold
        )
        if let edge = result.tucked {
            untuckedFrame = Self.clampedFrame(currentFrame, in: visible, margin: Self.screenMargin)
            model.tuckedEdge = edge
            model.isHovering = false
        } else {
            model.tuckedEdge = nil
            untuckedFrame = nil
            saveFrame(result.frame)
        }

        originSpring.animate(panel, to: result.frame.origin)
    }

    func finishTwoFingerFling(currentFrame: CGRect, velocity: CGPoint, freePlace: Bool) {
        guard let panel else { return }
        let screen = Self.screenContaining(frame: currentFrame) ?? panel.screen ?? NSScreen.main
        guard let visible = screen?.visibleFrame else { return }

        if freePlace {
            finishDrag(currentFrame: currentFrame, freePlace: true)
            return
        }

        let result = Self.flungFrame(
            from: currentFrame,
            velocity: velocity,
            in: visible,
            margin: Self.screenMargin,
            snapThreshold: Self.snapThreshold
        )
        if let edge = result.tucked {
            untuckedFrame = Self.clampedFrame(currentFrame, in: visible, margin: Self.screenMargin)
            model.tuckedEdge = edge
            model.isHovering = false
        } else {
            model.tuckedEdge = nil
            untuckedFrame = nil
            saveFrame(result.frame)
        }

        originSpring.animate(panel, to: result.frame.origin, initialVelocity: velocity)
    }

    func performCornerResize(startFrame: CGRect, corner: ResizeCorner, delta: CGSize) {
        guard let panel else { return }
        let visible = (panel.screen ?? NSScreen.main)?.visibleFrame ?? CGRect(x: 0, y: 0, width: 1440, height: 900)
        let maxW = max(Self.minWidth + 80, round(visible.width * 0.55))
        let next = Self.aspectLockedFrame(
            startFrame: startFrame,
            corner: corner,
            delta: delta,
            aspectRatio: aspectRatio,
            minWidth: Self.minWidth,
            maxWidth: maxW,
            visibleFrame: visible
        )
        panel.setFrame(next, display: true)
        model.panelWidth = next.width
    }

    func finishCornerResize() {
        guard let panel else { return }
        saveFrame(panel.frame)
    }

    private func initialFrame(aspectRatio: CGFloat, on screen: NSScreen?) -> CGRect {
        let visible = screen?.visibleFrame ?? CGRect(x: 0, y: 0, width: 1440, height: 900)
        let maxW = max(Self.minWidth + 80, round(visible.width * 0.55))

        if let savedString = UserDefaults.standard.string(forKey: Self.savedFrameKey) {
            let saved = NSRectFromString(savedString)
            if saved.width >= Self.minWidth && saved.height >= 100 {
                let width = min(maxW, max(Self.minWidth, saved.width))
                let height = round(width / aspectRatio)
                let candidate = CGRect(x: saved.origin.x, y: saved.origin.y, width: width, height: height)
                let targetVisible = Self.screenContaining(frame: candidate)?.visibleFrame ?? visible
                return Self.clampedFrame(candidate, in: targetVisible, margin: Self.screenMargin)
            }
        }

        let width = min(maxW, Self.defaultWidth)
        let height = round(width / aspectRatio)
        return CGRect(
            x: visible.maxX - width - Self.screenMargin,
            y: visible.minY + Self.screenMargin,
            width: width,
            height: height
        )
    }

    private func saveFrame(_ frame: CGRect) {
        guard frame.width >= Self.minWidth, frame.height >= 100 else { return }
        UserDefaults.standard.set(NSStringFromRect(frame), forKey: Self.savedFrameKey)
    }

    static func screenContaining(frame: CGRect) -> NSScreen? {
        let center = CGPoint(x: frame.midX, y: frame.midY)
        if let hit = NSScreen.screens.first(where: { $0.frame.contains(center) }) {
            return hit
        }
        return NSScreen.screens.max { a, b in
            let ia = a.frame.intersection(frame)
            let ib = b.frame.intersection(frame)
            return (ia.width * ia.height) < (ib.width * ib.height)
        }
    }

    // MARK: - Pure geometry & formatting helpers (unit tested)

    static func validAspectRatio(from size: CGSize) -> CGFloat {
        guard size.width.isFinite, size.height.isFinite, size.width > 1, size.height > 1 else {
            return 16.0 / 9.0
        }
        return min(3.0, max(0.4, size.width / size.height))
    }

    /// Converts an AppKit screen point (bottom-left origin of primary display) to a CoreGraphics
    /// Quartz display point (top-left origin of primary display) for `CGWarpMouseCursorPosition`.
    static func quartzCursorPoint(forCocoaPoint point: CGPoint, primaryScreenHeight: CGFloat) -> CGPoint {
        CGPoint(x: point.x, y: primaryScreenHeight - point.y)
    }

    static func formatTime(_ seconds: Double) -> String {
        guard seconds.isFinite, seconds > 0 else { return "0:00" }
        let total = Int(seconds.rounded(.down))
        let h = total / 3600
        let m = (total % 3600) / 60
        let s = total % 60
        if h > 0 {
            return String(format: "%d:%02d:%02d", h, m, s)
        }
        return String(format: "%d:%02d", m, s)
    }

    static func formatRate(_ rate: Double) -> String {
        if abs(rate - round(rate)) < 0.01 {
            return "\(Int(round(rate)))×"
        }
        let s = String(format: "%.3g", rate)
        return "\(s)×"
    }

    static func clampedFrame(_ frame: CGRect, in visibleFrame: CGRect, margin: CGFloat) -> CGRect {
        let minX = visibleFrame.minX + margin
        let maxX = max(minX, visibleFrame.maxX - frame.width - margin)
        let minY = visibleFrame.minY + margin
        let maxY = max(minY, visibleFrame.maxY - frame.height - margin)
        return CGRect(
            x: min(maxX, max(minX, frame.origin.x)),
            y: min(maxY, max(minY, frame.origin.y)),
            width: frame.width,
            height: frame.height
        )
    }

    static func snappedFrame(
        for frame: CGRect,
        in visibleFrame: CGRect,
        margin: CGFloat = screenMargin,
        snapThreshold: CGFloat = snapThreshold
    ) -> (frame: CGRect, tucked: TuckEdge?) {
        let tuckTrigger = frame.width * 0.35
        let clampedY = min(
            max(visibleFrame.minY + margin, frame.origin.y),
            max(visibleFrame.minY + margin, visibleFrame.maxY - frame.height - margin)
        )

        if frame.minX < visibleFrame.minX - tuckTrigger {
            let tucked = CGRect(
                x: visibleFrame.minX - frame.width + tuckPeekWidth,
                y: clampedY,
                width: frame.width,
                height: frame.height
            )
            return (tucked, .left)
        }
        if frame.maxX > visibleFrame.maxX + tuckTrigger {
            let tucked = CGRect(
                x: visibleFrame.maxX - tuckPeekWidth,
                y: clampedY,
                width: frame.width,
                height: frame.height
            )
            return (tucked, .right)
        }

        var out = clampedFrame(frame, in: visibleFrame, margin: margin)
        let leftDist = abs(out.minX - (visibleFrame.minX + margin))
        let rightDist = abs(out.maxX - (visibleFrame.maxX - margin))
        if leftDist <= snapThreshold && leftDist <= rightDist {
            out.origin.x = visibleFrame.minX + margin
        } else if rightDist <= snapThreshold {
            out.origin.x = visibleFrame.maxX - out.width - margin
        }

        let bottomDist = abs(out.minY - (visibleFrame.minY + margin))
        let topDist = abs(out.maxY - (visibleFrame.maxY - margin))
        if bottomDist <= snapThreshold && bottomDist <= topDist {
            out.origin.y = visibleFrame.minY + margin
        } else if topDist <= snapThreshold {
            out.origin.y = visibleFrame.maxY - out.height - margin
        }
        return (out, nil)
    }

    /// Computes the destination frame for a two-finger trackpad drag / fling.
    ///
    /// A gentle drag delegates to `snappedFrame`; a brisk flick (`speed >= 420 pt/s`) throws the
    /// PiP window smoothly to the screen corner in the flick direction, or tucks it off-screen when
    /// flicked hard into the left or right edge.
    static func flungFrame(
        from frame: CGRect,
        velocity: CGPoint,
        in visibleFrame: CGRect,
        margin: CGFloat = screenMargin,
        snapThreshold: CGFloat = snapThreshold
    ) -> (frame: CGRect, tucked: TuckEdge?) {
        let speed = hypot(velocity.x, velocity.y)
        guard speed >= 360 else {
            return snappedFrame(for: frame, in: visibleFrame, margin: margin, snapThreshold: snapThreshold)
        }

        let clampedY = min(
            max(visibleFrame.minY + margin, frame.origin.y),
            max(visibleFrame.minY + margin, visibleFrame.maxY - frame.height - margin)
        )
        let projectedX = frame.origin.x + velocity.x * 0.28

        let nearLeft = frame.minX <= visibleFrame.minX + margin + 40
        let flickedHardLeft = velocity.x < -700 && abs(velocity.x) > abs(velocity.y) * 1.4
        if (nearLeft && flickedHardLeft) || projectedX < visibleFrame.minX - frame.width * 0.45 {
            let tucked = CGRect(
                x: visibleFrame.minX - frame.width + tuckPeekWidth,
                y: clampedY,
                width: frame.width,
                height: frame.height
            )
            return (tucked, .left)
        }

        let nearRight = frame.maxX >= visibleFrame.maxX - margin - 40
        let flickedHardRight = velocity.x > 700 && abs(velocity.x) > abs(velocity.y) * 1.4
        if (nearRight && flickedHardRight) || (projectedX + frame.width) > visibleFrame.maxX + frame.width * 0.45 {
            let tucked = CGRect(
                x: visibleFrame.maxX - tuckPeekWidth,
                y: clampedY,
                width: frame.width,
                height: frame.height
            )
            return (tucked, .right)
        }

        let axisThreshold: CGFloat = 260
        let targetX: CGFloat
        if velocity.x < -axisThreshold {
            targetX = visibleFrame.minX + margin
        } else if velocity.x > axisThreshold {
            targetX = visibleFrame.maxX - frame.width - margin
        } else {
            targetX = frame.midX < visibleFrame.midX
                ? visibleFrame.minX + margin
                : visibleFrame.maxX - frame.width - margin
        }

        let targetY: CGFloat
        if velocity.y < -axisThreshold {
            targetY = visibleFrame.minY + margin
        } else if velocity.y > axisThreshold {
            targetY = visibleFrame.maxY - frame.height - margin
        } else {
            targetY = frame.midY < visibleFrame.midY
                ? visibleFrame.minY + margin
                : visibleFrame.maxY - frame.height - margin
        }

        return (CGRect(x: targetX, y: targetY, width: frame.width, height: frame.height), nil)
    }

    static func aspectLockedFrame(
        startFrame: CGRect,
        corner: ResizeCorner,
        delta: CGSize,
        aspectRatio: CGFloat,
        minWidth: CGFloat,
        maxWidth: CGFloat,
        visibleFrame: CGRect
    ) -> CGRect {
        let ratio = max(0.4, min(3.0, aspectRatio))
        let proposedW: CGFloat
        switch corner {
        case .topRight, .bottomRight:
            proposedW = startFrame.width + delta.width
        case .topLeft, .bottomLeft:
            proposedW = startFrame.width - delta.width
        }

        let maxH = max(120, visibleFrame.height - screenMargin * 2)
        let effectiveMaxW = min(maxWidth, maxH * ratio)
        let clampedW = min(effectiveMaxW, max(minWidth, round(proposedW)))
        let clampedH = round(clampedW / ratio)

        let originX: CGFloat
        let originY: CGFloat
        switch corner {
        case .topLeft:
            originX = startFrame.maxX - clampedW
            originY = startFrame.minY
        case .topRight:
            originX = startFrame.minX
            originY = startFrame.minY
        case .bottomLeft:
            originX = startFrame.maxX - clampedW
            originY = startFrame.maxY - clampedH
        case .bottomRight:
            originX = startFrame.minX
            originY = startFrame.maxY - clampedH
        }

        return CGRect(x: originX, y: originY, width: clampedW, height: clampedH)
    }
}

// MARK: - Observable UI model

@Observable
final class PictureInPictureModel {
    var title: String = "Picture in Picture"
    var favicon: NSImage?
    var isPlaying: Bool = true
    var isMuted: Bool = false
    var volume: Double = 1
    var currentTime: Double = 0
    var duration: Double = 0
    var isLive: Bool = false
    var playbackRate: Double = 1
    var isHovering: Bool = false {
        // The speed card goes with the other controls.
        didSet { if !isHovering { isChoosingSpeed = false } }
    }
    /// The speed card is open, and its knob is held.
    var isChoosingSpeed: Bool = false
    var isHoldingSpeed: Bool = false
    var isScrubbing: Bool = false
    var scrubTime: Double = 0
    var hudText: String?
    var tuckedEdge: PictureInPicturePanel.TuckEdge?
    var panelWidth: CGFloat = PictureInPicturePanel.defaultWidth

    @ObservationIgnored private var hudWork: DispatchWorkItem?

    var isCompact: Bool { panelWidth < 270 }
    var displayedTime: Double { isScrubbing ? scrubTime : currentTime }
    var progress: Double {
        guard !isLive, duration > 0 else { return 0 }
        return min(1, max(0, displayedTime / duration))
    }

    func resetForSession(isPlaying: Bool, isMuted: Bool) {
        self.isPlaying = isPlaying
        self.isMuted = isMuted
        self.volume = isMuted ? 0 : 1
        self.currentTime = 0
        self.duration = 0
        self.isLive = false
        self.playbackRate = 1
        self.isHovering = false
        self.isHoldingSpeed = false
        self.isScrubbing = false
        self.scrubTime = 0
        self.hudText = nil
        self.tuckedEdge = nil
    }

    func showHUD(_ text: String) {
        hudWork?.cancel()
        withAnimation(Motion.quick) { hudText = text }
        let work = DispatchWorkItem { [weak self] in
            withAnimation(.easeOut(duration: 0.2)) { self?.hudText = nil }
        }
        hudWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.85, execute: work)
    }
}

// MARK: - Floating NSPanel

private final class FloatingPiPPanel: NSPanel {
    init() {
        super.init(
            contentRect: CGRect(x: 0, y: 0, width: PictureInPicturePanel.defaultWidth, height: 236),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        isMovable = false
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        acceptsMouseMovedEvents = true
        becomesKeyOnlyIfNeeded = true
        // When pinned into a dedicated SkyLight overlay Space, omit `.canJoinAllSpaces` so
        // WindowServer doesn't attach the panel to user Spaces (which would make it slide during
        // trackpad Space swipes). Fall back to `.canJoinAllSpaces` if SkyLight isn't available.
        level = .floating
        if SkyLightOverlaySpace.isAvailable {
            collectionBehavior = [.stationary, .fullScreenAuxiliary, .ignoresCycle]
        } else {
            collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
        }
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

/// Hosts the PiP panel in a dedicated SkyLight overlay Space (above desktop & full-screen Spaces,
/// below Security Agent / Lock Screen). Because the window is removed from all user desktop Spaces,
/// macOS Space-swipe animations slide underneath it while the PiP stays completely stationary —
/// matching Apple's native `PIPAgent`.
private final class SkyLightOverlaySpace {
    private typealias MainCIDFn = @convention(c) () -> Int32
    private typealias SpaceCreateFn = @convention(c) (Int32, Int32, Int32) -> UInt64
    private typealias SpaceDestroyFn = @convention(c) (Int32, UInt64) -> Int32
    private typealias SetLevelFn = @convention(c) (Int32, UInt64, Int32) -> Int32
    private typealias ShowSpacesFn = @convention(c) (Int32, CFArray) -> Void
    private typealias HideSpacesFn = @convention(c) (Int32, CFArray) -> Void
    private typealias AddWindowsFn = @convention(c) (Int32, UInt64, CFArray, Int32) -> Void

    private struct API {
        let mainCID: MainCIDFn
        let createSpace: SpaceCreateFn
        let destroySpace: SpaceDestroyFn
        let setAbsoluteLevel: SetLevelFn
        let showSpaces: ShowSpacesFn
        let hideSpaces: HideSpacesFn
        let addWindowsAndRemove: AddWindowsFn
    }

    private static let api: API? = {
        guard let handle = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/Versions/A/SkyLight", RTLD_LAZY),
              let sMain = dlsym(handle, "SLSMainConnectionID"),
              let sCreate = dlsym(handle, "SLSSpaceCreate"),
              let sDestroy = dlsym(handle, "SLSSpaceDestroy"),
              let sLevel = dlsym(handle, "SLSSpaceSetAbsoluteLevel"),
              let sShow = dlsym(handle, "SLSShowSpaces"),
              let sHide = dlsym(handle, "SLSHideSpaces"),
              let sAdd = dlsym(handle, "SLSSpaceAddWindowsAndRemoveFromSpaces") else {
            return nil
        }
        return API(
            mainCID: unsafeBitCast(sMain, to: MainCIDFn.self),
            createSpace: unsafeBitCast(sCreate, to: SpaceCreateFn.self),
            destroySpace: unsafeBitCast(sDestroy, to: SpaceDestroyFn.self),
            setAbsoluteLevel: unsafeBitCast(sLevel, to: SetLevelFn.self),
            showSpaces: unsafeBitCast(sShow, to: ShowSpacesFn.self),
            hideSpaces: unsafeBitCast(sHide, to: HideSpacesFn.self),
            addWindowsAndRemove: unsafeBitCast(sAdd, to: AddWindowsFn.self)
        )
    }()

    static var isAvailable: Bool { api != nil }

    private var spaceID: UInt64?
    var isActive: Bool { spaceID != nil }

    deinit { detach() }

    func attach(_ window: NSWindow) {
        guard let api = Self.api else { return }
        let wid = window.windowNumber
        guard wid > 0 else { return }
        let cid = api.mainCID()
        let sid: UInt64
        if let existing = spaceID {
            sid = existing
        } else {
            let created = api.createSpace(cid, 1, 0)
            guard created != 0 else { return }
            // Level 10 sits above user desktop & full-screen Spaces (0) and well below
            // Setup Assistant (100), Security Agent (200), and Lock Screen (300).
            _ = api.setAbsoluteLevel(cid, created, 10)
            api.showSpaces(cid, [NSNumber(value: created)] as CFArray)
            spaceID = created
            sid = created
        }
        // Mask 0x7 removes the window from all user/other/system desktop Spaces so it lives
        // exclusively in our stationary overlay Space.
        api.addWindowsAndRemove(cid, sid, [NSNumber(value: wid)] as CFArray, 0x7)
    }

    func detach() {
        guard let api = Self.api, let sid = spaceID else { return }
        spaceID = nil
        let cid = api.mainCID()
        api.hideSpaces(cid, [NSNumber(value: sid)] as CFArray)
        _ = api.destroySpace(cid, sid)
    }
}

/// Display-synced damped spring for smooth, unhurried PiP movement (flings, corner snaps, and
/// untucking) at native ProMotion refresh rate (up to 120Hz) with continuous velocity handoff.
private final class PiPOriginSpring: NSObject {
    private weak var window: NSWindow?
    private var displayLink: CADisplayLink?
    private var position: CGPoint = .zero
    private var target: CGPoint = .zero
    private var velocity: CGPoint = .zero
    private var lastTargetTimestamp: CFTimeInterval = 0

    /// Smooth, unhurried critically-damped glide (~0.62s response, zero bounce or harsh snap).
    private let baseResponse: CGFloat = 0.62
    private let dampingRatio: CGFloat = 0.98
    private let maxInitialSpeed: CGFloat = 1350

    var isRunning: Bool { displayLink != nil }

    deinit { stop() }

    func animate(_ window: NSWindow, to targetOrigin: CGPoint, initialVelocity: CGPoint = .zero) {
        stop()

        let current = window.frame.origin
        if hypot(targetOrigin.x - current.x, targetOrigin.y - current.y) < 0.5 {
            window.setFrameOrigin(targetOrigin)
            return
        }

        if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.16
                ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
                window.animator().setFrameOrigin(targetOrigin)
            }
            return
        }

        self.window = window
        self.position = current
        self.target = targetOrigin

        // Cap release speed gently so even a hard flick glides smoothly instead of snapping.
        let speed = hypot(initialVelocity.x, initialVelocity.y)
        if speed > maxInitialSpeed && speed > 0 {
            let scale = maxInitialSpeed / speed
            self.velocity = CGPoint(x: initialVelocity.x * scale, y: initialVelocity.y * scale)
        } else {
            self.velocity = initialVelocity
        }
        self.lastTargetTimestamp = 0

        let link = window.displayLink(target: self, selector: #selector(step(_:)))
        // Explicitly request 120Hz on ProMotion displays so adaptive refresh doesn't stay
        // clocked down to a 24fps/30fps video while the window glides across the screen.
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120)
        link.add(to: .main, forMode: .common)
        self.displayLink = link
    }

    func stop() {
        displayLink?.invalidate()
        displayLink = nil
        window = nil
        lastTargetTimestamp = 0
    }

    @objc private func step(_ link: CADisplayLink) {
        guard let window else {
            stop()
            return
        }
        // Use VSync target timestamps instead of wall-clock wake time to avoid frame-pacing jitter.
        let rawDt: CFTimeInterval
        if lastTargetTimestamp > 0 {
            rawDt = link.targetTimestamp - lastTargetTimestamp
        } else {
            rawDt = link.targetTimestamp - link.timestamp
        }
        lastTargetTimestamp = link.targetTimestamp
        let dt = CGFloat(min(1.0 / 30.0, max(1.0 / 240.0, rawDt)))

        let pace = CGFloat(max(0.25, Motion.pace))
        let omega = (2 * CGFloat.pi) / (baseResponse * pace)
        let stiffness = omega * omega
        let damping = 2 * dampingRatio * omega

        let subDt = dt * 0.5
        for _ in 0..<2 {
            let ax = (target.x - position.x) * stiffness - velocity.x * damping
            let ay = (target.y - position.y) * stiffness - velocity.y * damping
            velocity.x += ax * subDt
            velocity.y += ay * subDt
            position.x += velocity.x * subDt
            position.y += velocity.y * subDt
        }

        let remaining = hypot(target.x - position.x, target.y - position.y)
        let speed = hypot(velocity.x, velocity.y)
        if remaining < 0.35 && speed < 6 {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            window.setFrameOrigin(target)
            CATransaction.commit()
            stop()
            return
        }

        let scale = max(1, window.backingScaleFactor)
        let aligned = CGPoint(x: round(position.x * scale) / scale, y: round(position.y * scale) / scale)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        window.setFrameOrigin(aligned)
        CATransaction.commit()
    }
}

// MARK: - Container view (video host + SwiftUI overlay + hover/drag/resize/scroll)

private final class PiPContainerView: NSView {
    private weak var panel: FloatingPiPPanel?
    private weak var controller: PictureInPicturePanel?

    private let videoHostView = NSView()
    private let overlayHostingView: NSHostingView<PictureInPictureOverlayView>
    private var trackingArea: NSTrackingArea?
    private var idleHideWork: DispatchWorkItem?
    private var activeResizeCorner: PictureInPicturePanel.ResizeCorner?
    private var resizeStartFrame: CGRect = .zero
    private var resizeStartMouse: CGPoint = .zero

    // Two-finger trackpad drag & fling state.
    private var isTwoFingerDragging = false
    private var twoFingerVelocity: CGPoint = .zero
    private var lastScrollTimestamp: TimeInterval = 0
    private var absorbedCursorOffset: CGPoint = .zero
    private var cursorHidden = false

    private let cornerHitSize: CGFloat = 8

    init(panel: FloatingPiPPanel, controller: PictureInPicturePanel) {
        self.panel = panel
        self.controller = controller
        self.overlayHostingView = NSHostingView(
            rootView: PictureInPictureOverlayView(
                model: controller.model,
                onPlayPause: { [weak controller] in controller?.togglePlayPause() },
                onSkipBack: { [weak controller] in controller?.skip(by: -10) },
                onSkipForward: { [weak controller] in controller?.skip(by: 10) },
                onSeek: { [weak controller] t in controller?.seek(to: t) },
                onMute: { [weak controller] in controller?.toggleMute() },
                onRate: { [weak controller] rate in controller?.setPlaybackRate(rate) },
                onReturnToTab: { [weak controller] in controller?.returnToTab() },
                onClose: { [weak controller] in controller?.closePictureInPicture() },
                onUntuck: { [weak controller] in controller?.untuck() },
                onStartDrag: { [weak panel, weak controller] in
                    controller?.cancelMovementAnimation()
                    return panel?.frame ?? .zero
                },
                onDragDelta: { [weak panel, weak controller] startFrame, dx, dy in
                    guard let panel, let controller else { return }
                    if controller.model.tuckedEdge != nil {
                        controller.model.tuckedEdge = nil
                    }
                    let next = CGRect(
                        x: startFrame.origin.x + dx,
                        y: startFrame.origin.y + dy,
                        width: startFrame.width,
                        height: startFrame.height
                    )
                    panel.setFrameOrigin(next.origin)
                },
                onEndDrag: { [weak panel, weak controller] freePlace in
                    guard let panel, let controller else { return }
                    controller.finishDrag(currentFrame: panel.frame, freePlace: freePlace)
                }
            )
        )
        super.init(frame: .zero)

        wantsLayer = true
        layer?.cornerRadius = 14
        layer?.cornerCurve = .continuous
        layer?.masksToBounds = true
        layer?.backgroundColor = NSColor.black.cgColor

        videoHostView.wantsLayer = true
        videoHostView.autoresizingMask = [.width, .height]
        videoHostView.frame = bounds
        addSubview(videoHostView)

        overlayHostingView.wantsLayer = true
        overlayHostingView.autoresizingMask = [.width, .height]
        overlayHostingView.frame = bounds
        overlayHostingView.layer?.backgroundColor = NSColor.clear.cgColor
        addSubview(overlayHostingView)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    deinit {
        restoreCursorIfHidden()
    }

    func setVideoView(_ view: NSView) {
        clearVideoView()
        view.frame = videoHostView.bounds
        view.autoresizingMask = [.width, .height]
        videoHostView.addSubview(view)
    }

    func clearVideoView() {
        for sub in videoHostView.subviews { sub.removeFromSuperview() }
    }

    override func layout() {
        super.layout()
        videoHostView.frame = bounds
        overlayHostingView.frame = bounds
        layer?.cornerRadius = bounds.width < 270 ? 12 : 14
        controller?.model.panelWidth = bounds.width
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea { removeTrackingArea(trackingArea) }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
    }

    override func mouseEntered(with event: NSEvent) {
        guard !isTwoFingerDragging,
              controller?.isAnimatingMovement != true,
              controller?.model.tuckedEdge == nil else { return }
        revealControls()
    }

    override func mouseMoved(with event: NSEvent) {
        guard !isTwoFingerDragging,
              controller?.isAnimatingMovement != true,
              controller?.model.tuckedEdge == nil else { return }
        revealControls()
        let point = convert(event.locationInWindow, from: nil)
        if let corner = resizeCorner(at: point) {
            cursor(for: corner).set()
        } else {
            NSCursor.arrow.set()
        }
    }

    override func mouseExited(with event: NSEvent) {
        guard !isTwoFingerDragging else { return }
        idleHideWork?.cancel()
        idleHideWork = nil
        NSCursor.arrow.set()
        guard controller?.isAnimatingMovement != true,
              controller?.model.isScrubbing != true, controller?.model.isHoldingSpeed != true else { return }
        withAnimation(.easeOut(duration: 0.2)) {
            controller?.model.isHovering = false
        }
    }

    func cancelTwoFingerDrag() {
        isTwoFingerDragging = false
        twoFingerVelocity = .zero
        restoreCursorIfHidden()
    }

    private func hideCursorForDrag() {
        guard !cursorHidden else { return }
        cursorHidden = true
        NSCursor.hide()
    }

    private func restoreCursorIfHidden() {
        guard cursorHidden else { return }
        cursorHidden = false
        NSCursor.unhide()
    }

    override func scrollWheel(with event: NSEvent) {
        // Trackpad two-finger drag & fling (plain two-finger gesture absorbs the cursor and moves
        // or flings the PiP window; Option + scroll or a notched mouse wheel adjusts volume).
        if event.hasPreciseScrollingDeltas, !event.modifierFlags.contains(.option) {
            handleTwoFingerScroll(event)
            return
        }

        guard controller?.model.tuckedEdge == nil else { return }
        let dy = event.scrollingDeltaY
        guard abs(dy) > 0.1 else { return }
        let step = event.hasPreciseScrollingDeltas ? Double(dy) * 0.004 : Double(dy) * 0.05
        controller?.adjustVolume(by: step)
    }

    private func handleTwoFingerScroll(_ event: NSEvent) {
        guard let panel, let controller else { return }

        // Ignore post-release macOS momentum ticks so they never fight our own fling animation.
        if !event.momentumPhase.isEmpty { return }

        if event.phase == .began || (!isTwoFingerDragging && event.phase == .changed) {
            isTwoFingerDragging = true
            twoFingerVelocity = .zero
            lastScrollTimestamp = event.timestamp
            idleHideWork?.cancel()
            controller.cancelMovementAnimation()
            controller.model.isHovering = false
            if controller.model.tuckedEdge != nil {
                controller.model.tuckedEdge = nil
            }
            // Remember where the cursor sits inside the panel so we can carry it along with the
            // window and never lose scroll delivery mid-swipe.
            let frame = panel.frame
            let mouse = NSEvent.mouseLocation
            let insetX = min(20, frame.width * 0.25)
            let insetY = min(20, frame.height * 0.25)
            absorbedCursorOffset = CGPoint(
                x: min(frame.width - insetX, max(insetX, mouse.x - frame.origin.x)),
                y: min(frame.height - insetY, max(insetY, mouse.y - frame.origin.y))
            )
            hideCursorForDrag()
        }

        if isTwoFingerDragging && (event.phase == .began || event.phase == .changed) {
            // Dampen trackpad scroll acceleration so two-finger movement feels weighty and
            // composed, while preserving physical direction regardless of Natural Scrolling.
            let sign: CGFloat = event.isDirectionInvertedFromDevice ? 1 : -1
            let followGain: CGFloat = 0.72
            let dx = event.scrollingDeltaX * sign * followGain
            let dy = -event.scrollingDeltaY * sign * followGain

            if abs(dx) > 0.01 || abs(dy) > 0.01 {
                var frame = panel.frame
                frame.origin.x += dx
                frame.origin.y += dy
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                panel.setFrameOrigin(frame.origin)
                CATransaction.commit()

                // Carry the absorbed cursor along inside the panel's on-screen area so you can
                // smoothly hold a two-finger swipe across the entire screen without losing focus.
                warpAbsorbedCursor(inside: frame, on: panel.screen)

                let dt = event.timestamp - lastScrollTimestamp
                if dt > 0.001 && dt < 0.08 {
                    let instX = dx / CGFloat(dt)
                    let instY = dy / CGFloat(dt)
                    twoFingerVelocity = CGPoint(
                        x: twoFingerVelocity.x * 0.65 + instX * 0.35,
                        y: twoFingerVelocity.y * 0.65 + instY * 0.35
                    )
                } else if dt >= 0.08 {
                    // Fingers paused mid-drag; clear stale velocity so lifting places it gently.
                    twoFingerVelocity = .zero
                }
                lastScrollTimestamp = event.timestamp
            }
        }

        if isTwoFingerDragging && (event.phase == .ended || event.phase == .cancelled) {
            // If fingers paused briefly before lifting, place gently instead of flinging.
            if event.timestamp - lastScrollTimestamp > 0.07 {
                twoFingerVelocity = .zero
            }
            commitTwoFingerFling(freePlace: event.modifierFlags.contains(.command))
        }
    }

    private func warpAbsorbedCursor(inside panelFrame: CGRect, on screen: NSScreen?) {
        guard let primaryHeight = NSScreen.screens.first?.frame.height else { return }
        let displayBounds = (PictureInPicturePanel.screenContaining(frame: panelFrame) ?? screen ?? NSScreen.main)?.frame
            ?? CGRect(x: 0, y: 0, width: 1440, height: 900)
        let onScreenPanel = panelFrame.intersection(displayBounds.insetBy(dx: 4, dy: 4))
        let desired = CGPoint(
            x: panelFrame.origin.x + absorbedCursorOffset.x,
            y: panelFrame.origin.y + absorbedCursorOffset.y
        )
        let clampedCocoa: CGPoint
        if !onScreenPanel.isNull && onScreenPanel.width >= 8 && onScreenPanel.height >= 8 {
            let safe = onScreenPanel.insetBy(dx: 4, dy: 4)
            clampedCocoa = CGPoint(
                x: min(safe.maxX, max(safe.minX, desired.x)),
                y: min(safe.maxY, max(safe.minY, desired.y))
            )
        } else {
            let safe = displayBounds.insetBy(dx: 4, dy: 4)
            clampedCocoa = CGPoint(
                x: min(safe.maxX, max(safe.minX, desired.x)),
                y: min(safe.maxY, max(safe.minY, desired.y))
            )
        }
        let quartz = PictureInPicturePanel.quartzCursorPoint(forCocoaPoint: clampedCocoa, primaryScreenHeight: primaryHeight)
        CGWarpMouseCursorPosition(quartz)
        CGAssociateMouseAndMouseCursorPosition(1)
    }

    private func commitTwoFingerFling(freePlace: Bool) {
        guard isTwoFingerDragging, let panel, let controller else { return }
        isTwoFingerDragging = false
        restoreCursorIfHidden()
        let velocity = twoFingerVelocity
        twoFingerVelocity = .zero
        controller.finishTwoFingerFling(currentFrame: panel.frame, velocity: velocity, freePlace: freePlace)
        scheduleIdleHide()
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        if controller?.model.tuckedEdge == nil, resizeCorner(at: point) != nil {
            return self
        }
        return super.hitTest(point)
    }

    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        guard controller?.model.tuckedEdge == nil,
              let corner = resizeCorner(at: point),
              let panel else {
            super.mouseDown(with: event)
            return
        }
        activeResizeCorner = corner
        resizeStartFrame = panel.frame
        resizeStartMouse = NSEvent.mouseLocation
        controller?.cancelMovementAnimation()
        idleHideWork?.cancel()
    }

    override func mouseDragged(with event: NSEvent) {
        guard let corner = activeResizeCorner else {
            super.mouseDragged(with: event)
            return
        }
        let mouse = NSEvent.mouseLocation
        let delta = CGSize(width: mouse.x - resizeStartMouse.x, height: mouse.y - resizeStartMouse.y)
        controller?.performCornerResize(startFrame: resizeStartFrame, corner: corner, delta: delta)
    }

    override func mouseUp(with event: NSEvent) {
        if activeResizeCorner != nil {
            activeResizeCorner = nil
            controller?.finishCornerResize()
            scheduleIdleHide()
            return
        }
        super.mouseUp(with: event)
    }

    private func revealControls() {
        if controller?.model.isHovering != true {
            withAnimation(Motion.quick) {
                controller?.model.isHovering = true
            }
            controller?.refreshPlaybackState()
        }
        scheduleIdleHide()
    }

    private func scheduleIdleHide() {
        idleHideWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.controller?.model.isScrubbing != true,
                  self.controller?.model.isHoldingSpeed != true, self.activeResizeCorner == nil else { return }
            withAnimation(.easeOut(duration: 0.25)) {
                self.controller?.model.isHovering = false
            }
        }
        idleHideWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.6, execute: work)
    }

    private func resizeCorner(at p: NSPoint) -> PictureInPicturePanel.ResizeCorner? {
        let left = p.x <= cornerHitSize
        let right = p.x >= bounds.width - cornerHitSize
        let bottom = p.y <= cornerHitSize
        let top = p.y >= bounds.height - cornerHitSize
        if top && left { return .topLeft }
        if top && right { return .topRight }
        if bottom && left { return .bottomLeft }
        if bottom && right { return .bottomRight }
        return nil
    }

    private func cursor(for corner: PictureInPicturePanel.ResizeCorner) -> NSCursor {
        // Use standard system diagonal resize cursors when available, falling back to crosshair.
        let selectorName: String
        switch corner {
        case .topLeft, .bottomRight:
            selectorName = "_windowResizeNorthWestSouthEastCursor"
        case .topRight, .bottomLeft:
            selectorName = "_windowResizeNorthEastSouthWestCursor"
        }
        let sel = NSSelectorFromString(selectorName)
        if NSCursor.responds(to: sel), let result = NSCursor.perform(sel)?.takeUnretainedValue() as? NSCursor {
            return result
        }
        return .crosshair
    }
}

// MARK: - Theater Scrim SwiftUI overlay (#2)

private struct PictureInPictureOverlayView: View {
    @Bindable var model: PictureInPictureModel
    let onPlayPause: () -> Void
    let onSkipBack: () -> Void
    let onSkipForward: () -> Void
    let onSeek: (Double) -> Void
    let onMute: () -> Void
    let onRate: (Double) -> Void
    let onReturnToTab: () -> Void
    let onClose: () -> Void
    let onUntuck: () -> Void
    let onStartDrag: () -> CGRect
    let onDragDelta: (CGRect, CGFloat, CGFloat) -> Void
    let onEndDrag: (Bool) -> Void

    @State private var dragStartFrame: CGRect?
    @State private var dragStartMouse: CGPoint?

    private var controlsVisible: Bool {
        model.tuckedEdge == nil && (model.isHovering || model.isScrubbing || model.isHoldingSpeed)
    }

    var body: some View {
        ZStack {
            if let edge = model.tuckedEdge {
                tuckedHandle(edge: edge)
            } else {
                // Background drag + double-click target (sits behind buttons and scrubber).
                videoGestureLayer

                // Top & bottom Theater Scrim gradients.
                VStack(spacing: 0) {
                    LinearGradient(
                        colors: [.black.opacity(0.72), .clear],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                    .frame(height: 46)
                    Spacer(minLength: 0)
                    LinearGradient(
                        colors: [.clear, .black.opacity(0.84)],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                    .frame(height: 68)
                }
                .allowsHitTesting(false)
                .opacity(controlsVisible ? 1 : 0)
                .animation(.easeOut(duration: 0.18), value: controlsVisible)

                // Interactive chrome.
                VStack(spacing: 0) {
                    topBar
                    Spacer(minLength: 0)
                    centerControls
                        .opacity(model.isChoosingSpeed ? 0 : 1)
                    Spacer(minLength: 0)
                    bottomBar
                }
                .opacity(controlsVisible ? 1 : 0)
                .allowsHitTesting(controlsVisible)
                .animation(.easeOut(duration: 0.18), value: controlsVisible)

                if model.isChoosingSpeed && controlsVisible && !model.isCompact && !model.isLive {
                    // A click anywhere else closes it.
                    Color.clear
                        .contentShape(Rectangle())
                        .onTapGesture { withAnimation(Motion.quick) { model.isChoosingSpeed = false } }
                    PiPSpeedCard(rate: model.playbackRate, isHeld: $model.isHoldingSpeed, onRate: onRate)
                        .frame(maxWidth: 268)
                        .padding(.horizontal, 10)
                        .padding(.bottom, 36)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
                        .transition(.opacity.combined(with: .offset(y: 4)))
                }

                // Transient HUD pill (-10s, +10s, Volume 70%, 1.5×), positioned out of the way of
                // the center play/pause cluster (above the scrubber on normal sizes, or in the
                // empty top-center slot on compact sizes where the title is hidden).
                if let hudText = model.hudText {
                    let dockTop = model.isCompact && controlsVisible
                    VStack {
                        if !dockTop { Spacer(minLength: 0) }
                        Text(hudText)
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundStyle(.white.opacity(0.96))
                            .padding(.horizontal, 9)
                            .padding(.vertical, 4)
                            .background(Capsule().fill(.black.opacity(0.76)))
                            .overlay(Capsule().strokeBorder(.white.opacity(0.2), lineWidth: 0.5))
                        if dockTop { Spacer(minLength: 0) }
                    }
                    .padding(.top, dockTop ? 9 : 0)
                    .padding(.bottom, dockTop ? 0 : (controlsVisible ? 34 : 10))
                    .allowsHitTesting(false)
                    .transition(.opacity.combined(with: .offset(y: dockTop ? -4 : 4)))
                }
            }
        }
        .overlay(
            RoundedRectangle(cornerRadius: model.isCompact ? 12 : 14, style: .continuous)
                .strokeBorder(.white.opacity(0.22), lineWidth: 0.5)
                .allowsHitTesting(false)
        )
    }

    private var videoGestureLayer: some View {
        GeometryReader { geo in
            Color.clear
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 3)
                        .onChanged { _ in
                            let mouse = NSEvent.mouseLocation
                            if dragStartFrame == nil {
                                dragStartFrame = onStartDrag()
                                dragStartMouse = mouse
                            }
                            if let startFrame = dragStartFrame, let startMouse = dragStartMouse {
                                onDragDelta(startFrame, mouse.x - startMouse.x, mouse.y - startMouse.y)
                            }
                        }
                        .onEnded { _ in
                            let freePlace = NSEvent.modifierFlags.contains(.command)
                            dragStartFrame = nil
                            dragStartMouse = nil
                            onEndDrag(freePlace)
                        }
                )
                .simultaneousGesture(
                    SpatialTapGesture(count: 2)
                        .onEnded { value in
                            let w = max(1, geo.size.width)
                            let fraction = value.location.x / w
                            if fraction < 0.3 {
                                onSkipBack()
                            } else if fraction > 0.7 {
                                onSkipForward()
                            } else {
                                onPlayPause()
                            }
                        }
                )
        }
    }

    private var topBar: some View {
        HStack(spacing: 7) {
            PiPIconButton(symbol: "xmark", size: 11, weight: .bold, help: "Close Picture in Picture", action: onClose)

            if !model.isCompact {
                HStack(spacing: 6) {
                    if let favicon = model.favicon {
                        Image(nsImage: favicon)
                            .resizable()
                            .interpolation(.high)
                            .frame(width: 13, height: 13)
                            .clipShape(RoundedRectangle(cornerRadius: 3, style: .continuous))
                    }
                    Text(model.title)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.white.opacity(0.92))
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .allowsHitTesting(false)
            } else {
                Spacer(minLength: 0)
            }

            PiPIconButton(symbol: "pip.exit", size: 12, weight: .medium, help: "Back to Tab", action: onReturnToTab)
        }
        .padding(.horizontal, 10)
        .padding(.top, 8)
    }

    private var centerControls: some View {
        HStack(spacing: model.isCompact ? 0 : 18) {
            if !model.isCompact && !model.isLive {
                PiPIconButton(symbol: "gobackward.10", size: 15, weight: .medium, side: 30, help: "Back 10 seconds", action: onSkipBack)
            }

            PiPPlayButton(isPlaying: model.isPlaying, compact: model.isCompact, action: onPlayPause)

            if !model.isCompact && !model.isLive {
                PiPIconButton(symbol: "goforward.10", size: 15, weight: .medium, side: 30, help: "Forward 10 seconds", action: onSkipForward)
            }
        }
        .scaleEffect(controlsVisible ? 1 : 0.94)
        .animation(Motion.quick, value: controlsVisible)
    }

    private var bottomBar: some View {
        HStack(spacing: 7) {
            if model.isLive {
                HStack(spacing: 5) {
                    Circle()
                        .fill(Color.red)
                        .frame(width: 6, height: 6)
                    Text("LIVE")
                        .font(.system(size: 9.5, weight: .bold))
                        .foregroundStyle(.white.opacity(0.92))
                }
                Spacer(minLength: 0)
            } else {
                Text(PictureInPicturePanel.formatTime(model.displayedTime))
                    .font(.system(size: 10, weight: .medium).monospacedDigit())
                    .foregroundStyle(.white.opacity(0.88))

                PiPScrubber(
                    progress: model.progress,
                    duration: model.duration,
                    isScrubbing: $model.isScrubbing,
                    scrubTime: $model.scrubTime,
                    onCommit: onSeek
                )

                if !model.isCompact && model.duration > 0 {
                    Text("-" + PictureInPicturePanel.formatTime(max(0, model.duration - model.displayedTime)))
                        .font(.system(size: 10, weight: .medium).monospacedDigit())
                        .foregroundStyle(.white.opacity(0.8))
                }
            }

            PiPIconButton(
                symbol: model.isMuted ? "speaker.slash.fill" : "speaker.wave.2.fill",
                size: 11,
                weight: .medium,
                side: 22,
                help: model.isMuted ? "Unmute" : "Mute",
                action: onMute
            )

            if !model.isCompact && !model.isLive {
                PiPSpeedButton(rate: model.playbackRate, isOpen: model.isChoosingSpeed) {
                    withAnimation(Motion.quick) { model.isChoosingSpeed = true }
                }
            }
        }
        .padding(.horizontal, 10)
        .padding(.bottom, 8)
    }

    private func tuckedHandle(edge: PictureInPicturePanel.TuckEdge) -> some View {
        HStack(spacing: 0) {
            if edge == .left { Spacer(minLength: 0) }
            Button(action: onUntuck) {
                ZStack {
                    VisualEffect(material: .hudWindow, blending: .withinWindow)
                    Color.black.opacity(0.55)
                    Image(systemName: edge == .left ? "chevron.right" : "chevron.left")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.92))
                }
                .frame(width: PictureInPicturePanel.tuckPeekWidth)
                .frame(maxHeight: .infinity)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Show Picture in Picture")
            if edge == .right { Spacer(minLength: 0) }
        }
    }
}

private struct PiPPlayButton: View {
    let isPlaying: Bool
    let compact: Bool
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        let side: CGFloat = compact ? 36 : 42
        Button(action: action) {
            ZStack {
                VisualEffect(material: .hudWindow, blending: .withinWindow)
                    .clipShape(Circle())
                Circle()
                    .fill(.white.opacity(hovering ? 0.28 : 0.18))
                Circle()
                    .strokeBorder(.white.opacity(0.34), lineWidth: 0.5)
                Image(systemName: isPlaying ? "pause.fill" : "play.fill")
                    .font(.system(size: compact ? 14 : 16, weight: .semibold))
                    .foregroundStyle(.white)
                    .offset(x: isPlaying ? 0 : 1)
            }
            .frame(width: side, height: side)
            .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .help(isPlaying ? "Pause" : "Play")
        .onHover { hovering = $0 }
    }
}

private struct PiPIconButton: View {
    let symbol: String
    var size: CGFloat = 12
    var weight: Font.Weight = .medium
    var side: CGFloat = 24
    let help: String
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: size, weight: weight))
                .foregroundStyle(.white.opacity(hovering ? 1 : 0.9))
                .frame(width: side, height: side)
                .background(Circle().fill(.white.opacity(hovering ? 0.18 : 0)))
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .help(help)
        .onHover { hovering = $0 }
    }
}

private struct PiPSpeedButton: View {
    let rate: Double
    let isOpen: Bool
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            Text(PictureInPicturePanel.formatRate(rate))
                .font(.system(size: 10, weight: .semibold).monospacedDigit())
                .foregroundStyle(.white.opacity(hovering ? 1 : 0.9))
                .padding(.horizontal, 6)
                .frame(height: 22)
                .background(Capsule().fill(.white.opacity(isOpen ? 0.24 : hovering ? 0.18 : 0)))
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .help("Playback speed")
        .onHover { hovering = $0 }
    }
}

/// Chooses the speed, as the card on the video page does (`VideoPage`).
private struct PiPSpeedCard: View {
    let rate: Double
    @Binding var isHeld: Bool
    let onRate: (Double) -> Void
    /// Where the knob is: with the pointer while it's held, though the speed is always a stop's.
    @State private var glide: SpeedGlide
    @State private var isGliding = false
    @State private var lastMoved = Date.distantPast
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private static let end: CGFloat = 9
    private static let color = Color(red: 0.149, green: 0.149, blue: 0.165)

    init(rate: Double, isHeld: Binding<Bool>, onRate: @escaping (Double) -> Void) {
        self.rate = rate
        _isHeld = isHeld
        self.onRate = onRate
        _glide = State(initialValue: SpeedGlide(goal: PlaybackSpeed.place(of: rate)))
    }

    private func send(to place: Double, thrownAt speed: Double = 0) {
        guard !reduceMotion else { return glide = SpeedGlide(goal: place) }
        glide.move(to: place, thrownAt: speed)
        isGliding = true
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(alignment: .firstTextBaseline) {
                Text(PictureInPicturePanel.formatRate(rate))
                    .font(.system(size: 17, weight: .semibold).monospacedDigit())
                    .foregroundStyle(.white)
                Spacer(minLength: 0)
                PiPSpeedLabel(text: "Reset", isOn: false) { onRate(1) }
                    .opacity(rate == 1 ? 0 : 1)
                    .disabled(rate == 1)
            }
            slider
                .frame(height: 24)
                .padding(.top, 3)
            names
                .frame(height: 15)
                .padding(.horizontal, Self.end)
        }
        .padding(.horizontal, 13)
        .padding(.top, 8)
        .padding(.bottom, 8)
        .background(RoundedRectangle(cornerRadius: 13, style: .continuous).fill(Self.color))
        .overlay(RoundedRectangle(cornerRadius: 13, style: .continuous).strokeBorder(.white.opacity(0.14), lineWidth: 0.5))
        .onDisappear { isHeld = false }
        .onChange(of: rate) {
            let place = PlaybackSpeed.place(of: rate)
            if !isHeld, glide.goal != place { send(to: place) }
        }
        .task(id: glide.began) {
            guard isGliding, (try? await Task.sleep(for: .seconds(SpeedGlide.duration))) != nil else { return }
            isGliding = false
        }
    }

    private var slider: some View {
        GeometryReader { geo in
            let width = max(1, geo.size.width - 2 * Self.end)

            TimelineView(.animation(paused: !isGliding)) { frame in
                bar(knob: isGliding ? glide.place(at: frame.date) : glide.goal, width: width, middle: geo.size.height / 2)
            }
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        let at = min(1, max(0, Double((value.location.x - Self.end) / width)))
                        if isHeld { glide.goal = at } else {
                            isHeld = true
                            send(to: at)
                        }
                        lastMoved = value.time
                        onRate(PlaybackSpeed.nearest(to: at))
                    }
                    .onEnded { value in
                        let isMoving = value.time.timeIntervalSince(lastMoved) < SpeedGlide.pause
                        let chosen = PlaybackSpeed.nearest(to: glide.goal)
                        send(to: PlaybackSpeed.place(of: chosen), thrownAt: isMoving ? Double(value.velocity.width / width) : 0)
                        isHeld = false
                        onRate(chosen)
                    }
            )
        }
        .accessibilityElement()
        .accessibilityLabel("Playback speed")
        .accessibilityValue(PictureInPicturePanel.formatRate(rate))
        .accessibilityAdjustableAction { onRate(PlaybackSpeed.step(from: rate, by: $0 == .increment ? 1 : -1)) }
    }

    private func bar(knob place: Double, width: CGFloat, middle: CGFloat) -> some View {
        let x = Self.end + width * place
        return ZStack(alignment: .topLeading) {
            Capsule().fill(.white.opacity(0.16))
                .frame(height: 9)
                .offset(y: middle - 4.5)
            ForEach(PlaybackSpeed.stops, id: \.self) { stop in
                let size: CGFloat = PlaybackSpeed.labelled.contains(stop) ? 4 : 2
                Circle().fill(.white.opacity(0.45))
                    .frame(width: size, height: size)
                    .offset(x: Self.end + width * PlaybackSpeed.place(of: stop) - size / 2, y: middle - size / 2)
            }
            Capsule().fill(.white)
                .frame(width: x, height: 9)
                .offset(y: middle - 4.5)
            Circle().fill(.white)
                .frame(width: 18, height: 18)
                .background(Circle().fill(Self.color).padding(-3))
                .offset(x: x - 9, y: middle - 9)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private var names: some View {
        GeometryReader { geo in
            ForEach(PlaybackSpeed.labelled, id: \.self) { stop in
                PiPSpeedLabel(text: PictureInPicturePanel.formatRate(stop), isOn: stop == rate) { onRate(stop) }
                    .fixedSize()
                    .position(x: geo.size.width * PlaybackSpeed.place(of: stop), y: geo.size.height / 2)
            }
        }
    }
}

private struct PiPSpeedLabel: View {
    let text: String
    let isOn: Bool
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            Text(text)
                .font(.system(size: 10, weight: isOn ? .semibold : .medium).monospacedDigit())
                .foregroundStyle(.white.opacity(isOn || hovering ? 1 : 0.66))
                .padding(.horizontal, 5)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
    }
}

private struct PiPScrubber: View {
    let progress: Double
    let duration: Double
    @Binding var isScrubbing: Bool
    @Binding var scrubTime: Double
    let onCommit: (Double) -> Void
    @State private var hovering = false

    var body: some View {
        GeometryReader { geo in
            let width = max(1, geo.size.width)
            let fillW = width * CGFloat(min(1, max(0, progress)))
            let thumbSize: CGFloat = isScrubbing ? 11 : (hovering ? 10 : 8.5)

            ZStack(alignment: .leading) {
                Capsule()
                    .fill(.white.opacity(0.28))
                    .frame(height: hovering || isScrubbing ? 4.5 : 3.5)

                Capsule()
                    .fill(.white)
                    .frame(width: max(0, fillW), height: hovering || isScrubbing ? 4.5 : 3.5)

                Circle()
                    .fill(.white)
                    .frame(width: thumbSize, height: thumbSize)
                    .offset(x: max(0, min(width - thumbSize, fillW - thumbSize / 2)))
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        guard duration > 0 else { return }
                        if !isScrubbing { isScrubbing = true }
                        let ratio = min(1, max(0, Double(value.location.x / width)))
                        scrubTime = ratio * duration
                    }
                    .onEnded { value in
                        guard duration > 0 else {
                            isScrubbing = false
                            return
                        }
                        let ratio = min(1, max(0, Double(value.location.x / width)))
                        let target = ratio * duration
                        scrubTime = target
                        isScrubbing = false
                        onCommit(target)
                    }
            )
            .onHover { hovering = $0 }
        }
        .frame(height: 16)
    }
}

// MARK: - Objective-C runtime bridge to PIP.framework

private enum PIPRuntime {
    static func delegate(of pipController: AnyObject) -> AnyObject? {
        let sel = NSSelectorFromString("delegate")
        guard pipController.responds(to: sel) else { return nil }
        return pipController.perform(sel)?.takeUnretainedValue()
    }

    static func aspectRatio(of pipController: AnyObject) -> CGSize {
        let sel = NSSelectorFromString("aspectRatio")
        guard pipController.responds(to: sel), let imp = pipController.method(for: sel) else {
            return CGSize(width: 16, height: 9)
        }
        typealias Fn = @convention(c) (AnyObject, Selector) -> CGSize
        return unsafeBitCast(imp, to: Fn.self)(pipController, sel)
    }

    static func replacementWindow(of pipController: AnyObject) -> NSWindow? {
        let sel = NSSelectorFromString("replacementWindow")
        guard pipController.responds(to: sel) else { return nil }
        return pipController.perform(sel)?.takeUnretainedValue() as? NSWindow
    }

    static func replacementRect(of pipController: AnyObject) -> CGRect {
        let sel = NSSelectorFromString("replacementRect")
        guard pipController.responds(to: sel), let imp = pipController.method(for: sel) else {
            return .zero
        }
        typealias Fn = @convention(c) (AnyObject, Selector) -> CGRect
        return unsafeBitCast(imp, to: Fn.self)(pipController, sel)
    }

    static func isPlaying(_ pipController: AnyObject) -> Bool {
        let sel = NSSelectorFromString("playing")
        guard pipController.responds(to: sel), let imp = pipController.method(for: sel) else { return true }
        typealias Fn = @convention(c) (AnyObject, Selector) -> Bool
        return unsafeBitCast(imp, to: Fn.self)(pipController, sel)
    }

    static func isMuted(_ pipController: AnyObject) -> Bool {
        let sel = NSSelectorFromString("muted")
        guard pipController.responds(to: sel), let imp = pipController.method(for: sel) else { return false }
        typealias Fn = @convention(c) (AnyObject, Selector) -> Bool
        return unsafeBitCast(imp, to: Fn.self)(pipController, sel)
    }

    static func callDelegateVoid(_ delegate: AnyObject, selector: String, pipController: AnyObject) {
        let sel = NSSelectorFromString(selector)
        guard delegate.responds(to: sel), let imp = delegate.method(for: sel) else { return }
        typealias Fn = @convention(c) (AnyObject, Selector, AnyObject) -> Void
        unsafeBitCast(imp, to: Fn.self)(delegate, sel, pipController)
    }

    static func callDelegateShouldClose(_ delegate: AnyObject, pipController: AnyObject) -> Bool {
        let sel = NSSelectorFromString("pipShouldClose:")
        guard delegate.responds(to: sel), let imp = delegate.method(for: sel) else { return true }
        typealias Fn = @convention(c) (AnyObject, Selector, AnyObject) -> Bool
        return unsafeBitCast(imp, to: Fn.self)(delegate, sel, pipController)
    }
}

private enum PictureInPictureInterceptor {
    private(set) static var isInstalled = false
    private static var attempted = false

    @discardableResult
    static func install() -> Bool {
        if attempted { return isInstalled }
        attempted = true

        _ = dlopen("/System/Library/PrivateFrameworks/PIP.framework/PIP", RTLD_LAZY)
        guard let cls: AnyClass = NSClassFromString("PIPViewController") else { return false }

        let presentSel = NSSelectorFromString("presentViewControllerAsPictureInPicture:")
        let presentCompSel = NSSelectorFromString("presentViewControllerAsPictureInPicture:completionHandler:")
        let dismissSel = NSSelectorFromString("dismissViewController:")
        let dismissFlybackSel = NSSelectorFromString("dismissViewControllerWithFlyback:")
        let dismissRestoreSel = NSSelectorFromString("dismissPictureInPictureByRestoringToRect:inWindow:completionHandler:")
        let dismissCompSel = NSSelectorFromString("dismissPictureInPictureWithCompletionHandler:")
        let aspectSel = NSSelectorFromString("setAspectRatio:")
        let playingSel = NSSelectorFromString("setPlaying:")
        let mutedSel = NSSelectorFromString("setMuted:")

        guard let presentMethod = class_getInstanceMethod(cls, presentSel),
              let dismissMethod = class_getInstanceMethod(cls, dismissSel),
              let aspectMethod = class_getInstanceMethod(cls, aspectSel),
              let playingMethod = class_getInstanceMethod(cls, playingSel),
              let mutedMethod = class_getInstanceMethod(cls, mutedSel) else {
            return false
        }

        // presentViewControllerAsPictureInPicture:
        let presentBlock: @convention(block) (AnyObject, NSViewController) -> Void = { obj, vc in
            let work = {
                PictureInPicturePanel.shared.present(pipController: obj, contentViewController: vc, completion: nil)
            }
            if Thread.isMainThread { work() } else { DispatchQueue.main.async(execute: work) }
        }
        method_setImplementation(presentMethod, imp_implementationWithBlock(presentBlock))

        // presentViewControllerAsPictureInPicture:completionHandler:
        if let presentCompMethod = class_getInstanceMethod(cls, presentCompSel) {
            let block: @convention(block) (AnyObject, NSViewController, (@convention(block) () -> Void)?) -> Void = { obj, vc, completion in
                let work = {
                    PictureInPicturePanel.shared.present(pipController: obj, contentViewController: vc, completion: completion)
                }
                if Thread.isMainThread { work() } else { DispatchQueue.main.async(execute: work) }
            }
            method_setImplementation(presentCompMethod, imp_implementationWithBlock(block))
        }

        // dismissViewController:
        let origDismiss = method_getImplementation(dismissMethod)
        typealias DismissFn = @convention(c) (AnyObject, Selector, NSViewController) -> Void
        let dismissBlock: @convention(block) (AnyObject, NSViewController) -> Void = { obj, vc in
            let run = {
                if PictureInPicturePanel.shared.isHandling(obj) {
                    PictureInPicturePanel.shared.dismissFromWebKit(pipController: obj, restoreRect: nil, restoreWindow: nil, completion: nil)
                } else {
                    unsafeBitCast(origDismiss, to: DismissFn.self)(obj, dismissSel, vc)
                }
            }
            if Thread.isMainThread { run() } else { DispatchQueue.main.async(execute: run) }
        }
        method_setImplementation(dismissMethod, imp_implementationWithBlock(dismissBlock))

        // dismissViewControllerWithFlyback:
        if let flybackMethod = class_getInstanceMethod(cls, dismissFlybackSel) {
            let origFlyback = method_getImplementation(flybackMethod)
            let block: @convention(block) (AnyObject, NSViewController) -> Void = { obj, vc in
                let run = {
                    if PictureInPicturePanel.shared.isHandling(obj) {
                        PictureInPicturePanel.shared.dismissFromWebKit(pipController: obj, restoreRect: nil, restoreWindow: nil, completion: nil)
                    } else {
                        unsafeBitCast(origFlyback, to: DismissFn.self)(obj, dismissFlybackSel, vc)
                    }
                }
                if Thread.isMainThread { run() } else { DispatchQueue.main.async(execute: run) }
            }
            method_setImplementation(flybackMethod, imp_implementationWithBlock(block))
        }

        // dismissPictureInPictureByRestoringToRect:inWindow:completionHandler:
        if let restoreMethod = class_getInstanceMethod(cls, dismissRestoreSel) {
            let origRestore = method_getImplementation(restoreMethod)
            typealias RestoreFn = @convention(c) (AnyObject, Selector, CGRect, NSWindow?, (@convention(block) () -> Void)?) -> Void
            let block: @convention(block) (AnyObject, CGRect, NSWindow?, (@convention(block) () -> Void)?) -> Void = { obj, rect, win, completion in
                let run = {
                    if PictureInPicturePanel.shared.isHandling(obj) {
                        PictureInPicturePanel.shared.dismissFromWebKit(pipController: obj, restoreRect: rect, restoreWindow: win, completion: completion)
                    } else {
                        unsafeBitCast(origRestore, to: RestoreFn.self)(obj, dismissRestoreSel, rect, win, completion)
                    }
                }
                if Thread.isMainThread { run() } else { DispatchQueue.main.async(execute: run) }
            }
            method_setImplementation(restoreMethod, imp_implementationWithBlock(block))
        }

        // dismissPictureInPictureWithCompletionHandler:
        if let compMethod = class_getInstanceMethod(cls, dismissCompSel) {
            let origComp = method_getImplementation(compMethod)
            typealias CompFn = @convention(c) (AnyObject, Selector, (@convention(block) () -> Void)?) -> Void
            let block: @convention(block) (AnyObject, (@convention(block) () -> Void)?) -> Void = { obj, completion in
                let run = {
                    if PictureInPicturePanel.shared.isHandling(obj) {
                        PictureInPicturePanel.shared.dismissFromWebKit(pipController: obj, restoreRect: nil, restoreWindow: nil, completion: completion)
                    } else {
                        unsafeBitCast(origComp, to: CompFn.self)(obj, dismissCompSel, completion)
                    }
                }
                if Thread.isMainThread { run() } else { DispatchQueue.main.async(execute: run) }
            }
            method_setImplementation(compMethod, imp_implementationWithBlock(block))
        }

        // setAspectRatio:
        let origAspect = method_getImplementation(aspectMethod)
        typealias AspectFn = @convention(c) (AnyObject, Selector, CGSize) -> Void
        let aspectBlock: @convention(block) (AnyObject, CGSize) -> Void = { obj, size in
            unsafeBitCast(origAspect, to: AspectFn.self)(obj, aspectSel, size)
            if Thread.isMainThread {
                PictureInPicturePanel.shared.updateAspectRatio(size, for: obj)
            } else {
                DispatchQueue.main.async { PictureInPicturePanel.shared.updateAspectRatio(size, for: obj) }
            }
        }
        method_setImplementation(aspectMethod, imp_implementationWithBlock(aspectBlock))

        // setPlaying:
        let origPlaying = method_getImplementation(playingMethod)
        typealias BoolFn = @convention(c) (AnyObject, Selector, Bool) -> Void
        let playingBlock: @convention(block) (AnyObject, Bool) -> Void = { obj, playing in
            unsafeBitCast(origPlaying, to: BoolFn.self)(obj, playingSel, playing)
            if Thread.isMainThread {
                PictureInPicturePanel.shared.updatePlaying(playing, for: obj)
            } else {
                DispatchQueue.main.async { PictureInPicturePanel.shared.updatePlaying(playing, for: obj) }
            }
        }
        method_setImplementation(playingMethod, imp_implementationWithBlock(playingBlock))

        // setMuted:
        let origMuted = method_getImplementation(mutedMethod)
        let mutedBlock: @convention(block) (AnyObject, Bool) -> Void = { obj, muted in
            unsafeBitCast(origMuted, to: BoolFn.self)(obj, mutedSel, muted)
            if Thread.isMainThread {
                PictureInPicturePanel.shared.updateMuted(muted, for: obj)
            } else {
                DispatchQueue.main.async { PictureInPicturePanel.shared.updateMuted(muted, for: obj) }
            }
        }
        method_setImplementation(mutedMethod, imp_implementationWithBlock(mutedBlock))

        isInstalled = true
        return true
    }
}
