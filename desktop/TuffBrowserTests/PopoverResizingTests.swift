import AppKit
import XCTest
@testable import Tuff

@MainActor
final class PopoverResizingTests: XCTestCase {
    /// AppKit's animated resize runs a nested run loop, which crashes macOS 26 inside a layout pass.
    func testPopoverWindowsDoNotUseAppKitsAnimatedResize() throws {
        let popoverWindow: AnyClass = try XCTUnwrap(PopoverResizing.windowClass)
        XCTAssertNotEqual(
            class_getMethodImplementation(popoverWindow, PopoverResizing.selector),
            class_getMethodImplementation(NSWindow.self, PopoverResizing.selector)
        )
    }

    func testAnOpenPopoverStillTakesItsNewSize() throws {
        let window = NSWindow(contentRect: NSRect(x: 300, y: 600, width: 200, height: 60), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.orderFrontRegardless()
        defer { window.close() }
        let anchor = try XCTUnwrap(window.contentView)

        let controller = NSViewController()
        controller.view = NSView(frame: NSRect(x: 0, y: 0, width: 200, height: 100))
        let popover = NSPopover()
        popover.contentViewController = controller
        popover.contentSize = NSSize(width: 200, height: 100)
        popover.animates = true
        popover.show(relativeTo: anchor.bounds, of: anchor, preferredEdge: .minY)
        defer { popover.animates = false; popover.close() }

        let popoverWindow = try XCTUnwrap(controller.view.window)
        let before = popoverWindow.frame.height
        popover.contentSize = NSSize(width: 200, height: 240)
        XCTAssertEqual(popoverWindow.frame.height, before + 140, accuracy: 1)
    }
}
