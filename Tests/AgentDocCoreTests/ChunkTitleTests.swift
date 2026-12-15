import XCTest
@testable import AgentDocCore

/// Chunk titles are snippet headings and FTS title-column text, so
/// they obey the document-title display rules: no blank padding, no
/// bidirectional controls, capped without a trailing space.
final class ChunkTitleTests: XCTestCase {
    private func plainTitle(_ text: String) throws -> String {
        let chunks = try PlainTextImportAdapter.chunks(Data(text.utf8))
        return try XCTUnwrap(chunks.first).title
    }

    func testPlainIndentedFirstLineTitlesChunk() throws {
        let indent = String(repeating: " ", count: 48)
        XCTAssertEqual(
            try plainTitle(indent + "실제 제목입니다\n본문이 이어집니다."),
            "실제 제목입니다"
        )
    }

    func testPlainBidirectionalControlsAreDropped() throws {
        XCTAssertEqual(
            try plainTitle("\u{202E}제목\u{202C}  본문\n다음 줄입니다."),
            "제목 본문"
        )
    }

    func testPlainControlsOnlyLineDoesNotTitleChunk() throws {
        XCTAssertEqual(
            try plainTitle("\u{202E}\n실제 제목\n본문이 이어집니다."),
            "실제 제목"
        )
    }

    func testPlainTitleCapDropsTrailingSpace() throws {
        let title = try plainTitle(String(repeating: "가", count: 41) + " 나다\n본문")
        XCTAssertEqual(title, String(repeating: "가", count: 41))
    }

    func testPDFChunkTitleDropsBidirectionalControls() {
        let chunks = DocumentImportService.chunks(
            onPage: "\u{202E}실제 제목입니다. 본문이 충분히 길게 이어지는 문장입니다.",
            pageNumber: 3,
            startingOrdinal: 0
        )
        XCTAssertEqual(chunks.first?.title, "실제 제목입니다")
    }

    func testPDFChunkTitleEllipsisDropsTrailingSpace() {
        let sentence = String(repeating: "가", count: 41) + " 나다라마바사"
        let chunks = DocumentImportService.chunks(
            onPage: sentence + ". 본문이 충분히 길게 이어지는 문장입니다.",
            pageNumber: 1,
            startingOrdinal: 0
        )
        XCTAssertEqual(chunks.first?.title, String(repeating: "가", count: 41) + "...")
    }

    func testLegacyChunkTitleMatchesPreNormalizationCheckpoint() throws {
        let indent = String(repeating: " ", count: 48)
        let chunks = try PlainTextImportAdapter.chunks(
            Data((indent + "실제 제목입니다\n본문이 이어집니다.").utf8)
        )
        let chunk = try XCTUnwrap(chunks.first)
        XCTAssertEqual(chunk.title, "실제 제목입니다")
        XCTAssertEqual(
            PlainTextImportAdapter.legacyChunkTitle(for: chunk),
            String(repeating: " ", count: 42)
        )
    }

    func testLegacyChunkTitleScansPastBlankLines() {
        func legacyTitle(_ body: String) -> String {
            PlainTextImportAdapter.legacyChunkTitle(for: ImportedDocumentChunkPayload(
                pageNumber: 0, ordinal: 0, title: "", body: body,
                normalizedText: "", sourceLineStart: 3, sourceLineEnd: 9
            ))
        }
        // Blank lines of spaces, tabs, and no-break spaces are skipped;
        // the first readable line contributes its raw 42-character prefix.
        XCTAssertEqual(legacyTitle("  \n\t\u{00A0}\n실제 제목\n본문"), "실제 제목")
        XCTAssertEqual(
            legacyTitle(String(repeating: "\n", count: 500) + String(repeating: "가", count: 50)),
            String(repeating: "가", count: 42)
        )
        // A CRLF body splits at the newline scalar, leaving the CR on
        // the line it ends, as the split-based form did (and a CR-only
        // line is not blank under `.whitespaces`, so it titles first).
        XCTAssertEqual(legacyTitle("제목\r\n본문"), "제목\r")
        XCTAssertEqual(legacyTitle("\r\n제목"), "\r")
        // No readable line falls back to the source line range.
        XCTAssertEqual(legacyTitle("  \n\t\n"), "줄 3–9")
        XCTAssertEqual(legacyTitle(""), "줄 3–9")
    }

    func testDecodeNormalizesCRAndCRLFLineEndings() throws {
        // CRLF and lone CR each become one line break, a CR before a
        // CRLF leaves a blank line, and a trailing CR leaves a final
        // empty line, as the two replacement passes did.
        XCTAssertEqual(
            try PlainTextImportAdapter.decode(Data("a\r\nb\rc\r\r\nd\r".utf8)),
            ["a", "b", "c", "", "d", ""]
        )
        XCTAssertEqual(
            try PlainTextImportAdapter.decode(Data("\r\n제목".utf8)),
            ["", "제목"]
        )
        XCTAssertEqual(
            try PlainTextImportAdapter.decode(Data("a\nb\n".utf8)),
            ["a", "b", ""]
        )
    }

    func testWhitespaceOnlyTextIsEmptyWithoutTrimming() {
        // Every scalar in the trim set (space, tab, no-break and
        // ideographic spaces, line/paragraph separators, newlines)
        // is empty; a combining mark after padding is not.
        XCTAssertThrowsError(
            try PlainTextImportAdapter.decode(Data(" \t\u{00A0}\u{3000}\u{2028}\u{2029}\n".utf8))
        ) { XCTAssertEqual($0 as? ImportFailure, .empty) }
        XCTAssertEqual(
            try? PlainTextImportAdapter.decode(Data(" \u{0301}".utf8)),
            [" \u{0301}"]
        )
    }
}
