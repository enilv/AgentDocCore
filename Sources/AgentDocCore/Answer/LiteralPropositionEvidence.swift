import Foundation

/// A literal proposition binder for a small set of ordinary questions;
/// this is intentionally not a similarity threshold or a general verifier.
struct LiteralPropositionEvidence {
    private let patterns: [String]
    private let numeric: Bool
    private let requestedUnit: String?
    private let metricPattern: String?
    private var differenceTerm: String? = nil
    private static let number = #"(?:[0-9]{1,3}(?:,[0-9]{3})+|[0-9]{1,12})(?:\.[0-9]{1,8})?"#

    init?(_ question: String) {
        var q = Self.flat(question)
        // A leading calendar year qualifies the same literal owner and field.
        // Keep the year in the proof and do not combine two time scopes.
        if let dated = Self.groups(#"^in ([1-9][0-9]{3}),? (what (?:was|is) the [a-z][a-z -]{1,48} (?:of|for) [a-z][a-z0-9 -]{1,60}?)\??$"#, q),
           !Self.has(#"\b(?:in|since|until|from|through|between|[0-9]{4})\b"#, dated[1]) {
            q = dated[1] + " in " + dated[0] + "?"
        }
        let en = #"[a-z0-9][a-z0-9 '\-]{1,64}?"#
        let ko = #"[가-힣A-Za-z0-9][가-힣A-Za-z0-9 ·\-]{1,60}?"#
        let value = #"(?:\s+is\s+|\s+was\s+|\s+equals\s+|\s*:\s*)((?:[^.!?;\r\n]|(?<=\d)\.(?=\d)){2,120})\s*[.!]?$"#
        // A glossary may explicitly define a difference without asserting
        // the subtraction order. Return the original statement as written.
        if let g = Self.groups(#"^(?:이 (?:통계|보고서|문서)에서 )?([가-힣][가-힣 ]{1,32}?)(?:은|는) 무엇을 빼서 계산하나요\s*[?？]?$"#, q) {
            let term = Self.phrase(g[0])
            let bullet = #"^(?:[-•·]\s*)?"#
            let definitionValue = #"\s*((?:[^.!?;\r\n]|(?<=\d)\.(?=\d)){2,120})\s*[.!]?$"#
            let alias = #"(?:\s*\([A-Za-z][A-Za-z -]{1,40}\))?"#
            // Broader exact-label recognition also indexes counterclaims so
            // unsupported or competing formulas make admission fail closed.
            patterns = [bullet + term + alias + #"\s*:"# + definitionValue,
                        bullet + term + #"(?:은|는)"# + definitionValue]
            differenceTerm = term
            numeric = false; requestedUnit = nil; metricPattern = nil
            return
        }
        if let g = Self.groups(#"^what (?:is|was) the ("# + en + #") (?:of|for) (?:the )?("# + en + #")\s*\??$"#, q),
           !Self.has(#"\b(?:not|rather|than|during|after|before|including|excluding|except|under)\b"#, q) {
            let field = Self.phrase(g[0]), owner = Self.phrase(g[1])
            patterns = [#"^(?:the\s+)?"# + field + #"\s+(?:of|for)\s+(?:the\s+)?"# + owner + value,
                        #"^(?:the\s+)?"# + owner + #"['’]s\s+"# + field + value]
            metricPattern = Self.metric(g[0])
            numeric = metricPattern != nil || Self.has(#"\b(?:amount|count|distance|height|duration|rate|capacity|total)\b"#, g[0])
            requestedUnit = nil
            return
        }
        if let g = Self.groups(#"^what does (?:the )?("# + en + #") mean\s*\??$"#, q) {
            patterns = [#"^(?:the\s+)?"# + Self.phrase(g[0]) + #"\s+(?:means|is\s+defined\s+as)\s+([^.!?;\r\n]{3,120})\s*[.!]?$"#]
            numeric = false; requestedUnit = nil; metricPattern = nil; return
        }
        guard let g = Self.groups(#"^("# + ko + #")의 ("# + ko + #")(?:은|는|이|가) (무엇|얼마|몇\s*(mm|cm|kg|km|명|개|건|원|세|분|초|회|%))(?:인가요|입니까|인가|이었나요)\s*[?？]?$"#, q),
              !Self.has(#"말고|아니라|제외|조건|대신|경우"#, q) else { return nil }
        patterns = ["^" + Self.phrase(g[0]) + "의 " + Self.phrase(g[1])
            + #"(?:은|는|이|가)\s+((?:[^.!?;\r\n]|(?<=\d)\.(?=\d)){2,100}?)(?:입니다|이었다|이다|이었습니다)\s*[.!]?$"#]
        numeric = g[2] != "무엇"; requestedUnit = g[3].isEmpty ? nil : g[3]; metricPattern = nil
    }

    /// Strict Ask may rank only five display candidates, but a contradictory
    /// exact declaration outside those results must block factual admission.
    /// This checks the complete bounded committed index snapshot supplied by
    /// the caller (not a whole-original-file digest or a PDF geometry proof).
    /// Explicit revision selection independently resolves its dated records
    /// before this ordinary literal route; raw Ask never calls this guard.
    func isBlockedBySnapshot(_ originals: [DocumentChunk]) -> Bool {
        guard !originals.isEmpty, originals.count <= 512 else { return true }
        var bytes = 0
        for row in originals {
            bytes += row.body.utf8.count
            guard bytes <= 2_000_000 else { return true }
        }
        guard !hasBoundaryConflict(originals) else { return true }
        var values = Set<String>(), documents = Set<UUID>(), seen = Set<UUID>()
        for row in originals {
            guard seen.insert(row.id).inserted else { return true }
            let split = row.body.replacingOccurrences(of: #"(?<=[.!?])\s+"#, with: "\n", options: .regularExpression)
            for raw in split.components(separatedBy: .newlines) {
                let line = Self.flat(raw)
                guard let parts = patterns.lazy.compactMap({ Self.groups($0, line) }).first,
                      let value = parts.first else { continue }
                // The same literal owner/field with an explicit but
                // inadmissible or oversized value is unresolved, not absent.
                guard line.utf8.count <= 220, !line.contains("?"), accepts(value) else { return true }
                values.insert(Self.flat(value).lowercased())
                documents.insert(row.documentID)
                if values.count > 1 || documents.count > 1 { return true }
            }
        }
        return false
    }

    // An adjacent exception or a declaration split across a page boundary
    // can invalidate a short answer. Joining fragments is veto-only: it must
    // never manufacture a citation, or connect two documents.
    private func hasBoundaryConflict(_ originals: [DocumentChunk]) -> Bool {
        let expressions = patterns.compactMap { try? NSRegularExpression(pattern: $0, options: .caseInsensitive) }
        func matches(_ text: String) -> Bool {
            let range = NSRange(text.startIndex..., in: text)
            return expressions.contains { $0.firstMatch(in: text, range: range) != nil }
        }
        for rows in Dictionary(grouping: originals, by: \.documentID).values {
            var previous = ""
            var wasDeclaration = false
            for row in rows.sorted(by: { $0.ordinal < $1.ordinal }) {
                let split = row.body.replacingOccurrences(of: #"(?<=[.!?])\s+"#, with: "\n", options: .regularExpression)
                for raw in split.components(separatedBy: .newlines) {
                    let line = Self.flat(raw)
                    guard !line.isEmpty else { continue }
                    if row.pageNumber > 0, Self.has(#"^(?:-\s*\d{1,4}\s*-|page \d{1,4})$"#, line) { continue }
                    if wasDeclaration && Self.has(#"^(?:(?:however|except|unless|but|only if|this does not apply)\b|다만|단[, ]|하지만|그러나|예외)"#, line) {
                        return true
                    }
                    let declaration = matches(line)
                    if !declaration, !previous.isEmpty, matches(previous + " " + line) { return true }
                    previous = !declaration && line.utf8.count <= 220 && !line.hasSuffix(".") ? line : ""
                    wasDeclaration = declaration
                }
            }
        }
        return false
    }

    func grounded(from ranked: [DocumentSearchResult], originals: [DocumentChunk]) -> GroundedAnswer? {
        let relevant = Set(ranked.prefix(5).map(\.chunk.id))
        let rows = Dictionary(grouping: originals.filter { relevant.contains($0.id) }, by: \.id)
        var seen = Set<UUID>()
        var matches: [(DocumentSearchResult, String, String)] = []
        for row in ranked.prefix(5) where seen.insert(row.chunk.id).inserted {
            let chunk = row.chunk
            guard let exact = rows[chunk.id], exact.count == 1, let original = exact.first,
                  original.documentID == chunk.documentID, original.ordinal == chunk.ordinal,
                  original.pageNumber == chunk.pageNumber, original.sourceLineRange == chunk.sourceLineRange,
                  original.citation == row.citation, original.body.utf8.elementsEqual(chunk.body.utf8),
                  chunk.pageNumber > 0 || chunk.sourceLineRange != nil, chunk.body.utf8.count <= 4_096 else { continue }
            let split = chunk.body.replacingOccurrences(of: #"(?<=[.!?])\s+"#, with: "\n", options: .regularExpression)
            for raw in split.components(separatedBy: .newlines) {
                let sentence = Self.flat(raw)
                guard sentence.utf8.count <= 220, !sentence.contains("?"),
                      let parts = patterns.lazy.compactMap({ Self.groups($0, sentence) }).first,
                      let value = parts.first, accepts(value) else { continue }
                matches.append((row, value.trimmingCharacters(in: .whitespaces), raw.trimmingCharacters(in: .whitespaces)))
            }
        }
        guard Set(matches.map { Self.flat($0.1).lowercased() }).count == 1,
              Set(matches.map { $0.0.chunk.documentID }).count == 1,
              let (row, _, quote) = matches.first else { return nil }
        return GroundedAnswer(state: .grounded, title: "원문에 명시된 답변", summary: quote,
            highlights: [], snippets: [EvidenceSnippet(title: row.chunk.title, body: row.chunk.body,
                citation: row.citation, sourceChunkID: row.chunk.id)], confidenceLabel: "원문 확인", sourceCount: 1,
            footerNote: "같은 원문 문장에서 대상과 요청 항목을 확인했습니다.")
    }

    private func accepts(_ value: String) -> Bool {
        if let term = differenceTerm {
            let operand = #"[가-힣][가-힣 ]{0,30}?"#
            let scopeNote = #"(?:\s*\([가-힣 ]{1,24}\s+"# + term + #"(?:은|는|이|가)\s*"# + Self.number + #"\))?"#
            let formula = "^" + operand + #"(?:과|와)\s+"# + operand + #"의 차이(?:임|이다|입니다)"# + scopeNote + "$"
            return !Self.has(#"아니|제외|예정|경우|또는|조건|추정|미정|없음"#, value) && Self.has(formula, value)
        }
        guard !Self.has(#"\b(?:not|never|unknown|unspecified|if|unless|or|may|might|expected|planned|depending|except)\b|아니|없음|미정|예정|경우|또는|조건에"#, value) else { return false }
        if let unit = requestedUnit {
            return Self.has("^" + Self.number + #"\s*"# + Self.phrase(unit) + "$", value)
        }
        if let metricPattern { return Self.has(metricPattern, value) }
        // An unspecified numeric field uses a bare scalar only. Do not guess
        // that a free-form time, money or measurement unit belongs to it.
        if numeric {
            return Self.has(#"^(?:approximately\s+)?"# + Self.number + "$", value)
        }
        return value.split(separator: " ").count <= 14
    }

    private static func metric(_ field: String) -> String? {
        let prefix = #"^(?:approximately\s+)?"# + number + #"\s*"#
        if has(#"\b(?:fee|charge|cost|price|budget)\b"#, field) {
            return #"^(?:[$£€₩]\s*)"# + number + "$|" + prefix + #"(?:dollars?|pounds?|euros?|won|usd|gbp|eur|krw|credits?)$"#
        }
        let units: String
        if has(#"\b(?:width|depth|thickness|height|length|distance)\b"#, field) {
            units = #"mm|cm|m|km|millimet(?:res?|ers?)|centimet(?:res?|ers?)|met(?:res?|ers?)|kilomet(?:res?|ers?)|inch(?:es)?|ft|feet"#
        } else if has(#"\b(?:mass|weight)\b"#, field) {
            units = #"mg|g|kg|grams?|kilograms?|tons?|tonnes?|lb|lbs|pounds?"#
        } else if has(#"\bload\b"#, field) {
            units = #"kg|kilograms?|tons?|tonnes?|lb|lbs|pounds?|n|kn|newtons?|kilonewtons?"#
        } else if has(#"\b(?:duration|age)\b"#, field) {
            units = #"seconds?|mins?|minutes?|hours?|days?|weeks?|months?|years?"#
        } else if has(#"\b(?:percentage|efficiency)\b"#, field) {
            units = #"%|percent"#
        } else if has(#"\btemperature\b"#, field) {
            units = #"°\s*[cf]|degrees?\s+(?:celsius|fahrenheit)|kelvins?|k"#
        } else { return nil }
        return prefix + "(?:" + units + ")$"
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

extension LiteralPropositionEvidence {
    /// A compact revision record is a dated header followed by one literal
    /// assertion. Never infer authority from the file name, import order or rank.
    static func revisionAnswer(_ query: String, ranked: [DocumentSearchResult],
                               originals: [DocumentChunk]) -> GroundedAnswer? {
        let question = flat(query)
        let prefix = groups(#"^(?:in the (latest|\d{4}-\d{2}-\d{2}) revision,?\s+|(최신|\d{4}-\d{2}-\d{2}) 개정판에서\s+)(.+)$"#, question)
        let refusal = GroundedAnswer(state: .insufficientEvidence, title: "개정판 확인 필요",
            summary: "대상과 개정일이 일치하는 근거 하나를 확인하지 못했습니다. 문서 이름이나 개정일을 지정해 주세요.",
            highlights: [], snippets: [], confidenceLabel: "근거 부족", sourceCount: 0,
            footerNote: "관련 문서는 검색 결과에서 확인하세요.")
        let explicit = prefix != nil
        guard let proof = LiteralPropositionEvidence(prefix?.last ?? question) else { return explicit ? refusal : nil }
        let marker = #"^(?:개정일|revised)\s*:"#
        guard explicit || ranked.contains(where: { has(marker, $0.chunk.body) }) else { return nil }
        // Include conflicts outside the visible results. A partial scan could
        // silently promote an older edition, so decline beyond the scan bound.
        guard originals.count <= 256 else { return refusal }
        var records: [(date: String, id: UUID)] = []
        var incomplete = false
        for chunk in originals {
            let lines = chunk.body.components(separatedBy: .newlines).map(flat).filter { !$0.isEmpty }
            guard lines.contains(where: { line in proof.patterns.contains { has($0, line) } }) else { continue }
            guard lines.count == 2, proof.patterns.contains(where: { has($0, lines[1]) }),
                  let date = groups(#"^(?:개정일|revised)\s*:\s*([0-9]{4}-[0-9]{2}-[0-9]{2})$"#, lines[0])?.first,
                  validDate(date) else {
                incomplete = true
                continue
            }
            records.append((date, chunk.id))
        }
        guard explicit || !records.isEmpty else { return nil }
        guard !incomplete, !proof.hasBoundaryConflict(originals) else { return refusal }
        if let prefix {
            let key = (prefix[0] + prefix[1]).lowercased()
            let date = ["latest", "최신"].contains(key) ? records.map(\.date).max() : key
            records.removeAll { $0.date != date }
        }
        guard records.count == 1, let record = records.first,
              let hit = ranked.prefix(5).first(where: { $0.chunk.id == record.id }),
              let answer = proof.grounded(from: [hit], originals: originals) else { return refusal }
        return answer
    }

    private static func validDate(_ date: String) -> Bool {
        let parts = date.split(separator: "-").compactMap { Int($0) }
        guard parts.count == 3, parts[0] > 0 else { return false }
        let calendar = Calendar(identifier: .gregorian)
        return DateComponents(year: parts[0], month: parts[1], day: parts[2]).isValidDate(in: calendar)
    }
}
