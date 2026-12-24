#if canImport(AppKit)
import AppKit
#endif
import Foundation
import Security
#if canImport(AppKit)
import UniformTypeIdentifiers
#endif

/// Parses and renders JSON documents (`.json`, `.geojson`, `.webmanifest`, and remote
/// `application/json` / `*+json` responses) as an interactive, syntax-highlighted page with
/// collapsible Tree, Pretty, and Raw views, live filtering, path/value copy, exact key order &
/// number precision, and graceful syntax-error reporting.
enum JSONRenderer {
    static let extensions: Set<String> = ["json", "geojson", "webmanifest"]

    static let mimeTypes: Set<String> = [
        "application/json",
        "text/json",
        "application/x-json",
    ]

    private static let ambiguousMimeTypes: Set<String> = [
        "",
        "text/plain",
        "application/octet-stream",
        "binary/octet-stream",
        "application/unknown",
    ]

    // What a JSON page costs is mostly its element count: WebKit's footprint grows by about 2 KB
    // per element, and a tree row is ten of them. Measured on an M1 (web process footprint once
    // laid out; an empty page is 32 MB): 6,900 nodes in the tree, 230 MB and 0.5 s; 33,000 nodes,
    // 830 MB and 1.7 s; 66,000 nodes in Pretty, 1 GB and 2.8 s. Each limit below keeps a page
    // under about 200 MB and a second, and past the last one WebKit shows the file as plain text.

    /// Past this, Tuff doesn't render the file at all: WebKit shows it as plain text
    /// (`RenderedFileKind.maxSourceBytes`).
    static let maxRenderBytes = 3 * 1024 * 1024
    /// Past this, the page shows the file in one block (indented if it is valid, no line numbers
    /// or colours), about 40 MB a megabyte. Under it the viewer holds the file in five copies
    /// (tree, Pretty, Raw and two scripts).
    static let maxViewerBytes = 1024 * 1024
    /// Tree DOM node cap; past it a valid file opens in Pretty, which costs about half as much.
    static let maxTreeNodes = 5_000
    /// Pretty line cap (one line per node, about); past it, the indented text in one block.
    static let maxPrettyNodes = 8_000
    /// Raw view line cap: each line is an element with its number.
    static let maxRawLines = 15_000
    /// Above this node count, nodes at depth >= 2 start collapsed for instant initial layout.
    static let autoCollapseThreshold = 4_000

    #if canImport(AppKit)
    static var contentTypes: [UTType] {
        var types: [UTType] = [.json]
        for ext in ["json", "geojson", "webmanifest"] {
            if let t = UTType(filenameExtension: ext), !types.contains(t) { types.append(t) }
        }
        return types
    }

    static let favicon: NSImage = {
        let color = NSColor.systemOrange
        let config = NSImage.SymbolConfiguration(pointSize: 13, weight: .semibold)
            .applying(.init(paletteColors: [color]))
        return NSImage(systemSymbolName: "curlybraces", accessibilityDescription: "JSON")?
            .withSymbolConfiguration(config) ?? NSImage()
    }()
    #endif

    static func isJSONURL(_ url: URL) -> Bool {
        extensions.contains(url.pathExtension.lowercased())
    }

    /// Whether a main-frame response should be rendered by the JSON viewer.
    /// Never hijacks HTML, XML, media, JS, or CSS responses that happen to end in `.json`.
    static func isJSONResponse(_ response: URLResponse) -> Bool {
        guard let url = response.url,
              let scheme = url.scheme?.lowercased(),
              scheme == "file" || scheme == "http" || scheme == "https" else {
            return false
        }
        let type = response.mimeType?.lowercased().trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

        if mimeTypes.contains(type) || type.hasSuffix("+json") {
            return true
        }

        if type == "text/html" || type == "application/xhtml+xml" || type == "application/xml"
            || type == "text/xml" || type == "text/css" || type == "text/javascript"
            || type == "application/javascript" || type.hasPrefix("image/")
            || type.hasPrefix("video/") || type.hasPrefix("audio/") || type == "application/pdf" {
            return false
        }

        if url.isFileURL, isJSONURL(url) {
            return true
        }

        guard ambiguousMimeTypes.contains(type) else { return false }
        let candidates = [
            response.url?.pathExtension,
            response.suggestedFilename.map { ($0 as NSString).pathExtension },
        ]
        return candidates.compactMap { $0?.lowercased() }.contains { extensions.contains($0) }
    }

    // MARK: - Order-preserving RFC 8259 JSON AST & Parser

    indirect enum Value: Equatable {
        case object([(key: String, value: Value)])
        case array([Value])
        case string(String)
        case number(String)
        case bool(Bool)
        case null

        static func == (lhs: Value, rhs: Value) -> Bool {
            switch (lhs, rhs) {
            case (.null, .null): return true
            case (.bool(let a), .bool(let b)): return a == b
            case (.number(let a), .number(let b)): return a == b
            case (.string(let a), .string(let b)): return a == b
            case (.array(let a), .array(let b)): return a == b
            case (.object(let a), .object(let b)):
                guard a.count == b.count else { return false }
                for (l, r) in zip(a, b) {
                    if l.key != r.key || l.value != r.value { return false }
                }
                return true
            default: return false
            }
        }

        var nodeCount: Int {
            switch self {
            case .object(let pairs):
                return pairs.reduce(1) { $0 + $1.value.nodeCount }
            case .array(let items):
                return items.reduce(1) { $0 + $1.nodeCount }
            default:
                return 1
            }
        }

        var summaryDescription: String {
            switch self {
            case .object(let pairs):
                let n = pairs.count
                return "Object · \(n == 1 ? "1 key" : "\(n.formatted()) keys")"
            case .array(let items):
                let n = items.count
                return "Array · \(n == 1 ? "1 item" : "\(n.formatted()) items")"
            case .string: return "String"
            case .number: return "Number"
            case .bool: return "Boolean"
            case .null: return "Null"
            }
        }

        /// Formats this value as 2-space indented JSON preserving exact key order and number lexemes.
        func formatted(indent: Int = 0) -> String {
            var out = ""
            appendFormatted(to: &out, indent: indent)
            return out
        }

        private func appendFormatted(to out: inout String, indent: Int) {
            switch self {
            case .null:
                out += "null"
            case .bool(let b):
                out += b ? "true" : "false"
            case .number(let raw):
                out += raw
            case .string(let s):
                out += JSONRenderer.quoteJSONString(s)
            case .array(let items):
                if items.isEmpty { out += "[]"; return }
                out += "[\n"
                let pad = String(repeating: "  ", count: indent + 1)
                for (idx, item) in items.enumerated() {
                    out += pad
                    item.appendFormatted(to: &out, indent: indent + 1)
                    if idx + 1 < items.count { out += "," }
                    out += "\n"
                }
                out += String(repeating: "  ", count: indent) + "]"
            case .object(let pairs):
                if pairs.isEmpty { out += "{}"; return }
                out += "{\n"
                let pad = String(repeating: "  ", count: indent + 1)
                for (idx, pair) in pairs.enumerated() {
                    out += pad + JSONRenderer.quoteJSONString(pair.key) + ": "
                    pair.value.appendFormatted(to: &out, indent: indent + 1)
                    if idx + 1 < pairs.count { out += "," }
                    out += "\n"
                }
                out += String(repeating: "  ", count: indent) + "}"
            }
        }
    }

