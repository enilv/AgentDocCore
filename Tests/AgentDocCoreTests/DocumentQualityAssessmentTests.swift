import XCTest
@testable import AgentDocCore

/// A quality report describes one document even when the caller passes
/// the whole library, matching the TXT path and `summary`.
final class DocumentQualityAssessmentTests: XCTestCase {
    private func document(id: UUID = UUID(), pageCount: Int = 1, sourceFormat: String = "PDF") -> UserDocument {
        UserDocument(
            id: id,
            title: "Synthetic reference",
            categoryRaw: AgentDocDocumentCategory.other.rawValue,
            pageCount: pageCount,
            sourceFormat: sourceFormat,
            processingStateRaw: DocumentProcessingState.ready.rawValue,
            storedFilename: "synthetic.pdf",
            hasSearchableText: true
        )
    }

    private func chunk(
        id: UUID = UUID(),
        documentID: UUID,
        page: Int = 1,
        bodyLength: Int = 100,
        body: String? = nil,
        sourceLineStart: Int? = nil,
        sourceLineEnd: Int? = nil
    ) -> DocumentChunk {
        DocumentChunk(
            id: id,
            documentID: documentID,
            documentTitle: "Synthetic reference",
            pageNumber: page,
            ordinal: page,
            title: "Section",
            body: body ?? String(repeating: "a", count: bodyLength),
            normalizedText: "",
            sourceLineStart: sourceLineStart,
            sourceLineEnd: sourceLineEnd
        )
    }

    private func candidate(id: UUID = UUID(), documentID: UUID?) -> ExpressionCandidate {
        ExpressionCandidate(
            id: id,
            documentID: documentID,
            documentTitle: "Synthetic reference",
            expression: "42",
            normalizedExpression: "42",
            kindRaw: ExpressionCandidateKind.numeric.rawValue,
            frequency: 1,
            examplePageNumber: 1,
            exampleSnippet: ""
        )
    }

    func testReportIgnoresOtherDocumentsChunksAndCandidates() {
        let target = document()
        let otherID = UUID()
        let report = DocumentQualityAssessor.report(
            for: target,
            chunks: [chunk(documentID: target.id)]
                + (1...20).map { chunk(documentID: otherID, page: $0, bodyLength: 5_000) },
            candidates: [candidate(documentID: otherID), candidate(documentID: nil)],
            storedFileExists: true
        )
        XCTAssertEqual(report.metrics[2].value, "1")
        XCTAssertEqual(report.metrics[2].footnote, "평균 100자")
        XCTAssertEqual(report.metrics[3].value, "0")
        XCTAssertEqual(report.status, .searchReady)
    }

    func testReportWithOnlyOtherDocumentsChunksNeedsOCR() {
        let target = document()
        let report = DocumentQualityAssessor.report(
            for: target,
            chunks: [chunk(documentID: UUID())],
            candidates: [candidate(documentID: UUID())],
            storedFileExists: true
        )
        XCTAssertEqual(report.metrics[2].value, "0")
        XCTAssertEqual(report.status, .ocrNeeded)
    }

    func testAverageChunkLengthMetric() {
        let target = document(pageCount: 2)
        let report = DocumentQualityAssessor.report(
            for: target,
            chunks: [
                chunk(documentID: target.id, page: 1, bodyLength: 100),
                chunk(documentID: target.id, page: 2, bodyLength: 200)
            ],
            candidates: [candidate(documentID: target.id)],
            storedFileExists: true
        )
        XCTAssertEqual(report.metrics[2].footnote, "평균 150자")
        XCTAssertEqual(report.metrics[3].value, "1")
        XCTAssertEqual(report.metrics[3].footnote, "수치 1")
    }

    func testReportIsIndependentOfChunkOrder() {
        let target = document(pageCount: 3)
        let ordered = [
            chunk(documentID: target.id, page: 1, bodyLength: 100),
            chunk(documentID: target.id, page: 2, bodyLength: 200),
            chunk(documentID: target.id, page: 3, bodyLength: 300)
        ]
        let candidates = [candidate(documentID: target.id)]
        let forward = DocumentQualityAssessor.report(
            for: target, chunks: ordered, candidates: candidates,
            storedFileExists: true
        )
        let reversed = DocumentQualityAssessor.report(
            for: target, chunks: Array(ordered.reversed()),
            candidates: candidates, storedFileExists: true
        )
        XCTAssertEqual(reversed.status, forward.status)
        XCTAssertEqual(reversed.score, forward.score)
        XCTAssertEqual(reversed.searchablePageCount, forward.searchablePageCount)
        XCTAssertEqual(reversed.reasons, forward.reasons)
        XCTAssertEqual(
            reversed.metrics.map { [$0.title, $0.value, $0.footnote] },
            forward.metrics.map { [$0.title, $0.value, $0.footnote] }
        )
    }

