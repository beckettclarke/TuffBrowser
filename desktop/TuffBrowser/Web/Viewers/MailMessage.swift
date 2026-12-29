import Foundation

/// An email saved as a file (`.eml`): its headers and its parts, nested as MIME nests them.
///
/// Works on the file's bytes, never on the file as text: every part can be in a character set of its
/// own. Parts are ranges of `data`, decoded only when asked for, so a big attachment costs nothing
/// until it is saved. Anyone can send a file like this, so nothing in it is trusted: nesting, the
/// number of parts and the length of headers are all limited.
struct MailMessage {
    struct Header {
        let name: String
        /// Unfolded, with encoded words (`=?utf-8?Q?…?=`) as they came.
        let value: String
    }

    final class Part {
        let headers: [Header]
        /// Lowercase, e.g. `text/html`.
        let type: String
        let typeParameters: [String: String]
        /// `attachment`, `inline` or empty.
        let disposition: String
        let dispositionParameters: [String: String]
        /// Where the part's content is in the message's `data`.
        let body: Range<Int>
        let children: [Part]

        init(headers: [Header], type: String, typeParameters: [String: String], disposition: String,
             dispositionParameters: [String: String], body: Range<Int>, children: [Part]) {
            self.headers = headers
            self.type = type
            self.typeParameters = typeParameters
            self.disposition = disposition
            self.dispositionParameters = dispositionParameters
            self.body = body
            self.children = children
        }

        func header(_ name: String) -> String? {
            headers.first { $0.name.caseInsensitiveCompare(name) == .orderedSame }?.value
        }

        var encoding: String {
            MailMessage.withoutComments(header("Content-Transfer-Encoding") ?? "").lowercased()
        }

        /// What `cid:` addresses in the message's HTML call this part.
        var contentID: String? {
            guard let id = header("Content-ID")?.trimmingCharacters(in: CharacterSet(charactersIn: "<> \t")), !id.isEmpty else { return nil }
            return id
        }

        /// The name the sender gave the file, if any.
        var givenName: String? {
            for name in [dispositionParameters["filename"], typeParameters["name"]] {
                if let name, case let clean = MailMessage.clean(MailMessage.decodeWords(name)), !clean.isEmpty { return clean }
            }
            return nil
        }
    }

    struct Address: Equatable {
        let name: String
        let address: String
    }

    let data: Data
    let root: Part

    static let maxDepth = 16
    static let maxParts = 1000
    static let maxHeaders = 2000
    static let maxHeaderBytes = 1024 * 1024

    init(_ source: Data) {
        // Ranges count from zero, which a slice's don't.
        let data = source.startIndex == 0 ? source : Data(source)
        var budget = Self.maxParts
        self.data = data
        root = data.withUnsafeBytes { bytes in
            var start = 0
            if bytes.starts(with: [0xEF, 0xBB, 0xBF]) { start = 3 }
            while start < bytes.count, bytes[start] == 10 || bytes[start] == 13 { start += 1 }
            return Self.parse(bytes, start..<bytes.count, defaultType: "text/plain", depth: 0, budget: &budget)
        }
    }

    // MARK: - Headers people read

    func header(_ name: String) -> String? {
        root.header(name).map { Self.clean(Self.decodeWords($0)) }.flatMap { $0.isEmpty ? nil : $0 }
    }

    var subject: String? { header("Subject") }

    func addresses(_ name: String) -> [Address] {
        root.headers.filter { $0.name.caseInsensitiveCompare(name) == .orderedSame }.flatMap { Self.parseAddresses($0.value) }
    }

    var date: Date? { root.header("Date").flatMap(Self.parseDate) }

    // MARK: - Content

    enum Piece {
        case html(Part)
        case text(Part)
        /// A picture put between the text, as Apple Mail sends them.
        case image(Part)
    }

    struct Attachment {
        let part: Part
        let filename: String
    }

    struct Content {
        var pieces: [Piece] = []
        var attachments: [Attachment] = []
        /// Pictures the HTML shows, by the names it calls them (`cid:` IDs and Content-Locations).
        var pictures: [(name: String, part: Part)] = []
        /// Encrypted for the person it was sent to: Tuff can't read it.
        var encrypted = false
        /// Some of the text is over `maxBodyBytes`, so it's with the attachments instead.
        var tooBig = false

        var hasHTML: Bool { pieces.contains { if case .html = $0 { true } else { false } } }
    }

    /// The most text of one part that is shown, as it is in the file.
    static let maxBodyBytes = 5 * 1024 * 1024
    /// The most pictures shown in the message, all together, as they are in the file.
    static let maxPictureBytes = 40 * 1024 * 1024

