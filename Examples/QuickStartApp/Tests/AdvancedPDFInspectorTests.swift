import AgentDocCore
import AppKit
import CoreText
import Foundation
import PDFKit
import SwiftUI
import XCTest
@testable import AgentDocDemo

final class AdvancedPDFInspectorTests: XCTestCase {
    private let lines = "Mass | kg | integer\nMargin | % | decimal"
    private let note = "(Units: kg, %)"

    func testAdvancedInputRequiresKnownExactOrderedUnitsAndNumericType() {
        XCTAssertNotNil(PDFInspectorSchema(rowHeader: "Batch", columnLines: lines, copiedLegend: note))
        for (axis, columns, legend) in [
            ("", lines, note),
            ("Batch", lines, ""),
            ("Batch", lines, "(Units: %, kg)"),
            ("Batch", lines, "kg, %"),
            ("Batch", "Mass | kg | nominal\nMargin | % | decimal", note),
            ("Batch", "Mass | kg | integer\nMass | % | decimal", note),
            ("Mass", lines, note),
            ("Batch", "Mass | kg | integer", "(Units: kg)")
        ] {
            XCTAssertNil(PDFInspectorSchema(rowHeader: axis, columnLines: columns, copiedLegend: legend),
                         "Unexpected admission: \(axis), \(columns), \(legend)")
        }
    }

    func testChangingAdvancedLegendModeOrColumnTypingInvalidatesPreviousEvidence() throws {
        typealias Review = PDFInspectionReview<String>
        var review = Review()
        let crop = CGRect(x: 0.1, y: 0.1, width: 0.8, height: 0.8)
        let doc = UUID()
        let correct = try XCTUnwrap(PDFInspectorSchema(rowHeader: "Batch", columnLines: lines, copiedLegend: note))
        let original = Review.Input(source: .init(document: doc, page: 2), crop: crop, bandWidth: 0,
                                    headers: "", row: "24", column: "Mass", advanced: correct)
        review.select(crop)
        let ticket = review.begin(original)
        var changed: [Review.Input] = []
        for schema in [
            PDFInspectorSchema(rowHeader: "Batch", columnLines: lines, copiedLegend: "(Unit: kg, %)"),
            PDFInspectorSchema(rowHeader: "Batch", columnLines: lines.replacingOccurrences(of: "integer", with: "decimal"),
                               copiedLegend: note),
            nil
        ] {
            var newer = original
            newer.advanced = schema
            changed.append(newer)
        }
        for newer in changed {
            XCTAssertNotEqual(newer, original)
            review.finish(ticket, current: newer, result: "842", notice: "")
            XCTAssertNil(review.result)
        }
        review.invalidate(clearCrop: true)
        review.finish(ticket, current: original, result: "842", notice: "")
        XCTAssertNil(review.crop)
        XCTAssertNil(review.result)
    }

