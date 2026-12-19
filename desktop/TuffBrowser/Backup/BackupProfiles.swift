import Foundation

extension BackupRestore {
    static let movable: Set<BackupItem> = [.bookmarks, .history, .passwords]
    private static let perProfile = movable.union([.cookies])

    typealias ProfileInfo = BackupManifest.ProfileInfo

    /// Older and newer installations have different IDs, even for the same name. Suggest a
    /// destination only if the name is unique on both sides. Never default to the first profile.
    private static func matches(from sources: [ProfileInfo], to destinations: [ProfileInfo]) -> [UUID: UUID] {
        var result: [UUID: UUID] = [:]
        for source in sources where !destinations.contains(where: { $0.id == source.id }) {
            func sameName(_ entry: ProfileInfo) -> Bool {
                entry.name.localizedCaseInsensitiveCompare(source.name) == .orderedSame
            }
            let candidates = destinations.filter(sameName)
            if candidates.count == 1, sources.filter(sameName).count == 1 {
                result[source.id] = candidates[0].id
            }
        }
        return result
    }

    static func profileMap(for manifest: BackupManifest, restoring items: Set<BackupItem>,
                           into current: [(id: UUID, name: String)]) -> [UUID: UUID] {
        guard !items.contains(.spaces), !items.isDisjoint(with: perProfile) else { return [:] }
        return matches(from: manifest.profiles, to: current.map { ProfileInfo(id: $0.id, name: $0.name) })
    }

    static func keptProfileMap(for manifest: BackupManifest, restoring items: Set<BackupItem>,
                               from current: [(id: UUID, name: String)]) -> [UUID: UUID] {
        guard items.contains(.spaces), !movable.subtracting(items).isEmpty else { return [:] }
        return matches(from: current.map { ProfileInfo(id: $0.id, name: $0.name) }, to: manifest.profiles)
    }

    /// The exact transfers shown on the confirmation card, including any same-name matches.
    struct ProfileMapping: Equatable {
        let keepingLocal: Bool
        let items: Set<BackupItem>
        let sources: [ProfileInfo]
        let destinations: [ProfileInfo]
        let map: [UUID: UUID]
        var complete: Bool { sources.allSatisfy { map[$0.id] != nil } }

        func label(_ profile: ProfileInfo, among profiles: [ProfileInfo]) -> String {
            guard profiles.contains(where: { $0.id != profile.id && $0.name == profile.name }) else { return profile.name }
            return "\(profile.name) · \(profile.id.uuidString.prefix(6))"
        }

        func destinationLabel(_ id: UUID?) -> String {
            guard let profile = destinations.first(where: { $0.id == id }) else { return "Choose a profile…" }
            return label(profile, among: destinations)
        }

        var dataNames: String {
            let names = BackupItem.allCases.filter(items.contains).map { item in
                item == .passwords ? "passwords, cards and addresses" : item.title.lowercased()
            }
            return ListFormatter.localizedString(byJoining: names)
        }
    }

    @MainActor static var currentProfiles: [(id: UUID, name: String)] {
        BrowserState.shared.profiles.filter { !$0.isPrivate }.map { ($0.id, $0.name) }
    }

    @MainActor
    static func missingProfiles(in backup: OpenedBackup, restoring items: Set<BackupItem>,
                                choices: [UUID: UUID] = [:]) -> ProfileMapping? {
        profileMapping(for: backup.manifest, restoring: items, current: currentProfiles, choices: choices)
    }

    static func profileMapping(for manifest: BackupManifest, restoring items: Set<BackupItem>,
                               current: [(id: UUID, name: String)], choices: [UUID: UUID]) -> ProfileMapping? {
        let keeping = items.contains(.spaces)
        let moving = keeping ? movable.subtracting(items) : perProfile.intersection(items)
        guard !moving.isEmpty else { return nil }
        let local = current.map { ProfileInfo(id: $0.id, name: $0.name) }
        let destinations = keeping ? manifest.profiles : local
        let ids = Set(destinations.map(\.id))
        let sources = (keeping ? local : manifest.profiles).filter { !ids.contains($0.id) }
        guard !sources.isEmpty else { return nil }

        var map = keeping ? keptProfileMap(for: manifest, restoring: items, from: current)
                          : profileMap(for: manifest, restoring: items, into: current)
        for source in sources {
            if let chosen = choices[source.id], ids.contains(chosen) { map[source.id] = chosen }
        }
        return ProfileMapping(keepingLocal: keeping, items: moving, sources: sources, destinations: destinations, map: map)
    }

    /// A profile transfer never transfers permission to use a camera, microphone, etc.
    /// A site asks again in a new profile. Extension wildcard policies remain global.
    static func retainedPermissions(_ entries: [SitePermissions.Entry], owners: Set<UUID>,
                                    original: UUID?) -> [SitePermissions.Entry] {
        entries.compactMap { entry in
            if entry.profileID == nil, entry.origin.contains("*") { return entry }
            guard let id = entry.profileID ?? original, owners.contains(id) else { return nil }
            var kept = entry
            kept.profileID = id
            return kept
        }
    }

    /// Filter the incoming permissions or, when only the profiles change, a copy of the
    /// local ones. Keep the original in Before Restore using the same rollback plan.
    @MainActor
    static func stagePermissions(for manifest: BackupManifest, items: Set<BackupItem>, files: URL,
                                 replace: inout [String], present: inout Set<String>) throws {
        guard items.contains(.sites) || items.contains(.spaces) else { return }
        let name = "site-permissions.json"
        let incoming = present.contains(name)
        let staged = files.appendingPathComponent(name)
        let local = currentProfiles
        let source = incoming ? staged : Paths.appSupport.appendingPathComponent(name)
        if !incoming {
            guard items.contains(.spaces), !replace.contains(name),
                  FileManager.default.fileExists(atPath: source.path) else { return }
        }
        let entries = try JSONDecoder().decode([SitePermissions.Entry].self, from: Data(contentsOf: source))
        let owners = items.contains(.spaces) ? Set(manifest.profiles.map(\.id)) : Set(local.map(\.id))
        let original = incoming ? manifest.profiles.first?.id : local.first?.id
        let kept = retainedPermissions(entries, owners: owners, original: original)
        guard kept != entries else { return }
        try JSONEncoder().encode(kept).write(to: staged, options: .atomic)
        if !incoming {
            replace.append(name)
            present.insert(name)
        }
    }
}