    struct ParseError: Error, Equatable {
        let message: String
        let line: Int
        let column: Int

        var displayText: String {
            "Line \(line), column \(column): \(message)"
        }
    }

    static func parseValue(_ text: String) -> Result<Value, ParseError> {
        var parser = Parser(source: text)
        return parser.parse()
    }

    private struct Parser {
        private let bytes: [UInt8]
        private var index = 0
        private var line = 1
        private var column = 1
        private var depth = 0
        private static let maxDepth = 512

        init(source: String) {
            var s = source
            if s.hasPrefix("\u{FEFF}") { s.removeFirst() }
            self.bytes = Array(s.utf8)
        }

        mutating func parse() -> Result<Value, ParseError> {
            skipWhitespace()
            if isAtEnd {
                return .failure(ParseError(message: "Empty JSON input", line: line, column: column))
            }
            do {
                let value = try parseValue()
                skipWhitespace()
                if !isAtEnd {
                    throw error("Unexpected trailing character '\(currentPrintable())'")
                }
                return .success(value)
            } catch let err as ParseError {
                return .failure(err)
            } catch {
                return .failure(ParseError(message: error.localizedDescription, line: line, column: column))
            }
        }

        private var isAtEnd: Bool { index >= bytes.count }
        private var current: UInt8 { bytes[index] }

        private func error(_ msg: String) -> ParseError {
            ParseError(message: msg, line: line, column: column)
        }

        private func currentPrintable() -> String {
            guard !isAtEnd else { return "EOF" }
            let b = current
            if b >= 0x20 && b < 0x7F { return String(UnicodeScalar(b)) }
            return String(format: "0x%02X", b)
        }

        private mutating func advance() {
            guard !isAtEnd else { return }
            let b = bytes[index]
            index += 1
            if b == 0x0A { // \n
                line += 1
                column = 1
            } else if b == 0x0D { // \r or \r\n
                if !isAtEnd && bytes[index] == 0x0A { index += 1 }
                line += 1
                column = 1
            } else if (b & 0xC0) != 0x80 {
                // Count UTF-8 leading bytes for human-readable column numbers.
                column += 1
            }
        }

        private mutating func skipWhitespace() {
            while !isAtEnd {
                switch current {
                case 0x20, 0x09, 0x0A, 0x0D:
                    advance()
                default:
                    return
                }
            }
        }

        private mutating func parseValue() throws -> Value {
            skipWhitespace()
            guard !isAtEnd else { throw error("Unexpected end of input") }
            switch current {
            case 0x7B: return try parseObject() // {
            case 0x5B: return try parseArray()  // [
            case 0x22: return .string(try parseString()) // "
            case 0x74: return try parseLiteral("true", value: .bool(true))
            case 0x66: return try parseLiteral("false", value: .bool(false))
            case 0x6E: return try parseLiteral("null", value: .null)
            case 0x2D, 0x30...0x39: return .number(try parseNumber())
            default:
                throw error("Unexpected character '\(currentPrintable())'")
            }
        }

        private mutating func parseObject() throws -> Value {
            depth += 1
            guard depth <= Self.maxDepth else { throw error("Maximum nesting depth exceeded") }
            defer { depth -= 1 }

            advance() // {
            skipWhitespace()
            if !isAtEnd && current == 0x7D { // }
                advance()
                return .object([])
            }

            var pairs: [(String, Value)] = []
            while true {
                skipWhitespace()
                guard !isAtEnd else { throw error("Unterminated object") }
                guard current == 0x22 else { throw error("Expected string key in object") }
                let key = try parseString()
                skipWhitespace()
                guard !isAtEnd && current == 0x3A else { throw error("Expected ':' after object key") }
                advance() // :
                let val = try parseValue()
                pairs.append((key, val))
                skipWhitespace()
                guard !isAtEnd else { throw error("Unterminated object") }
                if current == 0x2C { // ,
                    advance()
                    continue
                }
                if current == 0x7D { // }
                    advance()
                    return .object(pairs)
                }
                throw error("Expected ',' or '}' in object")
            }
        }

        private mutating func parseArray() throws -> Value {
            depth += 1
            guard depth <= Self.maxDepth else { throw error("Maximum nesting depth exceeded") }
            defer { depth -= 1 }

            advance() // [
            skipWhitespace()
            if !isAtEnd && current == 0x5D { // ]
                advance()
                return .array([])
            }

            var items: [Value] = []
            while true {
                let val = try parseValue()
                items.append(val)
                skipWhitespace()
                guard !isAtEnd else { throw error("Unterminated array") }
                if current == 0x2C { // ,
                    advance()
                    continue
                }
                if current == 0x5D { // ]
                    advance()
                    return .array(items)
                }
                throw error("Expected ',' or ']' in array")
            }
        }

        private mutating func parseString() throws -> String {
            advance() // opening "
            var out: [UInt8] = []
            while !isAtEnd {
                let b = current
                if b == 0x22 { // closing "
                    advance()
                    return String(decoding: out, as: UTF8.self)
                }
                if b < 0x20 {
                    throw error("Unescaped control character in string")
                }
                if b == 0x5C { // backslash
                    advance()
                    guard !isAtEnd else { throw error("Unterminated escape sequence") }
                    let esc = current
                    switch esc {
                    case 0x22: out.append(0x22); advance()
                    case 0x5C: out.append(0x5C); advance()
                    case 0x2F: out.append(0x2F); advance()
                    case 0x62: out.append(0x08); advance()
                    case 0x66: out.append(0x0C); advance()
                    case 0x6E: out.append(0x0A); advance()
                    case 0x72: out.append(0x0D); advance()
                    case 0x74: out.append(0x09); advance()
                    case 0x75:
                        advance()
                        let unit = try parseHex4()
                        if (0xD800...0xDBFF).contains(unit) {
                            guard index + 1 < bytes.count, bytes[index] == 0x5C, bytes[index + 1] == 0x75 else {
                                throw error("Unpaired high surrogate in \\u escape")
                            }
                            advance(); advance()
                            let low = try parseHex4()
                            guard (0xDC00...0xDFFF).contains(low) else {
                                throw error("Invalid low surrogate in \\u escape")
                            }
                            let cp = 0x10000 + ((UInt32(unit - 0xD800) << 10) | UInt32(low - 0xDC00))
                            guard let scalar = UnicodeScalar(cp) else { throw error("Invalid Unicode scalar") }
                            out.append(contentsOf: String(scalar).utf8)
                        } else if (0xDC00...0xDFFF).contains(unit) {
                            throw error("Unpaired low surrogate in \\u escape")
                        } else {
                            guard let scalar = UnicodeScalar(unit) else { throw error("Invalid Unicode scalar") }
                            out.append(contentsOf: String(scalar).utf8)
                        }
                    default:
                        throw error("Invalid escape '\\\(currentPrintable())'")
                    }
                } else {
                    out.append(b)
                    advance()
                }
            }
            throw error("Unterminated string")
        }

        private mutating func parseHex4() throws -> UInt16 {
            var value: UInt16 = 0
            for _ in 0..<4 {
                guard !isAtEnd else { throw error("Incomplete \\u escape") }
                let b = current
                let digit: UInt16
                switch b {
                case 0x30...0x39: digit = UInt16(b - 0x30)
                case 0x41...0x46: digit = UInt16(b - 0x41 + 10)
                case 0x61...0x66: digit = UInt16(b - 0x61 + 10)
                default: throw error("Invalid hex digit in \\u escape")
                }
                value = (value << 4) | digit
                advance()
            }
            return value
        }

