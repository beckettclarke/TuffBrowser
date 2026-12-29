import AppKit
import XCTest
@testable import Tuff

@MainActor
final class PictureInPicturePanelTests: XCTestCase {

    // MARK: - PlaybackSnapshot parsing

    func testPlaybackSnapshotParsesNormalAndLive() {
        let normal = PictureInPictureScript.PlaybackSnapshot(dictionary: [
            "currentTime": 252.4,
            "duration": 700.0,
            "paused": false,
            "muted": false,
            "volume": 0.75,
            "playbackRate": 1.5,
            "live": false
        ])
        XCTAssertEqual(normal, PictureInPictureScript.PlaybackSnapshot(
            currentTime: 252.4, duration: 700.0, paused: false, muted: false, volume: 0.75, playbackRate: 1.5, isLive: false
        ))

        let live = PictureInPictureScript.PlaybackSnapshot(dictionary: [
            "currentTime": 12.0,
            "duration": 0.0,
            "paused": true,
            "muted": true,
            "volume": 2.0,
            "playbackRate": 9.0,
            "live": true
        ])
        XCTAssertEqual(live?.volume, 1.0)
        XCTAssertEqual(live?.playbackRate, 4.0)
        XCTAssertEqual(live?.isLive, true)

        XCTAssertNil(PictureInPictureScript.PlaybackSnapshot(dictionary: [:]))
    }

    // MARK: - Formatting & playback rates

    func testFormatTime() {
        XCTAssertEqual(PictureInPicturePanel.formatTime(0), "0:00")
        XCTAssertEqual(PictureInPicturePanel.formatTime(-5), "0:00")
        XCTAssertEqual(PictureInPicturePanel.formatTime(.nan), "0:00")
        XCTAssertEqual(PictureInPicturePanel.formatTime(65), "1:05")
        XCTAssertEqual(PictureInPicturePanel.formatTime(252), "4:12")
        XCTAssertEqual(PictureInPicturePanel.formatTime(3661), "1:01:01")
    }

    func testSpeedsAndTheirPlaces() {
        XCTAssertEqual(PlaybackSpeed.stops.map(PictureInPicturePanel.formatRate), ["0.5×", "0.75×", "1×", "1.25×", "1.5×", "1.75×", "2×"])
        // The labelled ones are evenly spaced, and the rest between them.
        for (i, rate) in PlaybackSpeed.labelled.enumerated() { XCTAssertEqual(PlaybackSpeed.place(of: rate), Double(i) / 2, accuracy: 1e-9) }
        XCTAssertEqual(PlaybackSpeed.place(of: 0.75), 0.25, accuracy: 1e-9)
        XCTAssertEqual(PlaybackSpeed.place(of: 1.5), 0.75, accuracy: 1e-9)
        for rate in PlaybackSpeed.stops { XCTAssertEqual(PlaybackSpeed.nearest(to: PlaybackSpeed.place(of: rate)), rate) }
        // What a site may have set by itself.
        XCTAssertEqual(PlaybackSpeed.place(of: 0.25), 0)
        XCTAssertEqual(PlaybackSpeed.place(of: 4), 1)
        XCTAssertEqual(PlaybackSpeed.step(from: 1, by: 1), 1.25)
        XCTAssertEqual(PlaybackSpeed.step(from: 1.1, by: -1), 1)
        XCTAssertEqual(PlaybackSpeed.step(from: 2, by: 1), 2)
        XCTAssertEqual(PlaybackSpeed.step(from: 3, by: 1), 3)
        XCTAssertEqual(PlaybackSpeed.step(from: 3, by: -1), 2)
        XCTAssertEqual(PlaybackSpeed.step(from: 0.5, by: -1), 0.5)
    }

    func testTheSpeedKnobFollowsThenSettles() {
        let start = Date(timeIntervalSince1970: 1000)
        var glide = SpeedGlide(goal: 0.2)
        XCTAssertEqual(glide.place(at: start), 0.2)
        // Held, it's where the pointer is, at once.
        glide.goal = 0.6
        XCTAssertEqual(glide.place(at: start), 0.6)
        // Let go, it starts from there, goes on the way it was going, and ends at the stop.
        glide.move(to: 0.5, thrownAt: 1, now: start)
        XCTAssertEqual(glide.place(at: start), 0.6, accuracy: 1e-9)
        XCTAssertGreaterThan(glide.place(at: start + 0.01), 0.6)
        XCTAssertEqual(glide.place(at: start + SpeedGlide.duration - 0.001), 0.5, accuracy: 0.001)
        XCTAssertEqual(glide.place(at: start + 5), 0.5)
        // Sent elsewhere on the way, it doesn't jump; and it never leaves the bar.
        let before = glide.place(at: start + 0.05)
        glide.move(to: 1, thrownAt: 50, now: start + 0.05)
        XCTAssertEqual(glide.place(at: start + 0.05), before, accuracy: 1e-9)
        for ms in 0..<600 { XCTAssertLessThanOrEqual(glide.place(at: start + 0.05 + Double(ms) / 1000), 1) }
    }

