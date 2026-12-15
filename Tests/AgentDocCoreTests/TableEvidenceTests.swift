import XCTest
import AgentDocCore

final class TableEvidenceTests: XCTestCase {
    @MainActor
    private func ask(_ query: String, in text: String) async throws -> DocumentQuestionResult {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        let library = AgentDocLibrary(indexURL: url)
        let document = try await library.importText(title: "Synthetic inventory", text: text)
        let result: DocumentQuestionResult
        do { result = try await library.ask(query) }
        catch {
            try await library.removeDocument(id: document.id)
            throw error
        }
        try await library.removeDocument(id: document.id)
        return result
    }

    @MainActor
    func testLiteralSubjectAndSourceLines() async throws {
        let table = "품목\t무게\t가격\n파란 상자\t3.2 kg\t5300원\n노란 상자\t1.6 kg\t2500원"
        let result = try await ask("노란 상자의 무게는 얼마인가요?", in: table)
        XCTAssertEqual(result.answer.state, .grounded)
        XCTAssertTrue(result.answer.summary.contains("노란 상자\t1.6 kg\t2500원"))
        XCTAssertFalse(result.answer.summary.contains("3.2 kg"))
        let snippet = try XCTUnwrap(result.answer.snippets.first)
        XCTAssertEqual(snippet.body, table)
        XCTAssertTrue(snippet.citation.contains("줄 1–3"))
        XCTAssertEqual(snippet.sourceChunkID, result.results.first?.chunk.id)
        let missing = try await ask("빨간 상자의 무게는 얼마인가요?", in: table)
        XCTAssertEqual(missing.answer.state, .insufficientEvidence)
        let generic = try await ask("빨간 상자의 무게는 얼마인가요?", in: "품목\t무게\n상자\t3.5 kg")
        XCTAssertEqual(generic.answer.state, .insufficientEvidence)
    }

    @MainActor
    func testColumnUnitsAndEmptyCells() async throws {
        let query = "T315의 정격 출력은 얼마인가요?"
        for value in ["", "80 Wh", "42 kg", "미기재"] {
            let table = "모델\t정격 출력\t입력 전압\nT315\t\(value)\t24 V\nT3150\t700 W\t48 V"
            let result = try await ask(query, in: table)
            XCTAssertEqual(result.answer.state, .insufficientEvidence, value)
            XCTAssertFalse(result.answer.summary.contains("700 W"))
        }
        let header = "| 모델 | 정격 출력 (W) | 전압 |\n| --- | --- | --- |"
        let result = try await ask(query, in: header + "\n| T315 | 360 | 24 V |\n| T3150 | 700 | 48 V |")
        XCTAssertEqual(result.answer.state, .grounded)
        XCTAssertTrue(result.answer.summary.contains(header))
        XCTAssertTrue(result.answer.summary.contains("| T315 | 360 | 24 V |"))
        XCTAssertFalse(result.answer.summary.contains("700"))
    }

    @MainActor
    func testAmbiguousHeadersAndRows() async throws {
        let query = "B84의 무게는 얼마인가요?"
        for table in [
            "| 모델 | 무게 | 무게 |\n| --- | --- | --- |\n| B84 | 2 kg | 5 kg |",
            "모델\t무게 (kg)\nB84\t3.5\nB84\t4.5",
            "모델\t무게\t색상\nB84\t7 kg",
            "모델\t무게 (kg)\nB84\t15 W"
        ] {
            let result = try await ask(query, in: table)
            XCTAssertEqual(result.answer.state, .insufficientEvidence, table)
        }
    }
}