        private mutating func parseNumber() throws -> String {
            let start = index
            if current == 0x2D { advance() } // -
            guard !isAtEnd else { throw error("Invalid number") }
            if current == 0x30 {
                advance()
                if !isAtEnd && (0x30...0x39).contains(current) {
                    throw error("Leading zeros are not allowed in JSON numbers")
                }
            } else if (0x31...0x39).contains(current) {
                while !isAtEnd && (0x30...0x39).contains(current) { advance() }
            } else {
                throw error("Invalid number")
            }
            if !isAtEnd && current == 0x2E { // .
                advance()
                guard !isAtEnd && (0x30...0x39).contains(current) else {
                    throw error("Expected digit after decimal point")
                }
                while !isAtEnd && (0x30...0x39).contains(current) { advance() }
            }
            if !isAtEnd && (current == 0x65 || current == 0x45) { // e / E
                advance()
                if !isAtEnd && (current == 0x2B || current == 0x2D) { advance() }
                guard !isAtEnd && (0x30...0x39).contains(current) else {
                    throw error("Expected digit in exponent")
                }
                while !isAtEnd && (0x30...0x39).contains(current) { advance() }
            }
            return String(decoding: bytes[start..<index], as: UTF8.self)
        }

        private mutating func parseLiteral(_ expected: String, value: Value) throws -> Value {
            for b in expected.utf8 {
                guard !isAtEnd && current == b else {
                    throw error("Expected '\(expected)'")
                }
                advance()
            }
            return value
        }
    }

    // MARK: - Rendered Model

    struct RenderedDocument {
        let title: String
        let filename: String
        let metaText: String
        let valid: Bool
        let defaultMode: String // "tree", "pretty", or "raw"
        let hasTree: Bool
        let hasPretty: Bool
        let errorBannerText: String?
        let errorLine: Int?
        let treeHTML: String
        let prettyLinesHTML: String
        let prettyText: String
        let rawLinesHTML: String
        let rawText: String
        let simplifiedLarge: Bool
    }

    static func render(_ text: String, sourceURL: URL? = nil) -> RenderedDocument {
        let byteCount = text.utf8.count
        var normalized = text
        if normalized.hasPrefix("\u{FEFF}") { normalized.removeFirst() }
        normalized = normalized
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")

        let filename = sourceURL.map {
            let last = $0.lastPathComponent.removingPercentEncoding ?? $0.lastPathComponent
            return last.isEmpty || last == "/" ? ($0.host ?? "data.json") : last
        } ?? "data.json"

        let sizeStr = formatBytes(byteCount)

        /// The file's text in one block: indented when it is valid (a minified one is a single
        /// line otherwise), unless indenting makes it too big for the page too.
        func light(_ meta: String, value: Value? = nil) -> RenderedDocument {
            let pretty = value.map { $0.formatted() }.flatMap { $0.utf8.count <= maxRenderBytes ? $0 : nil }
            return RenderedDocument(
                title: filename,
                filename: filename,
                metaText: meta,
                valid: value != nil,
                defaultMode: pretty == nil ? "raw" : "pretty",
                hasTree: false,
                hasPretty: pretty != nil,
                errorBannerText: "This JSON file is too big for the tree view. Showing its text instead.",
                errorLine: nil,
                treeHTML: "",
                prettyLinesHTML: pretty.map { "<div class=\"raw-plain\">\(escapeHTML($0))</div>" } ?? "",
                prettyText: pretty ?? normalized,
                rawLinesHTML: "<div class=\"raw-plain\">\(escapeHTML(normalized))</div>",
                rawText: normalized,
                simplifiedLarge: true
            )
        }

        if byteCount > maxViewerBytes {
            return light("Large file · \(sizeStr)", value: try? parseValue(normalized).get())
        }
        let lineCount = normalized.utf8.reduce(1) { $0 + ($1 == 0x0A ? 1 : 0) }

        switch parseValue(normalized) {
        case .success(let value):
            let nodes = value.nodeCount
            let meta = "\(value.summaryDescription) · \(sizeStr)"
            guard nodes <= maxPrettyNodes, lineCount <= maxRawLines else {
                return light("\(meta) · \(nodes.formatted()) nodes", value: value)
            }
            let prettyText = value.formatted()
            let prettyHTML = renderPrettyLinesHTML(value)
            let rawHTML = renderRawLinesHTML(normalized, highlightLine: nil)
            if nodes <= maxTreeNodes {
                let autoCollapse = nodes > autoCollapseThreshold
                let tree = renderTreeHTML(value, autoCollapse: autoCollapse)
                return RenderedDocument(
                    title: filename,
                    filename: filename,
                    metaText: meta,
                    valid: true,
                    defaultMode: "tree",
                    hasTree: true,
                    hasPretty: true,
                    errorBannerText: nil,
                    errorLine: nil,
                    treeHTML: tree,
                    prettyLinesHTML: prettyHTML,
                    prettyText: prettyText,
                    rawLinesHTML: rawHTML,
                    rawText: normalized,
                    simplifiedLarge: false
                )
            } else {
                return RenderedDocument(
                    title: filename,
                    filename: filename,
                    metaText: "\(meta) · \(nodes.formatted()) nodes",
                    valid: true,
                    defaultMode: "pretty",
                    hasTree: false,
                    hasPretty: true,
                    errorBannerText: "Large JSON (\(nodes.formatted()) nodes) — showing Pretty view for responsiveness.",
                    errorLine: nil,
                    treeHTML: "",
                    prettyLinesHTML: prettyHTML,
                    prettyText: prettyText,
                    rawLinesHTML: rawHTML,
                    rawText: normalized,
                    simplifiedLarge: false
                )
            }

        case .failure(let err):
            guard lineCount <= maxRawLines else { return light("Invalid JSON · \(sizeStr)") }
            return RenderedDocument(
                title: filename,
                filename: filename,
                metaText: "Invalid JSON · \(sizeStr)",
                valid: false,
                defaultMode: "raw",
                hasTree: false,
                hasPretty: false,
                errorBannerText: "Invalid JSON — \(err.displayText)",
                errorLine: err.line,
                treeHTML: "",
                prettyLinesHTML: "",
                prettyText: normalized,
                rawLinesHTML: renderRawLinesHTML(normalized, highlightLine: err.line),
                rawText: normalized,
                simplifiedLarge: false
            )
        }
    }

    static func pageHTML(for text: String, url: URL, accentHex: String? = nil) -> String {
        let doc = render(text, sourceURL: url)
        return buildPage(doc, url: url, accentHex: accentHex ?? "#3b82f6")
    }

    static func updatePayload(for text: String, url: URL) -> [String: Any] {
        let doc = render(text, sourceURL: url)
        return [
            "title": doc.title,
            "filename": doc.filename,
            "metaText": doc.metaText,
            "valid": doc.valid,
            "defaultMode": doc.defaultMode,
            "hasTree": doc.hasTree,
            "hasPretty": doc.hasPretty,
            "errorBannerText": doc.errorBannerText ?? "",
            "treeHTML": doc.treeHTML,
            "prettyLinesHTML": doc.prettyLinesHTML,
            "prettyText": doc.prettyText,
            "rawLinesHTML": doc.rawLinesHTML,
            "rawText": doc.rawText,
            "simplifiedLarge": doc.simplifiedLarge,
        ]
    }

