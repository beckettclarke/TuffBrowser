import Observation
import SwiftUI
import UIKit

/// How the search panel moves.
enum Motion {
    /// Quick, no bounce: up in about 0.2 s (measured at
    /// 60 fps: it starts a few frames before the keyboard shows and is done as the keyboard is).
    static let panel = Animation.spring(duration: 0.22, bounce: 0)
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
        guard frame.minY < screen.bounds.maxY, frame.maxY >= screen.bounds.maxY - 1, height > 100 else { return }
        guard abs(height - self.height) > 0.5 else { return }
        withAnimation(Motion.panel) { self.height = height }
        UserDefaults.standard.set(Double(height), forKey: Self.defaultsKey)
    }
}
