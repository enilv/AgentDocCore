import XCTest
@testable import AgentDocCore

/// Exact-evidence preparation used to filter the caller's whole chunk
/// list once per search result, so a scalar question cost
/// results x library. It now collects the referenced originals in one
/// pass, and rendering groups results by chunk ID once. These cases
/// pin the admission rules the lookup must preserve: exactly one
/// original per result, unrelated duplicates ignored, and every
/// rendered result copy matching the prepared source.
final class ExactEvidenceLookupTests: XCTestCase {
    private let query = "EV6의 전폭은 얼마인가요?"

    private func chunk(id: UUID = UUID(), body: String) -> DocumentChunk {
        DocumentChunk(
            id: id,
            documentID: UUID(),
            documentTitle: "차량 안내",
            pageNumber: 1,
            ordinal: 0,
            title: "제원",
            body: body,
            normalizedText: ""
        )
    }

    private func result(_ chunk: DocumentChunk) -> DocumentSearchResult {
        DocumentSearchResult(chunk: chunk, score: 10, matchedTerms: ["전폭"])
    }

    private func answer(
        results: [DocumentSearchResult],
        sourceChunks: [DocumentChunk],
        renderResults: [DocumentSearchResult]? = nil
    ) -> GroundedAnswer? {
        ExactEvidenceDelivery.prepare(
            query: query, results: results, sourceChunks: sourceChunks
        )?.render(query: query, results: renderResults ?? results)
    }

    func testUniqueOriginalAmongUnrelatedChunksIsGrounded() {
        let target = chunk(body: "EV6의 전폭은 1885mm이다")
        let unrelated = chunk(body: "다른 문서의 본문이다")
        // Duplicates of chunks no result references must not matter:
        // only the referenced original has to be unique.
        let sources = [unrelated, unrelated, target]
            + (0..<200).map { _ in chunk(body: "무관한 청크 본문이다") }

        let answer = answer(results: [result(target)], sourceChunks: sources)

        XCTAssertEqual(answer?.state, .grounded)
        XCTAssertTrue(answer?.summary.contains("1885mm") == true)
        XCTAssertEqual(answer?.snippets.count, 1)
    }

    func testDuplicatedOriginalIsRejected() {
        let target = chunk(body: "EV6의 전폭은 1885mm이다")

        let answer = answer(
            results: [result(target)], sourceChunks: [target, target]
        )

        XCTAssertEqual(answer?.state, .insufficientEvidence)
        XCTAssertTrue(answer?.snippets.isEmpty == true)
    }

    func testMissingOriginalIsRejected() {
        let target = chunk(body: "EV6의 전폭은 1885mm이다")
        let unrelated = chunk(body: "다른 문서의 본문이다")

        let answer = answer(
            results: [result(target)], sourceChunks: [unrelated]
        )

        XCTAssertEqual(answer?.state, .insufficientEvidence)
        XCTAssertTrue(answer?.snippets.isEmpty == true)
    }

    func testDuplicatedResultStillRenders() {
        let target = chunk(body: "EV6의 전폭은 1885mm이다")
        let duplicated = [result(target), result(target)]

        let answer = answer(results: duplicated, sourceChunks: [target])

        XCTAssertEqual(answer?.state, .grounded)
        XCTAssertTrue(answer?.summary.contains("1885mm") == true)
    }

    // The label/owner literal test ignores case and whitespace between
    // characters, but a letter or number glued to either side means the
    // phrase is part of a longer word, not the requested attribute.
    // A Korean particle attached after it stays a boundary.
    func testLiteralLabelBoundariesAndSpacing() {
        let spaced = chunk(body: "EV6의 배터리용량은 77kWh이다")
        let spacedAnswer = ExactEvidenceDelivery.prepare(
            query: "EV6의 배터리 용량은 얼마인가요?",
            results: [result(spaced)], sourceChunks: [spaced]
        )?.render(query: "EV6의 배터리 용량은 얼마인가요?", results: [result(spaced)])
        XCTAssertEqual(spacedAnswer?.state, .grounded)
        XCTAssertTrue(spacedAnswer?.summary.contains("77kWh") == true)

        let english = chunk(body: "EV6의 battery  capacity는 77kWh이다")
        let englishQuery = "EV6의 Battery Capacity는 얼마인가요?"
        let englishAnswer = ExactEvidenceDelivery.prepare(
            query: englishQuery, results: [result(english)], sourceChunks: [english]
        )?.render(query: englishQuery, results: [result(english)])
        XCTAssertEqual(englishAnswer?.state, .grounded)

        let plain = chunk(body: "EV6의 용량은 77kWh이다")
        // 용량 inside 고용량 or 용량값 is not the requested attribute.
        for gluedQuery in ["EV6의 고용량은 얼마인가요?", "EV6의 용량값은 얼마인가요?"] {
            XCTAssertNil(ExactEvidenceDelivery.prepare(
                query: gluedQuery, results: [result(plain)], sourceChunks: [plain]
            ), gluedQuery)
        }
        let plainQuery = "EV6의 용량은 얼마인가요?"
        let plainAnswer = ExactEvidenceDelivery.prepare(
            query: plainQuery, results: [result(plain)], sourceChunks: [plain]
        )?.render(query: plainQuery, results: [result(plain)])
        XCTAssertEqual(plainAnswer?.state, .grounded)
    }

    // A repetitive subject that almost matches repetitive body text
    // must stay a plain miss: the literal test is a linear scan, not a
    // whitespace-star regular expression over the subject.
    func testRepetitiveSubjectNearMissIsNotGrounded() {
        let subject = String(repeating: "가", count: 3_000) + "나"
        let body = "용량: 77\n" + String(repeating: "가 ", count: 10_000)
        let target = chunk(body: body)
        let longQuery = "\(subject)의 용량은 얼마인가요?"

        let answer = ExactEvidenceDelivery.prepare(
            query: longQuery, results: [result(target)], sourceChunks: [target]
        )?.render(query: longQuery, results: [result(target)])

        XCTAssertEqual(answer?.state, .insufficientEvidence)
    }

    func testTamperedDuplicateResultIsRejectedAtRender() {
        let target = chunk(body: "EV6의 전폭은 1885mm이다")
        var tampered = target
        tampered.body = "EV6의 전폭은 9999mm이다"

        let answer = answer(
            results: [result(target)],
            sourceChunks: [target],
            renderResults: [result(target), result(tampered)]
        )

        XCTAssertEqual(answer?.state, .insufficientEvidence)
        XCTAssertTrue(answer?.summary.contains("9999mm") == false)
    }
}
