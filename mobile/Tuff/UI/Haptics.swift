import UIKit

/// The taps the phone gives back. One place, so every control of a kind feels the same:
/// `tap` for a button that opens or does something, `select` for moving between things (tabs,
/// zoom steps), `thud` for something going away (a tab closed) or a pull that triggers (reload),
/// `success` for something done that shows nothing (a link copied, a voice search heard),
/// `refuse` for a button with nothing to do (no tabs to show), `hit` for something solid being struck, from 0 to 1 (the start screen's toys).
@MainActor
enum Haptics {
    private static let light = UIImpactFeedbackGenerator(style: .light)
    private static let rigid = UIImpactFeedbackGenerator(style: .rigid)
    private static let heavy = UIImpactFeedbackGenerator(style: .heavy)
    private static let selection = UISelectionFeedbackGenerator()
    private static let notification = UINotificationFeedbackGenerator()

    static func tap() { light.impactOccurred() }
    static func select() { selection.selectionChanged() }
    static func thud() { rigid.impactOccurred(intensity: 0.7) }
    static func refuse() { notification.notificationOccurred(.error) }
    static func hit(_ strength: CGFloat) { heavy.impactOccurred(intensity: strength) }
    static func success() { notification.notificationOccurred(.success) }
}