    // MARK: - Tree & Pretty & Raw HTML Builders

    private static func renderTreeHTML(_ root: Value, autoCollapse: Bool) -> String {
        var out = ""
        appendTreeItem(
            to: &out,
            value: root,
            key: nil,
            arrayIndex: nil,
            trailingComma: false,
            depth: 0,
            autoCollapse: autoCollapse
        )
        return out
    }

    private static func appendTreeItem(
        to out: inout String,
        value: Value,
        key: String?,
        arrayIndex: Int?,
        trailingComma: Bool,
        depth: Int,
        autoCollapse: Bool
    ) {
        let pathAttr: String
        if let key {
            pathAttr = " data-k=\"\(escapeAttr(key))\""
        } else if let arrayIndex {
            pathAttr = " data-i=\"\(arrayIndex)\""
        } else {
            pathAttr = ""
        }

        let keyHTML: String
        if let key {
            keyHTML = "<span class=\"j-key\">\(escapeHTML(quoteJSONString(key)))</span><span class=\"j-punc\">: </span>"
        } else if let arrayIndex {
            keyHTML = "<span class=\"j-idx\">\(arrayIndex)</span><span class=\"j-punc\">: </span>"
        } else {
            keyHTML = ""
        }

        let comma = trailingComma ? "<span class=\"j-comma\">,</span>" : ""
        let actions = "<span class=\"j-acts\"><button class=\"j-act\" data-act=\"path\" title=\"Copy JSONPath\">Path</button><button class=\"j-act\" data-act=\"val\" title=\"Copy value\">Copy</button></span>"

        switch value {
        case .object(let pairs) where !pairs.isEmpty:
            let collapsed = autoCollapse && depth >= 2
            let cls = collapsed ? "j-item j-branch collapsed" : "j-item j-branch"
            let countLabel = pairs.count == 1 ? "1 key" : "\(pairs.count.formatted()) keys"
            out += "<div class=\"\(cls)\"\(pathAttr) data-d=\"\(depth)\">"
            out += "<div class=\"j-row\">"
            out += "<button class=\"j-tog\" type=\"button\" aria-expanded=\"\(!collapsed)\" title=\"Toggle (⌥-click for subtree)\"></button>"
            out += keyHTML
            out += "<span class=\"j-punc\">{</span>"
            out += "<button class=\"j-sum\" type=\"button\">\(countLabel)</button>"
            out += "<span class=\"j-close-in\">}</span>"
            out += trailingComma ? "<span class=\"j-comma-in\">,</span>" : ""
            out += actions
            out += "</div>"
            out += "<div class=\"j-kids\">"
            for (idx, pair) in pairs.enumerated() {
                appendTreeItem(
                    to: &out,
                    value: pair.value,
                    key: pair.key,
                    arrayIndex: nil,
                    trailingComma: idx + 1 < pairs.count,
                    depth: depth + 1,
                    autoCollapse: autoCollapse
                )
            }
            out += "</div>"
            out += "<div class=\"j-close\"><span class=\"j-punc\">}</span>\(comma)</div>"
            out += "</div>"

        case .array(let items) where !items.isEmpty:
            let collapsed = autoCollapse && depth >= 2
            let cls = collapsed ? "j-item j-branch collapsed" : "j-item j-branch"
            let countLabel = items.count == 1 ? "1 item" : "\(items.count.formatted()) items"
            out += "<div class=\"\(cls)\"\(pathAttr) data-d=\"\(depth)\">"
            out += "<div class=\"j-row\">"
            out += "<button class=\"j-tog\" type=\"button\" aria-expanded=\"\(!collapsed)\" title=\"Toggle (⌥-click for subtree)\"></button>"
            out += keyHTML
            out += "<span class=\"j-punc\">[</span>"
            out += "<button class=\"j-sum\" type=\"button\">\(countLabel)</button>"
            out += "<span class=\"j-close-in\">]</span>"
            out += trailingComma ? "<span class=\"j-comma-in\">,</span>" : ""
            out += actions
            out += "</div>"
            out += "<div class=\"j-kids\">"
            for (idx, item) in items.enumerated() {
                appendTreeItem(
                    to: &out,
                    value: item,
                    key: nil,
                    arrayIndex: idx,
                    trailingComma: idx + 1 < items.count,
                    depth: depth + 1,
                    autoCollapse: autoCollapse
                )
            }
            out += "</div>"
            out += "<div class=\"j-close\"><span class=\"j-punc\">]</span>\(comma)</div>"
            out += "</div>"

        default:
            out += "<div class=\"j-item j-leaf\"\(pathAttr) data-d=\"\(depth)\">"
            out += "<div class=\"j-row\">"
            out += "<span class=\"j-pad\"></span>"
            out += keyHTML
            out += renderLeafHTML(value)
            out += comma
            out += actions
            out += "</div>"
            out += "</div>"
        }
    }

    private static func renderLeafHTML(_ value: Value) -> String {
        switch value {
        case .object:
            return "<span class=\"j-punc\">{}</span>"
        case .array:
            return "<span class=\"j-punc\">[]</span>"
        case .string(let s):
            if isClickableURL(s) {
                let escaped = escapeHTML(escapeJSONStringInner(s))
                return "<span class=\"j-str\">\"<a class=\"j-url\" href=\"\(escapeAttr(s))\">\(escaped)</a>\"</span>"
            }
            return "<span class=\"j-str\">\(escapeHTML(quoteJSONString(s)))</span>"
        case .number(let raw):
            return "<span class=\"j-num\">\(escapeHTML(raw))</span>"
        case .bool(let b):
            return "<span class=\"j-bool\">\(b ? "true" : "false")</span>"
        case .null:
            return "<span class=\"j-null\">null</span>"
        }
    }

    /// Each line carries its number (`data-n`): a CSS counter made WebKit's layout quadratic
    /// (20,000 lines took 5 s to show, 40,000 over a minute).
    private static func renderPrettyLinesHTML(_ value: Value) -> String {
        var lines: [String] = []
        appendPrettyLines(to: &lines, value: value, prefix: "", indent: 0, trailingComma: false)
        return lines.enumerated().map { "<span data-n=\"\($0 + 1)\">\($1)</span>" }.joined()
    }

    private static func appendPrettyLines(
        to lines: inout [String],
        value: Value,
        prefix: String,
        indent: Int,
        trailingComma: Bool
    ) {
        let pad = String(repeating: "  ", count: indent)
        let comma = trailingComma ? "<span class=\"j-punc\">,</span>" : ""

        switch value {
        case .object(let pairs) where !pairs.isEmpty:
            lines.append("\(pad)\(prefix)<span class=\"j-punc\">{</span>")
            for (idx, pair) in pairs.enumerated() {
                let keyPrefix = "<span class=\"j-key\">\(escapeHTML(quoteJSONString(pair.key)))</span><span class=\"j-punc\">: </span>"
                appendPrettyLines(
                    to: &lines,
                    value: pair.value,
                    prefix: keyPrefix,
                    indent: indent + 1,
                    trailingComma: idx + 1 < pairs.count
                )
            }
            lines.append("\(pad)<span class=\"j-punc\">}</span>\(comma)")

        case .array(let items) where !items.isEmpty:
            lines.append("\(pad)\(prefix)<span class=\"j-punc\">[</span>")
            for (idx, item) in items.enumerated() {
                appendPrettyLines(
                    to: &lines,
                    value: item,
                    prefix: "",
                    indent: indent + 1,
                    trailingComma: idx + 1 < items.count
                )
            }
            lines.append("\(pad)<span class=\"j-punc\">]</span>\(comma)")

        default:
            lines.append("\(pad)\(prefix)\(renderLeafHTML(value))\(comma)")
        }
    }

