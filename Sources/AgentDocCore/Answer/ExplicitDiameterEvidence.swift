import Foundation

/// A literal English relation, not geometry inference or unit conversion.
struct ExplicitDiameterEvidence {
    private static let units = #"kilometers?|kilometres?|km|miles?|mi|centimeters?|centimetres?|cm|millimeters?|millimetres?|mm|meters?|metres?|m|inches?|inch|feet|foot|ft"#
    private static let ownerForm = #"[\p{L}\p{N}][\p{L}\p{M}\p{N} -]{0,78}"#
    private static let positiveNumber = #"(?:[0-9]{1,3}(?:,[0-9]{3}){1,3}|[0-9]{1,12})(?:\.[0-9]{1,8})?"#
    private static let trailingDistanceExclusion = #"(?:,\s*not\s+(?:how\s+far\b[^?]{1,64}|(?:its\s+)?distance(?:\s+[^?]{1,50})?))?"#
    private static let questions = [
        try! NSRegularExpression(pattern: #"(?i)^\s*what\s+is\s+the\s+diameter\s+of\s+(?<owner>\#(ownerForm))\s+in\s+(?<unit>\#(units))\#(trailingDistanceExclusion)\s*\??\s*$"#),
        try! NSRegularExpression(pattern: #"(?i)^\s*how\s+wide\s+is\s+(?<owner>\#(ownerForm))\s+across\s+(?:its|the)\s+cent(?:er|re)\s+in\s+(?<unit>\#(units))\#(trailingDistanceExclusion)\s*\??\s*$"#),
    ]
    private static let measurement = #"(?<value>\#(positiveNumber))\s+(?<unit>\#(units))(?:\s+\((?<equivalent>\#(positiveNumber))\s+(?<equivalentUnit>\#(units))\))?"#
    private static let heading = #"(?:(?:size|dimensions?|diameter)\s*:\s*)?"#
    private static let assertions = [
        try! NSRegularExpression(pattern: #"(?i)^\#(heading)(?<owner>\#(ownerForm))(?:\s+has\s+a\s+diameter\s+of|['’]s\s+diameter\s+is)\s+\#(measurement)\.?\s*$"#),
        try! NSRegularExpression(pattern: #"(?i)^\#(heading)with\s+a\s+diameter\s+of\s+\#(measurement),\s+(?<owner>\#(ownerForm))\s+is\s+(?<tail>[^;.!?]{1,130})[.!?]?\s*$"#),
    ]
    private static let tentative = try! NSRegularExpression(pattern: #"(?i)\b(?:if|unless|might|may|would|could|expected|proposed|planned|hypothetical|estimate(?:d)?|assuming|when|before|after|not|prototype)\b"#)
    private static let sentenceEnd = try! NSRegularExpression(pattern: #"(?<=[.!?])[ \t]+"#)
    private let owner: String
    private let ownerKey: String
    private let unitKey: String
    let retrievalQuery: String

    init?(_ query: String) {
        guard query.count <= 220 else { return nil }
        for rule in Self.questions {
            guard let match = rule.firstMatch(in: query, range: NSRange(query.startIndex..., in: query)),
                  let owner = Self.value("owner", in: match, text: query),
                  let unit = Self.value("unit", in: match, text: query) else { continue }
            let clean = Self.canonicalOwner(owner)
            guard !clean.isEmpty, !clean.contains(" and "), !clean.contains(" or ") else { return nil }
            self.owner = owner
            self.ownerKey = clean
            self.unitKey = Self.canonicalUnit(unit)
            self.retrievalQuery = "\(owner) diameter"
            return
        }
        return nil
    }

    func answer(from results: [DocumentSearchResult], sourceChunks: [DocumentChunk]) -> GroundedAnswer {
        let retained = Array(results.prefix(9))
        let ids = Set(retained.map(\.chunk.id))
        let original = Dictionary(sourceChunks.lazy.filter { ids.contains($0.id) }.map { ($0.id, $0) },
                                  uniquingKeysWith: { first, _ in first })
        struct Match {
            let amount: Decimal
            let literal: String
            let unit: String
            let snippet: EvidenceSnippet
        }
        var matches: [Match] = []
        for result in retained {
            guard let chunk = original[result.chunk.id], chunk.documentID == result.chunk.documentID,
                  chunk.body == result.chunk.body, chunk.body.utf8.count <= 12_000 else { continue }
            for line in chunk.body.split(whereSeparator: \.isNewline) {
                guard line.utf8.count <= 640 else { continue }
                for sentence in Self.sentences(String(line)) {
                    for assertion in Self.assertions {
                        guard let match = assertion.firstMatch(in: sentence, range: NSRange(sentence.startIndex..., in: sentence)),
                              let subject = Self.value("owner", in: match, text: sentence),
                              Self.canonicalOwner(subject) == ownerKey else { continue }
                        if let tail = Self.value("tail", in: match, text: sentence),
                           Self.tentative.firstMatch(in: tail, range: NSRange(tail.startIndex..., in: tail)) != nil { continue }
                        // If both printed fields employ the requested unit,
                        // admit both and let the conflict check fail closed.
                        for (valueField, unitField) in [("value", "unit"), ("equivalent", "equivalentUnit")] {
                            guard let unit = Self.value(unitField, in: match, text: sentence), Self.canonicalUnit(unit) == unitKey,
                                  let literal = Self.value(valueField, in: match, text: sentence),
                                  let number = Decimal(string: literal.replacingOccurrences(of: ",", with: ""), locale: Locale(identifier: "en_US_POSIX")),
                                  number > 0 else { continue }
                            matches.append(.init(amount: number, literal: literal, unit: unit,
                                snippet: .init(title: chunk.title, body: sentence, citation: chunk.citation,
                                               sourceChunkID: chunk.id)))
                        }
                    }
                }
            }
        }
        guard let first = matches.first else {
            return refusal("No retrieved statement verified this subject's diameter in the requested unit.")
        }
        guard matches.allSatisfy({ $0.amount == first.amount }) else {
            return refusal("Retrieved statements give conflicting diameters for this subject in the requested unit.")
        }
        return GroundedAnswer(state: .grounded, title: "Diameter found in the source",
            summary: "\(owner): \(first.literal) \(first.unit).", highlights: [], snippets: [first.snippet],
            confidenceLabel: "Exact source statement", sourceCount: 1,
            footerNote: "The source states this diameter and unit; no unit conversion was performed.")
    }

    private func refusal(_ summary: String) -> GroundedAnswer {
        GroundedAnswer(state: .insufficientEvidence, title: "Diameter not verified",
            summary: summary, highlights: [], snippets: [], confidenceLabel: "Insufficient evidence", sourceCount: 0,
            footerNote: "Distance, offset and measurements of other objects are not substitutes.")
    }

    private static func canonicalOwner(_ value: String) -> String {
        let words = value.lowercased().split(whereSeparator: \.isWhitespace)
        return (words.first == "the" ? words.dropFirst() : words[...]).joined(separator: " ")
    }

    private static func canonicalUnit(_ value: String) -> String {
        let value = value.lowercased()
        if value == "mi" || value.hasPrefix("mile") { return "mi" }
        if value == "km" || value.hasPrefix("kilomet") { return "km" }
        if value == "cm" || value.hasPrefix("centimet") { return "cm" }
        if value == "mm" || value.hasPrefix("millimet") { return "mm" }
        if value == "m" || value.hasPrefix("met") { return "m" }
        if value.hasPrefix("inch") { return "in" }
        return "ft"
    }

    private static func value(_ group: String, in match: NSTextCheckingResult, text: String) -> String? {
        Range(match.range(withName: group), in: text).map { String(text[$0]) }
    }

    private static func sentences(_ line: String) -> [String] {
        let text = line as NSString
        let separators = sentenceEnd.matches(in: line, range: NSRange(location: 0, length: text.length))
        var start = 0
        var slices: [String] = []
        for separator in separators {
            slices.append(text.substring(with: NSRange(location: start, length: separator.range.location - start)))
            start = NSMaxRange(separator.range)
        }
        slices.append(text.substring(from: start))
        return slices.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
    }
}
