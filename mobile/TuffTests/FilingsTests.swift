import Metal
import XCTest
@testable import Tuff

@MainActor
final class FilingsTests: XCTestCase {
    private let room = CGSize(width: 402, height: 798)

    private func make(gathering: Bool) async throws -> (Filings, MTLTexture) {
        let compiled = await FilingsShaders.shared.value
        let shaders = try XCTUnwrap(compiled)
        let format = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: 402, height: 798, mipmapped: false)
        format.usage = .renderTarget
        format.storageMode = .shared
        return (try XCTUnwrap(Filings(shaders: shaders, room: room, gathering: gathering)), try XCTUnwrap(shaders.device.makeTexture(descriptor: format)))
    }

    private func furthest(_ filings: Filings) -> Float {
        filings.current.map { (($0.position - $0.home) * ($0.position - $0.home)).sum().squareRoot() }.max() ?? .infinity
    }

    /// The clock stops 2.5 s after the last touch: by then every filing has to be back.
    func testTheyGatherPartAndComeBack() async throws {
        let (filings, texture) = try await make(gathering: true)
        XCTAssertGreaterThan(filings.count, 1500)
        filings.draw(steps: 40, in: texture, scale: 1)
        XCTAssertGreaterThan(furthest(filings), 5)
        for _ in 0..<5 { filings.draw(steps: 120, in: texture, scale: 1) }
        XCTAssertLessThan(furthest(filings), 0.1)

        let finger = SIMD2<Float>(201, 372)
        filings.finger = finger
        filings.press = 1
        filings.draw(steps: 240, in: texture, scale: 1)
        let closest = filings.current.map { (($0.position - finger) * ($0.position - finger)).sum().squareRoot() }.min() ?? 0
        XCTAssertGreaterThan(closest, 12, "clear of the finger")
        filings.press = 0
        for _ in 0..<5 { filings.draw(steps: 120, in: texture, scale: 1) }
        XCTAssertLessThan(furthest(filings), 0.1)

        filings.pulse = 1
        filings.draw(steps: 20, in: texture, scale: 1)
        XCTAssertGreaterThan(furthest(filings), 5)
        for _ in 0..<5 { filings.draw(steps: 120, in: texture, scale: 1) }
        XCTAssertLessThan(furthest(filings), 0.1)
    }
}
