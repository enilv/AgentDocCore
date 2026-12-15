import XCTest
@testable import AgentDocCore

final class AdmittedRephrasingTests: XCTestCase {
    private let query = "보증 기간이 9년인가요?"
    private let statement = "제품의 보증 기간은 구매일로부터 2년입니다."

    private func row(_ text: String) -> DocumentSearchResult {
        let chunk = DocumentChunk(documentID: UUID(), documentTitle: "합성 보증서", pageNumber: 1,
                                  ordinal: 0, title: "보증", body: text,
                                  normalizedText: SearchTextNormalizer.normalize(text))
        return DocumentSearchResult(chunk: chunk, score: 10, matchedTerms: [])
    }

    func testSelectedSentenceIsTheOnlyNumericSource() throws {
        let result = row(statement + " 부품의 수리 비용은 7만원입니다.")
        let answer = GroundedAnswerService.answer(query: query,
            rewrite: QuestionIntentRewriteService.rewrite(query: query), results: [result], documentCount: 1)
        let input = try XCTUnwrap(AdmittedRephrasing(answer))
        XCTAssertEqual(input.statement, statement)
        XCTAssertEqual(answer.summary, statement, "A guessed warranty in the question must not appear as evidence")
        XCTAssertNotNil(input.validate("구매일로부터 2년 동안 보증됩니다."))
        for invalid in ["9년입니다.", "7만원입니다.", "1년입니다.", "2개월입니다.",
                        "보증됩니다.", "2년 동안 보증되지 않습니다."] {
            XCTAssertNil(input.validate(invalid), invalid)
        }
    }

    func testRefusalDoesNotRepeatQueryOrExpandedTerms() {
        let rewrite = QuestionIntentRewriteService.rewrite(query: query)
        let answer = GroundedAnswerService.answer(query: query, rewrite: rewrite, results: [], documentCount: 1)
        XCTAssertEqual(answer.state, .insufficientEvidence)
        XCTAssertFalse(answer.summary.contains("9년"))
        XCTAssertFalse(answer.summary.contains(rewrite.normalizedQuery))
    }

    func testRephrasingPreservesFeePurposeAndUnits() throws {
        let examples = [
            ("수업료가 얼마야?", "수강료는 한 달에 25000원입니다.", "재료비는 한 달에 25000원입니다."),
            ("몇 권까지 빌릴 수 있나요?", "도서 대출 한도는 최대 5권입니다.", "도서 대출 한도는 최대 5명입니다."),
            (query, statement, "제품 보증은 구매 후 2년간 불가능합니다."),
            (query, statement, "구매일로부터 수리 기간은 2년입니다.")
        ]
        for (question, text, invalid) in examples {
            let rules = GroundedAnswerService.answer(query: question,
                rewrite: QuestionIntentRewriteService.rewrite(query: question), results: [row(text)], documentCount: 1)
            let input = try XCTUnwrap(AdmittedRephrasing(rules), text)
            XCTAssertNotNil(input.validate(text))
            XCTAssertNil(input.validate(invalid), invalid)
        }
    }

    func testRestrictionsRemainVerbatim() {
        for (question, text) in [
            ("예약 도서도 연장할 수 있나요?", "예약 도서는 대출 연장이 불가능합니다."),
            ("Is the deposit refundable?", "The deposit is non-refundable after check-in."),
            ("대출을 연장하려면?", "대출 연장은 1회에 한해 가능합니다.")
        ] {
            let rules = GroundedAnswerService.answer(query: question,
                rewrite: QuestionIntentRewriteService.rewrite(query: question), results: [row(text)], documentCount: 1)
            XCTAssertEqual(rules.state, .grounded)
            XCTAssertNil(AdmittedRephrasing(rules), text)
        }
    }

    func testConditionalTextUsesRulesInBothModelPaths() async {
        let question = "세척통을 헹구려면 어떤 조건을 지키고 어떻게 해야 해?"
        let text = "세척통은 뚜껑을 연 경우에만 물로 19초 헹구며, 닫힌 때는 헹구지 않는다."
        let result = row(text + " 세척통은 그늘에서 55분 동안 말린다.")
        let rewrite = QuestionIntentRewriteService.rewrite(query: question)
        let rules = GroundedAnswerService.answer(query: question, rewrite: rewrite,
                                                 results: [result], documentCount: 1)
        XCTAssertTrue(rules.summary.hasSuffix(text))
        XCTAssertNil(AdmittedRephrasing(rules))
        let backend = FoundationModelsIntelligenceBackend()
        let answer = await backend.answer(query: question, rewrite: rewrite, results: [result],
                                          documentCount: 1, sourceChunks: [result.chunk])
        XCTAssertEqual(answer.summary, rules.summary)
        XCTAssertEqual(answer.snippets.first?.sourceChunkID, result.chunk.id)
        var values: [String] = []
        for await value in backend.answerSummaryStream(query: question, rewrite: rewrite, results: [result],
                                                        documentCount: 1, sourceChunks: [result.chunk]) {
            values.append(value)
        }
        XCTAssertEqual(values, [rules.summary])
    }
}
