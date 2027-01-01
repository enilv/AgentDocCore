import AgentDocCore
import XCTest

final class ServiceFeeTests: XCTestCase {
    @MainActor
    func testRoleDoesNotEstablishSalaryOrExamFee() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".sqlite")
        defer { try? FileManager.default.removeItem(at: url) }
        let library = AgentDocLibrary(indexURL: url)
        for (query, unrelated, supported) in [
            ("통역사 연봉은 얼마인가요?", "통역사 교육비는 50000원입니다.", "통역사 연봉은 4500만원입니다."),
            ("통역사 시험 응시료는 얼마인가요?", "통역사 시험 교재는 20000원입니다.", "통역사 시험 응시료는 30000원입니다."),
            ("What is the translator salary?", "The translator course costs $400.", "The translator salary is $55000."),
            ("What is the translator exam fee?", "The translator course fee is $400.", "The translator exam fee is $80.")
        ] {
            let other = try await library.importText(title: "Overview", text: unrelated)
            let held = try await library.ask(query).answer
            try await library.removeDocument(id: other.id)
            XCTAssertEqual(held.state, .insufficientEvidence, query)
            XCTAssertEqual(held.sourceCount, 0, query)
            let source = try await library.importText(title: "Details", text: supported)
            let answer = try await library.ask(query).answer
            try await library.removeDocument(id: source.id)
            XCTAssertEqual(answer.state, .grounded, query)
            XCTAssertEqual(answer.summary, supported, query)
        }
    }

    @MainActor
    func testFreeRepairNeedsAnExplicitPolicy() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".sqlite")
        defer { try? FileManager.default.removeItem(at: url) }
        let library = AgentDocLibrary(indexURL: url)
        let term = "이 제품의 보증 기간은 구매일로부터 2년입니다."
        let coverage = "보증 기간 안에는 무상 수리를 받을 수 있습니다."
        let question = "냉장고 고장 나면 공짜로 수리받을 수 있어?"
        let document = try await library.importText(title: "냉장고 보증서", text: "냉장고 보증 안내\n" + term + "\n" + coverage)
        let repair = try await library.ask(question).answer
        let period = try await library.ask("보증 기간은 몇 년인가요?").answer
        try await library.removeDocument(id: document.id)
        XCTAssertEqual(repair.state, .grounded)
        XCTAssertEqual(repair.summary, coverage)
        XCTAssertTrue(repair.snippets.first?.body.contains(coverage) == true)
        XCTAssertTrue(period.summary.contains("2년"))

        let paid = try await library.importText(title: "세탁기 안내", text: "세탁기 보증 기간은 1년입니다. 세탁기 수리는 유료입니다.")
        let denied = try await library.ask("세탁기 수리도 무료인가요?").answer
        try await library.removeDocument(id: paid.id)
        XCTAssertEqual(denied.summary, "세탁기 수리는 유료입니다.")

        let other = try await library.importText(title: "냉장고 보증서", text: term + " 설치는 무료입니다. 수리 접수는 평일에 가능합니다.")
        let unsupported = try await library.ask(question).answer
        try await library.removeDocument(id: other.id)
        XCTAssertEqual(unsupported.state, .insufficientEvidence)
        XCTAssertEqual(unsupported.sourceCount, 0)
    }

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
