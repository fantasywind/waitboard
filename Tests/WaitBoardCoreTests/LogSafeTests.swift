import XCTest
@testable import WaitBoardCore

final class LogSafeTests: XCTestCase {
    func testOnlyASmallAlphabetSurvivesAndTheLengthIsLimited() {
        XCTAssertEqual(LogSafe.clean("abc.DEF_12:3-x"), "abc.DEF_12:3-x")
        XCTAssertEqual(LogSafe.clean("evil\n2026-01-01 forged line"), "evil?2026-01-01?forged?line")
        XCTAssertEqual(LogSafe.clean("a\u{1B}[31mred\r\u{0}é\u{202E}"), "a??31mred????")
        XCTAssertEqual(LogSafe.clean(String(repeating: "a", count: 500)).count, 100)
        XCTAssertEqual(LogSafe.clean(nil), "")
        XCTAssertFalse(LogSafe.clean("x%0ay\n").contains("\n"))
    }

    func testSafeURLUsesTheSameRule() {
        XCTAssertEqual(SafeURL.loggable("ho\nst.example"), LogSafe.clean("ho\nst.example"))
    }
}
