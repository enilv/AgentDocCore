import XCTest
@testable import AgentDocCore

final class BackendAvailabilityTests: XCTestCase {
    private actor Calls {
        var remaining: [Bool]
        var availability = 0, rewrite = 0, answer = 0
        init(_ remaining: [Bool]) { self.remaining = remaining }
        func available() -> Bool {
            availability += 1
            return remaining.isEmpty ? false : remaining.removeFirst()
        }
        func recordRewrite() { rewrite += 1 }
        func recordAnswer() { answer += 1 }
        func counts() -> [Int] { [availability,rewrite,answer] }
    }

    private struct Backend: IntelligenceBackend {
        let calls: Calls
        let rewriteUnrelated: Bool
        let providerLabel = "Synthetic custom backend"
        var isAvailable: Bool { get async { await calls.available() } }
        func rewrite(query: String, expressionCandidates: [ExpressionCandidate],
                     documentIDs: Set<UUID>?) async -> QueryRewritePreview {
            await calls.recordRewrite()
            return await RuleBasedIntelligenceBackend().rewrite(
                query: rewriteUnrelated ? "unrelated synthetic request" : query,
                expressionCandidates: expressionCandidates, documentIDs: documentIDs)
        }
        func answer(query: String, rewrite: QueryRewritePreview, results: [DocumentSearchResult],
                    documentCount: Int, sourceChunks: [DocumentChunk]) async -> GroundedAnswer {
            await calls.recordAnswer()
            return await RuleBasedIntelligenceBackend().answer(query: query, rewrite: rewrite,
                results: results, documentCount: documentCount, sourceChunks: sourceChunks)
        }
    }

    @MainActor
    func testInvisibleQuestionCannotDeliverDocumentContext() async throws {
        let calls = Calls([true, true])
        let backend = Backend(calls: calls, rewriteUnrelated: false)
        let index = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: index) }
        let library = AgentDocLibrary(indexURL: index, backend: backend,
            deleteStoredFile: { _ in }, writeStoredText: { _, _ in })
        let document = try await library.importText(title: "Sample", text: "Synthetic test record.")
        let blank = " \u{FEFF}\u{200D}\u{2066}\u{2069}\n"
        for input in [blank, "\u{0000}\t", "According to \"Sample.txt\", " + blank] {
            for path in ["default", "override", "verified", "shadow"] {
                do {
                    switch path {
                    case "shadow": _ = try await library.evaluateRetrievalShadow(input)
                    case "verified": _ = try await library.askVerified(input)
                    case "override": _ = try await library.ask(input, using: backend)
                    default: _ = try await library.ask(input)
                    }
                    XCTFail("Invisible question was accepted")
                } catch let error as AgentDocLibraryError {
                    XCTAssertEqual(error, .emptyQuestion)
                }
            }
        }
        let visible = "기록 👩‍💻 sample?"
        let result = try await library.askVerified(visible)
        XCTAssertEqual(result.rewrite.originalQuery, visible)
        try await library.removeDocument(id: document.id)
        let observed = await calls.counts()
        XCTAssertEqual(observed, [0, 0, 0])
    }

    @MainActor
    func testAvailabilityFallbackNeverInvokesUnavailableBackend() async throws {
        for (availability, unrelated, expected) in [
            ([false], false, [1,0,0]),
            ([true,false], true, [2,1,0]),
            ([true,true], false, [2,1,1])
        ] {
            let calls = Calls(availability)
            let backend = Backend(calls: calls, rewriteUnrelated: unrelated)
            let indexURL = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: indexURL) }
            let library = AgentDocLibrary(indexURL: indexURL, backend: backend,
                deleteStoredFile: { _ in }, writeStoredText: { _,_ in })
            _ = try await library.importText(title: "Synthetic warranty",
                text: "The Cedar model warranty period is 2 years from purchase.")
            let question = "What is the warranty period?"
            let result = try await library.ask(question)
            let counts = await calls.counts()
            XCTAssertEqual(counts,expected)
            XCTAssertEqual(result.rewrite.originalQuery,question)
            XCTAssertEqual(result.answer.state,.grounded)
            XCTAssertTrue(result.answer.summary.contains("2 years"))
            XCTAssertNotNil(result.answer.snippets.first?.sourceChunkID)
        }
    }

    private struct PausedAvailability: IntelligenceBackend {
        let started: AsyncStream<Void>.Continuation
        let resume: AsyncStream<Void>
        let providerLabel = "Synthetic paused availability"
        var isAvailable: Bool {
            get async {
                started.yield()
                for await _ in resume { break }
                return false
            }
        }
        func rewrite(query: String, expressionCandidates: [ExpressionCandidate],
                     documentIDs: Set<UUID>?) async -> QueryRewritePreview {
            XCTFail("Unavailable provider must not be invoked")
            return await RuleBasedIntelligenceBackend().rewrite(query: query,
                expressionCandidates: expressionCandidates, documentIDs: documentIDs)
        }
        func answer(query: String, rewrite: QueryRewritePreview, results: [DocumentSearchResult],
                    documentCount: Int, sourceChunks: [DocumentChunk]) async -> GroundedAnswer {
            XCTFail("Unavailable provider must not be invoked")
            return await RuleBasedIntelligenceBackend().answer(query: query, rewrite: rewrite,
                results: results, documentCount: documentCount, sourceChunks: sourceChunks)
        }
    }

    @MainActor
    func testRemovalWhileCheckingAvailabilityCancelsOldQuestion() async throws {
        let started = AsyncStream<Void>.makeStream()
        let resume = AsyncStream<Void>.makeStream()
        defer { started.continuation.finish(); resume.continuation.finish() }
        let indexURL = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: indexURL) }
        let library = AgentDocLibrary(indexURL: indexURL,
            backend: PausedAvailability(started: started.continuation,resume: resume.stream),
            deleteStoredFile: {_ in},writeStoredText:{_,_ in})
        let document = try await library.importText(title:"Synthetic warranty",
            text:"The Cedar model warranty period is 2 years from purchase.")
        let pending = Task {
            defer { started.continuation.finish() }
            return try await library.ask("What is the warranty period?")
        }
        for await _ in started.stream { break }
        try await library.removeDocument(id: document.id)
        resume.continuation.yield()
        do {
            _ = try await pending.value
            XCTFail("Removed document question returned")
        } catch is CancellationError {}
    }
}
