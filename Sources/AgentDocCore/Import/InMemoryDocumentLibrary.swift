import Foundation

/// DTO-based document library with no persistence framework.
///
/// This replaces the product app's SwiftData-backed writer in the open
/// core: documents, chunks, and expression candidates are plain value
/// types held in memory, and the SQLite FTS index is updated alongside.
/// Apps that need durable storage implement `ImportPublishing` against
/// their own store and map between their records and these DTOs.
actor InMemoryDocumentLibrary: ImportPublishing {
    private let searchIndex: SQLiteDocumentSearchIndex
    private(set) var documentsByID: [UUID: UserDocument] = [:]
    private(set) var chunksByDocumentID: [UUID: [DocumentChunk]] = [:]
    private(set) var candidatesByDocumentID: [UUID: [ExpressionCandidate]] = [:]
    /// Publications that have been validated but not yet indexed.
    /// They stay invisible (the previous version, if any, remains the
    /// library's document) until `index` commits them together with
    /// the FTS write, so a failed index step cannot expose a document
    /// whose chunks were never indexed or strand the index rows of
    /// the version it replaced.
    private var pendingByDocumentID: [UUID: (document: UserDocument, chunks: [DocumentChunk])] = [:]

    init(searchIndex: SQLiteDocumentSearchIndex = .shared) {
        self.searchIndex = searchIndex
    }

    var documents: [UserDocument] {
        documentsByID.values.sorted { $0.addedAt < $1.addedAt }
    }

    var allChunks: [DocumentChunk] {
        chunksByDocumentID.values.flatMap { $0 }
    }

    var allCandidates: [ExpressionCandidate] {
        candidatesByDocumentID.values.flatMap { $0 }
    }

    // One actor read keeps documents, candidates and source rows consistent.
    func questionSnapshot() -> (chunks: [DocumentChunk], candidates: [ExpressionCandidate], count: Int) {
        (allChunks, allCandidates, documentsByID.count)
    }

    /// Directly registers an imported payload (used by the public facade).
    @discardableResult
    func register(
        document: UserDocument,
        chunks: [DocumentChunk]
    ) throws -> UserDocument {
        let candidates = Self.makeCandidates(
            documentID: document.id, title: document.title, chunks: chunks
        )
        // Index first: if the FTS write fails, the in-memory library
        // still holds the previous state (or nothing, for a new
        // document), so the caller can retry instead of seeing a
        // document whose chunks were never indexed. The dictionary
        // writes below cannot throw, and this actor method never
        // suspends, so memory and index change together.
        try searchIndex.replaceDocument(id: document.id, chunks: chunks)
        documentsByID[document.id] = document
        chunksByDocumentID[document.id] = chunks
        candidatesByDocumentID[document.id] = candidates
        pendingByDocumentID[document.id] = nil
        return document
    }

    func removeDocument(id: UUID) throws -> String? {
        let filename = documentsByID[id]?.storedFilename
        // Index first, as in register: a failed FTS delete leaves the
        // document in the library so removal can be retried, instead
        // of dropping it from memory while its index rows remain.
        try searchIndex.removeDocument(id: id)
        documentsByID[id] = nil
        chunksByDocumentID[id] = nil
        candidatesByDocumentID[id] = nil
        pendingByDocumentID[id] = nil
        return filename
    }

    func rebuildIndex() throws {
        try searchIndex.rebuild(with: allChunks)
    }

    // MARK: - ImportPublishing

    func publish(_ job: DocumentImportJob, store: ImportJobStore) throws {
        let documentID = job.documentID
        if job.replacesDocument && documentsByID[documentID] == nil {
            throw ImportFailure.missingSource
        }
        // A fresh publication supersedes any earlier unindexed one;
        // if this attempt fails validation, no stale pending copy is
        // left for a later index step to commit.
        pendingByDocumentID[documentID] = nil
        // The job title becomes the document and chunk title, so
        // it obeys the display rules even if the job was built or
        // checkpointed before the engine normalized it.
        let title = DocumentImportService.normalizedDocumentTitle(job.title)
        var chunks: [DocumentChunk] = []
        let checkpointNumbers = job.isPlainText ? [0] : Array(1...max(job.pageCount, 1))
        for number in checkpointNumbers {
            try Task.checkCancellation()
            let page = try store.loadPage(number, jobID: job.id)
            for chunk in page.chunks {
                guard chunk.ordinal == chunks.count else {
                    throw ImportFailure.damagedCheckpoint
                }
                chunks.append(DocumentChunk(
                    documentID: documentID,
                    documentTitle: title,
                    pageNumber: chunk.pageNumber,
                    ordinal: chunk.ordinal,
                    title: chunk.title,
                    body: chunk.body,
                    normalizedText: chunk.normalizedText,
                    sourceLineStart: chunk.sourceLineStart,
                    sourceLineEnd: chunk.sourceLineEnd
                ))
            }
        }
        guard chunks.count == job.chunkCount else {
            throw ImportFailure.damagedCheckpoint
        }
        var document = documentsByID[documentID] ?? UserDocument(
            id: documentID,
            title: title,
            categoryRaw: AgentDocDocumentCategory.other.rawValue,
            pageCount: job.pageCount,
            sourceFormat: job.isPlainText ? "TXT" : "PDF",
            processingStateRaw: DocumentProcessingState.structuring.rawValue,
            storedFilename: job.storedFilename,
            hasSearchableText: job.chunkCount > 0
        )
        document.title = title
        document.pageCount = job.pageCount
        document.sourceFormat = job.isPlainText ? "TXT" : "PDF"
        document.hasSearchableText = job.chunkCount > 0
        document.processingStateRaw = DocumentProcessingState.structuring.rawValue
        // Not yet the library's document: `index` makes it visible
        // only after the FTS write succeeds. Until then the previous
        // version (or absence) and its index rows stay in agreement,
        // and a failed index step can simply be retried.
        pendingByDocumentID[documentID] = (document: document, chunks: chunks)
    }

    func index(_ job: DocumentImportJob, store: ImportJobStore) throws {
        let documentID = job.documentID
        // Prefer the pending publication; without one (an index retry
        // after a successful commit) the library's current document
        // is re-indexed as before.
        let pending = pendingByDocumentID[documentID]
        guard var document = pending?.document ?? documentsByID[documentID] else {
            throw ImportFailure.missingSource
        }
        let chunks = (pending?.chunks ?? chunksByDocumentID[documentID] ?? [])
            .sorted { $0.ordinal < $1.ordinal }
        guard chunks.count == job.chunkCount else {
            throw ImportFailure.damagedCheckpoint
        }
        // Everything that cannot throw is prepared before the FTS
        // write, so memory and index change together after it. A
        // failed write leaves the previous document visible and the
        // pending publication intact for a retry.
        let title = DocumentImportService.normalizedDocumentTitle(job.title)
        let candidates = Self.makeCandidates(
            documentID: documentID, title: title, chunks: chunks
        )
        document.title = title
        document.processingStateRaw = job.chunkCount == 0
            ? DocumentProcessingState.reviewNeeded.rawValue
            : DocumentProcessingState.ready.rawValue
        try searchIndex.replaceDocument(id: documentID, chunks: chunks)
        documentsByID[documentID] = document
        chunksByDocumentID[documentID] = chunks
        candidatesByDocumentID[documentID] = candidates
        pendingByDocumentID[documentID] = nil
    }

    private static func makeCandidates(
        documentID: UUID,
        title: String,
        chunks: [DocumentChunk]
    ) -> [ExpressionCandidate] {
        ExpressionCandidateService.generate(from: chunks).map { candidate in
            ExpressionCandidate(
                documentID: documentID,
                documentTitle: title,
                expression: candidate.expression,
                normalizedExpression: candidate.normalizedExpression,
                kindRaw: candidate.kind.rawValue,
                frequency: candidate.frequency,
                examplePageNumber: candidate.examplePageNumber,
                exampleSnippet: candidate.exampleSnippet
            )
        }
    }
}