    // MARK: - Aspect ratio & geometry

    func testValidAspectRatio() {
        XCTAssertEqual(PictureInPicturePanel.validAspectRatio(from: CGSize(width: 1920, height: 1080)), 16.0 / 9.0, accuracy: 0.001)
        XCTAssertEqual(PictureInPicturePanel.validAspectRatio(from: .zero), 16.0 / 9.0, accuracy: 0.001)
        XCTAssertEqual(PictureInPicturePanel.validAspectRatio(from: CGSize(width: 10000, height: 100)), 3.0, accuracy: 0.001)
        XCTAssertEqual(PictureInPicturePanel.validAspectRatio(from: CGSize(width: 100, height: 10000)), 0.4, accuracy: 0.001)

        // Cocoa bottom-left -> Quartz top-left cursor conversion.
        let quartz = PictureInPicturePanel.quartzCursorPoint(forCocoaPoint: CGPoint(x: 320, y: 200), primaryScreenHeight: 900)
        XCTAssertEqual(quartz, CGPoint(x: 320, y: 700))
    }

    func testSnappedFrameCornersAndEdgeTuck() {
        let visible = CGRect(x: 0, y: 0, width: 1440, height: 900)
        let size = CGSize(width: 400, height: 225)

        // Near bottom-right corner snaps to 16pt margin.
        let nearBR = CGRect(origin: CGPoint(x: 1005, y: 30), size: size)
        let snapBR = PictureInPicturePanel.snappedFrame(for: nearBR, in: visible)
        XCTAssertNil(snapBR.tucked)
        XCTAssertEqual(snapBR.frame.origin.x, 1440 - 400 - 16)
        XCTAssertEqual(snapBR.frame.origin.y, 16)

        // Center stays where dropped.
        let center = CGRect(origin: CGPoint(x: 500, y: 300), size: size)
        let snapCenter = PictureInPicturePanel.snappedFrame(for: center, in: visible)
        XCTAssertNil(snapCenter.tucked)
        XCTAssertEqual(snapCenter.frame, center)

        // Dragged >35% past left edge tucks left.
        let pastLeft = CGRect(origin: CGPoint(x: -180, y: 300), size: size)
        let tuckLeft = PictureInPicturePanel.snappedFrame(for: pastLeft, in: visible)
        XCTAssertEqual(tuckLeft.tucked, .left)
        XCTAssertEqual(tuckLeft.frame.maxX, PictureInPicturePanel.tuckPeekWidth)

        // Dragged >35% past right edge tucks right.
        let pastRight = CGRect(origin: CGPoint(x: 1220, y: 300), size: size)
        let tuckRight = PictureInPicturePanel.snappedFrame(for: pastRight, in: visible)
        XCTAssertEqual(tuckRight.tucked, .right)
        XCTAssertEqual(tuckRight.frame.minX, visible.maxX - PictureInPicturePanel.tuckPeekWidth)
    }

    func testTwoFingerFlingThrowsToCornerOrTucks() {
        let visible = CGRect(x: 0, y: 0, width: 1440, height: 900)
        let br = CGRect(x: 1440 - 400 - 16, y: 16, width: 400, height: 225)

        // Flick left from bottom-right throws to bottom-left.
        let left = PictureInPicturePanel.flungFrame(from: br, velocity: CGPoint(x: -1100, y: 40), in: visible)
        XCTAssertNil(left.tucked)
        XCTAssertEqual(left.frame.origin, CGPoint(x: 16, y: 16))

        // Flick up from bottom-right throws to top-right.
        let up = PictureInPicturePanel.flungFrame(from: br, velocity: CGPoint(x: 20, y: 1100), in: visible)
        XCTAssertNil(up.tucked)
        XCTAssertEqual(up.frame.origin, CGPoint(x: 1440 - 400 - 16, y: 900 - 225 - 16))

        // Diagonal flick up-left from bottom-right throws to top-left.
        let diag = PictureInPicturePanel.flungFrame(from: br, velocity: CGPoint(x: -900, y: 900), in: visible)
        XCTAssertNil(diag.tucked)
        XCTAssertEqual(diag.frame.origin, CGPoint(x: 16, y: 900 - 225 - 16))

        // Hard flick right when already at right edge tucks off the right edge.
        let tuck = PictureInPicturePanel.flungFrame(from: br, velocity: CGPoint(x: 1100, y: 20), in: visible)
        XCTAssertEqual(tuck.tucked, .right)
        XCTAssertEqual(tuck.frame.minX, visible.maxX - PictureInPicturePanel.tuckPeekWidth)

        // Slow two-finger drag falls back to normal snap behavior (stays where dropped in center).
        let mid = CGRect(x: 520, y: 310, width: 400, height: 225)
        let gentle = PictureInPicturePanel.flungFrame(from: mid, velocity: CGPoint(x: 120, y: -80), in: visible)
        XCTAssertNil(gentle.tucked)
        XCTAssertEqual(gentle.frame, mid)
    }

