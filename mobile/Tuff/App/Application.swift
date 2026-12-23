import UIKit

/// The app itself, to see a finger setting off up from the bottom edge, whichever window it's over (a full-screen video
/// has its own). That's how Tuff is left for the Home Screen, and a video has to be floating before it is
/// (`Browser.startedLeaving`). iOS says so only once the swipe is under way, which is too late.
@objc(TuffApplication)
final class TuffApplication: UIApplication {
    /// Below the bar's buttons, where the home indicator is.
    private static let edge: CGFloat = 24
    /// The touch that came down there, and where; nil once it has been acted on.
    private var start: (touch: ObjectIdentifier, y: CGFloat)?
    private var leaving: ObjectIdentifier?

    override func sendEvent(_ event: UIEvent) {
        if event.type == .touches, let touches = event.allTouches { touches.forEach(follow) }
        super.sendEvent(event)
    }

    private func follow(_ touch: UITouch) {
        guard let window = touch.window else { return }
        let id = ObjectIdentifier(touch), y = touch.location(in: window).y
        switch touch.phase {
        case .began:
            start = window.safeAreaInsets.bottom > 0 && y > window.bounds.height - Self.edge ? (id, y) : nil
        case .moved:
            guard let start, start.touch == id, y < start.y else { return }
            self.start = nil
            leaving = id
            Browser.main?.startedLeaving()
        case .ended, .cancelled:
            if start?.touch == id { start = nil }
            if leaving == id {
                leaving = nil
                Browser.main?.mayHaveStayed()
            }
        default: break
        }
    }
}
