import Foundation
import XCTest
import AgentDocCore

final class CancellationFeeOptionsTests: XCTestCase {
    @MainActor
    func testUnqualifiedFeeKeepsBothTimesAndNamedTimeStillReturnsOne() async throws {
        let indexURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("cancellation-options-\(UUID().uuidString).sqlite")
        defer { try? FileManager.default.removeItem(at: indexURL) }
        let library = AgentDocLibrary(indexURL: indexURL)
        let earlier = "출발 하루 전 취소하면 취소 수수료는 0원입니다."
        let sameDay = "당일에 취소하면 취소 수수료는 20,000원입니다."
        let document = try await library.importText(title: "예약 취소 정책", text: earlier + " " + sameDay)
        do {
            let general = try await library.ask("취소 수수료는 얼마인가요?").answer
            XCTAssertEqual(general.state, .grounded)
            XCTAssertTrue(general.summary.contains(earlier))
            XCTAssertTrue(general.summary.contains(sameDay))
            XCTAssertEqual(general.sourceCount, 1)
            XCTAssertTrue(general.snippets.contains { $0.citation == "예약 취소 정책 · 줄 1–1" && $0.sourceChunkID != nil })
            let today = try await library.ask("당일 취소 수수료는 얼마인가요?").answer
            XCTAssertEqual(today.state, .grounded)
            XCTAssertEqual(today.summary, sameDay)
        } catch {
            try? await library.removeDocument(id: document.id)
            throw error
        }
        try await library.removeDocument(id: document.id)
    }
}
