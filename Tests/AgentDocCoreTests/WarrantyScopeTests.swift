import Foundation
import XCTest
import AgentDocCore

final class WarrantyScopeTests: XCTestCase {
    @MainActor
    func testLargeScopeReportsIncompleteVerificationAndAllowsNamedRetry() async throws {
        let library = AgentDocLibrary(indexURL: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        let filler = (1...1201).map { "Rain gauge \($0)." }.joined(separator: "\n\n\n")
        _ = try await library.importText(title: "Survey", text: filler)
        for (title, fact, query) in [
            ("Manual", "Quartz R2 standard warranty is 7 years from purchase.", "What is the Quartz R2 standard warranty period?"),
            ("안내", "이 제품의 보증 기간은 구매일로부터 5년입니다.", "보증 기간은 몇 년인가요?")
        ] {
            _ = try await library.importText(title: title, text: fact)
            let answer = try await library.askVerified(query).answer
            let prefix = title == "Manual" ? "Using \"Manual.txt\", " : "\"안내.txt\"에서 "
            XCTAssertTrue(answer.summary.contains(title == "Manual" ? "Using \"filename.txt\"," : "\"파일명.txt\"에서"), answer.summary)
            XCTAssertTrue(answer.factualCitations.isEmpty)
            let scoped = try await library.askVerified(prefix + query).answer
            XCTAssertEqual(scoped.factualCitations.first?.body, fact, scoped.summary)
        }
    }

    @MainActor
    func testKoreanVerifiedPeriodChecksExceptionsOutsideRankAndRecoversWithExplicitScope() async throws {
        let query = "보증 기간은 몇 년인가요?"
        let normal = "이 제품의 보증 기간은 구매일로부터 5년입니다."
        let library = AgentDocLibrary(indexURL: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        for i in 1...6 {
            try await library.importText(title: "일반\(i)", text: normal)
        }
        for phrase in [
            "대여 제품의 보증 기간은 구매일로부터 12개월입니다.",
            "보증기간은 설치일로부터 5년입니다.",
            "보증 기간은 90일입니다.",
            "보증기간: 30일",
            "보증 기간은 구매일로부터 1년이며 등록한 경우 5년입니다."
        ] {
            let extra = try await library.importText(title: "특약", text: phrase + "\n" +
                String(repeating: "이 부분에는 기타 부속품의 수량과 배송 방법이 나와 있습니다. ", count: 12))
            let result = try await library.askVerified(query)
            XCTAssertFalse(result.results.contains { $0.chunk.documentID == extra.id })
            XCTAssertEqual(result.answer.state, .insufficientEvidence, phrase + " → " + result.answer.summary)
            XCTAssertTrue(result.answer.factualCitations.isEmpty)
            let scoped = try await library.askVerified("\"일반1.txt\"에서 " + query)
            XCTAssertEqual(scoped.answer.evidenceDisposition, .factualAnswer, scoped.answer.summary)
            XCTAssertTrue(scoped.answer.summary.contains("5년"))
            try await library.removeDocument(id: extra.id)
        }
        try await library.importText(title: "발송", text: "보증서 발송 기간은 3일입니다. 제품 수명은 9년입니다.")
        let restored = try await library.askVerified(query)
        XCTAssertEqual(restored.answer.evidenceDisposition, .factualAnswer)
        for doc in await library.documents { try await library.removeDocument(id: doc.id) }
    }

    @MainActor
    func testVerifiedContradictionBeyondTopFiveAndRecovery() async throws {
        for english in [false, true] {
            let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            let library = AgentDocLibrary(indexURL: url)
            let query = english ? "What is the warranty period for Lumen D7?" : "보증 기간은 몇 년인가요?"
            let same = english ? "Lumen D7 warranty period is 5 years from purchase."
                               : "이 제품의 보증 기간은 구매일로부터 5년입니다."
            let equivalent = english ? "The warranty duration for Lumen D7 is 60 months from purchase."
                                     : "이 제품의 보증 기간은 구매일로부터 60개월입니다."
            for i in 1...7 {
                try await library.importText(title: "Revision \(i)", text: i == 7 ? equivalent : same)
            }
            let agreed = try await library.askVerified(query)
            XCTAssertEqual(agreed.answer.evidenceDisposition, .factualAnswer)
            let opposing = english ? "The warranty duration for Lumen D7 is 11 years from purchase."
                                    : "이 제품의 보증 기간은 구매일로부터 11년입니다."
            let exception = try await library.importText(title: "Update", text: opposing + "\n" +
                String(repeating: "This section describes delivery and accessories. ", count: 13))
            let uncertain = try await library.askVerified(query)
            XCTAssertEqual(uncertain.results.count, 5)
            XCTAssertFalse(uncertain.results.contains { $0.chunk.documentID == exception.id })
            XCTAssertEqual(uncertain.answer.state, .insufficientEvidence)
            XCTAssertTrue(uncertain.answer.factualCitations.isEmpty)
            let explicit = try await library.askVerified("Using \"Update.txt\", " + query)
            XCTAssertTrue(explicit.answer.summary.contains("11"), explicit.answer.summary)
            XCTAssertEqual(explicit.answer.factualCitations.map(\.sourceChunkID), [explicit.results.first?.chunk.id])
            try await library.removeDocument(id: exception.id)
            let restored = try await library.askVerified(query)
            XCTAssertEqual(restored.answer.evidenceDisposition, .factualAnswer)
            for doc in await library.documents { try await library.removeDocument(id: doc.id) }
        }
    }

    @MainActor
    func testVerifiedModelFirstQuestionDoesNotConfuseProductOrCondition() async throws {
        let library = AgentDocLibrary(indexURL: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        let source = try await library.importText(title: "North", text: "Lumen D7 standard warranty is 5 years from purchase.")
        try await library.importText(title: "South", text: "Lumen D8 standard warranty is 11 years from purchase.")
        let result = try await library.askVerified("What is the Lumen D7 standard warranty period?")
        XCTAssertTrue(result.answer.summary.contains("5 years"), result.answer.summary)
        let hit = try XCTUnwrap(result.answer.factualCitations.first)
        XCTAssertEqual(result.results.first(where: { $0.chunk.id == hit.sourceChunkID })?.chunk.documentID, source.id)
        let missing = try await library.askVerified("What is the Lumen D7 extended warranty period?")
        XCTAssertTrue(missing.answer.factualCitations.isEmpty)
        for doc in await library.documents { try await library.removeDocument(id: doc.id) }
    }

    @MainActor
    private func withWarrantyDocuments(
        first monthsOrYears: String,
        second otherMonthsOrYears: String,
        _ exercise: (AgentDocLibrary) async throws -> Void
    ) async throws {
        let indexURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("warranty-scope-\(UUID().uuidString).sqlite")
        defer { try? FileManager.default.removeItem(at: indexURL) }
        let library = AgentDocLibrary(indexURL: indexURL)
        let a = try await library.importText(
            title: "냉장고 보증서", text: "이 제품의 보증 기간은 구매일로부터 \(monthsOrYears)입니다."
        )
        do {
            let b = try await library.importText(
                title: "세탁기 보증서", text: "이 제품의 보증 기간은 구매일로부터 \(otherMonthsOrYears)입니다."
            )
            do {
                try await exercise(library)
            } catch {
                try? await library.removeDocument(id: b.id)
                throw error
            }
            try await library.removeDocument(id: b.id)
        } catch {
            try? await library.removeDocument(id: a.id)
            throw error
        }
        try await library.removeDocument(id: a.id)
    }

    @MainActor
    func testGenericWarrantyAsksWhichDocumentThenNamedRetryCitesRightOne() async throws {
        try await withWarrantyDocuments(first: "2년", second: "3년") { library in
            let generic = try await library.ask("보증 기간은 몇 년인가요?").answer
            XCTAssertEqual(generic.state, .insufficientEvidence)
            XCTAssertTrue(generic.summary.contains("문서마다 보증 기간이 다릅니다"))
            XCTAssertEqual(generic.sourceCount, 0)
            XCTAssertFalse(generic.summary.contains("2년"))
            XCTAssertFalse(generic.summary.contains("3년"))

            let retry = try await library.ask("세탁기 보증서에서 보증 기간은 몇 년인가요?").answer
            XCTAssertEqual(retry.state, .grounded)
            XCTAssertTrue(retry.summary.contains("3년"))
            XCTAssertTrue(retry.snippets.contains { $0.citation == "세탁기 보증서 · 줄 1–1" && $0.sourceChunkID != nil })
        }
    }

    @MainActor
    func testEquivalentTermsDoNotCreateAFalseConflict() async throws {
        try await withWarrantyDocuments(first: "2년", second: "24개월") { library in
            let generic = try await library.ask("보증 기간은 몇 년인가요?").answer
            XCTAssertEqual(generic.state, .grounded)
            XCTAssertTrue(generic.summary.contains("2년") || generic.summary.contains("24개월"))
        }
    }

    @MainActor
    private func withWarrantySections(
        _ text: String, _ exercise: (AgentDocLibrary) async throws -> Void
    ) async throws {
        let indexURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("warranty-sections-\(UUID().uuidString).sqlite")
        defer { try? FileManager.default.removeItem(at: indexURL) }
        let library = AgentDocLibrary(indexURL: indexURL)
        let document = try await library.importText(title: "통합 보증 안내", text: text)
        do {
            try await exercise(library)
        } catch {
            try? await library.removeDocument(id: document.id)
            throw error
        }
        try await library.removeDocument(id: document.id)
    }

    @MainActor
    func testConflictingSectionsOfOneWarrantyKeepBothCitations() async throws {
        let start = "이 제품의 보증 기간은 구매일로부터 2년입니다."
        let end = "이 제품의 보증 기간은 구매일로부터 3년입니다."
        // The first and fourth lines become two indexed sections of one document.
        try await withWarrantySections(start + "\n\n\n" + end) { library in
            let answer = try await library.ask("보증 기간은 몇 년인가요?").answer
            XCTAssertEqual(answer.state, .insufficientEvidence)
            XCTAssertTrue(answer.summary.contains("같은 문서"))
            XCTAssertFalse(answer.summary.contains("2년"))
            XCTAssertFalse(answer.summary.contains("3년"))
            XCTAssertEqual(answer.sourceCount, 2)
            XCTAssertTrue(answer.snippets.contains {
                $0.citation == "통합 보증 안내 · 줄 1–3" && $0.body.contains(start) && $0.sourceChunkID != nil
            })
            XCTAssertTrue(answer.snippets.contains {
                $0.citation == "통합 보증 안내 · 줄 4–4" && $0.body.contains(end) && $0.sourceChunkID != nil
            })
        }
    }

    @MainActor
    func testConflictingStatementsInOnePassageDoNotDuplicateCitation() async throws {
        try await withWarrantySections("보증 기간은 2년입니다. 보증 기간은 3년입니다.") { library in
            let answer = try await library.ask("보증 기간은 몇 년인가요?").answer
            XCTAssertEqual(answer.state, .insufficientEvidence)
            XCTAssertEqual(answer.sourceCount, 1)
            XCTAssertEqual(answer.snippets.count, 1)
            XCTAssertTrue(answer.snippets.first?.body.contains("2년") == true)
            XCTAssertTrue(answer.snippets.first?.body.contains("3년") == true)
        }
    }

    @MainActor
    func testEquivalentSectionsOfOneWarrantyRemainGrounded() async throws {
        try await withWarrantySections("보증 기간은 2년입니다.\n\n\n보증 기간은 24개월입니다.") { library in
            let answer = try await library.ask("보증 기간은 몇 년인가요?").answer
            XCTAssertEqual(answer.state, .grounded)
            XCTAssertEqual(answer.sourceCount, 1)
        }
    }
}
