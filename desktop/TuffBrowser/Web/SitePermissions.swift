import AppKit
import Observation
import SwiftUI
import WebKit

enum SitePermissionKind: String, Codable, CaseIterable {
    case camera, microphone, cameraAndMicrophone, location, notifications, midi
    /// Sharing the screen or a window (`getDisplayMedia`). Asked every time, never remembered,
    /// as in Chrome and Safari.
    case screen

    init(_ type: WKMediaCaptureType) {
        switch type {
        case .camera: self = .camera
        case .microphone: self = .microphone
        default: self = .cameraAndMicrophone
        }
    }

    var label: String {
        switch self {
        case .camera: "Camera"
        case .microphone: "Microphone"
        case .cameraAndMicrophone: "Camera & Microphone"
        case .location: "Location"
        case .notifications: "Notifications"
        case .midi: "MIDI Instruments"
        case .screen: "Screen Sharing"
        }
    }

    /// What the card says the site wants, after its name: "wants to use your camera".
    var request: String {
        switch self {
        case .camera: "wants to use your camera"
        case .microphone: "wants to use your microphone"
        case .cameraAndMicrophone: "wants to use your camera and microphone"
        case .location: "wants to know your location"
        case .notifications: "wants to send you notifications"
        case .midi: "wants to use your MIDI instruments and change what’s stored in them"
        case .screen: "wants to see your screen"
        }
    }

    /// The chips on the card, one per thing asked for.
    var chips: [(symbol: String, label: String)] {
        switch self {
        case .camera: [("video.fill", "Camera")]
        case .microphone: [("mic.fill", "Microphone")]
        case .cameraAndMicrophone: [("video.fill", "Camera"), ("mic.fill", "Microphone")]
        case .location: [("location.fill", "Location")]
        case .notifications: [("bell.badge.fill", "Notifications")]
        case .midi: [("pianokeys", "MIDI instruments")]
        case .screen: [("display", "Screen or window")]
        }
    }

    var symbols: [String] { chips.map(\.symbol) }

    /// The permissions a site's settings list, each set on its own. Camera and microphone
    /// requested together are answered for both (`SitePermissions.record`).
    static let perSite: [SitePermissionKind] = [.camera, .microphone, .location, .notifications, .midi]

    /// The two answers a camera-and-microphone request is kept as.
    var parts: [SitePermissionKind] { self == .cameraAndMicrophone ? [.camera, .microphone] : [self] }

    /// Whether an answer can be kept. Screen sharing is asked for each time.
    var isRemembered: Bool { self != .screen }
}

/// What a site may do for one permission: ask each time, or always allow or deny.
enum PermissionSetting: String, CaseIterable, Identifiable {
    case ask, allow, deny
    var id: String { rawValue }

    init(_ granted: Bool?) {
        self = granted.map { $0 ? .allow : .deny } ?? .ask
    }

    var label: String {
        switch self {
        case .ask: "Ask"
        case .allow: "Allow"
        case .deny: "Deny"
        }
    }
}

/// A site's pending request, shown as a card over its tab.
struct PermissionRequest: Identifiable {
    let id = UUID()
    /// What the card names; the answer is kept for the request's origin (`SitePermissions`).
    let host: String
    let kind: SitePermissionKind
    /// The tab's page origin (scheme, host and port) when it was asked: the card goes away
    /// unanswered once the page moves to another origin, even on the same host.
    var pageOrigin: String? = nil
    /// `granted` is nil when the request goes away unanswered (tab closed, page navigated).
    let respond: (_ granted: Bool?, _ remember: Bool) -> Void
}

/// Camera, microphone, location and notification answers, per origin (scheme, host and port:
/// allowing https://example.com doesn't allow http://example.com or another port) and per profile.
/// Remembered ones are saved; the rest last until Tuff quits.
///
/// Incognito keeps its own answers in memory only, dropped when the last Incognito window
/// closes. It inherits "Don't Allow" from normal windows but not "Allow", as in Chrome.
@Observable
final class SitePermissions {
    struct Entry: Codable, Identifiable, Hashable {
        /// `scheme://host[:port]`. Saved under "host": entries from before origins were bare
        /// host names, read back as https on the default port.
        var origin: String
        var kind: SitePermissionKind
        var granted: Bool
        /// The profile this answer belongs to, or nil for global / extension-set / pre-profile entries.
        var profileID: UUID? = nil
        var id: String { Self.key(origin: origin, kind: kind, profileID: profileID) }

