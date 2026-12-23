import Foundation
import _CryptoExtras
import Crypto

// The one function of CommonCrypto the shared code uses: AES in CBC mode with PKCS#7 padding.

public typealias CCOperation = UInt32
public typealias CCAlgorithm = UInt32
public typealias CCOptions = UInt32
public typealias CCCryptorStatus = Int32

public let kCCEncrypt = 0
public let kCCDecrypt = 1
public let kCCAlgorithmAES = 0
public let kCCOptionPKCS7Padding = 1
public let kCCBlockSizeAES128 = 16
public let kCCSuccess = 0
public let kCCParamError = -4300
public let kCCBufferTooSmall = -4301
public let kCCDecodeError = -4304

public func CCCrypt(
    _ op: CCOperation, _ alg: CCAlgorithm, _ options: CCOptions,
    _ key: UnsafeRawPointer?, _ keyLength: Int, _ iv: UnsafeRawPointer?,
    _ dataIn: UnsafeRawPointer?, _ dataInLength: Int,
    _ dataOut: UnsafeMutableRawPointer?, _ dataOutAvailable: Int, _ dataOutMoved: UnsafeMutablePointer<Int>?
) -> CCCryptorStatus {
    guard Int(alg) == kCCAlgorithmAES, Int(options) == kCCOptionPKCS7Padding, let key, let iv, let dataOut else {
        return CCCryptorStatus(kCCParamError)
    }
    let input = dataIn.map { Data(bytes: $0, count: dataInLength) } ?? Data()
    do {
        let vector = try AES._CBC.IV(ivBytes: Data(bytes: iv, count: kCCBlockSizeAES128))
        let symmetric = SymmetricKey(data: Data(bytes: key, count: keyLength))
        let output = Int(op) == kCCEncrypt
            ? try AES._CBC.encrypt(input, using: symmetric, iv: vector)
            : try AES._CBC.decrypt(input, using: symmetric, iv: vector)
        guard output.count <= dataOutAvailable else { return CCCryptorStatus(kCCBufferTooSmall) }
        output.withUnsafeBytes { if let from = $0.baseAddress { dataOut.copyMemory(from: from, byteCount: output.count) } }
        dataOutMoved?.pointee = output.count
        return CCCryptorStatus(kCCSuccess)
    } catch {
        return CCCryptorStatus(kCCDecodeError)
    }
}
