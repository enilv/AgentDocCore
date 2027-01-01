import Foundation

/// The unit of a per-output lifecycle cost must occur in the original
/// definition of that same lifecycle cost. Bare units are not definitions.
struct MethodUnitEvidence {
    private let pattern: NSRegularExpression
    private let subjectPattern: NSRegularExpression

    init?(_ query: String) {
        let query = query.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard let request = Self.match(
            #"^what monetary unit does (?:the|this) methodology use to express average lifetime ([a-z][a-z -]{1,44}?) cost per unit of ([a-z][a-z -]{2,56}?)\s*\?$"#, query),
              request.count == 2, let outputHead = request[1].split(separator: " ").first else { return nil }

        let activity = Self.phrase(request[0])
        let output = Self.phrase(request[1])
        let subject = "(?:" + activity + "|" + Self.phrase(String(outputHead)) + ")"
        let titleWord = #"[a-z][a-z-]*\s+"#
        let namedCost = "((?:" + titleWord + #"){1,10}[a-z][a-z-]*(?:\s+\([a-z0-9-]{2,14}\))?)"#
        let denominator = #"[A-Zμµmklghst][A-Za-z0-9μµ²³⁴⁵^-]{0,12}"#
        let unit = #"((?:[£$€₩¥]|GBP|USD|EUR|KRW|JPY|CAD|AUD)\s*/\s*"# + denominator + ")"
        let source = #"(?m)(?:^\h*|(?<=[.!?])\s+)(?:the\s+)?"# + namedCost
            + #"\s+(?:is|means)\s+the\s+(?:discounted\s+)?lifetime\s+cost\s+of\s+[^.!?;:]{1,140}?\b"#
            + activity + #"\b[^.!?;:]{0,60}?,\s+(?:and\s+)?expressed\s+as\s+(?:a|the)\s+cost\s+per\s+unit\s+of\s+"#
            + output + #"\s+\("# + unit + #"\)\s*(?=[.!?](?:\s|$)|$)"#
        guard let pattern = try? NSRegularExpression(pattern: source, options: .caseInsensitive),
              let subjectPattern = try? NSRegularExpression(pattern: #"(?=.*\bcost\b).*\b"# + subject + #"\b"#,
                  options: [.caseInsensitive, .dotMatchesLineSeparators]) else { return nil }
        self.pattern = pattern
        self.subjectPattern = subjectPattern
    }

    func answer(from results: [DocumentSearchResult], originals: [DocumentChunk]) -> GroundedAnswer {
        let ids = Set(results.map(\.chunk.id))
        let source = Dictionary(grouping: originals.filter { ids.contains($0.id) }, by: \.id)
        var seen = Set<UUID>()
        var hits: [(DocumentSearchResult, String)] = []
        for result in results where seen.insert(result.chunk.id).inserted {
            let chunk = result.chunk
            guard let originals = source[chunk.id], originals.count == 1, let original = originals.first,
                  original.documentID == chunk.documentID, original.pageNumber == chunk.pageNumber,
                  original.ordinal == chunk.ordinal, original.sourceLineRange == chunk.sourceLineRange,
                  original.citation == result.citation, Data(original.body.utf8) == Data(chunk.body.utf8),
                  chunk.pageNumber > 0 || chunk.sourceLineRange != nil, chunk.body.utf8.count <= 16_384 else { continue }
            let text = chunk.body.precomposedStringWithCanonicalMapping
            for match in pattern.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
                guard let label = Range(match.range(at: 1), in: text), let unit = Range(match.range(at: 2), in: text) else { continue }
                let named = String(text[label])
                guard subjectPattern.firstMatch(in: named, range: NSRange(named.startIndex..., in: named)) != nil else { continue }
                hits.append((result, String(text[unit])))
            }
        }
        guard let (result, unit) = hits.first, Set(hits.map { $0.0.chunk.documentID }).count == 1,
              Set(hits.map { $0.1.filter { !$0.isWhitespace } }).count == 1 else {
            return GroundedAnswer(state: .insufficientEvidence, title: "Methodology unit not verified",
                summary: "The source did not explicitly give one monetary unit for the requested lifetime cost and output.",
                highlights: [], snippets: [], confidenceLabel: "근거 부족", sourceCount: 0,
                footerNote: "Units from a nearby chart, fee or different output are not substitutes.")
        }
        return GroundedAnswer(state: .grounded, title: "Original methodology unit", summary: unit,
            highlights: [], snippets: [EvidenceSnippet(title: result.chunk.title, body: result.chunk.body,
                citation: result.citation, sourceChunkID: result.chunk.id)], confidenceLabel: "원문 확인",
            sourceCount: 1, footerNote: "The original cost definition reports this monetary unit per output.")
    }

    private static func phrase(_ text: String) -> String {
        text.split(whereSeparator: \.isWhitespace).map { NSRegularExpression.escapedPattern(for: String($0)) }
            .joined(separator: #"\s+"#)
    }

    private static func match(_ expression: String, _ text: String) -> [String]? {
        guard let regex = try? NSRegularExpression(pattern: expression, options: .caseInsensitive),
              let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) else { return nil }
        return (1..<match.numberOfRanges).compactMap { index in
            Range(match.range(at: index), in: text).map { String(text[$0]) }
        }
    }
}
