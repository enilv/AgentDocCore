import XCTest
@testable import AgentDocCore

/// The regression harness is the quality gate, so its own matching
/// must not be vacuous: a term that normalizes to the empty string
/// (punctuation, symbols, compatibility jamo) is contained in every
/// haystack, which used to let a punctuation-only expected term pass
/// any result and a punctuation-only avoid term block every result.
final class SearchRegressionServiceTests: XCTestCase {
    private func makeResult(expectedTerms: [String],
                            avoidTopResultTerms: [String] = [],
                            body: String = "타이어 공기압은 32 psi입니다.",
                            secondBody: String? = nil) -> SearchRegressionResult {
        func chunk(body: String, ordinal: Int) -> DocumentChunk {
            DocumentChunk(
                documentID: UUID(),
                documentTitle: "Manual",
                pageNumber: 1,
                ordinal: ordinal,
                title: "타이어",
                body: body,
                normalizedText: body
            )
        }
        var results = [DocumentSearchResult(chunk: chunk(body: body, ordinal: 0),
                                            score: 1, matchedTerms: [])]
        if let secondBody {
            results.append(DocumentSearchResult(chunk: chunk(body: secondBody, ordinal: 1),
                                                score: 1, matchedTerms: []))
        }
        return SearchRegressionResult(
            testCase: SearchRegressionCase(
                id: "synthetic",
                query: "타이어 공기압은 얼마야?",
                expectedTerms: expectedTerms,
                avoidTopResultTerms: avoidTopResultTerms,
                category: "synthetic",
                note: "synthetic"
            ),
            rewritePreview: QueryRewritePreview(
                originalQuery: "타이어 공기압은 얼마야?",
                normalizedQuery: "타이어 공기압",
                intentLabel: "synthetic",
                primaryTerms: ["타이어", "공기압"]
            ),
            results: results
        )
    }

    func testPunctuationOnlyExpectedTermDoesNotPass() {
        let result = makeResult(expectedTerms: ["!!!"])

        XCTAssertEqual(result.matchedExpectedTerms, [])
        XCTAssertFalse(result.didPass)
        XCTAssertEqual(result.statusLabel, "CHECK")
    }

    func testEmptyNormalizedAvoidTermDoesNotBlock() {
        let result = makeResult(expectedTerms: ["공기압"],
                                avoidTopResultTerms: ["!!!", "ㄱㄴ"])

        XCTAssertEqual(result.blockedTopResultTerms, [])
        XCTAssertTrue(result.didPass)
    }

    func testRealTermsStillMatchAndBlock() {
        let result = makeResult(expectedTerms: ["!!!", "공기압", "없는말"],
                                avoidTopResultTerms: ["타이어"])

        XCTAssertEqual(result.matchedExpectedTerms, ["공기압"])
        XCTAssertEqual(result.blockedTopResultTerms, ["타이어"])
        XCTAssertFalse(result.didPass)
    }

    /// A numeric term must not match inside a longer number, but a
    /// number glued to its unit still matches both parts.
    func testNumericTermDoesNotMatchLongerNumber() {
        XCTAssertEqual(
            makeResult(expectedTerms: ["350"], body: "충전 출력은 1350kw입니다.")
                .matchedExpectedTerms, [])
        XCTAssertEqual(
            makeResult(expectedTerms: ["350"], body: "충전 출력은 3500kw입니다.")
                .matchedExpectedTerms, [])
        XCTAssertEqual(
            makeResult(expectedTerms: ["350", "kw"], body: "충전 출력은 350kw입니다.")
                .matchedExpectedTerms, ["350", "kw"])
    }

    /// A Latin term must not match inside a longer Latin word, as an
    /// expected term or as an avoid term.
    func testLatinTermDoesNotMatchLongerWord() {
        XCTAssertEqual(
            makeResult(expectedTerms: ["wheel"], body: "wheelchair ramp")
                .matchedExpectedTerms, [])
        XCTAssertEqual(
            makeResult(expectedTerms: ["wheel"], body: "wheel alignment")
                .matchedExpectedTerms, ["wheel"])

        let gauge = makeResult(expectedTerms: ["공기압"], avoidTopResultTerms: ["psi"],
                               body: "공기압은 32psig입니다.")
        XCTAssertEqual(gauge.blockedTopResultTerms, [])
        XCTAssertTrue(gauge.didPass)

        let plain = makeResult(expectedTerms: ["공기압"], avoidTopResultTerms: ["psi"],
                               body: "공기압은 32psi입니다.")
        XCTAssertEqual(plain.blockedTopResultTerms, ["psi"])
        XCTAssertFalse(plain.didPass)
    }

    /// The verdict is computed once from each result's normalized
    /// text: an expected term may match a later result, an avoid
    /// term in a later result does not block, and repeated verdict
    /// reads agree.
    func testVerdictSpansResultsAndTopResultOnlyBlocks() {
        let result = makeResult(expectedTerms: ["충전"],
                                avoidTopResultTerms: ["충전"],
                                body: "타이어 공기압 안내입니다.",
                                secondBody: "충전 속도 안내입니다.")

        XCTAssertEqual(result.matchedExpectedTerms, ["충전"])
        XCTAssertEqual(result.blockedTopResultTerms, [])
        XCTAssertTrue(result.didPass)
        XCTAssertEqual(result.statusSummary, "기대 문맥 확인")
        XCTAssertTrue(result.didPass)
    }
}
