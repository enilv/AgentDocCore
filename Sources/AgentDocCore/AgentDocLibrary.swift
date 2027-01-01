import Foundation
import PDFKit

/// Input limits enforced by the public `AgentDocLibrary` surface.
/// Oversized or empty input fails with `AgentDocLibraryError` before any
/// extraction, indexing, or search work starts.
public enum AgentDocLibraryLimits {
    /// Maximum PDF file size accepted by `importPDF(at:)` (100 MB).
    public static let maxPDFBytes = 100_000_000
    /// Maximum PDF page count accepted by `importPDF(at:)`.
    public static let maxPDFPages = 2_000
    /// Maximum UTF-8 text size accepted by `importText(title:text:)` (16 MB).
    public static let maxTextBytes = 16_000_000
    /// Maximum document title length, in characters, after trimming
    /// surrounding whitespace. The stored title is display-normalized:
    /// whitespace and control runs collapse to one space and
    /// bidirectional controls are dropped, so a title cannot carry
    /// blank padding or reorder how it renders; a text title with
    /// nothing readable left is rejected as empty. A PDF title comes
    /// from the filename, so instead of failing the import it is
    /// additionally truncated to this limit and replaced with a
    /// placeholder when nothing readable remains.
    public static let maxTitleCharacters = 200
    /// Maximum question length accepted by `ask(_:)`, in characters,
    /// after trimming surrounding whitespace. Only the trimmed
    /// question is rewritten, searched, and shown to a model backend.
    public static let maxQuestionCharacters = 2_000
}

/// Errors thrown by the public `AgentDocLibrary` surface for invalid input.
/// Import and storage failures keep their own localized descriptions.
public enum AgentDocLibraryError: LocalizedError, Equatable, Sendable {
    case emptyTitle
    case titleTooLong(limit: Int)
    case emptyText
    case textTooLarge(limitBytes: Int)
    case invalidTextContent
    case textContentLimit
    case emptyQuestion
    case questionTooLong(limit: Int)
    case pdfTooLarge(limitBytes: Int)
    case invalidPDF
    case lockedPDF
    case pdfTooManyPages(limit: Int)

    public var errorDescription: String? {
        switch self {
        case .emptyTitle: "문서 제목이 비어 있습니다."
        case .titleTooLong(let limit): "문서 제목은 \(limit)자까지 입력할 수 있습니다."
        case .emptyText: "가져올 텍스트가 비어 있습니다."
        case .textTooLarge(let limit): "텍스트는 \(limit / 1_000_000)MB까지 가져올 수 있습니다."
        case .invalidTextContent: "텍스트에 지원하지 않는 NUL 문자가 있습니다. 해당 문자를 제거한 뒤 다시 가져와 주세요."
        case .textContentLimit: "텍스트가 너무 많거나 한 줄이 너무 깁니다. 문서를 나눠서 추가해 주세요."
        case .emptyQuestion: "질문이 비어 있습니다."
        case .questionTooLong(let limit): "질문은 \(limit)자까지 입력할 수 있습니다."
        case .pdfTooLarge(let limit): "PDF는 \(limit / 1_000_000)MB까지 가져올 수 있습니다."
        case .invalidPDF: "PDF 파일을 읽을 수 없습니다. 손상되었거나 PDF가 아닌 파일입니다."
        case .lockedPDF: "암호로 잠긴 PDF는 가져올 수 없습니다."
        case .pdfTooManyPages(let limit): "PDF는 \(limit)페이지까지 가져올 수 있습니다."
        }
    }
}

/// Local document library. Use `askVerified(_:)` for factual answers.
///
/// ```swift
/// let library = AgentDocLibrary()
/// let document = try await library.importPDF(at: manualURL)
/// let result = try await library.askVerified("보증 기간은 몇 년인가요?")
/// if result.answer.evidenceDisposition == .factualAnswer {
///     print(result.answer.summary)
///     for citation in result.answer.factualCitations { print(citation.citation) }
/// } else {
///     print("Answer withheld", result.relatedCandidates.count)
/// }
/// try await library.removeDocument(id: document.id)
/// ```
///
/// Built-in backends operate locally. An available custom backend used by
/// `ask` can receive the question and source chunks. Only supply a backend
/// you trust to handle the imported documents.
@MainActor
public final class AgentDocLibrary {
    private let library: InMemoryDocumentLibrary
    private let persistentStore: PersistentDocumentStore?

    /// Opens the app's exclusive local library. Keep this instance alive while
    /// in use. A damaged catalog or changed original throws before publication.
    /// The regular initializer continues to create a session-only library.
    public static func openPersistent(
        backend: any IntelligenceBackend = RuleBasedIntelligenceBackend()
    ) async throws -> AgentDocLibrary {
        try Task.checkCancellation()
        let store = try PersistentDocumentStore()
        let instance = AgentDocLibrary(indexURL: store.indexURL, backend: backend,
            deleteStoredFile: DocumentImportService.deleteStoredFile, persistentStore: store)
        for document in try await store.restore(into: instance.library) {
            instance.retainForRemoval(document)
        }
        try Task.checkCancellation()
        return instance
    }

    private var removalGeneration = UUID()
    private var removals: [UUID: Task<Void, Error>] = [:]
    // A failed import or rollback can leave an unindexed private copy.
    // Retain deletion authority without publishing any searchable content.
    private struct RemovalRetry {
        let document: UserDocument
        let verificationError: AgentDocPersistenceError?
    }
    private var removalRetries: [UUID: RemovalRetry] = [:]
    private var importGeneration = UUID()
    private var catalogMutationsInFlight = 0
    private let index: SQLiteDocumentSearchIndex
    private let backend: any IntelligenceBackend
    private let deleteStoredFile: @Sendable (String) throws -> Void
    private let writeStoredText: @Sendable (String, Data) throws -> Void
    private let resolveRelatedOriginal: @Sendable (String) throws -> URL
    private let afterAliasVerification: (@MainActor @Sendable () async -> Void)?

    public convenience init(
        indexURL: URL? = nil,
        backend: any IntelligenceBackend = RuleBasedIntelligenceBackend()
    ) {
        self.init(
            indexURL: indexURL,
            backend: backend,
            deleteStoredFile: DocumentImportService.deleteStoredFile
        )
    }

