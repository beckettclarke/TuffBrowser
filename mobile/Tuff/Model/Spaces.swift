import UIKit

/// A pinned tab or a favourite: the page it opens on. While it's open, its tab knows it by `WebTab.savedID`.
struct SavedSite: Codable, Identifiable, Equatable {
    var id = UUID()
    var url: URL
    var title: String

    var displayTitle: String { title.isEmpty ? url.displayHost : title }
}

/// The two places a page can be kept, above the cards in importance and out of their way (`TabShelf`).
enum SavedPlace {
    /// The space's own list.
    case pinned
    /// The grid, shared by every space on the same profile.
    case favourites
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
    /// The pinned tabs, in order.
    var pinned: [SavedSite] = []

    /// Behind the cards: the space's colour, always dark enough for white text and for a page to stand out.
    var backdrop: UIColor {
        guard let color = PageColor.color(hex: colorHex.replacingOccurrences(of: "#", with: "")) else { return PanelGlass.surround }
        var (h, s, b, a): (CGFloat, CGFloat, CGFloat, CGFloat) = (0, 0, 0, 0)
        color.getHue(&h, saturation: &s, brightness: &b, alpha: &a)
        return UIColor(hue: h, saturation: min(s * 1.2, 0.6), brightness: 0.17, alpha: 1)
    }
}

/// A set of cookies, sign-ins and history of its own, which spaces share by being on it ("Home", "School").
struct Profile: Codable, Identifiable, Equatable {
    var id = UUID()
    var name: String
    var favourites: [SavedSite] = []
}

/// The spaces and profiles, as kept in `spaces.json`. The tabs in them are the session's (`SessionFile`).
struct SpacesFile: Codable, Equatable {
    var profiles: [Profile]
    var spaces: [Space]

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
