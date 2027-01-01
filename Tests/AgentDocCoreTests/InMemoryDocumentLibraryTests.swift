import XCTest
@testable import AgentDocCore

/// The in-memory library and the SQLite FTS index must change
/// together. Registering or removing a document writes the index
/// first, so a failed FTS write leaves the previous in-memory state
/// untouched and the operation can simply be retried, instead of
/// exposing a document that was never indexed (or dropping one
/// whose index rows remain). The engine's publish/index pair follows
/// the same rule: a publication stays invisible until its index step
/// commits, so a failed index leaves the previous version (or
/// absence) in place and can simply be retried.
final class InMemoryDocumentLibraryTests: XCTestCase {
    private func makeDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("agentdoccore-library-test-\(UUID().uuidString)",
                                    isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    private func makeDocument(id: UUID, title: String) -> UserDocument {
        UserDocument(
            id: id,
            title: title,
            categoryRaw: AgentDocDocumentCategory.other.rawValue,
            pageCount: 1,
            sourceFormat: "PDF",
            processingStateRaw: DocumentProcessingState.ready.rawValue,
            storedFilename: "\(id.uuidString).pdf",
            hasSearchableText: true
        )
    }

    private func makeChunk(documentID: UUID, title: String, body: String) -> DocumentChunk {
        DocumentChunk(
            documentID: documentID,
            documentTitle: title,
            pageNumber: 1,
            ordinal: 0,
            title: title,
            body: body,
            normalizedText: body.lowercased()
        )
    }

    /// Replaces the index file with a directory so the next FTS write
    /// fails when SQLite tries to open it.
    private func breakIndex(at indexURL: URL) throws {
        for suffix in ["", "-wal", "-shm"] {
            try? FileManager.default.removeItem(
                at: URL(fileURLWithPath: indexURL.path + suffix))
        }
        try FileManager.default.createDirectory(at: indexURL, withIntermediateDirectories: false)
    }

    private func assertThrowsAsync<T>(
        _ expression: () async throws -> T,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        do {
            _ = try await expression()
            XCTFail("expected the operation to throw", file: file, line: line)
        } catch {
            // Any index failure is acceptable; the state assertions
            // in each test are what this suite pins down.
        }
    }

    func testTableBudgetSkipsWholeOversizedEditionAndKeepsLaterSelection() async throws {
        let index = SQLiteDocumentSearchIndex(databaseURL: try makeDirectory().appendingPathComponent("index.sqlite"))
        let library = InMemoryDocumentLibrary(searchIndex: index)
        let documents = (0..<3).map { _ in makeDocument(id: UUID(), title: "Ledger") }
        for (doc, count) in zip(documents, [1, 2, 1]) {
            let chunks = (0..<count).map { makeChunk(documentID: doc.id, title: doc.title, body: "Row \($0)") }
            try await library.register(document: doc, chunks: chunks)
        }
        let selection = await library.indexedPDFTableSnapshot(documents.map(\.id), maximumChunks: 2)
        XCTAssertTrue(selection.wasLimited)
        XCTAssertEqual(selection.entries.map { $0.0.id }, [documents[0].id, documents[2].id])
        XCTAssertEqual(selection.entries.map { $0.1.count }, [1, 1])
    }

    func testFailedRegisterLeavesLibraryEmpty() async throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        // A directory where the database file should be: opening it
        // as SQLite fails on the first write.
        let library = InMemoryDocumentLibrary(
            searchIndex: SQLiteDocumentSearchIndex(databaseURL: directory))
        let document = makeDocument(id: UUID(), title: "보증서")
        let chunk = makeChunk(documentID: document.id, title: document.title,
                              body: "보증 기간은 2년입니다.")

        await assertThrowsAsync {
            try await library.register(document: document, chunks: [chunk])
        }

        let documents = await library.documents
        let chunks = await library.allChunks
        XCTAssertTrue(documents.isEmpty)
        XCTAssertTrue(chunks.isEmpty)
    }

    func testFailedReplacementKeepsPreviousDocument() async throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let indexURL = directory.appendingPathComponent("index.sqlite")
        let library = InMemoryDocumentLibrary(
            searchIndex: SQLiteDocumentSearchIndex(databaseURL: indexURL))
        let documentID = UUID()
        let original = makeDocument(id: documentID, title: "원본 보증서")
        let originalChunk = makeChunk(documentID: documentID, title: original.title,
                                      body: "보증 기간은 2년입니다.")
        try await library.register(document: original, chunks: [originalChunk])