    private static func renderRawLinesHTML(_ text: String, highlightLine: Int?) -> String {
        let lines = text.isEmpty ? [""] : text.components(separatedBy: "\n")
        return lines.enumerated().map { idx, line in
            let cls = (highlightLine == idx + 1) ? " class=\"err-line\"" : ""
            return "<span\(cls) data-n=\"\(idx + 1)\">\(escapeHTML(line))</span>"
        }.joined()
    }

    private static func isClickableURL(_ s: String) -> Bool {
        let lower = s.lowercased()
        guard (lower.hasPrefix("https://") || lower.hasPrefix("http://")),
              s.count > 10,
              !s.contains(where: { $0.isWhitespace }) else {
            return false
        }
        return URL(string: s)?.host != nil
    }

    private static func formatBytes(_ bytes: Int) -> String {
        if bytes < 1024 { return "\(bytes) B" }
        let kb = Double(bytes) / 1024.0
        if kb < 1024.0 { return String(format: "%.1f KB", kb) }
        return String(format: "%.1f MB", kb / 1024.0)
    }

    private static func randomNonce() -> String {
        var bytes = [UInt8](repeating: 0, count: 16)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        return Data(bytes).base64EncodedString()
    }

    // MARK: - Page Template

    private static func buildPage(_ doc: RenderedDocument, url: URL, accentHex: String) -> String {
        let nonce = randomNonce()
        let rawJSON = doc.rawText.scriptStringLiteral
        // Without a Pretty view its text is the raw text: one copy, not two.
        let prettyJSON = doc.hasPretty ? doc.prettyText.scriptStringLiteral : "rawSource"
        let csp = "default-src 'none'; style-src 'unsafe-inline'; script-src 'nonce-\(nonce)'"
        let hasBanner = doc.errorBannerText != nil
        let bannerIsError = !doc.valid && !doc.simplifiedLarge

        return """
        <!doctype html>
        <html lang="en" data-mode="\(doc.defaultMode)" data-valid="\(doc.valid ? "true" : "false")" data-large="\(doc.simplifiedLarge ? "true" : "false")">
        <head>
        <meta charset="utf-8">
        <meta name="viewport" content="width=device-width, initial-scale=1">
        <meta http-equiv="Content-Security-Policy" content="\(csp)">
        <meta name="color-scheme" content="light dark">
        <title>\(escapeHTML(doc.title))</title>
        <style>
        \(pageCSS(accentHex: accentHex))
        </style>
        </head>
        <body>
        <header class="bar">
          <div class="bar-left">
            <span class="file-badge" title="\(escapeAttr(url.isFileURL ? url.path : url.absoluteString))">
              <svg width="14" height="14" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"><path d="M8 3H7a2 2 0 0 0-2 2v5a2 2 0 0 1-2 2 2 2 0 0 1 2 2v5c0 1.1.9 2 2 2h1"/><path d="M16 21h1a2 2 0 0 0 2-2v-5c0-1.1.9-2 2-2a2 2 0 0 1-2-2V5a2 2 0 0 0-2-2h-1"/></svg>
              <span id="fileName">\(escapeHTML(doc.filename))</span>
            </span>
            <span class="meta" id="metaText">\(escapeHTML(doc.metaText))</span>
          </div>
          <div class="bar-right">
            <div class="filter-box" id="filterBox">
              <svg width="13" height="13" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"><circle cx="11" cy="11" r="8"/><path d="m21 21-4.3-4.3"/></svg>
              <input id="filterInput" type="text" placeholder="Filter keys or values…" autocomplete="off" spellcheck="false">
              <span class="filter-count" id="filterCount"></span>
            </div>
            <button class="pill" id="expandBtn" title="Expand or collapse all">
              <span id="expandLabel">Collapse</span>
            </button>
            <div class="seg" role="tablist" aria-label="View mode">
              <button id="modeTree" role="tab" aria-selected="\(doc.defaultMode == "tree")"\(doc.hasTree ? "" : " disabled")>Tree</button>
              <button id="modePretty" role="tab" aria-selected="\(doc.defaultMode == "pretty")"\(doc.hasPretty ? "" : " disabled")>Pretty</button>
              <button id="modeRaw" role="tab" aria-selected="\(doc.defaultMode == "raw")">Raw</button>
            </div>
            <button class="pill" id="copyBtn" title="Copy JSON">
              <svg width="13" height="13" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"><rect x="9" y="9" width="13" height="13" rx="2"/><path d="M5 15H4a2 2 0 0 1-2-2V4a2 2 0 0 1 2-2h9a2 2 0 0 1 2 2v1"/></svg>
              <span>Copy</span>
            </button>
          </div>
        </header>

        <main class="j-main" id="jMain" tabindex="-1">
          <div class="banner\(bannerIsError ? " error" : "")" id="banner"\(hasBanner ? "" : " hidden")>\(escapeHTML(doc.errorBannerText ?? ""))</div>
          <div class="j-tree-wrap" id="treeView">
            <div class="j-tree" id="treeRoot">\(doc.treeHTML)</div>
          </div>
          <div class="j-code-wrap" id="prettyView">
            <pre class="j-lines" id="prettyPre">\(doc.prettyLinesHTML)</pre>
          </div>
          <div class="j-code-wrap" id="rawView">
            <pre class="j-lines" id="rawPre">\(doc.rawLinesHTML)</pre>
          </div>
        </main>

        <script nonce="\(nonce)">
        (() => {
          let rawSource = \(rawJSON);
          let prettySource = \(prettyJSON);
          let parsedCache = null;
          let parsedAttempted = false;

          const root = document.documentElement;
          const mainEl = document.getElementById('jMain');
          const fileName = document.getElementById('fileName');
          const metaText = document.getElementById('metaText');
          const banner = document.getElementById('banner');
          const treeRoot = document.getElementById('treeRoot');
          const prettyPre = document.getElementById('prettyPre');
          const rawPre = document.getElementById('rawPre');
          const modeTree = document.getElementById('modeTree');
          const modePretty = document.getElementById('modePretty');
          const modeRaw = document.getElementById('modeRaw');
          const expandBtn = document.getElementById('expandBtn');
          const expandLabel = document.getElementById('expandLabel');
          const filterInput = document.getElementById('filterInput');
          const filterCount = document.getElementById('filterCount');
          const copyBtn = document.getElementById('copyBtn');

          function setMode(mode) {
            if (mode === 'tree' && modeTree.disabled) mode = modePretty.disabled ? 'raw' : 'pretty';
            if (mode === 'pretty' && modePretty.disabled) mode = 'raw';
            root.dataset.mode = mode;
            modeTree.setAttribute('aria-selected', mode === 'tree');
            modePretty.setAttribute('aria-selected', mode === 'pretty');
            modeRaw.setAttribute('aria-selected', mode === 'raw');
          }
          modeTree.addEventListener('click', (e) => { setMode('tree'); if (e.detail) mainEl.focus({ preventScroll: true }); });
          modePretty.addEventListener('click', (e) => { setMode('pretty'); if (e.detail) mainEl.focus({ preventScroll: true }); });
          modeRaw.addEventListener('click', (e) => { setMode('raw'); if (e.detail) mainEl.focus({ preventScroll: true }); });

          function setBranchCollapsed(branch, collapsed) {
            branch.classList.toggle('collapsed', collapsed);
            const tog = branch.querySelector(':scope > .j-row > .j-tog');
            if (tog) tog.setAttribute('aria-expanded', String(!collapsed));
          }

          function updateExpandLabel() {
            const branches = treeRoot.querySelectorAll('.j-branch');
            if (!branches.length) { expandBtn.hidden = true; return; }
            expandBtn.hidden = false;
            const anyCollapsed = !!treeRoot.querySelector('.j-branch.collapsed');
            expandLabel.textContent = anyCollapsed ? 'Expand All' : 'Collapse';
          }

          expandBtn.addEventListener('click', (e) => {
            const branches = Array.from(treeRoot.querySelectorAll('.j-branch'));
            const anyCollapsed = branches.some((b) => b.classList.contains('collapsed'));
            if (anyCollapsed) {
              for (const b of branches) setBranchCollapsed(b, false);
            } else {
              for (const b of branches) {
                const depth = Number(b.dataset.d || '0');
                setBranchCollapsed(b, depth >= 1);
              }
            }
            updateExpandLabel();
            if (e.detail) mainEl.focus({ preventScroll: true });
          });

          function getPathSegments(item) {
            const segs = [];
            let cur = item;
            while (cur && cur.classList && cur.classList.contains('j-item')) {
              if (cur.dataset.k !== undefined) segs.push({ type: 'k', v: cur.dataset.k });
              else if (cur.dataset.i !== undefined) segs.push({ type: 'i', v: Number(cur.dataset.i) });
              cur = cur.parentElement?.closest('.j-item');
            }
            return segs.reverse();
          }

          function formatJSONPath(segs) {
            let p = '$';
            for (const s of segs) {
              if (s.type === 'i') p += '[' + s.v + ']';
              else if (/^[A-Za-z_$][A-Za-z0-9_$]*$/.test(s.v)) p += '.' + s.v;
              else p += '[' + JSON.stringify(s.v) + ']';
            }
            return p;
          }

          function getParsed() {
            if (!parsedAttempted) {
              parsedAttempted = true;
              try { parsedCache = JSON.parse(rawSource); } catch { parsedCache = null; }
            }
            return parsedCache;
          }

          function valueForItem(item) {
            const segs = getPathSegments(item);
            if (!item.classList.contains('j-branch')) {
              // Prefer exact displayed primitive text so 64-bit numbers keep full precision.
              const strEl = item.querySelector(':scope > .j-row > .j-str');
              if (strEl) {
                try { return JSON.parse(strEl.textContent || '""'); } catch { return strEl.textContent || ''; }
              }
              const primEl = item.querySelector(':scope > .j-row > .j-num, :scope > .j-row > .j-bool, :scope > .j-row > .j-null, :scope > .j-row > .j-punc');
              if (primEl) return primEl.textContent || '';
            }
            let cur = getParsed();
            for (const s of segs) {
              if (cur == null) return '';
              cur = cur[s.v];
            }
            if (typeof cur === 'string') return cur;
            return JSON.stringify(cur, null, 2);
          }

          async function copyText(text, btn) {
            try {
              await navigator.clipboard.writeText(text);
            } catch {
              const ta = document.createElement('textarea');
              ta.value = text;
              ta.style.position = 'fixed';
              ta.style.opacity = '0';
              document.body.appendChild(ta);
              ta.select();
              document.execCommand('copy');
              ta.remove();
            }
            const label = btn.querySelector('span') || btn;
            const prev = label.textContent;
            label.textContent = 'Copied';
            btn.classList.add('copied');
            clearTimeout(btn._t);
            btn._t = setTimeout(() => { label.textContent = prev; btn.classList.remove('copied'); }, 1200);
          }

          copyBtn.addEventListener('click', () => {
            const text = root.dataset.mode === 'raw' ? rawSource : prettySource;
            copyText(text, copyBtn);
          });

          treeRoot.addEventListener('click', (e) => {
            const act = e.target.closest('.j-act');
            if (act) {
              const item = act.closest('.j-item');
              if (!item) return;
              if (act.dataset.act === 'path') {
                copyText(formatJSONPath(getPathSegments(item)), act);
              } else {
                copyText(valueForItem(item), act);
              }
              return;
            }
            const tog = e.target.closest('.j-tog, .j-sum');
            if (!tog) return;
            const branch = tog.closest('.j-branch');
            if (!branch) return;
            const nextCollapsed = !branch.classList.contains('collapsed');
            setBranchCollapsed(branch, nextCollapsed);
            if (e.altKey) {
              for (const sub of branch.querySelectorAll('.j-branch')) {
                setBranchCollapsed(sub, nextCollapsed);
              }
            }
            updateExpandLabel();
          });

          // Live Tree filter
          let savedCollapsed = null;
          let filterTimer = null;

          function applyFilter() {
            const q = filterInput.value.trim().toLowerCase();
            const items = Array.from(treeRoot.querySelectorAll('.j-item'));
            if (!q) {
              filterCount.textContent = '';
              for (const it of items) {
                it.classList.remove('j-hide', 'j-match');
              }
              if (savedCollapsed) {
                for (const b of treeRoot.querySelectorAll('.j-branch')) {
                  setBranchCollapsed(b, savedCollapsed.has(b));
                }
                savedCollapsed = null;
              }
              updateExpandLabel();
              return;
            }

            if (!savedCollapsed) {
              savedCollapsed = new WeakSet();
              for (const b of treeRoot.querySelectorAll('.j-branch.collapsed')) {
                savedCollapsed.add(b);
              }
            }

            let matches = 0;
            const keep = new Set();
            for (const it of items) {
              it.classList.remove('j-match');
              const row = it.querySelector(':scope > .j-row');
              if (!row) continue;
              const keyText = (row.querySelector('.j-key')?.textContent || '').toLowerCase();
              const valEl = row.querySelector('.j-str, .j-num, .j-bool, .j-null');
              const valText = (valEl?.textContent || '').toLowerCase();
              if (keyText.includes(q) || valText.includes(q)) {
                matches += 1;
                it.classList.add('j-match');
                keep.add(it);
                let p = it.parentElement?.closest('.j-item');
                while (p) {
                  keep.add(p);
                  if (p.classList.contains('j-branch')) setBranchCollapsed(p, false);
                  p = p.parentElement?.closest('.j-item');
                }
                // If a branch's key matched, keep its subtree visible too.
                if (it.classList.contains('j-branch') && keyText.includes(q)) {
                  for (const child of it.querySelectorAll('.j-item')) keep.add(child);
                }
              }
            }
            for (const it of items) {
              it.classList.toggle('j-hide', !keep.has(it));
            }
            filterCount.textContent = matches === 0 ? '0' : String(matches);
            updateExpandLabel();
          }

          filterInput.addEventListener('input', () => {
            clearTimeout(filterTimer);
            filterTimer = setTimeout(applyFilter, 60);
          });
          filterInput.addEventListener('keydown', (e) => {
            if (e.key === 'Escape') {
              filterInput.value = '';
              applyFilter();
              mainEl.focus({ preventScroll: true });
            }
          });
          document.addEventListener('keydown', (e) => {
            if (e.key === '/' && root.dataset.mode === 'tree' && document.activeElement !== filterInput
                && !e.metaKey && !e.ctrlKey && !e.altKey) {
              e.preventDefault();
              filterInput.focus();
              filterInput.select();
            }
          });

          updateExpandLabel();
          mainEl.focus({ preventScroll: true });

          window.__tuffJSONUpdate = (payload) => {
            if (!payload) return;
            parsedCache = null;
            parsedAttempted = false;
            savedCollapsed = null;
            if (typeof payload.title === 'string') document.title = payload.title;
            if (typeof payload.filename === 'string') fileName.textContent = payload.filename;
            if (typeof payload.metaText === 'string') metaText.textContent = payload.metaText;
            if (typeof payload.rawText === 'string') rawSource = payload.rawText;
            if (typeof payload.prettyText === 'string') prettySource = payload.prettyText;
            if (typeof payload.treeHTML === 'string') treeRoot.innerHTML = payload.treeHTML;
            if (typeof payload.prettyLinesHTML === 'string') prettyPre.innerHTML = payload.prettyLinesHTML;
            if (typeof payload.rawLinesHTML === 'string') rawPre.innerHTML = payload.rawLinesHTML;

            const hasTree = !!payload.hasTree;
            const hasPretty = !!payload.hasPretty;
            const valid = !!payload.valid;
            const isLarge = !!payload.simplifiedLarge;
            modeTree.disabled = !hasTree;
            modePretty.disabled = !hasPretty;
            root.dataset.valid = valid ? 'true' : 'false';
            root.dataset.large = isLarge ? 'true' : 'false';

            const msg = payload.errorBannerText || '';
            banner.textContent = msg;
            banner.hidden = !msg;
            banner.classList.toggle('error', !valid && !isLarge);

            if (root.dataset.mode === 'tree' && !hasTree) setMode(payload.defaultMode || 'raw');
            else if (root.dataset.mode === 'pretty' && !hasPretty) setMode(payload.defaultMode || 'raw');
            else if (!valid) setMode('raw');

            if (filterInput.value.trim()) applyFilter();
            else updateExpandLabel();
          };
        })();
        </script>
        </body>
        </html>
        """
    }