    /// What the message shows, and what comes with it.
    func content() -> Content {
        var content = Content()
        var files: [Part] = []
        collect(root, shown: true, related: false, into: &content, files: &files)

        // Pictures the HTML shows belong to the text, wherever in the message they are.
        let html = content.pieces.compactMap { if case .html(let part) = $0 { text(of: part) } else { nil } }.joined(separator: "\n")
        var budget = Self.maxPictureBytes
        var used = Set<ObjectIdentifier>()
        if !html.isEmpty {
            let wanted = Self.addresses(in: html)
            for part in files where Self.pictureType(of: part) != nil {
                var names: [String] = []
                if let id = part.contentID, wanted.contains("cid:" + id) { names.append(id) }
                if let location = part.header("Content-Location")?.trimmingCharacters(in: .whitespaces), wanted.contains(location) {
                    names.append(location)
                }
                guard !names.isEmpty, part.body.count <= budget else { continue }
                budget -= part.body.count
                used.insert(ObjectIdentifier(part))
                content.pictures += names.map { ($0, part) }
            }
        }
        content.pieces.removeAll {
            guard case .image(let part) = $0 else { return false }
            if used.contains(ObjectIdentifier(part)) || part.body.count > budget { return true }
            budget -= part.body.count
            return false
        }
        var names = Set<String>()
        content.attachments = files.filter { !used.contains(ObjectIdentifier($0)) }.map { part in
            // Two files with one name would be saved as one and the same.
            let name = filename(of: part)
            var unique = name
            var n = 2
            while !names.insert(unique.lowercased()).inserted {
                let ext = (name as NSString).pathExtension
                unique = (name as NSString).deletingPathExtension + " \(n)" + (ext.isEmpty ? "" : "." + ext)
                n += 1
            }
            return Attachment(part: part, filename: unique)
        }
        return content
    }

    /// Every address the HTML may show a picture from: what follows a "=" or "(", with `cid:` in lowercase and its ID unescaped.
    /// One pass over the bytes, whatever the number of parts: searching the text for each one's name took 17 s in a hostile message.
    private static func addresses(in html: String) -> Set<String> {
        let bytes = Array(html.utf8)
        let ends = Set("\"'<>()& \t\n".utf8)
        var found = Set<String>()
        var i = 0
        while i < bytes.count {
            i += 1
            guard bytes[i - 1] == UInt8(ascii: "=") || bytes[i - 1] == UInt8(ascii: "(") else { continue }
            while i < bytes.count, bytes[i] == 32 || bytes[i] == UInt8(ascii: "\"") || bytes[i] == UInt8(ascii: "'") { i += 1 }
            let start = i
            while i < bytes.count, i - start < 500, !ends.contains(bytes[i]) { i += 1 }
            guard i > start else { continue }
            let address = String(decoding: bytes[start..<i], as: UTF8.self)
            if address.prefix(4).lowercased() == "cid:" {
                let id = String(address.dropFirst(4))
                found.insert("cid:" + (id.removingPercentEncoding ?? id))
            } else {
                found.insert(address)
            }
        }
        return found
    }

    private func collect(_ part: Part, shown: Bool, related: Bool, into content: inout Content, files: inout [Part]) {
        guard !part.children.isEmpty else {
            collectLeaf(part, shown: shown, related: related, into: &content, files: &files)
            return
        }
        switch part.type {
        case "multipart/alternative":
            // The same message several ways, the best last.
            let best = part.children.last { Self.contains("text/html", in: $0) }
                ?? part.children.last { Self.contains("text/plain", in: $0) } ?? part.children.last
            for child in part.children { collect(child, shown: shown && child === best, related: related, into: &content, files: &files) }
        case "multipart/related":
            let start = part.typeParameters["start"]?.trimmingCharacters(in: CharacterSet(charactersIn: "<> "))
            let main = start.flatMap { id in part.children.first { $0.contentID == id } } ?? part.children[0]
            collect(main, shown: shown, related: related, into: &content, files: &files)
            for child in part.children where child !== main { collect(child, shown: shown, related: true, into: &content, files: &files) }
        case "multipart/encrypted":
            content.encrypted = true
            files += part.children.filter { $0.type != "application/pgp-encrypted" && $0.children.isEmpty }
        default:
            for child in part.children { collect(child, shown: shown, related: related, into: &content, files: &files) }
        }
    }

