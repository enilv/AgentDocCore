import CoreGraphics
import CoreText
import Foundation
import ImageIO
import XCTest
@testable import AgentDocCore

final class PDFUnheadedCountGeometryTests: XCTestCase {
    private let area = CGRect(x: 40, y: 385, width: 550, height: 230)
    private let labelBand = CGRect(x: 40, y: 385, width: 150, height: 230)

    @MainActor
    func testExplicitUnheadedAxisRecoversBoundedUnitlessCount() async throws {
        try await withPDF { lib, id in
            let rain = try await lib.inspectPDFTableCell(documentID: id, pageNumber: 2,
                request: request(row: "Birch samples", column: "Rain"))
            let dry = try await lib.inspectPDFTableCell(documentID: id, pageNumber: 2,
                request: request(row: "Birch samples", column: "Dry"))
            XCTAssertEqual(rain?.literalCell, "42")
            XCTAssertEqual(dry?.literalCell, "8")
            XCTAssertEqual(rain?.unit, "")
            XCTAssertTrue(rain?.unitlessCount == true)
            XCTAssertTrue(rain.map { labelBand.contains($0.rowLabelBounds) && $0.cellBounds.minX > 346 } == true)
            XCTAssertEqual(rain?.documentID, id)
            XCTAssertEqual(rain?.pageNumber, 2)
        }
    }

    @MainActor
    func testRequiresCompleteExactOrderedHeaderAndUnambiguousIntegerRows() async throws {
        try await withPDF { lib, id in
            let ordinary = request(row: "Birch samples", column: "Rain")
            for (page, test) in [
                (1, ordinary), // picture only
                (3, ordinary), // missing cell on a remaining row
                (4, ordinary), // header appears in different physical order
                (5, ordinary), // two integer fragments merged by text reading
                (6, ordinary), // off-center value, outside expected column group
                (7, ordinary), // stacked/multi-header admits nothing
                (2, request(row: "Pine samples", column: "Rain")),
                (2, .init(unitlessCountIn: area, rowLabelBand: labelBand,
                          headers: ["Dry", "Rain"], rowLabel: "Birch samples", columnLabel: "Rain")), // omitted header
                (2, .init(unitlessCountIn: area, rowLabelBand: .init(x: 40, y: 385, width: 390, height: 230),
                          headers: ["Dry", "Rain", "Snow"], rowLabel: "Birch samples", columnLabel: "Rain")),
                (8, .init(unitlessCountIn: area, rowLabelBand: labelBand, headers: ["Dry", "Rain (kg)", "Snow"],
                          rowLabel: "Birch samples", columnLabel: "Rain (kg)")), // explicit unlike unit
                (9, ordinary), // integer value next to an unknown printed unit
                (10, .init(unitlessCountIn: area, rowLabelBand: labelBand, headers: ["Dry", "Rain dr", "Snow"],
                           rowLabel: "Birch samples", columnLabel: "Rain dr")), // unsuffixed printed unit or uncertain schema
            ] {
                let answer = try await lib.inspectPDFTableCell(documentID: id, pageNumber: page, request: test)
                XCTAssertNil(answer, "Physical page \(page) must not assert a count")
            }
        }
    }

    @MainActor
    func testPreviewRelativeSelectionRoundTripsToTheOriginalPDFCell() async throws {
        try await withPDF { lib, id in
            let loaded = try await lib.previewPDFPage(documentID: id, pageNumber: 2)
            let preview = try XCTUnwrap(loaded)
            let source = try XCTUnwrap(CGImageSourceCreateWithData(preview.pngData as CFData, nil))
            let image = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
            XCTAssertEqual(CGFloat(image.width) / CGFloat(image.height), 612.0 / 792.0, accuracy: 0.001)
            XCTAssertLessThanOrEqual(max(image.width, image.height), 1500)
            let region = preview.originalBounds(for: preview.normalizedBounds(for: area))
            XCTAssertEqual(region.minY, area.minY, accuracy: 1e-7)
            XCTAssertEqual(region.minX, area.minX, accuracy: 1e-7)
            let band = CGRect(x: region.minX, y: region.minY, width: labelBand.width, height: region.height)
            let request = PDFTableCellRequest(unitlessCountIn: region, rowLabelBand: band,
                headers: ["Dry", "Rain", "Snow"], rowLabel: "Birch samples", columnLabel: "Rain")
            let evidence = try await lib.inspectPDFTableCell(documentID: id, pageNumber: 2, request: request)
            let result = try XCTUnwrap(evidence)
            XCTAssertEqual(result.literalCell, "42")
            let visible = preview.normalizedBounds(for: result.cellBounds)
            XCTAssertGreaterThan(visible.minX, 0.5)
            XCTAssertLessThan(visible.minY, 0.5)
            XCTAssertTrue(preview.normalizedBounds(for: region).contains(visible))
            let wrongPage = try await lib.inspectPDFTableCell(documentID: id, pageNumber: 1, request: request)
            XCTAssertNil(wrongPage)
            let unavailable = try await lib.previewPDFPage(documentID: UUID(), pageNumber: 1)
            XCTAssertNil(unavailable)
        }
    }

    private func request(row: String, column: String) -> PDFTableCellRequest {
        .init(unitlessCountIn: area, rowLabelBand: labelBand, headers: ["Dry", "Rain", "Snow"],
              rowLabel: row, columnLabel: column)
    }

    @MainActor private func withPDF(_ work: (AgentDocLibrary, UUID) async throws -> Void) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("Storm samples.pdf")
        var pageBounds = CGRect(x: 0, y: 0, width: 612, height: 792)
        let pdf = try XCTUnwrap(CGContext(url as CFURL, mediaBox: &pageBounds, nil))
        let font = CTFontCreateWithName("Helvetica" as CFString, 17, nil)
        let x: [CGFloat] = [257, 361, 477]
        func draw(_ s: String, _ center: CGFloat, _ y: CGFloat) {
            let attr = NSAttributedString(string: s, attributes: [NSAttributedString.Key(kCTFontAttributeName as String): font])
            let line = CTLineCreateWithAttributedString(attr)
            let width = CTLineGetTypographicBounds(line, nil, nil, nil)
            pdf.textPosition = CGPoint(x: center - width / 2, y: y)
            CTLineDraw(line, pdf)
        }
        for page in 1...10 {
            pdf.beginPDFPage(nil)
            if page == 1 {
                pdf.fill(CGRect(x: 80, y: 460, width: 240, height: 78))
            } else {
                let headings = page == 4 ? ["Dry", "Snow", "Rain"] : page == 8 ? ["Dry", "Rain (kg)", "Snow"] : page == 10 ? ["Dry", "Rain dr", "Snow"] : ["Dry", "Rain", "Snow"]
                for i in headings.indices { draw(headings[i], x[i], page == 7 && i == 1 ? 543 : 575) }
                draw("Birch samples", 111, 510)
                draw("Aspen samples", 111, 451)
                draw("8", x[0], 510); draw(page == 9 ? "42 dr" : "42", page == 6 ? x[1] + 38 : x[1], 510); draw("13", x[2], 510)
                draw("51", x[0], 451); if page != 3 { draw("21", x[1], 451) }; draw("2", x[2], 451)
                if page == 5 { draw("34", x[1] + 34, 510) }
            }
            pdf.endPDFPage()
        }
        pdf.closePDF()
        let lib = AgentDocLibrary(indexURL: root.appendingPathComponent("db.sqlite"))
        let doc = try await lib.importPDF(at: url)
        try await work(lib, doc.id)
        try await lib.removeDocument(id: doc.id)
    }
}