    private static func pageCSS(accentHex: String) -> String {
        """
        :root {
          color-scheme: light dark;
          --accent: \(accentHex);
          --bg: #fbfaf8;
          --fg: #1d1d1f;
          --dim: rgba(29, 29, 31, .58);
          --faint: rgba(29, 29, 31, .36);
          --line: rgba(0, 0, 0, .09);
          --guide: rgba(0, 0, 0, .08);
          --plate: rgba(0, 0, 0, .035);
          --hover: rgba(0, 0, 0, .055);
          --link: #0b63ce;
          --ok: #1a7f37;
          --err-bg: rgba(207, 34, 46, .09);
          --err-fg: #cf222e;
          --err-line: rgba(207, 34, 46, .14);
          --j-key: #0550ae;
          --j-str: #0a7b34;
          --j-num: #9a4700;
          --j-bool: #8250df;
          --j-null: #6c7986;
          --sans: -apple-system, BlinkMacSystemFont, "SF Pro Text", system-ui, sans-serif;
          --mono: ui-monospace, "SF Mono", SFMono-Regular, Menlo, monospace;
        }
        @media (prefers-color-scheme: dark) {
          :root {
            --bg: #1b1b1e;
            --fg: #ececef;
            --dim: rgba(236, 236, 239, .58);
            --faint: rgba(236, 236, 239, .34);
            --line: rgba(255, 255, 255, .1);
            --guide: rgba(255, 255, 255, .085);
            --plate: rgba(255, 255, 255, .045);
            --hover: rgba(255, 255, 255, .075);
            --link: #6cb0ff;
            --ok: #3fb950;
            --err-bg: rgba(248, 81, 73, .13);
            --err-fg: #ff7b72;
            --err-line: rgba(248, 81, 73, .18);
            --j-key: #79c0ff;
            --j-str: #a5d6a7;
            --j-num: #f2cc60;
            --j-bool: #d2a8ff;
            --j-null: #8b949e;
          }
        }
        * { box-sizing: border-box; }
        html, body { height: 100%; overflow: hidden; overscroll-behavior-y: none; }
        html { background: var(--bg); color: var(--fg); }
        body {
          margin: 0; display: flex; flex-direction: column;
          font: 13px/1.5 var(--sans); -webkit-font-smoothing: antialiased;
        }
        button, input { font: inherit; color: inherit; border: 0; background: none; }
        button { cursor: pointer; }

        /* Fixed top bar */
        .bar {
          flex: none; position: relative; z-index: 20; height: 46px; padding: 0 16px;
          display: flex; align-items: center; justify-content: space-between; gap: 12px;
          background: var(--bg); border-bottom: .5px solid var(--line); font-size: 12.5px;
        }
        .bar-left, .bar-right { display: flex; align-items: center; gap: 8px; min-width: 0; }
        .file-badge {
          display: inline-flex; align-items: center; gap: 6px; font-weight: 600; color: var(--fg);
          min-width: 0; white-space: nowrap; overflow: hidden; text-overflow: ellipsis;
        }
        .file-badge svg { flex: none; color: var(--dim); }
        .meta { color: var(--faint); font-size: 12px; white-space: nowrap; overflow: hidden; text-overflow: ellipsis; }

        .filter-box {
          display: inline-flex; align-items: center; gap: 6px; height: 28px; padding: 0 9px;
          border-radius: 7px; background: var(--plate); border: .5px solid var(--line);
          width: 200px; transition: border-color .12s, background .12s;
        }
        .filter-box:focus-within {
          border-color: color-mix(in srgb, var(--accent) 65%, var(--line));
          background: var(--bg);
        }
        .filter-box svg { flex: none; color: var(--faint); }
        .filter-box input {
          flex: 1; min-width: 0; outline: none; font-size: 12px; color: var(--fg);
        }
        .filter-box input::placeholder { color: var(--faint); }
        .filter-count { font-size: 11px; color: var(--dim); font-variant-numeric: tabular-nums; flex: none; }
        html:not([data-mode="tree"]) .filter-box,
        html:not([data-mode="tree"]) #expandBtn { display: none; }

        .seg {
          display: inline-flex; padding: 2px; border-radius: 8px; background: var(--plate);
          border: .5px solid var(--line); gap: 2px;
        }
        .seg button {
          height: 24px; padding: 0 10px; border-radius: 6px; font-size: 12px; font-weight: 550;
          color: var(--dim); transition: background .12s, color .12s;
        }
        .seg button[aria-selected="true"] { background: var(--bg); color: var(--fg); box-shadow: 0 1px 2px rgba(0,0,0,.08); }
        .seg button:hover:not([aria-selected="true"]):not(:disabled) { color: var(--fg); }
        .seg button:disabled { opacity: .35; cursor: default; }

        .pill {
          height: 28px; padding: 0 10px; border-radius: 7px; display: inline-flex; align-items: center; gap: 5px;
          font-size: 12px; font-weight: 550; color: var(--dim); background: var(--plate); border: .5px solid var(--line);
          transition: background .12s, color .12s; white-space: nowrap;
        }
        .pill:hover { background: var(--hover); color: var(--fg); }
        .pill[hidden] { display: none; }
        .pill.copied { color: var(--ok); }

        /* Scrollable content pane */
        .j-main {
          flex: 1; min-height: 0; overflow: auto; overscroll-behavior-y: contain;
        }
        .j-main:focus { outline: none; }

        .banner {
          margin: 14px 24px 0; padding: 10px 14px; border-radius: 9px; font-size: 12.5px; font-weight: 500;
          color: var(--dim); background: var(--plate); border: .5px solid var(--line);
        }
        .banner.error {
          color: var(--err-fg); background: var(--err-bg);
          border-color: color-mix(in srgb, var(--err-fg) 30%, transparent);
        }
        .banner[hidden] { display: none; }

        html:not([data-mode="tree"]) #treeView { display: none; }
        html:not([data-mode="pretty"]) #prettyView { display: none; }
        html:not([data-mode="raw"]) #rawView { display: none; }

        /* Tree view */
        .j-tree-wrap { padding: 18px 24px 72px; font: 13px/1.62 var(--mono); }
        .j-tree { max-width: 1180px; margin: 0 auto; }
        .j-item.j-hide { display: none; }
        .j-item.j-match > .j-row {
          background: color-mix(in srgb, var(--accent) 16%, transparent);
        }
        .j-row {
          display: flex; align-items: baseline; flex-wrap: nowrap; padding: 1px 6px 1px 2px;
          border-radius: 5px; position: relative;
        }
        .j-row:hover { background: var(--hover); }
        .j-tog {
          flex: none; width: 16px; height: 16px; margin-right: 3px; position: relative; top: 1px;
          display: inline-flex; align-items: center; justify-content: center; color: var(--faint);
          border-radius: 4px; transition: color .1s;
        }
        .j-tog:hover { color: var(--fg); }
        .j-tog::before {
          content: ""; width: 0; height: 0;
          border-left: 4px solid transparent; border-right: 4px solid transparent;
          border-top: 5px solid currentColor;
          transition: transform .12s ease;
        }
        .j-branch.collapsed > .j-row > .j-tog::before { transform: rotate(-90deg); }
        .j-pad { flex: none; display: inline-block; width: 19px; }

        .j-kids {
          margin-left: 9px; padding-left: 14px; border-left: 1px solid var(--guide);
        }
        .j-close { padding: 0 6px 0 21px; }
        .j-sum, .j-close-in, .j-comma-in { display: none; }
        .j-branch.collapsed > .j-kids,
        .j-branch.collapsed > .j-close { display: none; }
        .j-branch.collapsed > .j-row > .j-sum {
          display: inline-block; margin: 0 5px; padding: 0 6px; border-radius: 4px;
          font: 500 11px/1.55 var(--sans); color: var(--dim); background: var(--plate);
          border: .5px solid var(--line);
        }
        .j-branch.collapsed > .j-row > .j-sum:hover { background: var(--hover); color: var(--fg); }
        .j-branch.collapsed > .j-row > .j-close-in,
        .j-branch.collapsed > .j-row > .j-comma-in { display: inline; color: var(--dim); }

        .j-key { color: var(--j-key); white-space: pre; flex-shrink: 0; }
        .j-idx { color: var(--faint); font-size: 11.5px; user-select: none; flex-shrink: 0; }
        .j-str { color: var(--j-str); white-space: pre-wrap; word-break: break-word; min-width: 0; }
        .j-num { color: var(--j-num); }
        .j-bool { color: var(--j-bool); font-weight: 550; }
        .j-null { color: var(--j-null); font-style: italic; }
        .j-punc, .j-comma { color: var(--dim); white-space: pre; flex-shrink: 0; }
        .j-url { color: var(--link); text-decoration: none; }
        .j-url:hover { text-decoration: underline; text-underline-offset: .16em; }

        .j-acts {
          margin-left: auto; padding-left: 12px; display: inline-flex; gap: 4px; flex: none;
          opacity: 0; transition: opacity .1s;
        }
        .j-row:hover > .j-acts, .j-acts:focus-within { opacity: 1; }
        .j-act {
          font: 550 10.5px/1 var(--sans); padding: 3px 6px; border-radius: 4px;
          color: var(--dim); background: var(--plate); border: .5px solid var(--line);
        }
        .j-act:hover { background: var(--bg); color: var(--fg); }
        .j-act.copied { color: var(--ok); }

        /* Pretty & Raw views */
        .j-code-wrap { max-width: 1180px; margin: 0 auto; padding: 14px 0 64px; }
        .j-lines {
          margin: 0; font: 12.5px/1.5 var(--mono);
          white-space: normal; tab-size: 2;
        }
        .j-lines > span {
          display: block; padding: 0 24px 0 68px; position: relative; min-height: 1.5em;
          white-space: pre-wrap; word-break: break-word;
        }
        .j-lines > span::before {
          content: attr(data-n); position: absolute; left: 0; width: 50px;
          text-align: right; color: var(--faint); user-select: none; font-variant-numeric: tabular-nums;
        }
        .j-lines > span.err-line {
          background: var(--err-line);
        }
        .j-lines > span.err-line::before {
          color: var(--err-fg); font-weight: 600;
        }
        .raw-plain { padding: 0 24px; white-space: pre-wrap; word-break: break-word; }

        @media (max-width: 820px) {
          .meta { display: none; }
          .filter-box { width: 150px; }
        }
        @media print {
          :root { --bg: #fff; --fg: #000; --dim: #444; --faint: #666; --line: #ddd; --guide: #e5e5e5; --link: #000; }
          html, body, .j-main { height: auto !important; overflow: visible !important; display: block !important; }
          .bar, .j-acts { display: none !important; }
          .j-tree-wrap, .j-code-wrap { max-width: none; padding: 0; }
        }
        """
    }

