import Foundation
import Observation
import SwiftUI

/// A named group of pinned tabs in a space's sidebar, like Arc's folders. Its tabs behave like
/// any other pinned tab (they keep a home page and are unloaded rather than closed); the folder
/// only groups them and can be collapsed.
@Observable
final class Folder: Identifiable {
    struct ColorOption: Identifiable {
        let name: String
        let label: String
        let color: Color
        var id: String { name }
    }

    /// The Chrome `tabGroups` colour names, paired with display tints for `FolderIcon`.
    static let colorOptions: [ColorOption] = [
        ColorOption(name: "grey", label: "Grey", color: Color(red: 0.56, green: 0.58, blue: 0.62)),
        ColorOption(name: "blue", label: "Blue", color: Color(red: 0.25, green: 0.56, blue: 0.98)),
        ColorOption(name: "red", label: "Red", color: Color(red: 0.94, green: 0.34, blue: 0.34)),
        ColorOption(name: "yellow", label: "Yellow", color: Color(red: 0.95, green: 0.76, blue: 0.22)),
        ColorOption(name: "green", label: "Green", color: Color(red: 0.24, green: 0.76, blue: 0.44)),
        ColorOption(name: "pink", label: "Pink", color: Color(red: 0.94, green: 0.44, blue: 0.68)),
        ColorOption(name: "purple", label: "Purple", color: Color(red: 0.68, green: 0.44, blue: 0.96)),
        ColorOption(name: "cyan", label: "Cyan", color: Color(red: 0.20, green: 0.74, blue: 0.86)),
        ColorOption(name: "orange", label: "Orange", color: Color(red: 0.96, green: 0.56, blue: 0.22)),
    ]

    static func tintColor(for name: String?) -> Color? {
        guard let name = name?.lowercased() else { return nil }
        return colorOptions.first { $0.name == name }?.color
    }

    let id: UUID
    var name: String
    var isOpen: Bool
    var color: String?
    var tabs: [Tab] = []

    var tintColor: Color? { Self.tintColor(for: color) }

    init(id: UUID = UUID(), name: String, isOpen: Bool = true, color: String? = nil) {
        self.id = id
        self.name = name
        self.isOpen = isOpen
        self.color = color
    }
}
