import Foundation
import XCTest
import AgentDocCore

final class WarrantyScopeTests: XCTestCase {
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
}
