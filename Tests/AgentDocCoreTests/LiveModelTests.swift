#if AGENTDOC_LIVE_MODEL
import FoundationModels
import XCTest
@testable import AgentDocCore

/// Opt-in hardware/runtime integration check. A fallback answer alone
/// cannot demonstrate that a model actually generated text.
final class LiveModelTests: XCTestCase {
    @MainActor
    func testLocalGenerationAndGroundedAnswer() async throws {
        try await verify(query: "보증 기간은 몇 년인가요?", body: "제품의 보증 기간은 구매일로부터 2년입니다.", fact: "2년")
    }

    @MainActor
    func testCourseFeeRephrasing() async throws {
        try await verify(query: "수업료가 얼마야?", body: "수강료는 한 달에 25000원입니다.", fact: "25000원")
    }

    @MainActor
    private func verify(query: String, body: String, fact: String) async throws {
        switch SystemLanguageModel.default.availability {
        case .available: break
        case .unavailable(let reason):
            XCTFail("On-device model unavailable: \(reason)")
            return
        @unknown default:
            XCTFail("Unknown model availability")
            return
        }

        let chunk = DocumentChunk(documentID: UUID(), documentTitle: "합성 자료", pageNumber: 1,
                                  ordinal: 0, title: "안내", body: body,
                                  normalizedText: SearchTextNormalizer.normalize(body))
        let rows = [DocumentSearchResult(chunk: chunk, score: 100, matchedTerms: [])]
        let rewrite = QuestionIntentRewriteService.rewrite(query: query)
        let rules = GroundedAnswerService.answer(query: query, rewrite: rewrite, results: rows, documentCount: 1)
        let input = try XCTUnwrap(AdmittedRephrasing(rules))
        let session = LanguageModelSession(instructions: input.instructions)
        let generated = try await session.respond(to: input.statement)
        XCTAssertFalse(generated.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        print("Live generation returned text. Validator accepted:", input.validate(generated.content) != nil)

        let backend = FoundationModelsIntelligenceBackend()
        let answer = await backend.answer(query: query, rewrite: rewrite, results: rows,
                                          documentCount: 1, sourceChunks: [chunk])
        XCTAssertEqual(answer.state, .grounded)
        XCTAssertEqual(answer.snippets.first?.sourceChunkID, chunk.id)
        XCTAssertEqual(answer.snippets.first?.body, body)
        XCTAssertEqual(answer.snippets.first?.citation, chunk.citation)
        XCTAssertTrue(answer.summary.filter { !$0.isWhitespace }.contains(fact))
        XCTAssertTrue(answer.summary == rules.summary || input.validate(answer.summary) != nil)
        print("Backend returned rule summary:", answer.summary == rules.summary)
    }
}
#endif