    // Internal so tests can observe and fail stored-file writes and
    // deletion without touching the real imported-documents storage.
    init(
        indexURL: URL?,
        backend: any IntelligenceBackend,
        deleteStoredFile: @escaping @Sendable (String) throws -> Void,
        writeStoredText: @escaping @Sendable (String, Data) throws -> Void = {
            try DocumentImportService.writeStoredText($1, named: $0)
        },
        afterAliasVerification: (@MainActor @Sendable () async -> Void)? = nil,
        persistentStore: PersistentDocumentStore? = nil,
        resolveRelatedOriginal: @escaping @Sendable (String) throws -> URL = DocumentImportService.storedDocumentURL(named:)
    ) {
        self.persistentStore = persistentStore
        let index = persistentStore.map(SQLiteDocumentSearchIndex.init(persistentStore:))
            ?? SQLiteDocumentSearchIndex(databaseURL: indexURL)
        self.index = index
        self.library = InMemoryDocumentLibrary(searchIndex: index)
        self.backend = backend
        self.deleteStoredFile = deleteStoredFile
        self.writeStoredText = writeStoredText
        self.afterAliasVerification = afterAliasVerification
        self.resolveRelatedOriginal = resolveRelatedOriginal
    }

    public var documents: [UserDocument] {
        get async {
            let active = await library.documents
            guard !removalRetries.isEmpty else { return active }
            return documentsIncludingRetries(active).sorted { $0.addedAt < $1.addedAt }
        }
    }

    private func documentsIncludingRetries(_ active: [UserDocument]) -> [UserDocument] {
        guard !removalRetries.isEmpty else { return active }
        let ids = Set(active.map(\.id))
        return active + removalRetries.values.map(\.document).filter { !ids.contains($0.id) }
    }

    /// Imports a PDF with a text layer. The file is copied into the app's
    /// imported-documents storage, extracted, chunked, and indexed.
    @discardableResult
    public func importPDF(at url: URL) async throws -> UserDocument {
        try Task.checkCancellation()
        do {
            let id = UUID()
            let name = PersistentDocumentStore.filename(id, text: false)
            defer { persistentStore?.finishFailedCopyIfAbsent(name) }
            let payload = try DocumentImportService.importPDF(from: url, persistentID: persistentStore == nil ? nil : id,
                                                                persistentStore: persistentStore) {
                if let retry = persistentStore?.incompletePDF(id: id) { retainForRemoval(retry) }
            }
            return try await register(payload: payload, sourceFormat: "PDF", documentID: id)
        } catch let error as DocumentImportError {
            // Surface input problems as the public error type; storage and
            // access failures keep their existing descriptions.
            switch error {
            case .fileTooLarge:
                throw AgentDocLibraryError.pdfTooLarge(limitBytes: AgentDocLibraryLimits.maxPDFBytes)
            case .invalidPDF:
                throw AgentDocLibraryError.invalidPDF
            case .lockedPDF:
                throw AgentDocLibraryError.lockedPDF
            case .tooManyPages:
                throw AgentDocLibraryError.pdfTooManyPages(limit: AgentDocLibraryLimits.maxPDFPages)
            default:
                throw error
            }
        }
    }

    /// Imports plain text (for example a `.txt` file's contents).
    /// The text is stored as the document's original, like a copied
    /// PDF, so the stored filename, original-text lookup, and
    /// removal all refer to a file that exists.
    @discardableResult
    public func importText(title: String, text: String) async throws -> UserDocument {
        try Task.checkCancellation()
        // The cap is decided from a bounded prefix (see
        // `boundedTrimmed`): trimming and counting first copied and
        // walked a title of any length before the limit could
        // reject it.
        let trimmedTitle: String
        switch Self.boundedTrimmed(
            title, maxCharacters: AgentDocLibraryLimits.maxTitleCharacters
        ) {
        case .empty:
            throw AgentDocLibraryError.emptyTitle
        case .tooLong:
            throw AgentDocLibraryError.titleTooLong(
                limit: AgentDocLibraryLimits.maxTitleCharacters
            )
        case .value(let value):
            trimmedTitle = value
        }
        // Trimming alone left internal newlines, control runs, and
        // bidirectional controls in the stored title, where they
        // break list layouts and can spoof how the title renders —
        // the shapes PDF and chunk titles already normalize away.
        // The explicit title gets the same display normalization;
        // one made only of such controls has nothing readable to
        // store and is empty, not a blank-looking document. The
        // length limit above measured the trimmed title, and
        // collapsing/dropping cannot lengthen it past the limit.
        guard let normalizedTitle = DocumentImportService.displayTitle(
            trimmedTitle,
            maxCharacters: AgentDocLibraryLimits.maxTitleCharacters
        ) else { throw AgentDocLibraryError.emptyTitle }
        // Size first: trimming an oversized text to test emptiness
        // would copy it before the limit rejects it. The emptiness
        // scan stops at the first non-whitespace scalar and copies
        // nothing.
        guard text.utf8.count <= AgentDocLibraryLimits.maxTextBytes else {
            throw AgentDocLibraryError.textTooLarge(limitBytes: AgentDocLibraryLimits.maxTextBytes)
        }
        guard text.unicodeScalars.contains(where: {
            !CharacterSet.whitespacesAndNewlines.contains($0)
        }) else {
            throw AgentDocLibraryError.emptyText
        }
        let data = Data(text.utf8)
        let payloads: [ImportedDocumentChunkPayload]
        do {
            payloads = try PlainTextImportAdapter.chunks(data)
        } catch let failure as ImportFailure {
            // Content problems are invalid input, so they surface as
            // the public error type like the limit checks above: a
            // host app cannot switch on the internal ImportFailure
            // for a NUL character, an overlong line, or text with no
            // readable content. Storage failures keep their own
            // descriptions and are rethrown unchanged.
            switch failure {
            case .empty:
                throw AgentDocLibraryError.emptyText
            case .invalidTextContent, .invalidTextEncoding:
                throw AgentDocLibraryError.invalidTextContent
            case .contentLimit:
                throw AgentDocLibraryError.textContentLimit
            default:
                throw failure
            }
        }
        let documentID = UUID()
        let chunks = payloads.map { payload in
            DocumentChunk(
                documentID: documentID,
                documentTitle: normalizedTitle,
                pageNumber: payload.pageNumber,
                ordinal: payload.ordinal,
                title: payload.title,
                body: payload.body,
                normalizedText: payload.normalizedText,
                sourceLineStart: payload.sourceLineStart,
                sourceLineEnd: payload.sourceLineEnd
            )
        }
        let document = UserDocument(
            id: documentID,
            title: normalizedTitle,
            categoryRaw: AgentDocDocumentCategory.inferred(from: normalizedTitle).rawValue,
            pageCount: 0,
            sourceFormat: "TXT",
            processingStateRaw: chunks.isEmpty
                ? DocumentProcessingState.reviewNeeded.rawValue
                : DocumentProcessingState.ready.rawValue,
            storedFilename: persistentStore == nil ? documentID.uuidString + ".txt"
                : PersistentDocumentStore.filename(documentID, text: true),
            hasSearchableText: !chunks.isEmpty
        )
        // Store the original before registering, mirroring the PDF
        // copy: a document whose stored filename names no file
        // breaks original-text lookup and reports its original as
        // missing. If registering then fails, remove the stored
        // text so no unreferenced original is left behind.
        try Task.checkCancellation()
        try persistentStore?.beginCopy(document.storedFilename, contents: data)
        defer { persistentStore?.finishFailedCopyIfAbsent(document.storedFilename) }
        try writeStoredText(document.storedFilename, data)
        return try await registerCanonical(document: document, chunks: chunks)
    }

