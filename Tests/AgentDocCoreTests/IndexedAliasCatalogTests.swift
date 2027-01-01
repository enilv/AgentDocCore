import CoreGraphics
import CoreText
import Foundation
import SQLite3
import XCTest
@testable import AgentDocCore

final class IndexedAliasCatalogTests: XCTestCase {
    private let en = LiteralAliasDefinition.Language.en
    private let ko = LiteralAliasDefinition.Language.ko

    func testRealPDFExtractionAndScopedProofAt24_25_38Chunks() throws {
        let (root, db, index) = try scratch()
        for (pages, language) in [(24, en), (25, en), (38, en), (38, ko)] {
            let id = UUID()
            let owner = language == ko ? "솔바람 점검 손잡이" : "West Gantry Link"
            let code = language == ko ? "SPH" : "WGL"
            let definition = "\(owner) (\(code))"
            let fact = language == ko ? "\(code)의 너비는 31 mm입니다." : "The width of \(code) is 31 mm."
            let pdf = root.appendingPathComponent(id.uuidString + ".pdf")
            try writePDF([definition + "\n" + fact] + (2...pages).map { "Page \($0) manual notes for inspection and ordinary operating conditions." }, to: pdf)
            let payload = try DocumentImportService.importPDF(from: pdf)
            let originals = payload.chunks.map { chunk in
                DocumentChunk(documentID: id, documentTitle: payload.title, pageNumber: chunk.pageNumber,
                    ordinal: chunk.ordinal, title: chunk.title, body: chunk.body, normalizedText: chunk.normalizedText,
                    sourceLineStart: chunk.sourceLineStart, sourceLineEnd: chunk.sourceLineEnd)
            }
            XCTAssertEqual(originals.count, pages)
            XCTAssertTrue(originals[0].body.contains(fact))
            let canonical = try XCTUnwrap(IndexedAliasCatalog.make(documentID: id, chunks: originals))
            let request = try XCTUnwrap(canonical.request(language: language, owner: owner, code: code))
            XCTAssertNil(index.indexedAlias(request), "unindexed document, even when same glossary is in another doc")
            try index.replaceDocument(id: id, chunks: originals)
            let clock = ContinuousClock()
            var timings: [Double] = []
            for _ in 0..<11 {
                let start = clock.now
                let evidence = try XCTUnwrap(index.indexedAlias(request))
                let time = start.duration(to: clock.now).components
                timings.append(Double(time.seconds) * 1_000 + Double(time.attoseconds) / 1e15)
                XCTAssertEqual(evidence.documentID, id)
                XCTAssertEqual(evidence.sourceDigest, request.receipt.sourceDigest)
                XCTAssertEqual(evidence.binding.code, code)
            }
            XCTAssertGreaterThan(try readCount("SELECT count(*) FROM indexed_alias_buckets", db), 0)
            print("bucket lookup \(language.rawValue) \(pages) chunks median-ms \(timings.sorted()[5])")
        }
    }

