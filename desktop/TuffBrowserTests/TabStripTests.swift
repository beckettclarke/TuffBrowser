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
}
