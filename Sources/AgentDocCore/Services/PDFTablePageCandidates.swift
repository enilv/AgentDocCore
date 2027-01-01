import Foundation

public struct PDFTablePageCandidate: Sendable, Hashable {
    public let documentID: UUID
    public let pageNumber: Int
}

/// A shortlist, not a verified number, unit, publication stage, or winner
/// between documents. An empty result is not proof that the source lacks it.
public struct PDFTablePageCandidateReport: Sendable {
    public let candidates: [PDFTablePageCandidate]
    public let indexedHintPages: Int
    public let originalPagesChecked: Int
    public let wasLimited: Bool
}

enum IndexedTablePageShortlist {
    static let maxDocuments = 6
    static let maxIndexedChunks = 4_096
    static let maxPageTextBytes = 24_000
    static let maxSourceReads = 16
    static let maxPerDocument = 8
    static let maxReturned = 5

    struct Request {
        let headers: [String]
        let row: String
        let hasRowHeader: Bool
        private let indexedTerms: [NSRegularExpression]
        private let indexedRow: NSRegularExpression

        init?(rowHeader: String?, columns: [String], row: String) {
            guard (2...7).contains(columns.count), ([row] + columns + [rowHeader].compactMap { $0 }).allSatisfy({
                !$0.isEmpty && $0.utf8.count <= 160 && $0.count <= 64 && !$0.contains(where: \.isNewline)
            }) else { return nil }
            let exact = ([rowHeader].compactMap { $0 } + columns).map(Self.normalize)
            let row = Self.normalize(row)
            let phrases = exact + [row]
            let terms = phrases.compactMap(Self.boundary)
            guard !row.isEmpty, exact.allSatisfy({ !$0.isEmpty }), Set(exact).count == exact.count,
                  terms.count == phrases.count,
                  let rowStart = try? NSRegularExpression(pattern: #"^\#(NSRegularExpression.escapedPattern(for: row))\s+[+−-]?[0-9]"#)
            else { return nil }
            self.indexedTerms = terms
            self.indexedRow = rowStart
            self.headers = exact
            self.row = row
            self.hasRowHeader = rowHeader != nil
        }

        static func normalize(_ text: String) -> String {
            text.precomposedStringWithCanonicalMapping.lowercased()
                .split(whereSeparator: \.isWhitespace).joined(separator: " ")
        }

        private static let separator = #"[\p{L}\p{M}\p{N}]"#
        private static func boundary(_ text: String) -> NSRegularExpression? {
            try? NSRegularExpression(pattern: "(?<!" + separator + ")" +
                NSRegularExpression.escapedPattern(for: text) + "(?!" + separator + ")")
        }

        func hints(in text: [String]) -> (score: Int?, exceeded: Bool) {
            var byteCount = 0
            for chunk in text {
                byteCount += chunk.utf8.count + 1
                guard byteCount <= IndexedTablePageShortlist.maxPageTextBytes else { return (nil, true) }
            }
            let merged = text.joined(separator: "\n")
            let normalized = Self.normalize(merged)
            let range = NSRange(normalized.startIndex..., in: normalized)
            guard indexedTerms.allSatisfy({ $0.firstMatch(in: normalized, range: range) != nil }) else { return (nil, false) }
            let lines = merged.split(whereSeparator: \.isNewline).map { Self.normalize(String($0)) }
            let score = (lines.contains(headers.joined(separator: " ")) ? 2 : 0)
                + (lines.contains(where: {
                    indexedRow.firstMatch(in: $0, range: NSRange($0.startIndex..., in: $0)) != nil
                }) ? 1 : 0)
            return (score, false)
        }
    }
}
