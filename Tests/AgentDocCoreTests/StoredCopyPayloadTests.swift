import CoreGraphics
import XCTest
@testable import AgentDocCore

/// Import used to validate the source PDF, copy it into stored
/// documents, and then build chunks from the source document. If the
/// source changed between validation and copying, the chunks
/// described a version of the file that citations would never
/// reopen. The payload is now built from the stored copy through
/// one helper shared with reprocessing, with the same validity,
/// lock, and page-count gates as import.
final class StoredCopyPayloadTests: XCTestCase {
    private func makeDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("agentdoccore-stored-copy-test-\(UUID().uuidString)",
                                    isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    /// Writes a valid PDF with the given number of blank pages.
    private func makePDF(at url: URL, pages: Int) throws {
        var mediaBox = CGRect(x: 0, y: 0, width: 612, height: 792)
        let context = try XCTUnwrap(CGContext(url as CFURL, mediaBox: &mediaBox, nil))
        for _ in 0..<pages {
            context.beginPDFPage(nil)
            context.endPDFPage()
        }
        context.closePDF()
    }

    func testPayloadDescribesTheStoredCopy() throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("stored.pdf")
        try makePDF(at: url, pages: 2)

        let payload = try DocumentImportService.payload(
            fromStoredCopyAt: url, title: "manual", storedFilename: "stored.pdf")

        XCTAssertEqual(payload.title, "manual")
        XCTAssertEqual(payload.storedFilename, "stored.pdf")
        XCTAssertEqual(payload.pageCount, 2)
        // Blank pages have no text layer, so nothing is searchable
        // and the document is flagged for review instead of ready.
        XCTAssertFalse(payload.hasSearchableText)
        XCTAssertTrue(payload.chunks.isEmpty)
        XCTAssertEqual(payload.processingState, .reviewNeeded)
    }

    func testUnreadableStoredCopyIsInvalidPDF() throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("stored.pdf")
        try Data("not a pdf".utf8).write(to: url)

        XCTAssertThrowsError(
            try DocumentImportService.payload(
                fromStoredCopyAt: url, title: "manual", storedFilename: "stored.pdf")
        ) {
            guard case DocumentImportError.invalidPDF = $0 else {
                return XCTFail("expected invalidPDF, got \($0)")
            }
        }
    }

    func testMissingStoredCopyIsInvalidPDF() throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        XCTAssertThrowsError(
            try DocumentImportService.payload(
                fromStoredCopyAt: directory.appendingPathComponent("missing.pdf"),
                title: "manual", storedFilename: "missing.pdf")
        ) {
            guard case DocumentImportError.invalidPDF = $0 else {
                return XCTFail("expected invalidPDF, got \($0)")
            }
        }
    }

    /// At import the payload title is the source filename's stem,
    /// which can be blank, whitespace-only, longer than the facade
    /// title limit, or carry newlines and bidirectional controls.
    /// `importText` rejects such titles, so the PDF payload must
    /// not store one either: the same normalization applies on the
    /// reprocessing path, whose stored title may predate it.
    func testPayloadTitleIsNormalized() throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("stored.pdf")
        try makePDF(at: url, pages: 1)

        func title(for raw: String) throws -> String {
            try DocumentImportService.payload(
                fromStoredCopyAt: url, title: raw, storedFilename: "stored.pdf").title
        }

        XCTAssertEqual(try title(for: "  사용 설명서  "), "사용 설명서")
        XCTAssertEqual(try title(for: ""), "제목 없는 문서")
        XCTAssertEqual(try title(for: "   \n\t "), "제목 없는 문서")
        XCTAssertEqual(try title(for: "계약서\n최종\t본"), "계약서 최종 본")
        // A right-to-left override in a filename must not survive
        // to spoof how the stored title displays.
        XCTAssertEqual(try title(for: "보고서\u{202E}fdp"), "보고서fdp")
        let long = String(repeating: "가", count: AgentDocLibraryLimits.maxTitleCharacters + 51)
        XCTAssertEqual(try title(for: long).count, AgentDocLibraryLimits.maxTitleCharacters)
        // Truncation must not leave a trailing space behind.
        let spaced = String(repeating: "a", count: AgentDocLibraryLimits.maxTitleCharacters - 1)
            + " b"
        XCTAssertEqual(try title(for: spaced).count, AgentDocLibraryLimits.maxTitleCharacters - 1)
    }
}
