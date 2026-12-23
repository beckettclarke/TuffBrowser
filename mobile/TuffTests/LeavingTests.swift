import XCTest
@testable import Tuff

@MainActor
final class LeavingTests: XCTestCase {
    /// Named only in Info.plist (`NSPrincipalClass`): without it no video floats as Tuff is left.
    func testTheAppSeesSwipesFromTheBottomEdge() {
        XCTAssertTrue(UIApplication.shared is TuffApplication)
    }
}
