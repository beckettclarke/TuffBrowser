import UIKit

/// A pinned tab or a favourite: the page it opens on. While it's open, its tab knows it by `WebTab.savedID`.
struct SavedSite: Codable, Identifiable, Equatable {
    var id = UUID()
    var url: URL
    var title: String
    /// What the user calls it, instead of its title.
    var name: String?
    /// For a phone's own pin, which is in no space to have one from: the profile it opens on. Nil is the first.
    var profileID: UUID?

    var displayTitle: String { name ?? (title.isEmpty ? url.displayHost : title) }
}

/// Pinned tabs kept together, with folders inside it perhaps.
struct SavedFolder: Codable, Identifiable, Equatable {
    var id = UUID()
    var name: String
    /// An SF Symbol of its own.
    var icon: String?
    /// One of `FolderLook.tints`, by name.
    var color: String?
    var items: [PinnedItem] = []
    var isOpen = false
}

/// One line of a space's pinned list.
enum PinnedItem: Codable, Identifiable, Equatable {
    case site(SavedSite)
    case folder(SavedFolder)

    var id: UUID {
        switch self {
        case .site(let site): site.id
        case .folder(let folder): folder.id
        }
    }
}

extension [PinnedItem] {
    /// Every pinned tab, in folders or not, in order.
    var sites: [SavedSite] {
        flatMap { item in
            switch item {
            case .site(let site): [site]
            case .folder(let folder): folder.items.sites
            }
        }
    }

    /// Every folder, those in others too.
    var folders: [SavedFolder] {
        flatMap { item -> [SavedFolder] in
            guard case .folder(let folder) = item else { return [] }
            return [folder] + folder.items.folders
        }
    }

    /// The folder an item is in, if it's in one.
    func folder(around id: UUID) -> SavedFolder? { folders.first { $0.items.contains { $0.id == id } } }

    /// A folder's name after those of the folders it's in.
    func path(to folder: SavedFolder) -> String {
        self.folder(around: folder.id).map { path(to: $0) + " › " + folder.name } ?? folder.name
    }

    /// Changes the list an item is in: this one, or a folder's.
    mutating func updateList(around id: UUID, _ change: (inout [PinnedItem], Int) -> Void) {
        if let index = firstIndex(where: { $0.id == id }) {
            change(&self, index)
        } else if let folder = folder(around: id) {
            updateFolder(folder.id) { folder in
                if let index = folder.items.firstIndex(where: { $0.id == id }) { change(&folder.items, index) }
            }
        }
    }

    /// Takes an item out, wherever it is.
    mutating func take(_ id: UUID) -> PinnedItem? {
        if let index = firstIndex(where: { $0.id == id }) { return remove(at: index) }
        for index in indices {
            guard case .folder(var folder) = self[index], let item = folder.items.take(id) else { continue }
            self[index] = .folder(folder)
            return item
        }
        return nil
    }

    /// Puts an item before another, wherever that is. False if it isn't here.
    mutating func insert(_ item: PinnedItem, before other: UUID) -> Bool {
        if let index = firstIndex(where: { $0.id == other }) {
            insert(item, at: index)
            return true
        }
        for index in indices {
            guard case .folder(var folder) = self[index], folder.items.insert(item, before: other) else { continue }
            self[index] = .folder(folder)
            return true
        }
        return false
    }

    /// Changes an item, wherever it is. False if it isn't here.
    @discardableResult
    mutating func update(_ id: UUID, _ change: (inout PinnedItem) -> Void) -> Bool {
        for index in indices {
            if self[index].id == id {
                change(&self[index])
                return true
            }
            guard case .folder(var folder) = self[index], folder.items.update(id, change) else { continue }
            self[index] = .folder(folder)
            return true
        }
        return false
    }

    @discardableResult
    mutating func updateFolder(_ id: UUID, _ change: (inout SavedFolder) -> Void) -> Bool {
        update(id) { item in
            guard case .folder(var folder) = item else { return }
            change(&folder)
            item = .folder(folder)
        }
    }
}

/// The places a page can be kept, above the cards in importance and out of their way (`TabShelf`).
enum SavedPlace {
    /// The space's own list.
    case pinned
    /// The grid, shared by every space on the same profile.
    case favourites
    /// A phone's own pins, in its tab view (`OwnPinsRow`): in no space, and on no other device.
    case own
}

