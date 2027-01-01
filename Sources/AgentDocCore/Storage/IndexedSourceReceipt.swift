import CryptoKit
import Foundation

/// Diagnostic storage receipt, not answer evidence. The expected copy
/// must be derived from the authoritative document snapshot, never SQLite.
nonisolated struct IndexedSourceReceipt: Hashable, Sendable {
    static let version = 1
    static let maxChunks = 4_096
    static let maxBodyBytes = 16 * 1_024 * 1_024
    let documentID: UUID
    let chunkCount: Int
    let bodyBytes: Int
    let sourceDigest: String
    let indexedDigest: String

    private init(documentID: UUID, chunkCount: Int, bodyBytes: Int, sourceDigest: String, indexedDigest: String) {
        self.documentID = documentID
        self.chunkCount = chunkCount
        self.bodyBytes = bodyBytes
        self.sourceDigest = sourceDigest
        self.indexedDigest = indexedDigest
    }

    static func make(documentID: UUID, chunks: [DocumentChunk]) -> Self? {
        guard !chunks.isEmpty, chunks.count <= maxChunks,
              Set(chunks.map(\.id)).count == chunks.count else { return nil }
        var original = Digest(), searchable = Digest()
        var bytes = 0
        for chunk in chunks.sorted(by: { $0.id.uuidString < $1.id.uuidString }) {
            guard chunk.documentID == documentID,
                  Int32(exactly: chunk.pageNumber) != nil, Int32(exactly: chunk.ordinal) != nil else { return nil }
            let count = chunk.body.utf8.count
            // NULs are projected to spaces for FTS. Such a source is not
            // eligible for a completeness receipt until equivalence can be proven.
            guard count <= maxBodyBytes - bytes, !chunk.body.utf8.contains(0),
                  !chunk.title.utf8.contains(0), !chunk.documentTitle.utf8.contains(0) else { return nil }
            bytes += count
            let row = [chunk.id.uuidString, chunk.documentID.uuidString, chunk.documentTitle,
                       chunk.title, chunk.body, String(chunk.pageNumber), String(chunk.ordinal)]
            for field in row { original.add(field); searchable.add(field) }
            original.add(chunk.sourceLineStart.map(String.init) ?? "-")
            original.add(chunk.sourceLineEnd.map(String.init) ?? "-")
        }
        return .init(documentID: documentID, chunkCount: chunks.count, bodyBytes: bytes,
                     sourceDigest: original.finish(), indexedDigest: searchable.finish())
    }

    // Length-delimited exact UTF-8, including a format-version domain.
    struct Digest {
        private var hash = SHA256()
        init() { add("AgentDocCore IndexedSourceReceipt v\(IndexedSourceReceipt.version)") }
        mutating func add(_ value: String) {
            var size = UInt64(value.utf8.count).bigEndian
            withUnsafeBytes(of: &size) { hash.update(bufferPointer: $0) }
            hash.update(data: Data(value.utf8))
        }
        mutating func finish() -> String {
            hash.finalize().map { String(format: "%02x", $0) }.joined()
        }
    }
}