    @MainActor func testTypedAndOrdinaryWorkflowsDispatchThroughSameLibrary() async throws {
        try await withLibrary { root, library in
            let typed = root.appendingPathComponent("Typed measurements.pdf")
            try fixture(typed, typed: true)
            let ordinary = root.appendingPathComponent("Ordinary counts.pdf")
            try fixture(ordinary, typed: false)
            let typedDoc = try await library.importPDF(at: typed)
            let ordinaryDoc = try await library.importPDF(at: ordinary)
            let schema = try XCTUnwrap(PDFInspectorSchema(rowHeader: "Batch", columnLines: lines, copiedLegend: note))
            let deliberatelyWrongLegend = try XCTUnwrap(PDFInspectorSchema(rowHeader: "Batch", columnLines: lines,
                                                                          copiedLegend: "(Unit: kg, %)"))
            let typedCrop = CGRect(x: 32, y: 399, width: 530, height: 269)
            let first = try await check(library, doc: typedDoc, page: 1, crop: typedCrop,
                                        schema: schema, row: "24", column: "Mass")
            XCTAssertEqual(first?.literalCell, "842")
            XCTAssertEqual(first?.unit, "kg")
            XCTAssertNotNil(first?.unitLegendBounds)
            let wrong = try await check(library, doc: typedDoc, page: 1, crop: typedCrop,
                                        schema: deliberatelyWrongLegend, row: "24", column: "Mass")
            XCTAssertNil(wrong, "Correct units alone do not replace the copied source legend")
            let second = try await check(library, doc: typedDoc, page: 1, crop: typedCrop,
                                         schema: schema, row: "24", column: "Margin")
            XCTAssertEqual(second?.literalCell, "-7.50")
            XCTAssertTrue(try XCTUnwrap(first).cellBounds.maxX < XCTUnwrap(second).cellBounds.minX)
            let basic = try await check(library, doc: ordinaryDoc, page: 1,
                 crop: CGRect(x: 50, y: 470, width: 490, height: 190), schema: nil, row: "Aprons", column: "Gold")
            XCTAssertEqual(basic?.literalCell, "41")
            XCTAssertEqual(basic?.unit, "")
            XCTAssertNil(basic?.unitLegendBounds)
            for doc in await library.documents { try await library.removeDocument(id: doc.id) }
        }
    }

    @MainActor func testOptionalPublicTypedPreviewWorkflow() async throws {
        guard let original = ProcessInfo.processInfo.environment["AGENTDOC_QA_KOREA_P37"] else {
            throw XCTSkip("External publisher PDF is deliberately not checked into Git")
        }
        try await withLibrary { _, library in
            let doc = try await library.importPDF(at: URL(fileURLWithPath: original))
            let koreanLines = "출생아 수 | 명 | 정수\n조출생률 | 인구 1천 명당 명 | 소수\n합계출산율 | 가임 여자 1명당 명 | 소수"
            let note = "(단위: 명, 인구 1천 명당 명, 가임 여자 1명당 명)"
            let schema = try XCTUnwrap(PDFInspectorSchema(rowHeader: "연도", columnLines: koreanLines, copiedLegend: note))
            let crop = CGRect(x: 80, y: 50, width: 470, height: 716)
            var indexed: [PDFTableCellEvidence] = []
            for (heading, amount, unit) in [
                ("출생아 수", "254,341", "명"), ("조출생률", "5.0", "인구 1천 명당 명"),
                ("합계출산율", "0.80", "가임 여자 1명당 명")
            ] {
                let answer = try await check(library, doc: doc, page: 37, crop: crop, schema: schema,
                                             row: "2025", column: heading)
                let evidence = try XCTUnwrap(answer)
                XCTAssertEqual(evidence.literalCell, amount)
                XCTAssertEqual(evidence.unit, unit)
                if let last = indexed.last {
                    XCTAssertLessThan(last.cellBounds.maxX, evidence.cellBounds.minX)
                    XCTAssertEqual(last.cellBounds.midY, evidence.cellBounds.midY, accuracy: 0.1)
                }
                indexed.append(evidence)
            }
            print("QUICKSTART-PUBLIC:", indexed.map(\.literalCell))
            if let out = ProcessInfo.processInfo.environment["AGENTDOC_QA_SCREEN_PATH"] {
                let capture = PDFAdvancedSchemaFields(rowHeader: .constant("연도"), columnLines: .constant(koreanLines),
                                                       copiedLegend: .constant(note), valid: true)
                    .padding(20).frame(width: 590).background(Color.white).environment(\.colorScheme, .light)
                // Keep the host offscreen. ImageRenderer does not support
                // AppKit-backed text inputs and produces placeholder blocks.
                let host = NSHostingView(rootView: capture)
                let frame = CGRect(x: 0, y: 0, width: 590, height: 305)
                let window = NSWindow(contentRect: frame, styleMask: [.borderless], backing: .buffered, defer: false)
                window.contentView = host
                host.frame = frame
                host.layoutSubtreeIfNeeded()
                let rep = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                host.cacheDisplay(in: host.bounds, to: rep)
                try XCTUnwrap(rep.representation(using: .png, properties: [:])).write(to: URL(fileURLWithPath: out))
                XCTAssertFalse(window.isVisible)
            }
            try await library.removeDocument(id: doc.id)
        }
    }

