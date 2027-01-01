import Foundation

/// A bounded contiguous reading window. Search matches are navigation hints,
/// never an answer, a semantic assertion, a citation, or a verified selection.
public struct RelatedCandidatePreview: Sendable {
    public let excerpt: String
    public let matchedText: [String]

    init(body: String, searchTerms: [String]) {
        let limit = 220
        guard !body.isEmpty, body.utf8.prefix(65_537).count <= 65_536 else {
            let head = body.prefix(limit + 1)
            excerpt = head.count > limit ? String(head.prefix(limit)) + "…" : body
            matchedText = []
            return
        }
        struct Hit {
            let start: Int
            let end: Int
            let text: String
            let term: String
        }
        func asciiWord(_ c: Character?) -> Bool {
            c.map { $0.isASCII && ($0.isLetter || $0.isNumber) } ?? false
        }
        func asciiDigit(_ c: Character?) -> Bool {
            c.map { $0.isASCII && $0.isNumber } ?? false
        }
        func boundary(_ r: Range<String.Index>, term: String) -> Bool {
            let before = body[..<r.lowerBound], after = body[r.upperBound...]
            if asciiWord(term.first) && asciiWord(before.last) { return false }
            if asciiWord(term.last) && asciiWord(after.first) { return false }
            // A numeric search fragment is not a useful literal hint inside
            // another number or a signed/decimal quantity.
            if asciiDigit(term.first) {
                if let c = before.last, ["+", "-", "−"].contains(c) { return false }
                if let c = before.last, [".", ","].contains(c), asciiDigit(before.dropLast().last) { return false }
            }
            if asciiDigit(term.last), let c = after.first, [".", ","].contains(c), asciiDigit(after.dropFirst().first) {
                return false
            }
            return true
        }
        var terms = Set<String>()
        var hits: [Hit] = []
        for input in searchTerms.prefix(16) {
            let term = input.trimmingCharacters(in: .whitespacesAndNewlines)
            guard (2...40).contains(term.count), term.utf8.count <= 128,
                  !term.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
                  terms.insert(term.lowercased()).inserted else { continue }
            var start = body.startIndex
            var occurrences = 0
            while start < body.endIndex, occurrences < 16,
                  let m = body.range(of: term, options: [.caseInsensitive, .literal], range: start..<body.endIndex) {
                occurrences += 1
                start = m.upperBound
                guard boundary(m, term: term) else { continue }
                hits.append(Hit(start: body.distance(from: body.startIndex, to: m.lowerBound),
                    end: body.distance(from: body.startIndex, to: m.upperBound), text: String(body[m]), term: term.lowercased()))
            }
        }
        let count = body.count
        // Favor a contiguous window with more distinct confirmed matches;
        // ties prefer the earlier position, independent of query-term order.
        var windowStart = 0
        var distinct = 0
        for anchor in hits {
            let candidate = max(0, min(anchor.start - 70, count - limit))
            let end = min(count, candidate + limit)
            let coverage = Set(hits.filter { $0.start >= candidate && $0.end <= end }.map(\.term)).count
            if coverage > distinct || (coverage == distinct && candidate < windowStart) {
                windowStart = candidate
                distinct = coverage
            }
        }
        // A centered anchor is good for reading context, but can miss
        // a valid window when literal matches sit near opposite edges.
        // Any feasible set of complete hits has a window starting at its
        // earliest hit (clamped at the end of the body). Also consider the
        // right-edge starts to preserve preceding context when possible.
        // Keep the ordinary centered choice when it already has equal coverage.
        let maxStart = max(0, count - limit)
        let edgeStarts = Set(hits.flatMap { hit in
            [min(hit.start, maxStart), max(0, hit.end - limit)]
        }).sorted()
        for candidate in edgeStarts {
            let end = min(count, candidate + limit)
            let coverage = Set(hits.filter { $0.start >= candidate && $0.end <= end }.map(\.term)).count
            if coverage > distinct {
                windowStart = candidate
                distinct = coverage
            }
        }
        let windowEnd = min(count, windowStart + limit)
        let left = body.index(body.startIndex, offsetBy: windowStart)
        let right = body.index(body.startIndex, offsetBy: windowEnd)
        excerpt = (windowStart > 0 ? "…" : "") + String(body[left..<right]) + (windowEnd < count ? "…" : "")
        var shown = Set<String>()
        var visible: [String] = []
        for hit in hits.sorted(by: { $0.start == $1.start ? $0.end > $1.end : $0.start < $1.start })
            where hit.start >= windowStart && hit.end <= windowEnd {
            if shown.insert(hit.text.lowercased()).inserted { visible.append(hit.text) }
            if visible.count == 4 { break }
        }
        matchedText = visible
    }
}
