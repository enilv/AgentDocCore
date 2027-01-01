// Two independent processes share only a synthetic home and SQLite index.
import Foundation
import AgentDocCore

@main struct RestartIsolation {
    enum Failure: Error { case isolation, conflict, source, stale, redirect, rollback, corrupt }

    @MainActor static func main() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.resolvingSymlinksInPath()
        guard root.lastPathComponent.hasPrefix("restart-run."),
              let support = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first,
              support.resolvingSymlinksInPath().path.hasPrefix(root.path + "/") else { throw Failure.isolation }
        let originals = support.appendingPathComponent("ImportedDocuments")
        let db = root.appendingPathComponent("index.sqlite")
        let library = AgentDocLibrary(indexURL: db)
        let question = "What is the Quartz R2 standard warranty period?"
        let title = "Quartz Manual"
        func body(_ years: Int) -> String { "Quartz R2 standard warranty is \(years) years from purchase." }
        if CommandLine.arguments.last == "seed" {
            let first = try await library.importText(title: title, text: body(7))
            _ = try await library.importText(title: "Quartz Edition", text: body(3))
            let conflict = try await library.askVerified(question)
            let scoped = try await library.askVerified("According to \"Quartz Manual.txt\", " + question)
            print("conflict", conflict.results.count, conflict.answer.state, "scoped", scoped.answer.summary)
            guard Set(conflict.results.map(\.chunk.documentID)).count == 2,
                  conflict.answer.factualCitations.isEmpty, conflict.answer.state == .insufficientEvidence else { throw Failure.conflict }
            guard let hit = scoped.results.first?.chunk, hit.documentID == first.id,
                  scoped.answer.summary.contains("7 years"),
                  scoped.answer.factualCitations.first?.sourceChunkID == hit.id,
                  try Data(contentsOf: originals.appendingPathComponent(first.storedFilename)) == Data(hit.body.utf8)
            else { throw Failure.source }
            return
        }
        let old = try fm.contentsOfDirectory(atPath: originals.path)
        guard old.count == 2, fm.fileExists(atPath: db.path), await library.documents.isEmpty else { throw Failure.stale }
        let empty = try await library.askVerified(question)
        guard empty.results.isEmpty, empty.answer.factualCitations.isEmpty else { throw Failure.stale }
        for name in old {
            guard let id = UUID(uuidString: (name as NSString).deletingPathExtension) else { throw Failure.source }
            try await library.removeDocument(id: id)
            guard fm.fileExists(atPath: originals.appendingPathComponent(name).path) else { throw Failure.stale }
        }
        let fresh = try await library.importText(title: title, text: body(9))
        let current = try await library.askVerified(question)
        guard let hit = current.results.first?.chunk, hit.documentID == fresh.id,
              current.results.allSatisfy({ $0.chunk.documentID == fresh.id }),
              current.answer.summary.contains("9 years"),
              current.answer.factualCitations.first?.sourceChunkID == hit.id else { throw Failure.stale }
        print("restart: old IDs ignored, only fresh source cited")
        let unresolved = "What is the service fee for Quartz R2?"
        guard let candidate = try await library.askVerified(unresolved).relatedCandidates.first,
              try await library.inspectRelatedCandidate(candidate)?.passage == hit.body else { throw Failure.source }
        let damaged = root.appendingPathComponent("damaged.sqlite")
        let bytes = Data(repeating: 0x41, count: 512)
        try bytes.write(to: damaged)
        let broken = AgentDocLibrary(indexURL: damaged)
        let before = try fm.contentsOfDirectory(atPath: originals.path).sorted()
        do {
            _ = try await broken.importText(title: title, text: body(1))
            throw Failure.corrupt
        } catch is Failure { throw Failure.corrupt } catch {
            guard await broken.documents.isEmpty, try Data(contentsOf: damaged) == bytes,
                  try fm.contentsOfDirectory(atPath: originals.path).sorted() == before else { throw Failure.corrupt }
        }
        print("damaged index: import rolled back, bytes preserved")
        let moved = root.appendingPathComponent("relocated")
        try fm.moveItem(at: originals, to: moved)
        try fm.createSymbolicLink(at: originals, withDestinationURL: moved)
        guard try await library.inspectRelatedCandidate(candidate) == nil else { throw Failure.redirect }
        var rejected = false
        do { _ = try await library.importText(title: "Unrelated", text: body(4)) }
        catch { rejected = true }
        print("redirected write rejected", rejected)
        guard rejected, try fm.contentsOfDirectory(atPath: moved.path).sorted() == before,
              await library.documents.count == 1 else { throw Failure.redirect }
        do {
            try await library.removeDocument(id: fresh.id)
            throw Failure.rollback
        } catch is Failure { throw Failure.rollback } catch {
            guard await library.documents.first?.id == fresh.id,
                  try Data(contentsOf: moved.appendingPathComponent(fresh.storedFilename)) == Data(body(9).utf8)
            else { throw Failure.rollback }
        }
        try fm.moveItem(at: originals, to: root.appendingPathComponent("retired-link"))
        try fm.moveItem(at: moved, to: originals)
        guard try await library.inspectRelatedCandidate(candidate)?.passage == hit.body else { throw Failure.source }
        try await library.removeDocument(id: fresh.id)
        guard await library.documents.isEmpty, try await library.inspectRelatedCandidate(candidate) == nil,
              try await library.askVerified(question).results.isEmpty,
              try fm.contentsOfDirectory(atPath: originals.path).sorted() == old.sorted()
        else { throw Failure.rollback }
        print("redirected removal rolled back, retry removed only current copy")
    }
}
