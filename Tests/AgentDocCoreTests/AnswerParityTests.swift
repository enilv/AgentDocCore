import Foundation
import XCTest
@testable import AgentDocCore

/// Converted from Tests/Probes/AnswerParityProbe.swift.
///
/// Public synthetic fixtures only. Compare observable answers, not
/// presentation UUIDs. The probe printed one JSON snapshot per case and
/// round so two runs (or two builds) could be diffed; here the snapshots
/// are kept in memory and the reversed second round must reproduce the
/// first round's snapshot for every case, which also detects accidental
/// cross-request state. No golden snapshot is pinned, so presentation
/// copy changes do not break the test. Scenario order and inputs are
/// unchanged from the probe.
final class AnswerParityTests: XCTestCase {
    struct Case {
        let id: String
        let query: String
        let pages: [String]
        var requestQuery: String? = nil
        var rewriteOriginal: String? = nil
        var terms: [String] = []
        var expected: String? = nil
        var page = 1
        var documentCount = 1
    }

    func testAnswerParity() throws {
        let weather = "Weather precautions require keeping equipment dry."
        let initial = "Default password: DEMO_ONLY."
        let personal = "Personal password: SYNTHETIC_ONLY."
        let first = "첫 번째 안내 문장은 순서를 설명하는 내용입니다."
        let second = "두 번째 안내 문장은 순서를 설명하는 내용입니다."
        let procedure = "사용 방법에 따라 연결 상태를 확인하십시오."
        let prohibition = "사용 중에는 덮개를 열지 마십시오."
        var cases: [Case] = [
            Case(id: "live-weather", query: "CURRENT WEATHER", pages: [weather]),
            Case(id: "weather-procedure", query: "CURRENT WEATHER PROCEDURE", pages: [weather], expected: weather),
            Case(id: "weather-without-time", query: "weather", pages: [weather], expected: weather),
            Case(id: "weather-boundary", query: "currently weather", pages: [weather], expected: weather),
            Case(id: "personal-vs-default", query: "PASSWORD", pages: [initial]),
            Case(id: "default-request", query: "DEFAULT PASSWORD", pages: [initial], expected: initial),
            Case(id: "personal-request", query: "PASSWORD", pages: [personal], expected: personal),
            Case(id: "later-personal-source", query: "PASSWORD", pages: [initial, personal], expected: personal, page: 2),
            Case(id: "stale-default-rewrite", query: "PASSWORD", pages: [initial], requestQuery: "DEFAULT PASSWORD", rewriteOriginal: "earlier question"),
            Case(id: "stale-personal-rewrite", query: "DEFAULT PASSWORD", pages: [initial], requestQuery: "PASSWORD", rewriteOriginal: "earlier question", expected: initial),
            Case(id: "current-default-rewrite", query: "long background then question", pages: [initial], requestQuery: "DEFAULT PASSWORD", expected: initial),
            Case(id: "current-personal-rewrite", query: "long background then question", pages: [initial], requestQuery: "PASSWORD"),
            Case(id: "stale-live-rewrite", query: "weather procedure", pages: [weather], requestQuery: "current weather", rewriteOriginal: "earlier question", expected: weather),
            Case(id: "current-live-rewrite", query: "weather procedure", pages: [weather], requestQuery: "current weather"),
            Case(id: "tie-forward", query: "안내", pages: [first + " " + second], expected: first),
            Case(id: "tie-reversed", query: "안내", pages: [second + " " + first], expected: second),
            Case(id: "tie-three", query: "안내", pages: [first + " " + second + " " + first], expected: first),
            Case(id: "prefer-procedure", query: "어떻게", pages: [first + " " + procedure], expected: procedure),
            Case(id: "prefer-prohibition", query: "주의", pages: [first + " " + prohibition], expected: prohibition),
            Case(id: "first-source", query: "안내", pages: [first, second], expected: first),
            Case(id: "short-source-skipped", query: "안내", pages: ["짧은 글", second], expected: second, page: 2),
            Case(id: "no-statements", query: "안내", pages: ["짧은 글"]),
            Case(id: "no-results", query: "안내", pages: []),
            Case(id: "no-documents", query: "안내", pages: [], documentCount: 0)
        ]
        for (index, value) in ["0.75", "-0.75", "+0.75", "−0.75", "10.75", "0", "1.50"].enumerated() {
            for (comparisonIndex, comparison) in ["초과", "미만", "이상", "이하"].enumerated() {
                let statement = "장비는 \(value) A \(comparison)일 때 연결하지 마십시오."
                let prefix = "threshold-\(index)-\(comparisonIndex)"
                cases.append(Case(id: prefix, query: "\(value) A \(comparison)에서 연결해도 돼?", pages: [statement], expected: statement))
                cases.append(Case(id: prefix + "-english", query: "is it SAFE at \(value) A \(comparison)?", pages: [statement], expected: statement))
                cases.append(Case(id: prefix + "-whitespace", query: "\(value)\tA\n\(comparison)에서 연결해도 돼?", pages: [statement], expected: statement))
                cases.append(Case(id: prefix + "-wrong-number", query: "42.25 A \(comparison)에서 연결해도 돼?", pages: [statement]))
                let other = comparison == "초과" ? "이하" : "초과"
                cases.append(Case(id: prefix + "-wrong-comparison", query: "\(value) A \(other)에서 연결해도 돼?", pages: [statement]))
                cases.append(Case(id: prefix + "-no-permission", query: "42.25 A \(comparison) 연결 안내", pages: [statement], expected: statement))
                cases.append(Case(id: prefix + "-ascii-boundary", query: "unsafe 42.25 A \(comparison)", pages: [statement], expected: statement))
            }
        }
        let interval = "장비는 -0.4 A 이상 +0.6 A 이하에서는 연결하지 마십시오."
        cases += [
            Case(id: "two-thresholds", query: "-0.4 A 이상 +0.6 A 이하에서 연결해도 돼?", pages: [interval], expected: interval),
            Case(id: "two-thresholds-one-wrong", query: "-0.4 A 이상 +0.7 A 이하에서 연결해도 돼?", pages: [interval]),
            Case(id: "numeric-suffix", query: "0.75 A 초과에서 연결해도 돼?", pages: ["장비는 10.75 A 초과에서 연결하지 마십시오."]),
            Case(id: "sign-suffix", query: "0.75 A 초과에서 연결해도 돼?", pages: ["장비는 -0.75 A 초과에서 연결하지 마십시오."]),
            Case(id: "comparison-only", query: "기준 이하에서 연결해도 돼?", pages: ["장비는 기준 이상에서 연결하지 마십시오."]),
            Case(id: "no-comparison", query: "연결해도 돼?", pages: [interval], expected: interval),
            Case(id: "compound", query: "출력과 무게", pages: ["정격 출력은 640 W입니다. 제품 무게는 3.7 kg입니다."], expected: "정격 출력은 640 W입니다. 제품 무게는 3.7 kg입니다."),
            Case(id: "term-preference", query: "안내", pages: [first + " " + second], terms: ["두 번째"], expected: second)
        ]
        for (index, word) in ["비밀번호", "패스워드"].enumerated() {
            for (labelIndex, label) in ["기본", "초기"].enumerated() {
                let statement = "공개 합성 자료의 \(label) \(word): DEMO_ONLY."
                cases.append(Case(id: "password-ko-\(index)-\(labelIndex)", query: word, pages: [statement]))
                cases.append(Case(id: "password-ko-exception-\(index)-\(labelIndex)", query: label + " " + word, pages: [statement], expected: statement))
            }
        }
        let alpha = "The alpha entry describes a synthetic reference."
        let beta = "The beta entry describes a synthetic reference."
        let target = "The TARGET entry describes a synthetic reference."
        let otherTarget = "Another TARGET entry describes a synthetic reference."
        func sentence(length: Int) -> String { String(repeating: "x", count: length - 1) + "." }
        let trimmed = "정격 출력은 640 W이며 무게는 3.7 kg입니다."
        let negated = "덮개의 분리는 금지되어 있지 않습니다."
        cases += [
            Case(id: "password-default-boundary", query: "defaulted PASSWORD", pages: [initial]),
            Case(id: "password-initial-boundary", query: "initially PASSWORD", pages: [initial]),
            Case(id: "weather-live-boundary", query: "LIVELY WEATHER", pages: [weather], expected: weather),
            Case(id: "weather-ko-refusal", query: "오늘 날씨", pages: ["날씨가 좋지 않을 때에는 실외 연결을 피하십시오."]),
            Case(id: "weather-ko-exception", query: "오늘 날씨 주의", pages: ["날씨가 좋지 않을 때에는 실외 연결을 피하십시오."], expected: "날씨가 좋지 않을 때에는 실외 연결을 피하십시오."),
            Case(id: "later-tied-winners", query: "reference", pages: [alpha + " " + target + " " + otherTarget], terms: ["target"], expected: target),
            Case(id: "duplicate-terms", query: "reference", pages: [beta + " " + alpha], rewriteOriginal: "earlier question", terms: ["alpha", "alpha", "beta"], expected: alpha),
            Case(id: "english-safe-not-bonus", query: "SAFE", pages: [first + " " + prohibition], expected: first),
            Case(id: "english-procedure-not-bonus", query: "PROCEDURE", pages: [first + " " + procedure], expected: first),
            Case(id: "negated-not-bonus", query: "주의", pages: [first + " " + negated], expected: first),
            Case(id: "length-18", query: "reference", pages: [sentence(length: 17) + " " + sentence(length: 18)], expected: sentence(length: 18)),
            Case(id: "length-180", query: "reference", pages: [sentence(length: 181) + " " + sentence(length: 180)], expected: sentence(length: 180)),
            Case(id: "trimmed-compound-tie", query: "출력과 무게", pages: ["  " + trimmed + "  "], expected: trimmed),
            Case(id: "higher-scored-later-source", query: "reference", pages: [alpha, target], terms: ["target"], expected: alpha),
            Case(id: "minus-spelling", query: "-0.75 A 초과에서 연결해도 돼?", pages: ["장비는 −0.75 A 초과에서 연결하지 마십시오."]),
            Case(id: "decimal-spelling", query: "0.50 A 초과에서 연결해도 돼?", pages: ["장비는 0.5 A 초과에서 연결하지 마십시오."]),
            Case(id: "unit-spelling", query: "0.75 A 초과에서 연결해도 돼?", pages: ["장비는 0.75 V 초과에서 연결하지 마십시오."])
        ]

        var grounded = 0
        var refused = 0
        var firstRoundSnapshots: [String: String] = [:]
        // Reversing the request order also detects accidental cross-request state.
        for (round, ordered) in [cases, Array(cases.reversed())].enumerated() {
            for test in ordered {
                let chunks = test.pages.enumerated().map { index, body in
                    DocumentChunk(id: UUID(uuidString: String(format: "00000000-0000-0000-0000-%012d", index + 1))!,
                        documentID: UUID(uuidString: "10000000-0000-0000-0000-000000000001")!,
                        documentTitle: "Public synthetic fixture", pageNumber: index + 1,
                        ordinal: index, title: "Source", body: body, normalizedText: SearchTextNormalizer.normalize(body))
                }
                let rewrite = QueryRewritePreview(originalQuery: test.rewriteOriginal ?? test.query,
                    normalizedQuery: "synthetic query", intentLabel: "fixture", primaryTerms: test.terms, requestQuery: test.requestQuery)
                let answer = GroundedAnswerService.answer(query: test.query, rewrite: rewrite,
                    results: chunks.enumerated().map { DocumentSearchResult(chunk: $0.element, score: 100 - $0.offset, matchedTerms: []) },
                    documentCount: test.documentCount)
                if let expected = test.expected {
                    XCTAssertEqual(answer.state, .grounded, "case \(test.id): \(answer.summary)")
                    XCTAssertTrue(answer.summary.hasSuffix(expected),
                                  "case \(test.id): \(answer.state.rawValue) / \(answer.summary)")
                    XCTAssertEqual(answer.sourceCount, 1, "case \(test.id)")
                    let expectedChunkID: UUID? = chunks.indices.contains(test.page - 1)
                        ? chunks[test.page - 1].id : nil
                    XCTAssertEqual(answer.snippets.first?.sourceChunkID, expectedChunkID,
                                   "case \(test.id)")
                    grounded += 1
                } else {
                    let expectedState: GroundedAnswerState = test.documentCount == 0
                        ? .noDocuments : .insufficientEvidence
                    XCTAssertEqual(answer.state, expectedState,
                                   "case \(test.id): \(answer.summary)")
                    XCTAssertEqual(answer.sourceCount, 0, "case \(test.id)")
                    refused += 1
                }
                let snapshot: [String: Any] = [
                    "case": test.id, "state": answer.state.rawValue, "title": answer.title,
                    "summary": answer.summary, "confidence": answer.confidenceLabel,
                    "sourceCount": answer.sourceCount, "footer": answer.footerNote,
                    "highlights": answer.highlights.map { ["category": $0.category.rawValue, "label": $0.label, "text": $0.text] },
                    "snippets": answer.snippets.map { snippet -> [String: Any] in
                        ["title": snippet.title, "body": snippet.body, "citation": snippet.citation,
                         "sourceChunkID": snippet.sourceChunkID?.uuidString ?? "none"]
                    }
                ]
                let data = try JSONSerialization.data(withJSONObject: snapshot, options: [.sortedKeys])
                let encoded = String(decoding: data, as: UTF8.self)
                if round == 0 {
                    XCTAssertNil(firstRoundSnapshots[test.id], "duplicate case id \(test.id)")
                    firstRoundSnapshots[test.id] = encoded
                } else {
                    XCTAssertEqual(encoded, firstRoundSnapshots[test.id],
                                   "case \(test.id) changed between rounds")
                }
            }
        }
        XCTAssertEqual(firstRoundSnapshots.count, cases.count)
        XCTAssertEqual(grounded + refused, cases.count * 2)
        XCTAssertGreaterThan(grounded, 0)
        XCTAssertGreaterThan(refused, 0)
    }
}
