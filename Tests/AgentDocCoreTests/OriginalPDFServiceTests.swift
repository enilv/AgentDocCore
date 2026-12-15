import CoreGraphics
import XCTest
@testable import AgentDocCore

/// A stored PDF original is read back long after import, so the viewer
/// path enforces the same kind of gate as the text path: a regular,
/// non-symlink file within the engine's byte and page ceilings,
/// checked before PDFKit parses anything. The ceilings are the
/// engine's (200 MB / 5,000 pages), not the public facade's, so
/// engine-imported documents still open.
final class OriginalPDFServiceTests: XCTestCase {
    private func makeDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("agentdoccore-original-pdf-test-\(UUID().uuidString)",
                                    isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    /// Writes a valid one-page PDF with no text layer.
    private func makePDF(at url: URL) throws {
        var mediaBox = CGRect(x: 0, y: 0, width: 612, height: 792)
        let context = try XCTUnwrap(CGContext(url as CFURL, mediaBox: &mediaBox, nil))
        context.beginPDFPage(nil)
        context.endPDFPage()
        context.closePDF()
    }

    func testLoadsValidStoredPDF() throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("stored.pdf")
        try makePDF(at: url)

        let prepared = try OriginalPDFService.load(at: url, pageNumber: 1)
        XCTAssertEqual(prepared.pageIndex, 0)

        XCTAssertThrowsError(try OriginalPDFService.load(at: url, pageNumber: 2)) {
            XCTAssertEqual($0 as? OriginalPDFError, .invalidPage)
        }
    }

    func testOversizedStoredPDFIsRejectedBeforeParsing() throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("stored.pdf")

        // Sparse file just past the ceiling: its bytes are not a PDF,
        // so fileUnavailable (not unreadablePDF) proves the size gate
        // ran before PDFKit.
        FileManager.default.createFile(atPath: url.path, contents: nil)
        let handle = try FileHandle(forWritingTo: url)
        try handle.truncate(atOffset: UInt64(DocumentImportEngine.maxPDFBytes + 1))
        try handle.close()

        XCTAssertThrowsError(try OriginalPDFService.load(at: url, pageNumber: 1)) {
            XCTAssertEqual($0 as? OriginalPDFError, .fileUnavailable)
        }
    }

    func testSymlinkedStoredPDFIsNotFollowed() throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let target = directory.appendingPathComponent("target.pdf")
        try makePDF(at: target)
        let link = directory.appendingPathComponent("stored.pdf")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)

        XCTAssertThrowsError(try OriginalPDFService.load(at: link, pageNumber: 1)) {
            XCTAssertEqual($0 as? OriginalPDFError, .fileUnavailable)
        }
    }

    func testMissingOrNonRegularStoredPDFIsUnavailable() throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        XCTAssertThrowsError(
            try OriginalPDFService.load(
                at: directory.appendingPathComponent("missing.pdf"), pageNumber: 1)
        ) {
            XCTAssertEqual($0 as? OriginalPDFError, .fileUnavailable)
        }
        XCTAssertThrowsError(try OriginalPDFService.load(at: directory, pageNumber: 1)) {
            XCTAssertEqual($0 as? OriginalPDFError, .fileUnavailable)
        }
    }

    func testPageCountCeilingMatchesEngineLimit() throws {
        XCTAssertEqual(
            try OriginalPDFService.pageIndex(
                for: DocumentImportEngine.maxPDFPages,
                actualPageCount: DocumentImportEngine.maxPDFPages),
            DocumentImportEngine.maxPDFPages - 1)
        XCTAssertThrowsError(
            try OriginalPDFService.pageIndex(
                for: 1, actualPageCount: DocumentImportEngine.maxPDFPages + 1)
        ) {
            XCTAssertEqual($0 as? OriginalPDFError, .tooLarge)
        }
        XCTAssertThrowsError(try OriginalPDFService.pageIndex(for: 0, actualPageCount: 10)) {
            XCTAssertEqual($0 as? OriginalPDFError, .invalidPage)
        }
    }
}
