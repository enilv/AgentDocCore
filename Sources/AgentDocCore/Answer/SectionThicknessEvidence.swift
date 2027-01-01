import Foundation

/// Narrow, original section-scope evidence for explicit pavement-style layer
/// questions. Adjacent proof requires a ranked heading, an exact authored
/// continuation, the same original physical page, and no new heading.
struct SectionThicknessEvidence {
    private enum Kind {
        case built, surveyTotal(date: String, instrument: String)
    }

    private let kind: Kind
    private let material: String
    private let section: String
    private let unit: String
    private static let sectionID = #"([a-z0-9]{1,6})"#
    private static let subject = #"([a-z0-9][a-z0-9 \-]{1,52}? layer)"#
    private static let unitName = #"(millimetres?|millimeters?|centimetres?|centimeters?|metres?|meters?|inches?|mm|cm|m)"#
    private static let surveyDate = #"([a-z]{3,9}\s+[0-9]{1,2}(?:st|nd|rd|th)?,\s+[1-2][0-9]{3})"#
    private static let number = #"(?:[0-9]{1,3}(?:,[0-9]{3})+|[0-9]{1,10})(?:\.[0-9]+)?"#

    init?(_ query: String) {
        let query = Self.flatten(query)
        let first = Self.groups(#"^what (?:is|was) the (?:actual )?as-built thickness of (?:the )?"#
            + Self.subject + " in section " + Self.sectionID + " in " + Self.unitName + #"\s*\??$"#, query)
        let second = Self.groups(#"^what (?:is|was) the (?:actual )?as-built thickness in "#
            + Self.unitName + " of (?:the )?" + Self.subject + " in section " + Self.sectionID + #"\s*\??$"#, query)
        if let g = first ?? second.map({ [$0[1], $0[2], $0[0]] }), let unit = Self.unitPattern(g[2]) {
            self.kind = .built; self.material = g[0]; self.section = g[1]; self.unit = unit
            return
        }
        guard let g = Self.groups(#"^what (?:is|was) the total "# + Self.subject + " thickness in " + Self.unitName
            + #" of the considered section "# + Self.sectionID
            + #" pavement with the ([a-z][a-z0-9 \-]{2,54}?) in the "# + Self.surveyDate + #" survey\s*\??$"#, query),
              let unit = Self.unitPattern(g[1]) else { return nil }
        self.kind = .surveyTotal(date: g[4], instrument: g[3])
        self.material = g[0]; self.section = g[2]; self.unit = unit
    }

    func answer(from results: [DocumentSearchResult], originals: [DocumentChunk]) -> GroundedAnswer {
        let sites = Set(results.map { Page(document: $0.chunk.documentID, number: $0.chunk.pageNumber) })
        let source = Dictionary(grouping: originals.filter { sites.contains(Page(document: $0.documentID, number: $0.pageNumber)) }) {
            Page(document: $0.documentID, number: $0.pageNumber)
        }
        var hits: [Hit] = []
        var seen = Set<UUID>()
        for result in results where seen.insert(result.chunk.id).inserted {
            let returned = result.chunk
            let rows = source[Page(document: returned.documentID, number: returned.pageNumber)] ?? []
            let matching = rows.filter { $0.id == returned.id }
            guard matching.count == 1, let original = matching.first, original.pageNumber > 0,
                  original.ordinal == returned.ordinal, original.citation == result.citation,
                  original.sourceLineRange == returned.sourceLineRange,
                  Data(original.body.utf8) == Data(returned.body.utf8), Self.bounded(original) else { continue }
            switch kind {
            case .built:
                hits += builtHits(original, rows: rows)
            case let .surveyTotal(date, instrument):
                hits += totalHits(original, date: date, instrument: instrument)
            }
        }
        let facts = Set(hits.map { Self.flatten($0.value).lowercased() })
        guard facts.count == 1, Set(hits.map(\.chunk.documentID)).count == 1, let hit = hits.first else {
            return GroundedAnswer(state: .insufficientEvidence, title: "Section measurement not verified",
                summary: "The original source does not establish one measurement for that exact section and layer.",
                highlights: [], snippets: [], confidenceLabel: "근거 부족", sourceCount: 0,
                footerNote: "Another section, layer or component cannot answer this measurement.")
        }
        return GroundedAnswer(state: .grounded, title: "Verified section measurement", summary: hit.value + "\n\n" + hit.excerpt,
            highlights: [], snippets: [EvidenceSnippet(title: hit.chunk.title, body: hit.chunk.body,
                citation: hit.chunk.citation, sourceChunkID: hit.chunk.id)], confidenceLabel: "원문 확인",
            sourceCount: 1, footerNote: "The cited original page contains the requested measurement.")
    }

    private struct Page: Hashable { let document: UUID; let number: Int }
    private struct Hit { let chunk: DocumentChunk; let value: String; let excerpt: String }

    private func builtHits(_ headingChunk: DocumentChunk, rows: [DocumentChunk]) -> [Hit] {
        let lines = headingChunk.body.components(separatedBy: .newlines)
        let heading = "^" + Self.phrase(material) + #"\s+thickness\s+in\s+sections?\s+"#
        let headingPattern = heading + Self.sectionID
            + #"(?:(\s+through\s+|\s+to\s+|\s+and\s+)"# + Self.sectionID + #")?\s*$"#
        let nextHeading = #"(?i)^\s*[a-z0-9][a-z0-9 \-]{1,65}\s+layer\s+(?:thickness|width|depth)\b|^\s*section\s+[a-z0-9]{1,6}\s*[:.\-]"#
        var hits: [Hit] = []
        let ordinal = headingChunk.ordinal.addingReportingOverflow(1)
        guard !ordinal.overflow else { return [] }
        let nextRows = rows.filter { $0.ordinal == ordinal.partialValue }
        for i in lines.indices {
            guard let scope = Self.groups(headingPattern, Self.flatten(lines[i])),
                  covers(scope) else { continue }
            let tail = Array(lines[(i+1)...])
            let scopedEnd = tail.indices.first { Self.isSectionBoundary(tail, at: $0, named: nextHeading) } ?? tail.endIndex
            let scoped = tail.prefix(scopedEnd)
            let local = Self.flatten(scoped.joined(separator: " "))
            hits += builtValues(local, source: headingChunk)
            guard scoped.count == lines.count - i - 1, !scope[1].lowercased().contains("and"),
                  nextRows.count == 1, let continuation = nextRows.first,
                  continuation.id != headingChunk.id, Self.bounded(continuation),
                  continuation.documentID == headingChunk.documentID, continuation.pageNumber == headingChunk.pageNumber,
                  Self.has(#"\bsections?\s+[a-z0-9]{1,6}\s+and\s+"# + Self.phrase(section) + #"\b|\bsections?\s+"#
                    + Self.phrase(section) + #"\b"#, local),
                  Self.has(#"\b(?:this figure|the [xyz]-axis|the figure)\s*$"#, local),
                  continuation.body.trimmingCharacters(in: .whitespacesAndNewlines).first?.isLowercase == true else { continue }
            let continuationLines = continuation.body.components(separatedBy: .newlines)
            // Cross only this exact adjacent continuation. Any new heading
            // rejects the entire continuation, not merely its suffix.
            guard !continuationLines.indices.contains(where: { Self.isSectionBoundary(continuationLines, at: $0, named: nextHeading) }) else { continue }
            let text = Self.flatten(continuation.body)
            guard text.utf8.count <= 1_400 else { continue }
            hits += builtValues(text, source: continuation)
        }
        return hits
    }

    private func covers(_ scope: [String]) -> Bool {
        guard scope.count == 3 else { return false }
        let (a, join, b) = (scope[0].uppercased(), scope[1].lowercased(), scope[2].uppercased())
        let target = section.uppercased()
        if a == target || b == target { return true }
        guard join.contains("through") || join.contains("to") else { return false }
        if let first = Int(a), let last = Int(b), let value = Int(target) {
            return first < last && value > first && value < last
        }
        let alphabet = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZ")
        guard a.count == 1, b.count == 1, target.count == 1,
              let first = alphabet.firstIndex(of: a.first!), let last = alphabet.firstIndex(of: b.first!),
              let value = alphabet.firstIndex(of: target.first!) else { return false }
        return first < last && value > first && value < last
    }

    private func builtValues(_ text: String, source: DocumentChunk) -> [Hit] {
        let pattern = #"(?:^|(?<=[.!?])\s+)the\s+as-built\s+thickness\s+in\s+section\s+"#
            + Self.phrase(section) + #"\s+(?:was found to be|was measured to be|was|is)\s+(?:approximately\s+)?"#
            + "(" + Self.number + #"\s*"# + unit + #")\s*(?=[.!?](?:\s|$)|$)"#
        return Self.values(pattern, text, source: source)
    }

    private func totalHits(_ original: DocumentChunk, date: String, instrument: String) -> [Hit] {
        // A total is not implied by sharing a page or by summing component
        // rows. The named setup sentence immediately precedes the stated total.
        guard let calendarDate = Self.datePattern(date) else { return [] }
        let setup = #"(?:^|(?<=[.!?])\s+)[^.!?]{0,150}\b(?:scans|measurements)\s+collected\s+on\s+"#
            + calendarDate + #",?\s+with\s+the\s+"# + Self.phrase(instrument)
            + #"\s+over\s+section\s+"# + Self.phrase(section)
            + #"\s+were\s+analyzed\s+to\s+estimate\s+the\s+"# + Self.phrase(material) + #"\s+thickness(?:es)?\.\s+"#
        let total = #"the\s+total\s+thickness\s+of\s+the\s+considered\s+pavement\s+section['’]s\s+"#
            + Self.phrase(material) + #"\s+(?:is|was)\s+("# + Self.number + #"\s*"# + unit
            + #")(?=\s*(?:,\s*divided\s+as\s+follows\b|[.!?](?:\s|$)|$))"#
        return Self.values(setup + total, Self.flatten(original.body), source: original)
    }

    private static func values(_ pattern: String, _ text: String, source: DocumentChunk) -> [Hit] {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive) else { return [] }
        return regex.matches(in: text, range: NSRange(text.startIndex..., in: text)).compactMap { match in
            guard let capture = Range(match.range(at: 1), in: text), let body = Range(match.range, in: text) else { return nil }
            return Hit(chunk: source, value: String(text[capture]), excerpt: String(text[body]).trimmingCharacters(in: .whitespaces))
        }
    }

    private static func isSectionBoundary(_ lines: [String], at index: Int, named: String) -> Bool {
        let line = lines[index].trimmingCharacters(in: .whitespaces)
        if has(named, line) || (line.count <= 72 && line.hasSuffix(":")) { return true }
        guard (4...68).contains(line.count), line.first?.isUppercase == true,
              !line.contains(where: { ".!?,".contains($0) }),
              let next = lines[(index+1)...].first(where: { !$0.trimmingCharacters(in: .whitespaces).isEmpty }) else { return false }
        // Lowercase in the next line is a normal PDF line wrap. A short
        // self-contained header followed by a new uppercase sentence is
        // conservatively treated as an intervening section.
        return next.trimmingCharacters(in: .whitespaces).first?.isUppercase == true
    }

    private static func datePattern(_ raw: String) -> String? {
        guard let fields = groups(#"^([a-z]{3,9})\s+([0-9]{1,2})(st|nd|rd|th)?,\s+([1-2][0-9]{3})$"#, raw),
              let day = Int(fields[1]), (1...31).contains(day),
              let month = ["january","february","march","april","may","june","july","august","september","october","november","december"]
                .firstIndex(of: fields[0].lowercased()), let year = Int(fields[3]) else { return nil }
        let calendar = Calendar(identifier: .gregorian)
        let components = DateComponents(year: year, month: month + 1, day: day)
        guard let date = calendar.date(from: components), calendar.component(.day, from: date) == day else { return nil }
        let ending = (11...13).contains(day % 100) ? "th" : ([1:"st",2:"nd",3:"rd"][day % 10] ?? "th")
        guard fields[2].isEmpty || fields[2].lowercased() == ending else { return nil }
        return phrase(fields[0]) + #"\s+"# + (day < 10 ? "0?" : "") + String(day)
            + "(?:" + ending + #")?,\s+"# + fields[3]
    }

    private static func unitPattern(_ name: String) -> String? {
        switch name.lowercased() {
        case "mm", "millimetre", "millimetres", "millimeter", "millimeters": return #"(?:mm|millimet(?:res?|ers?))"#
        case "cm", "centimetre", "centimetres", "centimeter", "centimeters": return #"(?:cm|centimet(?:res?|ers?))"#
        case "m", "metre", "metres", "meter", "meters": return #"(?:m|met(?:res?|ers?))"#
        case "inch", "inches": return #"(?:inches|inch|in)"#
        default: return nil
        }
    }
    private static func phrase(_ text: String) -> String {
        text.split(whereSeparator: \.isWhitespace)
            .map { NSRegularExpression.escapedPattern(for: String($0)) }.joined(separator: #"\s+"#)
    }
    private static func flatten(_ text: String) -> String { text.split(whereSeparator: \.isWhitespace).joined(separator: " ") }
    private static func bounded(_ row: DocumentChunk) -> Bool { row.body.utf8.count <= 4_096 }
    private static func has(_ pattern: String, _ text: String) -> Bool {
        text.range(of: pattern, options: [.regularExpression, .caseInsensitive]) != nil
    }
    private static func groups(_ pattern: String, _ text: String) -> [String]? {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive),
              let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) else { return nil }
        return (1..<match.numberOfRanges).map { i in Range(match.range(at: i), in: text).map { String(text[$0]) } ?? "" }
    }
}
