import UIKit

/// What the toys share: a clock that only runs while something moves, touches with their speed,
/// and a tap beside the mark opening the search.
class LogoToy: UIView {
    var search: () -> Void = {}
    var barHeight: CGFloat = 0 { didSet { if barHeight != oldValue { setNeedsLayout() } } }

    /// The mark's size on screen, against its drawing's.
    private(set) var scale: CGFloat = 1
    /// Where the mark's centre of mass rests.
    var home: CGPoint {
        let middle = CGPoint(x: LogoMark.size.width / 2, y: LogoMark.size.height / 2)
        return CGPoint(x: bounds.midX, y: (bounds.height - barHeight) / 2) + (LogoMark.centroid - middle) * scale
    }
    /// Where things can fly: down to the top of the bar.
    var room: CGRect { CGRect(x: 0, y: 0, width: bounds.width, height: max(1, bounds.height - barHeight)) }

    private var clock: CADisplayLink?
    private var lastTime: CFTimeInterval = 0
    private var owed: CGFloat = 0
    private var laidOut = CGSize.zero
    private var samples: [(time: TimeInterval, at: CGPoint)] = []
    private var travelled: CGFloat = 0
    private var onMark = false
    private var began: TimeInterval = 0
    private var lastHit: CFTimeInterval = 0

    override init(frame: CGRect) {
        super.init(frame: frame)
        clipsToBounds = true
        isMultipleTouchEnabled = false
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    // MARK: For each toy

    /// Makes the layers, for a new size.
    func build() {}
    /// Moves everything on by `dt`; false once all is still.
    func step(_ dt: CGFloat) -> Bool { false }
    /// Puts the layers where the last step left things.
    func draw() {}
    func isOnMark(_ point: CGPoint) -> Bool { false }
    func pressed(at point: CGPoint, onMark: Bool) {}
    func moved(to point: CGPoint, by delta: CGPoint, onMark: Bool) {}
    func released(at point: CGPoint, velocity: CGPoint, tapped: Bool, onMark: Bool) {}

    // MARK: The clock

    override func layoutSubviews() {
        super.layoutSubviews()
        let size = CGSize(width: bounds.width, height: bounds.height - barHeight)
        guard size != laidOut, size.width > 0, size.height > 0 else { return }
        laidOut = size
        scale = min(size.width * 0.42, 190) / LogoMark.size.width
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        build()
        draw()
        CATransaction.commit()
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window == nil { stop() }
    }

    func wake() {
        guard clock == nil, window != nil else { return }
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
        let elapsed = lastTime == 0 ? link.duration : link.targetTimestamp - lastTime
        lastTime = link.targetTimestamp
        if !advance(by: min(CGFloat(elapsed), 0.05)) { stop() }
    }

    /// In steps of 1/240 s, so a fast throw neither passes through a wall nor depends on the frame rate.
    @discardableResult
    func advance(by time: CGFloat) -> Bool {
        let dt: CGFloat = 1 / 240
        owed += time
        var moving = true
        while owed >= dt, moving {
            owed -= dt
            moving = step(dt)
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        draw()
        CATransaction.commit()
        return moving
    }

    /// A knock, felt as hard as it was, but never as a buzz of many at once.
    func knock(_ strength: CGFloat) {
        let now = CACurrentMediaTime()
        guard strength > 0.08, now - lastHit > 0.05 else { return }
        lastHit = now
        Haptics.hit(min(1, strength))
    }

    // MARK: Touches

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard let touch = touches.first else { return }
        let point = touch.location(in: self)
        samples = [(touch.timestamp, point)]
        travelled = 0
        began = touch.timestamp
        onMark = isOnMark(point)
        pressed(at: point, onMark: onMark)
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard let touch = touches.first, let last = samples.last else { return }
        let point = touch.location(in: self), delta = point - last.at
        travelled += delta.length
        samples.append((touch.timestamp, point))
        samples.removeAll { touch.timestamp - $0.time > 0.07 }
        moved(to: point, by: delta, onMark: onMark)
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard let touch = touches.first else { return }
        let point = touch.location(in: self)
        samples.removeAll { touch.timestamp - $0.time > 0.07 }
        var velocity = CGPoint.zero
        if let first = samples.first, touch.timestamp - first.time > 0.004 {
            velocity = (point - first.at) * (1 / CGFloat(touch.timestamp - first.time))
        }
        let tapped = travelled < 10 && touch.timestamp - began < 0.4
        released(at: point, velocity: tapped ? .zero : velocity, tapped: tapped, onMark: onMark)
        if tapped, !onMark { search() }
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        released(at: samples.last?.at ?? home, velocity: .zero, tapped: false, onMark: onMark)
    }

    override func accessibilityActivate() -> Bool {
        search()
        return true
    }
}
