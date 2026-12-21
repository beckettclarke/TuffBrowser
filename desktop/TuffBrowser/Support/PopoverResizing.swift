import AppKit

/// Stops popovers from animating their own window when their content changes size.
///
/// SwiftUI resizes a popover from inside the window's layout pass. On macOS 26 it leaves the popover's
/// `animates` on while it does, so AppKit runs `-[NSWindow setFrame:display:animate:]`, which spins a run
/// loop until its animation ends. That run loop re-enters AppKit's display cycle in the middle of a step and
/// crashes (a jump to 0 under `-[NSMoveHelper _doAnimation]`): it took Tuff down when the page menu slid over
/// to a site's settings. macOS 27 turns `animates` off around the resize.
///
/// Setting `animates` ourselves doesn't last, as SwiftUI puts it back at every update, so the popover's
/// window takes the new frame at once instead. SwiftUI's own animations still look the same: it resizes
/// the popover a step at a time, once a frame.
enum PopoverResizing {
    static let windowClass: AnyClass? = NSClassFromString("_NSPopoverWindow")
    static let selector = #selector(NSWindow.setFrame(_:display:animate:))

    /// Call once, before any popover opens.
    static func install() {
        guard let windowClass, let method = class_getInstanceMethod(NSWindow.self, selector) else { return }
        let setFrame: @convention(block) (NSWindow, NSRect, Bool, Bool) -> Void = { window, frame, display, _ in
            window.setFrame(frame, display: display)
        }
        // Adds an override to the popover's window class only; every other window still animates.
        class_addMethod(windowClass, selector, imp_implementationWithBlock(setFrame), method_getTypeEncoding(method))
    }
}
