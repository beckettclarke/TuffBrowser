import Crypto
import Foundation
import _CryptoExtras
#if os(Windows)
import WinSDK
#endif

// What the shared code uses of CommonCrypto: AES and triple DES in CBC mode, and PBKDF2.

public typealias CCOperation = UInt32
public typealias CCAlgorithm = UInt32
public typealias CCOptions = UInt32
public typealias CCCryptorStatus = Int32
public typealias CCPBKDFAlgorithm = UInt32
public typealias CCPseudoRandomAlgorithm = UInt32

public let kCCEncrypt = 0
public let kCCDecrypt = 1
public let kCCAlgorithmAES = 0
public let kCCAlgorithm3DES = 2
public let kCCOptionPKCS7Padding = 1
public let kCCBlockSizeAES128 = 16
public let kCCBlockSize3DES = 8
public let kCCSuccess = 0
public let kCCParamError = -4300
public let kCCBufferTooSmall = -4301
public let kCCDecodeError = -4304
public let kCCPBKDF2 = 2
public let kCCPRFHmacAlgSHA1 = 1
public let kCCPRFHmacAlgSHA256 = 3

public func CCCrypt(
    _ op: CCOperation, _ alg: CCAlgorithm, _ options: CCOptions,
    _ key: UnsafeRawPointer?, _ keyLength: Int, _ iv: UnsafeRawPointer?,
    _ dataIn: UnsafeRawPointer?, _ dataInLength: Int,
    _ dataOut: UnsafeMutableRawPointer?, _ dataOutAvailable: Int, _ dataOutMoved: UnsafeMutablePointer<Int>?
) -> CCCryptorStatus {
    guard let key, let iv, let dataOut else { return CCCryptorStatus(kCCParamError) }
    let block = Int(alg) == kCCAlgorithm3DES ? kCCBlockSize3DES : kCCBlockSizeAES128
    let encrypts = Int(op) == kCCEncrypt, pads = Int(options) & kCCOptionPKCS7Padding != 0
    let secret = Data(bytes: key, count: keyLength), vector = Data(bytes: iv, count: block)
    let input = dataIn.map { Data(bytes: $0, count: dataInLength) } ?? Data()
    guard pads || input.count % block == 0 else { return CCCryptorStatus(kCCParamError) }
    let output: Data?
    switch Int(alg) {
    case kCCAlgorithmAES: output = try? aes(input, key: secret, iv: vector, encrypts: encrypts, pads: pads)
    case kCCAlgorithm3DES: output = tripleDES(input, key: secret, iv: vector, encrypts: encrypts, pads: pads)
    default: return CCCryptorStatus(kCCParamError)
    }
    guard let output else { return CCCryptorStatus(kCCDecodeError) }
    guard output.count <= dataOutAvailable else { return CCCryptorStatus(kCCBufferTooSmall) }
    output.withUnsafeBytes { if let from = $0.baseAddress { dataOut.copyMemory(from: from, byteCount: output.count) } }
    dataOutMoved?.pointee = output.count
    return CCCryptorStatus(kCCSuccess)
}

private func aes(_ input: Data, key: Data, iv: Data, encrypts: Bool, pads: Bool) throws -> Data {
    let symmetric = SymmetricKey(data: key)
    func vector(_ bytes: Data) throws -> AES._CBC.IV { try AES._CBC.IV(ivBytes: bytes) }
    if encrypts {
        let sealed = try AES._CBC.encrypt(input, using: symmetric, iv: vector(iv))
        // Without padding, the last block is only that.
        return pads ? sealed : sealed.dropLast(kCCBlockSizeAES128)
    }
    if pads { return try AES._CBC.decrypt(input, using: symmetric, iv: vector(iv)) }
    guard !input.isEmpty else { return Data() }
    // swift-crypto always takes padding off, so a block of it is put on first: nothing at all, encrypted to follow the last block.
    let padding = try AES._CBC.encrypt(Data(), using: symmetric, iv: vector(Data(input.suffix(kCCBlockSizeAES128))))
    return try AES._CBC.decrypt(input + padding, using: symmetric, iv: vector(iv))
}

