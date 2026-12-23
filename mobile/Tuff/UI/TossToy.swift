import UIKit

/// Throw the mark: if its point hits an edge first it sticks there, otherwise it clanks off. It hangs
/// from the finger that holds it. Three in a row and the count shows.
final class TossToy: LogoToy {
    enum Mode { case resting, held, flying, stuck, returning }

    private(set) var mode = Mode.resting
    private(set) var streak = 0
    /// The centre of mass and its speed; the mark weighs 1.
    private(set) var position = CGPoint.zero
    private(set) var angle: CGFloat = 0
    private var velocity = CGPoint.zero
    private var spin: CGFloat = 0

    private var grip = CGPoint.zero
    private var finger = CGPoint.zero
    private var stillFor: CGFloat = 0
    private var flownFor: CGFloat = 0
    /// Something else hit first: the point won't stick any more.
    private var spoiled = false
    private var stuckAt = CGPoint.zero
    private var stuckAngle: CGFloat = 0
    private var stuckFor: CGFloat = 0
    private var quiver: CGFloat = 0

    private let mark = CALayer()
    private let light = CAGradientLayer()
    private let count = UILabel()

    private static let gravity: CGFloat = 2200
    private var corners: [CGPoint] { LogoMark.corners.map { ($0 - LogoMark.centroid) * scale } }
    private var tip: CGPoint { (LogoMark.tip - LogoMark.centroid) * scale }
    private var inverseInertia: CGFloat { 1 / pow(LogoMark.size.width * scale * 0.3, 2) }

