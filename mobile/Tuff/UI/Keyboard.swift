import Observation
import SwiftUI
import UIKit

/// How the search panel moves.
enum Motion {
    /// The keyboard's own motion: measured frame by frame from a screen recording (iOS 26), it
    /// follows this spring to within a few points, so the panel riding on it keeps to it.
    static let panel = Animation.spring(duration: 0.3, bounce: 0)
}

/// How tall the keyboard is when it's up, so the search panel can be laid out in its final place
/// above it before the keyboard has started to rise. Kept between launches; the first time, an
/// estimate is corrected as soon as the keyboard says.
@MainActor
@Observable
final class Keyboard {
    static let shared = Keyboard()

    /// From the keyboard's top to the bottom of the screen.
    private(set) var height: CGFloat

    private static let defaultsKey = "tuff.keyboardHeight"
    @ObservationIgnored private var observer: NSObjectProtocol?
    /// Run once, the next time the keyboard starts coming up, in the same moment as its animation
    /// (`Browser.openSearch`).
    @ObservationIgnored var onNextRise: (() -> Void)?

    private init() {
        let saved = UserDefaults.standard.double(forKey: Self.defaultsKey)
        height = saved > 100 ? saved : 336
        observer = NotificationCenter.default.addObserver(
            forName: UIResponder.keyboardWillChangeFrameNotification, object: nil, queue: .main
        ) { [weak self] note in
            guard let end = note.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? CGRect else { return }
            MainActor.assumeIsolated { self?.changed(to: end) }
        }
    }

    private func changed(to frame: CGRect) {
        guard let screen = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first?.screen
        else { return }
        // Going down (or off screen, or a floating keyboard) says nothing about its height when up.
        let height = screen.bounds.maxY - frame.minY
        guard frame.minY < screen.bounds.maxY, frame.maxY >= screen.bounds.maxY - 1, height > 100 else { return }
        let rise = onNextRise
        onNextRise = nil
        if abs(height - self.height) > 0.5 {
            // Rising, the panel goes straight to the right place; already up, it follows.
            if rise != nil {
                self.height = height
            } else {
                withAnimation(Motion.panel) { self.height = height }
            }
            UserDefaults.standard.set(Double(height), forKey: Self.defaultsKey)
        }
        rise?()
    }
}