/// Windows' own: swift-crypto has none. Only Firefox profiles last changed years ago need it.
private func tripleDES(_ input: Data, key: Data, iv: Data, encrypts: Bool, pads: Bool) -> Data? {
    #if os(Windows)
    var algorithm: BCRYPT_ALG_HANDLE?, handle: BCRYPT_KEY_HANDLE?
    guard "3DES".withCString(encodedAs: UTF16.self, { BCryptOpenAlgorithmProvider(&algorithm, $0, nil, 0) }) == 0, let algorithm else { return nil }
    defer { BCryptCloseAlgorithmProvider(algorithm, 0) }
    var mode = Array("ChainingModeCBC".utf16) + [0]
    let modeSize = ULONG(mode.count * 2)
    let isSet = mode.withUnsafeMutableBytes { bytes in
        "ChainingMode".withCString(encodedAs: UTF16.self) {
            BCryptSetProperty(algorithm, $0, bytes.baseAddress?.assumingMemoryBound(to: UInt8.self), modeSize, 0)
        }
    }
    var secret = [UInt8](key), vector = [UInt8](iv), bytes = [UInt8](input)
    guard isSet == 0, BCryptGenerateSymmetricKey(algorithm, &handle, nil, 0, &secret, ULONG(secret.count), 0) == 0, let handle else { return nil }
    defer { BCryptDestroyKey(handle) }
    var output = [UInt8](repeating: 0, count: bytes.count + kCCBlockSize3DES), written: ULONG = 0
    let flags = pads ? ULONG(BCRYPT_BLOCK_PADDING) : 0
    let run = encrypts ? BCryptEncrypt : BCryptDecrypt
    let status = run(handle, &bytes, ULONG(bytes.count), nil, &vector, ULONG(vector.count), &output, ULONG(output.count), &written, flags)
    return status == 0 ? Data(output.prefix(Int(written))) : nil
    #else
    return nil
    #endif
}

public func CCKeyDerivationPBKDF(
    _ algorithm: CCPBKDFAlgorithm, _ password: UnsafePointer<CChar>?, _ passwordLength: Int,
    _ salt: UnsafePointer<UInt8>?, _ saltLength: Int, _ prf: CCPseudoRandomAlgorithm, _ rounds: UInt32,
    _ derivedKey: UnsafeMutablePointer<UInt8>?, _ derivedKeyLength: Int
) -> Int32 {
    guard Int(algorithm) == kCCPBKDF2, rounds > 0, let derivedKey else { return Int32(kCCParamError) }
    let key = SymmetricKey(data: password.map { Data(bytes: $0, count: passwordLength) } ?? Data())
    let salt = salt.map { Data(bytes: $0, count: saltLength) } ?? Data()
    let derived: [UInt8]
    switch Int(prf) {
    case kCCPRFHmacAlgSHA1: derived = pbkdf2(Insecure.SHA1.self, key: key, salt: salt, rounds: Int(rounds), length: derivedKeyLength)
    case kCCPRFHmacAlgSHA256: derived = pbkdf2(SHA256.self, key: key, salt: salt, rounds: Int(rounds), length: derivedKeyLength)
    default: return Int32(kCCParamError)
    }
    for (i, byte) in derived.enumerated() { derivedKey[i] = byte }
    return Int32(kCCSuccess)
}

private func pbkdf2<H: HashFunction>(_: H.Type, key: SymmetricKey, salt: Data, rounds: Int, length: Int) -> [UInt8] {
    var out: [UInt8] = []
    var index: UInt32 = 1
    while out.count < length {
        var turn = Array(HMAC<H>.authenticationCode(for: salt + withUnsafeBytes(of: index.bigEndian) { Data($0) }, using: key))
        var block = turn
        for _ in 1..<max(1, rounds) {
            turn = Array(HMAC<H>.authenticationCode(for: turn, using: key))
            for i in block.indices { block[i] ^= turn[i] }
        }
        out += block
        index += 1
    }
    return Array(out.prefix(length))
}
