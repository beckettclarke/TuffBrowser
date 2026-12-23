import UIKit

/// Hit the mark: it clangs, sparks and cracks, and in the end bursts, and the pieces snap back together.
final class SmashToy: LogoToy {
    private struct Shard {
        let layer: CALayer
        /// Where its middle belongs, from the mark's centre of mass.
        let place: CGPoint
        let radius: CGFloat
        /// Its outline, for the cracks round it.
        let edge: CGPath
        var position = CGPoint.zero
        var velocity = CGPoint.zero
        var angle: CGFloat = 0
        var spin: CGFloat = 0
        var delay: CGFloat = 0
    }

    static let hitsToBurst = 8
    private(set) var hits = 0
    private(set) var isBurst = false
    private var shards: [Shard] = []
    private var cracked: Set<Int> = []
    private var burstFor: CGFloat = 0

    /// Knocked about its resting place.
    private var offset = CGPoint.zero
    private var velocity = CGPoint.zero
    private var angle: CGFloat = 0
    private var spin: CGFloat = 0
    private var size: CGFloat = 1
    private var sizeSpeed: CGFloat = 0

    private let mark = CALayer()
    private let cracks = CAShapeLayer()
    private let crackLight = CAShapeLayer()

    override init(frame: CGRect) {
        super.init(frame: frame)
        cracks.strokeColor = UIColor(white: 0.06, alpha: 0.95).cgColor
        cracks.lineWidth = 1.6
        crackLight.strokeColor = UIColor(white: 1, alpha: 0.7).cgColor
        crackLight.lineWidth = 1
        for line in [crackLight, cracks] {
            line.fillColor = nil
            line.lineJoin = .bevel
            mark.addSublayer(line)
        }
        mark.shadowOpacity = 0.6
        mark.shadowRadius = 16
        mark.shadowOffset = .zero
        layer.addSublayer(mark)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func build() {
        mend()
        let path = LogoMark.path(scale: scale)
        mark.bounds = CGRect(x: 0, y: 0, width: LogoMark.size.width * scale, height: LogoMark.size.height * scale)
        mark.anchorPoint = CGPoint(x: LogoMark.centroid.x / LogoMark.size.width, y: LogoMark.centroid.y / LogoMark.size.height)
        mark.contents = LogoMark.image(scale: scale).cgImage
        mark.shadowPath = path
        for line in [cracks, crackLight] {
            line.frame = mark.bounds
            let mask = CAShapeLayer()
            mask.path = path
            line.mask = mask
        }
        crackLight.frame.origin = CGPoint(x: 0.8, y: 1)
    }

    override func draw() {
        mark.position = home + offset
        mark.setAffineTransform(CGAffineTransform(rotationAngle: angle).scaledBy(x: size, y: size))
        guard isBurst else { return }
        for shard in shards {
            shard.layer.position = shard.position
            shard.layer.setAffineTransform(CGAffineTransform(rotationAngle: shard.angle))
        }
    }

    // MARK: Hitting

    override func isOnMark(_ point: CGPoint) -> Bool {
        let local = point - home + LogoMark.centroid * scale
        let path = LogoMark.path(scale: scale)
        return path.contains(local) || path.copy(strokingWithWidth: 36, lineCap: .round, lineJoin: .round, miterLimit: 1).contains(local)
    }

    /// On the press, not the lift: a hit has to land at once.
    override func pressed(at point: CGPoint, onMark: Bool) {
        if onMark { hit(at: point) }
    }

    func hit(at point: CGPoint) {
        guard !isBurst else { return }
        let from = point - home
        if shards.isEmpty { split(around: from) }
        hits += 1
        spark(at: point, count: 6 + hits)
        if hits >= Self.hitsToBurst { return burst(from: from) }

        knock(0.45 + 0.55 * CGFloat(hits) / CGFloat(Self.hitsToBurst))
        let hard = 0.6 + 0.6 * CGFloat(hits) / CGFloat(Self.hitsToBurst)
        velocity = velocity + CGPoint(x: -from.x * 5, y: 260) * hard
        spin += from.x * 0.09 * hard
        sizeSpeed -= 1.7 * hard

        // The pieces nearest to the hit come loose first; more with each.
        let more = max(1, (shards.count - 2) / (Self.hitsToBurst - 1))
        let next = shards.indices.filter { !cracked.contains($0) }
            .sorted { (shards[$0].place - from).length < (shards[$1].place - from).length }
        cracked.formUnion(next.prefix(more))
        let lines = CGMutablePath()
        for index in cracked { lines.addPath(shards[index].edge) }
        cracks.path = lines
        crackLight.path = lines
        wake()
    }

    /// Breaks the mark, still in one piece to look at, into shards smaller near `hit`.
    private func split(around hit: CGPoint) {
        let path = LogoMark.path(scale: scale), whole = path.boundingBox.insetBy(dx: -30, dy: -30)
        let picture = UIImage(cgImage: LogoMark.image(scale: scale).cgImage!, scale: traitCollection.displayScale, orientation: .up)
        let middle = LogoMark.centroid * scale
        var seeds: [CGPoint] = []
        for _ in 0..<400 where seeds.count < 24 {
            let near = seeds.count < 9
            let point = near
                ? hit + middle + CGPoint(x: .random(in: 0.1...0.45) * path.boundingBox.width, y: 0).rotated(.random(in: 0...(2 * .pi)))
                : CGPoint(x: .random(in: 0...path.boundingBox.width), y: .random(in: 0...path.boundingBox.height))
            guard path.contains(point), !seeds.contains(where: { ($0 - point).length < 11 * scale }) else { continue }
            seeds.append(point)
        }
        shards = seeds.compactMap { seed in
            var cell = [CGPoint(x: whole.minX, y: whole.minY), CGPoint(x: whole.maxX, y: whole.minY),
                        CGPoint(x: whole.maxX, y: whole.maxY), CGPoint(x: whole.minX, y: whole.maxY)]
            for other in seeds where other != seed { cell = Self.cut(cell, nearer: seed, than: other) }
            guard cell.count > 2 else { return nil }
            let outline = CGMutablePath()
            outline.addLines(between: cell)
            outline.closeSubpath()
            let piece = path.intersection(outline)
            let box = piece.boundingBox
            guard !piece.isEmpty, box.width > 1, box.height > 1 else { return nil }
            let image = UIGraphicsImageRenderer(size: box.size).image { renderer in
                let context = renderer.cgContext
                context.translateBy(x: -box.minX, y: -box.minY)
                context.addPath(piece)
                context.clip()
                picture.draw(in: CGRect(origin: .zero, size: mark.bounds.size))
                context.addPath(piece)
                context.setStrokeColor(UIColor(white: 0.2, alpha: 0.6).cgColor)
                context.setLineWidth(2)
                context.strokePath()
            }
            let layer = CALayer()
            layer.contents = image.cgImage
            layer.bounds = CGRect(origin: .zero, size: box.size)
            return Shard(layer: layer, place: CGPoint(x: box.midX, y: box.midY) - middle,
                         radius: min(box.width, box.height) / 2, edge: outline)
        }
    }

    /// What's left of a polygon on `seed`'s side of the line half way to `other`.
    private static func cut(_ polygon: [CGPoint], nearer seed: CGPoint, than other: CGPoint) -> [CGPoint] {
        let along = other - seed, middle = (seed + other) * 0.5
        var kept: [CGPoint] = []
        for (a, b) in zip(polygon, polygon.dropFirst() + polygon.prefix(1)) {
            let da = (a - middle).dot(along), db = (b - middle).dot(along)
            if da <= 0 { kept.append(a) }
            if (da < 0 && db > 0) || (da > 0 && db < 0) { kept.append(a + (b - a) * (da / (da - db))) }
        }
        return kept
    }

    private func burst(from hit: CGPoint) {
        isBurst = true
        burstFor = 0
        knock(1)
        mark.isHidden = true
        for index in shards.indices {
            let away = shards[index].place - hit
            let direction = away.length > 1 ? away * (1 / away.length) : CGPoint(x: 0, y: -1)
            shards[index].position = home + offset + shards[index].place.rotated(angle)
            shards[index].angle = angle
            shards[index].velocity = direction * .random(in: 350...1150) + CGPoint(x: .random(in: -120...120), y: -.random(in: 120...520))
            shards[index].spin = .random(in: -14...14)
            shards[index].delay = .random(in: 0...0.22)
            layer.addSublayer(shards[index].layer)
        }
        wake()
    }

    /// Whole again, with nothing left of the shards.
    private func mend() {
        shards.forEach { $0.layer.removeFromSuperlayer() }
        shards = []
        cracked = []
        hits = 0
        isBurst = false
        cracks.path = nil
        crackLight.path = nil
        mark.isHidden = false
        offset = .zero
        velocity = .zero
        angle = 0
        spin = 0
        size = 1
        sizeSpeed = 0
    }

    private func spark(at point: CGPoint, count: Int) {
        for _ in 0..<count {
            let spark = CALayer(), direction = CGFloat.random(in: 0...(2 * .pi)), reach = CGFloat.random(in: 40...130)
            spark.backgroundColor = UIColor(red: 1, green: .random(in: 0.7...0.95), blue: 0.55, alpha: 1).cgColor
            spark.bounds = CGRect(x: 0, y: 0, width: .random(in: 5...13), height: 1.8)
            spark.cornerRadius = 0.9
            spark.position = point
            spark.setAffineTransform(CGAffineTransform(rotationAngle: direction))
            spark.opacity = 0
            spark.zPosition = 1
            layer.addSublayer(spark)
            let move = CABasicAnimation(keyPath: "position"), fade = CABasicAnimation(keyPath: "opacity"), both = CAAnimationGroup()
            move.fromValue = point
            move.toValue = point + CGPoint(x: reach, y: 0).rotated(direction)
            fade.fromValue = 1
            fade.toValue = 0
            both.animations = [move, fade]
            both.duration = .random(in: 0.2...0.45)
            both.timingFunction = CAMediaTimingFunction(name: .easeOut)
            spark.add(both, forKey: nil)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { spark.removeFromSuperlayer() }
        }
    }

    // MARK: Movement

    override func step(_ dt: CGFloat) -> Bool {
        if isBurst { return scatter(dt) }
        velocity = velocity + (offset * -900 - velocity * 26) * dt
        offset = offset + velocity * dt
        spin += (-900 * angle - 22 * spin) * dt
        angle += spin * dt
        sizeSpeed += (-900 * (size - 1) - 26 * sizeSpeed) * dt
        size += sizeSpeed * dt
        guard offset.length < 0.1, velocity.length < 2, abs(angle) < 0.001, abs(spin) < 0.02,
              abs(size - 1) < 0.001, abs(sizeSpeed) < 0.02 else { return true }
        offset = .zero
        angle = 0
        size = 1
        return false
    }

    private func scatter(_ dt: CGFloat) -> Bool {
        burstFor += dt
        let room = room, home = home
        var together = true
        for index in shards.indices {
            var shard = shards[index]
            if burstFor < 0.95 + shard.delay {
                together = false
                shard.velocity.y += 1500 * dt
                shard.position = shard.position + shard.velocity * dt
                let inner = room.insetBy(dx: shard.radius, dy: shard.radius)
                if (shard.position.x < inner.minX && shard.velocity.x < 0) || (shard.position.x > inner.maxX && shard.velocity.x > 0) {
                    shard.velocity.x *= -0.5
                }
                if shard.position.y > inner.maxY, shard.velocity.y > 0 {
                    shard.position.y = inner.maxY
                    shard.velocity = CGPoint(x: shard.velocity.x * 0.7, y: shard.velocity.y * -0.4)
                    shard.spin *= 0.6
                }
            } else {
                let target = home + shard.place, away = shard.position - target
                let upright = (shard.angle / (2 * .pi)).rounded() * 2 * .pi
                shard.velocity = shard.velocity + (away * -240 - shard.velocity * 30) * dt
                shard.position = shard.position + shard.velocity * dt
                shard.spin += (-240 * (shard.angle - upright) - 30 * shard.spin) * dt
                if away.length > 1.2 || abs(shard.angle - upright) > 0.03 { together = false }
            }
            shard.angle += shard.spin * dt
            shards[index] = shard
        }
        if together {
            mend()
            sizeSpeed = 3.2
            knock(1)
        }
        return true
    }
}