    private func collectLeaf(_ part: Part, shown: Bool, related: Bool, into content: inout Content, files: inout [Part]) {
        // A signature is about the message, not a file in it.
        if ["application/pkcs7-signature", "application/x-pkcs7-signature", "application/pgp-signature"].contains(part.type) { return }
        if part.type == "application/pkcs7-mime" || part.type == "application/x-pkcs7-mime" { content.encrypted = true }
        let isFile = part.disposition == "attachment"
        let isText = ["text/html", "text/plain", "text/enriched", "text/richtext"].contains(part.type)
        if isText, !isFile, part.givenName == nil || (content.pieces.isEmpty && !related) {
            // The other ways the message was written aren't shown and aren't files either.
            guard shown else { return }
            if part.body.count <= Self.maxBodyBytes {
                content.pieces.append(part.type == "text/html" ? .html(part) : .text(part))
                return
            }
            content.tooBig = true
        } else if !shown, !isFile, part.givenName == nil, part.type.hasPrefix("text/"), part.type != "text/calendar" {
            return
        } else if shown, !related, !isFile, Self.pictureType(of: part) != nil {
            content.pieces.append(.image(part))
        }
        if !part.body.isEmpty { files.append(part) }
    }

    private static func contains(_ type: String, in part: Part) -> Bool {
        part.children.isEmpty ? part.type == type && part.disposition != "attachment" : part.children.contains { contains(type, in: $0) }
    }

    // MARK: - Decoding a part

    /// The part's content with its transfer encoding undone: the file as it was attached.
    func bytes(of part: Part) -> Data {
        switch part.encoding {
        case "base64": Self.decodeBase64(data[part.body])
        case "quoted-printable": Self.decodeQuotedPrintable(data[part.body])
        default: Data(data[part.body])
        }
    }

    /// How big the file is once saved.
    func size(of part: Part) -> Int {
        switch part.encoding {
        case "base64":
            data[part.body].withUnsafeBytes { bytes in bytes.reduce(0) { $0 + (Self.base64Values[Int($1)] >= 0 ? 1 : 0) } } * 3 / 4
        case "quoted-printable": bytes(of: part).count
        default: part.body.count
        }
    }

    func text(of part: Part) -> String {
        let bytes = bytes(of: part)
        var charset = part.typeParameters["charset"]
        if charset == nil, part.type == "text/html" { charset = Self.charsetInHTML(bytes) }
        return Self.decode(bytes, charset: charset)
            .replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
    }

    /// The picture type a page can show the part as, or nil if it isn't such a picture.
    static func pictureType(of part: Part) -> String? {
        let types = ["png": "image/png", "jpg": "image/jpeg", "jpeg": "image/jpeg", "gif": "image/gif", "webp": "image/webp",
                     "heic": "image/heic", "avif": "image/avif", "bmp": "image/bmp", "svg": "image/svg+xml", "tiff": "image/tiff"]
        let type = part.type == "image/jpg" || part.type == "image/pjpeg" ? "image/jpeg" : part.type
        if types.values.contains(type) { return type }
        // Some senders call every file a stream of bytes.
        guard type == "application/octet-stream" || type.hasPrefix("image/") else { return nil }
        return part.givenName.flatMap { types[($0 as NSString).pathExtension.lowercased()] }
    }

    private func filename(of part: Part) -> String {
        if let name = part.givenName { return Self.shortened(name.replacingOccurrences(of: "/", with: "_")) }
        if part.type == "message/rfc822" {
            // A message sent on inside this one.
            var budget = 1
            let inner = data.withUnsafeBytes { Self.parse($0, part.body, defaultType: "text/plain", depth: Self.maxDepth, budget: &budget) }
            let subject = Self.clean(Self.decodeWords(inner.header("Subject") ?? "")).replacingOccurrences(of: "/", with: "_")
            return Self.shortened((subject.isEmpty ? "Message" : subject) + ".eml")
        }
        let known = ["text/html": "Message.html", "text/plain": "Message.txt", "text/calendar": "Invitation.ics", "application/pdf": "Document.pdf",
                     "message/delivery-status": "Delivery status.txt", "application/zip": "Attachment.zip", "text/vcard": "Contact.vcf"]
        if let name = known[part.type] { return name }
        if let type = Self.pictureType(of: part) {
            let ext = type.dropFirst("image/".count)
            return "Picture." + (ext == "jpeg" ? "jpg" : ext == "svg+xml" ? "svg" : String(ext))
        }
        return "Attachment"
    }

