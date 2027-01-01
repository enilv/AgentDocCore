// Public SDK consumer. Only mutate a fresh synthetic test home.
import AgentDocCore
import Foundation
import SQLite3

@main struct SearchWarnings {
    enum Failure: Error { case home, setup, result }

    // These keys belong to the example app. The SDK has no JSON result schema.
    private static func checkClientJSON(_ result: DocumentQuestionResult) throws {
        struct Legacy: Codable { let hits: Int }
        struct Summary: Codable { let hits: Int; let warnings: [String]? }
        let encoder = JSONEncoder(), decoder = JSONDecoder()
        let prior = try encoder.encode(Legacy(hits: 2))
        let old = try decoder.decode(Summary.self, from: prior)
        let codes = result.searchWarnings.map { warning in
            switch warning {
            case .indexMismatch: "index_mismatch"
            case .indexUnavailable: "index_unavailable"
            case .originalUnverified: "source_unverified"
            @unknown default: "unknown"
            }
        }.sorted()
        let current = try encoder.encode(Summary(hits: result.results.count, warnings: codes))
        let decoded = try decoder.decode(Summary.self, from: current)
        guard old.hits == 2, old.warnings == nil,
              try decoder.decode(Legacy.self, from: current).hits == result.results.count,
              decoded.warnings == codes else { throw Failure.result }
    }

    @MainActor static func main() async throws {
        let fm = FileManager.default
        let home = fm.temporaryDirectory.resolvingSymlinksInPath()
        guard home.lastPathComponent.hasPrefix("persistent-home."),
              let support = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first,
              support.resolvingSymlinksInPath().path.hasPrefix(home.path + "/") else { throw Failure.home }
        let library = try await AgentDocLibrary.openPersistent()
        let doc = try await library.importText(title: "Manual", text: "Quartz R2 standard warranty is 7 years from purchase.")
        let original = support.appendingPathComponent("ImportedDocuments").appendingPathComponent(doc.storedFilename)
        let dirs = try fm.contentsOfDirectory(at: support, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.hasPrefix("AgentDocCoreLibrary-") }
        guard dirs.count == 1 else { throw Failure.home }
        let index = dirs[0].appendingPathComponent("search.sqlite")
        let miss = "Xylocopter"
        let related = "Does the Quartz R2 warranty cover shipping?"
        func check(_ label: String, _ result: DocumentQuestionResult, _ expected: Set<DocumentSearchWarning>) throws {
            try checkClientJSON(result)
            print(label, result.results.count, result.answer.evidenceDisposition, result.searchWarnings)
            guard result.results.isEmpty, result.searchWarnings == expected, result.answer.factualCitations.isEmpty else { throw Failure.result }
        }
        try check("ordinary", await library.askVerified(miss), [])
        let mode = try fm.attributesOfItem(atPath: original.path)[.posixPermissions]
        guard let mode else { throw Failure.setup }
        defer { try? fm.setAttributes([.posixPermissions: mode], ofItemAtPath: original.path) }
        try fm.setAttributes([.posixPermissions: 0], ofItemAtPath: original.path)
        try check("denied", await library.askVerified(related), [.originalUnverified])
        try fm.setAttributes([.posixPermissions: mode], ofItemAtPath: original.path)
        guard try await library.askVerified(related).searchWarnings.isEmpty else { throw Failure.result }
        let held = home.appendingPathComponent("held.sqlite")
        try fm.moveItem(at: index, to: held)
        try check("unavailable", await library.askVerified(miss), [.indexUnavailable])
        try fm.moveItem(at: held, to: index)
        var db: OpaquePointer?
        guard sqlite3_open_v2(index.path, &db, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK,
              sqlite3_exec(db, "UPDATE document_chunks_fts SET body='Xylocopter'", nil, nil, nil) == SQLITE_OK,
              sqlite3_changes(db) == 1, sqlite3_close(db) == SQLITE_OK else { throw Failure.setup }
        try check("mismatch", await library.askVerified(miss), [.indexMismatch])
        try check("named", await library.askVerified("According to \"Manual.txt\", what is Xylocopter?"), [.indexMismatch])
        let fact = try await library.askVerified("What is the Quartz R2 standard warranty period?")
        try checkClientJSON(fact)
        guard fact.searchWarnings == [.indexMismatch], fact.answer.factualCitations.first?.body.contains("7 years") == true
        else { throw Failure.result }
        try fm.setAttributes([.posixPermissions: 0], ofItemAtPath: original.path)
        try check("both", await library.ask(related), [.originalUnverified, .indexMismatch])
        do {
            _ = try await library.askVerified("What is the Quartz R2 standard warranty period?")
            throw Failure.result
        } catch is AgentDocPersistenceError { print("unreadable factual source still throws") }
        print("consumer JSON: missing, empty, single and combined warning codes passed")
    }
}
