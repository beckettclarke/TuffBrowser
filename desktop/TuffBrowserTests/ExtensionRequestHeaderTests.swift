import XCTest
@testable import Tuff

final class ExtensionRequestHeaderTests: XCTestCase {
    func testCaseVariantsCompareWithoutDroppingValues() {
        let fields = ["X-Mode": "first", "x-mode": "second"]
        XCTAssertTrue(ExtensionWebRequestBlocking.headersEqual(fields, ["X-MODE": "second", "x-Mode": "first"]))
        XCTAssertFalse(ExtensionWebRequestBlocking.headersEqual(fields, ["X-MODE": "first", "x-Mode": "first"]))
    }

    @MainActor
    func testLastHeaderEditWinsWhenNavigationIsReissued() async throws {
        let blocking = ExtensionWebRequestBlocking.shared
        let id = UUID().uuidString
        defer {
            blocking.requestResolverOverride = nil
            blocking.extensionUnloaded(id)
        }
        blocking.register(phase: .beforeSendHeaders, extensionID: id, urls: ["https://headers.example/*"],
                          types: ["main_frame"], extraInfoSpec: ["blocking", "requestHeaders"])
        var calls = 0
        blocking.requestResolverOverride = { _, _, _ in
            calls += 1
            return ["requestHeaders": [["name": "X-Mode", "value": "old"], ["name": "x-mode", "value": "new"]]]
        }
        var request = URLRequest(url: try XCTUnwrap(URL(string: "https://headers.example/")))
        request.setValue("old", forHTTPHeaderField: "X-Mode")
        request.setValue("remove", forHTTPHeaderField: "X-Other")
        let result = await blocking.resolveNavigationRequest(request: request, isMainFrame: true, tab: nil, webView: nil)
        guard case .modifyHeaders(let updated) = result else { return XCTFail("Expected a modified request") }
        XCTAssertEqual(updated.value(forHTTPHeaderField: "X-Mode"), "new")
        XCTAssertNil(updated.value(forHTTPHeaderField: "X-Other"))
        let retry = await blocking.resolveNavigationRequest(request: updated, isMainFrame: true, tab: nil, webView: nil)
        guard case .allow = retry else { return XCTFail("Expected the reissued request to pass through") }
        XCTAssertEqual(calls, 1)
    }
}
