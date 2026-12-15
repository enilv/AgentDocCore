import XCTest
@testable import AgentDocCore

/// Expression candidates are generated during import, so a document with
/// very many distinct tokens must not grow the accumulator without bound,
/// and a non-positive limit must not trap in `prefix(_:)`.
final class ExpressionCandidateServiceTests: XCTestCase {
    private func chunk(body: String, ordinal: Int = 0) -> DocumentChunk {
        DocumentChunk(
            documentID: UUID(),
            documentTitle: "Synthetic reference",
            pageNumber: ordinal + 1,
            ordinal: ordinal,
            title: "Section",
            body: body,
            normalizedText: ""
        )
    }

    func testNonPositiveLimitReturnsNoCandidates() {
        let chunks = [chunk(body: "배터리 충전 시간 안내")]
        XCTAssertTrue(ExpressionCandidateService.generate(from: chunks, limit: 0).isEmpty)
        XCTAssertTrue(ExpressionCandidateService.generate(from: chunks, limit: -1).isEmpty)
    }

    func testDistinctCandidatesAreBounded() {
        // More distinct tokens than the accumulator bound, in one chunk.
        let tokens = (0..<(ExpressionCandidateService.maxCandidateCount + 1_000))
            .map { "term\($0)" }
        let candidates = ExpressionCandidateService.generate(
            from: [chunk(body: tokens.joined(separator: " "))],
            limit: .max
        )
        XCTAssertEqual(candidates.count, ExpressionCandidateService.maxCandidateCount)
    }

    func testKnownCandidateStillGainsFrequencyAfterBound() {
        let filler = (0..<(ExpressionCandidateService.maxCandidateCount + 100))
            .map { "term\($0)" }
            .joined(separator: " ")
        let candidates = ExpressionCandidateService.generate(
            from: [
                chunk(body: "alpha \(filler)", ordinal: 0),
                chunk(body: "alpha alpha alpha", ordinal: 1)
            ],
            limit: .max
        )
        XCTAssertEqual(candidates.count, ExpressionCandidateService.maxCandidateCount)
        XCTAssertEqual(candidates.first?.expression, "alpha")
        XCTAssertEqual(candidates.first?.frequency, 4)
    }

    func testShortBodyBoundariesAndSnippet() {
        let exact = String(repeating: "a", count: 220)
        XCTAssertEqual(chunk(body: exact).shortBody, exact)
        let over = String(repeating: "a", count: 221)
        XCTAssertEqual(chunk(body: over).shortBody, exact + "...")
        // A multi-scalar grapheme at the boundary counts once, as before.
        let grapheme = String(repeating: "a", count: 218) + "e\u{301}" + "b"
        XCTAssertEqual(chunk(body: grapheme).shortBody, grapheme)
        let candidates = ExpressionCandidateService.generate(
            from: [chunk(body: "battery " + String(repeating: "x", count: 300))],
            limit: 36
        )
        XCTAssertEqual(
            candidates.first { $0.expression == "battery" }?.exampleSnippet,
            String(("battery " + String(repeating: "x", count: 300)).prefix(220)) + "..."
        )
    }

    func testTitleTokensStillCollectedBeforeBodyTokens() {
        // Title and body are normalized separately now; a title-only
        // token must still become a candidate, and the phrase collector
        // must not invent a title-body phrase.
        let titled = DocumentChunk(
            documentID: UUID(),
            documentTitle: "Synthetic reference",
            pageNumber: 1,
            ordinal: 0,
            title: "warranty",
            body: "battery charging guide",
            normalizedText: ""
        )
        let candidates = ExpressionCandidateService.generate(from: [titled], limit: 36)
        XCTAssertTrue(candidates.contains { $0.expression == "warranty" })
        XCTAssertFalse(candidates.contains { $0.expression == "warranty battery" })
        XCTAssertTrue(candidates.contains { $0.expression == "battery charging" })
    }

    func testNumericAndEnglishCandidatesStillGenerated() {
        let candidates = ExpressionCandidateService.generate(
            from: [chunk(body: "battery pressure is 42 psi for the battery")],
            limit: 36
        )
        XCTAssertTrue(candidates.contains { $0.expression == "42 psi" && $0.kind == .numeric })
        XCTAssertTrue(candidates.contains { $0.expression == "battery" && $0.kind == .english })
    }

    func testOverlongNumericExpressionIsNotACandidate() {
        // Token and phrase candidates cap at 24 characters; a numeric
        // match at the cap is kept, and one past it is dropped whole
        // rather than stored at its full length or carved shorter.
        let atCap = String(repeating: "1", count: 20) + " psi"
        let kept = ExpressionCandidateService.generate(
            from: [chunk(body: "pressure \(atCap) noted")],
            limit: 36
        )
        XCTAssertTrue(kept.contains { $0.expression == atCap && $0.kind == .numeric })

        let overCap = String(repeating: "1", count: 21) + " psi"
        let dropped = ExpressionCandidateService.generate(
            from: [chunk(body: "pressure \(overCap) noted")],
            limit: 36
        )
        XCTAssertFalse(dropped.contains { $0.kind == .numeric })

        let huge = String(repeating: "7", count: 200) + " psi"
        let bounded = ExpressionCandidateService.generate(
            from: [chunk(body: "pressure \(huge) and 42 psi noted")],
            limit: 36
        )
        XCTAssertTrue(bounded.allSatisfy { $0.expression.count <= 24 })
        XCTAssertTrue(bounded.contains { $0.expression == "42 psi" && $0.kind == .numeric })
    }

    func testNumericCandidateIsNotCarvedFromALongerNumber() {
        // The bounded amount pattern must not read a tail value out of
        // a longer number, and the decimal pattern must not read the
        // fractional part as a whole value.
        let amount = ExpressionCandidateService.generate(
            from: [chunk(body: "가격은 123456 원 입니다")],
            limit: 36
        )
        XCTAssertFalse(amount.contains { $0.kind == .numeric })

        let fraction = ExpressionCandidateService.generate(
            from: [chunk(body: "gap is .5 mm wide")],
            limit: 36
        )
        XCTAssertFalse(fraction.contains { $0.kind == .numeric })

        let whole = ExpressionCandidateService.generate(
            from: [chunk(body: "가격은 3456 원 입니다")],
            limit: 36
        )
        XCTAssertTrue(whole.contains { $0.expression == "3456 원" && $0.kind == .numeric })
    }
}
