import XCTest
@testable import AgentDocCore

/// Rewrite matching uses each candidate's stored normalized form instead
/// of re-normalizing the whole library's candidates on every question.
/// These cases pin the matching behavior that change must preserve.
final class QuestionIntentRewriteServiceTests: XCTestCase {
    private func candidate(
        expression: String,
        normalized: String,
        documentID: UUID? = nil,
        frequency: Int = 1
    ) -> ExpressionCandidate {
        ExpressionCandidate(
            documentID: documentID,
            documentTitle: "Synthetic reference",
            expression: expression,
            normalizedExpression: normalized,
            kindRaw: ExpressionCandidateKind.term.rawValue,
            frequency: frequency,
            examplePageNumber: 1,
            exampleSnippet: ""
        )
    }

    func testSurfaceVariantsCountOnce() {
        let preview = QuestionIntentRewriteService.rewrite(
            query: "charging",
            expressionCandidates: [
                candidate(expression: "Charging", normalized: "charging", frequency: 5),
                candidate(expression: "CHARGING", normalized: "charging")
            ]
        )
        XCTAssertEqual(preview.expandedTerms.filter { $0.lowercased() == "charging" }, ["Charging"])
    }

    func testStoredNormalizedFormMatches() {
        let preview = QuestionIntentRewriteService.rewrite(
            query: "battery",
            expressionCandidates: [
                candidate(expression: "Battery-Pressure", normalized: "battery pressure")
            ]
        )
        XCTAssertTrue(preview.expandedTerms.contains("Battery-Pressure"))
        XCTAssertTrue(preview.detectedSignals.contains("문서 표현 후보"))
    }

    func testEmptyStoredFormFallsBackToNormalizingExpression() {
        let preview = QuestionIntentRewriteService.rewrite(
            query: "battery",
            expressionCandidates: [
                candidate(expression: "Battery", normalized: "")
            ]
        )
        XCTAssertTrue(preview.expandedTerms.contains("Battery"))
    }

    func testNonMatchingCandidateIsNotExpanded() {
        let preview = QuestionIntentRewriteService.rewrite(
            query: "battery",
            expressionCandidates: [
                candidate(expression: "tire pressure", normalized: "tire pressure")
            ]
        )
        XCTAssertFalse(preview.expandedTerms.contains("tire pressure"))
        XCTAssertFalse(preview.detectedSignals.contains("문서 표현 후보"))
    }

    func testCandidatesOutsideDocumentScopeAreExcluded() {
        let included = UUID()
        let preview = QuestionIntentRewriteService.rewrite(
            query: "battery",
            expressionCandidates: [
                candidate(expression: "battery alpha", normalized: "battery alpha", documentID: included),
                candidate(expression: "battery beta", normalized: "battery beta", documentID: UUID()),
                candidate(expression: "battery gamma", normalized: "battery gamma", documentID: nil)
            ],
            documentIDs: [included]
        )
        XCTAssertTrue(preview.expandedTerms.contains("battery alpha"))
        XCTAssertFalse(preview.expandedTerms.contains("battery beta"))
        XCTAssertFalse(preview.expandedTerms.contains("battery gamma"))
    }

    func testHigherFrequencyCandidateExpandsFirst() {
        let preview = QuestionIntentRewriteService.rewrite(
            query: "battery",
            expressionCandidates: [
                candidate(expression: "battery alpha", normalized: "battery alpha", frequency: 1),
                candidate(expression: "battery beta", normalized: "battery beta", frequency: 9)
            ]
        )
        let alpha = preview.expandedTerms.firstIndex(of: "battery alpha")
        let beta = preview.expandedTerms.firstIndex(of: "battery beta")
        XCTAssertNotNil(alpha)
        XCTAssertNotNil(beta)
        if let alpha, let beta {
            XCTAssertLessThan(beta, alpha)
        }
    }

    func testOverlongCandidateIsNotExpanded() {
        // Generated candidates are at most 24 characters; a host row
        // past 64 would be scanned against every primary term on
        // every question and appended whole to the expanded terms.
        let atBound = "battery " + String(repeating: "a", count: 56)
        let overBound = "battery " + String(repeating: "a", count: 57)
        XCTAssertEqual(atBound.count, 64)
        XCTAssertEqual(overBound.count, 65)

        let preview = QuestionIntentRewriteService.rewrite(
            query: "battery",
            expressionCandidates: [
                candidate(expression: atBound, normalized: atBound),
                candidate(expression: overBound, normalized: overBound),
                // An overlong expression is refused even when its
                // stored form is short, and before the empty-form
                // fallback would normalize the whole expression.
                candidate(expression: overBound, normalized: "battery"),
                candidate(expression: overBound, normalized: ""),
                candidate(expression: "battery", normalized: overBound)
            ]
        )
        XCTAssertTrue(preview.expandedTerms.contains(atBound))
        XCTAssertFalse(preview.expandedTerms.contains(overBound))
        XCTAssertTrue(preview.expandedTerms.allSatisfy { $0.count <= 64 })
    }
}
