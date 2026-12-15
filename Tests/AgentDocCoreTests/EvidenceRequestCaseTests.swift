import Foundation
import XCTest
@testable import AgentDocCore

/// Evidence admission lowercases the query, chunk context, and
/// statement once and checks every term group against that copy.
/// These cases pin the verdicts that sharing must preserve: ASCII
/// topic and subject terms still match in any case, still refuse
/// to match inside a longer word, and a default-password statement
/// still cannot answer a password question.
final class EvidenceRequestCaseTests: XCTestCase {
    private func answer(query: String, body: String) -> GroundedAnswer {
        let chunk = DocumentChunk(
            documentID: UUID(), documentTitle: "Synthetic reference", pageNumber: 1,
            ordinal: 0, title: "Source", body: body,
            normalizedText: SearchTextNormalizer.normalize(body)
        )
        return GroundedAnswerService.answer(
            query: query,
            rewrite: QuestionIntentRewriteService.rewrite(query: query),
            results: [DocumentSearchResult(chunk: chunk, score: 100, matchedTerms: [])],
            documentCount: 1
        )
    }

    func testUppercaseTopicsGroundAndEmbeddedTopicRefuses() {
        let query = "R740 BATTERY WARRANTY period?"
        XCTAssertEqual(
            answer(query: query, body: "R740 BATTERY WARRANTY period is 16 months from purchase.").state,
            .grounded
        )
        XCTAssertEqual(
            answer(query: query, body: "R740 XBatterY WARRANTY period is 16 months from purchase.").state,
            .insufficientEvidence
        )
    }

    func testUppercaseSubjectGroundsAndEmbeddedSubjectRefuses() {
        let query = "R740 prefilter rinse method?"
        XCTAssertEqual(
            answer(query: query, body: "R740 PREFILTER should be rinsed with water only.").state,
            .grounded
        )
        XCTAssertEqual(
            answer(query: query, body: "R740 FILTER XPREFILTER should be rinsed with water only.").state,
            .insufficientEvidence
        )
    }

    func testLabeledValueDoesNotHideAnotherModel() {
        let result = answer(query: "R740 password?", body: "R740 and R812 password: SAMPLE-4321.")
        XCTAssertEqual(result.state, .insufficientEvidence)
    }

    func testDefaultPasswordStillCannotAnswerPasswordQuestion() {
        let query = "R740 password?"
        XCTAssertEqual(
            answer(query: query, body: "R740 password: SECRET-1234 is printed in the manual.").state,
            .grounded
        )
        XCTAssertEqual(
            answer(query: query, body: "R740 password: DEFAULT-1234 is printed in the manual.").state,
            .insufficientEvidence
        )
    }
}
