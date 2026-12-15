import XCTest
import AgentDocCore

/// Compiles and runs the README quick-start sample with an isolated index.
/// The example build also type-checks the original Markdown block. Keep this in sync
/// with README.md "Quick start" step 3.
final class ReadmeSamples: XCTestCase {
    @MainActor
    func testReadmeQuickStart() async throws {
        let indexURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("agentdoccore-readme-\(UUID().uuidString).sqlite")
        defer { try? FileManager.default.removeItem(at: indexURL) }

        // README sample (indexURL only isolates the test's index file).
        let library = AgentDocLibrary(indexURL: indexURL)
        let document = try await library.importText(
            title: "냉장고 보증서",
            text: "이 제품의 보증 기간은 구매일로부터 2년입니다."
        )

        let result = try await library.ask("보증 기간은 몇 년인가요?")
        print(result.answer.summary)
        for snippet in result.answer.snippets {
            if snippet.sourceChunkID != nil { print(snippet.citation, snippet.body) }
        }

        XCTAssertEqual(result.answer.state, .grounded)
        XCTAssertNotNil(result.answer.snippets.first?.sourceChunkID)
        XCTAssertTrue(result.answer.summary.contains("2년"))
        try await library.removeDocument(id: document.id)
    }
}
