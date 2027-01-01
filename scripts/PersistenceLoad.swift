// Optional macOS host probe. Use one new home and the same binary for all phases.
@testable import AgentDocCore
import CoreText
import Foundation

@main struct PersistenceLoad {
    enum Failure: Error { case isolation, invalidInput, invalidRestore }

    static func makePDF(_ url: URL) throws {
        var page = CGRect(x: 0, y: 0, width: 612, height: 792)
        guard let context = CGContext(url as CFURL, mediaBox: &page, nil) else { throw Failure.invalidInput }
        var seed: UInt32 = 42
        let font = CTFontCreateWithName("Helvetica" as CFString, 12, nil)
        for number in 1...128 {
            context.beginPDFPage(nil)
            let line = NSAttributedString(string: "Survey station \(number) monitors rainfall and solar radiation every morning.",
                attributes: [NSAttributedString.Key(kCTFontAttributeName as String): font])
            context.textPosition = CGPoint(x: 30, y: 720)
            CTLineDraw(CTLineCreateWithAttributedString(line), context)
            // Unique raster data exercises full-file reads without padding the PDF.
            var pixels = Data(count: 192 * 192 * 3)
            for i in pixels.indices {
                seed = 1664525 &* seed &+ 1013904223
                pixels[i] = UInt8(truncatingIfNeeded: seed >> 24)
            }
            guard let provider = CGDataProvider(data: pixels as CFData),
                  let image = CGImage(width: 192, height: 192, bitsPerComponent: 8, bitsPerPixel: 24,
                    bytesPerRow: 576, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: [],
                    provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
            else { throw Failure.invalidInput }
            context.draw(image, in: CGRect(x: 30, y: 300, width: 384, height: 384))
            context.endPDFPage()
        }
        context.closePDF()
    }

    @MainActor static func main() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.resolvingSymlinksInPath()
        guard root.lastPathComponent.hasPrefix("load-home."),
              let support = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first,
              support.resolvingSymlinksInPath().path.hasPrefix(root.path + "/") else { throw Failure.isolation }
        let phase = CommandLine.arguments.last!
        let start = ContinuousClock.now
        let library = try await AgentDocLibrary.openPersistent()
        let elapsed = start.duration(to: .now)
        let ids = root.appendingPathComponent("ids.json")
        if phase == "bulk" || phase == "verify" {
            let query = "Does the Quartz R2 warranty cover shipping?"
            let scoped = "According to \"Warranty.txt\", what is the Quartz R2 standard warranty period?"
            let fact = "Quartz R2 standard warranty is 7 years from purchase."
            let index = try PersistentDocumentStore.directory(in: support).appendingPathComponent("search.sqlite")
            let cache = SQLiteDocumentSearchIndex(databaseURL: index)
            if phase == "bulk" {
                let anchor = try await library.importText(title: "Warranty", text: fact)
                var targets = [UUID]()
                for n in 0..<160 {
                    let text = (1...50).map { "Station \(n) records rainfall at gauge \($0)." }.joined(separator: "\n\n\n")
                    let document = try await library.importText(title: "Survey \(n)", text: text)
                    if n.isMultiple(of: 8) { targets.append(document.id) }
                }
                guard cache.status().indexedChunkCount == 8001 else { throw Failure.invalidInput }
                var searches = [Duration](), removals = [Duration]()
                var queryCPU = 0.0, deletionCPU = 0.0
                func cpu() -> Double { Double(clock_gettime_nsec_np(CLOCK_PROCESS_CPUTIME_ID)) / 1e6 }
                for id in targets {
                    let queryStart = cpu()
                    let start = ContinuousClock.now
                    let answer = try await library.askVerified(query)
                    queryCPU += cpu() - queryStart
                    searches.append(start.duration(to: .now))
                    guard answer.answer.factualCitations.isEmpty,
                          answer.results.first?.chunk.documentID == anchor.id else { throw Failure.invalidRestore }
                    let deletionStart = cpu()
                    let deleting = ContinuousClock.now
                    try await library.removeDocument(id: id)
                    deletionCPU += cpu() - deletionStart
                    removals.append(deleting.duration(to: .now))
                }
                print("mean process CPU ms", queryCPU / 20, deletionCPU / 20)
                for (name, samples) in [("search", searches), ("remove", removals)] {
                    let sorted = samples.sorted()
                    print(name, "n", samples.count, "median", (sorted[9] + sorted[10]) / 2, "p95", sorted[18])
                }
                try JSONEncoder().encode([anchor.id] + targets).write(to: ids, options: .withoutOverwriting)
            }
            let saved = try JSONDecoder().decode([UUID].self, from: Data(contentsOf: ids))
            let docs = await library.documents
            let result = try await library.askVerified(scoped)
            guard docs.count == 141, Set(docs.map(\.id)).isDisjoint(with: saved.dropFirst()),
                  cache.status().indexedChunkCount == 7001, result.results.first?.chunk.documentID == saved.first,
                  result.answer.factualCitations.first?.body == fact else { throw Failure.invalidRestore }
            print(phase, "open", elapsed, "141 documents and 7001 rows verified")
            return
        }
        if phase == "seed" {
            let pdf = root.appendingPathComponent("Stations.pdf")
            try makePDF(pdf)
            let line = String(repeating: "Field crews check the gauge before recording the water level. ", count: 32)
            let txt = (1...1024).map { "Observation \($0). " + line }.joined(separator: "\n")
            guard let size = try pdf.resourceValues(forKeys: [.fileSizeKey]).fileSize,
                  size + txt.utf8.count <= 100 * 1024 * 1024 else { throw Failure.invalidInput }
            print("PDF bytes", size, "TXT bytes", txt.utf8.count)
            let a = try await library.importPDF(at: pdf)
            let b = try await library.importText(title: "Field notes", text: txt)
            try JSONEncoder().encode([a.id, b.id]).write(to: ids)
        }
        let docs = await library.documents
        guard docs.map(\.id) == (try JSONDecoder().decode([UUID].self, from: Data(contentsOf: ids))),
              docs.first?.pageCount == 128, docs.allSatisfy(\.hasSearchableText) else { throw Failure.invalidRestore }
        var usage = rusage()
        guard getrusage(RUSAGE_SELF, &usage) == 0 else { throw Failure.invalidRestore }
        print(phase, "open", elapsed, "process peak RSS bytes", usage.ru_maxrss)
    }
}
