// A failed removal must not republish text from a displaced original.
@testable import AgentDocCore
import Foundation
import CryptoKit
import SQLite3

@main struct RemovalOwnership {
    enum Failure: Error { case home, source, retry }
    @MainActor static func main() async throws {
        let fm = FileManager.default
        let home = fm.temporaryDirectory.resolvingSymlinksInPath()
        guard home.lastPathComponent.hasPrefix("persistent-home."),
              let support = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first,
              support.resolvingSymlinksInPath().path.hasPrefix(home.path + "/") else { throw Failure.home }
        let library = try await AgentDocLibrary.openPersistent()
        let phase = CommandLine.arguments.last
        let proof = home.appendingPathComponent("sources.json")
        let question = "What does Quartz R2 warranty say about shipping?"
        if phase == "seed" {
            for title in ["Archive", "Current"] {
                _ = try await library.importText(title: title, text: "Quartz R2 standard warranty is 7 years from purchase.")
            }
        }
        let result = try await library.askVerified(question)
        let ids = result.relatedCandidates.map(\.result.chunk.id)
        guard ids.count == 2 else { throw Failure.source }
        if phase == "seed" {
            try JSONEncoder().encode(ids).write(to: proof)
            return
        }
        guard Set(try JSONDecoder().decode([UUID].self, from: Data(contentsOf: proof))) == Set(ids)
        else { throw Failure.source }
        if phase == "batchRollback" {
            let text = (1...501).map { "Rainfall gauge \($0)." }.joined(separator: "\n\n\n")
            let long = try await library.importText(title: "Survey", text: text)
            let path = try DocumentImportService.storedDocumentURL(named: long.storedFilename)
            let index = try PersistentDocumentStore.directory(in: support).appendingPathComponent("search.sqlite")
            let cache = SQLiteDocumentSearchIndex(databaseURL: index)
            var db: OpaquePointer?
            defer { sqlite3_close(db) }
            let fault = """
            CREATE TRIGGER block_receipt BEFORE DELETE ON indexed_source_receipts
            BEGIN SELECT RAISE(ABORT, 'synthetic failure after FTS batches'); END
            """
            guard cache.status().indexedChunkCount == 503,
                  sqlite3_open_v2(index.path, &db, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK,
                  sqlite3_exec(db, fault, nil, nil, nil) == SQLITE_OK else { throw Failure.home }
            do {
                try await library.removeDocument(id: long.id)
                throw Failure.retry
            } catch let error as NSError where error.domain == "AgentDoc.SQLiteDocumentSearchIndex" {}
            guard cache.status().indexedChunkCount == 503, try Data(contentsOf: path) == Data(text.utf8),
                  sqlite3_exec(db, "DROP TRIGGER block_receipt", nil, nil, nil) == SQLITE_OK else { throw Failure.retry }
            let skipped = """
            CREATE TRIGGER skip_receipt BEFORE DELETE ON indexed_source_receipts
            BEGIN SELECT RAISE(IGNORE); END
            """
            guard sqlite3_exec(db, skipped, nil, nil, nil) == SQLITE_OK else { throw Failure.home }
            do {
                try await library.removeDocument(id: long.id)
                print("unexpected removal success", cache.status().indexedChunkCount, fm.fileExists(atPath: path.path))
                exit(1)
            } catch let error as NSError where error.domain == "AgentDoc.SQLiteDocumentSearchIndex" {}
            guard cache.status().indexedChunkCount == 503, try Data(contentsOf: path) == Data(text.utf8),
                  sqlite3_exec(db, "DROP TRIGGER skip_receipt", nil, nil, nil) == SQLITE_OK else { throw Failure.retry }
            try await library.removeDocument(id: long.id)
            guard cache.status().indexedChunkCount == 2, !fm.fileExists(atPath: path.path) else { throw Failure.retry }
            print("501 rows rolled back and removed on retry")
            return
        }
        if phase == "reopen" {
            for hit in result.relatedCandidates {
                guard try await library.inspectRelatedCandidate(hit)?.documentID == hit.result.chunk.documentID
                else { throw Failure.source }
            }
            print("reopen matched both original chunk IDs and passages")
            return
        }
        let docs = await library.documents
        guard let target = docs.first(where: { $0.title.hasPrefix("Archive") }),
              let other = docs.first(where: { $0.id != target.id }) else { throw Failure.source }
        guard let oldHit = result.relatedCandidates.first(where: { $0.result.chunk.documentID == target.id })
        else { throw Failure.source }
        let path = try DocumentImportService.storedDocumentURL(named: target.storedFilename)
        if phase == "retry" {
            try await library.removeDocument(id: target.id)
            let after = try await library.askVerified(question)
            guard !fm.fileExists(atPath: path.path), after.results.map(\.chunk.documentID) == [other.id],
                  let hit = after.relatedCandidates.first,
                  try await library.inspectRelatedCandidate(hit)?.documentID == other.id else { throw Failure.retry }
            print("retry after rebuild retained only the other source")
            return
        }
        if phase == "drift" || phase == "reverse" || phase == "swap" {
            // Two identical passages with distinct owners. Move one FTS row
            // in either direction without touching the records or originals.
            let index = try PersistentDocumentStore.directory(in: support).appendingPathComponent("search.sqlite")
            var db: OpaquePointer?
            defer { sqlite3_close(db) }
            let from = phase == "drift" ? target.id : other.id
            let to = phase == "drift" ? other.id : target.id
            let sql = phase == "swap"
                ? "UPDATE document_chunks_fts SET document_id = CASE WHEN document_id = '\(from)' THEN '\(to)' ELSE '\(from)' END"
                : "UPDATE document_chunks_fts SET document_id = '\(to)' WHERE document_id = '\(from)'"
            guard sqlite3_open_v2(index.path, &db, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK,
                  sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK, sqlite3_changes(db) == (phase == "swap" ? 2 : 1)
            else { throw Failure.home }
            let bytes = try Data(contentsOf: path)
            let cache = SQLiteDocumentSearchIndex(databaseURL: index)
            do {
                try await library.removeDocument(id: target.id)
                print("wrong owner accepted, original exists", fm.fileExists(atPath: path.path),
                      "remaining FTS rows", cache.status().indexedChunkCount)
                exit(1)
            } catch AgentDocPersistenceError.damagedRecord {}
            guard try Data(contentsOf: path) == bytes, cache.status().indexedChunkCount == 2,
                  await library.documents.count == 2 else { throw Failure.retry }
            print("wrong owner refused", phase ?? "")
            return
        }
        func checkCandidates() async throws {
            let verified = try await library.askVerified(question)
            let legacy = try await library.ask(question)
            let shadow = try await library.evaluateRetrievalShadow(question)
            let scoped = try await library.askVerified("According to \"Archive.txt\", " + question)
            print("candidate counts verified/legacy/shadow/scoped", verified.results.count,
                  legacy.results.count, shadow.lexical.count, scoped.results.count)
            for response in [verified, legacy] {
                guard response.results.map(\.chunk.documentID) == [other.id],
                      response.relatedCandidates.map(\.result.chunk.documentID) == [other.id],
                      response.answer.snippets.isEmpty, response.answer.factualCitations.isEmpty,
                      let hit = response.relatedCandidates.first,
                      try await library.inspectRelatedCandidate(hit)?.documentID == other.id
                else { exit(1) }
            }
            guard scoped.results.isEmpty, scoped.answer.evidenceDisposition == .noVerifiedAnswer,
                  shadow.lexical.map(\.documentID) == [other.id] else { throw Failure.source }
        }
        if let phase, ["revision", "double", "intent"].contains(phase) {
            let catalog = try PersistentDocumentStore.directory(in: support)
            let record = catalog.appendingPathComponent(target.id.uuidString + ".record")
            let saved = home.appendingPathComponent("saved-record")
            let bytes = try Data(contentsOf: record)
            let source = try Data(contentsOf: path)
            let displaced: URL
            switch phase {
            case "revision":
                // A different valid snapshot has the same original but new chunk IDs.
                guard var fields = try JSONSerialization.jsonObject(with: bytes.dropFirst(32)) as? [String: Any]
                else { throw Failure.source }
                fields["chunkIDs"] = [UUID().uuidString]
                let body = try JSONSerialization.data(withJSONObject: fields)
                try fm.moveItem(at: record, to: saved)
                try (Data(SHA256.hash(data: body)) + body).write(to: record, options: .withoutOverwriting)
                displaced = record
            case "double":
                displaced = catalog.appendingPathComponent(target.id.uuidString + ".deleting")
                try fm.copyItem(at: record, to: displaced)
            default:
                displaced = catalog.appendingPathComponent(target.storedFilename + ".pending")
                let checksum = SHA256.hash(data: Data("other revision".utf8))
                try (Data([2]) + Data(checksum) + Data(target.storedFilename.utf8)).write(to: displaced, options: .withoutOverwriting)
            }
            let ask = "According to \"Archive.txt\", what is the Quartz R2 standard warranty period?"
            var rejected = false
            do {
                let stale = try await library.askVerified(ask)
                print(phase, "stale citations", stale.answer.factualCitations.count)
            } catch AgentDocPersistenceError.damagedRecord { rejected = true }
            let shown = try await library.inspectRelatedCandidate(oldHit) != nil
            print(phase, "old passage shown", shown)
            guard rejected, !shown else { exit(1) }
            try await checkCandidates()
            do { try await library.removeDocument(id: target.id); throw Failure.retry }
            catch AgentDocPersistenceError.damagedRecord {}
            guard try Data(contentsOf: path) == source, fm.fileExists(atPath: displaced.path),
                  try await library.askVerified(question).results.map(\.chunk.documentID) == [other.id]
            else { throw Failure.retry }
            try fm.moveItem(at: displaced, to: home.appendingPathComponent("held-" + phase))
            if phase == "revision" { try fm.moveItem(at: saved, to: record) }
            return
        }
        guard phase == "mismatch" else { throw Failure.home }
        let backup = home.appendingPathComponent("held.txt")
        let replacement = Data("Unrelated edition".utf8)
        try fm.moveItem(at: path, to: backup)
        try replacement.write(to: path, options: .withoutOverwriting)
        let index = SQLiteDocumentSearchIndex(databaseURL: try PersistentDocumentStore.directory(in: support)
            .appendingPathComponent("search.sqlite"))
        try await checkCandidates()
        var safe = true
        for attempt in 1...2 {
            do { try await library.removeDocument(id: target.id); throw Failure.retry }
            catch AgentDocPersistenceError.originalMismatch {}
            let current = try await library.askVerified(question)
            do {
                _ = try await library.askVerified("According to \"Archive.txt\", " + question)
                throw Failure.source
            } catch AgentDocPersistenceError.originalMismatch {}
            guard let live = current.relatedCandidates.first,
                  try await library.inspectRelatedCandidate(live)?.documentID == other.id
            else { throw Failure.source }
            let retry = await library.documents.first { $0.id == target.id }
            let rows = index.status().indexedChunkCount
            print("attempt", attempt, "indexed", rows, "related", current.relatedCandidates.count)
            guard try Data(contentsOf: path) == replacement else { throw Failure.retry }
            if rows != 1 || retry?.hasSearchableText != false || current.results.map(\.chunk.documentID) != [other.id]
                || !current.answer.factualCitations.isEmpty { safe = false }
        }
        try fm.moveItem(at: path, to: home.appendingPathComponent("replacement.txt"))
        try fm.moveItem(at: backup, to: path)
        // Even if the original returns, stale handles stay retired until reopen.
        guard safe, try await library.inspectRelatedCandidate(oldHit) == nil else { throw Failure.source }
    }
}
