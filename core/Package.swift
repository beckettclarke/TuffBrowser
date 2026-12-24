// swift-tools-version:6.0
import Foundation
import PackageDescription

// Tuff's logic without any interface, for Windows (windows/PLAN.md): the sources of shared/TuffKit and the torrent
// engine, reached through links in Sources/TuffBrowser, plus a program the Windows app talks to over pipes.
// Builds on the Mac too, which is where most of its tests are quickest to run.

#if os(Windows) || os(Linux)
/// Apple's modules the shared code imports, each a small stand-in with the same names (Sources/Shims). Not CommonCrypto's name:
/// swift-crypto looks for that one, and would take the stand-in, which is made from swift-crypto, for the real thing.
let shims = ["CryptoKit", "TuffCommonCrypto", "Security", "WebKit", "CloudKit", "SQLite3"]
let shimTargets: [Target] = [
    .target(name: "CryptoKit", dependencies: [.product(name: "Crypto", package: "swift-crypto")], path: "Sources/Shims/CryptoKit"),
    .target(name: "TuffCommonCrypto", dependencies: [.product(name: "_CryptoExtras", package: "swift-crypto")], path: "Sources/Shims/TuffCommonCrypto"),
    .target(name: "Security", path: "Sources/Shims/Security"),
    .target(name: "WebKit", path: "Sources/Shims/WebKit"),
    .target(name: "CloudKit", path: "Sources/Shims/CloudKit"),
    .systemLibrary(name: "SQLite3", path: "Sources/Shims/SQLite3"),
]
let packages: [Package.Dependency] = [.package(url: "https://github.com/apple/swift-crypto.git", from: "3.10.0")]
/// Not on Windows yet: they need Apple's Network framework and POSIX files (windows/PLAN.md, phase 7).
let later = ["TorrentEngine", "Shared/Downloads/HTTPTransfer.swift"]
/// Tests that run a page script in WebKit or JavaScriptCore, or a part that isn't there yet.
let laterTests = ["TorrentTests.swift"]
#else
let shims: [String] = []
let shimTargets: [Target] = []
let packages: [Package.Dependency] = []
let later: [String] = []
let laterTests: [String] = []
#endif

/// Extensions run in WebKit's controller, and WebView2 has its own. Only what's about Tuff's own data is wanted.
let extensionsWanted = ["ExtensionBookmarks.swift"]
let extensionsLeft = ((try? FileManager.default.contentsOfDirectory(atPath: Context.packageDirectory + "/Sources/Tuff/Shared/Extensions")) ?? [])
    .filter { !extensionsWanted.contains($0) }.sorted().map { "Shared/Extensions/" + $0 }

let package = Package(
    name: "TuffCore",
    platforms: [.macOS("15.4")],
    dependencies: packages,
    targets: shimTargets + [
        // Named as the Mac app's module is, so the Mac's unit tests run on it as they are (Tests/CoreTests).
        .target(
            name: "Tuff",
            dependencies: shims.map { .byName(name: $0) },
            exclude: later + [
                // iCloud, WebKit's rule lists, and what Apple's frameworks do on their own devices.
                "Shared/Sync/CloudKitDatabase.swift",
                "Shared/Web/ContentBlocker.swift", "Shared/Web/AdvancedContentBlocker.swift",
                "Shared/Web/LoadingBackdrop.swift", "Shared/Web/PageTranslation.swift", "Shared/Web/HTTPSUpgrade.swift",
                "Shared/Reader/ReaderSpeech.swift",
            ] + extensionsLeft,
            swiftSettings: [.swiftLanguageMode(.v5)],
            linkerSettings: ["Crypt32", "Iphlpapi", "Ws2_32"].map { .linkedLibrary($0, .when(platforms: [.windows])) }
        ),
        .executableTarget(name: "tuff-core", dependencies: ["Tuff"], path: "Sources/tuff-core",
                          swiftSettings: [.swiftLanguageMode(.v5)]),
        .testTarget(name: "CoreTests", dependencies: ["Tuff"], exclude: laterTests, swiftSettings: [.swiftLanguageMode(.v5)]),
    ]
)
