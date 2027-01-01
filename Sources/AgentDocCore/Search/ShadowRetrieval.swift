import Foundation
import NaturalLanguage

/// Explicit local evaluation only. Ordinary document search and answer selection never consume this result.
public enum ShadowRetrievalMode: Sendable {
    case lexicalOnly
    case appleSentenceEmbedding(ShadowRetrievalLanguage)
}

public enum ShadowRetrievalLanguage: String, Sendable {
    case korean = "ko"
    case english = "en"

    fileprivate var naturalLanguage: NLLanguage {
        switch self { case .korean: .korean; case .english: .english }
    }
}

public enum ShadowRetrievalState: Equatable, Sendable {
    case lexicalOnly
    case embeddingUnavailable
    case corpusTooLarge
    case queryNotSupported
    case noCandidateVectors
    case evaluated(revision: Int, candidateVectors: Int)
}

/// A reference only, not a citation, evidence, or permission to produce an answer.
public struct ShadowRetrievalReference: Hashable, Sendable {
    public let documentID: UUID
    public let chunkID: UUID
    /// One-based physical PDF page. Text chunks use zero.
    public let pageNumber: Int

    init(_ chunk: DocumentChunk) {
        documentID = chunk.documentID
        chunkID = chunk.id
        pageNumber = chunk.pageNumber
    }
}

public struct ShadowRetrievalResult: Sendable {
    public let state: ShadowRetrievalState
    public let lexical: [ShadowRetrievalReference]
    public let semantic: [ShadowRetrievalReference]
    public let fused: [ShadowRetrievalReference]
}

@MainActor
enum ShadowRetrieval {
    nonisolated static let maxRankingCount = 24
    static let maxEmbeddedChunks = 128

    struct Provider {
        let revision: Int
        let vector: (String) -> [Double]?

        static func apple(_ language: ShadowRetrievalLanguage) -> Self? {
            let target = language.naturalLanguage
            let supported = NLEmbedding.supportedSentenceEmbeddingRevisions(for: target)
            guard !supported.isEmpty, let model = NLEmbedding.sentenceEmbedding(for: target),
                  supported.contains(model.revision),
                  (1...2_048).contains(model.dimension) else { return nil }
            return Self(revision: model.revision) { raw in
                let recognizer = NLLanguageRecognizer()
                recognizer.processString(raw)
                let hypotheses = recognizer.languageHypotheses(withMaximum: 2)
                guard recognizer.dominantLanguage == target, (hypotheses[target] ?? 0) >= 0.6 else { return nil }
                return model.vector(for: raw)
            }
        }
    }

    private struct Identity: Hashable {
        let document: UUID
        let chunk: UUID
        init(_ ref: ShadowRetrievalReference) { document = ref.documentID; chunk = ref.chunkID }
    }

    nonisolated private static func validReferenceScope(
        _ allowed: Set<ShadowRetrievalReference>
    ) -> Set<ShadowRetrievalReference> {
        let grouped = Dictionary(grouping: allowed, by: Identity.init)
        return Set(grouped.values.compactMap { $0.count == 1 ? $0.first : nil })
    }

    /// Score ranked lists, not incomparable model/index scores. Scope before ranking so
    /// duplicate, stale or out-of-document rows cannot occupy a slot or receive a second vote.
    nonisolated static func fuse(lexical: [ShadowRetrievalReference],
                                 semantic: [ShadowRetrievalReference],
                                 allowed: Set<ShadowRetrievalReference>,
                                 limit: Int = maxRankingCount) -> [ShadowRetrievalReference] {
        guard limit > 0 else { return [] }
        let scope = validReferenceScope(allowed)
        var left: [ShadowRetrievalReference: Int] = [:]
        var right: [ShadowRetrievalReference: Int] = [:]
        for item in lexical where scope.contains(item) && left[item] == nil { left[item] = left.count + 1 }
        for item in semantic where scope.contains(item) && right[item] == nil { right[item] = right.count + 1 }
        let candidates = Set(left.keys).union(right.keys)
        func score(_ key: ShadowRetrievalReference) -> Double {
            (left[key].map { 1.0 / Double(60 + $0) } ?? 0) + (right[key].map { 1.0 / Double(60 + $0) } ?? 0)
        }
        return Array(candidates.sorted { a, b in
            let s1 = score(a), s2 = score(b)
            if s1 != s2 { return s1 > s2 }
            let lexicalA = left[a] ?? Int.max, lexicalB = left[b] ?? Int.max
            if lexicalA != lexicalB { return lexicalA < lexicalB }
            let semanticA = right[a] ?? Int.max, semanticB = right[b] ?? Int.max
            if semanticA != semanticB { return semanticA < semanticB }
            return a.chunkID.uuidString < b.chunkID.uuidString
        }.prefix(limit))
    }

    private static func unitVector(_ vector: [Double]?) -> [Double]? {
        guard let vector, (1...2_048).contains(vector.count), vector.allSatisfy(\.isFinite) else { return nil }
        let norm = sqrt(vector.reduce(0) { $0 + $1 * $1 })
        guard norm.isFinite, norm > 0 else { return nil }
        return vector.map { $0 / norm }
    }

    static func evaluate(query: String, chunks: [DocumentChunk], lexical: [ShadowRetrievalReference],
                         requested: Bool, provider: Provider?) throws -> ShadowRetrievalResult {
        let allowed = validReferenceScope(Set(chunks.map(ShadowRetrievalReference.init)))
        let baseline = fuse(lexical: lexical, semantic: [], allowed: allowed)
        func fallback(_ reason: ShadowRetrievalState) -> ShadowRetrievalResult {
            ShadowRetrievalResult(state: reason, lexical: baseline, semantic: [], fused: baseline)
        }
        guard requested else { return fallback(.lexicalOnly) }
        guard chunks.count <= maxEmbeddedChunks else { return fallback(.corpusTooLarge) }
        guard let provider else { return fallback(.embeddingUnavailable) }
        try Task.checkCancellation()
        guard let q = unitVector(provider.vector(String(query.prefix(600)))) else { return fallback(.queryNotSupported) }
        var seen = Set<ShadowRetrievalReference>()
        var scores: [(reference: ShadowRetrievalReference, cosine: Double)] = []
        var vectors = 0
        for chunk in chunks {
            try Task.checkCancellation()
            let reference = ShadowRetrievalReference(chunk)
            guard allowed.contains(reference), seen.insert(reference).inserted,
                  let v = unitVector(provider.vector(String(chunk.body.prefix(600)))), v.count == q.count else { continue }
            vectors += 1
            let cosine = zip(q, v).reduce(0) { $0 + $1.0 * $1.1 }
            guard cosine.isFinite, cosine > 0 else { continue }
            scores.append((reference, cosine))
        }
        guard vectors > 0 else { return fallback(.noCandidateVectors) }
        let semantic = Array(scores.sorted { a, b in
            if a.cosine != b.cosine { return a.cosine > b.cosine }
            if a.reference.documentID != b.reference.documentID {
                return a.reference.documentID.uuidString < b.reference.documentID.uuidString
            }
            return a.reference.chunkID.uuidString < b.reference.chunkID.uuidString
        }.prefix(maxRankingCount).map(\.reference))
        return ShadowRetrievalResult(state: .evaluated(revision: provider.revision, candidateVectors: vectors),
            lexical: baseline, semantic: semantic, fused: fuse(lexical: baseline, semantic: semantic, allowed: allowed))
    }
}
