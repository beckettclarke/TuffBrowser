import Observation
import SwiftUI
import UIKit

/// The motion the search panel shares with the keyboard.
@MainActor
enum Motion {
    /// Close to how the keyboard moves: quick, no bounce, over the keyboard's own duration (about
    /// 0.25–0.3 s). The panel and its field growing out of + run on it,
    /// started as the keyboard starts. (UIKit's keyboard curve is the spring mass 3 / stiffness
    /// 1000 / damping 500 squeezed into that duration; at its own pace it trails on for a second.)
    static var keyboard: Animation { .spring(duration: Keyboard.shared.duration, bounce: 0) }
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
    /// How long the keyboard takes to come up or go down, as it last said.
    @ObservationIgnored private(set) var duration: TimeInterval = 0.3
    /// Called once, the next time the keyboard starts coming up (`Browser.showSearch`).
    @ObservationIgnored var onNextRise: (() -> Void)?

    private static let defaultsKey = "tuff.keyboardHeight"
    @ObservationIgnored private var observer: NSObjectProtocol?

    private init() {
        let saved = UserDefaults.standard.double(forKey: Self.defaultsKey)
        height = saved > 100 ? saved : 336
        observer = NotificationCenter.default.addObserver(
            forName: UIResponder.keyboardWillChangeFrameNotification, object: nil, queue: .main
        ) { [weak self] note in
            guard let end = note.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? CGRect else { return }
            let duration = note.userInfo?[UIResponder.keyboardAnimationDurationUserInfoKey] as? Double
            MainActor.assumeIsolated { self?.changed(to: end, duration: duration) }
        }
    }

    private func changed(to frame: CGRect, duration: Double?) {
        if let duration, duration > 0.1 { self.duration = min(duration, 0.45) }
        guard let screen = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first?.screen
        else { return }
        // Going down (or off screen, or a floating keyboard) says nothing about its height when up.
        let height = screen.bounds.maxY - frame.minY
        guard frame.minY < screen.bounds.maxY, frame.maxY >= screen.bounds.maxY - 1, height > 100 else { return }
        if abs(height - self.height) > 0.5 {
            withAnimation(Motion.keyboard) { self.height = height }
            UserDefaults.standard.set(Double(height), forKey: Self.defaultsKey)
        }
        if let rise = onNextRise {
            onNextRise = nil
            rise()
        }
    }
}
