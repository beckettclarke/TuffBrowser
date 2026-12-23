import CryptoKit
import Foundation
import Security

/// Checks a CRX3 package the way Chromium does before installing it: the header names the
/// extension's ID, and one of its proofs is a valid signature by the key that ID is made from.
///
/// Edge Add-ons hands out its packages from a CDN that only speaks plain HTTP, so without this
/// anyone on the network could swap the extension on its way in. A package that passes was signed
/// by the extension's own key; a stranger can't make one for an ID they don't hold the key to.
enum CRXSignature {
    /// Whether `data` is a CRX3 package signed for the extension `id` (32 letters a–p).
    static func verify(_ data: Data, id expectedID: String) -> Bool {
        let bytes = [UInt8](data)
        guard bytes.count > 12, bytes[0..<4] == [0x43, 0x72, 0x32, 0x34], le32(bytes, 4) == 3 else { return false }
        let headerLength = le32(bytes, 8)
        guard headerLength > 0, 12 + headerLength <= bytes.count else { return false }
        let header = Array(bytes[12..<(12 + headerLength)])
        let archive = data.subdata(in: (data.startIndex + 12 + headerLength)..<data.endIndex)

        // CrxFileHeader: sha256_with_rsa = 2, sha256_with_ecdsa = 3, signed_header_data = 10000.
        guard let fields = Protobuf.fields(header),
              let signedHeader = fields.first(where: { $0.number == 10000 })?.bytes,
              let crxID = Protobuf.fields(signedHeader)?.first(where: { $0.number == 1 })?.bytes,
              crxID.count == 16, idString(crxID) == expectedID else { return false }

        // What the proofs sign: a fixed prefix, the signed header's length and bytes, then the zip.
        var message = Data("CRX3 SignedData\0".utf8)
        withUnsafeBytes(of: UInt32(signedHeader.count).littleEndian) { message.append(contentsOf: $0) }
        message.append(contentsOf: signedHeader)
        message.append(archive)

        for field in fields where field.number == 2 || field.number == 3 {
            guard let proof = Protobuf.fields(field.bytes),
                  let key = proof.first(where: { $0.number == 1 })?.bytes,
                  let signature = proof.first(where: { $0.number == 2 })?.bytes,
                  Array(SHA256.hash(data: key).prefix(16)) == crxID else { continue }
            let valid = field.number == 2
                ? verifyRSA(key: key, signature: signature, message: message)
                : verifyECDSA(key: key, signature: signature, message: message)
            if valid { return true }
        }
        return false
    }

    /// An extension ID from the first 16 bytes of its key's hash: each hex digit as a letter a–p.
    static func idString(_ bytes: [UInt8]) -> String {
        let letters = Array("abcdefghijklmnop")
        return String(bytes.flatMap { [letters[Int($0 >> 4)], letters[Int($0 & 0x0f)]] })
    }

    private static func le32(_ b: [UInt8], _ i: Int) -> Int {
        Int(b[i]) | Int(b[i + 1]) << 8 | Int(b[i + 2]) << 16 | Int(b[i + 3]) << 24
    }

    private static func verifyRSA(key spki: [UInt8], signature: [UInt8], message: Data) -> Bool {
        // Security wants the bare RSAPublicKey, not the SubjectPublicKeyInfo around it.
        guard let pkcs1 = DER.subjectPublicKey(of: spki),
              let key = SecKeyCreateWithData(Data(pkcs1) as CFData, [
                  kSecAttrKeyType: kSecAttrKeyTypeRSA, kSecAttrKeyClass: kSecAttrKeyClassPublic,
              ] as CFDictionary, nil) else { return false }
        return SecKeyVerifySignature(key, .rsaSignatureMessagePKCS1v15SHA256, message as CFData, Data(signature) as CFData, nil)
    }

    private static func verifyECDSA(key spki: [UInt8], signature: [UInt8], message: Data) -> Bool {
        guard let key = try? P256.Signing.PublicKey(derRepresentation: spki),
              let signature = try? P256.Signing.ECDSASignature(derRepresentation: signature) else { return false }
        return key.isValidSignature(signature, for: message)
    }

    /// Just enough protobuf to read the CRX header: length-delimited fields, others skipped.
    private enum Protobuf {
        struct Field { let number: Int; let bytes: [UInt8] }

        static func fields(_ b: [UInt8]) -> [Field]? {
            var i = 0
            var out: [Field] = []
            while i < b.count {
                guard let tag = varint(b, &i) else { return nil }
                let number = Int(tag >> 3)
                switch tag & 7 {
                case 0: guard varint(b, &i) != nil else { return nil }
                case 1: i += 8
                case 5: i += 4
                case 2:
                    guard let length = varint(b, &i), length <= UInt64(b.count - i) else { return nil }
                    out.append(Field(number: number, bytes: Array(b[i..<(i + Int(length))])))
                    i += Int(length)
                default: return nil
                }
                guard i <= b.count else { return nil }
            }
            return out
        }

        private static func varint(_ b: [UInt8], _ i: inout Int) -> UInt64? {
            var value: UInt64 = 0
            var shift: UInt64 = 0
            while i < b.count, shift < 64 {
                let byte = b[i]
                i += 1
                value |= UInt64(byte & 0x7f) << shift
                if byte < 0x80 { return value }
                shift += 7
            }
            return nil
        }
    }

    /// Just enough DER to take the key out of a SubjectPublicKeyInfo.
    private enum DER {
        /// SEQUENCE { SEQUENCE algorithm, BIT STRING key } → the key's bytes.
        static func subjectPublicKey(of spki: [UInt8]) -> [UInt8]? {
            var i = 0
            guard let outer = element(spki, &i, tag: 0x30) else { return nil }
            var j = 0
            guard element(outer, &j, tag: 0x30) != nil,
                  let bits = element(outer, &j, tag: 0x03), bits.first == 0 else { return nil }
            return Array(bits.dropFirst())
        }

        private static func element(_ b: [UInt8], _ i: inout Int, tag: UInt8) -> [UInt8]? {
            guard i + 2 <= b.count, b[i] == tag else { return nil }
            i += 1
            var length = Int(b[i])
            i += 1
            if length & 0x80 != 0 {
                let count = length & 0x7f
                guard count > 0, count <= 4, i + count <= b.count else { return nil }
                length = b[i..<(i + count)].reduce(0) { $0 << 8 | Int($1) }
                i += count
            }
            guard length <= b.count - i else { return nil }
            defer { i += length }
            return Array(b[i..<(i + length)])
        }
    }
}
