import Observation
import SwiftUI
import UIKit

/// The motion the search panel shares with the keyboard.
enum Motion {
    /// Close to how the keyboard moves: quick, no bounce, done in about 0.3 s
    /// is). The panel, its field growing out of +, and the page shrinking behind it all run on it,
    /// started in the same moment as the keyboard. (UIKit's keyboard curve is the spring
    /// mass 3 / stiffness 1000 / damping 500 squeezed into the keyboard's duration; that spring at
    /// its own pace trails on for over a second.)
    static let keyboard = Animation.spring(duration: 0.3, bounce: 0)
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
        guard frame.minY < screen.bounds.maxY, frame.maxY >= screen.bounds.maxY - 1, height > 100,
              abs(height - self.height) > 0.5 else { return }
        withAnimation(Motion.keyboard) { self.height = height }
        UserDefaults.standard.set(Double(height), forKey: Self.defaultsKey)
    }
}