/// A group of tabs with a name, an icon and a tint. The tab view shows one space at a time.
struct Space: Codable, Identifiable, Equatable {
    var id = UUID()
    var name: String
    /// SF Symbol name (`SpaceLook.icons`).
    var icon: String
    /// Tints the tab view while this space is showing (`SpaceLook.palette`).
    var colorHex: String
    /// The profile whose cookies, sign-ins and history its tabs use.
    var profileID: UUID
    /// The pinned list: tabs, and folders of them.
    var items: [PinnedItem] = []
    /// The pinned tabs, in folders or not.
    var pinned: [SavedSite] { items.sites }

    /// Behind the cards: the space's colour, always dark enough for white text and for a page to stand out.
    var backdrop: UIColor { backdrop(strength: 1) }

    func backdrop(strength: CGFloat) -> UIColor {
        guard let color = PageColor.color(hex: colorHex) else { return PanelGlass.surround }
        var (h, s, b, a): (CGFloat, CGFloat, CGFloat, CGFloat) = (0, 0, 0, 0)
        color.getHue(&h, saturation: &s, brightness: &b, alpha: &a)
        return UIColor(hue: h, saturation: min(min(s * 1.2, 0.6) * strength, 1), brightness: 0.17, alpha: 1)
    }
}

extension Space {
    private enum OldKeys: CodingKey { case pinned }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        name = try container.decode(String.self, forKey: .name)
        icon = try container.decode(String.self, forKey: .icon)
        colorHex = try container.decode(String.self, forKey: .colorHex)
        profileID = try container.decode(UUID.self, forKey: .profileID)
        // Before there were folders it was a list of tabs, `pinned`.
        items = try container.decodeIfPresent([PinnedItem].self, forKey: .items)
            ?? decoder.container(keyedBy: OldKeys.self).decodeIfPresent([SavedSite].self, forKey: .pinned)?.map(PinnedItem.site) ?? []
    }
}

/// A set of cookies, sign-ins and history of its own, which spaces share by being on it ("Home", "School").
struct Profile: Codable, Identifiable, Equatable {
    var id = UUID()
    var name: String
    /// An SF Symbol, which the desktop app shows (sync brings it).
    var icon: String?
    var favourites: [SavedSite] = []
}

/// The spaces and profiles, as kept in `spaces.json`. The tabs in them are the session's (`SessionFile`).
struct SpacesFile: Codable, Equatable {
    var profiles: [Profile]
    var spaces: [Space]
    /// A phone's own.
    var ownPins: [SavedSite]?

    static let url = Paths.appSupport.appendingPathComponent("spaces.json")

    static func load(from file: URL = url) -> SpacesFile? {
        DataFile.load(SpacesFile.self, from: file).value
    }

    func save(to file: URL = url) {
        guard let data = try? JSONEncoder().encode(self) else { return }
        DataFile.write(data, to: file, item: .spaces)
    }

    /// What a new Tuff has: one space on one profile.
    static func initial(profileID: UUID) -> SpacesFile {
        SpacesFile(profiles: [Profile(id: profileID, name: "Personal")],
                   spaces: [Space(name: "Home", icon: SpaceLook.icons[0], colorHex: SpaceLook.palette[0], profileID: profileID)])
    }

    /// Fit to use: the first profile (whose data is the app's own) is always there, there's always a space, and
    /// every space is on a profile that exists.
    func repaired(mainProfile: UUID) -> SpacesFile {
        var file = self
        let initial = Self.initial(profileID: mainProfile)
        if !file.profiles.contains(where: { $0.id == mainProfile }) { file.profiles.insert(initial.profiles[0], at: 0) }
        if file.spaces.isEmpty { file.spaces = initial.spaces }
        for index in file.spaces.indices where !file.profiles.contains(where: { $0.id == file.spaces[index].profileID }) {
            file.spaces[index].profileID = mainProfile
        }
        return file
    }
}

/// A space being made or changed in the space editor.
struct SpaceDraft: Identifiable {
    var space: Space
    let isNew: Bool
    /// Named by the user: a profile to make for it when it's saved.
    var newProfile: String?
    var id: UUID { space.id }
}
