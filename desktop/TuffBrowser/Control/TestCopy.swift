import AppKit
import WebKit

/// A copy of Tuff for programs to try things in: its own bundle ID, so macOS keeps its cookies, sign-ins and settings apart, and its own data
/// folder. It has no Dock icon, and its window stays out of sight, at full speed, until `tuff test show`. Made as web apps are (`WebAppInstaller`).
struct TestCopy: Codable {
    var hostBundleID: String
    var hostPath: String
    var hostDataDir: String
    var hostBuild: String

    static let infoKey = "TuffTestCopy"

    /// In the test copy itself: which Tuff it was made by.
    static let current: TestCopy? = {
        guard let dict = Bundle.main.object(forInfoDictionaryKey: infoKey) as? [String: Any],
              let data = try? PropertyListSerialization.data(fromPropertyList: dict, format: .binary, options: 0) else { return nil }
        return try? PropertyListDecoder().decode(TestCopy.self, from: data)
    }()

    static var isActive: Bool { current != nil }

    var dataDir: URL { ControlAddress.testData(in: URL(fileURLWithPath: hostDataDir, isDirectory: true)) }

    // MARK: In the test copy

    /// A Debug build run by a script (`TUFF_DEBUG_SCRIPT`) stays out of sight the same way, or every run would take the user from what they're
    /// doing, to another desktop if need be. `TUFF_DEBUG_SHOW=1` shows it.
    static let isUnseenRun: Bool = {
        #if DEBUG
        let environment = ProcessInfo.processInfo.environment
        return environment["TUFF_DEBUG_SCRIPT"] != nil && environment["TUFF_DEBUG_SHOW"] != "1"
        #else
        return false
        #endif
    }()

    /// Works without being seen: the test copy (even while it's shown) or a script's run.
    static var isInBackground: Bool { isActive || isUnseenRun }

    private(set) static var isHidden = isInBackground
    private static var activity: NSObjectProtocol?

    /// macOS slows down an app nobody sees.
    static func stayAwake() {
        guard isInBackground, activity == nil else { return }
        activity = ProcessInfo.processInfo.beginActivity(options: [.userInitiatedAllowingIdleSystemSleep, .latencyCritical], reason: "Running tests")
    }

    /// Puts a new window behind everything, unseen; its pages take it for an ordinary one in front.
    static func place(_ window: NSWindow) {
        if isUnseenRun {
            // Under the wallpaper, not see-through: `snap` would come out blank. Popovers follow their window's level.
            window.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.desktopWindow)) - 1)
        } else {
            window.alphaValue = 0
        }
        window.ignoresMouseEvents = true
        window.collectionBehavior = [.ignoresCycle, .stationary, .transient]
        window.orderBack(nil)
        NotificationCenter.default.post(name: NSWindow.didBecomeKeyNotification, object: window)
    }

    @MainActor static func setShown(_ shown: Bool) {
        guard isActive, shown == isHidden else { return }
        isHidden = !shown
        NSApp.setActivationPolicy(shown ? .regular : .accessory)
        for window in BrowserState.all.compactMap(\.window) {
            if shown {
                window.alphaValue = 1
                window.ignoresMouseEvents = false
                window.collectionBehavior = [.fullScreenPrimary]
                window.makeKeyAndOrderFront(nil)
            } else {
                place(window)
            }
        }
        if shown { NSApp.activate(ignoringOtherApps: true) } else { NSApp.hide(nil); NSApp.unhideWithoutActivation() }
    }

    // MARK: In Tuff

    private static var folder: URL { Paths.appSupport.appendingPathComponent("Test Copy", isDirectory: true) }
    static var bundle: URL { folder.appendingPathComponent("Tuff Test.app", isDirectory: true) }
    private static var bundleID: String { (Bundle.main.bundleIdentifier ?? "ca.beckettclarke.TuffBrowser") + ".test" }
    static var socket: String { ControlAddress.socket(in: ControlAddress.testData(in: Paths.appSupport)) }

    static var running: NSRunningApplication? {
        NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).first { !$0.isTerminated && $0.bundleURL?.standardizedFileURL == bundle.standardizedFileURL }
    }

    static var isAnswering: Bool {
        guard let descriptor = ControlAddress.open(socket, { connect($0, $1, $2) }) else { return false }
        close(descriptor)
        return true
    }

    private static var builtFrom: String? {
        guard let data = try? Data(contentsOf: bundle.appendingPathComponent("Contents/Info.plist")),
              let info = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else { return nil }
        return (info[infoKey] as? [String: Any])?["hostBuild"] as? String
    }

    /// Starts it, made anew if this Tuff has changed since. Answers when it's ready for commands.
    @MainActor static func start() async throws -> String {
        let build = WebAppInstaller.hostBuild
        if running != nil {
            if builtFrom == build, isAnswering { return "The test copy is running." }
            await stop()
        }
        if builtFrom != build {
            let config = TestCopy(hostBundleID: Bundle.main.bundleIdentifier ?? "", hostPath: Bundle.main.bundlePath, hostDataDir: Paths.appSupport.path, hostBuild: build)
            let destination = bundle, id = bundleID
            try await Task.detached(priority: .userInitiated) {
                let data = try PropertyListEncoder().encode(config)
                let value = try PropertyListSerialization.propertyList(from: data, format: nil)
                try WebAppInstaller.copyTuff(to: destination, icon: nil) { info in
                    info["CFBundleIdentifier"] = id
                    info["CFBundleName"] = "Tuff Test"
                    info["CFBundleDisplayName"] = "Tuff Test"
                    info["LSUIElement"] = true
                    info[infoKey] = value
                }
            }.value
        }
        let options = NSWorkspace.OpenConfiguration()
        options.activates = false
        options.addsToRecentItems = false
        options.createsNewApplicationInstance = true
        _ = try await NSWorkspace.shared.openApplication(at: bundle, configuration: options)
        for _ in 0..<400 {
            if isAnswering { return "The test copy is running. Put -t before a command to use it: tuff -t tabs" }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        throw ControlError("The test copy didn’t start.")
    }

    @MainActor static func stop() async {
        guard let app = running else { return }
        app.terminate()
        for _ in 0..<100 where !app.isTerminated { try? await Task.sleep(nanoseconds: 50_000_000) }
        if !app.isTerminated { app.forceTerminate() }
        for _ in 0..<40 where !app.isTerminated { try? await Task.sleep(nanoseconds: 50_000_000) }
    }

    /// Everything it kept: tabs, sign-ins, extensions.
    @MainActor static func erase() async {
        await stop()
        try? FileManager.default.removeItem(at: folder)
        WebAppFiles.removeLibraryData(of: bundleID)
    }
}
