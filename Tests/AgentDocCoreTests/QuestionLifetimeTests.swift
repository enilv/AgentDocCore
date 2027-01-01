import XCTest
@testable import AgentDocCore

final class QuestionLifetimeTests: XCTestCase {
    private struct PausedBackend: IntelligenceBackend {
        let providerLabel = "Paused"
        let started: AsyncStream<Void>.Continuation
        let resume: AsyncStream<Void>
        let pauseRewrite: Bool
        let rules = RuleBasedIntelligenceBackend()

        private func pause() async {
            started.yield()
            for await _ in resume { return }
        }

        func rewrite(query: String, expressionCandidates: [ExpressionCandidate],
                     documentIDs: Set<UUID>?) async -> QueryRewritePreview {
            if pauseRewrite { await pause() }
            return await rules.rewrite(query: query, expressionCandidates: expressionCandidates, documentIDs: documentIDs)
        }

        func answer(query: String, rewrite: QueryRewritePreview, results: [DocumentSearchResult],
                    documentCount: Int, sourceChunks: [DocumentChunk]) async -> GroundedAnswer {
            if !pauseRewrite { await pause() }
            return await rules.answer(query: query, rewrite: rewrite, results: results,
                                      documentCount: documentCount, sourceChunks: sourceChunks)
        }
    }

    @MainActor
    func testRemovalInvalidatesInFlightQuestion() async throws {
        try await checkInvalidation(.remove)
    }

    @MainActor
    func testTaskCancellationInvalidatesInFlightQuestion() async throws {
        try await checkInvalidation(.cancel)
    }

    @MainActor
    func testNewContradictorySourceInvalidatesUnscopedQuestion() async throws {
        try await checkInvalidation(.importConflict)
    }

    private enum Change { case remove, cancel, importConflict }

    @MainActor
    private func checkInvalidation(_ change: Change) async throws {
        for pauseRewrite in [true, false] {
            let start = AsyncStream<Void>.makeStream()
            let resume = AsyncStream<Void>.makeStream()
            defer { start.continuation.finish(); resume.continuation.finish() }
            let backend = PausedBackend(started: start.continuation, resume: resume.stream, pauseRewrite: pauseRewrite)
            let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: url) }
            let library = AgentDocLibrary(indexURL: url, backend: backend,
                                          deleteStoredFile: { _ in }, writeStoredText: { _, _ in })
            let doc = try await library.importText(title: "합성 자료", text: "제품의 보증 기간은 구매일로부터 3년입니다.")
            let task = Task {
                defer { start.continuation.finish() }
                return try await library.ask("보증 기간은 얼마인가요?")
            }
            for await _ in start.stream { break }
            switch change {
            case .remove:
                try await library.removeDocument(id: doc.id)
            case .cancel:
                task.cancel()
            case .importConflict:
                try await library.importText(title: "개정 자료", text: "제품의 보증 기간은 구매일로부터 5년입니다.")
            }
            resume.continuation.yield()
            do {
                let result = try await task.value
                XCTFail("Stale answer returned: \(result.answer.state)")
            } catch is CancellationError {}
        }
    }
}
