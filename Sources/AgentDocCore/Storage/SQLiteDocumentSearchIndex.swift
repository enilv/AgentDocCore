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
    private let snapshotObserver: (@Sendable () throws -> Void)?

    init(databaseURL: URL? = nil, snapshotObserver: (@Sendable () throws -> Void)? = nil) {
        suppliedURL = databaseURL
        self.snapshotObserver = snapshotObserver
    }

    func rebuild(with chunks: [DocumentChunk]) throws {
        try validate(chunks, forDocument: nil)
        try withDatabase { database in
            try execute("BEGIN IMMEDIATE", database: database)
            var committed = false
            defer { if !committed { try? execute("ROLLBACK", database: database) } }
            try execute("DELETE FROM document_chunks_fts", database: database)

            for chunk in chunks {
                try Task.checkCancellation()
                try insert(chunk, database: database)
            }
            try Task.checkCancellation()
            try execute("COMMIT", database: database)
            committed = true
        }
    }

    func replaceDocument(id: UUID, chunks: [DocumentChunk]) throws {
        try validate(chunks, forDocument: id)
        try withDatabase { database in
            try execute("BEGIN IMMEDIATE", database: database)
            var committed = false
            defer { if !committed { try? execute("ROLLBACK", database: database) } }
            try deleteDocument(id: id, database: database)
            for chunk in chunks {
                try Task.checkCancellation()
                try insert(chunk, database: database)
            }
            try Task.checkCancellation()
            try execute("COMMIT", database: database)
            committed = true
        }
    }

    func index(chunk: DocumentChunk) throws {
        try withDatabase { database in
            try execute("BEGIN IMMEDIATE", database: database)
            var committed = false
            defer { if !committed { try? execute("ROLLBACK", database: database) } }
            // One row per chunk ID: re-indexing a chunk replaces its
            // previous row instead of accumulating a duplicate that
            // exact-ID verification (a set comparison) cannot see.
            try deleteChunk(id: chunk.id, database: database)
            try insert(chunk, database: database)
            try execute("COMMIT", database: database)
            committed = true
        }
    }

    /// Rows are deleted by document ID, so a chunk carrying a
    /// foreign document ID would survive its document's removal and
    /// leave its text in the index file indefinitely; a duplicated
    /// chunk ID would insert duplicate rows that the set-based
    /// exact-ID check cannot distinguish from one. Reject both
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

    func removeDocument(id documentID: UUID) throws {
        try withDatabase { database in
            try deleteDocument(id: documentID, database: database)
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
        trace: SearchPhaseTrace? = nil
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
            let verifiedRows: [String]? = try withDatabase { database in
                try execute("BEGIN", database: database)
                defer { try? execute("ROLLBACK", database: database) }
                guard try containsExactChunkIDs(chunks, database: database) else { return nil }
                try snapshotObserver?()
                return try searchRows(rewrite: rewrite, documentIDs: Set(chunks.map(\.documentID)), limit: min(chunks.count, 256), database: database)
            }
            guard let rows = verifiedRows else {
                trace?.record(.index, since: indexStart)
                return DocumentSearchService.search(rewrite: rewrite, in: chunks, limit: limit, trace: trace)
            }
            // A host library can hand back duplicate chunk IDs; keep
            // the first instead of trapping on the duplicate key.
            let chunkByID = Dictionary(
                chunks.map { ($0.id.uuidString, $0) },
                uniquingKeysWith: { first, _ in first }
            )
            let candidates = Set(rows).compactMap { chunkByID[$0] }
            trace?.record(.index, since: indexStart)
            let results = DocumentSearchService.search(rewrite: rewrite, in: candidates, limit: limit, statisticsFrom: chunks, trace: trace).map {
                DocumentSearchResult(chunk: $0.chunk, score: $0.score, matchedTerms: $0.matchedTerms, sourceLabel: "SQLite FTS")
            }

            if results.isEmpty == false {
                return results
            }
        } catch {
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

    private func containsExactChunkIDs(_ chunks: [DocumentChunk], database: OpaquePointer?) throws -> Bool {
        let ids = Set(chunks.map { $0.id.uuidString })
        let documents = Set(chunks.map { $0.documentID.uuidString })
        let sortedDocuments = documents.sorted()
        guard sortedDocuments.isEmpty == false else { return ids.isEmpty }
        return try withDatabase(using: database) { database in
            var indexed = Set<String>()
            for batchStart in stride(from: 0, to: sortedDocuments.count, by: Self.documentIDBatchSize) {
                let batch = Array(sortedDocuments[batchStart..<min(batchStart + Self.documentIDBatchSize, sortedDocuments.count)])
                let placeholders = Array(repeating: "?", count: batch.count).joined(separator: ",")
                let sql = "SELECT chunk_id FROM document_chunks_fts WHERE document_id IN (\(placeholders))"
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
                    // An indexed row outside the caller's chunk set
                    // already breaks exactness; stop reading.
                    guard ids.contains(chunkID) else { return false }
                    indexed.insert(chunkID)
                    status = sqlite3_step(statement)
                }
                guard status == SQLITE_DONE else { throw error("색인 상태를 확인하지 못했습니다.", database: database) }
            }
            return indexed == ids
        }
    }

    @MainActor private func searchRows(rewrite: QueryRewritePreview, documentIDs: Set<UUID>, limit: Int, database: OpaquePointer?) throws -> [String] {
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
            let sortedDocumentIDs = documentIDs.map(\.uuidString).sorted()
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

        guard sqlite3_open(url.path, &database) == SQLITE_OK else {
            defer { sqlite3_close(database) }
            throw error("검색 데이터베이스를 열지 못했습니다.", database: database)
        }

        defer { sqlite3_close(database) }
        sqlite3_busy_timeout(database, 250)
        try execute("PRAGMA journal_mode=WAL", database: database)
        try createSchema(database: database)
        return try operation(database)
    }

    private func createSchema(database: OpaquePointer?) throws {
        let sql = """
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

        try execute(sql, database: database)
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

    private func databaseURL() throws -> URL {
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

        try FileManager.default.createDirectory(
            at: directory,
            withIntermediateDirectories: true,
            attributes: nil
        )

        return directory.appendingPathComponent(databaseFilename)
    }

    private func bindText(_ value: String, at index: Int32, statement: OpaquePointer?) {
        // The -1 length makes SQLite stop at the first NUL, so a
        // chunk body or title containing one (PDF extraction can
        // produce them; the text importer rejects them) would index
        // only its prefix while exact-ID verification still passed,
        // silently hiding the rest from FTS search. Bind a copy with
        // NULs blanked so the whole value is indexed; the caller's
        // chunk is unchanged. IDs and the normalized match query
        // never contain NUL, so they bind as-is.
        let bound = value.utf8.contains(0)
            ? value.replacingOccurrences(of: "\u{0}", with: " ")
            : value
        sqlite3_bind_text(statement, index, bound, -1, sqliteTransient)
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
