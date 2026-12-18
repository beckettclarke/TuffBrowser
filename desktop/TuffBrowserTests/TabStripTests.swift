import AppKit
import SwiftUI
import XCTest
@testable import Tuff

@MainActor
final class TabStripTests: XCTestCase {

    /// Hosts a real SwiftUI `ScrollView(.horizontal)` in an `NSWindow` and verifies that
    /// `TabStripScrollController` moves it on both horizontal and vertical scroll events and
    /// preserves its offset across SwiftUI re-renders.
    func testScrollControllerMovesAndPersistsHostingScrollView() throws {
        final class StateBox: ObservableObject {
            @Published var trigger = 0
        }
        struct HostView: View {
            @ObservedObject var box: StateBox
            let controller: TabStripScrollController

            var body: some View {
                ScrollView(.horizontal) {
                    HStack(spacing: 5) {
                        ForEach(0..<20, id: \.self) { i in
                            Color.blue.opacity(box.trigger % 2 == 0 ? 0.2 : 0.3)
                                .frame(width: 96, height: 30)
                                .id(i)
                        }
                    }
                    .frame(height: 36)
                    .background(ScrollFinder(controller: controller))
                }
                .scrollIndicators(.never)
                .frame(width: 400, height: 36)
            }
        }
        struct ScrollFinder: NSViewRepresentable {
            let controller: TabStripScrollController
            final class V: NSView {
                weak var controller: TabStripScrollController?
                override func viewDidMoveToWindow() {
                    super.viewDidMoveToWindow()
                    if let sv = enclosingScrollView {
                        MainActor.assumeIsolated { controller?.attach(scrollView: sv) }
                    }
                }
            }
            func makeNSView(context: Context) -> V { let v = V(); v.controller = controller; return v }
            func updateNSView(_ v: V, context: Context) {
                v.controller = controller
                if let sv = v.enclosingScrollView { controller.attach(scrollView: sv) }
            }
        }

        let box = StateBox()
        let controller = TabStripScrollController()
        let contentWidth: CGFloat = 20 * 96 + 19 * 5
        controller.updateMetrics(contentWidth: contentWidth, viewportWidth: 400, animationsEnabled: false)

        var fades: (Bool, Bool) = (false, false)
        controller.onFadeChange = { left, right in fades = (left, right) }

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 420, height: 60),
            styleMask: [.titled], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = NSHostingView(rootView: HostView(box: box, controller: controller))
        window.orderFront(nil)

        let pump: (TimeInterval) -> Void = { duration in
            RunLoop.main.run(until: Date().addingTimeInterval(duration))
        }
        pump(0.15)

        XCTAssertNotNil(controller.scrollView, "Expected enclosing NSScrollView to attach")
        XCTAssertTrue(controller.canScroll)
        XCTAssertEqual(controller.currentX, 0, accuracy: 1)
        XCTAssertFalse(fades.0)
        XCTAssertTrue(fades.1)

        // Vertical scroll wheel event should scroll the horizontal strip rightward.
        let verticalCG = try XCTUnwrap(CGEvent(
            scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2,
            wheel1: -120, wheel2: 0, wheel3: 0
        ))
        let verticalEvent = try XCTUnwrap(NSEvent(cgEvent: verticalCG))
        XCTAssertTrue(controller.handleScroll(verticalEvent))
        XCTAssertEqual(controller.currentX, 120, accuracy: 2)
        XCTAssertTrue(fades.0)
        XCTAssertTrue(fades.1)

        // Horizontal scroll event should advance further.
        let horizontalCG = try XCTUnwrap(CGEvent(
            scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2,
            wheel1: 0, wheel2: -80, wheel3: 0
        ))
        let horizontalEvent = try XCTUnwrap(NSEvent(cgEvent: horizontalCG))
        XCTAssertTrue(controller.handleScroll(horizontalEvent))
        XCTAssertEqual(controller.currentX, 200, accuracy: 2)

        // Trigger a SwiftUI re-render and confirm the scroll offset does not snap back to 0.
        box.trigger += 1
        pump(0.1)
        XCTAssertEqual(controller.currentX, 200, accuracy: 2, "Scroll offset must survive SwiftUI body re-evaluation")

        // Revealing a tab already inside [200, 600] must not move the strip.
        controller.reveal(300...396, animated: false)
        pump(0.05)
        XCTAssertEqual(controller.currentX, 200, accuracy: 2)

