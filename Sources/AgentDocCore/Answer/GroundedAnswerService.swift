import Foundation

public enum GroundedAnswerState: String, Sendable {
    case sample = "샘플"
    case grounded = "근거 확인"
    case insufficientEvidence = "근거 부족"
    case noDocuments = "문서 없음"

    public var iconSystemName: String {
        switch self {
        case .sample:
            "sparkles"
        case .grounded:
            "checkmark.seal.fill"
        case .insufficientEvidence:
            "exclamationmark.triangle.fill"
        case .noDocuments:
            "doc.badge.plus"
        }
    }
}

/// Only explicit Korean scalar width questions. Ownership is literal; a
/// vehicle accessory is not the vehicle and a power value is not a length.
private struct ExplicitWidthRequest {
    private let owner: String

    init?(query: String) {
        guard let parts = Self.captures(#"^\s*(.+?)의\s*(?:전폭|너비|폭)(?:은|는)\s*(?:얼마인가요|몇\s*[가-힣]+인가요)[?？]?\s*$"#, query) else { return nil }
        owner = Self.compact(parts[0])
    }

    static func isWidthLabel(_ label: String) -> Bool {
        ["전폭", "너비", "폭"].contains(compact(label))
    }

    func matchesOwner(_ candidate: String) -> Bool {
        Self.compact(candidate) == owner
    }

    static func hasLengthValue(_ value: String, tableLabel: String? = nil) -> Bool {
        if value.range(of: #"^\s*(?:약\s*)?\d+(?:[.,]\d+)*\s*(?:mm|cm|m)(?=$|\s|[.,;!?)]|입니다|이다|이며|이고)"#,
                       options: [.regularExpression, .caseInsensitive]) != nil { return true }
        // A numeric cell may use the explicit unit in its own width column,
        // never a neighboring column, heading or unrelated sentence's unit.
        guard let tableLabel,
              tableLabel.range(of: #"^\s*(?:전폭|너비|폭)\s*\(\s*(?:mm|cm|m)\s*\)\s*$"#,
                               options: [.regularExpression, .caseInsensitive]) != nil else { return false }
        return value.range(of: #"^\s*\d+(?:[.,]\d+)*\s*$"#, options: .regularExpression) != nil
    }

    func supports(_ text: String) -> Bool {
        text.components(separatedBy: .newlines).contains { line in
            guard let parts = Self.captures(#"^\s*(.+?)의\s*(전폭|너비|폭)(?:은|는)\s*(.*)$"#, line) else { return false }
            return matchesOwner(parts[0]) && Self.hasLengthValue(parts[2])
        }
    }

    private static func compact(_ text: String) -> String { text.lowercased().filter { !$0.isWhitespace } }
    private static func captures(_ pattern: String, _ text: String) -> [String]? {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive),
              let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..<text.endIndex, in: text)) else { return nil }
        return (1..<match.numberOfRanges).compactMap {
            Range(match.range(at: $0), in: text).map { String(text[$0]) }
        }
    }
}

/// Narrow fallback proof for explicit English answer shapes: a named
/// attribution, a share of a named whole, or a duration in a specified unit.
private enum ExplicitFallbackProof {
    case authorship(String)
    case percentage(whole: String, contributor: String)
    case duration(subject: String, unit: String)
    case labeledScalar(patterns: [String])
    case approvedDate(patterns: [String])

