import XCTest
@testable import AgentDocCore

/// PDF chunk extraction used to split a whole page into chunks and
/// only then apply the import cap, so one dense page materialized
/// every chunk it could produce. The split now takes the remaining
/// capacity as a limit and stops there. These cases pin that a
/// limited split is exactly the prefix of the unlimited one, across
/// paragraph packing, long-paragraph word splitting, and a single
/// word longer than a chunk.
final class DocumentImportChunkLimitTests: XCTestCase {
    private func split(_ text: String, limit: Int = .max) -> [String] {
        DocumentImportService.splitIntoChunks(text, maxCharacters: 24, limit: limit)
    }

    func testLimitedSplitIsPrefixOfUnlimited() {
        let text = """
        first paragraph here
        second paragraph follows it
        a much longer paragraph with several words to split apart
        short
        """
        let unlimited = split(text)
        XCTAssertGreaterThan(unlimited.count, 3)
        for limit in [0, 1, 2, 3, unlimited.count, unlimited.count + 5] {
            XCTAssertEqual(split(text, limit: limit), Array(unlimited.prefix(limit)))
        }
    }

    func testLimitStopsInsideLongParagraph() {
        let text = "alpha bravo charlie delta echo foxtrot golf hotel india juliet"
        let unlimited = split(text)
        XCTAssertGreaterThan(unlimited.count, 2)
        XCTAssertEqual(split(text, limit: 2), Array(unlimited.prefix(2)))
    }

    func testLimitStopsInsideOversizedWord() {
        let text = String(repeating: "x", count: 100)
        XCTAssertEqual(split(text).count, 5)
        XCTAssertEqual(split(text, limit: 2), [
            String(repeating: "x", count: 24),
            String(repeating: "x", count: 24),
        ])
    }

    func testZeroOrNegativeLimitProducesNothing() {
        XCTAssertEqual(split("some text that would chunk", limit: 0), [])
        XCTAssertEqual(split("some text that would chunk", limit: -1), [])
    }

    func testChunkPayloadNormalizationUsesSharedNormalizer() {
        // The PDF path carried its own regex copy of the shared
        // normalization; the payload must match SearchTextNormalizer
        // exactly, including separator runs and lowercasing.
        let chunks = DocumentImportService.chunks(
            onPage: "EV6 충전---Speed!! 350kW 충전 속도를 확인하는 문장입니다",
            pageNumber: 1, startingOrdinal: 0
        )
        XCTAssertEqual(chunks.count, 1)
        XCTAssertEqual(
            chunks.first?.normalizedText,
            SearchTextNormalizer.normalize(chunks.first?.body ?? "")
        )
        XCTAssertTrue(chunks.first?.normalizedText.hasPrefix("ev6 충전 speed 350kw") == true)
    }
}
