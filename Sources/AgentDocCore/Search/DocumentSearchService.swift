import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// Lexical proximity only. Carry a header across a chunk boundary only
/// through uninterrupted numeric rows on the same physical page.
struct TableSearchContext {
    let title: String
    let row: String
    let unit: String
    let measure: String?
    let span: String?
    let year: String

    init?(_ query: String) {
        guard query.utf8.count <= 320, query.localizedCaseInsensitiveContains("table ") else { return nil }
        let q = query.lowercased().split(whereSeparator: \.isWhitespace).joined(separator: " ")
        let groups = AnnotatedPageEvidence.groups
        guard let m = groups(#"^(?:(?:in|according to) table ([1-9]\d?), )?(.+?)(?: according to table ([1-9]\d?))?\??$"#, q),
              m[1].isEmpty != m[3].isEmpty else { return nil }
        title = "table " + m[1] + m[3] + ":"
        if let a = groups(#"^how many (thousand|million|billion) ([a-z -]{2,45}) were there (?:in|on) ([a-z -]{2,70}) in ([12]\d{3}(?:/\d{2})?)$"#, m[2]) {
            unit = a[1]
            measure = a[2]
            row = a[3]
            year = a[4]
            span = nil
        } else if let a = groups(#"^how much was ([a-z -]{2,70}) from ([a-z]+ to [a-z]+) ([12]\d{3}) in ((?:thousand|million|billion) [a-z]+)$"#, m[2]) {
            row = a[1]
            span = a[2]
            year = a[3]
            unit = a[4]
            measure = nil
        } else { return nil }
    }

    func matches(_ body: String) -> Bool {
        guard body.utf8.count <= 16384 else { return false }
        let lines = body.lowercased().split(whereSeparator: \.isNewline).map {
            $0.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        }
        guard let h = lines.firstIndex(where: { $0.hasPrefix(title) }) else { return false }
        var header = ""
        for line in lines[h...].prefix(32) {
            if line.hasPrefix(row + " ") {
                let values = line.dropFirst(row.count + 1)
                guard values.first?.isNumber == true || values.hasPrefix("of which: "),
                      values.split(separator: " ").filter({ $0.first?.isNumber == true }).count >= 2
                else { return false }
                if let measure {
                    // The prior year may also occur in a comparative caption.
                    return header.contains(" " + measure + " ")
                        && header.range(of: #"(?:^| )"# + year + #" (?:figures? |values? |totals? )?\((?:"# + unit.prefix(1) + "=)?" + unit + #"s?\)"#,
                                        options: .regularExpression) != nil
                }
                guard let span else { return false }
                return header.contains(" " + span + " ") && header.contains("(" + unit + ")")
                    && header.contains(" " + year + " ")
            }
            if line.hasPrefix("table ") && !line.hasPrefix(title) { return false }
            header += (header.isEmpty ? " " : "") + line + " "
        }
        return false
    }

    func continuations(_ chunks: [DocumentChunk]) -> [UUID: String] {
        guard measure != nil, chunks.count <= 2048 else { return [:] }
        var result = [UUID: String]()
        for doc in Dictionary(grouping: chunks, by: \.documentID).values {
            let ordered = doc.sorted { $0.ordinal < $1.ordinal }
            for (a, b) in zip(ordered, ordered.dropFirst()) {
                guard a.pageNumber > 0, a.pageNumber == b.pageNumber,
                      a.ordinal < Int.max, a.ordinal + 1 == b.ordinal,
                      a.body.utf8.count + b.body.utf8.count <= 16384,
                      a.body.contains(":"), b.body.lowercased().contains(row) else { continue }
                let lines = a.body.lowercased().split(whereSeparator: \.isNewline)
                guard let start = lines.lastIndex(where: { $0.hasPrefix("table ") }),
                      lines[start].hasPrefix(title), lines.last?.hasSuffix("%") == true else { continue }
                let rows = b.body.lowercased().split(whereSeparator: \.isNewline).prefix { $0.hasSuffix("%") }
                guard let target = rows.first(where: { $0.hasPrefix(row + " ") }),
                      !lines.contains(where: { $0.hasPrefix(row + " ") }),
                      matches(a.body + "\n" + target) else { continue }
                let heading = lines[start...].prefix { !$0.hasSuffix("%") }.joined(separator: " ")
                result[b.id] = SearchTextNormalizer.normalize(heading)
            }
        }
        return result
    }
}

/// Preserve explicit locators as phrases alongside the ordinary tokenized
/// query. Use the same corpus IDF as other terms, once per locator. Only a
/// direct hit can enter the ranking; a heading is not evidence for an answer.
private struct TableLocators {
    let weights: [UUID: Double]

