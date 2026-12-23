import Foundation

/// The folder Tuff and its extensions share, and in it the copy of the sealed passwords that Tuff leaves for its
/// AutoFill extension. The key is in the Keychain, in the group the two share.
enum SharedVault {
    /// Tuff's bundle identifier, also in an extension, whose own has one part more.
    static let appID: String = {
        let id = Bundle.main.bundleIdentifier ?? ""
        return Bundle.main.bundlePath.hasSuffix(".appex") ? id.split(separator: ".").dropLast().joined(separator: ".") : id
    }()

    /// Each Tuff (a Debug build beside a released one) has a folder of its own in the group's, which can't be named by
    /// a build setting. Nil in a build that isn't signed for the group.
    static let folder: URL? = {
        // Runs on the Mac aren't signed for it, and macOS would ask the user about every look inside.
        guard !ProcessInfo.processInfo.isiOSAppOnMac, let group = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: "group.ca.beckettclarke.TuffBrowser")
        else { return nil }
        let folder = group.appendingPathComponent(appID, isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }()

    static var file: URL? { folder?.appendingPathComponent("passwords.sealed") }
}
