import Foundation
import XCTest
@testable import AgentDocCore

final class ExplicitDocumentScopeTests: XCTestCase {
    @MainActor
    func testMultiwordFilenameNeverSelectsAPrefixOrCompetingEdition() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let library = AgentDocLibrary(indexURL: url, backend: RuleBasedIntelligenceBackend(),
                                      deleteStoredFile: { _ in }, writeStoredText: { _, _ in })
        let text = "이 제품의 보증 기간은 구매일로부터 5년입니다."
        _ = try await library.importText(title: "봄 안내", text: text)
        let revision = try await library.importText(title: "봄 안내.txt 개정", text: text)
        let question = "보증 기간은 몇 년인가요?"
        for prefix in ["Using 봄 안내.txt 개정.txt, ", "봄 안내.txt 개정.txt 문서에서만 "] {
            let result = try await library.askVerified(prefix + question)
            XCTAssertEqual(result.results.map(\.chunk.documentID), [revision.id])
        }
        _ = try await library.importText(title: "봄 안내", text: text)
        for prefix in ["봄 안내.txt에서 ", "Using 봄 안내.txt ", "Using “봄 안내.txt” ",
                       "Using 봄 안내.txt 개정.txt or 봄 안내.txt, ", "Using 봄 안내.txt 개정.txt and '봄 안내.txt', "] {
            let result = try await library.askVerified(prefix + question)
            XCTAssertTrue(result.results.isEmpty, prefix)
            XCTAssertTrue(result.answer.snippets.isEmpty, prefix)
        }
    }

    @MainActor
    func testContradictorySourcesStayIsolatedAfterRemoval() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let library = AgentDocLibrary(indexURL: url, backend: RuleBasedIntelligenceBackend(),
                                      deleteStoredFile: { _ in }, writeStoredText: { _, _ in })
        let east = try await library.importText(title: "East", text: "이 제품의 보증 기간은 구매일로부터 5년입니다.")
        let west = try await library.importText(title: "West", text: "이 제품의 보증 기간은 구매일로부터 11년입니다.")
        let question = "보증 기간은 몇 년인가요?"
        let ambiguous = try await library.askVerified(question)
        XCTAssertTrue(ambiguous.answer.factualCitations.isEmpty)
        XCTAssertEqual(Set(ambiguous.results.map(\.chunk.documentID)), [east.id, west.id])
        for (selector, expected, years) in [("Using 'East.txt', ", east, "5년"), ("‘West’ 문서에서 ", west, "11년")] {
            let result = try await library.askVerified(selector + question)
            let top = try XCTUnwrap(result.results.first?.chunk)
            XCTAssertEqual(top.documentID, expected.id)
            XCTAssertTrue(result.answer.summary.contains(years))
            XCTAssertEqual(result.answer.factualCitations.map(\.sourceChunkID), [top.id])
            XCTAssertEqual(result.answer.factualCitations.first?.body, top.body)
        }
        try await library.removeDocument(id: east.id)
        for selector in ["Using the file \"East\", ", "Using \"backup/East.txt\", ", "Using 'East.txt', ",
                         "According to \"East.txt\" and \"West.txt\", ", "‘East’ 문서에서 ", "‘backup/East.txt’에서 "] {
            let query = selector + question
            let verified = try await library.askVerified(query)
            let legacy = try await library.ask(query)
            let shadow = try await library.evaluateRetrievalShadow(query)
            for answer in [verified, legacy] {
                XCTAssertTrue(answer.results.isEmpty, selector)
                XCTAssertTrue(answer.answer.snippets.isEmpty, selector)
                XCTAssertEqual(answer.answer.state, .insufficientEvidence, selector)
            }
            XCTAssertTrue(shadow.fused.isEmpty, selector)
        }
        let remaining = try await library.askVerified(question)
        XCTAssertTrue(remaining.answer.summary.contains("11년"))
        try await library.removeDocument(id: west.id)
    }

    @MainActor
    func testBilingualLiteralOwnersAndAnExplicitMissingSourceNeverUseAnAlternative() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let lib = AgentDocLibrary(indexURL: root.appendingPathComponent("index.sqlite"))
        let values = try await lib.importText(title: "Quartz Manual", text: """
        Quartz R2 standard warranty is 7 years from purchase.
        솔빛 정수기의 보증 기간은 구매일로부터 8년입니다.
        """)
        _ = try await lib.importText(title: "Regional Notes", text: "Office telephone extension 311. 주차장은 정문 오른쪽에 있습니다.")
        let english = try await lib.ask("According to \"Quartz Manual.txt\", what is the Quartz R2 standard warranty period?")
        XCTAssertEqual(english.answer.state, .grounded)
        XCTAssertTrue(english.answer.summary.contains("7 years"))
        XCTAssertFalse(english.results.isEmpty)
        XCTAssertTrue(english.results.allSatisfy { $0.chunk.documentID == values.id })
        let korean = try await lib.ask("‘Quartz Manual.txt’에서 솔빛 정수기의 보증 기간은 몇 년인가요?")
        XCTAssertEqual(korean.answer.state, .grounded)
        XCTAssertTrue(korean.answer.summary.contains("8년"))
        XCTAssertFalse(korean.results.isEmpty)
        XCTAssertTrue(korean.results.allSatisfy { $0.chunk.documentID == values.id })
        for q in [
            "Using \"Regional Notes.txt\", what is the Quartz R2 standard warranty period?",
            "‘Regional Notes’에서 솔빛 정수기의 보증 기간은 몇 년인가요?",
            "Using Missing-guide.txt, what is the Quartz R2 standard warranty period?",
            "Using \"Quartz Manual.pdf\", what is the Quartz R2 standard warranty period?"
        ] {
            let result = try await lib.ask(q)
            XCTAssertEqual(result.answer.state, .insufficientEvidence, q)
            XCTAssertTrue(result.answer.snippets.isEmpty, q)
            XCTAssertFalse(result.answer.summary.contains("7 years"), q)
            XCTAssertFalse(result.answer.summary.contains("8년"), q)
            XCTAssertTrue(result.results.allSatisfy { $0.chunk.documentID != values.id }, q)
        }
        let ordinary = try await lib.ask("What is the Quartz R2 standard warranty period?")
        XCTAssertTrue(ordinary.answer.summary.contains("7 years"), ordinary.answer.summary)
        let docs = await lib.documents
        for query in [
            "Do not answer using \"Regional Notes.txt\": what is the Quartz R2 warranty?",
            "Who is the product representative in \"Regional Notes\"?",
            "According to \"Quartz R2\", what is the standard warranty?"
        ] {
            if case .unscoped = ExplicitDocumentScope.select(query, documents: docs) {} else {
                XCTFail("An incidental or non-file subject became a document filter: \(query)")
            }
        }
        for doc in await lib.documents { try await lib.removeDocument(id: doc.id) }
    }

    @MainActor
    func testUnquotedKoreanDocumentDirectionCannotBorrowFromAnotherDocument() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let lib = AgentDocLibrary(indexURL: root.appendingPathComponent("index.sqlite"))
        let policy = try await lib.importText(title: "봄 정수기 안내", text: """
        솔빛 정수기의 보증 기간은 구매일로부터 8년입니다.
        """)
        let guide = try await lib.importText(title: "봄 정수기 설치 기록", text: "정수기 설치는 고객센터에 문의하세요.")
        let found = try await lib.ask("봄 정수기 안내 문서에서 솔빛 정수기의 보증 기간은 몇 년인가요?")
        XCTAssertEqual(found.answer.state, .grounded)
        XCTAssertTrue(found.answer.summary.contains("8년"))
        XCTAssertFalse(found.results.isEmpty)
        XCTAssertTrue(found.results.allSatisfy { $0.chunk.documentID == policy.id })
        let absent = try await lib.ask("봄 정수기 설치 기록 문서에서만 솔빛 정수기의 보증 기간은 몇 년인가요?")
        XCTAssertEqual(absent.answer.state, .insufficientEvidence)
        XCTAssertTrue(absent.answer.snippets.isEmpty)
        XCTAssertTrue(absent.results.allSatisfy { $0.chunk.documentID == guide.id })
        let documents = await lib.documents
        for query in ["봄 정수기 안내에서 보증 기간은 몇 년인가요?",
                      "봄 정수기 문서에서 보증 기간은 몇 년인가요?",
                      "봄 정수기 안내 문서를 제외하면 보증 기간은 몇 년인가요?"] {
            if case .unscoped = ExplicitDocumentScope.select(query, documents: documents) {} else {
                XCTFail("Partial or nondirective text unexpectedly became a document filter: \(query)")
            }
        }
    }

    @MainActor
    func testDuplicateTitlesAndCompetingExplicitDocumentsNeverSelectArbitrarily() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let lib = AgentDocLibrary(indexURL: root.appendingPathComponent("index.sqlite"))
        for number in [4, 9] {
            _ = try await lib.importText(title: "Bulletin", text: "Prism C battery warranty is \(number) years from purchase.")
        }
        _ = try await lib.importText(title: "Assembly", text: "Prism C battery warranty is 17 years from purchase.")
        for q in [
            "In Bulletin.txt, what is the Prism C battery warranty?",
            "“Bulletin”에서 Prism C 보증 기간은 몇 년인가요?",
            "According to \"Bulletin\", what does it say for Prism C? Look in \"Assembly\"."
        ] {
            let result = try await lib.ask(q)
            XCTAssertEqual(result.answer.state, .insufficientEvidence, q)
            XCTAssertTrue(result.answer.snippets.isEmpty, q)
            XCTAssertTrue(result.results.isEmpty, q)
        }
        for doc in await lib.documents { try await lib.removeDocument(id: doc.id) }
    }

    @MainActor
    func testForeignAndUnattributedAlternateInvalidateWholeBackendResponse() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let lib = AgentDocLibrary(indexURL: root.appendingPathComponent("index.sqlite"))
        let manual = try await lib.importText(title: "Primary", text: "The Prism C battery warranty is 8 years from purchase.")
        let opposite = try await lib.importText(title: "Alternative", text: "The Frost W hardware safety fee is 67 dollars.")
        let outside = try await lib.ask("What is the Frost W hardware safety fee?")
        let id = try XCTUnwrap(outside.results.first(where: { $0.chunk.documentID == opposite.id })?.chunk.id)
        let owned = try await lib.ask("What is the Prism C battery warranty?")
        let ownedID = try XCTUnwrap(owned.results.first(where: { $0.chunk.documentID == manual.id })?.chunk.id)
        for citation in [id, ownedID, nil] {
            let backend = AlternateReturningBackend(allowed: manual.id, foreign: citation)
            let result = try await lib.ask("Using Primary.txt, what is the Prism C battery warranty?", using: backend)
            XCTAssertTrue(result.results.allSatisfy { $0.chunk.documentID == manual.id })
            XCTAssertEqual(result.answer.state, .insufficientEvidence)
            XCTAssertTrue(result.answer.snippets.isEmpty)
            XCTAssertFalse(result.answer.summary.contains("67"))
        }
        for doc in await lib.documents { try await lib.removeDocument(id: doc.id) }
    }
}