        /// The host alone for an https origin on the default port, else the whole origin.
        var displayName: String { SitePermissions.displayName(origin) }

        static func key(origin: String, kind: SitePermissionKind, profileID: UUID?) -> String {
            if let profileID { return "\(profileID.uuidString)|\(origin)|\(kind.rawValue)" }
            return "\(origin)|\(kind.rawValue)"
        }

        enum CodingKeys: String, CodingKey { case origin = "host", kind, granted, profileID }
    }

    static let shared = SitePermissions()

    private(set) var saved: [Entry] = []
    /// Answers given without "Remember", until Tuff quits. Observed, so a site's settings show them.
    private var session: [String: Bool] = [:]
    private var incognitoSession: [String: Bool] = [:]
    @ObservationIgnored private let file: URL

    init(file: URL = Paths.appSupport.appendingPathComponent("site-permissions.json")) {
        self.file = file
        guard var list = DataFile.loadList(Entry.self, from: file).value else { return }
        // Bare hosts first, so an old camera + microphone answer is compared with answers of the
        // same site below, whichever form they were saved in.
        for index in list.indices where !list[index].origin.contains("://") {
            list[index].origin = "https://" + list[index].origin.lowercased()
        }
        var migrated = false
        for entry in list {
            // Camera + microphone used to be one answer; each is now set on its own.
            if entry.kind == .cameraAndMicrophone {
                migrated = true
                for part in entry.kind.parts
                where !list.contains(where: { $0.origin == entry.origin && $0.kind == part && $0.profileID == entry.profileID })
                    && !saved.contains(where: { $0.origin == entry.origin && $0.kind == part && $0.profileID == entry.profileID }) {
                    saved.append(Entry(origin: entry.origin, kind: part, granted: entry.granted, profileID: entry.profileID))
                }
                continue
            }
            saved.append(entry)
        }
        if migrated {
            sort()
            save()
        }
    }

    /// Permissions saved before per-profile storage belong to the original profile.
    /// Wildcard rules (set by extensions via `contentSettings`) stay global.
    func adoptLegacyEntries(profileID: UUID) {
        var changed = false
        var updated: [Entry] = []
        updated.reserveCapacity(saved.count)
        let ownedKeys = Set(saved.filter { $0.profileID == profileID }.map(\.id))
        for var entry in saved {
            if entry.profileID == nil, !entry.origin.contains("*") {
                entry.profileID = profileID
                changed = true
                if ownedKeys.contains(entry.id) || updated.contains(where: { $0.id == entry.id }) { continue }
            }
            updated.append(entry)
        }
        if changed {
            saved = updated
            sort()
            save()
        }
    }

    /// The host alone for an https origin on the default port, else the whole origin.
    static func displayName(_ origin: String) -> String {
        // An extension's address says nothing to anyone.
        if let url = URL(string: origin), ExtensionManager.isExtensionPage(url),
           let record = ExtensionManager.shared.records.first(where: { $0.id == url.host(percentEncoded: false) }) { return record.name }
        return origin.hasPrefix("https://") && !origin.dropFirst(8).contains(":") ? String(origin.dropFirst(8)) : origin
    }

    /// The key permissions are kept under for a page's address, or nil for a page that isn't
    /// on the web.
    static func origin(of url: URL?) -> String? { url?.webOrigin }

    /// The key permissions are kept under for a page's or frame's origin.
    static func origin(of origin: WKSecurityOrigin) -> String { origin.webOrigin }

    private static func parseSessionKey(_ key: String) -> (profileID: UUID?, origin: String, kind: SitePermissionKind)? {
        let parts = key.split(separator: "|", omittingEmptySubsequences: false)
        if parts.count == 3, let profileID = UUID(uuidString: String(parts[0])),
           let kind = SitePermissionKind(rawValue: String(parts[2])) {
            return (profileID, String(parts[1]), kind)
        }
        if parts.count == 2, let kind = SitePermissionKind(rawValue: String(parts[1])) {
            return (nil, String(parts[0]), kind)
        }
        return nil
    }

