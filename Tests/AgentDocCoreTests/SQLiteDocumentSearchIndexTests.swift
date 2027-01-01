import XCTest
@testable import AgentDocCore

/// The SQLite FTS path must survive host-library shapes the engine
/// itself never produces: duplicate chunk IDs in the caller's chunk
/// list, and libraries with more documents than SQLite accepts as
/// bound variables in one statement. Both used to break search
/// (a trap on the duplicate key, and a prepare failure that silently
/// fell back to in-memory search) instead of returning FTS results.
final class SQLiteDocumentSearchIndexTests: XCTestCase {
    func testPersistentCatalogUsesOnePathForSystemAliases() throws {
        for (input, expected) in [
            ("/var/folders/home", "/private/var/folders/home"),
            ("/tmp/home", "/private/tmp/home"),
            ("/private/var/mobile/home", "/private/var/mobile/home"),
            ("/variant/tmp/home", "/variant/tmp/home")
        ] {
            let parent = URL(fileURLWithPath: input, isDirectory: true)
            let catalog = try PersistentDocumentStore.directory(in: parent)
            XCTAssertEqual(catalog.deletingLastPathComponent().path, expected)
        }
    }

    private func makeIndex() throws -> (SQLiteDocumentSearchIndex, URL) {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("agentdoccore-index-test-\(UUID().uuidString)",
                                    isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let index = SQLiteDocumentSearchIndex(
            databaseURL: directory.appendingPathComponent("index.sqlite"))
        return (index, directory)
    }

    private func makeChunk(id: UUID = UUID(), documentID: UUID, body: String) -> DocumentChunk {
        DocumentChunk(
            id: id,
            documentID: documentID,
            documentTitle: "Warranty",
            pageNumber: 1,
            ordinal: 0,
            title: "Warranty",
            body: body,
            normalizedText: body.lowercased()
        )
    }

    @MainActor
    func testDuplicateChunkIDsKeepFirstAndDoNotTrap() throws {
        let (index, directory) = try makeIndex()
        defer { try? FileManager.default.removeItem(at: directory) }
        let documentID = UUID()
        let chunkID = UUID()
        let first = makeChunk(id: chunkID, documentID: documentID,
                              body: "The warranty period is two years.")
        let duplicate = makeChunk(id: chunkID, documentID: documentID,
                                  body: "The warranty period is three years.")
        try index.rebuild(with: [first])

        let results = index.search(query: "warranty", in: [first, duplicate], limit: 5)

        XCTAssertEqual(results.count, 1)
        XCTAssertEqual(results.first?.chunk.body, "The warranty period is two years.")
        XCTAssertEqual(results.first?.sourceLabel, "SQLite FTS")
    }

    @MainActor
    func testSearchAcrossDocumentIDBatchesStaysOnFTSPath() throws {
        let (index, directory) = try makeIndex()
        defer { try? FileManager.default.removeItem(at: directory) }
        // More documents than one bound-variable batch (and more than
        // SQLite's historical 999-variable ceiling), one chunk each.
        let documentCount = SQLiteDocumentSearchIndex.documentIDBatchSize * 2 + 100
        let chunks = (0..<documentCount).map { number in
            makeChunk(documentID: UUID(),
                      body: "Warranty terms for document \(number).")
        }
        try index.rebuild(with: chunks)

        let results = index.search(query: "warranty", in: chunks, limit: 5)

        XCTAssertFalse(results.isEmpty)
        XCTAssertTrue(results.allSatisfy { $0.sourceLabel == "SQLite FTS" })
    }

    @MainActor
    func testUnindexedChunkAcrossBatchesFallsBackToInMemory() throws {
        let (index, directory) = try makeIndex()
        defer { try? FileManager.default.removeItem(at: directory) }
        let documentCount = SQLiteDocumentSearchIndex.documentIDBatchSize + 100
        let chunks = (0..<documentCount).map { number in
            makeChunk(documentID: UUID(),
                      body: "Warranty terms for document \(number).")
        }
        try index.rebuild(with: chunks)
        // One caller chunk the index has never seen: exact-ID
        // verification must fail across the batches and search must
        // fall back instead of trusting a stale index.
        let unindexed = makeChunk(documentID: UUID(),
                                  body: "Warranty terms for a new document.")

        let results = index.search(query: "warranty", in: chunks + [unindexed], limit: 5)

        XCTAssertFalse(results.isEmpty)
        XCTAssertTrue(results.allSatisfy { $0.sourceLabel == "In-memory" })
    }

    @MainActor
    func testTextAfterEmbeddedNULIsIndexed() throws {
        let (index, directory) = try makeIndex()
        defer { try? FileManager.default.removeItem(at: directory) }
        // PDF extraction can yield NUL characters (the text importer
        // rejects them). Binding with a -1 length would index only
        // the prefix before the NUL while exact-ID verification
        // still passed, so a term after the NUL must be findable
        // through the FTS path, not just the in-memory fallback.
        let chunk = makeChunk(documentID: UUID(),
                              body: "alpha\u{0}betawarranty terms apply.")
        try index.rebuild(with: [chunk])

        let results = index.search(query: "betawarranty", in: [chunk], limit: 5)

        XCTAssertEqual(results.count, 1)
        XCTAssertEqual(results.first?.sourceLabel, "SQLite FTS")
    }

    @MainActor
    func testReplaceDocumentRejectsForeignChunkAndKeepsPreviousRows() throws {
        let (index, directory) = try makeIndex()
        defer { try? FileManager.default.removeItem(at: directory) }
        let documentID = UUID()
        let original = makeChunk(documentID: documentID,
                                 body: "The warranty period is two years.")
        try index.replaceDocument(id: documentID, chunks: [original])
        // A chunk carrying another document's ID would be stored
        // under that ID, so removing this document would leave its
        // text in the index file. The write must be refused before
        // the previous rows are touched.
        let foreign = makeChunk(documentID: UUID(),
                                body: "The warranty period is three years.")

        XCTAssertThrowsError(
            try index.replaceDocument(id: documentID, chunks: [foreign]))

        XCTAssertEqual(index.status().indexedChunkCount, 1)
        let results = index.search(query: "warranty", in: [original], limit: 5)
        XCTAssertEqual(results.first?.chunk.body,
                       "The warranty period is two years.")
        XCTAssertEqual(results.first?.sourceLabel, "SQLite FTS")
    }

    @MainActor
    func testPrecommitFailureRestoresPreviousRows() throws {
        let (index, _) = try makeIndex()
        let id = UUID()
        let previous = makeChunk(documentID: id, body: "Published warranty")
        let proposed = makeChunk(documentID: id, body: "Rejected replacement")
        try index.replaceDocument(id: id, chunks: [previous])
        XCTAssertThrowsError(try index.replaceDocument(id: id, chunks: [proposed]) {
            throw AgentDocPersistenceError.originalMismatch
        }) { error in
            guard case AgentDocPersistenceError.originalMismatch = error else {
                return XCTFail("Unexpected error: \(error)")
            }
        }
        let results = index.search(query: "warranty", in: [previous])
        XCTAssertEqual(results.first?.sourceLabel, "SQLite FTS")
        XCTAssertEqual(results.first?.chunk.id, previous.id)
        XCTAssertEqual(index.status().indexedChunkCount, 1)
    }

    func testReplaceDocumentRejectsDuplicateChunkIDs() throws {
        let (index, directory) = try makeIndex()
        defer { try? FileManager.default.removeItem(at: directory) }
        let documentID = UUID()
        let chunkID = UUID()
        let first = makeChunk(id: chunkID, documentID: documentID,
                              body: "The warranty period is two years.")
        let duplicate = makeChunk(id: chunkID, documentID: documentID,
                                  body: "The warranty period is three years.")

        XCTAssertThrowsError(
            try index.replaceDocument(id: documentID, chunks: [first, duplicate]))

        XCTAssertEqual(index.status().indexedChunkCount, 0)
    }

    func testRebuildRejectsDuplicateChunkIDsAndKeepsPreviousRows() throws {
        let (index, directory) = try makeIndex()
        defer { try? FileManager.default.removeItem(at: directory) }
        let documentID = UUID()
        let original = makeChunk(documentID: documentID,
                                 body: "The warranty period is two years.")
        try index.rebuild(with: [original])
        let chunkID = UUID()
        let first = makeChunk(id: chunkID, documentID: documentID,
                              body: "The warranty period is three years.")
        let duplicate = makeChunk(id: chunkID, documentID: documentID,
                                  body: "The warranty period is four years.")

        XCTAssertThrowsError(try index.rebuild(with: [first, duplicate]))

        XCTAssertEqual(index.status().indexedChunkCount, 1)
    }

    @MainActor
    func testIndexingSameChunkTwiceKeepsOneRow() throws {
        let (index, directory) = try makeIndex()
        defer { try? FileManager.default.removeItem(at: directory) }
        let documentID = UUID()
        let chunkID = UUID()
        let first = makeChunk(id: chunkID, documentID: documentID,
                              body: "The warranty period is two years.")
        let updated = makeChunk(id: chunkID, documentID: documentID,
                                body: "The warranty period is three years.")

        try index.index(chunk: first)
        try index.index(chunk: updated)

        XCTAssertEqual(index.status().indexedChunkCount, 1)
        let results = index.search(query: "warranty", in: [updated], limit: 5)
        XCTAssertEqual(results.first?.chunk.body,
                       "The warranty period is three years.")
        XCTAssertEqual(results.first?.sourceLabel, "SQLite FTS")
    }
}
