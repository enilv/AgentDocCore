import XCTest
@testable import AgentDocCore

/// Category inference is a filing hint from the title alone. Latin
/// keywords used to match as substrings, so "device" and "everyday"
/// filed as vehicle through "ev" and "card" through "car"; a generic
/// manual word also overrode every specific category.
final class DocumentCategoryInferenceTests: XCTestCase {
    private func inferred(_ title: String) -> AgentDocDocumentCategory {
        AgentDocDocumentCategory.inferred(from: title)
    }

    func testLatinKeywordsNeedWordBoundaries() {
        XCTAssertEqual(inferred("Device guide"), .device)
        XCTAssertEqual(inferred("Everyday care notes"), .other)
        XCTAssertEqual(inferred("Warranty card"), .warranty)
        XCTAssertEqual(inferred("Species list"), .other)
    }

    func testLatinKeywordsStillMatchAsWords() {
        XCTAssertEqual(inferred("EV charging guide"), .vehicle)
        XCTAssertEqual(inferred("EV6 guide"), .vehicle)
        XCTAssertEqual(inferred("Car manual"), .vehicle)
        XCTAssertEqual(inferred("Cars and vehicles"), .vehicle)
        XCTAssertEqual(inferred("Tablet specs"), .device)
        XCTAssertEqual(inferred("Devices"), .device)
    }

    func testSpecificCategoryBeatsGenericManual() {
        XCTAssertEqual(inferred("냉장고 매뉴얼"), .appliance)
        XCTAssertEqual(inferred("태블릿 설명서"), .device)
        XCTAssertEqual(inferred("설치 설명서"), .housing)
        XCTAssertEqual(inferred("자동차 매뉴얼"), .vehicle)
    }

    func testGenericManualKeepsLegacyVehicleFiling() {
        XCTAssertEqual(inferred("매뉴얼"), .vehicle)
        XCTAssertEqual(inferred("사용 설명서"), .vehicle)
    }

    func testKoreanKeywordsStillMatchAttached() {
        XCTAssertEqual(inferred("보증서"), .warranty)
        XCTAssertEqual(inferred("차량점검표"), .vehicle)
        XCTAssertEqual(inferred("공기청정기 필터"), .appliance)
        XCTAssertEqual(inferred("노트북"), .device)
        XCTAssertEqual(inferred("회의록"), .other)
    }
}