    /// Removes a document, its chunks and index rows, and its stored
    /// original file. Removing only the library entry would leave the
    /// copied PDF on disk after the user asked for the document to be
    /// gone. If deleting the stored file fails, removal can be retried.
    /// Persistent entries whose originals cannot be verified remain listed
    /// but are excluded from search until a successful reopen.
    /// Overlapping requests for the same ID share the outcome, including
    /// any error deleting the original. Unknown IDs leave the index alone.
    public func removeDocument(id: UUID) async throws {
        if let pending = removals[id] { return try await pending.value }
        // Install before the first actor hop. While file removal or rollback
        // is pending, the document can temporarily be absent from memory.
        let pending = Task { @MainActor in
            defer { removals[id] = nil }
            try await removeOwnedDocument(id: id)
        }
        removals[id] = pending
        try await pending.value
    }

    private func removeOwnedDocument(id: UUID) async throws {
        if let retry = removalRetries[id] {
            try deleteOriginal(retry.document)
            removalRetries[id] = nil
            removalGeneration = UUID()
            return
        }
        // Other facades can use the same on-disk index. A caller-supplied
        // ID alone is never authority to delete another facade's index rows.
        guard let snapshot = await library.documentsByID[id] else { return }
        catalogMutationsInFlight += 1
        defer { catalogMutationsInFlight -= 1 }
        let snapshotChunks = await library.chunksByDocumentID[id] ?? []
        guard let filename = try await library.removeDocument(id: id) else { return }
        // The shared ranking cache contains literal source text. Do not
        // wait for the next search to evict a removed document.
        DocumentSearchService.clearCachedCorpus()
        // Main-actor questions may be suspended in a backend. Retire
        // their snapshots before the next suspension, even on rollback.
        removalGeneration = UUID()
        // Another document referencing the same stored file (the
        // facade generates unique names, but a restored library may
        // not) keeps its original.
        let stillReferenced = await library.documents
            .contains { $0.storedFilename == filename }
        guard !stillReferenced else { return }
        do {
            try deleteOriginal(snapshot)
        } catch let deletionError {
            // A failed deletion does not prove that the original still backs
            // this snapshot. Do not republish stale text as related results.
            if let persistentStore {
                do { try await persistentStore.verifyCitation(snapshot) }
                catch {
                    retainForRemoval(snapshot, verificationError: error as? AgentDocPersistenceError ?? .unsafeStorage)
                    throw deletionError
                }
            }
            do {
                try await library.register(document: snapshot, chunks: snapshotChunks)
            } catch {
                retainForRemoval(snapshot)
            }
            throw deletionError
        }
    }

    private func deleteOriginal(_ document: UserDocument) throws {
        if let persistentStore { try persistentStore.delete(document) }
        else { try deleteStoredFile(document.storedFilename) }
    }

    private func retainForRemoval(_ document: UserDocument, verificationError: AgentDocPersistenceError? = nil) {
        var retry = document
        retry.hasSearchableText = false
        retry.processingStateRaw = DocumentProcessingState.reviewNeeded.rawValue
        retry.note = verificationError == nil
            ? "검색할 수 없는 사본이 남았습니다. 앱을 종료하기 전에 삭제를 다시 시도하세요."
            : "저장된 원본을 확인할 수 없어 검색에서 제외했습니다. 원본과 문서 기록을 확인한 뒤 보관함을 다시 여세요."
        removalRetries[document.id] = RemovalRetry(document: retry, verificationError: verificationError)
        removalGeneration = UUID()
    }

    /// Reopens the stored location of a previously returned related passage.
    /// Checks current chunk identity and byte-exact indexed text in the original
    /// physical PDF page or TXT line range. It does not establish the requested
    /// fact or produce answer citations. Persistent mode also checks the
    /// complete copy against the saved digest before inspecting the passage.
    /// Returns nil when the candidate no longer belongs to this library or the
    /// original passage cannot be matched. Cancellation is propagated.
    public func inspectRelatedCandidate(_ candidate: RelatedDocumentCandidate) async throws -> RelatedSourceInspection? {
        let hit = candidate.result.chunk
        let generation = removalGeneration
        let snapshot = await library.relatedCandidateSnapshot(hit)
        try Task.checkCancellation()
        guard generation == removalGeneration else { throw CancellationError() }
        guard let (document, chunk) = snapshot else { return nil }
        let url: URL
        do { url = try resolveRelatedOriginal(document.storedFilename) }
        catch {
            try Task.checkCancellation()
            return nil
        }
        let worker = Task.detached(priority: .userInitiated) { [persistentStore] in
            let bytes = try persistentStore?.verifiedOriginal(document, chunkID: chunk.id)
            return try RelatedCandidateInspection.inspect(chunk: chunk, document: document, at: url, verifiedBytes: bytes)
        }
        let inspected: RelatedSourceInspection?
        do {
            inspected = try await withTaskCancellationHandler { try await worker.value } onCancel: { worker.cancel() }
        } catch {
            try Task.checkCancellation()
            guard generation == removalGeneration else { throw CancellationError() }
            return nil
        }
        try Task.checkCancellation()
        guard generation == removalGeneration else { throw CancellationError() }
        return inspected
    }

    /// Previews one normal, unrotated original PDF page for explicit source
    /// inspection; neither the bitmap nor selections are stored.
    public func previewPDFPage(documentID: UUID, pageNumber: Int) async throws -> PDFPageInspectionPreview? {
        try await withOriginalPDFPage(documentID: documentID, pageNumber: pageNumber) { page, _ in
            PDFPageInspectionPreview.render(page)
        }
    }

