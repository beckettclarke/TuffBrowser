import XCTest
@testable import Tuff

final class SpeechMicrophoneTests: XCTestCase {
    private let builtIn = Microphones.Device(id: 1, uid: "BuiltInMicrophoneDevice", name: "MacBook Air Microphone")
    private let airPods = Microphones.Device(id: 2, uid: "EC-73:input", name: "AirPods Pro")

    func testSystemInputFirstUntilChanged() throws {
        XCTAssertEqual(PrivacySettings().speechMicrophones, [])
        let saved = try JSONDecoder().decode(PrivacySettings.self, from: Data(#"{"blockAds":false}"#.utf8))
        XCTAssertEqual(saved.speechMicrophones, [])
        let list = Microphones.displayOrder(saved: [], connected: [airPods, builtIn])
        XCTAssertEqual(list.map(\.id), [SpeechMicrophone.systemID, airPods.uid, builtIn.uid])
    }

    func testSavedOrderKeepsUnpluggedMicrophonesAndAddsNewOnes() {
        let saved = [SpeechMicrophone(id: builtIn.uid, name: builtIn.name), .system, SpeechMicrophone(id: "USB", name: "USB Mic")]
        let list = Microphones.displayOrder(saved: saved, connected: [airPods, builtIn])
        XCTAssertEqual(list.map(\.id), [builtIn.uid, SpeechMicrophone.systemID, "USB", airPods.uid])
    }

    func testSystemInputIsAlwaysListed() {
        let list = Microphones.displayOrder(saved: [SpeechMicrophone(id: builtIn.uid, name: builtIn.name)], connected: [builtIn])
        XCTAssertEqual(list.map(\.id), [SpeechMicrophone.systemID, builtIn.uid])
    }
}