    func testLateConflictsOtherSourcesAndBounds() throws {
        let (_, _, index) = try scratch()
        let id = UUID()
        let owner = "West Gantry Link"
        let main = chunk(id, "\(owner) (WGL)\nThe width of WGL is 31 mm.")
        let neutral = (2...37).map { chunk(id, "Notes \($0).", page: $0) }
        let complete = [main] + neutral
        for late in ["Wet Guide Lever (WGL)", "Retired notation (WGL) is seen here."] {
            let conflicted = complete + [chunk(id, late, page: 38)]
            let catalog = try XCTUnwrap(IndexedAliasCatalog.make(documentID: id, chunks: conflicted))
            XCTAssertNil(catalog.request(language: en, owner: owner, code: "WGL"))
            try index.replaceDocument(id: id, chunks: conflicted)
        }
        let region = UUID()
        let originalOwner = "솔바람 점검 손잡이"
        let aliasedTwice = [
            chunk(region, "\(originalOwner) (SPH)\nSPH의 너비는 31 mm입니다."),
            chunk(region, "\(originalOwner) (BZX)", page: 38)
        ]
        let korean = try XCTUnwrap(IndexedAliasCatalog.make(documentID: region, chunks: aliasedTwice))
        XCTAssertNil(korean.request(language: ko, owner: originalOwner, code: "SPH"))

        let clean = try XCTUnwrap(IndexedAliasCatalog.make(documentID: id, chunks: complete))
        let good = try XCTUnwrap(clean.request(language: en, owner: owner, code: "WGL"))
        XCTAssertNil(clean.request(language: en, owner: "Wet Guide Lever", code: "WGL"))
        XCTAssertNil(index.indexedAlias(good), "clean historical edition is not the current conflicted source")
        let other = UUID()
        let quantityOnly = [chunk(other, "The width of WGL is 31 mm.")]
        let without = try XCTUnwrap(IndexedAliasCatalog.make(documentID: other, chunks: quantityOnly))
        XCTAssertNil(without.request(language: en, owner: owner, code: "WGL"))
        try index.replaceDocument(id: other, chunks: quantityOnly)
        XCTAssertNil(index.indexedAlias(good), "foreign quantity cannot add a usable definition")
        try index.replaceDocument(id: id, chunks: complete)
        XCTAssertNotNil(index.indexedAlias(good))

        let many = (0..<222).map { n in
            let alphabet = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZ")
            let code = "Q\(alphabet[n/26])\(alphabet[n%26])"
            return chunk(id, "도구 시험 \(n) (\(code))", page: n+2)
        }
        let overflow = [main] + many
        XCTAssertNil(IndexedAliasCatalog.make(documentID: id, chunks: overflow))
        try index.replaceDocument(id: id, chunks: overflow)
        XCTAssertNil(index.indexedAlias(good), "overflow may index normal FTS but is not a complete alias catalog")
    }

    func testDamagedCatalogAndAtomicTransitions() throws {
        let (_, url, index) = try scratch()
        let id = UUID()
        let c = chunk(id, "West Gantry Link (WGL)\nLong Steering Pin (LSP)\nThe width of WGL is 31 mm.")
        let canonical = try XCTUnwrap(IndexedAliasCatalog.make(documentID: id, chunks: [c]))
        let request = try XCTUnwrap(canonical.request(language: en, owner: "West Gantry Link", code: "WGL"))
        try index.replaceDocument(id: id, chunks: [c])
        XCTAssertNotNil(index.indexedAlias(request))

        let failures = [
            "DELETE FROM indexed_alias_buckets WHERE term='long steering pin'",
            "DELETE FROM indexed_alias_buckets WHERE term='WGL'",
            "UPDATE indexed_alias_buckets SET owner='wrong owner' WHERE term='WGL'",
            "UPDATE indexed_alias_catalogs SET format_version=0",
            "DROP TABLE indexed_alias_catalogs"
        ]
        for fault in failures {
            try execute(fault, url)
            XCTAssertNil(index.indexedAlias(request), fault)
            try index.replaceDocument(id: id, chunks: [c])
        }

        var changed = c
        changed.body += "\nVersion with changed source bytes, retaining the same chunk ID."
        let next = try XCTUnwrap(IndexedAliasCatalog.make(documentID: id, chunks: [changed]))
        let nextRequest = try XCTUnwrap(next.request(language: en, owner: "West Gantry Link", code: "WGL"))
        XCTAssertNil(index.indexedAlias(nextRequest), "canonical source changed even though its chunk ID reused")
        try execute("""
        CREATE TRIGGER reject_alias BEFORE INSERT ON indexed_alias_buckets
        BEGIN SELECT RAISE(ABORT,'forced alias rollback'); END
        """, url)
        XCTAssertThrowsError(try index.replaceDocument(id: id, chunks: [changed]))
        XCTAssertNotNil(index.indexedAlias(request))
        XCTAssertNil(index.indexedAlias(nextRequest))
        try execute("DROP TRIGGER reject_alias", url)
        for table in ["indexed_alias_catalogs", "indexed_alias_buckets"] {
            try execute("""
            CREATE TRIGGER skip_alias BEFORE INSERT ON \(table)
            BEGIN SELECT RAISE(IGNORE); END
            """, url)
            XCTAssertThrowsError(try index.replaceDocument(id: id, chunks: [changed]), table)
            XCTAssertNotNil(index.indexedAlias(request), table)
            XCTAssertNil(index.indexedAlias(nextRequest), table)
            try execute("DROP TRIGGER skip_alias", url)
        }
        try index.replaceDocument(id: id, chunks: [changed])
        XCTAssertNil(index.indexedAlias(request), "prior edition is stale")
        XCTAssertNotNil(index.indexedAlias(nextRequest))
        try index.index(chunk: changed)
        XCTAssertNil(index.indexedAlias(nextRequest), "partial write invalidates full catalog")
        try index.rebuild(with: [changed])
        XCTAssertNotNil(index.indexedAlias(nextRequest))
        for table in ["indexed_alias_catalogs", "indexed_alias_buckets", "indexed_source_receipts"] {
            try execute("""
            CREATE TRIGGER skip_cleanup BEFORE DELETE ON \(table)
            BEGIN SELECT RAISE(IGNORE); END
            """, url)
            XCTAssertThrowsError(try index.removeDocument(id: id), table)
            XCTAssertThrowsError(try index.rebuild(with: []), table)
            XCTAssertThrowsError(try index.index(chunk: c), table)
            XCTAssertNotNil(index.indexedAlias(nextRequest), table)
            try execute("DROP TRIGGER skip_cleanup", url)
        }
        try index.removeDocument(id: id)
        XCTAssertNil(index.indexedAlias(nextRequest))
        XCTAssertEqual(try readCount("SELECT count(*) FROM indexed_alias_buckets", url), 0)
        XCTAssertEqual(try readCount("SELECT count(*) FROM indexed_alias_catalogs", url), 0)
    }