    /// Short enough for a file name (255 bytes), with its extension kept.
    private static func shortened(_ name: String) -> String {
        guard name.utf8.count > 200 else { return name }
        let ext = String((name as NSString).pathExtension.prefix(20))
        var base = String.UnicodeScalarView()
        var length = 0
        for scalar in (name as NSString).deletingPathExtension.unicodeScalars {
            length += String(scalar).utf8.count
            if length > 170 { break }
            base.append(scalar)
        }
        return ext.isEmpty || ext.utf8.count > 80 ? String(base) : String(base) + "." + ext
    }
}

// MARK: - Parts

extension MailMessage {
    private static let newline = UInt8(ascii: "\n"), carriageReturn = UInt8(ascii: "\r")

    /// The end of the line starting at `i` (its "\n", or `end`).
    private static func lineEnd(_ bytes: UnsafeRawBufferPointer, _ i: Int, _ end: Int) -> Int {
        guard i < end, let base = bytes.baseAddress, let found = memchr(base + i, Int32(newline), end - i) else { return end }
        return UnsafeRawPointer(found) - base
    }

    private static func parse(_ bytes: UnsafeRawBufferPointer, _ range: Range<Int>, defaultType: String, depth: Int, budget: inout Int) -> Part {
        budget -= 1
        let (headers, bodyStart) = readHeaders(bytes, range)
        let body = bodyStart..<range.upperBound
        func header(_ name: String) -> String? { headers.first { $0.name.caseInsensitiveCompare(name) == .orderedSame }?.value }

        var (type, typeParameters) = parseParameters(header("Content-Type") ?? defaultType)
        type = type.lowercased()
        if type.split(separator: "/", omittingEmptySubsequences: false).count != 2 { type = type == "text" ? "text/plain" : defaultType }
        let (disposition, dispositionParameters) = parseParameters(header("Content-Disposition") ?? "")

        var children: [Part] = []
        if type.hasPrefix("multipart/"), depth < maxDepth, let boundary = typeParameters["boundary"], !boundary.isEmpty {
            let inner = type == "multipart/digest" ? "message/rfc822" : "text/plain"
            for range in split(bytes, body, boundary: Array(boundary.utf8), limit: budget) where budget > 0 {
                children.append(parse(bytes, range, defaultType: inner, depth: depth + 1, budget: &budget))
            }
        }
        // Without a boundary there are no parts to tell apart: it is shown as it is.
        if children.isEmpty, type.hasPrefix("multipart/") { type = "text/plain" }
        return Part(headers: headers, type: type, typeParameters: typeParameters, disposition: disposition.lowercased(),
                    dispositionParameters: dispositionParameters, body: body, children: children)
    }

    private static func readHeaders(_ bytes: UnsafeRawBufferPointer, _ range: Range<Int>) -> (headers: [Header], body: Int) {
        var headers: [Header] = []
        var current: [UInt8] = []
        func flush() {
            defer { current = [] }
            guard let colon = current.firstIndex(of: UInt8(ascii: ":")), headers.count < maxHeaders else { return }
            headers.append(Header(name: decode(Data(current[..<colon]), charset: nil).trimmingCharacters(in: .whitespaces),
                                  value: decode(Data(current[(colon + 1)...]), charset: nil).trimmingCharacters(in: .whitespaces)))
        }
        var i = range.lowerBound
        while i < range.upperBound {
            let end = lineEnd(bytes, i, range.upperBound)
            let next = min(end + 1, range.upperBound)
            let stop = end > i && bytes[end - 1] == carriageReturn ? end - 1 : end
            if stop == i { flush(); return (headers, next) }
            let line = bytes[i..<stop]
            if bytes[i] == 32 || bytes[i] == 9 {
                if !current.isEmpty, current.count + line.count <= maxHeaderBytes { current += line }
            } else if isHeader(line) {
                flush()
                current = Array(line.prefix(maxHeaderBytes))
            } else if !(headers.isEmpty && current.isEmpty && line.starts(with: Array("From ".utf8))) {
                // Not a mailbox file's first line, so the message starts here with no blank line before it.
                flush()
                return (headers, i)
            }
            i = next
        }
        flush()
        return (headers, range.upperBound)
    }

    private static func isHeader(_ line: Slice<UnsafeRawBufferPointer>) -> Bool {
        guard let colon = line.prefix(200).firstIndex(of: UInt8(ascii: ":")), colon > line.startIndex else { return false }
        return line[..<colon].allSatisfy { $0 > 32 && $0 < 127 }
            // "Subject : hello", which some programs write.
            || line[..<colon].last == 32 && line[..<colon].dropLast().allSatisfy { $0 > 32 && $0 < 127 }
    }

