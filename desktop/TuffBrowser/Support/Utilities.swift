import WebKit
import CryptoKit
import AppKit
import SwiftUI

// MARK: - Colour helpers

extension NSColor {
    convenience init(hex: String) {
        var s = hex.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.hasPrefix("#") { s.removeFirst() }
        if s.count == 3 { s = s.map { "\($0)\($0)" }.joined() }
        var value: UInt64 = 0
        Scanner(string: s).scanHexInt64(&value)
        self.init(
            srgbRed: CGFloat((value >> 16) & 0xFF) / 255,
            green: CGFloat((value >> 8) & 0xFF) / 255,
            blue: CGFloat(value & 0xFF) / 255,
            alpha: 1
        )
    }

    var hexString: String {
        let c = usingColorSpace(.sRGB) ?? self
        return String(
            format: "#%02X%02X%02X",
            Int(round(c.redComponent * 255)),
            Int(round(c.greenComponent * 255)),
            Int(round(c.blueComponent * 255))
        )
    }

    /// Perceived luminance, 0 (black) … 1 (white).
    var luminance: CGFloat {
        let c = usingColorSpace(.sRGB) ?? self
        return 0.2126 * c.redComponent + 0.7152 * c.greenComponent + 0.0722 * c.blueComponent
    }

    func mixed(with other: NSColor, fraction: CGFloat) -> NSColor {
        let a = usingColorSpace(.sRGB) ?? self
        let b = other.usingColorSpace(.sRGB) ?? other
        let f = max(0, min(1, fraction))
        return NSColor(
            srgbRed: a.redComponent + (b.redComponent - a.redComponent) * f,
            green: a.greenComponent + (b.greenComponent - a.greenComponent) * f,
            blue: a.blueComponent + (b.blueComponent - a.blueComponent) * f,
            alpha: 1
        )
    }

    /// A lively accent derived from a (usually dark, muted) tint.
    var derivedAccent: NSColor {
        let c = usingColorSpace(.sRGB) ?? self
        var h: CGFloat = 0, s: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        c.getHue(&h, saturation: &s, brightness: &b, alpha: &a)
        if s < 0.06 { return NSColor(srgbRed: 0.56, green: 0.62, blue: 0.70, alpha: 1) }
        let dark = luminance < 0.5
        return NSColor(hue: h, saturation: dark ? 0.42 : 0.62, brightness: dark ? 0.78 : 0.52, alpha: 1)
    }
}

extension Color {
    init(hex: String) { self.init(nsColor: NSColor(hex: hex)) }
}

// MARK: - Images

extension NSImage {
    /// `smooth: false` scales with nearest-neighbour, for pixel art.
    func resized(to side: CGFloat, smooth: Bool = true) -> NSImage {
        let size = NSSize(width: side, height: side)
        let image = NSImage(size: size)
        image.lockFocus()
        NSGraphicsContext.current?.imageInterpolation = smooth ? .high : .none
        draw(in: NSRect(origin: .zero, size: size), from: .zero, operation: .copy, fraction: 1)
        image.unlockFocus()
        return image
    }

    var pngData: Data? {
        guard let tiff = tiffRepresentation, let rep = NSBitmapImageRep(data: tiff) else { return nil }
        return rep.representation(using: .png, properties: [:])
    }
}

enum Grain {
    /// A tileable film-grain texture, generated once.
    static let image: NSImage = {
        let side = 192
        var rng = SystemRandomNumberGenerator()
        var pixels = [UInt8](repeating: 0, count: side * side * 4)
        for i in 0..<(side * side) {
            let white = Bool.random(using: &rng)
            let alpha = UInt8.random(in: 0...150, using: &rng)
            let v: UInt8 = white ? alpha : 0 // premultiplied
            pixels[i * 4] = v
            pixels[i * 4 + 1] = v
            pixels[i * 4 + 2] = v
            pixels[i * 4 + 3] = alpha
        }
        let provider = CGDataProvider(data: Data(pixels) as CFData)!
        let cg = CGImage(
            width: side, height: side, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: side * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
            provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent
        )!
        return NSImage(cgImage: cg, size: NSSize(width: side / 2, height: side / 2))
    }()
}

// MARK: - Strings / URLs

extension String {
    var trimmed: String { trimmingCharacters(in: .whitespacesAndNewlines) }