    private func scratch() throws -> (URL, URL, SQLiteDocumentSearchIndex) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let db = root.appendingPathComponent("Synthetic.sqlite")
        return (root, db, SQLiteDocumentSearchIndex(databaseURL: db))
    }

    private func chunk(_ id: UUID, _ body: String, page: Int = 1) -> DocumentChunk {
        DocumentChunk(documentID: id, documentTitle: "Synthetic", pageNumber: page, ordinal: page,
                      title: "Record", body: body, normalizedText: body.lowercased())
    }
    private func execute(_ sql: String, _ url: URL) throws {
        var db: OpaquePointer?
        defer { sqlite3_close(db) }
        guard sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK,
              sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else { throw CocoaError(.fileWriteUnknown) }
    }
    private func readCount(_ sql: String, _ url: URL) throws -> Int {
        var db: OpaquePointer?, statement: OpaquePointer?
        defer { sqlite3_finalize(statement); sqlite3_close(db) }
        guard sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK,
              sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK,
              sqlite3_step(statement) == SQLITE_ROW else { throw CocoaError(.fileReadCorruptFile) }
        return Int(sqlite3_column_int64(statement, 0))
    }
    private func writePDF(_ pages: [String], to url: URL) throws {
        var bounds = CGRect(x: 0, y: 0, width: 1200, height: 720)
        guard let writer = CGContext(url as CFURL, mediaBox: &bounds, nil) else { throw CocoaError(.fileWriteUnknown) }
        let font = CTFontCreateWithName("AppleSDGothicNeo-Regular" as CFString, 12, nil)
        for page in pages {
            writer.beginPDFPage(nil)
            for (i, line) in page.components(separatedBy: "\n").enumerated() {
                writer.textPosition = CGPoint(x: 36, y: 665 - i * 17)
                let value = NSAttributedString(string: line, attributes: [NSAttributedString.Key(kCTFontAttributeName as String): font])
                CTLineDraw(CTLineCreateWithAttributedString(value), writer)
            }
            writer.endPDFPage()
        }
        writer.closePDF()
    }
}