    /// The parts between the boundary's lines, without the line break before each.
    private static func split(_ bytes: UnsafeRawBufferPointer, _ range: Range<Int>, boundary: [UInt8], limit: Int) -> [Range<Int>] {
        let dash = UInt8(ascii: "-")
        var parts: [Range<Int>] = []
        var start: Int?
        var i = range.lowerBound
        while i < range.upperBound, parts.count < limit {
            let end = lineEnd(bytes, i, range.upperBound)
            let mark = i + 2 + boundary.count
            if mark <= end, bytes[i] == dash, bytes[i + 1] == dash, bytes[(i + 2)..<mark].elementsEqual(boundary) {
                let closes = mark + 2 <= end && bytes[mark] == dash && bytes[mark + 1] == dash
                if bytes[(closes ? mark + 2 : mark)..<end].allSatisfy({ $0 == 32 || $0 == 9 || $0 == carriageReturn }) {
                    if let start {
                        var stop = i
                        if stop > start, bytes[stop - 1] == newline { stop -= 1 }
                        if stop > start, bytes[stop - 1] == carriageReturn { stop -= 1 }
                        parts.append(start..<stop)
                    }
                    start = closes ? nil : min(end + 1, range.upperBound)
                    if closes { break }
                }
            }
            i = end + 1
        }
        // Cut short: what there is of the last part.
        if let start, start < range.upperBound, parts.count < limit { parts.append(start..<range.upperBound) }
        return parts
    }
}

// MARK: - Header values

extension MailMessage {
    /// `attachment; filename="a.pdf"` → the value and its parameters, by lowercase name. Joins the pieces
    /// of a long one and undoes its encoding (`filename*0*=utf-8''…`, RFC 2231).
    static func parseParameters(_ header: String) -> (value: String, parameters: [String: String]) {
        let chars = Array(header)
        var i = 0
        func readToken(until stops: Set<Character>) -> String {
            var out = ""
            while i < chars.count, !stops.contains(chars[i]) { out.append(chars[i]); i += 1 }
            return out
        }
        let value = withoutComments(readToken(until: [";"]))
        var plain: [String: String] = [:]
        var pieces: [String: [(index: Int, encoded: Bool, text: String)]] = [:]
        while i < chars.count {
            i += 1
            let name = readToken(until: ["=", ";"]).trimmingCharacters(in: .whitespaces).lowercased()
            guard i < chars.count, chars[i] == "=" else { continue }
            i += 1
            while i < chars.count, chars[i].isWhitespace { i += 1 }
            var text = ""
            if i < chars.count, chars[i] == "\"" {
                i += 1
                while i < chars.count, chars[i] != "\"" {
                    // Only an escape before these: some programs write C:\folder\file as it is.
                    if chars[i] == "\\", i + 1 < chars.count, chars[i + 1] == "\"" || chars[i + 1] == "\\" { i += 1 }
                    text.append(chars[i])
                    i += 1
                }
                _ = readToken(until: [";"])
            } else {
                text = readToken(until: [";"]).trimmingCharacters(in: .whitespaces)
            }
            guard !name.isEmpty else { continue }
            let bits = name.split(separator: "*", omittingEmptySubsequences: false)
            if bits.count == 1 {
                if plain[name] == nil { plain[name] = text }
            } else {
                pieces[String(bits[0]), default: []].append((Int(bits[1]) ?? 0, bits.last == "", text))
            }
        }
        for (name, list) in pieces where !name.isEmpty {
            var charset: String?
            var bytes = Data()
            for (n, piece) in list.sorted(by: { $0.index < $1.index }).enumerated() {
                var text = Substring(piece.text)
                if n == 0, piece.encoded {
                    let bits = piece.text.split(separator: "'", maxSplits: 2, omittingEmptySubsequences: false)
                    if bits.count == 3 { charset = String(bits[0]); text = bits[2] }
                }
                bytes += piece.encoded ? decodePercent(text) : Data(text.utf8)
            }
            plain[name] = decode(bytes, charset: charset)
        }
        return (value, plain)
    }

    private static func decodePercent(_ text: Substring) -> Data {
        decodeHex(Array(text.utf8), mark: UInt8(ascii: "%"))
    }

    private static func decodeHex(_ bytes: [UInt8], mark: UInt8) -> Data {
        var out = Data(capacity: bytes.count)
        var i = 0
        while i < bytes.count {
            if bytes[i] == mark, i + 2 < bytes.count, let high = hex(bytes[i + 1]), let low = hex(bytes[i + 2]) {
                out.append(high << 4 | low)
                i += 3
            } else {
                out.append(bytes[i])
                i += 1
            }
        }
        return out
    }

