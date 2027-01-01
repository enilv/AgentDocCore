// Generates a README preview from the same SwiftUI answer view as the demo.
import AgentDocCore
import AppKit
import SwiftUI

@main
struct QuickStartPreview {
    @MainActor
    static func main() async throws {
        guard CommandLine.arguments.count == 2 else { throw CocoaError(.fileWriteInvalidFileName) }
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("agentdoc-preview-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let library = AgentDocLibrary(indexURL: directory.appendingPathComponent("fixture.sqlite"))
        let doc = try await library.importText(title: DemoWarrantySample.title, text: DemoWarrantySample.text)
        let answer = DemoResponse(try await library.askVerified(DemoWarrantySample.question))
        guard let fact = answer.fact, fact.summary.contains("2년"),
              fact.factualCitations.contains(where: {
                  $0.sourceChunkID != nil && $0.citation.hasSuffix("줄 1–3") && $0.body.contains("2년")
              }) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        let missingQuestion = DemoWarrantySample.missingQuestion
        let refusal = DemoResponse(try await library.askVerified(missingQuestion))
        guard refusal.fact == nil, !refusal.candidates.isEmpty else {
            throw CocoaError(.fileReadCorruptFile)
        }
        let view = VStack(alignment: .leading, spacing: 18) {
            Text("AgentDocCore · 샘플 문서").font(.caption.weight(.semibold)).foregroundStyle(.indigo)
            comparisonCard(library: library, label: "근거 있는 답변", question: DemoWarrantySample.question, answer: answer)
            comparisonCard(library: library, label: refusal.heading, question: missingQuestion, answer: refusal)
        }
        .padding(24)
        .frame(width: 540, alignment: .leading)
        .foregroundStyle(Color(red: 0.09, green: 0.14, blue: 0.24))
        .background(Color(red: 0.92, green: 0.95, blue: 0.99))
        .environment(\.colorScheme, .light)
        let renderer = ImageRenderer(content: view)
        renderer.scale = 2
        guard let image = renderer.cgImage,
              let png = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) else {
            throw CocoaError(.fileWriteUnknown)
        }
        try await library.removeDocument(id: doc.id)
        try png.write(to: URL(fileURLWithPath: CommandLine.arguments[1]), options: .withoutOverwriting)
    }

    private static func comparisonCard(library: AgentDocLibrary, label: String, question: String, answer: DemoResponse) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(label).font(.caption.bold()).foregroundStyle(.indigo)
            Text(question).font(.title3.bold())
            DemoAnswerCard(response: answer, library: library)
        }
        .padding(18)
        .background(.white, in: RoundedRectangle(cornerRadius: 12))
    }
}