    private func wildcardDecision(
        saved: [Entry], session: [String: Bool], origin: String, kind: SitePermissionKind, profileID: UUID?
    ) -> Bool? {
        var candidates: [(pattern: ContentSettingPattern, granted: Bool, session: Bool)] = []
        for entry in saved where entry.kind == kind && entry.profileID == profileID {
            guard let pattern = ContentSettingPattern(pattern: entry.origin),
                  (entry.origin.contains("*") || URL(string: entry.origin)?.port != nil), pattern.matches(origin: origin) else { continue }
            candidates.append((pattern, entry.granted, false))
        }
        for (key, granted) in session {
            guard let parsed = Self.parseSessionKey(key), parsed.kind == kind, parsed.profileID == profileID,
                  let pattern = ContentSettingPattern(pattern: parsed.origin),
                  (parsed.origin.contains("*") || URL(string: parsed.origin)?.port != nil), pattern.matches(origin: origin) else { continue }
            candidates.append((pattern, granted, true))
        }
        return candidates.max {
            ($0.pattern.specificity, $0.session ? 1 : 0) < ($1.pattern.specificity, $1.session ? 1 : 0)
        }?.granted
    }

    private func normalDecision(origin: String, kind: SitePermissionKind, profileID: UUID?) -> Bool? {
        let scopes: [UUID?] = profileID == nil ? [nil] : [profileID, nil]
        for scope in scopes {
            let key = Entry.key(origin: origin, kind: kind, profileID: scope)
            if let answer = session[key] ?? saved.first(where: { $0.id == key })?.granted { return answer }
            if let answer = wildcardDecision(saved: saved, session: session, origin: origin, kind: kind, profileID: scope) {
                return answer
            }
        }
        return nil
    }

    func decision(origin: String, kind: SitePermissionKind, profileID: UUID? = nil, incognito: Bool) -> Bool? {
        if incognito {
            let incognitoKey = Entry.key(origin: origin, kind: kind, profileID: nil)
            if let answer = incognitoSession[incognitoKey] { return answer }
            if let answer = wildcardDecision(saved: [], session: incognitoSession, origin: origin, kind: kind, profileID: nil) {
                return answer
            }
        }
        var answer = normalDecision(origin: origin, kind: kind, profileID: profileID)
        // A normal window's "Allow" doesn't carry into Incognito; its "Don't Allow" does.
        if incognito, answer == true { answer = nil }
        if let answer { return answer }
        // Camera + microphone: denied if either is, allowed if both are, else the site asks.
        if kind == .cameraAndMicrophone {
            let answers = kind.parts.map { decision(origin: origin, kind: $0, profileID: profileID, incognito: incognito) }
            if answers.contains(false) { return false }
            if answers.allSatisfy({ $0 == true }) { return true }
        }
        return nil
    }

    func record(origin: String, kind: SitePermissionKind, granted: Bool, remember: Bool, profileID: UUID? = nil, incognito: Bool) {
        guard kind != .cameraAndMicrophone else {
            for part in kind.parts {
                record(origin: origin, kind: part, granted: granted, remember: remember, profileID: profileID, incognito: incognito)
            }
            return
        }
        if incognito {
            // Nothing from Incognito reaches the disk; "remember" lasts while Incognito is open.
            if remember { incognitoSession[Entry.key(origin: origin, kind: kind, profileID: nil)] = granted }
            return
        }
        let entry = Entry(origin: origin, kind: kind, granted: granted, profileID: profileID)
        if remember {
            // A remembered answer replaces one given for this session only.
            session[entry.id] = nil
            saved.removeAll { $0.id == entry.id }
            saved.append(entry)
            sort()
            save()
        } else {
            session[entry.id] = granted
        }
        if kind == .notifications {
            WebNotifications.permissionsDidChange()
        }
    }

    // MARK: Per-site settings

    /// What a site's settings show for one permission: the answer kept for exactly this origin
    /// (remembered, or given until Tuff quits), else Ask. Incognito shows its own answers and
    /// the "Deny"s it inherits from normal windows.
    func setting(origin: String, kind: SitePermissionKind, profileID: UUID? = nil, incognito: Bool) -> PermissionSetting {
        let key = Entry.key(origin: origin, kind: kind, profileID: profileID)
        let normal = session[key] ?? saved.first(where: { $0.id == key })?.granted
        guard incognito else { return PermissionSetting(normal) }
        let incognitoKey = Entry.key(origin: origin, kind: kind, profileID: nil)
        if let answer = incognitoSession[incognitoKey] { return PermissionSetting(answer) }
        return normal == false ? .deny : .ask
    }