    /// Checks a single explicitly selected text-layer PDF table cell in
    /// the original stored page. This does not infer a table from a query,
    /// change the index, or fall back to OCR on unsupported geometry.
    public func inspectPDFTableCell(
        documentID: UUID, pageNumber: Int, request: PDFTableCellRequest
    ) async throws -> PDFTableCellEvidence? {
        try await withOriginalPDFPage(documentID: documentID, pageNumber: pageNumber) { page, source in
            try PDFTableCellGeometry.inspect(page: page, source: source, request: request)
        }
    }

    /// Verifies two explicitly labeled date roles on one original PDF
    /// row. This is an inspection operation, not an automatic Ask answer.
    public func inspectPDFEventDateRow(
        documentID: UUID, pageNumber: Int, request: PDFEventDateRowRequest
    ) async throws -> PDFEventDateRowEvidence? {
        try await withOriginalPDFPage(documentID: documentID, pageNumber: pageNumber) { page, source in
            try PDFTableCellGeometry.inspectEventDateRow(page: page, source: source, request: request)
        }
    }

    /// Finds likely original PDF table pages in caller-selected documents.
    /// Missing IDs, PDFs outside the remaining chunk budget, and persistent
    /// copies that cannot be verified are skipped and
    /// reported through `wasLimited`. Other selected documents remain eligible.
    /// Use the manual original-cell API for the number and unit. No Ask
    /// rewrite, ranking or answer path calls this explicit operation.
    public func findOriginalPDFTablePages(
        documentIDs: [UUID], rowHeader: String?, columnHeaders: [String], rowLabel: String
    ) async throws -> PDFTablePageCandidateReport {
        let limits = IndexedTablePageShortlist.self
        let empty = PDFTablePageCandidateReport(candidates: [], indexedHintPages: 0,
                                                originalPagesChecked: 0, wasLimited: false)
        guard (1...limits.maxDocuments).contains(documentIDs.count), Set(documentIDs).count == documentIDs.count,
              let request = IndexedTablePageShortlist.Request(rowHeader: rowHeader, columns: columnHeaders, row: rowLabel) else { return empty }
        let generation = removalGeneration
        let snapshot = await library.indexedPDFTableSnapshot(documentIDs, maximumChunks: limits.maxIndexedChunks)
        var hints: [(source: UserDocument, page: Int, score: Int, occurrence: Int, inputOrder: Int)] = []
        var limitedMetadata = snapshot.wasLimited
        for (order, entry) in snapshot.entries.enumerated() {
            try Task.checkCancellation()
            let (document, chunks) = entry
            let pages = Dictionary(grouping: chunks.filter { (1...max(document.pageCount, 1)).contains($0.pageNumber) },
                                   by: \.pageNumber)
            // For equal scores give each selected edition one chance before
            // a repeated form can consume the read or presentation budget.
            var occurrences = [Int: Int]()
            for (i, entry) in pages.sorted(by: { $0.key < $1.key }).enumerated() {
                if i.isMultiple(of: 32) { try Task.checkCancellation() }
                let (page, parts) = entry
                let text = parts.sorted(by: { $0.ordinal < $1.ordinal }).map(\.body)
                let hint = request.hints(in: text)
                limitedMetadata = limitedMetadata || hint.exceeded
                if let score = hint.score {
                    hints.append((document, page, score, occurrences[score, default: 0], order))
                    occurrences[score, default: 0] += 1
                }
            }
        }
        hints.sort {
            if $0.score != $1.score { return $0.score > $1.score }
            if $0.occurrence != $1.occurrence { return $0.occurrence < $1.occurrence }
            if $0.inputOrder != $1.inputOrder { return $0.inputOrder < $1.inputOrder }
            return $0.page < $1.page
        }
        // One native load per selected document, and only for its indexed
        // shortlist. This explicit path does not open every page/document.
        var shortlisted: [UUID: [Int]] = [:]
        var ordered: [(source: UserDocument, page: Int)] = []
        for entry in hints where ordered.count < limits.maxSourceReads {
            guard (shortlisted[entry.source.id]?.count ?? 0) < limits.maxPerDocument else { continue }
            shortlisted[entry.source.id, default: []].append(entry.page)
            ordered.append((entry.source, entry.page))
        }
        var checked = [UUID: PersistentDocumentStore.VerifiedOriginal]()
        var passed = [UUID: Set<Int>]()
        var opened = Set<UUID>()
        var examined = 0
        for entry in ordered where opened.insert(entry.source.id).inserted {
            try Task.checkCancellation()
            guard let pageNumbers = shortlisted[entry.source.id], let initial = pageNumbers.first else { continue }
            let source = OriginalPDFRequest(document: entry.source, pageNumber: initial)
            let worker = Task<(PreparedOriginalPDF, PersistentDocumentStore.VerifiedOriginal?), Error>.detached(priority: .userInitiated) { [persistentStore] in
                try Task.checkCancellation()
                if let persistentStore {
                    let snapshot = try persistentStore.verifiedSnapshot(entry.source)
                    return (try OriginalPDFService.loadVerified(snapshot.data, pageNumber: initial), snapshot.original)
                }
                return (try OriginalPDFService.loadStored(source), nil)
            }
            let prepared: PreparedOriginalPDF
            do {
                (prepared, checked[entry.source.id]) = try await withTaskCancellationHandler { try await worker.value } onCancel: { worker.cancel() }
            } catch {
                try Task.checkCancellation()
                guard generation == removalGeneration else { throw CancellationError() }
                continue
            }
            try Task.checkCancellation()
            guard generation == removalGeneration else { throw CancellationError() }
            guard let pdf = prepared.takeDocument() else { continue }
            for number in pageNumbers {
                guard let page = pdf.page(at: number - 1) else { continue }
                examined += 1
                if try PDFTableCellGeometry.isTablePageCandidate(page, request: request) {
                    passed[entry.source.id, default: []].insert(number)
                }
            }
        }
        try Task.checkCancellation()
        guard generation == removalGeneration else { throw CancellationError() }
        // A previously checked PDF can change while the next one is read.
        if let persistentStore {
            for (id, original) in checked where !persistentStore.stillCurrent(original) {
                passed[id] = nil
                limitedMetadata = true
            }
        }
        let admitted = ordered.filter { passed[$0.source.id]?.contains($0.page) == true }
        return PDFTablePageCandidateReport(candidates: admitted.prefix(limits.maxReturned).map {
            PDFTablePageCandidate(documentID: $0.source.id, pageNumber: $0.page)
        }, indexedHintPages: hints.count, originalPagesChecked: examined,
           wasLimited: limitedMetadata || ordered.count < hints.count || examined < ordered.count || admitted.count > limits.maxReturned)
    }

