#if os(Windows)
import Foundation
import Security
import WinSDK

/// The vaults' keys, each in a file beside its vault that only this Windows user can open (DPAPI): copying the data
/// folder to another PC or another user doesn't open the passwords.
final class ProtectedKeyBackend: VaultKeyBackend {
    private let folder: URL
    init(folder: URL) { self.folder = folder }

    private func file(_ kind: VaultKeyKind) -> URL { folder.appendingPathComponent("\(kind.rawValue).protected") }

    func read(kind: VaultKeyKind) -> VaultKeyReadResult {
        let file = file(kind)
        guard FileManager.default.fileExists(atPath: file.path) else { return .missing }
        guard let sealed = try? Data(contentsOf: file) else { return .unavailable(-1) }
        // Only a damaged file or another user's fails here. Never "missing": that would make a new key over the old one.
        guard let key = Self.unprotect(sealed), key.count == 32 else { return .unavailable(OSStatus(bitPattern: GetLastError())) }
        return .found(key)
    }

    func save(_ data: Data, kind: VaultKeyKind) -> Bool {
        guard let sealed = Self.protect(data) else { return false }
        return (try? sealed.write(to: file(kind), options: .atomic)) != nil
    }

    func delete(kind: VaultKeyKind) { try? FileManager.default.removeItem(at: file(kind)) }

    static func protect(_ data: Data) -> Data? {
        run(data) { input, output in CryptProtectData(input, nil, nil, nil, nil, DWORD(CRYPTPROTECT_UI_FORBIDDEN), output) }
    }

    static func unprotect(_ data: Data) -> Data? {
        run(data) { input, output in CryptUnprotectData(input, nil, nil, nil, nil, DWORD(CRYPTPROTECT_UI_FORBIDDEN), output) }
    }

    private static func run(_ data: Data, _ call: (UnsafeMutablePointer<DATA_BLOB>, UnsafeMutablePointer<DATA_BLOB>) -> WindowsBool) -> Data? {
        var bytes = [UInt8](data)
        return bytes.withUnsafeMutableBufferPointer { buffer -> Data? in
            var input = DATA_BLOB(cbData: DWORD(buffer.count), pbData: buffer.baseAddress), output = DATA_BLOB()
            guard call(&input, &output).boolValue, let out = output.pbData else { return nil }
            defer { LocalFree(out) }
            return Data(bytes: out, count: Int(output.cbData))
        }
    }
}
#endif
