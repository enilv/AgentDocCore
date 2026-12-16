import Foundation
import PDFKit

// Async requirements let conforming publishers retain their actor isolation.
protocol ImportPublishing: Sendable {
    func publish(_ job: DocumentImportJob, store: ImportJobStore) async throws
    func index(_ job: DocumentImportJob, store: ImportJobStore) async throws
}

actor DocumentImportEngine {
    /// Ceiling for a stored PDF original, whichever path imported it.
    /// The public facade accepts less (`AgentDocLibraryLimits`); the
    /// original-viewer path must still open engine-imported documents,
    /// so it bounds against these values, not the facade's.
    nonisolated static let maxPDFBytes = 200 * 1_024 * 1_024
    nonisolated static let maxPDFPages = 5_000

    typealias Progress = @Sendable (DocumentImportJob) async -> Void
    private let store: ImportJobStore
    private let originals: URL
    private var busy = false

    init(store: ImportJobStore, originals: URL) {
        self.store = store
        self.originals = originals
    }

    func recover() throws -> [DocumentImportJob] {
        guard !busy else { throw ImportFailure.busy }
        // A durable delete intent owns cleanup; its jobs are never restart candidates.
        let deleting = Set(try store.deletions().map(\.documentID))
        var jobs = try store.loadJobs().filter { !deleting.contains($0.documentID) }
        for index in jobs.indices where !jobs[index].phase.isFinished && jobs[index].phase != .failed {
            if !jobs[index].sourceCopied && hasCompletedFirstCopy(jobs[index]) {
                jobs[index].sourceCopied = true
            }
            jobs[index].phase = jobs[index].sourceCopied ? .paused : .failed
            jobs[index].errorCode = jobs[index].sourceCopied ? .interrupted : .missingSource
            try store.save(jobs[index])
        }
        return jobs
    }

    // The private staging file is renamed to the final path before the receipt is saved.
    // A process can be stopped between those two writes; never resume a partial or replacement.
    private func hasCompletedFirstCopy(_ job: DocumentImportJob) -> Bool {
        guard job.phase == .copying, !job.replacesDocument,
              let final = try? originalURL(for: job),
              !FileManager.default.fileExists(atPath: final.appendingPathExtension("partial").path),
              let attributes = try? final.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]),
              attributes.isRegularFile == true, attributes.isSymbolicLink == false,
              let size = attributes.fileSize, size > 0 else { return false }
        return Int64(size) <= Self.sourceByteLimit(forExtension: final.pathExtension)
    }

    func start(source: URL, replacing: (id: UUID, title: String, filename: String)? = nil,
               publisher: any ImportPublishing, progress: Progress) async throws -> DocumentImportJob {
        guard !busy else { throw ImportFailure.busy }
        guard ["pdf", "txt"].contains(source.pathExtension.lowercased()) else { throw ImportFailure.unsupported }
        if let replacing {
            guard try !hasPendingDeletion(of: replacing.id) else { throw ImportFailure.missingSource }
        }
        busy = true
        defer { busy = false }
        // The filename stem (or a replaced document's stored title)
        // obeys the same display rules as every other document
        // title: a stem can be blank, over the title limit, or
        // carry newlines and bidirectional controls, and the job
        // title becomes the document, chunk, and candidate title
        // at publish. Normalize once here so progress, the
        // checkpoint, and the published document all agree.
        var job = DocumentImportJob(id: UUID(), documentID: replacing?.id ?? UUID(),
            title: DocumentImportService.normalizedDocumentTitle(
                replacing?.title ?? source.deletingPathExtension().lastPathComponent),
            storedFilename: replacing?.filename ?? (UUID().uuidString + "." + source.pathExtension.lowercased()),
            replacesDocument: replacing != nil)
        let startedAt = Date()
        do {
            try store.save(job)
            await progress(job)
            let destination = try originalURL(for: job)
            if replacing == nil {
                try copySource(source, to: destination)
            }
            job.sourceCopied = true
            try store.save(job)
            // A replacement reuses an existing stored original without
            // copying, so nothing has bounded it yet; fingerprinting
            // first would read an oversized file whole before any
            // limit applied. The fresh-copy path is re-checked too.
            try validateStoredOriginal(at: destination)
            job.sourceHash = try ImportJobStore.fingerprint(destination)
            let duplicate = try store.loadJobs().contains {
                $0.id != job.id && $0.documentID != job.documentID && $0.errorCode != .duplicate && $0.sourceHash == job.sourceHash
                    && FileManager.default.fileExists(atPath: originals.appendingPathComponent($0.storedFilename).path)
            }
            guard !duplicate else { throw ImportFailure.duplicate }
            try store.save(job)
            store.record(.started, job: job)
            return try await process(&job, publisher: publisher, progress: progress)
        } catch {
            try await finishFailure(&job, error: error, progress: progress)
            store.record(.stopped, job: job, elapsed: Date().timeIntervalSince(startedAt))
            throw error
        }
    }

    func resume(id: UUID, publisher: any ImportPublishing, progress: Progress) async throws -> DocumentImportJob {
        guard !busy else { throw ImportFailure.busy }
        busy = true
        defer { busy = false }
        guard var job = try store.loadJobs().first(where: { $0.id == id }), !job.phase.isFinished else {
            throw ImportFailure.damagedCheckpoint
        }
        // A queued old callback must not put the hidden checkpoint in a new failed state.
        guard try !hasPendingDeletion(of: job.documentID) else { throw ImportFailure.missingSource }
        // A checkpoint written before job titles were normalized
        // can still carry a blank, over-limit, or control-laden
        // title; the next save (process or finishFailure) persists
        // the normalized form.
        job.title = DocumentImportService.normalizedDocumentTitle(job.title)
        do {
            // Bound the stored original before fingerprinting it: the
            // hash reads the whole file, so an oversized or swapped-in
            // original must fail on size, not after a full read.
            try validateStoredOriginal(at: originalURL(for: job))
            if job.sourceHash.isEmpty && job.sourceCopied {
                job.sourceHash = try ImportJobStore.fingerprint(originalURL(for: job))
                try store.save(job)
            }
            guard !job.sourceHash.isEmpty else { throw ImportFailure.missingSource }
            guard try ImportJobStore.fingerprint(originalURL(for: job)) == job.sourceHash else {
                throw ImportFailure.sourceChanged
            }
            guard try !store.loadJobs().contains(where: {
                $0.id != job.id && $0.documentID != job.documentID && $0.errorCode != .duplicate && $0.sourceHash == job.sourceHash
                    && FileManager.default.fileExists(atPath: originals.appendingPathComponent($0.storedFilename).path)
            }) else { throw ImportFailure.duplicate }
            return try await process(&job, publisher: publisher, progress: progress)
        } catch {
            try await finishFailure(&job, error: error, progress: progress)
            throw error
        }
    }

    func discard(id: UUID) throws {
        guard !busy else { throw ImportFailure.busy }
        guard let job = try store.loadJobs().first(where: { $0.id == id }) else { return }
        guard !job.publicationStarted else { throw ImportFailure.busy }
        // Publication can have committed before an interruption. Never remove its source here.
        if !job.replacesDocument && !job.publicationStarted && !job.phase.isFinished {
            let url = try originalURL(for: job)
            if FileManager.default.fileExists(atPath: url.path) { try FileManager.default.removeItem(at: url) }
            let partial = url.appendingPathExtension("partial")
            if FileManager.default.fileExists(atPath: partial.path) { try FileManager.default.removeItem(at: partial) }
        }
        try store.remove(id)
    }

    func requestDeletion(documentID: UUID, filename: String) throws {
        guard !busy else { throw ImportFailure.busy }
        var deletions = try store.deletions()
        deletions.removeAll { $0.documentID == documentID }
        deletions.append(ImportDeletion(documentID: documentID, storedFilename: filename))
        try store.saveDeletions(deletions)
    }

    func pendingDeletions() throws -> [ImportDeletion] { try store.deletions() }

    private func hasPendingDeletion(of documentID: UUID) throws -> Bool {
        try store.deletions().contains { $0.documentID == documentID }
    }

    func finishDeletion(documentID: UUID) throws {
        guard !busy else { throw ImportFailure.busy }
        if let deletion = try store.deletions().first(where: { $0.documentID == documentID }) {
            // Use the same path validation as normal archive access.
            let job = DocumentImportJob(id: UUID(), documentID: documentID, title: "",
                storedFilename: deletion.storedFilename, replacesDocument: false)
            let url = try originalURL(for: job)
            if FileManager.default.fileExists(atPath: url.path) { try FileManager.default.removeItem(at: url) }
        }
        for job in try store.loadJobs() where job.documentID == documentID {
            try store.remove(job.id)
        }
        try store.saveDeletions(store.deletions().filter { $0.documentID != documentID })
    }

    func diagnostics() throws -> [ImportDiagnosticEvent] { try store.diagnostics() }

    private func process(_ job: inout DocumentImportJob, publisher: any ImportPublishing,
                         progress: Progress) async throws -> DocumentImportJob {
        if job.isPlainText { return try await processPlainText(&job, publisher: publisher, progress: progress) }
        let startedAt = Date()
        let source = try originalURL(for: job)
        // Backstop for every entry path: PDFKit never parses a stored
        // original past the engine's byte ceiling.
        try validateStoredOriginal(at: source)
        var pdf = PDFDocument(url: source)
        guard let pageCount = pdf?.pageCount else { throw ImportFailure.unsupported }
        guard pdf?.isLocked == false else { throw ImportFailure.locked }
        guard pageCount > 0 else { throw ImportFailure.empty }
        guard pageCount <= Self.maxPDFPages else { throw ImportFailure.oversized }
        guard job.pageCount == 0 || job.pageCount == pageCount else { throw ImportFailure.sourceChanged }
        job.pageCount = pageCount
        job.phase = .extracting
        job.errorCode = nil
        try store.save(job)
        await progress(job)

        var countedChunks = 0
        var countedTextPages = 0
        var countedTextBytes = 0
        // Reconcile checkpoints after a kill between page write and job metadata write.
        for page in 0..<job.processedPages {
            try Task.checkCancellation()
            let saved = try store.loadPage(page + 1, jobID: job.id)
            guard saved.chunks.enumerated().allSatisfy({ $0.element.ordinal == countedChunks + $0.offset }) else {
                throw ImportFailure.damagedCheckpoint
            }
            countedChunks += saved.chunks.count
            countedTextBytes += saved.chunks.reduce(0) { $0 + $1.body.utf8.count }
            if saved.hasText { countedTextPages += 1 }
        }
        guard countedChunks == job.chunkCount, countedTextPages == job.textPages,
              countedTextBytes == job.indexedTextBytes else {
            throw ImportFailure.damagedCheckpoint
        }

        for index in job.processedPages..<pageCount {
            try Task.checkCancellation()
            if ProcessInfo.processInfo.thermalState == .critical { throw ImportFailure.thermal }
            if index % 20 == 0 { try checkSpace(required: 32 * 1_024 * 1_024) }
            let checkpoint: ImportPageCheckpoint = try autoreleasepool {
                // PDFKit retains parsed pages. Reopen in bounded batches to release that cache.
                if index % 16 == 0 {
                    pdf = nil
                    pdf = PDFDocument(url: source)
                }
                guard let page = pdf?.page(at: index) else { throw ImportFailure.unsupported }
                let text = page.string ?? ""
                // Fail visibly on pathological pages instead of exhausting memory or truncating silently.
                guard text.utf8.count <= 4_000_000 else { throw ImportFailure.contentLimit }
                let chunks = DocumentImportService.chunks(onPage: text, pageNumber: index + 1,
                                                         startingOrdinal: job.chunkCount)
                return ImportPageCheckpoint(pageNumber: index + 1,
                    hasText: Self.hasReadableText(text), chunks: chunks)
            }
            let textBytes = checkpoint.chunks.reduce(0) { $0 + $1.body.utf8.count }
            guard job.indexedTextBytes + textBytes <= 16_000_000,
                  job.chunkCount + checkpoint.chunks.count <= 20_000 else { throw ImportFailure.contentLimit }
            try store.savePage(checkpoint, jobID: job.id)
            job.indexedTextBytes += textBytes
            job.processedPages = index + 1
            job.chunkCount += checkpoint.chunks.count
            if checkpoint.hasText { job.textPages += 1 }
            job.updatedAt = .now
            try store.save(job)
            if index % 5 == 0 || index + 1 == pageCount {
                await progress(job)
            }
        }
        pdf = nil
        try Task.checkCancellation()
        guard try ImportJobStore.fingerprint(source) == job.sourceHash else { throw ImportFailure.sourceChanged }
        job.phase = .publishing
        job.publicationStarted = true
        try store.save(job)
        store.record(.progress, job: job, elapsed: Date().timeIntervalSince(startedAt))
        await progress(job)
        if !job.publicationCommitted {
            try await publisher.publish(job, store: store)
            job.publicationCommitted = true
        }
        job.phase = .indexing
        try store.save(job)
        await progress(job)
        try await publisher.index(job, store: store)
        job.phase = job.chunkCount == 0 ? .reviewNeeded : .completed
        job.errorCode = nil
        job.updatedAt = .now
        try store.save(job)
        store.record(.completed, job: job, elapsed: Date().timeIntervalSince(startedAt))
        // Finished receipts retain the fingerprint for duplicate detection, not extracted content.
        try? store.prunePages(for: job)
        await progress(job)
        return job
    }

    private func processPlainText(_ job: inout DocumentImportJob, publisher: any ImportPublishing,
                                  progress: Progress) async throws -> DocumentImportJob {
        let startedAt = Date()
        let source = try originalURL(for: job)
        guard job.pageCount == 0, job.processedPages == 0, job.textPages == 0 else {
            throw ImportFailure.damagedCheckpoint
        }
        try Task.checkCancellation()
        if ProcessInfo.processInfo.thermalState == .critical { throw ImportFailure.thermal }
        try checkSpace(required: 32 * 1_024 * 1_024)
        job.phase = .extracting
        job.errorCode = nil
        try store.save(job)
        await progress(job)

        let chunks = try PlainTextImportAdapter.chunks(readPlainText(source))
        let textBytes = chunks.reduce(0) { $0 + $1.body.utf8.count }
        guard textBytes <= PlainTextImportAdapter.maxSourceBytes else { throw ImportFailure.contentLimit }
        try Task.checkCancellation()
        if store.hasPage(0, jobID: job.id) {
            let saved = try store.loadPage(0, jobID: job.id)
            guard saved.hasText, saved.chunks.count == chunks.count,
                  zip(saved.chunks, chunks).allSatisfy({ checkpoint, expected in
                      checkpoint.pageNumber == expected.pageNumber && checkpoint.ordinal == expected.ordinal
                          && (checkpoint.title.utf8.elementsEqual(expected.title.utf8)
                              || checkpoint.title.utf8.elementsEqual(
                                  PlainTextImportAdapter.legacyChunkTitle(for: expected).utf8))
                          && checkpoint.body.utf8.elementsEqual(expected.body.utf8)
                          && checkpoint.normalizedText.utf8.elementsEqual(expected.normalizedText.utf8)
                          && checkpoint.sourceLineStart == expected.sourceLineStart
                          && checkpoint.sourceLineEnd == expected.sourceLineEnd
                  }),
                  (job.chunkCount == 0 && job.indexedTextBytes == 0
                    && !job.publicationStarted && !job.publicationCommitted)
                    || (job.chunkCount == chunks.count && job.indexedTextBytes == textBytes) else {
                throw ImportFailure.damagedCheckpoint
            }
        } else {
            guard job.chunkCount == 0, job.indexedTextBytes == 0,
                  !job.publicationStarted, !job.publicationCommitted else {
                throw ImportFailure.damagedCheckpoint
            }
            try store.savePage(ImportPageCheckpoint(pageNumber: 0, hasText: true, chunks: chunks), jobID: job.id)
        }
        // A single line-addressed checkpoint is durable before its counters, allowing safe reconciliation.
        job.chunkCount = chunks.count
        job.indexedTextBytes = textBytes
        job.updatedAt = .now
        try store.save(job)
        try Task.checkCancellation()
        guard try ImportJobStore.fingerprint(source) == job.sourceHash else { throw ImportFailure.sourceChanged }
        job.phase = .publishing
        job.publicationStarted = true
        try store.save(job)
        store.record(.progress, job: job, elapsed: Date().timeIntervalSince(startedAt))
        await progress(job)
        try Task.checkCancellation()
        if !job.publicationCommitted {
            try await publisher.publish(job, store: store)
            job.publicationCommitted = true
        }
        job.phase = .indexing
        try store.save(job)
        await progress(job)
        try Task.checkCancellation()
        try await publisher.index(job, store: store)
        try Task.checkCancellation()
        job.phase = .completed
        job.errorCode = nil
        job.updatedAt = .now
        try store.save(job)
        store.record(.completed, job: job, elapsed: Date().timeIntervalSince(startedAt))
        try? store.prunePages(for: job)
        await progress(job)
        return job
    }

    private func readPlainText(_ source: URL) throws -> Data {
        let file = try FileHandle(forReadingFrom: source)
        defer { try? file.close() }
        var result = Data()
        while let bytes = try file.read(upToCount: 65_536), !bytes.isEmpty {
            try Task.checkCancellation()
            guard result.count + bytes.count <= PlainTextImportAdapter.maxSourceBytes else {
                throw ImportFailure.contentLimit
            }
            result.append(bytes)
        }
        return result
    }

    private func finishFailure(_ job: inout DocumentImportJob, error: Error, progress: Progress) async throws {
        let failure = error as? ImportFailure ?? (error is CancellationError ? (job.sourceCopied ? .interrupted : .missingSource) : .storage)
        job.phase = failure == .interrupted || failure == .thermal ? .paused : .failed
        job.errorCode = failure
        job.updatedAt = .now
        try store.save(job)
        store.record(.stopped, job: job)
        await progress(job)
    }

    private func copySource(_ source: URL, to destination: URL) throws {
        let sourceExtension = source.pathExtension.lowercased()
        guard ["pdf", "txt"].contains(sourceExtension),
              destination.pathExtension == sourceExtension else { throw ImportFailure.unsupported }
        let access = source.startAccessingSecurityScopedResource()
        defer { if access { source.stopAccessingSecurityScopedResource() } }
        var coordinatorError: NSError?
        var copyError: Error?
        NSFileCoordinator().coordinate(readingItemAt: source, options: [], error: &coordinatorError) { readable in
            do {
                let values = try readable.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
                guard values.isRegularFile == true, values.isSymbolicLink != true else { throw ImportFailure.unsupported }
                let size = Int64(values.fileSize ?? 0)
                guard size > 0 else { throw ImportFailure.empty }
                let limit = Self.sourceByteLimit(forExtension: sourceExtension)
                guard size <= limit else { throw ImportFailure.oversized }
                try checkSpace(required: size * 3 + 64 * 1_024 * 1_024)
                try Task.checkCancellation()
                try FileManager.default.createDirectory(at: originals, withIntermediateDirectories: true)
                let partial = destination.appendingPathExtension("partial")
                do {
                    try FileManager.default.copyItem(at: readable, to: partial)
                    // The size check above measured the source before
                    // copying; a source that grows during the copy must
                    // not land past the limit. Validate the staging
                    // file, which no longer changes, before it becomes
                    // the stored original.
                    try validateStoredOriginal(at: partial, limit: limit)
                    try FileManager.default.moveItem(at: partial, to: destination)
                } catch {
                    // A failed copy leaves no staging file behind: it
                    // would sit in stored documents unreferenced, and
                    // only discard() knew to remove it.
                    try? FileManager.default.removeItem(at: partial)
                    throw error
                }
            } catch { copyError = error }
        }
        if let error = copyError ?? coordinatorError { throw error }
        guard FileManager.default.fileExists(atPath: destination.path) else { throw ImportFailure.missingSource }
    }

    /// Whether extracted page text holds readable content. A scalar
    /// scan stopping at the first non-whitespace scalar, not a
    /// trimmed copy of a page that may run to the 4 MB ceiling: a
    /// trimmed form is empty exactly when every scalar is in the
    /// trim set, so the verdict is unchanged.
    nonisolated static func hasReadableText(_ text: String) -> Bool {
        text.unicodeScalars.contains {
            !CharacterSet.whitespacesAndNewlines.contains($0)
        }
    }

    private static func sourceByteLimit(forExtension fileExtension: String) -> Int64 {
        fileExtension == "txt" ? Int64(PlainTextImportAdapter.maxSourceBytes) : Int64(maxPDFBytes)
    }

    /// A stored original is bounded before anything reads it whole
    /// (fingerprint) or parses it (PDFKit): regular file, no symlink,
    /// non-empty, and within the byte ceiling for its kind. An
    /// unreadable size fails closed instead of skipping the check.
    private func validateStoredOriginal(at url: URL, limit: Int64? = nil) throws {
        let ceiling = limit ?? Self.sourceByteLimit(forExtension: url.pathExtension.lowercased())
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw ImportFailure.missingSource
        }
        let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        guard values.isRegularFile == true, values.isSymbolicLink != true,
              let size = values.fileSize else { throw ImportFailure.unsupported }
        guard size > 0 else { throw ImportFailure.empty }
        guard Int64(size) <= ceiling else { throw ImportFailure.oversized }
    }

    private func originalURL(for job: DocumentImportJob) throws -> URL {
        guard UUID(uuidString: String(job.storedFilename.dropLast(4))) != nil,
              (job.storedFilename.hasSuffix(".pdf") || job.storedFilename.hasSuffix(".txt")) else {
            throw ImportFailure.missingSource
        }
        let url = originals.appendingPathComponent(job.storedFilename)
        guard url.resolvingSymlinksInPath().deletingLastPathComponent().path == originals.resolvingSymlinksInPath().path else {
            throw ImportFailure.missingSource
        }
        return url
    }

    private func checkSpace(required: Int64) throws {
        let values = try store.root.resourceValues(forKeys: [.volumeAvailableCapacityKey])
        if let capacity = values.volumeAvailableCapacity, Int64(capacity) < required {
            throw ImportFailure.insufficientSpace
        }
    }
}
