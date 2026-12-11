import Foundation

/// Getting Tuff on screen sooner: the main thread does one thing at a time while the app
/// launches, so what it would otherwise stop for is started on another thread first.
enum Launch {
    /// Called first thing in `main`, before the application object exists.
    static func warmUp() {
        #if DEBUG
        // TUFF_LAUNCH_OFF=warm leaves this out, to measure what it is worth.
        if ProcessInfo.processInfo.environment["TUFF_LAUNCH_OFF"] == "warm" { return }
        #endif
        // AppKit adds a Writing Tools item to the Edit menu as the app finishes launching, and
        // loads the framework behind it to ask whether there is such a thing: 260–380 ms of the
        // main thread, between the two launch callbacks, before the window can be made. Loaded
        // here on another thread, it is in by the time AppKit asks (dyld hands the same image
        // back), and the gap is 110–230 ms. A Mac without the framework just doesn't load it.
        DispatchQueue.global(qos: .userInitiated).async {
            _ = dlopen("/System/Library/PrivateFrameworks/WritingToolsUI.framework/WritingToolsUI", RTLD_LAZY)
        }
    }
}
