import UIKit

/// The taps the phone gives back. One place, so every control of a kind feels the same:
/// `tap` for a button that opens or does something, `select` for moving between things (tabs,
/// zoom steps), `thud` for something going away (a tab closed) or a pull that triggers (reload),
/// `success` for something done that shows nothing (a link copied, a voice search heard),
/// `refuse` for a button with nothing to do (no tabs to show).
@MainActor
enum Haptics {
    private static let light = UIImpactFeedbackGenerator(style: .light)
    private static let rigid = UIImpactFeedbackGenerator(style: .rigid)
    private static let selection = UISelectionFeedbackGenerator()
    private static let notification = UINotificationFeedbackGenerator()

    private static var level: HapticLevel { AppSettings.shared.haptics }

    static func tap() { if level == .all { light.impactOccurred() } }
    static func select() { if level == .all { selection.selectionChanged() } }
    static func thud() { if level != .off { rigid.impactOccurred(intensity: 0.7) } }
    static func refuse() { if level != .off { notification.notificationOccurred(.error) } }
    static func success() { if level != .off { notification.notificationOccurred(.success) } }
}

/// How much of that there is (Settings).
enum HapticLevel: String, Codable, CaseIterable, Identifiable {
    case all, fewer, off
    var id: String { rawValue }

    var title: String {
        switch self {
        case .all: "All"
        case .fewer: "Fewer"
        case .off: "Off"
        }
    }
}
