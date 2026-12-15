import XCTest
@testable import AgentDocCore

/// The Foundation Models backend may only rephrase an admitted answer.
/// Session instructions alone do not stop it from inventing a number, so
/// `ModelSummaryValidator` accepts a rephrasing only when every digit
/// token in it already appears in the question or an admitted passage;
/// otherwise the rule-based summary is kept with its citations.
final class ModelSummaryValidatorTests: XCTestCase {
    private let passages = [
        "보증 기간은 구매일로부터 2년이며, 배터리 용량은 5,000mAh입니다.",
        "충전은 50%까지 30분이 걸립니다."
    ]

    func testGroundedSummaryIsAccepted() {
        let summary = ModelSummaryValidator.validatedSummary(
            "  보증 기간은 2년이고 충전은 50%까지 30분이 걸립니다.  ",
            query: "보증 기간은 몇 년인가요?",
            passages: passages
        )
        XCTAssertEqual(summary, "보증 기간은 2년이고 충전은 50%까지 30분이 걸립니다.")
    }

    func testInventedNumberIsRejected() {
        XCTAssertNil(ModelSummaryValidator.validatedSummary(
            "보증 기간은 3년입니다.",
            query: "보증 기간은 몇 년인가요?",
            passages: passages
        ))
    }

    func testNumberFromQuestionIsAccepted() {
        XCTAssertNotNil(ModelSummaryValidator.validatedSummary(
            "문의하신 2026년 모델도 보증 기간은 2년입니다.",
            query: "2026년 모델의 보증 기간은 몇 년인가요?",
            passages: passages
        ))
    }

    func testGroupingAndFullWidthFormsMatch() {
        XCTAssertNotNil(ModelSummaryValidator.validatedSummary(
            "배터리 용량은 5000mAh입니다.",
            query: "배터리 용량은?",
            passages: passages
        ))
        XCTAssertNotNil(ModelSummaryValidator.validatedSummary(
            "보증 기간은 ２년입니다.",
            query: "보증 기간은 몇 년인가요?",
            passages: passages
        ))
    }

    func testPercentAndDecimalForms() {
        XCTAssertNotNil(ModelSummaryValidator.validatedSummary(
            "충전은 50퍼센트까지 30분이 걸립니다.",
            query: "충전 시간은?",
            passages: passages
        ))
        // A decimal that differs from the passage form falls back rather
        // than guessing equivalence.
        XCTAssertNil(ModelSummaryValidator.validatedSummary(
            "충전은 50.0%까지 걸립니다.",
            query: "충전 시간은?",
            passages: passages
        ))
    }

    func testEmptyAndOversizedSummariesAreRejected() {
        XCTAssertNil(ModelSummaryValidator.validatedSummary(
            "   ",
            query: "보증 기간은 몇 년인가요?",
            passages: passages
        ))
        XCTAssertNil(ModelSummaryValidator.validatedSummary(
            String(repeating: "가", count: ModelSummaryValidator.maxSummaryCharacters + 1),
            query: "보증 기간은 몇 년인가요?",
            passages: passages
        ))
    }

    func testSummaryLengthCapMeasuresTheTrimmedForm() {
        // The cap is decided from a bounded prefix of the trimmed
        // form, so padding neither counts toward it nor rescues a
        // form that passes it, and a whitespace-only candidate of
        // any length has nothing readable to accept.
        let atCap = String(repeating: "가", count: ModelSummaryValidator.maxSummaryCharacters)
        XCTAssertEqual(
            ModelSummaryValidator.validatedSummary(
                "  \(atCap)\n", query: "질문", passages: passages
            ),
            atCap
        )
        XCTAssertNil(ModelSummaryValidator.validatedSummary(
            "\(atCap) 가", query: "질문", passages: passages
        ))
        XCTAssertNil(ModelSummaryValidator.validatedSummary(
            String(repeating: " ", count: 100_000),
            query: "질문", passages: passages
        ))
        XCTAssertEqual(
            ModelSummaryValidator.validatedSummary(
                String(repeating: " ", count: 100_000) + "보증 기간은 2년입니다.",
                query: "보증 기간은 몇 년인가요?", passages: passages
            ),
            "보증 기간은 2년입니다."
        )
    }

    func testSummaryWithoutNumbersIsAccepted() {
        XCTAssertNotNil(ModelSummaryValidator.validatedSummary(
            "보증 기간은 구매일로부터 정해진 기간 동안 적용됩니다.",
            query: "보증 기간은 몇 년인가요?",
            passages: passages
        ))
    }

