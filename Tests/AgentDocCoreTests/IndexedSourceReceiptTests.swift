import Foundation
import SQLite3
import XCTest
@testable import AgentDocCore

final class IndexedSourceReceiptTests: XCTestCase {
    func testReceiptRequiresExactCompleteCommittedSource() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let url = root.appendingPathComponent("Index.sqlite")
        let index = SQLiteDocumentSearchIndex(databaseURL: url)
        let document = UUID()
        let chunks = (0..<38).map { num in
            DocumentChunk(documentID: document, documentTitle: "Manual", pageNumber: num + 1,
                ordinal: num, title: "Original \(num)", body: "Archived inspection note number \(num).",
                normalizedText: "archived inspection note number \(num)")
        }
        let expected = try XCTUnwrap(IndexedSourceReceipt.make(documentID: document, chunks: chunks))
        let reversed = IndexedSourceReceipt.make(documentID: document, chunks: Array(chunks.reversed()))
        XCTAssertEqual(expected, reversed, "storage order is not a different edition")
        XCTAssertFalse(index.verifiesIndexedSource(expected), "absent database is not proof")
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path), "read must not create an index")

        try index.replaceDocument(id: document, chunks: chunks)
        XCTAssertTrue(index.verifiesIndexedSource(expected), "complete current receipt")
        try execute("DROP TABLE indexed_source_receipts", at: url)
        XCTAssertFalse(index.verifiesIndexedSource(expected), "legacy FTS with no receipt")
        XCTAssertEqual(try count("SELECT count(*) FROM sqlite_master WHERE name='indexed_source_receipts'", at: url), 0)

        try index.replaceDocument(id: document, chunks: chunks)
        try execute("UPDATE indexed_source_receipts SET format_version=0", at: url)
        XCTAssertFalse(index.verifiesIndexedSource(expected), "old or unknown parser/storage edition")
        try index.replaceDocument(id: document, chunks: chunks)
        try execute("UPDATE indexed_source_receipts SET chunk_count=24", at: url)
        XCTAssertFalse(index.verifiesIndexedSource(expected), "truncated manifest")
        try index.replaceDocument(id: document, chunks: chunks)
        try execute("DELETE FROM document_chunks_fts WHERE chunk_id='\(chunks.last!.id.uuidString)'", at: url)
        XCTAssertFalse(index.verifiesIndexedSource(expected), "late indexed row missing")

        try index.replaceDocument(id: document, chunks: chunks)
        try execute("UPDATE document_chunks_fts SET body=replace(body,'Archived','Altered!') WHERE chunk_id='\(chunks[1].id.uuidString)'", at: url)
        XCTAssertFalse(index.verifiesIndexedSource(expected), "mutated indexed body, same ID and byte count")
        try index.replaceDocument(id: document, chunks: chunks)
        try execute("UPDATE document_chunks_fts SET page_number=77 WHERE chunk_id='\(chunks[1].id.uuidString)'", at: url)
        XCTAssertFalse(index.verifiesIndexedSource(expected), "mutated indexed coordinate, same ID and body")

        var updated = chunks
        updated[2].body = "Different fact on the original ID."
        let replacement = try XCTUnwrap(IndexedSourceReceipt.make(documentID: document, chunks: updated))
        try index.replaceDocument(id: document, chunks: chunks)
        XCTAssertFalse(index.verifiesIndexedSource(replacement), "new canonical snapshot vs stale stored receipt")
        try index.replaceDocument(id: document, chunks: updated)
        XCTAssertFalse(index.verifiesIndexedSource(expected), "old snapshot vs current stored receipt")
        XCTAssertTrue(index.verifiesIndexedSource(replacement))

        try execute("""
        CREATE TRIGGER reject_source_receipt BEFORE INSERT ON indexed_source_receipts
        BEGIN SELECT RAISE(ABORT,'injected receipt write failure'); END
        """, at: url)
        XCTAssertThrowsError(try index.replaceDocument(id: document, chunks: chunks))
        XCTAssertTrue(index.verifiesIndexedSource(replacement), "failed receipt write must roll FTS back too")
        try execute("DROP TRIGGER reject_source_receipt", at: url)

        try index.index(chunk: updated[2])
        XCTAssertFalse(index.verifiesIndexedSource(replacement), "single-chunk write cannot mark whole source complete")
        try index.rebuild(with: updated)
        XCTAssertTrue(index.verifiesIndexedSource(replacement))
        try index.removeDocument(id: document)
        XCTAssertFalse(index.verifiesIndexedSource(replacement), "delete removes receipt")
        XCTAssertEqual(try count("SELECT count(*) FROM indexed_source_receipts", at: url), 0)
        XCTAssertEqual(try count("SELECT count(*) FROM document_chunks_fts", at: url), 0)
    }

    func testUnrepresentableChunkIsNotCertifiedButStillIndexes() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let url = root.appendingPathComponent("Index.sqlite")
        let index = SQLiteDocumentSearchIndex(databaseURL: url)
        let doc = UUID()
        let source = DocumentChunk(documentID: doc, documentTitle: "Synthetic", pageNumber: 1,
            ordinal: 0, title: "Synthetic", body: "Before\u{0}after", normalizedText: "before after")
        XCTAssertNil(IndexedSourceReceipt.make(documentID: doc, chunks: [source]))
        try index.replaceDocument(id: doc, chunks: [source])
        XCTAssertEqual(try count("SELECT count(*) FROM indexed_source_receipts", at: url), 0)
        XCTAssertEqual(try count("SELECT count(*) FROM document_chunks_fts", at: url), 1)
    }

    private func execute(_ sql: String, at url: URL) throws {
        var db: OpaquePointer?
        defer { sqlite3_close(db) }
        guard sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK,
              sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else {
            throw CocoaError(.fileWriteUnknown)
        }
    }

    private func count(_ sql: String, at url: URL) throws -> Int {
        var db: OpaquePointer?, statement: OpaquePointer?
        defer { sqlite3_finalize(statement); sqlite3_close(db) }
        guard sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK,
              sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK,
              sqlite3_step(statement) == SQLITE_ROW else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return Int(sqlite3_column_int64(statement, 0))
    }
}