    // MARK: - Escaping

    static func quoteJSONString(_ s: String) -> String {
        "\"\(escapeJSONStringInner(s))\""
    }

    private static func escapeJSONStringInner(_ s: String) -> String {
        var out = ""
        out.reserveCapacity(s.count)
        for scalar in s.unicodeScalars {
            switch scalar.value {
            case 0x22: out += "\\\""
            case 0x5C: out += "\\\\"
            case 0x08: out += "\\b"
            case 0x0C: out += "\\f"
            case 0x0A: out += "\\n"
            case 0x0D: out += "\\r"
            case 0x09: out += "\\t"
            case 0x00..<0x20:
                out += String(format: "\\u%04x", scalar.value)
            default:
                out.unicodeScalars.append(scalar)
            }
        }
        return out
    }

    private static func escapeHTML(_ s: String) -> String {
        var out = ""
        out.reserveCapacity(s.count)
        for ch in s {
            switch ch {
            case "&": out += "&amp;"
            case "<": out += "&lt;"
            case ">": out += "&gt;"
            case "\"": out += "&quot;"
            default: out.append(ch)
            }
        }
        return out
    }

    private static func escapeAttr(_ s: String) -> String {
        escapeHTML(s).replacingOccurrences(of: "'", with: "&#39;")
    }
}
