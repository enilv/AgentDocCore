// Run seed, restore and final in separate processes sharing one fresh synthetic home.
@testable import AgentDocCore
import SQLite3
import Foundation
import Synchronization

private actor RewriteGate: IntelligenceBackend {
    nonisolated let providerLabel = "Synthetic gate"
    private var waiting: CheckedContinuation<Void, Never>?
    func entered() async throws {
        let deadline = ContinuousClock.now + .seconds(10)
        while waiting == nil {
            guard ContinuousClock.now < deadline else { throw VersionRace.Failure.timeout }
            try await Task.sleep(for: .milliseconds(1))
        }
    }
    func resume() { waiting?.resume(); waiting = nil }

    func rewrite(query: String, expressionCandidates: [ExpressionCandidate],
                 documentIDs: Set<UUID>?) async -> QueryRewritePreview {
        await withCheckedContinuation { waiting = $0 }
        return await RuleBasedIntelligenceBackend().rewrite(query: query,
            expressionCandidates: expressionCandidates, documentIDs: documentIDs)
    }

    func answer(query: String, rewrite: QueryRewritePreview, results: [DocumentSearchResult],
                documentCount: Int, sourceChunks: [DocumentChunk]) async -> GroundedAnswer {
        await RuleBasedIntelligenceBackend().answer(query: query, rewrite: rewrite, results: results,
            documentCount: documentCount, sourceChunks: sourceChunks)
    }
}

