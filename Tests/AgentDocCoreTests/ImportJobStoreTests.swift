import XCTest
@testable import AgentDocCore

/// Checkpoint files are read back after a kill, so they are untrusted
/// input: oversized or symlinked store files must be rejected (or turned
/// into a damaged-checkpoint placeholder) instead of being loaded whole,
/// and a healthy job must survive a damaged neighbor.
final class ImportJobStoreTests: XCTestCase {
    private func makeStore() -> (ImportJobStore, URL) {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("agentdoccore-store-test-\(UUID().uuidString)", isDirectory: true)
        return (ImportJobStore(root: root), root)
    }

    private func makeJob(id: UUID = UUID(), title: String = "메모") -> DocumentImportJob {
        DocumentImportJob(
            id: id,
            documentID: UUID(),
            title: title,
            storedFilename: UUID().uuidString + ".pdf",
            replacesDocument: false
        )
    }

    /// Creates a sparse file whose reported size is `bytes` without
    /// writing that much data.
    private func makeSparseFile(at url: URL, bytes: Int) throws {
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: url.path, contents: nil)
        let handle = try FileHandle(forWritingTo: url)
        try handle.truncate(atOffset: UInt64(bytes))
        try handle.close()
    }

    func testOversizedJobMetadataBecomesPlaceholderAndKeepsHealthyJob() throws {
        let (store, root) = makeStore()
        defer { try? FileManager.default.removeItem(at: root) }

        let healthy = makeJob(title: "정상 문서")
        try store.save(healthy)

        let damagedID = UUID()
        let damagedFolder = root.appendingPathComponent(damagedID.uuidString, isDirectory: true)
        try makeSparseFile(
            at: damagedFolder.appendingPathComponent("job.json"),
            bytes: ImportJobStore.maxJobMetadataBytes + 1)

        let jobs = try store.loadJobs()
        XCTAssertEqual(jobs.count, 2)
        XCTAssertEqual(jobs.first(where: { $0.id == healthy.id })?.title, "정상 문서")

        let placeholder = try XCTUnwrap(jobs.first(where: { $0.id == damagedID }))
        XCTAssertEqual(placeholder.phase, .failed)
        XCTAssertEqual(placeholder.errorCode, .damagedCheckpoint)

        // The oversized file is kept as a backup, and the placeholder
        // receipt loads cleanly on the next launch.
        let folderContents = try FileManager.default.contentsOfDirectory(atPath: damagedFolder.path)
        XCTAssertTrue(folderContents.contains(where: { $0.hasPrefix("damaged-") }))
        XCTAssertEqual(try store.loadJobs().count, 2)
    }

    func testSymlinkedJobMetadataIsNotFollowed() throws {
        let (store, root) = makeStore()
        defer { try? FileManager.default.removeItem(at: root) }

        // A valid receipt for this folder, but living outside the store:
        // following the link would load it, so a placeholder proves the
        // link was refused.
        let jobID = UUID()
        let outside = root.appendingPathComponent("outside.json")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try JSONEncoder().encode(makeJob(id: jobID, title: "외부 문서")).write(to: outside)
        let folder = root.appendingPathComponent(jobID.uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(
            at: folder.appendingPathComponent("job.json"), withDestinationURL: outside)

        let jobs = try store.loadJobs()
        XCTAssertEqual(jobs.count, 1)
        XCTAssertEqual(jobs.first?.phase, .failed)
        XCTAssertEqual(jobs.first?.errorCode, .damagedCheckpoint)
        XCTAssertNotEqual(jobs.first?.title, "외부 문서")
    }

    func testJobWithImpossibleCountersBecomesPlaceholder() throws {
        let (store, root) = makeStore()
        defer { try? FileManager.default.removeItem(at: root) }

        var job = makeJob()
        job.chunkCount = 20_001
        try store.save(job)

        let jobs = try store.loadJobs()
        XCTAssertEqual(jobs.count, 1)
        XCTAssertEqual(jobs.first?.phase, .failed)
        XCTAssertEqual(jobs.first?.errorCode, .damagedCheckpoint)
    }

    func testOversizedPageCheckpointIsRejected() throws {
        let (store, root) = makeStore()
        defer { try? FileManager.default.removeItem(at: root) }

        let jobID = UUID()
        try makeSparseFile(
            at: root.appendingPathComponent(jobID.uuidString)
                .appendingPathComponent("page-1.json"),
            bytes: ImportJobStore.maxPageCheckpointBytes + 1)

        XCTAssertThrowsError(try store.loadPage(1, jobID: jobID)) {
            XCTAssertEqual($0 as? ImportFailure, .damagedCheckpoint)
        }
    }

    func testPageCheckpointRoundTripsAndRejectsTooManyChunks() throws {
        let (store, root) = makeStore()
        defer { try? FileManager.default.removeItem(at: root) }

        let jobID = UUID()
        try FileManager.default.createDirectory(
            at: root.appendingPathComponent(jobID.uuidString), withIntermediateDirectories: true)
        let chunk = ImportedDocumentChunkPayload(
            pageNumber: 1, ordinal: 0, title: "제목", body: "본문", normalizedText: "본문")
        try store.savePage(
            ImportPageCheckpoint(pageNumber: 1, hasText: true, chunks: [chunk]), jobID: jobID)
        XCTAssertEqual(try store.loadPage(1, jobID: jobID).chunks.count, 1)

        let tooMany = (0...20_000).map {
            ImportedDocumentChunkPayload(
                pageNumber: 1, ordinal: $0, title: "", body: "x", normalizedText: "x")
        }
        try store.savePage(
            ImportPageCheckpoint(pageNumber: 1, hasText: true, chunks: tooMany), jobID: jobID)
        XCTAssertThrowsError(try store.loadPage(1, jobID: jobID)) {
            XCTAssertEqual($0 as? ImportFailure, .damagedCheckpoint)
        }
    }

    func testDeletionsRoundTripAndRejectOversizedOrUnsafeEntries() throws {
        let (store, root) = makeStore()
        defer { try? FileManager.default.removeItem(at: root) }

        let deletion = ImportDeletion(
            documentID: UUID(), storedFilename: UUID().uuidString + ".txt")
        try store.saveDeletions([deletion])
        XCTAssertEqual(try store.deletions().map(\.documentID), [deletion.documentID])

        // A stored filename the engine could never have written.
        try store.saveDeletions([
            ImportDeletion(documentID: UUID(), storedFilename: "../escape.pdf")
        ])
        XCTAssertThrowsError(try store.deletions()) {
            XCTAssertEqual($0 as? ImportFailure, .damagedCheckpoint)
        }

        let deletionsURL = root.appendingPathComponent("deletions.json")
        try FileManager.default.removeItem(at: deletionsURL)
        try makeSparseFile(at: deletionsURL, bytes: ImportJobStore.maxDeletionsBytes + 1)
        XCTAssertThrowsError(try store.deletions()) {
            XCTAssertEqual($0 as? ImportFailure, .storage)
        }
    }

    func testOversizedDiagnosticsAreRejected() throws {
        let (store, root) = makeStore()
        defer { try? FileManager.default.removeItem(at: root) }

        XCTAssertEqual(try store.diagnostics().count, 0)
        try makeSparseFile(
            at: root.appendingPathComponent("diagnostics.json"),
            bytes: ImportJobStore.maxDiagnosticsBytes + 1)
        XCTAssertThrowsError(try store.diagnostics()) {
            XCTAssertEqual($0 as? ImportFailure, .storage)
        }
    }
    /// A store whose job folder exists, ready for `savePage`.
    private func makePageStore() throws -> (ImportJobStore, URL, UUID) {
        let (store, root) = makeStore()
        let jobID = UUID()
        try FileManager.default.createDirectory(
            at: root.appendingPathComponent(jobID.uuidString), withIntermediateDirectories: true)
        return (store, root, jobID)
    }

    func testPageCheckpointRejectsNormalizedTextThatDisagreesWithBody() throws {
        let (store, root, jobID) = try makePageStore()
        defer { try? FileManager.default.removeItem(at: root) }

        // The shape both producers write: normalized text is
        // normalize(body), punctuation and case folded away.
        let honest = ImportedDocumentChunkPayload(
            pageNumber: 1, ordinal: 0, title: "제목",
            body: "Hello, 본문! 123", normalizedText: "hello 본문 123")
        try store.savePage(
            ImportPageCheckpoint(pageNumber: 1, hasText: true, chunks: [honest]), jobID: jobID)
        XCTAssertEqual(try store.loadPage(1, jobID: jobID).chunks.count, 1)

        // Search trusts the stored normalized form, so a checkpoint
        // claiming terms its body does not contain is damaged, and an
        // empty body cannot inject a term outright.
        for chunk in [
            ImportedDocumentChunkPayload(
                pageNumber: 1, ordinal: 0, title: "제목",
                body: "Hello, 본문! 123", normalizedText: "hello 본문 123 warranty"),
            ImportedDocumentChunkPayload(
                pageNumber: 1, ordinal: 0, title: "제목",
                body: "", normalizedText: "warranty"),
        ] {
            try store.savePage(
                ImportPageCheckpoint(pageNumber: 1, hasText: true, chunks: [chunk]), jobID: jobID)
            XCTAssertThrowsError(try store.loadPage(1, jobID: jobID)) {
                XCTAssertEqual($0 as? ImportFailure, .damagedCheckpoint)
            }
        }
    }

    func testPageCheckpointRejectsChunksWithoutTextAndPDFLineRanges() throws {
        let (store, root, jobID) = try makePageStore()
        defer { try? FileManager.default.removeItem(at: root) }

        let chunk = ImportedDocumentChunkPayload(
            pageNumber: 1, ordinal: 0, title: "제목", body: "본문", normalizedText: "본문")

        // Chunks only come from pages with text; a text page too short
        // to chunk and a blank page both load with no chunks.
        try store.savePage(
            ImportPageCheckpoint(pageNumber: 1, hasText: false, chunks: [chunk]), jobID: jobID)
        XCTAssertThrowsError(try store.loadPage(1, jobID: jobID)) {
            XCTAssertEqual($0 as? ImportFailure, .damagedCheckpoint)
        }
        for hasText in [true, false] {
            try store.savePage(
                ImportPageCheckpoint(pageNumber: 1, hasText: hasText, chunks: []), jobID: jobID)
            XCTAssertEqual(try store.loadPage(1, jobID: jobID).chunks.count, 0)
        }

        // Only the plain-text page carries source line ranges.
        var ranged = chunk
        ranged.sourceLineStart = 1
        ranged.sourceLineEnd = 1
        try store.savePage(
            ImportPageCheckpoint(pageNumber: 1, hasText: true, chunks: [ranged]), jobID: jobID)
        XCTAssertThrowsError(try store.loadPage(1, jobID: jobID)) {
            XCTAssertEqual($0 as? ImportFailure, .damagedCheckpoint)
        }
    }

    func testPageCheckpointRejectsOversizedChunkTitle() throws {
        let (store, root, jobID) = try makePageStore()
        defer { try? FileManager.default.removeItem(at: root) }

        // Producer titles are 42-character prefixes; the cap is a
        // bound, not a shape check, so the boundary itself loads.
        for (titleBytes, loads) in [(ImportJobStore.maxCheckpointTitleBytes, true),
                                    (ImportJobStore.maxCheckpointTitleBytes + 1, false)] {
            let chunk = ImportedDocumentChunkPayload(
                pageNumber: 1, ordinal: 0,
                title: String(repeating: "a", count: titleBytes),
                body: "x", normalizedText: "x")
            try store.savePage(
                ImportPageCheckpoint(pageNumber: 1, hasText: true, chunks: [chunk]), jobID: jobID)
            if loads {
                XCTAssertEqual(try store.loadPage(1, jobID: jobID).chunks.count, 1)
            } else {
                XCTAssertThrowsError(try store.loadPage(1, jobID: jobID)) {
                    XCTAssertEqual($0 as? ImportFailure, .damagedCheckpoint)
                }
            }
        }
    }

    func testPlainTextCheckpointLineRangeMatchesBodyLines() throws {
        let (store, root, jobID) = try makePageStore()
        defer { try? FileManager.default.removeItem(at: root) }

        // The claimed source range must span exactly the body's
        // lines: a blank middle line and a trailing LF's final empty
        // line both count, as the split-based check counted them.
        let cases: [(body: String, normalized: String, start: Int, end: Int, loads: Bool)] = [
            ("첫 줄\n\n셋째 줄", "첫 줄 셋째 줄", 5, 7, true),
            ("첫 줄\n둘째 줄\n", "첫 줄 둘째 줄", 1, 3, true),
            ("한 줄", "한 줄", 1, 1, true),
            ("첫 줄\n\n셋째 줄", "첫 줄 셋째 줄", 5, 6, false),
            ("첫 줄\n\n셋째 줄", "첫 줄 셋째 줄", 5, 8, false),
            ("한 줄", "한 줄", 1, 2, false),
        ]
        for testCase in cases {
            var chunk = ImportedDocumentChunkPayload(
                pageNumber: 0, ordinal: 0, title: "제목",
                body: testCase.body, normalizedText: testCase.normalized)
            chunk.sourceLineStart = testCase.start
            chunk.sourceLineEnd = testCase.end
            try store.savePage(
                ImportPageCheckpoint(pageNumber: 0, hasText: true, chunks: [chunk]), jobID: jobID)
            if testCase.loads {
                XCTAssertEqual(try store.loadPage(0, jobID: jobID).chunks.count, 1)
            } else {
                XCTAssertThrowsError(try store.loadPage(0, jobID: jobID)) {
                    XCTAssertEqual($0 as? ImportFailure, .damagedCheckpoint)
                }
            }
        }
    }

}