    /// The string as a JavaScript string literal that is safe inside an HTML `<script>`
    /// element: `<` and `>` are escaped, so no `</script>`, `<!--` or `<script` in the text can
    /// change how the HTML parser reads the script (`<!--` and then `<script` keep it from ever
    /// ending), and U+2028 / U+2029 are escaped for older JavaScript.
    var scriptStringLiteral: String {
        guard let data = try? JSONSerialization.data(withJSONObject: [self]),
              let array = String(data: data, encoding: .utf8),
              array.count >= 2 else {
            return "\"\""
        }
        return String(array.dropFirst().dropLast())
            .replacingOccurrences(of: "<", with: "\\u003c")
            .replacingOccurrences(of: ">", with: "\\u003e")
            .replacingOccurrences(of: "\u{2028}", with: "\\u2028")
            .replacingOccurrences(of: "\u{2029}", with: "\\u2029")
    }
}

extension URL {
    /// Host without a leading "www.", or the filename for local `file://` URLs.
    var displayHost: String {
        if isFileURL { return lastPathComponent.isEmpty ? path : lastPathComponent }
        guard let host = host(percentEncoded: false), !host.isEmpty else { return absoluteString }
        return host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
    }

    /// This Mac itself (localhost, 127.x.x.x, ::1), which browsers trust over plain http.
    var isLoopback: Bool {
        guard let host = host(percentEncoded: false)?.lowercased() else { return false }
        return host == "localhost" || host.hasSuffix(".localhost") || host == "::1" || host == "[::1]"
            || host.hasPrefix("127.") && host.split(separator: ".").count == 4
    }

    /// Splits the host into a dim prefix (subdomains) and the emphasised registrable part.
    var hostParts: (prefix: String, domain: String) {
        let host = displayHost
        let labels = host.split(separator: ".").map(String.init)
        guard labels.count > 2, !labels.allSatisfy({ Int($0) != nil }) else { return ("", host) }
        var keep = 2
        let last = labels[labels.count - 1], second = labels[labels.count - 2]
        if last.count == 2, second.count <= 3, labels.count > 3 || ["co", "com", "org", "net", "ac", "gov"].contains(second) {
            keep = min(3, labels.count)
        }
        if labels.count <= keep { return ("", host) }
        let prefix = labels.dropLast(keep).joined(separator: ".") + "."
        let domain = labels.suffix(keep).joined(separator: ".")
        return (prefix, domain)
    }
}

enum Paths {
    /// Debug builds keep a profile of their own, apart from the Release one.
    #if DEBUG
    private static let folderName = "TuffBrowser Debug"
    #else
    private static let folderName = "TuffBrowser"
    #endif

    /// Set for automated test runs (debug builds only): everything goes in this folder.
    static let testDataDirectory: URL? = {
        #if DEBUG
        if WebAppMode.isActive { return nil }
        if let override = ProcessInfo.processInfo.environment["TUFF_DATA_DIR"] {
            return URL(fileURLWithPath: override, isDirectory: true)
        }
        #endif
        return nil
    }()

