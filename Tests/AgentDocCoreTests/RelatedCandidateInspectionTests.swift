import Foundation
import CoreGraphics
import CoreText
import PDFKit
import XCTest
@testable import AgentDocCore

final class RelatedCandidateInspectionTests: XCTestCase {
    @MainActor
    func testPlaceholderOnlyExtractionIsNotSearchableAndMixedTextKeepsItsLocation() async throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let library = AgentDocLibrary(indexURL: root.appendingPathComponent("index.sqlite"),
            backend: RuleBasedIntelligenceBackend(), deleteStoredFile: { _ in },
            writeStoredText: { name, data in try data.write(to: root.appendingPathComponent(name)) },
            resolveRelatedOriginal: { root.appendingPathComponent($0) })
        for text in ["\u{FFFD}\u{FFFD}", "\u{FFFC}", " \u{FEFF}\u{FFFC}\r\n\u{200D}\u{FFFD}"] {
            do {
                try await library.importText(title: "Damaged", text: text)
                XCTFail("Placeholder-only extraction was accepted")
            } catch AgentDocLibraryError.emptyText {}
        }
        let records = await library.documents
        XCTAssertTrue(records.isEmpty)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: root.path).isEmpty)

        let raw = "Archive \u{FFFD}\r\nThe Northgate dispatch counter has a green door.\r\n\u{FFFC}"
        let doc = try await library.importText(title: "Archive", text: raw)
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent(doc.storedFilename)), Data(raw.utf8))
        let answer = try await library.askVerified("What is the service fee of the Northgate dispatch counter?")
        XCTAssertTrue(answer.answer.factualCitations.isEmpty)
        let hit = try XCTUnwrap(answer.relatedCandidates.first)
        let inspection = try await library.inspectRelatedCandidate(hit)
        XCTAssertEqual(inspection?.location, .textLines(1...3))
        XCTAssertEqual(inspection?.passage, raw.replacingOccurrences(of: "\r\n", with: "\n"))
        try await library.removeDocument(id: doc.id)
    }

    private func directory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    @MainActor
    func testAskVerifiedCandidateOpensTextOnlyWhileOriginalAndLibraryMatch() async throws {
        let root = try directory()
        let library = AgentDocLibrary(indexURL: root.appendingPathComponent("index.sqlite"),
            backend: RuleBasedIntelligenceBackend(), deleteStoredFile: { _ in },
            writeStoredText: { name, bytes in try bytes.write(to: root.appendingPathComponent(name)) },
            resolveRelatedOriginal: { name in root.appendingPathComponent(name) })
        let text = "Archive notice\nThe Northgate dispatch counter has a green door.\nThe desk opens before the afternoon session."
        let doc = try await library.importText(title: "Archive notice", text: text)
        let answer = try await library.askVerified("What is the service fee of the Northgate dispatch counter?")
        XCTAssertEqual(answer.answer.evidenceDisposition, .relatedOnly)
        XCTAssertTrue(answer.answer.factualCitations.isEmpty)
        let hit = try XCTUnwrap(answer.relatedCandidates.first)
        let opened = try await library.inspectRelatedCandidate(hit)
        let located = try XCTUnwrap(opened)
        XCTAssertEqual(located.documentID, doc.id)
        XCTAssertEqual(located.documentTitle, doc.title)
        XCTAssertEqual(located.location, .textLines(try XCTUnwrap(hit.result.chunk.sourceLineRange)))
        XCTAssertEqual(located.passage, hit.result.chunk.body)

        let url = root.appendingPathComponent(doc.storedFilename)
        try Data(text.replacingOccurrences(of: "green", with: "white").utf8).write(to: url)
        let changed = try await library.inspectRelatedCandidate(hit)
        XCTAssertNil(changed)
        try Data(text.utf8).write(to: url)
        let other = AgentDocLibrary(indexURL: root.appendingPathComponent("other.sqlite"))
        let foreign = try await other.inspectRelatedCandidate(hit)
        XCTAssertNil(foreign)
        try await library.removeDocument(id: doc.id)
        let removed = try await library.inspectRelatedCandidate(hit)
        XCTAssertNil(removed)
    }

    @MainActor
    func testOriginalPDFPhysicalPageAndByteExactPassage() throws {
        let root = try directory()
        let url = root.appendingPathComponent("sample.pdf")
        let first = "Other location: the loading station faces the parking court."
        let second = "The Northgate dispatch counter has a green door beside the loading court."
        var bounds = CGRect(x: 0, y: 0, width: 720, height: 400)
        let context = try XCTUnwrap(CGContext(url as CFURL, mediaBox: &bounds, nil))
        for line in [first, second] {
            context.beginPDFPage(nil)
            context.textPosition = CGPoint(x: 40, y: 300)
            let attributed = NSAttributedString(string: line, attributes: [
                NSAttributedString.Key(kCTFontAttributeName as String): CTFontCreateWithName("Helvetica" as CFString, 12, nil)
            ])
            CTLineDraw(CTLineCreateWithAttributedString(attributed), context)
            context.endPDFPage()
        }
        context.closePDF()
        let document = UserDocument(title: "Public synthetic dispatch guide", categoryRaw: "Other", pageCount: 2,
            sourceFormat: "PDF", processingStateRaw: "ready", storedFilename: url.lastPathComponent, hasSearchableText: true)
        let pdf = try XCTUnwrap(PDFDocument(url: url))
        let body = try XCTUnwrap(pdf.page(at: 1)?.string)
        let row = try XCTUnwrap(DocumentImportService.chunks(onPage: body, pageNumber: 2, startingOrdinal: 0).first)
        var chunk = DocumentChunk(documentID: document.id, documentTitle: document.title, pageNumber: 2,
            ordinal: row.ordinal, title: row.title, body: row.body, normalizedText: row.normalizedText)
        let opened = try XCTUnwrap(RelatedCandidateInspection.inspect(chunk: chunk, document: document, at: url))
        XCTAssertEqual(opened.location, .pdfPage(2))
        XCTAssertEqual(opened.passage, row.body)
        chunk.pageNumber = 1
        XCTAssertNil(try RelatedCandidateInspection.inspect(chunk: chunk, document: document, at: url))
        chunk.pageNumber = 2
        chunk.body += " changed"
        XCTAssertNil(try RelatedCandidateInspection.inspect(chunk: chunk, document: document, at: url))
    }
}
