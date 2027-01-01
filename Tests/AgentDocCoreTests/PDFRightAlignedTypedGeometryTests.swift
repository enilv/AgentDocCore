import CoreGraphics
import CoreText
import Foundation
import PDFKit
import XCTest
@testable import AgentDocCore

final class PDFRightAlignedTypedGeometryTests: XCTestCase {
    private let area = CGRect(x: 45, y: 37, width: 520, height: 732)
    private let schema: [PDFRightAlignedNumericColumn] = [
        .init(header: "Payload mass", unit: "kg", format: .integer),
        .init(header: "Margin", unit: "%", format: .decimal),
        .init(header: "Completed runs", unit: "cycles", format: .integer)
    ]

    @MainActor func testLongCompleteTableProvesStableEdgesAndThreeDifferentTypedCells() async throws {
        try await withPDF { lib, pdf, _ in
            let sample = try await lib.importPDF(at: pdf)
            let selections = [("Payload mass", "kg", "2,302"), ("Margin", "%", "-7.50"), ("Completed runs", "cycles", "+30")]
            var boxes: [CGRect] = []
            for (header, unit, expected) in selections {
                let answer = try await lib.inspectPDFTableCell(documentID: sample.id, pageNumber: 1,
                    request: request(label: "225", column: header, unit: unit))
                let evidence = try XCTUnwrap(answer)
                XCTAssertEqual(evidence.literalCell, expected)
                XCTAssertEqual(evidence.rowLabel, "225")
                XCTAssertEqual(evidence.columnLabel, header)
                XCTAssertEqual(evidence.unit, unit)
                XCTAssertTrue(evidence.unitLegendBounds.map { $0.minY > evidence.columnHeaderBounds.maxY } == true)
                XCTAssertEqual(evidence.documentID, sample.id)
                XCTAssertEqual(evidence.pageNumber, 1)
                XCTAssertTrue(area.contains(evidence.cellBounds))
                XCTAssertEqual(evidence.cellBounds.midY, evidence.rowLabelBounds.midY, accuracy: 1)
                boxes.append(evidence.cellBounds)
            }
            XCTAssertTrue(zip(boxes, boxes.dropFirst()).allSatisfy { $0.maxX < $1.minX })
            let different = try await lib.inspectPDFTableCell(documentID: sample.id, pageNumber: 1,
                request: request(label: "181", column: "Payload mass", unit: "kg"))
            XCTAssertEqual(different?.literalCell, "719")
            try await lib.removeDocument(id: sample.id)
        }
    }

    @MainActor func testInvalidGeometrySchemaAndOtherFormatsDoNotBecomeAssertions() async throws {
        try await withPDF { lib, pdf, folder in
            let rotated = folder.appendingPathComponent("rotated.pdf")
            let native = try XCTUnwrap(PDFDocument(url: pdf))
            native.page(at: 0)?.rotation = 90
            XCTAssertTrue(native.write(to: rotated))
            let sample = try await lib.importPDF(at: pdf)
            let turned = try await lib.importPDF(at: rotated)
            let digest = try await lib.importText(title: "Flattened view", text: "Batch Payload mass Margin Completed runs 225 2302 -7.50 30")
            let valid = request(label: "225", column: "Payload mass", unit: "kg")
            for page in 2...12 {
                let evidence = try await lib.inspectPDFTableCell(documentID: sample.id, pageNumber: page, request: valid)
                XCTAssertNil(evidence, "Unsupported page \(page) must refuse")
            }
            for (id, req) in [
                (turned.id, valid),
                (sample.id, .init(rightAlignedIn: area, rowHeader: "Batch", columns: [
                    .init(header: "Payload mass", unit: "KG", format: .integer), schema[1], schema[2]
                ], rowLabel: "225", columnLabel: "Payload mass", unit: "KG")),
                (digest.id, valid),
                (sample.id, request(label: "999", column: "Payload mass", unit: "kg")),
                (sample.id, request(label: "225", column: "Payload mass", unit: "%")),
                (sample.id, request(label: "225", column: "Payload", unit: "kg")),
                (sample.id, request(label: "225", column: "Payload mass", unit: "kg",
                                    region: CGRect(x: 45, y: 37, width: 520, height: 715))),
                (sample.id, request(label: "225", column: "Payload mass", unit: "kg",
                                    region: CGRect(x: 45, y: 37, width: 420, height: 732))),
                (sample.id, .init(rightAlignedIn: area, rowHeader: "Batch", columns: [
                    .init(header: "Payload mass", unit: "kg", format: .decimal), schema[1], schema[2]
                ], rowLabel: "225", columnLabel: "Payload mass", unit: "kg")),
                (sample.id, .init(rightAlignedIn: area, rowHeader: "Batch", columns: [schema[1], schema[0], schema[2]],
                                  rowLabel: "225", columnLabel: "Payload mass", unit: "kg")),
                (sample.id, .init(rightAlignedIn: area, rowHeader: "Batch", columns: [
                    .init(header: "Payload mass", unit: "%", format: .integer),
                    .init(header: "Margin", unit: "kg", format: .decimal), schema[2]
                ], rowLabel: "225", columnLabel: "Payload mass", unit: "%"))
            ] {
                let evidence = try await lib.inspectPDFTableCell(documentID: id, pageNumber: 1, request: req)
                XCTAssertNil(evidence, "A file type, cropped field, or guessed mapping must not be substituted")
            }
            for document in await lib.documents { try await lib.removeDocument(id: document.id) }
        }
    }

