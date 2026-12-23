// What the shared code uses of Apple's Security framework, apart from the Keychain.

public typealias OSStatus = Int32
/// A Keychain that's locked. Here only for the tests.
public let errSecInteractionNotAllowed: OSStatus = -25308

public struct SecRandomRef: Sendable {}
public let kSecRandomDefault: SecRandomRef? = nil

/// Fills `bytes` from the system's cryptographic generator (`BCryptGenRandom` on Windows).
public func SecRandomCopyBytes(_ rnd: SecRandomRef?, _ count: Int, _ bytes: UnsafeMutableRawPointer) -> OSStatus {
    var generator = SystemRandomNumberGenerator()
    for i in 0..<count { bytes.storeBytes(of: UInt8.random(in: 0...255, using: &generator), toByteOffset: i, as: UInt8.self) }
    return 0
}
