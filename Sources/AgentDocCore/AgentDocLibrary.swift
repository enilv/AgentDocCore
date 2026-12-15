import Foundation

/// Public entry point: import documents, then ask grounded questions.
///
/// ```swift
/// let library = AgentDocLibrary()
/// try await library.importPDF(at: manualURL)
/// let result = try await library.ask("보증 기간은 몇 년인가요?")
/// print(result.answer.summary)
/// for snippet in result.answer.snippets {
///     print(snippet.citation, snippet.body)
/// }
/// ```
///
/// Documents, chunks, and the SQLite FTS index stay on device. The
/// default intelligence backend is rule-based; pass a
/// `FoundationModelsIntelligenceBackend` to rephrase admitted answers
/// with the on-device model when Apple Intelligence is available.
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

@MainActor
public final class AgentDocLibrary {
    private let library: InMemoryDocumentLibrary
    private var removalGeneration = UUID()
    private let index: SQLiteDocumentSearchIndex
    private let backend: any IntelligenceBackend
    private let deleteStoredFile: @Sendable (String) throws -> Void
    private let writeStoredText: @Sendable (String, Data) throws -> Void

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
        }
    ) {
        let index = SQLiteDocumentSearchIndex(databaseURL: indexURL)
        self.index = index
        self.library = InMemoryDocumentLibrary(searchIndex: index)
        self.backend = backend
        self.deleteStoredFile = deleteStoredFile
        self.writeStoredText = writeStoredText
    }

    public var documents: [UserDocument] {
        get async { await library.documents }
    }

    /// Imports a PDF with a text layer. The file is copied into the app's
    /// imported-documents storage, extracted, chunked, and indexed.
    @discardableResult
    public func importPDF(at url: URL) async throws -> UserDocument {
        do {
            let payload = try DocumentImportService.importPDF(from: url)
            do {
                return try await register(payload: payload, sourceFormat: "PDF")
            } catch {
                // The import already copied the PDF into stored
                // documents. If registering it fails, no document
                // will ever reference that copy, so remove it instead
                // of leaving an orphaned original on disk.
                DocumentImportService.removeStoredFile(named: payload.storedFilename)
                throw error
            }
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
            storedFilename: documentID.uuidString + ".txt",
            hasSearchableText: !chunks.isEmpty
        )
        // Store the original before registering, mirroring the PDF
        // copy: a document whose stored filename names no file
        // breaks original-text lookup and reports its original as
        // missing. If registering then fails, remove the stored
        // text so no unreferenced original is left behind.
        try writeStoredText(document.storedFilename, data)
        do {
            return try await library.register(document: document, chunks: chunks)
        } catch {
            try? deleteStoredFile(document.storedFilename)
            throw error
        }
    }

    /// Removes a document, its chunks and index rows, and its stored
    /// original file. Removing only the library entry would leave the
    /// copied PDF on disk after the user asked for the document to be
    /// gone. If deleting the stored file fails, the document is
    /// restored so removal can be retried instead of stranding a file
    /// nothing references.
    public func removeDocument(id: UUID) async throws {
        let snapshot = await library.documents.first { $0.id == id }
        let snapshotChunks = snapshot == nil
            ? []
            : await library.allChunks.filter { $0.documentID == id }
        guard let filename = try await library.removeDocument(id: id),
              let snapshot else { return }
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
            try deleteStoredFile(filename)
        } catch {
            _ = try? await library.register(document: snapshot, chunks: snapshotChunks)
            throw error
        }
    }

    /// Asks a question over every imported document. The answer is
    /// composed only from retrieved passages, with citations, or reports
    /// that the documents do not contain the answer.
    /// - Throws: `CancellationError` if cancelled or a document is removed
    ///   while waiting. Ask again to use the updated library.
    /// - Throws: `AgentDocLibraryError.emptyQuestion` for a blank question,
    ///   or `.questionTooLong` past `AgentDocLibraryLimits.maxQuestionCharacters`.
    public func ask(_ question: String) async throws -> DocumentQuestionResult {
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
            trimmed = value
        }
        let generation = removalGeneration
        func checkCurrent() throws {
            try Task.checkCancellation()
            guard generation == removalGeneration else { throw CancellationError() }
        }
        try checkCurrent()
        let (chunks, candidates, documentCount) = await library.questionSnapshot()
        try checkCurrent()
        let documentIDs = Set(chunks.map(\.documentID))
        // The limit above measured the trimmed question, so the
        // trimmed question is what gets processed: passing the raw
        // input would let whitespace padding past the limit reach
        // query normalization and a model backend's prompt.
        let rewrite = await backend.rewrite(
            query: trimmed,
            expressionCandidates: candidates,
            documentIDs: documentIDs
        )
        try checkCurrent()
        let results = index.search(rewrite: rewrite, in: chunks)
        let answer = await backend.answer(
            query: trimmed,
            rewrite: rewrite,
            results: results,
            documentCount: documentCount,
            sourceChunks: chunks
        )
        try checkCurrent()
        return DocumentQuestionResult(rewrite: rewrite, results: results, answer: answer)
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

    private func register(
        payload: ImportedDocumentPayload,
        sourceFormat: String
    ) async throws -> UserDocument {
        let documentID = UUID()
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
        return try await library.register(document: document, chunks: chunks)
    }
}
