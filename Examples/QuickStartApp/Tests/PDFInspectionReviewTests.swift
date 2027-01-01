import Foundation
import XCTest
@testable import AgentDocDemo

final class PDFInspectionReviewTests: XCTestCase {
    private typealias Review = PDFInspectionReview<String>
    private let doc = UUID()
    private let crop = CGRect(x: 0.10, y: 0.20, width: 0.75, height: 0.55)

    private func input(document: UUID? = nil, page: Int = 4, rect: CGRect? = nil, band: Double = 0.25,
                       headers: String = "Blue,Gold", row: String = "Aprons", column: String = "Gold") -> Review.Input {
        .init(source: .init(document: document ?? doc, page: page), crop: rect ?? crop,
              bandWidth: band, headers: headers, row: row, column: column)
    }

    func testFirstUseRequiresExplicitSelectionAndResult() {
        var review = Review()
        XCTAssertNil(review.crop)
        XCTAssertNil(review.result)
        review.select(crop)
        let selection = input()
        let work = review.begin(selection)
        XCTAssertNotNil(review.pending)
        XCTAssertNil(review.result)
        review.finish(work, current: selection, result: "42", notice: "")
        XCTAssertEqual(review.result, "42")
        XCTAssertNil(review.pending)
    }

    func testEachInvalidKeyboardSelectionClearsOldNumberAndProvidesVisibleReason() {
        for invalid in [("105", "20", "75", "55"), ("10", "20", "0", "55"),
                        ("10", "20", "no", "55"), ("10", "20", "", "55"),
                        ("10", "20", "75garbage", "55"),
                        ("-2", "20", "75", "55"), ("10", "20", "75", "81")] {
            var review = Review()
            let selection = input()
            review.select(crop)
            let ticket = review.begin(selection)
            review.finish(ticket, current: selection, result: "42", notice: "")
            review.selectPercentages(x: invalid.0, y: invalid.1, width: invalid.2, height: invalid.3)
            XCTAssertNil(review.result)
            XCTAssertNil(review.crop)
            XCTAssertFalse(review.notice.isEmpty)
            review.finish(ticket, current: selection, result: "42", notice: "")
            XCTAssertNil(review.result)
            XCTAssertFalse(review.notice.isEmpty)
        }
        var review = Review()
        review.selectPercentages(x: "10", y: "20", width: "75", height: "55")
        XCTAssertEqual(review.crop, crop)
    }

    func testTinyDragAndDraftEditingSupersedeOldRequestEvenWhenInputsRevert() {
        var review = Review()
        let selection = input()
        review.select(crop)
        let old = review.begin(selection)
        review.select(CGRect(x: 0.30, y: 0.31, width: 0.006, height: 0.40))
        XCTAssertNil(review.crop)
        XCTAssertNil(review.pending)
        XCTAssertFalse(review.notice.isEmpty)
        review.select(crop)
        let new = review.begin(selection)
        review.finish(old, current: selection, result: "42", notice: "")
        XCTAssertNil(review.result)
        XCTAssertEqual(review.pending, new)
        review.invalidate(clearCrop: true)
        review.finish(new, current: nil, result: "42", notice: "")
        XCTAssertNil(review.result)
        XCTAssertNil(review.crop)
    }

    func testRequestIdentityIncludesDocumentPageRectangleBandAndExactTableInput() {
        let initial = input()
        let mismatches = [input(document: UUID()), input(page: 1),
                          input(rect: crop.offsetBy(dx: 0.02, dy: 0)), input(band: 0.3),
                          input(headers: "Gold,Blue"), input(row: "Bibs"), input(column: "Blue")]
        for changed in mismatches {
            var review = Review()
            review.select(crop)
            let ticket = review.begin(initial)
            review.finish(ticket, current: changed, result: "42", notice: "")
            XCTAssertNil(review.result)
            review.invalidate(clearCrop: true)
            review.finish(ticket, current: initial, result: "42", notice: "")
            XCTAssertNil(review.result)
            XCTAssertNil(review.pending)
        }
    }
}
