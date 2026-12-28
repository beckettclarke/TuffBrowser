import Foundation

/// Where Tuff listens for the `tuff` command, for both of them.
enum ControlAddress {
    #if DEBUG
    static let folderName = "TuffBrowser Debug"
    #else
    static let folderName = "TuffBrowser"
    #endif

    /// The test copy's folder inside Tuff's own.
    static func testData(in folder: URL) -> URL {
        folder.appendingPathComponent("Test Copy", isDirectory: true).appendingPathComponent("Data", isDirectory: true)
    }

    /// The socket in a Tuff's data folder. A socket's address can't be long: one in a deep folder goes in the user's temporary folder.
    static func socket(in folder: URL) -> String {
        let path = folder.standardizedFileURL.appendingPathComponent("control.sock").path
        guard path.utf8.count > 100 else { return path }
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in path.utf8 { hash = (hash ^ UInt64(byte)) &* 0x100_0000_01b3 }
        var buffer = [CChar](repeating: 0, count: 1024)
        confstr(_CS_DARWIN_USER_TEMP_DIR, &buffer, buffer.count)
        return String(cString: buffer) + "tuff-\(String(hash, radix: 36)).sock"
    }

    /// A socket set up for `path`, and what `connect` or `bind` made of it.
    static func open(_ path: String, _ use: (Int32, UnsafePointer<sockaddr>, socklen_t) -> Int32) -> Int32? {
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        guard bytes.count < MemoryLayout.size(ofValue: address.sun_path) else { return nil }
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: bytes) }
        let descriptor = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard descriptor >= 0 else { return nil }
        var on: Int32 = 1
        setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        let result = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { use(descriptor, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard result == 0 else {
            close(descriptor)
            return nil
        }
        return descriptor
    }

    static func send(_ data: Data, to descriptor: Int32) {
        data.withUnsafeBytes { buffer in
            var sent = 0
            while sent < buffer.count {
                let count = write(descriptor, buffer.baseAddress! + sent, buffer.count - sent)
                if count < 0, errno == EINTR { continue }
                guard count > 0 else { return }
                sent += count
            }
        }
    }

    /// Up to the end of the line, or of what is sent.
    static func receive(from descriptor: Int32, limit: Int) -> Data? {
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 65_536)
        while data.count < limit {
            let count = read(descriptor, &buffer, buffer.count)
            if count < 0, errno == EINTR { continue }
            guard count >= 0 else { return nil }
            if count == 0 { return data }
            data.append(buffer, count: count)
            if buffer[count - 1] == 0x0A { return data }
        }
        return nil
    }
}
