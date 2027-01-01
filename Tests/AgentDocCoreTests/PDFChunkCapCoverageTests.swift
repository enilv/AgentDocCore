import AgentDocCore
import CoreGraphics
import CoreText
import XCTest

final class PDFChunkCapCoverageTests: XCTestCase {
    @MainActor
    func testCappedPublicImportReportsBothLimitAndExcludedPages() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("Synthetic service archive.pdf")
        try makePDF(at: url)
        let library = AgentDocLibrary(indexURL: folder.appendingPathComponent("index.sqlite"))
        let doc = try await library.importPDF(at: url)
        do {
            XCTAssertEqual(doc.pageCount, 1_201)
            XCTAssertTrue(doc.detailSummary.contains("1200/1201"), doc.detailSummary)
            XCTAssertTrue(doc.detailSummary.contains("검색되지"), doc.detailSummary)
            XCTAssertTrue(doc.detailSummary.contains("청크 한도"), doc.detailSummary)
            let indexed = try await library.ask("What is the Aero warranty period?")
            XCTAssertEqual(indexed.answer.state, .grounded)
            let source = try XCTUnwrap(indexed.answer.snippets.first?.sourceChunkID)
            XCTAssertEqual(indexed.results.first { $0.chunk.id == source }?.chunk.documentID, doc.id)
            XCTAssertEqual(indexed.results.first { $0.chunk.id == source }?.chunk.pageNumber, 1)
            let excluded = try await library.ask("What is the Boreal supply voltage?")
            XCTAssertEqual(excluded.answer.state, .insufficientEvidence)
            XCTAssertEqual(excluded.answer.sourceCount, 0)
            XCTAssertFalse(excluded.results.contains { $0.chunk.pageNumber == 1_201 })
        } catch {
            try await library.removeDocument(id: doc.id)
            throw error
        }
        try await library.removeDocument(id: doc.id)
    }

    private func makePDF(at url: URL) throws {
        var bounds = CGRect(x: 0, y: 0, width: 612, height: 792)
        let pdf = try XCTUnwrap(CGContext(url as CFURL, mediaBox: &bounds, nil))
        let font = CTFontCreateWithName("Helvetica" as CFString, 12, nil)
        let attributes: [NSAttributedString.Key: Any] = [.init(kCTFontAttributeName as String): font]
        for page in 1...1_201 {
            let text: String
            switch page {
            case 1: text = "The Aero warranty period is 24 months under normal service conditions."
            case 1_201: text = "The Boreal supply voltage is 180 V for the standard test configuration."
            default: text = "Archive leaf \(page) contains synthetic prose about coastal vegetation."
            }
            pdf.beginPDFPage(nil)
            pdf.textPosition = CGPoint(x: 40, y: 60)
            CTLineDraw(CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: attributes)), pdf)
            pdf.endPDFPage()
        }
        pdf.closePDF()
    }
}
