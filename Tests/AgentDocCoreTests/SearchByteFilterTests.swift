import CryptoKit
import Foundation
import XCTest
@testable import AgentDocCore

/// Converted from Tests/Probes/SearchByteFilterProbe.swift.
///
/// The probe drove SwiftData (`ModelContainer`/`ModelContext`/
/// `FetchDescriptor`) against the old record types. The package speaks
/// DTOs, so the storage side becomes a plain `[DocumentChunk]` corpus
/// built in ordinal order (the probe fetched sorted by `ordinal`), and
/// the probe's unsaved-mutation rollback becomes restoring the chunk
/// from the persisted snapshot taken before the mutation sequence.
/// Scenario order, inputs, and the snapshot count (142) are unchanged;
/// the warm/cold cache agreement check after rollback is kept.
///
/// Not carried over: the probe's `BYTE_FILTER_CANDIDATE` binary oracle
/// and literal-filter payload assertions. The candidate types
/// (`SearchByteMembershipFilter`, `literalFilterPayload`) are not in
/// this package, so those checks cannot compile here; if the byte
/// filter lands, restore the oracle as a test against it. The probe's
/// `--mutation-only` diagnostic mode is a subset of this test and is
/// not converted separately. Printed digests/costs become a computed
/// digest per record (not pinned to a golden value, which would break
/// across platforms and toolchain versions) with the probe's
/// `snapshots`/`nonempty` counters kept as assertions.
final class SearchByteFilterTests: XCTestCase {
    private struct Row: Encodable {
        let chunk: UUID
        let document: UUID
        let score: Int
        let terms: [String]
        let citation: String
        let body: String
        let source: String
    }

    // MainActor: DocumentSearchService.search and
    // SQLiteDocumentSearchIndex.search share the MainActor-isolated
    // cached corpus statistics.
    @MainActor func testSearchByteFilterParityAndMutation() throws {
        var snapshots = 0
        var nonempty = 0

        func identity(_ number: Int) -> UUID {
            UUID(uuidString: String(format: "F0000000-0000-0000-0000-%012d", number))!
        }

        func word(_ number: Int) -> String {
            var number = number
            var result = "token"
            for _ in 0..<4 {
                result.append(Character(UnicodeScalar(97 + number % 26)!))
                number /= 26
            }
            return result
        }

        @discardableResult
        func record(_ results: [DocumentSearchResult]) throws -> String {
            snapshots += 1
            if !results.isEmpty { nonempty += 1 }
            let rows = results.map { Row(chunk: $0.chunk.id, document: $0.chunk.documentID,
                score: $0.score, terms: $0.matchedTerms, citation: $0.citation,
                body: $0.chunk.body, source: $0.sourceLabel) }
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            return SHA256.hash(data: try encoder.encode(rows)).map { String(format: "%02x", $0) }.joined()
        }

        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        // Storage-adapter rewrite: the probe inserted 927 records, saved,
        // and fetched them sorted by ordinal. The DTO corpus is built
        // directly in ordinal order; `persisted` is the saved snapshot
        // the rollback step restores from.
        let bodies = ["충전 배터리 공기압 조건 수치", "charging battery pressure condition value",
                      "문서 cafe\u{0301} café 가 👩‍👩‍👧‍👦 조건"]
        var corpus = (0..<927).map { ordinal in
            let body = String(repeating: bodies[ordinal % 3] + " ", count: 10)
                + word(ordinal) + " AX100 공기압 250 kPa. 충전 시간 20분."
            return DocumentChunk(id: identity(ordinal), documentID: identity(10_000 + ordinal % 3),
                documentTitle: "Synthetic document", pageNumber: ordinal + 1, ordinal: ordinal,
                title: "Synthetic heading", body: body, normalizedText: SearchTextNormalizer.normalize(body))
        }
        XCTAssertEqual(corpus.count, 927)
        let persisted = corpus
        let index = SQLiteDocumentSearchIndex(databaseURL: root.appendingPathComponent("index.sqlite"))
        try index.rebuild(with: corpus)
        for request in 0..<64 {
            if request == 0 || request == 32 { DocumentSearchService.clearCachedCorpus() }
            let query: String
            switch request % 8 {
            case 0: query = "공기압 조건"
            case 1: query = word(request * 7)
            case 2: query = "charging " + word(request * 9)
            case 3: query = "absent" + word(request)
            case 4: query = "AX100 공기압"
            case 5: query = "문서 조건 " + word(request * 11)
            case 6: query = "battery pressure " + word(request * 13)
            default: query = "aa"
            }
            try record(index.search(query: query, in: corpus))
            try record(DocumentSearchService.search(query: query, in: corpus))
        }
        for edit in ["changed " + word(1), "한글 cafe\u{0301} " + word(1), "한글 café " + word(1)] {
            corpus[1].body = edit
            corpus[1].normalizedText = SearchTextNormalizer.normalize(edit)
            try record(DocumentSearchService.search(query: word(1), in: corpus))
        }
        let mutationTerm = "freshmarker"
        func verifyMutation(_ present: Bool, _ label: String) throws {
            let results = DocumentSearchService.search(query: mutationTerm, in: corpus)
            XCTAssertEqual(present ? results.contains(where: { $0.chunk.id == corpus[1].id }) : results.isEmpty,
                           true, label)
            try record(results)
        }
        try verifyMutation(false, "initial-absence")
        corpus[1].body = mutationTerm
        corpus[1].normalizedText = mutationTerm
        try verifyMutation(true, "added-term")
        corpus[1].body = "removed"
        corpus[1].normalizedText = "removed"
        try verifyMutation(false, "removed-term")
        corpus[1].body = mutationTerm
        corpus[1].normalizedText = ""
        try verifyMutation(true, "empty-stored-text")
        // Rollback: restore the persisted values, then warm and cold
        // cache searches must agree on the restored corpus.
        corpus[1] = persisted[1]
        let rollbackWarm = DocumentSearchService.search(query: mutationTerm, in: corpus)
        DocumentSearchService.clearCachedCorpus()
        let rollbackCold = DocumentSearchService.search(query: mutationTerm, in: corpus)
        XCTAssertEqual(rollbackWarm.map({ $0.chunk.id }), rollbackCold.map({ $0.chunk.id }),
                       "rollback-current-values")
        XCTAssertEqual(rollbackWarm.map(\.score), rollbackCold.map(\.score),
                       "rollback-current-values")
        XCTAssertEqual(rollbackWarm.map(\.matchedTerms), rollbackCold.map(\.matchedTerms),
                       "rollback-current-values")
        try record(rollbackWarm)
        for count in [4_095, 4_096, 4_097] {
            let chunks = (0..<count).map { ordinal in
                DocumentChunk(id: identity(20_000 + ordinal), documentID: identity(30_000),
                    documentTitle: "Overflow", pageNumber: ordinal + 1, ordinal: ordinal,
                    title: "Corpus", body: "common " + word(ordinal),
                    normalizedText: "common " + word(ordinal))
            }
            try record(DocumentSearchService.search(query: word(count - 1), in: chunks))
            try record(DocumentSearchService.search(query: word(0), in: Array(chunks.reversed())))
        }
        _ = DocumentSearchService.search(query: "", in: [])
        XCTAssertGreaterThan(nonempty, 20, "byte-filter corpus must produce nonempty results")
        XCTAssertEqual(snapshots, 142)
    }
}
