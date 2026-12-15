import CoreGraphics
import CoreText
import Foundation
import XCTest
@testable import AgentDocCore

/// Converted from Tests/Probes/ImportReliabilityProbe.swift.
///
/// Every synthetic scenario is preserved in order with its inputs and
/// checks: unbounded-token chunking, unsafe stored-file names, the
/// 40-page mostly-blank PDF, duplicate rejection and archive cleanup,
/// cancel/pause/resume across an engine restart, publication failure
/// and resume, changed-source rejection, no-text review state, the
/// 637-page document, corrupt-checkpoint isolation, durable deletion,
/// early-copy resume, and diagnostics privacy. The probe's fail-fast
/// `require` is kept (throwing) so a failed check stops the scenario
/// exactly as the probe did instead of cascading into later state.
///
/// Storage-adapter rewrite: the probe's persistence checks drove
/// SwiftData (`ModelContainer`/`ModelContext`/`FetchDescriptor`) and
/// the product's `ImportLibraryWriter`. The package speaks DTOs, so
/// they now drive the reference `InMemoryDocumentLibrary` publisher
/// and read chunks/candidates back as DTOs. The corrupt-replacement
/// check keeps its meaning (previous chunks and index survive a
/// damaged checkpoint), the incomplete-FTS fallback label is now
/// "In-memory" instead of "SwiftData", and the restart check reopens
/// the SQLite index file (durable document storage is the host app's
/// job behind `ImportPublishing`, so there is no document store to
/// reopen here).
///
/// Not carried over: the probe's `--real-only` / trailing-argument
/// real-PDF diagnostic mode. It needs a user-supplied PDF and the
/// product's SwiftData writer, neither of which belongs in this
/// package's test target; the synthetic scenarios cover the same
/// import path. If a host-app adapter lands, restore the real-PDF
/// timing check against it before deleting the probe.
final class ImportReliabilityTests: XCTestCase {
    private struct ProbeFailure: Error { let message: String }

    private nonisolated static func require(_ condition: Bool, _ message: String) throws {
        if !condition { throw ProbeFailure(message: message) }
    }

    private actor ProbePublisher: ImportPublishing {
        var failPublication = false
        var committedPages = 0
        var committedChunks = 0
        var ranOnMain = false
        func setFailure(_ value: Bool) { failPublication = value }
        func publish(_ job: DocumentImportJob, store: ImportJobStore) throws {
            ranOnMain = Thread.isMainThread
            if failPublication { throw ImportFailure.storage }
            var count = 0
            for page in 1...job.pageCount { count += try store.loadPage(page, jobID: job.id).chunks.count }
            try ImportReliabilityTests.require(count == job.chunkCount, "checkpoint chunk mismatch")
            committedPages = job.pageCount
            committedChunks = count
        }
        func index(_ job: DocumentImportJob, store: ImportJobStore) throws {}
    }

