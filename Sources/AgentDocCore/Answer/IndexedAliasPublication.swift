import Foundation

/// An independently retained canonical publication. Only large documents
/// with fully committed catalogs are retained for the answer extension.
nonisolated struct IndexedAliasPublication: Sendable {
    let generation = UUID()
    let catalog: IndexedAliasCatalog
    private let originals: [UUID: DocumentChunk]

    init?(catalog: IndexedAliasCatalog?, chunks: [DocumentChunk]) {
        guard let catalog, catalog.receipt.chunkCount > 24, !catalog.buckets.isEmpty, catalog.receipt.chunkCount == chunks.count else { return nil }
        self.catalog = catalog
        self.originals = Dictionary(uniqueKeysWithValues: chunks.map { ($0.id, $0) })
    }

    func original(for result: DocumentSearchResult) -> DocumentChunk? {
        let chunk = result.chunk
        guard let original = originals[chunk.id], original.documentID == chunk.documentID,
              original.citation == result.citation, original.pageNumber == chunk.pageNumber,
              original.ordinal == chunk.ordinal, original.sourceLineRange == chunk.sourceLineRange,
              Data(original.body.utf8) == Data(chunk.body.utf8) else { return nil }
        return original
    }

    func renewed() -> Self {
        Self(catalog: catalog, originals: originals)
    }

    private init(catalog: IndexedAliasCatalog, originals: [UUID: DocumentChunk]) {
        self.catalog = catalog
        self.originals = originals
    }
}

nonisolated struct IndexedAliasCandidate: Sendable {
    let publicationID: UUID
    let lookup: IndexedAliasCatalog.Request
    let source: DocumentSearchResult
    let quote: String
}

/// A proof returned only after the current publication and SQLite lookup
/// were compared inside the library actor.
nonisolated struct VerifiedIndexedAliasCandidate: Sendable {
    let lookup: IndexedAliasCatalog.Request
    let source: DocumentSearchResult
    let quote: String

    init?(candidate: IndexedAliasCandidate, verified: IndexedAliasCatalog.Verified) {
        guard verified.documentID == candidate.lookup.receipt.documentID,
              verified.sourceDigest == candidate.lookup.receipt.sourceDigest,
              verified.language == candidate.lookup.language, verified.binding == candidate.lookup.binding else { return nil }
        lookup = candidate.lookup
        source = candidate.source
        quote = candidate.quote
    }
}
