import XCTest
@testable import AgentDocCore

final class AnswerSelectionTests: XCTestCase {
    private func answer(_ query: String, _ pages: [String]) async -> GroundedAnswer {
        let chunks = pages.enumerated().map { offset, body in
            DocumentChunk(documentID: UUID(), documentTitle: "합성 안내", pageNumber: offset + 1,
                          ordinal: offset, title: "안내", body: body,
                          normalizedText: SearchTextNormalizer.normalize(body))
        }
        return await RuleBasedIntelligenceBackend().answer(
            query: query, rewrite: QuestionIntentRewriteService.rewrite(query: query),
            results: chunks.map { DocumentSearchResult(chunk: $0, score: 10, matchedTerms: []) },
            documentCount: chunks.count, sourceChunks: chunks)
    }

    func testPressureRequiresAWholeUnit() async {
        let query = "What is the inlet pressure?"
        let invalid = await answer(query, ["The inlet pressure is 12 barrels."])
        XCTAssertEqual(invalid.state, .insufficientEvidence)
        let valid = await answer(query, ["The inlet pressure is 1.9 bar."])
        XCTAssertEqual(valid.state, .grounded)
    }

    func testFailedStartDoesNotEraseADurationQuestion() async {
        let result = await answer("시동이 안 걸려서 배터리 충전 시간이 궁금해요.",
                                  ["시동이 걸리지 않으면 배터리를 충전하십시오."])
        XCTAssertEqual(result.state, .insufficientEvidence)
    }

    func testRepeatedAndConflictingValues() async {
        let query = "V204의 무게는 얼마인가요?"
        let fact = "V204의 무게는 5.2 kg입니다."
        let repeated = await answer(query, [fact, fact])
        XCTAssertEqual(repeated.state, .grounded)
        for pages in [[fact, "V204의 무게는 5.3 kg입니다."], ["V204의 무게는 5.3 kg입니다.", fact]] {
            let conflict = await answer(query, pages)
            XCTAssertEqual(conflict.state, .insufficientEvidence)
            XCTAssertEqual(conflict.sourceCount, 0)
            XCTAssertTrue(conflict.snippets.allSatisfy { $0.sourceChunkID == nil })
        }
    }

    func testRinseRequiresMatchingActionAndSubject() async {
        let query = "거름망은 어떻게 헹구나요?"
        let wrong = "거름망은 헹군 뒤 그늘에서 66분 동안 말립니다. 뚜껑은 따뜻한 물로 헹굽니다."
        let refusal = await answer(query, [wrong])
        XCTAssertEqual(refusal.state, .insufficientEvidence)
        let correct = "거름망은 맑은 물로 천천히 헹굽니다."
        let result = await answer(query, [wrong, correct])
        XCTAssertEqual(result.state, .grounded)
        XCTAssertTrue(result.summary.hasSuffix(correct))
        XCTAssertEqual(result.snippets.first?.body, correct)
    }

    func testConditionalConflictAcrossChunks() async {
        let query = "세척통을 헹구려면 어떤 조건을 지키고 어떻게 해야 해?"
        let first = "세척통은 덮개를 연 경우에만 물로 16초 헹구며, 닫힌 때는 헹구지 않는다."
        let second = "세척통은 덮개를 연 경우에만 물로 23초 헹구며, 닫힌 때는 헹구지 않는다."
        let result = await answer(query, [first, second])
        XCTAssertEqual(result.state, .insufficientEvidence)
        let duplicate = await answer(query, [first, first])
        XCTAssertEqual(duplicate.state, .grounded)
    }
}
