import Foundation

/// Shared text normalization for search and intelligence.
///
/// This lives below both `DocumentSearchService` (Search) and
/// `QuestionIntentRewriteService` / `ExpressionCandidateService`
/// (Intelligence) so neither side references the other.
nonisolated enum SearchTextNormalizer {
    /// Lowercases, keeps ASCII letters/digits and Hangul syllables
    /// (U+AC00...U+D7A3), and collapses every other run to one space,
    /// trimmed. One scalar pass instead of two regular-expression
    /// replacements plus a trim: this runs per chunk at import and per
    /// term at query time, and the regex form recompiled its patterns
    /// on every call. Output is identical to that form, including
    /// lowercasing expansions (a dotted capital I keeps its "i" and
    /// drops the combining dot as a separator).
    static func normalize(_ text: String) -> String {
        var result = ""
        result.reserveCapacity(text.utf8.count)
        var pendingSeparator = false
        for scalar in text.lowercased().unicodeScalars {
            switch scalar.value {
            case 0x30...0x39, 0x41...0x5A, 0x61...0x7A, 0xAC00...0xD7A3:
                if pendingSeparator, !result.isEmpty {
                    result.append(" ")
                }
                pendingSeparator = false
                result.unicodeScalars.append(scalar)
            default:
                pendingSeparator = true
            }
        }
        return result
    }

    static func normalizedSearchText(for chunk: DocumentChunk) -> String {
        // The root locale applies contextual casing (including final
        // sigma) without making the index depend on the user's locale.
        let locale = Locale(identifier: "und")
        var result = ""
        result.reserveCapacity(
            chunk.documentTitle.utf8.count + chunk.title.utf8.count
                + chunk.body.utf8.count + chunk.normalizedText.utf8.count + 3)
        result += chunk.documentTitle.lowercased(with: locale)
        result += " "
        result += chunk.title.lowercased(with: locale)
        result += " "
        result += chunk.body.lowercased(with: locale)
        result += " "
        result += chunk.normalizedText.lowercased(with: locale)
        return result
    }
}