    override init(frame: CGRect) {
        super.init(frame: frame)
        count.textAlignment = .center
        count.textColor = UIColor(white: 1, alpha: 0.1)
        count.font = .systemFont(ofSize: 220, weight: .black)
        count.alpha = 0
        addSubview(count)
        light.colors = [UIColor(white: 1, alpha: 0.55), UIColor(white: 1, alpha: 0.1), UIColor(white: 0, alpha: 0.5)].map(\.cgColor)
        light.locations = [0, 0.4, 1]
        mark.addSublayer(light)
        mark.shadowOpacity = 0.6
        mark.shadowRadius = 16
        mark.shadowOffset = .zero
        layer.addSublayer(mark)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func build() {
        let size = CGSize(width: LogoMark.size.width * scale, height: LogoMark.size.height * scale)
        let path = LogoMark.path(scale: scale)
        mark.bounds = CGRect(origin: .zero, size: size)
        mark.anchorPoint = CGPoint(x: LogoMark.centroid.x / LogoMark.size.width, y: LogoMark.centroid.y / LogoMark.size.height)
        mark.contents = LogoMark.image(scale: scale, lit: false).cgImage
        mark.shadowPath = path
        light.frame = mark.bounds
        let mask = CAShapeLayer()
        mask.path = path
        light.mask = mask
        count.frame = room
        mode = .resting
        position = home
        angle = 0
        velocity = .zero
        spin = 0
    }

    override func draw() {
        mark.position = position
        mark.setAffineTransform(CGAffineTransform(rotationAngle: angle))
        // The light stays above while the mark turns under it.
        let up = CGPoint(x: 0, y: -0.5).rotated(-angle)
        light.startPoint = CGPoint(x: 0.5, y: 0.5) + up
        light.endPoint = CGPoint(x: 0.5, y: 0.5) - up
    }

    // MARK: Touches

    override func isOnMark(_ point: CGPoint) -> Bool {
        let local = (point - position).rotated(-angle) + LogoMark.centroid * scale
        let path = LogoMark.path(scale: scale)
        return path.contains(local) || path.copy(strokingWithWidth: 44, lineCap: .round, lineJoin: .round, miterLimit: 1).contains(local)
    }

    override func pressed(at point: CGPoint, onMark: Bool) {
        guard onMark, mode != .stuck else { return }
        hold(at: point)
    }

    private func hold(at point: CGPoint) {
        grip = (point - position).rotated(-angle)
        finger = point
        mode = .held
        Haptics.tap()
        wake()
    }

    override func moved(to point: CGPoint, by delta: CGPoint, onMark: Bool) {
        guard onMark else { return }
        if mode == .stuck { hold(at: point - delta) }
        let room = room
        finger = CGPoint(x: min(max(point.x, room.minX), room.maxX), y: min(max(point.y, room.minY), room.maxY))
    }

    override func released(at point: CGPoint, velocity thrown: CGPoint, tapped: Bool, onMark: Bool) {
        guard onMark else { return }
        if mode == .stuck {
            if tapped {
                Haptics.tap()
                goHome()
            }
        } else if mode == .held {
            if tapped {
                // A tap tosses it up.
                let side: CGFloat = Bool.random() ? 1 : -1
                launch(velocity: CGPoint(x: side * .random(in: 60...260), y: -.random(in: 900...1200)), spin: side * .random(in: 5...9))
            } else {
                launch(velocity: thrown, spin: spin)
            }
        }
    }

    func launch(velocity: CGPoint, spin: CGFloat) {
        self.velocity = velocity.limited(to: 4200)
        self.spin = min(max(spin, -22), 22)
        mode = .flying
        stillFor = 0
        flownFor = 0
        spoiled = false
        wake()
    }

    private func goHome() {
        mode = .returning
        wake()
    }

    // MARK: Movement

    override func step(_ dt: CGFloat) -> Bool {
        switch mode {
        case .resting: return false
        case .held: swing(dt)
        case .flying: fly(dt)
        case .stuck: return shake(dt)
        case .returning: return comeBack(dt)
        }
        return true
    }

    /// Held at one point and free to turn round it, as if from a pin.
    private func swing(_ dt: CGFloat) {
        velocity.y += Self.gravity * dt
        let arm = grip.rotated(angle), inverse = inverseInertia
        let moving = velocity + CGPoint(x: -spin * arm.y, y: spin * arm.x)
        let wanted = (moving + (position + arm - finger) * 45) * -1
        let a = 1 + inverse * arm.y * arm.y, b = -inverse * arm.x * arm.y, d = 1 + inverse * arm.x * arm.x
        let determinant = a * d - b * b
        let push = CGPoint(x: (d * wanted.x - b * wanted.y) / determinant, y: (a * wanted.y - b * wanted.x) / determinant)
        velocity = velocity + push
        spin += inverse * arm.cross(push)
        spin *= exp(-2.5 * dt)
        position = position + velocity * dt
        angle += spin * dt
    }

    private func fly(_ dt: CGFloat) {
        velocity.y += Self.gravity * dt
        position = position + velocity * dt
        angle += spin * dt
        flownFor += dt
        let room = room
        let walls: [(normal: CGPoint, edge: CGFloat)] = [
            (CGPoint(x: 1, y: 0), room.minX), (CGPoint(x: -1, y: 0), -room.maxX),
            (CGPoint(x: 0, y: 1), room.minY), (CGPoint(x: 0, y: -1), -room.maxY),
        ]
        for wall in walls where hit(wall.normal, edge: wall.edge) { return }

        stillFor = velocity.length < 30 && abs(spin) < 0.5 ? stillFor + dt : 0
        if stillFor > 0.45 || flownFor > 7 {
            setStreak(0)
            goHome()
        }
    }

    /// Bounces off a wall, or sticks in it: true if it stuck.
    private func hit(_ normal: CGPoint, edge: CGFloat) -> Bool {
        let arms = corners.map { $0.rotated(angle) }
        let depths = arms.map { (position + $0).dot(normal) - edge }
        guard let deepest = depths.indices.min(by: { depths[$0] < depths[$1] }), depths[deepest] < 0 else { return false }
        let arm = arms[deepest]
        let speed = velocity + CGPoint(x: -spin * arm.y, y: spin * arm.x)
        let into = -speed.dot(normal)

        let pointing = CGPoint(x: LogoMark.tipDirection.dx, y: LogoMark.tipDirection.dy).rotated(angle).dot(normal * -1)
        if LogoMark.corners[deepest] == LogoMark.tip, !spoiled, into > 420, pointing > 0.72 {
            // The point goes in past the edge.
            let corner = position + arm
            stuckAt = corner - normal * (corner.dot(normal) - edge + min(26, 10 + into * 0.007))
            stuckAngle = angle
            stuckFor = 0
            quiver = (spin < 0 ? -1 : 1) * min(0.2, 0.06 + into * 0.00005)
            velocity = .zero
            spin = 0
            mode = .stuck
            knock(1)
            setStreak(streak + 1)
            return true
        }

        position = position - normal * depths[deepest]
        guard into > 0 else { return false }
        let inverse = inverseInertia, along = CGPoint(x: -normal.y, y: normal.x)
        let bounce: CGFloat = into > 150 ? 0.42 : 0
        let turn = arm.cross(normal), slide = arm.cross(along)
        let push = (1 + bounce) * into / (1 + inverse * turn * turn)
        let grip = min(max(-speed.dot(along) / (1 + inverse * slide * slide), -0.4 * push), 0.4 * push)
        let impulse = normal * push + along * grip
        velocity = velocity + impulse
        spin += inverse * arm.cross(impulse)
        if into > 200 {
            spoiled = true
            knock(into / 2200)
        }
        return false
    }

    /// Quivers in the wall, round its point, until it's still.
    private func shake(_ dt: CGFloat) -> Bool {
        stuckFor += dt
        let left = quiver * exp(-6 * stuckFor)
        let done = abs(left) < 0.0008
        angle = stuckAngle + (done ? 0 : left * sin(58 * stuckFor))
        position = stuckAt - tip.rotated(angle)
        return !done
    }

    private func comeBack(_ dt: CGFloat) -> Bool {
        let upright = (angle / (2 * .pi)).rounded() * 2 * .pi
        let away = position - home
        velocity = velocity + (away * -130 - velocity * 17) * dt
        spin += (-130 * (angle - upright) - 17 * spin) * dt
        position = position + velocity * dt
        angle += spin * dt
        guard away.length < 0.3, velocity.length < 4, abs(angle - upright) < 0.003, abs(spin) < 0.05 else { return true }
        position = home
        angle = 0
        velocity = .zero
        spin = 0
        mode = .resting
        return false
    }

    private func setStreak(_ value: Int) {
        guard value != streak else { return }
        streak = value
        let shown = value >= 3
        if shown { count.text = "\(value)" }
        if shown { count.transform = CGAffineTransform(scaleX: 1.12, y: 1.12) }
        UIView.animate(springDuration: 0.4, bounce: 0.3, options: .allowUserInteraction) {
            count.alpha = shown ? 1 : 0
            count.transform = .identity
        }
    }
}
