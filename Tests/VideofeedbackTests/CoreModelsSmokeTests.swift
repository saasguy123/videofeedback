import XCTest
@testable import VideofeedbackCore

final class CoreModelsSmokeTests: XCTestCase {
    func testTimeFormatter() {
        XCTAssertEqual(TimeFormatter.mmss(0), "00:00")
        XCTAssertEqual(TimeFormatter.mmss(65.9), "01:05")
        XCTAssertEqual(TimeFormatter.precise(65.4), "01:05.4")
    }
}
