import XCTest
@testable import AgentDocCore

/// The document count behind an answer is the stored-document
/// count, not the number of documents that produced chunks. A
/// scanned PDF awaiting review has no chunks; deriving the count
/// from chunks told its owner to add a first document, and
/// undercounted the library in refusal wording.
final class AskDocumentCountTests: XCTestCase {
    private func temporaryIndexURL() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent(
                "agentdoccore-count-test-\(UUID().uuidString).sqlite")
    }

    @MainActor
    func testChunklessDocumentsAreNotReportedAsEmptyLibrary() {
        let indexURL = temporaryIndexURL()
        defer { try? FileManager.default.removeItem(at: indexURL) }
        let index = SQLiteDocumentSearchIndex(databaseURL: indexURL)

        // Two stored documents, neither with searchable chunks.
        let result = DocumentQuestionService.ask(
            "보증 기간은 몇 년인가요?",
            chunks: [],
            expressionCandidates: [],
            documentCount: 2,
            index: index
        )

        XCTAssertEqual(result.answer.state, .insufficientEvidence)
        XCTAssertTrue(
            result.answer.summary.contains("2개 문서"),
            "summary was: \(result.answer.summary)")
    }

    @MainActor
    func testRefusalCountIncludesChunklessDocuments() {
        let indexURL = temporaryIndexURL()
        defer { try? FileManager.default.removeItem(at: indexURL) }
        let index = SQLiteDocumentSearchIndex(databaseURL: indexURL)
        let chunk = DocumentChunk(
            documentID: UUID(),
            documentTitle: "보증서",
            pageNumber: 1,
            ordinal: 0,
            title: "보증 안내",
            body: "보증 기간은 구매일로부터 2년입니다.",
            normalizedText: "보증 기간은 구매일로부터 2년입니다."
        )

        // One chunked document plus two chunkless ones; the query
        // matches nothing in the chunk.
        let result = DocumentQuestionService.ask(
            "우주선 연료 주입량은 얼마인가요?",
            chunks: [chunk],
            expressionCandidates: [],
            documentCount: 3,
            index: index
        )

        XCTAssertEqual(result.answer.state, .insufficientEvidence)
        XCTAssertTrue(
            result.answer.summary.contains("3개 문서"),
            "summary was: \(result.answer.summary)")
    }

    @MainActor
    func testOmittedOrUnderstatedCountKeepsDerivedBehaviour() {
        let indexURL = temporaryIndexURL()
        defer { try? FileManager.default.removeItem(at: indexURL) }
        let index = SQLiteDocumentSearchIndex(databaseURL: indexURL)

        // Callers that only hold chunks keep the derived count: an
        // empty chunk list is still an empty library.
        let empty = DocumentQuestionService.ask(
            "임의 질문",
            chunks: [],
            expressionCandidates: [],
            index: index
        )
        XCTAssertEqual(empty.answer.state, .noDocuments)

        // A supplied count below the chunk documents never hides
        // documents the chunks prove exist.
        let chunk = DocumentChunk(
            documentID: UUID(),
            documentTitle: "보증서",
            pageNumber: 1,
            ordinal: 0,
            title: "보증 안내",
            body: "보증 기간은 구매일로부터 2년입니다.",
            normalizedText: "보증 기간은 구매일로부터 2년입니다."
        )
        let understated = DocumentQuestionService.ask(
            "우주선 연료 주입량은 얼마인가요?",
            chunks: [chunk],
            expressionCandidates: [],
            documentCount: 0,
            index: index
        )
        XCTAssertEqual(understated.answer.state, .insufficientEvidence)
        XCTAssertTrue(
            understated.answer.summary.contains("1개 문서"),
            "summary was: \(understated.answer.summary)")
    }

    /// Records the document count the facade hands its backend.
    private final class CountRecorder: @unchecked Sendable {
        private let lock = NSLock()
        private var recorded: Int?

        var documentCount: Int? {
            lock.lock()
            defer { lock.unlock() }
            return recorded
        }

        func record(_ count: Int) {
            lock.lock()
            recorded = count
            lock.unlock()
        }
    }

    private struct RecordingBackend: IntelligenceBackend {
        let recorder: CountRecorder

        var providerLabel: String { "Recording" }

        func rewrite(
            query: String,
            expressionCandidates: [ExpressionCandidate],
            documentIDs: Set<UUID>?
        ) async -> QueryRewritePreview {
            QueryRewritePreview(
                originalQuery: query,
                normalizedQuery: query,
                intentLabel: "test",
                primaryTerms: []
            )
        }

        func answer(
            query: String,
            rewrite: QueryRewritePreview,
            results: [DocumentSearchResult],
            documentCount: Int,
            sourceChunks: [DocumentChunk]
        ) async -> GroundedAnswer {
            recorder.record(documentCount)
            return GroundedAnswer(
                state: .insufficientEvidence,
                title: "test",
                summary: "test",
                highlights: [],
                snippets: [],
                confidenceLabel: "test",
                sourceCount: 0,
                footerNote: "test"
            )
        }
    }

    @MainActor
    func testFacadePassesStoredDocumentCountToBackend() async throws {
        let indexURL = temporaryIndexURL()
        defer { try? FileManager.default.removeItem(at: indexURL) }
        let recorder = CountRecorder()
        let library = AgentDocLibrary(
            indexURL: indexURL,
            backend: RecordingBackend(recorder: recorder),
            deleteStoredFile: { _ in },
            writeStoredText: { _, _ in }
        )

        _ = try await library.importText(
            title: "보증서",
            text: "보증 안내\n보증 기간은 구매일로부터 2년입니다.")
        _ = try await library.ask("보증 기간은 몇 년인가요?")

        XCTAssertEqual(recorder.documentCount, 1)
    }
}