    func testImportReliabilityScenarios() async throws {
        let require = Self.require
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("agentdoc-import-probe-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        var passed = 0

        let token = String(repeating: "A", count: 9_001)
        let split = DocumentImportService.chunks(onPage: token, pageNumber: 1, startingOrdinal: 0)
        try require(split.allSatisfy { $0.body.count <= 900 }, "unbounded token")
        try require(split.map(\.body).joined() == token, "token data loss")
        passed += 1

        for name in ["", ".", "..", "../sentinel.pdf", "folder"] {
            do { try DocumentImportService.deleteStoredFile(named: name); throw ProbeFailure(message: "unsafe name accepted") }
            catch is DocumentImportError {}
        }
        passed += 1

        let source = root.appendingPathComponent("synthetic.pdf")
        try Self.makePDF(at: source, pages: 40, textOnPage: { $0 == 15 ? "Only page fifteen has searchable content and the answer is B200." : nil })
        let store = ImportJobStore(root: root.appendingPathComponent("jobs"))
        let originals = root.appendingPathComponent("originals")
        let engine = DocumentImportEngine(store: store, originals: originals)
        let publisher = ProbePublisher()
        let job = try await engine.start(source: source, publisher: publisher, progress: { _ in })
        try require(job.processedPages == 40 && job.chunkCount > 0 && job.textPages == 1, "unsampled page missing")
        try require(await publisher.ranOnMain == false, "publisher ran on main thread")
        passed += 1

        do { _ = try await engine.start(source: source, publisher: publisher, progress: { _ in }); throw ProbeFailure(message: "duplicate accepted") }
        catch ImportFailure.duplicate {}
        let duplicate = try store.loadJobs().first { $0.errorCode == .duplicate }!
        let duplicateURL = originals.appendingPathComponent(duplicate.storedFilename)
        try await engine.discard(id: duplicate.id)
        try require(!FileManager.default.fileExists(atPath: duplicateURL.path), "duplicate archive leaked")
        passed += 1

        let small = root.appendingPathComponent("resume.pdf")
        try Self.makePDF(at: small, pages: 35, textOnPage: { "Page \($0) contains a different reference number and searchable synthetic text." })
        let interrupted = Task {
            try await engine.start(source: small, publisher: publisher) { current in
                if current.phase == .extracting && current.processedPages >= 6 {
                    withUnsafeCurrentTask { $0?.cancel() }
                }
            }
        }
        do { _ = try await interrupted.value; throw ProbeFailure(message: "cancellation ignored") }
        catch is CancellationError {}
        let paused = try store.loadJobs().first { $0.phase == .paused }!
        try require(paused.processedPages > 0 && paused.processedPages < 35, "pause not checkpointed")
        do { _ = try await engine.start(source: small, publisher: publisher, progress: { _ in }); throw ProbeFailure(message: "paused duplicate accepted") }
        catch ImportFailure.duplicate {}
        let restarted = DocumentImportEngine(store: store, originals: originals)
        _ = try await restarted.recover()
        let resumed = try await restarted.resume(id: paused.id, publisher: publisher, progress: { _ in })
        try require(resumed.processedPages == 35 && resumed.chunkCount == 35, "resume duplicates or drops pages")
        passed += 2

        let failingSource = root.appendingPathComponent("failure.pdf")
        try Self.makePDF(at: failingSource, pages: 3, textOnPage: { "Recoverable failure fixture, page \($0), warranty 24 months." })
        await publisher.setFailure(true)
        do { _ = try await restarted.start(source: failingSource, publisher: publisher, progress: { _ in }); throw ProbeFailure(message: "publication failure ignored") }
        catch ImportFailure.storage {}
        let failed = try store.loadJobs().first { $0.phase == .failed }!
        try require(failed.processedPages == 3 && failed.publicationStarted, "failed job lost pages")
        await publisher.setFailure(false)
        _ = try await restarted.resume(id: failed.id, publisher: publisher, progress: { _ in })
        passed += 1

        let changedSource = root.appendingPathComponent("changed.pdf")
        try Self.makePDF(at: changedSource, pages: 20, textOnPage: { "Immutable source fixture, page \($0), pressure 36 psi." })
        let interruptedAgain = Task {
            try await restarted.start(source: changedSource, publisher: publisher) { current in
                if current.processedPages >= 6 && current.phase == .extracting { withUnsafeCurrentTask { $0?.cancel() } }
            }
        }
        do { _ = try await interruptedAgain.value } catch is CancellationError {}
        let changedJob = try store.loadJobs().first { $0.phase == .paused }!
        let handle = try FileHandle(forWritingTo: originals.appendingPathComponent(changedJob.storedFilename))
        try handle.seekToEnd(); try handle.write(contentsOf: Data("changed".utf8)); try handle.close()
        do { _ = try await restarted.resume(id: changedJob.id, publisher: publisher, progress: { _ in }); throw ProbeFailure(message: "changed source accepted") }
        catch ImportFailure.sourceChanged {}
        passed += 1

        let scan = root.appendingPathComponent("blank.pdf")
        try Self.makePDF(at: scan, pages: 2, textOnPage: { _ in nil })
        let scanJob = try await restarted.start(source: scan, publisher: publisher, progress: { _ in })
        try require(scanJob.phase == .reviewNeeded && scanJob.processedPages == 2, "no-text status wrong")
        passed += 1

        let large = root.appendingPathComponent("large.pdf")
        try Self.makePDF(at: large, pages: 637, textOnPage: { page in
            (0..<45).map { "Synthetic page \(page), line \($0): tire pressure is 36 psi under the documented conditions." }.joined(separator: "\n")
        })
        let largeJob = try await restarted.start(source: large, publisher: publisher, progress: { _ in })
        try require(largeJob.processedPages == 637 && largeJob.chunkCount > 1_200, "large document truncated")
        passed += 1

        try await Self.persistenceChecks(root: root)
        passed += 5

        // An incomplete/corrupt job must not disable healthy imports.
        let missingFolder = store.directory(for: UUID())
        try FileManager.default.createDirectory(at: missingFolder, withIntermediateDirectories: true)
        let corruptFolder = store.directory(for: UUID())
        try FileManager.default.createDirectory(at: corruptFolder, withIntermediateDirectories: true)
        try Data("invalid json".utf8).write(to: corruptFolder.appendingPathComponent("job.json"))
        let recoveredJobs = try store.loadJobs()
        try require(recoveredJobs.filter { $0.errorCode == .damagedCheckpoint }.count == 2, "corrupt jobs not isolated")
        try require(recoveredJobs.contains { $0.id == job.id && $0.phase.isFinished }, "healthy job hidden")
        passed += 1

        // A durable deletion must block resurrection before archive/database cleanup.
        try await restarted.requestDeletion(documentID: changedJob.documentID, filename: changedJob.storedFilename)
        do { _ = try await restarted.resume(id: changedJob.id, publisher: publisher, progress: { _ in }); throw ProbeFailure(message: "deleting document resumed") }
        catch ImportFailure.missingSource {}
        try await restarted.finishDeletion(documentID: changedJob.documentID)
        try require(try await restarted.pendingDeletions().isEmpty, "deletion did not settle")
        passed += 1

        // The copy can be complete even when cancellation prevented initial fingerprinting.
        let earlySource = root.appendingPathComponent("early-copy.pdf")
        try Self.makePDF(at: earlySource, pages: 1, textOnPage: { _ in "An early copy checkpoint can be resumed safely after process restart." })
        var earlyJob = DocumentImportJob(id: UUID(), documentID: UUID(), title: "Early copy", storedFilename: UUID().uuidString + ".pdf", replacesDocument: false)
        earlyJob.sourceCopied = true
        try store.save(earlyJob)
        try FileManager.default.copyItem(at: earlySource, to: originals.appendingPathComponent(earlyJob.storedFilename))
        _ = try await restarted.recover()
        let earlyResult = try await restarted.resume(id: earlyJob.id, publisher: publisher, progress: { _ in })
        try require(earlyResult.phase == .completed && earlyResult.chunkCount == 1, "copied source cannot resume")
        passed += 1

        let diagnosticData = try JSONEncoder().encode(try store.diagnostics())
        let diagnosticText = String(decoding: diagnosticData, as: UTF8.self)
        for forbidden in ["synthetic.pdf", "Only page", "pressure", root.path, job.title, job.sourceHash] {
            try require(!diagnosticText.contains(forbidden), "private data in diagnostics")
        }
        passed += 1

        XCTAssertEqual(passed, 19, "reliability scenario count changed")
        XCTAssertEqual(largeJob.pageCount, 637)
    }

    // MainActor: SQLiteDocumentSearchIndex.search shares the
    // MainActor-isolated cached corpus statistics.
    @MainActor
    private static func persistenceChecks(root: URL) async throws {
        let index = SQLiteDocumentSearchIndex(databaseURL: root.appendingPathComponent("index.sqlite"))
        let library = InMemoryDocumentLibrary(searchIndex: index)
        let store = ImportJobStore(root: root.appendingPathComponent("persistence-jobs"))
        var job = DocumentImportJob(id: UUID(), documentID: UUID(), title: "Synthetic", storedFilename: UUID().uuidString + ".pdf", replacesDocument: false)
        job.pageCount = 2; job.processedPages = 2; job.chunkCount = 2; job.textPages = 2
        try store.save(job)
        for page in 1...2 {
            try store.savePage(ImportPageCheckpoint(pageNumber: page, hasText: true,
                chunks: DocumentImportService.chunks(onPage: "Warranty \(page) lasts 24 months under normal use.", pageNumber: page, startingOrdinal: page - 1)), jobID: job.id)
        }
        try await library.publish(job, store: store)
        try await library.index(job, store: store)
        try require(index.status().indexedChunkCount == 2, "index publication failed")
        let countBefore = await library.allCandidates.count
        try await library.index(job, store: store)
        try require(await library.allCandidates.count == countBefore,
                    "index retry duplicated expression candidates")

        // Simulate a corrupt checkpoint while replacing a committed document.
        let bad = ImportPageCheckpoint(pageNumber: 2, hasText: true,
            chunks: DocumentImportService.chunks(onPage: "Invalid replacement must not erase previous evidence.", pageNumber: 2, startingOrdinal: 8))
        try store.savePage(bad, jobID: job.id)
        do { try await library.publish(job, store: store); throw ProbeFailure(message: "corrupt publication accepted") }
        catch ImportFailure.damagedCheckpoint {}
        try require(await library.allChunks.count == 2, "previous records lost")
        try require(index.status().indexedChunkCount == 2, "previous index lost")

        let retained = await library.allChunks.sorted { $0.ordinal < $1.ordinal }
        let canceledWrite = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            try index.rebuild(with: retained)
        }
        do { try await canceledWrite.value; throw ProbeFailure(message: "cancelled index write committed") }
        catch is CancellationError {}
        try require(index.status().indexedChunkCount == 2, "index rollback failed")
        let secondDocument = DocumentChunk(documentID: UUID(), documentTitle: "Another document",
            pageNumber: 1, ordinal: 0, title: "Warranty", body: "Warranty lasts 36 months for this other document.",
            normalizedText: "warranty lasts 36 months for this other document")
        try index.rebuild(with: [retained[0], secondDocument])
        let results = index.search(query: "warranty", in: retained + [secondDocument])
        try require(results.count == 3 && results.allSatisfy { $0.sourceLabel == "In-memory" },
                    "incomplete FTS suppressed complete fallback")
        try index.rebuild(with: retained + [secondDocument])
        let changedDocumentID = retained[0].documentID
        let oldDocumentID = secondDocument.documentID
        let indexURL = root.appendingPathComponent("index.sqlite")
        let snapshotReader = SQLiteDocumentSearchIndex(databaseURL: indexURL, snapshotObserver: {
            let replacement = DocumentChunk(documentID: changedDocumentID, documentTitle: "Replacement",
                pageNumber: 1, ordinal: 0, title: "Warranty", body: "Warranty replacement has different chunk identifiers.",
                normalizedText: "warranty replacement has different chunk identifiers")
            try SQLiteDocumentSearchIndex(databaseURL: indexURL).replaceDocument(id: changedDocumentID, chunks: [replacement])
        })
        let snapshotResults = snapshotReader.search(query: "warranty", in: retained + [secondDocument])
        try require(Set(snapshotResults.map { $0.chunk.documentID }) == Set([changedDocumentID, oldDocumentID]),
                    "replacement raced verified read snapshot")
        let reopenedIndex = SQLiteDocumentSearchIndex(databaseURL: indexURL)
        try require(reopenedIndex.status().indexedChunkCount == 2, "restart persistence failed")
    }

    private nonisolated static func makePDF(at url: URL, pages: Int, textOnPage: (Int) -> String?) throws {
        var box = CGRect(x: 0, y: 0, width: 612, height: 792)
        guard let context = CGContext(url as CFURL, mediaBox: &box, nil) else { throw ProbeFailure(message: "pdf creation") }
        for page in 1...pages {
            context.beginPDFPage(nil)
            if let text = textOnPage(page) {
                let font = CTFontCreateWithName("Helvetica" as CFString, 10, nil)
                let attributed = NSAttributedString(string: text, attributes: [NSAttributedString.Key(kCTFontAttributeName as String): font])
                let framesetter = CTFramesetterCreateWithAttributedString(attributed)
                let frame = CTFramesetterCreateFrame(framesetter, CFRange(location: 0, length: 0),
                    CGPath(rect: box.insetBy(dx: 25, dy: 25), transform: nil), nil)
                CTFrameDraw(frame, context)
            }
            context.endPDFPage()
        }
        context.closePDF()
    }
}
