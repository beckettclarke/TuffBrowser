import SwiftUI

/// Shown while the on-device model works on an answer: a grid of dots with a wave running through it,
/// and text with a highlight sweeping across. Both are Core Animation, so neither redraws SwiftUI.
struct ThinkingIndicator: View {
    let text: String
    @Environment(\.accent) private var accent
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        HStack(spacing: 9) {
            LoopingLayers<DotWaveView>(color: NSColor(accent), reduceMotion: reduceMotion)
                .frame(width: 15, height: 15)
            label
                // The dim text sets the size; the shimmer is drawn over it, in the letters' shape.
                .hidden()
                .overlay {
                    LoopingLayers<ShimmerView>(color: colorScheme == .dark ? .white : .black, reduceMotion: reduceMotion)
                        .mask { label }
                }
        }
        .allowsHitTesting(false)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(text)
    }

    private var label: some View {
        Text(text).font(.system(size: 12.5, weight: .medium)).lineLimit(1).fixedSize()
    }
}

/// A view whose layers run a looping animation, started again whenever it joins a window (Core
/// Animation drops animations from layers that leave the screen).
private class LoopingLayerView: NSView {
    var color = NSColor.white { didSet { if color != oldValue { updateColors() } } }
    var reduceMotion = false { didSet { if reduceMotion != oldValue { animate() } } }

    override required init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        buildLayers()
        updateColors()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil { animate() }
    }

    func buildLayers() {}
    func updateColors() {}
    func animate() {}
}

private struct LoopingLayers<Content: LoopingLayerView>: NSViewRepresentable {
    let color: NSColor
    let reduceMotion: Bool

    func makeNSView(context: Context) -> Content { Content(frame: .zero) }

    func updateNSView(_ view: Content, context: Context) {
        view.color = color
        view.reduceMotion = reduceMotion
    }
}

/// Nine dots that swell and brighten one diagonal after another, from the top left.
private final class DotWaveView: LoopingLayerView {
    private static let side = 3
    private static let duration = 1.3
    private var dots: [CALayer] = []

    override func buildLayers() {
        dots = (0..<Self.side * Self.side).map { _ in
            let dot = CALayer()
            dot.opacity = 0.25
            layer?.addSublayer(dot)
            return dot
        }
    }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let cell = bounds.width / CGFloat(Self.side)
        let size = cell * 0.68
        for (index, dot) in dots.enumerated() {
            let (row, column) = index.quotientAndRemainder(dividingBy: Self.side)
            dot.bounds = CGRect(x: 0, y: 0, width: size, height: size)
            dot.cornerRadius = size / 2
            dot.position = CGPoint(x: (CGFloat(column) + 0.5) * cell, y: bounds.height - (CGFloat(row) + 0.5) * cell)
        }
        CATransaction.commit()
    }

    override func updateColors() {
        let fill = (color.usingColorSpace(.deviceRGB) ?? color).cgColor
        dots.forEach { $0.backgroundColor = fill }
    }

    override func animate() {
        for (index, dot) in dots.enumerated() {
            let (row, column) = index.quotientAndRemainder(dividingBy: Self.side)
            let fade = pulse("opacity", low: 0.25, high: 1)
            let swell = pulse("transform.scale", low: 0.7, high: 1.08)
            let wave = CAAnimationGroup()
            // With Reduce Motion the dots only fade.
            wave.animations = reduceMotion ? [fade] : [fade, swell]
            wave.duration = Self.duration
            wave.repeatCount = .infinity
            wave.isRemovedOnCompletion = false
            // Starts part way in, rather than late, so no dot waits for its first turn.
            wave.timeOffset = Self.duration - Double(row + column) * 0.13
            dot.add(wave, forKey: "wave")
        }
    }

    private func pulse(_ keyPath: String, low: Double, high: Double) -> CAAnimation {
        let pulse = CAKeyframeAnimation(keyPath: keyPath)
        pulse.values = [low, high, low, low]
        pulse.keyTimes = [0, 0.28, 0.7, 1]
        pulse.timingFunctions = [.init(name: .easeOut), .init(name: .easeInEaseOut), .init(name: .linear)]
        pulse.duration = Self.duration
        return pulse
    }
}

/// A dim fill with a bright band sweeping from left to right.
private final class ShimmerView: LoopingLayerView {
    private let gradient = CAGradientLayer()

    override func buildLayers() {
        gradient.startPoint = CGPoint(x: 0, y: 0.5)
        gradient.endPoint = CGPoint(x: 1, y: 0.5)
        gradient.locations = [-0.7, -0.35, 0]
        layer?.addSublayer(gradient)
    }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        gradient.frame = bounds
        CATransaction.commit()
    }

    override func updateColors() {
        gradient.colors = [0.42, 1, 0.42].map { color.withAlphaComponent($0).cgColor }
    }

    override func animate() {
        gradient.removeAnimation(forKey: "sweep")
        guard !reduceMotion else { return }
        let sweep = CABasicAnimation(keyPath: "locations")
        sweep.fromValue = [-0.7, -0.35, 0]
        sweep.toValue = [1, 1.35, 1.7]
        sweep.duration = 1.9
        sweep.repeatCount = .infinity
        sweep.isRemovedOnCompletion = false
        gradient.add(sweep, forKey: "sweep")
    }
}
