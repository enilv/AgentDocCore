import XCTest
@testable import AgentDocCore

/// A page checkpoint's `hasText` verdict decides the text-page
/// count an import is judged by, so the scalar scan that replaced
/// trimming the whole page must admit exactly what the trimmed
/// form admitted.
final class EnginePageTextTests: XCTestCase {
    func testWhitespaceOnlyPageHasNoReadableText() {
        // Every scalar in the trim set (space, tab, no-break and
        // ideographic spaces, line/paragraph separators, newlines)
        // is not readable, however much of it a page holds.
        XCTAssertFalse(DocumentImportEngine.hasReadableText(""))
        XCTAssertFalse(DocumentImportEngine.hasReadableText(
            " \t\u{00A0}\u{3000}\u{2028}\u{2029}\r\n"))
        XCTAssertFalse(DocumentImportEngine.hasReadableText(
            String(repeating: " \n", count: 100_000)))
    }

    func testReadableScalarAfterPaddingCounts() {
        XCTAssertTrue(DocumentImportEngine.hasReadableText("  제목  "))
        // A combining mark is not in the trim set, so a page holding
        // only padding and one still counts, as the trimmed form did.
        XCTAssertTrue(DocumentImportEngine.hasReadableText(" \u{0301}"))
        XCTAssertTrue(DocumentImportEngine.hasReadableText(
            String(repeating: " ", count: 100_000) + "가"))
    }
}
