import Foundation

/// One field's availability depends on its named file format. A prose
/// statement about general compatibility cannot replace a format-specific cell.
struct TwoFormatFieldEvidence {
    private static let format = #"[a-z0-9][a-z0-9.-]*(?:[-_][a-z0-9]+)*"#
    private static let quantity = #"[a-z0-9][a-z0-9 ,()’'/-]{2,90}?"#
    private let targetFormat: String
    private let field: String

    init?(_ question: String) {
        let q = question.trimmingCharacters(in: .whitespacesAndNewlines)
        let formatTail = #"(?: (?:weather|data|input|source))? file"#
        let directChoice = #"(?:taken straight|taken directly|read directly|available directly)"#
        let derivedChoice = #"(?:derived from other values|inferred from other (?:values|fields)|calculated from other values)"#
        let withFormat = #"^in (?:the )?("# + Self.format + ")" + formatTail
            + #",\s+can (?:you|we) read ("# + Self.quantity
            + #") (?:as[- ]is|directly|straight away),?\s+or is (?:it|that (?:measure|measurement|value|field)) (?:worked out|inferred|derived|calculated) from other (?:values|fields|readings|[a-z]+ readings)[?]?$"#
        let withQuantity = #"^is ("# + Self.quantity + ") " + directChoice + #" from (?:the )?("#
            + Self.format + ")" + formatTail + " or " + derivedChoice + #"[?]?$"#
        if let captures = Self.groups(withFormat, q), captures.count == 2 {
            targetFormat = captures[0].lowercased()
            field = captures[1]
        } else if let captures = Self.groups(withQuantity, q), captures.count == 2 {
            targetFormat = captures[1].lowercased()
            field = captures[0]
        } else { return nil }
    }

    /// Normal-incidence beam radiation has an explicit geometric relationship:
    /// a solar beam striking a surface facing the sun. This equivalence is
    /// confined to the field name; it never expands the source format or value.
    private func matchesField(_ value: String) -> Bool {
        let requested = Self.words(field)
        let named = Self.words(value)
        if requested == named { return true }
        let roles = Set(requested.split(separator: " ").map(String.init))
        let reference = Set(named.split(separator: " ").map(String.init))
        let perpendicular = roles.contains("perpendicular") ||
            (roles.contains("surface") && roles.contains("facing") && roles.contains("sun"))
        let strikes = !roles.isDisjoint(with: ["hitting", "striking", "falling", "incident"])
        let fieldNamed = reference.isSuperset(of: ["beam", "normal"]) &&
            !reference.isDisjoint(with: ["radiation", "irradiance"]) &&
            reference.isSubset(of: ["direct", "beam", "normal", "solar", "radiation", "irradiance"])
        let descriptors: Set<String> = ["the", "a", "of", "on", "to", "that", "is", "at", "by", "sun", "solar",
            "radiation", "irradiance", "beam", "rays", "light", "hitting", "striking", "falling", "incident",
            "a", "facing", "surface", "perpendicular", "normal", "direct", "ray"]
        return roles.contains("beam") && strikes && perpendicular && fieldNamed && roles.isSubset(of: descriptors)
    }

    private struct Row {
        let proof: String
        let cell: String
        let column: String
    }

