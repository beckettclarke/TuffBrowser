import XCTest
@testable import Tuff

/// The start screen's toys, moved on by hand rather than by the screen's clock.
@MainActor
final class LogoToyTests: XCTestCase {
    private func make<T: LogoToy>(_ toy: T) -> T {
        toy.barHeight = 76
        toy.frame = CGRect(x: 0, y: 0, width: 402, height: 874)
        toy.layoutIfNeeded()
        return toy
    }

    private func run(_ toy: LogoToy, for seconds: Double) {
        for _ in 0..<Int(seconds * 120) where !toy.advance(by: 1.0 / 120) { return }
    }

    func testDroppedPointFirstItSticksAndCounts() {
        let toy = make(TossToy())
        for throwCount in 1...3 {
            toy.launch(velocity: .zero, spin: 0)
            run(toy, for: 3)
            XCTAssertEqual(toy.mode, .stuck)
            XCTAssertEqual(toy.streak, throwCount)
            toy.released(at: toy.position, velocity: .zero, tapped: true, onMark: true)
            run(toy, for: 3)
            XCTAssertEqual(toy.mode, .resting)
        }
    }

    /// However it's thrown, it stays on screen and ends up stuck or back home.
    func testEveryThrowEnds() {
        var stuck = 0
        for index in 0..<200 {
            let toy = make(TossToy())
            let direction = CGFloat(index) * 0.77, power = 400 + CGFloat(index * 37 % 3800)
            toy.launch(velocity: CGPoint(x: cos(direction) * power, y: sin(direction) * power), spin: CGFloat(index % 41) - 20)
            for _ in 0..<(12 * 120) {
                let moving = toy.advance(by: 1.0 / 120)
                XCTAssertTrue(toy.room.insetBy(dx: -5, dy: -5).contains(toy.position), "throw \(index)")
                if !moving { break }
            }
            if toy.mode == .stuck { stuck += 1 } else { XCTAssertEqual(toy.mode, .resting, "throw \(index)") }
        }
        XCTAssertGreaterThan(stuck, 20)
        XCTAssertLessThan(stuck, 180)
    }

    func testATopFallsAndGetsUp() {
        for speed: CGFloat in [40, -40, 8, -8] {
            let toy = make(SpinToy())
            toy.push(speed)
            var fell = false
            for _ in 0..<(40 * 120) {
                let moving = toy.advance(by: 1.0 / 120)
                if toy.mode == .lying { fell = true }
                if !moving { break }
            }
            XCTAssertTrue(fell, "\(speed)")
            XCTAssertEqual(toy.mode, .standing)
            XCTAssertEqual(toy.speed, 0, "still in the end")
        }
    }

    func testItBurstsAndMends() {
        let toy = make(SmashToy())
        for _ in 0..<SmashToy.hitsToBurst {
            XCTAssertFalse(toy.isBurst)
            toy.hit(at: toy.home)
            run(toy, for: 0.1)
        }
        XCTAssertTrue(toy.isBurst)
        run(toy, for: 6)
        XCTAssertFalse(toy.isBurst)
        XCTAssertEqual(toy.hits, 0)
    }
}
