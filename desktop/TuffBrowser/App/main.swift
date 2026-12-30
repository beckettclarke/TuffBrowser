import AppKit

/// Tuff's application: keys an extension sent to a page through `chrome.debugger` that the page
/// didn't handle come back here from WebKit, and must not reach Tuff's menus (see `ExtensionDebugger`).
@objc(TuffApplication)
final class TuffApplication: NSApplication {
    override func sendEvent(_ event: NSEvent) {
        if ExtensionDebugger.swallowsReturnedKey(event) { return }
        super.sendEvent(event)
    }

    // Prompts, sign-ins and the like bring Tuff forward: never while it's meant to be out of sight.
    override func activate(ignoringOtherApps flag: Bool) {
        if !TestCopy.isHidden { super.activate(ignoringOtherApps: flag) }
    }

    override func activate() {
        if !TestCopy.isHidden { super.activate() }
    }
}

#if DEBUG
LaunchClock.mark("main")
#endif
// A web app (a copy of Tuff in Tuff Apps) takes Tuff's settings before anything reads them.
WebAppMode.prepareProcess()
Launch.warmUp()
let app = TuffApplication.shared
#if DEBUG
LaunchClock.mark("app")
#endif
ExceptionLog.install()
PopoverResizing.install()
FullScreenVideo.install()
// Hosting unit tests (TuffBrowserTests): don't open windows, restore the session or start
// extensions — the tests only call into the app's code, and must never touch the real profile.
let hostingTests = ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
    || ProcessInfo.processInfo.environment["XCTestBundlePath"] != nil
let delegate: AppDelegate? = hostingTests ? nil : AppDelegate()
app.delegate = delegate
#if DEBUG
LaunchClock.mark("delegate")
#endif
app.setActivationPolicy(TestCopy.isInBackground ? .accessory : .regular)
#if DEBUG
LaunchClock.mark("policy")
#endif
app.run()
