import UIKit

/// The filings on screen, and the finger among them. Its clock runs only while they move.
final class FilingsView: UIView {
    override class var layerClass: AnyClass { CAMetalLayer.self }
    private var metal: CAMetalLayer { layer as! CAMetalLayer }

    var search: () -> Void = {}
    var barHeight: CGFloat = 0 { didSet { if barHeight != oldValue { setNeedsLayout() } } }

    private var filings: Filings?
    private var laidOut = CGSize.zero
    private var clock: CADisplayLink?
    private var lastTime: CFTimeInterval = 0
    /// Time not yet stepped through.
    private var owed: CFTimeInterval = 0
    /// How long until all of them are still, unless something else happens.
    private var settling: CFTimeInterval = 0

    private var finger: CGPoint?
    private var lastSample: (time: TimeInterval, at: CGPoint)?
    private var travelled: CGFloat = 0
    private var ploughed: CGFloat = 0
    private var began: TimeInterval = 0
    private var lastGrain: TimeInterval = 0
    /// The haptics of the filings rushing back, until a finger's among them again.
    private var homecoming: Task<Void, Never>?

    override init(frame: CGRect) {
        super.init(frame: frame)
        isMultipleTouchEnabled = false
        isOpaque = false
        metal.isOpaque = false
        metal.pixelFormat = .bgra8Unorm
        metal.device = MTLCreateSystemDefaultDevice()
        // What was drawn may not have outlived the app being in the background.
        NotificationCenter.default.addObserver(self, selector: #selector(redraw), name: UIApplication.willEnterForegroundNotification, object: nil)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func layoutSubviews() {
        super.layoutSubviews()
        let room = CGSize(width: bounds.width, height: bounds.height - barHeight)
        guard room != laidOut, room.width > 0, room.height > 0, window != nil else { return }
        let first = laidOut == .zero
        laidOut = room
        metal.contentsScale = traitCollection.displayScale
        metal.drawableSize = CGSize(width: bounds.width * metal.contentsScale, height: bounds.height * metal.contentsScale)
        Task { [weak self] in
            guard let shaders = await FilingsShaders.shared.value, let self, self.laidOut == room else { return }
            self.filings = Filings(shaders: shaders, room: room, gathering: first && !UIAccessibility.isReduceMotionEnabled)
            self.wake()
        }
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window == nil { stop() } else { redraw() }
    }

    // MARK: The clock

    @objc private func redraw() { wake(for: 0.1) }

    private func wake(for time: CFTimeInterval = 2.5) {
        settling = max(settling, time)
        guard clock == nil, window != nil, filings != nil else { return }
        let link = CADisplayLink(target: self, selector: #selector(tick))
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 80, maximum: 120, preferred: 120)
        link.add(to: .main, forMode: .common)
        clock = link
        lastTime = 0
        owed = 0
    }

    private func stop() {
        clock?.invalidate()
        clock = nil
    }

    @objc private func tick(_ link: CADisplayLink) {
        guard let filings, UIApplication.shared.applicationState != .background else { return stop() }
        let elapsed = min(lastTime == 0 ? link.duration : link.targetTimestamp - lastTime, 0.05)
        lastTime = link.targetTimestamp
        owed += elapsed
        let steps = Int(owed / Filings.step)
        owed -= Double(steps) * Filings.step
        // A finger that has stopped moving sends nothing: what it carried along comes to rest.
        filings.sweep = filings.sweep * Float(exp(-14 * elapsed))
        filings.press += ((finger == nil ? 0 : 1) - filings.press) * Float(1 - exp(-22 * elapsed))
        if let drawable = metal.nextDrawable() {
            filings.draw(steps: steps, in: drawable.texture, scale: Float(metal.contentsScale), presenting: drawable)
        }
        if finger == nil {
            settling -= elapsed
            if settling <= 0 { stop() }
        }
    }

    // MARK: Touches

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard let touch = touches.first else { return }
        let point = touch.location(in: self)
        finger = point
        lastSample = (touch.timestamp, point)
        began = touch.timestamp
        travelled = 0
        ploughed = 0
        filings?.finger = SIMD2(point)
        filings?.sweep = .zero
        homecoming?.cancel()
        if filings?.covers(point) == true { Haptics.grain(0.6) }
        wake()
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard let touch = touches.first, let last = lastSample else { return }
        let point = touch.location(in: self), moved = hypot(point.x - last.at.x, point.y - last.at.y)
        travelled += moved
        finger = point
        filings?.finger = SIMD2(point)
        let time = touch.timestamp - last.time
        if time > 0.001 {
            let speed = (SIMD2<Float>(point) - SIMD2<Float>(last.at)) / Float(time)
            filings?.sweep = speed * min(1, 1600 / max(1, (speed * speed).sum().squareRoot()))
            lastSample = (touch.timestamp, point)
        }
        if filings?.covers(point) == true {
            ploughed += moved
            // Gritty: uneven, harder the faster it goes, and never so many that they run into a buzz.
            if ploughed > 7, touch.timestamp - lastGrain > 0.028 {
                ploughed = 0
                lastGrain = touch.timestamp
                let speed = time > 0.001 ? min(1, moved / time / 1200) : 0
                Haptics.grain((0.3 + 0.5 * speed) * .random(in: 0.7...1.2))
            }
        }
        wake()
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        let point = finger
        finger = nil
        wake()
        if let point, filings?.covers(point) == true { feelThemReturn() }
        guard let touch = touches.first, let point, travelled < 10, touch.timestamp - began < 0.4 else { return }
        if filings?.covers(point) == true {
            filings?.pulse = 1
        } else {
            search()
        }
    }

    /// They come home a few at a time, then the rest at once.
    private func feelThemReturn() {
        homecoming?.cancel()
        homecoming = Task {
            for (wait, strength) in [(55, 0.25), (45, 0.35), (38, 0.5)] {
                try? await Task.sleep(for: .milliseconds(wait))
                guard !Task.isCancelled else { return }
                Haptics.grain(strength)
            }
            try? await Task.sleep(for: .milliseconds(35))
            guard !Task.isCancelled else { return }
            Haptics.thud()
        }
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        finger = nil
        wake()
    }

    override func accessibilityActivate() -> Bool {
        search()
        return true
    }
}

private extension SIMD2 where Scalar == Float {
    init(_ point: CGPoint) { self.init(Float(point.x), Float(point.y)) }
}
