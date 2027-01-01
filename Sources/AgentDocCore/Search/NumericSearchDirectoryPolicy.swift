import Foundation

/// A paginated directory can guide navigation, but its terminal page
/// numbers are not measurements. This flag is only a ranking hint.
enum NumericSearchDirectoryPolicy {
    private static let contentsHeadings: Set<String> = [
        "table of contents", "contents", "목차", "목 차", "차례"
    ]
    private static let directoryEntry = try! NSRegularExpression(
        pattern: #"^.{2,180}?(?:[.·…⋯][ \t]*){4,}(?:[0-9]{1,5}|[ivxlcdm]{1,7})$"#,
        options: .caseInsensitive
    )

    static func prefersData(in originalQuery: String) -> Bool {
        let query = originalQuery.lowercased()
        guard query.range(of: #"\b(?:which|what)\s+page\b|\b(?:table of contents|page number|contents page)\b|목\s*차|몇\s*(?:쪽|페이지)|페이지\s*번호"#,
                          options: .regularExpression) == nil else { return false }
        return query.range(of: #"\bhow\s+(?:many|much|long|wide|high|old|far)\b|(?:몇|얼마)(?:[가-힣]|\s|[?？]|$)"#,
                           options: .regularExpression) != nil
    }

    static func isDirectory(_ body: String) -> Bool {
        let lines = body.split(maxSplits: 32, whereSeparator: \.isNewline)
        guard let first = lines.first,
              contentsHeadings.contains(first.lowercased().split(whereSeparator: \.isWhitespace).joined(separator: " ")) else {
            return false
        }
        var entries = 0
        var nonEntries = 0
        for row in lines.dropFirst() {
            let line = row.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty else { continue }
            if line.count <= 200, directoryEntry.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)) != nil {
                entries += 1
            } else { nonEntries += 1 }
        }
        return entries >= 3 && entries >= nonEntries * 2
    }
}