    private func verifiedRows(_ body: String) -> [Row] {
        let lines = body.components(separatedBy: .newlines)
        guard lines.count <= 180 else { return [] }
        let column = #"("# + Self.format + #")(?:\s+(?:weather|data|input|source))?\s+file"#
        let header = #"^\s*(?:external\s+)?(?:factor|field|metric|quantity|parameter)\s+"# + column + #"\s+"# + column + #"\s*$"#
        let choices = #"(?<![a-z])(?:not\s+included\s+in\s+file|included\s+in\s+file|provided\s+directly|(?:inferred|derived|calculated)\s+from)(?![a-z])"#
        let qualifier = try? NSRegularExpression(pattern: #"^(?:and|plus|or)\s+[^.!?;]{3,100}$"#, options: .caseInsensitive)
        guard let statuses = try? NSRegularExpression(pattern: choices, options: .caseInsensitive) else { return [] }
        let columns = lines.indices.compactMap { i -> (Int,[String])? in
            guard let names = Self.groups(header, lines[i]), names.count == 2,
                  names[0].lowercased() != names[1].lowercased() else { return nil }
            return (i,names)
        }
        guard columns.count == 1, let schema = columns.first else { return [] }
        let names = schema.1.map { $0.lowercased() }
        guard let position = names.firstIndex(of: targetFormat) else { return [] }

        var proofs: [Row] = []
        for rowIndex in (schema.0+1)..<lines.count {
            let raw = lines[rowIndex].trimmingCharacters(in: .whitespaces)
            if raw.isEmpty { continue }
            if Self.has(#"^\s*(?:table|figure|section)\s+[0-9]+"#, raw) { break }
            let hits = statuses.matches(in: raw, range: NSRange(raw.startIndex..., in: raw))
            guard hits.count == 2,
                  let a = Range(hits[0].range, in: raw), let b = Range(hits[1].range, in: raw) else { continue }
            let variable = raw[..<a.lowerBound].trimmingCharacters(in: .whitespaces)
            guard matchesField(variable) else { continue }
            let first = raw[a.lowerBound..<b.lowerBound].trimmingCharacters(in: .whitespaces)
            var last = raw[b.lowerBound...].trimmingCharacters(in: .whitespaces)
            let next = rowIndex + 1
            var quote = raw
            if next < lines.count, Self.has(#"^(?:inferred|derived|calculated)\s+from\b"#, last) {
                let tail = lines[next].trimmingCharacters(in: .whitespaces)
                if qualifier?.firstMatch(in: tail, range: NSRange(tail.startIndex..., in: tail)) != nil,
                   statuses.firstMatch(in: tail, range: NSRange(tail.startIndex..., in: tail)) == nil {
                    last += " " + tail
                    quote += "\n" + tail
                }
            }
            guard Self.validCell(first), Self.validCell(last) else { continue }
            // Preserve original header and row to make the column association
            // independently inspectable. Never promote another candidate.
            proofs.append(Row(proof: lines[schema.0] + "\n" + quote, cell: [first,last][position],
                              column: schema.1[position]))
        }
        return proofs
    }

    private static func validCell(_ value: String) -> Bool {
        has(#"^(?:(?:not )?included in file|provided directly|(?:inferred|derived|calculated) from [a-z0-9][a-z0-9 /()%-]{2,160})$"#, value)
    }

    private func directClaims(_ body: String) -> [Row] {
        let file = #"((?:"# + Self.format + #")(?:\s+(?:weather|data|input|source))?\s+file)"#
        let start = #"(?m)(?:^\h*|(?<=[.!?;])\h+)"#
        let end = #"(?=\s*[.!?;](?:\s|$)|\s*$)"#
        let direct = start + "(" + Self.quantity + #")\s+is\s+(?:taken directly|read directly|available directly|included)\s+(?:from|in)\s+(?:the\s+)?"# + file + end
        let derived = start + #"for\s+(?:the\s+)?"# + file + #",\s+("# + Self.quantity
            + #")\s+is\s+((?:derived|calculated|inferred)\s+from\s+[a-z0-9][a-z0-9 /()-]{2,100})"# + end
        var rows: [Row] = []
        for (pattern, derivedRoute) in [(direct, false), (derived, true)] {
            guard let regex = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive) else { continue }
            for hit in regex.matches(in: body, range: NSRange(body.startIndex..., in: body)) {
                guard let p = Range(hit.range, in: body),
                      let f = Range(hit.range(at: derivedRoute ? 1 : 2), in: body),
                      let m = Range(hit.range(at: derivedRoute ? 2 : 1), in: body),
                      body[f].split(whereSeparator: \.isWhitespace).first?.lowercased() == targetFormat,
                      matchesField(String(body[m])) else { continue }
                let evidence = String(body[p]).trimmingCharacters(in: .whitespacesAndNewlines)
                let cell = derivedRoute ? Range(hit.range(at: 3), in: body).map { String(body[$0]) } : "included in file"
                guard let cell, Self.validCell(cell) else { continue }
                rows.append(Row(proof: evidence, cell: cell, column: targetFormat))
            }
        }
        return rows
    }

    func answer(from results: [DocumentSearchResult]) -> GroundedAnswer {
        let byCell = results.flatMap { result in verifiedRows(result.chunk.body).map { (result, $0) } }
        let byClause = results.flatMap { result in directClaims(result.chunk.body).map { (result, $0) } }
        let matching = byCell + byClause
        guard let (source, proof) = matching.first,
              matching.allSatisfy({ $0.0.chunk.documentID == source.chunk.documentID && Self.words($0.1.cell) == Self.words(proof.cell) }) else {
            return GroundedAnswer(state: .insufficientEvidence, title: "Format-specific field not verified",
                summary: "The selected source does not establish the requested field's availability for that file format.",
                highlights: [], snippets: [], confidenceLabel: "Insufficient evidence", sourceCount: 0,
                footerNote: "A related format or general compatibility statement was not used as proof.")
        }
        return GroundedAnswer(state: .grounded, title: source.chunk.documentTitle,
            summary: proof.column + " file: " + proof.cell + "\n\n" + proof.proof, highlights: [],
            snippets: [EvidenceSnippet(title: source.chunk.title, body: source.chunk.body,
                                       citation: source.citation, sourceChunkID: source.chunk.id)],
            confidenceLabel: "Direct source evidence", sourceCount: 1, footerNote: "The source explicitly connects the selected field and file format.")
    }

    private static func words(_ text: String) -> String {
        text.lowercased().split(whereSeparator: { !$0.isLetter && !$0.isNumber }).joined(separator: " ")
    }

    private static func has(_ pattern: String, _ text: String) -> Bool {
        text.range(of: pattern, options: [.regularExpression, .caseInsensitive]) != nil
    }

    private static func groups(_ pattern: String, _ text: String) -> [String]? {
        guard let compiled = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]),
              let match = compiled.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) else { return nil }
        return (1..<match.numberOfRanges).compactMap { Range(match.range(at: $0), in: text).map { String(text[$0]) } }
    }
}