private struct AlternateReturningBackend: IntelligenceBackend {
    let allowed: UUID
    let foreign: UUID?
    let providerLabel = "Scope probe"

    func rewrite(query: String, expressionCandidates: [ExpressionCandidate], documentIDs: Set<UUID>?) async -> QueryRewritePreview {
        XCTAssertEqual(documentIDs, [allowed])
        XCTAssertTrue(expressionCandidates.allSatisfy { $0.documentID == allowed })
        return await RuleBasedIntelligenceBackend().rewrite(query: query,
            expressionCandidates: expressionCandidates, documentIDs: documentIDs)
    }

    func answer(query: String, rewrite: QueryRewritePreview, results: [DocumentSearchResult],
                documentCount: Int, sourceChunks: [DocumentChunk]) async -> GroundedAnswer {
        XCTAssertEqual(documentCount, 1)
        XCTAssertFalse(sourceChunks.isEmpty)
        XCTAssertTrue(sourceChunks.allSatisfy { $0.documentID == allowed })
        var good = EvidenceSnippet(title: "Primary", body: "8 years", citation: sourceChunks.first?.citation ?? "")
        good.sourceChunkID = sourceChunks.first?.id
        var contaminant = EvidenceSnippet(title: "Foreign", body: "67 dollars", citation: "Foreign")
        contaminant.sourceChunkID = foreign
        return GroundedAnswer(state: .grounded, title: "Incorrect alternate", summary: "67 dollars", highlights: [],
                              snippets: [good, contaminant], confidenceLabel: "", sourceCount: 2, footerNote: "")
    }
}
