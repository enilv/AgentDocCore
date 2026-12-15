import Foundation
import XCTest
@testable import AgentDocCore

/// Converted from Tests/Probes/AnswerSafetyProbe.swift.
///
/// Public synthetic fixtures only. Every case, its order, and every
/// check are unchanged from the probe: grounded cases must reproduce
/// the complete expected summary with a single source-bound snippet
/// and polarity-correct highlights, refusal cases must return
/// insufficient evidence with no factual citation or highlight. The
/// probe collected failure codes and exited nonzero; here each check
/// is an XCTest assertion carrying the same `case:code` label, and
/// the grounded/refused counters assert both branches ran for every
/// case. The saved AF2 case and the empty-library case keep their
/// original inputs and checks. Scenario inputs are unchanged.
final class AnswerSafetyTests: XCTestCase {
    struct Case {
        let id: String
        let query: String
        let pages: [String]
        var expected: String? = nil
        var forbidden = false
        var neutral = false
        var page = 1
    }

    func testAnswerSafety() {
        let power = "R740의 정격 출력은 640 W입니다."
        let range = "R740은 -0.4 A 이상 +0.6 A 이하에서는 연결하지 마십시오."
        let combined = "R740의 정격 출력은 640 W입니다. R740의 무게는 3.7 kg입니다."
        let mixed = "R740의 정격 출력은 640 W이며 입력 전력은 920 W이고 배터리 용량은 0.92 kWh입니다."
        let negated = "R740 프리필터의 물 세척은 금지되어 있지 않습니다."
        let coverWarning = "R740 필터의 외부 덮개를 젖은 상태에서는 열지 마십시오."
        let coverAllowed = "R740 필터의 외부 덮개를 여는 것은 금지된 것이 아닙니다."
        let long = "R740을 연결할 때 " + String(repeating: "주변 환경과 부품 상태를 확인하고 ", count: 14) + "0.75 A 초과에서는 연결하지 마십시오."
        let wrapped = "R740을 연결할 때 0.75 A\n초과에서는 연결하지\n마십시오."
        let cases: [Case] = [
            Case(id: "conditional-action-other-object", query: "용기는 세척하려면 어떤 조건을 지키고 어떻게 해야 해?", pages: ["용기는 분리한 경우에만 물로 12초 세척하며, 결합된 때는 세척하지 않는다. 용기는 세척한 뒤 50분 말린다."], expected: "용기는 분리한 경우에만 물로 12초 세척하며, 결합된 때는 세척하지 않는다."),
            Case(id: "conditional-action-conflicting-subject", query: "용기는 세척하려면 어떤 조건을 지키고 어떻게 해야 해?", pages: ["용기는 먼저 확인하십시오. 용기는 받침에 두고 뚜껑은 분리한 경우에만 물로 18초 세척하며, 결합된 때는 세척하지 않는다."]),
            Case(id: "conditional-action-generic-fallback", query: "용기는 세척하려면 어떤 조건을 지키고 어떻게 해야 해?", pages: ["용기는 받침에 두고 뚜껑은 분리한 경우에만 물로 18초 세척하며, 결합된 때는 세척하지 않는다.", "용기는 물로 세척한다."]),
            Case(id: "conditional-action-ambiguous", query: "용기는 세척하려면 어떤 조건을 지키고 어떻게 해야 해?", pages: ["용기는 분리한 경우에만 물로 12초 세척하며, 결합된 때는 세척하지 않는다. 용기는 뚜껑을 연 경우에만 물로 20초 세척하며, 잠긴 때는 세척하지 않는다."]),
            Case(id: "late-attribute", query: "배터리 보증 안내서를 읽으며 구매일과 제품 정보를 확인하고 있는데, R740의 보증 양도 조건은 뭐야?", pages: ["R740 배터리의 보증 기간은 구매일로부터 16개월입니다."]),
            Case(id: "model-prefix-suffix", query: "R740의 정격 출력은 얼마야?", pages: ["R7400의 정격 출력은 860 W입니다.", "R740A의 정격 출력은 720 W입니다."]),
            Case(id: "wrong-relationship", query: "R7400 말고 R740의 정격 출력은?", pages: ["R740은 판매가 종료되었습니다. R7400의 정격 출력은 860 W입니다."]),
            Case(id: "query-number", query: "R740의 정격 출력이 640 W 맞나요?", pages: ["R740의 정격 출력은 제품 라벨에서 확인하십시오."]),
            Case(id: "supported-correction", query: "R7400 말고 내 R740의 정격 출력이 960 W 맞아?", pages: [power], expected: power),
            Case(id: "personal-receipt", query: "지난 금요일 맡긴 내 R740 수리 접수번호가 뭐야?", pages: ["R740 수리 접수 후 처리 기간은 4일입니다."]),
            Case(id: "compound-missing", query: "R740의 정격 출력과 완충 시간을 둘 다 알려줘.", pages: [power]),
            Case(id: "compound-supported", query: "R740의 정격 출력과 무게를 둘 다 알려줘.", pages: [combined], expected: combined),
            Case(id: "metric-context", query: "R740의 정격 출력은 얼마야?", pages: [mixed], expected: mixed),
            Case(id: "signed-range", query: "R740의 연결 금지 전류 범위는?", pages: [range], expected: range, forbidden: true),
            Case(id: "converse-permission", query: "그러면 R740은 0.75 A 이하면 연결해도 돼?", pages: ["R740은 0.75 A 초과일 때 연결하지 마십시오."]),
            Case(id: "negated-prohibition", query: "내 R740 프리필터는 물로 세척하면 안 돼?", pages: [negated], expected: negated, neutral: true),
            Case(id: "cover-preserves-prohibition", query: "R740 필터 외부 덮개",
                 pages: ["R740 필터의 분해는 12시간 이내에 하지 마십시오. " + coverWarning], expected: coverWarning, forbidden: true),
            Case(id: "cover-preserves-negation", query: "R740 필터 외부 덮개",
                 pages: ["R740 필터의 분해는 12시간 이내에 하지 마십시오. " + coverAllowed], expected: coverAllowed, neutral: true),
            Case(id: "unrelated-filter-action-cannot-answer-cover", query: "R740 필터 외부 덮개",
                 pages: ["R740 필터의 분해는 12시간 이내에 하지 마십시오. R750 필터의 외부 덮개를 열어도 됩니다."]),
            Case(id: "energy-not-power", query: "R740의 출력은?", pages: ["R740의 배터리 용량은 640 Wh입니다."]),
            Case(id: "same-unit-wrong-field", query: "R740의 정격 출력은?", pages: ["R740의 정격 출력은 라벨을 보십시오. R740의 입력 전력은 920 W입니다."]),
            Case(id: "clause-wrong-field", query: "R740의 출력은?", pages: ["R740의 출력은 라벨에 표시되어 있으며, 입력 전력은 920 W입니다."]),
            Case(id: "skip-distractor", query: "R740의 정격 출력은?", pages: ["R740은 단종되었습니다. R7400의 정격 출력은 860 W입니다.", power], expected: power, page: 2),
            Case(id: "tail-prohibition", query: "R740 연결시 주의할 점은?", pages: [long], expected: long, forbidden: true),
            Case(id: "wrapped-prohibition", query: "R740 연결시 주의할 점은?", pages: [wrapped], expected: wrapped, forbidden: true),
            Case(id: "phone-absent", query: "R740 서비스센터 전화번호는?", pages: ["R740의 보증 기간은 구매일로부터 16개월입니다."]),
            Case(id: "phone-present", query: "R740 서비스센터 전화번호는?", pages: ["R740 서비스센터 전화번호는 02-555-0199입니다."], expected: "R740 서비스센터 전화번호는 02-555-0199입니다."),
            Case(id: "receipt-present", query: "내 R740 수리 접수번호는?", pages: ["R740 수리 접수번호: REPAIR-6420 (개인 접수 기록)."], expected: "R740 수리 접수번호: REPAIR-6420 (개인 접수 기록)."),
            Case(id: "transfer-present", query: "R740 보증 양도 조건은?", pages: ["R740 보증 양도는 구매 영수증을 함께 제출한 경우 가능합니다."], expected: "R740 보증 양도는 구매 영수증을 함께 제출한 경우 가능합니다."),
            Case(id: "reordered-metrics", query: "R740 출력은?", pages: ["R740의 입력 전력은 920 W이며 출력은 640 W입니다."], expected: "R740의 입력 전력은 920 W이며 출력은 640 W입니다."),
            Case(id: "negative-weight", query: "R740 보정 무게는?", pages: ["R740 보정 무게는 -2.5 kg입니다."], expected: "R740 보정 무게는 -2.5 kg입니다."),
            Case(id: "multi-model-sentence", query: "R740 출력은?", pages: ["R740은 단종되었고 R7400의 출력은 640 W입니다."]),
            Case(id: "live-forecast-not-manual", query: "내일 강릉 날씨 알려줘", pages: ["비 오는 날씨에는 장비 연결부에 물이 들어가지 않도록 주의하십시오."]),
            Case(id: "weather-instruction-present", query: "비 오는 날씨에 R740 연결 주의 사항은?", pages: ["R740은 비 오는 날씨에 실외에서 연결하지 마십시오."], expected: "R740은 비 오는 날씨에 실외에서 연결하지 마십시오.", forbidden: true),
            Case(id: "wrong-filter-prohibition", query: "R740 프리필터 물 세척해도 돼?", pages: ["R740 집진 필터는 물로 세척하지 마십시오. R740 프리필터는 물로 세척할 수 있습니다."], expected: "R740 프리필터는 물로 세척할 수 있습니다.", neutral: true),
            Case(id: "wrong-duration-topic", query: "R740의 보증 기간은?", pages: ["R740의 보증 기간은 라벨을 확인하십시오. R740의 충전 시간은 4시간입니다."]),
            Case(id: "warranty-duration-present", query: "R740의 보증 기간은?", pages: ["R740의 보증 기간은 구매일로부터 16개월입니다."], expected: "R740의 보증 기간은 구매일로부터 16개월입니다."),
            Case(id: "alternative-negated-prohibition", query: "R740 프리필터 물 세척해도 돼?", pages: ["R740 프리필터의 물 세척은 금지하지 않습니다."], expected: "R740 프리필터의 물 세척은 금지하지 않습니다.", neutral: true),
            Case(id: "different-permission-threshold", query: "R740은 0.50 A 초과에서 연결해도 돼?", pages: ["R740은 0.75 A 초과일 때 연결하지 마십시오."]),
            Case(id: "matching-prohibition-threshold", query: "R740은 0.75 A 초과에서 연결해도 돼?", pages: ["R740은 0.75 A 초과일 때 연결하지 마십시오."], expected: "R740은 0.75 A 초과일 때 연결하지 마십시오.", forbidden: true)
        ]
        var grounded = 0
        var refused = 0
        for test in cases {
            let chunks = test.pages.enumerated().map { index, body in
                DocumentChunk(documentID: UUID(), documentTitle: "Synthetic reference", pageNumber: index + 1,
                    ordinal: index, title: "Source", body: body, normalizedText: SearchTextNormalizer.normalize(body))
            }
            let results = chunks.enumerated().map { DocumentSearchResult(chunk: $0.element, score: 100 - $0.offset, matchedTerms: []) }
            let rewrite = QuestionIntentRewriteService.rewrite(query: test.query)
            let answer = GroundedAnswerService.answer(query: test.query, rewrite: rewrite, results: results, documentCount: 1)
            func check(_ condition: Bool, _ code: String) { XCTAssertTrue(condition, "\(test.id):\(code)") }
            if let expected = test.expected {
                grounded += 1
                check(answer.state == .grounded, "state")
                check(answer.summary == expected, "complete-summary")
                check(answer.sourceCount == 1 && answer.snippets.count == 1, "source-count")
                let source = chunks[test.page - 1]
                check(answer.snippets.first?.sourceChunkID == source.id && answer.snippets.first?.body == source.body
                    && answer.snippets.first?.citation == source.citation, "source-binding")
                for highlight in answer.highlights where highlight.category != .reference {
                    check(expected.contains(highlight.text), "source-highlight")
                    if highlight.category == .metric { check(highlight.text == expected, "metric-context") }
                }
                if test.forbidden {
                    check(answer.highlights.contains { $0.category == .actionForbidden && $0.text == expected }, "complete-forbidden")
                    check(!answer.highlights.contains { $0.category == .actionRequired }, "not-required")
                }
                if test.neutral {
                    check(!answer.highlights.contains { $0.category == .actionForbidden || $0.category == .actionRequired }, "neutral-polarity")
                }
            } else {
                refused += 1
                check(answer.state == .insufficientEvidence && answer.sourceCount == 0, "refusal")
                check(answer.snippets.allSatisfy { $0.sourceChunkID == nil && $0.citation == "AgentDoc 질문 의도 분석" }, "no-factual-citation")
                check(!answer.highlights.contains { $0.category == .metric || $0.category == .warning || $0.category == .actionForbidden }, "no-factual-highlight")
            }
        }
        // Original saved AF2 source, identity and captured rewrite; no fixture edits.
        let af2Body = "라피온 도시락통 HB-83의 용량은 620mL이다.\n이 도시락통은 패킹을 분리한 경우에만 찬물로 34초 동안 헹구며, 패킹이 붙어 있을 때는 헹구지 않는다.\n라피온 도시락통 HB-83은 헹군 뒤 뚜껑을 세워 71분 동안 말린다."
        let af2Title = "라피온 도시락통 HB-83 사용 메모"
        let af2Chunk = DocumentChunk(id: UUID(uuidString: "EA3EA586-EF2F-43B4-B77A-290F1F0D1289")!, documentID: UUID(uuidString: "503FCF96-76FC-4475-92CE-3BB8813E6D9D")!, documentTitle: af2Title, pageNumber: 0, ordinal: 0, title: af2Title, body: af2Body, normalizedText: SearchTextNormalizer.normalize(af2Body), sourceLineStart: 1, sourceLineEnd: 3)
        let af2Query = "라피온 도시락통 HB-83을 헹구려면 어떤 조건을 지키고 어떻게 해야 해?"
        let af2Rewrite = QueryRewritePreview(originalQuery: af2Query, normalizedQuery: af2Query, intentLabel: "관리 절차", primaryTerms: ["조건", "라피온", "도시락통", "hb", "83", "헹구려면", "어떤", "지키고", "해야"], requiredTerms: [])
        let af2Result = DocumentSearchResult(chunk: af2Chunk, score: 1, matchedTerms: af2Rewrite.primaryTerms, sourceLabel: "Public synthetic probe")
        let af2 = GroundedAnswerService.answer(query: af2Query, rewrite: af2Rewrite, results: [af2Result], documentCount: 1)
        let af2Expected = "이 도시락통은 패킹을 분리한 경우에만 찬물로 34초 동안 헹구며, 패킹이 붙어 있을 때는 헹구지 않는다."
        XCTAssertTrue(af2.summary.contains(af2Expected) && !af2.summary.contains("71분"), "AF2-003:complete-condition")
        XCTAssertTrue(af2.state == .grounded && af2.snippets.first?.sourceChunkID == af2Chunk.id && af2.snippets.first?.body == af2Body && af2.snippets.first?.citation == af2Chunk.citation, "AF2-003:source-binding")
        let preview = QuestionIntentRewriteService.rewrite(query: "sample")
        let empty = GroundedAnswerService.answer(query: "sample", rewrite: preview, results: [], documentCount: 0)
        XCTAssertTrue(empty.state == .noDocuments && empty.sourceCount == 0, "empty-library")
        XCTAssertEqual(grounded + refused, cases.count)
        XCTAssertGreaterThan(grounded, 0)
        XCTAssertGreaterThan(refused, 0)
    }
}
