import XCTest
@testable import AgentDocCore

/// Normalization is a single scalar pass now instead of two
/// regular-expression replacements plus a trim. These cases pin the
/// old output exactly, including the edges a rewrite is most likely
/// to drift on: separator runs, Hangul range boundaries, and
/// lowercasing that expands or folds into ASCII.
final class SearchTextNormalizerTests: XCTestCase {
    private func normalize(_ text: String) -> String {
        SearchTextNormalizer.normalize(text)
    }

    func testKeepsASCIIAndHangulLowercased() {
        XCTAssertEqual(normalize("EV6 충전 Speed 350kW"), "ev6 충전 speed 350kw")
        XCTAssertEqual(normalize("가힣"), "가힣")
    }

    func testSeparatorRunsCollapseAndTrim() {
        XCTAssertEqual(normalize("  타이어---공기압!!  32.5 psi\n"), "타이어 공기압 32 5 psi")
        XCTAssertEqual(normalize("a_b\tc\u{00A0}d"), "a b c d")
        XCTAssertEqual(normalize(""), "")
        XCTAssertEqual(normalize("!!! \t\n"), "")
    }

    func testNonSyllableKoreanAndFullWidthAreSeparators() {
        // Compatibility jamo are outside U+AC00...U+D7A3.
        XCTAssertEqual(normalize("ㄱㄴ 타이어"), "타이어")
        XCTAssertEqual(normalize("ＡＢＣ１２３ abc"), "abc")
        XCTAssertEqual(normalize("a\u{D7A4}b"), "a b")
    }

    func testLowercasingExpansionsMatchRegexForm() {
        // Dotted capital I lowercases to "i" plus a combining dot;
        // the dot is a separator, the "i" is kept.
        XCTAssertEqual(normalize("\u{0130}STANBUL"), "i stanbul")
        // The Kelvin sign lowercases to ASCII "k".
        XCTAssertEqual(normalize("300\u{212A}"), "300k")
        XCTAssertEqual(normalize("Straße"), "stra e")
    }

    func testNormalizedSearchTextLowercasesFieldsInPlace() {
        // Fields are lowercased into the result instead of joining a
        // copy first; the separator spaces and each field's own
        // lowercasing must survive, including a word-final sigma at
        // a field's end and the dotted capital I expansion.
        let chunk = DocumentChunk(
            documentID: UUID(), documentTitle: "\u{039F}\u{03A3}",
            pageNumber: 1, ordinal: 0, title: "\u{0130}STANBUL",
            body: "EV6 \u{03A3}\u{039F}\u{03A3}", normalizedText: "")
        XCTAssertEqual(
            SearchTextNormalizer.normalizedSearchText(for: chunk),
            "\u{03BF}\u{03C2} i\u{0307}stanbul ev6 \u{03C3}\u{03BF}\u{03C2} ")
        let empty = DocumentChunk(
            documentID: UUID(), documentTitle: "", pageNumber: 1,
            ordinal: 0, title: "", body: "", normalizedText: "")
        XCTAssertEqual(SearchTextNormalizer.normalizedSearchText(for: empty), "   ")
    }

    func testEmojiAndCombiningMarksAreSeparators() {
        XCTAssertEqual(normalize("충전⚡️속도"), "충전 속도")
        XCTAssertEqual(normalize("cafe\u{0301} 메뉴"), "cafe 메뉴")
    }
}