    static let appSupport: URL = {
        // A web app keeps everything in a folder of its own inside Tuff's (`WebAppMode`).
        if let app = WebAppMode.current {
            try? FileManager.default.createDirectory(at: app.dataDir, withIntermediateDirectories: true)
            return app.dataDir
        }
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let dir = testDataDirectory ?? base.appendingPathComponent(folderName, isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }()

    static let caches: URL = {
        if let app = WebAppMode.current {
            let dir = app.dataDir.appendingPathComponent("Caches", isDirectory: true)
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            return dir
        }
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        let dir = base.appendingPathComponent(folderName, isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }()
}

/// Where WebKit keeps cookies, site storage and extension storage. Normally WebKit's default
/// store for this app; a test run (TUFF_DATA_DIR) gets its own, so it can't touch the real one.
enum DataStores {
    private static let testIdentifier: UUID? = Paths.testDataDirectory.map { dir in
        let digest = Array(SHA256.hash(data: Data(dir.standardizedFileURL.path.utf8)))
        return UUID(uuid: (digest[0], digest[1], digest[2], digest[3], digest[4], digest[5], digest[6], digest[7],
                           digest[8], digest[9], digest[10], digest[11], digest[12], digest[13], digest[14], digest[15]))
    }

    static let website: WKWebsiteDataStore = testIdentifier.map { WKWebsiteDataStore(forIdentifier: $0) } ?? .default()

    private static var profileStores: [UUID: WKWebsiteDataStore] = [:]

    /// A profile's own store: cookies, logins and site storage kept apart from every other
    /// profile's. In a test run the identifier is mixed with the test's, so it stays separate.
    static func store(forProfile id: UUID) -> WKWebsiteDataStore {
        if let store = profileStores[id] { return store }
        let store = WKWebsiteDataStore(forIdentifier: identifier(forProfile: id))
        profileStores[id] = store
        return store
    }

    private static func identifier(forProfile id: UUID) -> UUID {
        guard let testIdentifier else { return id }
        let digest = Array(SHA256.hash(data: Data((testIdentifier.uuidString + id.uuidString).utf8)))
        return UUID(uuid: (digest[0], digest[1], digest[2], digest[3], digest[4], digest[5], digest[6], digest[7],
                           digest[8], digest[9], digest[10], digest[11], digest[12], digest[13], digest[14], digest[15]))
    }

    /// Deletes a profile's store from disk. WebKit refuses while a web view still uses it, so
    /// this waits until the profile's tabs have gone.
    static func removeStore(forProfile id: UUID, attempts: Int = 5) {
        if let store = profileStores.removeValue(forKey: id) {
            DownloadManager.shared.releaseHelpers { $0 === store }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
            WKWebsiteDataStore.remove(forIdentifier: identifier(forProfile: id)) { error in
                guard error != nil, attempts > 1 else { return }
                DispatchQueue.main.async { removeStore(forProfile: id, attempts: attempts - 1) }
            }
        }
    }

    /// Every store in use: the shared one and each profile's own.
    static var all: [WKWebsiteDataStore] {
        var stores = [website]
        for profile in BrowserState.shared.profiles where !stores.contains(where: { $0 === profile.dataStore }) {
            stores.append(profile.dataStore)
        }
        return stores
    }

    /// The stores of open Incognito windows (each lives only as long as its window).
    static var incognito: [WKWebsiteDataStore] {
        BrowserState.all.filter(\.isPrivate).flatMap { $0.profiles.map(\.dataStore) }
    }

    static var allIncludingIncognito: [WKWebsiteDataStore] { all + incognito }

    static func extensionControllerConfiguration() -> WKWebExtensionController.Configuration {
        let configuration = testIdentifier.map { WKWebExtensionController.Configuration(identifier: $0) } ?? .default()
        WebCryptoKey.attach(to: configuration.defaultWebsiteDataStore)
        return configuration
    }
}

/// Coalesces bursts of calls into one, on the main queue.
final class Debouncer {
    private var work: DispatchWorkItem?
    private var firstSchedule: Date?
    private let delay: TimeInterval
    private let maximumWait: TimeInterval?
    init(delay: TimeInterval, maximumWait: TimeInterval? = nil) {
        self.delay = delay
        self.maximumWait = maximumWait
    }

    func schedule(_ block: @escaping () -> Void) {
        let now = Date()
        let first = firstSchedule ?? now
        firstSchedule = first
        work?.cancel()
        let item = DispatchWorkItem { [weak self] in
            self?.work = nil
            self?.firstSchedule = nil
            block()
        }
        work = item
        let wait = maximumWait.map { min(delay, max(0, first.timeIntervalSince(now) + $0)) } ?? delay
        DispatchQueue.main.asyncAfter(deadline: .now() + wait, execute: item)
    }

    func cancel() {
        work?.cancel()
        work = nil
        firstSchedule = nil
    }
}

// MARK: - SwiftUI building blocks

struct VisualEffect: NSViewRepresentable {
    var material: NSVisualEffectView.Material = .underWindowBackground
    var blending: NSVisualEffectView.BlendingMode = .behindWindow

    func makeNSView(context: Context) -> NSVisualEffectView {
        let v = NSVisualEffectView()
        v.state = .active
        return v
    }

    func updateNSView(_ v: NSVisualEffectView, context: Context) {
        v.material = material
        v.blendingMode = blending
    }
}

/// The drop shadow of a rounded rectangle, drawn from its outline.
///
/// SwiftUI's `.shadow` is derived from whatever the view contains. Around a card that holds a
/// web view (or a blurred backdrop) that means the render server re-derives the shadow from
/// live pixels on every frame the card redraws or moves. A solid card's shadow is simply the
/// shadow of its outline, so this draws that, once, from a path — the same shadow for none of
/// the per-frame work. Put it behind the card with `.background`; see `CardShadow`.
struct OutlineShadow: NSViewRepresentable {
    var cornerRadius: CGFloat
    var opacity: Double
    var radius: CGFloat
    var x: CGFloat = 0
    var y: CGFloat = 0
    /// Only outside the outline: for a see-through card (a blurred material), which would
    /// otherwise show — and blur — its own shadow through itself.
    var hollow = false

    func makeNSView(context: Context) -> ShadowView { ShadowView() }

    func updateNSView(_ view: ShadowView, context: Context) {
        view.cornerRadius = cornerRadius
        view.hollowReach = hollow ? radius * 3 + abs(x) + abs(y) : nil
        guard let layer = view.layer else { return }
        layer.shadowColor = NSColor.black.withAlphaComponent(opacity).cgColor
        layer.shadowOpacity = 1
        layer.shadowRadius = radius
        // SwiftUI's y grows downwards; a layer's grows upwards.
        layer.shadowOffset = CGSize(width: x, height: -y)
    }

    final class ShadowView: NSView {
        var cornerRadius: CGFloat = 0 { didSet { if cornerRadius != oldValue { updatePath() } } }
        /// How far the shadow can reach past the outline, when its inside is cut away; nil for
        /// a solid shadow.
        var hollowReach: CGFloat? { didSet { if hollowReach != oldValue { updatePath() } } }

        override init(frame frameRect: NSRect) {
            super.init(frame: frameRect)
            wantsLayer = true
            layer?.masksToBounds = false
        }

        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func layout() {
            super.layout()
            updatePath()
        }

        override func setFrameSize(_ newSize: NSSize) {
            super.setFrameSize(newSize)
            updatePath()
        }

        /// Follows the view's size without animating on its own, so it stays in step with
        /// whatever is animating the card.
        private func updatePath() {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            let outline = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous).path(in: bounds).cgPath
            layer?.shadowPath = outline
            if let reach = hollowReach {
                // Everything around the card, and nothing inside it.
                let mask = (layer?.mask as? CAShapeLayer) ?? CAShapeLayer()
                let path = CGMutablePath()
                path.addRect(bounds.insetBy(dx: -reach, dy: -reach))
                path.addPath(outline)
                mask.path = path
                mask.fillRule = .evenOdd
                mask.frame = bounds
                layer?.mask = mask
            } else {
                layer?.mask = nil
            }
            CATransaction.commit()
        }
    }
}

/// The shadow under a card, always drawn from its outline (`OutlineShadow`) rather than from live
/// pixels. When the card isn't `solid` (e.g., an empty card or see-through loading backdrop), the
/// shadow is masked to the outside of the outline (`hollow`) so it never shows through the card.
struct CardShadow: ViewModifier {
    var cornerRadius: CGFloat
    var opacity: Double
    var radius: CGFloat
    var x: CGFloat = 0
    var y: CGFloat = 0
    var solid = true
    /// No shadow at all (the Seamless background's flat page).
    var enabled = true
    /// Drawn only outside the outline, for a card with a see-through material (see
    /// `OutlineShadow.hollow`). Keeps the shadow off the live backdrop, which `.shadow` isn't.
    var hollow = false

