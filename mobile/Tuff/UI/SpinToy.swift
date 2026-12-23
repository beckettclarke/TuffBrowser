import UIKit

/// Spin the mark on its point like a top: a swipe across sets it going, and as it slows it wobbles,
/// falls over and hops back up.
final class SpinToy: LogoToy {
    enum Mode { case standing, falling, lying }

    private(set) var mode = Mode.standing
    /// Round the upright axis.
    private(set) var turn: CGFloat = 0
    private(set) var speed: CGFloat = 0
    /// How far it has gone from standing as the logo does to balancing with its weight over the point.
    private var balance: CGFloat = 0
    /// Falling over, in the plane of the screen.
    private var roll: CGFloat = 0
    private var rollSpeed: CGFloat = 0
    private var hop: CGFloat = 0
    private var hopSpeed: CGFloat = 0
    /// The wobble: how far it leans, and which way, going round.
    private var lean: CGFloat = 0
    private var leanTowards: CGFloat = 0
    private var held = false
    /// Spun hard enough to end in a fall, not just turned a little.
    private var launched = false
    private var lyingFor: CGFloat = 0
    private var lastTick = 0

    private let mark = CATransformLayer()
    private let shadow = CAGradientLayer()
    private var shades: [CALayer] = []

    private static let gravity: CGFloat = 2400
    /// How far its weight is off its point when it stands as the logo does.
    private static let offBalance: CGFloat = {
        let up = LogoMark.centroid - LogoMark.tip
        return atan2(up.x, -up.y)
    }()

