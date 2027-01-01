import CoreGraphics
import CoreText
import Foundation
import XCTest
@testable import AgentDocCore

final class PDFTableCellGeometryTests: XCTestCase {
    @MainActor
    func testPartialTextMustNotCertifyAnOutlinedDigitOrSign() async throws {
        try await withImportedPDF { library, id in
            for page in 7...9 {
                let result = try await library.inspectPDFTableCell(documentID: id, pageNumber: page,
                    request: request(row: "Moss", column: "After (kPa)", unit: "kPa"))
                XCTAssertNil(result?.literalCell, "Incomplete PDF text on page \(page)")
            }
        }
    }
    let selection = CGRect(x: 43, y: 393, width: 530, height: 214)
    let schema = ["Line", "Before (kPa)", "After (kPa)", "Heat (°C)"]

    @MainActor
    func testImportedNativePDFMatchesRowAndColumnAndReturnsSourceGeometry() async throws {
        try await withImportedPDF { library, documentID in
            let result = try await library.inspectPDFTableCell(documentID: documentID, pageNumber: 2,
                request: request(row: "Moss", column: "After (kPa)", unit: "kPa"))
            let evidence = try XCTUnwrap(result)
            XCTAssertEqual(evidence.documentID, documentID)
            XCTAssertEqual(evidence.pageNumber, 2)
            XCTAssertEqual(evidence.tableRegion, selection)
            XCTAssertEqual(evidence.literalCell, "37")
            XCTAssertEqual(evidence.unit, "kPa")
            XCTAssertEqual(evidence.rowLabel, "Moss")
            XCTAssertEqual(evidence.columnLabel, "After (kPa)")
            XCTAssertTrue(evidence.cellBounds.minX > 322 && evidence.cellBounds.maxX < 360, "\(evidence.cellBounds)")
            XCTAssertEqual(evidence.cellBounds.midY, evidence.rowLabelBounds.midY, accuracy: 2)
            XCTAssertGreaterThan(evidence.columnHeaderBounds.minY, evidence.cellBounds.maxY)
            XCTAssertTrue(selection.contains(evidence.cellBounds))
            let adjacent = try await library.inspectPDFTableCell(documentID: documentID, pageNumber: 2,
                request: request(row: "Moss", column: "Before (kPa)", unit: "kPa"))
            XCTAssertEqual(adjacent?.literalCell, "81")
            let next = try await library.inspectPDFTableCell(documentID: documentID, pageNumber: 2,
                request: request(row: "Ivy", column: "After (kPa)", unit: "kPa"))
            XCTAssertEqual(next?.literalCell, "93")
        }
    }

    @MainActor
    func testMissingCellWrongUnitWrongPageAndUnsafeLayoutDoNotProduceEvidence() async throws {
        try await withImportedPDF { library, documentID in
            let cases: [(Int, PDFTableCellRequest)] = [
                (2, .init(region: selection, headers: ["Line", "Before (kPa)", "After (KPa)", "Heat (°C)"],
                          rowLabel: "Moss", columnLabel: "After (KPa)", unit: "KPa")),
                (1, request(row: "Moss", column: "After (kPa)", unit: "kPa")), // no text
                (2, request(row: "Fern", column: "After (kPa)", unit: "kPa")), // blank target, neighbor value
                (2, request(row: "Moss", column: "After (kPa)", unit: "Pa")), // wrong request unit
                (2, request(row: "Ivy", column: "Before (kPa)", unit: "kPa")), // inline contradicts header
                (2, request(row: "Pine", column: "After (kPa)", unit: "kPa")), // no literal row
                (2, .init(region: CGRect(x: 300, y: 393, width: 245, height: 214), headers: schema,
                          rowLabel: "Moss", columnLabel: "After (kPa)", unit: "kPa")), // clipped schema
                (3, request(row: "Moss", column: "After (kPa)", unit: "kPa")), // duplicate row label
                (4, request(row: "Moss", column: "After (kPa)", unit: "kPa")), // stacked header
                (5, request(row: "Moss", column: "After (kPa)", unit: "kPa")), // two values in the same column
            ]
            for (page, candidate) in cases {
                let evidence = try await library.inspectPDFTableCell(documentID: documentID, pageNumber: page, request: candidate)
                XCTAssertNil(evidence, "page \(page), row \(candidate.rowLabel), column \(candidate.columnLabel)")
            }
            try await library.removeDocument(id: documentID)
            let removed = try await library.inspectPDFTableCell(documentID: documentID, pageNumber: 2,
                request: request(row: "Moss", column: "After (kPa)", unit: "kPa"))
            XCTAssertNil(removed)
        }
    }

