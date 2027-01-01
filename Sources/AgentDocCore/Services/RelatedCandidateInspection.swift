import Foundation
import PDFKit

/// Kept separate from factual admission: a matching passage only proves where
/// the related text was found, not an answer to the question.
nonisolated enum RelatedCandidateInspection {
    static func inspect(chunk: DocumentChunk, document: UserDocument, at url: URL,
                        verifiedBytes: Data? = nil) throws -> RelatedSourceInspection? {
        try Task.checkCancellation()
        guard chunk.documentID == document.id, chunk.isTextSource == document.isPlainText else { return nil }
        let location: RelatedSourceInspection.Location
        if let range = chunk.sourceLineRange, document.isPlainText {
            guard let source = OriginalTextService.source(for: chunk.id, chunks: [chunk], documents: [document]) else { return nil }
            if let verifiedBytes {
                _ = try OriginalTextService.lines(in: verifiedBytes, source: source)
            } else {
                _ = try OriginalTextService.load(at: url, source: source)
            }
            location = .textLines(range)
        } else {
            guard !document.isPlainText, chunk.pageNumber > 0 else { return nil }
            // Open the exact physical page with the same original byte/page
            // ceilings. Re-extract it on this worker, never trust its page
            // number or the candidate excerpt alone.
            guard let text = try OriginalPDFService.originalPageText(at: url, pageNumber: chunk.pageNumber,
                                                                      verifiedBytes: verifiedBytes),
                  DocumentImportService.chunks(onPage: text, pageNumber: chunk.pageNumber, startingOrdinal: 0)
                    .contains(where: { $0.body.utf8.elementsEqual(chunk.body.utf8) }) else { return nil }
            location = .pdfPage(chunk.pageNumber)
        }
        try Task.checkCancellation()
        return RelatedSourceInspection(documentID: document.id, documentTitle: document.title,
                                       location: location, passage: chunk.body)
    }
}