        try breakIndex(at: indexURL)
        let replacement = makeDocument(id: documentID, title: "교체 보증서")
        let replacementChunk = makeChunk(documentID: documentID, title: replacement.title,
                                         body: "보증 기간은 3년입니다.")
        await assertThrowsAsync {
            try await library.register(document: replacement, chunks: [replacementChunk])
        }

        let documents = await library.documents
        let chunks = await library.allChunks
        XCTAssertEqual(documents.map(\.title), ["원본 보증서"])
        XCTAssertEqual(chunks.map(\.body), ["보증 기간은 2년입니다."])
    }

    func testFailedRemovalKeepsDocument() async throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let indexURL = directory.appendingPathComponent("index.sqlite")
        let library = InMemoryDocumentLibrary(
            searchIndex: SQLiteDocumentSearchIndex(databaseURL: indexURL))
        let document = makeDocument(id: UUID(), title: "보증서")
        let chunk = makeChunk(documentID: document.id, title: document.title,
                              body: "보증 기간은 2년입니다.")
        try await library.register(document: document, chunks: [chunk])

        try breakIndex(at: indexURL)
        await assertThrowsAsync {
            try await library.removeDocument(id: document.id)
        }

        let documents = await library.documents
        let chunks = await library.allChunks
        XCTAssertEqual(documents.map(\.id), [document.id])
        XCTAssertEqual(chunks.map(\.id), [chunk.id])
    }

    func testRegisterAndRemoveRoundTrip() async throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let indexURL = directory.appendingPathComponent("index.sqlite")
        let library = InMemoryDocumentLibrary(
            searchIndex: SQLiteDocumentSearchIndex(databaseURL: indexURL))
        let document = makeDocument(id: UUID(), title: "보증서")
        let chunk = makeChunk(documentID: document.id, title: document.title,
                              body: "보증 기간은 2년입니다.")

        try await library.register(document: document, chunks: [chunk])
        let filename = try await library.removeDocument(id: document.id)

        XCTAssertEqual(filename, document.storedFilename)
        let documents = await library.documents
        let chunks = await library.allChunks
        XCTAssertTrue(documents.isEmpty)
        XCTAssertTrue(chunks.isEmpty)
    }

    /// A one-page, one-chunk import job with its checkpoint saved,
    /// ready for publish/index.
    private func makeJob(
        documentID: UUID, title: String, body: String,
        replacesDocument: Bool, store: ImportJobStore
    ) throws -> DocumentImportJob {
        var job = DocumentImportJob(
            id: UUID(), documentID: documentID, title: title,
            storedFilename: "\(UUID().uuidString).pdf",
            replacesDocument: replacesDocument)
        job.pageCount = 1
        job.processedPages = 1
        job.textPages = 1
        job.chunkCount = 1
        try store.save(job)
        try store.savePage(
            ImportPageCheckpoint(
                pageNumber: 1, hasText: true,
                chunks: DocumentImportService.chunks(
                    onPage: body, pageNumber: 1, startingOrdinal: 0)),
            jobID: job.id)
        return job
    }

    func testFailedIndexLeavesNewDocumentUnpublishedAndRetryable() async throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let indexURL = directory.appendingPathComponent("index.sqlite")
        let library = InMemoryDocumentLibrary(
            searchIndex: SQLiteDocumentSearchIndex(databaseURL: indexURL))
        let store = ImportJobStore(root: directory.appendingPathComponent("jobs"))
        let job = try makeJob(
            documentID: UUID(), title: "보증서",
            body: "보증 기간은 2년이며 무상 수리를 포함합니다.",
            replacesDocument: false, store: store)

        try breakIndex(at: indexURL)
        try await library.publish(job, store: store)
        var documents = await library.documents
        XCTAssertTrue(documents.isEmpty, "published but unindexed document became visible")

        await assertThrowsAsync { try await library.index(job, store: store) }
        documents = await library.documents
        let chunks = await library.allChunks
        XCTAssertTrue(documents.isEmpty)
        XCTAssertTrue(chunks.isEmpty)

        // The pending publication survives the failure: fixing the
        // index and retrying the same step commits it.
        try FileManager.default.removeItem(at: indexURL)
        try await library.index(job, store: store)
        documents = await library.documents
        XCTAssertEqual(documents.map(\.title), ["보증서"])
        let committed = await library.allChunks
        XCTAssertEqual(committed.count, 1)
        XCTAssertTrue(committed[0].body.contains("2년"))
    }

    func testFailedIndexKeepsPreviousDocumentUntilReplacementCommits() async throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let indexURL = directory.appendingPathComponent("index.sqlite")
        let library = InMemoryDocumentLibrary(
            searchIndex: SQLiteDocumentSearchIndex(databaseURL: indexURL))
        let documentID = UUID()
        let original = makeDocument(id: documentID, title: "보증서")
        let originalChunk = makeChunk(
            documentID: documentID, title: original.title,
            body: "보증 기간은 2년입니다.")
        try await library.register(document: original, chunks: [originalChunk])

        let store = ImportJobStore(root: directory.appendingPathComponent("jobs"))
        let job = try makeJob(
            documentID: documentID, title: "보증서",
            body: "보증 기간은 3년이며 무상 수리를 포함합니다.",
            replacesDocument: true, store: store)
        try await library.publish(job, store: store)
        var chunks = await library.allChunks
        XCTAssertEqual(chunks.map(\.body), ["보증 기간은 2년입니다."],
                       "replacement became visible before indexing")

        try breakIndex(at: indexURL)
        await assertThrowsAsync { try await library.index(job, store: store) }
        chunks = await library.allChunks
        XCTAssertEqual(chunks.map(\.body), ["보증 기간은 2년입니다."])

        try FileManager.default.removeItem(at: indexURL)
        try await library.index(job, store: store)
        chunks = await library.allChunks
        XCTAssertEqual(chunks.count, 1)
        XCTAssertTrue(chunks[0].body.contains("3년"))
    }

    /// A job title is a filename stem (or a stored title predating
    /// the display rules), so publish/index normalize it before it
    /// becomes the document, chunk, and candidate title — including
    /// when a replacement reuses a document whose stored title is
    /// still raw.
    func testPublishNormalizesJobTitle() async throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let library = InMemoryDocumentLibrary(
            searchIndex: SQLiteDocumentSearchIndex(
                databaseURL: directory.appendingPathComponent("index.sqlite")))
        let store = ImportJobStore(root: directory.appendingPathComponent("jobs"))
        let rawTitle = "\u{202E}  보증서\n사본  "

        let job = try makeJob(
            documentID: UUID(), title: rawTitle,
            body: "보증 기간은 2년이며 무상 수리를 포함합니다.",
            replacesDocument: false, store: store)
        try await library.publish(job, store: store)
        try await library.index(job, store: store)

        var documents = await library.documents
        XCTAssertEqual(documents.map(\.title), ["보증서 사본"])
        var chunks = await library.allChunks
        XCTAssertEqual(chunks.map(\.documentTitle), ["보증서 사본"])
        let candidates = await library.allCandidates
        XCTAssertFalse(candidates.isEmpty)
        XCTAssertEqual(Set(candidates.map(\.documentTitle)), ["보증서 사본"])

        // A replacement whose stored document still carries the raw
        // title is normalized when the new version commits.
        let legacyID = UUID()
        try await library.register(
            document: makeDocument(id: legacyID, title: rawTitle),
            chunks: [makeChunk(documentID: legacyID, title: rawTitle,
                               body: "보증 기간은 1년입니다.")])
        let replacement = try makeJob(
            documentID: legacyID, title: rawTitle,
            body: "보증 기간은 3년이며 무상 수리를 포함합니다.",
            replacesDocument: true, store: store)
        try await library.publish(replacement, store: store)
        try await library.index(replacement, store: store)
        documents = await library.documents
        XCTAssertEqual(documents.first { $0.id == legacyID }?.title, "보증서 사본")
        chunks = await library.allChunks.filter { $0.documentID == legacyID }
        XCTAssertEqual(chunks.map(\.documentTitle), ["보증서 사본"])
    }

    func testPublishBlankJobTitleFallsBackToPlaceholder() async throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let library = InMemoryDocumentLibrary(
            searchIndex: SQLiteDocumentSearchIndex(
                databaseURL: directory.appendingPathComponent("index.sqlite")))
        let store = ImportJobStore(root: directory.appendingPathComponent("jobs"))
        let job = try makeJob(
            documentID: UUID(), title: " \u{202E} ",
            body: "보증 기간은 2년이며 무상 수리를 포함합니다.",
            replacesDocument: false, store: store)
        try await library.publish(job, store: store)
        try await library.index(job, store: store)
        let documents = await library.documents
        XCTAssertEqual(documents.map(\.title), ["제목 없는 문서"])
    }
}
