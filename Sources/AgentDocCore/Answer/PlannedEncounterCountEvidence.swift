import Foundation

/// A literal, planned proximity encounter count. This is not an orbital schedule
/// parser, an inferred count, or a general natural-language definition.
struct PlannedEncounterCountEvidence {
    private let clause: String
    private let target: String
    private let activity: String

    init?(_ question: String) {
        let query = Self.flat(question)
        guard let parts = Self.groups(
            #"^how many ([a-z][a-z -]{0,30} flybys) of (?:the )?([a-z0-9][a-z0-9 '\-]{1,40}?) are planned during the ([a-z][a-z -]{1,32}?)\s*\??$"#, query
        ) else { return nil }
        let kind = Self.phrase(parts[0])
        let object = Self.phrase(parts[1])
        let plan = Self.phrase(parts[2])
        activity = #"(?<![a-z0-9-])"# + kind + #"(?![a-z0-9-])"#
        target = #"(?<![a-z0-9-])"# + object + #"(?![a-z0-9-])"#
        clause = #"^[^.!?;]{2,80}\bdesigned\s+a\s+"# + plan
            + #"\s+where\s+[^.!?;]{2,180}\bbring(?:s)?\s+(?:it|the\s+(?:spacecraft|probe|vehicle))\s+close\s+to\s+"#
            + #"(?:(?:the\s+)?(?:moon|planet|asteroid|comet)\s+)?"# + object
            + #"\s+for\s+([0-9]{1,6})\s+"# + kind + #"[.]?$"#
    }

    func answer(ranked: [DocumentSearchResult], originals: [DocumentChunk]) -> GroundedAnswer? {
        guard !originals.isEmpty, originals.count <= 512,
              originals.reduce(0, { $0 + $1.body.utf8.count }) <= 2_000_000,
              Set(originals.map(\.id)).count == originals.count else { return nil }
        var facts: [(DocumentChunk, String, String)] = []
        for original in originals {
            // A PDF line wrap is not a sentence boundary. Never stitch across
            // indexed chunks, physical pages or documents.
            let sentences = Self.flat(original.body)
                .replacingOccurrences(of: #"(?<=[.!?])\s+"#, with: "\n", options: .regularExpression)
                .components(separatedBy: .newlines)
            for sentence in sentences {
                guard Self.has(activity, sentence), Self.has(target, sentence) else { continue }
                guard let n = Self.groups(clause, sentence)?.first,
                      let count = Int(n), count > 0, String(count) == n,
                      sentence.utf8.count <= 340,
                      !Self.has(#"\b(?:no|not|never|none|unknown|unspecified|uncertain|if|unless|may|might|could|would|expected|estimated|approximately|rather|except|or)\b"#, sentence)
                else {
                    // Any other declaration with the same exact target and
                    // qualified activity is unresolved, including spelled
                    // counts and non-numeric uncertainty. Never ignore a
                    // competing form simply because its number did not parse.
                    return nil
                }
                facts.append((original, n, sentence))
            }
        }
        guard Set(facts.map { $0.1 }).count == 1,
              Set(facts.map { $0.0.documentID }).count == 1 else { return nil }
        for result in ranked.prefix(5) {
            guard let fact = facts.first(where: { $0.0.id == result.chunk.id }) else { continue }
            let original = fact.0, chunk = result.chunk
            guard original.documentID == chunk.documentID, original.ordinal == chunk.ordinal,
                  original.pageNumber == chunk.pageNumber, original.sourceLineRange == chunk.sourceLineRange,
                  original.citation == result.citation,
                  original.body.utf8.elementsEqual(chunk.body.utf8),
                  chunk.pageNumber > 0 || chunk.sourceLineRange != nil else { continue }
            return GroundedAnswer(state: .grounded, title: "원문에 명시된 답변", summary: fact.2,
                highlights: [], snippets: [EvidenceSnippet(title: chunk.title, body: chunk.body,
                    citation: result.citation, sourceChunkID: chunk.id)], confidenceLabel: "원문 확인", sourceCount: 1,
                footerNote: "같은 계획 문장에서 대상과 횟수를 확인했습니다.")
        }
        return nil
    }

    private static func flat(_ text: String) -> String { text.split(whereSeparator: \.isWhitespace).joined(separator: " ") }
    private static func phrase(_ text: String) -> String {
        text.split(whereSeparator: \.isWhitespace).map { NSRegularExpression.escapedPattern(for: String($0)) }.joined(separator: #"\s+"#)
    }
    private static func has(_ pattern: String, _ text: String) -> Bool {
        text.range(of: pattern, options: [.regularExpression, .caseInsensitive]) != nil
    }
    private static func groups(_ pattern: String, _ text: String) -> [String]? {
        guard let expression = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive),
              let match = expression.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) else { return nil }
        return (1..<match.numberOfRanges).map { i in Range(match.range(at: i), in: text).map { String(text[$0]) } ?? "" }
    }
}
