import Foundation

/// Verifies a literal minimum electrical output in a named operating period,
/// with an explicitly contrasted initial/other output. No inferred units,
/// conversions or general optimization of physical systems.
struct ScopedMinimumPowerEvidence {
    private let scope: String
    private let contrast: String
    private let proofPattern: String
    private static let number = #"(?:[0-9]{1,3}(?:,[0-9]{3})+|[0-9]{1,9})"#

    init?(_ question: String) {
        guard let parts = Self.groups(#"^what minimum (?:electrical|electric|power) output is the system designed to (?:sustain|provide|deliver) (?:throughout|through|during) (?:the )?([a-z][a-z -]{1,40}?),?\s+(?:as opposed to|rather than) (?:its|the system['’]s) output ([a-z][a-z -]{1,40}?)\s*\??$"#,
            Self.flat(question)), parts[0].lowercased() != parts[1].lowercased(),
            !Self.has(#"\b(?:not|except|unless|if|or|unknown)\b"#, parts.joined(separator: " ")) else { return nil }
        scope = Self.wordPhrase(parts[0])
        contrast = Self.wordPhrase(parts[1])
        proofPattern = #"^(the system|it) is designed to (?:provide|sustain|deliver) at least ("# + Self.number
            + #")\s+watts?\s+(?:throughout|through|during)\s+(?:(?:the|its)\s+|[a-z0-9][a-z0-9 -]{0,45}['’]s\s+)?"#
            + Self.phrase(parts[0]) + #"\s*\.$"#
    }

    func answer(ranked: [DocumentSearchResult], originals: [DocumentChunk]) -> GroundedAnswer? {
        guard !originals.isEmpty, originals.count <= 512,
              originals.reduce(0, { $0 + $1.body.utf8.count }) <= 2_000_000,
              Set(originals.map(\.id)).count == originals.count else { return nil }
        var facts: [(DocumentChunk, Int, String)] = []
        for row in originals {
            // Only natural sentence boundaries inside one exact indexed chunk.
            // Never join unrelated physical pages, table rows or documents.
            let sentences = Self.flat(row.body)
                .replacingOccurrences(of: #"(?<=[.!?])\s+"#, with: "\n", options: .regularExpression)
                .components(separatedBy: .newlines)
            for i in sentences.indices {
                let statement = sentences[i]
                // A competing or unresolved electrical declaration for the
                // same exact period blocks admission, even outside top five.
                guard Self.has(scope, statement), Self.has(#"\b(?:watts?|kilowatts?|megawatts?|wattage|electrical output|electric output|power output|minimum output|minimum power)\b|\b[0-9][0-9,]*(?:\.[0-9]+)?\s*(?:W|kW|MW)\b"#, statement) else { continue }
                guard statement.utf8.count <= 190,
                      let parts = Self.groups(proofPattern, statement), let minimum = Self.integer(parts[1]),
                      minimum > 0, i + 1 < sentences.count else { return nil }
                let pronoun = parts[0].lowercased() == "it"
                if pronoun {
                    // 'It' is not enough. Demand an immediately preceding
                    // unambiguous, bounded system subject and purpose clause.
                    guard i > 0, Self.has(#"(?:^|\bso\s+|\btherefore\s+)the system\s+(?:accounts for that|compensates for (?:this|that)|is sized for (?:this|that))\.$"#, sentences[i-1]),
                          !Self.has(#"\b(?:not|no|never|if|unless|may|might|could|or)\b"#, sentences[i-1]) else { return nil }
                }
                let other = sentences[i+1]
                let outputPattern = #"\bthe\s+([a-z][a-z -]{0,35}?)\s+(?:(?:is|are)\s+expected\s+to\s+)?(?:generates?|provides?|produces?|delivers?)\s+(?:(?:about|around|approximately)\s+)?("# + Self.number + #")\s+watts?\s*\.$"#
                guard other.utf8.count <= 240, Self.has(contrast, other), !Self.has(scope, other),
                      !Self.has(#"\b(?:not|no|never|if|unless|or|unknown)\b"#, other),
                      let alternative = Self.groups(outputPattern, other),
                      let otherValue = Self.integer(alternative[1]), otherValue > 0, otherValue != minimum else { return nil }
                let alternativeSubject = alternative[0].lowercased()
                if alternativeSubject != "system" {
                    // A different subject is accepted only with literal local
                    // coreference: named earlier in the same chunk, and its
                    // head noun in the preceding system-compensation clause.
                    guard pronoun, i > 1, let head = alternativeSubject.split(separator: " ").last,
                          Self.has(Self.wordPhrase(String(head)), sentences[i-1]),
                          Self.has(Self.wordPhrase(alternativeSubject), sentences[i-2]) else { return nil }
                }
                facts.append((row, minimum, statement))
            }
        }
        guard Set(facts.map { $0.1 }).count == 1,
              Set(facts.map { $0.0.documentID }).count == 1 else { return nil }
        for result in ranked.prefix(5) {
            guard let fact = facts.first(where: { $0.0.id == result.chunk.id }) else { continue }
            let original = fact.0, chunk = result.chunk
            guard original.documentID == chunk.documentID, original.ordinal == chunk.ordinal,
                  original.pageNumber == chunk.pageNumber, original.sourceLineRange == chunk.sourceLineRange,
                  original.citation == result.citation, original.body.utf8.elementsEqual(chunk.body.utf8),
                  chunk.pageNumber > 0 || chunk.sourceLineRange != nil else { continue }
            return GroundedAnswer(state: .grounded, title: "원문에 명시된 답변", summary: fact.2,
                highlights: [], snippets: [EvidenceSnippet(title: chunk.title, body: chunk.body,
                    citation: result.citation, sourceChunkID: chunk.id)], confidenceLabel: "원문 확인", sourceCount: 1,
                footerNote: "원문의 명시된 운영 기간과 최소 출력만 인용했습니다.")
        }
        return nil
    }

    private static func integer(_ value: String) -> Int? {
        let raw = value.replacingOccurrences(of: ",", with: "")
        guard let n = Int(raw), String(n) == raw else { return nil }
        return n
    }
    private static func flat(_ text: String) -> String { text.split(whereSeparator: \.isWhitespace).joined(separator: " ") }
    private static func phrase(_ text: String) -> String {
        text.split(whereSeparator: \.isWhitespace).map { NSRegularExpression.escapedPattern(for: String($0)) }.joined(separator: #"\s+"#)
    }
    private static func wordPhrase(_ text: String) -> String { #"(?<![a-z0-9-])"# + phrase(text) + #"(?![a-z0-9-])"# }
    private static func has(_ pattern: String, _ text: String) -> Bool {
        text.range(of: pattern, options: [.regularExpression, .caseInsensitive]) != nil
    }
    private static func groups(_ pattern: String, _ text: String) -> [String]? {
        guard let expression = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive),
              let match = expression.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) else { return nil }
        return (1..<match.numberOfRanges).map { i in Range(match.range(at: i), in: text).map { String(text[$0]) } ?? "" }
    }
}