    override init(frame: CGRect) {
        super.init(frame: frame)
        shadow.type = .radial
        shadow.colors = [UIColor(white: 0, alpha: 0.75).cgColor, UIColor(white: 0, alpha: 0).cgColor]
        shadow.startPoint = CGPoint(x: 0.5, y: 0.5)
        shadow.endPoint = CGPoint(x: 1, y: 1)
        layer.addSublayer(shadow)
        layer.addSublayer(mark)
        var perspective = CATransform3DIdentity
        perspective.m34 = -1 / 800
        layer.sublayerTransform = perspective
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func build() {
        let size = CGSize(width: LogoMark.size.width * scale, height: LogoMark.size.height * scale)
        let anchor = CGPoint(x: LogoMark.tip.x / LogoMark.size.width, y: LogoMark.tip.y / LogoMark.size.height)
        let path = LogoMark.path(scale: scale), image = LogoMark.image(scale: scale).cgImage
        let thickness = 20 * scale, slices = 14
        mark.sublayers?.forEach { $0.removeFromSuperlayer() }
        shades = []
        func add(_ piece: CALayer, z: CGFloat) {
            piece.bounds = CGRect(origin: .zero, size: size)
            piece.anchorPoint = anchor
            piece.position = .zero
            piece.zPosition = z
            mark.addSublayer(piece)
        }
        // Its thickness is a stack of slices, close enough together to look solid.
        for slice in 0...slices {
            let part = CGFloat(slice) / CGFloat(slices), piece = CAShapeLayer()
            piece.path = path
            piece.fillColor = UIColor(white: 0.36 + 0.12 * abs(part - 0.5), alpha: 1).cgColor
            add(piece, z: (part - 0.5) * thickness)
        }
        for side: CGFloat in [-1, 1] {
            let face = CALayer(), shade = CAShapeLayer()
            face.contents = image
            add(face, z: side * (thickness / 2 + 0.3))
            shade.path = path
            shade.fillColor = UIColor.black.cgColor
            add(shade, z: side * (thickness / 2 + 0.6))
            shades.append(shade)
        }
        shadow.bounds = CGRect(x: 0, y: 0, width: 130 * scale, height: 22 * scale)
    }

    private var foot: CGPoint {
        let offset = (LogoMark.tip - LogoMark.centroid) * scale
        return CGPoint(x: home.x + offset.x * (1 - balance), y: home.y + offset.y)
    }

    override func draw() {
        let foot = foot
        mark.position = CGPoint(x: foot.x, y: foot.y + hop)
        var transform = CATransform3DMakeRotation(roll, 0, 0, 1)
        transform = CATransform3DRotate(transform, lean, cos(leanTowards), 0, sin(leanTowards))
        transform = CATransform3DRotate(transform, turn, 0, 1, 0)
        transform = CATransform3DRotate(transform, -Self.offBalance * balance, 0, 0, 1)
        mark.transform = transform
        let edgeOn = Float(1 - abs(cos(turn)))
        shades.forEach { $0.opacity = 0.6 * edgeOn }
        shadow.position = CGPoint(x: foot.x + sin(roll) * 60 * scale, y: foot.y + 3)
        let height = 1 + hop / 160
        shadow.transform = CATransform3DMakeScale(max(0.4, height) * (1 + abs(roll) * 0.7), max(0.4, height), 1)
    }

    // MARK: Touches

    override func isOnMark(_ point: CGPoint) -> Bool {
        let size = CGSize(width: LogoMark.size.width * scale, height: LogoMark.size.height * scale)
        return CGRect(x: home.x - size.width / 2, y: home.y - LogoMark.centroid.y * scale, width: size.width, height: size.height)
            .insetBy(dx: -20, dy: -20).contains(point)
    }

    override func moved(to point: CGPoint, by delta: CGPoint, onMark: Bool) {
        if !held {
            held = true
            stand()
        }
        turn += delta.x * 0.02
        speed = 0
        wake()
    }

    override func released(at point: CGPoint, velocity: CGPoint, tapped: Bool, onMark: Bool) {
        held = false
        if tapped {
            guard onMark else { return }
            stand()
            push(speed < 0 ? -14 : 14)
        } else {
            push(velocity.x * 0.018)
        }
    }

    func push(_ amount: CGFloat) {
        speed = min(max(speed + amount, -48), 48)
        launched = abs(speed) > 5
        if launched { Haptics.tap() }
        wake()
    }

    /// Up again, with a hop if it was down.
    private func stand() {
        guard mode != .standing else { return }
        mode = .standing
        launched = false
        hopSpeed = -560
        Haptics.tap()
    }

    // MARK: Movement

    override func step(_ dt: CGFloat) -> Bool {
        if !held { turn += speed * dt }
        let half = Int((turn / .pi).rounded(.down))
        if half != lastTick {
            lastTick = half
            if abs(speed) < 14, mode == .standing { Haptics.select() }
        }
        balance += ((mode == .standing ? min(1, abs(speed) / 8) : 0) - balance) * min(1, 6 * dt)
        if hop < 0 || hopSpeed < 0 {
            hopSpeed += Self.gravity * dt
            hop += hopSpeed * dt
            if hop >= 0 {
                hop = 0
                hopSpeed = 0
                knock(0.6)
            }
        }
        switch mode {
        case .standing: return spin(dt)
        case .falling: fall(dt)
        case .lying:
            settleTurn(dt)
            lyingFor += dt
            if lyingFor > 0.55 { stand() }
        }
        return true
    }

    /// True while anything moves.
    private func spin(_ dt: CGFloat) -> Bool {
        rollSpeed += (-190 * roll - 19 * rollSpeed) * dt
        roll += rollSpeed * dt
        let wobble = launched && !held ? max(0, 1 - abs(speed) / 11) : 0
        lean += (0.34 * wobble * wobble - lean) * min(1, 8 * dt)
        leanTowards += (3 + 5 * wobble) * dt
        if held { return true }
        if launched {
            speed -= (0.32 * speed + (speed < 0 ? -1.1 : 1.1)) * dt
            if abs(speed) < 1.6 {
                mode = .falling
                // Over to the side it was leaning.
                let side: CGFloat = sin(leanTowards) > 0 ? 1 : -1
                roll += side * lean * 0.5
                rollSpeed = side * 0.8
            }
            return true
        }
        settleTurn(dt)
        let facing = (turn / (2 * .pi)).rounded() * 2 * .pi
        guard abs(turn - facing) < 0.003, abs(speed) < 0.03, abs(roll) < 0.002, abs(rollSpeed) < 0.02,
              lean < 0.002, balance < 0.003, hop == 0 else { return true }
        turn = 0
        speed = 0
        roll = 0
        rollSpeed = 0
        lean = 0
        balance = 0
        return false
    }

    /// Round to facing front.
    private func settleTurn(_ dt: CGFloat) {
        let facing = (turn / (2 * .pi)).rounded() * 2 * .pi
        speed += (-60 * (turn - facing) - 11 * speed) * dt
    }

    private func fall(_ dt: CGFloat) {
        settleTurn(dt)
        lean += -lean * min(1, 10 * dt)
        // Past its balance to the right it falls right; pushed far enough left, left.
        let weight = roll + (rollSpeed < 0 && roll < 0 ? 0 : Self.offBalance * (1 - balance))
        rollSpeed += 34 * sin(weight) * dt
        roll += rollSpeed * dt
        let lowest = LogoMark.corners.map { ($0 - LogoMark.tip).rotated(roll).y }.max() ?? 0
        guard lowest > 1, abs(roll) > 0.2 else { return }
        roll -= rollSpeed * dt
        knock(abs(rollSpeed) / 6)
        if abs(rollSpeed) < 0.7 {
            rollSpeed = 0
            lyingFor = 0
            mode = .lying
        } else {
            rollSpeed *= -0.34
        }
    }
}
