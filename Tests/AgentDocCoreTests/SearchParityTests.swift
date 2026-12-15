import CryptoKit
import Foundation
import XCTest
@testable import AgentDocCore

/// Converted from Tests/Probes/SearchParityProbe.swift.
///
/// The probe printed a SHA-256 digest per scenario so two runs (or two
/// builds) could be diffed. Here the digest is not pinned to a golden
/// value, which would break across platforms and toolchain versions;
/// instead the repeated identical searches in the corpus loop assert
/// that the digest is deterministic, and every scenario the probe
/// recorded still runs and counts toward `checks`/`nonempty`.
///
/// DocumentChunk is a value type, so the probe's in-place mutations of
/// a shared instance become mutations of a `var` that is passed by
/// value to each search, and its identity (`===`) checks become checks
/// on the distinguishing fields (id plus body/page) of the returned
/// chunk. The scenario order and inputs are unchanged.
final class SearchParityTests: XCTestCase {
    private struct Row: Encodable {
        let document: UUID
        let chunk: UUID
        let score: Int
        let terms: [String]
        let backend: String
        let citation: String
        let excerpt: String
        let body: String
    }

    // MainActor: DocumentSearchService.search and
    // SQLiteDocumentSearchIndex.search share the MainActor-isolated
    // cached corpus statistics.
    @MainActor func testSearchParity() throws {
        var checks = 0
        var nonempty = 0

        func identity(_ value: Int) -> UUID {
            UUID(uuidString: String(format: "10000000-0000-0000-0000-%012d", value))!
        }

        func chunk(_ number: Int, _ body: String) -> DocumentChunk {
            DocumentChunk(id: identity(number), documentID: identity(9000 + number % 2),
                documentTitle: "Synthetic corpus \(number % 2)", pageNumber: number + 1,
                ordinal: number, title: "Reference", body: body,
                normalizedText: SearchTextNormalizer.normalize(body))
        }

        @discardableResult
        func record(_ results: [DocumentSearchResult]) throws -> String {
            checks += 1
            if !results.isEmpty { nonempty += 1 }
            let rows = results.map { Row(document: $0.chunk.documentID, chunk: $0.chunk.id, score: $0.score,
                terms: $0.matchedTerms, backend: $0.sourceLabel, citation: $0.citation,
                excerpt: $0.excerpt, body: $0.chunk.body) }
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            return SHA256.hash(data: try encoder.encode(rows)).map { String(format: "%02x", $0) }.joined()
        }

        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let index = SQLiteDocumentSearchIndex(databaseURL: root.appendingPathComponent("index.sqlite"))
        let missing = SQLiteDocumentSearchIndex(databaseURL: root.appendingPathComponent("missing.sqlite"))
        let bodies = [
            "B200 정격 출력은 500 W입니다. B2000 출력은 600 W입니다.",
            "XB200 B2000 A100. 충전 시간은 45분입니다.",
            "(B200) B200의 출력은 500 W입니다. 배터리 용량은 60 kWh입니다.",
            "보증 기간은 17개월입니다. 보증금은 50만원입니다.",
            "충전 소요 시간\n완속 충전 8시간\n급속 충전 32분",
            "Boiler pressure 30 psi. Installation: disconnect power.",
            "cafe\u{0301} caf\u{00e9} 가각 가각 aaaa aa."
        ]
        let corpus = (0..<270).map { chunk($0, bodies[$0 % bodies.count] + String(repeating: " 문맥", count: $0 % 9)) }
        try index.rebuild(with: corpus)
        let queries = ["B200 출력", "B2000 출력", "A100 대신 B200 출력", "충전 시간", "완속 충전 시간",
            "배터리 용량", "보증금", "Boiler pressure", "installation", "cafe", "가", "가각", "aa", "aa aa", "없는표현"]
        for query in queries {
            for limit in [0, 1, 5, 270] {
                for selected in [corpus, Array(corpus.reversed()), corpus.filter { $0.documentID == identity(9000) }] {
                    for engine in [index, missing] {
                        let firstDigest = try record(engine.search(query: query, in: selected, limit: limit))
                        let secondDigest = try record(engine.search(query: query, in: selected, limit: limit))
                        XCTAssertEqual(firstDigest, secondDigest,
                                       "repeated search must be deterministic: \(query) limit=\(limit)")
                    }
                }
            }
        }

        let plan = QuestionIntentRewriteService.rewrite(query: "B200 출력")
        for count in [255, 256, 257] {
            let selected = Array(corpus.prefix(count))
            try index.rebuild(with: selected)
            try record(index.search(rewrite: plan, in: selected))
        }
        var edited = chunk(800, "B200 출력은 123 W입니다.")
        var other = chunk(801, "Unrelated background.")
        let mutations: [(inout DocumentChunk) -> Void] = [
            { $0.documentID = identity(9100) }, { $0.documentTitle = "B200" },
            { $0.title = "cafe\u{0301} B200" }, { $0.body = "B200 and B2000 출력은 456 W입니다." },
            { $0.normalizedText = "b200 출력 출력" }, { $0.normalizedText = "" },
            { $0.pageNumber = 999 }, { $0.ordinal = 1000 },
            { $0.documentTitle = "caf\u{00e9}" }, { $0.documentTitle = "cafe\u{0301}" },
            { $0.body = "caf\u{00e9} B200 출력" }, { $0.body = "cafe\u{0301} B200 출력" }
        ]
        for mutate in mutations {
            try record(DocumentSearchService.search(rewrite: plan, in: [edited], statisticsFrom: [edited, other]))
            mutate(&edited)
            try record(DocumentSearchService.search(rewrite: plan, in: [edited], statisticsFrom: [edited, other]))
            _ = DocumentSearchService.search(query: "other", in: [other])
            try record(DocumentSearchService.search(rewrite: plan, in: [edited], statisticsFrom: [edited, other]))
        }
        other.body = String(repeating: "long unrelated background ", count: 100)
        other.normalizedText = SearchTextNormalizer.normalize(other.body)
        try record(DocumentSearchService.search(rewrite: plan, in: [edited], statisticsFrom: [edited, other]))

        var unusual = chunk(810, "B200 출력 321 W")
        unusual.normalizedText = "nonmatching stored text"
        try record(DocumentSearchService.search(rewrite: plan, in: [unusual], statisticsFrom: [other]))
        var sameID = chunk(810, "B200 context marker")
        let exactContext = QueryRewritePreview(originalQuery: "B200", normalizedQuery: "b200", intentLabel: "Search",
            primaryTerms: ["b200"], requiredTerms: ["marker"])
        try record(DocumentSearchService.search(rewrite: exactContext, in: [sameID], statisticsFrom: [unusual]))
        try record(DocumentSearchService.search(rewrite: exactContext, in: [unusual], statisticsFrom: [sameID]))
        unusual.normalizedText = "b200 출력 321 w"
        let supported = DocumentSearchService.search(rewrite: exactContext, in: [sameID], statisticsFrom: [unusual])
        XCTAssertFalse(supported.isEmpty, "supported same-ID context must return a result")
        try record(supported)
        let populationTime = chunk(811, "충전 시간은 20분입니다.")
        let candidateTime = chunk(811, "충전 소요 시간\n완속 충전 8시간")
        let timePlan = QuestionIntentRewriteService.rewrite(query: "충전 시간")
        let candidateScore = DocumentSearchService.search(rewrite: timePlan, in: [candidateTime], statisticsFrom: [populationTime])
        let populationScore = DocumentSearchService.search(rewrite: timePlan, in: [populationTime], statisticsFrom: [populationTime])
        XCTAssertFalse(candidateScore.isEmpty, "candidate charging-time chunk must return a result")
        XCTAssertFalse(populationScore.isEmpty, "population charging-time chunk must return a result")
        if let candidate = candidateScore.first, let population = populationScore.first {
            XCTAssertGreaterThan(candidate.score, population.score,
                                 "candidate charging-time score must exceed population score")
        }
        try record(candidateScore)
        try record(populationScore)

        // Warmed rejection/bonus memos must not survive raw context edits.
        var contextEdit = chunk(812, "neutral")
        contextEdit.normalizedText = "b200 needle 충전 시간"
        let contextPlan = QueryRewritePreview(originalQuery: "needle", normalizedQuery: "needle", intentLabel: "Search",
            primaryTerms: ["needle"], requiredTerms: ["marker"], avoidTerms: ["avoid"], modelTerms: ["b-200"])
        for body in ["neutral", "B-200 marker", "B-200 marker avoid", "B-200", "B-200 marker"] {
            contextEdit.body = body
            let warm = DocumentSearchService.search(rewrite: contextPlan, in: [contextEdit])
            XCTAssertEqual(warm.isEmpty, body != "B-200 marker", "context edit memo must not survive raw body edit: \(body)")
            try record(warm)
            _ = DocumentSearchService.search(query: "background", in: [other])
            try record(DocumentSearchService.search(rewrite: contextPlan, in: [contextEdit]))
        }
        var durationScores: [Int] = []
        for body in ["neutral", "충전 시간은 20분입니다.", "충전 시간\n완속 충전 8시간", "neutral"] {
            contextEdit.body = body
            try record(DocumentSearchService.search(query: "needle", in: [contextEdit]))
            let results = DocumentSearchService.search(rewrite: timePlan, in: [contextEdit])
            XCTAssertFalse(results.isEmpty, "duration scenario must return a result for body: \(body)")
            durationScores.append(results.first?.score ?? Int.min)
            try record(results)
            _ = DocumentSearchService.search(query: "background", in: [other])
            try record(DocumentSearchService.search(rewrite: timePlan, in: [contextEdit]))
        }
        XCTAssertEqual(durationScores.count, 4)
        if durationScores.count == 4 {
            XCTAssertGreaterThan(durationScores[1], durationScores[0])
            XCTAssertGreaterThan(durationScores[2], durationScores[1])
            XCTAssertEqual(durationScores[3], durationScores[0],
                           "returning to the neutral body must restore the original duration score")
        }
        sameID.normalizedText = "b200"
        for marker in [false, true] {
            unusual.body = marker ? "B200 marker" : "B200"
            sameID.body = marker ? "B200" : "B200 marker"
            try record(DocumentSearchService.search(rewrite: exactContext, in: [unusual], statisticsFrom: [unusual]))
            let foreign = DocumentSearchService.search(rewrite: exactContext, in: [sameID], statisticsFrom: [unusual])
            XCTAssertEqual(foreign.isEmpty, marker, "same-ID foreign context marker=\(marker)")
            if !marker {
                XCTAssertEqual(foreign.first?.chunk.id, sameID.id)
                XCTAssertEqual(foreign.first?.chunk.body, sameID.body,
                               "same-ID result must carry the candidate chunk content, not the statistics chunk")
            }
            try record(foreign)
            sameID.body = marker ? "B200 marker" : "B200"
            try record(DocumentSearchService.search(rewrite: exactContext, in: [sameID], statisticsFrom: [unusual]))
        }
        var tieA = chunk(814, "needle context")
        let tieB = chunk(816, "needle context")
        for ordinal in [800, 900, 700] {
            tieA.ordinal = ordinal
            for limit in [1, 2] {
                let result = DocumentSearchService.search(query: "needle", in: [tieA, tieB], limit: limit)
                XCTAssertEqual(result.first?.chunk.id, ordinal < tieB.ordinal ? tieA.id : tieB.id,
                               "tie must break by ordinal=\(ordinal) limit=\(limit)")
                try record(result)
            }
        }
        var replacement = chunk(814, "needle context")
        replacement.ordinal = 999
        replacement.pageNumber = 42
        let replaced = DocumentSearchService.search(query: "needle", in: [replacement, tieB], limit: 2)
        XCTAssertEqual(replaced.last?.chunk.id, replacement.id)
        XCTAssertEqual(replaced.last?.chunk.pageNumber, replacement.pageNumber,
                       "replacement result must carry the replacement chunk, not the earlier same-ID chunk")
        XCTAssertEqual(replaced.last?.citation.contains("p.42"), true)
        try record(replaced)
        try record(DocumentSearchService.search(rewrite: plan, in: [edited], statisticsFrom: [edited]))
        try record(DocumentSearchService.search(rewrite: plan, in: [edited], statisticsFrom: [edited, other]))

        // Same IDs but stale indexed content: preserve partial-result behavior.
        var first = chunk(820, "needle B200 출력 400 W")
        var second = chunk(821, "other B200 출력 300 W")
        try index.rebuild(with: [first, second])
        second.body = "needle B200 출력 300 W"
        second.normalizedText = SearchTextNormalizer.normalize(second.body)
        try record(index.search(query: "needle", in: [first, second]))
        first.body = "unrelated"
        first.normalizedText = "unrelated"
        try record(index.search(query: "needle", in: [first, second]))
        try record(index.search(query: "needle", in: []))
        try record(DocumentSearchService.search(query: "", in: []))
        XCTAssertGreaterThan(checks, 0)
        XCTAssertGreaterThan(nonempty, 200, "parity corpus must produce nonempty results in most checks")
    }
}
