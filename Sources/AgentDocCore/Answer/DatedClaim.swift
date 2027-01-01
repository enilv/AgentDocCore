import Foundation

/// Internal aggregate diagnostics. No question, document ID or excerpt.
enum ClaimDecision: String, Sendable {
    case unsupported, bound, missingPeriodOrSubject, multipleValues, conditional, unitOrRelation, scanLimit
}

/// A literal dated scalar, independent of publisher, filename and import order.
/// Retrieval may cross sentence boundaries. A factual answer never does.
struct DatedClaim {
    private let date: String
    private let topic: [String]
    private let unit: String?
    private let predicate: NSRegularExpression
    private let relation: NSRegularExpression
    private static let scalar = #"(?:[0-9]{1,3}(?:,[0-9]{3})+|[0-9]{1,12})(?:\.[0-9]{1,8})?"#
    private static let datePattern = #"[12]\d{3}(?:-\d{2}-\d{2})?"#
    private static let qualifier = #"(?i)\b(?:unless|except|excluding|only if|however|subject to|provided that|not applicable|does not apply|but|if|provisional|estimated|preliminary|projected)\b|다만|단[, ]|예외|제외|잠정|추정|조건부|경우|그러나"#

    init?(_ question: String) {
        guard question.utf8.count <= 300 else { return nil }
        var q = Self.flat(question).lowercased()
        if q.last == "?" || q.last == "？" { q.removeLast() }
        guard !Self.has(Self.qualifier, q) else { return nil }
        let number = Self.scalar
        let pattern: String
        let marker: String
        let words: String
        let requested: String?
        let when: String
        if let ko = AnnotatedPageEvidence.groups(#"^([12]\d{3})년 ([가-힣 ]{2,40}의 [가-힣 ]{2,30})(?:은|는|이|가) 몇 ?([가-힣]{1,4}?)(?:이었어|였어|이었나요|였나요|인가요|이야|야|입니까)$"#, q) {
            when = ko[1] + "년"
            words = ko[2]
            requested = ko[3]
            let label = Self.literal(ko[2])
            marker = label + #"(?:은|는|이|가)\s*"#
            pattern = "^" + when + " " + marker + number + " *" + ko[3] + #"(?:이었다|였다|입니다|이었습니다|였습니다|이다|다)[.]?$"#
        } else {
            let period = Self.datePattern
            let front = AnnotatedPageEvidence.groups(#"^(in|on) ("# + period + #"),? (.+)$"#, q)
            let end = AnnotatedPageEvidence.groups(#"^(.+) (in|on) ("# + period + #")$"#, q)
            guard (front == nil) != (end == nil) else { return nil }
            let prep = front?[1] ?? end?[2] ?? ""
            when = front?[2] ?? end?[3] ?? ""
            let core = front?[3] ?? end?[1] ?? ""
            guard (prep == "on") == (when.count == 10), Self.valid(when),
                  !Self.has(#"\d|\b(?:and|or|since|until|during|before|after|from|between|without|including|not|latest|revised)\b"#, core) else { return nil }
            let time = prep + " " + when
            if let action = AnnotatedPageEvidence.groups(#"^how many ([a-z-]{2,25}) did (?:the )?([a-z][a-z -]{1,64}) ([a-z]{2,20})$"#, core) {
                words = action[2]
                requested = action[1]
                let verb = action[3]
                let past = verb.hasSuffix("e") ? verb + "d" : verb + "ed"
                let doubled = verb + String(verb.suffix(1)) + "ed"
                let stem = verb.hasSuffix("y") ? String(verb.dropLast()) + "ied" : past
                marker = "(?:the )?" + Self.literal(words) + " (?:" + [past, doubled, stem].joined(separator: "|") + ") "
                let claim = marker + number + " " + Self.literal(action[1])
                pattern = "^(?:" + time + ",? " + claim + "|" + claim + " " + time + ")[.]?$"
            } else {
                let count = AnnotatedPageEvidence.groups(#"^how many ([a-z][a-z -]{1,60} [a-z]{2,20}) were there$"#, core)
                let field = AnnotatedPageEvidence.groups(#"^what (?:was|is|were|are) (?:the )?([a-z][a-z -]{2,88})$"#, core)
                guard let subject = count?[1] ?? field?[1] else { return nil }
                words = count == nil ? subject : "number of " + subject
                requested = count.flatMap { $0[1].split(separator: " ").last.map(String.init) }
                let label = "(?:the )?" + Self.literal(words)
                let verb = " (?:was|were|is|are|stood at|measured|totaled|totalled) "
                marker = label + "(?: " + time + ")?" + verb
                let value = requested.map { number + " " + Self.literal($0) } ?? number + #"(?:%| (?:thousand |million |billion )?[a-z]{1,20}(?: per [a-z]{1,18})?)"#
                pattern = "^(?:" + time + ",? " + label + verb + value + "|" + label + " " + time + verb + value + "|" + label + verb + value + " " + time + ")[.]?$"
            }
        }
        let anchors = words.split(separator: " ").map(String.init).filter { !["a","of","for","the","in","at","by"].contains($0) }
        guard anchors.count >= 2,
              let proof = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive),
              let binding = try? NSRegularExpression(pattern: marker, options: .caseInsensitive) else { return nil }
        topic = anchors
        unit = requested
        date = when
        predicate = proof
        relation = binding
    }

    private static func flat(_ s: String) -> String { s.split(whereSeparator: \.isWhitespace).joined(separator: " ") }
    private static func literal(_ s: String) -> String { NSRegularExpression.escapedPattern(for: s) }
    private static func has(_ pattern: String, _ s: String) -> Bool {
        s.range(of: pattern, options: .regularExpression) != nil
    }
    private static func valid(_ date: String) -> Bool {
        let p = date.split(separator: "-").compactMap { Int($0) }
        return p.count == 1 || (p.count == 3 && DateComponents(year: p[0], month: p[1], day: p[2])
            .isValidDate(in: Calendar(identifier: .gregorian)))
    }

    struct Candidate {
        let chunk: DocumentChunk
        let score: Int
    }

    /// Re-rank from the original scoped snapshot, not only the display top 5.
    func retrieve(_ chunks: [DocumentChunk]) -> [Candidate]? {
        guard chunks.count <= 2048 else { return nil }
        var hits = [Candidate](), bytes = 0
        for chunk in chunks {
            bytes += chunk.body.utf8.count
            guard bytes <= 3_000_000 else { return nil }
            guard chunk.body.contains(date) else { continue }
            let text = Self.flat(chunk.body).lowercased()
            guard topic.allSatisfy({ text.contains($0) }) else { continue }
            let linked = relation.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil
            let score = (linked ? 2 : 0) + (unit.map { text.contains($0) } == true ? 1 : 0)
            hits.append(Candidate(chunk: chunk, score: score))
            guard hits.count <= 48 else { return nil }
        }
        return hits.sorted {
            if $0.score != $1.score { return $0.score > $1.score }
            return ($0.chunk.documentID.uuidString, $0.chunk.ordinal) < ($1.chunk.documentID.uuidString, $1.chunk.ordinal)
        }
    }

    func verify(_ candidates: [Candidate], originals: [DocumentChunk]) -> (ClaimDecision, GroundedAnswer?) {
        guard !candidates.isEmpty else { return (.missingPeriodOrSubject, nil) }
        var proof: (DocumentChunk, String)?
        for candidate in candidates {
            let row = candidate.chunk
            let lines = row.body.components(separatedBy: .newlines).map(Self.flat).filter { !$0.isEmpty }
            guard row.body.utf8.count <= 8192 else { return (.scanLimit, nil) }
            for i in lines.indices {
                let line = lines[i]
                let range = NSRange(line.startIndex..., in: line)
                guard line.contains(date), relation.firstMatch(in: line, range: range) != nil else { continue }
                let next = lines.dropFirst(i+1).first ?? originals.first {
                    $0.documentID == row.documentID && $0.ordinal == row.ordinal + 1
                }?.body.components(separatedBy: .newlines).first ?? ""
                if Self.has(Self.qualifier, line + " " + next) || Self.has(#"[*†‡]"#, line) {
                    return (.conditional, nil)
                }
                guard predicate.firstMatch(in: line, range: range) != nil else { return (.unitOrRelation, nil) }
                guard proof == nil else { return (.multipleValues, nil) }
                proof = (row, line)
            }
        }
        guard let (row, line) = proof, row.pageNumber > 0 || row.sourceLineRange != nil else {
            return (.unitOrRelation, nil)
        }
        let citation = EvidenceSnippet(title: row.title, body: row.body, citation: row.citation, sourceChunkID: row.id)
        return (.bound, GroundedAnswer(state: .grounded, title: "원문 확인", summary: line, highlights: [],
            snippets: [citation], confidenceLabel: "원문 확인", sourceCount: 1,
            footerNote: "같은 원문에서 시점과 수치를 확인했습니다."))
    }
}
