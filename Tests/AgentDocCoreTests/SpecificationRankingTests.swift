import XCTest
@testable import AgentDocCore

/// Converted from Tests/Probes/SpecificationRankingProbe.swift.
final class SpecificationRankingTests: XCTestCase {
    // MainActor: DocumentSearchService.search shares the MainActor-isolated
    // cached corpus statistics.
    @MainActor func testSpecificationRanking() {
        let checks: [(String, String, Bool)] = [
            ("정격 출력", "정격 출력은 640 W입니다.", true),
            ("정격 출력", "정격 출력은 라벨을 보십시오. 입력 전력은 640 W입니다.", false),
            ("정격 출력", "배터리 용량은 640 Wh입니다.", false),
            ("정격 출력", "정격 출력은 640 Wh입니다.", false),
            ("제품 무게", "무게\n3.7 kg", true),
            ("제품 너비", "너비\n440 mm", true),
            ("제품 높이", "높이는 440 mm입니다.", true),
            ("제품 높이", "높이는 별도 표시합니다. 포장 폭은 440 mm입니다.", false),
            ("필터 규격", "필터 규격\n크기 240 mm", true),
            ("타이어 규격", "타이어 규격\n265/55 R20", true),
            ("공기압", "추천 공기압 kPa (psi)\n280(41)", true),
            ("압력", "압력 게이지를 확인하십시오.", false),
            ("출력 주의 사항", "출력은 640 W입니다.", false),
            ("압력이 높을 때 연결해도 돼", "압력은 42 psi입니다.", false),
            ("타이어 공기압 어떻게 빼나요", "타이어 공기압은 42 psi입니다.", false),
            ("Can I reduce tire pressure?", "Tire pressure is 42 psi.", false)
        ]
        var failures: [String] = []
        for (index, test) in checks.enumerated() {
            if (RequestedSpecification(query: test.0)?.isSupported(in: test.1) == true) != test.2 {
                failures.append("support-\(index)")
            }
        }
        let documentID = UUID()
        let bodies = [
            "필터 규격 확인. 필터 규격 점검과 필터 규격 안내를 확인하십시오.",
            "필터 규격\n이 합성 필터의 크기는 240 mm입니다."
        ]
        var chunks = bodies.enumerated().map { index, body in
            DocumentChunk(documentID: documentID, documentTitle: "Synthetic guide", pageNumber: index + 1,
                ordinal: index, title: "Reference", body: body, normalizedText: SearchTextNormalizer.normalize(body))
        }
        let result = DocumentSearchService.search(query: "필터 규격", in: chunks)
        if result.first?.chunk.id != chunks[1].id { failures.append("value-before-topic-repetition") }
        chunks[1].body = "규격은 별도 문서에서 확인하십시오."
        chunks[1].normalizedText = SearchTextNormalizer.normalize(chunks[1].body)
        let changed = DocumentSearchService.search(query: "필터 규격", in: chunks)
        if changed.first?.chunk.id != chunks[0].id { failures.append("changed-source-not-promoted") }
        let weightBodies = ["제품 무게는 850 g입니다."] + Array(repeating: "포장 무게는 2 kg입니다.", count: 5)
        let weights = weightBodies.enumerated().map { index, body in
            DocumentChunk(documentID: documentID, documentTitle: "Synthetic guide", pageNumber: index + 1,
                ordinal: index, title: "Reference", body: body, normalizedText: SearchTextNormalizer.normalize(body))
        }
        for size in [2, 6] {
            let results = DocumentSearchService.search(query: "제품 무게", in: Array(weights.prefix(size)))
            if results.first?.chunk.id != weights[0].id { failures.append("wrong-subject-\(size)") }
        }
        let fieldBodies = [
            "압력은 42 psi입니다. 무게는 라벨을 확인하십시오.",
            "무게는 3.7 kg입니다. 압력은 라벨을 확인하십시오."
        ]
        let fields = fieldBodies.enumerated().map { index, body in
            DocumentChunk(documentID: documentID, documentTitle: "Synthetic guide", pageNumber: index + 1,
                ordinal: index, title: "Reference", body: body, normalizedText: SearchTextNormalizer.normalize(body))
        }
        for (query, expected) in [("압력", 0), ("무게", 1)] {
            if DocumentSearchService.search(query: query, in: fields).first?.chunk.id != fields[expected].id {
                failures.append("warm-field-\(expected)")
            }
        }
        let preview = QuestionIntentRewriteService.rewrite(query: "무게")
        for (index, alternateBody) in [(0, "무게는 3.7 kg입니다."), (1, "무게는 라벨을 확인하십시오.")] {
            let original = fields[index]
            let old = DocumentSearchService.search(rewrite: preview, in: [original]).first!.score
            let alternate = DocumentChunk(id: original.id, documentID: documentID, documentTitle: original.documentTitle,
                pageNumber: original.pageNumber, ordinal: original.ordinal, title: original.title,
                body: alternateBody, normalizedText: original.normalizedText)
            let new = DocumentSearchService.search(rewrite: preview, in: [alternate], statisticsFrom: [original]).first!.score
            if index == 0 ? new <= old : new >= old { failures.append("distinct-instance-\(index)") }
        }
                
        XCTAssertTrue(failures.isEmpty, "failures: \(failures)")
        }
}