    @MainActor private func check(_ library: AgentDocLibrary, doc: UserDocument, page: Int, crop: CGRect,
                                  schema: PDFInspectorSchema?, row: String, column: String) async throws -> PDFTableCellEvidence? {
        typealias Review = PDFInspectionReview<PDFTableCellEvidence>
        let loaded = try await library.previewPDFPage(documentID: doc.id, pageNumber: page)
        let preview = try XCTUnwrap(loaded)
        let rectangle = preview.normalizedBounds(for: crop)
        var review = Review()
        // Use the same user's applied percent input path, without a private UI mock.
        let percent: (CGFloat) -> String = { String($0 * 100) }
        review.selectPercentages(x: percent(rectangle.minX), y: percent(rectangle.minY),
                                 width: percent(rectangle.width), height: percent(rectangle.height))
        let input = Review.Input(source: .init(document: doc.id, page: page),
            crop: try XCTUnwrap(review.crop), bandWidth: 0.25, headers: "Blue,Gold", row: row, column: column,
            advanced: schema)
        let ticket = review.begin(input)
        let request = try XCTUnwrap(input.request(using: preview))
        let result = try await library.inspectPDFTableCell(documentID: doc.id, pageNumber: page, request: request)
        review.finish(ticket, current: input, result: result, notice: "")
        if let verified = review.result {
            XCTAssertEqual(verified.documentID, doc.id)
            XCTAssertEqual(verified.pageNumber, page)
            XCTAssertTrue(rectangle.contains(preview.normalizedBounds(for: verified.cellBounds)))
            if let note = verified.unitLegendBounds {
                XCTAssertTrue(rectangle.contains(preview.normalizedBounds(for: note)))
            }
        }
        return review.result
    }

    @MainActor private func withLibrary(_ work: (URL, AgentDocLibrary) async throws -> Void) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try await work(root, AgentDocLibrary(indexURL: root.appendingPathComponent("inspection.sqlite")))
    }

    private func fixture(_ url: URL, typed: Bool) throws {
        var media = CGRect(x: 0, y: 0, width: 612, height: 792)
        let pdf = try XCTUnwrap(CGContext(url as CFURL, mediaBox: &media, nil))
        pdf.beginPDFPage(nil)
        let font = CTFontCreateWithName("Helvetica" as CFString, 13, nil)
        func draw(_ text: String, _ x: CGFloat, _ y: CGFloat, right: Bool = false) {
            let line = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: [
                NSAttributedString.Key(kCTFontAttributeName as String): font
            ]))
            let width = CTLineGetTypographicBounds(line, nil, nil, nil)
            pdf.textPosition = CGPoint(x: x - width / (right ? 1 : 2), y: y)
            CTLineDraw(line, pdf)
        }
        if typed {
            draw("(Units: kg, %)", 527, 642, right: true)
            draw("Batch", 105, 616); draw("Mass", 240, 616); draw("Margin", 430, 616)
            for i in 0..<6 {
                let y = CGFloat(591-28*i)
                draw(String(21+i), 115, y, right: true)
                draw(i == 3 ? "842" : "521", 266, y, right: true)
                draw(i == 3 ? "-7.50" : "2.38", 470, y, right: true)
            }
        } else {
            draw("Blue", 254, 622); draw("Gold", 429, 622)
            draw("Aprons", 100, 580); draw("11", 254, 580); draw("41", 429, 580)
            draw("Coats", 100, 533); draw("32", 254, 533); draw("94", 429, 533)
        }
        pdf.endPDFPage()
        pdf.closePDF()
    }
}