    func testSummaryCountsEachDocumentOnce() {
        let first = document()
        let second = document()
        let summary = DocumentQualityAssessor.summary(
            documents: [first, second],
            chunks: [chunk(documentID: first.id), chunk(documentID: second.id)],
            candidates: [candidate(documentID: nil)]
        )
        XCTAssertEqual(summary.totalCount, 2)
    }

    func testReportCountsRepeatedChunkAndCandidateIDsOnce() {
        let target = document()
        let chunkID = UUID()
        let candidateID = UUID()
        let report = DocumentQualityAssessor.report(
            for: target,
            // The repeats carry a huge body: counted, they would skew
            // the average, trip the density penalty, and inflate the
            // chunk metric; the first occurrence must win.
            chunks: [chunk(id: chunkID, documentID: target.id)]
                + (0..<20).map { _ in chunk(id: chunkID, documentID: target.id, bodyLength: 5_000) },
            candidates: [candidate(id: candidateID, documentID: target.id),
                         candidate(id: candidateID, documentID: target.id)],
            storedFileExists: true
        )
        XCTAssertEqual(report.metrics[2].value, "1")
        XCTAssertEqual(report.metrics[2].footnote, "평균 100자")
        XCTAssertEqual(report.metrics[3].value, "1")
        XCTAssertEqual(report.metrics[3].footnote, "수치 1")
        XCTAssertEqual(report.status, .searchReady)
    }

    func testSearchablePageCountIgnoresRepeatedChunkIDClaimingAnotherPage() {
        let target = document(pageCount: 2)
        let chunkID = UUID()
        let count = DocumentQualityAssessor.searchablePageCount(
            for: target,
            chunks: [chunk(id: chunkID, documentID: target.id, page: 1),
                     chunk(id: chunkID, documentID: target.id, page: 2)]
        )
        XCTAssertEqual(count, 1)
    }

    func testTextReportCountsRepeatedChunkIDOnce() {
        let target = document(pageCount: 0, sourceFormat: "TXT")
        let chunkID = UUID()
        let repeated = chunk(
            id: chunkID, documentID: target.id, page: 0,
            sourceLineStart: 1, sourceLineEnd: 2
        )
        let report = DocumentQualityAssessor.report(
            for: target,
            chunks: [repeated, repeated],
            candidates: [],
            storedFileExists: true
        )
        XCTAssertEqual(report.metrics[2].value, "1/1")
        XCTAssertEqual(report.metrics[3].value, "1")
        XCTAssertEqual(report.status, .searchReady)
    }

    func testSummaryCountsRepeatedDocumentIDOnce() {
        let target = document()
        let summary = DocumentQualityAssessor.summary(
            documents: [target, target],
            chunks: [chunk(documentID: target.id)],
            candidates: []
        )
        XCTAssertEqual(summary.totalCount, 1)
    }

    func testPlainTextFormatCheckIsASCIIExact() {
        for format in ["TXT", "txt", "Txt", "tXt"] {
            XCTAssertTrue(document(sourceFormat: format).isPlainText, format)
        }
        // Only ASCII t/x uppercase to T/X: full-width letters, padding,
        // and overlong host values stay non-text, as the uppercased
        // comparison decided before.
        for format in ["PDF", "TX", "TXTT", " txt", "txt ", "ＴＸＴ",
                       String(repeating: "t", count: 100_000)] {
            XCTAssertFalse(document(sourceFormat: format).isPlainText, format)
        }
        // The report path routes a lowercase format to the text report.
        let target = document(pageCount: 0, sourceFormat: "txt")
        let report = DocumentQualityAssessor.report(
            for: target,
            chunks: [chunk(documentID: target.id, page: 0,
                           sourceLineStart: 1, sourceLineEnd: 2)],
            candidates: [],
            storedFileExists: true
        )
        XCTAssertEqual(report.status, .searchReady)
        XCTAssertEqual(report.metrics[2].value, "1/1")
    }

    func testWhitespaceOnlyChunkBodyIsNotSearchableOrTraceable() {
        let target = document(pageCount: 3)
        let count = DocumentQualityAssessor.searchablePageCount(
            for: target,
            chunks: [
                chunk(documentID: target.id, page: 1, body: " \t\r\n\u{3000}"),
                chunk(documentID: target.id, page: 2, body: " \n a"),
                // A combining mark alone is not whitespace: the trimmed
                // body kept it, so the page still counts.
                chunk(documentID: target.id, page: 3, body: "\u{0301}")
            ]
        )
        XCTAssertEqual(count, 2)

        let textTarget = document(pageCount: 0, sourceFormat: "TXT")
        let report = DocumentQualityAssessor.report(
            for: textTarget,
            chunks: [chunk(documentID: textTarget.id, page: 0, body: " \n\t",
                           sourceLineStart: 1, sourceLineEnd: 2)],
            candidates: [],
            storedFileExists: true
        )
        XCTAssertEqual(report.metrics[2].value, "0/1")
        XCTAssertEqual(report.status, .partiallySearchable)
    }
}