    init?(table: String, year: String, chunks: [DocumentChunk], headers: [UUID: String]) {
        guard chunks.count <= 2048, year.contains("/") || year.contains("-") else { return nil }
        var scores = [UUID: Double]()
        // A comparison in prose is not the reporting axis. Count the date
        // as a locator only on a numeric row or a labeled scale line.
        let axis = NSRegularExpression.escapedPattern(for: year)
            + #"[ \t]+(?:[+-]?\d[\d,.]*[ \t]+[+-]?\d|(?:figures?|values?|totals?)[ \t]+\()"#
        for pattern in [NSRegularExpression.escapedPattern(for: table), axis] {
            guard let regex = try? NSRegularExpression(pattern: #"(?m)^[ \t]*"# + pattern,
                                                        options: .caseInsensitive) else { return nil }
            var hits = Set<UUID>()
            for chunk in chunks where chunk.body.utf8.count <= 16384 {
                let text = chunk.body
                if headers[chunk.id] != nil ||
                    regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil {
                    hits.insert(chunk.id)
                }
            }
            let rarity = log(1 + (Double(chunks.count - hits.count) + 0.5) / (Double(hits.count) + 0.5))
            for id in hits { scores[id, default: 0] += 3 * rarity }
        }
        weights = scores
    }
}


public struct DocumentSearchResult: Identifiable, Sendable {
    public let id = UUID()
    public let chunk: DocumentChunk
    public let score: Int
    public let matchedTerms: [String]
    public let sourceLabel: String

    init(
        chunk: DocumentChunk,
        score: Int,
        matchedTerms: [String],
        sourceLabel: String = "In-memory"
    ) {
        self.chunk = chunk
        self.score = score
        self.matchedTerms = matchedTerms
        self.sourceLabel = sourceLabel
    }

    public var citation: String {
        chunk.citation
    }

    public var excerpt: String {
        chunk.shortBody
    }
}

enum DocumentSearchService {
    private struct CorpusKey: Equatable {
        let id: UUID
        let documentID: UUID
        let documentTitle: String
        let title: String
        let body: String
        let normalizedText: String
        let instance: UUID

        static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.id == rhs.id && lhs.documentID == rhs.documentID && lhs.instance == rhs.instance
                && exactBytesEqual(lhs.documentTitle, rhs.documentTitle)
                && exactBytesEqual(lhs.title, rhs.title)
                && exactBytesEqual(lhs.body, rhs.body)
                && exactBytesEqual(lhs.normalizedText, rhs.normalizedText)
        }
    }

    private final class CorpusRow {
        let title: String
        let body: String
        let titleBytes: Data
        let bodyBytes: Data
        let text: String
        let bytes: Data
        let context: String
        let nativeContext: NSString
        let nativeTitle: NSString
        let nativeBody: NSString
        let instance: UUID
        let key: CorpusKey
        private let sourceBody: String
        private var cachedDurationBonus: Double?
        private var specificationSupport: [Int: Bool] = [:]

