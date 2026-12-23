import CryptoKit
import Foundation

// What importing from other browsers (Import/, the Mac app's own code) needs of the host: where the browsers keep their
// data on Windows, and how Chromium's locks it there.

/// The app unzips an export before it asks for it to be read, so the core never sees a ZIP.
enum Zip {
    struct Unsupported: Error {}
    static func validateArchive(_ data: Data) throws { throw Unsupported() }
    static func extract(_ url: URL, to folder: URL) throws { throw Unsupported() }
}

extension BrowserSource {
    /// Only a profile left on disk says a browser is there; one never opened has nothing to import.
    var isInstalled: Bool { false }
}

#if os(Windows)
extension BrowserImporter {
    static let windowsBrowsers: [BrowserSource] = {
        let environment = ProcessInfo.processInfo.environment
        let local = URL(fileURLWithPath: environment["LOCALAPPDATA"] ?? NSHomeDirectory() + "/AppData/Local", isDirectory: true)
        let roaming = URL(fileURLWithPath: environment["APPDATA"] ?? NSHomeDirectory() + "/AppData/Roaming", isDirectory: true)
        let chromium: [ImportKind] = [.history, .bookmarks, .passwords, .cookies, .autofill, .tabs]
        let firefox: [ImportKind] = [.history, .bookmarks, .passwords, .cookies, .autofill]
        func blink(_ id: String, _ name: String, _ path: String, in base: URL? = nil, kinds: [ImportKind] = chromium, single: Bool = false) -> BrowserSource {
            BrowserSource(id: id, name: name, engine: .chromium, root: (base ?? local).appending(path: path, directoryHint: .isDirectory),
                          bundleIDs: [], kinds: kinds, singleProfile: single)
        }
        func gecko(_ id: String, _ name: String, _ path: String, kinds: [ImportKind] = firefox) -> BrowserSource {
            BrowserSource(id: id, name: name, engine: .firefox, root: roaming.appending(path: path, directoryHint: .isDirectory), bundleIDs: [], kinds: kinds)
        }
        // Arc is a packaged app, so its folder is inside its package's.
        let packages = local.appending(path: "Packages", directoryHint: .isDirectory)
        let arc = ((try? FileManager.default.contentsOfDirectory(atPath: packages.path)) ?? []).first { $0.hasPrefix("TheBrowserCompany.Arc_") }
            ?? "TheBrowserCompany.Arc_ttt1ap7aakyb4"
        return [
            blink("chrome", "Google Chrome", "Google/Chrome/User Data"),
            blink("edge", "Microsoft Edge", "Microsoft/Edge/User Data"),
            gecko("firefox", "Firefox", "Mozilla/Firefox"),
            blink("arc", "Arc", "\(arc)/LocalCache/Local/Arc/User Data", in: packages, kinds: [.history, .passwords, .cookies, .autofill, .spaces]),
            gecko("zen", "Zen", "zen", kinds: firefox + [.spaces]),
            blink("brave", "Brave", "BraveSoftware/Brave-Browser/User Data"),
            blink("vivaldi", "Vivaldi", "Vivaldi/User Data"),
            blink("opera", "Opera", "Opera Software/Opera Stable", in: roaming, single: true),
            blink("opera-gx", "Opera GX", "Opera Software/Opera GX Stable", in: roaming, single: true),
            blink("comet", "Comet", "Perplexity/Comet/User Data"),
            blink("helium", "Helium", "imput/Helium/User Data"),
            blink("thorium", "Thorium", "Thorium/User Data"),
            // Yandex adds a layer of its own over its passwords and cards.
            blink("yandex", "Yandex", "Yandex/YandexBrowser/User Data", kinds: [.history, .bookmarks, .cookies, .tabs]),
            gecko("waterfox", "Waterfox", "Waterfox"),
            gecko("librewolf", "LibreWolf", "librewolf"),
            gecko("floorp", "Floorp", "Floorp"),
            blink("chromium", "Chromium", "Chromium/User Data"),
            blink("chrome-beta", "Chrome Beta", "Google/Chrome Beta/User Data"),
            blink("chrome-canary", "Chrome Canary", "Google/Chrome SxS/User Data"),
            blink("edge-beta", "Microsoft Edge Beta", "Microsoft/Edge Beta/User Data"),
            blink("edge-dev", "Microsoft Edge Dev", "Microsoft/Edge Dev/User Data"),
        ]
    }()
}