    func body(content: Content) -> some View {
        // Keep `content` in one unconditional branch so changing `enabled` or `solid` (such as
        // `awaitingFirstPaint` clearing on first paint, or toggling Seamless) never changes the
        // wrapped subtree's structural identity and tears down `WebStackView` / `PageLoadIndicator`.
        content.background {
            if enabled {
                OutlineShadow(
                    cornerRadius: cornerRadius, opacity: opacity, radius: radius,
                    x: x, y: y, hollow: hollow || !solid
                )
            }
        }
    }
}

/// Empty area that drags the window, and zooms on double-click, like a title bar.
struct WindowDragArea: NSViewRepresentable {
    final class DragView: NSView {
        override func mouseDown(with event: NSEvent) {
            if event.clickCount == 2 {
                window?.performZoom(nil)
            } else {
                window?.performDrag(with: event)
            }
        }
    }

    func makeNSView(context: Context) -> DragView { DragView() }
    func updateNSView(_ nsView: DragView, context: Context) {}
}

/// Ref-counted lock that temporarily sets `window.isMovable = false` while the pointer is over
/// an interactive view inside the title bar (such as a horizontal tab or hold-for-menu button),
/// so WindowServer and AppKit don't steal drags to move the window. Restores the original
/// `isMovable` state once every token for that window is released.
@MainActor
final class WindowMoveLock {
    static let shared = WindowMoveLock()

    @MainActor
    private final class Entry {
        weak var window: NSWindow?
        let wasMovable: Bool
        var tokens: [ObjectIdentifier: () -> Bool] = [:]

        init(window: NSWindow) {
            self.window = window
            self.wasMovable = window.isMovable
        }
    }

    private var entries: [ObjectIdentifier: Entry] = [:]

    func acquire(token: AnyObject, for window: NSWindow, isValid: @escaping () -> Bool = { true }) {
        let winID = ObjectIdentifier(window)
        let entry: Entry
        if let existing = entries[winID], existing.window === window {
            entry = existing
        } else {
            entry = Entry(window: window)
            entries[winID] = entry
        }
        let wasEmpty = entry.tokens.isEmpty
        entry.tokens[ObjectIdentifier(token)] = isValid
        if wasEmpty {
            window.isMovable = false
        }
    }