    private func withOriginalPDFPage<Result>(
        documentID: UUID, pageNumber: Int,
        _ read: (PDFPage, OriginalPDFRequest) throws -> Result?
    ) async throws -> Result? {
        guard pageNumber > 0 else { return nil }
        let generation = removalGeneration
        guard let document = await library.documents.first(where: { $0.id == documentID }),
              !document.isPlainText else { return nil }
        let source = OriginalPDFRequest(document: document, pageNumber: pageNumber)
        let worker = Task.detached(priority: .userInitiated) { [persistentStore] in
            // Inspect the exact original bytes checked against the persistent
            // edition before PDFKit parses them, including reads returning nil.
            // The final citation check still guards changes during inspection.
            if let persistentStore {
                let bytes = try persistentStore.verifiedOriginal(document)
                return try OriginalPDFService.loadVerified(bytes, pageNumber: pageNumber)
            }
            return try OriginalPDFService.loadStored(source)
        }
        let original = try await withTaskCancellationHandler {
            try await worker.value
        } onCancel: { worker.cancel() }
        try Task.checkCancellation()
        guard generation == removalGeneration else { throw CancellationError() }
        guard let page = original.takeDocument()?.page(at: original.pageIndex) else { return nil }
        let result = try read(page, source)
        if result != nil, let persistentStore {
            try await persistentStore.verifyCitation(document)
            try Task.checkCancellation()
            guard generation == removalGeneration else { throw CancellationError() }
        }
        return result
    }

    /// Evaluates a local candidate-ranking experiment without creating an answer,
    /// changing normal ranking, writing vectors, or downloading an external model.
    /// The default uses only the existing lexical ranker; Apple vectors are explicit opt-in.
    public func evaluateRetrievalShadow(
        _ question: String, mode: ShadowRetrievalMode = .lexicalOnly
    ) async throws -> ShadowRetrievalResult {
        let trimmed: String
        switch Self.boundedTrimmed(question, maxCharacters: AgentDocLibraryLimits.maxQuestionCharacters) {
        case .empty: throw AgentDocLibraryError.emptyQuestion
        case .tooLong: throw AgentDocLibraryError.questionTooLong(limit: AgentDocLibraryLimits.maxQuestionCharacters)
        case .value(let value):
            try Self.requireQuestionContent(value)
            trimmed = value
        }
        let generation = removalGeneration
        let imports = importGeneration
        let snapshot = await library.questionSnapshot()
        try checkQuestionSnapshot(imports: imports, removals: generation)
        let id: UUID?
        let query: String
        switch ExplicitDocumentScope.select(trimmed, documents: documentsIncludingRetries(snapshot.documents)) {
        case .unscoped: (id, query) = (nil, trimmed)
        case .document(let documentID, let request):
            try Self.requireQuestionContent(request)
            (id, query) = (documentID, request)
        case .unresolved:
            return ShadowRetrievalResult(state: .lexicalOnly, lexical: [], semantic: [], fused: [])
        }
        let chunks = snapshot.chunks.filter { id == nil || $0.documentID == id }
        let candidates = snapshot.candidates.filter { id == nil || $0.documentID == id }
        let rewrite = QuestionIntentRewriteService.rewrite(query: query, expressionCandidates: candidates,
                                                            documentIDs: Set(chunks.map(\.documentID)))
        let lexical = index.search(rewrite: rewrite, in: chunks, limit: ShadowRetrieval.maxRankingCount)
            .map { ShadowRetrievalReference($0.chunk) }
        let report: ShadowRetrievalResult
        switch mode {
        case .lexicalOnly:
            report = try ShadowRetrieval.evaluate(query: query, chunks: chunks, lexical: lexical, requested: false, provider: nil)
        case .appleSentenceEmbedding(let language):
            let provider = chunks.isEmpty || chunks.count > ShadowRetrieval.maxEmbeddedChunks ? nil :
                ShadowRetrieval.Provider.apple(language)
            report = try ShadowRetrieval.evaluate(query: query, chunks: chunks, lexical: lexical, requested: true, provider: provider)
        }
        guard persistentStore != nil else { return report }
        let owners = Set((report.lexical + report.semantic + report.fused).map(\.documentID))
        var checked = [UUID: PersistentDocumentStore.VerifiedOriginal]()
        let excluded = try await invalidOwners(owners, documents: snapshot.documents, required: [], checked: &checked)
        try checkQuestionSnapshot(imports: imports, removals: generation)
        return ShadowRetrievalResult(state: report.state,
            lexical: report.lexical.filter { !excluded.contains($0.documentID) },
            semantic: report.semantic.filter { !excluded.contains($0.documentID) },
            fused: report.fused.filter { !excluded.contains($0.documentID) })
    }

    // Hash each returned owner once. A broken navigation candidate can be
    // omitted, but a broken factual citation must still fail the entire ask.
    private func invalidOwners(_ owners: Set<UUID>, documents: [UserDocument],
                               required: Set<UUID>,
                               checked: inout [UUID: PersistentDocumentStore.VerifiedOriginal]) async throws -> Set<UUID> {
        guard let persistentStore else { return [] }
        let imports = importGeneration
        let removals = removalGeneration
        var excluded = owners
        for document in documents where owners.contains(document.id) {
            do {
                checked[document.id] = try await persistentStore.verifyCitation(document)
                excluded.remove(document.id)
            } catch {
                try checkQuestionSnapshot(imports: imports, removals: removals)
                if required.contains(document.id) { throw error }
                continue
            }
            try checkQuestionSnapshot(imports: imports, removals: removals)
        }
        // Earlier files may have moved while a later checksum suspended.
        // Recheck all bindings, including survivors of the initial shortlist.
        for (id, original) in checked where !persistentStore.stillCurrent(original) {
            if required.contains(id) { throw AgentDocPersistenceError.originalMismatch }
            excluded.insert(id)
        }
        return excluded
    }

    /// Compatibility query using the configured backend. A raw summary can
    /// be a related excerpt. Check `evidenceDisposition` before displaying
    /// a fact, or use `askVerified(_:)` for the built-in verification path.
    /// - Throws: `CancellationError` if cancelled, if the catalog changes
    ///   while waiting, or if a write is still in progress at a snapshot
    ///   check. Ask again against the updated library.
    /// - Throws: `AgentDocLibraryError.emptyQuestion` for a blank question,
    ///   or `.questionTooLong` past `AgentDocLibraryLimits.maxQuestionCharacters`.
    public func ask(_ question: String) async throws -> DocumentQuestionResult {
        try await ask(question, using: backend)
    }

