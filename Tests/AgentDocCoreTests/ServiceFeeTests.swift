import AgentDocCore
import XCTest

final class ServiceFeeTests: XCTestCase {
    @MainActor
    func testServiceChargesNeedTheirOwnEvidence() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".sqlite")
        defer { try? FileManager.default.removeItem(at: url) }
        let library = AgentDocLibrary(indexURL: url)
        let warranty = try await library.importText(title: "냉장고 보증서", text: """
            냉장고 보증 안내
            이 제품의 보증 기간은 구매일로부터 2년입니다.
            보증 기간 안에는 무상 수리를 받을 수 있습니다.
            """)
        let missing = try await library.ask("냉장고 출장비는 얼마예요?").answer
        try await library.removeDocument(id: warranty.id)
        XCTAssertEqual(missing.state, .insufficientEvidence)
        XCTAssertFalse(missing.summary.contains("2년"))

        let guide = try await library.importText(title: "난방기 점검", text: "난방기 점검 비용은 무료입니다.")
        let free = try await library.ask("난방기 점검비는 얼마인가요?").answer
        try await library.removeDocument(id: guide.id)
        XCTAssertTrue(free.summary.contains("무료"), free.summary)

        let notice = try await library.importText(title: "식기세척기 방문 서비스", text: """
            식기세척기 설치비는 45000원입니다. 식기세척기 출장비는 17000원입니다.
            """)
        let visit = try await library.ask("식기세척기 출장 비용이 얼마나 들어요?").answer
        let setup = try await library.ask("식기세척기 설치비가 얼마야?").answer
        let delivery = try await library.ask("식기세척기 배송비는 얼마예요?").answer
        try await library.removeDocument(id: notice.id)
        XCTAssertEqual(visit.state, .grounded)
        XCTAssertTrue(visit.summary.contains("17000원"), visit.summary)
        XCTAssertFalse(visit.summary.contains("45000원"))
        XCTAssertTrue(setup.summary.contains("45000원"))
        XCTAssertEqual(delivery.state, .insufficientEvidence)
        XCTAssertFalse(delivery.snippets.contains { $0.sourceChunkID != nil })
    }
}
