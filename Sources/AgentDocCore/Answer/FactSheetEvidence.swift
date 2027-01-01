import Foundation

/// Narrow English fact-sheet constructions. Quote only original text and
/// reject competing assertions, even when they fall below the visible hits.
struct FactSheetEvidence {
    private let assertion: NSRegularExpression
    private static let quantity = #"(?:[0-9]+(?:\.[0-9]+)?|one|two|three|four|five|six|seven|eight|nine|ten)(?: (?:hundred|thousand|million))?"#
    private static let length = #"(?:miles?|feet|foot|inches|(?:kilo|centi|milli)?met(?:ers?|res?)|km|cm|mm|m)"#

    init?(_ query: String) {
        let q = query.lowercased().split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard q.hasPrefix("how ") || q.hasPrefix("where ") else { return nil }
        func parse(_ pattern: String) -> [String]? {
            guard let regex = try? NSRegularExpression(pattern: "^" + pattern + #"\??$"#),
                  let match = regex.firstMatch(in: q, range: NSRange(q.startIndex..., in: q)) else { return nil }
            return (1..<match.numberOfRanges).compactMap { i in
                Range(match.range(at: i), in: q).map { NSRegularExpression.escapedPattern(for: String(q[$0])) }
            }
        }

        let noun = #"([a-z][a-z0-9-]*(?: [a-z0-9-]+){0,5}?)"#
        let pattern: String
        if let parts = parse("how wide is (?:the )?" + noun + " in (" + Self.length + ")") {
            // Size needs an explicit direction. A second unit is admissible
            // only within the same parenthesized measurement.
            let scalar = Self.quantity + " "
            let exact = scalar + parts[1]
            let other = scalar + Self.length
            let pair = "(?:" + exact + "(?: \\(" + other + "\\))?|" + other + " \\(" + exact + "\\))"
            pattern = #"(?m)^(?:the )?"# + parts[0] + #" (?:size: |is )"# + pair + #" (?:across|wide)\.?(?=$)"#
        } else if let parts = parse("how many ([a-z-]+) make up (?:the )?" + noun) {
            // A modifying adjective may intervene, but never a list or an
            // intervening quantity ("24 posts and 7 panels").
            let adjective = #"(?!(?:and|or|not|to|of|plus|per|without|excluding|including)\b)[a-z]+(?:-[a-z]+)?"#
            pattern = #"(?m)^(?:[a-z\x20-]{1,40}: )?(?:the )?"# + parts[1]
                + #" (?:consists of|is comprised of|is made up of|comprises) [1-9][0-9]{0,5} "#
                + "(?:" + adjective + " ){0,4}" + parts[0] + #"\.?(?=$)"#
        } else if let parts = parse("how far from " + noun + " was " + noun + " supposed to ([a-z-]+)") {
            let target = parts[1], action = parts[2]
            let distance = "(?:about |approximately )?" + Self.quantity + " " + Self.length
                + " (?:away )?from " + parts[0]
            // A generic subject must resolve to the same named entity in
            // the immediately preceding sentence and the local heading.
            let direct = target + " will " + action
            let contextual = #"(?m:^([a-z]+)\n)"# + target + #" is [^.!?]{1,120}\. "#
                + target + #"['’]s [^.!?]{1,150}\. (?:after [a-z\x20-]{1,55}, )?the \1 will travel to an? "# + action
            pattern = #"(?:^|(?<=[.!?]\s)|(?<=\n))(?:"# + direct + "|" + contextual + ") " + distance
                + #"(?: and [^.!?]{1,260})?\."#
        } else if let parts = parse(#"where (?:might|can|could) ((?:an?|the) [a-z-]+) ([a-z-]+(?: [a-z-]+){1,12})"#) {
            let link = #"(?:regions?|places?|areas?|sites?) where "# + parts[0] + " (?:can|could|might) " + parts[1]
            let definition = #"[a-z-]+(?: [a-z-]+){0,5} (?:is a|are) "#
            let location = #"[^.!?]{1,120} located in [^,;.!?]{1,70}, the "#
            pattern = #"(?:^|(?<=[.!?]\s)|(?<=\n))(?:"# + definition + "|" + location + ")" + link
                + #"(?:, and [^.!?]{1,110})?\."#
        } else { return nil }

        // Preserve line starts for fact labels, allowing PDF line wraps and
        // extraction separators only where the grammar permits whitespace.
        let flexible = pattern.replacingOccurrences(of: " ", with: #"[\s\u0003]+"#)
        guard let regex = try? NSRegularExpression(pattern: flexible, options: .caseInsensitive) else { return nil }
        assertion = regex
    }

    // A correction or counterexample may contain an otherwise exact assertion.
    // Include the preceding clause when PDF line wrapping creates a false start.
    private static let disqualifier = try! NSRegularExpression(
        pattern: #"\b(?:not|no|never|cannot|incorrect(?:ly)?|false(?:ly)?|inaccurate(?:ly)?|mistaken(?:ly)?|wrong(?:ly)?|misleading|disputed|retracted|obsolete|superseded|unverified|hypothetical|unless|except|rather than|instead of)\b"#,
        options: .caseInsensitive)

    func select(_ ranked: [DocumentSearchResult], originals: [DocumentChunk]) -> (DocumentSearchResult, String)? {
        guard originals.count <= 256 else { return nil }
        var selected: (DocumentSearchResult, String)?
        for original in originals {
            let body = original.body
            guard body.utf8.count <= 8192 else { return nil }
            for match in assertion.matches(in: body, range: NSRange(body.startIndex..., in: body)) {
                guard selected == nil, let range = Range(match.range, in: body),
                      let hit = ranked.prefix(5).first(where: { $0.chunk.id == original.id }),
                      hit.chunk.documentID == original.documentID, hit.chunk.ordinal == original.ordinal,
                      hit.chunk.pageNumber == original.pageNumber, hit.chunk.sourceLineRange == original.sourceLineRange,
                      hit.citation == original.citation, hit.chunk.body.utf8.elementsEqual(body.utf8),
                      original.pageNumber > 0 || original.sourceLineRange != nil else { return nil }
                let before = body[..<range.lowerBound]
                let start = before.lastIndex(where: { ".!?".contains($0) }).map { body.index(after: $0) } ?? body.startIndex
                guard Self.disqualifier.firstMatch(in: body, range: NSRange(start..<range.upperBound, in: body)) == nil
                    else { return nil }
                selected = (hit, String(body[range]))
            }
        }
        return selected
    }
}
