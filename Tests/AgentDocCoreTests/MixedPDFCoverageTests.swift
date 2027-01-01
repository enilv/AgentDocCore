import CoreGraphics
import CoreText
import PDFKit
import XCTest
import AgentDocCore

final class MixedPDFCoverageTests: XCTestCase {
    @MainActor
    func testPublicImportSeparatesPartialCoverageFromFullCoverage() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let library = AgentDocLibrary(indexURL: folder.appendingPathComponent("index.sqlite"))
        let mixedURL = folder.appendingPathComponent("Mixed service guide.pdf")
        let fullURL = folder.appendingPathComponent("Full service guide.pdf")
        try makePDF(at: mixedURL, rasterSecondPage: true)
        try makePDF(at: fullURL, rasterSecondPage: false)
        let original = try XCTUnwrap(PDFDocument(url: mixedURL))
        XCTAssertEqual(original.pageCount, 2)
        XCTAssertTrue(original.page(at: 1)?.string?.isEmpty ?? true)

        let mixed = try await library.importPDF(at: mixedURL)
        do {
            XCTAssertEqual(mixed.pageCount, 2)
            XCTAssertTrue(mixed.detailSummary.contains("1/2"), mixed.detailSummary)
            XCTAssertTrue(mixed.detailSummary.contains("검색되지"), mixed.detailSummary)
            let known = try await library.ask("What is the Aero warranty period?")
            XCTAssertEqual(known.answer.state, .grounded)
            let source = try XCTUnwrap(known.answer.snippets.first?.sourceChunkID)
            let result = try XCTUnwrap(known.results.first { $0.chunk.id == source })
            XCTAssertEqual(result.chunk.documentID, mixed.id)
            XCTAssertEqual(result.chunk.pageNumber, 1)
            let unknown = try await library.ask("What is the Boreal voltage?")
            XCTAssertEqual(unknown.answer.state, .insufficientEvidence)
            XCTAssertEqual(unknown.answer.sourceCount, 0)
            XCTAssertFalse(unknown.results.contains { $0.chunk.pageNumber == 2 })

            let full = try await library.importPDF(at: fullURL)
            do {
                XCTAssertEqual(full.pageCount, 2)
                XCTAssertTrue(full.detailSummary.contains("2/2"), full.detailSummary)
                XCTAssertFalse(full.detailSummary.contains("검색되지"), full.detailSummary)
                let result = try await library.ask("What is the Boreal voltage?")
                XCTAssertEqual(result.answer.state, .grounded)
                let source = try XCTUnwrap(result.answer.snippets.first?.sourceChunkID)
                XCTAssertEqual(result.results.first { $0.chunk.id == source }?.chunk.documentID, full.id)
                XCTAssertEqual(result.results.first { $0.chunk.id == source }?.chunk.pageNumber, 2)
            } catch {
                try await library.removeDocument(id: full.id)
                throw error
            }
            try await library.removeDocument(id: full.id)
        } catch {
            try await library.removeDocument(id: mixed.id)
            throw error
        }
        try await library.removeDocument(id: mixed.id)
    }

    private func makePDF(at url: URL, rasterSecondPage: Bool) throws {
        var bounds = CGRect(x: 0, y: 0, width: 612, height: 792)
        let pdf = try XCTUnwrap(CGContext(url as CFURL, mediaBox: &bounds, nil))
        let font = CTFontCreateWithName("Helvetica" as CFString, 14, nil)
        func draw(_ text: String, in context: CGContext) {
            let attributes: [NSAttributedString.Key: Any] = [.init(kCTFontAttributeName as String): font]
            context.textPosition = CGPoint(x: 40, y: 60)
            CTLineDraw(CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: attributes)), context)
        }
        pdf.beginPDFPage(nil)
        draw("The Aero warranty period is 24 months under normal service conditions.", in: pdf)
        pdf.endPDFPage()
        pdf.beginPDFPage(nil)
        let voltage = "The Boreal supply voltage is 180 V for the standard test configuration."
        if rasterSecondPage {
            let image = try XCTUnwrap(CGContext(data: nil, width: 612, height: 792,
                bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
            image.setFillColor(gray: 1, alpha: 1)
            image.fill(bounds)
            image.setFillColor(gray: 0, alpha: 1)
            draw(voltage, in: image)
            pdf.draw(try XCTUnwrap(image.makeImage()), in: bounds)
        } else {
            draw(voltage, in: pdf)
        }
        pdf.endPDFPage()
        pdf.closePDF()
    }
}
