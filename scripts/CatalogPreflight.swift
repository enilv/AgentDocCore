// Each phase runs in a new process in the same isolated synthetic home.
@testable import AgentDocCore
import Foundation
import SQLite3
import Synchronization

@main struct CatalogPreflight {
    enum Failure: Error { case home, phase, unexpectedOpen, provenance }

    @MainActor static func main() async throws {
        let fm = FileManager.default
        let home = fm.temporaryDirectory.resolvingSymlinksInPath()
        guard home.lastPathComponent.hasPrefix("persistent-home."),
              let support = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first,
              support.resolvingSymlinksInPath().path.hasPrefix(home.path + "/") else { throw Failure.home }
        let root = try PersistentDocumentStore.directory(in: support)
        let originals = support.appendingPathComponent("ImportedDocuments")
        let index = root.appendingPathComponent("search.sqlite")
        let proof = home.appendingPathComponent("ids.json")
        let marker = root.appendingPathComponent("adc-v1-00000000-0000-0000-0000-000000000001.txt.pending")
        let question = "What is the Quartz R2 standard warranty period?"
        let sentence = "Quartz R2 standard warranty is 7 years from purchase."
        let phase = CommandLine.arguments.last
        if phase == "deleteSeed" {
            let library = try await AgentDocLibrary.openPersistent()
            for _ in 0..<2 { _ = try await library.importText(title: "Warranty", text: sentence) }
            let hits = try await library.askVerified(question).results
            let ids = Dictionary(uniqueKeysWithValues: hits.map { ($0.chunk.documentID, $0.chunk.id) })
            guard ids.count == 2 else { throw Failure.provenance }
            try JSONEncoder().encode(ids).write(to: proof, options: .withoutOverwriting)
            return
        }
        if phase == "recordSwap" {
            let reads = Mutex<[URL]>([])
            let store = try PersistentDocumentStore(originalReadObserver: { url in
                try reads.withLock { seen in
                    seen.append(url)
                    guard seen.count == 4 else { return }
                    // A partial backup replaces just the previously checked
                    // receipt with its peer's valid receipt. Both texts match.
                    func receipt(_ source: URL) -> URL {
                        let id = source.deletingPathExtension().lastPathComponent.dropFirst(7)
                        return root.appendingPathComponent(String(id) + ".record")
                    }
                    let first = receipt(seen[2])
                    let files = FileManager.default
                    try files.moveItem(at: first, to: home.appendingPathComponent(first.lastPathComponent))
                    try files.copyItem(at: receipt(url), to: first)
                }
            })
            let cache = SQLiteDocumentSearchIndex(persistentStore: store)
            try cache.rebuild(with: [])
            let library = InMemoryDocumentLibrary(searchIndex: cache)
            var rejected = false
            do { _ = try await store.restore(into: library) }
            catch AgentDocPersistenceError.damagedRecord { rejected = true }
            let docs = await library.documents
            let count = cache.status().indexedChunkCount
            print("recordSwap rejected", rejected, "published", docs.count, "rows", count)
            guard rejected, docs.isEmpty, count == 0 else { exit(1) }
            return
        }
        if phase == "recordRepair" {
            do {
                _ = try await AgentDocLibrary.openPersistent()
                throw Failure.unexpectedOpen
            } catch AgentDocPersistenceError.damagedRecord {}
            let saved = try fm.contentsOfDirectory(at: home, includingPropertiesForKeys: nil)
                .filter { $0.pathExtension == "record" }
            guard saved.count == 1 else { throw Failure.phase }
            let target = root.appendingPathComponent(saved[0].lastPathComponent)
            try fm.moveItem(at: target, to: home.appendingPathComponent("mixed.receipt"))
            try fm.moveItem(at: saved[0], to: target)
            return
        }
        if let phase, ["overlapDelete", "cancelDelete", "cancelReplace", "overlapReplace"].contains(phase) {
            let cancel = phase.hasPrefix("cancel")
            let replace = phase.hasSuffix("Replace")
            // Both originals are still present at the interrupted-delete boundary.
            for file in try fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
                where !replace && file.pathExtension == "record" {
                try fm.moveItem(at: file, to: file.deletingPathExtension().appendingPathExtension("deleting"))
            }
            let reads = Mutex<[URL]>([])
            let store = try PersistentDocumentStore(originalReadObserver: { url in
                try reads.withLock { seen in
                    seen.append(url)
                    // Two extraction reads, then two pre-commit checks.
                    // Change the earlier source while checking its peer.
                    if seen.count == 4 {
                        guard seen[2] != url else { throw Failure.phase }
                        try FileManager.default.moveItem(at: seen[2], to: home.appendingPathComponent("held.txt"))
                        if replace {
                            let changed = Data(sentence.replacingOccurrences(of: "7", with: "3").utf8)
                            try changed.write(to: seen[2], options: .withoutOverwriting)
                            // A second connection must still see the pre-transaction index.
                            var db: OpaquePointer?, row: OpaquePointer?
                            defer { sqlite3_finalize(row); sqlite3_close(db) }
                            guard sqlite3_open_v2(index.path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK,
                                  sqlite3_prepare_v2(db, "SELECT count(*) FROM document_chunks_fts", -1, &row, nil) == SQLITE_OK,
                                  sqlite3_step(row) == SQLITE_ROW, sqlite3_column_int(row, 0) == 0 else { throw Failure.phase }
                        }
                        if cancel { withUnsafeCurrentTask { $0?.cancel() } }
                    }
                }
            })
            let cache = SQLiteDocumentSearchIndex(persistentStore: store)
            try cache.rebuild(with: [])
            let library = InMemoryDocumentLibrary(searchIndex: cache)
            var rejected = false
            do { _ = try await store.restore(into: library) }
            catch is CancellationError where cancel { rejected = true }
            catch AgentDocPersistenceError.originalMismatch where !cancel { rejected = true }
            let count = cache.status().indexedChunkCount
            let docs = await library.documents
            print(phase, "rejected", rejected, "published", docs.count, "rows", count)
            guard rejected, docs.isEmpty, count == 0, fm.fileExists(atPath: home.appendingPathComponent("held.txt").path)
            else { exit(1) }
            if replace {
                let path = reads.withLock { $0[2] }
                try fm.moveItem(at: path, to: home.appendingPathComponent("changed.txt"))
                try fm.moveItem(at: home.appendingPathComponent("held.txt"), to: path)
            }
            return
        }
        if phase == "replaceRetry" {
            let ids = try JSONDecoder().decode([UUID: UUID].self, from: Data(contentsOf: proof))
            let library = try await AgentDocLibrary.openPersistent()
            let result = try await library.askVerified(question)
            guard result.results.count == 2, result.searchWarnings.isEmpty,
                  Set(result.results.map { $0.chunk.documentID }) == Set(ids.keys),
                  !result.answer.factualCitations.isEmpty,
                  result.answer.factualCitations.allSatisfy({ citation in
                      guard let id = citation.sourceChunkID else { return false }
                      return citation.body == sentence && ids.values.contains(id)
                  }),
                  result.results.allSatisfy({ ids[$0.chunk.documentID] == $0.chunk.id &&
                      $0.chunk.body == sentence && $0.sourceLabel == "SQLite FTS" }) else { throw Failure.provenance }
            print("restored both unchanged passages and IDs")
            return
        }
        if phase == "deleteRetry" {
            let ids = try JSONDecoder().decode([UUID: UUID].self, from: Data(contentsOf: proof))
            let library = try await AgentDocLibrary.openPersistent()
            let docs = await library.documents
            let answer = try await library.askVerified(question)
            guard docs.count == 1, let doc = docs.first, let chunk = ids[doc.id],
                  fm.fileExists(atPath: originals.appendingPathComponent(doc.storedFilename).path),
                  answer.results.map(\.chunk.id) == [chunk],
                  answer.results.first?.sourceLabel == "SQLite FTS",
                  answer.answer.factualCitations.map(\.sourceChunkID) == [chunk] else { throw Failure.provenance }
            print("only surviving same-title document and original citation restored")
            return
        }
        if phase == "raceSeed" {
            let library = try await AgentDocLibrary.openPersistent()
            let anchor = try await library.importText(title: "Warranty", text: sentence)
            let rows = (1...2400).map { "Survey record \($0) covers district rainfall." }.joined(separator: "\n\n\n")
            _ = try await library.importText(title: "Survey", text: rows)
            try JSONEncoder().encode(anchor.id).write(to: proof, options: .withoutOverwriting)
            return
        }
        if phase == "race" || phase == "raceMarker" || phase == "raceRecover" {
            let id = try JSONDecoder().decode(UUID.self, from: Data(contentsOf: proof))
            let cache = SQLiteDocumentSearchIndex(databaseURL: index)
            if phase == "raceRecover" {
                let library = try await AgentDocLibrary.openPersistent()
                let answer = try await library.askVerified("Using Warranty.txt, " + question)
                guard answer.answer.factualCitations.first?.body == sentence,
                      answer.results.first?.chunk.documentID == id, cache.status().indexedChunkCount == 2401
                else { throw Failure.provenance }
                print("reopened with 2401 rows and verified anchor")
                return
            }
            // Simulate an incomplete cache. A failed rebuild must preserve
            // this generation, not reinsert a source that changed mid-open.
            try cache.removeDocument(id: id)
            let wal = index.path + "-wal"
            guard cache.status().indexedChunkCount == 2400 else { throw Failure.home }
            // Start without persistent WAL sidecars. The library switches
            // this synthetic database to WAL only after reading all records.
            var setup: OpaquePointer?
            guard sqlite3_open_v2(index.path, &setup, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK,
                  sqlite3_exec(setup, "PRAGMA journal_mode=DELETE", nil, nil, nil) == SQLITE_OK,
                  sqlite3_close(setup) == SQLITE_OK, !fm.fileExists(atPath: wal) else { throw Failure.home }
            let path = originals.appendingPathComponent(PersistentDocumentStore.filename(id, text: true))
            let held = home.appendingPathComponent("prior.txt")
            let watcher = Task.detached {
                let deadline = ContinuousClock.now.advanced(by: .seconds(10))
                let files = FileManager.default
                while !files.fileExists(atPath: wal) {
                    guard ContinuousClock.now < deadline else { throw Failure.phase }
                    try await Task.sleep(for: .milliseconds(1))
                }
                if phase == "raceMarker" {
                    try Data(marker.deletingPathExtension().lastPathComponent.utf8).write(to: marker, options: .withoutOverwriting)
                    return
                }
                try files.moveItem(at: path, to: held)
                try Data("Revised coverage".utf8).write(to: path, options: .withoutOverwriting)
            }
            var accepted = false
            do {
                let library = try await AgentDocLibrary.openPersistent()
                accepted = await library.documents.contains { $0.id == id }
            } catch AgentDocPersistenceError.originalMismatch where phase == "race" {
            } catch AgentDocPersistenceError.damagedRecord where phase == "raceMarker" {}
            try await watcher.value
            let count = cache.status().indexedChunkCount
            print("changed during rebuild, published", accepted, "rows", count)
            if phase == "raceMarker" {
                try fm.moveItem(at: marker, to: home.appendingPathComponent("retained-marker"))
            } else {
                try fm.moveItem(at: path, to: home.appendingPathComponent("revision.txt"))
                try fm.moveItem(at: held, to: path)
            }
            guard !accepted, count == 2400 else { exit(1) }
            return
        }
        if phase == "seed" {
            guard !fm.fileExists(atPath: root.path) else { throw Failure.home }
            let library = try await AgentDocLibrary.openPersistent()
            let kept = try await library.importText(title: "Current", text: sentence)
            let answer = try await library.askVerified(question)
            guard let chunk = answer.answer.factualCitations.first?.sourceChunkID else { throw Failure.provenance }
            let old = try await library.importText(title: "Retired", text: "Quartz R2 standard warranty is 3 years from purchase.")
            try JSONEncoder().encode([kept.id, chunk, old.id]).write(to: proof, options: .withoutOverwriting)
            return
        }
        let ids = try JSONDecoder().decode([UUID].self, from: Data(contentsOf: proof))
        guard ids.count == 3 else { throw Failure.home }
        let retired = root.appendingPathComponent(ids[2].uuidString + ".deleting")
        let cache = SQLiteDocumentSearchIndex(databaseURL: index)
        let name = PersistentDocumentStore.filename(ids[phase == "tombstone" ? 2 : 0], text: true)
        let intent = root.appendingPathComponent(name + ".pending")
        if phase == "conflict" || phase == "tombstone" {
            if phase == "tombstone" {
                try fm.moveItem(at: marker, to: home.appendingPathComponent("quarantined"))
            }
            // A partial backup mixed the saved record with another copy's intent.
            try PersistentDocumentStore().beginCopy(name, contents: Data("Different revision".utf8))
            let markerBytes = try Data(contentsOf: intent)
            let indexBytes = try Data(contentsOf: index)
            do {
                _ = try await AgentDocLibrary.openPersistent()
                throw Failure.unexpectedOpen
            } catch AgentDocPersistenceError.damagedRecord {}
            guard try Data(contentsOf: intent) == markerBytes, try Data(contentsOf: index) == indexBytes,
                  cache.status().indexedChunkCount == 2 else { throw Failure.provenance }
            if phase == "tombstone" {
                guard fm.fileExists(atPath: retired.path) else { throw Failure.provenance }
                try fm.moveItem(at: intent, to: home.appendingPathComponent("held-delete-intent"))
            }
            print("conflicting intent rejected before rebuilding the index", phase ?? "")
            return
        }
        if phase == "matching" {
            try fm.moveItem(at: intent, to: home.appendingPathComponent("held-intent"))
            try PersistentDocumentStore().beginCopy(name, contents: Data(sentence.utf8))
            let legacyName = PersistentDocumentStore.filename(ids[2], text: true)
            let legacy = root.appendingPathComponent(legacyName + ".pending")
            try Data(legacyName.utf8).write(to: legacy, options: .withoutOverwriting)
            let opened = try await AgentDocLibrary.openPersistent()
            let result = try await opened.askVerified("According to \"Current.txt\", " + question)
            guard await opened.documents.count == 2, !fm.fileExists(atPath: intent.path),
                  !fm.fileExists(atPath: legacy.path),
                  result.answer.factualCitations.first?.sourceChunkID == ids[1],
                  result.answer.summary == sentence else { throw Failure.provenance }
            print("matching intent resolved with original citation")
            return
        }
        if phase == "damage" {
            // Interrupted cleanup, a stale index, and an unrelated truncated import intent.
            try fm.moveItem(at: root.appendingPathComponent(ids[2].uuidString + ".record"), to: retired)
            let name = PersistentDocumentStore.filename(ids[2], text: true)
            try fm.moveItem(at: originals.appendingPathComponent(name), to: home.appendingPathComponent(name))
            try Data("truncated".utf8).write(to: marker, options: .withoutOverwriting)
            guard cache.status().indexedChunkCount == 2 else { throw Failure.provenance }
            let entries = try fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
            let durable = entries.filter { !$0.lastPathComponent.hasSuffix("-shm") }
            let before = try durable.map { try Data(contentsOf: $0) }
            do {
                _ = try await AgentDocLibrary.openPersistent()
                throw Failure.unexpectedOpen
            } catch AgentDocPersistenceError.damagedRecord {}
            let changed = zip(durable, before).filter { (try? Data(contentsOf: $0.0)) != $0.1 }
            print("changed on rejection", changed.map { $0.0.pathExtension }, "rows", cache.status().indexedChunkCount)
            guard changed.isEmpty, cache.status().indexedChunkCount == 2 else { exit(1) }
            return
        }
        guard phase == "recover" || phase == "reopen" else { throw Failure.phase }
        let library = try await AgentDocLibrary.openPersistent()
        let answer = try await library.askVerified(question)
        guard await library.documents.count == 1, cache.status().indexedChunkCount == 1,
              answer.results.first?.chunk.documentID == ids[0],
              answer.answer.factualCitations.first?.sourceChunkID == ids[1],
              answer.answer.summary == sentence, !fm.fileExists(atPath: retired.path)
        else { throw Failure.provenance }
        print("single live row and original citation verified")
    }
}
