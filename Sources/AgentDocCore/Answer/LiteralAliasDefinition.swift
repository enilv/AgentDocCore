import Foundation

/// Original literal aliases only. Shared by the existing bounded textual
/// proof and the optional persistent catalog; no inferred/global expansion.
nonisolated struct LiteralAliasDefinition: Hashable, Sendable {
    enum Language: String, Hashable, Sendable { case en, ko }

    let phrase: String
    let code: String

    private static let koreanPattern = try! NSRegularExpression(
        pattern: #"^([가-힣][가-힣0-9]*(?:[ \t]+[가-힣0-9]+){0,7})[ \t]*\([ \t]*((?-i:[A-Z]{2,8}))[ \t]*\)(?:(?:입니다|이다|라고 부릅니다)\s*\.?)?$"#,
        options: .caseInsensitive
    )
    private static let englishPattern = try! NSRegularExpression(
        pattern: #"(?:^|(?<=[.!?])\s+)(?:the\s+|The\s+)?([A-Z][\p{L}-]+(?:[ \t]+[\p{L}-]+){1,7})\s+\(([A-Z]{2,8})\)(?=$|[ .,:;\t])"#
    )
    private static let markerPattern = try! NSRegularExpression(pattern: #"\([ \t]*([A-Z]{2,8})[ \t]*\)"#)

    static func korean(in line: String) -> Self? {
        guard let match = koreanPattern.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)) else { return nil }
        return binding(match, line)
    }

    static func english(in line: String) -> [Self] {
        englishPattern.matches(in: line, range: NSRange(line.startIndex..., in: line)).compactMap { match in
            guard let result = binding(match, line),
                  String(result.phrase.split(separator: " ").compactMap(\.first)).uppercased() == result.code else { return nil }
            return result
        }
    }

    static func markers(in line: String) -> [String] {
        markerPattern.matches(in: line, range: NSRange(line.startIndex..., in: line)).compactMap {
            Range($0.range(at: 1), in: line).map { String(line[$0]) }
        }
    }

    static func subject(_ raw: String) -> String? {
        let normalized = raw.lowercased().replacingOccurrences(of: "’", with: "'")
        let words = normalized.split { !$0.isLetter && !$0.isNumber && $0 != "'" }
        let core = words.drop(while: { ["the", "a", "an", "this", "that"].contains($0) })
        let text = core.joined(separator: " ")
        return text.count >= 3 && core.count <= 14 ? text : nil
    }

    private static func binding(_ match: NSTextCheckingResult, _ line: String) -> Self? {
        guard let expansion = Range(match.range(at: 1), in: line), let shorthand = Range(match.range(at: 2), in: line),
              let phrase = subject(String(line[expansion])) else { return nil }
        return Self(phrase: phrase, code: String(line[shorthand]))
    }
}
