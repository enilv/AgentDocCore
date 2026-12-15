import XCTest
@testable import AgentDocCore

final class AgentDocCoreTests: XCTestCase {
    func testNormalizerStripsPunctuationAndLowercases() {
        XCTAssertEqual(
            SearchTextNormalizer.normalize("보증 기간은, 몇 년인가요?"),
            "보증 기간은 몇 년인가요"
        )
        XCTAssertEqual(SearchTextNormalizer.normalize("Model X-100!"), "model x 100")
    }

    @MainActor
    func testImportTextThenAskReturnsGroundedAnswer() async throws {
        let indexURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("agentdoccore-test-\(UUID().uuidString).sqlite")
        defer { try? FileManager.default.removeItem(at: indexURL) }
        let library = AgentDocLibrary(indexURL: indexURL)
        let document = try await library.importText(
            title: "냉장고 보증서",
            text: """
            냉장고 보증 안내
            이 제품의 보증 기간은 구매일로부터 2년입니다.
            보증 기간 안에는 무상 수리를 받을 수 있습니다.
            """
        )
        let result = try await library.ask("보증 기간은 몇 년인가요?")
        try await library.removeDocument(id: document.id)
        XCTAssertEqual(result.answer.state, .grounded)
        XCTAssertFalse(result.answer.snippets.isEmpty)
        XCTAssertTrue(result.answer.snippets[0].citation.contains("냉장고 보증서"))
    }

    @MainActor
    func testAskWithoutDocumentsReportsNoDocuments() async throws {
        let indexURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("agentdoccore-test-\(UUID().uuidString).sqlite")
        defer { try? FileManager.default.removeItem(at: indexURL) }
        let library = AgentDocLibrary(indexURL: indexURL)
        let result = try await library.ask("보증 기간은 몇 년인가요?")
        XCTAssertEqual(result.answer.state, .noDocuments)
    }

    func testRuleBasedBackendIsAvailable() async {
        let backend = RuleBasedIntelligenceBackend()
        let available = await backend.isAvailable
        XCTAssertTrue(available)
        XCTAssertEqual(backend.providerLabel, "Local rules")
    }
}
