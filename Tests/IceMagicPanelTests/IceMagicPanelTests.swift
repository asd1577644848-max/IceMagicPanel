import XCTest
@testable import IceMagicPanel

final class IceMagicPanelTests: XCTestCase {
    func testSessionGenerationRejectsEarlierSession() {
        var generation = SessionGeneration()
        XCTAssertTrue(generation.isCurrent(0))

        let next = generation.advance()
        XCTAssertEqual(next, 1)
        XCTAssertFalse(generation.isCurrent(0))
        XCTAssertTrue(generation.isCurrent(1))
    }

    func testDetailUsageRangesUseCalendarTimezoneAndExpectedBoundaries() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let now = calendar.date(from: DateComponents(year: 2026, month: 8, day: 28, hour: 17))!

        XCTAssertEqual(DetailUsageRange.last24Hours.requestRange(now: now, calendar: calendar).startDate, "2026-08-27")
        XCTAssertEqual(DetailUsageRange.last24Hours.requestRange(now: now, calendar: calendar).endDate, "2026-08-28")
        XCTAssertEqual(DetailUsageRange.yesterday.requestRange(now: now, calendar: calendar).startDate, "2026-08-26")
        XCTAssertEqual(DetailUsageRange.yesterday.requestRange(now: now, calendar: calendar).endDate, "2026-08-27")
        XCTAssertEqual(DetailUsageRange.days7.requestRange(now: now, calendar: calendar).startDate, "2026-08-22")
        XCTAssertEqual(DetailUsageRange.days30.requestRange(now: now, calendar: calendar).startDate, "2026-07-30")
        XCTAssertEqual(DetailUsageRange.year.requestRange(now: now, calendar: calendar).startDate, "2025-09-28")
    }

    func testServerMessageSanitizesAndBoundsUntrustedText() {
        XCTAssertEqual(
            ServerMessage.sanitize("  bad\n\u{0000} response\ttext  ", fallback: "fallback"),
            "bad response text"
        )
        XCTAssertEqual(ServerMessage.sanitize("\n\u{0000}", fallback: "fallback"), "fallback")
        XCTAssertEqual(ServerMessage.sanitize(String(repeating: "x", count: 200), fallback: "fallback").count, 160)
    }
}