    func release(token: AnyObject, for window: NSWindow?) {
        let tokenID = ObjectIdentifier(token)
        if let window {
            let winID = ObjectIdentifier(window)
            guard let entry = entries[winID] else { return }
            if entry.tokens.removeValue(forKey: tokenID) != nil, entry.tokens.isEmpty {
                entries.removeValue(forKey: winID)
                entry.window?.isMovable = entry.wasMovable
            }
            return
        }
        for (winID, entry) in Array(entries) {
            if entry.tokens.removeValue(forKey: tokenID) != nil, entry.tokens.isEmpty {
                entries.removeValue(forKey: winID)
                entry.window?.isMovable = entry.wasMovable
            }
        }
    }

    /// Drops any tokens whose views are no longer under the pointer (e.g. if AppKit skipped
    /// `mouseExited` when an `NSDraggingSession` finished elsewhere).
    func recheck() {
        for (winID, entry) in Array(entries) {
            entry.tokens = entry.tokens.filter { $0.value() }
            if entry.tokens.isEmpty {
                entries.removeValue(forKey: winID)
                entry.window?.isMovable = entry.wasMovable
            }
        }
    }
}

extension View {
    /// Stops WindowServer and AppKit from turning a drag over this view into a window move
    /// when the view sits in the window's title bar region.
    func preventWindowDrag() -> some View {
        background(PreventWindowDragArea())
    }
}

private struct PreventWindowDragArea: NSViewRepresentable {
    final class TrackerView: NSView {
        private let lockToken = NSObject()
        private weak var pinnedWindow: NSWindow?

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func updateTrackingAreas() {
            super.updateTrackingAreas()
            for area in trackingAreas { removeTrackingArea(area) }
            addTrackingArea(NSTrackingArea(
                rect: .zero,
                options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                owner: self
            ))
            syncWithPointer()
        }

        override func mouseEntered(with event: NSEvent) {
            pin()
        }

        override func mouseExited(with event: NSEvent) {
            unpin()
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if window !== pinnedWindow { unpin() }
            if window != nil { syncWithPointer() }
        }

        deinit {
            let token = lockToken
            let win = pinnedWindow
            if win != nil {
                Task { @MainActor in WindowMoveLock.shared.release(token: token, for: win) }
            }
        }

        private var isPointerInside: Bool {
            guard let window else { return false }
            let visible = bounds.intersection(visibleRect)
            guard !visible.isEmpty else { return false }
            return visible.contains(convert(window.mouseLocationOutsideOfEventStream, from: nil))
        }

        private func pin() {
            guard let window else { return }
            if let existing = pinnedWindow, existing !== window {
                WindowMoveLock.shared.release(token: lockToken, for: existing)
            }
            pinnedWindow = window
            WindowMoveLock.shared.acquire(token: lockToken, for: window) { [weak self] in
                guard let self else { return false }
                if !self.isPointerInside {
                    self.pinnedWindow = nil
                    return false
                }
                return true
            }
        }

        private func unpin() {
            guard let window = pinnedWindow else { return }
            pinnedWindow = nil
            WindowMoveLock.shared.release(token: lockToken, for: window)
        }

        private func syncWithPointer() {
            if isPointerInside {
                pin()
            } else {
                unpin()
            }
        }
    }

    func makeNSView(context: Context) -> TrackerView { TrackerView() }
    func updateNSView(_ nsView: TrackerView, context: Context) {}
}

/// Small icon button with a soft hover plate and a press squish.
struct IconButton: View {
    let symbol: String
    var size: CGFloat = 14
    var weight: Font.Weight = .medium
    var side: CGFloat = 28
    var help: String = ""
    var disabled = false
    let action: () -> Void

    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: size, weight: weight))
                .foregroundStyle(.primary.opacity(disabled ? 0.25 : (hovering ? 0.95 : 0.62)))
                .frame(width: side, height: side)
                .background(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(.primary.opacity(hovering && !disabled ? 0.1 : 0))
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(SquishButtonStyle())
        .disabled(disabled)
        .onHover { hovering = $0 }
        .animation(.easeOut(duration: 0.15), value: hovering)
        .help(help)
        .accessibilityLabel(Text(Self.accessibleName(help: help, symbol: symbol)))
    }

    /// What VoiceOver reads for an icon-only button: its tooltip without the shortcut
    /// ("Copy Link  ⇧⌘C" → "Copy Link"), or failing that, a name made from its symbol.
    static func accessibleName(help: String, symbol: String) -> String {
        let name = help.components(separatedBy: "  ").first?.trimmed ?? ""
        if !name.isEmpty { return name }
        let words = symbol.split(separator: ".").filter { !["fill", "circle", "square", "badge"].contains($0) }
        return words.joined(separator: " ").capitalizedFirst
    }
}

