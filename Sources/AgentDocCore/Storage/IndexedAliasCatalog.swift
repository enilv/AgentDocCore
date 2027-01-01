import Foundation

/// A bounded catalog built only from one authoritative complete document
/// snapshot. It describes alias uniqueness, not a measured fact or citation.
nonisolated struct IndexedAliasCatalog: Sendable {
    static let version = 1
    static let maxBuckets = 512
    static let maxSourceBodyBytes = 2 * 1_024 * 1_024
    static let maxLineBytes = 8_192

    struct Key: Hashable, Sendable {
        enum Axis: String, Sendable { case code, owner }
        let language: LiteralAliasDefinition.Language
        let axis: Axis
        let value: String
    }
    enum Bucket: Equatable, Sendable {
        case unique(LiteralAliasDefinition)
        case blocked
    }

    /// No memberwise initializer outside this file: callers must start with
    /// an independently computed authoritative edition, not inferred DB rows.
    struct Request: Sendable {
        let receipt: IndexedSourceReceipt
        let bucketCount: Int
        let language: LiteralAliasDefinition.Language
        let binding: LiteralAliasDefinition
        fileprivate init(receipt: IndexedSourceReceipt, bucketCount: Int,
                         language: LiteralAliasDefinition.Language, binding: LiteralAliasDefinition) {
            self.receipt = receipt; self.bucketCount = bucketCount
            self.language = language; self.binding = binding
        }
    }

    struct Verified: Equatable, Sendable {
        let documentID: UUID
        let sourceDigest: String
        let language: LiteralAliasDefinition.Language
        let binding: LiteralAliasDefinition
    }

    let receipt: IndexedSourceReceipt
    let buckets: [Key: Bucket]

    static func make(documentID: UUID, chunks: [DocumentChunk]) -> Self? {
        guard let receipt = IndexedSourceReceipt.make(documentID: documentID, chunks: chunks) else { return nil }
        return fromValidatedSource(receipt, chunks: chunks)
    }

    /// Only called in the storage transaction where the receipt has just
    /// been computed from these same original chunks.
    static func fromValidatedSource(_ receipt: IndexedSourceReceipt, chunks: [DocumentChunk]) -> Self? {
        guard receipt.bodyBytes <= maxSourceBodyBytes else { return nil }
        var buckets: [Key: Bucket] = [:]
        func merge(_ key: Key, _ value: Bucket) {
            if let previous = buckets[key], previous != value { buckets[key] = .blocked }
            else { buckets[key] = value }
        }
        for chunk in chunks {
            for raw in chunk.body.split(whereSeparator: { $0.isNewline }) where raw.contains("(") {
                guard raw.utf8.count <= maxLineBytes else { return nil }
                let line = raw.trimmingCharacters(in: .whitespaces)
                let markers = LiteralAliasDefinition.markers(in: line)
                if markers.isEmpty { continue }
                let en = LiteralAliasDefinition.english(in: line)
                let ko = LiteralAliasDefinition.korean(in: line).map { [$0] } ?? []
                guard markers.count <= 32 else { return nil }
                // A marker not parsed in the requested language may carry
                // another meaning (including a definition in another language).
                for (language, definitions) in [(LiteralAliasDefinition.Language.en, en), (.ko, ko)] {
                    for binding in definitions {
                        merge(Key(language: language, axis: .code, value: binding.code), .unique(binding))
                        merge(Key(language: language, axis: .owner, value: binding.phrase), .unique(binding))
                    }
                    for code in Set(markers)
                        where markers.filter({ $0 == code }).count > definitions.filter({ $0.code == code }).count {
                        merge(Key(language: language, axis: .code, value: code), .blocked)
                    }
                }
                guard buckets.count <= maxBuckets else { return nil }
            }
        }
        return Self(receipt: receipt, buckets: buckets)
    }

    func request(language: LiteralAliasDefinition.Language, owner: String, code: String) -> Request? {
        guard let owner = LiteralAliasDefinition.subject(owner),
              case let .unique(binding) = buckets[Key(language: language, axis: .code, value: code)],
              binding.phrase == owner,
              buckets[Key(language: language, axis: .owner, value: owner)] == .unique(binding) else { return nil }
        return Request(receipt: receipt, bucketCount: buckets.count, language: language, binding: binding)
    }
}