    /// Uses the selected backend for this question on the same document library.
    public func ask(_ question: String, using backend: any IntelligenceBackend) async throws -> DocumentQuestionResult {
        try await ask(question, using: backend, verifiedOnly: false)
    }

    /// Returns an original-evidence answer or separately ranked related
    /// candidates. Does not send the question or documents to a custom backend.
    /// - Throws: `AgentDocLibraryError.emptyQuestion` when only whitespace,
    ///   controls, formatting or default-ignorable scalars remain, including
    ///   after a recognized document selector is removed.
    /// - Throws: `CancellationError` if the catalog changes while waiting
    ///   or a write is still in progress at a snapshot check.
    public func askVerified(_ question: String) async throws -> DocumentQuestionResult {
        try await ask(question, using: RuleBasedIntelligenceBackend(), verifiedOnly: true)
    }

    // Host evaluation observes reason codes only, never source content.
    func measureVerified(_ question: String, observe: @escaping @MainActor (ClaimDecision) -> Void) async throws -> DocumentQuestionResult {
        try await ask(question, using: RuleBasedIntelligenceBackend(), verifiedOnly: true, observe: observe)
    }

    private func ask(_ question: String, using backend: any IntelligenceBackend,
                     verifiedOnly: Bool, observe: (@MainActor (ClaimDecision) -> Void)? = nil) async throws -> DocumentQuestionResult {
        // As with the title above, the cap is decided from a
        // bounded prefix, not by trimming and counting a question
        // of any length first.
        let trimmed: String
        switch Self.boundedTrimmed(
            question, maxCharacters: AgentDocLibraryLimits.maxQuestionCharacters
        ) {
        case .empty:
            throw AgentDocLibraryError.emptyQuestion
        case .tooLong:
            throw AgentDocLibraryError.questionTooLong(
                limit: AgentDocLibraryLimits.maxQuestionCharacters
            )
        case .value(let value):
            try Self.requireQuestionContent(value)
            trimmed = value
        }
        let generation = removalGeneration
        let imports = importGeneration
        func checkCurrent() throws {
            try checkQuestionSnapshot(imports: imports, removals: generation)
        }
        try checkCurrent()
        let snapshot = await library.questionSnapshot()
        try checkCurrent()
        let scopedID: UUID?
        let request: String
        switch ExplicitDocumentScope.select(trimmed, documents: documentsIncludingRetries(snapshot.documents)) {
        case .unscoped:
            (scopedID, request) = (nil, trimmed)
        case .document(let id, let question):
            if let retry = removalRetries[id] {
                if let error = retry.verificationError { throw error }
                return DocumentQuestionResult(rewrite: QuestionIntentRewriteService.rewrite(query: trimmed), results: [],
                                              answer: Self.scopedRefusal())
            }
            // A visible filename can mask an otherwise empty request.
            try Self.requireQuestionContent(question)
            (scopedID, request) = (id, question)
        case .unresolved(let reason):
            return DocumentQuestionResult(rewrite: QuestionIntentRewriteService.rewrite(query: trimmed), results: [],
                                          answer: Self.scopedRefusal(reason))
        }
        let chunks = scopedID.map { id in snapshot.chunks.filter { $0.documentID == id } } ?? snapshot.chunks
        let candidates = scopedID.map { id in snapshot.candidates.filter { $0.documentID == id } } ?? snapshot.candidates
        let documentIDs = scopedID.map { Set([$0]) } ?? Set(chunks.map(\.documentID))
        // A backend that reports unavailable must never receive the question
        // or document context. Its availability check can suspend, so keep the
        // same lifetime guard used after rewriting.
        let available = await backend.isAvailable
        try checkCurrent()
        var activeBackend: any IntelligenceBackend = available ? backend : RuleBasedIntelligenceBackend()
        var rewrite = await activeBackend.rewrite(query: request, expressionCandidates: candidates, documentIDs: documentIDs)
        try checkCurrent()
        if !(activeBackend is RuleBasedIntelligenceBackend) {
            let stillAvailable = await activeBackend.isAvailable
            try checkCurrent()
            if !stillAvailable {
                // Do not pass a custom rewrite into rule-based answer
                // admission. Recompute the retrieval hint before searching.
                activeBackend = RuleBasedIntelligenceBackend()
                rewrite = await activeBackend.rewrite(query: request, expressionCandidates: candidates, documentIDs: documentIDs)
                try checkCurrent()
            }
        }
        let report = ReportEvidence(request)
        // Keep a bounded reserve for navigation only. Never feed extra hits to the answer backend.
        var warnings = Set<DocumentSearchWarning>()
        let ranked = index.search(rewrite: rewrite, in: chunks, limit: report == nil && persistentStore == nil ? 5 : 24) {
            warnings.insert($0)
        }
        let pool = report == nil ? Array(ranked.prefix(5)) : ranked
        var results = report?.ranked(pool, sourceChunks: chunks) ?? pool
        if let diameter = ExplicitDiameterEvidence(request), !results.isEmpty {
            // Bounded second chance within already retrieved documents. A
            // subject/attribute phrase can retrieve the literal assertion even
            // when an ordinary natural query ranks same-unit distractors first.
            let documents = Set(results.map(\.chunk.documentID))
            let scopedChunks = chunks.filter { documents.contains($0.documentID) }
            let known = Set(results.map(\.chunk.id))
            let hint = QuestionIntentRewriteService.rewrite(query: diameter.retrievalQuery)
            results += index.search(rewrite: hint, in: scopedChunks, limit: 4) { warnings.insert($0) }
                .filter { !known.contains($0.chunk.id) }
        }
        let passage = verifiedOnly ? ScopedPassageEvidence(request)?.answer(
            documents: snapshot.documents, scopedID: scopedID, chunks: chunks, results: &results
        ) : nil
        if scopedID != nil && results.isEmpty {
            return DocumentQuestionResult(rewrite: rewrite, results: [], answer: Self.scopedRefusal(), searchWarnings: warnings)
        }
        let count = scopedID == nil ? snapshot.documents.count : 1
        var proposed: GroundedAnswer
        if let passage {
            proposed = passage
        } else if verifiedOnly, count == 1, activeBackend is RuleBasedIntelligenceBackend,
           let page = AnnotatedPageEvidence(request),
           snapshot.documents.contains(where: { $0.id == chunks.first?.documentID && $0.sourceFormat == "PDF" }),
           let answer = page.answer(originals: chunks, results: &results) {
            proposed = answer
        } else if verifiedOnly, let revision = LiteralPropositionEvidence.revisionAnswer(
            request, ranked: results, originals: chunks
        ) {
            proposed = revision
        } else if let rules = activeBackend as? RuleBasedIntelligenceBackend {
            let requested = rewrite.originalQuery == request ? rewrite.requestQuery : request
            var alias: VerifiedIndexedAliasCandidate?
            if let candidate = GroundedAnswerService.indexedAliasCandidate(query: requested, results: results, publications: snapshot.aliases) {
                try checkCurrent()
                alias = await library.verifyCurrentAlias(candidate)
                if let afterAliasVerification { await afterAliasVerification() }
                try checkCurrent()
            }
            // No suspension remains after the final version comparison.
            proposed = rules.answerFromVerifiedSnapshot(query: request, rewrite: rewrite, results: results,
                                                        documentCount: count, sourceChunks: chunks, alias: alias,
                                                        verifiedOnly: verifiedOnly)
        } else {
            proposed = await activeBackend.answer(query: request, rewrite: rewrite, results: results,
                                            documentCount: count, sourceChunks: chunks)
        }
        try checkCurrent()
        if verifiedOnly, let measure = MeasureComparison(request) {
            proposed = Self.scopedRefusal("기간과 단위가 일치하는 원문을 확인하지 못했습니다.")
            if let parts = measure.candidate(chunks), let hit = parts.first {
                let verified = try await withOriginalPDFPage(documentID: hit.documentID, pageNumber: hit.pageNumber) { page, _ in
                    measure.verify(page, parts: parts)
                }
                try checkCurrent()
                if let verified, let answer = MatrixEvidence.publish(verified, parts, results: &results).1 {
                    proposed = answer
                    observe?(.bound)
                } else { observe?(.unitOrRelation) }
            } else { observe?(.missingPeriodOrSubject) }
        } else if verifiedOnly, let period = GroupedPeriodEvidence(request) {
            proposed = Self.scopedRefusal("기간과 항목이 일치하는 집계표를 확인하지 못했습니다.")
            if let choice = period.select(chunks), let hit = choice.parts.first {
                let valid = try await withOriginalPDFPage(documentID: hit.documentID, pageNumber: hit.pageNumber) { page, _ in
                    GroupedPeriodEvidence.verify(choice, page: page) ? true : nil
                }
                try checkCurrent()
                if valid == true, let answer = MatrixEvidence.publish(choice.summary, choice.parts, results: &results).1 {
                    proposed = answer
                    observe?(.bound)
                } else { observe?(.unitOrRelation) }
            } else { observe?(.missingPeriodOrSubject) }
        } else if verifiedOnly, let series = AnnualUsageEvidence(request) {
            let decision: ClaimDecision
            let answer: GroundedAnswer?
            switch series.select(chunks) {
            case .refuse(let reason):
                (decision, answer) = (reason, nil)
            case .text(let summary, let evidence):
                (decision, answer) = MatrixEvidence.publish(summary, evidence, results: &results)
            case .printed(let grid):
                let hit = grid.parts[0]
                let verified = try await withOriginalPDFPage(documentID: hit.documentID, pageNumber: hit.pageNumber) { page, source in
                    try PDFTableCellGeometry.annualSummary(grid, on: page, source: source)
                }
                try checkCurrent()
                if let verified {
                    (decision, answer) = MatrixEvidence.publish(verified.0, verified.1, results: &results)
                } else {
                    (decision, answer) = (.unitOrRelation, nil)
                }
            }
            proposed = answer ?? Self.scopedRefusal("연도와 단위가 일치하는 표를 확인하지 못했습니다.")
            observe?(decision)
        } else if verifiedOnly, let table = MatrixEvidence(request) {
            let (decision, answer) = table.resolve(chunks, results: &results)
            proposed = answer ?? Self.scopedRefusal("표의 행과 열, 단위 또는 예외 조건을 확인하지 못했습니다.")
            observe?(decision)
        } else if verifiedOnly, let claim = DatedClaim(request) {
            if let candidates = claim.retrieve(chunks) {
                let (decision, answer) = claim.verify(candidates, originals: chunks)
                // Check both date orders even if the older literal path
                // already found one of the conflicting declarations.
                if decision == .multipleValues || decision == .conditional {
                    proposed = Self.scopedRefusal("같은 시점의 수치가 겹치거나 예외 조건을 확인해야 합니다.")
                }
                if proposed.state == .insufficientEvidence {
                    let promoted = candidates.prefix(5).map {
                        DocumentSearchResult(chunk: $0.chunk, score: $0.score, matchedTerms: [], sourceLabel: "Dated passage")
                    }
                    let promotedIDs = Set(promoted.map(\.chunk.id))
                    results = Array((promoted + results.filter { !promotedIDs.contains($0.chunk.id) }).prefix(5))
                    if let answer, let id = answer.factualCitations.first?.sourceChunkID, promotedIDs.contains(id) {
                        proposed = answer
                    }
                }
                observe?(decision)
            } else { observe?(.scanLimit) }
        } else if verifiedOnly && proposed.state == .insufficientEvidence { observe?(.unsupported) }
        let presented: GroundedAnswer
        if verifiedOnly, proposed.evidenceDisposition != .factualAnswer, proposed.state != .noDocuments {
            // Even evidence conflict/context diagnostics belong in the
            // separate search lane in verified mode, not in answer.snippets.
            var refusal = GroundedAnswer(state: .insufficientEvidence,
                title: proposed.state == .insufficientEvidence ? proposed.title : "검증된 근거 없음",
                summary: proposed.state == .insufficientEvidence ? proposed.summary : "원문에서 질문에 답할 근거를 확인하지 못했어요.",
                highlights: [], snippets: [], confidenceLabel: "근거 부족", sourceCount: 0,
                footerNote: "관련 원문은 답변과 분리된 검색 결과에서 확인할 수 있어요.")
            refusal.withheldRelatedCandidate = !results.isEmpty
            presented = refusal
        } else {
            presented = proposed
        }
        let answer: GroundedAnswer
        if scopedID != nil {
            let citations = Dictionary(chunks.map { ($0.id, $0.citation) }, uniquingKeysWith: { first, _ in first })
            let inScope = presented.snippets.allSatisfy { snippet in
                guard let id = snippet.sourceChunkID else { return false }
                return citations[id] == snippet.citation
            }
            // A backend may return multiple alternatives (or a missing
            // source ID). Reject the whole response rather than leaving
            // an unverified title, summary or alternative behind.
            answer = inScope && (presented.state != .grounded || !presented.snippets.isEmpty)
                ? presented : Self.scopedRefusal()
        } else {
            answer = presented
        }
        if persistentStore != nil {
            let cited = Set(answer.factualCitations.compactMap(\.sourceChunkID))
            let snippets = Set(answer.snippets.compactMap(\.sourceChunkID))
            var required = Set<UUID>()
            var owners = Set(results.map(\.chunk.documentID))
            if !snippets.isEmpty {
                for chunk in chunks where snippets.contains(chunk.id) {
                    owners.insert(chunk.documentID)
                    if cited.contains(chunk.id) { required.insert(chunk.documentID) }
                }
            }
            var checked = [UUID: PersistentDocumentStore.VerifiedOriginal]()
            let excluded = try await invalidOwners(owners, documents: snapshot.documents, required: required, checked: &checked)
            try checkCurrent()
            if !excluded.isEmpty {
                // Do not reuse a summary, score explanation or quote based on
                // a discarded source, or promote a surviving hit to a fact.
                let target = min(5, results.count)
                results.removeAll { excluded.contains($0.chunk.documentID) }
                if scopedID == nil, results.count < target {
                    // One verification pass at most, even if more files have changed.
                    let retained = Set(results.map(\.chunk.id))
                    let reserves = ranked.filter {
                        !excluded.contains($0.chunk.documentID) && !retained.contains($0.chunk.id)
                    }.prefix(target - results.count)
                    let pending = Set(reserves.map(\.chunk.documentID)).subtracting(owners)
                    let invalid = try await invalidOwners(pending, documents: snapshot.documents, required: required, checked: &checked)
                    try checkCurrent()
                    results.removeAll { invalid.contains($0.chunk.documentID) }
                    results += reserves.filter { !invalid.contains($0.chunk.documentID) }
                }
                var refusal = Self.scopedRefusal("원본을 확인할 수 없는 문서를 검색 결과에서 제외했습니다.")
                refusal.withheldRelatedCandidate = !results.isEmpty
                warnings.insert(.originalUnverified)
                return DocumentQuestionResult(rewrite: rewrite, results: results, answer: refusal, searchWarnings: warnings)
            }
        }
        return DocumentQuestionResult(rewrite: rewrite, results: results, answer: answer, searchWarnings: warnings)
    }

