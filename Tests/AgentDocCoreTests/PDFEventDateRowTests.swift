import CoreGraphics
import CoreText
import Foundation
import XCTest
@testable import AgentDocCore

final class PDFEventDateRowTests: XCTestCase {
    @MainActor
    func testOriginalDateRowsSeparateRolesAndRefuseAmbiguity() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("date-rows-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("Synthetic exhibit calendar.pdf")
        var page = CGRect(x: 0, y: 0, width: 680, height: 720)
        let pdf = try XCTUnwrap(CGContext(url as CFURL, mediaBox: &page, nil))
        let font = CTFontCreateWithName("Helvetica" as CFString, 13, nil)
        func draw(_ text: String, _ x: CGFloat, _ y: CGFloat) {
            let attrs: [NSAttributedString.Key: Any] = [.init(kCTFontAttributeName as String): font]
            let line = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: attrs))
            pdf.textMatrix = .identity
            pdf.textPosition = .init(x: x, y: y)
            CTLineDraw(line, pdf)
        }
        for variant in 0..<7 {
            pdf.beginPDFPage(nil)
            let swapped = variant == 5
            draw("Event", 48, 595)
            draw(swapped ? "Application deadline" : "Event dates", 247, 595)
            draw(variant == 3 ? "Website" : swapped ? "Event dates" : "Application deadline", 456, 595)
            // Interleaved drawing order and very different adjacent dates.
            draw("2027-04-09", 456, 500)
            draw("Cedar Fair", 48, 500)
            draw("2027-05-20", 247, 500)
            if variant != 1 { draw(swapped ? "2027-07-20" : "2027-05-03", 456, variant == 2 ? 532 : 550) }
            draw(variant == 4 ? "Cedar Fair" : "Fern Show", 48, 550)
            let event = variant == 6 ? "2027-02-29" : "2027-07-20 ~ 2027-07-22"
            draw(swapped ? "2027-05-03" : event, 247, 550)
            pdf.endPDFPage()
        }
        for variant in 0..<7 {
            pdf.beginPDFPage(nil)
            draw("개최 일정", 78, 595)
            draw("전시회명", 251, 595)
            draw("장소", 405, 595)
            draw("홈페이지", 552, 595)

            draw("2027-06-03", 48, 425)
            draw("Fern Show", 238, 425)
            draw("South", 260, 407)
            draw("신청 마감: 2027-05-31", 505, 407)
            draw("North", 260, 502)
            draw("Hall 3", 405, 508)
            draw(variant == 3 ? "9-21 ~ 9-23" : "2027-09-21", 48, 520)
            draw("Fern Show", 238, 520)
            if variant != 1 {
                draw(variant == 2 ? "발표 예정: 2027-08-01" : "신청 마감: 2027-08-01", 505, variant == 4 ? 471 : 501)
            }
            if variant == 5 { draw("신청 마감: 2027-08-02", 505, 519) }
            if variant == 6 { draw("Leave This Row Unclear", 238, 471) }
            pdf.endPDFPage()
        }
        pdf.closePDF()
        let library = AgentDocLibrary(indexURL: root.appendingPathComponent("index.sqlite"), backend: RuleBasedIntelligenceBackend())
        let document = try await library.importPDF(at: url)
        do {
            let request = PDFEventDateRowRequest(region: .init(x: 40, y: 481, width: 602, height: 140), eventLabel: "Fern Show")
            let found = try await library.inspectPDFEventDateRow(documentID: document.id, pageNumber: 1, request: request)
            let proof = try XCTUnwrap(found)
            XCTAssertEqual(proof.documentID, document.id)
            XCTAssertEqual(proof.pageNumber, 1)
            XCTAssertEqual(proof.eventLabel, "Fern Show")
            XCTAssertEqual(proof.eventDate, "2027-07-20 ~ 2027-07-22")
            XCTAssertEqual(proof.applicationDeadline, "2027-05-03")
            XCTAssertEqual(proof.eventLabelBounds.midY, proof.applicationDeadlineBounds.midY, accuracy: 1)
            XCTAssertGreaterThan(proof.applicationDeadlineBounds.minX, proof.eventDateBounds.maxX)
            for invalid in [2, 3, 4, 5, 7] {
                let unknown = try await library.inspectPDFEventDateRow(documentID: document.id, pageNumber: invalid, request: request)
                XCTAssertNil(unknown, "page \(invalid) must not become evidence")
            }
            let reversed = try await library.inspectPDFEventDateRow(documentID: document.id, pageNumber: 6, request: request)
            XCTAssertEqual(reversed?.eventDate, "2027-07-20")
            XCTAssertEqual(reversed?.applicationDeadline, "2027-05-03")
            let wrappedRequest = PDFEventDateRowRequest(region: .init(x: 40, y: 391, width: 627, height: 230), eventLabel: "Fern Show North")
            let wrapped = try await library.inspectPDFEventDateRow(documentID: document.id, pageNumber: 8, request: wrappedRequest)
            let wrappedProof = try XCTUnwrap(wrapped)
            XCTAssertEqual(wrappedProof.eventLabel, "Fern Show North")
            XCTAssertEqual(wrappedProof.eventDate, "2027-09-21")
            XCTAssertEqual(wrappedProof.applicationDeadline, "2027-08-01")
            XCTAssertGreaterThan(wrappedProof.eventDateBounds.midY, wrappedProof.applicationDeadlineBounds.midY)
            for invalid in 9...14 {
                let refused = try await library.inspectPDFEventDateRow(documentID: document.id,
                                                                     pageNumber: invalid, request: wrappedRequest)
                XCTAssertNil(refused, "Notes page \(invalid) must not become evidence")
            }
            try await library.removeDocument(id: document.id)
            let removed = try await library.inspectPDFEventDateRow(documentID: document.id, pageNumber: 1, request: request)
            XCTAssertNil(removed)
        } catch {
            try? await library.removeDocument(id: document.id)
            throw error
        }
    }
}
