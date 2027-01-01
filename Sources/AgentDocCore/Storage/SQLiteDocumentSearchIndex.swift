import Foundation
import SQLite3

nonisolated private let sqliteTransient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

nonisolated struct SQLiteSearchIndexStatus: Sendable {
    let indexedChunkCount: Int
    let lastErrorMessage: String?
}

nonisolated final class SQLiteDocumentSearchIndex: Sendable {
    static let shared = SQLiteDocumentSearchIndex()

    /// Document IDs are bound in batches so a large library never
    /// exceeds SQLite's bound-variable limit in one statement.
    static let documentIDBatchSize = 500

    private let databaseFilename = "agentdoc-search.sqlite"
    private let suppliedURL: URL?
    private let persistentStore: PersistentDocumentStore?
    private let snapshotObserver: (@Sendable () throws -> Void)?

    init(persistentStore: PersistentDocumentStore) {
        suppliedURL = persistentStore.indexURL
        self.persistentStore = persistentStore
        snapshotObserver = nil
    }

    init(databaseURL: URL? = nil, snapshotObserver: (@Sendable () throws -> Void)? = nil) {
        persistentStore = nil
        suppliedURL = databaseURL
        self.snapshotObserver = snapshotObserver
    }

    func rebuild(with chunks: [DocumentChunk]) throws {
        _ = try rebuildCatalogs(with: chunks)
    }

    // Return the exact alias catalogs committed with this FTS generation.
    func rebuildCatalogs(with chunks: [DocumentChunk], beforeCommit: () throws -> Void = {}) throws -> [UUID: IndexedAliasCatalog] {
        try validate(chunks, forDocument: nil)
        return try withDatabase { database in
            var catalogs = [UUID: IndexedAliasCatalog]()
            try execute("BEGIN IMMEDIATE", database: database)
            var committed = false
            defer { if !committed { try? execute("ROLLBACK", database: database) } }
            try createReceiptSchema(database: database)
            try execute("DELETE FROM indexed_alias_buckets", database: database)
            try execute("DELETE FROM indexed_alias_catalogs", database: database)
            try execute("DELETE FROM indexed_source_receipts", database: database)
            try verifyMetadataRemoved(predicate: "1", arguments: [], database: database)
            try execute("DELETE FROM document_chunks_fts", database: database)

            for chunk in chunks {
                try Task.checkCancellation()
                try insert(chunk, database: database)
            }
            for (id, documentChunks) in Dictionary(grouping: chunks, by: \.documentID) {
                try Task.checkCancellation()
                catalogs[id] = try insertReceipt(id: id, chunks: documentChunks, database: database)
            }
            try Task.checkCancellation()
            try beforeCommit()
            try Task.checkCancellation()
            try execute("COMMIT", database: database)
            committed = true
            return catalogs
        }
    }

    @discardableResult
    func replaceDocument(id: UUID, chunks: [DocumentChunk],
                         beforeCommit: () throws -> Void = {}) throws -> IndexedAliasCatalog? {
        try validate(chunks, forDocument: id)
        return try withDatabase { database in
            try execute("BEGIN IMMEDIATE", database: database)
            var committed = false
            defer { if !committed { try? execute("ROLLBACK", database: database) } }
            try createReceiptSchema(database: database)
            try deleteDocument(id: id, database: database)
            try deleteReceipt(id: id, database: database)
            for chunk in chunks {
                try Task.checkCancellation()
                try insert(chunk, database: database)
            }
            let catalog = try insertReceipt(id: id, chunks: chunks, database: database)
            try Task.checkCancellation()
            try beforeCommit()
            try Task.checkCancellation()
            try execute("COMMIT", database: database)
            committed = true
            return catalog
        }
    }

    func index(chunk: DocumentChunk) throws {
        try withDatabase { database in
            try execute("BEGIN IMMEDIATE", database: database)
            var committed = false
            defer { if !committed { try? execute("ROLLBACK", database: database) } }
            // One row per chunk ID: re-indexing a chunk replaces its
            // previous row so the index remains eligible for search.
            try createReceiptSchema(database: database)
            try invalidateReceipts(forReplacementOf: chunk, database: database)
            try deleteChunk(id: chunk.id, database: database)
            try insert(chunk, database: database)
            try execute("COMMIT", database: database)
            committed = true
        }
    }

    /// Rows are deleted by document ID, so a chunk carrying a
    /// foreign document ID would survive its document's removal and
    /// leave its text in the index file indefinitely. Duplicate
    /// rows can displace other hits before ranking. Reject both
    /// before any transaction starts, so a refused write leaves the
    /// previous index state intact and retryable.
    private func validate(_ chunks: [DocumentChunk], forDocument documentID: UUID?) throws {
        var seen: Set<UUID> = []
        seen.reserveCapacity(chunks.count)
        for chunk in chunks {
            if let documentID, chunk.documentID != documentID {
                throw error("청크의 문서 ID가 색인 대상 문서와 다릅니다.", database: nil)
            }
            guard seen.insert(chunk.id).inserted else {
                throw error("중복된 청크 ID는 색인할 수 없습니다.", database: nil)
            }
        }
    }

    private func deleteChunk(id chunkID: UUID, database: OpaquePointer?) throws {
        let sql = "DELETE FROM document_chunks_fts WHERE chunk_id = ?"
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }

        guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK else {
            throw error("청크 색인 삭제 SQL을 준비하지 못했습니다.", database: database)
        }

        bindText(chunkID.uuidString, at: 1, statement: statement)

        guard sqlite3_step(statement) == SQLITE_DONE else {
            throw error("청크 색인을 삭제하지 못했습니다.", database: database)
        }
    }

    // Check both directions inside the write transaction. A row count alone
    // cannot detect two owners trading passages, or a duplicate under another ID.
    private func removeVerifiedRows(_ id: UUID, chunks: [DocumentChunk], database: OpaquePointer?) throws {
        let expected = Set(chunks.map { $0.id.uuidString })
        var missing = expected
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        var rowIDs: [Int64] = []
        var sql = "SELECT chunk_id, document_id = ?1, rowid FROM document_chunks_fts"
        // For small removals, keep unrelated UUIDs inside SQLite. Include
        // malformed keys so a blob or NUL suffix cannot hide a duplicate.
        let filter = !expected.isEmpty && expected.count <= Self.documentIDBatchSize
        if filter {
            let slots = Array(repeating: "?", count: expected.count).joined(separator: ",")
            sql += " WHERE document_id = ?1 OR chunk_id IN (\(slots)) OR typeof(chunk_id) != 'text' OR length(CAST(chunk_id AS BLOB)) != 36"
        }
        guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK else {
            throw error("삭제할 문서의 색인을 확인하지 못했습니다.", database: database)
        }
        bindText(id.uuidString, at: 1, statement: statement)
        if filter {
            for (i, key) in expected.enumerated() { bindText(key, at: Int32(i + 2), statement: statement) }
        }
        while true {
            switch sqlite3_step(statement) {
            case SQLITE_ROW:
                let chunk = stringColumn(statement, index: 0)
                if sqlite3_column_int(statement, 1) == 1 {
                    guard sqlite3_column_bytes(statement, 0) == 36, missing.remove(chunk) != nil
                    else { throw AgentDocPersistenceError.damagedRecord }
                    rowIDs.append(sqlite3_column_int64(statement, 2))
                } else if expected.contains(chunk) {
                    throw AgentDocPersistenceError.damagedRecord
                }
            case SQLITE_DONE:
                guard missing.isEmpty else { throw AgentDocPersistenceError.damagedRecord }
                // Reuse rowids under the same write lock instead of scanning
                // the unindexed document_id column again.
                for start in stride(from: 0, to: rowIDs.count, by: Self.documentIDBatchSize) {
                    let batch = rowIDs[start..<min(start + Self.documentIDBatchSize, rowIDs.count)]
                    let keys = batch.map { String($0) }.joined(separator: ",")
                    try execute("DELETE FROM document_chunks_fts WHERE rowid IN (\(keys))", database: database)
                    guard sqlite3_changes(database) == batch.count else { throw AgentDocPersistenceError.damagedRecord }
                }
                return
            default:
                throw error("삭제할 문서의 색인을 읽지 못했습니다.", database: database)
            }
        }
    }

    func removeDocument(id documentID: UUID, expectedChunks: [DocumentChunk]? = nil) throws {
        try withDatabase { database in
            try execute("BEGIN IMMEDIATE", database: database)
            var committed = false
            defer { if !committed { try? execute("ROLLBACK", database: database) } }
            try createReceiptSchema(database: database)
            if persistentStore != nil, let expectedChunks {
                try removeVerifiedRows(documentID, chunks: expectedChunks, database: database)
            } else {
                try deleteDocument(id: documentID, database: database)
            }
            try deleteReceipt(id: documentID, database: database)
            try execute("COMMIT", database: database)
            committed = true
        }
    }

    private func deleteDocument(id documentID: UUID, database: OpaquePointer?) throws {
            let sql = "DELETE FROM document_chunks_fts WHERE document_id = ?"
            var statement: OpaquePointer?
            defer { sqlite3_finalize(statement) }

            guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK else {
                throw error("문서 색인 삭제 SQL을 준비하지 못했습니다.", database: database)
            }

            bindText(documentID.uuidString, at: 1, statement: statement)

            guard sqlite3_step(statement) == SQLITE_DONE else {
                throw error("문서 색인을 삭제하지 못했습니다.", database: database)
            }
    }

    @MainActor func search(
        query: String,
        in chunks: [DocumentChunk],
        limit: Int = 5
    ) -> [DocumentSearchResult] {
        search(rewrite: QuestionIntentRewriteService.rewrite(query: query), in: chunks, limit: limit)
    }

    @MainActor func search(
        rewrite: QueryRewritePreview,
        in chunks: [DocumentChunk],
        limit: Int = 5,
        trace: SearchPhaseTrace? = nil,
        onWarning: (DocumentSearchWarning) -> Void = { _ in }
    ) -> [DocumentSearchResult] {
        guard !chunks.isEmpty else {
            DocumentSearchService.clearCachedCorpus()
            return []
        }
        guard limit > 0 else {
            return []
        }

        let indexStart = trace?.start()
        do {
            // Map IDs to offsets once. The ownership check and result mapper
            // must both use the first occurrence of a duplicate input ID.
            let offsets = Dictionary(chunks.indices.lazy.map { (chunks[$0].id.uuidString, $0) },
                                     uniquingKeysWith: { first, _ in first })
            let documents = Set(chunks.lazy.map(\.documentID)).map(\.uuidString).sorted()
            let verifiedRows: [String]? = try withDatabase { database in
                try execute("BEGIN", database: database)
                defer { try? execute("ROLLBACK", database: database) }
                guard try containsExactSearchRows(chunks, offsets: offsets, sortedDocuments: documents, database: database) else { return nil }
                try snapshotObserver?()
                return try searchRows(rewrite: rewrite, sortedDocumentIDs: documents, limit: min(chunks.count, 256), database: database)
            }
            guard let rows = verifiedRows else {
                onWarning(.indexMismatch)
                trace?.record(.index, since: indexStart)
                return DocumentSearchService.search(rewrite: rewrite, in: chunks, limit: limit, trace: trace)
            }
            let candidates = Set(rows).compactMap { id in offsets[id].map { chunks[$0] } }
            trace?.record(.index, since: indexStart)
            let results = DocumentSearchService.search(rewrite: rewrite, in: candidates, limit: limit, statisticsFrom: chunks, trace: trace).map {
                DocumentSearchResult(chunk: $0.chunk, score: $0.score, matchedTerms: $0.matchedTerms, sourceLabel: "SQLite FTS")
            }

            if results.isEmpty == false {
                return results
            }
        } catch {
            onWarning(.indexUnavailable)
            trace?.record(.index, since: indexStart)
            return DocumentSearchService.search(rewrite: rewrite, in: chunks, limit: limit, trace: trace)
        }

        return DocumentSearchService.search(rewrite: rewrite, in: chunks, limit: limit, trace: trace)
    }

    func status() -> SQLiteSearchIndexStatus {
        do {
            let count = try indexedChunkCount()
            return SQLiteSearchIndexStatus(indexedChunkCount: count, lastErrorMessage: nil)
        } catch {
            return SQLiteSearchIndexStatus(indexedChunkCount: 0, lastErrorMessage: error.localizedDescription)
        }
    }

    private func containsExactSearchRows(_ chunks: [DocumentChunk], offsets: [String: Int],
                                          sortedDocuments: [String], database: OpaquePointer?) throws -> Bool {
        var seen = Array(repeating: false, count: chunks.count)
        var remaining = offsets.count
        return try withDatabase(using: database) { database in
            for batchStart in stride(from: 0, to: sortedDocuments.count, by: Self.documentIDBatchSize) {
                let batch = Array(sortedDocuments[batchStart..<min(batchStart + Self.documentIDBatchSize, sortedDocuments.count)])
                let placeholders = Array(repeating: "?", count: batch.count).joined(separator: ",")
                let sql = "SELECT chunk_id, document_id, document_title, title, body, page_number, ordinal FROM document_chunks_fts WHERE document_id IN (\(placeholders))"
                var statement: OpaquePointer?
                defer { sqlite3_finalize(statement) }
                guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK else {
                    throw error("색인 상태를 확인하지 못했습니다.", database: database)
                }
                for (offset, documentID) in batch.enumerated() {
                    bindText(documentID, at: Int32(offset + 1), statement: statement)
                }
                var status = sqlite3_step(statement)
                while status == SQLITE_ROW {
                    let chunkID = stringColumn(statement, index: 0)
                    guard sqlite3_column_bytes(statement, 0) == 36,
                          let offset = offsets[chunkID], !seen[offset],
                          UUID(uuidString: stringColumn(statement, index: 1)) == chunks[offset].documentID
                    else { return false }
                    // Matching IDs alone cannot show that MATCH saw the same
                    // text. Check even non-hits before trusting the SQL limit.
                    let chunk = chunks[offset]
                    guard matchesText(statement, 2, chunk.documentTitle),
                          matchesText(statement, 3, chunk.title),
                          matchesText(statement, 4, chunk.body),
                          sqlite3_column_type(statement, 5) == SQLITE_INTEGER,
                          sqlite3_column_int64(statement, 5) == Int32(clamping: chunk.pageNumber),
                          sqlite3_column_type(statement, 6) == SQLITE_INTEGER,
                          sqlite3_column_int64(statement, 6) == Int32(clamping: chunk.ordinal)
                    else { return false }
                    seen[offset] = true
                    remaining -= 1
                    status = sqlite3_step(statement)
                }
                guard status == SQLITE_DONE else { throw error("색인 상태를 확인하지 못했습니다.", database: database) }
            }
            return remaining == 0
        }
    }

    @MainActor private func searchRows(rewrite: QueryRewritePreview, sortedDocumentIDs: [String], limit: Int, database: OpaquePointer?) throws -> [String] {
        let terms = rewrite.expandedTerms
        guard terms.isEmpty == false else {
            return []
        }

        let matchQuery = terms
            .map { SearchTextNormalizer.normalize($0) }
            .filter { $0.isEmpty == false }
            .map { "\"\($0)\"*" }
            .joined(separator: " OR ")

        guard matchQuery.isEmpty == false else {
            return []
        }

        return try withDatabase(using: database) { database in
            // Scope must be applied before candidate LIMIT, not after it.
            // Document IDs are bound in batches; each batch keeps its
            // own top-`limit` rows, which is a superset of the global
            // top-`limit`, and the batches merge by (rank, chunk_id)
            // exactly as the single statement ordered them.
            guard sortedDocumentIDs.isEmpty == false else { return [] }
            var ranked: [(chunkID: String, rank: Double)] = []
            for batchStart in stride(from: 0, to: sortedDocumentIDs.count, by: Self.documentIDBatchSize) {
                let batch = Array(sortedDocumentIDs[batchStart..<min(batchStart + Self.documentIDBatchSize, sortedDocumentIDs.count)])
                let placeholders = Array(repeating: "?", count: batch.count).joined(separator: ",")
                let sql = """
                SELECT chunk_id, bm25(document_chunks_fts) AS rank
                FROM document_chunks_fts
                WHERE document_chunks_fts MATCH ?
                  AND document_id IN (\(placeholders))
                ORDER BY rank, chunk_id
                LIMIT ?
                """
                var statement: OpaquePointer?
                defer { sqlite3_finalize(statement) }

                guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK else {
                    throw error("검색 SQL을 준비하지 못했습니다.", database: database)
                }

                bindText(matchQuery, at: 1, statement: statement)
                for (offset, documentID) in batch.enumerated() {
                    bindText(documentID, at: Int32(offset + 2), statement: statement)
                }
                sqlite3_bind_int(statement, Int32(batch.count + 2), Int32(clamping: max(0, limit)))

                var status = sqlite3_step(statement)
                while status == SQLITE_ROW {
                    ranked.append((chunkID: stringColumn(statement, index: 0),
                                   rank: sqlite3_column_double(statement, 1)))
                    status = sqlite3_step(statement)
                }
                guard status == SQLITE_DONE else { throw error("검색을 완료하지 못했습니다.", database: database) }
            }

            return ranked
                .sorted { lhs, rhs in
                    lhs.rank != rhs.rank ? lhs.rank < rhs.rank : lhs.chunkID < rhs.chunkID
                }
                .prefix(max(0, limit))
                .map(\.chunkID)
        }
    }

    private func indexedChunkCount() throws -> Int {
        try withDatabase { database in
            let sql = "SELECT count(*) FROM document_chunks_fts"
            var statement: OpaquePointer?
            defer { sqlite3_finalize(statement) }

            guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK else {
                throw error("색인 상태 SQL을 준비하지 못했습니다.", database: database)
            }

            guard sqlite3_step(statement) == SQLITE_ROW else {
                return 0
            }

            return Int(sqlite3_column_int(statement, 0))
        }
    }

    private func insert(_ chunk: DocumentChunk, database: OpaquePointer?) throws {
        let sql = """
        INSERT INTO document_chunks_fts (
            chunk_id,
            document_id,
            document_title,
            title,
            body,
            page_number,
            ordinal
        ) VALUES (?, ?, ?, ?, ?, ?, ?)
        """
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }

        guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK else {
            throw error("청크 색인 SQL을 준비하지 못했습니다.", database: database)
        }

        bindText(chunk.id.uuidString, at: 1, statement: statement)
        bindText(chunk.documentID.uuidString, at: 2, statement: statement)
        bindText(chunk.documentTitle, at: 3, statement: statement)
        bindText(chunk.title, at: 4, statement: statement)
        bindText(chunk.body, at: 5, statement: statement)
        sqlite3_bind_int(statement, 6, Int32(clamping: chunk.pageNumber))
        sqlite3_bind_int(statement, 7, Int32(clamping: chunk.ordinal))

        guard sqlite3_step(statement) == SQLITE_DONE else {
            throw error("청크를 SQLite FTS에 저장하지 못했습니다.", database: database)
        }
    }

    private func withDatabase<T>(using existing: OpaquePointer?, _ operation: (OpaquePointer?) throws -> T) throws -> T {
        if let existing { return try operation(existing) }
        return try withDatabase(operation)
    }

    private func withDatabase<T>(_ operation: (OpaquePointer?) throws -> T) throws -> T {
        let url = try databaseURL()
        var database: OpaquePointer?

        let flags = SQLITE_OPEN_READWRITE | (persistentStore == nil ? SQLITE_OPEN_CREATE : SQLITE_OPEN_NOFOLLOW)
        guard sqlite3_open_v2(url.path, &database, flags, nil) == SQLITE_OK else {
            defer { sqlite3_close(database) }
            throw error("검색 데이터베이스를 열지 못했습니다.", database: database)
        }

        defer { sqlite3_close(database) }
        try persistentStore?.validateIndex()
        sqlite3_busy_timeout(database, 250)
        try validatePersistentSchema(database)
        try execute("PRAGMA journal_mode=WAL", database: database)
        try createSchema(database: database)
        return try operation(database)
    }

    private static let ftsSchema = """
        CREATE VIRTUAL TABLE IF NOT EXISTS document_chunks_fts USING fts5(
            chunk_id UNINDEXED,
            document_id UNINDEXED,
            document_title,
            title,
            body,
            page_number UNINDEXED,
            ordinal UNINDEXED
        )
        """

    private static let receiptSchema = """
        CREATE TABLE IF NOT EXISTS indexed_source_receipts (
            document_id TEXT PRIMARY KEY NOT NULL,
            format_version INTEGER NOT NULL,
            chunk_count INTEGER NOT NULL,
            body_bytes INTEGER NOT NULL,
            source_digest TEXT NOT NULL,
            indexed_digest TEXT NOT NULL
        ) WITHOUT ROWID;
        CREATE TABLE IF NOT EXISTS indexed_alias_catalogs (
            document_id TEXT PRIMARY KEY NOT NULL,
            format_version INTEGER NOT NULL,
            source_digest TEXT NOT NULL,
            bucket_count INTEGER NOT NULL
        ) WITHOUT ROWID;
        CREATE TABLE IF NOT EXISTS indexed_alias_buckets (
            document_id TEXT NOT NULL,
            language TEXT NOT NULL,
            axis TEXT NOT NULL,
            term TEXT NOT NULL,
            status INTEGER NOT NULL,
            owner TEXT NOT NULL,
            code TEXT NOT NULL,
            PRIMARY KEY (document_id, language, axis, term)
        ) WITHOUT ROWID;
        """

    // SQLite strips IF NOT EXISTS from stored CREATE statements. Keep the
    // comparison tied to the actual SDK declarations, including FTS options.
    private static func schemaKey(_ sql: String) -> String {
        sql.lowercased().split(whereSeparator: \.isWhitespace).joined(separator: " ")
            .replacingOccurrences(of: #"\s*([(),])\s*"#, with: "$1", options: .regularExpression)
    }

    private static let knownSchemas = Set(([ftsSchema] + receiptSchema.split(separator: ";").map(String.init))
        .map { schemaKey($0.replacingOccurrences(of: " IF NOT EXISTS", with: "")) })

    // A restore can contain an unrelated or newer table with a familiar
    // name. CREATE IF NOT EXISTS would let rebuild delete its rows. Missing
    // tables are fine: older SDK indexes predate receipts and alias catalogs.
    private func validatePersistentSchema(_ database: OpaquePointer?) throws {
        guard persistentStore != nil else { return }
        let sql = """
        SELECT sql FROM main.sqlite_schema WHERE type IN ('table','view') AND name COLLATE NOCASE IN
        ('document_chunks_fts','indexed_source_receipts','indexed_alias_catalogs','indexed_alias_buckets')
        """
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK else {
            throw AgentDocPersistenceError.unsafeStorage
        }
        var status = sqlite3_step(statement)
        while status == SQLITE_ROW {
            guard sqlite3_column_bytes(statement, 0) <= 4096,
                  Self.knownSchemas.contains(Self.schemaKey(stringColumn(statement, index: 0)))
            else { throw AgentDocPersistenceError.unsafeStorage }
            status = sqlite3_step(statement)
        }
        guard status == SQLITE_DONE else { throw AgentDocPersistenceError.unsafeStorage }
    }

    private func createReceiptSchema(database: OpaquePointer?) throws {
        // Recheck under the writer lock before changing existing tables.
        try validatePersistentSchema(database)
        try execute(Self.receiptSchema, database: database)
    }

    @discardableResult
    private func insertReceipt(id: UUID, chunks: [DocumentChunk], database: OpaquePointer?) throws -> IndexedAliasCatalog? {
        // An unsupported or oversized source continues through normal FTS;
        // it never receives a partial completeness marker.
        guard let receipt = IndexedSourceReceipt.make(documentID: id, chunks: chunks) else { return nil }
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        let sql = """
        INSERT INTO indexed_source_receipts
            (document_id, format_version, chunk_count, body_bytes, source_digest, indexed_digest)
        VALUES (?, ?, ?, ?, ?, ?)
        """
        guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK else {
            throw error("원문 색인 식별자를 저장하지 못했습니다.", database: database)
        }
        bindText(id.uuidString, at: 1, statement: statement)
        sqlite3_bind_int64(statement, 2, Int64(IndexedSourceReceipt.version))
        sqlite3_bind_int64(statement, 3, Int64(receipt.chunkCount))
        sqlite3_bind_int64(statement, 4, Int64(receipt.bodyBytes))
        bindText(receipt.sourceDigest, at: 5, statement: statement)
        bindText(receipt.indexedDigest, at: 6, statement: statement)
        try insertRequiredRow(statement, database: database, message: "원문 색인 식별자를 저장하지 못했습니다.")
        let catalog = IndexedAliasCatalog.fromValidatedSource(receipt, chunks: chunks)
        if let catalog { try insertAliasCatalog(catalog, database: database) }
        return catalog
    }

    private func deleteReceipt(id: UUID, database: OpaquePointer?) throws {
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        guard sqlite3_prepare_v2(database, "DELETE FROM indexed_source_receipts WHERE document_id = ?", -1, &statement, nil) == SQLITE_OK else {
            throw error("원문 색인 식별자를 삭제하지 못했습니다.", database: database)
        }
        bindText(id.uuidString, at: 1, statement: statement)
        guard sqlite3_step(statement) == SQLITE_DONE else {
            throw error("원문 색인 식별자를 삭제하지 못했습니다.", database: database)
        }
        try finishMetadataRemoval(predicate: "document_id = ?", arguments: [id.uuidString], database: database)
    }

    private func invalidateReceipts(forReplacementOf chunk: DocumentChunk, database: OpaquePointer?) throws {
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        let sql = """
        DELETE FROM indexed_source_receipts
        WHERE document_id = ? OR document_id IN (
            SELECT document_id FROM document_chunks_fts WHERE chunk_id = ?
        )
        """
        guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK else {
            throw error("부분 색인으로 변경된 원문 식별자를 무효화하지 못했습니다.", database: database)
        }
        bindText(chunk.documentID.uuidString, at: 1, statement: statement)
        bindText(chunk.id.uuidString, at: 2, statement: statement)
        guard sqlite3_step(statement) == SQLITE_DONE else {
            throw error("부분 색인으로 변경된 원문 식별자를 무효화하지 못했습니다.", database: database)
        }
        try finishMetadataRemoval(predicate: "document_id = ? OR document_id IN (SELECT document_id FROM document_chunks_fts WHERE chunk_id = ?)",
            arguments: [chunk.documentID.uuidString, chunk.id.uuidString], database: database)
    }

    private func finishMetadataRemoval(predicate: String, arguments: [String], database: OpaquePointer?) throws {
        for table in ["indexed_alias_buckets", "indexed_alias_catalogs"] {
            var statement: OpaquePointer?
            defer { sqlite3_finalize(statement) }
            guard sqlite3_prepare_v2(database, "DELETE FROM \(table) WHERE \(predicate)", -1, &statement, nil) == SQLITE_OK else {
                throw error("문서 약어 색인을 삭제하지 못했습니다.", database: database)
            }
            for (offset, value) in arguments.enumerated() { bindText(value, at: Int32(offset + 1), statement: statement) }
            guard sqlite3_step(statement) == SQLITE_DONE else {
                throw error("문서 약어 색인을 삭제하지 못했습니다.", database: database)
            }
        }
        try verifyMetadataRemoved(predicate: predicate, arguments: arguments, database: database)
    }

    // Receipts and aliases are optional, so a fixed affected-row count is
    // incorrect. Check that no targeted rows survived before committing.
    private func verifyMetadataRemoved(predicate: String, arguments: [String], database: OpaquePointer?) throws {
        for table in ["indexed_source_receipts", "indexed_alias_catalogs", "indexed_alias_buckets"] {
            var statement: OpaquePointer?
            defer { sqlite3_finalize(statement) }
            let sql = "SELECT 1 FROM \(table) WHERE \(predicate) LIMIT 1"
            guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK else {
                throw error("색인 삭제 확인을 준비하지 못했습니다.", database: database)
            }
            for (offset, value) in arguments.enumerated() {
                bindText(value, at: Int32(offset + 1), statement: statement)
            }
            guard sqlite3_step(statement) == SQLITE_DONE else {
                throw error("원문 또는 약어 색인 삭제를 확인하지 못했습니다.", database: nil)
            }
        }
    }

    // A BEFORE trigger can silently skip an INSERT with RAISE(IGNORE).
    // Check the direct change count before any subsequent statement runs.
    private func insertRequiredRow(_ statement: OpaquePointer?, database: OpaquePointer?, message: String) throws {
        guard sqlite3_step(statement) == SQLITE_DONE else { throw error(message, database: database) }
        guard sqlite3_changes(database) == 1 else { throw error(message, database: nil) }
    }

    private func insertAliasCatalog(_ catalog: IndexedAliasCatalog, database: OpaquePointer?) throws {
        var header: OpaquePointer?, entry: OpaquePointer?
        defer { sqlite3_finalize(header); sqlite3_finalize(entry) }
        let headerSQL = "INSERT INTO indexed_alias_catalogs VALUES (?, ?, ?, ?)"
        let bucketSQL = "INSERT INTO indexed_alias_buckets VALUES (?, ?, ?, ?, ?, ?, ?)"
        guard sqlite3_prepare_v2(database, headerSQL, -1, &header, nil) == SQLITE_OK,
              sqlite3_prepare_v2(database, bucketSQL, -1, &entry, nil) == SQLITE_OK else {
            throw error("문서 약어 색인을 저장하지 못했습니다.", database: database)
        }
        let id = catalog.receipt.documentID.uuidString
        bindText(id, at: 1, statement: header)
        sqlite3_bind_int(header, 2, Int32(IndexedAliasCatalog.version))
        bindText(catalog.receipt.sourceDigest, at: 3, statement: header)
        sqlite3_bind_int(header, 4, Int32(catalog.buckets.count))
        try insertRequiredRow(header, database: database, message: "문서 약어 식별자를 저장하지 못했습니다.")
        for (key, bucket) in catalog.buckets {
            try Task.checkCancellation()
            bindText(id, at: 1, statement: entry)
            bindText(key.language.rawValue, at: 2, statement: entry)
            bindText(key.axis.rawValue, at: 3, statement: entry)
            bindText(key.value, at: 4, statement: entry)
            switch bucket {
            case let .unique(binding):
                sqlite3_bind_int(entry, 5, 1)
                bindText(binding.phrase, at: 6, statement: entry)
                bindText(binding.code, at: 7, statement: entry)
            case .blocked:
                sqlite3_bind_int(entry, 5, 0)
                bindText("", at: 6, statement: entry)
                bindText("", at: 7, statement: entry)
            }
            try insertRequiredRow(entry, database: database, message: "문서 약어 색인을 저장하지 못했습니다.")
            guard sqlite3_reset(entry) == SQLITE_OK,
                  sqlite3_clear_bindings(entry) == SQLITE_OK else {
                throw error("문서 약어 색인을 저장하지 못했습니다.", database: database)
            }
        }
    }

    /// Bounded named-definition lookup, scoped to an independently provided
    /// authoritative edition. Returns no quantity/citation permission. It is
    /// intentionally not used by Ask until publication can hand off that edition.
    func indexedAlias(_ request: IndexedAliasCatalog.Request) -> IndexedAliasCatalog.Verified? {
        guard let url = try? databaseURL(createDirectory: false) else { return nil }
        var database: OpaquePointer?
        defer { sqlite3_close(database) }
        guard sqlite3_open_v2(url.path, &database, SQLITE_OPEN_READONLY | (persistentStore == nil ? 0 : SQLITE_OPEN_NOFOLLOW), nil) == SQLITE_OK else { return nil }
        sqlite3_busy_timeout(database, 250)
        do {
            try persistentStore?.validateIndex()
            try execute("BEGIN", database: database)
            defer { try? execute("ROLLBACK", database: database) }
            guard matchesStoredReceipt(request.receipt, database: database),
                  matchesCatalog(request, database: database),
                  matchesAliasBucket(request, axis: .code, term: request.binding.code, database: database),
                  matchesAliasBucket(request, axis: .owner, term: request.binding.phrase, database: database) else { return nil }
            return .init(documentID: request.receipt.documentID, sourceDigest: request.receipt.sourceDigest,
                         language: request.language, binding: request.binding)
        } catch { return nil }
    }

    private func matchesCatalog(_ request: IndexedAliasCatalog.Request, database: OpaquePointer?) -> Bool {
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        let sql = """
        SELECT format_version, source_digest, bucket_count,
            (SELECT count(*) FROM (
                SELECT 1 FROM indexed_alias_buckets WHERE document_id = ? LIMIT ?
            ))
        FROM indexed_alias_catalogs WHERE document_id = ?
        """
        guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK else { return false }
        let id = request.receipt.documentID.uuidString
        bindText(id, at: 1, statement: statement)
        sqlite3_bind_int(statement, 2, Int32(IndexedAliasCatalog.maxBuckets + 1))
        bindText(id, at: 3, statement: statement)
        return sqlite3_step(statement) == SQLITE_ROW
            && sqlite3_column_int(statement, 0) == Int32(IndexedAliasCatalog.version)
            && stringColumn(statement, index: 1) == request.receipt.sourceDigest
            && sqlite3_column_int(statement, 2) == Int32(request.bucketCount)
            && sqlite3_column_int(statement, 3) == Int32(request.bucketCount)
            && sqlite3_step(statement) == SQLITE_DONE
    }

    private func matchesAliasBucket(_ request: IndexedAliasCatalog.Request, axis: IndexedAliasCatalog.Key.Axis,
                                    term: String, database: OpaquePointer?) -> Bool {
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        let sql = """
        SELECT status, owner, code FROM indexed_alias_buckets
        WHERE document_id = ? AND language = ? AND axis = ? AND term = ?
        """
        guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK else { return false }
        for (offset, value) in [request.receipt.documentID.uuidString, request.language.rawValue,
                                axis.rawValue, term].enumerated() { bindText(value, at: Int32(offset+1), statement: statement) }
        return sqlite3_step(statement) == SQLITE_ROW && sqlite3_column_int(statement, 0) == 1
            && stringColumn(statement, index: 1) == request.binding.phrase
            && stringColumn(statement, index: 2) == request.binding.code
            && sqlite3_step(statement) == SQLITE_DONE
    }

    /// Storage diagnostics only. Do not call this full byte check on Ask.
    /// No schema creation, mutation or backfill on a legacy database.
    func verifiesIndexedSource(_ expected: IndexedSourceReceipt) -> Bool {
        guard let url = try? databaseURL(createDirectory: false) else { return false }
        var database: OpaquePointer?
        defer { sqlite3_close(database) }
        guard sqlite3_open_v2(url.path, &database, SQLITE_OPEN_READONLY | (persistentStore == nil ? 0 : SQLITE_OPEN_NOFOLLOW), nil) == SQLITE_OK else { return false }
        sqlite3_busy_timeout(database, 250)
        do {
            try persistentStore?.validateIndex()
            try execute("BEGIN", database: database)
            defer { try? execute("ROLLBACK", database: database) }
            return matchesStoredReceipt(expected, database: database)
                && matchesIndexedBytes(expected, database: database)
        } catch { return false }
    }

    private func matchesStoredReceipt(_ expected: IndexedSourceReceipt, database: OpaquePointer?) -> Bool {
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        let sql = """
        SELECT format_version, chunk_count, body_bytes, source_digest, indexed_digest
        FROM indexed_source_receipts WHERE document_id = ?
        """
        guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK else { return false }
        bindText(expected.documentID.uuidString, at: 1, statement: statement)
        return sqlite3_step(statement) == SQLITE_ROW
            && sqlite3_column_int64(statement, 0) == Int64(IndexedSourceReceipt.version)
            && sqlite3_column_int64(statement, 1) == Int64(expected.chunkCount)
            && sqlite3_column_int64(statement, 2) == Int64(expected.bodyBytes)
            && stringColumn(statement, index: 3) == expected.sourceDigest
            && stringColumn(statement, index: 4) == expected.indexedDigest
            && sqlite3_step(statement) == SQLITE_DONE
    }

    private func matchesIndexedBytes(_ expected: IndexedSourceReceipt, database: OpaquePointer?) -> Bool {
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        let sql = """
        SELECT chunk_id, document_id, document_title, title, body, page_number, ordinal
        FROM document_chunks_fts WHERE document_id = ? ORDER BY chunk_id LIMIT ?
        """
        guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK else { return false }
        bindText(expected.documentID.uuidString, at: 1, statement: statement)
        sqlite3_bind_int64(statement, 2, Int64(expected.chunkCount + 1))
        var bytes = 0, count = 0
        var digest = IndexedSourceReceipt.Digest()
        var status = sqlite3_step(statement)
        while status == SQLITE_ROW {
            count += 1
            let bodySize = Int(sqlite3_column_bytes(statement, 4))
            guard count <= expected.chunkCount, bodySize <= expected.bodyBytes - bytes else { return false }
            bytes += bodySize
            for column: Int32 in 0..<7 {
                // Reject embedded NUL rather than silently hashing String(cString:) prefix.
                let field = stringColumn(statement, index: column)
                guard field.utf8.count == Int(sqlite3_column_bytes(statement, column)) else { return false }
                digest.add(field)
            }
            status = sqlite3_step(statement)
        }
        return status == SQLITE_DONE && count == expected.chunkCount && bytes == expected.bodyBytes
            && digest.finish() == expected.indexedDigest
    }

    private func createSchema(database: OpaquePointer?) throws {
        try execute(Self.ftsSchema, database: database)
    }

    private func execute(_ sql: String, database: OpaquePointer?) throws {
        var errorMessage: UnsafeMutablePointer<Int8>?
        defer { sqlite3_free(errorMessage) }

        guard sqlite3_exec(database, sql, nil, nil, &errorMessage) == SQLITE_OK else {
            let message = errorMessage.map { String(cString: $0) } ?? "알 수 없는 SQLite 오류입니다."
            throw NSError(
                domain: "AgentDoc.SQLiteDocumentSearchIndex",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: message]
            )
        }
    }

    private func databaseURL(createDirectory: Bool = true) throws -> URL {
        try persistentStore?.validateIndex()
        if let suppliedURL { return suppliedURL }
        guard let appSupportDirectory = FileManager.default.urls(
            for: .applicationSupportDirectory,
            in: .userDomainMask
        ).first else {
            throw NSError(
                domain: "AgentDoc.SQLiteDocumentSearchIndex",
                code: 2,
                userInfo: [NSLocalizedDescriptionKey: "Application Support 폴더를 찾지 못했습니다."]
            )
        }

        let directory = appSupportDirectory.appendingPathComponent(
            "SearchIndex",
            isDirectory: true
        )

        if createDirectory {
            try FileManager.default.createDirectory(
                at: directory,
                withIntermediateDirectories: true,
                attributes: nil
            )
        }

        return directory.appendingPathComponent(databaseFilename)
    }

    private func matchesText(_ statement: OpaquePointer?, _ column: Int32, _ expected: String) -> Bool {
        guard sqlite3_column_type(statement, column) == SQLITE_TEXT,
              let stored = sqlite3_column_text(statement, column) else { return false }
        let count = Int(sqlite3_column_bytes(statement, column))
        var value = expected
        guard count == expected.utf8.count, memchr(stored, 0, count) == nil else { return false }
        let exact = value.withUTF8 { bytes in
            guard let base = bytes.baseAddress else { return count == 0 }
            return memcmp(stored, base, count) == 0
        }
        if exact { return true }
        // PDF extraction may include NUL. Compare its bound representation,
        // never a NUL-terminated prefix of an unexpected database value.
        guard value.utf8.contains(0) else { return false }
        return boundText(value).utf8.elementsEqual(UnsafeBufferPointer(start: stored, count: count))
    }

    private func boundText(_ value: String) -> String {
        // The -1 length makes SQLite stop at the first NUL, so a
        // chunk body or title containing one (PDF extraction can
        // produce them; the text importer rejects them) would index
        // only its prefix while exact-ID verification still passed,
        // silently hiding the rest from FTS search. Bind a copy with
        // NULs blanked so the whole value is indexed; the caller's
        // chunk is unchanged. IDs and the normalized match query
        // never contain NUL, so they bind as-is.
        value.utf8.contains(0)
            ? value.replacingOccurrences(of: "\u{0}", with: " ")
            : value
    }

    private func bindText(_ value: String, at index: Int32, statement: OpaquePointer?) {
        sqlite3_bind_text(statement, index, boundText(value), -1, sqliteTransient)
    }

    private func stringColumn(_ statement: OpaquePointer?, index: Int32) -> String {
        guard let cString = sqlite3_column_text(statement, index) else {
            return ""
        }

        return String(cString: cString)
    }

    private func error(_ message: String, database: OpaquePointer?) -> NSError {
        let detail = database.flatMap { sqlite3_errmsg($0) }.map { String(cString: $0) }
        return NSError(
            domain: "AgentDoc.SQLiteDocumentSearchIndex",
            code: 3,
            userInfo: [NSLocalizedDescriptionKey: detail ?? message]
        )
    }
}
