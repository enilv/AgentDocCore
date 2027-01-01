import Foundation
import PDFKit
import ImageIO
import UniformTypeIdentifiers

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

    // Used only synchronously on the loading worker before any transfer.
    fileprivate func originalPageText() -> String? {
        document?.page(at: pageIndex)?.string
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

    static func originalPageText(at url: URL, pageNumber: Int, verifiedBytes: Data? = nil) throws -> String? {
        if let verifiedBytes {
            return try loadVerified(verifiedBytes, pageNumber: pageNumber).originalPageText()
        }
        let prepared = try load(at: url, pageNumber: pageNumber)
        return prepared.originalPageText()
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
        return try prepare(PDFDocument(url: url), pageNumber: pageNumber)
    }

    // Parse the exact bytes checked against the persistent record. Reopening
    // the filename here could switch editions between verification and use.
    static func loadVerified(_ bytes: Data, pageNumber: Int) throws -> PreparedOriginalPDF {
        try Task.checkCancellation()
        guard bytes.count <= DocumentImportEngine.maxPDFBytes else { throw OriginalPDFError.tooLarge }
        return try prepare(PDFDocument(data: bytes), pageNumber: pageNumber)
    }

    private static func prepare(_ document: PDFDocument?, pageNumber: Int) throws -> PreparedOriginalPDF {
        guard let document else { throw OriginalPDFError.unreadablePDF }
        guard !document.isLocked else { throw OriginalPDFError.lockedPDF }
        let index = try pageIndex(for: pageNumber, actualPageCount: document.pageCount)
        guard document.page(at: index) != nil else { throw OriginalPDFError.invalidPage }
        try Task.checkCancellation()
        return PreparedOriginalPDF(document: document, pageIndex: index)
    }
}


public struct PDFPageInspectionPreview: Sendable {
    public let pngData: Data
    public let pageBounds: CGRect

    /// Convert a selection from a top-left unit square to original PDF coordinates.
    public func originalBounds(for selection: CGRect) -> CGRect {
        CGRect(x: pageBounds.minX + selection.minX * pageBounds.width,
               y: pageBounds.minY + (1 - selection.maxY) * pageBounds.height,
               width: selection.width * pageBounds.width,
               height: selection.height * pageBounds.height)
    }

    public func normalizedBounds(for original: CGRect) -> CGRect {
        CGRect(x: (original.minX - pageBounds.minX) / pageBounds.width,
               y: 1 - (original.maxY - pageBounds.minY) / pageBounds.height,
               width: original.width / pageBounds.width,
               height: original.height / pageBounds.height)
    }

    @MainActor static func render(_ page: PDFPage) -> Self? {
        let box = page.bounds(for: .cropBox)
        guard page.rotation == 0, let cgPage = page.pageRef, cgPage.rotationAngle == 0,
              [box.minX, box.minY, box.maxX, box.maxY, box.width, box.height].allSatisfy(\.isFinite),
              box.width > 0, box.height > 0, cgPage.getBoxRect(.cropBox) == box else { return nil }
        let longest = max(box.width, box.height)
        let pixelWidth = (1_500 * (box.width / longest)).rounded()
        let pixelHeight = (1_500 * (box.height / longest)).rounded()
        guard (1...1_500).contains(pixelWidth), (1...1_500).contains(pixelHeight) else { return nil }
        let scaleX = pixelWidth / box.width, scaleY = pixelHeight / box.height
        let offsetX = -box.minX * scaleX, offsetY = -box.minY * scaleY
        guard scaleX > 0, scaleY > 0, [scaleX, scaleY, offsetX, offsetY].allSatisfy(\.isFinite) else { return nil }
        let width = Int(pixelWidth), height = Int(pixelHeight)
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                      bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        let target = CGRect(x: 0, y: 0, width: width, height: height)
        context.setFillColor(CGColor(gray: 1, alpha: 1))
        context.fill(target)
        // CGPDFPage.getDrawingTransform can center a smaller PDF at
        // unit scale instead of filling the preview. Selection math uses
        // the entire crop, so explicitly map its origin and both rounded
        // pixel dimensions to the exact same unrotated physical frame.
        context.concatenate(CGAffineTransform(a: scaleX, b: 0, c: 0, d: scaleY,
                                              tx: offsetX, ty: offsetY))
        context.drawPDFPage(cgPage)
        let output = NSMutableData()
        guard let image = context.makeImage(),
              let destination = CGImageDestinationCreateWithData(output, UTType.png.identifier as CFString, 1, nil)
        else { return nil }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return Self(pngData: output as Data, pageBounds: box)
    }
}