    private static func scopedRefusal(_ reason: String = "지정한 원본에서 질문의 근거를 확인하지 못했습니다.") -> GroundedAnswer {
        GroundedAnswer(state: .insufficientEvidence, title: "원본 근거 부족", summary: reason,
                       highlights: [], snippets: [], confidenceLabel: "근거 부족", sourceCount: 0,
                       footerNote: "다른 문서의 내용으로 대신 답하지 않았습니다.")
    }

    // Check for content without changing meaningful joiners, variation
    // selectors or direction marks inside a nonempty question.
    private static func requireQuestionContent(_ question: String) throws {
        guard question.unicodeScalars.contains(where: { scalar in
            let properties = scalar.properties
            return !properties.isWhitespace && !properties.isDefaultIgnorableCodePoint
                && properties.generalCategory != .control && properties.generalCategory != .format
        }) else { throw AgentDocLibraryError.emptyQuestion }
    }

    private enum BoundedTrimmedInput: Sendable {
        case empty
        case tooLong
        case value(String)
    }

    /// A host-supplied title or question trimmed of surrounding
    /// whitespace, classified against its character cap. Trimming
    /// and then counting copied and walked the whole input before
    /// the cap could reject it, and neither input has a size bound
    /// before this check, so an oversized title or question paid
    /// that full copy on the way to its error. The first and last
    /// non-whitespace scalars bound the trimmed form (the same
    /// scalars `trimmingCharacters` would drop), and its length
    /// is decided from a prefix one character past the cap, so a
    /// past-cap input is refused without materializing or
    /// counting it whole. Admission is unchanged: empty, past
    /// cap, and the trimmed value classify exactly as the
    /// trim-then-count form did.
    private nonisolated static func boundedTrimmed(
        _ input: String,
        maxCharacters: Int
    ) -> BoundedTrimmedInput {
        let whitespace = CharacterSet.whitespacesAndNewlines
        guard let first = input.unicodeScalars.firstIndex(where: {
                  !whitespace.contains($0)
              }),
              let last = input.unicodeScalars.lastIndex(where: {
                  !whitespace.contains($0)
              }) else {
            return .empty
        }
        let trimmed = input[first..<input.unicodeScalars.index(after: last)]
        guard trimmed.prefix(maxCharacters + 1).count <= maxCharacters else {
            return .tooLong
        }
        return .value(String(trimmed))
    }