        // Revealing a tab off to the right must bring it into view.
        controller.reveal(1200...1296, animated: false)
        pump(0.05)
        XCTAssertGreaterThanOrEqual(controller.currentX + 400, 1296 - 1)
        XCTAssertLessThanOrEqual(controller.currentX, 1200)
    }

    func testScrollControllerClampsWhenContentShrinks() throws {
        let scrollView = NSScrollView(frame: NSRect(x: 0, y: 0, width: 300, height: 36))
        let doc = NSView(frame: NSRect(x: 0, y: 0, width: 1000, height: 36))
        scrollView.documentView = doc

        let controller = TabStripScrollController()
        controller.updateMetrics(contentWidth: 1000, viewportWidth: 300, animationsEnabled: false)
        controller.attach(scrollView: scrollView)
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))

        let cg = try XCTUnwrap(CGEvent(
            scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2,
            wheel1: -650, wheel2: 0, wheel3: 0
        ))
        XCTAssertTrue(controller.handleScroll(try XCTUnwrap(NSEvent(cgEvent: cg))))
        XCTAssertEqual(controller.currentX, 650, accuracy: 1)

        // Shrinking content below current offset clamps smoothly without leaving blank space.
        doc.frame.size.width = 500
        controller.updateMetrics(contentWidth: 500, viewportWidth: 300, animationsEnabled: false)
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertEqual(controller.currentX, 200, accuracy: 1)

        // Shrinking below viewport resets offset to 0.
        doc.frame.size.width = 250
        controller.updateMetrics(contentWidth: 250, viewportWidth: 300, animationsEnabled: false)
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertEqual(controller.currentX, 0, accuracy: 1)
        XCTAssertFalse(controller.canScroll)
    }

    func testHorizontalTabOverflowSettingsDecoding() throws {
        let empty = try JSONDecoder().decode(TabSettings.self, from: Data("{}".utf8))
        XCTAssertEqual(empty.horizontalTabOverflow, .scroll)

        let shrink = try JSONDecoder().decode(TabSettings.self, from: Data(#"{"horizontalTabOverflow":"shrink"}"#.utf8))
        XCTAssertEqual(shrink.horizontalTabOverflow, .shrink)

        let unknown = try JSONDecoder().decode(TabSettings.self, from: Data(#"{"horizontalTabOverflow":"bogus"}"#.utf8))
        XCTAssertEqual(unknown.horizontalTabOverflow, .scroll)
    }

    func testRegularLayoutScrollVsShrink() {
        let viewport: CGFloat = 1000

        // Few tabs: identical in both modes, capped at maxWidth.
        let fewScroll = TabStrip.regularLayout(count: 3, viewportWidth: viewport, overflow: .scroll)
        let fewShrink = TabStrip.regularLayout(count: 3, viewportWidth: viewport, overflow: .shrink)
        XCTAssertEqual(fewScroll.tabWidth, TabStrip.maxWidth)
        XCTAssertEqual(fewShrink.tabWidth, TabStrip.maxWidth)
        XCTAssertFalse(fewScroll.overflows)
        XCTAssertFalse(fewShrink.overflows)

        // 15 tabs in 1000pt: scroll clamps at minWidth (96) and overflows; shrink narrows and fits.
        let midScroll = TabStrip.regularLayout(count: 15, viewportWidth: viewport, overflow: .scroll)
        let midShrink = TabStrip.regularLayout(count: 15, viewportWidth: viewport, overflow: .shrink)
        XCTAssertEqual(midScroll.tabWidth, TabStrip.minWidth)
        XCTAssertTrue(midScroll.overflows)
        XCTAssertLessThan(midShrink.tabWidth, TabStrip.minWidth)
        XCTAssertGreaterThan(midShrink.tabWidth, TabStrip.shrinkMinWidth)
        XCTAssertFalse(midShrink.overflows)

        // 30 tabs in 1000pt: shrink tightens the gap and fits all 30 as compact icon tiles.
        let manyShrink = TabStrip.regularLayout(count: 30, viewportWidth: viewport, overflow: .shrink)
        XCTAssertEqual(manyShrink.gap, TabStrip.compactGap)
        XCTAssertFalse(manyShrink.overflows)
        XCTAssertGreaterThanOrEqual(manyShrink.tabWidth, TabStrip.shrinkMinWidth)

        // 50 tabs in 1000pt: hits shrinkMinWidth floor and falls back to scrolling rather than crushing to 0.
        let extremeShrink = TabStrip.regularLayout(count: 50, viewportWidth: viewport, overflow: .shrink)
        XCTAssertEqual(extremeShrink.tabWidth, TabStrip.shrinkMinWidth)
        XCTAssertTrue(extremeShrink.overflows)
    }

    func testSettingsSearchFindsHorizontalTabOverflow() {
        for query in ["shrink", "overflow", "when tabs fill", "chrome horizontal"] {
            let results = SettingsSearch.results(for: query)
            XCTAssertTrue(
                results.contains { $0.tab == .layout && $0.anchor == "When tabs fill the bar" },
                "Expected SettingsSearch(\"\(query)\") to find the horizontal tab overflow setting"
            )
        }
    }

    func testScrollControllerUsesLayerMaskForEdgeFades() throws {
        let scrollView = NSScrollView(frame: NSRect(x: 0, y: 0, width: 300, height: 36))
        let doc = NSView(frame: NSRect(x: 0, y: 0, width: 800, height: 36))
        scrollView.documentView = doc

        let controller = TabStripScrollController()
        controller.updateMetrics(contentWidth: 800, viewportWidth: 300, animationsEnabled: false)
        controller.attach(scrollView: scrollView)
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))

        XCTAssertTrue(scrollView.layer?.mask is CAGradientLayer, "Overflowing tab strip should apply a CAGradientLayer mask directly on NSScrollView")

        // Shrink below viewport: no edge fades, mask removed.
        doc.frame.size.width = 200
        controller.updateMetrics(contentWidth: 200, viewportWidth: 300, animationsEnabled: false)
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertNil(scrollView.layer?.mask, "Non-overflowing tab strip should clear its layer mask")
    }

    func testWindowMoveLockRefCountsAndRechecks() {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 300, height: 200),
            styleMask: [.titled], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        defer { window.close() }
        XCTAssertTrue(window.isMovable)

        let tokenA = NSObject()
        let tokenB = NSObject()
        var bValid = true

        WindowMoveLock.shared.acquire(token: tokenA, for: window)
        XCTAssertFalse(window.isMovable)

        WindowMoveLock.shared.acquire(token: tokenB, for: window) { bValid }
        XCTAssertFalse(window.isMovable)

        // Releasing A while B is still held keeps the window unmovable.
        WindowMoveLock.shared.release(token: tokenA, for: window)
        XCTAssertFalse(window.isMovable)

        // Recheck while B is valid keeps it unmovable; once invalid, restores movability.
        WindowMoveLock.shared.recheck()
        XCTAssertFalse(window.isMovable)

        bValid = false
        WindowMoveLock.shared.recheck()
        XCTAssertTrue(window.isMovable)
    }
}