    func testSignAndLeadingDecimalArePartOfTheNumber() {
        // A sign flip or a tenfold decimal shift must not borrow the
        // grounding of the unsigned / integer form in the passage.
        for summary in ["보증 기간은 -2년입니다.", "보증 기간은 +2년입니다.",
                        "충전은 .50까지 걸립니다."] {
            XCTAssertNil(ModelSummaryValidator.validatedSummary(
                summary,
                query: "보증 기간은 몇 년인가요?",
                passages: passages
            ), summary)
        }
        // The same signed form written in a passage still matches.
        XCTAssertNotNil(ModelSummaryValidator.validatedSummary(
            "동작 온도는 -20도까지입니다.",
            query: "동작 온도는?",
            passages: ["동작 온도는 -20도에서 50도까지입니다."]
        ))
    }

    func testFractionAndTimeSeparatorsArePartOfTheNumber() {
        // Parts grounded separately do not ground an invented
        // fraction or time built from them.
        XCTAssertNil(ModelSummaryValidator.validatedSummary(
            "보증 기간은 2/30년입니다.",
            query: "보증 기간은 몇 년인가요?",
            passages: passages
        ))
        XCTAssertNil(ModelSummaryValidator.validatedSummary(
            "충전은 2:30에 끝납니다.",
            query: "충전 시간은?",
            passages: passages
        ))
        XCTAssertNotNil(ModelSummaryValidator.validatedSummary(
            "충전은 2:30에 끝납니다.",
            query: "충전 시간은?",
            passages: ["충전은 2:30에 끝납니다."]
        ))
    }

    func testDisplayControlsAreRejected() {
        // Grounded numbers do not make a summary safe to render if
        // invisible controls can reorder or hide its text: right-to-left
        // override, a directional isolate, an escape control, a tag
        // character, and an internal BOM all fall back.
        for summary in ["보증 기간은 \u{202E}년2\u{202C}입니다.",
                        "보증 기간은 \u{2066}2년\u{2069}입니다.",
                        "보증 기간은 2년입니다.\u{1B}[31m",
                        "보증 기간은 2년입니다.\u{E0061}",
                        "보증 기간은\u{FEFF} 2년입니다."] {
            XCTAssertNil(ModelSummaryValidator.validatedSummary(
                summary,
                query: "보증 기간은 몇 년인가요?",
                passages: passages
            ), summary)
        }
        // Newlines and tabs a multi-line summary may carry stay allowed.
        XCTAssertNotNil(ModelSummaryValidator.validatedSummary(
            "보증 기간은 2년입니다.\n\t충전은 30분이 걸립니다.",
            query: "보증 기간은 몇 년인가요?",
            passages: passages
        ))
    }

    func testPrecomputedGroundedTokensMatchPerCallValidation() {
        // The streaming backend validates every partial against one
        // precomputed grounded set; it must admit and reject exactly
        // what the per-call form does, display controls included.
        let query = "2026년 모델의 보증 기간은 몇 년인가요?"
        let grounded = ModelSummaryValidator.groundedTokens(
            query: query, passages: passages
        )
        XCTAssertTrue(grounded.isSuperset(of: ["2026", "2", "5000", "50", "30"]))
        for summary in ["보증 기간은 2년이고 충전은 50%까지 30분이 걸립니다.",
                        "보증 기간은 3년입니다.",
                        "보증 기간은 \u{202E}년2\u{202C}입니다.",
                        "   "] {
            XCTAssertEqual(
                ModelSummaryValidator.validatedSummary(summary, groundedTokens: grounded),
                ModelSummaryValidator.validatedSummary(
                    summary, query: query, passages: passages
                ),
                summary
            )
        }
    }

    func testUnsupportedNumericCharactersAreRejected() {
        // Digits the tokenizer does not canonicalize would otherwise
        // be skipped, so an invented number in such a form would pass
        // with no token to check: Arabic-Indic digit, superscript,
        // and Roman numeral forms of an ungrounded value.
        for summary in ["보증 기간은 \u{663}년입니다.",
                        "보증 기간은 \u{B3}년입니다.",
                        "보증 기간은 \u{2162}년입니다."] {
            XCTAssertNil(ModelSummaryValidator.validatedSummary(
                summary,
                query: "보증 기간은 몇 년인가요?",
                passages: passages
            ), summary)
        }
    }
}