@main struct VersionRace {
    enum Failure: Error { case home, stale, provenance, phase, timeout }
    @MainActor static func main() async throws {
        let fm = FileManager.default
        let home = fm.temporaryDirectory.resolvingSymlinksInPath()
        guard home.lastPathComponent.hasPrefix("persistent-home."),
              let support = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first,
              support.resolvingSymlinksInPath().path.hasPrefix(home.path + "/") else { throw Failure.home }

        let question = "According to \"Bulletin.txt\", what is the Quartz R2 standard warranty period?"
        let old = "Quartz R2 standard warranty is 7 years from purchase."
        let new = "Quartz R2 standard warranty is 3 years from purchase."
        let broad = "What is the Quartz R2 standard warranty period?"
        let marker = home.appendingPathComponent("old-id")
        let phase = CommandLine.arguments.last
        if phase == "crossRead" || phase == "crossIntent" {
            let conflict = phase == "crossIntent"
            let seen = Mutex<[URL]?>(nil)
            let resume = DispatchSemaphore(value: 0)
            let store = try PersistentDocumentStore(originalReadObserver: { url in
                let pause = seen.withLock { urls in
                    guard (urls?.count ?? 2) < 2 else { return false }
                    urls?.append(url)
                    return urls?.count == 2
                }
                if pause, resume.wait(timeout: .now() + 10) != .success { throw Failure.timeout }
            })
            let library = AgentDocLibrary(indexURL: store.indexURL, backend: RuleBasedIntelligenceBackend(),
                deleteStoredFile: DocumentImportService.deleteStoredFile, persistentStore: store)
            let a = try await library.importText(title: "A", text: old)
            let b = try await library.importText(title: "B", text: old.replacingOccurrences(of: "Quartz R2", with: "Maple S8"))
            let query = "Does the standard warranty cover shipping?"
            let initial = try await library.askVerified(query)
            guard initial.relatedCandidates.count == 2 else { throw Failure.provenance }
            seen.withLock { $0 = [] }
            let pending = Task { try await library.askVerified(query) }
            defer { resume.signal() }
            let deadline = ContinuousClock.now + .seconds(5)
            while seen.withLock({ $0?.count }) != 2 {
                guard ContinuousClock.now < deadline else { throw Failure.timeout }
                try await Task.sleep(for: .milliseconds(1))
            }
            guard let first = seen.withLock({ $0?.first }) else { throw Failure.phase }
            let missing = first.lastPathComponent == a.storedFilename ? a : b
            let held = home.appendingPathComponent("checked-earlier.txt")
            let marker = try PersistentDocumentStore.directory(in: support)
                .appendingPathComponent(missing.storedFilename + ".pending")
            if conflict {
                let changed = Data([2]) + Data(repeating: 0, count: 32) + Data(missing.storedFilename.utf8)
                try changed.write(to: marker, options: .withoutOverwriting)
            } else {
                try fm.moveItem(at: first, to: held)
            }
            let fresh = try await library.askVerified(query)
            resume.signal()
            let earlier = try await pending.value
            for result in [fresh, earlier] {
                print("hits", result.results.count, "stale", result.results.contains { $0.chunk.documentID == missing.id })
                guard result.relatedCandidates.count == 1, result.results.first?.chunk.documentID != missing.id,
                      result.searchWarnings == [.originalUnverified], result.answer.factualCitations.isEmpty else { exit(1) }
            }
            let fact = missing.id == a.id ? broad : broad.replacingOccurrences(of: "Quartz R2", with: "Maple S8")
            guard let original = initial.relatedCandidates.first(where: { $0.result.chunk.documentID == missing.id }),
                  try await library.inspectRelatedCandidate(original) == nil else { throw Failure.stale }
            do { _ = try await library.askVerified(fact); throw Failure.stale }
            catch DocumentImportError.inaccessibleFile where !conflict {}
            catch AgentDocPersistenceError.damagedRecord where conflict {}
            if conflict {
                try fm.moveItem(at: marker, to: home.appendingPathComponent("conflicting-intent"))
            } else {
                try fm.moveItem(at: held, to: first)
            }
            let restored = try await library.askVerified(fact)
            guard restored.answer.factualCitations.first?.sourceChunkID == original.result.chunk.id,
                  restored.answer.factualCitations.first?.body == original.result.chunk.body else { throw Failure.provenance }
            let retry = try await library.askVerified(query)
            guard retry.searchWarnings.isEmpty, retry.relatedCandidates.map(\.result.chunk.id) == initial.relatedCandidates.map(\.result.chunk.id)
            else { throw Failure.provenance }
            print("restored both passage IDs and factual citation")
            return
        }
        if phase == "deletionIntent" || phase == "deletionRecovered" || phase == "inspectionIntent" {
            let peerQuestion = "According to \"Guide.txt\", what is the Maple S8 standard warranty period?"
            let peerText = new.replacingOccurrences(of: "Quartz R2", with: "Maple S8")
            let navigation = "Does the Quartz R2 warranty cover shipping?"
            if phase == "deletionRecovered" {
                let ids = try JSONDecoder().decode([UUID].self, from: Data(contentsOf: marker))
                let library = try await AgentDocLibrary.openPersistent()
                let answer = try await library.askVerified(question)
                let peer = try await library.askVerified(peerQuestion)
                guard answer.answer.factualCitations.first?.sourceChunkID == ids[1],
                      peer.answer.factualCitations.first?.sourceChunkID == ids[2],
                      let candidate = try await library.askVerified(navigation).relatedCandidates.first(where: { $0.result.chunk.id == ids[1] }),
                      let source = try await library.inspectRelatedCandidate(candidate),
                      source.documentID == ids[0], source.passage == old, source.location == .textLines(1...1)
                else { throw Failure.provenance }
                print("both citation IDs and original line recovered")
                return
            }
            let root = try PersistentDocumentStore.directory(in: support)
            let armed = Mutex(false)
            let store = try PersistentDocumentStore(originalReadObserver: { url in
                guard armed.withLock({ flag in defer { flag = false }; return flag }) else { return }
                let name = url.lastPathComponent
                let conflict = Data([2]) + Data(repeating: 0, count: 32) + Data(name.utf8)
                try conflict.write(to: root.appendingPathComponent(name + ".pending"), options: .withoutOverwriting)
            })
            let library = AgentDocLibrary(indexURL: store.indexURL, backend: RuleBasedIntelligenceBackend(),
                deleteStoredFile: DocumentImportService.deleteStoredFile, persistentStore: store)
            let doc = try await library.importText(title: "Bulletin", text: old)
            let pending = root.appendingPathComponent(doc.storedFilename + ".pending")
            if phase == "inspectionIntent" {
                let navigation = try await library.askVerified("Does the Quartz R2 warranty cover shipping?")
                guard let candidate = navigation.relatedCandidates.first else { throw Failure.provenance }
                armed.withLock { $0 = true }
                let preview = try await library.inspectRelatedCandidate(candidate)
                print("passage exposed during conflict", preview != nil)
                guard preview == nil, fm.fileExists(atPath: pending.path),
                      try await library.inspectRelatedCandidate(candidate) == nil else { exit(1) }
                try fm.moveItem(at: pending, to: home.appendingPathComponent("retained-intent"))
                armed.withLock { $0 = true }
                do {
                    _ = try await library.askVerified(question)
                    throw Failure.stale
                } catch AgentDocPersistenceError.damagedRecord {}
                try fm.moveItem(at: pending, to: home.appendingPathComponent("retained-citation-intent"))
                guard let restored = try await library.inspectRelatedCandidate(candidate),
                      restored.documentID == doc.id, restored.passage == old, restored.location == .textLines(1...1),
                      try await library.askVerified(question).answer.factualCitations.first?.sourceChunkID == candidate.result.chunk.id
                else { throw Failure.provenance }
                print("restored exact source, line range and citation")
                return
            }
            _ = try await library.importText(title: "Guide", text: peerText)
            let path = try DocumentImportService.storedDocumentURL(named: doc.storedFilename)
            try fm.copyItem(at: path, to: home.appendingPathComponent("fixture.txt"))
            guard let first = try await library.askVerified(question).answer.factualCitations.first?.sourceChunkID,
                  let peer = try await library.askVerified(peerQuestion).answer.factualCitations.first?.sourceChunkID,
                  let candidate = try await library.askVerified(navigation).relatedCandidates.first(where: { $0.result.chunk.id == first })
            else { throw Failure.provenance }
            try JSONEncoder().encode([doc.id, first, peer]).write(to: marker, options: .withoutOverwriting)
            armed.withLock { $0 = true }
            var rejected = false
            do { try await library.removeDocument(id: doc.id) }
            catch AgentDocPersistenceError.damagedRecord { rejected = true }
            print("rejected", rejected, "original", fm.fileExists(atPath: path.path), "intent", fm.fileExists(atPath: pending.path))
            let remaining = try await library.askVerified("Does the Maple S8 warranty cover shipping?")
            guard rejected, try Data(contentsOf: path) == Data(old.utf8),
                  try await library.inspectRelatedCandidate(candidate) == nil,
                  let other = remaining.relatedCandidates.first(where: { $0.result.chunk.id == peer }),
                  try await library.inspectRelatedCandidate(other)?.passage == peerText,
                  try await library.askVerified(peerQuestion).answer.factualCitations.first?.sourceChunkID == peer
            else { exit(1) }
            try fm.moveItem(at: pending, to: home.appendingPathComponent("retained-conflict"))
            return
        }
        if phase == "midRead" {
            let armed = Mutex(false)
            let held = home.appendingPathComponent("checked-original")
            let store = try PersistentDocumentStore(originalReadObserver: { url in
                guard armed.withLock({ flag in defer { flag = false }; return flag }) else { return }
                try FileManager.default.moveItem(at: url, to: held)
                try Data(new.utf8).write(to: url, options: .withoutOverwriting)
            })
            let library = AgentDocLibrary(indexURL: store.indexURL, backend: RuleBasedIntelligenceBackend(),
                deleteStoredFile: DocumentImportService.deleteStoredFile, persistentStore: store)
            let doc = try await library.importText(title: "Bulletin", text: old)
            let path = try DocumentImportService.storedDocumentURL(named: doc.storedFilename)
            let first = try await library.askVerified(question)
            guard first.answer.factualCitations.first?.body == old else { throw Failure.provenance }
            let navigation = try await library.askVerified("Does the Quartz R2 warranty cover shipping?")
            guard let candidate = navigation.relatedCandidates.first else { throw Failure.provenance }
            var db: OpaquePointer?
            defer { sqlite3_close(db) }
            guard sqlite3_open_v2(store.indexURL.path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else {
                throw Failure.home
            }
            func version() throws -> Int64 {
                var statement: OpaquePointer?
                defer { sqlite3_finalize(statement) }
                guard sqlite3_prepare_v2(db, "PRAGMA data_version", -1, &statement, nil) == SQLITE_OK,
                      sqlite3_step(statement) == SQLITE_ROW else { throw Failure.home }
                return sqlite3_column_int64(statement, 0)
            }
            let initialVersion = try version()
            armed.withLock { $0 = true }
            do {
                let stale = try await library.askVerified(question)
                print("mid-read replacement returned old citation", stale.answer.factualCitations.first?.body == old,
                      "path has new edition", try Data(contentsOf: path) == Data(new.utf8))
                exit(1)
            } catch AgentDocPersistenceError.originalMismatch {}
            guard try Data(contentsOf: path) == Data(new.utf8) else { throw Failure.stale }
            try fm.moveItem(at: path, to: home.appendingPathComponent("replacement"))
            try fm.moveItem(at: held, to: path)
            armed.withLock { $0 = true }
            guard try await library.inspectRelatedCandidate(candidate) == nil,
                  try Data(contentsOf: path) == Data(new.utf8) else { throw Failure.stale }
            try fm.moveItem(at: path, to: home.appendingPathComponent("preview-replacement"))
            try fm.moveItem(at: held, to: path)
            guard try await library.inspectRelatedCandidate(candidate)?.documentID == doc.id else { throw Failure.provenance }
            let retry = try await library.askVerified(question)
            guard retry.answer.factualCitations.first?.body == old,
                  retry.results.map(\.chunk.id) == first.results.map(\.chunk.id),
                  try version() == initialVersion,
                  retry.results.first?.sourceLabel == "SQLite FTS" else { throw Failure.provenance }
            print("mid-read citation and preview rejected, original rank restored, SQLite data_version unchanged")
            return
        }
        let library = try await AgentDocLibrary.openPersistent()
        if phase == "emptyRace" {
            guard await library.documents.isEmpty else { throw Failure.home }
            let gate = RewriteGate()
            let pending = Task { try await library.ask(broad, using: gate) }
            try await gate.entered()
            do {
                _ = try await AgentDocLibrary.openPersistent()
                throw Failure.stale
            } catch AgentDocPersistenceError.alreadyOpen {}
            let parallel = try await library.askVerified(broad)
            pending.cancel()
            await gate.resume()
            do { _ = try await pending.value; throw Failure.stale }
            catch is CancellationError {}
            guard parallel.results.isEmpty, parallel.answer.factualCitations.isEmpty,
                  await library.documents.isEmpty else { throw Failure.provenance }
            print("empty persistent query cancelled, second writer refused, parallel query isolated")
            return
        }
        if phase == "edition" || phase == "retired" {
            let prefixes = ["Using Field Guide 2024.txt, ", "According to \"Field Guide 2024.txt\" ",
                            "Field Guide 2024.txt에서 "]
            if phase == "edition" {
                let retired = try await library.importText(title: "Field Guide 2024", text: old)
                _ = try await library.importText(title: "Field Guide 2025", text: new)
                for prefix in prefixes {
                    let result = try await library.askVerified(prefix + broad)
                    guard result.results.map(\.chunk.documentID) == [retired.id],
                          result.answer.factualCitations.first?.body == old else { throw Failure.provenance }
                }
                try await library.removeDocument(id: retired.id)
                return
            }
            var failures = 0
            for prefix in prefixes {
                let query = prefix + broad
                let verified = try await library.askVerified(query)
                let legacy = try await library.ask(query)
                let shadow = try await library.evaluateRetrievalShadow(query)
                print(prefix, "hits", verified.results.count, legacy.results.count, shadow.lexical.count,
                      "citations", verified.answer.factualCitations.count, legacy.answer.factualCitations.count)
                if !verified.results.isEmpty || !legacy.results.isEmpty || !shadow.lexical.isEmpty ||
                    !verified.answer.snippets.isEmpty || !legacy.answer.snippets.isEmpty { failures += 1 }
            }
            let current = try await library.askVerified("Using Field Guide 2025.txt " + broad)
            guard failures == 0, current.answer.factualCitations.first?.body == new else { throw Failure.provenance }
            return
        }
        if phase == "batch" || phase == "recheck" {
            try await batch(library, home: home, reopening: phase == "recheck")
            return
        }
        if phase == "seed" {
            let docs = await library.documents
            guard docs.isEmpty else { throw Failure.home }
            let first = try await library.importText(title: "Bulletin", text: old)
            try first.id.uuidString.write(to: marker, atomically: false, encoding: .utf8)
            // Change only the on-disk bytes while the question owns an older
            // in-memory snapshot. No catalog mutation notification is involved.
            let query = "Does the Quartz R2 warranty cover shipping?"
            let original = try DocumentImportService.storedDocumentURL(named: first.storedFilename)
            let held = home.appendingPathComponent("held-original")
            let sourceGate = RewriteGate()
            let suspended = Task { try await library.ask(query, using: sourceGate) }
            try await sourceGate.entered()
            try fm.moveItem(at: original, to: held)
            try Data(new.utf8).write(to: original, options: .withoutOverwriting)
            await sourceGate.resume()
            let changed = try await suspended.value
            try fm.moveItem(at: original, to: home.appendingPathComponent("held-replacement"))
            try fm.moveItem(at: held, to: original)
            let recovered = try await library.askVerified(query)
            print("in-flight replacement hits", changed.results.count, "after restore", recovered.results.count)
            guard changed.results.isEmpty, changed.answer.snippets.isEmpty,
                  changed.answer.evidenceDisposition == .noVerifiedAnswer,
                  recovered.results.map(\.chunk.documentID) == [first.id] else { exit(1) }
            let failedGate = RewriteGate()
            let unchanged = Task { try await library.ask(question, using: failedGate) }
            try await failedGate.entered()
            let dbPath = try PersistentDocumentStore.directory(in: support).appendingPathComponent("search.sqlite")
            var db: OpaquePointer?
            defer { sqlite3_close(db) }
            let trigger = """
            CREATE TRIGGER reject_version BEFORE INSERT ON indexed_source_receipts
            BEGIN SELECT RAISE(ABORT, 'synthetic version failure'); END
            """
            guard sqlite3_open_v2(dbPath.path, &db, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK,
                  sqlite3_exec(db, trigger, nil, nil, nil) == SQLITE_OK else { throw Failure.home }
            do {
                _ = try await library.importText(title: "Bulletin", text: new)
                throw Failure.stale
            } catch let error as NSError where error.localizedDescription.contains("synthetic version failure") {}
            guard sqlite3_exec(db, "DROP TRIGGER reject_version", nil, nil, nil) == SQLITE_OK else { throw Failure.home }
            await failedGate.resume()
            let retained: Bool
            do {
                let result = try await unchanged.value
                retained = result.results.map(\.chunk.documentID) == [first.id]
            } catch is CancellationError { retained = false }
            print("unchanged query survived rolled-back import", retained)
            let broadGate = RewriteGate()
            let unscoped = Task { try await library.ask(broad, using: broadGate) }
            try await broadGate.entered()
            let gate = RewriteGate()
            let pending = Task { try await library.ask(question, using: gate) }
            try await gate.entered()
            _ = try await library.importText(title: "Bulletin", text: new)
            await gate.resume()
            await broadGate.resume()
            let conflict = try await library.askVerified(broad)
            print("fresh conflicting documents", conflict.results.count, "citations", conflict.answer.factualCitations.count)
            do {
                _ = try await unscoped.value
                throw Failure.stale
            } catch is CancellationError { print("unscoped stale query cancelled") }
            guard retained, conflict.results.count == 2, conflict.answer.factualCitations.isEmpty else { throw Failure.provenance }
            let fresh = try await library.askVerified(question)
            guard fresh.results.isEmpty, fresh.answer.factualCitations.isEmpty else { throw Failure.provenance }
            do {
                _ = try await pending.value
                throw Failure.stale
            } catch is CancellationError { print("duplicate import cancelled stale scope") }
        } else if phase == "restore" {
            let id = try String(contentsOf: marker, encoding: .utf8)
            let conflict = try await library.askVerified(broad)
            guard Set(conflict.results.map(\.chunk.body)) == [old, new],
                  conflict.answer.factualCitations.isEmpty else { throw Failure.provenance }
            let restored = try await library.askVerified(question)
            guard restored.results.isEmpty, restored.answer.factualCitations.isEmpty,
                  let original = UUID(uuidString: id) else { throw Failure.provenance }
            let gate = RewriteGate()
            let pending = Task { try await library.ask("What is the Quartz R2 standard warranty period?", using: gate) }
            try await gate.entered()
            try await library.removeDocument(id: original)
            await gate.resume()
            do {
                _ = try await pending.value
                throw Failure.stale
            } catch is CancellationError { print("removal cancelled stale query") }
        } else if phase != "final" { throw Failure.phase }
        if phase != "seed" {
            let gate = RewriteGate()
            let pending = Task { try await library.ask(question, using: gate) }
            try await gate.entered()
            pending.cancel()
            let answer = try await library.askVerified(question)
            await gate.resume()
            do {
                _ = try await pending.value
                throw Failure.stale
            } catch is CancellationError { print("explicit cancellation isolated") }
            guard answer.answer.summary == new, answer.answer.factualCitations.first?.body == new,
                  answer.results.first?.chunk.id == answer.answer.factualCitations.first?.sourceChunkID
            else { throw Failure.provenance }
            print("remaining edition and citation verified")
        }
    }

    @MainActor static func batch(_ library: AgentDocLibrary, home: URL, reopening: Bool) async throws {
        let query = "Does the Quartz R2 warranty cover shipping?"
        let text = "Quartz R2 standard warranty is 7 years from purchase."
        let proof = home.appendingPathComponent("rank.json")
        if !reopening {
            for n in 0..<128 {
                _ = try await library.importText(title: "Ledger \(n)",
                    text: n < 16 ? text : "Cedar pump capacity is 48 liters.")
            }
        }
        let docs = await library.documents
        let baseline = try await library.askVerified(query)
        let initial = baseline.results.map(\.chunk.id)
        guard docs.count == 128, initial.count == 5 else { throw Failure.provenance }
        if reopening {
            guard try JSONDecoder().decode([UUID].self, from: Data(contentsOf: proof)) == initial
            else { throw Failure.provenance }
            print("128 documents reopened, original top five restored")
            return
        }
        try JSONEncoder().encode(initial).write(to: proof, options: .withoutOverwriting)
        let rank = try await library.evaluateRetrievalShadow(query).lexical
        guard rank.prefix(5).map(\.chunkID) == initial, rank.count >= 10 else { throw Failure.provenance }
        let gate = RewriteGate()
        let suspended = Task { try await library.ask(query, using: gate) }
        try await gate.entered()
        var moved = [(URL, URL)]()
        let fm = FileManager.default
        func replace(_ hit: DocumentSearchResult) throws {
            guard let doc = docs.first(where: { $0.id == hit.chunk.documentID }) else { throw Failure.provenance }
            let path = try DocumentImportService.storedDocumentURL(named: doc.storedFilename)
            let held = home.appendingPathComponent(doc.storedFilename)
            try fm.moveItem(at: path, to: held)
            try Data("Replacement".utf8).write(to: path, options: .withoutOverwriting)
            moved.append((held, path))
        }
        for hit in baseline.results.prefix(2) { try replace(hit) }
        let partial = try await library.askVerified(query)
        guard partial.relatedCandidates.map(\.result.chunk.id) == rank.dropFirst(2).prefix(5).map(\.chunkID),
              partial.answer.snippets.isEmpty else { throw Failure.provenance }
        for hit in baseline.results.dropFirst(2) { try replace(hit) }
        await gate.resume()
        let legacy = try await suspended.value
        let verified = try await library.askVerified(query)
        print("ranked", rank.count, "after five replacements", legacy.results.count, verified.results.count)
        for result in [legacy, verified] {
            guard result.relatedCandidates.map(\.result.chunk.id) == rank.dropFirst(5).prefix(5).map(\.chunkID),
                  result.answer.snippets.isEmpty, result.answer.evidenceDisposition == .relatedOnly else { throw Failure.provenance }
            for candidate in result.relatedCandidates {
                let source = try await library.inspectRelatedCandidate(candidate)
                guard source?.documentID == candidate.result.chunk.documentID, source?.passage == text
                else { throw Failure.provenance }
            }
        }
        guard let sixth = verified.results.first else { throw Failure.provenance }
        try replace(sixth)
        let limited = try await library.askVerified(query)
        guard limited.relatedCandidates.map(\.result.chunk.id) == rank.dropFirst(6).prefix(4).map(\.chunkID),
              limited.answer.snippets.isEmpty,
              try await library.inspectRelatedCandidate(verified.relatedCandidates[0]) == nil
        else { throw Failure.provenance }
        print("partial replacement preserved order, changed reserve omitted and stale preview rejected")
        for (held, path) in moved {
            try fm.moveItem(at: path, to: held.appendingPathExtension("replacement"))
            try fm.moveItem(at: held, to: path)
        }
    }
}