    private static func hex(_ byte: UInt8) -> UInt8? {
        switch byte {
        case 48...57: byte - 48
        case 65...70: byte - 55
        case 97...102: byte - 87
        default: nil
        }
    }

    /// Takes out `(comments)`, which can nest.
    static func withoutComments(_ text: String) -> String {
        guard text.contains("(") else { return text.trimmingCharacters(in: .whitespaces) }
        var depth = 0
        var out = ""
        for ch in text {
            if ch == "(" { depth += 1 } else if ch == ")", depth > 0 { depth -= 1 } else if depth == 0 { out.append(ch) }
        }
        return out.trimmingCharacters(in: .whitespaces)
    }

    /// One line, without the invisible characters that turn text around: "exe.fdp" can be made to
    /// read "pdf.exe" the other way about.
    static func clean(_ text: String) -> String {
        let hidden: Set<UInt32> = [0x200B, 0x200E, 0x200F, 0x202A, 0x202B, 0x202C, 0x202D, 0x202E, 0x2066, 0x2067, 0x2068, 0x2069, 0xFEFF]
        var out = String.UnicodeScalarView()
        for scalar in text.unicodeScalars where !hidden.contains(scalar.value) {
            out.append(scalar.value < 32 || scalar.value == 127 || scalar.value == 0x2028 || scalar.value == 0x2029 ? " " : scalar)
        }
        return String(out).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Undoes encoded words, `=?charset?B or Q?text?=`. A character may be split over two words, so
    /// neighbours in one character set are joined before they're decoded.
    static func decodeWords(_ text: String) -> String {
        guard text.contains("=?") else { return text }
        let bytes = Array(text.utf8)
        let mark = UInt8(ascii: "?"), equals = UInt8(ascii: "=")
        var out = ""
        var pending: (charset: String, bytes: Data)?
        func flush() {
            if let word = pending { out += decode(word.bytes, charset: word.charset) }
            pending = nil
        }
        var done = 0
        var i = 0
        while i + 1 < bytes.count {
            guard bytes[i] == equals, bytes[i + 1] == mark,
                  let first = bytes[(i + 2)..<min(bytes.count, i + 82)].firstIndex(of: mark), first > i + 2,
                  first + 2 < bytes.count, bytes[first + 2] == mark else { i += 1; continue }
            let kind = bytes[first + 1] | 0x20
            guard kind == UInt8(ascii: "b") || kind == UInt8(ascii: "q") else { i += 1; continue }
            let start = first + 3
            var end = start
            while end + 1 < bytes.count, !(bytes[end] == mark && bytes[end + 1] == equals) { end += 1 }
            // None of the words from here on end.
            guard end + 1 < bytes.count else { break }

            // A language can follow the character set: utf-8*en.
            let charset = String(decoding: bytes[(i + 2)..<first], as: UTF8.self).split(separator: "*").first.map { $0.lowercased() } ?? ""
            let raw = Array(bytes[start..<end])
            let word = kind == UInt8(ascii: "b") ? decodeBase64(Data(raw))
                : decodeHex(raw.map { $0 == UInt8(ascii: "_") ? 32 : $0 }, mark: equals)
            let between = bytes[done..<i]
            if let last = pending, between.allSatisfy({ $0 == 32 || $0 == 9 }) {
                if last.charset == charset {
                    pending?.bytes.append(word)
                } else {
                    flush()
                    pending = (charset, word)
                }
            } else {
                flush()
                out += String(decoding: between, as: UTF8.self)
                pending = (charset, word)
            }
            i = end + 2
            done = i
        }
        flush()
        return out + String(decoding: bytes[done...], as: UTF8.self)
    }

    /// `"Ann, B" <ann@example.com>, bob@example.com` and groups (`Team: a@x, b@x;`).
    static func parseAddresses(_ header: String) -> [Address] {
        var out: [Address] = []
        var name = "", address: String?, comment = ""
        func flush() {
            defer { name = ""; address = nil; comment = "" }
            let shown = clean(decodeWords(name))
            if let address {
                out.append(Address(name: shown, address: clean(address)))
            } else if !shown.isEmpty {
                // Only an address, or (the old way) an address and then the name in brackets.
                out.append(shown.contains("@") ? Address(name: clean(decodeWords(comment)), address: shown) : Address(name: shown, address: ""))
            }
        }
        let chars = Array(header)
        var i = 0
        while i < chars.count {
            let ch = chars[i]
            switch ch {
            case "\"":
                i += 1
                while i < chars.count, chars[i] != "\"" {
                    if chars[i] == "\\", i + 1 < chars.count { i += 1 }
                    name.append(chars[i])
                    i += 1
                }
            case "(":
                var depth = 1
                i += 1
                while i < chars.count {
                    if chars[i] == "(" { depth += 1 } else if chars[i] == ")" { depth -= 1 }
                    if depth == 0 { break }
                    comment.append(chars[i])
                    i += 1
                }
            case "<":
                var inside = ""
                i += 1
                while i < chars.count, chars[i] != ">" { inside.append(chars[i]); i += 1 }
                address = inside
            case ",", ";": flush()
            case ":" where address == nil && !name.contains("@"): name = ""
            default: name.append(ch)
            }
            i += 1
        }
        flush()
        return out
    }

    /// `Tue, 29 Dec 2026 09:15:00 -0500 (EST)`, and the shorter ways of writing it.
    static func parseDate(_ header: String) -> Date? {
        let words = withoutComments(header).replacingOccurrences(of: ",", with: " ").split(whereSeparator: \.isWhitespace).map(String.init)
        guard let at = words.firstIndex(where: { Int($0) != nil }), at + 3 < words.count, let day = Int(words[at]), var year = Int(words[at + 2]) else { return nil }
        let months = ["jan", "feb", "mar", "apr", "may", "jun", "jul", "aug", "sep", "oct", "nov", "dec"]
        guard let month = months.firstIndex(of: String(words[at + 1].lowercased().prefix(3))), (1...31).contains(day) else { return nil }
        if year < 50 { year += 2000 } else if year < 1000 { year += 1900 }
        let time = words[at + 3].split(separator: ":").map { Int($0) ?? -1 }
        guard (1900...9999).contains(year), (2...3).contains(time.count), (0...23).contains(time[0]), (0...59).contains(time[1]),
              time.count == 2 || (0...60).contains(time[2]) else { return nil }
        var offset = 0
        if at + 4 < words.count {
            let zone = words[at + 4]
            let named = ["EST": -5, "EDT": -4, "CST": -6, "CDT": -5, "MST": -7, "MDT": -6, "PST": -8, "PDT": -7]
            if let first = zone.first, first == "+" || first == "-", zone.count == 5, let number = Int(zone.dropFirst()), number <= 1500 {
                offset = (number / 100 * 60 + number % 100) * 60 * (first == "-" ? -1 : 1)
            } else {
                offset = (named[zone.uppercased()] ?? 0) * 3600
            }
        }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        return calendar.date(from: DateComponents(year: year, month: month + 1, day: day, hour: time[0], minute: time[1], second: time.count == 3 ? time[2] : 0))?
            .addingTimeInterval(-Double(offset))
    }
}

// MARK: - Bytes and characters

extension MailMessage {
    fileprivate static let base64Values: [Int8] = {
        var values = [Int8](repeating: -1, count: 256)
        for (i, byte) in "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/".utf8.enumerated() { values[Int(byte)] = Int8(i) }
        return values
    }()

