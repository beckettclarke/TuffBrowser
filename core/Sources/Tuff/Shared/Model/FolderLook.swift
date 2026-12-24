import Foundation

/// The colours and icons a folder of tabs can have, the same in both apps.
enum FolderLook {
    struct Tint: Identifiable {
        /// Kept in Tuff's files and sent by sync: Chrome's names for its tab groups' colours.
        let name: String
        let label: String
        let red: Double, green: Double, blue: Double
        var id: String { name }
    }

    static let tints: [Tint] = [
        Tint(name: "grey", label: "Grey", red: 0.56, green: 0.58, blue: 0.62),
        Tint(name: "blue", label: "Blue", red: 0.25, green: 0.56, blue: 0.98),
        Tint(name: "red", label: "Red", red: 0.94, green: 0.34, blue: 0.34),
        Tint(name: "yellow", label: "Yellow", red: 0.95, green: 0.76, blue: 0.22),
        Tint(name: "green", label: "Green", red: 0.24, green: 0.76, blue: 0.44),
        Tint(name: "pink", label: "Pink", red: 0.94, green: 0.44, blue: 0.68),
        Tint(name: "purple", label: "Purple", red: 0.68, green: 0.44, blue: 0.96),
        Tint(name: "cyan", label: "Cyan", red: 0.20, green: 0.74, blue: 0.86),
        Tint(name: "orange", label: "Orange", red: 0.96, green: 0.56, blue: 0.22),
    ]

    /// Curated SF Symbols offered in the folder icon picker (paired with the default folder cell
    /// to form a 6×6 grid).
    static let icons: [String] = [
        "star.fill", "heart.fill", "bookmark.fill", "bolt.fill", "sparkles", "flame.fill",
        "house.fill", "briefcase.fill", "graduationcap.fill", "book.fill", "doc.fill", "tray.fill",
        "terminal.fill", "hammer.fill", "wrench.and.screwdriver.fill", "flask.fill", "lightbulb.fill", "paintbrush.fill",
        "globe", "envelope.fill", "bubble.left.fill", "person.2.fill", "newspaper.fill", "calendar",
        "cart.fill", "creditcard.fill", "airplane", "map.fill", "cup.and.saucer.fill", "leaf.fill",
        "music.note", "film.fill", "camera.fill", "gamecontroller.fill", "lock.fill",
    ]
}
