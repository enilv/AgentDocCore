import Foundation

/// Recognize one list unambiguously continuing over a physical PDF page
/// boundary. A whole-document acronym guess or a neighboring new list
/// would not establish the requested input → output relationship.
struct PaginatedOutputListEvidence {
    private let startsList: NSRegularExpression
    private let device: String
    private static let outline = #"^\s*(?:[0-9]+[.)]\s+|(?:appendix|section|chapter)\b)"#
    private static let bulletMarkers: Set<Character> = ["•", "–", "·", "▪"]

    init?(device: String, input: String) {
        let phrase = input.split(whereSeparator: \.isWhitespace).map {
            NSRegularExpression.escapedPattern(for: String($0))
        }.joined(separator: #"\s+"#)
        guard let intro = try? NSRegularExpression(pattern: #"^"# + phrase
            + #"\s+is used to calculate\s*:\s*$"#, options: .caseInsensitive) else { return nil }
        self.startsList = intro
        self.device = Self.normalized(device)
    }

    func answer(from results: [DocumentSearchResult], sourceChunks: [DocumentChunk]) -> GroundedAnswer? {
        guard sourceChunks.count <= 2_048, !results.isEmpty else { return nil }
        let candidateIDs = Set(results.map(\.chunk.id))
        let docs = Set(results.map(\.chunk.documentID))
        let verified = sourceChunks.filter { !$0.isTextSource && $0.pageNumber > 0 && docs.contains($0.documentID) }
        let grouped = Dictionary(grouping: verified, by: \.documentID)
        var output: [(DocumentChunk, DocumentChunk, String, String)] = []
        for chunks in grouped.values {
            let pages = Dictionary(grouping: chunks, by: \.pageNumber)
            for (page, unsorted) in pages {
                let left = unsorted.sorted { $0.ordinal < $1.ordinal }
                guard let adjacent = pages[page + 1] else { continue }
                let right = adjacent.sorted { $0.ordinal < $1.ordinal }
                guard (1...3).contains(left.count), (1...3).contains(right.count),
                      Self.contiguous(left), Self.contiguous(right),
                      let leftBeginning = left.first, let source = left.last, let companion = right.first,
                      candidateIDs.contains(source.id), candidateIDs.contains(companion.id),
                      companion.ordinal == source.ordinal + 1,
                      let leftHeader = Self.lines(leftBeginning).first,
                      let (intro, item) = joined(source, companion, leftHeader: leftHeader) else { continue }
                output.append((source, companion, intro, item))
            }
        }
        // A missing half, two plausible intervals, or unrelated prose can't
        // be repaired by quoting just the strongest looking page.
        guard output.count == 1, let (introPage, itemPage, intro, item) = output.first else { return nil }
        let snippets = [introPage, itemPage].map {
            EvidenceSnippet(title: $0.title, body: $0.body, citation: $0.citation, sourceChunkID: $0.id)
        }
        return GroundedAnswer(state: .grounded, title: itemPage.documentTitle,
            summary: item + "\n\n" + intro,
            highlights: [], snippets: snippets, confidenceLabel: "Direct source evidence", sourceCount: snippets.count,
            footerNote: "The first page introduces the list and the next physical page contains the selected item.")
    }

    private static func contiguous(_ chunks: [DocumentChunk]) -> Bool {
        zip(chunks, chunks.dropFirst()).allSatisfy { $0.ordinal + 1 == $1.ordinal }
    }

    private func joined(_ first: DocumentChunk, _ second: DocumentChunk, leftHeader: String) -> (String, String)? {
        let before = Self.lines(first)
        let after = Self.lines(second)
        guard let rightHeader = after.first,
              Self.normalized(leftHeader) == Self.normalized(rightHeader),
              Self.isRunningHeader(leftHeader),
              let lastStart = before.lastIndex(where: { line in
                startsList.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)) != nil
              }) else { return nil }

        var leftItems = Array(before[(lastStart+1)...])
        if leftItems.last == String(first.pageNumber) { leftItems.removeLast() }
        guard (1...8).contains(leftItems.count),
              let marker = leftItems.first?.first, Self.bulletMarkers.contains(marker),
              leftItems.allSatisfy({ Self.validBullet($0, marker: marker) }) else { return nil }
        let rightItems = after.dropFirst().prefix { Self.validBullet($0, marker: marker) }
        guard (1...8).contains(rightItems.count) else { return nil }

        let valid = rightItems.filter { item in
            let text = String(item.dropFirst()).trimmingCharacters(in: .whitespaces)
            guard text.range(of: #"\b(?:not|excluded?|conditional|estimated)\b"#,
                             options: [.regularExpression, .caseInsensitive]) == nil,
                  let regex = try? NSRegularExpression(pattern:
                    #"^([a-z][a-z0-9 &'’/-]{1,90}?)\s+(?:produced|generated|consumed|captured|delivered|measured)\s+(?:by|from|for)\s+(?:the\s+)?([a-z0-9][a-z0-9 &'’/-]{1,70})[.]?$"#,
                    options: .caseInsensitive),
                  let found = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
                  let name = Range(found.range(at: 2), in: text) else { return false }
            return Self.normalized(String(text[name])) == device
        }
        guard valid.count == 1, let item = valid.first else { return nil }
        return (before[lastStart], item)
    }

    private static func lines(_ chunk: DocumentChunk) -> [String] {
        chunk.body.components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }

    private static func validBullet(_ line: String, marker: Character) -> Bool {
        guard line.first == marker, (6...150).contains(line.count) else { return false }
        let text = String(line.dropFirst()).trimmingCharacters(in: .whitespaces)
        guard text.last == ".", !text.hasSuffix(".."),
              text.range(of: outline, options: [.regularExpression, .caseInsensitive]) == nil else { return false }
        return text.first?.isLetter == true
    }

    private static func isRunningHeader(_ line: String) -> Bool {
        (12...100).contains(line.count) && line.split(whereSeparator: \.isWhitespace).count >= 3 &&
            line.last?.isLetter == true && line.first?.isNumber != true &&
            !bulletMarkers.contains(line.first ?? ".")
    }

    private static func normalized(_ string: String) -> String {
        string.lowercased().split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }
}