    /// Leaves out what isn't base64 and carries on after padding: Foundation's own gives up on both.
    static func decodeBase64(_ data: Data) -> Data {
        var out = [UInt8]()
        out.reserveCapacity(data.count / 4 * 3 + 3)
        base64Values.withUnsafeBufferPointer { values in
            data.withUnsafeBytes { bytes in
                var bits: UInt32 = 0
                var count = 0
                for byte in bytes {
                    let value = values[Int(byte)]
                    if value >= 0 {
                        bits = bits << 6 | UInt32(value)
                        count += 1
                        if count == 4 {
                            out.append(UInt8(truncatingIfNeeded: bits >> 16))
                            out.append(UInt8(truncatingIfNeeded: bits >> 8))
                            out.append(UInt8(truncatingIfNeeded: bits))
                            bits = 0
                            count = 0
                        }
                    } else if byte == UInt8(ascii: "=") {
                        finish()
                    }
                }
                finish()

                func finish() {
                    if count >= 2 { out.append(UInt8(truncatingIfNeeded: bits >> (count == 3 ? 10 : 4))) }
                    if count == 3 { out.append(UInt8(truncatingIfNeeded: bits >> 2)) }
                    bits = 0
                    count = 0
                }
            }
        }
        return Data(out)
    }

    static func decodeQuotedPrintable(_ data: Data) -> Data {
        var out = [UInt8]()
        out.reserveCapacity(data.count)
        data.withUnsafeBytes { bytes in
            var i = 0
            while i < bytes.count {
                guard bytes[i] == UInt8(ascii: "=") else { out.append(bytes[i]); i += 1; continue }
                if i + 2 < bytes.count, let high = hex(bytes[i + 1]), let low = hex(bytes[i + 2]) {
                    out.append(high << 4 | low)
                    i += 3
                    continue
                }
                // A line that goes on, maybe with spaces added after the "=".
                var j = i + 1
                while j < bytes.count, bytes[j] == 32 || bytes[j] == 9 { j += 1 }
                if j < bytes.count, bytes[j] == carriageReturn { j += 1 }
                if j < bytes.count, bytes[j] == newline {
                    i = j + 1
                } else if j >= bytes.count {
                    i = j
                } else {
                    out.append(bytes[i])
                    i += 1
                }
            }
        }
        return Data(out)
    }

