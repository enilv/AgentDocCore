import Foundation
import XCTest
@testable import AgentDocCore

final class RelatedCandidatePreviewTests: XCTestCase {
    @MainActor func testDeepRelatedBodyNavigationWithoutAnswerPromotion() async throws {
        let root=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString,isDirectory:true)
        try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true)
        let library=AgentDocLibrary(indexURL:root.appendingPathComponent("index.sqlite"),
            backend:RuleBasedIntelligenceBackend(),deleteStoredFile:{_ in},
            writeStoredText:{name,bytes in try bytes.write(to:root.appendingPathComponent(name))},
            resolveRelatedOriginal:{name in root.appendingPathComponent(name)})
        let body=String(repeating:"Ordinary archive notes and routine schedules. ",count:8)
            + " The Northgate dispatch counter has a green door. No service fee is provided."
        let doc=try await library.importText(title:"Archive notice",text:body)
        let result=try await library.askVerified("What is the service fee of the Northgate dispatch counter?")
        XCTAssertEqual(result.answer.evidenceDisposition,.relatedOnly)
        XCTAssertTrue(result.answer.factualCitations.isEmpty)
        let candidate=try XCTUnwrap(result.relatedCandidates.first)
        XCTAssertEqual(candidate.result.chunk.documentID,doc.id)
        XCTAssertFalse(candidate.result.excerpt.contains("Northgate dispatch counter"))
        XCTAssertTrue(candidate.navigationPreview.excerpt.contains("Northgate dispatch counter"))
        XCTAssertTrue(candidate.navigationPreview.matchedText.allSatisfy{candidate.navigationPreview.excerpt.contains($0)})
        XCTAssertFalse(candidate.navigationPreview.matchedText.isEmpty)
        let opened=try await library.inspectRelatedCandidate(candidate)
        XCTAssertEqual(opened?.passage,candidate.result.chunk.body)
        XCTAssertEqual(opened?.location,.textLines(1...1))
    }

    func testWindowAndExactLiteralControls() {
        let spread=String(repeating:"x",count:300)+" alpha "+String(repeating:"q",count:105)+" beta "+String(repeating:"r",count:89)+" gamma "+String(repeating:"z",count:300)
        let a=RelatedCandidatePreview(body:spread,searchTerms:["alpha","beta","gamma"])
        let b=RelatedCandidatePreview(body:spread,searchTerms:["gamma","alpha","beta"])
        XCTAssertEqual(a.matchedText,["alpha","beta","gamma"])
        XCTAssertEqual(a.excerpt,b.excerpt)
        XCTAssertLessThanOrEqual(a.excerpt.count,222)
        XCTAssertEqual(RelatedCandidatePreview(body:"Rates 110, 10.5 and -10.",searchTerms:["10"]).matchedText,[])
        XCTAssertEqual(RelatedCandidatePreview(body:"Title not present.",searchTerms:["absent"]).matchedText,[])
        let korean=RelatedCandidatePreview(body:String(repeating:"정원 기록 🌿 ",count:45)+"난초의 배양 일정",searchTerms:["난초","배양 일정"])
        XCTAssertEqual(korean.matchedText,["난초","배양 일정"])
        XCTAssertTrue(korean.excerpt.contains("난초의 배양 일정"))
        let oversized=RelatedCandidatePreview(body:String(repeating:"x",count:70_000)+"northgate",searchTerms:["northgate"])
        XCTAssertEqual(oversized.matchedText,[])
        XCTAssertEqual(oversized.excerpt.count,221)
    }
}
