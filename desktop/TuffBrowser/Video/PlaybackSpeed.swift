import Foundation

/// The speeds a video can play at, and where each is on the slider that chooses one (the video
/// page's and picture in picture's). The labelled speeds are evenly spaced; what's between two of
/// them is spread evenly there.
///
/// 2× is the fastest: above it WebKit shows only the key frames of a video it plays from a file
/// (0–1 new pictures a second at 2.05–3×, where 2× has 60). Streams a page feeds it don't have that.
enum PlaybackSpeed {
    static let labelled: [Double] = [0.5, 1, 2]
    static let stops: [Double] = [0.5, 0.75, 1, 1.25, 1.5, 1.75, 2]

    /// Each change stops the video for up to 0.4 s in WebKit, so a slider that is being dragged waits
    /// until it's let go or has been on one stop for this long, in seconds.
    static let settling = 0.25

    /// From 0 to 1. A site can play at a speed that is none of the stops, or beyond the last.
    static func place(of rate: Double) -> Double {
        let last = labelled.count - 1
        guard rate > labelled[0] else { return 0 }
        guard let i = (0..<last).first(where: { rate <= labelled[$0 + 1] }) else { return 1 }
        return (Double(i) + (rate - labelled[i]) / (labelled[i + 1] - labelled[i])) / Double(last)
    }

    static func nearest(to place: Double) -> Double {
        stops.min { abs(self.place(of: $0) - place) < abs(self.place(of: $1) - place) } ?? 1
    }

    /// The next stop up or down from any speed, for the arrow keys.
    static func step(from rate: Double, by direction: Int) -> Double {
        direction > 0 ? stops.first { $0 > rate + 0.01 } ?? max(rate, stops[stops.count - 1]) : stops.last { $0 < rate - 0.01 } ?? min(rate, stops[0])
    }
}

/// How the knob of a speed slider moves. Held, it is exactly where the pointer is: an animation that
/// starts again with each movement never catches up. Let go, or sent to a stop, it gets there on a
/// spring, which starts with the speed it had. The video page's script does the same with these numbers.
struct SpeedGlide {
    static let frequency = 26.0, damping = 0.72
    /// The spring is still by then, in seconds.
    static let duration = 0.5
    /// The most speed a throw keeps, in slider widths a second, so it goes just past the stop.
    static let topSpeed = 2.0
    /// A pointer that was still for this long before letting go throws nothing.
    static let pause = 0.05

    /// Where it's going, from 0 to 1. Changing only this keeps the knob with the pointer.
    var goal: Double
    private var offset = 0.0
    private var speed = 0.0
    private(set) var began = Date.distantPast

    init(goal: Double) { self.goal = goal }

    func place(at time: Date) -> Double { min(1, max(0, goal + away(after: time.timeIntervalSince(began)))) }

    mutating func move(to place: Double, thrownAt throwing: Double = 0, now: Date = .now) {
        let passed = now.timeIntervalSince(began), left = away(after: passed)
        let going = (away(after: passed + 0.001) - left) / 0.001
        offset = goal + left - place
        speed = going + min(Self.topSpeed, max(-Self.topSpeed, throwing))
        goal = place
        began = now
    }

    private func away(after time: Double) -> Double {
        guard time < Self.duration else { return 0 }
        let t = max(0, time), fade = Self.damping * Self.frequency
        let turn = Self.frequency * (1 - Self.damping * Self.damping).squareRoot()
        return exp(-fade * t) * (offset * cos(turn * t) + (speed + fade * offset) / turn * sin(turn * t))
    }
}
