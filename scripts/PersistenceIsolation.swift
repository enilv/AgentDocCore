// Run only in a fresh synthetic home via test-removal-isolation.sh.
@testable import AgentDocCore
import CoreText
import SQLite3
import Foundation

@main struct PersistenceIsolation {
    enum Failure: Error { case home, lock, provenance, conflict, recovery, damage, rollback, save }

    static func child(_ phase: String, killed: Bool = false) throws {
        let process = Process()
        process.executableURL = Bundle.main.executableURL
        process.arguments = [phase]
        try process.run()
        process.waitUntilExit()
        guard process.terminationReason == (killed ? .uncaughtSignal : .exit),
              process.terminationStatus == (killed ? SIGKILL : 0) else { throw Failure.recovery }
    }

    @MainActor static func main() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.resolvingSymlinksInPath()
        guard root.lastPathComponent.hasPrefix("persistent-home."),
              let support = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first,
              support.resolvingSymlinksInPath().path.hasPrefix(root.path + "/") else { throw Failure.home }
        let originals = support.appendingPathComponent("ImportedDocuments")
        let catalog = try PersistentDocumentStore.directory(in: support)
        let proof = root.appendingPathComponent("proof.json")
        let source = root.appendingPathComponent("West.pdf")
        let phase = CommandLine.arguments.last
        let question = "What is the Quartz R2 standard warranty period?"
        let text = "Quartz R2 standard warranty is 7 years from purchase."
        if phase == "walSeed" {
            let library = try await AgentDocLibrary.openPersistent()
            let doc = try await library.importText(title: "Warranty", text: text)
            let answer = try await library.askVerified(question)
            guard let chunk = answer.answer.factualCitations.first?.sourceChunkID else { throw Failure.provenance }
            try JSONEncoder().encode([doc.id, chunk]).write(to: proof, options: .withoutOverwriting)
            return
        }
        if phase == "walWriter" {
            // Checkpoint stale text under the same chunk ID. The correction
            // must exist only in the WAL when this isolated writer dies.
            let path = catalog.appendingPathComponent("search.sqlite")
            var db: OpaquePointer?
            guard sqlite3_open_v2(path.path, &db, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK,
                  sqlite3_exec(db, """
                  PRAGMA journal_mode=WAL;
                  PRAGMA wal_autocheckpoint=0;
                  UPDATE document_chunks_fts SET body='Quartz R2 standard warranty is 3 years. RetiredZephyr';
                  """, nil, nil, nil) == SQLITE_OK, sqlite3_changes(db) == 1,
                  sqlite3_wal_checkpoint_v2(db, "main", SQLITE_CHECKPOINT_TRUNCATE, nil, nil) == SQLITE_OK,
                  sqlite3_exec(db, "UPDATE document_chunks_fts SET body='\(text)'", nil, nil, nil) == SQLITE_OK,
                  sqlite3_changes(db) == 1 else { throw Failure.save }
            kill(getpid(), SIGKILL)
            throw Failure.recovery
        }
        if phase == "walTear" {
            try child("walWriter", killed: true)
            let wal = catalog.appendingPathComponent("search.sqlite-wal")
            let bytes = try Data(contentsOf: wal)
            guard bytes.count > 96 else { throw Failure.damage }
            try fm.moveItem(at: wal, to: root.appendingPathComponent("intact-wal"))
            try bytes.dropLast(64).write(to: wal, options: .withoutOverwriting)
            print("killed isolated writer, WAL bytes", bytes.count, "retained prefix", bytes.count - 64)
            return
        }
        if phase == "walControl" {
            // Separate synthetic home: never open SQLite ahead of the SDK
            // in the recovery arm. Confirm the torn log leaves a stale hit.
            var db: OpaquePointer?, statement: OpaquePointer?
            defer { sqlite3_finalize(statement); sqlite3_close(db) }
            let path = catalog.appendingPathComponent("search.sqlite")
            let sql = "SELECT body FROM document_chunks_fts WHERE document_chunks_fts MATCH 'RetiredZephyr'"
            guard sqlite3_open_v2(path.path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK,
                  sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK,
                  sqlite3_step(statement) == SQLITE_ROW,
                  String(cString: sqlite3_column_text(statement, 0)).contains("3 years"),
                  sqlite3_step(statement) == SQLITE_DONE else { throw Failure.damage }
            print("raw SQLite control: one stale 3-year hit")
            return
        }
        if phase == "walRecover" || phase == "walRecheck" {
            let ids = try JSONDecoder().decode([UUID].self, from: Data(contentsOf: proof))
            let library = try await AgentDocLibrary.openPersistent()
            let current = try await library.askVerified(question)
            let retired = try await library.askVerified("RetiredZephyr")
            guard let doc = await library.documents.first, doc.id == ids[0],
                  try Data(contentsOf: originals.appendingPathComponent(doc.storedFilename)) == Data(text.utf8),
                  current.results.map(\.chunk.id) == [ids[1]], current.results.first?.sourceLabel == "SQLite FTS",
                  current.answer.factualCitations.map(\.sourceChunkID) == [ids[1]],
                  current.answer.factualCitations.first?.body == text,
                  retired.results.isEmpty, retired.answer.snippets.isEmpty else { throw Failure.provenance }
            print(phase ?? "", "original bytes, FTS ID and 7-year citation matched; retired hits", retired.results.count)
            return
        }
        if phase == "contender" {
            do { _ = try await AgentDocLibrary.openPersistent(); throw Failure.lock }
            catch AgentDocPersistenceError.alreadyOpen { return }
        }
        if phase == "kills" {
            try child("delete-start", killed: true)
            try child("delete-committed", killed: true)
            try child("interrupt", killed: true)
            print("SIGKILL at staged deletion, missing original and pending import")
            return
        }
        if phase == "delete-start" || phase == "delete-committed" {
            // Stage the two on-disk boundaries independently of the facade.
            // Moving the disposable third original preserves its test bytes.
            let library = try await AgentDocLibrary.openPersistent()
            if phase == "delete-start" {
                let doc = try await library.importText(title: "Temporary", text: "Transient data for deletion.")
                let record = catalog.appendingPathComponent(doc.id.uuidString + ".record")
                try fm.moveItem(at: record, to: record.deletingPathExtension().appendingPathExtension("deleting"))
            } else {
                guard let doc = await library.documents.first(where: { $0.title == "Temporary" })
                else { throw Failure.recovery }
                try fm.moveItem(at: originals.appendingPathComponent(doc.storedFilename),
                                to: root.appendingPathComponent("retired"))
            }
            kill(getpid(), SIGKILL)
            throw Failure.recovery
        }
        if phase == "postindex" {
            // Block both metadata publication and any compensating index delete.
            let store = try PersistentDocumentStore()
            let index = SQLiteDocumentSearchIndex(databaseURL: store.indexURL)
            let memory = InMemoryDocumentLibrary(searchIndex: index)
            let id = UUID()
            let name = PersistentDocumentStore.filename(id, text: true)
            try store.beginCopy(name, contents: Data(text.utf8))
            try DocumentImportService.writeStoredText(Data(text.utf8), named: name)
            let blocker = catalog.appendingPathComponent(id.uuidString + ".record")
            try fm.createDirectory(at: blocker, withIntermediateDirectories: false)
            let document = UserDocument(id: id, title: "Transient", categoryRaw: "Other", pageCount: 0,
                sourceFormat: "TXT", processingStateRaw: DocumentProcessingState.ready.rawValue,
                storedFilename: name, hasSearchableText: true)
            let chunks = try PlainTextImportAdapter.chunks(Data(text.utf8)).map { row in
                DocumentChunk(documentID: id, documentTitle: document.title, pageNumber: row.pageNumber,
                    ordinal: row.ordinal, title: row.title, body: row.body, normalizedText: row.normalizedText,
                    sourceLineStart: row.sourceLineStart, sourceLineEnd: row.sourceLineEnd)
            }
            var db: OpaquePointer?
            defer { sqlite3_close(db) }
            let trigger = """
            CREATE TRIGGER deny_compensation BEFORE DELETE ON indexed_source_receipts
            BEGIN SELECT RAISE(ABORT, 'cleanup unavailable'); END
            """
            guard sqlite3_open_v2(store.indexURL.path, &db, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK,
                  sqlite3_exec(db, trigger, nil, nil, nil) == SQLITE_OK else { throw Failure.save }
            do { _ = try await memory.register(document: document, chunks: chunks, store: store); throw Failure.save }
            catch is CocoaError {}
            let rows = index.status().indexedChunkCount
            print("rows with blocked catalog and failed compensation", rows)
            guard sqlite3_exec(db, "DROP TRIGGER deny_compensation", nil, nil, nil) == SQLITE_OK,
                  await memory.documents.isEmpty, rows == 2 else { exit(1) }
            try fm.moveItem(at: blocker, to: root.appendingPathComponent("record-blocker"))
            try fm.moveItem(at: originals.appendingPathComponent(name), to: root.appendingPathComponent("uncommitted"))
            store.finishFailedCopyIfAbsent(name)
            print("blocked catalog destination: no publication or stale rows")
            return
        }
        if phase == "interrupt" {
            let store = try PersistentDocumentStore()
            let stale = DocumentChunk(documentID: UUID(), documentTitle: "Ghost", pageNumber: 1,
                ordinal: 0, title: "Ghost", body: "Phantom", normalizedText: "phantom")
            try SQLiteDocumentSearchIndex(databaseURL: store.indexURL).index(chunk: stale)
            let name = PersistentDocumentStore.filename(UUID(), text: true)
            try store.beginCopy(name, contents: Data(text.utf8))
            try DocumentImportService.writeStoredText(Data(text.utf8), named: name)
            // Stop before registration, without running cleanup handlers.
            kill(getpid(), SIGKILL)
            throw Failure.recovery
        }
        if phase == "damage" {
            let db = catalog.appendingPathComponent("search.sqlite")
            let files = try fm.contentsOfDirectory(at: catalog, includingPropertiesForKeys: nil)
                .filter { $0.lastPathComponent.hasPrefix("search.sqlite") }
            for file in files { try fm.moveItem(at: file, to: root.appendingPathComponent(file.lastPathComponent)) }
            let invalid = Data(repeating: 65, count: 512)
            try invalid.write(to: db)
            do { _ = try await AgentDocLibrary.openPersistent(); throw Failure.damage }
            catch is Failure { throw Failure.damage } catch {}
            guard try Data(contentsOf: db) == invalid else { throw Failure.damage }
            try fm.moveItem(at: db, to: root.appendingPathComponent("invalid.sqlite"))
            for file in files { try fm.moveItem(at: root.appendingPathComponent(file.lastPathComponent), to: file) }
            print("damaged SQLite refused without overwriting the file")
            let record = try fm.contentsOfDirectory(at: catalog, includingPropertiesForKeys: nil)
                .first { $0.pathExtension == "record" }!
            let saved = root.appendingPathComponent("saved")
            try fm.moveItem(at: record, to: saved)
            try Data("truncated".utf8).write(to: record)
            do { _ = try await AgentDocLibrary.openPersistent(); throw Failure.damage }
            catch AgentDocPersistenceError.damagedRecord {}
            try fm.moveItem(at: record, to: root.appendingPathComponent("bad"))
            try fm.moveItem(at: saved, to: record)
            let original = try fm.contentsOfDirectory(at: originals, includingPropertiesForKeys: nil)
                .first { $0.pathExtension == "txt" }!
            try fm.moveItem(at: original, to: saved)
            try Data("changed".utf8).write(to: original)
            do { _ = try await AgentDocLibrary.openPersistent(); throw Failure.damage }
            catch AgentDocPersistenceError.originalMismatch {}
            try fm.moveItem(at: original, to: root.appendingPathComponent("changed"))
            try fm.moveItem(at: saved, to: original)
            try fm.moveItem(at: record, to: record.deletingPathExtension().appendingPathExtension("deleting"))
            // A lookalike without an intent must never acquire deletion authority.
            try Data(text.utf8).write(to: originals.appendingPathComponent("adc-v1-" + UUID().uuidString + ".txt"))
            print("damaged catalog and changed original refused")
            return
        }
        let library = try await AgentDocLibrary.openPersistent()
        do { _ = try await AgentDocLibrary.openPersistent(); throw Failure.lock }
        catch AgentDocPersistenceError.alreadyOpen {}
        if phase == "swap" {
            guard let first = await library.documents.first else { throw Failure.home }
            try child("contender")
            let database = catalog.appendingPathComponent("search.sqlite")
            let savedIndex = root.appendingPathComponent("saved-index")
            try fm.moveItem(at: database, to: savedIndex)
            try Data().write(to: database)
            do { try await library.removeDocument(id: first.id); throw Failure.rollback }
            catch AgentDocPersistenceError.unsafeStorage {}
            guard try Data(contentsOf: database).isEmpty else { throw Failure.rollback }
            try fm.moveItem(at: database, to: root.appendingPathComponent("foreign-index"))
            try fm.moveItem(at: savedIndex, to: database)
            let savedOriginals = root.appendingPathComponent("saved-originals")
            try fm.moveItem(at: originals, to: savedOriginals)
            try fm.createDirectory(at: originals, withIntermediateDirectories: false)
            try fm.copyItem(at: savedOriginals.appendingPathComponent(first.storedFilename),
                            to: originals.appendingPathComponent(first.storedFilename))
            do { try await library.removeDocument(id: first.id); throw Failure.rollback }
            catch AgentDocPersistenceError.unsafeStorage {}
            guard fm.fileExists(atPath: originals.appendingPathComponent(first.storedFilename).path)
            else { throw Failure.rollback }
            try fm.moveItem(at: originals, to: root.appendingPathComponent("foreign-originals"))
            try fm.moveItem(at: savedOriginals, to: originals)
            print("other process excluded, swapped index and identical replacement copy untouched")
            let displaced = root.appendingPathComponent("displaced")
            try fm.moveItem(at: catalog, to: displaced)
            try fm.createDirectory(at: catalog, withIntermediateDirectories: false)
            do { try await library.removeDocument(id: first.id); throw Failure.rollback }
            catch AgentDocPersistenceError.unsafeStorage {}
            let redirected = catalog.appendingPathComponent("search.sqlite")
            if fm.fileExists(atPath: redirected.path) {
                let leaked = SQLiteDocumentSearchIndex(databaseURL: redirected).status().indexedChunkCount
                print("replacement catalog received index rows", leaked)
                exit(1)
            }
            try fm.moveItem(at: catalog, to: root.appendingPathComponent("foreign"))
            try fm.moveItem(at: displaced, to: catalog)
            guard await library.documents.count == 2 else { throw Failure.rollback }
            print("replaced directory rejected before SQLite mutation")
            return
        }
        if phase == "empty" {
            guard await library.documents.isEmpty, try await library.askVerified(question).results.isEmpty,
                  try fm.contentsOfDirectory(atPath: originals.path).count == 1,
                  fm.fileExists(atPath: source.path) else { throw Failure.recovery }
            print("final restart: no removed results, source PDF intact")
            return
        }
        if phase == "seed" {
            var bounds = CGRect(x: 0, y: 0, width: 612, height: 792)
            guard let context = CGContext(source as CFURL, mediaBox: &bounds, nil) else { throw Failure.home }
            context.beginPDFPage(nil)
            let line = NSAttributedString(string: "Quartz R2 standard warranty is 3 years from purchase.", attributes: [
                NSAttributedString.Key(kCTFontAttributeName as String): CTFontCreateWithName("Helvetica" as CFString, 13, nil)
            ])
            context.textPosition = CGPoint(x: 50, y: 700)
            CTLineDraw(CTLineCreateWithAttributedString(line), context)
            context.endPDFPage()
            context.closePDF()
            _ = try await library.importPDF(at: source)
            _ = try await library.importText(title: "East", text: text)
        }
        let index = SQLiteDocumentSearchIndex(databaseURL: catalog.appendingPathComponent("search.sqlite"))
        guard index.status().indexedChunkCount == 2 else { throw Failure.recovery }
        let conflict = try await library.askVerified(question)
        guard conflict.answer.state == .insufficientEvidence, conflict.answer.factualCitations.isEmpty,
              Set(conflict.results.map(\.chunk.documentID)).count == 2 else { throw Failure.conflict }
        var answers = [String]()
        for (name, value) in [("West.pdf", "3 years"), ("East.txt", "7 years")] {
            let scoped = try await library.askVerified("According to \"\(name)\", " + question)
            guard let hit = scoped.results.first?.chunk, let citation = scoped.answer.factualCitations.first,
                  hit.id == citation.sourceChunkID, scoped.answer.summary.contains(value),
                  hit.body.contains(value) else { throw Failure.provenance }
            answers += [hit.documentID.uuidString, hit.id.uuidString, citation.citation, citation.body]
        }
        if phase == "seed" {
            try JSONEncoder().encode(answers).write(to: proof)
            print("saved TXT and PDF, conflicting facts withheld, second writer excluded")
            return
        }
        guard try JSONDecoder().decode([String].self, from: Data(contentsOf: proof)) == answers,
              await library.documents.count == 3, let orphan = await library.documents.first(where: { !$0.hasSearchableText })
        else { throw Failure.recovery }
        try await library.removeDocument(id: orphan.id)
        print("stable document and chunk IDs, citations, conflict refusal, interrupted copy isolated")
        let moved = root.appendingPathComponent("moved")
        try fm.moveItem(at: catalog, to: moved)
        let before = try fm.contentsOfDirectory(atPath: originals.path).sorted()
        do { _ = try await library.importText(title: "Failed", text: text); throw Failure.save }
        catch is Failure { throw Failure.save } catch {}
        guard await library.documents.count == 2, try fm.contentsOfDirectory(atPath: originals.path).sorted() == before
        else { throw Failure.save }
        // SQLite may have created a replacement directory. Keep it for inspection.
        if fm.fileExists(atPath: catalog.path) { try fm.moveItem(at: catalog, to: root.appendingPathComponent("unused")) }
        try fm.moveItem(at: moved, to: catalog)
        let documents = await library.documents
        let path = originals.appendingPathComponent(documents[0].storedFilename)
        try fm.moveItem(at: path, to: moved)
        try Data("replacement".utf8).write(to: path)
        do { try await library.removeDocument(id: documents[0].id); throw Failure.rollback }
        catch AgentDocPersistenceError.originalMismatch {}
        guard await library.documents.count == 2, try Data(contentsOf: path) == Data("replacement".utf8)
        else { throw Failure.rollback }
        let name = documents[0].isPlainText ? "East.txt" : "West.pdf"
        do { _ = try await library.askVerified("According to \"\(name)\", " + question); throw Failure.provenance }
        catch AgentDocPersistenceError.originalMismatch {}
        try fm.moveItem(at: path, to: root.appendingPathComponent("replacement"))
        try fm.moveItem(at: moved, to: path)
        for document in documents { try await library.removeDocument(id: document.id) }
        print("failed save rolled back, changed file protected, deletion retried")
    }
}