    /// Sets one permission for a site, from its settings. Ask forgets the answer, so the site
    /// asks again next time. Denying the camera or microphone stops a page of that site
    /// already using it.
    func set(_ setting: PermissionSetting, origin: String, kind: SitePermissionKind, profileID: UUID? = nil, incognito: Bool) {
        for part in kind.parts {
            switch setting {
            case .ask:
                for granted in [true, false] {
                    remove(Entry(origin: origin, kind: part, granted: granted, profileID: profileID), incognito: incognito)
                }
            case .allow, .deny:
                record(origin: origin, kind: part, granted: setting == .allow, remember: true, profileID: profileID, incognito: incognito)
            }
        }
        if setting == .deny, kind == .midi {
            MainActor.assumeIsolated { PageMIDI.stop(origin: origin, profileID: profileID, incognito: incognito) }
        } else if setting == .deny, kind != .location, kind != .notifications {
            Self.stopCapture(kind, origin: origin, profileID: profileID, incognito: incognito)
        }
    }

    /// Every origin with a remembered answer for `profileID` (or any profile when nil), sorted.
    func origins(for profileID: UUID? = nil) -> [String] {
        var seen = Set<String>()
        return saved
            .filter { profileID == nil || $0.profileID == profileID || $0.profileID == nil }
            .map(\.origin)
            .filter { seen.insert($0).inserted }
    }

    /// Every origin with a remembered answer, sorted.
    var origins: [String] { origins(for: nil) }

    /// Forgets every answer for one site, in `profileID` (or across all profiles when nil).
    func removeAll(origin: String, profileID: UUID? = nil) {
        if let profileID {
            saved.removeAll { $0.origin == origin && $0.profileID == profileID }
            session = session.filter { key, _ in
                guard let parsed = Self.parseSessionKey(key) else { return true }
                return !(parsed.origin == origin && parsed.profileID == profileID)
            }
        } else {
            saved.removeAll { $0.origin == origin }
            session = session.filter { key, _ in
                guard let parsed = Self.parseSessionKey(key) else { return true }
                return parsed.origin != origin
            }
        }
        save()
        WebNotifications.permissionsDidChange()
    }

    /// Forgets every answer belonging to one profile.
    func removeAll(for profileID: UUID) {
        let hadSaved = saved.contains { $0.profileID == profileID }
        let hadSession = session.keys.contains { Self.parseSessionKey($0)?.profileID == profileID }
        guard hadSaved || hadSession else { return }
        saved.removeAll { $0.profileID == profileID }
        session = session.filter { Self.parseSessionKey($0.key)?.profileID != profileID }
        save()
        WebNotifications.permissionsDidChange()
    }

    /// Turns off the camera or microphone in open tabs showing `origin`.
    private static func stopCapture(_ kind: SitePermissionKind, origin: String, profileID: UUID?, incognito: Bool) {
        for state in BrowserState.all where state.isPrivate == incognito {
            for tab in state.allTabs where Self.origin(of: tab.url) == origin {
                if !incognito, let profileID, state.profile(containing: tab)?.id != profileID { continue }
                guard let webView = tab.webView else { continue }
                if kind != .microphone { webView.setCameraCaptureState(.none) }
                if kind != .camera { webView.setMicrophoneCaptureState(.none) }
            }
        }
    }

    /// Called when the last Incognito window closes.
    func forgetIncognito() {
        incognitoSession.removeAll()
    }

    func remove(_ entry: Entry, incognito: Bool = false) {
        if incognito {
            incognitoSession[Entry.key(origin: entry.origin, kind: entry.kind, profileID: nil)] = nil
            return
        }
        saved.removeAll { $0.id == entry.id }
        session[entry.id] = nil
        save()
        if entry.kind == .notifications { WebNotifications.permissionsDidChange() }
    }

    func removeAll() {
        saved.removeAll()
        session.removeAll()
        save()
        WebNotifications.permissionsDidChange()
    }