struct SquishButtonStyle: ButtonStyle {
    var scale: CGFloat = 0.92
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? scale : 1)
            .animation(.spring(response: 0.22, dampingFraction: 0.6), value: configuration.isPressed)
    }
}

extension View {
    /// Runs `action` when the middle mouse button is pressed and released over this view.
    /// SwiftUI has no gesture for it, so one app-wide event monitor (`MiddleClickRouter`) finds
    /// the view under the pointer by its real frame in the window.
    func onMiddleClick(perform action: @escaping () -> Void) -> some View {
        modifier(MiddleClickModifier(action: action))
    }
}

private struct MiddleClickModifier: ViewModifier {
    let action: () -> Void
    @State private var target = MiddleClickTarget()

    func body(content: Content) -> some View {
        content
            .background(MiddleClickAnchor(target: target, action: action))
            .onHover { target.hovered = $0 }
            .onAppear { MiddleClickRouter.shared.add(target) }
            .onDisappear {
                target.hovered = false
                MiddleClickRouter.shared.remove(target)
            }
    }
}

/// One view that takes middle clicks: what it does, and an AppKit view filling it, which says
/// where it is in its window (clipped by any scroll view it is in).
private final class MiddleClickTarget {
    var action: (() -> Void)?
    var hovered = false
    weak var anchor: NSView?

    /// Whether a mouse event's point is on the visible part of the view.
    func contains(_ event: NSEvent) -> Bool {
        guard let anchor, let inWindow = point(of: event) else { return false }
        // `visibleRect` can reach past the bounds (views don't clip to them by default), so
        // it only trims the bounds to what an enclosing scroll view shows.
        return anchor.bounds.intersection(anchor.visibleRect).contains(anchor.convert(inWindow, from: nil))
    }

    /// Whether nothing of the window's covers the view at the event's point (the command bar's
    /// dimmed backdrop, a card): the window's own hit test there lands in the scroll view the
    /// view is in. A view outside any scroll view can't be checked this way.
    func isUncovered(at event: NSEvent) -> Bool {
        guard let anchor, let scrollView = anchor.enclosingScrollView, let window = anchor.window,
              let inWindow = point(of: event), let root = window.contentView?.superview ?? window.contentView,
              let hit = root.hitTest(root.convert(inWindow, from: nil)) else { return false }
        return hit === scrollView || hit.isDescendant(of: scrollView)
    }

    /// The event's point in the view's window, or nil when it happened in another window.
    private func point(of event: NSEvent) -> NSPoint? {
        guard let window = anchor?.window else { return nil }
        if let eventWindow = event.window { return eventWindow === window ? event.locationInWindow : nil }
        // An event with no window (posted from a CGEvent) is in screen coordinates.
        return window.convertPoint(fromScreen: event.locationInWindow)
    }
}

private struct MiddleClickAnchor: NSViewRepresentable {
    let target: MiddleClickTarget
    let action: () -> Void

    /// Takes no clicks of its own; it is only there to be measured.
    final class AnchorView: NSView {
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }

    func makeNSView(context: Context) -> AnchorView {
        let view = AnchorView()
        target.anchor = view
        target.action = action
        return view
    }

    func updateNSView(_ view: AnchorView, context: Context) {
        target.anchor = view
        target.action = action
    }
}

/// Routes middle clicks to the `onMiddleClick` view under the pointer.
///
/// SwiftUI's hover alone isn't enough to say which that is: it only changes when the mouse
/// moves. After a middle click closes a tab, the row below slides up under a still pointer
/// without being told, so the next middle click (closing tabs one after another, as in Chrome)
/// went nowhere; and a row that slid away from the pointer still thought it was hovered. So a
/// view counts only when the pointer is on its visible frame, and either SwiftUI says it is
/// hovered or nothing else of the window's is drawn over it there.
private final class MiddleClickRouter {
    static let shared = MiddleClickRouter()
    private struct Entry { weak var target: MiddleClickTarget? }
    private var targets: [ObjectIdentifier: Entry] = [:]
    private var monitor: Any?
    /// The view the button went down on; a release over the same view is a click.
    private weak var pressed: MiddleClickTarget?

