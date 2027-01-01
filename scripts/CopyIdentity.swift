// Inject a file move between writing a synthetic private copy and committing it.
@testable import AgentDocCore
import Foundation
import SQLite3
import CryptoKit

@main struct CopyIdentity {
    enum Failure: Error { case home, phase, ownership, evidence }

    @MainActor static func main() async throws {
        let fm = FileManager.default
        let home = fm.temporaryDirectory.resolvingSymlinksInPath()
        guard home.lastPathComponent.hasPrefix("persistent-home."),
              let support = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first,
              support.resolvingSymlinksInPath().path.hasPrefix(home.path + "/") else { throw Failure.home }
        let sibling = "Cedar pump capacity is 48 liters."
        let phase = CommandLine.arguments.last
        let retained = home.appendingPathComponent("moved.txt")
        let other = home.appendingPathComponent("other.txt")
        let proof = home.appendingPathComponent("copy-name")
        let sentence = "Quartz R2 standard warranty is 7 years from purchase."
        let question = "What is the Quartz R2 standard warranty period?"
        if phase == "seed" {
            let library = try await AgentDocLibrary.openPersistent()
            let published = try await library.importText(title: "Published", text: sentence)
            try Data(published.id.uuidString.utf8).write(to: home.appendingPathComponent("published-id"))
            try Data("Quartz R2 standard warranty is 3 years from purchase.".utf8).write(to: other)
            return
        }
        if phase == "staged" {
            // End this process after the private copy, before publishing a record.
            let store = try PersistentDocumentStore()
            let name = PersistentDocumentStore.filename(UUID(), text: true)
            let data = Data(sibling.utf8)
            try store.beginCopy(name, contents: data)
            try data.write(to: DocumentImportService.importedDocumentsDirectory().appendingPathComponent(name), options: .withoutOverwriting)
            try Data(name.utf8).write(to: proof, options: .withoutOverwriting)
            return
        }
        if phase == "interruptedCleanup" {
            let name = try String(contentsOf: proof, encoding: .utf8)
            let path = try DocumentImportService.storedDocumentURL(named: name)
            let marker = try PersistentDocumentStore.directory(in: support).appendingPathComponent(name + ".pending")
            let held = home.appendingPathComponent("held-intent")
            let changed = Data([2]) + Data(SHA256.hash(data: Data(sentence.utf8))) + Data(name.utf8)
            let store = try PersistentDocumentStore(originalReadObserver: { url in
                guard url == path else { return }
                try FileManager.default.moveItem(at: marker, to: held)
                try changed.write(to: marker, options: .withoutOverwriting)
            })
            let cache = SQLiteDocumentSearchIndex(persistentStore: store)
            let library = InMemoryDocumentLibrary(searchIndex: cache)
            let retries = try await store.restore(into: library)
            guard retries.count == 1, let retry = retries.first, retry.storedFilename == name,
                  !retry.hasSearchableText, cache.status().indexedChunkCount == 1 else { throw Failure.phase }
            var rejected = false
            do { try store.delete(retry) }
            catch AgentDocPersistenceError.originalMismatch { rejected = true }
            print("interrupted cleanup rejected", rejected, "copy", fm.fileExists(atPath: path.path),
                  "marker", fm.fileExists(atPath: marker.path))
            guard rejected, try Data(contentsOf: path) == Data(sibling.utf8),
                  try Data(contentsOf: marker) == changed else { exit(1) }
            try fm.moveItem(at: marker, to: home.appendingPathComponent("changed-intent"))
            try fm.moveItem(at: held, to: marker)
            return
        }
        if phase == "recoveredCopy" {
            let library = try await AgentDocLibrary.openPersistent()
            let name = try String(contentsOf: proof, encoding: .utf8)
            let docs = await library.documents
            guard docs.count == 2, docs.contains(where: { $0.storedFilename == name && !$0.hasSearchableText }),
                  try await library.askVerified("Cedar").results.isEmpty,
                  try await library.askVerified(question).answer.factualCitations.first?.body == sentence
            else { throw Failure.evidence }
            print("retry isolated, published citation intact")
            return
        }
        if phase == "legacy" {
            let id = UUID()
            let name = PersistentDocumentStore.filename(id, text: true)
            let marker = try PersistentDocumentStore.directory(in: support).appendingPathComponent(name + ".pending")
            let path = support.appendingPathComponent("ImportedDocuments").appendingPathComponent(name)
            try Data(name.utf8).write(to: marker, options: .withoutOverwriting)
            try Data(sentence.utf8).write(to: path, options: .withoutOverwriting)
            let library = try await AgentDocLibrary.openPersistent()
            let saved = home.appendingPathComponent("legacy-original")
            try fm.moveItem(at: path, to: saved)
            try Data(sibling.utf8).write(to: path, options: .withoutOverwriting)
            do {
                try await library.removeDocument(id: id)
                throw Failure.ownership
            } catch AgentDocPersistenceError.originalMismatch {}
            guard try Data(contentsOf: path) == Data(sibling.utf8),
                  try Data(contentsOf: marker) == Data(name.utf8) else { throw Failure.ownership }
            try fm.moveItem(at: path, to: home.appendingPathComponent("legacy-replacement"))
            try fm.moveItem(at: saved, to: path)
            try await library.removeDocument(id: id)
            guard await library.documents.count == 2, !fm.fileExists(atPath: path.path),
                  !fm.fileExists(atPath: marker.path) else { throw Failure.ownership }
            print("legacy replacement preserved, original retry removed")
            return
        }
        let library: AgentDocLibrary
        if phase == "fail" {
            let store = try PersistentDocumentStore()
            // If the draft is committed to FTS before validation, a second
            // failure during compensating cleanup leaves its private text behind.
            var db: OpaquePointer?
            defer { sqlite3_close(db) }
            let trigger = """
            CREATE TRIGGER deny_cleanup BEFORE DELETE ON indexed_source_receipts
            BEGIN SELECT RAISE(ABORT, 'synthetic cleanup failure'); END
            """
            guard sqlite3_open_v2(store.indexURL.path, &db, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK,
                  sqlite3_exec(db, trigger, nil, nil, nil) == SQLITE_OK else { throw Failure.home }
            library = AgentDocLibrary(indexURL: store.indexURL, backend: RuleBasedIntelligenceBackend(),
                deleteStoredFile: DocumentImportService.deleteStoredFile, writeStoredText: { name, data in
                    try DocumentImportService.writeStoredText(data, named: name)
                    guard data != Data(sibling.utf8) else { return }
                    let path = try DocumentImportService.storedDocumentURL(named: name)
                    try Data(name.utf8).write(to: proof)
                    try FileManager.default.moveItem(at: path, to: retained)
                    try FileManager.default.copyItem(at: other, to: path)
                }, persistentStore: store)
            async let parallel = library.importText(title: "Pump", text: sibling)
            do {
                _ = try await library.importText(title: "Draft", text: "Quartz R2 standard warranty is 5 years from purchase.")
                throw Failure.ownership
            } catch AgentDocPersistenceError.originalMismatch {}
            let pump = try await parallel
            try Data(pump.id.uuidString.utf8).write(to: home.appendingPathComponent("pump-id"))
            let count = SQLiteDocumentSearchIndex(databaseURL: store.indexURL).status().indexedChunkCount
            print("FTS rows after rejected draft with cleanup blocked", count)
            guard sqlite3_exec(db, "DROP TRIGGER deny_cleanup", nil, nil, nil) == SQLITE_OK,
                  count == 2 else { throw Failure.evidence }
            // Check the actual on-disk rows before reopen can rebuild them.
            var statement: OpaquePointer?
            defer { sqlite3_finalize(statement) }
            let published = try String(contentsOf: home.appendingPathComponent("published-id"), encoding: .utf8)
            var expected = [published: sentence, pump.id.uuidString: sibling]
            let sql = "SELECT document_id, body FROM document_chunks_fts"
            guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else { throw Failure.home }
            for _ in 0..<2 {
                guard sqlite3_step(statement) == SQLITE_ROW,
                      let owner = sqlite3_column_text(statement, 0), let body = sqlite3_column_text(statement, 1),
                      expected.removeValue(forKey: String(cString: owner)) == String(cString: body)
                else { throw Failure.evidence }
            }
            guard expected.isEmpty, sqlite3_step(statement) == SQLITE_DONE else { throw Failure.evidence }
        } else {
            library = try await AgentDocLibrary.openPersistent()
            let expected = try String(contentsOf: home.appendingPathComponent("pump-id"), encoding: .utf8)
            let pump = try await library.askVerified("What is the Cedar pump capacity?")
            guard pump.results.first?.chunk.documentID.uuidString == expected,
                  pump.results.first?.chunk.body == sibling else { throw Failure.evidence }
            let result = try await library.askVerified(question)
            guard result.answer.summary == sentence, result.answer.factualCitations.first?.body == sentence,
                  result.results.allSatisfy({ $0.chunk.documentTitle.contains("Published") })
            else { throw Failure.evidence }
        }
        let name = try String(contentsOf: proof, encoding: .utf8)
        let path = support.appendingPathComponent("ImportedDocuments").appendingPathComponent(name)
        let preserved = fm.fileExists(atPath: path.path)
        print(phase ?? "", "pending path preserved", preserved)
        guard preserved else { exit(1) }
        let docs = await library.documents
        guard let pending = docs.first(where: { $0.storedFilename == name }), !pending.hasSearchableText
        else { throw Failure.ownership }
        if phase == "recover" {
            guard try Data(contentsOf: path) == Data(contentsOf: retained) else { throw Failure.ownership }
            // A backup restores a different, internally consistent pending pair
            // after the caller has already selected the original retry item.
            let marker = try PersistentDocumentStore.directory(in: support).appendingPathComponent(name + ".pending")
            let saved = home.appendingPathComponent("selected-intent")
            let selected = home.appendingPathComponent("selected-copy")
            try fm.moveItem(at: marker, to: saved)
            try fm.moveItem(at: path, to: selected)
            let bytes = try Data(contentsOf: other)
            let revision = Data([2]) + Data(SHA256.hash(data: bytes)) + Data(name.utf8)
            try revision.write(to: marker, options: .withoutOverwriting)
            try bytes.write(to: path, options: .withoutOverwriting)
            do {
                try await library.removeDocument(id: pending.id)
                print("stale removal accepted, replacement exists:", fm.fileExists(atPath: path.path))
                exit(1)
            } catch AgentDocPersistenceError.originalMismatch {}
            guard try Data(contentsOf: path) == bytes, try Data(contentsOf: marker) == revision
            else { throw Failure.ownership }
            try fm.moveItem(at: marker, to: home.appendingPathComponent("other-intent"))
            try fm.moveItem(at: path, to: home.appendingPathComponent("other-copy"))
            try fm.moveItem(at: saved, to: marker)
            try fm.moveItem(at: selected, to: path)
            try await library.removeDocument(id: pending.id)
            guard !fm.fileExists(atPath: path.path), !fm.fileExists(atPath: marker.path)
            else { throw Failure.ownership }
            print("replacement pair preserved, selected retry removed")
            return
        }
        do {
            try await library.removeDocument(id: pending.id)
            throw Failure.ownership
        } catch AgentDocPersistenceError.originalMismatch {}
        guard try Data(contentsOf: path) == Data(contentsOf: other) else { throw Failure.ownership }
        if phase == "retry" {
            try fm.moveItem(at: path, to: home.appendingPathComponent("preserved.txt"))
            try fm.copyItem(at: retained, to: path)
        }
    }
}
