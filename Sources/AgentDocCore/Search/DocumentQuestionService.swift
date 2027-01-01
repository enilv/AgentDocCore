import Foundation

/// Original location confirmed against the stored passage, not a factual answer.
public struct RelatedSourceInspection: Sendable {
    public enum Location: Sendable, Equatable {
        case pdfPage(Int)
        case textLines(ClosedRange<Int>)
    }
    public let documentID: UUID
    public let documentTitle: String
    public let location: Location
    public let passage: String
}

/// A navigable passage candidate, not evidence for a factual answer.
public struct RelatedDocumentCandidate: Identifiable, Sendable {
    public let result: DocumentSearchResult
    public var id: UUID { result.id }

    /// A bounded reading aid from the indexed body; not a factual citation.
    /// The legacy result excerpt and all retrieval/admission behavior remain unchanged.
    public var navigationPreview: RelatedCandidatePreview {
        RelatedCandidatePreview(body: result.chunk.body, searchTerms: result.matchedTerms)
    }
}

/// Observations from one search, independent of answer admission.
public enum DocumentSearchWarning: Hashable, Sendable {
    /// Indexed rows differed from the active passages. Search used memory.
    case indexMismatch
    /// SQLite or its storage could not be used. Search used memory.
    case indexUnavailable
    /// A shortlisted source could not be verified and was excluded.
    /// This can include access failure, missing files or changed content.
    case originalUnverified
}

public struct DocumentQuestionResult: Sendable {
    public let rewrite: QueryRewritePreview
    public let results: [DocumentSearchResult]
    public let answer: GroundedAnswer
    /// Empty when no problem was observed. Unselected files are not audited.
    public let searchWarnings: Set<DocumentSearchWarning>

    init(rewrite: QueryRewritePreview, results: [DocumentSearchResult], answer: GroundedAnswer,
         searchWarnings: Set<DocumentSearchWarning> = []) {
        self.rewrite = rewrite
        self.results = results
        self.answer = answer
        self.searchWarnings = searchWarnings
    }

    /// Ordered search context for an unresolved question. Use
    /// answer.factualCitations for actual answer attribution.
    public var relatedCandidates: [RelatedDocumentCandidate] {
        guard answer.state == .insufficientEvidence || answer.evidenceDisposition == .relatedOnly else { return [] }
        return results.map { RelatedDocumentCandidate(result: $0) }
    }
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
        let report = ReportEvidence(query)
        var warnings = Set<DocumentSearchWarning>()
        let pool = index.search(rewrite: preview, in: chunks, limit: report == nil ? 5 : 24, trace: trace) {
            warnings.insert($0)
        }
        let results = report?.ranked(pool, sourceChunks: chunks) ?? pool
        let answerStart = trace?.start()
        let exactEvidence = ExactEvidenceDelivery.prepare(
            query: preview.originalQuery == query ? preview.requestQuery : query,
            results: results, sourceChunks: chunks
        )
        let answer = GroundedAnswerService.answer(
            query: query, rewrite: preview, results: results,
            documentCount: documentCount, exactEvidence: exactEvidence, sourceChunks: chunks
        )
        trace?.record(.answer, since: answerStart)
        return DocumentQuestionResult(
            rewrite: preview,
            results: results,
            answer: answer, searchWarnings: warnings
        )
    }
}
