import Foundation
import Observation
import UIKit

/// What the user chose for one site: its zoom, whether it gets the desktop version, what's blocked on it and
/// what it may use. Kept per host (without "www."), in `site-options.json`.
@Observable
final class SiteOptions {
    static let shared = SiteOptions()

    struct Entry: Codable, Equatable {
        var zoom: Double?
        var desktop: Bool?
        /// Ads or trackers are let through (false), whatever Settings says. Nil: as in Settings.
        var ads: Bool?
        var trackers: Bool?
        /// What the user answered the site's question; nil to be asked.
        var camera: Bool?
        var microphone: Bool?
        var isEmpty: Bool { self == Entry() }
    }

    /// iPads get sites' desktop versions, as in Safari.
    static let desktopByDefault = UIDevice.current.userInterfaceIdiom == .pad
    static let zoomSteps: [Double] = [0.5, 0.75, 0.85, 1, 1.15, 1.25, 1.5, 1.75, 2, 2.5, 3]

    private(set) var entries: [String: Entry]
    /// None for private tabs' choices, which aren't kept.
    @ObservationIgnored private let file: URL?
    @ObservationIgnored private let saver = Debouncer(delay: 1)

    init(file: URL = Paths.appSupport.appendingPathComponent("site-options.json")) {
        self.file = file
        entries = DataFile.load([String: Entry].self, from: file).value ?? [:]
    }

    /// Starts from the choices in `other`; what's changed here stays here.
    init(copying other: SiteOptions) {
        file = nil
        entries = other.entries
    }

    static func key(for url: URL?) -> String? {
        guard let host = url?.host(percentEncoded: false)?.lowercased(), !host.isEmpty else { return nil }
        return host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
    }

    func zoom(for url: URL?) -> Double {
        Self.key(for: url).flatMap { entries[$0]?.zoom } ?? standardZoom
    }

    /// Of sites without a zoom of their own (Settings).
    var standardZoom: Double { AppSettings.shared.pageZoom }

    func wantsDesktop(_ url: URL?) -> Bool {
        Self.key(for: url).flatMap { entries[$0]?.desktop } ?? Self.desktopByDefault
    }

    /// The next zoom step in or out from the site's current one.
    func stepZoom(for url: URL?, in zoomIn: Bool) -> Double {
        let current = zoom(for: url)
        let next = zoomIn ? Self.zoomSteps.first { $0 > current + 0.001 } : Self.zoomSteps.last { $0 < current - 0.001 }
        let value = next ?? current
        setZoom(value, for: url)
        return value
    }

    func setZoom(_ value: Double, for url: URL?) {
        update(url) { $0.zoom = abs(value - standardZoom) < 0.001 ? nil : value }
    }

    /// The zoom typed as a percentage, "130" or "130%", kept within what the steps reach; nil if it isn't one.
    static func typedZoom(_ text: String) -> Double? {
        let number = text.trimmingCharacters(in: .whitespaces.union(CharacterSet(charactersIn: "%")))
        guard let percent = try? Double(number, format: .number), percent.isFinite, percent > 0 else { return nil }
        return min(max(percent.rounded() / 100, zoomSteps.first!), zoomSteps.last!)
    }

    func resetZoom(for url: URL?) { update(url) { $0.zoom = nil } }

    func setDesktop(_ on: Bool, for url: URL?) {
        update(url) { $0.desktop = on == Self.desktopByDefault ? nil : on }
    }

    func blocks(_ kind: Blocking, on url: URL?) -> Bool {
        Self.key(for: url).flatMap { entries[$0]?[keyPath: kind.key] } ?? true
    }

    func setBlocks(_ kind: Blocking, _ on: Bool, for url: URL?) {
        update(url) { $0[keyPath: kind.key] = on ? nil : false }
    }

    func allows(_ kind: Capture, on url: URL?) -> Bool? {
        Self.key(for: url).flatMap { entries[$0]?[keyPath: kind.key] }
    }

    func setAllows(_ kind: Capture, _ allowed: Bool?, for url: URL?) {
        update(url) { $0[keyPath: kind.key] = allowed }
    }

    enum Blocking {
        case ads, trackers
        fileprivate var key: WritableKeyPath<Entry, Bool?> { self == .ads ? \.ads : \.trackers }
    }

    enum Capture: CaseIterable {
        case camera, microphone
        fileprivate var key: WritableKeyPath<Entry, Bool?> { self == .camera ? \.camera : \.microphone }
    }

    func forget(_ hosts: [String]) {
        for host in hosts { entries[host] = nil }
        saver.schedule { [weak self] in self?.save() }
    }

    private func update(_ url: URL?, _ change: (inout Entry) -> Void) {
        guard let key = Self.key(for: url) else { return }
        var entry = entries[key] ?? Entry()
        change(&entry)
        entries[key] = entry.isEmpty ? nil : entry
        saver.schedule { [weak self] in self?.save() }
    }

    func save() {
        saver.cancel()
        guard let file, let data = try? JSONEncoder().encode(entries) else { return }
        DataFile.write(data, to: file, item: .sites)
    }
}
