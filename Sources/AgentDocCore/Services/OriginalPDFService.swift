import Foundation
import PDFKit

nonisolated struct OriginalPDFRequest: Identifiable, Sendable {
    let id = UUID()
    let documentID: UUID
    let sourceChunkID: UUID?
    let title: String
    let storedFilename: String
    let pageNumber: Int

    init(document: UserDocument, pageNumber: Int = 1, sourceChunkID: UUID? = nil) {
        documentID = document.id
        self.sourceChunkID = sourceChunkID
        title = document.title
        storedFilename = document.storedFilename
        self.pageNumber = pageNumber
    }
}

nonisolated enum OriginalPDFError: Error, Equatable {
    case sourceChanged, fileUnavailable, unreadablePDF, lockedPDF, invalidPage, tooLarge
}

/// Single transfer from the loading worker to the reader's MainActor. The worker
/// stops using PDFKit before returning; takeDocument consumes its only reference.
nonisolated final class PreparedOriginalPDF: @unchecked Sendable {
    private var document: PDFDocument?
    let pageIndex: Int

    init(document: PDFDocument, pageIndex: Int) {
        self.document = document
        self.pageIndex = pageIndex
    }

    @MainActor func takeDocument() -> PDFDocument? {
        defer { document = nil }
        return document
    }
}

nonisolated enum OriginalPDFService {
    static func source(for chunkID: UUID, chunks: [DocumentChunk],
                       documents: [UserDocument]) -> OriginalPDFRequest? {
        guard let chunk = chunks.first(where: { $0.id == chunkID }),
              let document = documents.first(where: { $0.id == chunk.documentID }),
              !document.isPlainText, chunk.pageNumber > 0 else { return nil }
        return OriginalPDFRequest(document: document, pageNumber: chunk.pageNumber, sourceChunkID: chunk.id)
    }

    static func isCurrent(_ source: OriginalPDFRequest, documents: [UserDocument],
                          chunks: [DocumentChunk]) -> Bool {
        guard let document = documents.first(where: { $0.id == source.documentID }),
              document.storedFilename == source.storedFilename, !document.isPlainText else { return false }
        guard let chunkID = source.sourceChunkID else { return true }
        // First occurrence wins, as in `source(for:)` and the document
        // check above: a later repeat still matching the request must
        // not keep it current after the first copy moved pages.
        guard let chunk = chunks.first(where: { $0.id == chunkID }) else { return false }
        return chunk.documentID == source.documentID
            && chunk.pageNumber == source.pageNumber
    }

    static func pageIndex(for pageNumber: Int, actualPageCount: Int) throws -> Int {
        // A stored original is read back long after import; if it was
        // replaced by something the engine would never have accepted,
        // refuse it instead of handing PDFKit an unbounded document.
        guard actualPageCount <= DocumentImportEngine.maxPDFPages else {
            throw OriginalPDFError.tooLarge
        }
        guard pageNumber > 0, pageNumber <= actualPageCount else { throw OriginalPDFError.invalidPage }
        return pageNumber - 1
    }

    static func loadStored(_ source: OriginalPDFRequest) throws -> PreparedOriginalPDF {
        let url: URL
        do { url = try DocumentImportService.storedDocumentURL(named: source.storedFilename) }
        catch { throw OriginalPDFError.fileUnavailable }
        return try load(at: url, pageNumber: source.pageNumber)
    }

    // Internal entry point permits synthetic-file probes without touching the user's storage.
    static func load(at url: URL, pageNumber: Int) throws -> PreparedOriginalPDF {
        try Task.checkCancellation()
        // Same stored-file gate as OriginalTextService: a regular,
        // non-symlink file within the engine's byte ceiling, checked
        // before PDFKit parses anything.
        let values = try? url.resourceValues(
            forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        guard let values, values.isRegularFile == true, values.isSymbolicLink != true,
              let size = values.fileSize, size <= DocumentImportEngine.maxPDFBytes else {
            throw OriginalPDFError.fileUnavailable
        }
        guard let document = PDFDocument(url: url) else { throw OriginalPDFError.unreadablePDF }
        guard !document.isLocked else { throw OriginalPDFError.lockedPDF }
        let index = try pageIndex(for: pageNumber, actualPageCount: document.pageCount)
        guard document.page(at: index) != nil else { throw OriginalPDFError.invalidPage }
        try Task.checkCancellation()
        return PreparedOriginalPDF(document: document, pageIndex: index)
    }
}
