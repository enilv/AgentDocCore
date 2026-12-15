import XCTest
@testable import AgentDocCore

/// The public preview initializer used to store every list it was
/// handed. Search tests each expanded/model/required/avoid term
/// against every chunk, builds the FTS match query from the expanded
/// terms, and looks each expanded term up in the
/// attribute/primary/surface lists, so one oversized host-supplied
/// list made every question quadratic in its length. The initializer
/// now holds a preview to the bounds the rewrite itself produces,
/// drops any single term past 64 characters whole, and clamps the
/// confidence percent it renders.
final class QueryRewritePreviewTests: XCTestCase {
    private func terms(_ prefix: String, _ count: Int) -> [String] {
        (0..<count).map { "\(prefix)\($0)" }
    }

    func testOversizedTermListsAreCappedInOrder() {
        let preview = QueryRewritePreview(
            originalQuery: "질문",
            normalizedQuery: "질문",
            intentLabel: "일반",
            primaryTerms: terms("primary", 40),
            expandedTerms: terms("expanded", 60),
            requiredTerms: terms("required", 30),
            avoidTerms: terms("avoid", 30),
            detectedSignals: terms("signal", 20),
            backgroundText: terms("background", 40),
            excludedTerms: terms("excluded", 40),
            attributeTerms: terms("attribute", 40),
            surfaceTerms: terms("surface", 40),
            modelTerms: terms("model", 40)
        )

        XCTAssertEqual(preview.primaryTerms, terms("primary", 16))
        XCTAssertEqual(preview.expandedTerms, terms("expanded", 28))
        XCTAssertEqual(preview.requiredTerms, terms("required", 10))
        XCTAssertEqual(preview.avoidTerms, terms("avoid", 8))
        XCTAssertEqual(preview.detectedSignals, terms("signal", 6))
        XCTAssertEqual(preview.backgroundText, terms("background", 16))
        XCTAssertEqual(preview.excludedTerms, terms("excluded", 16))
        XCTAssertEqual(preview.attributeTerms, terms("attribute", 16))
        XCTAssertEqual(preview.surfaceTerms, terms("surface", 16))
        XCTAssertEqual(preview.modelTerms, terms("model", 16))
    }

    func testListsWithinBoundsAreUnchanged() {
        let preview = QueryRewritePreview(
            originalQuery: "타이어 공기압",
            normalizedQuery: "타이어 공기압",
            intentLabel: "규격",
            primaryTerms: ["타이어", "공기압"],
            expandedTerms: ["타이어", "공기압", "압력"],
            requiredTerms: ["공기압"],
            avoidTerms: ["충전"],
            detectedSignals: ["수치/단위"],
            confidencePercent: 82,
            modelTerms: ["ev6"]
        )

        XCTAssertEqual(preview.primaryTerms, ["타이어", "공기압"])
        XCTAssertEqual(preview.expandedTerms, ["타이어", "공기압", "압력"])
        XCTAssertEqual(preview.requiredTerms, ["공기압"])
        XCTAssertEqual(preview.avoidTerms, ["충전"])
        XCTAssertEqual(preview.detectedSignals, ["수치/단위"])
        XCTAssertEqual(preview.modelTerms, ["ev6"])
        XCTAssertEqual(preview.confidencePercent, 82)
        XCTAssertEqual(preview.confidenceLabel, "82%")
    }

    func testEmptyExpandedTermsFallBackToCappedPrimaryTerms() {
        let preview = QueryRewritePreview(
            originalQuery: "질문",
            normalizedQuery: "질문",
            intentLabel: "일반",
            primaryTerms: terms("primary", 40)
        )

        XCTAssertEqual(preview.expandedTerms, terms("primary", 16))
    }

    func testOverlongTermsAreDroppedWholeFromEveryList() {
        let atBound = String(repeating: "a", count: 64)
        let overlong = String(repeating: "b", count: 65)
        let huge = String(repeating: "c", count: 10_000)
        let preview = QueryRewritePreview(
            originalQuery: "질문",
            normalizedQuery: "질문",
            intentLabel: "일반",
            primaryTerms: [atBound, overlong, "타이어"],
            expandedTerms: [overlong, atBound, huge, "공기압"],
            requiredTerms: [huge, "공기압"],
            avoidTerms: [overlong, "충전"],
            detectedSignals: [huge, "수치/단위"],
            backgroundText: [overlong, "며칠 동안 세워 뒀다가"],
            excludedTerms: [huge, "타이어 말고"],
            attributeTerms: [overlong, "공기압"],
            surfaceTerms: [huge, "ev6"],
            modelTerms: [overlong, "ev6"]
        )

        XCTAssertEqual(preview.primaryTerms, [atBound, "타이어"])
        XCTAssertEqual(preview.expandedTerms, [atBound, "공기압"])
        XCTAssertEqual(preview.requiredTerms, ["공기압"])
        XCTAssertEqual(preview.avoidTerms, ["충전"])
        XCTAssertEqual(preview.detectedSignals, ["수치/단위"])
        XCTAssertEqual(preview.backgroundText, ["며칠 동안 세워 뒀다가"])
        XCTAssertEqual(preview.excludedTerms, ["타이어 말고"])
        XCTAssertEqual(preview.attributeTerms, ["공기압"])
        XCTAssertEqual(preview.surfaceTerms, ["ev6"])
        XCTAssertEqual(preview.modelTerms, ["ev6"])
    }

    func testCountCapAppliesBeforeLengthFilter() {
        // The initializer must not scan past the count cap looking
        // for replacements: a dropped overlong term inside the cap
        // is not backfilled by a valid term beyond it.
        let overlong = String(repeating: "b", count: 65)
        let preview = QueryRewritePreview(
            originalQuery: "질문",
            normalizedQuery: "질문",
            intentLabel: "일반",
            primaryTerms: [overlong] + terms("primary", 16)
        )

        XCTAssertEqual(preview.primaryTerms, terms("primary", 15))
        XCTAssertEqual(preview.expandedTerms, terms("primary", 15))
    }

    func testAllOverlongExpandedTermsFallBackToPrimaryTerms() {
        let overlong = String(repeating: "b", count: 65)
        let preview = QueryRewritePreview(
            originalQuery: "타이어 공기압",
            normalizedQuery: "타이어 공기압",
            intentLabel: "규격",
            primaryTerms: ["타이어", "공기압"],
            expandedTerms: [overlong]
        )

        XCTAssertEqual(preview.expandedTerms, ["타이어", "공기압"])
    }

    func testConfidencePercentIsClamped() {
        func confidence(_ percent: Int) -> QueryRewritePreview {
            QueryRewritePreview(
                originalQuery: "질문",
                normalizedQuery: "질문",
                intentLabel: "일반",
                primaryTerms: ["질문"],
                confidencePercent: percent
            )
        }

        XCTAssertEqual(confidence(-5).confidencePercent, 0)
        XCTAssertEqual(confidence(-5).confidenceLabel, "0%")
        XCTAssertEqual(confidence(0).confidencePercent, 0)
        XCTAssertEqual(confidence(100).confidencePercent, 100)
        XCTAssertEqual(confidence(250).confidencePercent, 100)
        XCTAssertEqual(confidence(250).confidenceLabel, "100%")
    }
}