    @MainActor
    func testPressurePrefixesMustAgreeAcrossSelectionSchemaAndPrintedHeader() async throws {
        try await withImportedPDF { library, id in
            for (before, after, expected) in [
                ("MPa", "after (MPa)", "37"),
                ("MPa", "After (mPa)", nil),
                ("mPa", "After (MPa)", nil)
            ] {
                let selectionRequest = PDFTableCellRequest(region: selection,
                    headers: ["Line", "Before (\(before))", "After (MPa)", "Heat (°C)"],
                    rowLabel: "Moss", columnLabel: after, unit: "MPa")
                let cell = try await library.inspectPDFTableCell(documentID: id, pageNumber: 6,
                    request: selectionRequest)
                XCTAssertEqual(cell?.literalCell, expected, "\(before), \(after)")
            }
        }
    }

    private func request(row: String, column: String, unit: String) -> PDFTableCellRequest {
        .init(region: selection, headers: schema, rowLabel: row, columnLabel: column, unit: unit)
    }

    @MainActor private func withImportedPDF(_ exercise: (AgentDocLibrary, UUID) async throws -> Void) async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("Synthetic pump comparison.pdf")
        var bounds = CGRect(x: 0, y: 0, width: 612, height: 792)
        let context = try XCTUnwrap(CGContext(url as CFURL, mediaBox: &bounds, nil))
        let font = CTFontCreateWithName("Helvetica" as CFString, 14, nil)
        func draw(_ text: String, _ x: CGFloat, _ y: CGFloat) {
            let attrs: [NSAttributedString.Key: Any] = [.init(kCTFontAttributeName as String): font]
            let line = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: attrs))
            context.textMatrix = .identity
            context.textPosition = CGPoint(x: x, y: y)
            CTLineDraw(line, context)
        }
        func headers(_ stacked: Bool = false) {
            draw("Line", 58, 567); draw("Before (kPa)", 172, 567)
            draw("After (kPa)", 311, stacked ? 544 : 567); draw("Heat (°C)", 456, 567)
        }
        func row(_ name: String, _ before: String, _ after: String?, _ heat: String, y: CGFloat) {
            // Deliberately interleave drawing order; rely on glyph geometry.
            if let after { draw(after, 326, y) }
            draw(name, 60, y); draw(heat, 475, y); draw(before, 187, y)
        }
        context.beginPDFPage(nil)
        context.setFillColor(red: 0.3, green: 0.3, blue: 0.3, alpha: 1)
        context.fillEllipse(in: CGRect(x: 75, y: 450, width: 300, height: 150))
        context.endPDFPage()
        context.beginPDFPage(nil)
        headers()
        row("Fern", "18", nil, "22", y: 526)
        row("Moss", "81", "37", "11", y: 490)
        row("Ivy", "82 Pa", "93", "15", y: 455)
        context.endPDFPage()
        context.beginPDFPage(nil)
        headers()
        row("Moss", "44", "21", "11", y: 512); row("Moss", "44", "62", "15", y: 465)
        context.endPDFPage()
        context.beginPDFPage(nil)
        headers(true)
        row("Moss", "81", "37", "11", y: 499)
        context.endPDFPage()
        context.beginPDFPage(nil)
        headers()
        row("Moss", "81", "37", "11", y: 490); draw("46", 369, 490)
        context.endPDFPage()
        context.beginPDFPage(nil)
        draw("Line", 58, 567); draw("Before (MPa)", 172, 567)
        draw("After (MPa)", 311, 567); draw("Heat (°C)", 456, 567)
        row("Moss", "81", "37", "11", y: 490)
        context.endPDFPage()
        // Paths are visible in the original, but missing from the text layer.
        for page in 7...9 {
            context.beginPDFPage(nil)
            headers()
            row("Moss", "81", page == 9 ? nil : "37", "11", y: 490)
            context.setStrokeColor(gray: 0, alpha: 1)
            context.setLineWidth(1.4)
            if page == 8 {
                context.strokeLineSegments(between: [CGPoint(x: 319, y: 494), CGPoint(x: 324, y: 494)])
            } else {
                context.strokeEllipse(in: CGRect(x: page == 9 ? 327 : 343, y: 490, width: 6, height: 10))
            }
            context.endPDFPage()
        }
        context.closePDF()

        let library = AgentDocLibrary(indexURL: dir.appendingPathComponent("index.sqlite"))
        let document = try await library.importPDF(at: url)
        do { try await exercise(library, document.id) }
        catch { try? await library.removeDocument(id: document.id); throw error }
        if await library.documents.contains(where: { $0.id == document.id }) {
            try await library.removeDocument(id: document.id)
        }
    }
}
