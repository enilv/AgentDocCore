import AgentDocCore
import CoreText
import Foundation
import XCTest
@testable import AgentDocDemo

final class DemoResponseTests: XCTestCase {
    @MainActor
    func testSameTitleAndLineHaveDistinctReadingLabels() async throws {
        let library = AgentDocLibrary(indexURL: FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString + ".sqlite"))
        let short = "Northgate dispatch counter opens at nine…"
        for body in [short, String(repeating: "Routine work. ", count: 25) + short] {
            _ = try await library.importText(title: "Bulletin", text: body)
        }
        let response = DemoResponse(try await library.askVerified("What is the fee for the Northgate dispatch counter?"))
        XCTAssertNil(response.fact)
        XCTAssertEqual(response.candidates.count, 2)
        XCTAssertEqual(Set(response.candidates.map { $0.result.citation }).count, 1)
        XCTAssertEqual(Set(response.candidates.map { response.sourceName(for: $0) }).count, 2)
        for candidate in response.candidates {
            let preview = DemoPassagePreview(candidate)
            XCTAssertEqual(preview.isPartial, candidate.result.chunk.body != short)
            let inspection = try await library.inspectRelatedCandidate(candidate)
            XCTAssertEqual(inspection?.documentID, candidate.result.chunk.documentID)
            XCTAssertEqual(inspection?.passage, candidate.result.chunk.body)
        }
    }

    func testSampleInputRequiresVisibleContent() {
        XCTAssertFalse(DemoInput.hasContent(" \n\u{202E}\u{200D}\u{0000}"))
        XCTAssertTrue(DemoInput.hasContent("질문\u{200D}"))
        XCTAssertEqual(DemoWarrantySample.prompts, [DemoWarrantySample.question, DemoWarrantySample.missingQuestion])
    }

    @MainActor
    func testAnswerRelatedAndEmptyStaySeparate() async throws {
        let index = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".sqlite")
        let library = AgentDocLibrary(indexURL: index)
        let empty = DemoResponse(try await library.askVerified(DemoWarrantySample.question))
        XCTAssertNil(empty.fact)
        XCTAssertEqual(empty.heading, "관련 문단 없음")
        let doc = try await library.importText(title: DemoWarrantySample.title, text: DemoWarrantySample.text)
        let supported = DemoResponse(try await library.askVerified(DemoWarrantySample.question))
        XCTAssertTrue(supported.fact?.summary.contains("2년") == true)
        XCTAssertEqual(supported.fact?.factualCitations.count, 1)
        XCTAssertTrue(supported.candidates.isEmpty)
        let missing = DemoResponse(try await library.askVerified(DemoWarrantySample.missingQuestion))
        XCTAssertNil(missing.fact)
        XCTAssertFalse(missing.candidates.isEmpty)
        XCTAssertEqual(missing.heading, "근거 부족")
        try await library.removeDocument(id: doc.id)

        let manual = try await library.importText(title: "Manual", text: "제품의 보증 기간은 구매일로부터 2년입니다. 부품의 수리 비용은 7만원입니다.")
        let legacy = try await library.ask("보증 기간이 9년인가요?")
        XCTAssertEqual(legacy.answer.evidenceDisposition, .relatedOnly)
        let display = DemoResponse(legacy)
        XCTAssertNil(display.fact)
        XCTAssertFalse(display.candidates.isEmpty)
        XCTAssertEqual(display.heading, "근거 부족")
        XCTAssertFalse(display.guidance.contains("2년"))
        let candidate = try XCTUnwrap(display.candidates.first)
        let inspected = try await library.inspectRelatedCandidate(candidate)
        let originals = await library.documents
        XCTAssertNil(RelatedPDFTarget(try XCTUnwrap(inspected), documents: originals))
        try await library.removeDocument(id: manual.id)
    }
}

extension DemoResponseTests {
    @MainActor
    func testSourceRecovery() async throws {
        let library = AgentDocLibrary(indexURL: FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString + ".sqlite"))
        let manual = try await library.importText(title: "Quartz Manual", text: "The warranty duration for Quartz R2 is 7 years.")
        let notes = try await library.importText(title: "Regional Notes", text: "Office telephone extension 311.")
        let question = "what is the warranty duration for Quartz R2?"
        let excluded = try await library.askVerified("According to \"Regional Notes.txt\", " + question)
        let typo = try await library.askVerified("According to \"Quarts Manual.txt\", " + question)
        let valid = try await library.askVerified("According to \"Quartz Manual.txt\", " + question)
        XCTAssertEqual(valid.answer.factualCitations.count, 1)
        XCTAssertTrue(excluded.answer.factualCitations.isEmpty)
        XCTAssertTrue(typo.answer.factualCitations.isEmpty)
        XCTAssertEqual(valid.answer.summary, "The warranty duration for Quartz R2 is 7 years.")
        XCTAssertEqual(valid.answer.factualCitations.first?.body, valid.answer.summary)
        XCTAssertEqual(DemoResponse(typo).guidance, "지정한 이름과 일치하는 로컬 문서가 없습니다.")
        XCTAssertEqual(DemoResponse(excluded).guidance, "지정한 원본에서 질문의 근거를 확인하지 못했습니다.")
        try await library.removeDocument(id: manual.id)
        try await library.removeDocument(id: notes.id)

