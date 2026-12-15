import XCTest
@testable import AgentDocCore

/// The in-memory search path is the fallback when the SQLite FTS index
/// cannot be trusted, so it must survive the same host-library shapes:
/// duplicate chunk IDs in the caller's chunk list. They used to trap
/// `Dictionary(uniqueKeysWithValues:)` while building corpus statistics
/// (and again in term statistics), even though the FTS path already
/// kept the first occurrence.
final class DocumentSearchServiceTests: XCTestCase {
    private func makeChunk(id: UUID, documentID: UUID, body: String) -> DocumentChunk {
        DocumentChunk(
            id: id,
            documentID: documentID,
            documentTitle: "Warranty",
            pageNumber: 1,
            ordinal: 0,
            title: "Warranty",
            body: body,
            normalizedText: body.lowercased()
        )
    }

    @MainActor
    func testDuplicateChunkIDsKeepFirstAndDoNotTrap() {
        let documentID = UUID()
        let chunkID = UUID()
        let first = makeChunk(id: chunkID, documentID: documentID,
                              body: "The warranty period is two years.")
        let duplicate = makeChunk(id: chunkID, documentID: documentID,
                                  body: "The warranty period is three years.")

        let results = DocumentSearchService.search(
            query: "warranty", in: [first, duplicate], limit: 5)

        XCTAssertEqual(results.count, 1)
        XCTAssertEqual(results.first?.chunk.body, "The warranty period is two years.")
        XCTAssertEqual(results.first?.sourceLabel, "In-memory")
    }

    @MainActor
    func testTermOnlyInDroppedDuplicateDoesNotMatch() {
        let documentID = UUID()
        let chunkID = UUID()
        let first = makeChunk(id: chunkID, documentID: documentID,
                              body: "The warranty period is two years.")
        let duplicate = makeChunk(id: chunkID, documentID: documentID,
                                  body: "Zebra stripes are not covered.")

        let results = DocumentSearchService.search(
            query: "zebra", in: [first, duplicate], limit: 5)

        XCTAssertTrue(results.isEmpty)
    }

    /// Model terms match only as whole tokens: a longer alphanumeric
    /// run containing the model name is a different model. This pins
    /// the manual bounded scan that replaced the per-call compiled
    /// regular expression, on both the matched-terms and search paths.
    @MainActor
    func testModelTermBoundaries() {
        let documentID = UUID()
        let exact = makeChunk(id: UUID(), documentID: documentID,
                              body: "The ev6 charging port is at the front.")
        let longer = makeChunk(id: UUID(), documentID: documentID,
                               body: "The xev6 and ev66 and ev6x are other models.")

        XCTAssertEqual(DocumentSearchService.matchedTerms(from: ["ev6"], in: exact), ["ev6"])
        XCTAssertEqual(DocumentSearchService.matchedTerms(from: ["ev6"], in: longer), [])

        let results = DocumentSearchService.search(query: "ev6", in: [longer, exact], limit: 5)
        XCTAssertEqual(results.map(\.chunk.id), [exact.id])
    }

    /// A model name's separator is optional and may be written `-`,
    /// `_`, or whitespace, but the token boundaries still apply. A
    /// model with no literal character (empty or separators only,
    /// which the public preview initializer allows) must not satisfy
    /// the model requirement: under the old regex it matched almost
    /// any text through the empty match at trailing punctuation.
    func testModelSeparatorVariantsAndEmptyModel() {
        let documentID = UUID()
        func preview(modelTerms: [String]) -> QueryRewritePreview {
            QueryRewritePreview(
                originalQuery: "ev6", normalizedQuery: "ev6",
                intentLabel: "model", primaryTerms: ["ev6"],
                modelTerms: modelTerms)
        }
        for body in ["The ev6 charges.", "The ev-6 charges.",
                     "The ev_6 charges.", "The ev 6 charges."] {
            let chunk = makeChunk(id: UUID(), documentID: documentID, body: body)
            XCTAssertTrue(
                DocumentSearchService.matchesRequiredContext(
                    preview(modelTerms: ["ev-6"]), in: chunk), body)
        }
        for body in ["The xev6 charges.", "The ev66 charges.", "The ev-66 charges."] {
            let chunk = makeChunk(id: UUID(), documentID: documentID, body: body)
            XCTAssertFalse(
                DocumentSearchService.matchesRequiredContext(
                    preview(modelTerms: ["ev-6"]), in: chunk), body)
        }

        let punctuated = makeChunk(id: UUID(), documentID: documentID,
                                   body: "The warranty period is two years.")
        for model in ["", "-", "_-"] {
            XCTAssertFalse(
                DocumentSearchService.matchesRequiredContext(
                    preview(modelTerms: [model]), in: punctuated), model)
        }

        let overlong = String(repeating: "a", count: 65)
        let overlongChunk = makeChunk(id: UUID(), documentID: documentID,
                                      body: "Model \(overlong) charges.")
        XCTAssertFalse(
            DocumentSearchService.matchesRequiredContext(
                preview(modelTerms: [overlong]), in: overlongChunk))
    }

    @MainActor
    func testIdenticalDuplicateChunksReturnOneResult() {
        let chunk = makeChunk(id: UUID(), documentID: UUID(),
                              body: "The warranty period is two years.")

        let results = DocumentSearchService.search(
            query: "warranty", in: [chunk, chunk, chunk], limit: 5)

        XCTAssertEqual(results.count, 1)
    }
}
