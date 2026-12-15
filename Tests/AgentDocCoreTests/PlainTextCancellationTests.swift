import XCTest
@testable import AgentDocCore

/// Converted from Tests/Probes/PlainTextCancellationProbe.swift.
final class PlainTextCancellationTests: XCTestCase {
    func testPlainTextCancellationAndCitation() async throws {
        var checks = 0, failures = 0
        func check(_ success: Bool, _ label: String) {
            checks += 1
            if !success { failures += 1; print("FAIL:", label) }
        }
        func rejects(_ expected: ImportFailure, _ data: Data) {
            do { _ = try PlainTextImportAdapter.decode(data); check(false, String(describing: expected)) }
            catch { check(error as? ImportFailure == expected, String(describing: expected)) }
        }
        let data = Data("\u{FEFF}한글\r\n\r\n\r\nCafe\u{301}\r제한\n".utf8)
        let lines = try PlainTextImportAdapter.decode(data)
        check(lines == ["한글", "", "", "Cafe\u{301}", "제한", ""], "UTF-8 BOM, CRLF, mixed CR and LF")
        let chunks = try PlainTextImportAdapter.chunks(data, startingOrdinal: 4)
        check(chunks.map(\.ordinal) == [4, 5] && chunks.allSatisfy { $0.pageNumber == 0 }, "TXT citations keep exact ordinals and no PDF pages")
        check(chunks.map(\.sourceLineStart) == [1, 4] && chunks.map(\.sourceLineEnd) == [3, 6], "citation ranges survive scanning")
        check(chunks.last?.body.utf8.elementsEqual("Cafe\u{301}\n제한\n".utf8) == true, "original decomposed Unicode bytes stay in cited lines")
        rejects(.invalidTextEncoding, Data([0xC0, 0xAF]))
        rejects(.invalidTextContent, Data([65, 0, 66]))
        rejects(.contentLimit, Data(String(repeating: "a", count: 8_001).utf8))
        rejects(.contentLimit, Data(("evidence" + String(repeating: "\n", count: 100_000)).utf8))
        let cancellation = await Task {
            withUnsafeCurrentTask { $0?.cancel() }
            do { _ = try PlainTextImportAdapter.decode(data); return false }
            catch { return error is CancellationError }
        }.value
        check(cancellation, "cancelled original-text check must not decode")
        let cancelChunks = await Task {
            withUnsafeCurrentTask { $0?.cancel() }
            do { _ = try PlainTextImportAdapter.chunks(data); return false }
            catch { return error is CancellationError }
        }.value
        check(cancelChunks, "cancelled import must not return successful searchable chunks")
        let later = try PlainTextImportAdapter.chunks(data, startingOrdinal: 4)
        check(later.map(\.body) == chunks.map(\.body), "new try after cancellation is untouched")
        
        XCTAssertEqual(failures, 0, "\(checks - failures)/\(checks) checks passed")
        }
}