    init?(_ query: String) {
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if let title = Self.groups(#"^who\s+(?:wrote|authored)\b.*?\btitled\s+(.+?)(?:\s+in\s+(?:this|the|that)\s+(?:pdf|document|file|report))?\s*[?]?$"#, text).first,
           let title = Self.subject(title) {
            self = .authorship(title)
            return
        }
        let share = Self.groups(#"^(?:what|which)\s+(?:percentage|percent)\s+of\s+(.+?)\s+(?:is|was|are|were)\s+(?:attributed\s+to|from|due\s+to|supplied\s+by)\s+(.+?)\s*[?]?$"#, text)
        if share.count == 2, let whole = Self.subject(share[0]), let contributor = Self.subject(share[1]) {
            self = .percentage(whole: whole, contributor: contributor)
            return
        }
        let time = Self.groups(#"^how many\s+(?:(millions?|billions?|thousands?)\s+of\s+)?(seconds?|minutes?|hours?|days?|weeks?|months?|years?)\s+(?:does|did|can|will)\s+(?:(?:the\s+)?(?:pdf|document|file|report)\s+say\s+)?(.+?)\s+(?:(?:can|will|did|does)\s+)?(?:take|last)\s*[?]?$"#, text)
        if time.count == 3, let subject = Self.subject(time[2]) {
            let unit = Self.singular(time[1]) + "s?"
            let scale = time[0].isEmpty ? "" : #"\s+"# + Self.singular(time[0]) + #"s?(?:\s+of)?\s+"#
            self = .duration(subject: subject, unit: scale.isEmpty ? #"\s*"# + unit : scale + unit)
            return
        }
        let scopedSubject = #"([^?;,]{2,95}?)(?:\s+(?:in|during|under)\s+([^?;,]{2,65}?))?\s*[?]?$"#
        let length = #"(milli(?:metres?|meters?)|centi(?:metres?|meters?)|metres?|meters?|millimetres?|millimeters?|mm|cm|m|inches?|feet|foot)"#
        let dimension = Self.groups(#"^what\s+(thickness|width|height|depth|diameter|length|clearance)\s+in\s+"# + length + #"\s+is\s+(?:required|specified|given|listed)\s+for\s+"# + scopedSubject, text)
        if dimension.count == 4, let owner = Self.subject(dimension[2]), let unit = Self.lengthUnit(dimension[1]) {
            let amountUnit = #"(?:is|was|:|=)\s*(?:approximately\s+|about\s+)?\d[\d,]*(?:\.\d+)?\s*"# + unit
            self = .labeledScalar(patterns: Self.scalarPatterns(label: Self.phrasePattern(dimension[0]), subject: owner, condition: dimension[3], value: amountUnit))
            return
        }
        let serial = Self.groups(#"^what\s+([a-z][a-z0-9 -]{0,60}?\bserial\s+number|serial\s+number)\s+is\s+(?:required|specified|given|listed)\s+for\s+"# + scopedSubject, text)
        if serial.count == 3, let owner = Self.subject(serial[1]) {
            let serialValue = #"(?:is|was|:|=)\s*(?=[a-z0-9-]*\d)[a-z0-9]+(?:-[a-z0-9]+)*"#
            self = .labeledScalar(patterns: Self.scalarPatterns(label: Self.phrasePattern(serial[0]), subject: owner, condition: serial[2], value: serialValue))
            return
        }
        let count = Self.groups(#"^how\s+many\s+([a-z][a-z0-9 -]{0,70}?s\b)\s+are\s+(?:required|specified|provided|listed)\s+for\s+"# + scopedSubject, text)
        if count.count == 3, let owner = Self.subject(count[1]) {
            let q = #"\d+|one|two|three|four|five|six|seven|eight|nine|ten"#
            let object = Self.phrasePattern(String(count[0].dropLast()))
            // Both a labeled count and an explicit quantified part declaration work.
            let label = String(object.dropLast(#"(?![\w])"#.count)) + #"s?\s+(?:count|total)\b"#
            let quantity = #"(?:is|was|:|=)\s*(?:"# + q + ")"
            let declaration = #"^\s*(?:"# + q + #")\s+"# + Self.phrasePattern(count[0])
                + #"\s+are\s+(?:required|specified|provided|listed)\s+for\s+(?:the\s+)?"#
                + Self.phrasePattern(owner) + Self.conditionSuffix(count[2]) + #"\s*\.?\s*$"#
            self = .labeledScalar(patterns: Self.scalarPatterns(label: label, subject: owner, condition: count[2], value: quantity) + [declaration])
            return
        }
        let approvalDate = Self.groups(#"^what\s+([a-z][a-z0-9 -]{0,60}?\bdate|date)\s+is\s+approved\s+for\s+"# + scopedSubject, text)
        if approvalDate.count == 3, let owner = Self.subject(approvalDate[1]) {
            let date = #"\d{4}-\d{2}-\d{2}"#
            let label = Self.phrasePattern(approvalDate[0])
            let affirmative = Self.scalarPatterns(label: #"approved\s+"# + label, subject: owner,
                condition: approvalDate[2], value: #"(?:is|was|:|=)\s*"# + date)
            let explicitApproval = Self.scalarPatterns(label: label, subject: owner,
                condition: approvalDate[2], value: #"(?:is|was)\s+(?:explicitly\s+)?approved\s+(?:as|for)\s+"# + date)
            self = .approvedDate(patterns: affirmative + explicitApproval)
            return
        }
        let approvalActor = Self.groups(#"^who\s+approved\s+"# + scopedSubject, text)
        if approvalActor.count == 2, let object = Self.subject(approvalActor[0]) {
            let namedToken = #"(?!(?:the|a|an|responsible|acting|chief|senior|lead|approving|production|project|technical|safety|shift|office|operations|authorized|designated|company|committee|manager|officer|director|supervisor|administrator|department|board|team|staff|authority)(?![\p{L}]))(?-i:[\p{Lu}][\p{L}’'-]{1,30})"#
            let person = namedToken + #"\s+"# + namedToken + #"(?:\s+"# + namedToken + ")?"
            let target = #"(?:the\s+)?"# + Self.phrasePattern(object)
            let scope = Self.conditionSuffix(approvalActor[1])
            let active = #"^\s*"# + person + #"\s+(?:explicitly\s+)?approved\s+"# + target + scope + #"\s*\.?\s*$"#
            let passive = #"^\s*"# + target + scope + #"\s+(?:was|were|is|are)\s+approved\s+by\s+"# + person + #"\s*\.?\s*$"#
            self = .labeledScalar(patterns: [active, passive])
            return
        }
        return nil
    }

    func accepts(_ statement: String, chunk: DocumentChunk) -> Bool {
        let lines = statement.components(separatedBy: "\n").filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
        // Diagram PDF chunks often contain many unrelated one-line labels.
        // A number from one label must not satisfy text from another.
        let matchable = lines.count > 4 ? lines : [statement]
        let clauses = matchable.flatMap {
            $0.replacingOccurrences(of: #"(?<=[?!;])\s+|(?<=[.])\s+(?=[A-Z])"#,
                with: "\u{001F}", options: .regularExpression).components(separatedBy: "\u{001F}")
        }
        let amount = #"(?<![\w.])(?:\d[\d,]*(?:\.\d+)?|one|two|three|four|five|six|seven|eight|nine|ten|several|hundreds?)"#
        switch self {
        case .authorship(let title):
            let documentName = (chunk.documentTitle as NSString).deletingPathExtension
            let ownTitle = Self.subject(documentName) == title || Self.subject(chunk.title) == title
            let label = #"^\s*(?:authors?|byline|written\s+by|prepared\s+by)\s*[:：-]?\s+[\p{L}][^\n]+"#
            let t = Self.phrasePattern(title)
            let relation = t + #"\s*(?:[”"'’]\s*)?(?:(?:was|is)\s+)?(?:written|authored|prepared)\s+by\s+[\p{L}]"#
            let authored = #"\b(?:authors?\s+of|credit\s+for)\s+(?:[“"']\s*)?(?:the\s+)?"# + t + #"\s*(?:[”"'’]\s*)?(?:is|are|:|：)\s*[\p{L}]"#
            return clauses.contains { (ownTitle && Self.has(label, $0)) || Self.has(relation, $0) || Self.has(authored, $0) }
        case .percentage(let whole, let contributor):
            let w = Self.phrasePattern(whole), c = Self.phrasePattern(contributor)
            let percent = amount + #"\s*(?:%|percent\b)"#
            let ofWhole = percent + #"\s+of\s+(?:the\s+)?"# + w
            let attributed = ofWhole + #"\s+(?:is|was|are|were|comes?|came)\s+(?:attributed\s+to|from|due\s+to|supplied\s+by)\s+(?:the\s+)?"# + c
            let supplied = c + #"\s+(?:accounts?\s+for|accounted\s+for|contributes?|contributed|supplies|supplied|provides?|provided)\s+"# + ofWhole
            return clauses.contains { Self.has(attributed, $0) || Self.has(supplied, $0) }
        case .duration(let subject, let unit):
            let predicate = #"\s+(?:(?:can|will|may|typically)\s+)?(?:takes?|took|lasts?|lasted)\s+(?:about\s+|approximately\s+|up\s+to\s+)?"#
            let durations = Self.phrasePattern(subject) + predicate + amount + unit + #"\b"#
            return clauses.contains { Self.has(durations, $0) }
        case .approvedDate(let patterns):
            return clauses.contains { clause in
                let parts = Self.groups(#"(?<!\d)(\d{4})-(\d{2})-(\d{2})(?!\d)"#, clause).map { Int($0) }
                guard patterns.contains(where: { Self.has($0, clause) }), parts.count == 3, let year = parts[0], let month = parts[1], let day = parts[2] else { return false }
                let calendar = Calendar(identifier: .gregorian)
                let input = DateComponents(year: year, month: month, day: day)
                guard (1900...2199).contains(year), let date = calendar.date(from: input) else { return false }
                let output = calendar.dateComponents([.year, .month, .day], from: date)
                return output.year == year && output.month == month && output.day == day
            }
        case .labeledScalar(let patterns):
            // Explicit support only; never pull a unit or identifier from a nearby sentence.
            return clauses.contains { clause in
                patterns.contains { Self.has($0, clause) }
            }
        }
    }

    fileprivate static func lengthUnit(_ raw: String) -> String? {
        let unit: String
        switch raw.lowercased() {
        case "mm", "millimetre", "millimetres", "millimeter", "millimeters": unit = #"mm|millimet(?:res?|ers?)"#
        case "cm", "centimetre", "centimetres", "centimeter", "centimeters": unit = #"cm|centimet(?:res?|ers?)"#
        case "m", "metre", "metres", "meter", "meters": unit = #"m|met(?:res?|ers?)"#
        case "inch", "inches": unit = #"in(?:\.|ch(?:es)?)?"#
        case "foot", "feet": unit = #"ft\.?|foot|feet"#
        default: return nil
        }
        return "(?:" + unit + ")"
    }

    fileprivate static func conditionSuffix(_ condition: String) -> String {
        condition.isEmpty ? "" : #"\s+(?:in|during|under)\s+"# + phrasePattern(condition)
    }

    fileprivate static func scalarPatterns(label: String, subject: String, condition: String, value: String) -> [String] {
        let head = #"^\s*(?:the\s+)?"# + label + #"\s+(?:for|of)\s+(?:the\s+)?"# + phrasePattern(subject)
        let suffix = #"\s*\.?\s*$"#
        let scope = conditionSuffix(condition)
        let scopedLabel = head + scope + #"\s*"# + value + suffix
        return condition.isEmpty ? [scopedLabel] : [scopedLabel, head + #"\s*"# + value + scope + suffix]
    }

    private static func singular(_ value: String) -> String {
        value.lowercased().hasSuffix("s") ? String(value.lowercased().dropLast()) : value.lowercased()
    }

    fileprivate static func subject(_ raw: String) -> String? {
        let normalized = raw.lowercased().replacingOccurrences(of: "’", with: "'")
        let words = normalized.split { !$0.isLetter && !$0.isNumber && $0 != "'" }
        let core = words.drop(while: { ["the", "a", "an", "this", "that"].contains($0) })
        let text = core.joined(separator: " ")
        return text.count >= 3 && core.count <= 14 ? text : nil
    }

    fileprivate static func phrasePattern(_ phrase: String) -> String {
        let target = phrase.split(separator: " ").map {
            NSRegularExpression.escapedPattern(for: String($0)).replacingOccurrences(of: "'", with: "['’]")
        }.joined(separator: #"[\s-]+"#)
        return #"(?<![\w])"# + target + #"(?![\w])"#
    }

    private static func has(_ pattern: String, _ text: String) -> Bool {
        text.range(of: pattern, options: [.regularExpression, .caseInsensitive]) != nil
    }

    fileprivate static func groups(_ pattern: String, _ text: String) -> [String] {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]),
              let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) else { return [] }
        return (1..<match.numberOfRanges).map { index in
            Range(match.range(at: index), in: text).map { String(text[$0]) } ?? ""
        }
    }
}

/// Same original chunk, explicit definition plus an independently valid named
/// measurement. Does not rewrite the query, source or ranking.
/// Typed numeric evidence in a printed list. Only the immediately scoped,
/// original bullet may link a literal name to "this layer"; no alias expansion.
private struct ScopedDimensionBullet {
    struct Hit {
        let source: DocumentSearchResult
        let quote: String
    }

    static func select(_ query: String, results: [DocumentSearchResult],
                       originals: [DocumentChunk]) -> Hit? {
        let parts = ExplicitFallbackProof.groups(
            #"^what\s+thickness\s+in\s+(\w+)\s+is\s+(?:specified|required|listed)\s+for\s+(?:the\s+)?([a-z0-9][a-z0-9 -]{3,75}?)\s+in\s+(?:the\s+)?([a-z0-9][a-z0-9 -]{4,72})\s*\?$"#, query)
        guard parts.count == 3, let unit = ExplicitFallbackProof.lengthUnit(parts[0]),
              results.count <= 5, !results.isEmpty else { return nil }
        let identified = ExplicitFallbackProof.groups(#"^([a-z]{1,4}-?[0-9]{1,6}|[0-9]{1,6}-[a-z]{1,4})\s+(.+?)\s+(subbase|base|layer|course)$"#, parts[1])
        let scopeWithCount = ExplicitFallbackProof.groups(
            #"^(\d{1,2}|one|two|three|four|five|six|seven|eight|nine|ten|eleven|twelve)\s+(.+)$"#, parts[2])
        let words = ["one", "two", "three", "four", "five", "six", "seven", "eight", "nine", "ten", "eleven", "twelve"]
        let count = scopeWithCount.first.flatMap { Int($0) ?? words.firstIndex(of: $0.lowercased()).map { $0 + 1 } }
        let requestedScope = count == nil ? parts[2] : scopeWithCount[1]
        let scope = ExplicitFallbackProof.phrasePattern(requestedScope)
        let list = #"(?i)\b(?:were|are|was|is)\s+used\s+in\s+(?:the\s+)?"# + scope + #"(?:\s*\([^):]{1,160}\))?\s*:\s*$"#
        let value = #"\d{1,5}(?:\.\d{1,4})?\s*"# + unit
        var hits: [Hit] = []
        for row in results {
            let source = row.chunk
            let matches = originals.filter { $0.id == source.id }
            guard matches.count == 1, let original = matches.first,
                  original.documentID == source.documentID, original.pageNumber == source.pageNumber,
                  original.ordinal == source.ordinal, original.sourceLineRange == source.sourceLineRange,
                  original.citation == row.citation, original.body.utf8.elementsEqual(source.body.utf8),
                  (source.pageNumber > 0 || source.sourceLineRange != nil), original.body.utf8.count <= 4_096 else { continue }
            let here = original.body.components(separatedBy: .newlines)
            guard let first = here.firstIndex(where: isBullet) else { continue }
            let prior = source.pageNumber > 0 && source.ordinal > 0 ? originals.filter { row in
                row.documentID == source.documentID && row.ordinal == source.ordinal - 1
                    && row.pageNumber == source.pageNumber
            } : []
            let before: [String]
            if first > 0 { before = Array(here[..<first]) }
            else if prior.count == 1, let predecessor = prior.first, predecessor.body.utf8.count <= 1_600 {
                let lines = predecessor.body.components(separatedBy: .newlines)
                guard let bullet = lines.firstIndex(where: isBullet),
                      let lastBullet = lines.lastIndex(where: isBullet),
                      lines[(lastBullet + 1)...].allSatisfy({ line in
                          let text = line.trimmingCharacters(in: .whitespaces)
                          return !text.hasSuffix(":") && text.first?.isLowercase == true
                      }),
                      joined(lines[lastBullet...]).hasSuffix(".") else { continue }
                // An immediately adjacent original PDF chunk may supply
                // only the active list heading, never the numeric text.
                guard identified.count == 3 else { continue }
                before = Array(lines[..<bullet])
            } else { continue }
            guard joined(before).range(of: list, options: .regularExpression) != nil else { continue }

            let indices = here.indices.filter { isBullet(here[$0]) }
            for (offset, start) in indices.enumerated() {
                let end = indices.indices.contains(offset + 1) ? indices[offset + 1] : here.count
                let bullet = joined(here[start..<end])
                guard bullet.utf8.count <= 610 else { continue }
                if let count, identified.count == 3, let normalizedMaterial = ExplicitFallbackProof.subject(identified[1]) {
                    let material = ExplicitFallbackProof.phrasePattern(normalizedMaterial)
                    let item = ExplicitFallbackProof.phrasePattern(identified[0])
                    let category = ExplicitFallbackProof.phrasePattern(identified[2])
                    let clause = #"(?i)^[•●]\s*"# + material + #"\s+"# + category + #":\s*(?:a|the)\s+"#
                        + item + #"\s+"# + material + #"\s+(?:layer|course|base|subbase)\s+(?:was|is)\s+used\s+in\s+"#
                        + String(count) + #"\s+sections?\s+at\s+a\s+thickness\s+of\s+"# + value + #"\s*\.\s*$"#
                    if let span = bullet.range(of: clause, options: .regularExpression) {
                        hits.append(Hit(source: row, quote: String(bullet[span])))
                    }
                } else if count == nil {
                    let subject = ExplicitFallbackProof.phrasePattern(parts[1])
                    let head = #"^[•●]\s*"# + subject + #"\s*\((?-i:[A-Z]{2,8})\):\s*"#
                    guard let title = bullet.range(of: head, options: [.regularExpression, .caseInsensitive]) else { continue }
                    let detail = String(bullet[title.upperBound...])
                    let match = #"(?i)(?:^|(?<=\.)\s+)the\s+thickness\s+of\s+this\s+layer\s+(?:was|is)\s+(?:kept\s+constant\s+at|set\s+at|measured\s+at)\s+"# + value + #"\s*\.\s*$"#
                    guard let span = detail.range(of: match, options: .regularExpression) else { continue }
                    let priorText = String(detail[..<span.lowerBound])
                    // A second structural antecedent or competing scalar loses proof.
                    guard priorText.range(of: #"\b(?:layers?|courses?|subbases?|bases?|slabs?|overlays?|membranes?|liners?|linings?|thickness)\b|\d\s*(?:mm|cm|inch(?:es)?)\b|[():;]"#,
                                          options: [.regularExpression, .caseInsensitive]) == nil else { continue }
                    hits.append(Hit(source: row, quote: bullet))
                }
            }
        }
        guard hits.count == 1 else { return nil }
        return hits[0]
    }

    private static func isBullet(_ line: String) -> Bool { line.hasPrefix("•") || line.hasPrefix("●") }
    private static func joined(_ lines: some Sequence<String>) -> String {
        lines.joined(separator: " ").split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }
}

private enum LocalDimensionAlias {
    private static func koreanDefinition(in line: String) -> LiteralAliasDefinition? {
        LiteralAliasDefinition.korean(in: line)
    }

    private static func definitions(in line: String) -> [LiteralAliasDefinition] {
        LiteralAliasDefinition.english(in: line)
    }

    private static func koreanQuery(_ query: String) -> [String] {
        ExplicitFallbackProof.groups(#"^\s*(?:([가-힣0-9 -]{2,35}?)에서\s+)?([가-힣][가-힣0-9 -]{1,65}?)의\s*(전폭|너비|폭)(?:은|는)\s*몇\s*(밀리미터|센티미터|미터)인가요\s*[?？]?\s*$"#, query)
    }

    private static func englishQuery(_ query: String) -> [String] {
        ExplicitFallbackProof.groups(#"^what\s+(thickness|width|height|depth|length|clearance)\s+in\s+(\w+)\s+is\s+(?:required|specified|given|listed)\s+for\s+([^?;,]{2,95}?)(?:\s+(?:in|during|under)\s+([^?;,]{2,65}?))?\s*[?]?$"#, query)
    }

    /// The same exact field/condition/unit and three-line original-definition
    /// checks, but applied only to already retrieved proof candidates. The
    /// actor validates source-wide uniqueness from the indexed edition.
    static func indexedCandidate(query: String, results: [DocumentSearchResult],
                                 publications: [UUID: IndexedAliasPublication]) -> IndexedAliasCandidate? {
        guard !publications.isEmpty, !results.isEmpty, results.count <= 5 else { return nil }
        let ko = koreanQuery(query)
        let en = englishQuery(query)
        let language: LiteralAliasDefinition.Language
        let owner: String
        if ko.count == 4 {
            language = .ko
            owner = ko[1]
        } else if en.count == 4, en[2].trimmingCharacters(in: .whitespaces)
                    .range(of: #"^[A-Z]{2,8}$"#, options: .regularExpression) == nil {
            language = .en
            owner = en[2]
        } else { return nil }
        guard let normal = ExplicitFallbackProof.subject(owner) else { return nil }
        var originals: [DocumentChunk] = []
        var total = 0
        for row in results {
            let source: DocumentChunk
            if let publication = publications[row.chunk.documentID] {
                guard let original = publication.original(for: row) else { return nil }
                source = original
            } else {
                // Unpublished/short results participate only as competing
                // passages, and cannot themselves yield this indexed proof.
                source = row.chunk
            }
            let length = source.body.utf8.count
            guard length <= 49_152 - total else { return nil }
            originals.append(source); total += length
        }
        let selected = language == .ko
            ? selectKoreanWidth(query: query, results: results, sourceChunks: originals)
            : select(query: query, results: results, sourceChunks: originals)
        guard let (row, quote) = selected, let publication = publications[row.chunk.documentID],
              let original = publication.original(for: row) else { return nil }
        let definitions = Set(splitLines(original.body).flatMap { line in
            language == .ko ? (koreanDefinition(in: line).map { [$0] } ?? []) : self.definitions(in: line)
        }.filter { $0.phrase == normal })
        guard definitions.count == 1, let definition = definitions.first,
              let lookup = publication.catalog.request(language: language, owner: owner, code: definition.code) else { return nil }
        return .init(publicationID: publication.generation, lookup: lookup, source: row, quote: quote)
    }

    // Hangul initial letters do not imply a Latin acronym. Only a complete
    // standalone parenthetical definition in original text establishes it.
    static func selectKoreanWidth(query: String, results: [DocumentSearchResult], sourceChunks: [DocumentChunk]) -> (DocumentSearchResult, String)? {
        let groups = koreanQuery(query)
        guard groups.count == 4, let owner = ExplicitFallbackProof.subject(groups[1]),
              let documents = originalsInScope(results: results, chunks: sourceChunks) else { return nil }
        let unit = ["밀리미터": "(?:mm|밀리미터)", "센티미터": "(?:cm|센티미터)", "미터": "(?:m|미터)"][groups[3]]
        guard let unit else { return nil }
        let condition = groups[0].isEmpty ? "" : ExplicitFallbackProof.phrasePattern(groups[0]).replacingOccurrences(of: #"(?![\w])"#, with: "") + #"에서\s+"#
        var selected: (DocumentSearchResult, String)?
        for row in results {
            let chunk = row.chunk
            let source = documents[chunk.documentID, default: []]
            guard sameOriginal(row, source: source) else { continue }
            let allLines = source.flatMap { splitLines($0.body) }
            let definitions = Set(allLines.compactMap(koreanDefinition(in:)))
            let candidates = definitions.filter { $0.phrase == owner }
            guard candidates.count == 1, let binding = candidates.first,
                  definitions.filter({ $0.code == binding.code }).count == 1 else { continue }
            let marker = #"\([ \t]*"# + NSRegularExpression.escapedPattern(for: binding.code) + #"[ \t]*\)"#
            // An unparsed second use as a parenthetical expansion may signal
            // another meaning; never silently discard potentially conflicting text.
            guard allLines.allSatisfy({ line in
                line.range(of: marker, options: .regularExpression) == nil || koreanDefinition(in: line) == binding
            }) else { continue }
            let rule = #"^\s*"# + condition + binding.code + #"의\s*"# + groups[2]
                + #"(?:은|는)\s*(?:약\s*)?\d+(?:[.,]\d+)*\s*"# + unit + #"(?:입니다|이다|예요)?\s*\.?\s*$"#
            let lines = splitLines(chunk.body)
            for (index, line) in lines.enumerated() where index > 0 {
                guard lines[max(0, index - 3)..<index].contains(where: { koreanDefinition(in: $0) == binding }),
                      line.range(of: rule, options: .regularExpression) != nil else { continue }
                guard selected == nil else { return nil }
                selected = (row, line)
            }
        }
        return selected
    }

    private static func originalsInScope(results: [DocumentSearchResult], chunks: [DocumentChunk]) -> [UUID: [DocumentChunk]]? {
        let resultDocuments = Set(results.map(\.chunk.documentID))
        var originals: [UUID: [DocumentChunk]] = [:]
        var totalBytes = 0
        for original in chunks where resultDocuments.contains(original.documentID) {
            totalBytes += original.body.utf8.count
            guard totalBytes <= 49_152, originals[original.documentID, default: []].count < 24 else { return nil }
            originals[original.documentID, default: []].append(original)
        }
        return originals
    }

    private static func sameOriginal(_ result: DocumentSearchResult, source: [DocumentChunk]) -> Bool {
        let row = result.chunk
        let matching = source.filter { $0.id == row.id }
        guard matching.count == 1, let original = matching.first else { return false }
        return Data(original.body.utf8) == Data(row.body.utf8) && original.citation == result.citation
            && original.pageNumber == row.pageNumber && original.ordinal == row.ordinal
            && original.sourceLineRange == row.sourceLineRange && (row.pageNumber > 0 || row.sourceLineRange != nil)
    }

    static func select(query: String, results: [DocumentSearchResult], sourceChunks: [DocumentChunk]) -> (DocumentSearchResult, String)? {
        let parts = englishQuery(query)
        guard parts.count == 4, let owner = ExplicitFallbackProof.subject(parts[2]),
              let unit = ExplicitFallbackProof.lengthUnit(parts[1]), !results.isEmpty else { return nil }
        let resultDocuments = Set(results.map(\.chunk.documentID))
        var byDocument: [UUID: [DocumentChunk]] = [:]
        var totalBytes = 0
        for original in sourceChunks where resultDocuments.contains(original.documentID) {
            totalBytes += original.body.utf8.count
            guard totalBytes <= 49_152, byDocument[original.documentID, default: []].count < 24 else { return nil }
            byDocument[original.documentID, default: []].append(original)
        }
        let bindingsByDocument = byDocument.mapValues { originals in
            Set(originals.flatMap { splitLines($0.body).flatMap(definitions(in:)) })
        }
        let codeOwner = parts[2].trimmingCharacters(in: .whitespaces)
        if codeOwner.range(of: #"^[A-Z]{2,8}$"#, options: .regularExpression) != nil {
            // For a bare acronym no competing meaning in the retrieved
            // document scope may be inferred away.
            let senses = Set(bindingsByDocument.values.flatMap { $0 }.filter { $0.code == codeOwner })
            guard senses.count == 1 else { return nil }
        }
        var selected: (DocumentSearchResult, String)?
        for row in results {
            let chunk = row.chunk
            let originals = byDocument[chunk.documentID, default: []].filter { $0.id == chunk.id }
            guard originals.count == 1, let original = originals.first,
                  original.body == chunk.body, original.citation == row.citation,
                  original.pageNumber == chunk.pageNumber, original.ordinal == chunk.ordinal,
                  original.sourceLineRange == chunk.sourceLineRange,
                  chunk.pageNumber > 0 || chunk.sourceLineRange != nil else { continue }
            let local = bindingsByDocument[chunk.documentID, default: []]
            let candidates = local.filter { $0.phrase == owner || $0.code == codeOwner }
            guard candidates.count == 1, let binding = candidates.first,
                  local.filter({ $0.code == binding.code || $0.phrase == binding.phrase }).count == 1 else { continue }
            let target = binding.phrase == owner ? binding.code.lowercased() : binding.phrase
            let quantity = #"(?:is|was|:|=)\s*(?:approximately\s+|about\s+)?\d[\d,]*(?:\.\d+)?\s*"# + unit
            let rules = ExplicitFallbackProof.scalarPatterns(label: ExplicitFallbackProof.phrasePattern(parts[0]),
                subject: target, condition: parts[3], value: quantity)
            let lines = splitLines(chunk.body)
            for (index, line) in lines.enumerated() where index > 0 {
                let near = lines[max(0, index - 3)..<index]
                guard near.contains(where: { definitions(in: $0).contains(binding) }),
                      rules.contains(where: { line.range(of: $0, options: [.regularExpression, .caseInsensitive]) != nil }) else { continue }
                guard selected == nil else { return nil }
                selected = (row, line)
            }
        }
        return selected
    }

    private static func splitLines(_ text: String) -> [String] {
        text.components(separatedBy: .newlines).map { $0.trimmingCharacters(in: .whitespaces) }
    }

}

/// Only explicit named service-fee questions. A matching purpose and
/// amount do not make a neighboring product's charge applicable.
private struct NamedServiceFeeProof {
    private let patterns: [String]

    init?(_ query: String) {
        let ko = ExplicitFallbackProof.groups(
            #"^\s*([가-힣A-Za-z0-9 -]{2,72}?)의\s+([가-힣 ]{2,28}?)(?:은|는|이|가)\s*얼마(?:인가요|입니까|예요|에요|야)?\s*[?？]?\s*$"#, query)
        if ko.count == 2, let service = EvidenceVocabulary.serviceFees.first(where: { variants in
            variants.contains { Self.compact($0) == Self.compact(ko[1]) }
        }) {
            let subject = Self.phrase(ko[0])
            let fee = "(?:" + Set(service.map(Self.compact)).sorted().map { name in
                name.map { NSRegularExpression.escapedPattern(for: String($0)) }.joined(separator: #"\s*"#)
            }.joined(separator: "|") + ")"
            let amount = #"(?:\d[\d,]*(?:\.\d+)?\s*(?:억\s*원|만\s*원|천\s*원|원)|무료|면제)"#
            let tail = #"(?:(?:입니다|이다|이에요|예요|에요|으로\s*정해져\s*있습니다))?\s*\.?\s*$"#
            patterns = [#"^\s*"# + subject + #"(?:의\s*|\s+)"# + fee
                + #"(?:(?:은|는|이|가)\s*|\s*[:：=]\s*)"# + amount + tail]
            return
        }
        let service = #"(inspection|maintenance|installation|repair|replacement|delivery|shipping|removal|transportation)"#
        let en = ExplicitFallbackProof.groups(
            #"^\s*(?:what\s+is\s+the\s+|how\s+much\s+is\s+the\s+)"# + service
            + #"\s+(?:fee|cost|charge)\s+(?:for|of)\s+(?:the\s+)?([a-z0-9][a-z0-9 '-]{1,71}?)\s*\??\s*$"#, query)
        guard en.count == 2,
              en[1].range(of: #"\b(?:per|with|without|before|after|during|under)\b"#, options: [.regularExpression, .caseInsensitive]) == nil
        else { return nil }
        let owner = Self.phrase(en[1])
        let fee = NSRegularExpression.escapedPattern(for: en[0]) + #"\s+(?:fee|cost|charge)"#
        let amount = #"(?:[$£€]\s*\d[\d,]*(?:\.\d+)?|\d[\d,]*(?:\.\d+)?\s*(?:USD|GBP|EUR|dollars?|pounds?|euros?)|free|waived)"#
        let end = #"\s*\.?\s*$"#
        let predicate = #"\s*(?:is\s+|was\s+|:\s*|=\s*)"# + amount + end
        patterns = [#"^\s*(?:the\s+)?"# + fee + #"\s+(?:for|of)\s+(?:the\s+)?"# + owner + predicate,
                    #"^\s*(?:the\s+)?"# + owner + #"(?:'s|’s)?\s+"# + fee + predicate]
    }

    func accepts(_ statement: String) -> Bool {
        patterns.contains { statement.range(of: $0, options: [.regularExpression, .caseInsensitive]) != nil }
    }

    private static func compact(_ value: String) -> String { value.filter { !$0.isWhitespace } }

    private static func phrase(_ value: String) -> String {
        value.split(whereSeparator: \.isWhitespace).map { NSRegularExpression.escapedPattern(for: String($0)) }
            .joined(separator: #"\s+"#)
    }
}

/// A retrieved timing rule must bind the requested label, subject, applicability
/// condition and scalar in one clause. Rank alone cannot resolve conflicting rules.
private struct ApplicableTimingEvidence {
    let condition: String
    let metric: String
    let subject: String

    init?(_ query: String) {
        let pieces = Self.groups(
            #"^\s*(?:for\s+([^,?]{2,80}),\s*)?what\s+([\p{L}\p{N} -]{0,70}\b(?:period|interval|window|duration))\s+applies\s+to\s+([^,?]{2,80}?)\s*\??\s*$"#,
            query
        )
        guard pieces.count == 3 else { return nil }
        (condition, metric, subject) = (pieces[0], pieces[1], Self.withoutArticle(pieces[2]))
    }

    func select(_ results: [DocumentSearchResult]) -> (DocumentSearchResult, String)? {
        let applicability = #"(?:(?:in|during|under|for)\s+([^;!?]+?)\s+)?"#
        let pattern = #"^(?:the\s+)?"# + Self.phrase(metric) + #"\s+for\s+(?:the\s+)?"#
            + Self.phrase(subject) + #"\s+"# + applicability
            + #"(?:is|was)\s+(\d+(?:\.\d+)?)\s+(seconds?|minutes?|hours?|days?|weeks?|months?|years?)\.?$"#
        var chosen: (DocumentSearchResult, String)?
        var established: String?
        for result in results {
            let clauses = result.chunk.body.replacingOccurrences(of: #"(?<=[.!?])\s+|\n+"#,
                with: "\u{001F}", options: .regularExpression).components(separatedBy: "\u{001F}")
            for clause in clauses {
                let statement = clause.trimmingCharacters(in: .whitespacesAndNewlines)
                let groups = Self.groups(pattern, statement)
                guard groups.count == 3, let magnitude = Decimal(string: groups[1], locale: Locale(identifier: "en_US_POSIX")),
                      condition.isEmpty || Self.normalize(groups[0]) == Self.normalize(condition) else { continue }
                let unit = groups[2].lowercased()
                let quantity = "\(magnitude)|" + (unit.hasSuffix("s") ? String(unit.dropLast()) : unit)
                guard established == nil || established == quantity else { return nil }
                established = quantity
                if chosen == nil { chosen = (result, statement) }
            }
        }
        return chosen
    }

    private static func withoutArticle(_ value: String) -> String {
        value.replacingOccurrences(of: #"^the\s+"#, with: "", options: [.regularExpression, .caseInsensitive])
    }

    private static func normalize(_ value: String) -> String {
        value.lowercased().split(whereSeparator: { $0.isWhitespace || $0 == "-" }).joined(separator: " ")
    }

    private static func phrase(_ value: String) -> String {
        normalize(value).split(separator: " ").map { NSRegularExpression.escapedPattern(for: String($0)) }
            .joined(separator: #"[\s-]+"#)
    }

    private static func groups(_ pattern: String, _ value: String) -> [String] {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive),
              let match = regex.firstMatch(in: value, range: NSRange(value.startIndex..., in: value)) else { return [] }
        return (1..<match.numberOfRanges).map { index in
            Range(match.range(at: index), in: value).map { String(value[$0]) } ?? ""
        }
    }
}

/// A trailing English "during [condition]" is a restrictive qualifier, not
/// another relevance term. A different operating context cannot answer it.
private struct ExplicitTimingCondition {
    private let scopedPhrase: String
    private let metricPhrase: String

    init?(_ query: String) {
        let words = #"[a-z0-9][a-z0-9'’-]*(?:[ \t]+[a-z0-9][a-z0-9'’-]*)"#
        let shape = #"^\s*(?:what\s+is\s+the\s+(\#(words){0,7})|what\s+(\#(words){0,7})\s+is\s+(?:given|specified|required|set)|how\s+many\s+(\#(words){0,7})\s+are\s+(?:used|specified|required|listed))\s+for\s+[^?;\n]{2,100}?\s+during\s+(\#(words){1,7})\s*\??\s*$"#
        guard let regex = try? NSRegularExpression(pattern: shape, options: .caseInsensitive),
              let match = regex.firstMatch(in: query, range: NSRange(query.startIndex..., in: query)),
              let scope = Range(match.range(at: 4), in: query),
              let metricGroup = (1...3).first(where: { match.range(at: $0).location != NSNotFound }),
              let metric = Range(match.range(at: metricGroup), in: query) else { return nil }
        let conditionWords = query[scope].split(whereSeparator: { $0.isWhitespace || $0 == "-" })
        guard conditionWords.count <= 9,
              !conditionWords.contains(where: { ["and", "or", "except"].contains($0.lowercased()) }) else { return nil }
        scopedPhrase = conditionWords.map { NSRegularExpression.escapedPattern(for: String($0)) }.joined(separator: #"[ \t-]+"#)
        var metricWords = query[metric].split(whereSeparator: { $0.isWhitespace || $0 == "-" })
            .map { NSRegularExpression.escapedPattern(for: String($0)) }
        if metricGroup == 3, let final = metricWords.last, final.hasSuffix("s"), !final.hasSuffix("ss") {
            metricWords[metricWords.count - 1] = final + "|" + String(final.dropLast())
            metricWords[metricWords.count - 1] = "(?:" + metricWords[metricWords.count - 1] + ")"
        }
        metricPhrase = #"(?<![\w])"# + metricWords.joined(separator: #"[ \t-]+"#) + #"(?![\w])"#
    }

    func accepts(_ statement: String) -> Bool {
        guard statement.range(of: #"\b(?:no|not|never|except|excluding|outside|unless|without|instead|but)\b|[;?\n]"#,
                              options: [.regularExpression, .caseInsensitive]) == nil else { return false }
        let scope = #"(?:during|in|under)\s+"# + scopedPhrase
        let subject = #"\s+(?:for|of)\s+[^,;.\n]{1,100}?"#
        let scalar = #"(?:is|are|was|were)\s+(?:about\s+|approximately\s+)?\d+(?:[.,]\d+)*\s*(?:[\p{L}%]+(?:[ \t]+[\p{L}%]+){0,3})?"#
        let label = #"(?:the\s+)?"# + metricPhrase + #"(?:\s+(?:count|total))?"# + subject
        let trailingPredicate = label + #"\s+"# + scope + #"\s+"# + scalar
        let finalScope = label + #"\s+"# + scalar + #"\s+"# + scope
        let leadingScope = scope + #",\s+"# + label + #"\s+"# + scalar
        // A heading, nearby clause, or unrelated number cannot lend proof.
        return [trailingPredicate, finalScope, leadingScope].contains {
            statement.range(of: #"^\s*"# + $0 + #"\s*[.]?\s*$"#, options: [.regularExpression, .caseInsensitive]) != nil
        }
    }
}

/// Explicit yes/no questions about what one source leaves outside its
/// stated scope. Synonyms are bound to grammatical roles, never to ranking.
private struct CoverageOmissionEvidence {
    let artifact: String
    let cause: String

    private static let object =
        #"(?:major|significant|substantial)\s+(?:changes?|impacts?|effects?|consequences?)\s+(?:caused\s+by|due\s+to|from|of)\s+"#
    private static let causeWords = #"[\p{L}][\p{L}'’-]*(?:\s+[\p{L}][\p{L}'’-]*){0,5}"#
    private static let queryVerb = #"(?:leave\s+out|omit|exclude|not\s+cover)"#
    private static let excluded = #"(?:omits?|excludes?|leaves?\s+out|does\s+not\s+cover|doesn't\s+cover)"#
    private static let included = #"(?:includes?|covers?|shows?|does\s+not\s+omit|does\s+not\s+exclude|doesn't\s+omit|doesn't\s+exclude)"#

    init?(_ query: String) {
        let kinds = #"picture|image|visual|diagram|illustration|chart|graph|table|map|report|document|guide|study"#
        let pattern = #"^\s*does\s+(?:this|the)\s+("# + kinds + #")\s+"# + Self.queryVerb
            + #"(?:\s+the)?\s+"# + Self.object + "(" + Self.causeWords + #")\s*[?]?\s*$"#
        guard let groups = Self.captures(pattern, query), groups.count == 2,
              let cause = Self.causeKey(groups[1]) else { return nil }
        artifact = Self.artifactKey(groups[0])
        self.cause = cause
    }

    func select(_ results: [DocumentSearchResult]) -> (DocumentSearchResult, String)? {
        var exclusions: [(DocumentSearchResult, String)] = []
        let kind = #"(?:picture|image|visual|diagram|illustration|chart|graph|table|map|report|document|guide|study)"#
        let source = #"^(?:this|the)\s+("# + kind + #")\s+"#
        let prefix = #"(?:shows|depicts|describes|illustrates|summarizes|presents|models)\s+[^.!?;\n]{1,130},\s+"#
        let body = #"(?:\s+the)?\s+"# + Self.object + "(" + Self.causeWords + #")\s*[.]?$"#
        let omit = source + "(?:" + Self.excluded + "|" + prefix + #"(?:omitting|excluding|leaving\s+out))"# + body
        let cover = source + Self.included + body
        for result in results {
            for raw in result.chunk.body.components(separatedBy: .newlines) {
                let lines = raw.replacingOccurrences(of: #"(?<=[.!?;])\s+"#, with: "\u{001F}",
                                                     options: .regularExpression).components(separatedBy: "\u{001F}")
                for item in lines {
                    let text = item.trimmingCharacters(in: .whitespaces)
                    if matches(cover, text) { return nil }
                    if matches(omit, text) { exclusions.append((result, text)) }
                }
            }
        }
        // Preserve the exact original assertion; do not invent a yes/no summary.
        return exclusions.first
    }

    private func matches(_ pattern: String, _ text: String) -> Bool {
        guard let groups = Self.captures(pattern, text), groups.count == 2 else { return false }
        return Self.artifactKey(groups[0]) == artifact && Self.causeKey(groups[1]) == cause
    }

    private static func artifactKey(_ raw: String) -> String {
        let (key, aliases) = ("illustration", ["picture", "image", "visual", "diagram", "illustration"])
        let word = raw.lowercased()
        if aliases.contains(word) { return key }
        return ["chart", "graph"].contains(word) ? "chart" : word
    }

    private static func causeKey(_ raw: String) -> String? {
        let word = raw.lowercased().split(whereSeparator: \.isWhitespace).joined(separator: " ")
        // Do not silently discard scope qualifiers such as "but", "only" or
        // environmental/region qualifiers. Unrecognized names are literal.
        if ["people", "humans", "human activity", "human activities", "human influence", "human influences"].contains(word) {
            return "human activity"
        }
        let forbidden = Set(["except", "only", "but", "when", "unless", "not", "sometimes", "whether", "during"])
        guard forbidden.isDisjoint(with: word.split(separator: " ").map(String.init)) else { return nil }
        return word.isEmpty ? nil : word
    }

    private static func captures(_ pattern: String, _ text: String) -> [String]? {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive),
              let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) else { return nil }
        return (1..<match.numberOfRanges).compactMap {
            Range(match.range(at: $0), in: text).map { String(text[$0]) }
        }
    }
}

/// A scoped headcount for one explicit reporting month or quarter is
/// not interchangeable with another period, even in the same document.
private struct ScopedPeriodHeadcount {
    private let statement: NSRegularExpression
    private static let koMetrics = #"관람객|방문객|참가자|참석자|등록자|이용자"#
    private static let enMetrics = #"visitors|attendees|participants|registrants|users"#
    private static let englishMonths = ["january", "february", "march", "april", "may", "june",
                                        "july", "august", "september", "october", "november", "december"]
    private static let statementStart = #"(?m)(?:^\h*(?:[○□•-]\h*)?|(?<=[.!?;])\h+)"#
    private static let amount = #"(?<![0-9.,-])(?:[0-9]{1,3}(?:,[0-9]{3}){1,3}|[0-9]{1,12})(?![0-9.,])"#

    init?(_ query: String) {
        let koPeriod = #"([12][0-9]{3})년\s*(?:(0?[1-9]|1[0-2])월|([1-4])\s*분기)"#
        let koQuestion = #"^\s*"# + koPeriod + #"(?:의|에)?\s+([가-힣A-Za-z0-9· ]{2,50}?)\s+(?:(전체|총|외국인|국내)\s+)?"#
            + "(" + Self.koMetrics + #")(?:\s*수)?(?:는|은|이|가)?\s*몇\s*명(?:인가요|입니까|이에요|이었나요|이야|이었어|인가)?\s*[?？]?\s*$"#
        if let g = Self.groups(koQuestion, query), g.count == 6 {
            let year = g[0] + #"년\s*"#
            let period: String
            if let month = Int(g[1]) { period = year + "0?" + String(month) + #"\s*월(?!\s*[0-9]{1,2}\s*일)"# }
            else if let quarter = Int(g[2]) { period = year + String(quarter) + #"\s*분기"# }
            else { return nil }
            let role = ["전체", "총", ""].contains(g[4]) ? #"(?:(?:전체|총)\s*)?"# : Self.literal(g[4]) + #"\s*"#
            let entity = Self.literal(g[3].trimmingCharacters(in: .whitespaces))
            let owner = entity + #"(?:\s*\([^()\n]{1,38}\))?(?:은|는|의|이|가|에서)?"#
            let metric = role + g[5] + #"(?:\s*수)?(?:은|는|이|가)?"#
            let reported = #"(?:을\s*(?:기록|집계|발표|확인)(?:했다|하였다|해|했으며|하며|하\s*여)|으로\s*(?:집계|확인)(?:됐다|되었다|되어)|이다|이었다|입니다|(?=[ \t]*[.\n]|$))"#
            let body = #"\s+"# + metric + #"\s*[:：]?\s*"# + "(" + Self.amount + ")" + #"\s*명"# + reported
            let proof = Self.statementStart + "(?:" + owner + #"\s+"# + period + #"|"# + period + #"\s+"# + owner + ")" + body
            guard let compiled = try? NSRegularExpression(pattern: proof, options: .caseInsensitive) else { return nil }
            statement = compiled
            return
        }

        let month = Self.englishMonths.joined(separator: "|")
        let enPeriod = "(?:(" + month + #")\s+([12][0-9]{3})|(?:q([1-4])|quarter\s+([1-4]))\s+(?:of\s+)?([12][0-9]{3}))"#
        let enQuestion = #"^\s*how many (?:(total|international|domestic)\s+)?("# + Self.enMetrics
            + #") did (?:the )?([a-z0-9][a-z0-9 &'’-]{1,60}?) (?:record|report|receive|count|register|have) in "# + enPeriod + #"\s*[?]?\s*$"#
        guard let g = Self.groups(enQuestion, query), g.count == 8 else { return nil }
        let period: String
        if !g[3].isEmpty { period = g[3] + #"\s+"# + g[4] }
        else {
            let ordinal = g[5].isEmpty ? g[6] : g[5]
            period = #"(?:q\s*"# + ordinal + #"|quarter\s+"# + ordinal + #")\s+(?:of\s+)?"# + g[7]
        }
        let owner = Self.statementStart + #"(?:the\s+)?"# + Self.literal(g[2]) + #"\s+(?:recorded|reported|received|counted|registered|had)\s+"#
        let role = ["", "total"].contains(g[0]) ? #"(?:total\s+)?"# : g[0] + #"\s+"#
        let proof = owner + "(" + Self.amount + ")" + #"\s+"# + role + g[1] + #"\s+in\s+"# + period + #"(?![\w])"#
        guard let compiled = try? NSRegularExpression(pattern: proof, options: .caseInsensitive) else { return nil }
        statement = compiled
    }

    func select(_ results: [DocumentSearchResult]) -> (DocumentSearchResult, String)? {
        var unique: [String: (DocumentSearchResult, String)] = [:]
        for result in results {
            let text = result.chunk.body
            for hit in statement.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
                guard let range = Range(hit.range, in: text),
                      let amount = Range(hit.range(at: 1), in: text) else { continue }
                let key = result.chunk.documentID.uuidString + ":" + text[amount].filter(\.isNumber)
                if unique[key] == nil { unique[key] = (result, String(text[range])) }
            }
        }
        // Two literal rows with conflicting reported values are not a single answer.
        return unique.count == 1 ? unique.values.first : nil
    }

    private static func literal(_ text: String) -> String {
        text.split(whereSeparator: \.isWhitespace).map { NSRegularExpression.escapedPattern(for: String($0)) }
            .joined(separator: #"\s+"#)
    }

    private static func groups(_ pattern: String, _ text: String) -> [String]? {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]),
              let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) else { return nil }
        return (1..<match.numberOfRanges).map { Range(match.range(at: $0), in: text).map { String(text[$0]) } ?? "" }
    }
}

/// A conservative, local admission check. Retrieval scores alone are not evidence
/// that a paragraph contains the requested attribute or the requested model.
private struct EvidenceRequest {
    private struct Facet {
        let queries: [String]
        let labels: [String]
        let value: String
        var unit: String? = nil

        func isSupported(in text: String) -> Bool {
            let clauses = text.replacingOccurrences(
                of: #"(?<=[.!?;])\s+|,\s+(?!\d)|이며\s*|이고\s*|반면\s*|\band\b"#,
                with: "\u{001F}", options: [.regularExpression, .caseInsensitive]
            ).components(separatedBy: "\u{001F}")
            return clauses.contains { EvidenceRequest.contains(labels, in: $0) && EvidenceRequest.has(value, in: $0) }
        }
    }

    let query: String
    let terms: [String]
    private let facets: [Facet]
    private let models: [String]
    private let topics: [[String]]
    private let subjects: [[String]]
    private let widthRequest: ExplicitWidthRequest?
    private let filterCoverModel: String?
    private let methodPattern: String?
    private let methodSubject: String?
    private let conditionalStem: String?
    private let originalEnglishAnchors: Set<String>?
    private let explicitFallbackProof: ExplicitFallbackProof?
    private let explicitTimingCondition: ExplicitTimingCondition?
    private let namedServiceFeeProof: NamedServiceFeeProof?
    private let requestedPolicyEffectiveDate: String?
    private let submissionStartStatement: String?
    let asksLiteralPostalCutoff: Bool

    init(query originalQuery: String, rewrite: QueryRewritePreview) {
        let query = rewrite.originalQuery == originalQuery ? rewrite.requestQuery : originalQuery
        // Lowercase once: `contains` used to re-lowercase the whole
        // query for every facet, topic, and subject group below, and
        // the stored query is already the lowercased form.
        let normalizedQuery = query.lowercased()
        submissionStartStatement = Self.submissionStartPattern(for: originalQuery.lowercased())
        let policyDates = Set(Self.matches(Self.policyEffectiveDate, in: originalQuery.lowercased()))
        requestedPolicyEffectiveDate = policyDates.count == 1 ? policyDates.first.map {
            String($0.suffix(10))
        } : nil
        self.query = normalizedQuery
        explicitFallbackProof = ExplicitFallbackProof(query)
        explicitTimingCondition = ExplicitTimingCondition(originalQuery)
        namedServiceFeeProof = NamedServiceFeeProof(query)
        widthRequest = ExplicitWidthRequest(query: query)
        terms = rewrite.primaryTerms
        let attributeQuery = QuestionIntentRewriteService.removingFailedStartIdiom(normalizedQuery)
        var requested = Self.attributeFacets.filter { Self.contains($0.queries, inLowercased: attributeQuery) }.map { facet in
            if facet.queries.contains("기간"), Self.contains(["보증", "warranty"], inLowercased: normalizedQuery) {
                return Facet(queries: facet.queries, labels: ["보증", "warranty"], value: facet.value, unit: facet.unit)
            }
            return facet
        }
        if let calendarDay = Self.koreanCalendarDayFacet(in: originalQuery) {
            // “몇 월 며칠” requests a calendar date, not a duration in days.
            requested.removeAll { $0.queries.contains("며칠") }
            requested.append(calendarDay)
        }
        if let scheduledDay = Self.koreanScheduledDayFacet(in: originalQuery) {
            requested.append(scheduledDay)
        }
        let postalCutoff = Self.koreanPostalCutoffFacet(in: originalQuery)
        asksLiteralPostalCutoff = postalCutoff != nil
        if let postalCutoff {
            requested.append(postalCutoff)
        }
        if let cutoff = Self.koreanRelativeAcceptanceCutoff(in: originalQuery) {
            requested.removeAll { $0.queries.contains("언제까지") }
            requested.append(cutoff)
        }
        // Refine a generic metric instead of treating its qualifier as a
        // second attribute. Otherwise two unrelated sentences could qualify.
        if let i = requested.firstIndex(where: { $0.queries.contains("기간") }),
           let action = ["연장", "취소", "변경", "신청"].first(where: { attributeQuery.contains($0) || rewrite.primaryTerms.contains($0) }) {
            let duration = requested[i]
            requested[i] = Facet(queries: duration.queries, labels: [action], value: duration.value, unit: duration.unit)
        }
        // A warranty duration by itself says nothing about which work is covered.
        // Preserve duration requests such as “공짜로 수리해 주는 기간이 몇 개월이야?”.
        if requested.isEmpty, Self.has(EvidenceVocabulary.freeRepair, in: attributeQuery) {
            requested.append(Facet(queries: ["수리"], labels: ["수리"],
                value: #"(?:무상|유상|무료|유료|공짜)(?:으로|로)?\s*수리|수리(?:비용|비)?(?:는|가|도|를\s*받으면)?\s*(?:무상|유상|무료|유료|공짜)"#))
        }
        let fees = EvidenceVocabulary.feeNames.filter { Self.contains($0, inLowercased: attributeQuery) }
        if !fees.isEmpty {
            requested.removeAll { $0.queries.contains("요금") }
            requested += fees.map { Facet(queries: $0, labels: $0, value: Self.money + "|무료|면제") }
        }
        // Installation quotes can charge per device or per visit. Keep the
        // explicitly requested rate basis bound to the amount in the clause.
        let installationFee = ["설치비", "설치 비용", "설치 요금", "설치요금", "installation fee", "installation cost"]
        if Self.contains(installationFee, inLowercased: attributeQuery) {
            let bases = [#"(?<![가-힣])대\s*당(?![가-힣])|\bper\s+unit\b"#,
                         #"(?<![가-힣])방문\s*당(?![가-힣])|\bper\s+visit\b"#]
                .filter { Self.has($0, in: attributeQuery) }
            if bases.count == 1, let basis = bases.first {
                let amount = #"(?:[$₩]\s*\d[\d,.]*|\d[\d,.]*\s*(?:만원|원|usd|dollars?)|무료|면제|\bfree\b)"#
                let qualifier = "(?:" + basis + ")"
                requested.removeAll { Self.contains(installationFee, in: $0.queries.joined(separator: " ")) }
                requested.append(Facet(queries: installationFee, labels: installationFee,
                    value: qualifier + #"\s*[:：]?\s*"# + amount + "|" + amount + #"\s*"# + qualifier))
            }
        }
        // A fee refund or another item's deposit is not evidence about this deposit.
        if Self.contains(["deposit"], inLowercased: attributeQuery),
           Self.contains(Self.refundTerms, inLowercased: attributeQuery) || Self.has(#"\bdeposit\b.{0,16}\bback\b"#, in: attributeQuery) {
            let qualifier = Self.matches(#"\b[a-z]+(?=\s+deposit\b)"#, in: attributeQuery).first
            let owner = qualifier.flatMap { ["a", "the", "my", "our", "this", "that", "your", "is"].contains($0) ? nil : $0 }
            let label = owner.map { $0 + " deposit" } ?? "deposit"
            requested.removeAll { $0.queries == Self.refundTerms }
            requested.append(Facet(queries: Self.refundTerms, labels: [label], value: #"refund|deposit\s+back"#))
        }
        if namedServiceFeeProof != nil {
            // The exact clause proof validates the requested service and the
            // amount itself, including an explicitly waived charge.
            requested.removeAll { facet in
                facet.queries.contains("요금") || EvidenceVocabulary.serviceFees.contains(facet.queries)
            }
        }
        if let access = Self.cohortAccessFacet(in: originalQuery.lowercased()) {
            requested.append(access)
        }
        facets = requested
        models = Self.modelIdentifiers(in: query)
        filterCoverModel = models.count == 1
            && Self.has(#"^[a-z]{1,12}[-_]?\d{1,6}[a-z]?\s+필터(?:의)?\s+외부\s+덮개\s*[?？]?$"#, in: query)
            ? models.first : nil
        let actions = Self.matches(#"[가-힣]{2,5}려면"#, in: normalizedQuery)
        conditionalStem = facets.isEmpty && normalizedQuery.contains("조건")
            && Self.contains(["어떻게", "방법"], inLowercased: normalizedQuery) && actions.count == 1
            ? String(actions[0].dropLast(2)) : nil

        // Distinguish the requested predicate from a completed action
        // used as a modifier ("헹군 뒤 ... 말립니다").
        let rinse = Self.has(#"헹구|헹궈|헹굼|헹굴"#, in: normalizedQuery)
        let dry = Self.has(#"말리|말려|말릴|건조"#, in: normalizedQuery)
        if conditionalStem == nil, facets.isEmpty, rinse != dry,
           Self.has(#"어떻게|방법|어떤\s*물"#, in: normalizedQuery) {
            methodPattern = rinse ? #"헹구|헹궈|헹굽|헹군다|헹굼"# : #"말리|말려|말립|말린다|건조"#
            let noun = Self.matches(#"(?<![가-힣])[가-힣]{2,}(?:은|는|을|를)(?=\s)"#, in: normalizedQuery).first
            methodSubject = noun.map { String($0.dropLast()) }
        } else {
            methodPattern = nil
            methodSubject = nil
        }
        let topicGroups = [
            ["타이어", "바퀴", "휠", "tire", "tyre", "wheel"],
            ["충전", "급속", "완속", "charging", "charge"],
            ["방전", "시동", "점프", "discharge"],
            ["배터리", "battery"], ["필터", "filter"], ["보증", "무상", "warranty"],
            ["와이퍼", "wiper"], ["견인", "towing"], ["관리비"], ["반품"],
            ["예약"], ["계약"], ["누수"], ["노트북", "laptop"], ["날씨", "weather"],
            ["냉장고"], ["보험"], ["공기청정기", "air purifier"]
        ]
        topics = topicGroups.filter { Self.contains($0, inLowercased: normalizedQuery) }
        let subjectGroups = [
            ["프리필터", "프리 필터", "prefilter", "pre-filter"],
            ["집진 필터", "집진필터", "hepa filter", "dust filter"]
        ]
        subjects = subjectGroups.filter { Self.contains($0, inLowercased: normalizedQuery) }

        // The general English fallback otherwise accepts passages that
        // matched only "can", "in", "by", or a rewritten term. A specific,
        // structured evidence rule can establish relevance without lexical
        // overlap; the unscoped fallback cannot. Keep the search candidates
        // visible and require an original content word in the cited statement.
        if requested.isEmpty, models.isEmpty, topics.isEmpty, subjects.isEmpty,
           normalizedQuery.unicodeScalars.allSatisfy(\.isASCII) {
            let words = Self.matches("[a-z]+", in: normalizedQuery)
            originalEnglishAnchors = words.count >= 5 ? Set(words.filter {
                $0.count >= 3 && !Self.englishFunctionWords.contains($0)
            }) : nil
        } else {
            originalEnglishAnchors = nil
        }
    }

    func accepts(_ chunk: DocumentChunk) -> Bool {
        if let widthRequest, !widthRequest.supports(chunk.body) { return false }
        // An undated local paragraph cannot establish a live forecast or quote.
        if Self.contains(["날씨", "weather", "주가", "환율", "stock price", "exchange rate"], inLowercased: query),
           Self.contains(["내일", "오늘", "지금", "현재", "실시간", "tomorrow", "today", "current", "live"], inLowercased: query),
           !Self.contains(["주의", "방법", "조치", "절차", "precaution", "procedure"], inLowercased: query) { return false }
        // One lowercased context for every topic group, instead of
        // re-lowercasing the whole chunk body per group.
        if !topics.isEmpty {
            let normalizedContext = (chunk.documentTitle + "\n" + chunk.title + "\n" + chunk.body).lowercased()
            guard topics.allSatisfy({ Self.contains($0, inLowercased: normalizedContext) }) else { return false }
        }
        guard modelMatches(chunk.body, title: chunk.documentTitle, strict: false) else { return false }
        return facets.allSatisfy { $0.isSupported(in: chunk.body) }
    }

    func acceptsStatement(_ text: String, chunk: DocumentChunk) -> Bool {
        if let explicitFallbackProof, !explicitFallbackProof.accepts(text, chunk: chunk) { return false }
        if let explicitTimingCondition, !explicitTimingCondition.accepts(text) { return false }
        if let namedServiceFeeProof, !namedServiceFeeProof.accepts(text) { return false }
        // A signature date is not an effective date. For explicit
        // ISO-date policy requests, require the selected answer statement
        // to establish the same effective date, not merely the same digits.
        if let requestedPolicyEffectiveDate {
            let dates = Set(Self.matches(Self.policyEffectiveDate, in: text.lowercased()).map {
                String($0.suffix(10))
            })
            guard dates == [requestedPolicyEffectiveDate] else { return false }
        }
        if let submissionStartStatement, !Self.has(submissionStartStatement, in: text) { return false }
        if let originalEnglishAnchors,
           originalEnglishAnchors.isDisjoint(with: Self.matches("[a-z]+", in: text.lowercased())) {
            return false
        }
        if let widthRequest, !widthRequest.supports(text) { return false }
        if let methodPattern {
            guard Self.has(methodPattern, in: text) else { return false }
            if let methodSubject {
                let target = NSRegularExpression.escapedPattern(for: methodSubject)
                guard Self.has(#"(?<![가-힣])"# + target + #"(?:은|는|을|를)\s"#, in: text) else { return false }
            }
        }
        if let filterCoverModel {
            let model = NSRegularExpression.escapedPattern(for: filterCoverModel)
            guard Self.has(#"^\s*"# + model + #"\s+필터의\s+외부\s+덮개(?:를|는|가)\s+"#, in: text) else { return false }
        }
        guard modelMatches(text, title: chunk.documentTitle + " " + chunk.title) else { return false }
        // The subject groups and the password check below share one
        // lowercased copy of the statement, computed only when one
        // of them will actually read it.
        let asksPassword = Self.contains(["비밀번호", "password", "패스워드"], inLowercased: query)
            && !Self.contains(["기본", "초기", "default", "initial"], inLowercased: query)
        let normalizedText = (!subjects.isEmpty || asksPassword) ? text.lowercased() : nil
        if let normalizedText {
            guard subjects.allSatisfy({ Self.contains($0, inLowercased: normalizedText) }) else { return false }
        }
        // A nearby heading or a value in a different clause cannot establish
        // the requested attribute/value relationship.
        guard facets.allSatisfy({ $0.isSupported(in: text) }) else { return false }
        if asksPassword, let normalizedText,
           Self.contains(["기본", "초기", "default", "initial"], inLowercased: normalizedText) { return false }
        // A prohibition above a threshold does not establish permission below it.
        if Self.contains(["해도", "돼", "괜찮", "allowed", "safe"], inLowercased: query) {
            for comparison in ["초과", "미만", "이상", "이하"] where query.contains(comparison) {
                guard text.contains(comparison) else { return false }
            }
            let conditions = Self.matches(#"[+\-−]?\d+(?:\.\d+)?\s*(?:[a-z/%]+)?\s*(?:초과|미만|이상|이하)"#, in: query)
            let source = text.lowercased().filter { !$0.isWhitespace }
            for condition in conditions {
                let literal = NSRegularExpression.escapedPattern(for: condition.filter { !$0.isWhitespace })
                guard Self.has(#"(?<![0-9.,+\-−])"# + literal, in: source) else { return false }
            }
        }
        return true
    }

    /// A bounded selection correction, not a general Korean relation verifier.
    /// Only explicit filter method questions and simple finite rinse/dry clauses
    /// participate. Unsupported queries/clauses preserve the legacy candidate set.
    func methodAlignedStatements(in statements: [String]) -> [String] {
        let methodQuery = #"어떻게|방법|어떤\s*물"#
        let queryUnsupported = #"시간|기간|주기|횟수|얼마|몇|주의|금지|않|하지|말아|가능|경우|때|다면|라면|으면|구면|리면|하면|전후|전에|후에|순서|도\s*되"#
        let queryRinse = #"헹구|헹궈|헹굼|헹굴"#
        let queryDry = #"말리|말려|말릴|건조"#
        guard facets.isEmpty, topics.count == 1, Self.contains(["필터"], inLowercased: query),
              Self.has(methodQuery, in: query), !Self.has(queryUnsupported, in: query),
              !Self.contains(["해도", "돼", "괜찮", "allowed", "safe"], inLowercased: query),
              Self.has(queryRinse, in: query) != Self.has(queryDry, in: query) else { return statements }
        let rinse = Self.has(queryRinse, in: query)
        let actionMention = rinse ? #"헹"# : #"말리|말려|말린|건조"#
        let clauseUnsupported = #"[\"“”‘’'<>]|라고|다고|다면|라면|으면|구면|리면|경우|일\s*때|때는|지\s*(?:않|말)|하면|하기\s*(?:전|후)|(?:고|며)\s|금지|금합니다|금한다"#
        // Do not remove a condition/prohibition or a reported/coordinated clause
        // in favor of an affirmative sentence of the same action.
        guard !statements.contains(where: {
            Self.has(actionMention, in: $0) && (Self.has(clauseUnsupported, in: $0) || Self.isForbidden($0))
        }) else { return statements }

        let target: String
        if Self.contains(["프리필터", "프리 필터"], inLowercased: query) {
            target = #"프리\s*필터"#
        } else if Self.contains(["집진필터", "집진 필터"], inLowercased: query) {
            target = #"집진\s*필터"#
        } else {
            // A generic target must not be silently resolved to one subtype.
            guard subjects.isEmpty else { return statements }
            target = "필터"
        }
        let rinsePredicate = #"(?:헹군다|헹굽니다|헹구세요|헹구십시오)"#
        let dryPredicate = #"(?:말린다|말립니다|말리세요|말리십시오|건조한다|건조합니다|건조하세요|건조하십시오)"#
        let modifier = #"(?:(?:분리한|분리된|헹군|말린|젖은|세척한)\s+)?"#
        let predicate = rinse ? rinsePredicate : dryPredicate
        let targetPrefix = "^" + modifier + target + #"(?:은|는|을|를)\s+"#
        let pattern = targetPrefix + #"[^.!?;\n]*"#
            + predicate + #"[.!?]?$"#
        let aligned = statements.filter { statement in
            // Ignore headings only for analysis; return the untouched source
            // statement, including any heading, punctuation and whitespace.
            let contentLines = statement.components(separatedBy: .newlines).map {
                $0.trimmingCharacters(in: .whitespaces)
            }.filter { !$0.isEmpty && !Self.has(#"^(?:\[[^\]]+\]|#{1,6}\s+.+)$"#, in: $0) }
            guard contentLines.count == 1, let clause = contentLines.first,
                  topics.allSatisfy({ Self.contains($0, in: clause) }),
                  subjects.allSatisfy({ Self.contains($0, in: clause) }),
                  let prefix = clause.range(of: targetPrefix, options: [.regularExpression, .caseInsensitive]) else { return false }
            // A target mentioned in a container/topic phrase does not bind a
            // different explicit object to the requested action.
            let remainder = String(clause[prefix.upperBound...])
            guard !Self.has(#"[가-힣]+(?:을|를)(?:\s|$)"#, in: remainder) else { return false }
            return Self.has(pattern, in: clause)
        }
        // No new insufficient/grounded outcome is invented outside this grammar.
        return aligned.isEmpty ? statements : aligned
    }

    /// Select only a single complete, explicitly conditional action sentence.
    /// Other query grammar keeps the existing selection. Within this bounded
    /// conditional query, unsupported or ambiguous source clauses must abstain.
    func conditionalActionStatements(in statements: [String]) -> [String] {
        guard let stem = conditionalStem else { return statements }
        let literal = NSRegularExpression.escapedPattern(for: stem)
        let subjectPattern = #"(?<![가-힣])[가-힣]{2,}(?:은|는)(?=\s)"#
        let isConditionalAction: (String) -> Bool = { text in
            Self.has(#"경우에만"#, in: text) && Self.has(#"때(?:는|에)"#, in: text)
                && Self.has(literal + #"며"#, in: text)
                && Self.has(literal + #"지\s*않(?:는다|습니다|아요)"#, in: text)
        }
        let candidates = statements.filter { text in
            let subjects = Self.matches(subjectPattern, in: text).map { String($0.dropLast()) }
            let hasRequestedSubject = subjects.contains { query.contains($0) }
            let hasOtherSubject = subjects.contains { !query.contains($0) }
            return !(isConditionalAction(text) && hasRequestedSubject && hasOtherSubject)
        }
        let matches = candidates.filter { text in
            let subjects = Self.matches(subjectPattern, in: text)
            let subjectMatches = subjects.contains { query.contains(String($0.dropLast())) }
            return subjectMatches && isConditionalAction(text)
        }
        // Never let legacy scoring choose a rejected/ambiguous condition or a
        // generic instruction from another chunk as its verified replacement.
        return matches.count == 1 ? matches : []
    }

    /// An explicit relation rule is different from original-word overlap,
    /// coarse attribute facets, document-title affinity or search rank.
    func hasStructuredStatementProof(_ statement: String) -> Bool {
        explicitFallbackProof != nil || explicitTimingCondition != nil || namedServiceFeeProof != nil
            || requestedPolicyEffectiveDate != nil || submissionStartStatement != nil || widthRequest != nil
            || filterCoverModel != nil || (methodPattern != nil && methodSubject != nil)
            || conditionalStem != nil || asksLiteralPostalCutoff
            || (asksUnscopedWarrantyPeriod && warrantyMonths(in: statement) != nil)
    }

    var requiresUniqueCondition: Bool { conditionalStem != nil }

    /// A simple warranty question that names no document or product.
    var asksUnscopedWarrantyPeriod: Bool {
        Self.has(#"^보증\s*기간(?:은|이)?\s*(?:얼마|몇\s*(?:년|개월))인가요[?？]?$"#, in: query)
    }

    /// Compare only complete, unconditional warranty sentences, not
    /// unrelated durations from another clause. Treat 2 years and 24 months
    /// as the same term. Unsupported wording stays on the existing path.
    func warrantyMonths(in statement: String) -> Int? {
        let pattern = #"^(?:이\s+제품의\s+)?보증\s*기간(?:은|이)\s+(?:구매일(?:로부터|\s*기준)\s+)?[0-9]{1,4}\s*(?:년|개월)(?:입니다|이다)[.]?$"#
        guard Self.has(pattern, in: statement),
              let end = statement.range(of: #"[0-9]{1,4}\s*(?:년|개월)"#, options: .regularExpression) else { return nil }
        let term = statement[end]
        guard let count = Int(term.prefix(while: { $0.isASCII && $0.isNumber })) else { return nil }
        return term.hasSuffix("년") ? count * 12 : count
    }

    /// Only literal, unconditional terms can supply an answer. An unqualified
    /// question cannot resolve a condition, another start date or a day count.
    func conflictsWithWarranty(_ months: Int, in statement: String) -> Bool {
        if let other = warrantyMonths(in: statement) { return other != months }
        return Self.has(#"보증\s*기간[^.!?]{0,96}?[0-9]{1,4}\s*(?:년|개월|주|일)"#, in: statement)
    }

    enum CancellationFeeScope {
        case unqualified, before, sameDay
    }

    enum CancellationFeeEvidence {
        case notApplicable
        case alternatives(String, String)
        case conflicting
    }

    var cancellationFeeScope: CancellationFeeScope? {
        let suffix = #"취소\s*수수료(?:는|가)?\s*얼마인가요[?？]?$"#
        if Self.has("^" + suffix, in: query) { return .unqualified }
        if Self.has(#"^(?:출발\s+)?당일\s+"# + suffix, in: query) { return .sameDay }
        if Self.has(#"^(?:출발\s+)?(?:하루\s*전|전날)\s+"# + suffix, in: query) { return .before }
        return nil
    }

    /// Preserve explicit fees from one source. Conflicts for the same
    /// boundary must not fall through to an arbitrary first statement.
    static func cancellationFeeEvidence(
        in statements: [String], scope: CancellationFeeScope
    ) -> CancellationFeeEvidence {
        var cases: [Bool: (amount: Int, statement: String)] = [:]
        var conflicts: Set<Bool> = []
        let pattern = #"(?<day>(?:출발\s+)?(?:하루\s*전|전날|당일))(?:에)?\s+취소(?:하면|\s*시),?\s*취소\s*수수료(?:는|가)\s*(?<fee>[0-9][0-9,]{0,11})\s*원(?:입니다|이다)[.]?$"#
        guard let regex = try? NSRegularExpression(pattern: "^" + pattern) else { return .notApplicable }
        for statement in statements {
            guard let match = regex.firstMatch(in: statement, range: NSRange(statement.startIndex..., in: statement)),
                  let day = Range(match.range(withName: "day"), in: statement),
                  let fee = Range(match.range(withName: "fee"), in: statement),
                  let amount = Int(statement[fee].filter { $0.isNumber }) else { continue }
            let sameDay = statement[day].contains("당일")
            if let previous = cases[sameDay], previous.amount != amount { conflicts.insert(sameDay) }
            else if cases[sameDay] == nil { cases[sameDay] = (amount, statement) }
        }
        switch scope {
        case .before: return conflicts.contains(false) ? .conflicting : .notApplicable
        case .sameDay: return conflicts.contains(true) ? .conflicting : .notApplicable
        case .unqualified:
            if !conflicts.isEmpty { return .conflicting }
            guard let before = cases[false], let dayOf = cases[true], before.amount != dayOf.amount else { return .notApplicable }
            return .alternatives(before.statement, dayOf.statement)
        }
    }

    var requestsMultipleAttributes: Bool { facets.count > 1 }

    func statementScore(_ text: String) -> Int {
        var score = 0
        if !topics.isEmpty {
            let normalizedText = text.lowercased()
            for topic in topics where Self.contains(topic, inLowercased: normalizedText) { score += 8 }
        }
        let explicitWarning = Self.contains(["금지", "주의", "해도", "안 되", "안되", "괜찮", "하면 안"], inLowercased: query)
        let procedure = Self.contains(["방법", "절차", "우선", "먼저", "어떻게", "뭘", "무엇"], inLowercased: query)
            || Self.has(#"다시\s*설정|초기화|재설정|\breset\b"#, in: query)
        if procedure && !explicitWarning && Self.isRequired(text) { score += 16 }
        if (explicitWarning || (!procedure && Self.contains(["해야", "하면"], inLowercased: query)))
            && Self.isForbidden(text) { score += 24 }
        if Self.contains(["방법", "어떻게", "어쩌", "조치", "시동", "방전"], inLowercased: query),
           Self.contains(["하십시오", "요청", "확인", "해야"], in: text) { score += 10 }
        return score
    }

    func preferredMetric(in text: String) -> String? {
        let units = facets.compactMap(\.unit)
        let values = Self.metrics(in: text)
        let hasMetric = units.isEmpty ? !values.isEmpty : values.contains { value in
            units.contains { Self.has("(?i)(?:" + $0 + ")$", in: value) }
        }
        // Keep subject, unit, range and condition together; never promote an
        // isolated number from a multi-value statement as the requested value.
        return hasMetric ? text : nil
    }

    private func modelMatches(_ text: String, title: String, strict: Bool = true) -> Bool {
        guard !models.isEmpty else { return true }
        let mentioned = Self.modelIdentifiers(in: text)
        if !mentioned.isEmpty {
            return models.allSatisfy(mentioned.contains) && (!strict || mentioned.allSatisfy(models.contains))
        }
        let titleModels = Self.modelIdentifiers(in: title)
        return models.allSatisfy(titleModels.contains)
    }

    static func isForbidden(_ text: String) -> Bool {
        if has(#"금지(?:되어|돼)?\s*있지\s*않|금지하지\s*않|금지(?:된|한)?\s*(?:것이\s*)?(?:아니|아닙|아닌)|not\s+(?:prohibited|forbidden)"#, in: text) { return false }
        return contains(["하지 마", "하지마", "마십시오", "마세요", "금지", "금합니다", "피하십시오", "해서는 안", "하면 안", "불가능", "do not", "must not", "never"], in: text)
    }

    static func isRequired(_ text: String) -> Bool {
        !isForbidden(text) && !has(#"않|아니|아닙|아닌|안\s*돼|안\s*되|not\b|never\b"#, in: text)
            && contains(["해야", "십시오", "세요", "must", "required"], in: text)
    }

    static func metrics(in text: String) -> [String] {
        matches(#"(?i)(?<![a-z0-9.,+\-−])[+\-−]?(?:\d{1,3}(?:,\d{3})+(?:\.\d+)?|\d+(?:[.,]\d+)?)\s*(?:kwh|wh|kw|km/h|kpa|psi|bar|mm|cm|km|kg|inch|months?|years?|hours?|minutes?|seconds?|개월|시간|인치|년|분|초|일|회|만원|원|w|v|a|%)(?![a-z0-9])"#, in: text)
    }

    private static func modelIdentifiers(in text: String) -> [String] {
        // A labeled password may itself look like a model identifier.
        // Ignore only the value here. The original statement still has
        // to pass the password and default-value checks.
        let entityText = text.replacingOccurrences(
            of: #"(?i)(?<![a-z0-9])(?:비밀번호|패스워드|password)\s*[:：]\s*[a-z0-9!@#$%*_-]+"#,
            with: " ", options: .regularExpression
        ).replacingOccurrences(
            of: #"(?i)(?:접수\s*번호|계약번호|증권번호|receipt number|policy number)\s*[:：]\s*[a-z0-9-]+"#,
            with: "", options: .regularExpression
        )
        return matches(#"(?i)(?<![a-z0-9])[a-z]{1,12}[-_]?\d{1,6}[a-z]?(?![a-z0-9])"#, in: entityText).map { $0.lowercased() }
    }

    private static func contains(_ terms: [String], in text: String) -> Bool {
        contains(terms, inLowercased: text.lowercased())
    }

    /// `contains` for text the caller already lowercased once and
    /// checks against several term groups; the verdict is the same
    /// as lowercasing inside every call.
    private static func contains(_ terms: [String], inLowercased normalized: String) -> Bool {
        terms.contains { term in
            if term.allSatisfy({ $0.isASCII }) {
                return has("(?<![a-z])" + NSRegularExpression.escapedPattern(for: term) + "(?![a-z])", in: normalized)
            }
            return normalized.contains(term)
        }
    }

    private static func has(_ pattern: String, in text: String) -> Bool {
        text.range(of: pattern, options: [.regularExpression, .caseInsensitive]) != nil
    }

    private static func matches(_ pattern: String, in text: String) -> [String] {
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }
        return regex.matches(in: text, range: NSRange(text.startIndex..<text.endIndex, in: text)).compactMap {
            guard let range = Range($0.range, in: text) else { return nil }
            return String(text[range])
        }
    }

    private static let englishFunctionWords: Set<String> = [
        "the", "and", "but", "for", "with", "from", "into", "onto", "then", "than", "that",
        "this", "these", "those", "there", "here", "they", "them", "their", "you", "your", "our",
        "its", "itself", "can", "could", "would", "should", "will", "shall", "may", "might",
        "are", "was", "were", "been", "being", "have", "has", "had", "does", "did", "doing",
        "who", "what", "where", "when", "which", "why", "how", "while", "once", "whether", "still",
        "any", "some", "only", "also", "very", "just", "not", "please", "tell", "know"
    ]

    // Qualify this permission question only when both the cohort and room
    // are explicit. Preserve the source's affirmative or negative wording;
    // the other cohort's nearby permission is not a fallback.
    private static func cohortAccessFacet(in query: String) -> Facet? {
        func qualifiedSubject(_ pattern: String) -> (String, String)? {
            guard let regex = try? NSRegularExpression(pattern: pattern),
                  let match = regex.firstMatch(in: query, range: NSRange(query.startIndex..., in: query)),
                  let cohort = Range(match.range(at: 1), in: query),
                  let place = Range(match.range(at: 2), in: query) else { return nil }
            return (String(query[cohort]), NSRegularExpression.escapedPattern(for: String(query[place])))
        }
        let korean = #"^(등록 직원|방문객)(?:은|는|이|가|도)?\s+([가-힣 ]+(?:실|관|구역))에\s+(?:들어갈|출입할)\s*수\s*있(?:나요|습니까|어요|어)[?？]?$"#
        if let (role, place) = qualifiedSubject(korean) {
            let subject = NSRegularExpression.escapedPattern(for: role)
            return Facet(queries: [role], labels: [role],
                value: #"^\s*"# + subject + #"(?:은|는|이|가|도)\s+"# + place
                    + #"에\s+(?:출입할|들어갈)\s*수\s*(?:있|없)"#)
        }
        let english = #"^(?:are|can)\s+(registered staff|visitors)\s+(?:(?:permitted|allowed) to\s+)?enter the ((?:[a-z-]+\s+){0,5}(?:room|area|library|building))[?]?$"#
        if let (role, place) = qualifiedSubject(english) {
            let subject = NSRegularExpression.escapedPattern(for: role)
            return Facet(queries: [role], labels: [role],
                value: #"^\s*"# + subject + #"\s+(?:are\s+(?:not\s+)?(?:permitted|allowed)\s+to|can(?:not|\s+not)?)\s+enter the "#
                    + place + #"\b"#)
        }
        return nil
    }

    // A start-date question about a prerequisite for submitting X is
    // not answered by a cancellation date or a prerequisite to submit Y.
    // Only explicit start/require/submit wording opts into this rule.
    private static func submissionStartPattern(for query: String) -> String? {
        let pattern = #"^when did .{1,70}? (?:begin|start) requiring (?:an? |the )?([a-z-]+(?: [a-z-]+){0,7}) to (?:submit|file) (?:the )?([a-z-]+(?: [a-z-]+){0,6}?)(?: (?:in|within|under) .+)?[?]?$"#
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: query, range: NSRange(query.startIndex..., in: query)),
              let condition = Range(match.range(at: 1), in: query),
              let target = Range(match.range(at: 2), in: query) else { return nil }
        let prerequisite = NSRegularExpression.escapedPattern(for: String(query[condition]))
        let object = NSRegularExpression.escapedPattern(for: String(query[target]))
        let operation = #"\b"# + prerequisite + #"\s+(?:(?:has been|is|was|became)\s+)?(?:required|mandatory)\s+(?:to (?:submit|file)|for (?:the )?(?:submission|filing) of)\s+(?:the\s+)?"#
            + object + #"\b"#
        let date = #"(?:\d{4}-\d{2}-\d{2}|(?:january|february|march|april|may|june|july|august|september|october|november|december)\s+\d{1,2},?\s+\d{4})"#
        let start = #"\b(?:since|starting|beginning|from|on|as of)\s+"# + date
        return "^(?=[^;]*" + start + ")[^;]*" + operation
    }

    private static func koreanCalendarDayFacet(in query: String) -> Facet? {
        let pattern = #"^\s*([12][0-9]{3})년\s+([가-힣0-9][가-힣0-9· ]{1,50}?)(?:\s+날짜)?(?:은|는|이|가)\s+몇\s*월\s*며칠(?:인가요|입니까|이에요)[?？]?\s*$"#
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: query, range: NSRange(query.startIndex..., in: query)),
              let year = Range(match.range(at: 1), in: query),
              let event = Range(match.range(at: 2), in: query) else { return nil }

        let name = String(query[event])
        // Do not reinterpret other date roles as the day the event occurs.
        guard !has(#"접수|마감|발표일|시작일|종료일|시행일|기준일|공개일"#, in: name) else { return nil }
        let literalName = NSRegularExpression.escapedPattern(for: name)
        let day = #"(?:0?[1-9]|1[0-2])\s*월\s*(?:0?[1-9]|[12][0-9]|3[01])\s*일"#
        let occurs = #"(?:이다|입니다|\s*(?:에\s*)?(?:열린다|열립니다|치러진다|치러집니다|실시된다|실시됩니다|개최된다|개최됩니다))"#
        // Bind year, entire event name, and actual event date together.
        // A separate header, a relative year, and a related deadline
        // do not establish this calendar date.
        let declaration = #"(?m)^\s*"# + String(query[year]) + #"년\s+"# + literalName
            + #"(?:\s+날짜)?(?:은|는|이|가)\s+"# + day + occurs + #"(?=[.!?。]|\s*$)"#
        return Facet(queries: [name], labels: [name], value: declaration)
    }

    // Only the literal "named event 예정일" shape opts into this
    // admission rule. Mentioning the event in eligibility or application
    // instructions does not establish its planned date.
    private static func koreanScheduledDayFacet(in query: String) -> Facet? {
        let question = #"^\s*([가-힣][가-힣0-9· ]{1,60}?)\s+예정일(?:은|이)(?:\s+언제(?:인가요|입니까|예요))?[?？]\s*$"#
        guard let regex = try? NSRegularExpression(pattern: question),
              let match = regex.firstMatch(in: query, range: NSRange(query.startIndex..., in: query)),
              let event = Range(match.range(at: 1), in: query) else { return nil }
        let name = String(query[event]).trimmingCharacters(in: .whitespaces)
        // Keep syntactically unqualified labels such as "행사 예정일"
        // outside this narrow named-event gate.
        guard name.split(separator: " ").count >= 2 else { return nil }
        let literalName = NSRegularExpression.escapedPattern(for: name)
        let month = #"(?:0?[1-9]|1[0-2])"#
        let day = #"(?:0?[1-9]|[12][0-9]|3[01])"#
        let date = #"(?:(?:[12][0-9]{3}년\s*)?"# + month + #"\s*월\s*"# + day
            + #"\s*일|[12][0-9]{3}-"# + month + "-" + day + ")"
        let statement = #"(?m)^\s*"# + literalName + #"\s+예정일(?:은|이|\s*:)?\s+"# + date
            + #"(?:이다|입니다)?(?=[.!?。]|\s*$)"#
        return Facet(queries: [name], labels: [name], value: statement)
    }

    // The question contrasts mailing at the deadline with later receipt.
    // Require a quoted acceptance rule, never infer one from an address,
    // instructions for filling a form or a bare reference to a postmark.
    private static func koreanPostalCutoffFacet(in query: String) -> Facet? {
        let question = #"^\s*마감일에\s+우체국에서\s+보내고\s+(?:(?:그\s*)?뒤|이후에?)\s+도착해도\s+되(?:나|나요|는가요|는지요)[?？]?\s*$"#
        guard has(question, in: query) else { return nil }

        let dispatch = #"마감일(?:까지\s*찍힌)?\s+우체국\s*소인(?:분)?(?:\([^()\r\n]{1,20}\))?(?:까지|이\s+있는\s+경우만)"#
        let receipt = #"마감일까지\s+도착한\s+경우만"#
        let acceptance = #"\s*(?:유효하며|유효하다|유효합니다|인정한다|인정합니다)(?=[.!?。,\s]|$)"#
        return Facet(queries: ["소인", "도착"], labels: ["마감일"],
                     value: "(?:" + dispatch + "|" + receipt + ")" + acceptance)
    }

    // The wording asks for an acceptance criterion, not a calendar
    // calculation. Require the requested cohort and metric, the named
    // event, and publication eligibility together in the source sentence.
    private static func koreanRelativeAcceptanceCutoff(in query: String) -> Facet? {
        let pattern = #"^\s*([가-힣0-9][가-힣0-9· ]{1,65}?)\s+(등급|성적|점수)(?:은|는|이|가)\s+언제까지\s+발표(?:되어야|돼야)\s+인정(?:되나요|됩니까)[?？]?\s*$"#
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: query, range: NSRange(query.startIndex..., in: query)),
              let scope = Range(match.range(at: 1), in: query),
              let metric = Range(match.range(at: 2), in: query) else { return nil }
        let words = query[scope].split(separator: " ").map(String.init)
        guard let lastWord = words.last else { return nil }
        let subject = words.map { NSRegularExpression.escapedPattern(for: $0) }
            .joined(separator: #"(?:의)?\s+"#)
        let measure = query[metric] == "점수" ? "점수" : "(?:등급|성적)"
        let anchor = #"(?:[가-힣]+\s+){0,4}[가-힣]*(?:시험|면접|심사|평가)"#
        let declaration = #"(?m)^\s*"# + subject + #"\s+(?:[1-9][0-9]?급\s*이상\s+)?"#
            + measure + #"(?:은|는|이|가)\s+"# + anchor
            + #"\s*전날까지\s*발표된\s*"# + measure + #"만\s*인정(?:한다|합니다|된다|됩니다)(?=[.!?。]|\s*$)"#
        return Facet(queries: [String(query[scope])], labels: [lastWord], value: declaration)
    }

    private static let isoDate = #"\d{4}-\d{2}-\d{2}(?![\d-])"#
    private static let policyEffectiveDate = #"\bpolicy\s+(?:is\s+)?effective\s+(?:on\s+)?"# + isoDate

    private static let refundTerms = ["refund", "refundable", "refunded", "refunds", "환불"]
    private static let money = #"\d[\d,.]*\s*(?:만원|원|usd|dollars?)|[$₩]\s*\d"#

    private static let attributeFacets: [Facet] = [
        Facet(queries: ["피해액"], labels: ["피해액", "피해 금액"], value: money),
        Facet(queries: ["예산"], labels: ["예산"], value: money),
        // A role description alone does not establish compensation.
        Facet(queries: ["연봉", "salary"], labels: ["연봉", "salary"], value: money),
        Facet(queries: ["몇 권", "몇권"], labels: ["권"], value: #"\d+\s*권"#),
        Facet(queries: refundTerms, labels: refundTerms, value: #"refund|환불"#),
        Facet(queries: ["양도", "transfer"], labels: ["양도", "transfer"], value: #"양도|transfer"#),
        Facet(queries: ["접수번호", "접수 번호", "receipt number"], labels: ["접수번호", "접수 번호", "receipt number"], value: #"(?:접수\s*번호|receipt number)\s*[:：]\s*[a-z0-9][a-z0-9-]{3,}"#),
        Facet(queries: ["가격", "요금", "보험료", "금액", "보증금", "price", "cost", "fee"], labels: ["가격", "요금", "보험료", "금액", "보증금", "비용", "price", "cost", "fee"] + EvidenceVocabulary.feeNames.flatMap { $0 }, value: money),
        Facet(queries: ["전화", "연락처", "phone"], labels: ["전화", "연락처", "tel", "phone"], value: #"(?:\+?\d{1,3}[- )]+)?\d{2,4}[- )]+\d{3,4}[- ]+\d{4}"#),
        Facet(queries: ["계좌", "account number"], labels: ["계좌", "account"], value: #"(?:계좌(?:번호)?|account(?: number)?)\s*[:：]?\s*\d[\d -]{5,}"#),
        Facet(queries: ["계약번호", "증권번호", "policy number"], labels: ["계약번호", "증권번호", "policy"], value: #"(?:계약번호|증권번호|policy number)\s*[:：]\s*[a-z0-9][a-z0-9-]{3,}"#),
        Facet(queries: ["비밀번호", "패스워드", "password"], labels: ["비밀번호", "패스워드", "password"], value: #"(?:비밀번호|패스워드|password)\s*[:：]\s*[a-z0-9!@#$%*_-]{4,}"#),
        Facet(queries: ["주소", "address"], labels: ["주소", "address", "https://", "http://"], value: #"https?://[^\s]+|[가-힣]+(?:로|길)\s*\d|\d+\s+[a-z]+\s+(?:street|road|avenue)"#),
        Facet(queries: ["영업시간", "운영 시간", "opening hours"], labels: ["영업", "운영", "opening"], value: #"\d{1,2}\s*(?:시|:|am|pm)"#),
        Facet(queries: ["마지막", "정비 받은 날짜"], labels: ["마지막", "최근 정비", "정비일", "정비 받은"], value: #"\d{4}\s*(?:년|[./-])\s*\d{1,2}\s*(?:월|[./-])\s*\d{1,2}"#),
        Facet(queries: ["출력", "power", "와트"], labels: ["출력", "output", "power"], value: #"\d[\d.,]*\s*(?:kw|w)(?![a-z])"#, unit: "kw|w"),
        Facet(queries: ["전압", "볼트", "voltage"], labels: ["전압", "배터리", "전원", "voltage", "battery"], value: #"\d[\d.,]*\s*v(?![a-z])"#, unit: "v"),
        Facet(queries: ["무게", "weight"], labels: ["무게", "중량", "weight"], value: #"\d[\d.,]*\s*kg(?![a-z])"#, unit: "kg"),
        Facet(queries: ["용량", "capacity"], labels: ["용량", "capacity"], value: #"\d[\d.,]*\s*(?:kwh|wh|mah|ah|ℓ|ml|l)(?![a-z])"#, unit: "kwh|wh"),
        Facet(queries: ["공기압", "pressure", "바람"], labels: ["공기압", "압력", "pressure"], value: #"\d[\d.,]*\s*(?:psi|kpa|bar)(?![a-z])|\d{3}\s*\(\d{2}\)"#, unit: "psi|kpa|bar"),
        Facet(queries: ["기간", "기한", "언제까지", "주기", "시간", "몇 분", "몇 개월", "몇개월", "걸려", "며칠", "time", "period", "interval"], labels: ["기간", "기한", "마감", "연장", "만료일", "종료일", "주기", "시간", "보증", "교체", "충전", "소요", "수령", "이용일", "납부", "warranty", "period", "time", "interval"], value: #"\d[\d.,]*\s*(?:개월|년|일|분|시간|months?|years?|days?|hours?|minutes?)"#, unit: "개월|년|일|분|시간|months?|years?|days?|hours?|minutes?")
    ]
}

/// How the final summary was produced; retrieval and evidence checks stay local rules.
public enum GroundedAnswerSummaryPath: Sendable, Equatable {
    case localRules
    case appleOnDevice
    case modelUnavailable
    case evidenceNotEligible
    case modelOutputNotUsed
}

/// Use this classification with DocumentQuestionResult.relatedCandidates.
public enum AnswerEvidenceDisposition: Sendable {
    case factualAnswer
    case relatedOnly
    case noVerifiedAnswer
    case sample
}

public struct GroundedAnswer: Sendable {
    public let state: GroundedAnswerState
    public let title: String
    public let summary: String
    public let highlights: [EvidenceHighlight]
    public let snippets: [EvidenceSnippet]
    public let confidenceLabel: String
    public let sourceCount: Int
    public let footerNote: String

    // Only the rule-selected sentence may be rephrased. Exact quotations,
    // alternatives and refusals retain their original presentation.
    internal var rephrasingSource: String? = nil

    public internal(set) var summaryPath: GroundedAnswerSummaryPath = .localRules
    internal var withheldRelatedCandidate = false

    public var evidenceDisposition: AnswerEvidenceDisposition {
        if state == .sample { return .sample }
        if withheldRelatedCandidate { return .relatedOnly }
        return !factualCitations.isEmpty ? .factualAnswer : .noVerifiedAnswer
    }

    /// Diagnostic and related snippets never enter the factual citation lane.
    public var factualCitations: [EvidenceSnippet] {
        state == .grounded && !withheldRelatedCandidate ? snippets.filter { $0.sourceChunkID != nil } : []
    }
}

/// Bounded quotation delivery for literal scalar questions. This is not a
/// semantic parser: unsupported syntax keeps the original answer path. A
/// supported delivery never sends an isolated cell to sentence/facet admission.
struct ExactEvidenceDelivery {
    private struct Span: Equatable {
        let start: Int
        let end: Int
        let text: String
    }
    private struct Source {
        let id: UUID
        let documentID: UUID
        let documentTitle: String
        let title: String
        let citation: String
        let body: Data
    }
    private struct Line {
        let span: Span
        let text: String
        let headings: [Int]
    }
    private struct Unit {
        let source: Int
        let spans: [Span]
        let context: [Span]
        let scalarKey: [String]?
        let focus: String
        let hasValue: Bool
        let rank: [Int]
        let identity: String
    }
    private let query: Data
    private let sources: [Source]
    private let selected: [Unit]
    private let notFound: Bool
    private let invalid: Bool
    private let restrictSnippetToSelection: Bool

    private init(query: String, sources: [Source], selected: [Unit], notFound: Bool, invalid: Bool = false,
                 restrictSnippetToSelection: Bool = false) {
        self.query = Data(query.utf8)
        self.sources = sources
        self.selected = selected
        self.notFound = notFound
        self.invalid = invalid
        self.restrictSnippetToSelection = restrictSnippetToSelection
    }

    static func prepare(
        query: String, results: [DocumentSearchResult], sourceChunks: [DocumentChunk]
    ) -> ExactEvidenceDelivery? {
        // An explicitly named product's part code must not fall through
        // to a neighbouring model in the same retrieved paragraph.
        if let owner = captures(
            #"^\s*what\s+filter\s+cartridge\s+code\s+does\s+(?:the\s+)?([a-z0-9][a-z0-9 _-]{0,63}?)\s+take\s*[?？]?\s*$"#, query
        )?.first ?? captures(
            #"^\s*what\s+is\s+the\s+filter\s+cartridge\s+code\s+for\s+(?:the\s+)?([a-z0-9][a-z0-9 _-]{0,63}?)\s*[?？]?\s*$"#, query
        )?.first {
            return partCode(query: query, owner: owner, results: results, sourceChunks: sourceChunks)
        }
        // Admit complete scalar queries while keeping conditional and compound queries on the existing path.
        let ratedPowerModel = captures(
            #"^(?:([a-z]{1,12}[-_]?\d{1,6}[a-z]?)\s+rated\s+power|what\s+is\s+the\s+rated\s+power\s+of\s+([a-z]{1,12}[-_]?\d{1,6}[a-z]?))\s*[?？]?\s*$"#,
            query
        )?.first
        let request = captures(#"^(.+?)(?:은|는)\s*(?:얼마인가요|몇\s*[가-힣]+인가요)[?？]?\s*$"#, query)
        guard let stem = request?.first ?? ratedPowerModel,
              !has(#"방법|절차|주의|경고|금지|해도|괜찮|하지\s*말|어떻게|빼|줄이|늘리|올리|내리|교체|설치|고장|수리|누출|\bhow\b|\b(?:can|may|should)\s+i\b|warning|allowed|safe|reduce|increase|remove|아니|않|없는|없나요|못|\bnot\b|\bnever\b|그리고|및|[,;]|(?:와|과)\s+"#, query),
              !results.isEmpty else { return nil }
        let widthRequest = ExplicitWidthRequest(query: query)
        var subject: String?
        if let particle = stem.range(of: "의 ", options: .backwards) {
            var prefix = String(stem[..<particle.lowerBound])
            if let condition = prefix.range(of: "에서", options: .backwards) {
                prefix = String(prefix[condition.upperBound...])
            }
            subject = prefix.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let queryModels = models(query)
        // One pass over the caller's chunk list, keeping only the chunks
        // the results reference. Filtering the whole library once per
        // result made a scalar question cost results x library; the
        // duplicate set preserves the exactly-one-original rule below.
        let wantedIDs = Set(results.map { $0.chunk.id })
        var originals: [UUID: DocumentChunk] = [:]
        var duplicatedIDs = Set<UUID>()
        for chunk in sourceChunks where wantedIDs.contains(chunk.id) {
            if originals[chunk.id] == nil {
                originals[chunk.id] = chunk
            } else {
                duplicatedIDs.insert(chunk.id)
            }
        }
        var sources: [Source] = []
        var sawTable = false
        var candidates: [Candidate] = []
        var units: [Unit] = []
        var seen = Set<UUID>()
        var byteCount = 0
        for result in results where seen.insert(result.chunk.id).inserted {
            let chunk = result.chunk
            guard !duplicatedIDs.contains(chunk.id), let original = originals[chunk.id],
                  original.documentID == chunk.documentID,
                  original.pageNumber == chunk.pageNumber, original.ordinal == chunk.ordinal,
                  original.sourceLineStart == chunk.sourceLineStart, original.sourceLineEnd == chunk.sourceLineEnd,
                  (chunk.pageNumber > 0 || chunk.sourceLineRange != nil),
                  Data(original.body.utf8) == Data(chunk.body.utf8),
                  Data(original.title.utf8) == Data(chunk.title.utf8),
                  Data(original.documentTitle.utf8) == Data(chunk.documentTitle.utf8) else {
                return ExactEvidenceDelivery(query: query, sources: [], selected: [], notFound: true, invalid: true)
            }
            byteCount += chunk.body.utf8.count
            guard byteCount <= 65_536,
                  !has(#"```|~~~|<[/!A-Za-z]|\\\||`"#, chunk.body),
                  let parsed = parse(chunk.body, allowTSV: chunk.isTextSource, allowRatedPowerTable: ratedPowerModel != nil)
            else {
                // Never reinterpret a broken table as free-form prose.
                if chunk.body.contains("|") || (chunk.isTextSource && chunk.body.contains("\t")) {
                    return ExactEvidenceDelivery(query: query, sources: [], selected: [], notFound: true, invalid: true)
                }
                return nil
            }
            sawTable = sawTable || !parsed.tableLines.isEmpty
            let sourceIndex = sources.count
            sources.append(Source(id: chunk.id, documentID: chunk.documentID,
                                  documentTitle: chunk.documentTitle, title: chunk.title,
                                  citation: result.citation, body: Data(chunk.body.utf8)))
            for fact in parsed.facts {
                let label = fact.label.replacingOccurrences(of: #"\([^)]*\)"#, with: "", options: .regularExpression)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if let ratedPowerModel {
                    if fact.isTable, label.caseInsensitiveCompare("Rated Power") == .orderedSame,
                       fact.rowKey.caseInsensitiveCompare(ratedPowerModel) == .orderedSame {
                        candidates.append(Candidate(source: sourceIndex, parsed: parsed, fact: fact, label: label))
                    }
                } else if widthRequest != nil ? ExplicitWidthRequest.isWidthLabel(label) : literal(label, in: query) {
                    candidates.append(Candidate(source: sourceIndex, parsed: parsed, fact: fact, label: label))
                }
            }
        }
        // Resolve the longest literal requested label before owner/value
        // filtering, so a shorter numeric attribute cannot replace its miss.
        guard let longest = candidates.map({ compact($0.label).count }).max() else {
            guard widthRequest != nil || sawTable else { return nil }
            return ExactEvidenceDelivery(query: query, sources: sources, selected: [], notFound: true)
        }
        // Width aliases are one attribute: "전폭" must not outrank another
        // explicitly requested owner's shorter "폭" before owner admission.
        for candidate in candidates where widthRequest != nil || compact(candidate.label).count == longest {
            let fact = candidate.fact
            let parsed = candidate.parsed
            let sourceIndex = candidate.source
            let source = sources[sourceIndex]
            if fact.isTable, let subject, compact(fact.rowKey) != compact(subject) { continue }
            if let widthRequest, !widthRequest.matchesOwner(fact.owner ?? fact.rowKey) { continue }
            // Multi-clause/owner syntax needs the existing safety path;
            // lexical ownership hints do not settle its semantics.
            if let owner = fact.owner,
               owner.count > 128 || has(#"[.!?;]|이며|이고|반면"#, owner) { return nil }
            let headingText = fact.headings.map { parsed.lines[$0].text }.joined(separator: "\n")
            let primaryModels = models(fact.owner ?? fact.rowKey)
            let effectiveModels = primaryModels.isEmpty ? models(headingText) : primaryModels
            if let owner = fact.owner {
                guard literal(owner, in: query) else { continue }
            } else if !fact.isTable {
                // A title/body literal supplies quotation context, not
                // inferred ownership or a synthesized scalar assertion.
                guard let subject, !subject.isEmpty,
                      literal(subject, in: String(decoding: source.body, as: UTF8.self))
                        || literal(subject, in: source.documentTitle) else { continue }
            }
            if !fact.isTable,
               has(#"의\s|[.!?;]\s+|이며|이고|반면|\band\b"#, fact.value) { return nil }
            // Keep missing-value target rows while ranking; another row's
            // number must not win by making the requested row disappear.
            let measurement = fact.isTable ? tableMeasurement(fact, label: candidate.label) : fact.value
            let hasValue = measurement != nil && has(#"(?<![A-Za-z0-9])[-+]?\d+(?:[.,]\d+)*"#, fact.value)
                && !has(#"미기재|기재\s*없|명시\s*없|확인\s*불가|(?:기재|명시|표기|제공)(?:하|되|되어)?지?\s*(?:않|없|못)|not\s+(?:listed|specified|available)|\bn/?a\b"#, fact.value)
                && (widthRequest == nil || ExplicitWidthRequest.hasLengthValue(
                    fact.value, tableLabel: fact.isTable ? fact.label : nil))

            let modelRank = queryModels.isEmpty || effectiveModels.isEmpty ? 0
                : (queryModels.isSubset(of: effectiveModels) ? 1 : -1)
            let ownerRank = literal(fact.owner ?? fact.rowKey, in: query) ? 1 : 0
            let contextRank = tokens(headingText).filter { compact(query).contains(compact($0)) }.count
            let context = parsed.lines.enumerated().compactMap { index, line -> Span? in
                guard !parsed.tableLines.contains(index), !line.text.trimmingCharacters(in: .whitespaces).isEmpty,
                      !has(#"^(.+?)의 (.+?)(?:은|는) |[:：]"#, line.text),
                      line.headings.count <= fact.headings.count,
                      Array(fact.headings.prefix(line.headings.count)) == line.headings else { return nil }
                return line.span
            }
            let identity = source.id.uuidString + "\n" + fact.spans.map(\.text).joined(separator: "\n") + "\n" + headingText
            let owner = compact(fact.owner ?? fact.rowKey)
            let scalarKey = owner.isEmpty ? nil : [owner, compact(candidate.label), compact(headingText)]
            units.append(Unit(source: sourceIndex, spans: fact.spans, context: context,
                              scalarKey: scalarKey, focus: measurement ?? fact.value, hasValue: hasValue,
                              rank: [modelRank, ownerRank, contextRank],
                              identity: identity))
        }
        if units.isEmpty, subject == nil { return nil }
        guard let best = units.map(\.rank).max(by: { $0.lexicographicallyPrecedes($1) }) else {
            return ExactEvidenceDelivery(query: query, sources: sources, selected: [], notFound: true)
        }
        guard best[0] >= 0 else {
            return ExactEvidenceDelivery(query: query, sources: sources, selected: [], notFound: true)
        }
        // Keep all equally qualified alternatives. Duplicate identical source
        // facts are one quote; different rows/conditions remain distinct.
        var identities = Set<String>()
        let selected = units.filter { $0.rank == best && identities.insert($0.identity).inserted }
        guard selected.contains(where: \.hasValue) else {
            return ExactEvidenceDelivery(query: query, sources: sources, selected: selected, notFound: true)
        }
        return ExactEvidenceDelivery(query: query, sources: sources, selected: selected, notFound: false)
    }

    private static func partCode(
        query: String, owner: String, results: [DocumentSearchResult], sourceChunks: [DocumentChunk]
    ) -> ExactEvidenceDelivery {
        // A complete sentence/row binds the code to one literal owner.
        // An abbreviated "Y takes CODE" can inherit the cartridge
        // attribute only in an uninterrupted chain of part statements.
        func modelKey(_ name: Substring) -> String {
            name.split(whereSeparator: \.isWhitespace).joined(separator: " ").lowercased()
        }
        let ownerKey = modelKey(owner[...])
        let code = #"([a-z][a-z0-9]*(?:[-_][a-z0-9]+)+|[a-z]+[0-9]+[a-z0-9]*)"#
        let matcher = try! NSRegularExpression(
            pattern: #"(?im)(?:^|(?<=[.!?])\s+)[ \t]*((?:the\s+)?([a-z0-9][a-z0-9 _-]{0,63}?)(\s+takes\s+(?:(?:the|a)\s+)?filter\s+cartridge\s+|\s+filter\s+cartridge\s+code\s*:\s*|\s+takes\s+)\#(code)(?:\.(?=\s|$)|(?=[ \t]*\r?$)))"#
        )
        let wanted = Set(results.map { $0.chunk.id })
        let originals = Dictionary(grouping: sourceChunks.lazy.filter { wanted.contains($0.id) }, by: \.id)
        var sources: [Source] = []
        var selected: [Unit] = []
        var visited = Set<UUID>()
        var values = Set<String>()
        var bytes = 0
        for result in results where visited.insert(result.chunk.id).inserted {
            let chunk = result.chunk
            let body = Data(chunk.body.utf8)
            bytes += body.count
            guard bytes <= 65_536,
                  let copies = originals[chunk.id], copies.count == 1, let original = copies.first,
                  original.documentID == chunk.documentID,
                  original.pageNumber == chunk.pageNumber, original.ordinal == chunk.ordinal,
                  original.sourceLineStart == chunk.sourceLineStart, original.sourceLineEnd == chunk.sourceLineEnd,
                  (chunk.pageNumber > 0 || chunk.sourceLineRange != nil),
                  Data(original.body.utf8) == body,
                  Data(original.title.utf8) == Data(chunk.title.utf8),
                  Data(original.documentTitle.utf8) == Data(chunk.documentTitle.utf8) else {
                return ExactEvidenceDelivery(query: query, sources: [], selected: [], notFound: true, invalid: true)
            }
            let sourceIndex = sources.count
            sources.append(Source(id: chunk.id, documentID: chunk.documentID, documentTitle: chunk.documentTitle,
                                  title: chunk.title, citation: result.citation, body: body))
            var chainEnd: String.Index?
            for match in matcher.matches(in: chunk.body, range: NSRange(chunk.body.startIndex..., in: chunk.body)) {
                guard let quote = Range(match.range(at: 1), in: chunk.body),
                      let named = Range(match.range(at: 2), in: chunk.body),
                      let attribute = Range(match.range(at: 3), in: chunk.body),
                      let part = Range(match.range(at: 4), in: chunk.body) else { continue }
                let explicit = chunk.body[attribute].trimmingCharacters(in: .whitespacesAndNewlines)
                    .caseInsensitiveCompare("takes") != .orderedSame
                let fromChain = chainEnd.map {
                    guard $0 <= quote.lowerBound else { return false }
                    let gap = chunk.body[$0..<quote.lowerBound]
                    return gap.allSatisfy(\.isWhitespace) && gap.filter(\.isNewline).count < 2
                } ?? false
                let value = String(chunk.body[part])
                guard (explicit || fromChain), value.utf8.contains(where: { (48...57).contains($0) }) else {
                    chainEnd = nil
                    continue
                }
                chainEnd = quote.upperBound
                guard modelKey(chunk.body[named]) == ownerKey else { continue }
                let folded = value.lowercased()
                guard values.insert(folded).inserted else { continue }
                let span = Span(start: chunk.body[..<quote.lowerBound].utf8.count,
                                end: chunk.body[..<quote.upperBound].utf8.count,
                                text: String(chunk.body[quote]))
                selected.append(Unit(source: sourceIndex, spans: [span], context: [], scalarKey: nil,
                                     focus: value, hasValue: true, rank: [], identity: folded))
            }
        }
        return ExactEvidenceDelivery(query: query, sources: sources, selected: selected, notFound: values.count != 1,
                                     restrictSnippetToSelection: true)
    }

    // Only compare the same explicit owner, attribute and heading.
    // Unrelated table rows and qualified values remain separate choices.
    var hasConflictingMeasurements: Bool {
        guard selected.count > 1 else { return false }
        var values: [[String]: String] = [:]
        for unit in selected where unit.hasValue {
            guard let key = unit.scalarKey,
                  let parts = Self.captures(#"^\s*([+\-−]?\d+(?:[.,]\d+)?)\s*([a-z%°℃]+|개월|시간|분|초|원|만원|년|일)(?:입니다|이다)?[.]?\s*$"#, unit.focus),
                  parts.count == 2 else { continue }
            let measurement = parts[0] + parts[1].lowercased()
            if let previous = values[key], previous != measurement { return true }
            values[key] = measurement
        }
        return false
    }

    var mayCheckExplicitLocalAlias: Bool { !invalid && notFound && selected.isEmpty }

    func render(query: String, results: [DocumentSearchResult]) -> GroundedAnswer {
        var resultsByID: [UUID: [DocumentSearchResult]] = [:]
        for result in results {
            resultsByID[result.chunk.id, default: []].append(result)
        }
        let valid = !invalid && self.query == Data(query.utf8)
            && Set(results.map { $0.chunk.id }) == Set(sources.map(\.id)) && sources.allSatisfy { source in
            let matches = resultsByID[source.id] ?? []
            return !matches.isEmpty && matches.allSatisfy {
                $0.chunk.documentID == source.documentID && Data($0.chunk.body.utf8) == source.body
                    && Data($0.chunk.documentTitle.utf8) == Data(source.documentTitle.utf8)
                    && Data($0.chunk.title.utf8) == Data(source.title.utf8) && $0.citation == source.citation
            }
        } && selected.allSatisfy { unit in
            guard sources.indices.contains(unit.source) else { return false }
            let bytes = sources[unit.source].body
            return (unit.spans + unit.context).allSatisfy { span in
                span.start >= 0 && span.end >= span.start && span.end <= bytes.count
                    && Data(bytes[span.start..<span.end]) == Data(span.text.utf8)
            }
        }
        guard valid else {
            return GroundedAnswer(state: .insufficientEvidence, title: "요청한 값을 확인하지 못했습니다",
                summary: "검색된 원문에서 요청한 대상·속성의 값을 확인하지 못했습니다.",
                highlights: [], snippets: [], confidenceLabel: "미발견", sourceCount: 0,
                footerNote: "검색된 본문 범위의 미발견이며, 문서 전체에 값이 없다는 뜻은 아닙니다.")
        }
        let blocks = selected.map { unit -> String in
            var seen = Set<SpanKey>()
            let exactSpans = (unit.spans + unit.context).filter {
                seen.insert(SpanKey(start: $0.start, end: $0.end)).inserted
            }.sorted { $0.start < $1.start }
            return exactSpans.map(\.text).joined(separator: "\n")
        }
        let ids = Set(selected.map { sources[$0.source].id })
        let snippets = sources.enumerated().filter { ids.contains($0.element.id) }.map { index, source in
            let body = restrictSnippetToSelection
                ? zip(selected, blocks).filter { $0.0.source == index }.map { $0.1 }.joined(separator: "\n")
                : String(decoding: source.body, as: UTF8.self)
            return EvidenceSnippet(title: source.title, body: body,
                            citation: source.citation, sourceChunkID: source.id)
        }
        if notFound || selected.isEmpty {
            let quotation = blocks.isEmpty ? "" : "\n\n요청한 대상·속성이 언급된 원문입니다.\n\n" + blocks.joined(separator: "\n\n")
            return GroundedAnswer(state: .insufficientEvidence, title: "요청한 값을 확인하지 못했습니다",
                summary: "검색된 원문에서 요청한 대상·속성의 값을 확인하지 못했습니다." + quotation,
                highlights: [], snippets: snippets, confidenceLabel: "미발견", sourceCount: ids.count,
                footerNote: "검색된 본문 범위의 미발견이며, 문서 전체에 값이 없다는 뜻은 아닙니다.")
        }
        let multiple = selected.count > 1
        return GroundedAnswer(state: .grounded,
            title: multiple ? "대상·조건을 선택해 주세요" : "관련 원문을 확인했습니다",
            summary: (multiple ? "관련 원문에 다음 대안이 있습니다. 어느 대상·조건을 말씀하시나요?\n\n" : "관련 원문입니다.\n\n")
                + blocks.joined(separator: "\n\n"),
            highlights: blocks.map { EvidenceHighlight(category: .reference, label: "원문·조건", text: $0) },
            snippets: snippets, confidenceLabel: "원문 확인", sourceCount: ids.count,
            footerNote: "인용은 검색된 원문의 대상·행·열·조건과 함께 표시합니다.")
    }

    private struct SpanKey: Hashable { let start: Int; let end: Int }
    private struct Fact {
        let label: String
        let owner: String?
        let rowKey: String
        let value: String
        let spans: [Span]
        let headings: [Int]
        let isTable: Bool
    }
    private struct Parsed { let lines: [Line]; let facts: [Fact]; let tableLines: Set<Int> }
    private struct Candidate { let source: Int; let parsed: Parsed; let fact: Fact; let label: String }

    // A bare number inherits a unit only from its own column.
    // Keep the original spans for display and use this form for comparison.
    private static func tableMeasurement(_ fact: Fact, label: String) -> String? {
        let allowed: Set<String>
        switch compact(label) {
        case "출력", "정격출력", "power", "ratedpower": allowed = ["w", "kw"]
        case "무게", "중량", "weight", "mass": allowed = ["g", "kg", "mg"]
        case "전압", "입력전압", "voltage": allowed = ["v", "mv", "kv"]
        case "압력", "공기압", "pressure": allowed = ["pa", "kpa", "bar", "psi"]
        case "폭", "전폭", "너비", "높이", "width", "height": allowed = ["mm", "cm", "m"]
        default: return fact.value
        }
        guard let parts = captures(#"^([+\-−]?\d+(?:[.,]\d+)*)\s*([a-z]*)$"#, fact.value) else { return nil }
        let header = captures(#"\(\s*([a-z]+)\s*\)"#, fact.label)?.first?.lowercased()
        let cell = parts[1].lowercased()
        let unit = cell.isEmpty ? header : cell
        guard let unit, allowed.contains(unit), header == nil || header == unit else { return nil }
        return parts[0] + " " + unit
    }

    private static func validHeader(_ cells: [String]) -> Bool {
        let keys = cells.map {
            compact($0.replacingOccurrences(of: #"\([^)]*\)"#, with: "", options: .regularExpression))
        }
        return keys.count > 1 && !keys.contains("") && Set(keys).count == keys.count
    }

    private static func parse(_ text: String, allowTSV: Bool, allowRatedPowerTable: Bool) -> Parsed? {
        var lines: [Line] = []
        var stack: [(level: Int, line: Int)] = []
        var offset = 0
        for part in text.split(separator: "\n", omittingEmptySubsequences: false) {
            let body = String(part)
            let end = offset + body.utf8.count
            let hasNewline = end < text.utf8.count
            let raw = body + (hasNewline ? "\n" : "")
            let content = body.trimmingCharacters(in: .newlines)
            if let heading = captures(#"^(#{1,6})\s+(.+)$"#, content) {
                while let last = stack.last, last.level >= heading[0].count { stack.removeLast() }
                stack.append((heading[0].count, lines.count))
            }
            lines.append(Line(span: Span(start: offset, end: offset + raw.utf8.count, text: raw),
                              text: content, headings: stack.map(\.line)))
            offset += raw.utf8.count
        }
        var facts: [Fact] = []
        var tableLines = Set<Int>()
        var index = 0
        while index < lines.count {
            let line = lines[index]
            // Plain UTF-8 TSV: preserve exact header/row spans; never rewrite
            // the stored original into Markdown or synthesize a cell quotation.
            if allowTSV && line.text.contains("\t") {
                let header = line.text.components(separatedBy: "\t").map { $0.trimmingCharacters(in: .whitespaces) }
                guard validHeader(header) else { return nil }
                tableLines.insert(index)
                var row = index + 1
                while row < lines.count, lines[row].text.contains("\t") {
                    let values = lines[row].text.components(separatedBy: "\t").map { $0.trimmingCharacters(in: .whitespaces) }
                    guard values.count == header.count, !values[0].isEmpty else { return nil }
                    tableLines.insert(row)
                    for column in 1..<header.count where !allowRatedPowerTable || header[0].lowercased() == "model" {
                        facts.append(Fact(label: header[column], owner: nil, rowKey: values[0], value: values[column],
                            spans: [line.span, lines[row].span], headings: lines[row].headings, isTable: true))
                    }
                    row += 1
                }
                guard row > index + 1 else { return nil }
                index = row
                continue
            }
            if line.text.contains("|") {
                let plainHeader = plainPipeCells(line.text)
                let plainKeys = plainHeader.map { $0.lowercased() }
                let plainPowerTable = allowRatedPowerTable && plainKeys.first == "model"
                    && plainKeys.contains("rated power") && plainKeys.allSatisfy { !$0.isEmpty }
                    && Set(plainKeys).count == plainKeys.count
                let header: [String]
                let headerSpan: Span
                let firstRow: Int
                if plainPowerTable {
                    guard validHeader(plainHeader) else { return nil }
                    header = plainHeader
                    headerSpan = line.span
                    firstRow = index + 1
                } else {
                    guard let markdownHeader = cells(line.text), validHeader(markdownHeader), index + 1 < lines.count,
                          let separator = cells(lines[index + 1].text), separator.count == markdownHeader.count,
                          separator.allSatisfy({ has(#"^:?-{3,}:?$"#, $0) }) else { return nil }
                    header = markdownHeader
                    headerSpan = Span(start: line.span.start, end: lines[index + 1].span.end,
                                      text: line.span.text + lines[index + 1].span.text)
                    firstRow = index + 2
                }
                tableLines.formUnion(index..<firstRow)
                var row = firstRow
                while row < lines.count, lines[row].text.contains("|") {
                    let values = plainPowerTable ? plainPipeCells(lines[row].text) : cells(lines[row].text)
                    guard let values, values.count == header.count, !values[0].isEmpty else { return nil }
                    tableLines.insert(row)
                    for column in 1..<header.count where !allowRatedPowerTable || header[0].lowercased() == "model" {
                        facts.append(Fact(label: header[column], owner: nil, rowKey: values[0], value: values[column],
                            spans: [headerSpan, lines[row].span], headings: lines[row].headings, isTable: true))
                    }
                    row += 1
                }
                guard row > firstRow else { return nil }
                index = row
                continue
            }
            let stripped = line.text.trimmingCharacters(in: .whitespaces)
            if let declaration = captures(#"^(.+?)의 (.+?)(?:은|는) (.*)$"#, stripped) {
                facts.append(Fact(label: declaration[1], owner: declaration[0], rowKey: "", value: declaration[2],
                                  spans: [line.span], headings: line.headings, isTable: false))
            } else if let colon = stripped.firstIndex(of: ":") {
                facts.append(Fact(label: String(stripped[..<colon]), owner: nil, rowKey: "",
                                  value: String(stripped[stripped.index(after: colon)...]),
                                  spans: [line.span], headings: line.headings, isTable: false))
            }
            index += 1
        }
        return Parsed(lines: lines, facts: facts, tableLines: tableLines)
    }

    private static func plainPipeCells(_ text: String) -> [String] {
        text.components(separatedBy: "|").map { $0.trimmingCharacters(in: .whitespaces) }
    }

    private static func cells(_ text: String) -> [String]? {
        let text = text.trimmingCharacters(in: .whitespaces)
        guard text.hasPrefix("|"), text.hasSuffix("|") else { return nil }
        return String(text.dropFirst().dropLast()).components(separatedBy: "|").map {
            $0.trimmingCharacters(in: .whitespaces)
        }
    }
    private static func compact(_ text: String) -> String { text.lowercased().filter { !$0.isWhitespace } }

    /// Whether `phrase` occurs in `text` as a literal, ignoring case and
    /// any whitespace between its characters, bounded by a non-letter/
    /// non-number (or a Korean particle after it). This used to build a
    /// regular expression with `\s*` between every character of the
    /// phrase and compile it per candidate: the phrase comes from chunk
    /// labels, owners, and row keys, so a long or repetitive label paid
    /// a huge pattern compile per fact and could backtrack over
    /// repetitive text. Matching the phrase against the text's
    /// non-whitespace characters is the same test — gaps between
    /// consecutive matched characters are whitespace by construction —
    /// and a Knuth-Morris-Pratt scan keeps it linear in both lengths.
    private static func literal(_ phrase: String, in text: String) -> Bool {
        let needle = Array(compact(phrase))
        guard needle.count >= 2 else { return false }
        let haystack = Array(text.lowercased())
        var filtered: [Character] = []
        var positions: [Int] = []
        filtered.reserveCapacity(haystack.count)
        positions.reserveCapacity(haystack.count)
        for (index, character) in haystack.enumerated() where !character.isWhitespace {
            filtered.append(character)
            positions.append(index)
        }
        guard needle.count <= filtered.count else { return false }

        var failure = [Int](repeating: 0, count: needle.count)
        var length = 0
        for index in 1..<needle.count {
            while length > 0 && needle[index] != needle[length] {
                length = failure[length - 1]
            }
            if needle[index] == needle[length] { length += 1 }
            failure[index] = length
        }

        var matched = 0
        for index in filtered.indices {
            while matched > 0 && filtered[index] != needle[matched] {
                matched = failure[matched - 1]
            }
            if filtered[index] == needle[matched] { matched += 1 }
            guard matched == needle.count else { continue }
            let start = positions[index - needle.count + 1]
            let end = positions[index] + 1
            if hasLiteralBoundaries(haystack, start: start, end: end) { return true }
            matched = failure[matched - 1]
        }
        return false
    }

    private static func hasLiteralBoundaries(_ haystack: [Character], start: Int, end: Int) -> Bool {
        if start > 0 {
            let before = haystack[start - 1]
            if before.isLetter || before.isNumber { return false }
        }
        guard end < haystack.count else { return true }
        let next = haystack[end]
        if !next.isLetter && !next.isNumber { return true }
        // A particle attached directly to the phrase is a boundary,
        // the same allowance the regular expression made.
        let particles = ["의", "은", "는", "을", "를", "에서", "에게", "으로", "로", "에", "와", "과"]
        let suffix = haystack[end...]
        return particles.contains { particle in
            let characters = Array(particle)
            return suffix.count >= characters.count
                && Array(suffix.prefix(characters.count)) == characters
        }
    }
    private static func has(_ pattern: String, _ text: String) -> Bool {
        text.range(of: pattern, options: [.regularExpression, .caseInsensitive]) != nil
    }
    private static func captures(_ pattern: String, _ text: String) -> [String]? {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive),
              let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..<text.endIndex, in: text)) else { return nil }
        return (1..<match.numberOfRanges).compactMap {
            Range(match.range(at: $0), in: text).map { String(text[$0]) }
        }
    }
    private static func tokens(_ text: String) -> [String] {
        matches(#"[0-9]+(?:\.[0-9]+)?[a-z%°℃]*|[a-z]+[0-9]*|[가-힣]{2,}"#, text)
    }
    private static func models(_ text: String) -> Set<String> {
        Set(matches(#"(?<![a-z0-9])[a-z]+[0-9]+[a-z0-9-]*(?![a-z0-9])"#, text).map { $0.lowercased() })
    }
    private static func matches(_ pattern: String, _ text: String) -> [String] {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive) else { return [] }
        return regex.matches(in: text, range: NSRange(text.startIndex..<text.endIndex, in: text)).compactMap {
            Range($0.range, in: text).map { String(text[$0]) }
        }
    }
}

enum GroundedAnswerService {
    static func indexedAliasCandidate(query: String, results: [DocumentSearchResult],
                                      publications: [UUID: IndexedAliasPublication]) -> IndexedAliasCandidate? {
        LocalDimensionAlias.indexedCandidate(query: query, results: results, publications: publications)
    }

    static func sample(from response: AssistantResponsePreview) -> GroundedAnswer {
        GroundedAnswer(
            state: .sample,
            title: response.title,
            summary: response.summary,
            highlights: response.highlights,
            snippets: response.snippets,
            confidenceLabel: "Demo",
            sourceCount: response.snippets.count,
            footerNote: "아직 내 문서가 없어서 샘플 답변으로 사용 흐름을 보여줍니다."
        )
    }

    static func answer(
        query: String,
        rewrite: QueryRewritePreview,
        results: [DocumentSearchResult],
        documentCount: Int,
        exactEvidence: ExactEvidenceDelivery? = nil,
        sourceChunks: [DocumentChunk] = [],
        verifiedIndexedAlias: VerifiedIndexedAliasCandidate? = nil,
        verifiedOnly: Bool = false
    ) -> GroundedAnswer {
        guard documentCount > 0 else {
            return GroundedAnswer(
                state: .noDocuments,
                title: "먼저 문서를 추가해 주세요",
                summary: "보관함에 PDF를 넣으면 AgentDoc이 문서를 청크로 나누고, 질문에 맞는 근거를 찾아 답변을 구성합니다.",
                highlights: [
                    EvidenceHighlight(category: .actionRequired, label: "다음 행동", text: "문서 탭에서 PDF 가져오기"),
                    EvidenceHighlight(category: .reference, label: "지원 형식", text: "현재는 텍스트 레이어가 있는 PDF를 우선 지원")
                ],
                snippets: [],
                confidenceLabel: "대기",
                sourceCount: 0,
                footerNote: "문서가 추가되기 전에는 실제 근거 답변을 만들지 않습니다."
            )
        }

        let requestedQuery = rewrite.originalQuery == query ? rewrite.requestQuery : query
        if let answer = confirmedEventDetails(query: requestedQuery, results: results) {
            return answer
        }
        if let answer = confirmedRecruitmentDeadline(query: requestedQuery, results: results) {
            return answer
        }
        if let answer = UnqualifiedRangeEvidence.answer(query: requestedQuery, results: results) {
            return answer
        }

        // A prepared bundle owns its validation/failure state. Never send an
        // invalid bundle through the first-statement legacy path.
        if let exactEvidence {
            if exactEvidence.hasConflictingMeasurements {
                return insufficientAnswer(query: query, rewrite: rewrite, documentCount: documentCount)
            }
            let exact = exactEvidence.render(query: requestedQuery, results: results)
            if exact.state == .insufficientEvidence, exactEvidence.mayCheckExplicitLocalAlias,
               let (source, quote) = verifiedIndexedAlias.flatMap({ $0.lookup.language == .ko ? ($0.source, $0.quote) : nil })
                    ?? LocalDimensionAlias.selectKoreanWidth(query: requestedQuery, results: results, sourceChunks: sourceChunks) {
                return GroundedAnswer(
                    state: .grounded, title: title(for: rewrite, topResult: source),
                    summary: quote, highlights: [], snippets: snippets(from: [source]),
                    confidenceLabel: "원문 확인", sourceCount: 1,
                    footerNote: "원문의 같은 구절에서 약어 정의와 측정값을 확인했습니다."
                )
            }
            return exact
        }

        guard results.isEmpty == false else {
            return insufficientAnswer(query: query, rewrite: rewrite, documentCount: documentCount)
        }
        if let decision = ScopedCoverageIntervalEvidence.answer(query: query, results: results) {
            return decision
        }
        if let decision = englishWarrantyDecision(query: query, results: results,
                                                  originals: verifiedOnly ? sourceChunks : []) {
            return decision
        }

        if let timing = ApplicableTimingEvidence(requestedQuery) {
            guard let (source, quote) = timing.select(results) else {
                return insufficientAnswer(query: query, rewrite: rewrite, documentCount: documentCount)
            }
            return GroundedAnswer(
                state: .grounded, title: title(for: rewrite, topResult: source),
                summary: quote, highlights: [], snippets: snippets(from: [source]),
                confidenceLabel: rewrite.confidenceLabel, sourceCount: 1,
                footerNote: "대상과 적용 조건이 같은 시간 규칙을 원문에서 인용했습니다."
            )
        }
        if let report = ReportEvidence(query) {
            guard let (source, quote) = report.select(results) else {
                return insufficientAnswer(query: query, rewrite: rewrite, documentCount: documentCount)
            }
            return GroundedAnswer(
                state: .grounded, title: title(for: rewrite, topResult: source),
                summary: report.summary(quote, source: source), highlights: [], snippets: snippets(from: [source]),
                confidenceLabel: rewrite.confidenceLabel, sourceCount: 1,
                footerNote: report.footerNote
            )
        }
        if let duration = EventDurationEvidence(query) {
            guard let (source, quote) = duration.select(results) else {
                return insufficientAnswer(query: query, rewrite: rewrite, documentCount: documentCount)
            }
            return GroundedAnswer(
                state: .grounded, title: title(for: rewrite, topResult: source),
                summary: quote, highlights: [], snippets: snippets(from: [source]),
                confidenceLabel: rewrite.confidenceLabel, sourceCount: 1,
                footerNote: "원문에서 해당 활동의 시간을 확인했습니다."
            )
        }
        if let period = ScopedPeriodHeadcount(requestedQuery) {
            guard let (source, quote) = period.select(results) else {
                return insufficientAnswer(query: query, rewrite: rewrite, documentCount: documentCount)
            }
            return GroundedAnswer(
                state: .grounded, title: title(for: rewrite, topResult: source),
                summary: quote, highlights: [], snippets: snippets(from: [source]),
                confidenceLabel: rewrite.confidenceLabel, sourceCount: 1,
                footerNote: "해당 기간과 대상이 명시된 인원수를 인용했습니다."
            )
        }
        if let omission = CoverageOmissionEvidence(requestedQuery) {
            guard documentCount == 1, let (source, quote) = omission.select(results) else {
                return insufficientAnswer(query: query, rewrite: rewrite, documentCount: documentCount)
            }
            return GroundedAnswer(
                state: .grounded, title: title(for: rewrite, topResult: source),
                summary: quote, highlights: [], snippets: snippets(from: [source]),
                confidenceLabel: rewrite.confidenceLabel, sourceCount: 1,
                footerNote: "원문에 명시된 자료의 범위를 인용했습니다."
            )
        }
        let request = EvidenceRequest(query: query, rewrite: rewrite)
        if verifiedOnly, let sheet = FactSheetEvidence(query) {
            guard let (hit, quote) = sheet.select(results, originals: sourceChunks) else {
                return insufficientAnswer(query: query, rewrite: rewrite, documentCount: documentCount)
            }
            return GroundedAnswer(state: .grounded, title: title(for: rewrite, topResult: hit),
                summary: quote, highlights: [], snippets: snippets(from: [hit]),
                confidenceLabel: "원문 확인", sourceCount: 1, footerNote: "질문에 해당하는 원문 구절을 인용했습니다.")
        }
        if verifiedOnly, let encounter = PlannedEncounterCountEvidence(requestedQuery) {
            if let answer = encounter.answer(ranked: results, originals: sourceChunks) { return answer }
            return insufficientAnswer(query: query, rewrite: rewrite, documentCount: documentCount)
        }
        if verifiedOnly, let minimumPower = ScopedMinimumPowerEvidence(requestedQuery) {
            if let answer = minimumPower.answer(ranked: results, originals: sourceChunks) { return answer }
            return insufficientAnswer(query: query, rewrite: rewrite, documentCount: documentCount)
        }
        if verifiedOnly, let partition = MonthlyPartitionEvidence(requestedQuery) {
            if let answer = partition.answer(ranked: results, originals: sourceChunks) { return answer }
            return insufficientAnswer(query: query, rewrite: rewrite, documentCount: documentCount)
        }
        if verifiedOnly, let literal = LiteralPropositionEvidence(requestedQuery) {
            if literal.isBlockedBySnapshot(sourceChunks) {
                var refusal = GroundedAnswer(state: .insufficientEvidence, title: "원문의 동일 항목을 확인해 주세요",
                    summary: "동일한 대상·항목의 값이나 문서 범위가 불확실하여 하나로 확정할 수 없습니다.",
                    highlights: [], snippets: [], confidenceLabel: "근거 부족", sourceCount: 0,
                    footerNote: "검색 결과 순위만으로 상충하거나 확인하지 못한 내용을 답으로 정하지 않습니다.")
                refusal.withheldRelatedCandidate = !results.isEmpty
                return refusal
            }
            if let grounded = literal.grounded(from: results, originals: sourceChunks) {
                return grounded
            }
        }
        if request.asksLiteralPostalCutoff {
            // An unscoped mail question must not silently choose one
            // conflicting rule. Compare every supported retrieved statement,
            // not just the first selected chunk.
            var rules: Set<String> = []
            var sources: Set<UUID> = []
            for result in results where request.accepts(result.chunk) {
                for statement in evidenceSegments(from: result.chunk.body)
                    where request.acceptsStatement(statement, chunk: result.chunk) {
                    rules.insert(statement.filter { !$0.isWhitespace })
                    sources.insert(result.chunk.documentID)
                }
            }
            guard rules.count == 1, sources.count == 1 else {
                return insufficientAnswer(query: query, rewrite: rewrite, documentCount: documentCount)
            }
        }
        let verifyWarranty = verifiedOnly && request.asksUnscopedWarrantyPeriod
        let candidates = results.lazy.compactMap { result -> (DocumentSearchResult, String)? in
            guard request.accepts(result.chunk) else { return nil }
            var statements = evidenceSegments(from: result.chunk.body)
            if request.requestsMultipleAttributes { statements.append(result.chunk.body) }
            let eligible = statements.filter { request.acceptsStatement($0, chunk: result.chunk) }
            if verifyWarranty, let literalTerm = eligible.first(where: { request.warrantyMonths(in: $0) != nil }) {
                return (result, literalTerm)
            }
            let conditionalAligned = request.conditionalActionStatements(in: eligible)
            let actionAligned = request.methodAlignedStatements(in: conditionalAligned)
            guard let statement = bestSentence(in: actionAligned, matching: request.terms, request: request) else { return nil }
            return (result, statement)
        }
        var iterator = candidates.makeIterator()
        // A shipping interval in a warranty booklet can outrank the warranty
        // itself. Keep search order intact and select only a ranked literal.
        let literal = verifyWarranty ? candidates.first { request.warrantyMonths(in: $0.1) != nil } : nil
        guard let (selected, firstEvidence) = literal ?? iterator.next() else {
            if let (source, quote) = verifiedIndexedAlias.flatMap({ $0.lookup.language == .en ? ($0.source, $0.quote) : nil })
                ?? LocalDimensionAlias.select(query: requestedQuery, results: results, sourceChunks: sourceChunks) {
                return GroundedAnswer(
                    state: .grounded, title: title(for: rewrite, topResult: source),
                    summary: quote, highlights: [], snippets: snippets(from: [source]),
                    confidenceLabel: "원문 확인", sourceCount: 1,
                    footerNote: "원문의 같은 구절에서 약어 정의와 측정값을 확인했습니다."
                )
            }
            if let hit = ScopedDimensionBullet.select(requestedQuery, results: results, originals: sourceChunks) {
                return GroundedAnswer(
                    state: .grounded, title: title(for: rewrite, topResult: hit.source),
                    summary: hit.quote, highlights: [], snippets: snippets(from: [hit.source]),
                    confidenceLabel: "원문 확인", sourceCount: 1,
                    footerNote: "The named layer and thickness are stated in the same original list item."
                )
            }
            return insufficientAnswer(query: query, rewrite: rewrite, documentCount: documentCount)
        }
        if request.asksUnscopedWarrantyPeriod, let months = request.warrantyMonths(in: firstEvidence) {
            if verifiedOnly, let refusal = warrantyCheckFailure(in: sourceChunks, marker: "보증", conflicts: { statement in
                request.conflictsWithWarranty(months, in: statement)
            }) {
                return refusal
            }
            // One imported document can contain multiple sections or pages.
            // Compare literal warranty terms across its retrieved passages,
            // including other statements in the selected passage.
            if let conflicting = results.first(where: { result in
                guard result.chunk.documentID == selected.chunk.documentID, request.accepts(result.chunk) else { return false }
                return evidenceSegments(from: result.chunk.body).contains { statement in
                    guard let otherMonths = request.warrantyMonths(in: statement) else { return false }
                    return otherMonths != months
                }
            }) {
                let sources = conflicting.chunk.id == selected.chunk.id ? [selected] : [selected, conflicting]
                return GroundedAnswer(
                    state: .insufficientEvidence,
                    title: "보증 기간이 서로 다르게 적혀 있습니다",
                    summary: "같은 문서에 보증 기간이 다르게 적혀 있어 하나를 정할 수 없습니다. 아래 원문의 제품과 적용 조건을 확인해 주세요.",
                    highlights: [], snippets: snippets(from: sources),
                    confidenceLabel: "원문 확인 필요", sourceCount: sources.count,
                    footerNote: "조건을 확인하기 전에는 어느 한 기간을 답으로 정하지 않습니다."
                )
            }
            while let (other, statement) = iterator.next() {
                guard other.chunk.documentID != selected.chunk.documentID,
                      let otherMonths = request.warrantyMonths(in: statement),
                      otherMonths != months else { continue }
                return GroundedAnswer(
                    state: .insufficientEvidence,
                    title: "어떤 제품의 보증 기간인가요?",
                    summary: "문서마다 보증 기간이 다릅니다. 문서 이름이나 제품명을 넣어 다시 질문해 주세요.",
                    highlights: [], snippets: [], confidenceLabel: "대상 확인 필요", sourceCount: 0,
                    footerNote: "보증 기간이 다른 문서 중 하나를 임의로 선택하지 않습니다."
                )
            }
        }
        if request.requiresUniqueCondition {
            while let (_, next) = iterator.next() {
                guard next == firstEvidence else {
                    return insufficientAnswer(query: query, rewrite: rewrite, documentCount: documentCount)
                }
            }
        }
        if let scope = request.cancellationFeeScope {
            switch EvidenceRequest.cancellationFeeEvidence(
                in: evidenceSegments(from: selected.chunk.body), scope: scope
            ) {
            case .notApplicable: break
            case .conflicting:
                return GroundedAnswer(
                    state: .insufficientEvidence,
                    title: "취소 수수료 조건을 확인해 주세요",
                    summary: "문서에 같은 취소 시점의 수수료가 서로 다르게 적혀 있어 하나를 정할 수 없습니다.",
                    highlights: [], snippets: snippets(from: [selected]),
                    confidenceLabel: "원문 확인 필요", sourceCount: 1,
                    footerNote: "참고 문단에서 적용되는 조건이나 정책을 확인해 주세요."
                )
            case let .alternatives(before, dayOf):
                let alternatives = [before, dayOf]
                return GroundedAnswer(
                    state: .grounded,
                    title: "취소 시점별 수수료",
                    summary: "취소하는 시점에 따라 수수료가 다릅니다.\n\n" + alternatives.joined(separator: "\n"),
                    highlights: alternatives.map { EvidenceHighlight(category: .condition, label: "원문·조건", text: $0) },
                    snippets: snippets(from: [selected]), confidenceLabel: "원문 확인", sourceCount: 1,
                    footerNote: "두 경우의 수수료를 문서에 적힌 조건과 함께 표시합니다."
                )
            }
        }
        let hasStructuredProof = request.hasStructuredStatementProof(firstEvidence)
        if verifiedOnly && !hasStructuredProof {
            // Search stays available, but its nearest excerpt cannot become
            // the strict answer's summary, citation, or model input.
            var related = GroundedAnswer(state: .insufficientEvidence, title: "관련 문서는 있지만 답은 확인되지 않았어요",
                summary: "질문과 관련된 문서를 찾았지만, 원문에서 요청한 사실을 확인하지 못했어요.",
                highlights: [], snippets: [], confidenceLabel: "관련 결과만", sourceCount: 0,
                footerNote: "관련 검색 결과는 원문 탐색을 위한 것이며 질문의 답은 아닙니다.")
            related.withheldRelatedCandidate = true
            return related
        }
        let topResults = [selected]
        let sourceCount = 1

        var answer = GroundedAnswer(
            state: .grounded,
            title: title(for: rewrite, topResult: topResults.first),
            summary: firstEvidence,
            highlights: highlights(from: firstEvidence, rewrite: rewrite, request: request),
            snippets: snippets(from: topResults),
            confidenceLabel: rewrite.confidenceLabel,
            sourceCount: sourceCount,
            footerNote: hasStructuredProof ? "답변은 위 참고 문단 안에서 확인된 내용만 사용합니다." : "이 문단은 관련 검색 결과이며, 질문에 대한 검증된 답변은 아닙니다.",
            rephrasingSource: hasStructuredProof ? firstEvidence : nil
        )
        // Legacy source payload is kept for older SDK consumers. New
        // consumers cannot see an unproved excerpt via factualCitations.
        answer.withheldRelatedCandidate = !hasStructuredProof
        return answer
    }

    // An explicit confirmation of a named program's exact deadline must
    // not promote a month-only notice, a tentative date, or a neighboring row.
    private static func confirmedRecruitmentDeadline(
        query: String, results: [DocumentSearchResult]
    ) -> GroundedAnswer? {
        let date = #"([12][0-9]{3})년\h*(0?[1-9]|1[0-2])월\h*(0?[1-9]|[12][0-9]|3[01])일"#
        let question = #"^\h*([가-힣A-Za-z0-9][가-힣A-Za-z0-9 .·&-]{1,79}?)(?:의)?\h+모집\h+마감(?:일)?(?:은|이)\h+"#
            + date + #"(?:로|으로)\h+확정(?:이야|인가요|입니까)[?？]\h*$"#
        func capture(_ pattern: String, _ input: String) -> [[String]] {
            guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }
            return regex.matches(in: input, range: NSRange(input.startIndex..., in: input)).map { match in
                (0..<match.numberOfRanges).compactMap { Range(match.range(at: $0), in: input).map { String(input[$0]) } }
            }
        }
        guard let request = capture(question, query).first, request.count == 5 else { return nil }
        func calendarKey(_ parts: ArraySlice<String>) -> String? {
            let values = parts.compactMap(Int.init)
            guard values.count == 3, DateComponents(year: values[0], month: values[1], day: values[2])
                .isValidDate(in: Calendar(identifier: .gregorian)) else { return nil }
            return values.map(String.init).joined(separator: "-")
        }

        let name = NSRegularExpression.escapedPattern(for: request[1])
        let declaration = #"(?m)^\h*"# + name
            + #"(?:의)?\h+모집\h+마감(?:일)?(?:은|이)\h+"# + date
            + #"(?:로|으로)\h+확정(?:되었습니다|됐습니다|되었다|됐다)[.。]?\h*$"#
        var facts: [String: (DocumentSearchResult, String)] = [:]
        for result in results {
            for fields in capture(declaration, result.chunk.body) where fields.count == 4 {
                if let key = calendarKey(fields.dropFirst()), facts[key] == nil {
                    facts[key] = (result, fields[0].trimmingCharacters(in: .whitespaces))
                }
            }
        }
        guard facts.count == 1, let wanted = calendarKey(request.dropFirst(2)),
              let (source, quote) = facts[wanted] else {
            return GroundedAnswer(state: .insufficientEvidence, title: "확정 모집 마감일을 확인하지 못했습니다",
                summary: "검색된 원문에서 이 사업의 모집 마감이 질문에 나온 날짜로 확정됐는지 확인할 수 없습니다.",
                highlights: [], snippets: [], confidenceLabel: "근거 부족", sourceCount: 0,
                footerNote: "예정 월이나 다른 사업의 날짜는 확정일로 인용하지 않습니다.")
        }
        return GroundedAnswer(state: .grounded, title: "확정 모집 마감일", summary: quote,
            highlights: [], snippets: snippets(from: [source]), confidenceLabel: "원문 확인", sourceCount: 1,
            footerNote: "같은 사업과 마감일이 명시된 원문을 인용했습니다.")
    }

    // This exact two-field intent opts out of the generic ranked-passage answer.
    // A flattened schedule, a provisional date, or separate rows cannot confirm
    // both fields for the named event. Leave those pages in search results.
    private static func confirmedEventDetails(
        query: String, results: [DocumentSearchResult]
    ) -> GroundedAnswer? {
        let intent = #"^\s*(?:이\s+자료에서\s+)?([가-힣A-Za-z0-9][가-힣A-Za-z0-9 .·&-]{1,79}?)의\s+확정\s+도시와\s+(?:정확한\s+)?개최일(?:을|이)\s+(?:알려\s*줘(?:요)?|알려\s*주세요|언제(?:인가요|입니까))(?:[.!?？。])?\s*$"#
        guard let filter = try? NSRegularExpression(pattern: intent),
              let hit = filter.firstMatch(in: query, range: NSRange(query.startIndex..., in: query)),
              let nameRange = Range(hit.range(at: 1), in: query) else { return nil }
        let name = NSRegularExpression.escapedPattern(for: String(query[nameRange]))
        let pattern = #"(?m)^\h*"# + name
            + #"의\h+확정\h+개최\h+도시는\h+([가-힣]{2,15}|[A-Za-z]{2,30})이고,?\h+(?:확정\h+)?개최일은\h+([12][0-9]{3})년\h*(0?[1-9]|1[0-2])월\h*(0?[1-9]|[12][0-9]|3[01])일(?:입니다|이다)[.。]?\h*$"#
        let declaration = try? NSRegularExpression(pattern: pattern)
        let calendar = Calendar(identifier: .gregorian)
        var verified: [String: (DocumentSearchResult, String)] = [:]
        for result in results {
            let body = result.chunk.body
            for line in declaration?.matches(in: body, range: NSRange(body.startIndex..., in: body)) ?? [] {
                let fields = (0...4).compactMap { Range(line.range(at: $0), in: body).map { String(body[$0]) } }
                guard fields.count == 5,
                      !["미정", "미확정", "미공개", "협의중", "검토중", "추후안내", "추후공지", "비공개", "미발표"].contains(fields[1]),
                      let year = Int(fields[2]), let month = Int(fields[3]), let day = Int(fields[4]) else { continue }
                let components = DateComponents(year: year, month: month, day: day)
                guard components.isValidDate(in: calendar) else { continue }
                let key = "\(fields[1].lowercased())|\(year)-\(month)-\(day)"
                if verified[key] == nil {
                    verified[key] = (result, fields[0].trimmingCharacters(in: .whitespaces))
                }
            }
        }
        guard verified.count == 1, let (result, quote) = verified.values.first else {
            return GroundedAnswer(
                state: .insufficientEvidence, title: "확정 개최 정보를 확인하지 못했습니다",
                summary: "검색된 원문에서 같은 행사의 확정 도시와 정확한 개최일을 함께 확인할 수 없습니다.",
                highlights: [], snippets: [], confidenceLabel: "근거 부족", sourceCount: 0,
                footerNote: "비슷한 행사나 예정 정보를 확정 답변으로 사용하지 않습니다."
            )
        }
        return GroundedAnswer(
            state: .grounded, title: "확정 개최 정보", summary: quote,
            highlights: [], snippets: snippets(from: [result]), confidenceLabel: "원문 확인", sourceCount: 1,
            footerNote: "도시와 개최일이 모두 적힌 원문을 인용했습니다."
        )
    }

    // Retrieval limits presentation, not a contradiction check. Unranked
    // statements can veto a verified answer but never supply its citation.
    private static func warrantyCheckFailure(in originals: [DocumentChunk], marker: String,
                                             conflicts: (String) -> Bool) -> GroundedAnswer? {
        func overLimit() -> GroundedAnswer {
            let english = marker == "warranty"
            return GroundedAnswer(state: .insufficientEvidence,
                title: english ? "Narrow the warranty search" : "보증 기간 검색 범위를 좁혀 주세요",
                summary: english
                    ? "Too much text to check all terms. Substitute your file name in this question. Using \"filename.txt\", what is the warranty period?"
                    : "검색 범위가 넓어 모든 조건을 대조하지 못했습니다. 실제 파일명으로 질문해 주세요. 예) \"파일명.txt\"에서 보증 기간은 몇 년인가요?",
                highlights: [], snippets: [], confidenceLabel: english ? "Incomplete check" : "검증 미완료", sourceCount: 0,
                footerNote: english ? "Check the original for exceptions." : "원문에서 예외 조건을 확인하세요.")
        }
        guard originals.count <= 1200 else { return overLimit() }
        var remaining = 1_048_576
        for chunk in originals {
            remaining -= chunk.body.utf8.count
            guard remaining >= 0 else { return overLimit() }
            guard chunk.body.localizedCaseInsensitiveContains(marker) else { continue }
            if evidenceSegments(from: chunk.body, minimumLength: 1).contains(where: conflicts) { return warrantyRefusal() }
            if chunk.body.contains(where: \.isNewline) {
                for line in chunk.body.components(separatedBy: .newlines)
                    where evidenceSegments(from: line, minimumLength: 1).contains(where: conflicts) { return warrantyRefusal() }
            }
        }
        return nil
    }

    private static func warrantyRefusal() -> GroundedAnswer {
        GroundedAnswer(state: .insufficientEvidence, title: "보증 기간 확인 필요",
            summary: "검색 범위에서 보증 기간을 하나로 확인할 수 없습니다. 문서 이름이나 제품명을 지정해 주세요.",
            highlights: [], snippets: [], confidenceLabel: "근거 부족", sourceCount: 0,
            footerNote: "검색 순위로 적용할 기간을 결정하지 않습니다.")
    }

    // Only literal English warranty periods with a comparable owner and
    // start event. Do not resolve authority from rank, revision number, or
    // printed page order. Conditional and supersession prose need a reader.
    private static func englishWarrantyDecision(query: String, results: [DocumentSearchResult],
                                                originals: [DocumentChunk]) -> GroundedAnswer? {
        guard query.localizedCaseInsensitiveContains("warranty") else { return nil }
        let namedQuery = try! NSRegularExpression(
            pattern: #"(?i)^\s*what\s+is\s+the\s+warranty\s+(?:period|duration)\s+for\s+(?:the\s+)?([a-z0-9][a-z0-9 _-]{0,63}?)\s*[?]?\s*$"#
        )
        let isUnscoped = query.range(
            of: #"(?i)^\s*(?:how\s+many\s+(?:years|months)\s+is\s+the\s+warranty\s+(?:period|duration)|what\s+is\s+the\s+warranty\s+(?:period|duration))\s*[?]?\s*$"#,
            options: .regularExpression
        ) != nil
        func key(_ text: Substring) -> String {
            text.split(whereSeparator: \.isWhitespace).joined(separator: " ").lowercased()
        }
        var owner = namedQuery.firstMatch(in: query, range: NSRange(query.startIndex..., in: query))
            .flatMap { Range($0.range(at: 1), in: query) }.map { key(query[$0]) }
        if !originals.isEmpty, owner == nil, !isUnscoped,
           let pattern = try? NSRegularExpression(pattern: #"(?i)^\s*what\s+is\s+the\s+([a-z0-9][a-z0-9 _-]{0,63}?)\s+warranty\s+(?:period|duration)\s*\??\s*$"#),
           let match = pattern.firstMatch(in: query, range: NSRange(query.startIndex..., in: query)),
           let subject = Range(match.range(at: 1), in: query) {
            owner = key(query[subject])
        }
        guard isUnscoped || owner != nil else { return nil }
        let qualifier = originals.isEmpty ? #"\s+(?:period|duration)"# : #"\b(?:\s+(?:period|duration))?"#
        let duration = #"\s*(?::|is\s+|lasts\s+)\s*([0-9]{1,4})\s*(years?|months?)(?:\s+from\s+(?:the\s+date\s+of\s+)?(purchase|installation|delivery))?\.?\s*$"#
        let subjectFirst = #"(?i)^\s*(?:(?:the\s+)?([a-z0-9][a-z0-9 _-]{0,63}?)(?:\s*:\s*|\s+))?warranty"# + qualifier
        let warrantyFirst = #"(?i)^\s*(?:the\s+)?warranty"# + qualifier + #"\s+for\s+(?:the\s+)?([a-z0-9][a-z0-9 _-]{0,63}?)\s+"#
        let statementPattern = try! NSRegularExpression(pattern: subjectFirst + duration)
        let forModel = originals.isEmpty ? nil : try! NSRegularExpression(pattern: warrantyFirst + duration)
        // A quantified term with extra conditions or a different unit can veto
        // a verified period, but never supply one. Compare the entire model name.
        let quantified = #"\s*(?::|is\s+|lasts\s+)\s*[0-9]{1,4}\s*(?:years?|months?|weeks?|days?)\b"#
        let possibleExceptions = originals.isEmpty ? [] : [subjectFirst, warrantyFirst].map {
            try! NSRegularExpression(pattern: $0 + quantified)
        }
        func parse(_ statement: String) -> (owner: String, start: String, months: Int)? {
            let range = NSRange(statement.startIndex..., in: statement)
            guard let match = statementPattern.firstMatch(in: statement, range: range)
                    ?? forModel?.firstMatch(in: statement, range: range),
                  let amount = Range(match.range(at: 2), in: statement), let count = Int(statement[amount]),
                  let unit = Range(match.range(at: 3), in: statement) else { return nil }
            let subject = Range(match.range(at: 1), in: statement).map { key(statement[$0]) } ?? ""
            let start = Range(match.range(at: 4), in: statement).map { key(statement[$0]) } ?? ""
            return (subject, start, key(statement[unit]).hasPrefix("year") ? count * 12 : count)
        }
        struct Scope: Hashable { let document: UUID; let owner: String; let start: String }
        struct Term {
            let scope: Scope
            let months: Int
            let quote: String
            let result: DocumentSearchResult
        }
        var terms: [Term] = []
        for result in results {
            let body = result.chunk.body
            // PDF text may put a title/header on its own physical line.
            let strings = evidenceSegments(from: body) + body.components(separatedBy: .newlines)
                .flatMap { evidenceSegments(from: $0) }
            for statement in strings {
                guard let parsed = parse(statement) else { continue }
                let scope = Scope(document: result.chunk.documentID, owner: parsed.owner, start: parsed.start)
                terms.append(Term(scope: scope, months: parsed.months,
                                  quote: statement, result: result))
            }
        }
        let eligible = terms.filter { owner == nil || $0.scope.owner == owner }
        let buckets = Dictionary(grouping: eligible, by: \.scope)
        var visited = Set<Scope>()
        var conflicting: [Term] = []
        for term in eligible where visited.insert(term.scope).inserted {
            let group = buckets[term.scope] ?? []
            if Set(group.map(\.months)).count > 1 {
                var durations = Set<Int>()
                conflicting += group.sorted { $0.months < $1.months }.filter { durations.insert($0.months).inserted }
            }
        }
        if !conflicting.isEmpty {
            var seen = Set<UUID>()
            let sources = conflicting.map(\.result).filter { seen.insert($0.chunk.id).inserted }
            return GroundedAnswer(state: .insufficientEvidence,
                title: "Conflicting warranty periods",
                summary: "The retrieved passages give different periods for the same stated scope. I can't choose one without a governing source.\n\n"
                    + conflicting.map(\.quote).joined(separator: "\n"),
                highlights: [], snippets: snippets(from: sources), confidenceLabel: "Check both sources",
                sourceCount: sources.count, footerNote: "Retrieval rank and page order do not establish precedence.")
        }
        if let first = eligible.first, let refusal = warrantyCheckFailure(in: originals, marker: "warranty", conflicts: { statement in
            if let other = parse(statement) {
                guard owner == nil || other.owner == owner else { return false }
                return other.months != first.months || other.start != first.scope.start
            }
            let range = NSRange(statement.startIndex..., in: statement)
            for pattern in possibleExceptions {
                guard let match = pattern.firstMatch(in: statement, range: range) else { continue }
                let subject = Range(match.range(at: 1), in: statement).map { key(statement[$0]) } ?? ""
                if owner == nil || subject == owner { return true }
            }
            return false
        }) { return refusal }
        guard owner != nil else { return nil }
        if let term = eligible.first, Set(eligible.map(\.months)).count == 1 {
            return GroundedAnswer(state: .grounded, title: "Warranty period", summary: term.quote,
                highlights: [], snippets: [EvidenceSnippet(title: term.result.chunk.title, body: term.quote,
                    citation: term.result.citation, sourceChunkID: term.result.chunk.id)],
                confidenceLabel: "Quoted source", sourceCount: 1, footerNote: "This is the period stated for the requested model.")
        }
        guard !terms.isEmpty else { return nil }
        return GroundedAnswer(state: .insufficientEvidence, title: "Warranty scope not resolved",
            summary: "The retrieved passages do not establish one warranty period for the requested model.",
            highlights: [], snippets: [], confidenceLabel: "Check model and conditions", sourceCount: 0,
            footerNote: "Another model's terms do not apply to the model in the question.")
    }

    private static func insufficientAnswer(
        query: String,
        rewrite: QueryRewritePreview,
        documentCount: Int
    ) -> GroundedAnswer {
        let searchText = rewrite.normalizedQuery.isEmpty ? query : rewrite.normalizedQuery

        return GroundedAnswer(
            state: .insufficientEvidence,
            title: "문서 근거를 찾지 못했습니다",
            summary: "\(documentCount)개 문서에서 질문에 답할 근거를 찾지 못했습니다. 문서 이름이나 핵심 단어를 넣어 다시 질문해 보세요.",
            highlights: [
                EvidenceHighlight(category: .reference, label: "표준 질의", text: searchText),
                EvidenceHighlight(category: .actionRequired, label: "다음 시도", text: "문서 이름, 제품명, 핵심 명사를 함께 입력"),
                EvidenceHighlight(category: .condition, label: "개선 후보", text: "이 검색어는 이후 사용자 표현 사전 후보로 기록할 수 있습니다.")
            ],
            snippets: [
                EvidenceSnippet(
                    title: "검색 기준",
                    body: rewrite.explanation,
                    citation: "AgentDoc 질문 의도 분석"
                )
            ],
            confidenceLabel: rewrite.confidenceLabel,
            sourceCount: 0,
            footerNote: "AgentDoc은 근거가 부족할 때 추측 답변을 만들지 않습니다."
        )
    }

    private static func title(
        for rewrite: QueryRewritePreview,
        topResult: DocumentSearchResult?
    ) -> String {
        if let topResult {
            return "\(rewrite.intentLabel) · \(topResult.chunk.documentTitle)"
        }

        return "\(rewrite.intentLabel) 답변"
    }

    private static func highlights(
        from text: String,
        rewrite: QueryRewritePreview,
        request: EvidenceRequest
    ) -> [EvidenceHighlight] {
        var highlights: [EvidenceHighlight] = []

        if let metric = request.preferredMetric(in: text) {
            highlights.append(EvidenceHighlight(category: .metric, label: "수치", text: metric))
        }

        if let warning = sentence(
            containingAny: ["경고", "주의", "위험", "반드시", "유의"],
            in: text
        ) {
            highlights.append(EvidenceHighlight(category: .warning, label: "주의", text: warning))
        }

        if let forbidden = evidenceSegments(from: text).first(where: { EvidenceRequest.isForbidden($0) }) {
            highlights.append(EvidenceHighlight(category: .actionForbidden, label: "하지 말 것", text: forbidden))
        }

        if EvidenceRequest.isRequired(text) {
            highlights.append(EvidenceHighlight(category: .actionRequired, label: "해야 함", text: text))
        }

        if let condition = sentence(
            containingAny: ["경우", "때", "전", "후", "이상", "이하", "조건"],
            in: text
        ) {
            highlights.append(EvidenceHighlight(category: .condition, label: "조건", text: condition))
        }

        if highlights.isEmpty {
            let referenceText = rewrite.requiredTerms.isEmpty
                ? "검색 결과 문단을 참고해 답변을 구성했습니다."
                : "\(rewrite.requiredTerms.prefix(4).joined(separator: ", ")) 문맥을 기준으로 근거를 확인했습니다."
            highlights.append(EvidenceHighlight(category: .reference, label: "참고", text: referenceText))
        }

        return Array(highlights.prefix(5))
    }

    private static func snippets(from results: [DocumentSearchResult]) -> [EvidenceSnippet] {
        results.map { result in
            EvidenceSnippet(
                title: result.chunk.title,
                body: result.chunk.body,
                citation: result.citation,
                sourceChunkID: result.chunk.id
            )
        }
    }

    private static func bestSentence(
        in candidates: [String],
        matching terms: [String],
        request: EvidenceRequest
    ) -> String? {

        let normalizedTerms = terms
            .map(SearchTextNormalizer.normalize)
            .filter { $0.isEmpty == false }

        let bestCandidate = candidates.enumerated().max { lhs, rhs in
            let leftScore = sentenceScore(lhs.element, terms: normalizedTerms) + request.statementScore(lhs.element)
            let rightScore = sentenceScore(rhs.element, terms: normalizedTerms) + request.statementScore(rhs.element)
            if leftScore == rightScore {
                return lhs.offset > rhs.offset
            }
            return leftScore < rightScore
        }?.element

        return bestCandidate
    }

    private static func sentenceScore(_ sentence: String, terms: [String]) -> Int {
        let normalized = SearchTextNormalizer.normalize(sentence)
        var score = terms.reduce(into: 0) { partialResult, term in
            if normalized.contains(term) {
                partialResult += 4
            }
        }

        if !EvidenceRequest.metrics(in: sentence).isEmpty {
            score += 8
        }

        if sentence.count >= 18 && sentence.count <= 180 {
            score += 1
        }

        return score
    }

    private static func evidenceSegments(from text: String, minimumLength: Int = 13) -> [String] {
        let sentenceSeparated = text.replacingOccurrences(
            of: #"(?<=[.!?])\s+"#,
            with: "\u{001F}",
            options: .regularExpression
        )
        return sentenceSeparated.components(separatedBy: "\u{001F}")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { $0.count >= minimumLength }
    }

    private static func sentence(
        containingAny terms: [String],
        in text: String
    ) -> String? {
        let candidates = evidenceSegments(from: text)

        for candidate in candidates where candidate.isEmpty == false {
            if terms.contains(where: { candidate.localizedCaseInsensitiveContains($0) }) {
                return candidate
            }
        }

        return nil
    }

}
