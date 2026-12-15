import Foundation

public struct DocumentQuestionResult: Sendable {
    public let rewrite: QueryRewritePreview
    public let results: [DocumentSearchResult]
    public let answer: GroundedAnswer
}

/// The non-UI question path shared by the app and fast quality probes.
enum DocumentQuestionService {
    @MainActor static func ask(
        _ query: String,
        chunks: [DocumentChunk],
        expressionCandidates: [ExpressionCandidate],
        // Stored documents, including any that produced no chunks
        // (a scanned PDF awaiting review). Deriving the count from
        // chunks alone reported such a library as empty. Callers
        // that only hold chunks omit it and keep the derived count;
        // a supplied count never drops below the chunk documents.
        documentCount: Int? = nil,
        index: SQLiteDocumentSearchIndex = .shared,
        trace: SearchPhaseTrace? = nil
    ) -> DocumentQuestionResult {
        let rewriteStart = trace?.start()
        let documentIDs = Set(chunks.map(\.documentID))
        let documentCount = max(documentCount ?? 0, documentIDs.count)
        let preview = QuestionIntentRewriteService.rewrite(
            query: query, expressionCandidates: expressionCandidates, documentIDs: documentIDs
        )
        trace?.record(.rewrite, since: rewriteStart)
        let results = index.search(rewrite: preview, in: chunks, trace: trace)
        let answerStart = trace?.start()
        let exactEvidence = ExactEvidenceDelivery.prepare(
            query: preview.originalQuery == query ? preview.requestQuery : query,
            results: results, sourceChunks: chunks
        )
        let answer = GroundedAnswerService.answer(
            query: query, rewrite: preview, results: results,
            documentCount: documentCount, exactEvidence: exactEvidence
        )
        trace?.record(.answer, since: answerStart)
        return DocumentQuestionResult(
            rewrite: preview,
            results: results,
            answer: answer
        )
    }
}