    func testAspectLockedResizePreservesRatioAndAnchor() {
        let visible = CGRect(x: 0, y: 0, width: 1440, height: 900)
        let start = CGRect(x: 800, y: 100, width: 320, height: 180)
        let ratio: CGFloat = 16.0 / 9.0

        // Drag top-left outward by 80pt: bottom-right stays anchored.
        let grown = PictureInPicturePanel.aspectLockedFrame(
            startFrame: start, corner: .topLeft, delta: CGSize(width: -80, height: 0),
            aspectRatio: ratio, minWidth: 220, maxWidth: 800, visibleFrame: visible
        )
        XCTAssertEqual(grown.width, 400)
        XCTAssertEqual(grown.height, 225)
        XCTAssertEqual(grown.maxX, start.maxX)
        XCTAssertEqual(grown.minY, start.minY)

        // Shrinking clamps at minWidth.
        let shrunk = PictureInPicturePanel.aspectLockedFrame(
            startFrame: start, corner: .bottomRight, delta: CGSize(width: -500, height: 0),
            aspectRatio: ratio, minWidth: 220, maxWidth: 800, visibleFrame: visible
        )
        XCTAssertEqual(shrunk.width, 220)
        XCTAssertEqual(shrunk.minX, start.minX)
        XCTAssertEqual(shrunk.maxY, start.maxY)
    }

    // MARK: - Interceptor & Mock Session Lifecycle

    func testInterceptorInstallsAndPanelLifecycleForwardsDelegateActions() {
        XCTAssertTrue(PictureInPicturePanel.install())
        XCTAssertTrue(PictureInPicturePanel.isInterceptorInstalled)

        let mockDelegate = MockPIPDelegate()
        let mockController = MockPIPController(delegate: mockDelegate)
        let contentVC = NSViewController()
        contentVC.view = NSView(frame: CGRect(x: 0, y: 0, width: 320, height: 180))

        let presented = expectation(description: "present completion")
        PictureInPicturePanel.shared.present(
            pipController: mockController,
            contentViewController: contentVC
        ) {
            presented.fulfill()
        }
        wait(for: [presented], timeout: 2.0)

        XCTAssertTrue(PictureInPicturePanel.shared.isHandling(mockController))
        XCTAssertTrue(PictureInPicturePanel.shared.isShowing)
        XCTAssertNotNil(contentVC.view.superview)

        // Verify window stays pinned in its own SkyLight overlay Space across Space transitions.
        let pipWindow = contentVC.view.window
        XCTAssertNotNil(pipWindow)
        XCTAssertEqual(pipWindow?.level, .floating)
        XCTAssertTrue(PictureInPicturePanel.shared.isPinnedToOverlaySpace)
        XCTAssertTrue(pipWindow?.collectionBehavior.contains(.stationary) == true)
        XCTAssertTrue(pipWindow?.collectionBehavior.contains(.fullScreenAuxiliary) == true)
        XCTAssertEqual(pipWindow?.hidesOnDeactivate, false)

        // Play/pause forwards to WebKit delegate.
        PictureInPicturePanel.shared.togglePlayPause()
        XCTAssertEqual(mockDelegate.pauseCount, 1)
        PictureInPicturePanel.shared.togglePlayPause()
        XCTAssertEqual(mockDelegate.playCount, 1)

        // Close pauses via pipActionStop: and calls pipDidClose:.
        let closed = expectation(description: "pipDidClose")
        mockDelegate.onDidClose = { closed.fulfill() }
        PictureInPicturePanel.shared.closePictureInPicture()
        wait(for: [closed], timeout: 2.0)

        XCTAssertEqual(mockDelegate.stopCount, 1)
        XCTAssertEqual(mockDelegate.didCloseCount, 1)
        XCTAssertFalse(PictureInPicturePanel.shared.isShowing)
        XCTAssertNil(contentVC.view.superview)
    }
}

private final class MockPIPDelegate: NSObject {
    var playCount = 0
    var pauseCount = 0
    var stopCount = 0
    var shouldCloseCount = 0
    var didCloseCount = 0
    var onDidClose: (() -> Void)?

    @objc func pipActionPlay(_ pip: AnyObject) { playCount += 1 }
    @objc func pipActionPause(_ pip: AnyObject) { pauseCount += 1 }
    @objc func pipActionStop(_ pip: AnyObject) { stopCount += 1 }
    @objc func pipShouldClose(_ pip: AnyObject) -> Bool {
        shouldCloseCount += 1
        return true
    }
    @objc func pipDidClose(_ pip: AnyObject) {
        didCloseCount += 1
        onDidClose?()
    }
}

private final class MockPIPController: NSObject {
    @objc weak var delegate: AnyObject?
    @objc var aspectRatio: CGSize = CGSize(width: 16, height: 9)
    @objc var playing: Bool = true
    @objc var muted: Bool = false
    @objc weak var replacementWindow: NSWindow?
    @objc var replacementRect: CGRect = .zero

    init(delegate: AnyObject) {
        self.delegate = delegate
    }
}
