import XCTest
@testable import AgentDocCore

/// An original-source request stays current only while the library
/// still resolves its document and chunk IDs to the same stored file
/// and passage. Identity resolution is first-occurrence-wins, the
/// rule `source(for:)` and search apply: a repeated ID whose first
/// copy already changed must retire the request even when a later
/// repeat still matches it.
final class OriginalSourceCurrencyTests: XCTestCase {
    private func makeDocument(
        id: UUID, sourceFormat: String, storedFilename: String
    ) -> UserDocument {
        UserDocument(
            id: id, title: "문서", categoryRaw: "기타", pageCount: 1,
            sourceFormat: sourceFormat, processingStateRaw: "준비 완료",
            storedFilename: storedFilename, hasSearchableText: true)
    }

    private func makeChunk(
        id: UUID, documentID: UUID, pageNumber: Int, body: String,
        sourceLineStart: Int? = nil, sourceLineEnd: Int? = nil
    ) -> DocumentChunk {
        DocumentChunk(
            id: id, documentID: documentID, documentTitle: "문서",
            pageNumber: pageNumber, ordinal: 0, title: "문단", body: body,
            normalizedText: body, sourceLineStart: sourceLineStart,
            sourceLineEnd: sourceLineEnd)
    }

    func testTextRequestFollowsFirstOccurrenceOfEachID() throws {
        let documentID = UUID()
        let chunkID = UUID()
        let document = makeDocument(
            id: documentID, sourceFormat: "TXT", storedFilename: "stored.txt")
        let chunk = makeChunk(
            id: chunkID, documentID: documentID, pageNumber: 0,
            body: "보증 기간은 2년입니다.", sourceLineStart: 1, sourceLineEnd: 1)
        let request = try XCTUnwrap(OriginalTextService.source(
            for: chunkID, chunks: [chunk], documents: [document]))

        XCTAssertTrue(OriginalTextService.isCurrent(
            request, documents: [document], chunks: [chunk]))
        // Repeats after the original are ignored, as in search.
        let laterDocument = makeDocument(
            id: documentID, sourceFormat: "TXT", storedFilename: "other.txt")
        let laterChunk = makeChunk(
            id: chunkID, documentID: documentID, pageNumber: 0,
            body: "바뀐 본문", sourceLineStart: 1, sourceLineEnd: 1)
        XCTAssertTrue(OriginalTextService.isCurrent(
            request, documents: [document, laterDocument],
            chunks: [chunk, laterChunk]))
        // A repeat in front is the document/chunk now: the request is
        // stale even though its own copies are still in the list.
        XCTAssertFalse(OriginalTextService.isCurrent(
            request, documents: [laterDocument, document], chunks: [chunk]))
        XCTAssertFalse(OriginalTextService.isCurrent(
            request, documents: [document], chunks: [laterChunk, chunk]))
    }

    func testTextRequestBodyComparisonIsByteExact() throws {
        let documentID = UUID()
        let chunkID = UUID()
        let document = makeDocument(
            id: documentID, sourceFormat: "TXT", storedFilename: "stored.txt")
        // Composed and decomposed forms are equal as Strings but are
        // different stored bytes, so the request must retire.
        let composed = "caf\u{00E9}"
        let decomposed = "cafe\u{0301}"
        XCTAssertEqual(composed, decomposed)
        XCTAssertFalse(Array(composed.utf8) == Array(decomposed.utf8))
        let chunk = makeChunk(
            id: chunkID, documentID: documentID, pageNumber: 0,
            body: composed, sourceLineStart: 1, sourceLineEnd: 1)
        let request = try XCTUnwrap(OriginalTextService.source(
            for: chunkID, chunks: [chunk], documents: [document]))
        XCTAssertTrue(OriginalTextService.isCurrent(
            request, documents: [document], chunks: [chunk]))
        let rewritten = makeChunk(
            id: chunkID, documentID: documentID, pageNumber: 0,
            body: decomposed, sourceLineStart: 1, sourceLineEnd: 1)
        XCTAssertFalse(OriginalTextService.isCurrent(
            request, documents: [document], chunks: [rewritten]))
    }

    func testStoredLineCheckMatchesJoinedBodyByteExactly() throws {
        // The stored-file check compares the line range against the
        // expected body without joining it into a copy; the verdict
        // must stay the joined form's, blank lines and trailing
        // newline included.
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent(
                "agentdoccore-original-text-test-\(UUID().uuidString).txt")
        defer { try? FileManager.default.removeItem(at: url) }
        try Data("첫 줄\n\n셋째 줄\n".utf8).write(to: url)

        func request(body: String, lineStart: Int, lineEnd: Int) throws
            -> OriginalTextRequest {
            let documentID = UUID()
            let chunkID = UUID()
            let document = makeDocument(
                id: documentID, sourceFormat: "TXT",
                storedFilename: "stored.txt")
            let chunk = makeChunk(
                id: chunkID, documentID: documentID, pageNumber: 0,
                body: body, sourceLineStart: lineStart,
                sourceLineEnd: lineEnd)
            return try XCTUnwrap(OriginalTextService.source(
                for: chunkID, chunks: [chunk], documents: [document]))
        }

        // Blank middle line and the final empty line a trailing
        // newline leaves both take part in the match.
        XCTAssertEqual(
            try OriginalTextService.load(
                at: url,
                source: request(body: "첫 줄\n\n셋째 줄\n",
                                lineStart: 1, lineEnd: 4)),
            ["첫 줄", "", "셋째 줄", ""])
        XCTAssertEqual(
            try OriginalTextService.load(
                at: url,
                source: request(body: "", lineStart: 2, lineEnd: 2)).count,
            4)
        // A missing or extra separator and a changed line are all
        // a changed source.
        for (body, start, end) in [
            ("첫 줄\n셋째 줄", 1, 3),
            ("첫 줄\n\n셋째 줄\n", 1, 3),
            ("첫 줄\n\n바뀐 줄", 1, 3),
            ("첫 줄\n\n셋째 줄\n\n", 1, 4),
        ] {
            XCTAssertThrowsError(try OriginalTextService.load(
                at: url,
                source: request(body: body, lineStart: start, lineEnd: end)))
        }
    }

    func testPDFRequestFollowsFirstOccurrenceOfEachID() throws {
        let documentID = UUID()
        let chunkID = UUID()
        let document = makeDocument(
            id: documentID, sourceFormat: "PDF", storedFilename: "stored.pdf")
        let chunk = makeChunk(
            id: chunkID, documentID: documentID, pageNumber: 3, body: "본문")
        let request = try XCTUnwrap(OriginalPDFService.source(
            for: chunkID, chunks: [chunk], documents: [document]))

        XCTAssertTrue(OriginalPDFService.isCurrent(
            request, documents: [document], chunks: [chunk]))
        let laterDocument = makeDocument(
            id: documentID, sourceFormat: "PDF", storedFilename: "other.pdf")
        let laterChunk = makeChunk(
            id: chunkID, documentID: documentID, pageNumber: 4, body: "본문")
        XCTAssertTrue(OriginalPDFService.isCurrent(
            request, documents: [document, laterDocument],
            chunks: [chunk, laterChunk]))
        XCTAssertFalse(OriginalPDFService.isCurrent(
            request, documents: [laterDocument, document], chunks: [chunk]))
        XCTAssertFalse(OriginalPDFService.isCurrent(
            request, documents: [document], chunks: [laterChunk, chunk]))
    }
}