/// A Chromium browser's key on Windows: 32 bytes in its "Local State", which Windows opens only for this user (DPAPI).
/// Values are AES-256-GCM under it, after a "v10". Newer ones say "v20": those are locked to the browser itself, which other
/// programs aren't meant to get around, so they stay behind and the browser's own export is the way to bring them.
struct ChromiumKey {
    let key: Data

    init(key: Data) { self.key = key }
    /// For tests, which only need some key.
    init(password: Data) { key = Data(SHA256.hash(data: password)) }

    enum Failure: Error { case noKey, denied }

    static let wrongKey = "The browser keeps them locked to itself. Export them from its own settings, then import that file here."

    static func isEncrypted(_ blob: Data) -> Bool { blob.starts(with: Data("v10".utf8)) || blob.starts(with: Data("v20".utf8)) }

    static func of(_ source: BrowserSource) throws -> ChromiumKey {
        guard let data = try? Data(contentsOf: source.root.appending(path: "Local State")),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let text = (json["os_crypt"] as? [String: Any])?["encrypted_key"] as? String,
              let sealed = Data(base64Encoded: text), sealed.starts(with: Data("DPAPI".utf8)) else { throw Failure.noKey }
        guard let key = ProtectedKeyBackend.unprotect(Data(sealed.dropFirst(5))), key.count == 32 else { throw Failure.denied }
        return ChromiumKey(key: key)
    }

    func decrypt(_ blob: Data) -> Data? {
        if blob.isEmpty { return Data() }
        // Before 2020 each value was locked by Windows itself.
        guard Self.isEncrypted(blob) else { return ProtectedKeyBackend.unprotect(blob) }
        guard blob.starts(with: Data("v10".utf8)), let box = try? AES.GCM.SealedBox(combined: Data(blob.dropFirst(3))) else { return nil }
        return try? AES.GCM.open(box, using: SymmetricKey(data: key))
    }

    /// What Chromium stores, for tests.
    func encrypt(_ plain: Data) -> Data? {
        (try? AES.GCM.seal(plain, using: SymmetricKey(data: key)))?.combined.map { Data("v10".utf8) + $0 }
    }
}
#endif

#if !canImport(Compression)
/// LZ4's block format, which Firefox packs its session files in.
enum LZ4 {
    /// Fills `output`, whose size the file gives, and returns how much was written; nil when the data is damaged.
    static func decode(_ input: ArraySlice<UInt8>, into output: inout [UInt8]) -> Int? {
        var at = input.startIndex, out = 0
        func length(_ nibble: Int) -> Int? {
            guard nibble == 15 else { return nibble }
            var total = 15
            while true {
                guard at < input.endIndex else { return nil }
                let more = Int(input[at])
                at += 1
                total += more
                if more != 255 { return total }
            }
        }
        while at < input.endIndex {
            let token = Int(input[at])
            at += 1
            guard let literals = length(token >> 4), at + literals <= input.endIndex, out + literals <= output.count else { return nil }
            for i in 0..<literals { output[out + i] = input[at + i] }
            at += literals
            out += literals
            // The last run has only literals.
            if at == input.endIndex { return out }
            guard at + 2 <= input.endIndex else { return nil }
            let offset = Int(input[at]) | Int(input[at + 1]) << 8
            at += 2
            guard let match = length(token & 15).map({ $0 + 4 }), offset > 0, offset <= out, out + match <= output.count else { return nil }
            // One at a time: the match may run into what it writes.
            for i in 0..<match { output[out + i] = output[out - offset + i] }
            out += match
        }
        return out
    }
}
#endif