    func add(_ target: MiddleClickTarget) {
        targets[ObjectIdentifier(target)] = Entry(target: target)
        guard monitor == nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.otherMouseDown, .otherMouseUp]) { [weak self] event in
            self?.handle(event) ?? event
        }
    }

    func remove(_ target: MiddleClickTarget) {
        targets.removeValue(forKey: ObjectIdentifier(target))
    }

    /// Returns nil to swallow the event.
    private func handle(_ event: NSEvent) -> NSEvent? {
        guard event.buttonNumber == 2 else { return event }
        if event.type == .otherMouseDown {
            pressed = target(at: event)
            return pressed == nil ? event : nil
        }
        guard let down = pressed else { return event }
        pressed = nil
        guard target(at: event) === down else { return nil }
        down.action?()
        return nil
    }

    private func target(at event: NSEvent) -> MiddleClickTarget? {
        var live: [MiddleClickTarget] = []
        var stale: [ObjectIdentifier] = []
        for (key, entry) in targets {
            if let target = entry.target {
                if target.contains(event) { live.append(target) }
            } else {
                stale.append(key)
            }
        }
        for key in stale { targets.removeValue(forKey: key) }
        return live.first(where: \.hovered) ?? live.first { $0.isUncovered(at: event) }
    }
}

/// Text to look for in a great many others, compared byte for byte.
///
/// `String.contains` goes through Foundation's general search, a few microseconds each time:
/// looking through 20,000 pages of history for what was typed took 70–150 ms a keystroke. Both
/// sides must already be in the same case (and the same Unicode form, as text that has only
/// been lowercased is).
struct ByteNeedle {
    private let bytes: ContiguousArray<UInt8>
    private let isASCII: Bool

    init(_ text: String) {
        let arr = ContiguousArray(text.utf8)
        bytes = arr
        isASCII = arr.allSatisfy { $0 < 0x80 }
    }

    var isEmpty: Bool { bytes.isEmpty }

    @inline(__always)
    private static func asciiLower(_ b: UInt8) -> UInt8 {
        (b >= 65 && b <= 90) ? (b &+ 32) : b
    }

    func isIn(_ text: String) -> Bool {
        if bytes.isEmpty { return true }
        let found = text.utf8.withContiguousStorageIfAvailable { hay -> Bool in
            guard hay.count >= bytes.count, let base = hay.baseAddress else { return false }
            return bytes.withUnsafeBufferPointer { needle in
                memmem(base, hay.count, needle.baseAddress, needle.count) != nil
            }
        }
        // Text that isn't stored as UTF-8 (bridged from Objective-C): the slow way.
        return found ?? text.contains(String(decoding: bytes, as: UTF8.self))
    }

    func isPrefix(of text: String) -> Bool {
        if bytes.isEmpty { return true }
        let found = text.utf8.withContiguousStorageIfAvailable { hay -> Bool in
            guard hay.count >= bytes.count, let base = hay.baseAddress else { return false }
            return bytes.withUnsafeBufferPointer { needle in
                memcmp(base, needle.baseAddress, needle.count) == 0
            }
        }
        return found ?? text.hasPrefix(String(decoding: bytes, as: UTF8.self))
    }

    /// Case-insensitive substring check assuming the needle itself is already lowercased.
    /// Scans UTF-8 bytes directly without allocating a lowercased copy of `text`.
    func isInCaseInsensitive(_ text: String) -> Bool {
        if bytes.isEmpty { return true }
        guard isASCII else { return isIn(text.lowercased()) }
        let found = text.utf8.withContiguousStorageIfAvailable { hay -> Bool in
            isInASCIIFolded(hay)
        }
        return found ?? isIn(text.lowercased())
    }

    /// Case-insensitive prefix check assuming the needle itself is already lowercased.
    func isPrefixCaseInsensitive(of text: String) -> Bool {
        if bytes.isEmpty { return true }
        guard isASCII else { return isPrefix(of: text.lowercased()) }
        let found = text.utf8.withContiguousStorageIfAvailable { hay -> Bool in
            isPrefixASCIIFolded(hay)
        }
        return found ?? isPrefix(of: text.lowercased())
    }

    func isInASCIIFolded(_ hay: UnsafeBufferPointer<UInt8>) -> Bool {
        let nCount = bytes.count
        if nCount == 0 { return true }
        guard hay.count >= nCount, let hBase = hay.baseAddress else { return false }
        return bytes.withUnsafeBufferPointer { needle -> Bool in
            guard let nBase = needle.baseAddress else { return false }
            let first = nBase[0]
            let limit = hay.count - nCount
            var i = 0
            while i <= limit {
                if Self.asciiLower(hBase[i]) == first {
                    var j = 1
                    while j < nCount && Self.asciiLower(hBase[i &+ j]) == nBase[j] { j &+= 1 }
                    if j == nCount { return true }
                }
                i &+= 1
            }
            return false
        }
    }

    func isPrefixASCIIFolded(_ hay: UnsafeBufferPointer<UInt8>) -> Bool {
        let nCount = bytes.count
        if nCount == 0 { return true }
        guard hay.count >= nCount, let hBase = hay.baseAddress else { return false }
        return bytes.withUnsafeBufferPointer { needle -> Bool in
            guard let nBase = needle.baseAddress else { return false }
            for i in 0..<nCount {
                if Self.asciiLower(hBase[i]) != nBase[i] { return false }
            }
            return true
        }
    }

