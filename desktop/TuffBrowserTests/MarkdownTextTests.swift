import SwiftUI
import XCTest
@testable import Tuff

/// The Markdown in Page Summary's answers.
final class MarkdownTextTests: XCTestCase {
    func testSummaryBullets() {
        let blocks = MarkdownBlock.parse("*   **Tone**: *Doomsday* is\n    watchable.\n*   **Plot**: Messy.")
        XCTAssertEqual(blocks, [
            .item(level: 0, marker: nil, text: "**Tone**: *Doomsday* is watchable."),
            .item(level: 0, marker: nil, text: "**Plot**: Messy."),
        ])
        XCTAssertEqual(String(MarkdownBlock.inline("**Tone**: *Doomsday*").characters), "Tone: Doomsday")
    }

    func testNestedAndNumberedLists() {
        XCTAssertEqual(MarkdownBlock.parse("1. One\n   - Inner\n     - Deeper\n2. Two\n\nEnd"), [
            .item(level: 0, marker: "1.", text: "One"),
            .item(level: 1, marker: nil, text: "Inner"),
            .item(level: 2, marker: nil, text: "Deeper"),
            .item(level: 0, marker: "2.", text: "Two"),
            .paragraph("End"),
        ])
    }

    func testOtherBlocks() {
        let text = "## Title\n**Bold** start\nnext line\n\n> Quoted\n> more\n\n---\n```swift\n# not a heading\n```\n| A | B |\n|---|:-:|\n| 1 | 2 |"
        XCTAssertEqual(MarkdownBlock.parse(text), [
            .heading(level: 2, text: "Title"),
            .paragraph("**Bold** start\nnext line"),
            .quote("Quoted\nmore"),
            .rule,
            .code("# not a heading"),
            .table([["A", "B"], ["1", "2"]]),
        ])
    }

    func testPlainTextAndUnfinishedCodeSurvive() {
        XCTAssertEqual(MarkdownBlock.parse("In 2024. #1 of 5 * 3"), [.paragraph("In 2024. #1 of 5 * 3")])
        XCTAssertEqual(MarkdownBlock.parse("```\nlet a = 1"), [.code("let a = 1")])
        XCTAssertEqual(MarkdownBlock.parse(""), [])
    }
}
