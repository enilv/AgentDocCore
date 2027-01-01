// Exercise a stale SQLite index inside one fresh synthetic home only.
@testable import AgentDocCore
import Foundation
import SQLite3

@main struct IndexOwnership {
    enum Failure: Error { case home, database, provenance }

    @MainActor static func main() async throws {
        let fm = FileManager.default
        let home = fm.temporaryDirectory.resolvingSymlinksInPath()
        guard home.lastPathComponent.hasPrefix("persistent-home."),
              let support = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first,
              support.resolvingSymlinksInPath().path.hasPrefix(home.path + "/") else { throw Failure.home }
        let phase = CommandLine.arguments.last
        if phase == "lateLog" {
            let store = try PersistentDocumentStore()
            try store.validateIndex()
            for suffix in ["-wal", "-journal", "-shm"] {
                let path = URL(fileURLWithPath: store.indexURL.path + suffix)
                let marker = Data("partial restore".utf8)
                try marker.write(to: path, options: .withoutOverwriting)
                do {
                    try store.validateIndex()
                    print("accepted sidecar next to empty main", suffix)
                    exit(1)
                } catch AgentDocPersistenceError.unsafeStorage {}
                guard try Data(contentsOf: path) == marker else { throw Failure.database }
                try fm.moveItem(at: path, to: home.appendingPathComponent("held" + suffix))
                try store.validateIndex()
            }
            print("late recovery sidecars preserved")
            return
        }
        if phase == "orphanLog" || phase == "emptyMain" || phase == "logWriter" {
            let root = try PersistentDocumentStore.directory(in: support)
            let index = root.appendingPathComponent("search.sqlite")
            if phase == "logWriter" {
                try fm.createDirectory(at: root, withIntermediateDirectories: true)
                var db: OpaquePointer?
                guard sqlite3_open(index.path, &db) == SQLITE_OK,
                      sqlite3_exec(db, "PRAGMA journal_mode=WAL; PRAGMA user_version=128;", nil, nil, nil) == SQLITE_OK
                else { throw Failure.database }
                // Simulate an interrupted writer without storing document content.
                kill(getpid(), SIGKILL)
                throw Failure.database
            }
            let writer = Process()
            writer.executableURL = Bundle.main.executableURL
            writer.arguments = ["logWriter"]
            try writer.run()
            writer.waitUntilExit()
            guard writer.terminationReason == .uncaughtSignal, writer.terminationStatus == SIGKILL else { throw Failure.database }
            let wal = root.appendingPathComponent("search.sqlite-wal")
            let prior = try Data(contentsOf: wal)
            let held = home.appendingPathComponent("held.sqlite")
            try fm.moveItem(at: index, to: held)
            let truncated = phase == "emptyMain"
            if truncated { try Data().write(to: index, options: .withoutOverwriting) }
            var accepted = false
            do {
                _ = try await AgentDocLibrary.openPersistent()
                accepted = true
            } catch AgentDocPersistenceError.unsafeStorage {}
            let preserved = (try? Data(contentsOf: wal)) == prior
            print(phase ?? "", "accepted", accepted, "prior WAL bytes", prior.count, "unchanged", preserved)
            guard !accepted, !prior.isEmpty, preserved, fm.fileExists(atPath: index.path) == truncated else { exit(1) }
            if truncated {
                guard try Data(contentsOf: index).isEmpty else { throw Failure.database }
                try fm.moveItem(at: index, to: home.appendingPathComponent("empty.sqlite"))
            }
            try fm.moveItem(at: held, to: index)
            let recovered = try await AgentDocLibrary.openPersistent()
            guard await recovered.documents.isEmpty else { throw Failure.provenance }
            var db: OpaquePointer?, version: OpaquePointer?
            defer { sqlite3_finalize(version); sqlite3_close(db) }
            guard sqlite3_open_v2(index.path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK,
                  sqlite3_prepare_v2(db, "PRAGMA user_version", -1, &version, nil) == SQLITE_OK,
                  sqlite3_step(version) == SQLITE_ROW, sqlite3_column_int(version, 0) == 128
            else { throw Failure.database }
            print("matching main restored, committed version 128 recovered")
            return
        }
        let proof = home.appendingPathComponent("sources.json")
        let sentence = "Quartz R2 standard warranty is 7 years from purchase."
        let query = "What does Quartz R2 warranty say about shipping?"
        if phase == "session" {
            let session = AgentDocLibrary()
            let empty = try await session.askVerified(query)
            let doc = try await session.importText(title: "Manual", text: sentence)
            let local = try await session.askVerified(query)
            let saved = try JSONDecoder().decode([UUID: UUID].self, from: Data(contentsOf: proof))
            guard empty.results.isEmpty, saved[doc.id] == nil,
                  local.results.map(\.chunk.documentID) == [doc.id] else { throw Failure.provenance }
            print("session source isolated")
            return
        }
        if let phase, ["foreign", "alternateFTS", "extendedReceipt", "older"].contains(phase) {
            let index = try PersistentDocumentStore.directory(in: support).appendingPathComponent("search.sqlite")
            let held = home.appendingPathComponent("prior-" + phase)
            for suffix in ["", "-wal", "-shm", "-journal"] {
                let path = URL(fileURLWithPath: index.path + suffix)
                if fm.fileExists(atPath: path.path) {
                    try fm.moveItem(at: path, to: URL(fileURLWithPath: held.path + suffix))
                }
            }
            var setup: OpaquePointer?
            // The initial SDK used only this FTS5 declaration. Newer
            // optional tables should be added only to compatible indexes.
            let legacy = """
                CREATE VIRTUAL TABLE document_chunks_fts USING fts5(
                    chunk_id UNINDEXED, document_id UNINDEXED, document_title, title, body,
                    page_number UNINDEXED, ordinal UNINDEXED);
                """
            let sql: String
            switch phase {
            case "foreign":
                sql = """
                CREATE TABLE document_chunks_fts(chunk_id, document_id, document_title, title, body, page_number, ordinal);
                INSERT INTO document_chunks_fts VALUES ('backup','owner','Other','Archive','Saved row',1,0);
                """
            case "alternateFTS":
                sql = legacy.replacingOccurrences(of: "title, body,", with: "title, body UNINDEXED,")
            case "extendedReceipt":
                sql = legacy + """
                CREATE TABLE indexed_source_receipts (document_id TEXT PRIMARY KEY NOT NULL,
                    format_version INTEGER NOT NULL, chunk_count INTEGER NOT NULL, body_bytes INTEGER NOT NULL,
                    source_digest TEXT NOT NULL, indexed_digest TEXT NOT NULL, extra TEXT) WITHOUT ROWID;
                INSERT INTO indexed_source_receipts VALUES ('backup',2,1,2,'a','b','retained');
                """
            default: sql = legacy
            }
            guard sqlite3_open(index.path, &setup) == SQLITE_OK,
                  sqlite3_exec(setup, sql, nil, nil, nil) == SQLITE_OK,
                  sqlite3_close(setup) == SQLITE_OK else { throw Failure.database }
            if phase != "older" {
                let bytes = try Data(contentsOf: index)
                var accepted = false
                do {
                    _ = try await AgentDocLibrary.openPersistent()
                    accepted = true
                } catch AgentDocPersistenceError.unsafeStorage {}
                let preserved = try Data(contentsOf: index) == bytes
                print(phase, "accepted", accepted, "unchanged", preserved)
                guard !accepted, preserved else { exit(1) }
                return
            }
        }
        let library = try await AgentDocLibrary.openPersistent()
        if phase == "seed" {
            for _ in 0..<2 { _ = try await library.importText(title: "Manual", text: sentence) }
        }
        let initial = try await library.askVerified(query)
        let sources = Dictionary(initial.results.map { ($0.chunk.documentID, $0.chunk.id) }, uniquingKeysWith: { first, _ in first })
        print(phase ?? "", "initial", sources.count, initial.results.map(\.sourceLabel))
        guard initial.results.count == 2, sources.count == 2, initial.results.allSatisfy({ $0.sourceLabel == "SQLite FTS" }) else { throw Failure.provenance }
        if phase == "seed" {
            try JSONEncoder().encode(sources).write(to: proof, options: .withoutOverwriting)
            return
        }
        guard try JSONDecoder().decode([UUID: UUID].self, from: Data(contentsOf: proof)) == sources else {
            throw Failure.provenance
        }
        if phase == "context" {
            guard let first = initial.relatedCandidates.first, let last = initial.relatedCandidates.last,
                  let document = await library.documents.first(where: { $0.id == first.result.chunk.documentID })
            else { throw Failure.provenance }
            let privateURL = try DocumentImportService.storedDocumentURL(named: document.storedFilename)
            let held = home.appendingPathComponent("prior.txt")
            try fm.moveItem(at: privateURL, to: held)
            try Data((sentence + "\n\n\nException: coverage ends early.").utf8)
                .write(to: privateURL, options: .withoutOverwriting)
            let stale = try await library.inspectRelatedCandidate(first)
            let unaffected = try await library.inspectRelatedCandidate(last)
            try fm.moveItem(at: privateURL, to: home.appendingPathComponent("revision.txt"))
            try fm.moveItem(at: held, to: privateURL)
            guard stale == nil, unaffected?.location == .textLines(1...1),
                  unaffected?.documentID == last.result.chunk.documentID,
                  try await library.inspectRelatedCandidate(first)?.passage == sentence else { throw Failure.provenance }
            print("changed TXT context rejected, sibling and restored source matched")
            return
        }
        if phase == "recovered" || phase == "older" { return }
        let path = try PersistentDocumentStore.directory(in: support).appendingPathComponent("search.sqlite")
        var db: OpaquePointer?
        defer { sqlite3_close(db) }
        guard sqlite3_open_v2(path.path, &db, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK else { throw Failure.database }
        let ids = sources.keys.map(\.uuidString).sorted()
        let sql: String
        switch phase {
        case "stale":
            sql = "UPDATE document_chunks_fts SET title = 'Gauge', body = 'Rainfall' WHERE document_id = '\(ids[0])'"
        case "suffix":
            sql = "UPDATE document_chunks_fts SET body = body || char(0) || 'stale' WHERE document_id = '\(ids[0])'"
        case "location":
            sql = "UPDATE document_chunks_fts SET page_number = 9, ordinal = 3 WHERE document_id = '\(ids[0])'"
        case "duplicate":
            sql = """
            INSERT INTO document_chunks_fts SELECT * FROM document_chunks_fts ORDER BY chunk_id LIMIT 1
            """
        case "swap":
            sql = """
            UPDATE document_chunks_fts SET document_id = CASE document_id
              WHEN '\(ids[0])' THEN '\(ids[1])' ELSE '\(ids[0])' END
            """
        default: throw Failure.home
        }
        guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else { throw Failure.database }
        if phase == "swap" {
            // New writes fail, including after restart. Restoring the two
            // known documents is still permitted by the synthetic fault.
            let trigger = """
            CREATE TRIGGER fail_new_source BEFORE INSERT ON indexed_source_receipts
            WHEN NEW.document_id NOT IN ('\(ids[0])', '\(ids[1])')
            BEGIN SELECT RAISE(ABORT, 'synthetic save failure'); END
            """
            guard sqlite3_exec(db, trigger, nil, nil, nil) == SQLITE_OK else { throw Failure.database }
            do {
                _ = try await library.importText(title: "Manual", text: sentence)
                throw Failure.provenance
            } catch let error as NSError where error.domain == "AgentDoc.SQLiteDocumentSearchIndex"
                && error.localizedDescription.contains("synthetic save failure") {}
            guard await library.documents.count == 2 else { throw Failure.provenance }
            print("failed third import stayed unpublished")
        }
        let result = try await library.askVerified(query)
        print("after fault", phase ?? "", result.results.count, result.results.map(\.sourceLabel))
        guard Set(result.results.map(\.chunk.documentID)) == Set(sources.keys),
              result.results.count == 2, result.relatedCandidates.count == 2,
              result.answer.factualCitations.isEmpty,
              result.results.allSatisfy({ $0.sourceLabel == "In-memory" && sources[$0.chunk.documentID] == $0.chunk.id })
        else { throw Failure.provenance }
        for candidate in result.relatedCandidates {
            guard let source = try await library.inspectRelatedCandidate(candidate),
                  source.documentID == candidate.result.chunk.documentID,
                  source.location == .textLines(1...1), source.passage == sentence else { throw Failure.provenance }
        }
    }
}
