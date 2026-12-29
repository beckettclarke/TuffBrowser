import Foundation

/// The speeds a video can play at, and where each is on the slider that chooses one (the video
/// page's and picture in picture's). The labelled speeds are evenly spaced; what's between two of
/// them is spread evenly there.
enum PlaybackSpeed {
    static let labelled: [Double] = [0.5, 1, 2, 3]
    static let stops: [Double] = [0.5, 0.75, 1, 1.25, 1.5, 1.75, 2, 2.5, 3]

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
        direction > 0 ? stops.first { $0 > rate + 0.01 } ?? stops[stops.count - 1] : stops.last { $0 < rate - 0.01 } ?? stops[0]
    }
}