        // A literal model and coverage term now supports a verified period.
        // Switching the type of coverage must still withhold the same number.
        let sentence = "Quartz R2 standard warranty is 7 years from purchase."
        let replacement = try await library.importText(title: "Quartz Manual", text: sentence)
        let standard = try await library.askVerified("According to \"Quartz Manual.txt\", what is the Quartz R2 standard warranty period?")
        let fact = try XCTUnwrap(DemoResponse(standard).fact)
        XCTAssertEqual(fact.summary, sentence)
        XCTAssertEqual(fact.factualCitations.count, 1)
        XCTAssertEqual(fact.factualCitations.first?.body, sentence)
        let hit = try XCTUnwrap(standard.results.first?.chunk)
        XCTAssertEqual(hit.documentID, replacement.id)
        XCTAssertEqual(fact.factualCitations.first?.sourceChunkID, hit.id)
        let extended = try await library.askVerified("According to \"Quartz Manual.txt\", what is the Quartz R2 extended warranty period?")
        XCTAssertNil(DemoResponse(extended).fact)
        XCTAssertTrue(extended.answer.factualCitations.isEmpty)
        XCTAssertFalse(extended.relatedCandidates.isEmpty)
        try await library.removeDocument(id: replacement.id)
    }
}

extension DemoResponseTests {
    @MainActor
    func testPreviewCanBeCheckedWithoutPromotingItToAnAnswer() async throws {
        let library = AgentDocLibrary(indexURL: FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString + ".sqlite"))
        let body = String(repeating: "Ordinary archive notes and routine schedules. ", count: 8)
            + " The Northgate dispatch counter has a green door. No service fee is provided."
        let doc = try await library.importText(title: "Archive notice", text: body)
        let display = DemoResponse(try await library.askVerified("What is the service fee of the Northgate dispatch counter?"))
        let candidate = try XCTUnwrap(display.candidates.first)
        XCTAssertLessThan(candidate.navigationPreview.excerpt.count, body.count)
        let original = try await library.inspectRelatedCandidate(candidate)
        XCTAssertEqual(original?.passage, body)
        XCTAssertEqual(original?.location, .textLines(1...1))
        XCTAssertNil(display.fact)
        try await library.removeDocument(id: doc.id)
        let stale = try await library.inspectRelatedCandidate(candidate)
        XCTAssertNil(stale)
    }
}


extension DemoResponseTests {
    @MainActor
    func testRefusedTableLinksToOriginalPageWithoutPresentingAValue() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let url = root.appendingPathComponent("Tickets.pdf")
        var box = CGRect(x: 0, y: 0, width: 600, height: 800)
        let pdf = try XCTUnwrap(CGContext(url as CFURL, mediaBox: &box, nil))
        let font = CTFontCreateWithName("Helvetica" as CFString, 16, nil)
        for line in ["Archive cover", "Table 7: Paper tickets in West 2030/31 (thousands) 842"] {
            pdf.beginPDFPage(nil)
            pdf.textPosition = CGPoint(x: 32, y: 710)
            let text = NSAttributedString(string: line, attributes: [.init(kCTFontAttributeName as String): font])
            CTLineDraw(CTLineCreateWithAttributedString(text), pdf)
            pdf.endPDFPage()
        }
        pdf.closePDF()
        let library = AgentDocLibrary(indexURL: root.appendingPathComponent("index.sqlite"))
        let document = try await library.importPDF(at: url)
        let result = try await library.askVerified("In table 7, how many million paper tickets were there in West in 2030/31?")
        let display = DemoResponse(result)
        XCTAssertNil(display.fact)
        XCTAssertTrue(result.answer.factualCitations.isEmpty)
        XCTAssertTrue(display.guidance.contains("단위"), "\(display.guidance) / \(result.answer.summary)")
        XCTAssertFalse(display.guidance.contains("842"))
        let candidate = try XCTUnwrap(display.candidates.first)
        let source = try await library.inspectRelatedCandidate(candidate)
        XCTAssertEqual(source?.documentID, document.id)
        XCTAssertEqual(source?.location, .pdfPage(2))
        let inspection = try XCTUnwrap(source)
        let originals = await library.documents
        let target = try XCTUnwrap(RelatedPDFTarget(inspection, documents: originals))
        XCTAssertEqual(target.document.id, document.id)
        XCTAssertEqual(target.page, 2)
        let preview = try await library.previewPDFPage(documentID: target.document.id, pageNumber: target.page)
        XCTAssertFalse(try XCTUnwrap(preview).pngData.isEmpty)
        try await library.removeDocument(id: document.id)
        let remaining = await library.documents
        XCTAssertNil(RelatedPDFTarget(inspection, documents: remaining))
    }
}