    /// The character set an HTML part says it's in, when its headers don't.
    private static func charsetInHTML(_ data: Data) -> String? {
        let start = String(decoding: data.prefix(2048), as: UTF8.self)
        guard let at = start.range(of: "charset=", options: .caseInsensitive) else { return nil }
        let name = start[at.upperBound...].drop { $0 == "\"" || $0 == "'" || $0 == " " }.prefix { $0.isLetter || $0.isNumber || "-_:.".contains($0) }
        // It was read well enough to find this, so it isn't in 16-bit characters whatever it says.
        return name.isEmpty || name.lowercased().hasPrefix("utf-16") ? nil : String(name)
    }

    /// Never fails: what can't be read in `charset` is read as browsers would, with � for the rest.
    static func decode(_ data: Data, charset: String?) -> String {
        let data = data.starts(with: [0xEF, 0xBB, 0xBF]) ? Data(data.dropFirst(3)) : data
        let name = (charset ?? "").trimmingCharacters(in: CharacterSet(charactersIn: " \t\"'")).lowercased()
        switch name {
        case "utf-8", "utf8":
            return String(decoding: data, as: UTF8.self)
        case "", "us-ascii", "ascii", "unknown-8bit", "x-unknown", "default":
            return String(data: data, encoding: .utf8) ?? western(data)
        case "iso-8859-1", "iso8859-1", "latin1", "windows-1252", "cp1252":
            return western(data)
        default:
            return other(data, charset: name) ?? String(data: data, encoding: .utf8) ?? western(data)
        }
    }

    private static func western(_ data: Data) -> String {
        String(data: data, encoding: .windowsCP1252) ?? String(data: data, encoding: .isoLatin1) ?? String(decoding: data, as: UTF8.self)
    }

    private static func other(_ data: Data, charset: String) -> String? {
        #if canImport(Darwin)
        // Browsers read these as the bigger sets that grew out of them, and senders count on it.
        let wider: [String: CFStringEncodings] = [
            "gb2312": .GB_18030_2000, "gbk": .GB_18030_2000, "ks_c_5601-1987": .dosKorean, "euc-kr": .dosKorean,
            "shift_jis": .dosJapanese, "shift-jis": .dosJapanese, "sjis": .dosJapanese, "big5": .dosChineseTrad,
            "iso-8859-9": .windowsLatin5,
        ]
        let encoding = wider[charset].map { CFStringEncoding($0.rawValue) } ?? CFStringConvertIANACharSetNameToEncoding(charset as CFString)
        guard encoding != kCFStringEncodingInvalidId else { return nil }
        let number = CFStringConvertEncodingToNSStringEncoding(encoding)
        if let text = String(data: data, encoding: String.Encoding(rawValue: number)) { return text }
        var text: NSString?
        _ = NSString.stringEncoding(for: data, encodingOptions: [
            .suggestedEncodingsKey: [number], .useOnlySuggestedEncodingsKey: true, .allowLossyKey: true,
        ], convertedString: &text, usedLossyConversion: nil)
        return text as String?
        #else
        let known: [String: String.Encoding] = [
            "iso-8859-2": .isoLatin2, "windows-1250": .windowsCP1250, "windows-1251": .windowsCP1251, "windows-1253": .windowsCP1253,
            "windows-1254": .windowsCP1254, "iso-8859-9": .windowsCP1254, "shift_jis": .shiftJIS, "euc-jp": .japaneseEUC,
            "iso-2022-jp": .iso2022JP, "utf-16": .utf16, "utf-16le": .utf16LittleEndian, "utf-16be": .utf16BigEndian,
        ]
        return known[charset].flatMap { String(data: data, encoding: $0) }
        #endif
    }
}
