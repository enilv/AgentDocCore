import CoreGraphics
import CoreText
import Foundation

/// Run the public copy-in example first with a scan, then with searchable text.
@main
struct QuickStartRegression {
    @MainActor
    static func main() async throws {
        let directory = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
        let home = directory.appendingPathComponent("home", isDirectory: true).resolvingSymlinksInPath()
        guard let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first,
              support.resolvingSymlinksInPath().path.hasPrefix(home.path + "/") else {
            // The test must never write to the user's regular application support.
            throw CocoaError(.fileWriteNoPermission)
        }
        let storage = support.appendingPathComponent("ImportedDocuments", isDirectory: true)
        try FileManager.default.createDirectory(at: storage, withIntermediateDirectories: true)

        for searchable in [false, true] {
            let input = directory.appendingPathComponent(searchable ? "warranty-text.pdf" : "warranty-scan.pdf")
            try makePDF(at: input, searchable: searchable)
            let original = try Data(contentsOf: input)

            try await runQuickStart(manualURL: input)

            guard try Data(contentsOf: input) == original,
                  try FileManager.default.contentsOfDirectory(atPath: storage.path).isEmpty else {
                throw CocoaError(.fileWriteUnknown)
            }
        }
        print("Both source PDFs preserved; no imported copies left.")
    }

    private static func makePDF(at url: URL, searchable: Bool) throws {
        var box = CGRect(x: 0, y: 0, width: 612, height: 792)
        guard let context = CGContext(url as CFURL, mediaBox: &box, nil) else {
            throw CocoaError(.fileWriteUnknown)
        }
        context.beginPDFPage(nil)
        if searchable {
            let font = CTFontCreateWithName("AppleSDGothicNeo-Regular" as CFString, 20, nil)
            let warranty = NSAttributedString(
                string: "이 제품의 보증 기간은 구매일로부터 2년입니다.",
                attributes: [NSAttributedString.Key(kCTFontAttributeName as String): font]
            )
            context.textPosition = CGPoint(x: 36, y: 640)
            CTLineDraw(CTLineCreateWithAttributedString(warranty), context)
        } else {
            // Visible PDF content without a text layer, as with an unprocessed scan.
            context.setFillColor(gray: 0.1, alpha: 1)
            context.fill(CGRect(x: 36, y: 640, width: 350, height: 18))
        }
        context.endPDFPage()
        context.closePDF()
    }
}
