import Compression
import Foundation

/// Unpacks a ZIP file: the stored and deflated entries every packer makes. (The Mac has `ditto` for this; iOS has
/// nothing.) No encryption, no ZIP64: neither turns up in an extension's package.
enum ZipArchive {
    enum Failure: LocalizedError {
        case damaged, unsupported, tooBig, unsafePath
        var errorDescription: String? {
            switch self {
            case .damaged: "The archive is damaged."
            case .unsupported: "The archive uses a kind of compression Tuff can’t read."
            case .tooBig: "The archive is too big to unpack."
            case .unsafePath: "The archive has a file that would be put outside its folder."
            }
        }
    }

    struct Entry {
        var path: String
        var isFolder: Bool
        var isLink: Bool
        var method: Int
        var crc: UInt32
        var packedSize: Int
        var size: Int
        var headerOffset: Int
    }

    /// What unpacking may take on disk, whatever the archive says of itself.
    static let sizeLimit = 1 << 30
    static let entryLimit = 50_000

    /// Unpacks everything in `data` into `folder`, which has to exist.
    static func unpack(_ data: Data, to folder: URL) throws {
        // Offsets below count from 0.
        let data = data.startIndex == 0 ? data : Data(data)
        let entries = try entries(in: data)
        guard entries.reduce(0, { $0 + $1.size }) <= sizeLimit else { throw Failure.tooBig }
        let manager = FileManager.default
        let root = folder.standardizedFileURL
        var made: Set<String> = [root.path]
        func makeFolder(_ url: URL) throws {
            guard made.insert(url.path).inserted else { return }
            try manager.createDirectory(at: url, withIntermediateDirectories: true)
        }
        for entry in entries {
            // A link could lead the files after it anywhere. No extension needs one.
            if entry.isLink { continue }
            let parts = entry.path.replacingOccurrences(of: "\\", with: "/").split(separator: "/").map(String.init).filter { $0 != "." }
            guard !entry.path.hasPrefix("/"), !parts.contains(".."), !entry.path.contains("\0") else { throw Failure.unsafePath }
            guard !parts.isEmpty else { continue }
            let target = parts.reduce(root) { $0.appendingPathComponent($1) }
            if entry.isFolder {
                try makeFolder(target)
            } else {
                try makeFolder(target.deletingLastPathComponent())
                try contents(of: entry, in: data).write(to: target)
            }
        }
    }

    /// The list at the end of the archive, which is the one that counts.
    static func entries(in data: Data) throws -> [Entry] {
        let reader = Reader(data: data)
        // The end record is 22 bytes and a comment of up to 65,535.
        guard data.count >= 22 else { throw Failure.damaged }
        var end = data.count - 22
        let earliest = max(0, end - 0xFFFF)
        while try reader.uint32(end) != 0x0605_4b50 {
            guard end > earliest else { throw Failure.damaged }
            end -= 1
        }
        let count = try reader.uint16(end + 10)
        var offset = try reader.uint32(end + 16)
        guard count != 0xFFFF, offset != 0xFFFF_FFFF else { throw Failure.unsupported }
        guard count <= entryLimit else { throw Failure.tooBig }
        var entries: [Entry] = []
        entries.reserveCapacity(count)
        for _ in 0..<count {
            guard try reader.uint32(offset) == 0x0201_4b50 else { throw Failure.damaged }
            let flags = try reader.uint16(offset + 8)
            let nameLength = try reader.uint16(offset + 28)
            let extra = try reader.uint16(offset + 30), comment = try reader.uint16(offset + 32)
            let name = try reader.bytes(offset + 46, nameLength)
            let path = String(data: name, encoding: .utf8) ?? String(data: name, encoding: .isoLatin1) ?? ""
            let mode = try reader.uint32(offset + 38) >> 16
            guard flags & 1 == 0 else { throw Failure.unsupported }
            entries.append(Entry(
                path: path, isFolder: path.hasSuffix("/"), isLink: mode & 0o170000 == 0o120000,
                method: try reader.uint16(offset + 10), crc: UInt32(try reader.uint32(offset + 16)),
                packedSize: try reader.uint32(offset + 20), size: try reader.uint32(offset + 24),
                headerOffset: try reader.uint32(offset + 42)))
            offset += 46 + nameLength + extra + comment
        }
        return entries
    }

    static func contents(of entry: Entry, in data: Data) throws -> Data {
        let reader = Reader(data: data)
        guard try reader.uint32(entry.headerOffset) == 0x0403_4b50 else { throw Failure.damaged }
        let start = entry.headerOffset + 30 + (try reader.uint16(entry.headerOffset + 26)) + (try reader.uint16(entry.headerOffset + 28))
        let packed = try reader.bytes(start, entry.packedSize)
        let contents: Data
        switch entry.method {
        case 0: contents = packed
        case 8: contents = try inflate(packed, size: entry.size)
        default: throw Failure.unsupported
        }
        guard contents.count == entry.size, crc32(contents) == entry.crc else { throw Failure.damaged }
        return contents
    }

    private static func inflate(_ packed: Data, size: Int) throws -> Data {
        guard size > 0 else { return Data() }
        guard size <= sizeLimit, !packed.isEmpty else { throw Failure.damaged }
        var result = Data(count: size)
        let written = result.withUnsafeMutableBytes { output in
            packed.withUnsafeBytes { input in
                // COMPRESSION_ZLIB is raw deflate, as ZIP has it.
                compression_decode_buffer(
                    output.bindMemory(to: UInt8.self).baseAddress!, size, input.bindMemory(to: UInt8.self).baseAddress!, packed.count,
                    nil, COMPRESSION_ZLIB)
            }
        }
        guard written == size else { throw Failure.damaged }
        return result
    }

    private static let table: [UInt32] = (0..<256).map { byte in
        (0..<8).reduce(UInt32(byte)) { value, _ in value & 1 == 1 ? 0xEDB8_8320 ^ (value >> 1) : value >> 1 }
    }

    static func crc32(_ data: Data) -> UInt32 {
        table.withUnsafeBufferPointer { table in
            data.withUnsafeBytes { bytes in
                ~bytes.reduce(~UInt32(0)) { table[Int(($0 ^ UInt32($1)) & 0xFF)] ^ ($0 >> 8) }
            }
        }
    }

    private struct Reader {
        let data: Data

        func uint16(_ offset: Int) throws -> Int {
            guard offset >= 0, offset + 2 <= data.count else { throw Failure.damaged }
            return Int(data[offset]) | Int(data[offset + 1]) << 8
        }

        func uint32(_ offset: Int) throws -> Int { try uint16(offset) | uint16(offset + 2) << 16 }

        func bytes(_ offset: Int, _ count: Int) throws -> Data {
            guard offset >= 0, count >= 0, offset + count <= data.count else { throw Failure.damaged }
            return data.subdata(in: offset..<offset + count)
        }
    }
}