        init(_ key: CorpusKey, useStoredText: Bool = true) {
            title = SearchTextNormalizer.normalize(key.documentTitle + " " + key.title)
            body = key.normalizedText.isEmpty || !useStoredText ? SearchTextNormalizer.normalize(key.body) : key.normalizedText
            titleBytes = Data(title.utf8)
            bodyBytes = Data(body.utf8)
            text = title + " " + body
            bytes = Data(text.utf8)
            context = [key.documentTitle, key.title, key.body, key.normalizedText].joined(separator: " ").lowercased()
            nativeContext = context as NSString
            nativeTitle = title as NSString
            nativeBody = body as NSString
            instance = key.instance
            self.key = key
            sourceBody = key.body
        }

        func durationBonus() -> Double {
            if let cachedDurationBonus { return cachedDurationBonus }
            let result: Double
            if sourceBody.range(of: #"충전\s*(?:소요\s*)?시간"#, options: .regularExpression) != nil,
               sourceBody.range(of: #"\d[\d.,]*\s*(?:시간|분|hours?|minutes?)"#, options: .regularExpression) != nil {
                result = sourceBody.range(of: #"(?m)^\s*충전\s*(?:소요\s*)?시간(?:\s*\([^\n]{0,32}\))?\s*[:：]?\s*$"#, options: .regularExpression) != nil ? 20 : 12
            } else {
                result = 0
            }
            cachedDurationBonus = result
            return result
        }

        func supports(_ specification: RequestedSpecification) -> Bool {
            if let cached = specificationSupport[specification.cacheKey] { return cached }
            let supported = specification.isSupported(in: sourceBody)
            // At most one entry for each of the seven fixed specification fields.
            specificationSupport[specification.cacheKey] = supported
            return supported
        }
    }

    private final class TermStatistics {
        let rarity: Double
        // -1 means the combined text matched, but field matching/TF is pending.
        var matchCounts: [UUID: Int]

        init(rarity: Double, matchingIDs: [UUID]) {
            self.rarity = rarity
            // Duplicate chunk IDs in a host library keep the first
            // occurrence, matching the SQLite FTS path; they must not trap.
            matchCounts = Dictionary(matchingIDs.map { ($0, -1) },
                                     uniquingKeysWith: { first, _ in first })
        }
    }

    private struct ContextKey: Hashable {
        let bytes: Data
        let mode: Int
    }

    private final class ContextMemo {
        var matches: [UUID: Bool] = [:]
    }

    private struct ContextTest {
        let term: String
        let mode: Int
        let memo: ContextMemo?

        func matches(_ row: CorpusRow, id: UUID, corpus: CorpusStatistics, cacheable: Bool) -> Bool {
            if cacheable, let value = memo?.matches[id] { return value }
            let value: Bool
            switch mode {
            case 1: value = modelMatches(term, in: row.context)
            case 2: value = row.nativeContext.contains(term)
            default: value = termMatches(term, in: row.nativeContext)
            }
            if cacheable, let memo, corpus.contextMembershipCount < 65_536 {
                memo.matches[id] = value
                corpus.contextMembershipCount += 1
            }
            return value
        }
    }

    private final class CorpusStatistics {
        let keys: [CorpusKey]
        let texts: [(UUID, String, Data)]
        let rows: [UUID: CorpusRow]
        let averageLength: Double
        var terms: [String: TermStatistics] = [:]
        var cachedMembershipCount = 0
        var contexts: [ContextKey: ContextMemo] = [:]
        var contextMembershipCount = 0

        func contextTest(_ term: String, mode: Int = 0) -> ContextTest {
            let key = ContextKey(bytes: Data(term.utf8), mode: mode)
            var memo = contexts[key]
            if memo == nil, contexts.count < 256, contextMembershipCount < 65_536 {
                memo = ContextMemo()
                contexts[key] = memo
            }
            return ContextTest(term: term, mode: mode, memo: memo)
        }

        init(keys: [CorpusKey]) {
            self.keys = keys
            let rows = Dictionary(keys.map { ($0.id, CorpusRow($0)) },
                                  uniquingKeysWith: { first, _ in first })
            self.rows = rows
            texts = keys.map { ($0.id, rows[$0.id]!.text, rows[$0.id]!.bytes) }
            averageLength = max(1, Double(texts.reduce(0) { $0 + $1.2.count }) / Double(max(1, texts.count)))
        }
    }

    // One transient corpus only. Exact key equality includes content, metadata
    // and membership, so edits with the same UUID cannot reuse stale statistics.
    @MainActor private static var cachedCorpus: CorpusStatistics?

    @MainActor static func clearCachedCorpus() { cachedCorpus = nil }

    @MainActor static var cacheEntryCounts: (chunks: Int, terms: Int, memberships: Int, contexts: Int, contextMemberships: Int) {
        (cachedCorpus?.keys.count ?? 0, cachedCorpus?.terms.count ?? 0, cachedCorpus?.cachedMembershipCount ?? 0,
         cachedCorpus?.contexts.count ?? 0, cachedCorpus?.contextMembershipCount ?? 0)
    }

    private static func exactBytesEqual(_ lhs: String, _ rhs: String) -> Bool {
        // Avoid repeated Data allocations without adopting Swift's canonical
        // Unicode equality. Borrowed pointers never escape these closures.
        if let result = lhs.utf8.withContiguousStorageIfAvailable({ left in
            rhs.utf8.withContiguousStorageIfAvailable { right in
                left.count == right.count && (left.isEmpty || memcmp(left.baseAddress!, right.baseAddress!, left.count) == 0)
            }
        }), let result { return result }
        return Data(lhs.utf8) == Data(rhs.utf8)
    }

    @MainActor private static func statistics(for chunks: [DocumentChunk]) -> CorpusStatistics {
        // First occurrence wins for duplicate chunk IDs, as on the FTS
        // path, so corpus statistics never double-count a repeated chunk.
        var seenIDs = Set<UUID>()
        let keys = chunks.compactMap { chunk -> CorpusKey? in
            guard seenIDs.insert(chunk.id).inserted else { return nil }
            return CorpusKey(id: chunk.id, documentID: chunk.documentID, documentTitle: chunk.documentTitle,
                title: chunk.title, body: chunk.body, normalizedText: chunk.normalizedText, instance: chunk.id)
        }
        if let cachedCorpus, cachedCorpus.keys == keys { return cachedCorpus }
        let result = CorpusStatistics(keys: keys)
        cachedCorpus = result
        return result
    }

    @MainActor static func search(
        query: String,
        in chunks: [DocumentChunk],
        limit: Int = 5
    ) -> [DocumentSearchResult] {
        let rewrite = rewritePreview(for: query)
        return search(rewrite: rewrite, in: chunks, limit: limit)
    }

    @MainActor static func search(
        rewrite: QueryRewritePreview,
        in chunks: [DocumentChunk],
        limit: Int = 5,
        statisticsFrom corpus: [DocumentChunk]? = nil,
        trace: SearchPhaseTrace? = nil
    ) -> [DocumentSearchResult] {
        let terms = rewrite.expandedTerms.isEmpty ? rewrite.primaryTerms : rewrite.expandedTerms

        guard !chunks.isEmpty else { clearCachedCorpus(); return [] }
        guard !terms.isEmpty, limit > 0 else {
            return []
        }

        let population = corpus ?? chunks
        let termsStart = trace?.start()
        let preparedTerms = terms.compactMap { term -> (term: String, key: String, weight: Double, model: Bool)? in
            let key = SearchTextNormalizer.normalize(term)
            guard key.count >= 2 else { return nil }
            let weight = rewrite.attributeTerms.contains(key) ? 4.0 : (rewrite.primaryTerms.contains(key) || rewrite.surfaceTerms.contains(key)) ? 3.0 : 0.35
            return (term, key, weight, isModelTerm(key))
        }
        let keys = preparedTerms.map(\.key)
        let phrase = SearchTextNormalizer.normalize(rewrite.normalizedQuery)
        let avoidTerms = rewrite.avoidTerms.map(SearchTextNormalizer.normalize)
        let models = rewrite.modelTerms.isEmpty ? rewrite.primaryTerms.filter(isModelTerm) : rewrite.modelTerms
        let requiredTerms = rewrite.requiredTerms.map(SearchTextNormalizer.normalize).filter { $0.count >= 2 }
        let requestsDuration = rewrite.attributeTerms.contains("시간") && rewrite.primaryTerms.contains("충전")
        let needles = Dictionary(keys.map { ($0, Data($0.utf8)) }, uniquingKeysWith: { first, _ in first })
        trace?.record(.terms, since: termsStart)
        let corpusStart = trace?.start()
        let corpus = statistics(for: population)
        trace?.record(.corpus, since: corpusStart)
        let rarityStart = trace?.start()
        if corpus.terms.count > 256 {
            corpus.terms.removeAll(keepingCapacity: true)
            corpus.cachedMembershipCount = 0
        }
        var termStatistics: [String: TermStatistics] = [:]
        for term in keys {
            let needle = needles[term]!
            if let cached = corpus.terms[term] { termStatistics[term] = cached; continue }
            let matchingIDs = corpus.texts.filter { isModelTerm(term) ? termMatches(term, in: $0.1) : byteMatchCount(needle, in: $0.2, limit: 1) > 0 }.map { $0.0 }
            let frequency = matchingIDs.count
            let value = log(1 + (Double(corpus.texts.count - frequency) + 0.5) / (Double(frequency) + 0.5))
            let statistics = TermStatistics(rarity: value, matchingIDs: matchingIDs)
            termStatistics[term] = statistics
            if corpus.cachedMembershipCount + frequency <= 65_536 {
                corpus.terms[term] = statistics
                corpus.cachedMembershipCount += frequency
            }
        }
        trace?.record(.rarity, since: rarityStart)
        let rankingStart = trace?.start()
        defer { trace?.record(.ranking, since: rankingStart) }
        let modelTests = models.map { corpus.contextTest($0, mode: 1) }
        let requiredTests = requiredTerms.map { corpus.contextTest($0) }
        let avoidTests = avoidTerms.map { corpus.contextTest($0) }
        let phraseTest = phrase.count > 3 ? corpus.contextTest(phrase, mode: 2) : nil
        let scoringTerms = preparedTerms.map { (term: $0, needle: needles[$0.key]!, statistics: termStatistics[$0.key]!) }
        let asksForExtension = rewrite.primaryTerms.contains("연장")
        let specification = RequestedSpecification(query: rewrite.requestQuery)
        let tableContext = TableSearchContext(rewrite.requestQuery)
        let fiscal = FiscalTableAmount(rewrite.requestQuery.lowercased())
        let splitHeaders = fiscal?.splitHeaders(population) ?? tableContext?.continuations(population) ?? [:]
        let locators = (tableContext?.title ?? fiscal?.title).flatMap {
            TableLocators(table: $0, year: tableContext?.year ?? fiscal?.year ?? "",
                          chunks: population, headers: splitHeaders)
        }
        let prefersData = NumericSearchDirectoryPolicy.prefersData(in: rewrite.requestQuery)
        // Score each chunk ID once (first occurrence), matching the FTS
        // path; a repeated ID must not return the same citation twice.
        var scoredIDs = Set<UUID>()
        let uniqueChunks = chunks.filter { scoredIDs.insert($0.id).inserted }
        let scoredResults = uniqueChunks.compactMap { chunk -> (result: DocumentSearchResult, directory: Bool)? in
            let id = chunk.id
            let cachedRow = corpus.rows[id]
            let row = cachedRow ?? CorpusRow(CorpusKey(id: id, documentID: chunk.documentID,
                documentTitle: chunk.documentTitle, title: chunk.title, body: chunk.body, normalizedText: chunk.normalizedText,
                instance: chunk.id), useStoredText: false)
            let cacheable = cachedRow != nil
            let contextCacheable = cachedRow.map { $0.key == CorpusKey(id: id, documentID: chunk.documentID, documentTitle: chunk.documentTitle, title: chunk.title, body: chunk.body, normalizedText: chunk.normalizedText, instance: chunk.id) } ?? false
            let contextRow = contextCacheable || cachedRow == nil ? row : CorpusRow(CorpusKey(id: id, documentID: chunk.documentID,
                documentTitle: chunk.documentTitle, title: chunk.title, body: chunk.body, normalizedText: chunk.normalizedText,
                instance: chunk.id))
            guard modelTests.allSatisfy({ $0.matches(contextRow, id: id, corpus: corpus, cacheable: contextCacheable) }),
                  rewrite.requiredTerms.isEmpty || requiredTests.contains(where: { $0.matches(contextRow, id: id, corpus: corpus, cacheable: contextCacheable) }) else { return nil }
            var score = 0.0
            var headingScore = 0.0
            var matchedTerms = Set<String>()
            let length = Double(row.bytes.count) / corpus.averageLength

            for prepared in scoringTerms {
                let (term, needle, statistics) = prepared
                var occurrences = cacheable ? statistics.matchCounts[id] ?? 0 : -1
                if occurrences == -1 {
                    let matches = term.model ? (termMatches(term.key, in: row.nativeTitle) || termMatches(term.key, in: row.nativeBody))
                        : (byteMatchCount(needle, in: row.titleBytes, limit: 1) > 0 || byteMatchCount(needle, in: row.bodyBytes, limit: 1) > 0)
                    occurrences = matches ? max(1, byteMatchCount(needle, in: row.bytes)) : 0
                    if cacheable { statistics.matchCounts[id] = occurrences }
                }
                if occurrences == 0, let header = splitHeaders[id], !term.model, header.contains(term.key) {
                    // One contextual occurrence at most. Never report a
                    // header-only hit as a literal match in the numeric row.
                    headingScore += statistics.rarity * term.weight
                }
                if occurrences > 0 {
                    matchedTerms.insert(term.term)
                    let tf = Double(occurrences)
                    score += statistics.rarity * term.weight * tf * 2.2 / (tf + 1.2 * (0.25 + 0.75 * length))
                }
            }

            let sortedMatches = Array(matchedTerms).sorted()
            guard sortedMatches.isEmpty == false else {
                return nil
            }

            if phraseTest?.matches(contextRow, id: id, corpus: corpus, cacheable: contextCacheable) == true { score += 0.5 }
            for test in avoidTests where test.matches(contextRow, id: id, corpus: corpus, cacheable: contextCacheable) { score -= 8 }
            guard score > 0 else { return nil }
            score += headingScore
            let tableMatch = (locators != nil && splitHeaders[id] != nil) || tableContext?.matches(chunk.body) == true
            if tableMatch {
                score += locators?.weights[id] ?? 0
            } else if let fiscal, fiscal.cost, let weight = locators?.weights[id],
                      chunk.body.lowercased().split(whereSeparator: \.isNewline).contains(where: {
                          $0.hasPrefix(fiscal.title) && $0.hasSuffix("figures are in " + fiscal.unit)
                      }) {
                score += weight
            }

            // A duration question should prefer a value-bearing time section
            // over repeated topic words in an operating procedure. This is a
            // ranking hint only; answer admission still checks the source.
            if requestsDuration, contextRow.durationBonus() > 0 {
                score += 12
                if contextRow.durationBonus() == 20 { score += 8 }
            }

            // The base term and its extension often share all other nouns.
            if asksForExtension && matchedTerms.contains("연장") {
                score += min(score * 0.5, 12)
            }
            if let specification, contextRow.supports(specification) {
                // A bounded hint must not override substantially stronger topic relevance.
                score += min(score * 0.5, 12)
            }

            if tableMatch {
                score += min(score * 0.5, 12)
            }
            return (DocumentSearchResult(
                chunk: chunk, score: max(1, Int(score * 1000)), matchedTerms: sortedMatches
            ), prefersData && NumericSearchDirectoryPolicy.isDirectory(chunk.body))
        }

        return Array(
            scoredResults
                .sorted { left, right in
                    if left.directory != right.directory { return !left.directory }
                    let lhs = left.result, rhs = right.result
                    if lhs.score == rhs.score {
                        if lhs.chunk.documentTitle == rhs.chunk.documentTitle {
                            if lhs.chunk.ordinal != rhs.chunk.ordinal { return lhs.chunk.ordinal < rhs.chunk.ordinal }
                            return lhs.chunk.id.uuidString < rhs.chunk.id.uuidString
                        }
                        return lhs.chunk.documentTitle < rhs.chunk.documentTitle
                    }
                    return lhs.score > rhs.score
                }
                .prefix(limit).map(\.result)
        )
    }

    static func rewritePreview(for query: String) -> QueryRewritePreview {
        QuestionIntentRewriteService.rewrite(query: query)
    }

    static func searchTerms(for query: String) -> [String] {
        rewritePreview(for: query).expandedTerms
    }

    static func matchedTerms(
        from terms: [String],
        in chunk: DocumentChunk
    ) -> [String] {
        let haystack = SearchTextNormalizer.normalizedSearchText(for: chunk)

        return terms
            .filter { term in
                let normalizedTerm = SearchTextNormalizer.normalize(term)
                return normalizedTerm.count >= 2 && termMatches(normalizedTerm, in: haystack)
            }
            .sorted()
    }

    static func matchesRequiredContext(
        _ rewrite: QueryRewritePreview,
        in chunk: DocumentChunk
    ) -> Bool {
        let haystack = SearchTextNormalizer.normalizedSearchText(for: chunk)
        let models = rewrite.modelTerms.isEmpty ? rewrite.primaryTerms.filter(isModelTerm) : rewrite.modelTerms
        guard models.allSatisfy({ modelMatches($0, in: haystack) }) else { return false }
        guard rewrite.requiredTerms.isEmpty == false else {
            return true
        }

        return rewrite.requiredTerms.contains { term in
            let normalizedTerm = SearchTextNormalizer.normalize(term)
            return normalizedTerm.count >= 2 && termMatches(normalizedTerm, in: haystack)
        }
    }

    private static func isModelBoundaryBlocker(_ scalar: UnicodeScalar) -> Bool {
        (0x61...0x7A).contains(scalar.value) || (0x30...0x39).contains(scalar.value)
    }

    private static func termMatches(_ term: String, in text: String) -> Bool {
        guard !term.isEmpty else { return false }
        guard isModelTerm(term) else { return text.contains(term) }
        // Manual bounded scan instead of a regular expression compiled
        // on every call: this runs per chunk for every model term while
        // building term statistics and scoring. A model term is ASCII
        // letters/digits, so occurrences are exact; the neighbours that
        // block a match are the adjacent scalars in [a-z0-9], as the
        // lookarounds required (an uppercase neighbour does not block,
        // and a combining mark next to the term is the neighbour, not
        // the letter it attaches to).
        var searchStart = text.startIndex
        while let range = text.range(of: term, range: searchStart..<text.endIndex) {
            let scalars = text.unicodeScalars
            guard let lower = range.lowerBound.samePosition(in: scalars),
                  let upper = range.upperBound.samePosition(in: scalars) else { return false }
            let beforeBlocked = lower > scalars.startIndex
                && isModelBoundaryBlocker(scalars[scalars.index(before: lower)])
            let afterBlocked = upper < scalars.endIndex
                && isModelBoundaryBlocker(scalars[upper])
            if !beforeBlocked, !afterBlocked { return true }
            searchStart = text.index(after: range.lowerBound)
        }
        return false
    }

    private static func termMatches(_ term: String, in text: NSString) -> Bool {
        guard !term.isEmpty else { return false }
        if isModelTerm(term) { return termMatches(term, in: text as String) }
        return text.contains(term)
    }

    private nonisolated static func isModelTerm(_ term: String) -> Bool {
        guard let first = term.first, first.isASCII && first.isLetter else { return false }
        return term.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber) } && term.contains(where: \.isNumber)
    }