    /// Matches `isPrefix` / `isIn` against the display host portion of an HTTP(S) URL string
    /// (after `://` and optional `www.`, before `/`, `:`, `?`, `#`) without allocating.
    func matchDisplayHost(of url: URL) -> (isPrefix: Bool, isIn: Bool) {
        if bytes.isEmpty { return (true, true) }
        guard isASCII, !url.isFileURL else {
            let host = url.displayHost.lowercased()
            let prefix = isPrefix(of: host)
            return (prefix, prefix || isIn(host))
        }
        let raw = url.absoluteString
        let matched = raw.utf8.withContiguousStorageIfAvailable { buf -> (Bool, Bool)? in
            guard let slice = Self.displayHostSlice(in: buf) else { return nil }
            let prefix = isPrefixASCIIFolded(slice)
            return (prefix, prefix || isInASCIIFolded(slice))
        } ?? nil
        if let matched { return matched }
        let host = url.displayHost.lowercased()
        let prefix = isPrefix(of: host)
        return (prefix, prefix || isIn(host))
    }

    /// Exact case-insensitive equality against a lowercased `displayHost`.
    static func matchesDisplayHost(_ lowercasedHost: String, of url: URL) -> Bool {
        guard !url.isFileURL, lowercasedHost.utf8.allSatisfy({ $0 < 0x80 }) else {
            return url.displayHost.lowercased() == lowercasedHost
        }
        let raw = url.absoluteString
        let fast = raw.utf8.withContiguousStorageIfAvailable { buf -> Bool? in
            guard let slice = displayHostSlice(in: buf) else { return nil }
            return lowercasedHost.utf8.withContiguousStorageIfAvailable { target -> Bool in
                guard slice.count == target.count,
                      let sBase = slice.baseAddress, let tBase = target.baseAddress else { return false }
                for i in 0..<slice.count {
                    if asciiLower(sBase[i]) != tBase[i] { return false }
                }
                return true
            }
        } ?? nil
        return fast ?? (url.displayHost.lowercased() == lowercasedHost)
    }

    private static func displayHostSlice(in buf: UnsafeBufferPointer<UInt8>) -> UnsafeBufferPointer<UInt8>? {
        guard let base = buf.baseAddress else { return nil }
        let count = buf.count
        var i = 0
        while i + 2 < count {
            if base[i] == 0x3A && base[i + 1] == 0x2F && base[i + 2] == 0x2F { // "://"
                var start = i + 3
                var end = start
                while end < count {
                    let c = base[end]
                    if c == 0x2F || c == 0x3A || c == 0x3F || c == 0x23 { break } // / : ? #
                    if c == 0x25 || c == 0x40 || c >= 0x80 { return nil } // percent-encoded, userinfo, or non-ASCII: fall back
                    end += 1
                }
                if end - start > 4,
                   asciiLower(base[start]) == 0x77,
                   asciiLower(base[start + 1]) == 0x77,
                   asciiLower(base[start + 2]) == 0x77,
                   base[start + 3] == 0x2E { // "www."
                    start += 4
                }
                guard end > start else { return nil }
                return UnsafeBufferPointer(start: base + start, count: end - start)
            }
            i += 1
        }
        return nil
    }
}

/// The app's animations, at the pace the user picked (Settings → Animations, `apply`). Stored, not
/// computed from `AppSettings`, so views that use them don't start observing the settings.
enum Motion {
    private(set) static var snappy = Animation.spring(response: 0.3, dampingFraction: 0.82)
    private(set) static var smooth = Animation.spring(response: 0.42, dampingFraction: 0.88)
    private(set) static var quick = Animation.easeOut(duration: 0.16)
    /// Docking / undocking the sidebar: fast and decisive, with just enough give to feel physical.
    private(set) static var sidebar = Animation.spring(response: 0.27, dampingFraction: 0.86)
    /// How much longer than normal everything takes (`AnimationSpeed`).
    private(set) static var pace: Double = 1

    /// A duration for AppKit or Core Animation, at the user's pace.
    static func duration(_ seconds: Double) -> Double { seconds * pace }

    static func apply(_ general: GeneralSettings) {
        pace = general.animationSpeed.durationScale
        let bounce = general.animationBounce
        snappy = .spring(response: 0.3 * pace, dampingFraction: bounce.damping(0.82))
        smooth = .spring(response: 0.42 * pace, dampingFraction: bounce.damping(0.88))
        quick = .easeOut(duration: 0.16 * pace)
        sidebar = .spring(response: 0.27 * pace, dampingFraction: bounce.damping(0.86))
    }
}
