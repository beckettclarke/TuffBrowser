import SwiftUI

/// The parts of a short Markdown answer, one per block. Covers what language models write: headings,
/// lists, quotes, code and tables. Whole Markdown files are `MarkdownRenderer`'s job, which makes a page.
enum MarkdownBlock: Equatable {
    case paragraph(String)
    case heading(level: Int, text: String)
    /// `marker` is nil for a bullet, and the number as written ("2.") in a numbered list.
    case item(level: Int, marker: String?, text: String)
    case quote(String)
    case code(String)
    case table([[String]])
    case rule

    static func parse(_ markdown: String) -> [MarkdownBlock] {
        let lines = markdown.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
        var blocks: [MarkdownBlock] = []
        /// How far each open list level is indented, outermost first.
        var indents: [Int] = []
        /// Whether the next line can carry on the last block (no blank line in between).
        var open = false
        var index = 0

        while index < lines.count {
            let raw = lines[index].replacingOccurrences(of: "\t", with: "    ")
            let line = raw.trimmed
            let indent = raw.prefix { $0 == " " }.count
            index += 1

            guard !line.isEmpty else { open = false; continue }

            if line.hasPrefix("```") || line.hasPrefix("~~~") {
                let fence = String(line.prefix(3))
                var code: [String] = []
                while index < lines.count, !lines[index].trimmed.hasPrefix(fence) {
                    code.append(lines[index])
                    index += 1
                }
                index += 1
                blocks.append(.code(code.joined(separator: "\n")))
                open = false
                continue
            }
            if isRule(line) {
                blocks.append(.rule)
                (indents, open) = ([], false)
                continue
            }
            if let heading = heading(line) {
                blocks.append(heading)
                (indents, open) = ([], false)
                continue
            }
            if let (marker, text) = listItem(line) {
                while let last = indents.last, indent < last { indents.removeLast() }
                if indents.last.map({ indent > $0 }) ?? true { indents.append(indent) }
                blocks.append(.item(level: indents.count - 1, marker: marker, text: text))
                open = true
                continue
            }
            if line.hasPrefix(">") {
                let text = String(line.dropFirst()).trimmed
                if open, case .quote(let start) = blocks.last {
                    blocks[blocks.count - 1] = .quote(start + "\n" + text)
                } else {
                    blocks.append(.quote(text))
                }
                open = true
                continue
            }
            if line.contains("|"), index < lines.count, isTableDivider(lines[index].trimmed) {
                var rows = [cells(line)]
                index += 1
                while index < lines.count, lines[index].contains("|") {
                    rows.append(cells(lines[index].trimmed))
                    index += 1
                }
                blocks.append(.table(rows))
                (indents, open) = ([], false)
                continue
            }

            if open, case .paragraph(let start) = blocks.last {
                blocks[blocks.count - 1] = .paragraph(start + "\n" + line)
            } else if open, indent > 0, case .item(let level, let marker, let start) = blocks.last {
                blocks[blocks.count - 1] = .item(level: level, marker: marker, text: start + " " + line)
            } else {
                blocks.append(.paragraph(line))
                if indent == 0 { indents = [] }
            }
            open = true
        }
        return blocks
    }

    private static func isRule(_ line: String) -> Bool {
        let marks = line.filter { $0 != " " }
        guard marks.count >= 3, let first = marks.first, "-*_".contains(first) else { return false }
        return marks.allSatisfy { $0 == first }
    }

    private static func heading(_ line: String) -> MarkdownBlock? {
        let level = line.prefix { $0 == "#" }.count
        let rest = line.dropFirst(level)
        guard (1...6).contains(level), rest.first == " " else { return nil }
        return .heading(level: level, text: String(rest).trimmed)
    }

    private static func listItem(_ line: String) -> (marker: String?, text: String)? {
        guard let space = line.firstIndex(of: " ") else { return nil }
        let marker = line[..<space]
        let text = String(line[space...]).trimmed
        if ["-", "*", "+", "•"].contains(marker) { return (nil, text) }
        guard let end = marker.last, end == "." || end == ")", (2...4).contains(marker.count),
              marker.dropLast().allSatisfy({ $0.isASCII && $0.isNumber }) else { return nil }
        return (String(marker), text)
    }

    private static func isTableDivider(_ line: String) -> Bool {
        line.contains("|") && line.contains("-") && line.allSatisfy { "|-: ".contains($0) }
    }

    private static func cells(_ line: String) -> [String] {
        var line = Substring(line)
        if line.hasPrefix("|") { line = line.dropFirst() }
        if line.hasSuffix("|") { line = line.dropLast() }
        return line.split(separator: "|", omittingEmptySubsequences: false).map { String($0).trimmed }
    }

    /// Bold, italic, code and links inside a block.
    static func inline(_ text: String) -> AttributedString {
        (try? AttributedString(markdown: text, options: .init(
            interpretedSyntax: .inlineOnlyPreservingWhitespace,
            failurePolicy: .returnPartiallyParsedIfPossible
        ))) ?? AttributedString(text)
    }
}

/// Draws a short Markdown answer as native, selectable text.
struct MarkdownText: View {
    private let blocks: [MarkdownBlock]
    private let size: CGFloat

    init(_ markdown: String, size: CGFloat = 12.5) {
        blocks = MarkdownBlock.parse(markdown)
        self.size = size
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            ForEach(Array(blocks.enumerated()), id: \.offset) { _, block in
                view(for: block)
            }
        }
        .font(.system(size: size))
        .textSelection(.enabled)
    }

    @ViewBuilder
    private func view(for block: MarkdownBlock) -> some View {
        switch block {
        case .paragraph(let text):
            inline(text)
        case .heading(let level, let text):
            inline(text)
                .font(.system(size: size + (level == 1 ? 2.5 : level == 2 ? 1.5 : 0.5), weight: .semibold))
                .padding(.top, 2)
        case .item(let level, let marker, let text):
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(marker ?? "•")
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .fixedSize()
                    .frame(minWidth: marker == nil ? 8 : 16, alignment: .trailing)
                inline(text)
            }
            .padding(.leading, CGFloat(min(level, 4)) * 14)
        case .quote(let text):
            inline(text)
                .foregroundStyle(.secondary)
                .padding(.leading, 10)
                .overlay(alignment: .leading) {
                    Capsule().fill(.primary.opacity(0.2)).frame(width: 2.5)
                }
        case .code(let code):
            Text(code)
                .font(.system(size: size - 1, design: .monospaced))
                .fixedSize(horizontal: false, vertical: true)
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(.primary.opacity(0.07)))
        case .table(let rows):
            Grid(alignment: .topLeading, horizontalSpacing: 12, verticalSpacing: 5) {
                ForEach(Array(rows.enumerated()), id: \.offset) { row, cells in
                    GridRow {
                        ForEach(Array(cells.enumerated()), id: \.offset) { _, cell in
                            inline(cell).fontWeight(row == 0 ? .semibold : nil)
                        }
                    }
                    if row == 0 { Divider() }
                }
            }
            .font(.system(size: size - 1))
        case .rule:
            Divider()
        }
    }

    private func inline(_ text: String) -> some View {
        Text(MarkdownBlock.inline(text)).fixedSize(horizontal: false, vertical: true)
    }
}