    private func sort() {
        saved.sort { ($0.origin, $0.kind.rawValue, $0.profileID?.uuidString ?? "") < ($1.origin, $1.kind.rawValue, $1.profileID?.uuidString ?? "") }
    }

    private func save() {
        guard let data = try? JSONEncoder().encode(saved) else { return }
        DataFile.write(data, to: file, item: .sites, retry: { [weak self] in self?.save() })
    }
}

// MARK: - Card

/// Drops in from the top of the page. It doesn't block the window: the page keeps running and
/// the rest of the browser stays usable while the site waits for an answer.
struct PermissionCard: View {
    @Environment(BrowserState.self) private var state
    @Environment(\.accent) private var accent
    let tab: Tab
    let request: PermissionRequest

    @State private var remember = AppSettings.shared.privacy.rememberMediaPermissions
    @State private var pulse = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .top, spacing: 12) {
                siteIcon
                VStack(alignment: .leading, spacing: 3) {
                    hostText
                        .font(.system(size: 14, weight: .semibold))
                        .lineLimit(1)
                        .truncationMode(.head)
                    Text(request.kind.request)
                        .font(.system(size: 12.5))
                        .foregroundStyle(.primary.opacity(0.6))
                }
                Spacer(minLength: 0)
            }

            HStack(spacing: 8) {
                ForEach(request.kind.chips, id: \.symbol) { chip in
                    deviceChip(chip.symbol, chip.label)
                }
                Spacer(minLength: 0)
            }

            HStack(spacing: 10) {
                if request.kind.isRemembered {
                    TuffSwitch(isOn: $remember)
                    Text(state.isPrivate ? "Remember while Incognito is open" : "Remember for this site")
                        .font(.system(size: 12, weight: .medium))
                        .fixedSize()
                        .foregroundStyle(.primary.opacity(0.7))
                        .onTapGesture { withAnimation(Motion.snappy) { remember.toggle() } }
                }
                Spacer(minLength: 8)
                Button("Don’t Allow") { answer(false) }
                    .buttonStyle(TuffButtonStyle(kind: .plain))
                Button("Allow") { answer(true) }
                    .buttonStyle(TuffButtonStyle(kind: .prominent))
            }
        }
        .padding(16)
        .frame(width: 400)
        .background(
            ZStack {
                VisualEffect(material: .hudWindow, blending: .withinWindow)
                Color(nsColor: state.currentTint).opacity(0.6)
            }
        )
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(.primary.opacity(0.14), lineWidth: 1))
        .modifier(CardShadow(cornerRadius: 16, opacity: 0.35, radius: 26, y: 12, hollow: true))
        .environment(\.colorScheme, AppSettings.shared.chromeScheme(for: state.currentTint))
        .onAppear {
            withAnimation(.easeInOut(duration: 1.1).repeatForever(autoreverses: true)) { pulse = true }
        }
    }

    private var hostText: Text {
        let parts: (prefix: String, domain: String) = URL(string: "https://\(request.host)")?.hostParts ?? (prefix: "", domain: request.host)
        return Text(parts.prefix).foregroundStyle(.primary.opacity(0.5)) + Text(parts.domain).foregroundStyle(.primary)
    }

    private var siteIcon: some View {
        Group {
            if let icon = tab.favicon {
                Image(nsImage: icon).resizable().interpolation(.high).aspectRatio(contentMode: .fit).padding(7)
            } else {
                Image(systemName: "globe").font(.system(size: 17, weight: .medium)).foregroundStyle(.primary.opacity(0.6))
            }
        }
        .frame(width: 38, height: 38)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(.primary.opacity(0.1)))
    }

    private func deviceChip(_ symbol: String, _ label: String) -> some View {
        HStack(spacing: 7) {
            ZStack {
                Circle().fill(accent.opacity(pulse ? 0.35 : 0.18)).frame(width: 22, height: 22)
                Image(systemName: symbol).font(.system(size: 10.5, weight: .semibold)).foregroundStyle(.primary.opacity(0.9))
            }
            Text(label)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(.primary.opacity(0.8))
        }
        .padding(.leading, 4)
        .padding(.trailing, 11)
        .frame(height: 30)
        .background(Capsule().fill(.primary.opacity(0.08)))
    }

    private func answer(_ granted: Bool) {
        withAnimation(Motion.snappy) { tab.resolvePermission(granted: granted, remember: remember) }
    }
}
