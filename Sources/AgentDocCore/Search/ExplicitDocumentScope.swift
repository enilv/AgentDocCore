import Foundation

/// A deliberately literal document direction, not semantic recognition of titles.
/// Unmarked mentions of people, models, publication types and nicknames remain
/// ordinary questions; only these bounded source references may restrict retrieval.
enum ExplicitDocumentScope {
    enum Selection {
        case unscoped
        case document(UUID, question: String)
        case unresolved(String)
    }

    // Keep unquoted names bounded and literal. A filename may contain spaces,
    // but a sentence boundary or a second file must not broaden its scope.
    private static let filename = #"[\p{L}\p{M}\p{N}_().\-\p{Zs}]{1,200}\.(?:pdf|txt)"#
    private static let directions = [
        try! NSRegularExpression(
            pattern: #"(?i)(?:^|(?<=[.!?;])\s+)(?:(?:answer|search|look)\s+)?(?:according to|using|from|in)\s+(?<marked>(?:the\s+)?(?:document|file)\s+)?(?:"(?<straight>[^"\r\n]{1,206})"|“(?<curly>[^”\r\n]{1,206})”|‘(?<single>[^’\r\n]{1,206})’|'(?<ascii>[^'\r\n]{1,206})'|(?<file>\#(filename)))(?=\s*[,，;:.!?？]|\s*$|(?<multiple>\s+(?:and|or)\s+(?:["'“‘]|\#(filename)\b))|(?<=\.(?:pdf|txt)["'”’]?)\s+)\s*[,，;:]?"#),
        try! NSRegularExpression(
            pattern: #"(?i)(?:^|(?<=[.!?;])\s+)(?:"(?<straight>[^"\r\n]{1,206})"|“(?<curly>[^”\r\n]{1,206})”|‘(?<single>[^’\r\n]{1,206})’|'(?<ascii>[^'\r\n]{1,206})'|(?<file>\#(filename)))\s*(?<marked>문서\s*)?에서(?:만)?(?=\s|[,，]|$)\s*[,，]?"#),
        // An unquoted Korean title needs the explicit “문서에서” marker.
        // Filenames with extensions already use the preceding extension rule.
        try! NSRegularExpression(
            pattern: #"(?i)(?:^|(?<=[.!?;])\s+)(?!\#(filename)\s+문서\s*에서)(?<plain>[^"'“”‘’\r\n;!?]{1,206}?)\s+문서\s*에서(?:만)?(?=\s|[,，]|$)\s*[,，]?"#),
    ]

    static func select(_ query: String, documents: [UserDocument]) -> Selection {
        let text = query as NSString
        let range = NSRange(location: 0, length: text.length)
        let selections = directions.flatMap { $0.matches(in: query, range: range) }
        if selections.contains(where: { match in
            if match.range(withName: "multiple").location != NSNotFound { return true }
            // A greedy multiword filename can absorb both sides of "A.txt and B.txt".
            let span = match.range(withName: "file")
            guard span.location != NSNotFound else { return false }
            return text.substring(with: span).range(of: #"(?i)\.(?:txt|pdf)\s+(?:and|or)\s+"#,
                                                   options: .regularExpression) != nil
        }) {
            return .unresolved("원본을 하나만 지정해서 다시 질문해 주세요.")
        }
        let references = selections.compactMap { match -> (NSRange, String, Bool)? in
            for name in ["straight", "curly", "single", "ascii", "file", "plain"] {
                let span = match.range(withName: name)
                if span.location != NSNotFound {
                    let term = literal(text.substring(with: span))
                    return (match.range, term, match.range(withName: "marked").location != NSNotFound)
                }
            }
            return nil
        }.compactMap { (region, term, marked) -> (NSRange, [UserDocument])? in
            // Trim surrounding whitespace, but never resolve a URL, a partial
            // title, an internal randomized filename or the nearest spelling.
            // A failed explicit file selection must not turn into a global
            // search. Ordinary quoted subjects still need a known title.
            let explicit = marked || term.hasSuffix(".pdf") || term.hasSuffix(".txt")
            guard !term.contains("/"), !term.contains("\\") else { return explicit ? (region, []) : nil }
            let matches = documents.filter {
                let title = literal($0.title)
                return title == term || title + ($0.isPlainText ? ".txt" : ".pdf") == term
            }
            guard !matches.isEmpty || explicit else { return nil }
            return (region, matches)
        }
        guard !references.isEmpty else { return .unscoped }
        guard references.count == 1, let reference = references.first else {
            return .unresolved("원본을 하나만 지정해서 다시 질문해 주세요.")
        }
        guard reference.1.count == 1, let document = reference.1.first else {
            return .unresolved(reference.1.isEmpty
                ? "지정한 이름과 일치하는 로컬 문서가 없습니다."
                : "이름이 같은 문서가 여러 개입니다. 파일 확장자나 고유한 이름으로 다시 지정해 주세요.")
        }
        let question = text.replacingCharacters(in: reference.0, with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: ",;:.!?？")))
        guard !question.isEmpty else { return .unresolved("이 원본에서 확인할 내용을 함께 입력해 주세요.") }
        return .document(document.id, question: question)
    }

    private static func literal(_ text: String) -> String {
        text.trimmingCharacters(in: .whitespacesAndNewlines).precomposedStringWithCanonicalMapping.lowercased()
    }
}