    private func request(label: String, column: String, unit: String, region: CGRect? = nil) -> PDFTableCellRequest {
        .init(rightAlignedIn: region ?? area, rowHeader: "Batch", columns: schema,
              rowLabel: label, columnLabel: column, unit: unit)
    }

    @MainActor private func withPDF(_ body: (AgentDocLibrary, URL, URL) async throws -> Void) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("Workshop production.pdf")
        var bounds = CGRect(x: 0, y: 0, width: 612, height: 792)
        let pdf = try XCTUnwrap(CGContext(file as CFURL, mediaBox: &bounds, nil))
        let font = CTFontCreateWithName("Helvetica" as CFString, 10, nil)
        func draw(_ text: String, x: CGFloat, y: CGFloat, centered: Bool = false) {
            let attributed = NSAttributedString(string: text, attributes: [
                NSAttributedString.Key(kCTFontAttributeName as String): font
            ])
            let line = CTLineCreateWithAttributedString(attributed)
            let width = CTLineGetTypographicBounds(line, nil, nil, nil)
            pdf.textPosition = CGPoint(x: x - (centered ? width / 2 : width), y: y)
            CTLineDraw(line, pdf)
        }
        for page in 1...12 {
            pdf.beginPDFPage(nil)
            defer { pdf.endPDFPage() }
            if page == 2 { pdf.fill(CGRect(x: 75, y: 600, width: 300, height: 120)); continue }
            if page != 3 { draw(page == 4 ? "(Units: kg, cycles, %)" : "(Units: kg, %, cycles)", x: 540, y: 755) }
            let scale: CGFloat = page == 12 ? 0.92 : 1
            let headerY: CGFloat = page == 12 ? 706 : 730
            draw("Batch", x: 102, y: headerY, centered: true)
            if page == 11 {
                draw("Payload mass and Margin", x: 280, y: 730, centered: true)
            } else {
                draw("Payload mass", x: 220, y: headerY, centered: true)
                draw(page == 6 ? "Payload mass" : "Margin", x: 340, y: page == 5 ? 716 : headerY, centered: true)
            }
            draw("Completed runs", x: 475, y: headerY, centered: true)
            for i in 0..<56 {
                let y = headerY - 26 - (CGFloat(i) * 12 * scale)
                if page == 7 && i == 18 {
                    for (text, x) in zip(["Batch", "Payload mass", "Margin", "Completed runs"], [102.0,220.0,340.0,475.0]) {
                        draw(text, x: x, y: y, centered: true)
                    }
                    continue
                }
                draw(String(181 + (page == 8 && i == 45 ? 44 : i)), x: 111, y: y)
                let count = i == 44 ? "2,302" : i == 0 ? "719" : "908"
                draw(count, x: page == 9 && i == 43 ? 263 : 272, y: y)
                if !(page == 10 && i == 36) { draw(i == 44 ? "-7.50" : "2.80", x: 397, y: y) }
                draw(i == 44 ? "+30" : "31", x: 534, y: y)
            }
        }
        pdf.closePDF()
        try await body(AgentDocLibrary(indexURL: root.appendingPathComponent("demo.sqlite")), file, root)
    }
}