    // A newly published document may contradict even an unscoped answer.
    // A fully rolled-back import does not change the searchable snapshot.
    private func checkQuestionSnapshot(imports: UUID, removals: UUID) throws {
        try Task.checkCancellation()
        guard catalogMutationsInFlight == 0, imports == importGeneration,
              removals == removalGeneration else { throw CancellationError() }
    }

    private func registerCanonical(document: UserDocument, chunks: [DocumentChunk]) async throws -> UserDocument {
        catalogMutationsInFlight += 1
        defer { catalogMutationsInFlight -= 1 }
        do {
            try Task.checkCancellation()
            let registered = try await library.register(document: document, chunks: chunks, store: persistentStore)
            importGeneration = UUID()
            return registered
        } catch let registrationError {
            // Both importers have created a private copy by this point.
            do {
                if let persistentStore { try persistentStore.discardIncompleteCopy(document.storedFilename) }
                else { try deleteStoredFile(document.storedFilename) }
            } catch { retainForRemoval(document) }
            throw registrationError
        }
    }

    private func register(
        payload: ImportedDocumentPayload,
        sourceFormat: String, documentID: UUID
    ) async throws -> UserDocument {
        let chunks = payload.chunks.map { chunk in
            DocumentChunk(
                documentID: documentID,
                documentTitle: payload.title,
                pageNumber: chunk.pageNumber,
                ordinal: chunk.ordinal,
                title: chunk.title,
                body: chunk.body,
                normalizedText: chunk.normalizedText,
                sourceLineStart: chunk.sourceLineStart,
                sourceLineEnd: chunk.sourceLineEnd
            )
        }
        let document = UserDocument(
            id: documentID,
            title: payload.title,
            categoryRaw: payload.category.rawValue,
            pageCount: payload.pageCount,
            sourceFormat: sourceFormat,
            processingStateRaw: payload.processingState.rawValue,
            note: payload.note,
            storedFilename: payload.storedFilename,
            hasSearchableText: payload.hasSearchableText
        )
        return try await registerCanonical(document: document, chunks: chunks)
    }
}
