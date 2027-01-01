// Host-only regression using the debug SwiftPM module and a fresh index.
import Foundation
import CoreGraphics
@testable import AgentDocCore

@main struct RemovalIsolation {
    private struct PausedBackend: IntelligenceBackend {
        let providerLabel = "Paused"
        let started: AsyncStream<Void>.Continuation
        let resume: AsyncStream<Void>
        let rules = RuleBasedIntelligenceBackend()

        private func pause() async {
            started.yield()
            for await _ in resume { return }
        }

        func rewrite(query: String, expressionCandidates: [ExpressionCandidate],
                     documentIDs: Set<UUID>?) async -> QueryRewritePreview {
            return await rules.rewrite(query: query, expressionCandidates: expressionCandidates, documentIDs: documentIDs)
        }

        func answer(query: String, rewrite: QueryRewritePreview, results: [DocumentSearchResult],
                    documentCount: Int, sourceChunks: [DocumentChunk]) async -> GroundedAnswer {
            await pause()
            return await rules.answer(query: query, rewrite: rewrite, results: results,
                                      documentCount: documentCount, sourceChunks: sourceChunks)
        }
    }

    enum Failure: Error { case denied, invariant }
    @MainActor static func main() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        let index = root.appendingPathComponent("index.sqlite")
        let observer = SQLiteDocumentSearchIndex(databaseURL: index)
        let library = AgentDocLibrary(indexURL: index, backend: RuleBasedIntelligenceBackend(),
            deleteStoredFile: { name in
                guard FileManager.default.fileExists(atPath: root.appendingPathComponent("allow").path)
                else { throw Failure.denied }
                try FileManager.default.moveItem(at: root.appendingPathComponent(name),
                                                 to: root.appendingPathComponent("retired"))
            }, writeStoredText: { name, data in try data.write(to: root.appendingPathComponent(name)) },
            resolveRelatedOriginal: { root.appendingPathComponent($0) })
        let doc = try await library.importText(title: "Archive notice", text: "Archive notice\nThe Northgate dispatch counter has a green door.\nThe desk opens before the afternoon session.")
        let query = "What is the service fee of the Northgate dispatch counter?"
        let response = try await library.askVerified(query)
        guard let hit = response.relatedCandidates.first,
              try await library.inspectRelatedCandidate(hit)?.passage == hit.result.chunk.body else { throw Failure.invariant }
        let other = AgentDocLibrary(indexURL: index)
        let count = observer.status().indexedChunkCount
        guard count > 0, await other.documents.isEmpty,
              try await other.inspectRelatedCandidate(hit) == nil else { throw Failure.invariant }
        try await other.removeDocument(id: doc.id)
        let after = observer.status().indexedChunkCount
        print("index before and after foreign removal", count, after)
        let start = AsyncStream<Void>.makeStream()
        let resume = AsyncStream<Void>.makeStream()
        defer { start.continuation.finish(); resume.continuation.finish() }
        let paused = PausedBackend(started: start.continuation, resume: resume.stream)
        let pending = Task {
            defer { start.continuation.finish() }
            return try await library.ask(query, using: paused)
        }
        for await _ in start.stream { break }
        let requests = (0..<8).map { _ in Task { @MainActor in try await library.removeDocument(id: doc.id) } }
        var denied = 0
        for request in requests {
            do { try await request.value } catch Failure.denied { denied += 1 }
        }
        print("failed removals reported", denied, "of", requests.count)
        resume.continuation.yield()
        do {
            _ = try await pending.value
            throw Failure.invariant
        } catch is CancellationError { print("pre-removal answer cancelled on rollback") }
        let restored = try await library.askVerified(query)
        guard await library.documents.map(\.id) == [doc.id],
              observer.status().indexedChunkCount == count,
              restored.relatedCandidates.first?.result.chunk.id == hit.result.chunk.id,
              try await library.inspectRelatedCandidate(hit)?.passage == hit.result.chunk.body else { throw Failure.invariant }
        print("rollback restored identity, index, search and source")
        let source = root.appendingPathComponent(doc.storedFilename)
        let bytes = try Data(contentsOf: source)
        try Data("unrelated".utf8).write(to: source)
        guard try await library.inspectRelatedCandidate(hit) == nil else { throw Failure.invariant }
        try bytes.write(to: source)
        print("changed original rejected")
        try Data().write(to: root.appendingPathComponent("allow"))
        try await library.removeDocument(id: doc.id)
        guard await library.documents.isEmpty, observer.status().indexedChunkCount == 0,
              try await library.inspectRelatedCandidate(hit) == nil,
              try await library.askVerified(query).results.isEmpty else { throw Failure.invariant }
        print("retry retired source, search and index")
        if count != after || denied != requests.count { exit(1) }
        try await doubleFailure(root)
        try await importFailures(root)
        try await pdfFailure(root)
    }

    @MainActor static func doubleFailure(_ root: URL) async throws {
        let fm = FileManager.default
        let db = root.appendingPathComponent("rollback.sqlite")
        let backup = root.appendingPathComponent("unavailable.sqlite")
        let library = AgentDocLibrary(indexURL: db, backend: RuleBasedIntelligenceBackend(),
            deleteStoredFile: { name in
                if !FileManager.default.fileExists(atPath: root.appendingPathComponent("retry").path) {
                    // Make SQLite unavailable only after it committed the removal.
                    try FileManager.default.moveItem(at: db, to: backup)
                    try FileManager.default.createDirectory(at: db, withIntermediateDirectories: false)
                    throw Failure.denied
                }
                try FileManager.default.moveItem(at: root.appendingPathComponent(name),
                                                 to: root.appendingPathComponent("retired-again"))
            }, writeStoredText: { name, data in try data.write(to: root.appendingPathComponent(name)) },
            resolveRelatedOriginal: { root.appendingPathComponent($0) })
        let doc = try await library.importText(title: "Service", text: "The Northgate dispatch counter has a green door.")
        let source = root.appendingPathComponent(doc.storedFilename)
        do { try await library.removeDocument(id: doc.id); throw Failure.invariant }
        catch Failure.denied {}
        let records = await library.documents
        try fm.moveItem(at: db, to: root.appendingPathComponent("fault"))
        try fm.moveItem(at: backup, to: db)
        let response = try await library.askVerified("What is the service fee of the Northgate dispatch counter?")
        try Data().write(to: root.appendingPathComponent("retry"))
        try await library.removeDocument(id: doc.id)
        let stranded = fm.fileExists(atPath: source.path)
        print("double failure: retry records", records.count, "stranded after retry", stranded)
        guard records.map(\.id) == [doc.id], records.first?.hasSearchableText == false,
              response.results.isEmpty, response.answer.factualCitations.isEmpty,
              !stranded, await library.documents.isEmpty else { exit(1) }
    }

    @MainActor static func importFailures(_ root: URL) async throws {
        let fm = FileManager.default
        let files = root.appendingPathComponent("copies")
        try fm.createDirectory(at: files, withIntermediateDirectories: false)
        let blocked = root.appendingPathComponent("not-a-database")
        try fm.createDirectory(at: blocked, withIntermediateDirectories: false)
        let library = AgentDocLibrary(indexURL: blocked, backend: RuleBasedIntelligenceBackend(),
            deleteStoredFile: { name in
                guard FileManager.default.fileExists(atPath: root.appendingPathComponent("recover").path)
                else { throw Failure.denied }
                try FileManager.default.moveItem(at: files.appendingPathComponent(name),
                                                 to: root.appendingPathComponent(name))
            }, writeStoredText: { name, data in try data.write(to: files.appendingPathComponent(name)) })
        let cancelled = Task { @MainActor in
            withUnsafeCurrentTask { $0?.cancel() }
            try await library.importText(title: "Cancelled", text: "Do not store this.")
        }
        var stopped = false
        do { try await cancelled.value } catch is CancellationError { stopped = true } catch {}
        let written = try fm.contentsOfDirectory(atPath: files.path).count
        print("cancelled before import", stopped, "copies", written)
        do {
            try await library.importText(title: "Failed import", text: "Keep this out of the search index.")
            throw Failure.invariant
        } catch Failure.invariant { throw Failure.invariant } catch {}
        let records = await library.documents
        try Data().write(to: root.appendingPathComponent("recover"))
        for record in records { try await library.removeDocument(id: record.id) }
        let left = try fm.contentsOfDirectory(atPath: files.path).count
        print("failed import: retry records", records.count, "copies left", left)
        guard stopped, written == 0, records.count == 1, records.first?.hasSearchableText == false,
              left == 0, await library.documents.isEmpty else { exit(1) }
    }

    @MainActor static func pdfFailure(_ root: URL) async throws {
        let fm = FileManager.default
        let home = fm.homeDirectoryForCurrentUser.resolvingSymlinksInPath()
        let storage = try DocumentImportService.importedDocumentsDirectory()
        guard storage.resolvingSymlinksInPath().path.hasPrefix(home.path + "/"),
              home.lastPathComponent.hasPrefix("removal-run.") else { throw Failure.invariant }
        let input = root.appendingPathComponent("blank.pdf")
        var rect = CGRect(x: 0, y: 0, width: 240, height: 320)
        guard let context = CGContext(input as CFURL, mediaBox: &rect, nil) else { throw Failure.invariant }
        context.beginPDFPage(nil)
        context.endPDFPage()
        context.closePDF()
        let original = try Data(contentsOf: input)
        let allow = root.appendingPathComponent("pdf-retry")
        let library = AgentDocLibrary(indexURL: root, backend: RuleBasedIntelligenceBackend(),
            deleteStoredFile: { name in
                guard FileManager.default.fileExists(atPath: allow.path) else { throw Failure.denied }
                try FileManager.default.moveItem(at: storage.appendingPathComponent(name),
                                                 to: root.appendingPathComponent("retired-pdf"))
            })
        do {
            try await library.importPDF(at: input)
            throw Failure.invariant
        } catch Failure.invariant { throw Failure.invariant } catch {}
        let records = await library.documents
        guard records.count == 1, let retry = records.first, !retry.hasSearchableText,
              try await library.previewPDFPage(documentID: retry.id, pageNumber: 1) == nil,
              try Data(contentsOf: storage.appendingPathComponent(retry.storedFilename)) == original else { throw Failure.invariant }
        try Data().write(to: allow)
        try await library.removeDocument(id: retry.id)
        guard await library.documents.isEmpty, try Data(contentsOf: input) == original,
              try fm.contentsOfDirectory(atPath: storage.path).isEmpty else { throw Failure.invariant }
        print("failed PDF registration: no preview, input intact, retry removed only the copy")
    }
}