    static func byteMatchCount(_ needle: Data, in text: Data, limit: Int = .max) -> Int {
        guard !needle.isEmpty, needle.count <= text.count, limit > 0 else { return 0 }
        var count = 0
        var offset = 0
        while offset < text.count, let range = text.range(of: needle, in: offset..<text.count) {
            count += 1
            if count == limit { return count }
            offset = range.upperBound
        }
        return count
    }

    /// A model name matches with each `-`/`_` in it optionally present
    /// as `-`, `_`, or whitespace, bounded by non-[a-z0-9] scalars.
    /// Manual scan instead of a per-call compiled regular expression
    /// (this runs per chunk for every model term). A model with no
    /// literal character — empty, or separators only, which the public
    /// `QueryRewritePreview` initializer allows a host to supply —
    /// matched almost any text under the regex form (the empty match
    /// at a trailing punctuation mark), silently satisfying the model
    /// requirement; it now matches nothing. Models past a generous cap
    /// (the rewrite produces at most 20 characters) are likewise
    /// refused instead of scanning per chunk.
    private static func modelMatches(_ model: String, in text: String) -> Bool {
        // nil is a separator token; a literal token is its scalars.
        let tokens: [[UnicodeScalar]?] = model.map { character in
            character == "-" || character == "_" ? nil : Array(character.unicodeScalars)
        }
        guard tokens.count <= 64, tokens.contains(where: { $0 != nil }) else { return false }
        let scalars = Array(text.unicodeScalars)
        // Candidate starts come from occurrences of the first literal
        // token; the separator tokens before it each consume at most
        // one scalar, so a match starts at most that many scalars
        // before the occurrence.
        guard let firstLiteral = tokens.firstIndex(where: { $0 != nil }),
              let literal = tokens[firstLiteral], literal.count <= scalars.count else { return false }
        for occurrence in 0...(scalars.count - literal.count)
        where scalars[occurrence..<(occurrence + literal.count)].elementsEqual(literal) {
            let earliestStart = max(0, occurrence - firstLiteral)
            for start in earliestStart...occurrence {
                if start > 0, isModelBoundaryBlocker(scalars[start - 1]) { continue }
                // Possible text positions after each token; a separator
                // token keeps the position and may also advance past
                // one separator scalar, so both survive.
                var positions: Set<Int> = [start]
                for token in tokens {
                    var next: Set<Int> = []
                    for position in positions {
                        if let token {
                            if position + token.count <= scalars.count,
                               scalars[position..<(position + token.count)].elementsEqual(token) {
                                next.insert(position + token.count)
                            }
                        } else {
                            next.insert(position)
                            if position < scalars.count,
                               scalars[position].value == 0x2D || scalars[position].value == 0x5F
                                   || CharacterSet.whitespacesAndNewlines.contains(scalars[position]) {
                                next.insert(position + 1)
                            }
                        }
                    }
                    positions = next
                    if positions.isEmpty { break }
                }
                if positions.contains(where: {
                    $0 == scalars.count || !isModelBoundaryBlocker(scalars[$0])
                }) {
                    return true
                }
            }
        }
        return false
    }
}
